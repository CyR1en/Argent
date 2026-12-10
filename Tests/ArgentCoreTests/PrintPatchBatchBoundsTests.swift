import Foundation
import Testing
@testable import ArgentCore

/// `PrintPatchBatch.evaluate` reads its samples' companions through raw pointers: a weight for each, and with tone a base for
/// each and a table for every level. Given fewer, it stops the process rather than read past them.
@Suite struct PrintPatchBatchBoundsTests {
    static func stock() -> Stock {
        Stock(id: "patch", displayName: "Patch", status: "synthetic", boxSpeed: 400, densityRange: 2.5,
              exposurePerUnit: SIMD3(0.8, 0.85, 0.8), negative: .identity(size: 9), print: .identity(size: 9))
    }

    static func settings(tone: Bool) -> DevelopSettings {
        var settings = DevelopSettings()
        if tone { settings.tone = PrintTone(burn: 0.5) }
        return settings
    }

    static let samples: [SIMD3<Float>] = [SIMD3(repeating: 0.18), SIMD3(0.3, 0.2, 0.1), SIMD3(repeating: 0.05)]

    @Test func companionsOfEverySampleEvaluate() {
        let plain = PrintPatchBatch(resolvedStock: Self.stock(), baseSettings: Self.settings(tone: false), burn: 0,
                                    offsets: [.zero, SIMD3(repeating: 0.1)], toneTables: [])
        let (l, c) = plain.evaluate(samples: Self.samples, weights: [1, 1, 1], bases: [])
        #expect(l.count == 2 && c.count == 2 && l.allSatisfy(\.isFinite))
        let toned = PrintPatchBatch(resolvedStock: Self.stock(), baseSettings: Self.settings(tone: true), burn: 0.5,
                                    offsets: [.zero, SIMD3(repeating: 0.1)],
                                    toneTables: [SIMD4<Float>](repeating: .zero, count: 2 * PrintPatchBatch.toneTableEntries))
        let (tl, _) = toned.evaluate(samples: Self.samples, weights: [1, 1, 1], bases: [0, 0.5, -1])
        #expect(tl.count == 2 && tl.allSatisfy(\.isFinite))
    }

    @Test func aMissingWeightStops() async {
        await #expect(processExitsWith: .failure) {
            let batch = PrintPatchBatch(resolvedStock: PrintPatchBatchBoundsTests.stock(),
                                        baseSettings: PrintPatchBatchBoundsTests.settings(tone: false), burn: 0,
                                        offsets: [.zero], toneTables: [])
            _ = batch.evaluate(samples: PrintPatchBatchBoundsTests.samples, weights: [1], bases: [])
        }
    }

    @Test func aMissingToneBaseStops() async {
        await #expect(processExitsWith: .failure) {
            let batch = PrintPatchBatch(resolvedStock: PrintPatchBatchBoundsTests.stock(),
                                        baseSettings: PrintPatchBatchBoundsTests.settings(tone: true), burn: 0.5,
                                        offsets: [.zero],
                                        toneTables: [SIMD4<Float>](repeating: .zero, count: PrintPatchBatch.toneTableEntries))
            _ = batch.evaluate(samples: PrintPatchBatchBoundsTests.samples, weights: [1, 1, 1], bases: [0])
        }
    }

    @Test func aMissingToneTableStops() async {
        await #expect(processExitsWith: .failure) {
            let batch = PrintPatchBatch(resolvedStock: PrintPatchBatchBoundsTests.stock(),
                                        baseSettings: PrintPatchBatchBoundsTests.settings(tone: true), burn: 0.5,
                                        offsets: [.zero, .zero],
                                        toneTables: [SIMD4<Float>](repeating: .zero, count: PrintPatchBatch.toneTableEntries))
            _ = batch.evaluate(samples: PrintPatchBatchBoundsTests.samples, weights: [1, 1, 1], bases: [0, 0, 0])
        }
    }
}
