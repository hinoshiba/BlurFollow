import AppKit
import Foundation
import Combine
import CryptoKit

@MainActor
final class MaskStore: ObservableObject {
    @Published private(set) var regions: [MaskRegion] {
        didSet { persistCollectionChangeIfNeeded() }
    }
    @Published private(set) var textRules: [TextFollowRule] {
        didSet { persistCollectionChangeIfNeeded() }
    }
    @Published var masksEnabled: Bool {
        didSet { persistIfNeeded() }
    }
    @Published var coverLastPositionEnabled: Bool {
        didSet { persistIfNeeded() }
    }
    @Published var textFollowSafetyCoverEnabled: Bool {
        didSet { persistIfNeeded() }
    }
    @Published var hasCompletedOnboarding: Bool {
        didSet { persistIfNeeded() }
    }
    @Published private(set) var trackingStates: [UUID: TrackingState] = [:]
    @Published private(set) var recoveryIssue: String?

    private let storageURL: URL
    private let backupURL: URL
    // Track the exact bytes that were validated. A recovery session also
    // depends on the backup while the primary is missing or unrecognized.
    private enum Revision {
        case validated(SHA256.Digest)
        case fallback(primary: SHA256.Digest?, backup: SHA256.Digest?)
    }
    private var revision: Revision?
    var canPersist: Bool { revision != nil }
    private enum BackupAction {
        case rotate, preserve, replaceAfterDeletion, remove
    }
    private var backupAction = BackupAction.rotate
    private var isApplyingLiveCollectionUpdate = false
    private var isPerformingBatchMutation = false
    private var persistenceDeadline: ContinuousClock.Instant?
    private var pendingPersistenceTask: Task<Void, Never>?
    private var terminationCancellable: AnyCancellable?

    private struct Snapshot: Codable {
        var regions: [MaskRegion]
        var textRules: [TextFollowRule]
        var masksEnabled: Bool
        var coverLastPositionEnabled: Bool
        var textFollowSafetyCoverEnabled: Bool
        var hasCompletedOnboarding: Bool

        private enum CodingKeys: String, CodingKey {
            case regions
            case textRules
            case masksEnabled
            case coverLastPositionEnabled
            case textFollowSafetyCoverEnabled
            case hasCompletedOnboarding
        }

        init(
            regions: [MaskRegion],
            textRules: [TextFollowRule],
            masksEnabled: Bool,
            coverLastPositionEnabled: Bool,
            textFollowSafetyCoverEnabled: Bool,
            hasCompletedOnboarding: Bool
        ) {
            self.regions = regions
            self.textRules = textRules
            self.masksEnabled = masksEnabled
            self.coverLastPositionEnabled = coverLastPositionEnabled
            self.textFollowSafetyCoverEnabled = textFollowSafetyCoverEnabled
            self.hasCompletedOnboarding = hasCompletedOnboarding
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            regions = try container.decode([MaskRegion].self, forKey: .regions)
            // Snapshots written before text following existed have no textRules key.
            textRules = try container.decodeIfPresent([TextFollowRule].self, forKey: .textRules) ?? []
            masksEnabled = try container.decode(Bool.self, forKey: .masksEnabled)
            coverLastPositionEnabled = try container.decode(Bool.self, forKey: .coverLastPositionEnabled)
            // Safety-first behavior is the migration default for snapshots created before this
            // preference existed.
            textFollowSafetyCoverEnabled = try container.decodeIfPresent(
                Bool.self,
                forKey: .textFollowSafetyCoverEnabled
            ) ?? true
            hasCompletedOnboarding = try container.decode(Bool.self, forKey: .hasCompletedOnboarding)
        }
    }

    private enum SnapshotError: LocalizedError {
        case invalidMask

        var errorDescription: String? {
            String(localized: "Saved mask data could not be validated.")
        }
    }

    init(storageURL: URL? = nil) {
        let resolvedURL = storageURL ?? Self.defaultStorageURL
        self.storageURL = resolvedURL
        self.backupURL = resolvedURL.appendingPathExtension("backup")

        let initial = try? Self.readInitialSnapshot(primary: resolvedURL, backup: backupURL)
        let needsReview = initial?.needsReview ?? true
        if let snapshot = initial?.snapshot {
            regions = snapshot.regions
            textRules = snapshot.textRules
            masksEnabled = snapshot.masksEnabled
            coverLastPositionEnabled = snapshot.coverLastPositionEnabled
            textFollowSafetyCoverEnabled = snapshot.textFollowSafetyCoverEnabled
            hasCompletedOnboarding = snapshot.hasCompletedOnboarding
            if needsReview {
                recoveryIssue = String(localized: "BlurFollow restored saved masks from a validated backup. Review every mask before sharing.")
            }
        } else {
            regions = []
            textRules = []
            masksEnabled = !needsReview
            coverLastPositionEnabled = true
            textFollowSafetyCoverEnabled = true
            hasCompletedOnboarding = needsReview || ProcessInfo.processInfo.environment["BLURFOLLOW_UI_TEST"] == "1"
            if initial == nil {
                recoveryIssue = String(localized: "Saved masks are inaccessible. Changes are temporary. Restore file access and reopen BlurFollow before sharing.")
            } else if needsReview {
                recoveryIssue = String(localized: "Saved masks could not be recovered. Masks are paused; recreate and check them before sharing.")
            }
        }
        if needsReview { backupAction = .preserve }
        revision = initial?.revision

        terminationCancellable = NotificationCenter.default
            .publisher(for: NSApplication.willTerminateNotification)
            .sink { [weak self] _ in self?.flushPersistence() }
    }

    @discardableResult
    func add(_ region: MaskRegion, hasUnlimitedAccess: Bool) -> MaskRegion? {
        guard !containsDefinition(id: region.id), validateEdit(region) else { return nil }
        guard MaskAccessPolicy.canCreate(
            kind: region.mode.planKind,
            usage: planUsage,
            hasUnlimitedAccess: hasUnlimitedAccess
        ) else { return nil }
        regions.append(region)
        return region
    }

    private func containsDefinition(id: UUID) -> Bool {
        regions.contains { $0.id == id } || textRules.contains { $0.id == id }
    }

    var planUsage: MaskPlanUsage {
        var displays = 0
        var windows = 0
        let masks = regions
        for index in masks.indices {
            switch masks[index].mode {
            case .display: displays += 1
            case .window: windows += 1
            }
        }
        return MaskPlanUsage(
            displayMaskCount: displays,
            windowMaskCount: windows,
            textFollowRuleCount: textRules.count
        )
    }

    @discardableResult
    func addTextRule(
        _ rule: TextFollowRule,
        hasUnlimitedAccess: Bool
    ) -> TextFollowRule? {
        guard !containsDefinition(id: rule.id),
              (try? Self.validate(rule)) != nil,
              MaskAccessPolicy.canCreate(
                  kind: .textFollowRule,
                  usage: planUsage,
                  hasUnlimitedAccess: hasUnlimitedAccess
              ) else { return nil }
        textRules.append(rule)
        return rule
    }

    /// Check the same invariants as import and export before publishing to the
    /// overlay or binding a new window. A pending valid edit can still be saved.
    func validateSelection(_ anchor: WindowAnchor) -> Bool {
        acceptEdit((try? Self.validate(anchor)) != nil)
    }

    private func validateEdit(_ region: MaskRegion) -> Bool {
        acceptEdit((try? Self.validate(region)) != nil)
    }

    private func acceptEdit(_ valid: Bool) -> Bool {
        guard valid else {
            if recoveryIssue == nil {
                recoveryIssue = String(localized: "The mask change was rejected. Review every mask before sharing.")
            }
            return false
        }
        return true
    }

    func update(_ region: MaskRegion) {
        guard let index = regions.firstIndex(where: { $0.id == region.id }),
              validateEdit(region) else { return }
        regions[index] = region
    }

    func updateTextRule(_ rule: TextFollowRule) {
        guard (try? Self.validate(rule)) != nil,
              let index = textRules.firstIndex(where: { $0.id == rule.id }) else { return }
        textRules[index] = rule
    }

    func updateTextRuleLive(_ rule: TextFollowRule) {
        editLiveRule(rule.id) { $0 = rule }
    }

    /// Apply slider changes to the latest definition, even if the view's
    /// original value predates another control's edit or a deletion.
    func updateTextRuleLive(_ key: WritableKeyPath<TextFollowRule, Double>, for id: UUID, to value: Double) {
        editLiveRule(id) { $0[keyPath: key] = value }
    }

    private func editLiveRule(_ id: UUID, change: (inout TextFollowRule) -> Void) {
        var rules = textRules
        guard let index = rules.firstIndex(where: { $0.id == id }) else { return }
        var rule = rules[index]
        change(&rule)
        guard rule != rules[index] || rule.matchInput != rules[index].matchInput,
              (try? Self.validate(rule, previous: rules[index])) != nil else { return }
        rules[index] = rule
        isApplyingLiveCollectionUpdate = true
        textRules = rules
        isApplyingLiveCollectionUpdate = false
        schedulePersistence()
    }

    /// Publishes a high-frequency visual edit immediately while coalescing only its disk write.
    func updateLive(_ region: MaskRegion) {
        editLiveRegion(region.id) { $0 = region }
    }

    func updateLive(_ key: WritableKeyPath<MaskRegion, Double>, for id: UUID, to value: Double) {
        editLiveRegion(id) { $0[keyPath: key] = value }
    }

    private func editLiveRegion(_ id: UUID, change: (inout MaskRegion) -> Void) {
        var masks = regions
        guard let index = masks.firstIndex(where: { $0.id == id }) else { return }
        var region = masks[index]
        change(&region)
        guard region != masks[index], validateEdit(region) else { return }
        masks[index] = region
        isApplyingLiveCollectionUpdate = true
        regions = masks
        isApplyingLiveCollectionUpdate = false
        schedulePersistence()
    }

    /// Writes the newest live value now. Immediate mutations also call this path implicitly, so a
    /// toggle or delete can never persist an older snapshot while a Strength edit is pending.
    func flushPersistence() {
        guard persistenceDeadline != nil else { return }
        persistIfNeeded()
    }

    func setEnabled(_ isEnabled: Bool, for id: UUID) {
        guard var region = regions.first(where: { $0.id == id }),
              region.isEnabled != isEnabled else { return }
        region.isEnabled = isEnabled
        update(region)
    }

    func setTextRuleEnabled(_ isEnabled: Bool, for id: UUID) {
        guard var rule = textRules.first(where: { $0.id == id }),
              rule.isEnabled != isEnabled else { return }
        rule.isEnabled = isEnabled
        updateTextRule(rule)
    }

    func remove(id: UUID) {
        guard let index = regions.firstIndex(where: { $0.id == id }) else { return }
        prepareDeletion()
        regions.remove(at: index)
        trackingStates[id] = nil
    }

    func removeTextRule(id: UUID) {
        guard let index = textRules.firstIndex(where: { $0.id == id }) else { return }
        prepareDeletion()
        textRules.remove(at: index)
        trackingStates[id] = nil
    }

    private func prepareDeletion() {
        // Never rotate a deleted rule or window title into the recovery copy.
        backupAction = regions.count + textRules.count == 1 ? .remove : .replaceAfterDeletion
    }

    func removeAll() {
        backupAction = .remove
        isPerformingBatchMutation = true
        regions.removeAll()
        textRules.removeAll()
        isPerformingBatchMutation = false
        trackingStates.removeAll()
        if persistIfNeeded() { recoveryIssue = nil }
    }

    func setTrackingState(_ state: TrackingState, for id: UUID) {
        guard trackingStates[id] != state else { return }
        trackingStates[id] = state
    }

    func acknowledgeRecoveryIssue() {
        if persistIfNeeded() { recoveryIssue = nil }
    }

    private func persistCollectionChangeIfNeeded() {
        guard !isApplyingLiveCollectionUpdate, !isPerformingBatchMutation else { return }
        persistIfNeeded()
    }

    private func schedulePersistence() {
        let clock = ContinuousClock()
        persistenceDeadline = clock.now.advanced(by: .milliseconds(250))
        guard pendingPersistenceTask == nil else { return }

        // Continuous edits only move the deadline. Keep a single sleeper and
        // recheck the latest deadline on the main actor before writing.
        pendingPersistenceTask = Task { @MainActor [weak self] in
            while let deadline = self?.persistenceDeadline {
                do {
                    try await clock.sleep(until: deadline)
                } catch {
                    return
                }
                guard !Task.isCancelled else { return }
                if self?.persistenceDeadline == deadline {
                    self?.flushPersistence()
                    return
                }
            }
        }
    }

    func exportData() throws -> Data {
        let snapshot = Snapshot(
            regions: regions,
            textRules: textRules,
            masksEnabled: masksEnabled,
            coverLastPositionEnabled: coverLastPositionEnabled,
            textFollowSafetyCoverEnabled: textFollowSafetyCoverEnabled,
            hasCompletedOnboarding: hasCompletedOnboarding
        )
        try Self.validate(snapshot)
        return try JSONEncoder.blurFollow.encode(snapshot)
    }

    @discardableResult
    private func persistIfNeeded() -> Bool {
        pendingPersistenceTask?.cancel()
        pendingPersistenceTask = nil
        persistenceDeadline = nil
        guard let revision else { return false }
        do {
            // Validate the new state before touching either saved copy.
            let next = try exportData()
            guard let folder = try Self.openFolder(for: storageURL, create: true) else {
                throw CocoaError(.fileWriteUnknown)
            }
            defer { close(folder) }
            // The directory stays stable when atomic replacement changes the
            // primary inode. Never block the main actor on another writer.
            guard flock(folder, LOCK_EX | LOCK_NB) == 0 else { throw CocoaError(.fileWriteUnknown) }
            defer { flock(folder, LOCK_UN) }

            let current = try Self.readIfPresent(storageURL, in: folder)
            guard try matches(revision, primary: current, in: folder) else {
                self.revision = nil
                recoveryIssue = String(localized: "Saved masks changed elsewhere. Changes here are temporary. Reopen BlurFollow to load the latest masks before sharing.")
                return false
            }
            if backupAction == .rotate, current == next { return true }
            let nextRevision = SHA256.hash(data: next)
            switch backupAction {
            case .rotate:
                if let current {
                    // A matching validated revision can be rotated directly.
                    try Self.write(current, to: backupURL, in: folder)
                }
            case .replaceAfterDeletion:
                try Self.write(next, to: backupURL, in: folder)
                if case let .fallback(primary, _) = revision {
                    self.revision = .fallback(primary: primary, backup: nextRevision)
                }
            case .preserve, .remove:
                break
            }

            try Self.write(next, to: storageURL, in: folder)
            self.revision = .validated(nextRevision)
            if backupAction == .remove,
               unlinkat(folder, backupURL.lastPathComponent, 0) != 0, errno != ENOENT {
                throw CocoaError(.fileWriteUnknown)
            }
            backupAction = .rotate
            return true
        } catch {
            recoveryIssue = String.localizedStringWithFormat(
                String(localized: "BlurFollow could not save mask settings: %@"),
                error.localizedDescription
            )
            return false
        }
    }

    private func matches(_ revision: Revision, primary: Data?, in folder: Int32) throws -> Bool {
        let digest = primary.map { SHA256.hash(data: $0) }
        switch revision {
        case let .validated(expected):
            return digest == expected
        case let .fallback(expected, backup):
            guard digest == expected else { return false }
            let saved = try Self.readIfPresent(backupURL, in: folder)
            return saved.map { SHA256.hash(data: $0) } == backup
        }
    }

    private static func openFolder(for url: URL, create: Bool = false) throws -> Int32? {
        let folder = url.deletingLastPathComponent()
        let descriptor = open(folder.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        if descriptor >= 0 { return descriptor }
        guard errno == ENOENT else { throw CocoaError(.fileReadUnknown) }
        guard create else { return nil }
        try FileManager.default.createDirectory(
            at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
        )
        return try openFolder(for: url)
    }

    private static func write(_ data: Data, to url: URL, in folder: Int32) throws {
        // Resolve all names relative to the same checked directory. Stage
        // sensitive titles and patterns with owner-only access before publication.
        let temporary = ".\(UUID().uuidString).tmp"
        let descriptor = openat(folder, temporary, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw CocoaError(.fileWriteUnknown) }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { _ = unlinkat(folder, temporary, 0) }
        try handle.write(contentsOf: data)
        try handle.close()
        guard renameat(folder, temporary, folder, url.lastPathComponent) == 0 else {
            throw CocoaError(.fileWriteUnknown)
        }
    }

    private static func readInitialSnapshot(
        primary: URL, backup: URL
    ) throws -> (snapshot: Snapshot?, needsReview: Bool, revision: Revision) {
        // Propagate I/O errors separately from invalid JSON. A temporary read
        // failure must not allow a blank store to replace existing masks.
        guard let folder = try openFolder(for: primary) else {
            return (nil, false, .fallback(primary: nil, backup: nil))
        }
        defer { close(folder) }
        let data = try readIfPresent(primary, in: folder)
        if let data, let snapshot = try? decode(data) {
            // Tighten permissions without making an inaccessible backup
            // prevent loading a valid primary.
            try? openIfPresent(backup, in: folder)?.close()
            return (snapshot, false, .validated(SHA256.hash(data: data)))
        }
        let saved = try readIfPresent(backup, in: folder)
        let revision = Revision.fallback(
            primary: data.map { SHA256.hash(data: $0) },
            backup: saved.map { SHA256.hash(data: $0) }
        )
        return (saved.flatMap { try? decode($0) }, data != nil || saved != nil, revision)
    }

    private static func readIfPresent(_ url: URL, in folder: Int32) throws -> Data? {
        guard let file = try openIfPresent(url, in: folder) else { return nil }
        defer { try? file.close() }
        return try file.readToEnd() ?? Data()
    }

    private static func openIfPresent(_ url: URL, in folder: Int32) throws -> FileHandle? {
        let descriptor = openat(folder, url.lastPathComponent, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard descriptor >= 0 else {
            if errno == ENOENT { return nil }
            throw CocoaError(.fileReadUnknown)
        }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var info = stat()
        guard fstat(file.fileDescriptor, &info) == 0,
              info.st_mode & S_IFMT == S_IFREG else { throw CocoaError(.fileReadUnknown) }

        // Older copies can contain private titles and patterns. Restrict only
        // our own unshared file, on the same descriptor used to read it. Never
        // add write permission or change the target of another directory entry.
        if info.st_uid == geteuid(), info.st_nlink == 1,
           info.st_mode & 0o400 != 0, info.st_mode & 0o077 != 0 {
            // A read-only volume must still allow recovery. Retry on the next open.
            _ = fchmod(file.fileDescriptor, info.st_mode & 0o600)
        }
        return file
    }

    private static func decode(_ data: Data) throws -> Snapshot {
        let snapshot = try JSONDecoder.blurFollow.decode(Snapshot.self, from: data)
        try validate(snapshot)
        return snapshot
    }

    private static func validate(_ snapshot: Snapshot) throws {
        var ids = Set<UUID>(minimumCapacity: snapshot.regions.count + snapshot.textRules.count)
        for region in snapshot.regions {
            guard ids.insert(region.id).inserted else { throw SnapshotError.invalidMask }
            try validate(region)
        }
        for rule in snapshot.textRules {
            guard ids.insert(rule.id).inserted else { throw SnapshotError.invalidMask }
            try validate(rule)
        }
    }

    private static func validate(_ region: MaskRegion) throws {
        let unit = region.normalizedRect
        // Ordered bounds on both ends also reject NaN and infinity. Avoid
        // building a scratch array for every slider event.
        guard unit.x >= 0, unit.y >= 0,
              unit.width >= 0.002, unit.height >= 0.002,
              unit.x + unit.width <= 1.000_001,
              unit.y + unit.height <= 1.000_001,
              (0...1).contains(region.strength),
              (0...1).contains(region.granularity),
              (0...40).contains(region.cornerRadius),
              region.createdAt.timeIntervalSinceReferenceDate.isFinite else {
            throw SnapshotError.invalidMask
        }

        if region.mode == .window {
            guard let anchor = region.windowAnchor else { throw SnapshotError.invalidMask }
            try validate(anchor)
        } else if let frame = region.windowAnchor?.initialFrame {
            // A dormant anchor is ignored for display placement, but its
            // coordinates still have to round-trip through JSON.
            guard frame.x.isFinite, frame.y.isFinite,
                  frame.width.isFinite, frame.height.isFinite else {
                throw SnapshotError.invalidMask
            }
        }
    }

    private static func validate(_ rule: TextFollowRule, previous: TextFollowRule? = nil) throws {
        guard (0...1).contains(rule.strength),
              (0...1).contains(rule.granularity),
              (0...40).contains(rule.cornerRadius),
              (0...TextFollowRule.maximumPadding).contains(rule.padding),
              rule.createdAt.timeIntervalSinceReferenceDate.isFinite else {
            throw SnapshotError.invalidMask
        }
        try validate(rule.windowAnchor)

        // A visual edit can reuse the stored rule's pattern validation. Use
        // byte equality because length limits and regex syntax concern the
        // actual input. New, restored and exported rules always validate fully.
        if let previous, previous.matchInput == rule.matchInput { return }
        guard (try? TextPatternMatcher(rule: rule)) != nil else { throw SnapshotError.invalidMask }
    }

    private static func validate(_ anchor: WindowAnchor) throws {
        let frame = anchor.initialFrame
        guard anchor.windowID != 0,
              !anchor.bundleIdentifier.isEmpty || !anchor.applicationName.isEmpty,
              frame.width >= 80,
              frame.height >= 60,
              frame.width <= 100_000,
              frame.height <= 100_000,
              abs(frame.x) <= 1_000_000,
              abs(frame.y) <= 1_000_000 else {
            throw SnapshotError.invalidMask
        }
    }

    private static var defaultStorageURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("BlurFollow", isDirectory: true)
            .appendingPathComponent("Masks.json")
    }
}

private extension JSONEncoder {
    static var blurFollow: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }
}

private extension JSONDecoder {
    static var blurFollow: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}
