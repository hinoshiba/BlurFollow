import AppKit
import Combine

/// Rebuild the list of active masks when settings change.
/// Keep each fallback position tied to its original window selection.
struct OverlayRefreshState {
    private var configuredIDs: Set<UUID> = []
    private var positions: [UUID: (anchor: WindowAnchor, frame: CGRect)] = [:]
    private(set) var activeRegions: [MaskRegion] = []
    private(set) var windowAnchors: [UUID: WindowAnchor] = [:]

    mutating func configure(_ regions: [MaskRegion], masksEnabled: Bool) -> Set<UUID> {
        // A slider or mask move can change at pointer frequency. If every
        // region is active and still targets the same source, reuse the index.
        if masksEnabled, configuredIDs.count == regions.count, activeRegions.count == regions.count,
           regions.indices.allSatisfy({ i in
               regions[i].isEnabled && regions[i].id == activeRegions[i].id &&
                   regions[i].mode == activeRegions[i].mode &&
                   regions[i].windowAnchor == activeRegions[i].windowAnchor
           }) {
            activeRegions = regions
            return []
        }
        let ids = Set(regions.map(\.id))
        let removed = configuredIDs.subtracting(ids)
        configuredIDs = ids
        activeRegions = masksEnabled ? regions.filter(\.isEnabled) : []
        windowAnchors.removeAll(keepingCapacity: true)
        for id in removed { positions[id] = nil }
        for region in regions {
            if let saved = positions[region.id], region.mode != .window || saved.anchor != region.windowAnchor {
                positions[region.id] = nil
            }
            if masksEnabled, region.isEnabled, region.mode == .window, let anchor = region.windowAnchor {
                windowAnchors[region.id] = anchor
            }
        }
        return removed
    }

    mutating func remember(_ frame: CGRect, for id: UUID) {
        guard let anchor = windowAnchors[id], positions[id]?.frame != frame else { return }
        positions[id] = (anchor, frame)
    }

    func lastKnownFrame(for id: UUID) -> CGRect? { positions[id]?.frame }
}

@MainActor
final class OverlayCoordinator: ObservableObject {
    // Preserve the initial settings refresh before the main window appears.
    private enum Phase { case prepared, running, stopped }

    @Published private(set) var editingRegionID: UUID?
    var isPolling: Bool { timer?.isValid == true }

    private let store: MaskStore
    private let tracker: WindowTracker
    private var panels: [UUID: MaskOverlayPanel] = [:]
    private var phase = Phase.prepared
    private var refreshState = OverlayRefreshState()
    private var coverLastPositionEnabled = false
    private var timer: Timer?
    private var escapeMonitor: Any?
    private weak var keyWindowBeforeEditing: NSWindow?
    private var cancellables: Set<AnyCancellable> = []

    init(store: MaskStore, tracker: WindowTracker) {
        self.store = store
        self.tracker = tracker

        store.$regions
            .combineLatest(store.$masksEnabled, store.$coverLastPositionEnabled)
            .sink { [weak self] regions, masksEnabled, coverLastPositionEnabled in
                self?.configure(
                    regions: regions,
                    masksEnabled: masksEnabled,
                    coverLastPositionEnabled: coverLastPositionEnabled
                )
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)
            .sink { [weak self] _ in self?.refresh() }
            .store(in: &cancellables)

        NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.refresh() }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)
            .sink { [weak self] _ in self?.endEditing() }
            .store(in: &cancellables)
    }

    func start() {
        guard phase != .running else { return }
        phase = .running
        updateTimer()
        refresh()
    }

    private func updateTimer() {
        guard phase == .running, !refreshState.activeRegions.isEmpty else {
            timer?.invalidate()
            timer = nil
            return
        }
        guard !isPolling else { return }
        let timer = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] timer in
            guard let self else { timer.invalidate(); return }
            // The main run loop executes this synchronously to avoid queuing
            // work behind pointer and window drag events.
            MainActor.assumeIsolated { self.refresh() }
        }
        timer.tolerance = 1.0 / 240.0
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func stop() {
        phase = .stopped
        updateTimer()
        endEditing()
        panels.values.forEach { $0.hideIfNeeded() }
    }

    func beginEditing(regionID: UUID) {
        guard phase != .stopped, store.masksEnabled,
              let region = store.regions.first(where: { $0.id == regionID }),
              region.isEnabled else { return }

        endEditing()
        keyWindowBeforeEditing = NSApp.keyWindow
        editingRegionID = regionID
        escapeMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard event.keyCode == 53 else { return event }
            Task { @MainActor in self?.endEditing() }
            return nil
        }
        refresh()
    }

    func endEditing() {
        finishEditing(restoreInitialFrame: true)
    }

    private func finishEditing(restoreInitialFrame: Bool) {
        guard editingRegionID != nil || escapeMonitor != nil else { return }
        editingRegionID = nil
        if let escapeMonitor {
            NSEvent.removeMonitor(escapeMonitor)
            self.escapeMonitor = nil
        }
        panels.values.forEach {
            $0.setEditing(false, restoreInitialFrame: restoreInitialFrame)
        }
        if let keyWindowBeforeEditing, keyWindowBeforeEditing.canBecomeKey {
            keyWindowBeforeEditing.makeKey()
        }
        keyWindowBeforeEditing = nil
    }

    private func configure(
        regions: [MaskRegion],
        masksEnabled: Bool,
        coverLastPositionEnabled: Bool
    ) {
        // Published values arrive before the store properties change. Use the
        // supplied snapshot so a re-enabled mask is restored synchronously.
        let removed = refreshState.configure(regions, masksEnabled: masksEnabled)
        self.coverLastPositionEnabled = coverLastPositionEnabled
        if let editingRegionID, !refreshState.activeRegions.contains(where: { $0.id == editingRegionID }) {
            endEditing()
        }
        for id in removed {
            panels.removeValue(forKey: id)?.close()
            tracker.unbind(regionID: id)
        }
        for region in regions where !masksEnabled || !region.isEnabled {
            panels[region.id]?.hideIfNeeded()
        }
        updateTimer()
        refresh()
    }

    func refresh() {
        guard phase != .stopped, !refreshState.activeRegions.isEmpty else { return }
        // Query each distinct WindowServer ID at most once per tick.
        let anchors = refreshState.windowAnchors
        let trackedWindowFrames = anchors.isEmpty ? [:] : tracker.frames(for: anchors)
        for region in refreshState.activeRegions {
            let panel = panels[region.id] ?? {
                let panel = MaskOverlayPanel(region: region)
                panel.onMoveEnded = { [weak self, id = region.id] frame in
                    self?.commitMove(regionID: id, proposedFrame: frame)
                }
                panels[region.id] = panel
                return panel
            }()

            switch region.mode {
            case .display:
                guard
                    let screen = NSScreen.blurFollowScreen(identifier: region.displayIdentifier),
                    screen.blurFollowIdentifier == region.displayIdentifier || region.displayIdentifier == nil
                else {
                    if editingRegionID == region.id { endEditing() }
                    panel.hideIfNeeded()
                    store.setTrackingState(.unavailable, for: region.id)
                    continue
                }
                panel.update(
                    region: region,
                    frame: region.normalizedRect.rect(in: screen.frame),
                    isEditing: editingRegionID == region.id,
                    movementBounds: screen.frame
                )
                panel.showIfNeeded()
                store.setTrackingState(.positionKnown, for: region.id)

            case .window:
                if let tracked = trackedWindowFrames[region.id] {
                    if tracked.isOnScreen {
                        let frame = region.normalizedRect.rect(in: tracked.appKitFrame)
                        refreshState.remember(tracked.appKitFrame, for: region.id)
                        panel.update(
                            region: region,
                            frame: frame,
                            isEditing: editingRegionID == region.id,
                            movementBounds: tracked.appKitFrame
                        )
                        panel.showIfNeeded()
                        store.setTrackingState(.positionKnown, for: region.id)
                    } else {
                        // The source is minimized or on another Space. Leaving a mask on the
                        // current Space would cover unrelated content.
                        if editingRegionID == region.id { endEditing() }
                        panel.hideIfNeeded()
                        store.setTrackingState(.unavailable, for: region.id)
                    }
                } else if coverLastPositionEnabled,
                          let savedFrame = refreshState.lastKnownFrame(for: region.id)
                            ?? region.windowAnchor.map({
                                ScreenCoordinates.appKitRect(fromQuartz: $0.initialFrame.cgRect)
                            }) {
                    // Tracking has paused. Cover the entire last-known source-window position
                    // instead of leaving a small stale mask. This does not locate a moved window.
                    if editingRegionID == region.id { endEditing() }
                    panel.update(region: region, frame: savedFrame.insetBy(dx: -2, dy: -2), forceRedact: true)
                    panel.showIfNeeded()
                    store.setTrackingState(.reconnecting, for: region.id)
                } else {
                    if editingRegionID == region.id { endEditing() }
                    panel.hideIfNeeded()
                    store.setTrackingState(.unavailable, for: region.id)
                }
            }
        }
    }

    private func commitMove(regionID: UUID, proposedFrame: CGRect) {
        guard editingRegionID == regionID,
              var region = store.regions.first(where: { $0.id == regionID }),
              let container = currentContainer(for: region),
              let normalizedRect = MaskDragGeometry.normalizedRect(
                for: proposedFrame,
                inside: container
              ) else {
            endEditing()
            refresh()
            return
        }

        // End input capture before publishing the persisted geometry. The synchronous store
        // refresh must never leave the overlay interactive after the drag completes.
        finishEditing(restoreInitialFrame: false)
        region.normalizedRect = normalizedRect
        store.update(region)
    }

    private func currentContainer(for region: MaskRegion) -> CGRect? {
        switch region.mode {
        case .display:
            guard
                let screen = NSScreen.blurFollowScreen(identifier: region.displayIdentifier),
                screen.blurFollowIdentifier == region.displayIdentifier || region.displayIdentifier == nil
            else { return nil }
            return screen.frame
        case .window:
            guard let tracked = tracker.frame(for: region), tracked.isOnScreen else { return nil }
            return tracked.appKitFrame
        }
    }
}
