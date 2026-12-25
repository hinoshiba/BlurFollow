import CoreImage
import XCTest
@testable import BlurFollow

final class SharePreviewCompositorTests: XCTestCase {
    func testPreparedMasksRevalidateGeometryOnEachFrame() throws {
        let extent = CGRect(x: 0, y: 0, width: 100, height: 100)
        let source = CIImage(color: .white).cropped(to: extent)
        var region = MaskRegion(name: "small", mode: .window,
                                normalizedRect: UnitRect(x: 0, y: 0, width: 0.1, height: 0.1),
                                style: .redact)
        let masks = SharePreviewCompositor.PreparedMasks([region])
        region.isEnabled = false
        XCTAssertTrue(SharePreviewCompositor.PreparedMasks([region]).isEmpty)
        XCTAssertNotNil(SharePreviewCompositor.applyingValidated(masks: masks, to: source, contentRect: extent))
        let tiny = CGRect(x: 0, y: 0, width: 5, height: 5)
        XCTAssertNil(SharePreviewCompositor.applyingValidated(masks: masks, to: source, contentRect: tiny))
        XCTAssertNotNil(SharePreviewCompositor.applyingValidated(masks: masks, to: source, contentRect: extent))
    }

    func testOpaqueLayerTracksNewFramesContentOffsetsAndMaskRevisions() throws {
        let context = CIContext(options: [.useSoftwareRenderer: true])
        let extent = CGRect(x: 0, y: 0, width: 128, height: 32)
        func region(_ x: Double) -> MaskRegion {
            MaskRegion(name: "cover", mode: .window,
                       normalizedRect: UnitRect(x: x, y: 0, width: 0.25, height: 1), style: .redact)
        }
        let masks = SharePreviewCompositor.PreparedMasks([region(0), region(0.75)])
        let changed = SharePreviewCompositor.PreparedMasks([region(0.375)])
        for offset in [0, 64, 0] {
            let content = CGRect(x: offset, y: 0, width: 64, height: 32)
            for background in [CIColor.white, .clear] {
                let source = CIImage(color: background).cropped(to: extent)
                for (config, spans) in [(masks, [0..<16, 48..<64]), (changed, [24..<40])] {
                    let visible = try XCTUnwrap(SharePreviewCompositor.applyingValidated(
                        masks: config, to: source, contentRect: content
                    ))
                    var row = [UInt8](repeating: 0, count: 128 * 4)
                    context.render(visible, toBitmap: &row, rowBytes: row.count,
                                   bounds: CGRect(x: 0, y: 16, width: 128, height: 1),
                                   format: .RGBA8, colorSpace: CGColorSpaceCreateDeviceRGB())
                    for column in 0..<128 {
                        let covered = spans.contains { $0.contains(column - offset) }
                        if covered {
                            XCTAssertLessThan(row[column * 4], 32)
                            XCTAssertEqual(row[column * 4 + 3], 255)
                        } else {
                            XCTAssertEqual(row[column * 4], background.alpha == 0 ? 0 : 255)
                            XCTAssertEqual(row[column * 4 + 3], background.alpha == 0 ? 0 : 255)
                        }
                    }
                }
            }
        }
    }

    func testFullRedactionStillRejectsInvalidLaterCoverageAfterResize() {
        let masks = SharePreviewCompositor.PreparedMasks([
            MaskRegion(name: "all", mode: .window, normalizedRect: .full, style: .redact),
            MaskRegion(name: "small", mode: .window,
                       normalizedRect: UnitRect(x: 0.5, y: 0.1, width: 0.02, height: 1), style: .redact)
        ])
        for width in [120, 48, 120, 48] {
            let extent = CGRect(x: 11, y: -17, width: width, height: 40)
            let source = CIImage(color: .white).cropped(to: extent)
            let image = SharePreviewCompositor.applyingValidated(masks: masks, to: source, contentRect: extent)
            XCTAssertEqual(image != nil, width == 120)
        }
    }

    func testRedactChangesOnlySelectedArea() throws {
        let extent = CGRect(x: 0, y: 0, width: 100, height: 100)
        let source = CIImage(color: CIColor(red: 1, green: 0, blue: 0, alpha: 1)).cropped(to: extent)
        let region = MaskRegion(
            name: "secret",
            mode: .window,
            normalizedRect: UnitRect(x: 0.25, y: 0.25, width: 0.5, height: 0.5),
            style: .redact
        )

        let output = SharePreviewCompositor.applying(regions: [region], to: source)
        let context = CIContext(options: [.useSoftwareRenderer: true])
        guard let image = context.createCGImage(output, from: extent) else {
            return XCTFail("Could not render compositor output")
        }

        let corner = try pixel(at: CGPoint(x: 10, y: 10), in: image)
        let insideRectCorner = try pixel(at: CGPoint(x: 26, y: 26), in: image)
        let center = try pixel(at: CGPoint(x: 50, y: 50), in: image)
        XCTAssertGreaterThan(corner.red, 240)
        XCTAssertLessThan(corner.green, 10)
        // Redact always covers the complete saved rectangle, regardless of cornerRadius.
        XCTAssertLessThan(insideRectCorner.red, 20)
        XCTAssertLessThan(insideRectCorner.green, 20)
        XCTAssertLessThan(insideRectCorner.blue, 30)
        XCTAssertLessThan(center.red, 20)
        XCTAssertLessThan(center.green, 20)
        XCTAssertLessThan(center.blue, 30)
    }

    func testOpaqueCoverIncludesEveryTouchedPixelAndStopsAtItsOuterEdge() throws {
        let extent = CGRect(x: 0, y: 0, width: 64, height: 64)
        let content = CGRect(x: 16, y: 16, width: 32, height: 32)
        // Both axes run from 23.75 to 40.25 in the source pixel grid.
        let region = MaskRegion(
            name: "fractional", mode: .window,
            normalizedRect: UnitRect(x: 7.75 / 32, y: 7.75 / 32, width: 16.5 / 32, height: 16.5 / 32),
            style: .redact, strength: 0, borderEnabled: true, cornerRadius: 40
        )
        let masks = SharePreviewCompositor.PreparedMasks([region])
        for color in [CIColor.white, .clear] {
            let source = CIImage(color: color).cropped(to: extent)
            let output = try XCTUnwrap(SharePreviewCompositor.applyingValidated(
                masks: masks, to: source, contentRect: content, appearanceScale: 2
            ))
            XCTAssertEqual(output.extent, extent)
            let image = try render(output, extent: extent)
            for y in [22, 23, 32, 40, 41] {
                for x in [22, 23, 32, 40, 41] {
                    let value = try pixel(at: CGPoint(x: x, y: y), in: image)
                    if (23...40).contains(x) && (23...40).contains(y) {
                        XCTAssertEqual(value.alpha, 255)
                        XCTAssertLessThan(max(value.red, value.green, value.blue), 30)
                    } else {
                        XCTAssertEqual(value.alpha, color.alpha == 0 ? 0 : 255)
                        if color.alpha > 0 { XCTAssertGreaterThan(value.red, 240) }
                    }
                }
            }
        }
    }

    func testDisabledRegionDoesNotAlterFrame() throws {
        let extent = CGRect(x: 0, y: 0, width: 20, height: 20)
        let source = CIImage(color: CIColor(red: 0, green: 1, blue: 0, alpha: 1)).cropped(to: extent)
        var region = MaskRegion(
            name: "disabled",
            mode: .window,
            normalizedRect: .full,
            style: .redact
        )
        region.isEnabled = false
        let output = SharePreviewCompositor.applying(regions: [region], to: source)
        let context = CIContext(options: [.useSoftwareRenderer: true])
        guard let image = context.createCGImage(output, from: extent) else {
            return XCTFail("Could not render compositor output")
        }
        let sample = try pixel(at: CGPoint(x: 10, y: 10), in: image)
        XCTAssertGreaterThan(sample.green, 240)
        XCTAssertLessThan(sample.red, 10)
    }

    func testMaskUsesContentRectInsteadOfLetterboxExtent() throws {
        let extent = CGRect(x: 0, y: 0, width: 200, height: 100)
        let contentRect = CGRect(x: 50, y: 0, width: 100, height: 100)
        let source = CIImage(color: CIColor(red: 1, green: 0, blue: 0, alpha: 1)).cropped(to: extent)
        let region = MaskRegion(
            name: "left quarter",
            mode: .window,
            normalizedRect: UnitRect(x: 0, y: 0, width: 0.25, height: 1),
            style: .redact
        )

        let output = SharePreviewCompositor.applying(
            regions: [region],
            to: source,
            contentRect: contentRect
        )
        let context = CIContext(options: [.useSoftwareRenderer: true])
        guard let image = context.createCGImage(output, from: extent) else {
            return XCTFail("Could not render compositor output")
        }

        XCTAssertGreaterThan(try pixel(at: CGPoint(x: 20, y: 50), in: image).red, 240)
        XCTAssertLessThan(try pixel(at: CGPoint(x: 60, y: 50), in: image).red, 20)
        XCTAssertGreaterThan(try pixel(at: CGPoint(x: 100, y: 50), in: image).red, 240)
    }

    func testRedactWinsWhenMasksOverlapRegardlessOfInputOrder() throws {
        let extent = CGRect(x: 0, y: 0, width: 100, height: 100)
        let source = CIImage(color: CIColor(red: 1, green: 0, blue: 0, alpha: 1)).cropped(to: extent)
        let redact = MaskRegion(
            name: "redact",
            mode: .window,
            normalizedRect: UnitRect(x: 0.2, y: 0.2, width: 0.6, height: 0.6),
            style: .redact
        )
        let frost = MaskRegion(
            name: "frost",
            mode: .window,
            normalizedRect: UnitRect(x: 0.4, y: 0.4, width: 0.5, height: 0.5),
            style: .frost
        )

        let output = SharePreviewCompositor.applying(regions: [redact, frost], to: source)
        let context = CIContext(options: [.useSoftwareRenderer: true])
        guard let image = context.createCGImage(output, from: extent) else {
            return XCTFail("Could not render compositor output")
        }
        let overlap = try pixel(at: CGPoint(x: 50, y: 50), in: image)
        XCTAssertLessThan(overlap.red, 20)
        XCTAssertLessThan(overlap.green, 20)
        XCTAssertLessThan(overlap.blue, 30)
    }

    func testFrameGeometryConvertsPointsToPixelsAndRejectsClipping() {
        let extent = CGRect(x: 0, y: 0, width: 200, height: 100)
        XCTAssertEqual(
            SharePreviewFrameGeometry.appearanceScale(
                scaleFactor: 2,
                contentScale: 0.75
            ),
            1.5
        )
        XCTAssertNil(
            SharePreviewFrameGeometry.appearanceScale(
                scaleFactor: 2,
                contentScale: 0
            )
        )
        XCTAssertEqual(
            SharePreviewFrameGeometry.contentPixelRect(
                contentRectInPoints: CGRect(x: 10, y: 5, width: 80, height: 40),
                scaleFactor: 2,
                extent: extent
            ),
            CGRect(x: 20, y: 10, width: 160, height: 80)
        )
        XCTAssertNil(
            SharePreviewFrameGeometry.contentPixelRect(
                contentRectInPoints: CGRect(x: 90, y: 0, width: 80, height: 40),
                scaleFactor: 2,
                extent: extent
            )
        )
    }

    func testCaptureAndCompositingRejectReversedBoundsBeforeStandardization() {
        let extent = CGRect(x: 0, y: 0, width: 100, height: 80)
        let source = CIImage(color: .white).cropped(to: extent)
        let region = MaskRegion(name: "block", mode: .window,
                                normalizedRect: UnitRect(x: 0.1, y: 0.1, width: 0.8, height: 0.8),
                                style: .redact)
        for reversed in [
            CGRect(x: 100, y: 0, width: -100, height: 80),
            CGRect(x: 0, y: 80, width: 100, height: -80)
        ] {
            XCTAssertNil(SharePreviewFrameGeometry.contentPixelRect(
                contentRectInPoints: reversed, scaleFactor: 1, extent: extent
            ))
            XCTAssertNil(SharePreviewFrameGeometry.contentPixelRect(
                contentRectInPoints: extent, scaleFactor: 1, extent: reversed
            ))
            XCTAssertNil(SharePreviewCompositor.applyingValidated(
                regions: [region], to: source, contentRect: reversed
            ))
        }
    }

    func testCaptureGeometryRejectsNonFiniteAndUnrepresentableBounds() {
        let extent = CGRect(x: 0, y: 0, width: 100, height: 80)
        let huge = CGFloat.greatestFiniteMagnitude
        for invalid in [
            .null, .infinite, .zero,
            CGRect(x: CGFloat.nan, y: 0, width: 10, height: 10),
            CGRect(x: huge, y: 0, width: huge, height: 10),
            CGRect(x: 0, y: huge, width: 10, height: 10),
            CGRect(x: 0, y: 0, width: huge / 2, height: 10)
        ] {
            XCTAssertNil(SharePreviewFrameGeometry.contentPixelRect(
                contentRectInPoints: invalid, scaleFactor: 4, extent: extent
            ))
        }
        for scale: CGFloat in [.nan, .infinity, 0.99, 4.01] {
            XCTAssertNil(SharePreviewFrameGeometry.contentPixelRect(
                contentRectInPoints: extent, scaleFactor: scale, extent: extent
            ))
        }
    }

    func testCaptureGeometryPreservesRoundingAndClippingToleranceWithOffsetExtent() {
        let extent = CGRect(x: -40, y: 15, width: 200, height: 80)
        XCTAssertEqual(SharePreviewFrameGeometry.contentPixelRect(
            contentRectInPoints: CGRect(x: -0.5, y: 0.125, width: 100, height: 39.75),
            scaleFactor: 2, extent: extent
        ), CGRect(x: -40, y: 15, width: 199, height: 80))
        XCTAssertNil(SharePreviewFrameGeometry.contentPixelRect(
            contentRectInPoints: CGRect(x: -0.51, y: 0, width: 100, height: 40),
            scaleFactor: 2, extent: extent
        ))
    }

    func testValidatedCompositorRejectsSubpixelMask() {
        let extent = CGRect(x: 0, y: 0, width: 100, height: 100)
        let source = CIImage(color: .red).cropped(to: extent)
        let tiny = MaskRegion(
            name: "too small for this output",
            mode: .window,
            normalizedRect: UnitRect(x: 0, y: 0, width: 0.002, height: 0.002),
            style: .redact
        )
        XCTAssertNil(
            SharePreviewCompositor.applyingValidated(
                regions: [tiny],
                to: source,
                contentRect: extent
            )
        )
        let full = MaskRegion(name: "full", mode: .window, normalizedRect: .full, style: .redact)
        XCTAssertNil(
            SharePreviewCompositor.applyingValidated(
                regions: [full, tiny], to: source, contentRect: extent
            ),
            "A full cover must not bypass validation of subsequent masks"
        )
    }

    func testMosaicTintChangesRenderedColorTone() throws {
        let extent = CGRect(x: 0, y: 0, width: 80, height: 80)
        let source = CIImage(
            color: CIColor(red: 0.5, green: 0.5, blue: 0.5, alpha: 1)
        ).cropped(to: extent)
        let cool = MaskRegion(
            name: "cool",
            mode: .window,
            normalizedRect: .full,
            style: .mosaic,
            strength: 1,
            granularity: 0.5,
            tint: .cool,
            borderEnabled: false,
            cornerRadius: 0
        )
        var warm = cool
        warm.tint = .warm

        let coolPixel = try pixel(
            at: CGPoint(x: 40, y: 40),
            in: try render(SharePreviewCompositor.applying(regions: [cool], to: source), extent: extent)
        )
        let warmPixel = try pixel(
            at: CGPoint(x: 40, y: 40),
            in: try render(SharePreviewCompositor.applying(regions: [warm], to: source), extent: extent)
        )

        XCTAssertGreaterThan(Int(coolPixel.blue) - Int(coolPixel.red), 15)
        XCTAssertGreaterThan(Int(warmPixel.red) - Int(warmPixel.blue), 15)
    }

    func testConfiguredBorderChangesOnlyMaskEdge() throws {
        let extent = CGRect(x: 0, y: 0, width: 100, height: 100)
        let source = CIImage(
            color: CIColor(red: 0.5, green: 0.5, blue: 0.5, alpha: 1)
        ).cropped(to: extent)
        var withoutBorder = MaskRegion(
            name: "border",
            mode: .window,
            normalizedRect: UnitRect(x: 0.2, y: 0.2, width: 0.6, height: 0.6),
            style: .frost,
            strength: 0.7,
            granularity: 0.5,
            tint: .warm,
            borderEnabled: false,
            cornerRadius: 0
        )
        let withoutImage = try render(
            SharePreviewCompositor.applying(regions: [withoutBorder], to: source),
            extent: extent
        )
        withoutBorder.borderEnabled = true
        let withImage = try render(
            SharePreviewCompositor.applying(regions: [withoutBorder], to: source),
            extent: extent
        )

        let edgeWithout = try pixel(at: CGPoint(x: 20, y: 50), in: withoutImage)
        let edgeWith = try pixel(at: CGPoint(x: 20, y: 50), in: withImage)
        let centerWithout = try pixel(at: CGPoint(x: 50, y: 50), in: withoutImage)
        let centerWith = try pixel(at: CGPoint(x: 50, y: 50), in: withImage)

        let edgeDifference = abs(Int(edgeWith.red) - Int(edgeWithout.red))
            + abs(Int(edgeWith.green) - Int(edgeWithout.green))
            + abs(Int(edgeWith.blue) - Int(edgeWithout.blue))
        XCTAssertGreaterThan(edgeDifference, 20)
        XCTAssertLessThanOrEqual(abs(Int(centerWith.red) - Int(centerWithout.red)), 2)
        XCTAssertLessThanOrEqual(abs(Int(centerWith.green) - Int(centerWithout.green)), 2)
        XCTAssertLessThanOrEqual(abs(Int(centerWith.blue) - Int(centerWithout.blue)), 2)
    }

    func testMosaicGranularityChangesPixelationIndependently() throws {
        let extent = CGRect(x: 0, y: 0, width: 120, height: 120)
        let source = try XCTUnwrap(CIFilter(
            name: "CICheckerboardGenerator",
            parameters: [
                "inputColor0": CIColor.white,
                "inputColor1": CIColor.black,
                "inputWidth": 5,
                "inputSharpness": 1
            ]
        )?.outputImage?.cropped(to: extent))
        var fine = MaskRegion(
            name: "fine",
            mode: .window,
            normalizedRect: .full,
            style: .mosaic,
            strength: 0.8,
            granularity: 0,
            tint: .neutral,
            borderEnabled: false,
            cornerRadius: 0
        )
        let fineImage = try render(
            SharePreviewCompositor.applying(regions: [fine], to: source),
            extent: extent
        )
        fine.granularity = 1
        let coarseImage = try render(
            SharePreviewCompositor.applying(regions: [fine], to: source),
            extent: extent
        )

        XCTAssertNotEqual(try imageData(fineImage), try imageData(coarseImage))
    }

    func testFrostGranularityChangesBlurIndependently() throws {
        let extent = CGRect(x: 0, y: 0, width: 120, height: 120)
        let source = try XCTUnwrap(CIFilter(
            name: "CICheckerboardGenerator",
            parameters: [
                "inputColor0": CIColor.white,
                "inputColor1": CIColor.black,
                "inputWidth": 4,
                "inputSharpness": 1
            ]
        )?.outputImage?.cropped(to: extent))
        var fine = MaskRegion(
            name: "fine frost",
            mode: .window,
            normalizedRect: .full,
            style: .frost,
            strength: 0.8,
            granularity: 0,
            tint: .neutral,
            borderEnabled: false,
            cornerRadius: 0
        )
        let fineImage = try render(
            SharePreviewCompositor.applying(regions: [fine], to: source),
            extent: extent
        )
        fine.granularity = 1
        let coarseImage = try render(
            SharePreviewCompositor.applying(regions: [fine], to: source),
            extent: extent
        )

        XCTAssertNotEqual(try imageData(fineImage), try imageData(coarseImage))
    }

    private func render(_ image: CIImage, extent: CGRect) throws -> CGImage {
        try XCTUnwrap(
            CIContext(options: [.useSoftwareRenderer: true]).createCGImage(image, from: extent)
        )
    }

    private func imageData(_ image: CGImage) throws -> Data {
        let data = try XCTUnwrap(image.dataProvider?.data)
        let bytes = try XCTUnwrap(CFDataGetBytePtr(data))
        return Data(bytes: bytes, count: CFDataGetLength(data))
    }

    private func pixel(at point: CGPoint, in image: CGImage) throws -> (red: UInt8, green: UInt8, blue: UInt8, alpha: UInt8) {
        guard let data = image.dataProvider?.data, let bytes = CFDataGetBytePtr(data) else {
            throw NSError(domain: "SharePreviewCompositorTests", code: 1)
        }
        let x = min(max(Int(point.x), 0), image.width - 1)
        let y = min(max(Int(point.y), 0), image.height - 1)
        let offset = y * image.bytesPerRow + x * 4
        return (bytes[offset], bytes[offset + 1], bytes[offset + 2], bytes[offset + 3])
    }
}
