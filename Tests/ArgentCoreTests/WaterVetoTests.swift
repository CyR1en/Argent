import Foundation
import Testing
@testable import ArgentCore

private enum Scene {
    static let model = ModelProvenance(recipeID: "test-recipe", weightsSHA256: String(repeating: "a", count: 64),
                                       canarySHA256: String(repeating: "b", count: 64), fileSHA256: String(repeating: "c", count: 64))
    static func seed(_ width: Int, _ height: Int, _ value: (Int, Int) -> Float) throws -> SkySeed {
        try SkySeed(width: width, height: height, values: (0..<(width * height)).map { value($0 % width, $0 / width) }, model: model)
    }
    static func water(side: Int, width: Int? = nil, height: Int? = nil, originY: Int = 0, _ value: (Int, Int) -> Float) throws -> WaterMap {
        try WaterMap(side: side, values: (0..<(side * side)).map { value($0 % side, $0 / side) }, square: side * 4,
                     contentWidth: width ?? side * 4, contentHeight: height ?? side * 4, originX: 0, originY: originY, model: model,
                     mapsSHA256: String(repeating: "d", count: 64))
    }
    static func score(_ value: Float) -> WaterScore { WaterScore(labels: ["lake": value, "river": value / 2]) }
}

@Suite struct WaterVetoTests {
    @Test func aSizeIsRefusedBeforeAnythingIsMultipliedByIt() {
        #expect(cellCount(3, 4, 2) == 24 && cellCount(0, 4) == nil && cellCount(4, -1) == nil)
        #expect(cellCount(.max, 1) == .max && cellCount(.max, 2) == nil && cellCount(1 << 40, 1 << 40, 3) == nil)
        for (width, height) in [(Int.max, 64), (64, Int.max), (1 << 40, 1 << 40), (0, 64), (64, -64)] {
            #expect(throws: MaskError.self) { try SkySeed(width: width, height: height, values: [0], model: Scene.model) }
        }
        func map(side: Int = 2, square: Int = 8, width: Int = 8, height: Int = 8, x: Int = 0, y: Int = 0) throws -> WaterMap {
            try WaterMap(side: side, values: [0, 0, 0, 0], square: square, contentWidth: width, contentHeight: height, originX: x, originY: y,
                         model: Scene.model, mapsSHA256: "")
        }
        #expect(throws: Never.self) { try map() }
        #expect(throws: MaskError.self) { try map(side: .max, square: .max) }
        #expect(throws: MaskError.self) { try map(side: 1 << 40, square: 1 << 41) }
        #expect(throws: MaskError.self) { try map(width: .max, x: 1) }
        #expect(throws: MaskError.self) { try map(height: 4, y: .max) }
        #expect(throws: MaskError.self) { try map(width: 4, x: 5) }
    }

    @Test func theConstantsAreS5s() {
        #expect(WaterGate.threshold == 0.03 && WaterVeto.gate == 0.03)
        #expect(WaterVeto.selected == 0.5 && WaterVeto.waterThreshold == 0.5 && WaterVeto.minimumShare == 0.01)
        #expect(WaterVeto.opening == 3 && WaterVeto.fringeRadius == 6 && SkySeed.clip == 0.6)
        #expect(WaterVeto.version == "water-veto-1")
        #expect(WaterGate.identifiers == ["water_body", "lake", "river", "ocean", "harbour", "waterways", "creek", "wetland"])
        #expect(SmartSeed.selectedLevel == 128)
    }

    @Test func belowTheGateNothingLoads() async throws {
        let seed = try Scene.seed(64, 48) { _, y in y < 24 ? 1 : 0.9 }
        let calls = Counter()
        for score in [Float(0), 0.01, 0.029, 0.0299999] {
            let (out, decision) = await WaterVeto.apply(to: seed, gate: Scene.score(score)) {
                calls.add()
                return try! Scene.water(side: 16) { _, _ in 1 }
            }
            #expect(out == seed && !decision.ran && !decision.fired && decision.removedPixels == 0 && decision.waterModel == nil)
            #expect(decision.seedBefore == WaterVeto.quantize(seed.values, width: 64, height: 48).identity)
        }
        #expect(calls.value == 0)
        let (_, atGate) = await WaterVeto.apply(to: seed, gate: Scene.score(0.03)) {
            calls.add()
            return try! Scene.water(side: 16) { _, _ in 0 }
        }
        #expect(calls.value == 1 && atGate.ran && !atGate.fired)
        await #expect(throws: MaskError.self) {
            _ = try await WaterVeto.apply(to: seed, gate: Scene.score(0.5)) { throw MaskError.invalid("no model") }
        }
    }

    @Test func theGateReadsTheWaterLabels() {
        #expect(WaterGate.score(["lake": 0.02, "ocean": 0.04, "sky": 0.9]) == 0.04)
        #expect(WaterGate.score(["sky": 0.9]) == 0 && WaterGate.score([:]) == 0)
        #expect(!WaterScore(labels: ["creek": 0.0299]).passes && WaterScore(labels: ["creek": 0.03]).passes)
        #expect(WaterScore(labels: ["wetland": 0.2]).labels.count == WaterGate.identifiers.count)
    }

    @Test func theFringeIsOpenCVsEllipse() {
        #expect(WaterVeto.ellipseHalfWidths(radius: 6) == [0, 3, 4, 5, 6, 6, 6, 6, 6, 5, 4, 3, 0])
        let one = (0..<(15 * 15)).map { $0 == 7 * 15 + 7 }
        let grown = WaterVeto.dilateEllipse(one, width: 15, height: 15, radius: 6)
        #expect(grown.filter { $0 }.count == [0, 3, 4, 5, 6, 6, 6, 6, 6, 5, 4, 3, 0].reduce(0) { $0 + 2 * $1 + 1 })
        #expect(grown[1 * 15 + 7] && !grown[1 * 15 + 6] && !grown[0 * 15 + 7])
    }

    @Test func theVetosMasksAreGrownAndShrunkPixelByPixel() {
        var generator = SystemRandomNumberGenerator()
        for (w, h) in [(1, 9), (9, 1), (2, 2), (17, 13), (70, 33)] {
            for density in [0.02, 0.5, 0.95] {
                let mask = (0..<(w * h)).map { _ in Double.random(in: 0..<1, using: &generator) < density }
                /// Whether any (or every) pixel of `mask` that `reaches` from each pixel, and is in the frame, is set.
                func joined(any: Bool, _ reaches: (Int, Int) -> Bool) -> [Bool] {
                    (0..<(w * h)).map { i in
                        var found = !any
                        for dy in -6...6 { for dx in -6...6 where reaches(dx, dy) {
                            let x = i % w + dx, y = i / w + dy
                            guard x >= 0, x < w, y >= 0, y < h else { continue }
                            found = any ? found || mask[y * w + x] : found && mask[y * w + x]
                        } }
                        return found
                    }
                }
                #expect(WaterVeto.erode3x3(mask, width: w, height: h) == joined(any: false) { abs($0) <= 1 && abs($1) <= 1 })
                #expect(WaterVeto.dilate3x3(mask, width: w, height: h) == joined(any: true) { abs($0) <= 1 && abs($1) <= 1 })
                for radius in [0, 1, 6] {
                    let half = WaterVeto.ellipseHalfWidths(radius: radius)
                    #expect(WaterVeto.dilateEllipse(mask, width: w, height: h, radius: radius)
                            == joined(any: true) { abs($1) <= radius && abs($0) <= half[$1 + radius] }, "\(w) × \(h), radius \(radius)")
                }
            }
        }
    }

    @Test func theSeedsLoopsKeepTheirRounding() throws {
        var generator = SystemRandomNumberGenerator()
        let finite = MaskPlanesTests.edges.filter(\.isFinite) + (0...510).map { Float($0) / 510 } + (0..<500).map { _ in Float.random(in: -1...2, using: &generator) }
        let padded = finite + [Float](repeating: 0, count: 16 * 80 - finite.count)
        #expect(WaterVeto.quantize(padded, width: 16, height: 80).plane == padded.map { UInt8(min(max(($0 * 255).rounded(.toNearestOrEven), 0), 255)) })
        let head = MaskPlanesTests.edges + finite
        let seed = try SkySeed(skyHead: head + [Float](repeating: 0, count: 16 * 80 - head.count), width: 16, height: 80, model: Scene.model)
        #expect(Array(seed.values.prefix(head.count)).map(\.bitPattern)
                == head.map { ($0.isNaN ? 0 : min(max($0, 0), SkySeed.clip) / SkySeed.clip).bitPattern })
        for wrong in [Float.nan, -0.1, (1 as Float).nextUp, .infinity, -.infinity] {
            #expect(throws: MaskError.self) { try SkySeed(width: 16, height: 16, values: [Float](repeating: 1, count: 255) + [wrong], model: Scene.model) }
        }
    }

    @Test func theOpeningAndTheOnePercentMinimum() throws {
        let w = 100, h = 100
        let seed = [Float](repeating: 1, count: w * h)
        func water(_ on: (Int, Int) -> Bool) -> [Float] { (0..<(w * h)).map { on($0 % w, $0 / w) ? 1 : 0 } }
        let block = WaterVeto.candidates(seed: seed, water: water { (40..<50).contains($0) && (60..<70).contains($1) }, width: w, height: h)
        #expect(block.share == 0.01 && block.mask.filter { $0 }.count == 100)
        let short = WaterVeto.candidates(seed: seed, water: water { (40..<49).contains($0) && (60..<71).contains($1) }, width: w, height: h)
        #expect(abs(short.share - 0.0099) < 1e-12 && !short.mask.contains(true))
        let specks = WaterVeto.candidates(seed: seed, water: water { ($0 % 3 == 0 && $1 % 3 == 0) || $1 == 90 && $0 < 2 }, width: w, height: h)
        #expect(specks.share == 0 && !specks.mask.contains(true))
        let soft = WaterVeto.candidates(seed: [Float](repeating: 0.49, count: w * h), water: water { _, _ in true }, width: w, height: h)
        #expect(soft.share == 0)
        let edge = WaterVeto.candidates(seed: seed, water: water { _, y in y >= 90 }, width: w, height: h)
        #expect(edge.share == 0.1 && edge.mask[99 * w] && edge.mask[90 * w + 50] && !edge.mask[89 * w + 50])
    }

    @Test func firingClearsTheFringeAndTheSoftSeedOnWater() {
        let w = 60, h = 40
        var seed = [Float](repeating: 0, count: w * h), water = [Float](repeating: 0, count: w * h), veto = [Bool](repeating: false, count: w * h)
        for y in 0..<h { for x in 0..<w {
            let i = y * w + x
            seed[i] = y < 10 ? 1 : 0.3
            if (20..<30).contains(y) && (20..<30).contains(x) { seed[i] = 0.9; water[i] = 0.9; veto[i] = true }
            if y == 35 && x == 5 { water[i] = 0.5 }
            if y == 36 && x == 5 { water[i] = 0.4999 }
        } }
        let out = WaterVeto.clear(seed: seed, veto: veto, water: water, width: w, height: h)
        #expect(out[25 * w + 25] == 0)
        #expect(out[25 * w + 31] == 0 && out[25 * w + 35] == 0)
        #expect(out[25 * w + 36] == 0.3)
        #expect(out[14 * w + 29] == 0 && out[14 * w + 30] == 0.3)
        #expect(out[15 * w + 32] == 0 && out[15 * w + 33] == 0.3)
        #expect(out[5 * w + 25] == 1)
        #expect(out[35 * w + 5] == 0 && out[36 * w + 5] == 0.3)
        #expect(WaterVeto.clear(seed: seed, veto: [Bool](repeating: false, count: w * h), water: water, width: w, height: h) == seed)
    }

    @Test func theWaterMapIsReadThroughThePicturesRectangle() throws {
        let side = 192
        let map = try WaterMap(side: side, values: (0..<(side * side)).map { Float($0 / side) }, square: 768, contentWidth: 768,
                               contentHeight: 512, originX: 0, originY: 128, model: Scene.model, mapsSHA256: "")
        let out = WaterVeto.resample(map, toWidth: 756, height: 504)
        for i in [0, 1, 250, 503] {
            let expected = Float((128 + (Double(i) + 0.5) * 512 / 504) / 4 - 0.5)
            #expect(abs(out[i * 756 + 17] - expected) < 1e-4, "row \(i)")
        }
        #expect(throws: MaskError.self) {
            try WaterMap(side: side, values: [], square: 768, contentWidth: 768, contentHeight: 512, originX: 0, originY: 128,
                         model: Scene.model, mapsSHA256: "")
        }
        #expect(throws: MaskError.self) {
            try WaterMap(side: side, values: map.values, square: 768, contentWidth: 768, contentHeight: 700, originX: 0, originY: 128,
                         model: Scene.model, mapsSHA256: "")
        }
    }

    @Test func aReflectionGoesAndTheSkyStays() async throws {
        let w = 96, h = 64
        let seed = try Scene.seed(w, h) { _, y in y < 21 ? 1 : y < 43 ? 0.1 : 0.8 }
        let water = { try Scene.water(side: 24, width: w, height: h, originY: 16) { _, y in y >= 12 ? 0.95 : 0 } }
        let (out, decision) = try await WaterVeto.apply(to: seed, gate: Scene.score(0.2), water: water)
        #expect(decision.ran && decision.fired && decision.waterModel == Scene.model && decision.mapsSHA256 == String(repeating: "d", count: 64))
        #expect(out.values[10 * w + 40] == 1 && out.values[20 * w + 40] == 1)
        #expect(!out.values[(43 * w)...].contains { $0 > 0 })
        #expect(!out.values[(37 * w)..<(43 * w)].contains { $0 > 0 })
        #expect(decision.removedSelectedShare == Double(21 * w) / Double(w * h))
        #expect(decision.removedPixels == 21 * w)
        #expect(decision.seedBefore == WaterVeto.quantize(seed.values, width: w, height: h).identity)
        #expect(WaterVeto.Decision(parameters: decision.parameters) == decision)
        #expect(decision.parameters["veto.constants"] == WaterVeto.constants)
        let mirror = try Scene.seed(w, h) { _, _ in 0.8 }
        let (gone, all) = try await WaterVeto.apply(to: mirror, gate: Scene.score(0.2)) {
            try Scene.water(side: 24, width: w, height: h, originY: 16) { _, _ in 0.9 }
        }
        #expect(all.fired && !gone.values.contains { $0 > 0 })
    }

    @Test func aSeedIsStoredInEightBits() throws {
        let raster = WaterVeto.quantize([0, 0.5, 1, 0.25, 1.5 / 255, 2.5 / 255] + [Float](repeating: 0, count: 250), width: 16, height: 16)
        #expect(Array(raster.plane.prefix(6)) == [0, 128, 255, 64, 2, 2])
        #expect(throws: MaskError.self) { try SkySeed(width: 4, height: 4, values: [Float](repeating: 0, count: 16), model: Scene.model) }
        #expect(throws: MaskError.self) { try SkySeed(width: 16, height: 16, values: [Float](repeating: 1.5, count: 256), model: Scene.model) }
        let head = try SkySeed(skyHead: [-0.2, 0, 0.3, 0.6, 0.9, .nan] + [Float](repeating: 0, count: 250), width: 16, height: 16, model: Scene.model)
        #expect(Array(head.values.prefix(6)) == [0, 0, 0.5, 1, 1, 0])
    }
}

@Suite struct WaterVetoGoldenTests {
    static let folder: URL? = {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let candidates = [ProcessInfo.processInfo.environment["ARGENT_WATER_VETO_GOLDEN"].map { URL(fileURLWithPath: $0) },
                          root.appendingPathComponent("references/masks/water-veto-golden")].compactMap { $0 }
        return candidates.first { FileManager.default.fileExists(atPath: $0.appendingPathComponent("DSC04073.meta.json").path) }
    }()

    static let removed: [String: ClosedRange<Double>] = [
        "Y-JG-A7-IV-FE-24-105-4908": 0.261...0.319, "a1017-kme_427": 0.0423...0.0517, "DSC04073": 0.0108...0.0132,
        "DSC04064": 0...0, "DSC04100": 0...0, "DSC04091": 0...0,
    ]

    @Test(.enabled(if: WaterVetoGoldenTests.folder != nil))
    func s5sGoldenMasksPassPixelForPixel() async throws {
        let folder = try #require(Self.folder)
        let ids = try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.hasSuffix(".meta.json") }
            .map { String($0.dropLast(".meta.json".count)) }.sorted()
        #expect(ids.count == 11)
        func floats(_ name: String) throws -> [Float] {
            try Data(contentsOf: folder.appendingPathComponent(name)).withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
        }
        for id in ids {
            let meta = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: folder.appendingPathComponent("\(id).meta.json"))) as? [String: Any])
            let w = try #require(meta["w"] as? Int), h = try #require(meta["h"] as? Int)
            let geo = try #require(meta["geo"] as? [String: Any])
            #expect(meta["thr"] as? Double == 0.5)
            let seed = try floats("\(id).seed.f32"), water = try floats("\(id).waterseed.f32"), out = try floats("\(id).out.f32")
            let veto = try Data(contentsOf: folder.appendingPathComponent("\(id).veto.u8")).map { $0 != 0 }
            #expect(seed.count == w * h && water.count == w * h && veto.count == w * h)

            let (mask, _) = WaterVeto.candidates(seed: seed, water: water, width: w, height: h)
            #expect(zip(mask, veto).filter { $0 != $1 }.count == 0, "\(id): veto pixels")
            #expect(mask.filter { $0 }.count == meta["veto_pixels"] as? Int, "\(id)")
            let fired = veto.contains(true)
            let expected = zip(out, water).map { fired && $1 >= WaterVeto.waterThreshold ? 0 : $0 }
            let cleared = WaterVeto.clear(seed: seed, veto: mask, water: water, width: w, height: h)
            #expect(cleared == expected, "\(id): cleared seed")

            let raw = try floats("\(id).waterraw.f32")
            let side = Int(Double(raw.count).squareRoot().rounded())
            let map = try WaterMap(side: side, values: raw, square: try #require(geo["H"] as? Int),
                                   contentWidth: try #require(geo["w"] as? Int), contentHeight: try #require(geo["h"] as? Int),
                                   originX: try #require(geo["left"] as? Int), originY: try #require(geo["top"] as? Int),
                                   model: Scene.model, mapsSHA256: "")
            let resampled = WaterVeto.resample(map, toWidth: w, height: h)
            let worst = zip(resampled, water).map { abs($0 - $1) }.max() ?? 0
            #expect(worst < 1e-5, "\(id): resample off by \(worst)")
            #expect(zip(resampled, water).filter { ($0 >= 0.5) != ($1 >= 0.5) }.isEmpty, "\(id): resample crosses 0.5")
            #expect(WaterVeto.candidates(seed: seed, water: resampled, width: w, height: h).mask == mask, "\(id)")

            let score = WaterScore(labels: ["lake": Float(try #require(meta["ws"] as? Double))])
            let (after, decision) = await WaterVeto.apply(to: try SkySeed(width: w, height: h, values: seed, model: Scene.model),
                                                          gate: score) { map }
            #expect(decision.fired == (score.passes && fired), "\(id)")
            if score.passes { #expect(after.values == expected, "\(id)") } else { #expect(after.values == seed, "\(id)") }
            let selectedBefore = seed.filter { $0 >= 0.5 }.count, selectedAfter = after.values.filter { $0 >= 0.5 }.count
            let share = Double(selectedBefore - selectedAfter) / Double(w * h)
            #expect(abs(share - decision.removedSelectedShare) < 1e-12)
            if let range = Self.removed[id] { #expect(range.contains(share), "\(id): removed \(share)") }
            let reference = Double(selectedBefore - out.filter { $0 >= 0.5 }.count) / Double(w * h)
            print("MEASURE water veto golden \(id): \(w)x\(h) gate \(score.score) veto px \(mask.filter { $0 }.count) "
                  + String(format: "removed %.4f%% of the frame (reference before the soft clear %.4f%%), soft mass %.4f%%, resample within %.2e",
                           share * 100, reference * 100, decision.removedSoftShare * 100, worst))
        }
    }
}

final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func add() { lock.withLock { count += 1 } }
    var value: Int { lock.withLock { count } }
}
