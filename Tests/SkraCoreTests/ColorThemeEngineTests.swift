import CoreGraphics
import CoreImage
import Foundation
import PDFKit
import SkraCore
import Testing

@Suite("ColorThemeEngine Tests")
struct ColorThemeEngineTests {
    private let sRGBColorSpace = CGColorSpace(name: CGColorSpace.sRGB)!

    private func makeSRGBImage(
        width: Int = 32,
        height: Int = 32,
        baseRGBA: (UInt8, UInt8, UInt8, UInt8),
        patch: (rect: CGRect, rgba: (UInt8, UInt8, UInt8, UInt8))? = nil
    ) throws -> CIImage {
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue
        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: sRGBColorSpace,
            bitmapInfo: bitmapInfo
        ), let ptr = ctx.data?.assumingMemoryBound(to: UInt8.self) else {
            throw SkraError.renderFailed(reason: "Failed to allocate sRGB test bitmap")
        }

        for row in 0..<height {
            let ciY = CGFloat(height - 1 - row) + 0.5
            for col in 0..<width {
                let ciX = CGFloat(col) + 0.5
                let chosen: (UInt8, UInt8, UInt8, UInt8)
                if let patch, patch.rect.contains(CGPoint(x: ciX, y: ciY)) {
                    chosen = patch.rgba
                } else {
                    chosen = baseRGBA
                }
                let offset = (row * width + col) * 4
                ptr[offset + 0] = chosen.0
                ptr[offset + 1] = chosen.1
                ptr[offset + 2] = chosen.2
                ptr[offset + 3] = chosen.3
            }
        }

        let cgImage = try #require(ctx.makeImage())
        return CIImage(cgImage: cgImage)
    }

    private func sampleSRGBPixel(from image: CIImage, at point: CGPoint) -> (r: Double, g: Double, b: Double, a: Double) {
        let ciContext = CIContext()
        var bytes = [UInt8](repeating: 0, count: 4)
        ciContext.render(
            image,
            toBitmap: &bytes,
            rowBytes: 4,
            bounds: CGRect(x: floor(point.x), y: floor(point.y), width: 1, height: 1),
            format: .RGBA8,
            colorSpace: sRGBColorSpace
        )
        return (
            Double(bytes[0]) / 255.0,
            Double(bytes[1]) / 255.0,
            Double(bytes[2]) / 255.0,
            Double(bytes[3]) / 255.0
        )
    }

    private func makeTestPDFPage(
        size: CGSize = CGSize(width: 400, height: 500),
        backgroundFillRGB: (CGFloat, CGFloat, CGFloat)?,
        smallInkRect: CGRect? = nil,
        rotation: Int = 0
    ) throws -> PDFPage {
        let data = NSMutableData()
        let consumer = try #require(CGDataConsumer(data: data as CFMutableData))
        var mediaBox = CGRect(origin: .zero, size: size)
        let ctx = try #require(CGContext(consumer: consumer, mediaBox: &mediaBox, nil))
        ctx.beginPDFPage(nil)
        if let bg = backgroundFillRGB {
            ctx.setFillColor(
                CGColor(
                    colorSpace: sRGBColorSpace,
                    components: [bg.0, bg.1, bg.2, 1.0]
                )!
            )
            ctx.fill(mediaBox)
        }
        if let ink = smallInkRect {
            ctx.setFillColor(
                CGColor(
                    colorSpace: sRGBColorSpace,
                    components: [0.05, 0.05, 0.05, 1.0]
                )!
            )
            ctx.fill(ink)
        }
        ctx.endPDFPage()
        ctx.closePDF()

        let doc = try #require(PDFDocument(data: data as Data))
        let page = try #require(doc.page(at: 0))
        page.rotation = rotation
        return page
    }

    @Test("Palette hex values and luminance threshold match specification")
    func paletteValuesAndThreshold() {
        #expect(ColorThemeEngine.darkPageLuminanceThreshold == 0.35)
        let engine = ColorThemeEngine()
        let eps = 1e-9

        let light = engine.palette(for: .light)
        #expect(light.theme == .light)
        #expect(abs(light.background.r - 1.0) < eps && abs(light.background.g - 1.0) < eps && abs(light.background.b - 1.0) < eps)
        #expect(abs(light.foreground.r - 0.0) < eps && abs(light.foreground.g - 0.0) < eps && abs(light.foreground.b - 0.0) < eps)

        let dark = engine.palette(for: .dark)
        #expect(dark.theme == .dark)
        #expect(abs(dark.background.r - 26.0 / 255.0) < eps)
        #expect(abs(dark.background.g - 26.0 / 255.0) < eps)
        #expect(abs(dark.background.b - 30.0 / 255.0) < eps)
        #expect(abs(dark.foreground.r - 229.0 / 255.0) < eps)
        #expect(abs(dark.foreground.g - 229.0 / 255.0) < eps)
        #expect(abs(dark.foreground.b - 231.0 / 255.0) < eps)

        let sepia = engine.palette(for: .sepia)
        #expect(sepia.theme == .sepia)
        #expect(abs(sepia.background.r - 244.0 / 255.0) < eps)
        #expect(abs(sepia.background.g - 236.0 / 255.0) < eps)
        #expect(abs(sepia.background.b - 216.0 / 255.0) < eps)
        #expect(abs(sepia.foreground.r - 43.0 / 255.0) < eps)
        #expect(abs(sepia.foreground.g - 35.0 / 255.0) < eps)
        #expect(abs(sepia.foreground.b - 24.0 / 255.0) < eps)

        let soft = engine.palette(for: .softPaper)
        #expect(soft.theme == .softPaper)
        #expect(abs(soft.background.r - 250.0 / 255.0) < eps)
        #expect(abs(soft.background.g - 248.0 / 255.0) < eps)
        #expect(abs(soft.background.b - 245.0 / 255.0) < eps)
        #expect(abs(soft.foreground.r - 28.0 / 255.0) < eps)
        #expect(abs(soft.foreground.g - 28.0 / 255.0) < eps)
        #expect(abs(soft.foreground.b - 30.0 / 255.0) < eps)
    }

    @Test("makeContentFilters returns empty/non-empty chains across all themes and isAlreadyDarkPage flags")
    func makeContentFiltersMatrix() {
        let engine = ColorThemeEngine()

        #expect(engine.makeContentFilters(for: .light, isAlreadyDarkPage: false).isEmpty)
        #expect(engine.makeContentFilters(for: .light, isAlreadyDarkPage: true).isEmpty)

        let darkActive = engine.makeContentFilters(for: .dark, isAlreadyDarkPage: false)
        #expect(!darkActive.isEmpty)
        #expect(darkActive.first?.name == "CILinearToSRGBToneCurve")
        #expect(darkActive.last?.name == "CISRGBToneCurveToLinear")

        #expect(engine.makeContentFilters(for: .dark, isAlreadyDarkPage: true).isEmpty)

        for warmTheme in [ColorTheme.sepia, ColorTheme.softPaper] {
            for alreadyDark in [false, true] {
                let filters = engine.makeContentFilters(for: warmTheme, isAlreadyDarkPage: alreadyDark)
                #expect(!filters.isEmpty)
                #expect(filters.first?.name == "CILinearToSRGBToneCurve")
                #expect(filters.last?.name == "CISRGBToneCurveToLinear")
            }
        }
    }

    @Test("sRGB white, black, blue hue preservation, and premultiplied transparent alpha map accurately across themes")
    func sRGBColorMappingAndZeroTransparentGlow() throws {
        let engine = ColorThemeEngine()
        let tol = 0.05

        let whiteImg = try makeSRGBImage(baseRGBA: (255, 255, 255, 255))
        let blackImg = try makeSRGBImage(baseRGBA: (0, 0, 0, 255))
        let blueImg = try makeSRGBImage(baseRGBA: (0, 0, 255, 255))
        let transparentImg = try makeSRGBImage(baseRGBA: (0, 0, 0, 0))
        let center = CGPoint(x: 16, y: 16)

        let darkWhite = sampleSRGBPixel(from: try engine.renderThemedImage(whiteImg, theme: .dark), at: center)
        #expect(abs(darkWhite.r - 26.0 / 255.0) <= tol)
        #expect(abs(darkWhite.g - 26.0 / 255.0) <= tol)
        #expect(abs(darkWhite.b - 30.0 / 255.0) <= tol)
        #expect(darkWhite.a >= 0.98)

        let darkBlack = sampleSRGBPixel(from: try engine.renderThemedImage(blackImg, theme: .dark), at: center)
        #expect(abs(darkBlack.r - 229.0 / 255.0) <= tol)
        #expect(abs(darkBlack.g - 229.0 / 255.0) <= tol)
        #expect(abs(darkBlack.b - 231.0 / 255.0) <= tol)
        #expect(darkBlack.a >= 0.98)

        let darkBlue = sampleSRGBPixel(from: try engine.renderThemedImage(blueImg, theme: .dark), at: center)
        #expect(darkBlue.b > darkBlue.r)
        #expect(darkBlue.b > darkBlue.g)

        let darkSkipped = sampleSRGBPixel(
            from: try engine.renderThemedImage(blackImg, theme: .dark, isAlreadyDarkPage: true),
            at: center
        )
        #expect(darkSkipped.r <= tol && darkSkipped.g <= tol && darkSkipped.b <= tol)

        let sepiaWhite = sampleSRGBPixel(from: try engine.renderThemedImage(whiteImg, theme: .sepia), at: center)
        #expect(abs(sepiaWhite.r - 244.0 / 255.0) <= tol)
        #expect(abs(sepiaWhite.g - 236.0 / 255.0) <= tol)
        #expect(abs(sepiaWhite.b - 216.0 / 255.0) <= tol)

        let sepiaBlack = sampleSRGBPixel(from: try engine.renderThemedImage(blackImg, theme: .sepia), at: center)
        #expect(abs(sepiaBlack.r - 43.0 / 255.0) <= tol)
        #expect(abs(sepiaBlack.g - 35.0 / 255.0) <= tol)
        #expect(abs(sepiaBlack.b - 24.0 / 255.0) <= tol)

        let softWhite = sampleSRGBPixel(from: try engine.renderThemedImage(whiteImg, theme: .softPaper), at: center)
        #expect(abs(softWhite.r - 250.0 / 255.0) <= tol)
        #expect(abs(softWhite.g - 248.0 / 255.0) <= tol)
        #expect(abs(softWhite.b - 245.0 / 255.0) <= tol)

        let softBlack = sampleSRGBPixel(from: try engine.renderThemedImage(blackImg, theme: .softPaper), at: center)
        #expect(abs(softBlack.r - 28.0 / 255.0) <= tol)
        #expect(abs(softBlack.g - 28.0 / 255.0) <= tol)
        #expect(abs(softBlack.b - 30.0 / 255.0) <= tol)

        for theme in ColorTheme.allCases {
            let px = sampleSRGBPixel(from: try engine.renderThemedImage(transparentImg, theme: theme), at: center)
            #expect(px.r <= 0.01 && px.g <= 0.01 && px.b <= 0.01 && px.a <= 0.01)
        }
    }

    @Test("renderThemedImage preserves photo rects in Dark mode, maintains exact input.extent, and validates inputs")
    func renderThemedImagePhotoPreservationAndValidation() throws {
        let engine = ColorThemeEngine()
        let photoRect = CGRect(x: 20, y: 25, width: 40, height: 35)
        let compositeInput = try makeSRGBImage(
            width: 100,
            height: 100,
            baseRGBA: (255, 255, 255, 255),
            patch: (rect: photoRect, rgba: (240, 200, 40, 255))
        )

        let output = try engine.renderThemedImage(
            compositeInput,
            theme: .dark,
            isAlreadyDarkPage: false,
            preservedImageRects: [
                photoRect,
                CGRect(x: 10, y: 10, width: 0, height: 25),
                CGRect(x: -50, y: -50, width: 30, height: 30)
            ]
        )
        #expect(output.extent == compositeInput.extent)

        let insidePx = sampleSRGBPixel(from: output, at: CGPoint(x: 40, y: 40))
        #expect(abs(insidePx.r - 240.0 / 255.0) <= 0.04)
        #expect(abs(insidePx.g - 200.0 / 255.0) <= 0.04)
        #expect(abs(insidePx.b - 40.0 / 255.0) <= 0.04)

        let outsidePx = sampleSRGBPixel(from: output, at: CGPoint(x: 8, y: 8))
        #expect(abs(outsidePx.r - 26.0 / 255.0) <= 0.05)
        #expect(abs(outsidePx.g - 26.0 / 255.0) <= 0.05)
        #expect(abs(outsidePx.b - 30.0 / 255.0) <= 0.05)

        let shiftedInput = compositeInput.transformed(by: CGAffineTransform(translationX: 40, y: 60))
        let shiftedOutput = try engine.renderThemedImage(
            shiftedInput,
            theme: .dark,
            preservedImageRects: [photoRect.offsetBy(dx: 40, dy: 60)]
        )
        #expect(shiftedOutput.extent == shiftedInput.extent)

        for badImage in [CIImage.empty(), CIImage(color: .white)] {
            do {
                _ = try engine.renderThemedImage(badImage, theme: .dark)
                Issue.record("Expected SkraError.invalidInput(field: input)")
            } catch let error as SkraError {
                if case .invalidInput(let field, _) = error {
                    #expect(field == "input")
                } else {
                    Issue.record("Expected invalidInput(field: input), got \(error)")
                }
            }
        }

        let badRects = [
            CGRect(x: CGFloat.nan, y: 0, width: 10, height: 10),
            CGRect(x: 0, y: CGFloat.infinity, width: 10, height: 10),
            CGRect(x: 0, y: 0, width: CGFloat.infinity, height: 10),
            CGRect(x: 0, y: 0, width: 10, height: CGFloat.nan)
        ]
        #expect(!badRects.isEmpty)
        for badRect in badRects {
            do {
                _ = try engine.renderThemedImage(compositeInput, theme: .dark, preservedImageRects: [badRect])
                Issue.record("Expected SkraError.invalidInput(field: preservedImageRects)")
            } catch let error as SkraError {
                if case .invalidInput(let field, _) = error {
                    #expect(field == "preservedImageRects")
                } else {
                    Issue.record("Expected invalidInput(field: preservedImageRects), got \(error)")
                }
            }
        }
    }

    @Test("medianLuminance and isDarkPage prefill white for transparent pages, detect dark pages, handle rotation, and fail on empty cropBox")
    func darkPageDetectionAndLuminance() throws {
        let engine = ColorThemeEngine()

        let transparentPage = try makeTestPDFPage(
            backgroundFillRGB: nil,
            smallInkRect: CGRect(x: 40, y: 400, width: 120, height: 24)
        )
        let transparentLum = try engine.medianLuminance(of: transparentPage)
        #expect(transparentLum >= 0.90 && transparentLum <= 1.0)
        #expect(try engine.isDarkPage(transparentPage) == false)

        let rotatedWhitePage = try makeTestPDFPage(
            backgroundFillRGB: (1.0, 1.0, 1.0),
            smallInkRect: CGRect(x: 50, y: 50, width: 80, height: 80),
            rotation: 90
        )
        #expect(try engine.isDarkPage(rotatedWhitePage) == false)

        let darkSlidePage = try makeTestPDFPage(
            backgroundFillRGB: (20.0 / 255.0, 20.0 / 255.0, 24.0 / 255.0),
            rotation: 90
        )
        let darkLum = try engine.medianLuminance(of: darkSlidePage)
        #expect(darkLum >= 0.0 && darkLum < ColorThemeEngine.darkPageLuminanceThreshold)
        #expect(try engine.isDarkPage(darkSlidePage) == true)

        final class EmptyCropBoxThemePage: PDFPage {
            override func bounds(for box: PDFDisplayBox) -> CGRect { .zero }
        }
        let emptyPage = EmptyCropBoxThemePage()
        #expect(emptyPage.bounds(for: .cropBox).isEmpty)
        do {
            _ = try engine.medianLuminance(of: emptyPage)
            Issue.record("Expected SkraError.renderFailed for empty cropBox")
        } catch let error as SkraError {
            if case .renderFailed(let reason) = error {
                #expect(!reason.isEmpty)
            } else {
                Issue.record("Expected SkraError.renderFailed, got \(error)")
            }
        }
    }

    @Test("PDFPageRenderer.renderThemedThumbnail restores cropBox, preserves Dark-mode photo cutouts, and handles light/dark pages")
    func renderThemedThumbnailCropBoxRestorationAndPhotoCutout() throws {
        let engine = ColorThemeEngine()
        let scanner = PageImageScanner()
        let ciContext = CIContext()

        // Create a solid bright golden-yellow sRGB raster photo (240, 200, 40)
        let photoCI = try makeSRGBImage(width: 32, height: 32, baseRGBA: (240, 200, 40, 255))
        let photoCG = try #require(
            ciContext.createCGImage(photoCI, from: photoCI.extent, format: .RGBA8, colorSpace: sRGBColorSpace)
        )

        // Build a 400x500 white PDF page containing the embedded photo at (100, 150, 160, 140)
        let pageSize = CGSize(width: 400, height: 500)
        let photoRect = CGRect(x: 100, y: 150, width: 160, height: 140)
        let data = NSMutableData()
        let consumer = try #require(CGDataConsumer(data: data as CFMutableData))
        var mediaBox = CGRect(origin: .zero, size: pageSize)
        let ctx = try #require(CGContext(consumer: consumer, mediaBox: &mediaBox, nil))
        ctx.beginPDFPage(nil)
        ctx.setFillColor(CGColor(colorSpace: sRGBColorSpace, components: [1.0, 1.0, 1.0, 1.0])!)
        ctx.fill(mediaBox)
        ctx.draw(photoCG, in: photoRect)
        ctx.endPDFPage()
        ctx.closePDF()

        let doc = try #require(PDFDocument(data: data as Data))
        let page = try #require(doc.page(at: 0))
        let originalCropBox = page.bounds(for: .cropBox)
        #expect(originalCropBox == CGRect(origin: .zero, size: pageSize))

        // Square cropBoxOverride (50, 100, 300, 300) scaled to 150x150 (0.5x):
        // photoRect maps to (25..105, 25..95) -> center (65, 60); white margin at (135, 135)
        let cropOverride = CGRect(x: 50, y: 100, width: 300, height: 300)
        let cacheKey = PageCacheKey(documentKey: "thumbnail-crop-photo-test", pageIndex: 0)
        let photoCenter = CGPoint(x: 65, y: 60)
        let backgroundMargin = CGPoint(x: 135, y: 135)

        let darkPreservedCG = try #require(
            PDFPageRenderer.renderThemedThumbnail(
                of: page,
                cropBoxOverride: cropOverride,
                maxPixelSize: CGSize(width: 150, height: 150),
                theme: .dark,
                darkPageOverride: nil,
                preservePhotos: true,
                cacheKey: cacheKey,
                colorThemeEngine: engine,
                pageImageScanner: scanner,
                ciContext: ciContext
            )
        )
        #expect(page.bounds(for: .cropBox) == originalCropBox)
        #expect(darkPreservedCG.width == 150 && darkPreservedCG.height == 150)

        let darkPreservedCI = CIImage(cgImage: darkPreservedCG)
        let preservedPhotoPx = sampleSRGBPixel(from: darkPreservedCI, at: photoCenter)
        #expect(abs(preservedPhotoPx.r - 240.0 / 255.0) <= 0.06)
        #expect(abs(preservedPhotoPx.g - 200.0 / 255.0) <= 0.06)
        #expect(abs(preservedPhotoPx.b - 40.0 / 255.0) <= 0.06)

        let darkBgPx = sampleSRGBPixel(from: darkPreservedCI, at: backgroundMargin)
        #expect(abs(darkBgPx.r - 26.0 / 255.0) <= 0.06)
        #expect(abs(darkBgPx.g - 26.0 / 255.0) <= 0.06)
        #expect(abs(darkBgPx.b - 30.0 / 255.0) <= 0.06)

        // With preservePhotos == false in Dark mode, photo pixel is inverted/darkened and cropBox still restores
        let darkInvertedCG = try #require(
            PDFPageRenderer.renderThemedThumbnail(
                of: page,
                cropBoxOverride: cropOverride,
                maxPixelSize: CGSize(width: 150, height: 150),
                theme: .dark,
                darkPageOverride: nil,
                preservePhotos: false,
                cacheKey: cacheKey,
                colorThemeEngine: engine,
                pageImageScanner: scanner,
                ciContext: ciContext
            )
        )
        #expect(page.bounds(for: .cropBox) == originalCropBox)
        let invertedPhotoPx = sampleSRGBPixel(from: CIImage(cgImage: darkInvertedCG), at: photoCenter)
        #expect(invertedPhotoPx.r < 0.70)

        // Light mode renders white background and original photo cleanly while restoring cropBox
        let lightCG = try #require(
            PDFPageRenderer.renderThemedThumbnail(
                of: page,
                cropBoxOverride: cropOverride,
                maxPixelSize: CGSize(width: 150, height: 150),
                theme: .light,
                darkPageOverride: nil,
                preservePhotos: true,
                cacheKey: cacheKey,
                colorThemeEngine: engine,
                pageImageScanner: scanner,
                ciContext: ciContext
            )
        )
        #expect(page.bounds(for: .cropBox) == originalCropBox)
        let lightCI = CIImage(cgImage: lightCG)
        let lightBgPx = sampleSRGBPixel(from: lightCI, at: backgroundMargin)
        #expect(lightBgPx.r >= 0.96 && lightBgPx.g >= 0.96 && lightBgPx.b >= 0.96)
        let lightPhotoPx = sampleSRGBPixel(from: lightCI, at: photoCenter)
        #expect(abs(lightPhotoPx.r - 240.0 / 255.0) <= 0.06)
        #expect(abs(lightPhotoPx.g - 200.0 / 255.0) <= 0.06)
        #expect(abs(lightPhotoPx.b - 40.0 / 255.0) <= 0.06)

        // Already-dark slide page auto-detected via darkPageOverride == nil remains dark (not inverted to white)
        let darkSlidePage = try makeTestPDFPage(
            size: pageSize,
            backgroundFillRGB: (20.0 / 255.0, 20.0 / 255.0, 24.0 / 255.0)
        )
        let darkSlideCrop = darkSlidePage.bounds(for: .cropBox)
        let darkSlideCG = try #require(
            PDFPageRenderer.renderThemedThumbnail(
                of: darkSlidePage,
                cropBoxOverride: cropOverride,
                maxPixelSize: CGSize(width: 150, height: 150),
                theme: .dark,
                darkPageOverride: nil,
                preservePhotos: true,
                cacheKey: nil,
                colorThemeEngine: engine,
                pageImageScanner: scanner,
                ciContext: ciContext
            )
        )
        #expect(darkSlidePage.bounds(for: .cropBox) == darkSlideCrop)
        let darkSlidePx = sampleSRGBPixel(from: CIImage(cgImage: darkSlideCG), at: backgroundMargin)
        #expect(abs(darkSlidePx.r - 20.0 / 255.0) <= 0.06)
        #expect(abs(darkSlidePx.g - 20.0 / 255.0) <= 0.06)
        #expect(abs(darkSlidePx.b - 24.0 / 255.0) <= 0.06)
    }
}
