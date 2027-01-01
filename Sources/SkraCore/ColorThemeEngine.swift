import CoreGraphics
import CoreImage
import CoreVideo
import IOSurface
import PDFKit

public struct PDFPageCropGeometry: Equatable, Sendable {
    public let cropBox: CGRect
    public let transform: CGAffineTransform
    public let rotatedRect: CGRect

    public init(cropBox: CGRect, transform: CGAffineTransform, rotatedRect: CGRect) {
        self.cropBox = cropBox
        self.transform = transform
        self.rotatedRect = rotatedRect
    }
}

public enum PDFPageRenderer {
    /// Computes and validates the cropBox, page transform, and rotated display rect for `page`.
    public static func cropGeometry(for page: PDFPage) throws -> PDFPageCropGeometry {
        let cropBox = page.bounds(for: .cropBox)
        let transform = page.transform(for: .cropBox)
        let rotatedRect = cropBox.applying(transform).standardized

        guard !cropBox.isNull,
              !cropBox.isEmpty,
              cropBox.origin.x.isFinite,
              cropBox.origin.y.isFinite,
              cropBox.size.width.isFinite,
              cropBox.size.height.isFinite,
              !rotatedRect.isNull,
              !rotatedRect.isEmpty,
              rotatedRect.origin.x.isFinite,
              rotatedRect.origin.y.isFinite,
              rotatedRect.width.isFinite,
              rotatedRect.height.isFinite,
              rotatedRect.width > 0,
              rotatedRect.height > 0
        else {
            throw SkraError.renderFailed(
                reason: "Page cropBox has empty or non-positive rotated bounds"
            )
        }

        return PDFPageCropGeometry(
            cropBox: cropBox,
            transform: transform,
            rotatedRect: rotatedRect
        )
    }

    /// Draws `page`'s rotated `.cropBox` into `targetRect` inside `context`, optionally clipping
    /// and prefilling with opaque white.
    public static func drawCroppedPage(
        _ page: PDFPage,
        geometry: PDFPageCropGeometry,
        in context: CGContext,
        targetRect: CGRect,
        prefillWhite: Bool = true,
        clipAndFillRects: [CGRect]? = nil
    ) {
        guard targetRect.width > 0, targetRect.height > 0 else { return }

        context.saveGState()
        if let clipRects = clipAndFillRects {
            context.clip(to: clipRects)
            if prefillWhite {
                context.setFillColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 1.0)
                context.fill(clipRects)
            }
        } else if prefillWhite {
            context.setFillColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 1.0)
            context.fill(targetRect)
        }

        context.translateBy(x: targetRect.minX, y: targetRect.minY)
        context.scaleBy(
            x: targetRect.width / geometry.rotatedRect.width,
            y: targetRect.height / geometry.rotatedRect.height
        )
        context.translateBy(x: -geometry.rotatedRect.minX, y: -geometry.rotatedRect.minY)
        page.draw(with: .cropBox, to: context)
        context.restoreGState()
    }

    /// Renders `page`'s rotated `.cropBox` into an opaque white-prefilled sRGB RGBA8 pixel buffer.
    public static func renderSRGBPixels(
        of page: PDFPage,
        geometry: PDFPageCropGeometry,
        width: Int,
        height: Int
    ) throws -> [UInt8] {
        guard width > 0, height > 0 else {
            throw SkraError.renderFailed(reason: "Bitmap dimensions must be positive")
        }

        var pixels = [UInt8](repeating: 255, count: height * width * 4)
        try pixels.withUnsafeMutableBytes { rawBuffer in
            guard let baseAddress = rawBuffer.baseAddress else {
                throw SkraError.renderFailed(
                    reason: "Failed to create \(width)x\(height) sRGB bitmap context"
                )
            }
            _ = try makeRenderedSRGBContext(
                of: page,
                geometry: geometry,
                width: width,
                height: height,
                data: baseAddress
            )
        }
        return pixels
    }

    /// Renders `page`'s rotated `.cropBox` into an opaque white-prefilled sRGB `CGImage`.
    public static func renderSRGBImage(
        of page: PDFPage,
        geometry: PDFPageCropGeometry,
        width: Int,
        height: Int
    ) throws -> CGImage {
        let ctx = try makeRenderedSRGBContext(
            of: page,
            geometry: geometry,
            width: width,
            height: height
        )
        guard let image = ctx.makeImage() else {
            throw SkraError.renderFailed(reason: "Failed to create CGImage from bitmap context")
        }
        return image
    }

    /// Renders `rect` (in page coordinates) without annotations, at `scale` pixels per point.
    public static func renderRegion(of page: PDFPage, rect: CGRect, scale: CGFloat = 3) throws -> CGImage {
        let geometry = try cropGeometry(for: page)
        let region = rect.intersection(geometry.cropBox).applying(geometry.transform).standardized
        guard region.width > 0, region.height > 0, let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(
                  data: nil,
                  width: Int(ceil(region.width * scale)),
                  height: Int(ceil(region.height * scale)),
                  bitsPerComponent: 8,
                  bytesPerRow: 0,
                  space: colorSpace,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              )
        else {
            throw SkraError.renderFailed(reason: "The selected area is outside the page")
        }
        let showedAnnotations = page.displaysAnnotations
        page.displaysAnnotations = false
        defer { page.displaysAnnotations = showedAnnotations }

        context.scaleBy(x: scale, y: scale)
        context.translateBy(x: -region.minX, y: -region.minY)
        drawCroppedPage(page, geometry: geometry, in: context, targetRect: geometry.rotatedRect)
        guard let image = context.makeImage() else {
            throw SkraError.renderFailed(reason: "Could not create the image")
        }
        return image
    }

    public struct PhotoImage: @unchecked Sendable {
        /// Layers show this as it is, while a `CGImage` is first converted on the main thread.
        public let surface: IOSurface
        /// Where the image belongs on the page as displayed, from 0 to 1 with the origin at the bottom left.
        public let region: CGRect
    }

    /// Draws only the parts of `page` inside `rects`, which are in page coordinates.
    /// - Parameter pagePixelSize: the size in pixels at which the whole page is displayed.
    public static func renderPhotos(of page: PDFPage, rects: [CGRect], pagePixelSize: CGSize) -> PhotoImage? {
        guard let geometry = try? cropGeometry(for: page), let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)
        else { return nil }
        let pageRect = CGRect(origin: .zero, size: pagePixelSize)
        let toPixels = geometry.transform
            .concatenating(CGAffineTransform(translationX: -geometry.rotatedRect.minX, y: -geometry.rotatedRect.minY))
            .concatenating(CGAffineTransform(
                scaleX: pagePixelSize.width / geometry.rotatedRect.width,
                y: pagePixelSize.height / geometry.rotatedRect.height
            ))
        let photos = rects.map { $0.applying(toPixels).standardized.intersection(pageRect) }
            .filter { !$0.isNull && $0.width >= 1 && $0.height >= 1 }
        guard let first = photos.first else { return nil }
        let bounds = photos.dropFirst().reduce(first) { $0.union($1) }.integral

        // shortcut: 16 megapixels per page, tile the image if photos look soft when zoomed in far.
        let scale = min(1, sqrt(16_000_000 / (bounds.width * bounds.height)))
        let width = max(1, Int(bounds.width * scale))
        let height = max(1, Int(bounds.height * scale))
        guard let surface = IOSurface(properties: [
            .width: width, .height: height, .bytesPerElement: 4, .pixelFormat: kCVPixelFormatType_32BGRA,
        ]) else { return nil }
        if let profile = colorSpace.copyPropertyList() {
            IOSurfaceSetValue(surface, kIOSurfaceColorSpace, profile)
        }
        surface.lock(options: [], seed: nil)
        defer { surface.unlock(options: [], seed: nil) }
        guard let context = CGContext(
            data: surface.baseAddress,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: surface.bytesPerRow,
            space: colorSpace,
            bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        ) else { return nil }
        context.clear(CGRect(x: 0, y: 0, width: width, height: height))
        context.interpolationQuality = .high
        context.scaleBy(x: scale, y: scale)
        context.translateBy(x: -bounds.minX, y: -bounds.minY)
        drawCroppedPage(page, geometry: geometry, in: context, targetRect: pageRect, clipAndFillRects: photos)
        // Form fields show what is typed in them, so leave them to the live page below.
        for field in page.annotations where field.type == "Widget" {
            context.clear(field.bounds.applying(toPixels))
        }
        return PhotoImage(surface: surface, region: CGRect(
            x: bounds.minX / pagePixelSize.width, y: bounds.minY / pagePixelSize.height,
            width: bounds.width / pagePixelSize.width, height: bounds.height / pagePixelSize.height
        ))
    }

    private static func makeRenderedSRGBContext(
        of page: PDFPage,
        geometry: PDFPageCropGeometry,
        width: Int,
        height: Int,
        data: UnsafeMutableRawPointer? = nil
    ) throws -> CGContext {
        guard width > 0, height > 0 else {
            throw SkraError.renderFailed(reason: "Bitmap dimensions must be positive")
        }
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) else {
            throw SkraError.renderFailed(reason: "Failed to create sRGB color space")
        }

        let bitmapInfo =
            CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
        guard let ctx = CGContext(
            data: data,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            throw SkraError.renderFailed(
                reason: "Failed to create \(width)x\(height) sRGB bitmap context"
            )
        }

        drawCroppedPage(
            page,
            geometry: geometry,
            in: ctx,
            targetRect: CGRect(x: 0, y: 0, width: width, height: height),
            prefillWhite: true
        )
        return ctx
    }

    /// Renders `page`'s rotated `.cropBox` into an opaque white-prefilled 8-bit grayscale pixel buffer.
    public static func renderGrayscalePixels(
        of page: PDFPage,
        geometry: PDFPageCropGeometry,
        width: Int,
        height: Int
    ) throws -> [UInt8] {
        guard width > 0, height > 0 else {
            throw SkraError.renderFailed(reason: "Bitmap dimensions must be positive")
        }

        var pixels = [UInt8](repeating: 255, count: width * height)
        let colorSpace = CGColorSpaceCreateDeviceGray()
        let rendered: Bool = pixels.withUnsafeMutableBytes { rawBuffer in
            guard let baseAddress = rawBuffer.baseAddress,
                  let ctx = CGContext(
                      data: baseAddress,
                      width: width,
                      height: height,
                      bitsPerComponent: 8,
                      bytesPerRow: width,
                      space: colorSpace,
                      bitmapInfo: CGImageAlphaInfo.none.rawValue
                  )
            else {
                return false
            }

            ctx.setFillColor(gray: 1.0, alpha: 1.0)
            ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
            drawCroppedPage(
                page,
                geometry: geometry,
                in: ctx,
                targetRect: CGRect(x: 0, y: 0, width: width, height: height),
                prefillWhite: false
            )
            return true
        }

        guard rendered else {
            throw SkraError.renderFailed(reason: "Failed to create grayscale bitmap context")
        }
        return pixels
    }

    /// Renders a themed, aspect-fit thumbnail `CGImage` for `page`, optionally overriding its
    /// `.cropBox`, computing `isDarkPage` when `darkPageOverride == nil`, and preserving photo
    /// cutouts in Dark mode using `cacheKey` when provided.
    public static func renderThemedThumbnail(
        of page: PDFPage,
        cropBoxOverride: CGRect? = nil,
        maxPixelSize: CGSize,
        theme: ColorTheme,
        darkPageOverride: Bool? = nil,
        preservePhotos: Bool,
        cacheKey: PageCacheKey? = nil,
        colorThemeEngine: ColorThemeEngine,
        pageImageScanner: PageImageScanner,
        ciContext: CIContext
    ) -> CGImage? {
        let originalCropBox = page.bounds(for: .cropBox)
        let appliedOverride: Bool
        if let cropBoxOverride,
           !cropBoxOverride.isNull,
           !cropBoxOverride.isEmpty,
           cropBoxOverride.origin.x.isFinite,
           cropBoxOverride.origin.y.isFinite,
           cropBoxOverride.size.width.isFinite,
           cropBoxOverride.size.height.isFinite
        {
            page.setBounds(cropBoxOverride, for: .cropBox)
            appliedOverride = true
        } else {
            appliedOverride = false
        }
        defer {
            if appliedOverride {
                page.setBounds(originalCropBox, for: .cropBox)
            }
        }

        guard let geometry = try? cropGeometry(for: page),
              let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)
        else {
            return nil
        }

        let rotatedRect = geometry.rotatedRect
        let maxW = max(16.0, maxPixelSize.width)
        let maxH = max(16.0, maxPixelSize.height)
        let scale = min(maxW / rotatedRect.width, maxH / rotatedRect.height)
        let pixelW = max(1, Int(ceil(rotatedRect.width * scale)))
        let pixelH = max(1, Int(ceil(rotatedRect.height * scale)))

        guard let baseImage = try? renderSRGBImage(
            of: page,
            geometry: geometry,
            width: pixelW,
            height: pixelH
        ) else {
            return nil
        }

        let isAlreadyDark: Bool
        if theme == .dark {
            if let override = darkPageOverride {
                isAlreadyDark = override
            } else {
                isAlreadyDark = (try? colorThemeEngine.isDarkPage(page)) ?? false
            }
        } else {
            isAlreadyDark = false
        }

        if theme == .light || (theme == .dark && isAlreadyDark) {
            return baseImage
        }

        var preservedRects: [CGRect] = []
        if theme == .dark && !isAlreadyDark && preservePhotos {
            let scaleX = CGFloat(pixelW) / rotatedRect.width
            let scaleY = CGFloat(pixelH) / rotatedRect.height
            let pdfRects = pageImageScanner.photoRects(on: page, cacheKey: cacheKey)
            preservedRects = pdfRects.compactMap { rect in
                let displayRect = rect.applying(geometry.transform).standardized
                let pixelRect = CGRect(
                    x: (displayRect.minX - rotatedRect.minX) * scaleX,
                    y: (displayRect.minY - rotatedRect.minY) * scaleY,
                    width: displayRect.width * scaleX,
                    height: displayRect.height * scaleY
                ).standardized
                return pixelRect.isEmpty ? nil : pixelRect
            }
        }

        let ciInput = CIImage(cgImage: baseImage)
        guard let themedCI = try? colorThemeEngine.renderThemedImage(
            ciInput,
            theme: theme,
            isAlreadyDarkPage: isAlreadyDark,
            preservedImageRects: preservedRects
        ) else {
            return baseImage
        }

        return ciContext.createCGImage(
            themedCI,
            from: themedCI.extent,
            format: .RGBA8,
            colorSpace: colorSpace
        ) ?? baseImage
    }
}

public struct ThemePalette: Equatable, Sendable {
    public let theme: ColorTheme
    public let background: RGBAColor
    public let foreground: RGBAColor

    public init(theme: ColorTheme, background: RGBAColor, foreground: RGBAColor) {
        self.theme = theme
        self.background = background
        self.foreground = foreground
    }
}

public final class ColorThemeEngine: Sendable {
    public static let darkPageLuminanceThreshold: Double = 0.35

    public init() {}

    public func palette(for theme: ColorTheme) -> ThemePalette {
        switch theme {
        case .light:
            return ThemePalette(
                theme: .light,
                background: RGBAColor(r: 1.0, g: 1.0, b: 1.0, a: 1.0),
                foreground: RGBAColor(r: 0.0, g: 0.0, b: 0.0, a: 1.0)
            )
        case .dark:
            return ThemePalette(
                theme: .dark,
                background: RGBAColor(r: 26.0 / 255.0, g: 26.0 / 255.0, b: 30.0 / 255.0, a: 1.0),
                foreground: RGBAColor(r: 229.0 / 255.0, g: 229.0 / 255.0, b: 231.0 / 255.0, a: 1.0)
            )
        case .sepia:
            return ThemePalette(
                theme: .sepia,
                background: RGBAColor(r: 244.0 / 255.0, g: 236.0 / 255.0, b: 216.0 / 255.0, a: 1.0),
                foreground: RGBAColor(r: 43.0 / 255.0, g: 35.0 / 255.0, b: 24.0 / 255.0, a: 1.0)
            )
        case .softPaper:
            return ThemePalette(
                theme: .softPaper,
                background: RGBAColor(r: 250.0 / 255.0, g: 248.0 / 255.0, b: 245.0 / 255.0, a: 1.0),
                foreground: RGBAColor(r: 28.0 / 255.0, g: 28.0 / 255.0, b: 30.0 / 255.0, a: 1.0)
            )
        }
    }

    public func makeContentFilters(
        for theme: ColorTheme,
        isAlreadyDarkPage: Bool = false
    ) -> [CIFilter] {
        switch theme {
        case .light:
            return []

        case .dark:
            if isAlreadyDarkPage {
                return []
            }
            let p = palette(for: .dark)
            guard let toSRGB = makeFilter("CILinearToSRGBToneCurve"),
                  let invert = makeFilter("CIColorInvert"),
                  let hueAdjust = makeFilter("CIHueAdjust"),
                  let matrix = makeRemapMatrix(zero: p.background, one: p.foreground),
                  let toLinear = makeFilter("CISRGBToneCurveToLinear")
            else {
                return []
            }

            hueAdjust.setValue(Double.pi, forKey: kCIInputAngleKey)
            return [toSRGB, invert, hueAdjust, matrix, toLinear]

        case .sepia, .softPaper:
            let p = palette(for: theme)
            guard let toSRGB = makeFilter("CILinearToSRGBToneCurve"),
                  let matrix = makeRemapMatrix(zero: p.foreground, one: p.background),
                  let toLinear = makeFilter("CISRGBToneCurveToLinear")
            else {
                return []
            }

            return [toSRGB, matrix, toLinear]
        }
    }

    public func renderThemedImage(
        _ input: CIImage,
        theme: ColorTheme,
        isAlreadyDarkPage: Bool = false,
        preservedImageRects: [CGRect] = []
    ) throws -> CIImage {
        let extent = input.extent
        guard !extent.isNull,
              !extent.isEmpty,
              !extent.isInfinite,
              extent.origin.x.isFinite,
              extent.origin.y.isFinite,
              extent.size.width.isFinite,
              extent.size.height.isFinite,
              extent.width > 0,
              extent.height > 0
        else {
            throw SkraError.invalidInput(
                field: "input",
                reason: "Input image extent must be finite and non-empty"
            )
        }

        for rect in preservedImageRects {
            guard rect.origin.x.isFinite,
                  rect.origin.y.isFinite,
                  rect.size.width.isFinite,
                  rect.size.height.isFinite
            else {
                throw SkraError.invalidInput(
                    field: "preservedImageRects",
                    reason: "Preserved image rects must have finite origin and size"
                )
            }
        }

        let filters = makeContentFilters(for: theme, isAlreadyDarkPage: isAlreadyDarkPage)
        guard !filters.isEmpty else {
            return input
        }

        var themed = input
        for filter in filters {
            filter.setValue(themed, forKey: kCIInputImageKey)
            guard let output = filter.outputImage else {
                throw SkraError.renderFailed(
                    reason: "Core Image filter \(filter.name) produced no output"
                )
            }
            themed = output
        }
        themed = themed.cropped(to: extent)

        guard theme == .dark, !isAlreadyDarkPage, !preservedImageRects.isEmpty else {
            return themed
        }

        var clampedRects: [CGRect] = []
        clampedRects.reserveCapacity(preservedImageRects.count)
        for rect in preservedImageRects {
            let clamped = rect.standardized.intersection(extent)
            if !clamped.isNull && !clamped.isEmpty && clamped.width > 0 && clamped.height > 0 {
                clampedRects.append(clamped)
            }
        }

        guard !clampedRects.isEmpty else {
            return themed
        }

        let mask = buildMask(for: clampedRects, extent: extent)
        guard let blend = makeFilter("CIBlendWithMask") else {
            throw SkraError.renderFailed(reason: "Failed to create CIBlendWithMask filter")
        }
        blend.setValue(input, forKey: kCIInputImageKey)
        blend.setValue(themed, forKey: kCIInputBackgroundImageKey)
        blend.setValue(mask, forKey: kCIInputMaskImageKey)

        guard let blended = blend.outputImage else {
            throw SkraError.renderFailed(reason: "CIBlendWithMask produced no output")
        }
        return blended.cropped(to: extent)
    }

    public func medianLuminance(of page: PDFPage) throws -> Double {
        let geometry = try PDFPageRenderer.cropGeometry(for: page)
        let width = 32
        let height = 32
        let bytesPerPixel = 4
        let pixels = try PDFPageRenderer.renderSRGBPixels(
            of: page,
            geometry: geometry,
            width: width,
            height: height
        )

        let pixelCount = width * height
        var luminances = [Double]()
        luminances.reserveCapacity(pixelCount)
        for i in 0..<pixelCount {
            let offset = i * bytesPerPixel
            let r = Double(pixels[offset]) / 255.0
            let g = Double(pixels[offset + 1]) / 255.0
            let b = Double(pixels[offset + 2]) / 255.0
            luminances.append(0.2126 * r + 0.7152 * g + 0.0722 * b)
        }

        luminances.sort()
        let mid = pixelCount / 2
        let median = (luminances[mid - 1] + luminances[mid]) * 0.5
        return min(1.0, max(0.0, median))
    }

    public func isDarkPage(_ page: PDFPage) throws -> Bool {
        try medianLuminance(of: page) < Self.darkPageLuminanceThreshold
    }

    private func makeRemapMatrix(zero: RGBAColor, one: RGBAColor) -> CIFilter? {
        guard let matrix = makeFilter("CIColorMatrix") else { return nil }
        matrix.setValue(
            CIVector(x: CGFloat(one.r - zero.r), y: 0, z: 0, w: CGFloat(zero.r)),
            forKey: "inputRVector"
        )
        matrix.setValue(
            CIVector(x: 0, y: CGFloat(one.g - zero.g), z: 0, w: CGFloat(zero.g)),
            forKey: "inputGVector"
        )
        matrix.setValue(
            CIVector(x: 0, y: 0, z: CGFloat(one.b - zero.b), w: CGFloat(zero.b)),
            forKey: "inputBVector"
        )
        matrix.setValue(CIVector(x: 0, y: 0, z: 0, w: 1), forKey: "inputAVector")
        matrix.setValue(CIVector(x: 0, y: 0, z: 0, w: 0), forKey: "inputBiasVector")
        return matrix
    }

    private func makeFilter(_ name: String) -> CIFilter? {
        guard let filter = CIFilter(name: name) else { return nil }
        filter.setDefaults()
        return filter
    }

    private func buildMask(for rects: [CGRect], extent: CGRect) -> CIImage {
        let white = CIImage(color: CIColor(red: 1, green: 1, blue: 1, alpha: 1))
        let blackBackground = CIImage(color: CIColor(red: 0, green: 0, blue: 0, alpha: 1))
            .cropped(to: extent)

        var layers = rects.map { white.cropped(to: $0) }
        while layers.count > 1 {
            var next: [CIImage] = []
            next.reserveCapacity((layers.count + 1) / 2)
            var idx = 0
            while idx < layers.count {
                if idx + 1 < layers.count {
                    next.append(layers[idx + 1].composited(over: layers[idx]))
                } else {
                    next.append(layers[idx])
                }
                idx += 2
            }
            layers = next
        }

        return layers[0].composited(over: blackBackground).cropped(to: extent)
    }
}
