import ArgentCore
import Foundation
import Testing
@testable import ArgentRoll

@Suite struct SceneColorConsistencyTests {
    @Test func aCompleteRasterHasOneLuminancePerPixel() {
        let raster = SceneColorRaster(width: 60, height: 61, pixels: Array(repeating: 0.5, count: 60 * 61 * 4))
        #expect(raster.light.count == 60 * 61)
        #expect(raster.light.allSatisfy { abs($0 + 1) < 1e-6 })
    }

    @Test func inconsistentRastersDoNotStartFeatureExtraction() {
        for (width, height, channels) in [(Int.max, 60, 0), (0, 60, 4), (60, -60, 0), (60, 60, 4),
                                          (60, 60, 60 * 60 * 4 - 1), (60, 60, 60 * 60 * 4 + 4),
                                          (60, 60, 60 * 61 * 4), (65_536, 65_536, 0)] {
            let raster = SceneColorRaster(width: width, height: height, pixels: Array(repeating: 0, count: channels))
            #expect(raster.pixels.isEmpty && raster.light.isEmpty)
            let features = SceneColorFeatures(raster, stopped: { false })
            #expect(features.descriptorBytes == 0)
            #expect(features.matches(features).isEmpty)
        }
    }

    @Test func mixedSelectionKeepsAZeroIndoorMedianAfterReopening() throws {
        let stock = Stock(id: "scene", displayName: "Scene", status: "synthetic", boxSpeed: 400,
                          densityRange: 2.5, exposurePerUnit: SIMD3(repeating: 0.8),
                          negative: .identity(size: 2), print: .identity(size: 2))
        let frames = (0..<3).map {
            Frame(id: $0, url: URL(fileURLWithPath: "/scene/\($0).ARW"), info: ARWFrameInfo())
        }
        let cast = SIMD3<Float>(0.625, 0, -0.625)
        let aims = Dictionary(uniqueKeysWithValues: frames.map {
            ($0.url, PrintAim(level: Float($0.id) / 4, cast: cast, burn: 0.3, dodge: 0.1,
                              indoorBalance: $0.id == 2 ? 1 : 0))
        })
        let hashes = Dictionary(uniqueKeysWithValues: frames.map { ($0.url, String(repeating: String($0.id), count: 64)) })
        let matches = try #require(SceneColorSelection.matches(frames, aims: aims, stockDigest: stock.digest,
            ratedAt: .boxSpeed, rawSHA256: hashes, decoderVersions: aims.mapValues { _ in "9" }))
        let roll = RollControls(labBalance: .auto)
        for frame in frames {
            let baseline = try #require(aims[frame.url])
            var own = FrameControls()
            own.sceneColorMatch = matches[frame.url]
            let recipe = try Recipe.make(frame: frame, byteCount: 1, stock: stock, stockDigest: stock.digest,
                                         roll: roll, own: own, aim: baseline, sourceSHA256: hashes[frame.url], decoderVersion: "9")
            let reopened = try Recipe.decodeStrict(recipe.encoded())
            #expect(reopened.version == 21)
            #expect(reopened.frame.sceneColorMatch?.indoorBalance == 0)
            var expected = baseline
            expected.indoorBalance = 0
            #expect(reopened.render.settings.labBalance == roll.settings(for: stock, aim: expected).labBalance)
            #expect(reopened.frame.matchingSceneColor(baseline, stock: stock, digest: stock.digest, roll: roll,
                decoderVersion: "9", sha256: hashes[frame.url]) == expected)
        }
    }

    @Test func exposureShiftPreservesCornersAtBothEdgesOfTheSearchArea() throws {
        let side = 60
        var light = [Float](repeating: 0, count: side * side)
        for y in 0..<side where y <= 18 || y >= 41 {
            for x in 0..<side where x <= 18 || x >= 41 { light[y * side + x] = 1 }
        }
        let base = try #require(SequenceRaster(width: side, height: side, light: light))
        let brighter = try #require(SequenceRaster(width: side, height: side, light: light.map { $0 + 1 }))
        let matches = SceneColorFeatures(sequence: base).matches(SceneColorFeatures(sequence: brighter))
        let expected: Set<SIMD2<Float>> = [[18, 18], [41, 18], [18, 41], [41, 41]]
        #expect(Set(matches.map { $0.a.position }) == expected)
        #expect(matches.allSatisfy { $0.a.position == $0.b.position })
    }
}
