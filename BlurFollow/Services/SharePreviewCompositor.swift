import CoreImage
import os

enum SharePreviewCompositor {
    /// Effects have a stable order per revision. Only opaque redactions
    /// can be prepared independently of a captured image.
    struct PreparedMasks: Sendable {
        fileprivate let effects: [MaskRegion]
        fileprivate let redactions: Redactions?
        var isEmpty: Bool { effects.isEmpty && redactions == nil }

        init(_ regions: [MaskRegion]) {
            let rects = regions.compactMap { $0.isEnabled && $0.style == .redact ? $0.normalizedRect : nil }
            redactions = rects.isEmpty ? nil : Redactions(rects: rects)
            effects = regions.filter { $0.isEnabled && $0.style != .redact }.sorted {
                maskStrengthRank($0.style) < maskStrengthRank($1.style)
            }
        }
    }

    /// One constant-color layer per revision and exact geometry. Never
    /// cache a source image, a sampled effect, or the composited result.
    fileprivate final class Redactions: Sendable {
        private let rects: [UnitRect]

        private struct Layer {
            let extent: CGRect
            let container: CGRect
            let image: CIImage
            let coversFrame: Bool

            func over(_ input: CIImage) -> CIImage {
                coversFrame ? image : image.composited(over: input)
            }
        }

        private let latest = OSAllocatedUnfairLock(initialState: Layer?.none)

        init(rects: [UnitRect]) {
            self.rects = rects
        }

        func applying(to input: CIImage, extent: CGRect, container: CGRect, requireAll: Bool) -> CIImage? {
            if let hit = latest.withLock({ $0 }),
               hit.extent == extent, hit.container == container {
                return hit.over(input)
            }

            let solid = SharePreviewCompositor.coverColor.cropped(to: extent)
            var composite: CIImage?
            var complete = true
            var coversFrame = false
            for rect in rects {
                let selected = rect.rect(in: container).intersection(container)
                guard selected.width > 1, selected.height > 1 else {
                    if requireAll { return nil }
                    complete = false
                    continue
                }
                // Even after a full cover, validate all remaining selections.
                if coversFrame { continue }
                let coverage = selected.integral.intersection(extent)
                if coverage == extent {
                    composite = solid
                    coversFrame = true
                } else {
                    let next = solid.cropped(to: coverage)
                    composite = composite.map { next.composited(over: $0) } ?? next
                }
            }
            guard let composite else { return input }
            let layer = Layer(extent: extent, container: container, image: composite, coversFrame: coversFrame)
            if complete { latest.withLock { $0 = layer } }
            return layer.over(input)
        }
    }

    static func applyingValidated(
        regions: [MaskRegion],
        to source: CIImage,
        contentRect: CGRect,
        appearanceScale: CGFloat = 1
    ) -> CIImage? {
        applyingValidated(masks: PreparedMasks(regions), to: source,
                          contentRect: contentRect, appearanceScale: appearanceScale)
    }

    static func applyingValidated(
        masks: PreparedMasks,
        to source: CIImage,
        contentRect: CGRect,
        appearanceScale: CGFloat = 1
    ) -> CIImage? {
        guard !masks.isEmpty else { return nil }
        return composite(masks, to: source, contentRect: contentRect,
                         appearanceScale: appearanceScale, requireAll: true)
    }

    static func applying(
        regions: [MaskRegion],
        to source: CIImage,
        contentRect: CGRect? = nil,
        appearanceScale: CGFloat = 1
    ) -> CIImage {
        composite(PreparedMasks(regions), to: source, contentRect: contentRect ?? source.extent,
                  appearanceScale: appearanceScale, requireAll: false) ?? blocked(source)
    }

    private static func composite(
        _ masks: PreparedMasks, to source: CIImage, contentRect: CGRect,
        appearanceScale: CGFloat, requireAll: Bool
    ) -> CIImage? {
        let extent = source.extent
        guard SharePreviewFrameGeometry.hasUsableBounds(contentRect),
              SharePreviewFrameGeometry.hasUsableBounds(extent),
              appearanceScale.isFinite, appearanceScale > 0 else { return nil }
        let container = contentRect.intersection(extent)
        guard container.width > 1, container.height > 1 else { return nil }
        var result = source
        for region in masks.effects {
            let maskRect = region.normalizedRect.rect(in: container).intersection(container)
            guard maskRect.width > 1, maskRect.height > 1 else {
                if requireAll { return nil }
                continue
            }
            // Each effect consumes the previous result. Opaque covers go last.
            let maskedImage = effectImage(
                for: region,
                source: result,
                maskRect: maskRect,
                extent: extent,
                appearanceScale: appearanceScale
            )
            let mask = roundedMask(
                rect: maskRect,
                cornerRadius: CGFloat(region.cornerRadius) * appearanceScale,
                extent: extent
            )
            result = maskedImage.applyingFilter(
                "CIBlendWithMask",
                parameters: [
                    kCIInputBackgroundImageKey: result,
                    kCIInputMaskImageKey: mask
                ]
            )
            if region.borderEnabled {
                result = applyingBorder(
                    to: result,
                    region: region,
                    maskRect: maskRect,
                    extent: extent,
                    appearanceScale: appearanceScale
                )
            }
        }
        if let redactions = masks.redactions {
            guard let covered = redactions.applying(
                to: result, extent: extent, container: container, requireAll: requireAll
            ) else { return nil }
            result = covered
        }
        return result.cropped(to: extent)
    }

    private static var coverColor: CIImage {
        CIImage(color: CIColor(red: 0.035, green: 0.04, blue: 0.07, alpha: 1))
    }

    static func blocked(_ source: CIImage) -> CIImage {
        coverColor.cropped(to: source.extent)
    }

    private static func maskStrengthRank(_ style: MaskStyle) -> Int {
        switch style {
        case .frost: return 0
        case .mosaic: return 1
        case .redact: return 2
        }
    }

    private static func effectImage(
        for region: MaskRegion,
        source: CIImage,
        maskRect: CGRect,
        extent: CGRect,
        appearanceScale: CGFloat
    ) -> CIImage {
        let logicalMaskSize = CGSize(
            width: maskRect.width / appearanceScale,
            height: maskRect.height / appearanceScale
        )
        func visualParameters() -> MaskVisualParameters {
            MaskVisualParameters.resolve(
                strength: region.strength,
                granularity: region.granularity,
                maskSize: logicalMaskSize
            )
        }
        switch region.style {
        case .frost:
            let parameters = visualParameters()
            let blurred = source
                .clampedToExtent()
                .applyingFilter(
                    "CIGaussianBlur",
                    parameters: [
                        kCIInputRadiusKey:
                            (6 + parameters.frostAdditionalBlurRadius) * Double(appearanceScale)
                    ]
                )
                .cropped(to: extent)
            return styledEffect(
                blurred,
                over: source,
                tint: region.tint,
                effectOpacity: parameters.frostEffectOpacity,
                tintOpacity: parameters.frostTintOpacity,
                extent: extent
            )
        case .mosaic:
            let parameters = visualParameters()
            let pixelated = source.applyingFilter(
                "CIPixellate",
                parameters: [
                    kCIInputScaleKey: parameters.mosaicCellSize * Double(appearanceScale),
                    kCIInputCenterKey: CIVector(x: extent.midX, y: extent.midY)
                ]
            ).cropped(to: extent)
            return styledEffect(
                pixelated,
                over: source,
                tint: region.tint,
                effectOpacity: parameters.mosaicOpacity,
                tintOpacity: parameters.frostTintOpacity,
                extent: extent
            )
        case .redact:
            return blocked(source)
        }
    }

    private static func styledEffect(
        _ effect: CIImage,
        over source: CIImage,
        tint: MaskTint,
        effectOpacity: Double,
        tintOpacity: Double,
        extent: CGRect
    ) -> CIImage {
        let opacity = min(max(effectOpacity, 0), 1)
        let blendMask = CIImage(color: CIColor(
            red: CGFloat(opacity),
            green: CGFloat(opacity),
            blue: CGFloat(opacity),
            alpha: 1
        )).cropped(to: extent)
        let blended = effect.applyingFilter(
            "CIBlendWithMask",
            parameters: [
                kCIInputBackgroundImageKey: source,
                kCIInputMaskImageKey: blendMask
            ]
        )

        let components = tint.components
        let tintImage = CIImage(color: CIColor(
            red: CGFloat(components.red),
            green: CGFloat(components.green),
            blue: CGFloat(components.blue),
            alpha: CGFloat(min(max(tintOpacity, 0), 1))
        )).cropped(to: extent)
        return tintImage.composited(over: blended).cropped(to: extent)
    }

    private static func applyingBorder(
        to image: CIImage,
        region: MaskRegion,
        maskRect: CGRect,
        extent: CGRect,
        appearanceScale: CGFloat
    ) -> CIImage {
        let width = min(
            max(0.5, appearanceScale),
            min(maskRect.width, maskRect.height) / 2
        )
        let innerRect = maskRect.insetBy(dx: width, dy: width)
        guard innerRect.width > 0, innerRect.height > 0 else { return image }

        let outerMask = roundedMask(
            rect: maskRect,
            cornerRadius: CGFloat(region.cornerRadius) * appearanceScale,
            extent: extent
        )
        let innerBlack = roundedRectangle(
            rect: innerRect,
            cornerRadius: max(0, CGFloat(region.cornerRadius) * appearanceScale - width),
            color: .black
        )
        let borderMask = innerBlack.composited(over: outerMask).cropped(to: extent)
        let tint = region.tint.components
        let border = CIImage(color: CIColor(
            red: CGFloat(min(1, tint.red * 1.4 + 0.18)),
            green: CGFloat(min(1, tint.green * 1.4 + 0.18)),
            blue: CGFloat(min(1, tint.blue * 1.4 + 0.18)),
            alpha: 0.82
        )).cropped(to: extent)
        return border.applyingFilter(
            "CIBlendWithMask",
            parameters: [
                kCIInputBackgroundImageKey: image,
                kCIInputMaskImageKey: borderMask
            ]
        ).cropped(to: extent)
    }

    private static func roundedMask(
        rect: CGRect,
        cornerRadius: CGFloat,
        extent: CGRect
    ) -> CIImage {
        let background = CIImage(color: .black).cropped(to: extent)
        return roundedRectangle(rect: rect, cornerRadius: cornerRadius, color: .white)
            .composited(over: background)
            .cropped(to: extent)
    }

    private static func roundedRectangle(
        rect: CGRect,
        cornerRadius: CGFloat,
        color: CIColor
    ) -> CIImage {
        guard cornerRadius > 0,
              let generated = CIFilter(
                name: "CIRoundedRectangleGenerator",
                parameters: [
                    "inputExtent": CIVector(cgRect: rect),
                    "inputRadius": min(cornerRadius, min(rect.width, rect.height) / 2),
                    "inputColor": color
                ]
              )?.outputImage else {
            return CIImage(color: color).cropped(to: rect)
        }
        return generated.cropped(to: rect)
    }
}

enum SharePreviewFrameGeometry {
    /// CGRect's width and height accessors standardize reversed dimensions.
    /// Check the raw sizes and both far edges before clipping or scaling.
    static func hasUsableBounds(_ rect: CGRect) -> Bool {
        guard rect.size.width > 0, rect.size.height > 0, !rect.isInfinite else { return false }
        let right = rect.origin.x + rect.size.width
        let top = rect.origin.y + rect.size.height
        return right.isFinite && top.isFinite && right > rect.origin.x && top > rect.origin.y
    }

    /// Converts point-sized mask appearance values into the stream's output pixels.
    static func appearanceScale(
        scaleFactor: CGFloat,
        contentScale: CGFloat
    ) -> CGFloat? {
        guard scaleFactor.isFinite, contentScale.isFinite,
              (1...4).contains(scaleFactor), contentScale > 0 else { return nil }
        let result = scaleFactor * contentScale
        return result.isFinite && result > 0 ? result : nil
    }

    /// ScreenCaptureKit reports contentRect in logical points in the output surface and
    /// scaleFactor as output pixels per point. Convert that metadata to the CIImage pixel space.
    /// Invalid or materially clipped metadata returns nil so callers render a full cover.
    static func contentPixelRect(
        contentRectInPoints: CGRect,
        scaleFactor: CGFloat,
        extent: CGRect
    ) -> CGRect? {
        guard hasUsableBounds(contentRectInPoints), hasUsableBounds(extent),
              (1...4).contains(scaleFactor) else { return nil }

        let pixelRect = CGRect(
            x: extent.minX + contentRectInPoints.minX * scaleFactor,
            y: extent.minY + contentRectInPoints.minY * scaleFactor,
            width: contentRectInPoints.width * scaleFactor,
            height: contentRectInPoints.height * scaleFactor
        )
        guard hasUsableBounds(pixelRect) else { return nil }
        let clipped = pixelRect.intersection(extent)
        guard !clipped.isNull, clipped.width > 1, clipped.height > 1 else { return nil }

        let originalArea = pixelRect.width * pixelRect.height
        let retainedArea = clipped.width * clipped.height
        guard originalArea.isFinite, originalArea > 0, retainedArea / originalArea >= 0.995 else { return nil }
        return clipped.integral
    }
}
