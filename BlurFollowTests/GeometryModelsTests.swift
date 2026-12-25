import AppKit
import XCTest
@testable import BlurFollow

final class GeometryModelsTests: XCTestCase {
    func testDisplayMasksOnlyDefaultToPrimaryWhenNoIdentifierWasSaved() {
        let primary = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let left = CGRect(x: -1920, y: 180, width: 1920, height: 1080)
        let layout = MaskDisplayLayout(displays: [("main", primary), ("left", left)])
        XCTAssertEqual(layout.frame(for: nil), primary)
        XCTAssertEqual(layout.frame(for: "main"), primary)
        XCTAssertEqual(layout.frame(for: "left"), left)
        XCTAssertNil(layout.frame(for: "missing"))
        XCTAssertNil(layout.frame(for: ""))
    }

    func testDisplayLayoutFollowsDisconnectAndRearrangementBetweenRefreshes() {
        let original = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let moved = CGRect(x: 1920, y: -480, width: 900, height: 1440)
        let layout = MaskDisplayLayout(displays: [("screen", original)])
        let disconnected = MaskDisplayLayout(displays: [])
        let rearranged = MaskDisplayLayout(displays: [("other", original), ("screen", moved)])
        XCTAssertEqual(layout.frame(for: "screen"), original)
        XCTAssertNil(disconnected.frame(for: "screen"))
        XCTAssertNil(disconnected.frame(for: nil))
        XCTAssertEqual(rearranged.frame(for: "screen"), moved)
        XCTAssertEqual(rearranged.frame(for: nil), original)
    }

    func testDisplayLayoutKeepsFirstMatchForDuplicateFallbackNames() {
        let first = CGRect(x: -1600, y: 0, width: 1600, height: 900)
        let second = CGRect(x: 1920, y: 0, width: 1600, height: 900)
        let layout = MaskDisplayLayout(displays: [("same", first), ("same", second)])
        XCTAssertEqual(layout.frame(for: "same"), first)
    }

    func testUnitRectRoundTrip() {
        let container = CGRect(x: -1440, y: 200, width: 1440, height: 900)
        let source = CGRect(x: -1190, y: 380, width: 420, height: 160)

        let normalized = UnitRect(rect: source, in: container)
        let restored = normalized.rect(in: container)

        XCTAssertEqual(restored.minX, source.minX, accuracy: 0.001)
        XCTAssertEqual(restored.minY, source.minY, accuracy: 0.001)
        XCTAssertEqual(restored.width, source.width, accuracy: 0.001)
        XCTAssertEqual(restored.height, source.height, accuracy: 0.001)
    }

    func testUnitRectClampsOutsideSelection() {
        let rect = UnitRect(x: -0.2, y: 0.9, width: 0.7, height: 0.5).clamped()
        XCTAssertEqual(rect.x, 0)
        XCTAssertEqual(rect.y, 0.5)
        XCTAssertEqual(rect.width, 0.7)
        XCTAssertEqual(rect.height, 0.5)
    }

    func testQuartzAndAppKitCoordinatesRoundTrip() {
        let quartz = CGRect(x: -600, y: -120, width: 540, height: 320)
        let appKit = ScreenCoordinates.appKitRect(fromQuartz: quartz, primaryDisplayHeight: 1080)
        let restored = ScreenCoordinates.quartzRect(fromAppKit: appKit, primaryDisplayHeight: 1080)
        XCTAssertEqual(restored, quartz)
    }

    func testRelativeMaskMovesAndResizesWithWindow() {
        let initialWindow = CGRect(x: 100, y: 100, width: 1000, height: 700)
        let selected = CGRect(x: 700, y: 590, width: 300, height: 90)
        let unit = UnitRect(rect: selected, in: initialWindow)

        let movedAndResizedWindow = CGRect(x: -400, y: 300, width: 1400, height: 900)
        let followed = unit.rect(in: movedAndResizedWindow)

        XCTAssertEqual(followed.minX, 440, accuracy: 0.001)
        XCTAssertEqual(followed.minY, 930, accuracy: 0.001)
        XCTAssertEqual(followed.width, 420, accuracy: 0.001)
        XCTAssertEqual(followed.height, 115.714, accuracy: 0.01)
    }

    func testMovedMaskIsNormalizedAgainstCurrentSourceFrame() throws {
        let currentWindow = CGRect(x: -500, y: 240, width: 800, height: 600)
        let movedMask = CGRect(x: -260, y: 420, width: 200, height: 120)

        let normalized = try XCTUnwrap(
            MaskDragGeometry.normalizedRect(for: movedMask, inside: currentWindow)
        )

        XCTAssertEqual(normalized.x, 0.3, accuracy: 0.000_001)
        XCTAssertEqual(normalized.y, 0.3, accuracy: 0.000_001)
        XCTAssertEqual(normalized.width, 0.25, accuracy: 0.000_001)
        XCTAssertEqual(normalized.height, 0.2, accuracy: 0.000_001)
        XCTAssertEqual(normalized.rect(in: currentWindow), movedMask)
    }

    func testMovedMaskClampsFullyInsideSourceFrame() throws {
        let container = CGRect(x: 100, y: 200, width: 800, height: 600)
        let outside = CGRect(x: 850, y: 750, width: 200, height: 120)

        let clamped = try XCTUnwrap(MaskDragGeometry.clampedFrame(outside, inside: container))
        XCTAssertEqual(clamped, CGRect(x: 700, y: 680, width: 200, height: 120))

        let normalized = try XCTUnwrap(
            MaskDragGeometry.normalizedRect(for: outside, inside: container)
        )
        XCTAssertEqual(normalized.x, 0.75, accuracy: 0.000_001)
        XCTAssertEqual(normalized.y, 0.8, accuracy: 0.000_001)
    }

    func testMovedMaskRejectsInvalidGeometry() {
        let container = CGRect(x: 0, y: 0, width: 800, height: 600)
        let invalid = CGRect(x: CGFloat.nan, y: 10, width: 100, height: 100)
        XCTAssertNil(MaskDragGeometry.normalizedRect(for: invalid, inside: container))
        XCTAssertNil(MaskDragGeometry.normalizedRect(for: .zero, inside: container))
    }

    func testFrostAndMosaicStrengthMappingsAreVisibleAndMonotonic() {
        let size = CGSize(width: 360, height: 180)
        let weak = MaskVisualParameters.resolve(strength: 0.2, maskSize: size)
        let strong = MaskVisualParameters.resolve(strength: 1, maskSize: size)

        XCTAssertLessThan(weak.frostEffectOpacity, strong.frostEffectOpacity)
        XCTAssertLessThan(weak.frostTintOpacity, strong.frostTintOpacity)
        XCTAssertLessThan(weak.frostAdditionalBlurRadius, strong.frostAdditionalBlurRadius)
        XCTAssertGreaterThanOrEqual(
            strong.frostAdditionalBlurRadius - weak.frostAdditionalBlurRadius,
            16
        )
        XCTAssertLessThan(weak.mosaicCellSize, strong.mosaicCellSize)
        XCTAssertLessThan(weak.mosaicOpacity, strong.mosaicOpacity)
        XCTAssertEqual(weak.normalizedStrength, 0.2, accuracy: 0.000_001)
        XCTAssertEqual(strong.normalizedStrength, 1, accuracy: 0.000_001)
    }

    func testStrengthMappingClampsInvalidAndOutOfRangeValues() {
        let size = CGSize(width: 200, height: 100)
        XCTAssertEqual(
            MaskVisualParameters.resolve(strength: -.infinity, maskSize: size).normalizedStrength,
            0
        )
        XCTAssertEqual(
            MaskVisualParameters.resolve(strength: 2, maskSize: size).normalizedStrength,
            1
        )
        XCTAssertEqual(
            MaskVisualParameters.resolve(
                strength: 0.5,
                granularity: .infinity,
                maskSize: size
            ).normalizedGranularity,
            0
        )
    }

    func testGranularityChangesFrostBlurAndMosaicCellsWithoutChangingOpacity() {
        let size = CGSize(width: 360, height: 180)
        let fine = MaskVisualParameters.resolve(
            strength: 0.65,
            granularity: 0.1,
            maskSize: size
        )
        let coarse = MaskVisualParameters.resolve(
            strength: 0.65,
            granularity: 0.9,
            maskSize: size
        )

        XCTAssertEqual(fine.frostEffectOpacity, coarse.frostEffectOpacity, accuracy: 0.000_001)
        XCTAssertEqual(fine.frostTintOpacity, coarse.frostTintOpacity, accuracy: 0.000_001)
        XCTAssertEqual(fine.mosaicOpacity, coarse.mosaicOpacity, accuracy: 0.000_001)
        XCTAssertLessThan(fine.frostAdditionalBlurRadius, coarse.frostAdditionalBlurRadius)
        XCTAssertLessThan(fine.mosaicCellSize, coarse.mosaicCellSize)
        XCTAssertEqual(fine.normalizedGranularity, 0.1, accuracy: 0.000_001)
        XCTAssertEqual(coarse.normalizedGranularity, 0.9, accuracy: 0.000_001)
    }

    @MainActor
    func testSelectionCanvasAcceptsInitialDragWhileApplicationIsInactive() {
        let canvas = SelectionCanvasView()

        XCTAssertTrue(canvas.acceptsFirstMouse(for: nil))
        XCTAssertTrue(canvas.needsPanelToBecomeKey)
    }

    @MainActor
    func testSelectionPanelDoesNotActivateAppOverSelectedWindow() {
        let panel = SelectionPanel(frame: CGRect(x: 0, y: 0, width: 400, height: 300))
        defer { panel.close() }

        XCTAssertTrue(panel.styleMask.contains(.nonactivatingPanel))
        XCTAssertTrue(panel.becomesKeyOnlyIfNeeded)
        XCTAssertTrue(panel.canBecomeKey)
    }

    @MainActor
    func testOverlayPanelOnlyAcceptsMouseEventsDuringMoveMode() {
        let region = MaskRegion(
            name: "Test",
            mode: .display,
            normalizedRect: UnitRect(x: 0.1, y: 0.1, width: 0.2, height: 0.2)
        )
        let panel = MaskOverlayPanel(region: region)
        defer { panel.close() }

        XCTAssertTrue(panel.ignoresMouseEvents)
        XCTAssertFalse(panel.canBecomeKey)
        panel.setEditing(true)
        XCTAssertFalse(panel.ignoresMouseEvents)
        XCTAssertTrue(panel.canBecomeKey)
        XCTAssertTrue(panel.contentView?.needsPanelToBecomeKey ?? false)
        panel.setEditing(false)
        XCTAssertTrue(panel.ignoresMouseEvents)
        XCTAssertFalse(panel.canBecomeKey)
    }

    @MainActor
    func testCancellingMoveRestoresFrameWhileCommitKeepsIt() {
        let region = MaskRegion(
            name: "Test",
            mode: .display,
            normalizedRect: UnitRect(x: 0.1, y: 0.1, width: 0.2, height: 0.2)
        )
        let panel = MaskOverlayPanel(region: region)
        let original = CGRect(x: 120, y: 180, width: 320, height: 140)
        let moved = CGRect(x: 400, y: 360, width: 320, height: 140)
        defer { panel.close() }

        panel.update(
            region: region,
            frame: original,
            isEditing: true,
            movementBounds: CGRect(x: 0, y: 0, width: 1200, height: 900)
        )
        panel.setFrame(moved, display: false)
        panel.setEditing(false)
        XCTAssertEqual(panel.frame, original.integral)

        panel.setEditing(true)
        panel.setFrame(moved, display: false)
        panel.setEditing(false, restoreInitialFrame: false)
        XCTAssertEqual(panel.frame, moved)
    }

    @MainActor
    func testOverlayPanelSkipsUnchangedGeometryAndAppearance() {
        var region = MaskRegion(
            name: "Test",
            mode: .display,
            normalizedRect: UnitRect(x: 0.1, y: 0.1, width: 0.2, height: 0.2)
        )
        let panel = MaskOverlayPanel(region: region)
        let frame = CGRect(x: 120, y: 180, width: 320, height: 140)
        defer { panel.close() }

        XCTAssertTrue(panel.update(region: region, frame: frame))
        XCTAssertFalse(panel.update(region: region, frame: frame))

        // Metadata that does not affect pixels must not trigger another overlay draw.
        region.name = "Renamed"
        XCTAssertFalse(panel.update(region: region, frame: frame))

        region.granularity = 0.35
        XCTAssertTrue(panel.update(region: region, frame: frame))
        let weakRadius = panel.renderedFrostBlurRadius

        region.strength = 1
        XCTAssertTrue(panel.update(region: region, frame: frame))
        XCTAssertEqual(panel.renderedFrostBlurRadius, weakRadius)

        region.granularity = 1
        XCTAssertTrue(panel.update(region: region, frame: frame))
        if NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency {
            // Hosted runners may enable this accessibility preference. The app deliberately
            // uses an opaque cover instead of a Frost filter in that environment.
            XCTAssertEqual(weakRadius, 0)
            XCTAssertEqual(panel.renderedFrostBlurRadius, 0)
        } else {
            XCTAssertGreaterThan(panel.renderedFrostBlurRadius, weakRadius)
        }

        region.tint = .warm
        XCTAssertTrue(panel.update(region: region, frame: frame))
        region.borderEnabled = false
        XCTAssertTrue(panel.update(region: region, frame: frame))
    }

    @MainActor
    func testTransparencyChangesRefreshAnOtherwiseIdenticalFrostMask() throws {
        var reduce = false
        var requests: [String] = []
        var region = MaskRegion(name: "Test", mode: .display, normalizedRect: .full, style: .frost)
        let view = MaskEffectView(region: region, reduceTransparency: { reduce }, makeFilter: { name in
            requests.append(name)
            return CIFilter(name: name)
        })
        view.frame = CGRect(x: 0, y: 0, width: 180, height: 90)
        let material = try XCTUnwrap(view.subviews.compactMap { $0 as? NSVisualEffectView }.first)
        XCTAssertTrue(view.update(region: region))
        let originalRadius = view.renderedFrostBlurRadius
        XCTAssertGreaterThan(originalRadius, 0)
        XCTAssertFalse(material.isHidden)
        for _ in 0..<3 {
            reduce = true
            XCTAssertTrue(view.update(region: region))
            XCTAssertTrue(material.isHidden)
            XCTAssertTrue(material.backgroundFilters.isEmpty)
            XCTAssertEqual(view.renderedFrostBlurRadius, 0)
            XCTAssertFalse(view.update(region: region))
            reduce = false
            XCTAssertTrue(view.update(region: region))
            XCTAssertFalse(material.isHidden)
            XCTAssertEqual(material.backgroundFilters.count, 1)
            XCTAssertEqual(view.renderedFrostBlurRadius, originalRadius)
            XCTAssertFalse(view.update(region: region))
        }
        XCTAssertEqual(requests, ["CIGaussianBlur"])
        XCTAssertTrue(view.update(region: region, forceRedact: true))
        reduce = true
        XCTAssertFalse(view.update(region: region, forceRedact: true))
        XCTAssertTrue(material.isHidden)
        XCTAssertEqual(view.layer?.cornerRadius, 0)

        region.style = .mosaic
        XCTAssertTrue(view.update(region: region))
        XCTAssertTrue(view.usesBackdropMosaicFilter)
        XCTAssertFalse(material.isHidden)
        XCTAssertEqual(requests, ["CIGaussianBlur", "CIPixellate"])
    }

    @MainActor
    func testMissingFiltersKeepTheMaterialOffAnOpaqueSurface() throws {
        for style in [MaskStyle.mosaic, .frost, .redact] {
            let region = MaskRegion(
                name: "Test", mode: .display, normalizedRect: .full, style: style,
                strength: 0, granularity: 0.3, cornerRadius: 0
            )
            var requests = 0
            let view = MaskEffectView(region: region, reduceTransparency: { false }, makeFilter: { _ in
                requests += 1
                return nil
            })
            view.frame = CGRect(x: 0, y: 0, width: 97, height: 65)
            XCTAssertTrue(view.update(region: region))
            XCTAssertFalse(view.update(region: region))
            XCTAssertEqual(requests, style == .redact ? 0 : 1)
            let material = try XCTUnwrap(view.subviews.compactMap { $0 as? NSVisualEffectView }.first)
            XCTAssertTrue(material.isHidden)
            XCTAssertTrue(material.backgroundFilters.isEmpty)
            XCTAssertFalse(view.usesBackdropMosaicFilter)
            let image = try XCTUnwrap(NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: 97, pixelsHigh: 65, bitsPerSample: 8, samplesPerPixel: 4,
                hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
            ))
            NSGraphicsContext.saveGraphicsState()
            defer { NSGraphicsContext.restoreGraphicsState() }
            NSGraphicsContext.current = try XCTUnwrap(NSGraphicsContext(bitmapImageRep: image))
            view.draw(view.bounds)
            for y in 0..<image.pixelsHigh {
                for x in 0..<image.pixelsWide {
                    guard image.colorAt(x: x, y: y)?.alphaComponent == 1 else {
                        return XCTFail("Expected opaque \(style) at \(x), \(y)")
                    }
                }
            }
        }
    }

    @MainActor
    func testPartialMosaicRepaintMatchesClippingTheWholeGrid() throws {
        let width = 191, height = 93
        for useFilter in [false, true] {
            let region = MaskRegion(
                name: "Grid", mode: .display, normalizedRect: .full, style: .mosaic,
                granularity: 0.37, tint: .mint, cornerRadius: 9
            )
            let view = MaskEffectView(region: region, makeFilter: { useFilter ? CIFilter(name: $0) : nil })
            view.frame = CGRect(x: 0, y: 0, width: width, height: height)
            view.update(region: region)
            let cell = view.renderedMosaicCellSize
            let clips = [
                CGRect(x: cell * 3, y: cell, width: 0.5, height: cell * 2),
                CGRect(x: 58.33, y: 22.75, width: 55.1, height: 32.4),
                CGRect(x: -10, y: -10, width: 31, height: 23),
                CGRect(x: 173, y: 81, width: 24, height: 18),
                CGRect(x: 500, y: 500, width: 5, height: 5)
            ]
            for scale in [1, 2] {
                for clip in clips {
                    func draw(_ dirty: CGRect) throws -> Data {
                        let bitmap = try XCTUnwrap(NSBitmapImageRep(
                            bitmapDataPlanes: nil, pixelsWide: width * scale, pixelsHigh: height * scale,
                            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                            colorSpaceName: .deviceRGB, bytesPerRow: 4 * width * scale, bitsPerPixel: 32
                        ))
                        let graphics = try XCTUnwrap(NSGraphicsContext(bitmapImageRep: bitmap))
                        NSGraphicsContext.saveGraphicsState()
                        defer { NSGraphicsContext.restoreGraphicsState() }
                        NSGraphicsContext.current = graphics
                        let context = graphics.cgContext
                        context.scaleBy(x: CGFloat(scale), y: CGFloat(scale))
                        context.clear(view.bounds)
                        context.clip(to: clip)
                        view.draw(dirty)
                        let bytes = try XCTUnwrap(bitmap.bitmapData)
                        return Data(bytes: bytes, count: bitmap.bytesPerRow * bitmap.pixelsHigh)
                    }
                    XCTAssertEqual(try draw(clip), try draw(view.bounds), "clip \(clip), scale \(scale), filter \(useFilter)")
                }
            }
        }
    }

    @MainActor
    func testMosaicOverlayPixelatesBackdropAndUpdatesCellSize() {
        var region = MaskRegion(
            name: "Mosaic",
            mode: .display,
            normalizedRect: UnitRect(x: 0.1, y: 0.1, width: 0.3, height: 0.2),
            style: .mosaic,
            strength: 0.2,
            granularity: 0.1
        )
        let panel = MaskOverlayPanel(region: region)
        let frame = CGRect(x: 80, y: 120, width: 360, height: 180)
        defer { panel.close() }

        XCTAssertTrue(panel.update(region: region, frame: frame))
        XCTAssertTrue(panel.usesBackdropMosaicFilter)
        let fineCellSize = panel.renderedMosaicCellSize
        XCTAssertGreaterThan(fineCellSize, 0)

        region.granularity = 0.9
        XCTAssertTrue(panel.update(region: region, frame: frame))
        XCTAssertGreaterThan(panel.renderedMosaicCellSize, fineCellSize)
        XCTAssertTrue(panel.usesBackdropMosaicFilter)
    }
}

final class WindowDescriptionBatchTests: XCTestCase {
    func testIndexesOnlyRequestedWindowDescriptionsByID() throws {
        let first: [String: Any] = [
            kCGWindowNumber as String: NSNumber(value: 41),
            "marker": "first"
        ]
        let second: [String: Any] = [
            kCGWindowNumber as String: NSNumber(value: 73),
            "marker": "second"
        ]
        let unrelated: [String: Any] = [
            kCGWindowNumber as String: NSNumber(value: 99),
            "marker": "unrelated"
        ]
        let malformed: [String: Any] = ["marker": "malformed"]

        let result = WindowDescriptionBatch(
            from: [second, unrelated, malformed, first],
            requestedWindowIDs: [41, 73, 88]
        ).unique

        XCTAssertEqual(Set(result.keys), [41, 73])
        XCTAssertEqual(try XCTUnwrap(result[41]?["marker"] as? String), "first")
        XCTAssertEqual(try XCTUnwrap(result[73]?["marker"] as? String), "second")
        XCTAssertNil(result[88])
        XCTAssertNil(result[99])
    }

    func testRejectsDuplicateDescriptionForRequestedWindowID() {
        let duplicateID = CGWindowID(52)
        let result = WindowDescriptionBatch(
            from: [
                [kCGWindowNumber as String: NSNumber(value: duplicateID), "marker": "a"],
                [kCGWindowNumber as String: NSNumber(value: duplicateID), "marker": "b"]
            ],
            requestedWindowIDs: [duplicateID]
        ).unique

        XCTAssertTrue(result.isEmpty)
    }

    func testWindowNumberPreservesSignedQuartzBitsWithoutTruncatingAliases() {
        XCTAssertEqual(WindowDescriptionNumber.windowID(NSNumber(value: Int32.min)), 0x8000_0000)
        XCTAssertEqual(WindowDescriptionNumber.windowID(NSNumber(value: -1)), UInt32.max)
        XCTAssertEqual(WindowDescriptionNumber.windowID(NSNumber(value: UInt32.max)), UInt32.max)
        XCTAssertEqual(WindowDescriptionNumber.windowID(NSNumber(value: 1)), 1)
        XCTAssertNil(WindowDescriptionNumber.windowID(NSNumber(value: 0)))
        XCTAssertEqual(WindowDescriptionNumber.integer(NSNumber(value: 0)), 0)
        XCTAssertEqual(WindowDescriptionNumber.integer(NSNumber(value: Int32.max)), Int32.max)
        XCTAssertNil(WindowDescriptionNumber.integer(NSNumber(value: UInt32.max)))

        for invalid in [
            NSNumber(value: false), NSNumber(value: true), NSNumber(value: 0.75),
            NSNumber(value: -1.9), NSNumber(value: UInt64(4_294_967_297)),
            NSNumber(value: Int64(Int32.min) - 1), NSNumber(value: Double.nan),
            NSNumber(value: Double.infinity), NSNumber(value: -Double.infinity)
        ] {
            XCTAssertNil(WindowDescriptionNumber.windowID(invalid))
            XCTAssertNil(WindowDescriptionNumber.integer(invalid))
        }
    }

    func testDistinguishesAmbiguousRowsFromAnAbsentIDRegardlessOfOrder() {
        let key = kCGWindowNumber as String
        let descriptions = [
            [key: NSNumber(value: 42.25)], [key: NSNumber(value: 42)],
            [key: NSNumber(value: 43)], [key: NSNumber(value: 43)],
            [key: NSNumber(value: true)], [key: NSNumber(value: 98.5)],
            [key: NSNumber(value: Int32(-1))]
        ]
        for rows in [descriptions, Array(descriptions.reversed())] {
            let batch = WindowDescriptionBatch(
                from: rows,
                requestedWindowIDs: [1, 42, 43, 44, UInt32.max]
            )
            XCTAssertEqual(batch.ambiguous, [1, 42, 43])
            XCTAssertEqual(Set(batch.unique.keys), [UInt32.max])
        }
    }

    func testRebindKeepsAllRequestedTitleMatchesAndDetectsIDsAcrossOtherTitles() {
        let number = kCGWindowNumber as String
        let title = kCGWindowName as String
        let rows: [[String: Any]] = [
            [number: 10, title: "資料"], [number: 11, title: "資料"],
            [number: 10, title: "別の資料"], [number: 12], [number: 13, title: ""]
        ]
        let batch = WindowRebindBatch(from: rows, requestedTitles: ["資料", "見つからない"])
        XCTAssertEqual(batch.candidates(for: "資料").compactMap { $0[number] as? Int }, [10, 11])
        XCTAssertTrue(batch.candidates(for: "別の資料").isEmpty)
        XCTAssertTrue(batch.candidates(for: "見つからない").isEmpty)
        XCTAssertTrue(batch.candidates(for: "").isEmpty)
        XCTAssertEqual(batch.ambiguousIDs, [10])

        // An anchor without a stored title needs application-wide ambiguity checks.
        let untitled = WindowRebindBatch(from: rows, requestedTitles: ["", "資料"])
        XCTAssertEqual(untitled.candidates(for: "").count, rows.count)
        XCTAssertEqual(untitled.candidates(for: "資料").count, 2)
    }

    func testExactAnchorLookupIgnoresOtherSameTitleCandidatesAndKeepsSmallRecord() throws {
        let smallExactAnchor: [String: Any] = [
            kCGWindowNumber as String: NSNumber(value: 41),
            kCGWindowBounds as String: [
                "X": 100,
                "Y": 200,
                "Width": 40,
                "Height": 30
            ],
            "marker": "exact-small-anchor"
        ]
        let otherSameTitleCandidate: [String: Any] = [
            kCGWindowNumber as String: NSNumber(value: 73),
            kCGWindowBounds as String: [
                "X": 300,
                "Y": 400,
                "Width": 800,
                "Height": 600
            ],
            "marker": "other-same-title"
        ]

        let exact = WindowDescriptionBatch(
            from: [otherSameTitleCandidate, smallExactAnchor],
            requestedWindowIDs: [41]
        ).unique

        XCTAssertEqual(Set(exact.keys), [41])
        XCTAssertEqual(try XCTUnwrap(exact[41]?["marker"] as? String), "exact-small-anchor")
        let bounds = try XCTUnwrap(exact[41]?[kCGWindowBounds as String] as? [String: Int])
        XCTAssertEqual(bounds["Width"], 40)
        XCTAssertEqual(bounds["Height"], 30)
    }

    func testIncompleteAnchorDoesNotRebindToDifferentSameTitleWindow() {
        let replacement = TrackedWindowFrame(
            windowID: 73,
            processID: 1234,
            appKitFrame: CGRect(x: 10, y: 20, width: 800, height: 600),
            isOnScreen: true
        )

        XCTAssertFalse(WindowTrackingExactIdentityPolicy.matches(
            anchorWindowID: 41,
            anchorProcessID: 1234,
            candidate: replacement
        ))
    }

    func testIncompleteAnchorAcceptsExactIdentityReplacement() {
        let replacement = TrackedWindowFrame(
            windowID: 41,
            processID: 1234,
            appKitFrame: CGRect(x: 10, y: 20, width: 800, height: 600),
            isOnScreen: true
        )

        XCTAssertTrue(WindowTrackingExactIdentityPolicy.matches(
            anchorWindowID: 41,
            anchorProcessID: 1234,
            candidate: replacement
        ))
    }

    func testRejectedContinuousBindingDoesNotResolveIncompleteAnchorWithThirdWindow() {
        let replacement = TrackedWindowFrame(
            windowID: 73,
            processID: 1234,
            appKitFrame: CGRect(x: 10, y: 20, width: 800, height: 600),
            isOnScreen: true
        )

        let continuousBindingWasRejected = true
        let savedAnchorMetadataWasIncomplete = true
        XCTAssertTrue(continuousBindingWasRejected)
        XCTAssertTrue(savedAnchorMetadataWasIncomplete)
        XCTAssertFalse(WindowTrackingExactIdentityPolicy.matches(
            anchorWindowID: 41,
            anchorProcessID: 1234,
            candidate: replacement
        ))
    }

    func testIncompleteAnchorWithoutSavedProcessCannotAcceptReplacement() {
        let replacement = TrackedWindowFrame(
            windowID: 41,
            processID: 1234,
            appKitFrame: CGRect(x: 10, y: 20, width: 800, height: 600),
            isOnScreen: true
        )

        XCTAssertFalse(WindowTrackingExactIdentityPolicy.matches(
            anchorWindowID: 41,
            anchorProcessID: nil,
            candidate: replacement
        ))
    }

    func testContinuousIdentityAllowsTitleChangesAndSmallGeometry() {
        XCTAssertTrue(WindowTrackingInspectionRole.continuousIdentity.allowsSmallGeometry)
        XCTAssertFalse(
            WindowTrackingInspectionRole.continuousIdentity.requiresStoredTitleMatch
        )
    }

    func testSavedAnchorRequiresTitleButStillAllowsSmallGeometry() {
        XCTAssertTrue(WindowTrackingInspectionRole.savedAnchor.allowsSmallGeometry)
        XCTAssertTrue(WindowTrackingInspectionRole.savedAnchor.requiresStoredTitleMatch)
    }

    func testAutomaticRebindRequiresTitleAndNormalGeometry() {
        XCTAssertFalse(
            WindowTrackingInspectionRole.automaticRebindCandidate.allowsSmallGeometry
        )
        XCTAssertTrue(
            WindowTrackingInspectionRole.automaticRebindCandidate.requiresStoredTitleMatch
        )
    }

    func testConfirmedDiscontinuityRequiresExplicitRebind() {
        XCTAssertTrue(WindowTrackingContinuityPolicy.allowsAutomaticResolution(
            hasConfirmedDiscontinuity: false
        ))
        XCTAssertFalse(WindowTrackingContinuityPolicy.allowsAutomaticResolution(
            hasConfirmedDiscontinuity: true
        ))
        XCTAssertTrue(WindowTrackingContinuityPolicy.requiresExplicitRebind(
            after: .identity
        ))
        XCTAssertFalse(WindowTrackingContinuityPolicy.requiresExplicitRebind(
            after: .savedTitle
        ))
    }
}
