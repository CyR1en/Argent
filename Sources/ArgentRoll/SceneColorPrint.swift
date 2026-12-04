import ArgentCore
import Foundation
import simd

/// Tests the stock's own negative and paper response at the frame's unchanged Detail aim.
enum SceneColorPrint {
    struct Proposal {
        let settings: DevelopSettings
        let stops: SIMD3<Float>
    }

    struct FrameProbe: Encodable, Sendable {
        let newLow: SIMD3<Float>
        let newHigh: SIMD3<Float>
        let newNearLow: SIMD3<Float>
        let newNearHigh: SIMD3<Float>
        let peakTileClipping: Float
        let medianLightness: Float
        let p95Lightness: Float
        let anchorLightness: Float?
        let anchorChroma: Float?

        var status: String {
            if max(newLow.max(), newHigh.max()) > 0.0005 || max(newNearLow.max(), newNearHigh.max()) > 0.003
                || peakTileClipping > 0.01 {
                return "output-clipping"
            }
            if abs(medianLightness) > 0.75 || p95Lightness > 1.5 { return "output-lightness" }
            if let anchorLightness, let anchorChroma, anchorLightness > 0.75 || anchorChroma > 3 {
                return "print-anchor"
            }
            return "preserved"
        }
    }

    struct Pixels {
        let rgb: [SIMD3<Float>]
        let width: Int

        func compare(to candidate: Self, anchors: SIMD2<Float>? = nil) -> FrameProbe? {
            guard width >= 24, width == candidate.width, rgb.count == candidate.rgb.count,
                  rgb.count >= 4_096, rgb.count.isMultiple(of: width), rgb.count / width >= 24 else { return nil }
            var low = SIMD3<Float>.zero, high = SIMD3<Float>.zero
            var nearLow = SIMD3<Float>.zero, nearHigh = SIMD3<Float>.zero
            var newlyClipped = [SIMD3<UInt8>](repeating: .zero, count: rgb.count)
            var luma: [Float] = []
            luma.reserveCapacity(rgb.count / 8)
            for i in rgb.indices {
                let a = rgb[i], b = candidate.rgb[i]
                for c in 0..<3 {
                    if a[c] > 0 && b[c] <= 0 {
                        low[c] += 1
                        newlyClipped[i][c] = 1
                    }
                    if a[c] < 1 && b[c] >= 1 {
                        high[c] += 1
                        newlyClipped[i][c] = 1
                    }
                    if a[c] > 0.001 && b[c] <= 0.001 { nearLow[c] += 1 }
                    if a[c] < 0.999 && b[c] >= 0.999 { nearHigh[c] += 1 }
                }
                if i.isMultiple(of: 8) { luma.append(Self.lightness(b) - Self.lightness(a)) }
            }
            let count = Float(rgb.count)
            return FrameProbe(newLow: low / count, newHigh: high / count, newNearLow: nearLow / count, newNearHigh: nearHigh / count,
                              peakTileClipping: peakClipping(newlyClipped),
                              medianLightness: SceneColorRegistration.median(luma),
                              p95Lightness: SceneColorRegistration.percentile(luma.map(abs), at: 0.95) ?? .infinity,
                              anchorLightness: anchors?.x, anchorChroma: anchors?.y)
        }

        private func peakClipping(_ newlyClipped: [SIMD3<UInt8>]) -> Float {
            // Sample overlapping 48-pixel squares. Their 576 samples give the 1%
            // regional limit several pixels of support at the preview sampling pitch.
            let side = 24, step = side / 2, height = newlyClipped.count / width
            var largest = 0
            let columns = Array(stride(from: 0, to: width - side, by: step)) + [width - side]
            let rows = Array(stride(from: 0, to: height - side, by: step)) + [height - side]
            for y in rows {
                for x in columns {
                    var clipped = SIMD3<Int>.zero
                    for row in y..<(y + side) {
                        let start = row * width + x
                        for pixel in newlyClipped[start..<(start + side)] { clipped &+= SIMD3<Int>(truncatingIfNeeded: pixel) }
                    }
                    largest = max(largest, clipped.max())
                }
            }
            return Float(largest) / Float(side * side)
        }

        private static func lightness(_ rgb: SIMD3<Float>) -> Float {
            func linear(_ c: Float) -> Float { c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4) }
            return SequenceAims.lightness(0.2126 * linear(rgb.x) + 0.7152 * linear(rgb.y) + 0.0722 * linear(rgb.z))
        }
    }

    static func proposal(_ aim: PrintAim, target: SIMD3<Float>, stock: Stock, controls: RollControls,
                         strength: Float) -> Proposal {
        let original = controls.settings(for: stock, aim: aim)
        var shared = aim
        shared.cast = target
        let wanted = controls.settings(for: stock, aim: shared).labBalance - original.labBalance
        let bound = abs(wanted).max()
        let stops = bound > 0 ? wanted * min(strength, SceneColor.maximumPaperStops / bound) : .zero
        var settings = original
        settings.labBalance += stops
        return Proposal(settings: settings, stops: stops)
    }

    static func anchors(stock: Stock, original: DevelopSettings, candidate: DevelopSettings) -> SIMD2<Float>? {
        guard let a = try? PrintPatchResponse(stock: stock, settings: original),
              let b = try? PrintPatchResponse(stock: stock, settings: candidate) else { return nil }
        var differences = SIMD2<Float>.zero
        let anchors: [SIMD3<Float>] = [
            .init(repeating: 0.045), .init(repeating: 0.18), .init(repeating: 0.72),
            .init(0.265, 0.16, 0.11), .init(0.105, 0.19, 0.14), .init(0.11, 0.17, 0.265),
        ]
        for rgb in anchors {
            let before = a.sample(rgb, baseStops: log2(simd_dot(rgb, Rec2020.luma) / 0.18))
            let after = b.sample(rgb, baseStops: log2(simd_dot(rgb, Rec2020.luma) / 0.18))
            guard before.clamped || !after.clamped else { return nil }
            let y = simd_dot(before.rgb, Rec2020.luma), z = simd_dot(after.rgb, Rec2020.luma)
            guard y > 0, z > 0 else { return nil }
            let deltaL = abs(SequenceAims.lightness(y) - SequenceAims.lightness(z))
            let deltaC = simd_distance(SceneColorRegistration.chroma(before.rgb, atY: 0.281),
                                       SceneColorRegistration.chroma(after.rgb, atY: 0.281))
            differences = simd_max(differences, SIMD2(deltaL, deltaC))
        }
        return differences
    }

    struct PairProbe: Encodable, Sendable {
        let before: Float
        let after: Float
        let worstRegionChange: Float

        var improves: Bool { before - after >= 0.10 && worstRegionChange <= 0.5 }
    }

    static func pair(_ surfaces: [SceneColorRegistration.Surface], stock: Stock, originalA: DevelopSettings,
                     originalB: DevelopSettings, candidateA: DevelopSettings, candidateB: DevelopSettings) -> PairProbe? {
        guard let a = try? PrintPatchResponse(stock: stock, settings: originalA),
              let b = try? PrintPatchResponse(stock: stock, settings: originalB),
              let p = try? PrintPatchResponse(stock: stock, settings: candidateA),
              let q = try? PrintPatchResponse(stock: stock, settings: candidateB) else { return nil }
        var old: [Float] = [], new: [Float] = [], changes: [Float] = []
        func sample(_ rgb: SIMD3<Float>, _ print: PrintPatchResponse) -> SIMD2<Float>? {
            let y = simd_dot(rgb, Rec2020.luma)
            let result = print.sample(rgb, baseStops: log2(y / 0.18))
            guard !result.clamped, simd_dot(result.rgb, Rec2020.luma) > 0.007 else { return nil }
            return SceneColorRegistration.chroma(result.rgb, atY: 0.281)
        }
        for surface in surfaces {
            guard let x = sample(surface.rgbA, a), let y = sample(surface.rgbB, b) else { continue }
            guard let xx = sample(surface.rgbA, p), let yy = sample(surface.rgbB, q) else { return nil }
            let before = simd_distance(x, y), after = simd_distance(xx, yy)
            old.append(before)
            new.append(after)
            changes.append(after - before)
        }
        guard old.count >= 6 else { return nil }
        return PairProbe(before: SceneColorRegistration.median(old), after: SceneColorRegistration.median(new),
                         worstRegionChange: SceneColorRegistration.percentile(changes, at: 0.90) ?? .infinity)
    }
}
