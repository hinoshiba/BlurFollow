import AppKit
import Darwin
import Combine
import XCTest
@testable import BlurFollow

@MainActor
final class MaskStoreTests: XCTestCase {
#if DEBUG && !SWIFT_PACKAGE
    func testUnitTestHostDoesNotStartTheApplication() {
        XCTAssertEqual(NSApplication.shared.activationPolicy(), .prohibited)
        XCTAssertFalse(NSApplication.shared.windows.contains { $0.isVisible })
    }
#endif

    func testOverlayPollingFollowsEnabledMasksAndDoesNotRestartAfterStop() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = MaskStore(storageURL: directory.appendingPathComponent("Masks.json"))
        let overlay = OverlayCoordinator(store: store, tracker: WindowTracker())
        defer { overlay.stop() }
        overlay.start()
        overlay.start()
        XCTAssertFalse(overlay.isPolling)

        var mask = makeDisplayRegion(index: 1, isEnabled: false)
        // This deliberately missing display keeps every test panel off-screen.
        mask.displayIdentifier = "missing-\(UUID().uuidString)"
        XCTAssertNotNil(store.add(mask, hasUnlimitedAccess: true))
        XCTAssertFalse(overlay.isPolling)
        store.setEnabled(true, for: mask.id)
        XCTAssertTrue(overlay.isPolling)
        XCTAssertEqual(store.trackingStates[mask.id], .unavailable)
        store.masksEnabled = false
        XCTAssertFalse(overlay.isPolling)
        store.masksEnabled = true
        XCTAssertTrue(overlay.isPolling)
        overlay.stop()
        store.coverLastPositionEnabled.toggle()
        store.setEnabled(false, for: mask.id)
        store.setEnabled(true, for: mask.id)
        XCTAssertFalse(overlay.isPolling)
        overlay.start()
        XCTAssertTrue(overlay.isPolling)
        store.setEnabled(false, for: mask.id)
        XCTAssertFalse(overlay.isPolling)
        store.setEnabled(true, for: mask.id)
        store.remove(id: mask.id)
        XCTAssertFalse(overlay.isPolling)
    }

    func testOverlayPositionBelongsToTheSelectedWindowEvenAcrossPause() throws {
        let display = makeDisplayRegion(index: 1)
        var window = makeWindowRegion(index: 2)
        var other = makeWindowRegion(index: 3)
        let frame = CGRect(x: 28, y: 52, width: 700, height: 510)
        var state = OverlayRefreshState()
        XCTAssertTrue(state.configure([window, display, other], masksEnabled: true).isEmpty)
        XCTAssertEqual(state.activeRegions, [window, display, other])
        XCTAssertEqual(Set(state.windowAnchors.keys), [window.id, other.id])
        state.remember(frame, for: window.id)
        state.remember(frame, for: display.id)
        XCTAssertNil(state.lastKnownFrame(for: display.id))

        window.strength = 0.2
        window.normalizedRect = .full
        XCTAssertTrue(state.configure([window, display, other], masksEnabled: true).isEmpty)
        XCTAssertEqual(state.activeRegions.first, window)
        XCTAssertEqual(state.lastKnownFrame(for: window.id), frame)
        other.isEnabled = false
        XCTAssertTrue(state.configure([display, window, other], masksEnabled: true).isEmpty)
        XCTAssertEqual(state.activeRegions, [display, window])
        XCTAssertEqual(state.windowAnchors[window.id], window.windowAnchor)
        XCTAssertEqual(state.windowAnchors.count, 1)
        XCTAssertEqual(state.lastKnownFrame(for: window.id), frame)
        XCTAssertTrue(state.configure([window, display, other], masksEnabled: false).isEmpty)
        XCTAssertTrue(state.activeRegions.isEmpty && state.windowAnchors.isEmpty)
        XCTAssertEqual(state.lastKnownFrame(for: window.id), frame)

        window.windowAnchor = makeWindowAnchor(windowID: 44)
        XCTAssertTrue(state.configure([window, display, other], masksEnabled: false).isEmpty)
        XCTAssertNil(state.lastKnownFrame(for: window.id))
        state.remember(frame, for: window.id)
        XCTAssertNil(state.lastKnownFrame(for: window.id))
        XCTAssertEqual(state.configure([window], masksEnabled: true), [display.id, other.id])
        state.remember(frame, for: window.id)
        window.windowAnchor?.processID = 73
        XCTAssertTrue(state.configure([window], masksEnabled: true).isEmpty)
        XCTAssertNil(state.lastKnownFrame(for: window.id))
        state.remember(frame, for: window.id)
        XCTAssertEqual(state.configure([], masksEnabled: true), [window.id])
        XCTAssertNil(state.lastKnownFrame(for: window.id))
    }

    func testFreePlanRejectsEleventhDisplayMaskButKeepsExistingMasks() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("BlurFollowTests-\(UUID().uuidString)", isDirectory: true)
        let url = directory.appendingPathComponent("Masks.json")
        defer { try? FileManager.default.removeItem(at: directory) }

        let store = MaskStore(storageURL: url)
        for index in 0..<MaskAccessPolicy.freeDisplayMaskLimit {
            XCTAssertNotNil(store.add(
                makeDisplayRegion(index: index, isEnabled: index.isMultiple(of: 2)),
                hasUnlimitedAccess: false
            ))
        }

        XCTAssertNil(store.add(
            makeDisplayRegion(index: MaskAccessPolicy.freeDisplayMaskLimit),
            hasUnlimitedAccess: false
        ))
        XCTAssertEqual(store.regions.count, MaskAccessPolicy.freeDisplayMaskLimit)
        XCTAssertEqual(
            MaskStore(storageURL: url).regions.count,
            MaskAccessPolicy.freeDisplayMaskLimit
        )
    }

    func testDeletingAMaskReopensAFreeSlot() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("BlurFollowTests-\(UUID().uuidString)", isDirectory: true)
        let url = directory.appendingPathComponent("Masks.json")
        defer { try? FileManager.default.removeItem(at: directory) }

        let store = MaskStore(storageURL: url)
        var firstID: UUID?
        for index in 0..<MaskAccessPolicy.freeDisplayMaskLimit {
            let added = try XCTUnwrap(store.add(
                makeDisplayRegion(index: index),
                hasUnlimitedAccess: false
            ))
            firstID = firstID ?? added.id
        }

        store.remove(id: try XCTUnwrap(firstID))
        XCTAssertNotNil(store.add(makeDisplayRegion(index: 999), hasUnlimitedAccess: false))
        XCTAssertEqual(store.regions.count, MaskAccessPolicy.freeDisplayMaskLimit)
    }

    func testUnlimitedAccessCanAddBeyondFreeLimitAndReloadAllMasks() {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("BlurFollowTests-\(UUID().uuidString)", isDirectory: true)
        let url = directory.appendingPathComponent("Masks.json")
        defer { try? FileManager.default.removeItem(at: directory) }

        let store = MaskStore(storageURL: url)
        let expectedCount = MaskAccessPolicy.freeDisplayMaskLimit + 3
        for index in 0..<expectedCount {
            XCTAssertNotNil(store.add(
                makeDisplayRegion(index: index),
                hasUnlimitedAccess: true
            ))
        }

        XCTAssertEqual(store.regions.count, expectedCount)
        let restored = MaskStore(storageURL: url)
        XCTAssertEqual(restored.regions.count, expectedCount)
        XCTAssertFalse(MaskAccessPolicy.canCreate(
            kind: .displayMask,
            usage: restored.planUsage,
            hasUnlimitedAccess: false
        ))
        XCTAssertEqual(
            restored.regions.count,
            expectedCount,
            "Existing masks must never be removed by the plan boundary."
        )
    }

    func testFreePlanUsesIndependentDisplayWindowAndTextRuleSlots() {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("BlurFollowTests-\(UUID().uuidString)", isDirectory: true)
        let url = directory.appendingPathComponent("Masks.json")
        defer { try? FileManager.default.removeItem(at: directory) }

        let store = MaskStore(storageURL: url)
        for index in 0..<MaskAccessPolicy.freeDisplayMaskLimit {
            XCTAssertNotNil(store.add(
                makeDisplayRegion(index: index),
                hasUnlimitedAccess: false
            ))
        }

        // Filling Display Masks does not consume Window Mask or text-following slots.
        for index in 0..<MaskAccessPolicy.freeWindowMaskLimit {
            XCTAssertNotNil(store.add(
                makeWindowRegion(index: index),
                hasUnlimitedAccess: false
            ))
        }
        for index in 0..<MaskAccessPolicy.freeTextFollowRuleLimit {
            XCTAssertNotNil(store.addTextRule(
                makeTextRule(index: index, isEnabled: !index.isMultiple(of: 2)),
                hasUnlimitedAccess: false
            ))
        }

        XCTAssertEqual(store.planUsage, MaskPlanUsage(
            displayMaskCount: 10,
            windowMaskCount: 5,
            textFollowRuleCount: 2
        ))
        XCTAssertNil(store.add(makeDisplayRegion(index: 100), hasUnlimitedAccess: false))
        XCTAssertNil(store.add(makeWindowRegion(index: 100), hasUnlimitedAccess: false))
        XCTAssertNil(store.addTextRule(makeTextRule(index: 100), hasUnlimitedAccess: false))

        let restored = MaskStore(storageURL: url)
        XCTAssertEqual(restored.planUsage, store.planUsage)
        XCTAssertEqual(restored.regions.count, 15)
        XCTAssertEqual(restored.textRules.count, 2)
    }

    func testDeletingTextRuleReopensExactlyOneFreeRuleSlot() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("BlurFollowTests-\(UUID().uuidString)", isDirectory: true)
        let url = directory.appendingPathComponent("Masks.json")
        defer { try? FileManager.default.removeItem(at: directory) }

        let store = MaskStore(storageURL: url)
        let first = try XCTUnwrap(store.addTextRule(
            makeTextRule(index: 0),
            hasUnlimitedAccess: false
        ))
        XCTAssertNotNil(store.addTextRule(makeTextRule(index: 1), hasUnlimitedAccess: false))
        XCTAssertNil(store.addTextRule(makeTextRule(index: 2), hasUnlimitedAccess: false))

        store.removeTextRule(id: first.id)
        XCTAssertNotNil(store.addTextRule(makeTextRule(index: 2), hasUnlimitedAccess: false))
        XCTAssertEqual(store.textRules.count, MaskAccessPolicy.freeTextFollowRuleLimit)
    }

    func testExistingItemsAboveEveryFreeLimitSurviveEntitlementLossAndReload() {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("BlurFollowTests-\(UUID().uuidString)", isDirectory: true)
        let url = directory.appendingPathComponent("Masks.json")
        defer { try? FileManager.default.removeItem(at: directory) }

        let store = MaskStore(storageURL: url)
        for index in 0...MaskAccessPolicy.freeDisplayMaskLimit {
            XCTAssertNotNil(store.add(makeDisplayRegion(index: index), hasUnlimitedAccess: true))
        }
        for index in 0...MaskAccessPolicy.freeWindowMaskLimit {
            XCTAssertNotNil(store.add(makeWindowRegion(index: index), hasUnlimitedAccess: true))
        }
        for index in 0...MaskAccessPolicy.freeTextFollowRuleLimit {
            XCTAssertNotNil(store.addTextRule(makeTextRule(index: index), hasUnlimitedAccess: true))
        }

        let expectedUsage = MaskPlanUsage(
            displayMaskCount: MaskAccessPolicy.freeDisplayMaskLimit + 1,
            windowMaskCount: MaskAccessPolicy.freeWindowMaskLimit + 1,
            textFollowRuleCount: MaskAccessPolicy.freeTextFollowRuleLimit + 1
        )
        let restored = MaskStore(storageURL: url)
        XCTAssertEqual(restored.planUsage, expectedUsage)
        XCTAssertNil(restored.add(makeDisplayRegion(index: 200), hasUnlimitedAccess: false))
        XCTAssertNil(restored.add(makeWindowRegion(index: 200), hasUnlimitedAccess: false))
        XCTAssertNil(restored.addTextRule(makeTextRule(index: 200), hasUnlimitedAccess: false))
        XCTAssertEqual(restored.planUsage, expectedUsage)
    }

    func testTextRulePersistsMatcherAndMosaicAppearance() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("BlurFollowTests-\(UUID().uuidString)", isDirectory: true)
        let url = directory.appendingPathComponent("Masks.json")
        defer { try? FileManager.default.removeItem(at: directory) }

        let store = MaskStore(storageURL: url)
        let rule = TextFollowRule(
            name: "Invoice number",
            matchMode: .regex,
            pattern: #"INV-\d{4}"#,
            windowAnchor: makeWindowAnchor(windowID: 77),
            strength: 0.42,
            granularity: 0.63,
            tint: .warm,
            borderEnabled: false,
            cornerRadius: 11,
            padding: 9,
            isEnabled: false,
            createdAt: Date(timeIntervalSinceReferenceDate: 12_345)
        )
        XCTAssertNotNil(store.addTextRule(rule, hasUnlimitedAccess: false))

        let restored = try XCTUnwrap(MaskStore(storageURL: url).textRules.first)
        XCTAssertEqual(restored, rule)
        XCTAssertTrue(try restored.makeMatcher().matches("Invoice INV-2048"))
    }

    func testContainsTextRulePersistsAndReloadsMatcher() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("BlurFollowTests-\(UUID().uuidString)", isDirectory: true)
        let url = directory.appendingPathComponent("Masks.json")
        defer { try? FileManager.default.removeItem(at: directory) }

        let store = MaskStore(storageURL: url)
        let rule = TextFollowRule(
            name: "Embedded label",
            matchMode: .contains,
            pattern: "test",
            windowAnchor: makeWindowAnchor(windowID: 78),
            createdAt: Date(timeIntervalSinceReferenceDate: 12_346)
        )
        XCTAssertNotNil(store.addTextRule(rule, hasUnlimitedAccess: false))

        let restored = try XCTUnwrap(MaskStore(storageURL: url).textRules.first)
        XCTAssertEqual(restored, rule)
        XCTAssertTrue(try restored.makeMatcher().matches("Speed test"))
        XCTAssertFalse(try restored.makeMatcher().matches("Speed Test"))
    }

    func testTextFollowSafetyCoverDefaultsOnPersistsAndMigratesSafely() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("BlurFollowTests-\(UUID().uuidString)", isDirectory: true)
        let url = directory.appendingPathComponent("Masks.json")
        defer { try? FileManager.default.removeItem(at: directory) }

        let store = MaskStore(storageURL: url)
        XCTAssertTrue(store.textFollowSafetyCoverEnabled)

        store.textFollowSafetyCoverEnabled = false
        XCTAssertFalse(MaskStore(storageURL: url).textFollowSafetyCoverEnabled)
        store.removeAll()
        XCTAssertFalse(
            MaskStore(storageURL: url).textFollowSafetyCoverEnabled,
            "Delete All removes masks and rules, but must preserve this global preference."
        )

        var legacy = try XCTUnwrap(
            JSONSerialization.jsonObject(with: store.exportData()) as? [String: Any]
        )
        legacy.removeValue(forKey: "textFollowSafetyCoverEnabled")
        try JSONSerialization.data(withJSONObject: legacy, options: [.sortedKeys])
            .write(to: url, options: .atomic)

        let migrated = MaskStore(storageURL: url)
        XCTAssertNil(migrated.recoveryIssue)
        XCTAssertTrue(migrated.textFollowSafetyCoverEnabled)
        let migratedJSON = try XCTUnwrap(
            JSONSerialization.jsonObject(with: migrated.exportData()) as? [String: Any]
        )
        XCTAssertEqual(migratedJSON["textFollowSafetyCoverEnabled"] as? Bool, true)
    }

    func testLegacySnapshotWithoutTextRulesMigratesToAnEmptyRuleList() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("BlurFollowTests-\(UUID().uuidString)", isDirectory: true)
        let url = directory.appendingPathComponent("Masks.json")
        defer { try? FileManager.default.removeItem(at: directory) }

        let store = MaskStore(storageURL: url)
        XCTAssertNotNil(store.add(makeDisplayRegion(index: 0), hasUnlimitedAccess: true))
        var legacy = try XCTUnwrap(
            JSONSerialization.jsonObject(with: store.exportData()) as? [String: Any]
        )
        legacy.removeValue(forKey: "textRules")
        try JSONSerialization.data(withJSONObject: legacy, options: [.sortedKeys])
            .write(to: url, options: .atomic)

        let restored = MaskStore(storageURL: url)
        XCTAssertNil(restored.recoveryIssue)
        XCTAssertEqual(restored.regions.count, 1)
        XCTAssertTrue(restored.textRules.isEmpty)

        let migrated = try XCTUnwrap(
            JSONSerialization.jsonObject(with: restored.exportData()) as? [String: Any]
        )
        XCTAssertNotNil(migrated["textRules"])
    }

    func testRejectsInvalidTextRulePatternsAnchorsAndNonFiniteAppearance() {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("BlurFollowTests-\(UUID().uuidString)", isDirectory: true)
        let url = directory.appendingPathComponent("Masks.json")
        defer { try? FileManager.default.removeItem(at: directory) }

        let store = MaskStore(storageURL: url)
        XCTAssertNil(store.addTextRule(
            makeTextRule(index: 0, mode: .regex, pattern: "[unterminated"),
            hasUnlimitedAccess: false
        ))
        XCTAssertNil(store.addTextRule(
            makeTextRule(
                index: 1,
                pattern: String(repeating: "x", count: TextFollowRule.maximumPatternLength + 1)
            ),
            hasUnlimitedAccess: false
        ))

        var nonFinite = makeTextRule(index: 2)
        nonFinite.strength = .nan
        XCTAssertNil(store.addTextRule(nonFinite, hasUnlimitedAccess: false))

        var invalidPadding = makeTextRule(index: 3)
        invalidPadding.padding = TextFollowRule.maximumPadding + 1
        XCTAssertNil(store.addTextRule(invalidPadding, hasUnlimitedAccess: false))

        var invalidAnchor = makeTextRule(index: 4)
        invalidAnchor.windowAnchor.windowID = 0
        XCTAssertNil(store.addTextRule(invalidAnchor, hasUnlimitedAccess: false))
        XCTAssertTrue(store.textRules.isEmpty)
    }

    func testSliderEditsUseCurrentValuesAndPublishOnlyTheChangedDefinition() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("Masks.json")
        let store = MaskStore(storageURL: url)
        let first = try XCTUnwrap(store.add(makeDisplayRegion(index: 0), hasUnlimitedAccess: true))
        var target = try XCTUnwrap(store.add(makeWindowRegion(index: 1), hasUnlimitedAccess: true))
        var rule = try XCTUnwrap(store.addTextRule(makeTextRule(index: 2), hasUnlimitedAccess: true))
        let saved = try Data(contentsOf: url)
        var maskChanges = 0
        var ruleChanges = 0
        let masks = store.$regions.dropFirst().sink { _ in maskChanges += 1 }
        let rules = store.$textRules.dropFirst().sink { _ in ruleChanges += 1 }
        defer { masks.cancel(); rules.cancel() }

        target.strength = 0.34
        target.granularity = 0.56
        rule.strength = 0.24
        rule.granularity = 0.46
        rule.padding = 23
        rule.cornerRadius = 13
        for _ in 0..<2 {
            store.updateLive(\.strength, for: target.id, to: target.strength)
            store.updateLive(\.granularity, for: target.id, to: target.granularity)
            store.updateTextRuleLive(\.strength, for: rule.id, to: rule.strength)
            store.updateTextRuleLive(\.granularity, for: rule.id, to: rule.granularity)
            store.updateTextRuleLive(\.padding, for: rule.id, to: rule.padding)
            store.updateTextRuleLive(\.cornerRadius, for: rule.id, to: rule.cornerRadius)
        }
        store.updateLive(\.strength, for: rule.id, to: 0.91)
        store.updateTextRuleLive(\.padding, for: target.id, to: 15)
        store.updateTextRuleLive(\.padding, for: rule.id, to: .infinity)
        store.updateLive(\.strength, for: target.id, to: .nan)

        XCTAssertEqual(maskChanges, 2)
        XCTAssertEqual(ruleChanges, 4)
        XCTAssertEqual(store.regions, [first, target])
        XCTAssertEqual(store.textRules, [rule])
        XCTAssertNotNil(store.recoveryIssue)
        XCTAssertEqual(try Data(contentsOf: url), saved)
        store.flushPersistence()
        XCTAssertEqual(try Data(contentsOf: url), try store.exportData())
    }

    func testSliderBindingsCannotRecreateDeletedMasksOrChangeTheirNeighbors() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("Masks.json")
        let store = MaskStore(storageURL: url)
        let first = try XCTUnwrap(store.add(makeDisplayRegion(index: 0), hasUnlimitedAccess: true))
        let last = try XCTUnwrap(store.add(makeWindowRegion(index: 1), hasUnlimitedAccess: true))
        let rule = try XCTUnwrap(store.addTextRule(makeTextRule(index: 0), hasUnlimitedAccess: true))
        store.updateLive(\.strength, for: first.id, to: 0.5)
        store.remove(id: first.id)
        store.removeTextRule(id: rule.id)
        let saved = try Data(contentsOf: url)
        store.updateLive(\.strength, for: first.id, to: 0.4)
        store.updateTextRuleLive(\.cornerRadius, for: rule.id, to: 12)
        store.flushPersistence()
        XCTAssertEqual(store.regions, [last])
        XCTAssertTrue(store.textRules.isEmpty)
        XCTAssertEqual(store.planUsage, MaskPlanUsage(windowMaskCount: 1))
        XCTAssertEqual(try Data(contentsOf: url), saved)
    }

    func testLiveTextEditsStillRejectInvalidChanges() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = MaskStore(storageURL: directory.appendingPathComponent("Masks.json"))
        let literal = try XCTUnwrap(store.addTextRule(
            makeTextRule(index: 1, mode: .exact, pattern: "["), hasUnlimitedAccess: false
        ))
        var rule = literal
        rule.matchMode = .regex
        store.updateTextRuleLive(rule)
        XCTAssertEqual(store.textRules, [literal])

        rule.pattern = "[A-Z]+"
        store.updateTextRuleLive(rule)
        for index in 0..<1_000 {
            rule.strength = Double(index) / 1_000
            store.updateTextRuleLive(rule)
        }
        XCTAssertEqual(store.textRules, [rule])
        var bad = rule
        bad.pattern = "["
        store.updateTextRuleLive(bad)
        bad = rule
        bad.windowAnchor.windowID = 0
        store.updateTextRuleLive(bad)
        bad = rule
        bad.padding = .nan
        store.updateTextRuleLive(bad)
        XCTAssertEqual(store.textRules, [rule])

        // Canonical string equality must not bypass the UTF-8 pattern limit.
        rule.matchMode = .exact
        rule.pattern = String(repeating: "é", count: 180)
        store.updateTextRuleLive(rule)
        bad = rule
        bad.pattern = String(repeating: "e\u{301}", count: 180)
        bad.strength = 0.1
        XCTAssertEqual(rule.pattern, bad.pattern)
        XCTAssertGreaterThan(bad.pattern.utf8.count, TextFollowRule.maximumPatternLength)
        store.updateTextRuleLive(bad)
        XCTAssertEqual(store.textRules.first?.strength, rule.strength)
        store.flushPersistence()
        XCTAssertEqual(try store.exportData(), try Data(contentsOf: directory.appendingPathComponent("Masks.json")))
    }

    func testLiveEditsExtendTheSameDeadlineAndFlushAfterAnImmediateWrite() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("Masks.json")
        let store = MaskStore(storageURL: url)
        var region = try XCTUnwrap(store.add(makeDisplayRegion(index: 1), hasUnlimitedAccess: false))
        region.strength = 0.2
        store.updateLive(region)
        store.masksEnabled = false
        XCTAssertEqual(try Data(contentsOf: url), try store.exportData())

        region.strength = 0.4
        store.updateLive(region)
        try await Task.sleep(for: .milliseconds(40))
        // If the scheduler suspended the test, the first edit may already be on disk.
        let previous = try Data(contentsOf: url)
        region.strength = 0.7
        store.updateLive(region)
        let expected = try store.exportData()
        XCTAssertNotEqual(previous, expected)
        XCTAssertEqual(try Data(contentsOf: url), previous)

        // Allow a busy runner to deliver the scheduled write later than the deadline.
        for _ in 0..<100 {
            if try Data(contentsOf: url) == expected { break }
            try await Task.sleep(for: .milliseconds(30))
        }
        XCTAssertEqual(try Data(contentsOf: url), expected)
        XCTAssertEqual(try Data(contentsOf: url.appendingPathExtension("backup")), previous)
        XCTAssertNil(store.recoveryIssue)
    }

    func testEquivalentUnicodeSpellingsStillUpdateRegexBytesOnDisk() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("BlurFollowTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("Masks.json")
        let store = MaskStore(storageURL: url)
        let combined = "が"
        let decomposed = "か\u{3099}"
        XCTAssertEqual(combined, decomposed)

        var rule = try XCTUnwrap(store.addTextRule(
            makeTextRule(index: 0, mode: .regex, pattern: combined),
            hasUnlimitedAccess: true
        ))
        rule.pattern = decomposed
        store.updateTextRuleLive(rule)
        XCTAssertEqual(Array(try XCTUnwrap(store.textRules.first).pattern.utf8), Array(decomposed.utf8))
        store.flushPersistence()
        let restored = try XCTUnwrap(MaskStore(storageURL: url).textRules.first)
        XCTAssertEqual(Array(restored.pattern.utf8), Array(decomposed.utf8))
        XCTAssertTrue(try restored.makeMatcher().matches(decomposed))
        XCTAssertFalse(try restored.makeMatcher().matches(combined))

        rule.pattern = combined
        store.updateTextRule(rule)
        XCTAssertEqual(Array(try XCTUnwrap(MaskStore(storageURL: url).textRules.first).pattern.utf8),
                       Array(combined.utf8))
    }

    func testLiveTextRuleUpdatePublishesNewestValueAndCoalescesPersistence() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("BlurFollowTests-\(UUID().uuidString)", isDirectory: true)
        let url = directory.appendingPathComponent("Masks.json")
        defer { try? FileManager.default.removeItem(at: directory) }

        let store = MaskStore(storageURL: url)
        var rule = try XCTUnwrap(store.addTextRule(
            makeTextRule(index: 0),
            hasUnlimitedAccess: true
        ))
        let originalStrength = rule.strength

        rule.strength = 0.3
        store.updateTextRuleLive(rule)
        rule.strength = 0.9
        store.updateTextRuleLive(rule)

        XCTAssertEqual(store.textRules.first?.strength, 0.9)
        XCTAssertEqual(MaskStore(storageURL: url).textRules.first?.strength, originalStrength)

        store.flushPersistence()
        XCTAssertEqual(MaskStore(storageURL: url).textRules.first?.strength, 0.9)
    }

    func testLiveUpdatePersistsOnlyNewestValueWhenFlushed() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("BlurFollowTests-\(UUID().uuidString)", isDirectory: true)
        let url = directory.appendingPathComponent("Masks.json")
        defer { try? FileManager.default.removeItem(at: directory) }

        let store = MaskStore(storageURL: url)
        var region = try XCTUnwrap(store.add(MaskRegion(
            name: "Live strength",
            mode: .display,
            normalizedRect: UnitRect(x: 0.1, y: 0.1, width: 0.2, height: 0.2)
        ), hasUnlimitedAccess: true))
        let originalStrength = region.strength

        region.strength = 0.3
        store.updateLive(region)
        region.strength = 0.9
        store.updateLive(region)

        // Live changes are visible immediately, but the pre-edit snapshot remains on disk until
        // the coalesced write is flushed.
        XCTAssertEqual(store.regions.first?.strength, 0.9)
        XCTAssertEqual(MaskStore(storageURL: url).regions.first?.strength, originalStrength)

        store.flushPersistence()
        XCTAssertEqual(MaskStore(storageURL: url).regions.first?.strength, 0.9)
    }

    func testImmediateMutationFlushesPendingLiveValueInSameSnapshot() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("BlurFollowTests-\(UUID().uuidString)", isDirectory: true)
        let url = directory.appendingPathComponent("Masks.json")
        defer { try? FileManager.default.removeItem(at: directory) }

        let store = MaskStore(storageURL: url)
        var region = try XCTUnwrap(store.add(MaskRegion(
            name: "Live then toggle",
            mode: .display,
            normalizedRect: UnitRect(x: 0.1, y: 0.1, width: 0.2, height: 0.2)
        ), hasUnlimitedAccess: true))
        region.strength = 0.42
        store.updateLive(region)

        // A discrete setting remains an immediate write and includes the pending live edit.
        store.masksEnabled = false

        let restored = MaskStore(storageURL: url)
        XCTAssertEqual(restored.regions.first?.strength, 0.42)
        XCTAssertFalse(restored.masksEnabled)
    }

    func testPersistsAndReloadsMasks() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("BlurFollowTests-\(UUID().uuidString)", isDirectory: true)
        let url = directory.appendingPathComponent("Masks.json")
        defer { try? FileManager.default.removeItem(at: directory) }

        let original = MaskStore(storageURL: url)
        original.coverLastPositionEnabled = false
        original.add(MaskRegion(
            name: "Customer email",
            mode: .display,
            normalizedRect: UnitRect(x: 0.1, y: 0.2, width: 0.3, height: 0.1),
            displayIdentifier: "display-1",
            style: .redact
        ), hasUnlimitedAccess: true)

        let restored = MaskStore(storageURL: url)
        XCTAssertEqual(restored.regions.count, 1)
        XCTAssertEqual(restored.regions.first?.name, "Customer email")
        XCTAssertEqual(restored.regions.first?.style, .redact)
        XCTAssertFalse(restored.coverLastPositionEnabled)
    }

    func testPersistsAndReloadsAppearanceControls() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("BlurFollowTests-\(UUID().uuidString)", isDirectory: true)
        let url = directory.appendingPathComponent("Masks.json")
        defer { try? FileManager.default.removeItem(at: directory) }

        let original = MaskStore(storageURL: url)
        original.textFollowSafetyCoverEnabled = false
        original.add(MaskRegion(
            name: "Custom appearance",
            mode: .display,
            normalizedRect: UnitRect(x: 0.1, y: 0.2, width: 0.3, height: 0.1),
            strength: 0.42,
            granularity: 0.27,
            tint: .warm,
            borderEnabled: false
        ), hasUnlimitedAccess: true)

        let restored = try XCTUnwrap(MaskStore(storageURL: url).regions.first)
        XCTAssertEqual(restored.strength, 0.42, accuracy: 0.000_001)
        XCTAssertEqual(restored.granularity, 0.27, accuracy: 0.000_001)
        XCTAssertEqual(restored.tint, .warm)
        XCTAssertFalse(restored.borderEnabled)
    }

    func testLegacySnapshotUsesStrengthAndExistingAppearanceAsDefaults() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("BlurFollowTests-\(UUID().uuidString)", isDirectory: true)
        let url = directory.appendingPathComponent("Masks.json")
        defer { try? FileManager.default.removeItem(at: directory) }

        let store = MaskStore(storageURL: url)
        store.add(MaskRegion(
            name: "Legacy appearance",
            mode: .display,
            normalizedRect: UnitRect(x: 0.1, y: 0.2, width: 0.3, height: 0.1),
            strength: 0.37,
            granularity: 0.91,
            tint: .warm,
            borderEnabled: false
        ), hasUnlimitedAccess: true)

        var root = try XCTUnwrap(
            JSONSerialization.jsonObject(with: store.exportData()) as? [String: Any]
        )
        var regions = try XCTUnwrap(root["regions"] as? [[String: Any]])
        regions[0].removeValue(forKey: "granularity")
        regions[0].removeValue(forKey: "tint")
        regions[0].removeValue(forKey: "borderEnabled")
        root["regions"] = regions
        try JSONSerialization.data(withJSONObject: root, options: [.sortedKeys])
            .write(to: url, options: .atomic)

        let restoredStore = MaskStore(storageURL: url)
        let restored = try XCTUnwrap(restoredStore.regions.first)
        XCTAssertNil(restoredStore.recoveryIssue)
        XCTAssertEqual(restored.granularity, 0.37, accuracy: 0.000_001)
        XCTAssertEqual(restored.tint, .cool)
        XCTAssertTrue(restored.borderEnabled)
    }

    func testInvalidMaskCannotReachObserversOrConsumeTheFreeSlot() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("Masks.json")
        let store = MaskStore(storageURL: url)
        var changes = 0
        let observer = store.$regions.dropFirst().sink { _ in changes += 1 }
        defer { observer.cancel() }

        var mask = makeWindowRegion(index: 1)
        let valid = mask
        mask.windowAnchor = nil
        XCTAssertNil(store.add(mask, hasUnlimitedAccess: false))
        mask = valid
        mask.windowAnchor?.initialFrame.width = -800
        XCTAssertNil(store.add(mask, hasUnlimitedAccess: true))
        var dormant = makeDisplayRegion(index: 2)
        dormant.windowAnchor = makeWindowAnchor(windowID: 42)
        dormant.windowAnchor?.initialFrame.x = .nan
        XCTAssertNil(store.add(dormant, hasUnlimitedAccess: true))
        XCTAssertTrue(store.regions.isEmpty)
        XCTAssertNotNil(store.recoveryIssue)
        XCTAssertEqual(changes, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        XCTAssertNotNil(store.add(valid, hasUnlimitedAccess: false))
        XCTAssertEqual(changes, 1)
        XCTAssertNotNil(store.recoveryIssue)
        store.acknowledgeRecoveryIssue()
        XCTAssertNil(store.recoveryIssue)
        XCTAssertEqual(MaskStore(storageURL: url).regions.first?.windowAnchor, valid.windowAnchor)
    }

    func testInvalidLiveEditPreservesPendingValidValueAndRequiresReviewImmediately() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("Masks.json")
        let store = MaskStore(storageURL: url)
        var mask = try XCTUnwrap(store.add(makeWindowRegion(index: 1), hasUnlimitedAccess: true))
        let original = try Data(contentsOf: url)
        mask.strength = 0.35
        store.updateLive(mask)
        var changes = 0
        let observer = store.$regions.dropFirst().sink { _ in changes += 1 }
        defer { observer.cancel() }
        var bad = mask
        bad.strength = .nan
        store.updateLive(bad)
        XCTAssertNotNil(store.recoveryIssue)
        bad = mask
        bad.windowAnchor?.windowID = 0
        store.update(bad)
        bad = mask
        bad.normalizedRect.x = .infinity
        store.updateLive(bad)
        bad = mask
        bad.normalizedRect.width = -0.1
        store.update(bad)
        XCTAssertEqual(changes, 0)
        XCTAssertEqual(store.regions, [mask])
        XCTAssertEqual(try Data(contentsOf: url), original)
        store.flushPersistence()
        XCTAssertEqual(MaskStore(storageURL: url).regions.first?.strength, mask.strength)
        XCTAssertEqual(try Data(contentsOf: url.appendingPathExtension("backup")), original)
        XCTAssertNotNil(store.recoveryIssue)
        store.acknowledgeRecoveryIssue()
        XCTAssertNil(store.recoveryIssue)
    }

    func testInvalidEditDoesNotReplaceAnExistingRecoveryExplanation() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("Masks.json")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let bytes = Data("unreadable".utf8)
        try bytes.write(to: url)
        let store = MaskStore(storageURL: url)
        let issue = try XCTUnwrap(store.recoveryIssue)
        var mask = makeDisplayRegion(index: 1)
        mask.cornerRadius = 41
        XCTAssertNil(store.add(mask, hasUnlimitedAccess: true))
        XCTAssertEqual(store.recoveryIssue, issue)
        XCTAssertEqual(try Data(contentsOf: url), bytes)
    }

    func testRejectsOutOfRangeGranularity() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("BlurFollowTests-\(UUID().uuidString)", isDirectory: true)
        let url = directory.appendingPathComponent("Masks.json")
        defer { try? FileManager.default.removeItem(at: directory) }

        let store = MaskStore(storageURL: url)
        var region = try XCTUnwrap(store.add(MaskRegion(
            name: "Invalid granularity",
            mode: .display,
            normalizedRect: UnitRect(x: 0.1, y: 0.2, width: 0.3, height: 0.1)
        ), hasUnlimitedAccess: true))
        let original = try store.exportData()
        region.granularity = 1.01
        store.update(region)

        XCTAssertEqual(try store.exportData(), original)
        XCTAssertNotNil(store.recoveryIssue)
    }

    func testExportContainsNoCapturedPixels() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("BlurFollowTests-\(UUID().uuidString)", isDirectory: true)
        let url = directory.appendingPathComponent("Masks.json")
        defer { try? FileManager.default.removeItem(at: directory) }

        let store = MaskStore(storageURL: url)
        store.add(MaskRegion(
            name: "API key",
            mode: .display,
            normalizedRect: UnitRect(x: 0, y: 0, width: 0.2, height: 0.1),
            style: .redact
        ), hasUnlimitedAccess: true)

        let exported = try store.exportData()
        let text = String(decoding: exported, as: UTF8.self)
        XCTAssertTrue(text.contains("API key"))
        XCTAssertFalse(text.localizedCaseInsensitiveContains("pixelBuffer"))
        XCTAssertFalse(text.localizedCaseInsensitiveContains("imageData"))
    }

    func testSetEnabledChangesOnlyRequestedMaskAndPersists() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("BlurFollowTests-\(UUID().uuidString)", isDirectory: true)
        let url = directory.appendingPathComponent("Masks.json")
        defer { try? FileManager.default.removeItem(at: directory) }

        let displayMask = MaskRegion(
            name: "Display details",
            mode: .display,
            normalizedRect: UnitRect(x: 0.1, y: 0.1, width: 0.2, height: 0.2)
        )
        let windowMask = MaskRegion(
            name: "Window details",
            mode: .window,
            normalizedRect: UnitRect(x: 0.2, y: 0.2, width: 0.2, height: 0.2),
            windowAnchor: WindowAnchor(
                windowID: 42,
                bundleIdentifier: "com.example.window",
                applicationName: "Example",
                windowTitle: "Example Window",
                initialFrame: CodableRect(CGRect(x: 100, y: 100, width: 800, height: 600)),
                processID: 42
            ),
            isEnabled: false
        )
        let store = MaskStore(storageURL: url)
        store.add(displayMask, hasUnlimitedAccess: true)
        store.add(windowMask, hasUnlimitedAccess: true)

        store.setEnabled(false, for: displayMask.id)
        XCTAssertFalse(store.regions.first(where: { $0.id == displayMask.id })?.isEnabled ?? true)
        XCTAssertFalse(store.regions.first(where: { $0.id == windowMask.id })?.isEnabled ?? true)
        XCTAssertTrue(store.masksEnabled)

        store.setEnabled(true, for: windowMask.id)
        XCTAssertFalse(store.regions.first(where: { $0.id == displayMask.id })?.isEnabled ?? true)
        XCTAssertTrue(store.regions.first(where: { $0.id == windowMask.id })?.isEnabled ?? false)
        XCTAssertTrue(store.masksEnabled)

        let restored = MaskStore(storageURL: url)
        XCTAssertFalse(restored.regions.first(where: { $0.id == displayMask.id })?.isEnabled ?? true)
        XCTAssertTrue(restored.regions.first(where: { $0.id == windowMask.id })?.isEnabled ?? false)
        XCTAssertTrue(restored.masksEnabled)
    }

    func testSetEnabledFlushesPendingLiveEditInSameSnapshot() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("BlurFollowTests-\(UUID().uuidString)", isDirectory: true)
        let url = directory.appendingPathComponent("Masks.json")
        defer { try? FileManager.default.removeItem(at: directory) }

        let store = MaskStore(storageURL: url)
        var region = try XCTUnwrap(store.add(MaskRegion(
            name: "Toolbar mask",
            mode: .display,
            normalizedRect: UnitRect(x: 0.1, y: 0.1, width: 0.2, height: 0.2)
        ), hasUnlimitedAccess: true))
        region.strength = 0.37
        store.updateLive(region)

        store.setEnabled(false, for: region.id)

        let restored = MaskStore(storageURL: url)
        XCTAssertEqual(restored.regions.first?.strength, 0.37)
        XCTAssertFalse(restored.regions.first?.isEnabled ?? true)
    }

    func testIndividualDeletionCannotRestoreRemovedMasksOrTextRules() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("Masks.json")
        let backup = url.appendingPathExtension("backup")
        let store = MaskStore(storageURL: url)
        let keep = try XCTUnwrap(store.add(makeDisplayRegion(index: 1), hasUnlimitedAccess: true))
        let window = try XCTUnwrap(store.add(makeWindowRegion(index: 2), hasUnlimitedAccess: true))
        let rule = try XCTUnwrap(store.addTextRule(makeTextRule(index: 3), hasUnlimitedAccess: true))
        store.remove(id: window.id)
        let firstBackup = MaskStore(storageURL: backup)
        XCTAssertEqual(firstBackup.regions.map(\.id), [keep.id])
        XCTAssertEqual(firstBackup.textRules.map(\.id), [rule.id])

        store.removeTextRule(id: rule.id)
        for path in [url, backup] {
            let attributes = try FileManager.default.attributesOfItem(atPath: path.path)
            XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)
            let saved = try Data(contentsOf: path)
            XCTAssertNil(saved.range(of: Data(rule.pattern.utf8)))
            XCTAssertNil(saved.range(of: Data(try XCTUnwrap(window.windowAnchor).windowTitle.utf8)))
        }

        try Data("damaged".utf8).write(to: url)
        let restored = MaskStore(storageURL: url)
        XCTAssertEqual(restored.regions.map(\.id), [keep.id])
        XCTAssertTrue(restored.textRules.isEmpty)
        XCTAssertNotNil(restored.recoveryIssue)
        restored.acknowledgeRecoveryIssue()
        XCTAssertNil(restored.recoveryIssue)
        restored.remove(id: keep.id)
        XCTAssertFalse(FileManager.default.fileExists(atPath: backup.path))
        XCTAssertTrue(MaskStore(storageURL: url).regions.isEmpty)
    }

    func testMissingPrimaryAlsoRequiresReviewUnlessBothFilesAreAbsent() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("Masks.json")
        let backup = url.appendingPathExtension("backup")
        let store = MaskStore(storageURL: url)
        XCTAssertNil(store.recoveryIssue)
        let mask = try XCTUnwrap(store.add(makeDisplayRegion(index: 1), hasUnlimitedAccess: true))
        store.masksEnabled.toggle()
        try FileManager.default.removeItem(at: url)
        let restored = MaskStore(storageURL: url)
        XCTAssertEqual(restored.regions.map(\.id), [mask.id])
        XCTAssertNotNil(restored.recoveryIssue)
        try Data("broken".utf8).write(to: backup)
        let paused = MaskStore(storageURL: url)
        XCTAssertNotNil(paused.recoveryIssue)
        XCTAssertFalse(paused.masksEnabled)
        XCTAssertTrue(paused.textFollowSafetyCoverEnabled)
    }

    func testLegacyFilesBecomePrivateWithoutReencodingOrRotatingEitherCopy() throws {
        let files = FileManager.default
        let directory = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? files.removeItem(at: directory) }
        let url = directory.appendingPathComponent("Masks.json")
        let backup = url.appendingPathExtension("backup")
        let store = MaskStore(storageURL: url)
        let rule = try XCTUnwrap(store.addTextRule(makeTextRule(index: 1), hasUnlimitedAccess: true))
        let mask = try XCTUnwrap(store.add(makeDisplayRegion(index: 2), hasUnlimitedAccess: true))
        let primaryBytes = try Data(contentsOf: url) + Data("\n".utf8)
        try primaryBytes.write(to: url)
        let backupBytes = try Data(contentsOf: backup)
        XCTAssertNotEqual(primaryBytes, backupBytes)
        try files.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)
        try files.setAttributes([.posixPermissions: 0o444], ofItemAtPath: backup.path)
        let reopened = MaskStore(storageURL: url)
        XCTAssertTrue(reopened.canPersist)
        XCTAssertNil(reopened.recoveryIssue)
        XCTAssertEqual(reopened.regions.map(\.id), [mask.id])
        XCTAssertEqual(reopened.textRules.map(\.id), [rule.id])
        XCTAssertEqual(try Data(contentsOf: url), primaryBytes)
        XCTAssertEqual(try Data(contentsOf: backup), backupBytes)
        XCTAssertEqual(try permissions(url), 0o600)
        XCTAssertEqual(try permissions(backup), 0o400)
    }

    func testRecoveryRestrictsBothFilesButDoesNotRepairTheDamagedOriginal() throws {
        let files = FileManager.default
        let directory = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? files.removeItem(at: directory) }
        let url = directory.appendingPathComponent("Masks.json")
        let backup = url.appendingPathExtension("backup")
        let store = MaskStore(storageURL: url)
        let mask = try XCTUnwrap(store.add(makeWindowRegion(index: 1), hasUnlimitedAccess: true))
        store.coverLastPositionEnabled.toggle()
        let saved = try Data(contentsOf: backup)
        for damaged in [Data(), Data("damaged".utf8)] {
            try damaged.write(to: url)
            for file in [url, backup] {
                try files.setAttributes([.posixPermissions: 0o640], ofItemAtPath: file.path)
            }
            let reopened = MaskStore(storageURL: url)
            XCTAssertEqual(reopened.regions.map(\.id), [mask.id])
            XCTAssertNotNil(reopened.recoveryIssue)
            XCTAssertEqual(try Data(contentsOf: url), damaged)
            XCTAssertEqual(try Data(contentsOf: backup), saved)
            XCTAssertEqual(try permissions(url), 0o600)
            XCTAssertEqual(try permissions(backup), 0o600)
        }
    }

    func testMigrationLeavesUnrelatedLinksAndStricterModesAlone() throws {
        let files = FileManager.default
        let directory = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? files.removeItem(at: directory) }
        let url = directory.appendingPathComponent("Masks.json")
        let backup = url.appendingPathExtension("backup")
        let other = directory.appendingPathComponent("Other.json")
        let store = MaskStore(storageURL: url)
        let mask = try XCTUnwrap(store.add(makeDisplayRegion(index: 1), hasUnlimitedAccess: true))
        let bytes = try Data(contentsOf: url)
        try bytes.write(to: other)
        try files.setAttributes([.posixPermissions: 0o644], ofItemAtPath: other.path)
        try files.setAttributes([.posixPermissions: 0o400], ofItemAtPath: url.path)
        try files.createSymbolicLink(at: backup, withDestinationURL: other)
        let reopened = MaskStore(storageURL: url)
        XCTAssertEqual(reopened.regions.map(\.id), [mask.id])
        XCTAssertNil(reopened.recoveryIssue)
        reopened.update(mask)
        XCTAssertEqual(try permissions(url), 0o400)
        XCTAssertEqual(try permissions(other), 0o644)
        try files.removeItem(at: backup)
        try files.linkItem(at: other, to: backup)
        XCTAssertEqual(MaskStore(storageURL: url).regions.map(\.id), [mask.id])
        XCTAssertEqual(try permissions(other), 0o644)
        try files.removeItem(at: url)
        try files.createSymbolicLink(at: url, withDestinationURL: other)
        let inaccessible = MaskStore(storageURL: url)
        XCTAssertFalse(inaccessible.canPersist)
        XCTAssertNotNil(inaccessible.recoveryIssue)
        inaccessible.masksEnabled.toggle()
        XCTAssertEqual(try permissions(other), 0o644)
        XCTAssertEqual(try Data(contentsOf: other), bytes)
    }

    func testEmptyPrimaryAloneStillRequiresReview() throws {
        let files = FileManager.default
        let directory = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? files.removeItem(at: directory) }
        try files.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("Masks.json")
        try Data().write(to: url)
        let store = MaskStore(storageURL: url)
        XCTAssertNotNil(store.recoveryIssue)
        XCTAssertFalse(store.masksEnabled)
        XCTAssertEqual(try Data(contentsOf: url), Data())
    }

    private func permissions(_ file: URL) throws -> Int {
        let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        return try XCTUnwrap(attributes[.posixPermissions] as? NSNumber).intValue
    }

    func testUnchangedOrInvalidSaveCannotReplaceAValidRecoveryPoint() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("Masks.json")
        let backup = url.appendingPathExtension("backup")
        let store = MaskStore(storageURL: url)
        var mask = try XCTUnwrap(store.add(makeDisplayRegion(index: 1), hasUnlimitedAccess: true))
        let previous = try Data(contentsOf: url)
        store.masksEnabled.toggle()
        let current = try Data(contentsOf: url)
        XCTAssertNotEqual(current, previous)
        store.update(mask)
        XCTAssertEqual(try Data(contentsOf: backup), previous)
        mask.granularity = .infinity
        store.update(mask)
        XCTAssertNotNil(store.recoveryIssue)
        XCTAssertEqual(try Data(contentsOf: backup), previous)
        XCTAssertEqual(try Data(contentsOf: url), current)
    }

    func testAnotherSessionsDeletionSurvivesAQueuedLiveEditAndAStaleClear() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("Masks.json")
        let writer = MaskStore(storageURL: url)
        let added = try XCTUnwrap(writer.add(makeDisplayRegion(index: 1), hasUnlimitedAccess: true))
        let old = MaskStore(storageURL: url)
        var change = added
        change.name = "Pending edit"
        old.updateLive(change)
        writer.removeAll()
        let cleared = try Data(contentsOf: url)
        old.flushPersistence()
        XCTAssertFalse(old.canPersist)
        XCTAssertNotNil(old.recoveryIssue)
        old.acknowledgeRecoveryIssue()
        XCTAssertNotNil(old.recoveryIssue)
        XCTAssertEqual(try Data(contentsOf: url), cleared)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.appendingPathExtension("backup").path))

        let stale = MaskStore(storageURL: url)
        let next = try XCTUnwrap(writer.add(makeDisplayRegion(index: 2), hasUnlimitedAccess: true))
        stale.removeAll()
        XCTAssertFalse(stale.canPersist)
        XCTAssertNotNil(stale.recoveryIssue)
        XCTAssertEqual(MaskStore(storageURL: url).regions.map(\.id), [next.id])
    }

    func testRecoveryCannotOverwriteAChangedBackupOrRestoredPrimary() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("Masks.json")
        let backup = url.appendingPathExtension("backup")
        let writer = MaskStore(storageURL: url)
        XCTAssertNotNil(writer.add(makeDisplayRegion(index: 1), hasUnlimitedAccess: true))
        writer.coverLastPositionEnabled.toggle()
        let latest = try Data(contentsOf: url)
        let earlier = try Data(contentsOf: backup)
        let damaged = Data("damaged".utf8)
        try damaged.write(to: url)
        let recovered = MaskStore(storageURL: url)
        XCTAssertTrue(recovered.canPersist)
        try latest.write(to: backup, options: .atomic)
        recovered.acknowledgeRecoveryIssue()
        XCTAssertFalse(recovered.canPersist)
        XCTAssertEqual(try Data(contentsOf: url), damaged)
        XCTAssertEqual(try Data(contentsOf: backup), latest)

        let restored = MaskStore(storageURL: url)
        try earlier.write(to: url, options: .atomic)
        restored.removeAll()
        XCTAssertNotNil(restored.recoveryIssue)
        XCTAssertEqual(try Data(contentsOf: url), earlier)
        XCTAssertEqual(try Data(contentsOf: backup), latest)
    }

    func testDirectoryContentionCanRetryWithoutClobberingTheLastSnapshot() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("Masks.json")
        let store = MaskStore(storageURL: url)
        XCTAssertNotNil(store.add(makeDisplayRegion(index: 1), hasUnlimitedAccess: true))
        let saved = try Data(contentsOf: url)
        let fd = open(directory.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0 else { return XCTFail("Could not open fixture directory") }
        defer { close(fd) }
        XCTAssertEqual(flock(fd, LOCK_EX | LOCK_NB), 0)
        store.coverLastPositionEnabled.toggle()
        XCTAssertNotNil(store.recoveryIssue)
        XCTAssertTrue(store.canPersist)
        XCTAssertEqual(try Data(contentsOf: url), saved)
        XCTAssertEqual(flock(fd, LOCK_UN), 0)
        store.acknowledgeRecoveryIssue()
        XCTAssertNil(store.recoveryIssue)
        XCTAssertEqual(try Data(contentsOf: url), try store.exportData())
        XCTAssertEqual(try Data(contentsOf: url.appendingPathExtension("backup")), saved)
    }

    func testRedirectedConfigurationFolderIsRejectedOnOpenAndOnSave() throws {
        let files = FileManager.default
        let directory = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? files.removeItem(at: directory) }
        let original = directory.appendingPathComponent("original")
        let other = directory.appendingPathComponent("other")
        let url = original.appendingPathComponent("Masks.json")
        let store = MaskStore(storageURL: url)
        XCTAssertNotNil(store.add(makeDisplayRegion(index: 1), hasUnlimitedAccess: true))
        let saved = try Data(contentsOf: url)
        try files.moveItem(at: original, to: other)
        try files.createSymbolicLink(at: original, withDestinationURL: other)
        XCTAssertFalse(MaskStore(storageURL: url).canPersist)
        store.removeAll()
        XCTAssertNotNil(store.recoveryIssue)
        XCTAssertEqual(try Data(contentsOf: other.appendingPathComponent("Masks.json")), saved)
        XCTAssertEqual(try files.contentsOfDirectory(atPath: other.path), ["Masks.json"])
    }

    func testTemporarilyInaccessibleParentDoesNotOverwriteSavedMasksAfterRecovery() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let files = FileManager.default
        defer { try? files.removeItem(at: directory) }
        let container = directory.appendingPathComponent("store")
        let saved = directory.appendingPathComponent("saved")
        let url = container.appendingPathComponent("Masks.json")
        let original = MaskStore(storageURL: url)
        XCTAssertNotNil(original.add(makeDisplayRegion(index: 1), hasUnlimitedAccess: true))
        let expected = try Data(contentsOf: url)
        try files.moveItem(at: container, to: saved)
        try Data([1]).write(to: container)
        let session = MaskStore(storageURL: url)
        XCTAssertFalse(session.canPersist)
        XCTAssertFalse(session.masksEnabled)
        XCTAssertNotNil(session.recoveryIssue)
        try files.removeItem(at: container)
        try files.moveItem(at: saved, to: container)
        session.coverLastPositionEnabled.toggle()
        session.acknowledgeRecoveryIssue()
        XCTAssertNotNil(session.recoveryIssue)
        XCTAssertEqual(try Data(contentsOf: url), expected)
        XCTAssertEqual(MaskStore(storageURL: url).regions.map(\.id), original.regions.map(\.id))
    }

    func testClearNeverRemovesADirectoryInPlaceOfTheBackup() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let files = FileManager.default
        defer { try? files.removeItem(at: directory) }
        let url = directory.appendingPathComponent("Masks.json")
        let backup = url.appendingPathExtension("backup")
        let marker = backup.appendingPathComponent("unrelated")
        let store = MaskStore(storageURL: url)
        XCTAssertNotNil(store.add(makeDisplayRegion(index: 1), hasUnlimitedAccess: true))
        try files.createDirectory(at: backup, withIntermediateDirectories: false)
        try Data([1]).write(to: marker)
        store.removeAll()
        XCTAssertNotNil(store.recoveryIssue)
        store.acknowledgeRecoveryIssue()
        XCTAssertNotNil(store.recoveryIssue)
        XCTAssertEqual(try Data(contentsOf: marker), Data([1]))
        try files.removeItem(at: backup)
        store.acknowledgeRecoveryIssue()
        XCTAssertNil(store.recoveryIssue)
        XCTAssertTrue(MaskStore(storageURL: url).regions.isEmpty)
    }

    func testIdentifiersMustBeUniqueAcrossMasksAndTextRulesBeforePublishing() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("Masks.json")
        let store = MaskStore(storageURL: url)
        var mask = try XCTUnwrap(store.add(makeDisplayRegion(index: 1), hasUnlimitedAccess: true))
        var rule = try XCTUnwrap(store.addTextRule(makeTextRule(index: 1), hasUnlimitedAccess: true))
        let before = try Data(contentsOf: url)
        XCTAssertNil(store.add(mask, hasUnlimitedAccess: true))
        XCTAssertNil(store.addTextRule(rule, hasUnlimitedAccess: true))
        (mask.id, rule.id) = (rule.id, mask.id)
        XCTAssertNil(store.add(mask, hasUnlimitedAccess: true))
        XCTAssertNil(store.addTextRule(rule, hasUnlimitedAccess: true))
        XCTAssertEqual(store.regions.count, 1)
        XCTAssertEqual(store.textRules.count, 1)
        XCTAssertNil(store.recoveryIssue)
        XCTAssertEqual(try Data(contentsOf: url), before)
    }

    func testCorruptPrimaryRestoresValidatedBackupAndBlocksReadiness() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("BlurFollowTests-\(UUID().uuidString)", isDirectory: true)
        let url = directory.appendingPathComponent("Masks.json")
        defer { try? FileManager.default.removeItem(at: directory) }

        let original = MaskStore(storageURL: url)
        original.add(MaskRegion(
            name: "Recovered mask",
            mode: .display,
            normalizedRect: UnitRect(x: 0.1, y: 0.1, width: 0.2, height: 0.2),
            style: .redact
        ), hasUnlimitedAccess: true)
        original.textFollowSafetyCoverEnabled = false
        // A subsequent valid write promotes the previous snapshot to the backup file.
        original.coverLastPositionEnabled.toggle()
        try Data("{not-json".utf8).write(to: url, options: .atomic)

        let restored = MaskStore(storageURL: url)
        XCTAssertEqual(restored.regions.first?.name, "Recovered mask")
        XCTAssertFalse(restored.textFollowSafetyCoverEnabled)
        XCTAssertNotNil(restored.recoveryIssue)
    }

    func testUnrecoverableSnapshotPausesMasksInsteadOfLookingLikeFirstLaunch() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("BlurFollowTests-\(UUID().uuidString)", isDirectory: true)
        let url = directory.appendingPathComponent("Masks.json")
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data("{not-json".utf8).write(to: url)

        let store = MaskStore(storageURL: url)
        XCTAssertFalse(store.masksEnabled)
        XCTAssertTrue(store.textFollowSafetyCoverEnabled)
        XCTAssertTrue(store.regions.isEmpty)
        XCTAssertNotNil(store.recoveryIssue)
    }

    func testDeleteAllRemovesRecoveryBackup() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("BlurFollowTests-\(UUID().uuidString)", isDirectory: true)
        let url = directory.appendingPathComponent("Masks.json")
        let backupURL = url.appendingPathExtension("backup")
        defer { try? FileManager.default.removeItem(at: directory) }

        let store = MaskStore(storageURL: url)
        store.add(MaskRegion(
            name: "Delete me",
            mode: .display,
            normalizedRect: UnitRect(x: 0.1, y: 0.1, width: 0.2, height: 0.2),
            style: .redact
        ), hasUnlimitedAccess: true)
        XCTAssertNotNil(store.addTextRule(makeTextRule(index: 0), hasUnlimitedAccess: true))
        store.coverLastPositionEnabled.toggle()
        XCTAssertTrue(FileManager.default.fileExists(atPath: backupURL.path))

        store.removeAll()
        XCTAssertFalse(FileManager.default.fileExists(atPath: backupURL.path))
        let restored = MaskStore(storageURL: url)
        XCTAssertTrue(restored.regions.isEmpty)
        XCTAssertTrue(restored.textRules.isEmpty)
    }

    func testRestoredMasksStillRejectOutOfBoundsAppearanceAndOverflowingFrames() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("Masks.json")
        let store = MaskStore(storageURL: url)
        let valid = makeWindowRegion(index: 1)
        XCTAssertTrue(store.validateSelection(try XCTUnwrap(valid.windowAnchor)))
        XCTAssertNotNil(store.add(valid, hasUnlimitedAccess: true))
        var snapshot = try XCTUnwrap(JSONSerialization.jsonObject(with: store.exportData()) as? [String: Any])
        var invalidAppearance = valid
        invalidAppearance.granularity = 1.01
        var invalidFrame = valid
        invalidFrame.windowAnchor?.initialFrame.x = 1e308
        invalidFrame.windowAnchor?.initialFrame.width = 1e308
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        for bad in [invalidAppearance, invalidFrame] {
            snapshot["regions"] = try JSONSerialization.jsonObject(with: encoder.encode([bad]))
            let data = try JSONSerialization.data(withJSONObject: snapshot)
            try data.write(to: url, options: .atomic)
            let restored = MaskStore(storageURL: url)
            XCTAssertNotNil(restored.recoveryIssue)
            XCTAssertTrue(restored.regions.isEmpty)
            XCTAssertFalse(restored.masksEnabled)
            XCTAssertEqual(try Data(contentsOf: url), data)
        }
    }

    func testRejectsWindowFrameWhoseDerivedBoundsOverflow() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("BlurFollowTests-\(UUID().uuidString)", isDirectory: true)
        let url = directory.appendingPathComponent("Masks.json")
        defer { try? FileManager.default.removeItem(at: directory) }

        let store = MaskStore(storageURL: url)
        let anchor = WindowAnchor(
            windowID: 42,
            bundleIdentifier: "com.example.window",
            applicationName: "Example",
            windowTitle: "Example",
            initialFrame: CodableRect(CGRect(x: 1e308, y: 1e308, width: 1e308, height: 1e308)),
            processID: 42
        )
        let original = try store.exportData()
        XCTAssertFalse(store.validateSelection(anchor))
        XCTAssertNil(store.add(MaskRegion(
            name: "Overflowing frame",
            mode: .window,
            normalizedRect: UnitRect(x: 0.1, y: 0.1, width: 0.2, height: 0.2),
            windowAnchor: anchor,
            style: .redact
        ), hasUnlimitedAccess: true))

        XCTAssertEqual(try store.exportData(), original)
        XCTAssertNotNil(store.recoveryIssue)
    }
}

private extension MaskStoreTests {
    func makeDisplayRegion(index: Int, isEnabled: Bool = true) -> MaskRegion {
        MaskRegion(
            name: "Display mask \(index)",
            mode: .display,
            normalizedRect: UnitRect(x: 0.1, y: 0.1, width: 0.2, height: 0.2),
            isEnabled: isEnabled
        )
    }

    func makeWindowRegion(index: Int, isEnabled: Bool = true) -> MaskRegion {
        MaskRegion(
            name: "Window mask \(index)",
            mode: .window,
            normalizedRect: UnitRect(x: 0.1, y: 0.1, width: 0.2, height: 0.2),
            windowAnchor: makeWindowAnchor(windowID: UInt32(index + 1)),
            isEnabled: isEnabled
        )
    }

    func makeTextRule(
        index: Int,
        mode: TextMatchMode = .exact,
        pattern: String? = nil,
        isEnabled: Bool = true
    ) -> TextFollowRule {
        TextFollowRule(
            name: "Text rule \(index)",
            matchMode: mode,
            pattern: pattern ?? "Sensitive value \(index)",
            windowAnchor: makeWindowAnchor(windowID: UInt32(index + 1)),
            isEnabled: isEnabled
        )
    }

    func makeWindowAnchor(windowID: UInt32) -> WindowAnchor {
        WindowAnchor(
            windowID: windowID,
            bundleIdentifier: "com.example.window",
            applicationName: "Example",
            windowTitle: "Example Window \(windowID)",
            initialFrame: CodableRect(CGRect(x: 100, y: 100, width: 800, height: 600)),
            processID: 42
        )
    }
}
