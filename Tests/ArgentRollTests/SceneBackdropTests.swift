@testable import ArgentRoll
import Foundation
import simd
import Testing

struct SceneBackdropTests {
    @Test(arguments: [Float.pi / 9, Float.pi / 2])
    func reframedBackgroundIdentifiesTheSettingAcrossExposureChanges(angle: Float) throws {
        let sizeA = SIMD2(360, 280), sizeB = SIMD2(240, 310)
        let centerA = SIMD2(Float(sizeA.x), Float(sizeA.y)) * 0.5
        let centerB = SIMD2(Float(sizeB.x), Float(sizeB.y)) * 0.5 + SIMD2(17, -13)
        let scale: Float = 1.28
        func project(_ point: SIMD2<Float>) -> SIMD2<Float> {
            centerB + Self.rotate(point - centerA, angle: angle) * scale
        }
        let a = Self.raster(sizeA) { Self.texture($0) }
        let b = Self.raster(sizeB) { Self.texture(centerA + Self.rotate($0 - centerB, angle: -angle) / scale) + 0.8 }
        let points = [Float(-56), -18, 18, 56].flatMap { y in
            [Float(-43), 0, 43].map { x in centerA + SIMD2(x, y) }
        }
        let overlap = try #require(SceneColorRegistration.backdropOverlap(a, b, anchors: Self.anchors(points, project),
                                                                        stopped: { false }))
        #expect(overlap.isVerified)

        var evidence = SceneColorRegistration.assess([], mutual: 12, geometric: 12, exposure: 0.8,
                                                     personPresent: false, maskKnown: true)
        evidence.setting = .init(anchors: 12, overlap: overlap)
        let repeatCheck = SceneRepeat.verify(a, headsA: [], b, headsB: [], registration: evidence, cameraShift: 0.8)
        #expect(repeatCheck.match == .registeredSurfaces && repeatCheck.colorVeto == .insufficientSetting)
        #expect(!evidence.authorizesMaterialPrint)
    }

    @Test(arguments: [false, true])
    func copiedForegroundDoesNotIdentifyADifferentRoom(similarPattern: Bool) throws {
        let size = SIMD2(320, 240), center = SIMD2<Float>(160, 120)
        func foreground(_ p: SIMD2<Float>) -> Bool { abs(p.x - center.x) < 57 && abs(p.y - center.y) < 54 }
        let a = Self.raster(size) { p in Self.texture(p) }
        let b = Self.raster(size) { p in
            if foreground(p) { return Self.texture(p) }
            if similarPattern { return Self.texture(p + SIMD2(231, 131)) }
            return Self.texture(Self.rotate(p, angle: .pi / 3) * 0.73)
        }
        let points = [Float(-39), -12, 12, 39].flatMap { y in
            [Float(-40), 0, 40].map { x in center + SIMD2(x, y) }
        }
        let overlap = try #require(SceneColorRegistration.backdropOverlap(a, b, anchors: Self.anchors(points, { $0 }),
                                                                        stopped: { false }))
        #expect(!overlap.isVerified)
    }

    @Test func shuffledTilesWithTheSameHistogramDoNotIdentifyASetting() throws {
        let size = SIMD2(320, 240)
        let a = Self.raster(size) { Self.texture($0) }
        let b = Self.raster(size) { p in
            if p.x < 160 && p.y < 120 { return Self.texture(p) }
            if p.x >= 160 && p.y < 120 { return Self.texture(SIMD2(p.x, p.y + 120)) }
            if p.x >= 160 { return Self.texture(SIMD2(p.x - 160, p.y)) }
            return Self.texture(SIMD2(p.x + 160, p.y - 120))
        }
        let points = [Float(20), 50, 80, 105].flatMap { y in [Float(25), 70, 120].map { SIMD2($0, y) } }
        let overlap = try #require(SceneColorRegistration.backdropOverlap(a, b, anchors: Self.anchors(points, { $0 }),
                                                                        stopped: { false }))
        #expect(!overlap.isVerified)
    }

    private static func anchors(_ points: [SIMD2<Float>], _ project: (SIMD2<Float>) -> SIMD2<Float>)
        -> [SceneColorFeatures.Match] {
        points.map { .init(a: .init(position: $0), b: .init(position: project($0))) }
    }

    private static func raster(_ size: SIMD2<Int>, stops: (SIMD2<Float>) -> Float) -> SceneColorRaster {
        var pixels: [Float16] = []
        for y in 0..<size.y {
            for x in 0..<size.x {
                let value = Float16(exp2(stops(SIMD2(Float(x), Float(y)))))
                pixels += [value, value, value, 1]
            }
        }
        let mask = SceneColorRaster.PersonMask(width: 16, height: 16, values: Array(repeating: 0, count: 256))
        return SceneColorRaster(width: size.x, height: size.y, pixels: pixels, person: mask)
    }

    private static func rotate(_ p: SIMD2<Float>, angle: Float) -> SIMD2<Float> {
        SIMD2(cos(angle) * p.x - sin(angle) * p.y, sin(angle) * p.x + cos(angle) * p.y)
    }

    private static func texture(_ p: SIMD2<Float>) -> Float {
        -2.5 + 0.4 * sin(0.20 * p.x + 0.078 * p.y)
             + 0.38 * sin(0.11 * p.y - 0.056 * p.x)
             + 0.25 * sin(0.36 * p.y + 0.10 * p.x)
    }
}
