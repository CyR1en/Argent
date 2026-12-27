import ArgentCore
import CoreGraphics
import Foundation
import Metal
import Testing
@testable import ArgentApp

@MainActor @Suite struct FrameSurroundShaderTests {
    private typealias Renderer = FrameSurroundRenderer
    private static let darkPalette = ThemeCatalog.theme(id: "graphite").darkVersion(id: "dark").palette
    private static let lightPalette = ThemeCatalog.theme(id: "graphite").light!.palette

    private struct RenderedImage {
        let width: Int
        let height: Int
        let bytes: [UInt8]

        func pixel(_ x: Int, _ y: Int) -> (r: Double, g: Double, b: Double) {
            let i = (y * width + x) * 4
            return (Double(bytes[i + 2]) / 255, Double(bytes[i + 1]) / 255, Double(bytes[i]) / 255)
        }

        func mean(in rect: CGRect) -> (r: Double, g: Double, b: Double) {
            let x0 = max(0, Int(rect.minX)), x1 = min(width, Int(rect.maxX))
            let y0 = max(0, Int(rect.minY)), y1 = min(height, Int(rect.maxY))
            var sr = 0.0, sg = 0.0, sb = 0.0, count = 0
            for y in y0..<y1 {
                for x in x0..<x1 {
                    let p = pixel(x, y)
                    sr += p.r; sg += p.g; sb += p.b
                    count += 1
                }
            }
            let n = Double(max(1, count))
            return (sr / n, sg / n, sb / n)
        }

        static func luminance(_ rgb: (r: Double, g: Double, b: Double)) -> Double {
            func lin(_ c: Double) -> Double { c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4) }
            return 0.2126 * lin(rgb.r) + 0.7152 * lin(rgb.g) + 0.0722 * lin(rgb.b)
        }
    }

    private static func device() throws -> MTLDevice {
        try #require(MTLCreateSystemDefaultDevice())
    }

    /// Row 0 in `CGImage` pixel data is visually at the top (`y < height / 2` is the upper half).
    private static func makeTestImage(
        width: Int,
        height: Int,
        space: OutputSpace = .sRGB,
        fill: (Int, Int) -> (UInt8, UInt8, UInt8)
    ) throws -> CGImage {
        var bytes = [UInt8](repeating: 255, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let (r, g, b) = fill(x, y)
                let i = (y * width + x) * 4
                bytes[i] = r; bytes[i + 1] = g; bytes[i + 2] = b; bytes[i + 3] = 255
            }
        }
        let provider = try #require(CGDataProvider(data: Data(bytes) as CFData))
        return try #require(CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: width * 4,
            space: space.colorSpace,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        ))
    }

    private static func finish(_ buffer: MTLCommandBuffer) throws {
        buffer.waitUntilCompleted()
        if let error = buffer.error { throw error }
        try #require(buffer.status == .completed)
    }

    private static func read(_ target: MTLTexture, of viewSize: CGSize) throws -> RenderedImage {
        try #require(CGSize(width: target.width, height: target.height) == viewSize)
        var bytes = [UInt8](repeating: 0, count: target.width * target.height * 4)
        target.getBytes(
            &bytes, bytesPerRow: target.width * 4,
            from: MTLRegionMake2D(0, 0, target.width, target.height), mipmapLevel: 0
        )
        return RenderedImage(width: target.width, height: target.height, bytes: bytes)
    }

    private static func render(
        _ state: FrameSurroundDrawState,
        textures: FrameSurroundTextureSet,
        with renderer: Renderer
    ) throws -> RenderedImage {
        let size = Renderer.drawableSize(for: state.viewSize, backingScale: 1)
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: Renderer.pixelFormat, width: size.width, height: size.height, mipmapped: false
        )
        desc.usage = [.renderTarget, .shaderRead]
        desc.storageMode = .shared
        let target = try #require(renderer.device.makeTexture(descriptor: desc))
        let buffer = try #require(renderer.draw(state, textures: textures, to: target))
        buffer.commit()
        try finish(buffer)
        return try read(target, of: state.viewSize)
    }

    private static func upload(
        _ sample: FrameSurroundSample,
        into textures: FrameSurroundTextureSet,
        keepPrevious: Bool = false,
        with renderer: Renderer
    ) throws {
        let buffer = try #require(renderer.upload(sample, into: textures, keepPrevious: keepPrevious))
        buffer.commit()
        try finish(buffer)
    }

    private static func uploadLeft(
        _ sample: FrameSurroundSample, into textures: FrameSurroundTextureSet, with renderer: Renderer
    ) throws {
        let buffer = try #require(renderer.uploadLeft(sample, into: textures))
        buffer.commit()
        try finish(buffer)
    }

    @Test func theShaderCompilesAndUniformOffsetsMatchSwift() throws {
        let renderer = try Renderer(device: Self.device())
        #expect(renderer.shaderUniformsSize == MemoryLayout<Renderer.Uniforms>.size)
        #expect(renderer.shaderUniformOffsets["viewSize"] == MemoryLayout<Renderer.Uniforms>.offset(of: \.viewSize))
        #expect(renderer.shaderUniformOffsets["workspaceSize"] == MemoryLayout<Renderer.Uniforms>.offset(of: \.workspaceSize))
        #expect(renderer.shaderUniformOffsets["photoRect"] == MemoryLayout<Renderer.Uniforms>.offset(of: \.photoRect))
        #expect(renderer.shaderUniformOffsets["prevPhotoRect"] == MemoryLayout<Renderer.Uniforms>.offset(of: \.prevPhotoRect))
        #expect(renderer.shaderUniformOffsets["baseColor"] == MemoryLayout<Renderer.Uniforms>.offset(of: \.baseColor))
        #expect(renderer.shaderUniformOffsets["intensity"] == MemoryLayout<Renderer.Uniforms>.offset(of: \.intensity))
        #expect(renderer.shaderUniformOffsets["blend"] == MemoryLayout<Renderer.Uniforms>.offset(of: \.blend))
        #expect(renderer.shaderUniformOffsets["hasCurrent"] == MemoryLayout<Renderer.Uniforms>.offset(of: \.hasCurrent))
        #expect(renderer.shaderUniformOffsets["hasPrevious"] == MemoryLayout<Renderer.Uniforms>.offset(of: \.hasPrevious))
        #expect(renderer.shaderUniformOffsets["transferMode"] == MemoryLayout<Renderer.Uniforms>.offset(of: \.transferMode))
        #expect(renderer.shaderUniformOffsets["showsShadow"] == MemoryLayout<Renderer.Uniforms>.offset(of: \.showsShadow))
        #expect(renderer.shaderUniformOffsets["divider"] == MemoryLayout<Renderer.Uniforms>.offset(of: \.divider))
    }

    @Test(arguments: [true, false])
    func topAndBottomSurroundMatchThePhotosVerticalEdges(_ blends: Bool) throws {
        let renderer = try Renderer(device: Self.device())
        let textures = FrameSurroundTextureSet()
        // Row 0 in CGImage data is visually TOP: vibrant sky blue top half, warm orange bottom half.
        let image = try Self.makeTestImage(width: 96, height: 64) { _, y in
            y < 32 ? (40, 125, 240) : (240, 130, 35)
        }
        let sample = try #require(FrameSurroundSample.extract(from: image, targetSpace: .sRGB, blends: blends))
        try Self.upload(sample, into: textures, with: renderer)

        let viewSize = CGSize(width: 400, height: 400)
        let photoRect = CGRect(x: 20, y: 110, width: 360, height: 180)
        let state = FrameSurroundDrawState(
            viewSize: viewSize, workspaceSize: viewSize, photoRect: photoRect, previousPhotoRect: nil,
            palette: Self.darkPalette, outputSpace: .sRGB, intensity: 0.75, blend: 1,
            hasCurrent: true, hasPrevious: false
        )
        let rendered = try Self.render(state, textures: textures, with: renderer)

        let above = rendered.mean(in: CGRect(x: 120, y: 40, width: 160, height: 50))
        let below = rendered.mean(in: CGRect(x: 120, y: 310, width: 160, height: 50))
        #expect(above.b > above.r + 0.04, "Expected cool blue above photo, got \(above)")
        #expect(below.r > below.b + 0.04, "Expected warm orange below photo, got \(below)")
    }

    @Test(arguments: [true, false])
    func portraitLeftAndRightSurroundMatchHorizontalEdges(_ blends: Bool) throws {
        let renderer = try Renderer(device: Self.device())
        let textures = FrameSurroundTextureSet()
        let image = try Self.makeTestImage(width: 64, height: 96) { x, _ in
            x < 32 ? (235, 110, 40) : (35, 145, 230)
        }
        let sample = try #require(FrameSurroundSample.extract(from: image, targetSpace: .sRGB, blends: blends))
        try Self.upload(sample, into: textures, with: renderer)

        let viewSize = CGSize(width: 400, height: 320)
        let photoRect = CGRect(x: 120, y: 20, width: 160, height: 240)
        let state = FrameSurroundDrawState(
            viewSize: viewSize, workspaceSize: viewSize, photoRect: photoRect, previousPhotoRect: nil,
            palette: Self.darkPalette, outputSpace: .sRGB, intensity: 0.75, blend: 1,
            hasCurrent: true, hasPrevious: false
        )
        let rendered = try Self.render(state, textures: textures, with: renderer)

        let left = rendered.mean(in: CGRect(x: 20, y: 80, width: 80, height: 120))
        let right = rendered.mean(in: CGRect(x: 300, y: 80, width: 80, height: 120))
        #expect(left.r > left.b + 0.04, "Expected warm left surround, got \(left)")
        #expect(right.b > right.r + 0.04, "Expected cool right surround, got \(right)")
    }

    @Test(arguments: OutputSpace.allCases)
    func firstSurroundPixelsMatchTheActualPhotoEdges(_ space: OutputSpace) throws {
        let renderer = try Renderer(device: Self.device())
        let textures = FrameSurroundTextureSet()
        let width = 480, height = 320
        // A one-pixel border with a different color along each half of each side.
        // The interior deliberately bears no resemblance to any of the edges.
        func photo(_ x: Int, _ y: Int) -> (UInt8, UInt8, UInt8) {
            if y == 0 { return x < width / 2 ? (76, 135, 183) : (5, 68, 116) }
            if y == height - 1 { return x < width / 2 ? (26, 24, 22) : (168, 155, 149) }
            if x == 0 { return y < height / 2 ? (248, 210, 60) : (18, 35, 90) }
            if x == width - 1 { return y < height / 2 ? (220, 38, 80) : (35, 160, 170) }
            return (120, 255, 45)
        }
        let image = try Self.makeTestImage(width: width, height: height, space: space, fill: photo)
        let sample = try #require(FrameSurroundSample.extract(from: image, targetSpace: space))
        try Self.upload(sample, into: textures, with: renderer)
        let rect = CGRect(x: 80, y: 40, width: width, height: height)
        let size = CGSize(width: 640, height: 460)
        for palette in [Self.darkPalette, Self.lightPalette] {
            let state = FrameSurroundDrawState(
                viewSize: size, workspaceSize: size, photoRect: rect, previousPhotoRect: nil,
                palette: palette, outputSpace: space, intensity: Float(AppearanceSettings.defaultAmbientSurroundIntensity),
                blend: 1, hasCurrent: true, hasPrevious: false
            )
            let rendered = try Self.render(state, textures: textures, with: renderer)
            func check(_ x: Int, _ y: Int) {
                let actual = rendered.pixel(80 + x, 40 + y)
                let expected = photo(min(max(0, x), width - 1), min(max(0, y), height - 1))
                let delta = max(abs(255 * actual.r - Double(expected.0)), abs(255 * actual.g - Double(expected.1)),
                                abs(255 * actual.b - Double(expected.2)))
                #expect(delta <= 2, "At (\(x), \(y)) expected \(expected), got \(actual) in \(space)")
            }
            for x in [width / 4, 3 * width / 4] {
                check(x, -1)
                check(x, height)
            }
            for y in [height / 4, 3 * height / 4] {
                check(-1, y)
                check(width, y)
            }
        }
    }

    @Test(arguments: [true, false])
    func zeroIntensityAndMissingSampleMatchNeutralPhotoSurround(_ blends: Bool) throws {
        let renderer = try Renderer(device: Self.device())
        let textures = FrameSurroundTextureSet()
        let image = try Self.makeTestImage(width: 64, height: 48) { _, _ in (250, 40, 40) }
        let sample = try #require(FrameSurroundSample.extract(from: image, targetSpace: .sRGB, blends: blends))
        try Self.upload(sample, into: textures, with: renderer)

        let viewSize = CGSize(width: 240, height: 240)
        let photoRect = CGRect(x: 20, y: 60, width: 200, height: 120)
        let expectedR = Double((Self.darkPalette.photoSurround >> 16) & 0xff) / 255
        let expectedG = Double((Self.darkPalette.photoSurround >> 8) & 0xff) / 255
        let expectedB = Double(Self.darkPalette.photoSurround & 0xff) / 255

        for (intensity, hasCurrent) in [(Float(0), true), (Float(0.8), false)] {
            let state = FrameSurroundDrawState(
                viewSize: viewSize, workspaceSize: viewSize, photoRect: photoRect, previousPhotoRect: nil,
                palette: Self.darkPalette, outputSpace: .sRGB, intensity: intensity, blend: 1,
                hasCurrent: hasCurrent, hasPrevious: false
            )
            let rendered = try Self.render(state, textures: textures, with: renderer)
            let mean = rendered.mean(in: CGRect(x: 40, y: 10, width: 160, height: 40))
            #expect(abs(mean.r - expectedR) < 0.01)
            #expect(abs(mean.g - expectedG) < 0.01)
            #expect(abs(mean.b - expectedB) < 0.01)
        }
    }

    @Test func detailCarriesOverEveryEdgeAndLosesFocusGradually() throws {
        let renderer = try Renderer(device: Self.device())
        let textures = FrameSurroundTextureSet()
        // Wider than the field, so the rim has to supply the detail.
        let side = 800, origin = 120
        let image = try Self.makeTestImage(width: side, height: side) { x, y in
            let a = 34 * sin(1.3 * Double(x) + 0.8 * Double(y))
            let b = 26 * cos(0.85 * Double(x) - 1.75 * Double(y))
            let gray = UInt8(128 + a + b)
            return (gray, gray, gray)
        }
        try Self.upload(#require(FrameSurroundSample.extract(from: image, targetSpace: .sRGB)), into: textures, with: renderer)
        let size = CGSize(width: side + 2 * origin, height: side + 2 * origin)
        let state = FrameSurroundDrawState(
            viewSize: size, workspaceSize: size, photoRect: CGRect(x: origin, y: origin, width: side, height: side),
            previousPhotoRect: nil, palette: Self.darkPalette, outputSpace: .sRGB, intensity: 0.68,
            blend: 1, hasCurrent: true, hasPrevious: false
        )
        let rendered = try Self.render(state, textures: textures, with: renderer)
        for edge in 0..<4 {
            // Distance 0 is the first pixel outside the photograph, -1 the last one inside.
            func sample(_ along: Int, _ distance: Int) -> Double {
                let across = edge < 2 ? origin - 1 - distance : origin + side + distance
                return edge.isMultiple(of: 2) ? rendered.pixel(along, across).r : rendered.pixel(across, along).r
            }
            func detail(_ distances: ClosedRange<Int>) -> Double {
                var sum = 0.0
                for distance in distances {
                    for along in 300..<700 {
                        sum += abs(sample(along, distance) - 0.5 * (sample(along - 2, distance) + sample(along + 2, distance)))
                    }
                }
                return sum / Double(400 * distances.count)
            }
            let inside = detail(-3 ... -1)
            let bands = [detail(0...1), detail(2...4), detail(5...7), detail(8...10), detail(12...14)]
            #expect(bands[0] > 0.9 * inside, "The first pixels outside should be as sharp as the photograph")
            #expect(bands[1] > 0.5 * inside, "Focus should fall away over several pixels, not at the edge")
            for (near, far) in zip(bands, bands.dropFirst()) { #expect(far < near) }
            #expect(bands[4] < 0.1 * inside, "A reflection that stays sharp reads as a mirror")
            // Each pixel outside starts as the reflection of the pixel inside.
            for along in stride(from: 300, to: 700, by: 13) {
                #expect(abs(sample(along, 0) - sample(along, -1)) < 0.01)
            }
        }
    }

    // Sizes that halve cleanly, so the full-size reference has exact mip levels to compare with.
    @Test(arguments: [CGSize(width: 1536, height: 1024), CGSize(width: 768, height: 1536), CGSize(width: 1536, height: 256)])
    func theCompactSampleLooksLikeTheWholePhotograph(_ photo: CGSize) throws {
        let renderer = try Renderer(device: Self.device())
        let width = Int(photo.width), height = Int(photo.height)
        let image = try Self.makeTestImage(width: width, height: height) { x, y in
            let u = Double(x) / Double(width), v = Double(y) / Double(height)
            return (UInt8(40 + 180 * u), UInt8(60 + 150 * v), UInt8(128 + 90 * sin(9 * u + 5 * v)))
        }
        let compact = try #require(FrameSurroundSample.extract(from: image, targetSpace: .sRGB))
        let data = try #require(image.dataProvider?.data) as Data
        let pixels = data.withUnsafeBytes { Array($0.bindMemory(to: UInt32.self)) }
        let whole = FrameSurroundSample.Raster(width: width, height: height, pixels: pixels)
        let reference = FrameSurroundSample(width: width, height: height, rim: .init(rows: whole, columns: whole),
                                            field: whole, space: .sRGB)

        // The ground the limit below was measured on. A darker one takes more levels for the same difference.
        var palette = Self.darkPalette
        palette.photoSurround = 0x2a2c2e
        let size = CGSize(width: 1300, height: 900)
        let scale = min(900 / photo.width, 640 / photo.height)
        let fitted = CGSize(width: photo.width * scale, height: photo.height * scale)
        let state = FrameSurroundDrawState(
            viewSize: size, workspaceSize: size,
            photoRect: CGRect(x: (size.width - fitted.width) / 2, y: 80, width: fitted.width, height: fitted.height),
            previousPhotoRect: nil, palette: palette, outputSpace: .sRGB, intensity: 0.68,
            blend: 1, hasCurrent: true, hasPrevious: false
        )
        let textures = FrameSurroundTextureSet()
        try Self.upload(compact, into: textures, with: renderer)
        let small = try Self.render(state, textures: textures, with: renderer)
        try Self.upload(reference, into: textures, with: renderer)
        let full = try Self.render(state, textures: textures, with: renderer)
        let rect = try #require(state.photoRect)
        var worst = 0
        for y in 0..<small.height {
            for x in 0..<small.width where !rect.contains(CGPoint(x: Double(x) + 0.5, y: Double(y) + 0.5)) {
                let i = (y * small.width + x) * 4
                for c in 0..<3 { worst = max(worst, abs(Int(small.bytes[i + c]) - Int(full.bytes[i + c]))) }
            }
        }
        #expect(worst <= 6, "The rim or the field reads the wrong part of the photograph: off by \(worst) levels")
    }

    @Test func smallHighlightsDissolveBeforeTheMarginEnds() throws {
        let renderer = try Renderer(device: Self.device())
        let textures = FrameSurroundTextureSet()
        let image = try Self.makeTestImage(width: 768, height: 512) { x, _ in
            (376..<392).contains(x) ? (255, 255, 255) : (48, 48, 48)
        }
        try Self.upload(#require(FrameSurroundSample.extract(from: image, targetSpace: .sRGB)), into: textures, with: renderer)
        let size = CGSize(width: 1008, height: 752)
        for palette in [Self.darkPalette, Self.lightPalette] {
            let state = FrameSurroundDrawState(
                viewSize: size, workspaceSize: size, photoRect: CGRect(x: 120, y: 120, width: 768, height: 512),
                previousPhotoRect: nil, palette: palette, outputSpace: .sRGB, intensity: 0.68,
                blend: 1, hasCurrent: true, hasPrevious: false
            )
            let rendered = try Self.render(state, textures: textures, with: renderer)
            let contrast = stride(from: 0, through: 110, by: 10).map { distance in
                rendered.pixel(504, 119 - distance).r - rendered.pixel(400, 119 - distance).r
            }
            #expect(contrast[0] > 0.8)
            for (near, far) in zip(contrast, contrast.dropFirst()) { #expect(far <= near + 0.01) }
            #expect(contrast[6] < 0.45 * contrast[0])
            #expect(contrast[11] < 0.12)
        }
    }

    @Test func aBrightEdgeFadesGraduallyAcrossTheMargin() throws {
        let renderer = try Renderer(device: Self.device())
        let textures = FrameSurroundTextureSet()
        let image = try Self.makeTestImage(width: 240, height: 160) { _, _ in (235, 235, 235) }
        try Self.upload(#require(FrameSurroundSample.extract(from: image, targetSpace: .sRGB)), into: textures, with: renderer)
        let size = CGSize(width: 1080, height: 864)
        let state = FrameSurroundDrawState(
            viewSize: size, workspaceSize: size, photoRect: CGRect(x: 60, y: 112, width: 960, height: 640),
            previousPhotoRect: nil, palette: Self.darkPalette, outputSpace: .sRGB, intensity: 0.68,
            blend: 1, hasCurrent: true, hasPrevious: false
        )
        let rendered = try Self.render(state, textures: textures, with: renderer)
        let ramp = (0...10).map { step in
            rendered.mean(in: CGRect(x: 480, y: 111 - step * 10, width: 120, height: 1)).r
        }
        let total = ramp[0] - ramp[10]
        #expect(total > 0.3)
        // Each tenth of the margin should still be fading, without a sudden drop.
        for (a, b) in zip(ramp, ramp.dropFirst()) {
            #expect(a - b > total * 0.02)
            #expect(a - b < total * 0.2)
        }
    }

    @Test func aSingleDarkRowDoesNotColorTheWholeSurround() throws {
        let renderer = try Renderer(device: Self.device())
        let textures = FrameSurroundTextureSet()
        let image = try Self.makeTestImage(width: 480, height: 320) { _, y in
            y == 0 ? (0, 0, 0) : (240, 240, 240)
        }
        try Self.upload(#require(FrameSurroundSample.extract(from: image, targetSpace: .sRGB)), into: textures, with: renderer)
        let size = CGSize(width: 520, height: 400)
        let state = FrameSurroundDrawState(
            viewSize: size, workspaceSize: size, photoRect: CGRect(x: 20, y: 40, width: 480, height: 320),
            previousPhotoRect: nil, palette: Self.darkPalette, outputSpace: .sRGB, intensity: 1,
            blend: 1, hasCurrent: true, hasPrevious: false
        )
        let rendered = try Self.render(state, textures: textures, with: renderer)
        #expect(rendered.pixel(260, 39).r < 0.01)
        #expect(rendered.pixel(260, 33).r > 0.80)
        // A row with no horizontal detail must not introduce grain into the fade.
        for y in 28...36 {
            let row = (180..<340).map { rendered.pixel($0, y).r }
            #expect(try #require(row.max()) - #require(row.min()) < 0.01)
        }
    }

    @Test func splitComparisonFollowsTheDividerOnAllFourSides() throws {
        let renderer = try Renderer(device: Self.device())
        let textures = FrameSurroundTextureSet()
        let film = try Self.makeTestImage(width: 480, height: 320) { _, _ in (0, 0, 255) }
        let neutral = try Self.makeTestImage(width: 240, height: 160) { _, _ in (255, 0, 0) }
        let size = CGSize(width: 520, height: 400)
        var state = FrameSurroundDrawState(
            viewSize: size, workspaceSize: size, photoRect: CGRect(x: 20, y: 40, width: 480, height: 320),
            previousPhotoRect: nil, palette: Self.darkPalette, outputSpace: .sRGB, intensity: 0.68,
            blend: 1, hasCurrent: true, hasPrevious: false
        )
        try Self.upload(#require(FrameSurroundSample.extract(from: film, targetSpace: .sRGB)), into: textures, with: renderer)
        try Self.uploadLeft(#require(FrameSurroundSample.extract(from: neutral, targetSpace: .sRGB)), into: textures, with: renderer)
        for fraction in [CGFloat(0.25), 0.75] {
            state.divider = fraction
            let rendered = try Self.render(state, textures: textures, with: renderer)
            let divider = 20 + Int(480 * fraction)
            for y in [39, 360] {
                #expect(rendered.pixel(divider - 1, y).r > 0.98)
                #expect(rendered.pixel(divider, y).b > 0.98)
            }
            #expect(rendered.pixel(19, 200).r > 0.98)
            #expect(rendered.pixel(500, 200).b > 0.98)
        }
    }

    // The divider goes on after the blur, so it has to come out as if one picture had been made of both and blurred.
    @Test(arguments: [(OutputSpace.sRGB, CGFloat(0)), (.sRGB, 0.04), (.adobeRGB, 0.5), (.displayP3, 0.97), (.sRGB, 1)])
    func aDividerLooksLikeOnePictureMadeOfBoth(_ space: OutputSpace, _ fraction: CGFloat) throws {
        let renderer = try Renderer(device: Self.device())
        let width = 400, height = 600
        func film(_ x: Int, _ y: Int) -> (UInt8, UInt8, UInt8) { (UInt8(40 + x / 3), 90, UInt8(60 + y / 4)) }
        func neutral(_ x: Int, _ y: Int) -> (UInt8, UInt8, UInt8) { (UInt8(230 - y / 4), UInt8(150 + x / 5), 120) }
        func sample(_ fill: (Int, Int) -> (UInt8, UInt8, UInt8)) throws -> FrameSurroundSample {
            try #require(FrameSurroundSample.extract(
                from: Self.makeTestImage(width: width, height: height, space: space, fill: fill), targetSpace: space
            ))
        }
        // Margins wider than the photograph, so the picture mirrors more than once.
        let size = CGSize(width: 1000, height: 470)
        let rect = CGRect(x: 366, y: 35, width: 268, height: 402)
        var state = FrameSurroundDrawState(
            viewSize: size, workspaceSize: size, photoRect: rect, previousPhotoRect: nil,
            palette: Self.darkPalette, outputSpace: space, intensity: 1,
            blend: 1, hasCurrent: true, hasPrevious: false
        )
        let textures = FrameSurroundTextureSet()
        try Self.upload(sample { x, y in CGFloat(x) < fraction * CGFloat(width) ? neutral(x, y) : film(x, y) }, into: textures, with: renderer)
        let whole = try Self.render(state, textures: textures, with: renderer)
        try Self.upload(sample(film), into: textures, with: renderer)
        try Self.uploadLeft(sample(neutral), into: textures, with: renderer)
        state.divider = fraction
        let divided = try Self.render(state, textures: textures, with: renderer)
        var worst = 0, at = (0, 0)
        for y in 0..<whole.height {
            for x in 0..<whole.width where !rect.contains(CGPoint(x: Double(x) + 0.5, y: Double(y) + 0.5)) {
                let i = (y * whole.width + x) * 4
                for c in 0..<3 {
                    let off = abs(Int(whole.bytes[i + c]) - Int(divided.bytes[i + c]))
                    if off > worst { (worst, at) = (off, (x, y)) }
                }
            }
        }
        // The pictures are up to 190 levels apart, and a coarse mip level places a hard edge less exactly than the shader.
        #expect(worst <= 30, "Off by \(worst) levels at \(at)")
    }

    @Test func shadowFallsBeyondTheJoinEvenAtHighZoom() throws {
        let renderer = try Renderer(device: Self.device())
        let textures = FrameSurroundTextureSet()
        let image = try Self.makeTestImage(width: 200, height: 140) { _, _ in (200, 170, 110) }
        let sample = try #require(FrameSurroundSample.extract(from: image, targetSpace: .sRGB))
        try Self.upload(sample, into: textures, with: renderer)
        let workspace = CGSize(width: 480, height: 380)
        var state = FrameSurroundDrawState(
            viewSize: CGSize(width: 824, height: 380), workspaceSize: workspace,
            photoRect: CGRect(x: -5600, y: 160, width: 14000, height: 9800), previousPhotoRect: nil,
            palette: Self.darkPalette, outputSpace: .sRGB, intensity: 0.68,
            blend: 1, hasCurrent: true, hasPrevious: false, showsShadow: true
        )
        let shadow = try Self.render(state, textures: textures, with: renderer)
        state.showsShadow = false
        let plain = try Self.render(state, textures: textures, with: renderer)
        #expect(shadow.pixel(100, 159).r == plain.pixel(100, 159).r)
        #expect(abs(shadow.pixel(100, 159).r * 255 - 200) <= 1)
        #expect(shadow.pixel(100, 120).r < plain.pixel(100, 120).r - 0.02)
    }

    @Test(arguments: [true, false])
    func themePolarityKeepsExtremeFramesBoundedInDarkAndLightMode(_ blends: Bool) throws {
        let renderer = try Renderer(device: Self.device())
        let viewSize = CGSize(width: 240, height: 240)
        let photoRect = CGRect(x: 20, y: 60, width: 200, height: 120)
        // A blend continues the photograph at first, so there the theme has to win by the outer third of the margin.
        let margin = blends ? CGRect(x: 40, y: 0, width: 160, height: 20) : CGRect(x: 40, y: 10, width: 160, height: 40)

        let whiteImage = try Self.makeTestImage(width: 48, height: 32) { _, _ in (255, 255, 255) }
        let blackImage = try Self.makeTestImage(width: 48, height: 32) { _, _ in (0, 0, 0) }
        let whiteSample = try #require(FrameSurroundSample.extract(from: whiteImage, targetSpace: .sRGB, blends: blends))
        let blackSample = try #require(FrameSurroundSample.extract(from: blackImage, targetSpace: .sRGB, blends: blends))

        let darkTextures = FrameSurroundTextureSet()
        try Self.upload(whiteSample, into: darkTextures, with: renderer)
        let darkWhite = try Self.render(
            FrameSurroundDrawState(
                viewSize: viewSize, workspaceSize: viewSize, photoRect: photoRect, previousPhotoRect: nil,
                palette: Self.darkPalette, outputSpace: .sRGB, intensity: 1.0, blend: 1,
                hasCurrent: true, hasPrevious: false
            ),
            textures: darkTextures, with: renderer
        )
        let darkWhiteLuma = RenderedImage.luminance(darkWhite.mean(in: margin))
        #expect(darkWhiteLuma < 0.25, "White photo in dark mode should stay dark-gallery bounded: \(darkWhiteLuma)")

        let lightTextures = FrameSurroundTextureSet()
        try Self.upload(blackSample, into: lightTextures, with: renderer)
        let lightBlack = try Self.render(
            FrameSurroundDrawState(
                viewSize: viewSize, workspaceSize: viewSize, photoRect: photoRect, previousPhotoRect: nil,
                palette: Self.lightPalette, outputSpace: .sRGB, intensity: 1.0, blend: 1,
                hasCurrent: true, hasPrevious: false
            ),
            textures: lightTextures, with: renderer
        )
        let lightBlackLuma = RenderedImage.luminance(lightBlack.mean(in: margin))
        #expect(lightBlackLuma > 0.38, "Black photo in light mode should stay airy: \(lightBlackLuma)")

        let middleGrayDark = ThemeCatalog.theme(id: "middle-gray").darkVersion(id: "dark").palette
        let middleGrayWhite = try Self.render(
            FrameSurroundDrawState(
                viewSize: viewSize, workspaceSize: viewSize, photoRect: photoRect, previousPhotoRect: nil,
                palette: middleGrayDark, outputSpace: .sRGB, intensity: 1.0, blend: 1,
                hasCurrent: true, hasPrevious: false
            ),
            textures: darkTextures, with: renderer
        )
        let middleGrayWhiteLuma = RenderedImage.luminance(middleGrayWhite.mean(in: margin))
        #expect(middleGrayWhiteLuma < 0.36, "White photo in Middle gray Dark should stay bounded: \(middleGrayWhiteLuma)")
    }

    @Test(arguments: [true, false])
    func surroundIsContinuousAcrossThePhotoBoundary(_ blends: Bool) throws {
        let renderer = try Renderer(device: Self.device())
        let textures = FrameSurroundTextureSet()
        let image = try Self.makeTestImage(width: 64, height: 96) { x, y in
            y < 48 ? (x < 32 ? (185, 205, 230) : (210, 215, 225)) : (115, 88, 62)
        }
        let sample = try #require(FrameSurroundSample.extract(from: image, targetSpace: .sRGB, blends: blends))
        try Self.upload(sample, into: textures, with: renderer)

        let viewSize = CGSize(width: 400, height: 320)
        let photoRect = CGRect(x: 120, y: 40, width: 160, height: 240)
        for palette in [Self.darkPalette, Self.lightPalette] {
            let rendered = try Self.render(
                FrameSurroundDrawState(
                    viewSize: viewSize, workspaceSize: viewSize, photoRect: photoRect, previousPhotoRect: nil,
                    palette: palette, outputSpace: .sRGB, intensity: 0.85, blend: 1,
                    hasCurrent: true, hasPrevious: false
                ),
                textures: textures, with: renderer
            )

            let leftOutside = rendered.mean(in: CGRect(x: 114, y: 80, width: 5, height: 160))
            let leftInside = rendered.mean(in: CGRect(x: 121, y: 80, width: 5, height: 160))
            let rightInside = rendered.mean(in: CGRect(x: 274, y: 80, width: 5, height: 160))
            let rightOutside = rendered.mean(in: CGRect(x: 281, y: 80, width: 5, height: 160))
            let topOutside = rendered.mean(in: CGRect(x: 140, y: 34, width: 120, height: 5))
            let topInside = rendered.mean(in: CGRect(x: 140, y: 41, width: 120, height: 5))
            let bottomInside = rendered.mean(in: CGRect(x: 140, y: 274, width: 120, height: 5))
            let bottomOutside = rendered.mean(in: CGRect(x: 140, y: 281, width: 120, height: 5))

            for (a, b) in [
                (leftOutside, leftInside),
                (rightInside, rightOutside),
                (topOutside, topInside),
                (bottomInside, bottomOutside),
            ] {
                let maxChannelDelta = max(abs(a.r - b.r), max(abs(a.g - b.g), abs(a.b - b.b)))
                #expect(maxChannelDelta < 0.015, "Unexpected step across photoRect boundary: \(a) vs \(b)")
            }
        }
    }

    @Test(arguments: [true, false])
    func crossfadeBlendsSmoothlyBetweenPreviousAndCurrentFields(_ blends: Bool) throws {
        let renderer = try Renderer(device: Self.device())
        let textures = FrameSurroundTextureSet()
        let blue = try #require(FrameSurroundSample.extract(
            from: try Self.makeTestImage(width: 48, height: 32) { _, _ in (30, 100, 240) }, targetSpace: .sRGB, blends: blends
        ))
        let orange = try #require(FrameSurroundSample.extract(
            from: try Self.makeTestImage(width: 48, height: 32) { _, _ in (240, 120, 30) }, targetSpace: .sRGB, blends: blends
        ))
        try Self.upload(blue, into: textures, keepPrevious: false, with: renderer)
        try Self.upload(orange, into: textures, keepPrevious: true, with: renderer)

        let viewSize = CGSize(width: 240, height: 240)
        let photoRect = CGRect(x: 20, y: 60, width: 200, height: 120)
        func sampleAt(_ blend: Float) throws -> (r: Double, g: Double, b: Double) {
            let rendered = try Self.render(
                FrameSurroundDrawState(
                    viewSize: viewSize, workspaceSize: viewSize, photoRect: photoRect, previousPhotoRect: photoRect,
                    palette: Self.darkPalette, outputSpace: .sRGB, intensity: 0.8, blend: blend,
                    hasCurrent: true, hasPrevious: true
                ),
                textures: textures, with: renderer
            )
            return rendered.mean(in: CGRect(x: 40, y: 12, width: 160, height: 36))
        }

        let start = try sampleAt(0)
        let mid = try sampleAt(0.5)
        let end = try sampleAt(1)
        #expect(start.b > start.r + 0.03)
        #expect(end.r > end.b + 0.03)
        #expect(mid.r > start.r && mid.r < end.r)
        #expect(mid.b < start.b && mid.b > end.b)
    }

    @Test func theTwoLooksNeverCrossfadeIntoEachOther() throws {
        let renderer = try Renderer(device: Self.device())
        let textures = FrameSurroundTextureSet()
        let image = try Self.makeTestImage(width: 480, height: 320) { x, _ in x % 8 < 4 ? (250, 250, 250) : (5, 5, 5) }
        let size = CGSize(width: 520, height: 400)
        let state = FrameSurroundDrawState(
            viewSize: size, workspaceSize: size, photoRect: CGRect(x: 20, y: 40, width: 480, height: 320),
            previousPhotoRect: nil, palette: Self.darkPalette, outputSpace: .sRGB, intensity: 0.68,
            blend: 1, hasCurrent: true, hasPrevious: false
        )
        func contrastAtTheEdge() throws -> Double {
            let rendered = try Self.render(state, textures: textures, with: renderer)
            let row = (200..<300).map { rendered.pixel($0, 39).r }
            return try #require(row.max()) - #require(row.min())
        }
        try Self.upload(#require(FrameSurroundSample.extract(from: image, targetSpace: .sRGB)), into: textures, with: renderer)
        #expect(try contrastAtTheEdge() > 0.9, "A blend carries the photograph's stripes over the edge")
        for blends in [false, true] {
            let sample = try #require(FrameSurroundSample.extract(from: image, targetSpace: .sRGB, blends: blends))
            try Self.upload(sample, into: textures, keepPrevious: true, with: renderer)
            #expect(textures.previous == nil)
            #expect(try (contrastAtTheEdge() > 0.9) == blends)
        }
    }

    @Test func switchingAspectKeepsThePreviousSurroundUntilTheFadeStarts() throws {
        let renderer = try Renderer(device: Self.device())
        let textures = FrameSurroundTextureSet()
        let old = try Self.makeTestImage(width: 300, height: 200) { _, _ in (215, 220, 255) }
        let new = try Self.makeTestImage(width: 100, height: 300) { _, _ in (25, 40, 15) }
        try Self.upload(#require(FrameSurroundSample.extract(from: old, targetSpace: .sRGB)), into: textures, with: renderer)
        let size = CGSize(width: 440, height: 400)
        var state = FrameSurroundDrawState(
            viewSize: size, workspaceSize: size, photoRect: CGRect(x: 70, y: 100, width: 300, height: 200),
            previousPhotoRect: nil, palette: Self.darkPalette, outputSpace: .sRGB, intensity: 0.68,
            blend: 1, hasCurrent: true, hasPrevious: false
        )
        let before = try Self.render(state, textures: textures, with: renderer)
        try Self.upload(#require(FrameSurroundSample.extract(from: new, targetSpace: .sRGB)), into: textures,
                        keepPrevious: true, with: renderer)
        state.previousPhotoRect = state.photoRect
        state.photoRect = CGRect(x: 170, y: 50, width: 100, height: 300)
        state.hasPrevious = true
        state.blend = 0
        let start = try Self.render(state, textures: textures, with: renderer)
        #expect(abs(before.pixel(100, 90).b - start.pixel(100, 90).b) <= 1.0 / 255)
    }

    @Test(arguments: [true, false])
    func backToBackAsyncUploadsDoNotCorruptInFlightCommandBuffers(_ blends: Bool) throws {
        let renderer = try Renderer(device: Self.device())
        let textures = FrameSurroundTextureSet()
        let blue = try #require(FrameSurroundSample.extract(
            from: try Self.makeTestImage(width: 48, height: 32) { _, _ in (20, 90, 245) }, targetSpace: .sRGB, blends: blends
        ))
        let orange = try #require(FrameSurroundSample.extract(
            from: try Self.makeTestImage(width: 48, height: 32) { _, _ in (245, 115, 25) }, targetSpace: .sRGB, blends: blends
        ))

        let viewSize = CGSize(width: 240, height: 240)
        let photoRect = CGRect(x: 20, y: 60, width: 200, height: 120)
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: Renderer.pixelFormat, width: 240, height: 240, mipmapped: false
        )
        desc.usage = [.renderTarget, .shaderRead]
        desc.storageMode = .shared
        let target1 = try #require(renderer.device.makeTexture(descriptor: desc))
        let target2 = try #require(renderer.device.makeTexture(descriptor: desc))

        let state = FrameSurroundDrawState(
            viewSize: viewSize, workspaceSize: viewSize, photoRect: photoRect, previousPhotoRect: nil,
            palette: Self.darkPalette, outputSpace: .sRGB, intensity: 0.85, blend: 1,
            hasCurrent: true, hasPrevious: false
        )

        let buf1 = try #require(renderer.upload(blue, into: textures, keepPrevious: false))
        let draw1 = try #require(renderer.draw(state, textures: textures, to: target1, on: buf1))
        draw1.commit()

        let buf2 = try #require(renderer.upload(orange, into: textures, keepPrevious: true))
        let draw2 = try #require(renderer.draw(state, textures: textures, to: target2, on: buf2))
        draw2.commit()

        try Self.finish(draw1)
        try Self.finish(draw2)
        let first = try Self.read(target1, of: viewSize).mean(in: CGRect(x: 40, y: 12, width: 160, height: 36))
        let second = try Self.read(target2, of: viewSize).mean(in: CGRect(x: 40, y: 12, width: 160, height: 36))
        #expect(first.b > first.r + 0.03, "First async upload should stay blue, got \(first)")
        #expect(second.r > second.b + 0.03, "Second async upload should be orange, got \(second)")
    }

    @Test func drawableSizeFollowsTheDisplayAndClampsInvalidInputs() {
        #expect(Renderer.drawableSize(for: CGSize(width: 1200, height: 800), backingScale: 1) == (1200, 800))
        #expect(Renderer.drawableSize(for: CGSize(width: 1200, height: 800), backingScale: 2) == (2400, 1600))
        #expect(Renderer.drawableSize(for: CGSize(width: 3200, height: 1600), backingScale: 2) == (4096, 2048))
        #expect(Renderer.drawableSize(for: .zero, backingScale: 2) == (1, 1))
        #expect(Renderer.drawableSize(for: CGSize(width: CGFloat.nan, height: 400), backingScale: 2) == (1, 1))
    }
}
