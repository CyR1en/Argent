import CoreGraphics
import Foundation
import Metal
import simd
import Testing
@testable import ArgentCore

@Suite struct GeometryStageTests {
    private typealias G = GeometrySettings

    // MARK: Fixtures

    /// A texture whose picture, top row first, holds `value(x, yTop)`: row `height - 1 - yTop` of the texture.
    private func texture(_ gpu: GPU, width: Int, height: Int, _ value: (Int, Int) -> SIMD4<Float>) throws -> PooledTexture {
        let image = try gpu.texturePool.acquire(width: width, height: height)
        var pixels = [Float16](repeating: 0, count: width * height * 4)
        for yTop in 0..<height {
            for x in 0..<width {
                let v = value(x, yTop), i = ((height - 1 - yTop) * width + x) * 4
                for c in 0..<4 { pixels[i + c] = Float16(v[c]) }
            }
        }
        pixels.withUnsafeBytes { image.texture.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0,
                                                       withBytes: $0.baseAddress!, bytesPerRow: width * 8) }
        return image
    }

    /// The picture in `texture`, top row first: `[yTop][x]`.
    private func picture(_ texture: MTLTexture) -> [[SIMD4<Float>]] {
        let raw = ExposureAnalyzer.pixels(of: texture), width = texture.width, height = texture.height
        return (0..<height).map { yTop in
            (0..<width).map { x in
                let i = ((height - 1 - yTop) * width + x) * 4
                return SIMD4(Float(raw[i]), Float(raw[i + 1]), Float(raw[i + 2]), Float(raw[i + 3]))
            }
        }
    }

    private static let orientations: [G.Orientation] = (0..<4).flatMap { turns in
        [G.Orientation(quarterTurns: turns), G.Orientation(quarterTurns: turns, flipHorizontal: true)]
    } + [G.Orientation(flipVertical: true), G.Orientation(quarterTurns: 1, flipVertical: true)]

    // MARK: The exact path

    @Test func ephemeralGPUsReuseBothGeometryPipelines() throws {
        let firstGPU = try GPU(maxIdlePoolBytes: 0)
        let secondGPU = try GPU(maxIdlePoolBytes: 0)
        #expect(firstGPU !== secondGPU)
        try #require(firstGPU.device === secondGPU.device)

        let first = try GeometryStage(gpu: firstGPU)
        let countAfterFirst = GeometryStage.pipelineCompileCount
        let second = try GeometryStage(gpu: secondGPU)
        #expect(countAfterFirst == 1)
        #expect(GeometryStage.pipelineCompileCount == countAfterFirst)

        let width = 41, height = 29
        func pixel(_ x: Int, _ y: Int) -> SIMD4<Float> { SIMD4(Float(x) / 40, Float(y) / 28, 0.5, 1) }
        let firstInput = try texture(firstGPU, width: width, height: height, pixel)
        let secondInput = try texture(secondGPU, width: width, height: height, pixel)
        let turn = G.Orientation(quarterTurns: 1)
        for settings in [try G(orientation: turn), try G(orientation: turn, straighten: 7)] {
            let resolved = try ResolvedGeometry(settings, sourceWidth: width, sourceHeight: height, applyCrop: false)
            let firstOutput = try first.apply(firstInput, resolved: resolved)
            let secondOutput = try second.apply(secondInput, resolved: resolved)
            #expect(picture(firstOutput.texture) == picture(secondOutput.texture))
        }
    }

    @Test func identityHandsTheInputBack() throws {
        let gpu = try GPU(), stage = try GeometryStage(gpu: gpu)
        let input = try texture(gpu, width: 20, height: 18) { x, y in SIMD4(Float(x), Float(y), 0, 1) }
        let intentOnly = try G(aspectLock: .square, constrainToImage: false)
        let resolved = try ResolvedGeometry(intentOnly, sourceWidth: 20, sourceHeight: 18)
        #expect(resolved.isIdentity && resolved.isExactPixelMap)
        #expect(try stage.apply(input, resolved: resolved) === input)
        // The Crop tab's uncropped canvas of a frame that is only cropped is the input too.
        let cropped = G.identity.settingCrop(try G.CropRect(x: 0.2, width: 0.8))
        #expect(try ResolvedGeometry(cropped, sourceWidth: 20, sourceHeight: 18, applyCrop: false).isIdentity)
        #expect(throws: ManualDevelopmentError.self) {
            try stage.apply(input, resolved: ResolvedGeometry(cropped, sourceWidth: 21, sourceHeight: 18))
        }
        // Tiny (< 16 px) frames still treat identity geometry as identity without stretching.
        let tiny = try texture(gpu, width: 10, height: 10) { x, y in SIMD4(Float(x), Float(y), 0, 1) }
        let tinyResolved = try ResolvedGeometry(.identity, sourceWidth: 10, sourceHeight: 10)
        #expect(tinyResolved.isIdentity && tinyResolved.outputWidth == 10 && tinyResolved.outputHeight == 10)
        #expect(try stage.apply(tiny, resolved: tinyResolved) === tiny)
    }

    @Test func cropsTurnsAndFlipsAreBitExact() throws {
        let gpu = try GPU(), stage = try GeometryStage(gpu: gpu)
        let width = 37, height = 23
        // Whole numbers below 2048 are exact in half precision, so every pixel names its own position.
        let input = try texture(gpu, width: width, height: height) { x, y in SIMD4(Float(x), Float(y), Float(x * 3 + y), 1) }
        let crops = [G.CropRect.full, try G.CropRect(x: 0.13, y: 0.27, width: 0.61, height: 0.55),
                     try G.CropRect(x: 0.5, y: 0, width: 0.5, height: 0.9)]
        for orientation in Self.orientations {
            for crop in crops {
                let settings = try G(crop: crop, orientation: orientation)
                let resolved = try ResolvedGeometry(settings, sourceWidth: width, sourceHeight: height)
                #expect(resolved.isExactPixelMap)
                #expect(resolved.canvasWidth == (orientation.swapsAxes ? height : width))
                let output = try stage.apply(input, resolved: resolved)
                #expect(output.width == resolved.outputWidth && output.height == resolved.outputHeight)
                let shown = picture(output.texture)
                let L = Double(max(width, height))
                for yTop in 0..<resolved.outputHeight {
                    for x in 0..<resolved.outputWidth {
                        // Where the solver says this pixel's centre comes from, in the source's own top-down pixels.
                        let source = resolved.outputToSource(CGPoint(x: (Double(x) + 0.5) / Double(resolved.outputWidth),
                                                                     y: (Double(yTop) + 0.5) / Double(resolved.outputHeight)))
                        let sx = Int((Double(source.x) * L).rounded(.down)), sy = Int((Double(source.y) * L).rounded(.down))
                        #expect(shown[yTop][x] == SIMD4(Float(sx), Float(sy), Float(sx * 3 + sy), 1),
                                "\(orientation) \(crop) at \(x), \(yTop)")
                    }
                }
            }
        }
    }

    @Test func quarterTurnsMoveTheCornersAsSeen() throws {
        let gpu = try GPU(), stage = try GeometryStage(gpu: gpu)
        let width = 30, height = 20
        let input = try texture(gpu, width: width, height: height) { x, y in SIMD4(Float(x), Float(y), 0, 1) }
        func corners(_ orientation: G.Orientation) throws -> (topLeft: SIMD2<Float>, topRight: SIMD2<Float>, bottomLeft: SIMD2<Float>) {
            let resolved = try ResolvedGeometry(try G(orientation: orientation), sourceWidth: width, sourceHeight: height)
            let p = picture(try stage.apply(input, resolved: resolved).texture)
            func at(_ x: Int, _ y: Int) -> SIMD2<Float> { SIMD2(p[y][x].x, p[y][x].y) }
            return (at(0, 0), at(p[0].count - 1, 0), at(0, p.count - 1))
        }
        let w = Float(width - 1), h = Float(height - 1)
        // Clockwise: the source's bottom left comes to the top left, its top left to the top right.
        let cw = try corners(G.Orientation(quarterTurns: 1))
        #expect(cw.topLeft == SIMD2(0, h) && cw.topRight == SIMD2(0, 0) && cw.bottomLeft == SIMD2(w, h))
        let half = try corners(G.Orientation(quarterTurns: 2))
        #expect(half.topLeft == SIMD2(w, h) && half.topRight == SIMD2(0, h))
        let ccw = try corners(G.Orientation(quarterTurns: 3))
        #expect(ccw.topLeft == SIMD2(w, 0) && ccw.topRight == SIMD2(w, h))
        let mirror = try corners(G.Orientation(flipHorizontal: true))
        #expect(mirror.topLeft == SIMD2(w, 0) && mirror.bottomLeft == SIMD2(w, h))
        let upsideDown = try corners(G.Orientation(flipVertical: true))
        #expect(upsideDown.topLeft == SIMD2(0, h) && upsideDown.topRight == SIMD2(w, h))
        // A crop keeps the canvas's top left: the top fifth of a picture is its top rows.
        let top = try ResolvedGeometry(G.identity.settingCrop(try G.CropRect(x: 0, y: 0, width: 1, height: 0.2)), sourceWidth: width,
                                       sourceHeight: height)
        let topRows = picture(try stage.apply(input, resolved: top).texture)
        #expect(topRows.count == 16 && topRows[0][0] == SIMD4(0, 0, 0, 1) && topRows[3][5] == SIMD4(5, 3, 0, 1))
    }

    // MARK: The solver

    @Test func homographiesRoundTrip() throws {
        let cases: [G] = [
            try G(straighten: 13.7),
            try G(orientation: G.Orientation(quarterTurns: 1, flipHorizontal: true), straighten: -31,
                  perspective: G.Perspective(vertical: 60, horizontal: -45, aspect: 30, scale: 120, offsetX: 10, offsetY: -20)),
            G.identity.settingCrop(try G.CropRect(x: 0.1, y: 0.2, width: 0.7, height: 0.5))
                .settingPerspective(try G.Perspective(vertical: -100, horizontal: 100)),
            try G(crop: G.CropRect(x: 0.05, y: 0.1, width: 0.9, height: 0.85), orientation: G.Orientation(quarterTurns: 3),
                  warpMode: .quad(G.CornerQuad(topLeft: MaskPoint(x: 0.1, y: 0.05), topRight: MaskPoint(x: 0.85, y: 0.12),
                                               bottomRight: MaskPoint(x: 0.95, y: 0.9), bottomLeft: MaskPoint(x: 0.02, y: 0.97)))),
        ]
        for settings in cases {
            for (width, height) in [(6000, 4000), (2000, 3000), (517, 389)] {
                let r = try ResolvedGeometry(settings, sourceWidth: width, sourceHeight: height)
                // The stage's two float matrices undo each other, to a hundredth of a texel at 6000 pixels.
                for (x, y) in [(0.5, 0.5), (Double(r.outputWidth) - 0.5, 0.5), (Double(r.outputWidth) / 3, Double(r.outputHeight) - 0.5)] {
                    let s = r.inverseHomography * SIMD3<Float>(Float(x), Float(y), 1)
                    let o = r.forwardHomography * (s / s.z)
                    #expect(abs(Double(o.x / o.z) - x) < 0.01 && abs(Double(o.y / o.z) - y) < 0.01)
                }
                for (nx, ny) in [(0.0, 0.0), (1.0, 1.0), (0.31, 0.77), (0.5, 0.5), (0.99, 0.02)] {
                    let source = r.outputToSource(CGPoint(x: nx, y: ny))
                    let back = r.sourceToOutput(source)
                    #expect(abs(back.x - nx) < 1e-4 && abs(back.y - ny) < 1e-4)
                    // The stage's float matrix agrees with the solver: output texture coordinates (rows from the bottom) to source
                    // texture coordinates.
                    let o = SIMD3<Float>(Float(nx * Double(r.outputWidth)), Float((1 - ny) * Double(r.outputHeight)), 1)
                    let s = r.inverseHomography * o
                    let L = Float(max(width, height))
                    #expect(abs(s.x / s.z - source.x * L) < 0.02)
                    #expect(abs(s.y / s.z - (Float(height) - source.y * L)) < 0.02)
                }
            }
        }
    }

    @Test func outputSizesFollowTheCrop() throws {
        let crop = try G.CropRect(x: 0.25, y: 0.1, width: 0.5, height: 0.333)
        let r = try ResolvedGeometry(try G(crop: crop, orientation: G.Orientation(quarterTurns: 1)), sourceWidth: 600, sourceHeight: 400)
        #expect(r.canvasWidth == 400 && r.canvasHeight == 600)
        #expect(r.outputWidth == 200 && r.outputHeight == 200)
        #expect(r.cropOriginX == 100 && r.cropOriginY == 60)
        let uncropped = try ResolvedGeometry(try G(crop: crop, straighten: 5), sourceWidth: 600, sourceHeight: 400, applyCrop: false)
        #expect(uncropped.outputWidth == 600 && uncropped.outputHeight == 400 && !uncropped.isExactPixelMap)
        let tiny = try ResolvedGeometry(G.identity.settingCrop(try G.CropRect(width: 0.05, height: 0.05)), sourceWidth: 100, sourceHeight: 80)
        #expect(tiny.outputWidth == 16 && tiny.outputHeight == 16)
        let quad = r.orientedQuadInCanvas
        #expect(quad.count == 4)
        // Turned clockwise, the source's top left is the canvas's top right.
        #expect(abs(quad[0].x - 1) < 1e-6 && abs(quad[0].y) < 1e-6)
    }

    @Test func fourCornerWarpTakesTheQuadToTheCanvas() throws {
        let corners = [MaskPoint(x: 0.12, y: 0.08), MaskPoint(x: 0.91, y: 0.14), MaskPoint(x: 0.97, y: 0.93), MaskPoint(x: 0.04, y: 0.88)]
        let quad = try G.CornerQuad(topLeft: corners[0], topRight: corners[1], bottomRight: corners[2], bottomLeft: corners[3])
        let width = 1200, height = 800
        let r = try ResolvedGeometry(try G(warpMode: .quad(quad)), sourceWidth: width, sourceHeight: height, applyCrop: false)
        let extent = SIMD2(Float(width), Float(height)) / Float(max(width, height))
        let targets = [CGPoint(x: 0, y: 0), CGPoint(x: 1, y: 0), CGPoint(x: 1, y: 1), CGPoint(x: 0, y: 1)]
        for (corner, target) in zip(corners, targets) {
            let shown = r.sourceToOutput(MaskPoint(x: corner.x * extent.x, y: corner.y * extent.y))
            #expect(abs(shown.x - target.x) < 1e-6 && abs(shown.y - target.y) < 1e-6)
        }
        // The refinement acts after the quad: Scale 200 doubles the centre's neighbourhood, as with the sliders.
        let refined = try ResolvedGeometry(try G(perspective: G.Perspective(scale: 200), warpMode: .quad(quad)), sourceWidth: width,
                                           sourceHeight: height, applyCrop: false)
        let centre = r.outputToSource(CGPoint(x: 0.5, y: 0.5))
        let moved = refined.sourceToOutput(centre)
        #expect(abs(moved.x - 0.5) < 1e-6 && abs(moved.y - 0.5) < 1e-6)
    }

    @Test func guidedUprightRectifiesItsGuides() throws {
        let extent = SIMD2<Double>(1, 2.0 / 3)
        // A picture taken with a tilted camera: straight lines through this keystone's inverse.
        let tilt = GeometrySolver.keystone(vertical: 55, horizontal: -30).inverse
        func guide(_ axis: G.GuideLine.Axis, _ a: SIMD2<Double>, _ b: SIMD2<Double>) throws -> G.GuideLine {
            func distorted(_ p: SIMD2<Double>) -> MaskPoint {
                let q = tilt * SIMD3(p.x, p.y, 1)
                return MaskPoint(x: Float(q.x / q.z / extent.x + 0.5), y: Float(q.y / q.z / extent.y + 0.5))
            }
            return try G.GuideLine(axis: axis, start: distorted(a), end: distorted(b))
        }
        let left = try guide(.vertical, SIMD2(-0.3, -0.25), SIMD2(-0.3, 0.25))
        let right = try guide(.vertical, SIMD2(0.35, -0.2), SIMD2(0.35, 0.3))
        let middle = try guide(.vertical, SIMD2(0.05, -0.3), SIMD2(0.05, 0.1))
        let top = try guide(.horizontal, SIMD2(-0.4, -0.2), SIMD2(0.4, -0.2))
        let bottom = try guide(.horizontal, SIMD2(-0.3, 0.22), SIMD2(0.45, 0.22))
        for lines in [[left, right], [left, right, top, bottom], [left, middle, right, bottom], [left, top], [top, bottom]] {
            let h = try GeometrySolver.guided(lines, canvasExtent: extent)
            for line in lines {
                func mapped(_ p: MaskPoint) -> SIMD2<Double> {
                    let q = h * SIMD3((Double(p.x) - 0.5) * extent.x, (Double(p.y) - 0.5) * extent.y, 1)
                    return SIMD2(q.x / q.z, q.y / q.z)
                }
                let a = mapped(line.start), b = mapped(line.end)
                if line.axis == .vertical { #expect(abs(a.x - b.x) < 1e-5, "\(lines.count) guides") }
                else { #expect(abs(a.y - b.y) < 1e-5, "\(lines.count) guides") }
            }
            // The centre stays, and so does the area there.
            let centre = h * SIMD3(0, 0, 1)
            #expect(abs(centre.x / centre.z) < 1e-9 && abs(centre.y / centre.z) < 1e-9)
            #expect(abs(h[0][0] * h[1][1] - h[1][0] * h[0][1] - h[2][2] * h[2][2]) < 1e-6)
        }
        // Through the whole resolve: the guides come out upright on the output.
        let r = try ResolvedGeometry(try G(warpMode: .guided([left, right, top])), sourceWidth: 1500, sourceHeight: 1000, applyCrop: false)
        for line in [left, right] {
            let a = r.sourceToOutput(MaskPoint(x: line.start.x, y: line.start.y * 2 / 3))
            let b = r.sourceToOutput(MaskPoint(x: line.end.x, y: line.end.y * 2 / 3))
            #expect(abs(a.x - b.x) < 1e-5)
        }
        // Guides that are not what they claim to be are refused.
        let flat = try G.GuideLine(axis: .vertical, start: MaskPoint(x: 0.1, y: 0.5), end: MaskPoint(x: 0.9, y: 0.52))
        let flat2 = try G.GuideLine(axis: .vertical, start: MaskPoint(x: 0.1, y: 0.6), end: MaskPoint(x: 0.9, y: 0.6))
        #expect(throws: ManualDevelopmentError.self) {
            try ResolvedGeometry(try G(warpMode: .guided([flat, flat2])), sourceWidth: 1500, sourceHeight: 1000)
        }
        // Duplicate or collinear guides have no unique vanishing point and are deterministically rejected.
        let colA = try G.GuideLine(axis: .vertical, start: MaskPoint(x: 0.5, y: 0.1), end: MaskPoint(x: 0.5, y: 0.4))
        let colB = try G.GuideLine(axis: .vertical, start: MaskPoint(x: 0.5, y: 0.6), end: MaskPoint(x: 0.5, y: 0.9))
        #expect(throws: ManualDevelopmentError.self) {
            try ResolvedGeometry(try G(warpMode: .guided([colA, colA])), sourceWidth: 1500, sourceHeight: 1000)
        }
        #expect(throws: ManualDevelopmentError.self) {
            try ResolvedGeometry(try G(warpMode: .guided([colA, colB])), sourceWidth: 1500, sourceHeight: 1000)
        }
    }

    @Test func constrainedCropStaysInsideThePicture() throws {
        let tilts: [G.Perspective] = [.identity, try G.Perspective(vertical: -70), try G.Perspective(vertical: 40, horizontal: 60),
                                      try G.Perspective(horizontal: -100, scale: 80), try G.Perspective(aspect: 50, scale: 150, offsetX: 30)]
        let locks: [G.AspectRatio] = [.original, .free, .square, .xpan, .fourByFive]
        for (width, height) in [(600, 400), (400, 600)] {
            for straighten: Float in [-45, -17.3, -1, 0, 0.5, 7, 30, 45] {
                for (index, tilt) in tilts.enumerated() {
                    let lock = locks[(index + Int(straighten.magnitude)) % locks.count]
                    let orientation = G.Orientation(quarterTurns: index % 4)
                    let settings = try G(aspectLock: lock, orientation: orientation, straighten: straighten, perspective: tilt)
                    let crop = settings.constrainedCrop(sourceWidth: width, sourceHeight: height)
                    let resolved = try ResolvedGeometry(settings.settingCrop(crop), sourceWidth: width, sourceHeight: height)
                    let L = Float(max(width, height))
                    for corner in [CGPoint(x: 0, y: 0), CGPoint(x: 1, y: 0), CGPoint(x: 1, y: 1), CGPoint(x: 0, y: 1)] {
                        let p = resolved.outputToSource(corner)
                        #expect(p.x * L >= -0.01 && p.y * L >= -0.01 && p.x * L <= Float(width) + 0.01 && p.y * L <= Float(height) + 0.01,
                                "\(straighten)° \(tilt) \(lock): \(corner) -> \(p.x * L), \(p.y * L)")
                    }
                    let canvas = SIMD2(Double(resolved.canvasWidth), Double(resolved.canvasHeight))
                    if let ratio = lock.ratio(canvasWidth: resolved.canvasWidth, canvasHeight: resolved.canvasHeight),
                       crop.width > G.CropRect.minimumExtent, crop.height > G.CropRect.minimumExtent {
                        #expect(abs(Double(crop.width) * canvas.x / (Double(crop.height) * canvas.y) / ratio - 1) < 1e-3, "\(lock)")
                    }
                }
            }
        }
        // Unturned and unwarped, the whole picture fits.
        #expect(G.identity.constrainedCrop(sourceWidth: 600, sourceHeight: 400) == .full)
        // Turned by θ, the largest centred crop of the picture's own shape is 1 / (cos θ + (W/H) sin θ) of it.
        for degrees: Float in [3, 10, 25] {
            let crop = try G(straighten: degrees).constrainedCrop(sourceWidth: 6000, sourceHeight: 4000)
            let theta = Double(degrees) * .pi / 180
            let expected = 1 / (cos(theta) + 1.5 * sin(theta))
            #expect(abs(Double(crop.width) - expected) < 1e-3 && abs(Double(crop.height) - expected) < 1e-3)
            #expect(abs(crop.midX - 0.5) < 1e-5 && abs(crop.midY - 0.5) < 1e-5)
        }
        // A small crop that fits keeps its size and place.
        let small = try G.CropRect(x: 0.3, y: 0.3, width: 0.2, height: 0.2)
        let kept = try G(crop: small, aspectLock: .free, straighten: 5).constrainedCrop(sourceWidth: 600, sourceHeight: 400)
        #expect(abs(kept.x - small.x) < 1e-5 && abs(kept.width - small.width) < 1e-5 && abs(kept.height - small.height) < 1e-5)
        // One that does not fit keeps its size and moves in as little as it can.
        let corner = try G.CropRect(x: 0, y: 0, width: 0.2, height: 0.2)
        let moved = try G(crop: corner, aspectLock: .free, straighten: 10).constrainedCrop(sourceWidth: 600, sourceHeight: 400)
        #expect(abs(moved.width - 0.2) < 1e-5 && moved.x > 0 && moved.y > 0)
        // Constrain to Image off leaves the crop alone.
        let loose = try G(crop: corner, straighten: 10, constrainToImage: false)
        #expect(loose.constrained(sourceWidth: 600, sourceHeight: 400) == loose)
    }

    @Test func singularWarpsAreRefused() throws {
        // The sides meet inside the picture, so the warp's horizon crosses it.
        let wedge = try G.CornerQuad(topLeft: MaskPoint(x: 0.45, y: 0.4), topRight: MaskPoint(x: 0.55, y: 0.4),
                                     bottomRight: MaskPoint(x: 1, y: 1), bottomLeft: MaskPoint(x: 0, y: 1))
        #expect(throws: ManualDevelopmentError.self) {
            try ResolvedGeometry(try G(warpMode: .quad(wedge)), sourceWidth: 600, sourceHeight: 400)
        }
        #expect(throws: ManualDevelopmentError.self) { try ResolvedGeometry(.identity, sourceWidth: 0, sourceHeight: 400) }
        // The sliders' extremes stay well clear of the horizon — both uncropped and unconstrained cropped.
        let extreme = try G(straighten: 45, perspective: G.Perspective(vertical: 100, horizontal: -100, aspect: -100, scale: 50,
                                                                       offsetX: 100, offsetY: -100), constrainToImage: false)
        #expect(throws: Never.self) {
            try ResolvedGeometry(extreme, sourceWidth: 600, sourceHeight: 400, applyCrop: false)
        }
        #expect(throws: Never.self) {
            try ResolvedGeometry(extreme, sourceWidth: 600, sourceHeight: 400, applyCrop: true)
        }
        // A wedge's constrained crop gives up and keeps the crop.
        let settings = try G(warpMode: .quad(wedge))
        #expect(settings.constrainedCrop(sourceWidth: 600, sourceHeight: 400) == settings.crop)
    }

    // MARK: The warp path

    private func weights(_ t: Double) -> [Double] {
        let t2 = t * t, t3 = t2 * t
        return [-0.5 * t3 + t2 - 0.5 * t, 1.5 * t3 - 2.5 * t2 + 1, -1.5 * t3 + 2 * t2 + 0.5 * t, 0.5 * t3 - 0.5 * t2]
    }

    /// The warp kernel on the CPU, without supersampling, in texture rows.
    private func reference(_ input: MTLTexture, _ r: ResolvedGeometry) -> [Double] {
        let raw = ExposureAnalyzer.pixels(of: input), width = input.width, height = input.height
        let m = r.inverseHomography
        let ratio = Double(GeometryStage.limiterRatio), limit = (ratio - 1) / (ratio + 1)
        var out = [Double](repeating: 1, count: r.outputWidth * r.outputHeight * 4)
        for y in 0..<r.outputHeight {
            for x in 0..<r.outputWidth {
                let h = m * SIMD3<Float>(Float(x) + 0.5, Float(y) + 0.5, 1)
                let px = Double(h.x / h.z) - 0.5, py = Double(h.y / h.z) - 0.5
                let outside = max(-px, px - Double(width - 1), -py, py - Double(height - 1))
                let coverage = min(max(1 - outside, 0), 1)
                let bx = Int(floor(px)), by = Int(floor(py))
                let wx = weights(px - Double(bx)), wy = weights(py - Double(by))
                for ch in 0..<3 {
                    var sum = 0.0, all: [Double] = [], near: [Double] = []
                    for j in 0..<4 {
                        for i in 0..<4 {
                            let sx = min(max(bx - 1 + i, 0), width - 1), sy = min(max(by - 1 + j, 0), height - 1)
                            let s = Double(raw[(sy * width + sx) * 4 + ch])
                            sum += wy[j] * wx[i] * s
                            all.append(s)
                            if (1...2).contains(i) && (1...2).contains(j) { near.append(s) }
                        }
                    }
                    let lo = all.min()!, hi = all.max()!
                    if hi - lo > limit * (abs(hi) + abs(lo)) { sum = min(max(sum, near.min()!), near.max()!) }
                    out[(y * r.outputWidth + x) * 4 + ch] = coverage > 0 ? sum * coverage : 0
                }
            }
        }
        return out
    }

    @Test func warpMatchesItsReference() throws {
        let gpu = try GPU(), stage = try GeometryStage(gpu: gpu)
        let width = 41, height = 29
        let input = try texture(gpu, width: width, height: height) { x, y in
            SIMD4(Float(x) / 40, Float(y) / 28, 0.5 + 0.4 * sin(Float(x * y) / 30), 1)
        }
        let cases: [(G, Bool)] = [
            (try G(straighten: 7), false),
            (try G(crop: G.CropRect(x: 0.1, y: 0.05, width: 0.8, height: 0.7), orientation: G.Orientation(quarterTurns: 1),
                   straighten: -12, constrainToImage: false), true),
            (try G(perspective: G.Perspective(vertical: 35, horizontal: -20, scale: 110)), false),
        ]
        for (settings, crop) in cases {
            let resolved = try ResolvedGeometry(settings, sourceWidth: width, sourceHeight: height, applyCrop: crop)
            #expect(!resolved.isExactPixelMap)
            let output = try stage.apply(input, resolved: resolved)
            let expected = reference(input.texture, resolved)
            let shown = ExposureAnalyzer.pixels(of: output.texture)
            var worst = 0.0
            for i in shown.indices where i % 4 != 3 { worst = max(worst, abs(Double(shown[i]) - expected[i])) }
            #expect(worst < 2e-3, "\(settings)")
            #expect(shown.enumerated().allSatisfy { $0.offset % 4 != 3 || $0.element == 1 })
        }
    }

    @Test func warpAndCopyAgreeOnOrientation() throws {
        let gpu = try GPU(), stage = try GeometryStage(gpu: gpu)
        let width = 33, height = 21
        let input = try texture(gpu, width: width, height: height) { x, y in SIMD4(Float(x) / 32, Float(y) / 20, 0.25, 1) }
        for orientation in Self.orientations {
            let exact = try ResolvedGeometry(try G(orientation: orientation), sourceWidth: width, sourceHeight: height)
            // A thousandth of a degree takes the warp path and moves nothing by a visible amount.
            let warped = try ResolvedGeometry(try G(orientation: orientation, straighten: 0.001), sourceWidth: width, sourceHeight: height)
            #expect(exact.isExactPixelMap && !warped.isExactPixelMap)
            let a = picture(try stage.apply(input, resolved: exact).texture)
            let b = picture(try stage.apply(input, resolved: warped).texture)
            for y in 1..<(a.count - 1) {
                for x in 1..<(a[0].count - 1) { #expect(simd_reduce_max(simd_abs(a[y][x] - b[y][x])) < 2e-3, "\(orientation)") }
            }
        }
    }

    @Test func limiterKeepsEdgesFromRinging() throws {
        let gpu = try GPU(), stage = try GeometryStage(gpu: gpu)
        let width = 48, height = 32
        // A hard edge and a bright line, enlarged and turned: Catmull-Rom alone would undershoot below zero beside them.
        let input = try texture(gpu, width: width, height: height) { x, y in
            let v: Float = x < 20 ? 0 : (x == 30 || y == 12 ? 8 : 1)
            return SIMD4(v, v, v, 1)
        }
        for settings in [try G(straighten: 7, perspective: G.Perspective(scale: 160)), try G(straighten: -23),
                         try G(perspective: G.Perspective(vertical: 80, horizontal: 50, scale: 180))] {
            let resolved = try ResolvedGeometry(settings, sourceWidth: width, sourceHeight: height, applyCrop: false)
            let shown = ExposureAnalyzer.pixels(of: try stage.apply(input, resolved: resolved).texture)
            #expect(shown.allSatisfy { $0 >= 0 && $0 <= 8 && $0.isFinite })
        }
    }

    @Test func shrinkingSupersamplesAndFadesToBlack() throws {
        let gpu = try GPU(), stage = try GeometryStage(gpu: gpu)
        let width = 64, height = 48
        let input = try texture(gpu, width: width, height: height) { _, _ in SIMD4(0.25, 0.5, 0.75, 1) }
        // Scale 50 halves the picture: two source texels to an output texel, past the supersampling threshold.
        let resolved = try ResolvedGeometry(try G(straighten: 10, perspective: G.Perspective(scale: 50), constrainToImage: false),
                                            sourceWidth: width, sourceHeight: height, applyCrop: false)
        let p = picture(try stage.apply(input, resolved: resolved).texture)
        // The middle is the source; the corners, far outside it, are black.
        #expect(simd_reduce_max(simd_abs(p[24][32] - SIMD4(0.25, 0.5, 0.75, 1))) < 1e-3)
        #expect(p[0][0] == SIMD4(0, 0, 0, 1) && p[47][63] == SIMD4(0, 0, 0, 1))
        // Across the edge the coverage falls smoothly: along the middle row from inside to outside, each value at most the last.
        let row = p[24].map(\.x)
        #expect(zip(row.dropFirst(32), row.dropFirst(33)).allSatisfy { $1 <= $0 + 1e-3 })
    }

    @Test func developPipelineVersionNamesTheStageOnlyWhenItRuns() throws {
        let settings = DevelopSettings(manual: try ManualRenderSettings(
            adjustments: ManualAdjustments.identity.settingGeometry(try G(orientation: G.Orientation(quarterTurns: 2))), referenceStops: 0))
        #expect(RenderGraph.version(for: settings).contains("+geometry-" + GeometryStage.version))
        #expect(RenderGraph.version(for: DevelopSettings()) == RenderGraph.version)
    }

    @Test func constrainedCropProducesCleanEdgesUnderStrongMinification() throws {
        let gpu = try GPU(), stage = try GeometryStage(gpu: gpu)
        let width = 120, height = 80
        let input = try texture(gpu, width: width, height: height) { _, _ in SIMD4(1, 1, 1, 1) }
        let cases: [G] = [
            try G(straighten: 15, perspective: G.Perspective(vertical: -80, horizontal: 60, aspect: -50, scale: 50)),
            try G(straighten: -25, perspective: G.Perspective(vertical: 100, horizontal: -100, scale: 50)),
            try G(aspectLock: .square, straighten: 12, perspective: G.Perspective(scale: 50, offsetX: 30, offsetY: -25)),
        ]
        for base in cases {
            let constrained = base.constrained(sourceWidth: width, sourceHeight: height)
            let resolved = try ResolvedGeometry(constrained, sourceWidth: width, sourceHeight: height)
            let shown = ExposureAnalyzer.pixels(of: try stage.apply(input, resolved: resolved).texture)
            var minChannel: Float = 1
            for i in shown.indices where i % 4 != 3 { minChannel = min(minChannel, Float(shown[i])) }
            #expect(minChannel >= 0.999, "\(base): edge darkened to \(minChannel)")
        }

        // Tapered quad accepted by containsCrop and reduced preview renders with snapConstrainedToCoverage retain full GPU coverage.
        let taperedQuad = try G.CornerQuad(
            topLeft: MaskPoint(x: 0.2, y: 0), topRight: MaskPoint(x: 0.8, y: 0.2),
            bottomRight: MaskPoint(x: 0.8, y: 0.8), bottomLeft: MaskPoint(x: 0.2, y: 1)
        )
        let tapered = try ResolvedGeometry(try G(warpMode: .quad(taperedQuad)), sourceWidth: width, sourceHeight: height)
        let taperedPixels = ExposureAnalyzer.pixels(of: try stage.apply(input, resolved: tapered).texture)
        var taperedMin: Float = 1
        for i in taperedPixels.indices where i % 4 != 3 { taperedMin = min(taperedMin, Float(taperedPixels[i])) }
        #expect(taperedMin >= 0.999, "tapered quad darkened to \(taperedMin)")

        // Reduced preview renders with clampConstrainedEdges retain 100% GPU coverage without shifting crop origin/dimensions.
        let edgeCrop = try G(crop: .init(x: 0.241, y: 0.4, width: 0.2, height: 0.2),
                             perspective: .init(scale: 50, offsetX: -1.8), constrainToImage: true)
        for (pw, ph) in [(4840, 3227), (1400, 933)] {
            let previewWhite = try texture(gpu, width: pw, height: ph) { _, _ in SIMD4(1, 1, 1, 1) }
            let unsnapped = try ResolvedGeometry(edgeCrop, sourceWidth: pw, sourceHeight: ph, applyCrop: true)
            let clampedPreview = try ResolvedGeometry(edgeCrop, sourceWidth: pw, sourceHeight: ph,
                                                      applyCrop: true, clampConstrainedEdges: true)
            #expect(clampedPreview.cropOriginX == unsnapped.cropOriginX && clampedPreview.cropOriginY == unsnapped.cropOriginY)
            #expect(clampedPreview.outputWidth == unsnapped.outputWidth && clampedPreview.outputHeight == unsnapped.outputHeight)
            #expect(clampedPreview.clampEdgeCoverage)
            let previewPixels = ExposureAnalyzer.pixels(of: try stage.apply(previewWhite, resolved: clampedPreview).texture)
            var previewMin: Float = 1
            for i in previewPixels.indices where i % 4 != 3 { previewMin = min(previewMin, Float(previewPixels[i])) }
            #expect(previewMin >= 0.999, "reduced \(pw)×\(ph) preview edge darkened to \(previewMin)")
        }
        // Genuinely overhanging crops do not clamp edges and still fade to black outside the warped image.
        let smallWhite = try texture(gpu, width: 120, height: 80) { _, _ in SIMD4(1, 1, 1, 1) }
        let overhang = try G(crop: .init(x: 0.15, y: 0.4, width: 0.2, height: 0.2),
                             perspective: .init(scale: 50, offsetX: -1.8), constrainToImage: true)
        let overhangResolved = try ResolvedGeometry(overhang, sourceWidth: 120, sourceHeight: 80,
                                                    applyCrop: true, clampConstrainedEdges: true)
        #expect(!overhangResolved.clampEdgeCoverage)
        let overhangPixels = ExposureAnalyzer.pixels(of: try stage.apply(smallWhite, resolved: overhangResolved).texture)
        var overhangMin: Float = 1
        for i in overhangPixels.indices where i % 4 != 3 { overhangMin = min(overhangMin, Float(overhangPixels[i])) }
        #expect(overhangMin < 0.01)
    }

    @Test func multiBandCopyWarpAndMixedParityAreExact() throws {
        let gpu = try GPU(), stage = try GeometryStage(gpu: gpu)
        // Mixed parity (odd width × even height) across all orientations.
        let mixed = try texture(gpu, width: 37, height: 24) { x, y in SIMD4(Float(x), Float(y), 0, 1) }
        for orientation in [G.Orientation(quarterTurns: 1), G.Orientation(quarterTurns: 3), G.Orientation(flipHorizontal: true)] {
            let resolved = try ResolvedGeometry(try G(crop: G.CropRect(x: 0.1, y: 0.15, width: 0.7, height: 0.6), orientation: orientation),
                                                sourceWidth: 37, sourceHeight: 24)
            let out = try stage.apply(mixed, resolved: resolved)
            let shown = picture(out.texture)
            let L = Double(max(37, 24))
            for yTop in [0, resolved.outputHeight / 2, resolved.outputHeight - 1] {
                for x in [0, resolved.outputWidth / 2, resolved.outputWidth - 1] {
                    let s = resolved.outputToSource(CGPoint(x: (Double(x) + 0.5) / Double(resolved.outputWidth),
                                                            y: (Double(yTop) + 0.5) / Double(resolved.outputHeight)))
                    let sx = Int((Double(s.x) * L).rounded(.down)), sy = Int((Double(s.y) * L).rounded(.down))
                    #expect(shown[yTop][x] == SIMD4(Float(sx), Float(sy), 0, 1))
                }
            }
        }
        // Multi-band (> GeometryStage.bandRows = 512) copy and warp paths both produce seamless bands.
        let w = 640, h = 620
        let large = try texture(gpu, width: w, height: h) { x, y in SIMD4(Float(x) / Float(w), Float(y) / Float(h), 0.5, 1) }
        let copyResolved = try ResolvedGeometry(try G(orientation: G.Orientation(quarterTurns: 1)), sourceWidth: w, sourceHeight: h)
        let copyOut = picture(try stage.apply(large, resolved: copyResolved).texture)
        #expect(copyOut.count == w && copyOut[0].count == h)
        // Sample straddling the 512-row band boundary in the output.
        for yTop in [510, 511, 512, 513] {
            let expected = SIMD4<Float>(Float(yTop) / Float(w), Float(h - 1 - 10) / Float(h), 0.5, 1)
            #expect(simd_reduce_max(simd_abs(copyOut[yTop][10] - expected)) < 2e-3)
        }
        let warpResolved = try ResolvedGeometry(try G(straighten: 5, constrainToImage: false), sourceWidth: w, sourceHeight: h, applyCrop: false)
        let warpOut = picture(try stage.apply(large, resolved: warpResolved).texture)
        #expect(warpOut.count == h && warpOut[0].count == w)
        // Across the 512-row band seam (near output texture row 512 -> yTop = h - 512 = 108), adjacent rows vary smoothly.
        let seamY = h - stage.bandRows
        for x in stride(from: 100, to: w - 100, by: 40) {
            #expect(simd_reduce_max(simd_abs(warpOut[seamY][x] - warpOut[seamY - 1][x])) < 0.01)
            #expect(simd_reduce_max(simd_abs(warpOut[seamY + 1][x] - warpOut[seamY][x])) < 0.01)
        }
    }
}
