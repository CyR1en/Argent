import Foundation
import simd
import Testing
@testable import ArgentCore

/// `PrintExposureMap` (colour audit 2026-12-08, A2): the diagonal alone is the formula every stock used before the bake wrote
/// a Jacobian, to the bit, and with the Jacobian a stop of print exposure or lab balance is a stop on every paper layer and
/// reads back through the same map.
@Suite struct PrintExposureMapTests {
    /// Portra 400's Jacobian from the 2026-12 bake (`bake/tests/test_bake.py`), rows the red, green and blue paper layers,
    /// columns the cyan, magenta and yellow dyes; asymmetric, so a transposed read would show.
    static let rows: [SIMD3<Float>] = [SIMD3(-2.107, -0.035, -0.001), SIMD3(-0.366, -2.125, -0.312), SIMD3(-0.062, -0.222, -2.031)]
    static let densityRange: Float = 2.5
    static var crossTalk: PrintExposureMap {
        PrintExposureMap(densityRange: densityRange, exposurePerUnit: -SIMD3(rows[0].x, rows[1].y, rows[2].z) / densityRange,
                         jacobian: simd_float3x3(rows: rows))
    }

    /// The expressions `DevelopSettings.printOffset(densityRange:exposurePerUnit:)`, `DevelopSettings.printUnits` and
    /// `RollControls.grayCompensation` used before the map, copied here: a stock without the Jacobian renders the same bits.
    @Test func theDiagonalIsTheFormulaBeforeTheJacobianBitForBit() {
        let perUnits: [SIMD3<Float>] = [SIMD3(repeating: 1), SIMD3(0.8, 0.82, 0.79), SIMD3(0.8428, 0.8502, 0.8124), SIMD3(0.5, 0.8, 2)]
        let stops: [SIMD3<Float>] = [.zero, SIMD3(repeating: 1), SIMD3(-0.5, 0.25, 0.125), SIMD3(0.062, 0, -0.062),
                                     SIMD3(-1.37, 2.1, 0.33), SIMD3(1e-3, -3, 7)]
        for range: Float in [1, 2.5, 2.7, 3, 3.1416] {
            for perUnit in perUnits {
                let map = PrintExposureMap(densityRange: range, exposurePerUnit: perUnit)
                #expect(map.isDiagonal && map.jacobian == nil && map.offsetPerStop == nil && map.stopsPerOffset == nil)
                let units = SIMD3<Float>(repeating: Float(log10(2.0))) / (perUnit * range)
                #expect(map.units == units && map.uniformStop == units)
                for s in stops {
                    let settings = DevelopSettings(labBalance: s - SIMD3(repeating: s.y), printExposure: s.y)
                    let before = (SIMD3<Float>(repeating: settings.printExposure) + settings.labBalance) * Float(log10(2.0))
                        / (perUnit * range)
                    #expect(settings.printOffset(map) == before)
                    #expect(map.offset(along: s) == s * units)
                    let dye = s * 0.013
                    #expect(map.stops(offset: -dye) == -dye * perUnit * range / Float(log10(2.0)))
                }
            }
        }
    }

    /// Column k of the offset per stop moves paper layer k alone by a stop; an offset reads back as the stops that made it.
    @Test func aStopThroughTheJacobianIsAStopOnEveryLayer() throws {
        let map = Self.crossTalk
        let jacobian = try #require(map.jacobian)
        #expect(!map.isDiagonal)
        let stop = Float(log10(2.0))
        for k in 0..<3 {
            var stops = SIMD3<Float>.zero
            stops[k] = 1
            let moved = jacobian * map.offset(stops: stops)
            for layer in 0..<3 {
                #expect(abs(moved[layer] - (layer == k ? -stop : 0)) < 1e-6, "layer \(layer) for a stop on layer \(k)")
            }
        }
        #expect(simd_reduce_max(abs(jacobian * map.uniformStop + SIMD3(repeating: stop))) < 1e-6)
        for s in [SIMD3<Float>(0.5, -0.25, 1), SIMD3(0.062, 0, -0.062), SIMD3(-1, -1, -1)] {
            #expect(simd_reduce_max(abs(map.stops(offset: map.offset(stops: s)) - s)) < 1e-6)
            #expect(map.offset(along: s) == map.offset(stops: s))
        }
        // Read through the Jacobian, to first order, the diagonal alone takes 1.02, 1.33 and 1.13 stops off the layers for each
        // stop asked (a whole stop through the spectral print: 1.00, 1.32 and 1.12): what the Jacobian corrects.
        let diagonal = PrintExposureMap(densityRange: map.densityRange, exposurePerUnit: map.exposurePerUnit)
        let skewed = -(jacobian * diagonal.uniformStop) / stop
        #expect(simd_reduce_max(abs(skewed - SIMD3(1.017, 1.327, 1.134))) < 0.002, "\(skewed)")
    }

    /// The white hold's slope is a print channel's move for one paper stop on its own layer alone, through the offset that
    /// makes it; against a linear print whose derivatives are known.
    @Test func thePrintSlopePerStopFollowsTheOffsetForThatStop() throws {
        let columns: [SIMD3<Float>] = [SIMD3(0.3, 0.05, 0.01), SIMD3(0.04, 0.35, 0.06), SIMD3(0, 0.07, 0.28)]
        let print = simd_float3x3(columns[0], columns[1], columns[2])
        let map = Self.crossTalk
        let offsetPerStop = try #require(map.offsetPerStop)
        for c in 0..<3 {
            #expect(abs(map.printSlopePerStop(c, columns: columns) - (print * offsetPerStop[c])[c]) < 1e-7)
        }
        let diagonal = PrintExposureMap(densityRange: 2.5, exposurePerUnit: SIMD3(0.8, 0.82, 0.79))
        for c in 0..<3 { #expect(diagonal.printSlopePerStop(c, columns: columns) == columns[c][c] * diagonal.units[c]) }
    }

    /// A Toy stock with no Jacobian is the diagonal, and the stock's map is its own fields'.
    @Test func aStockWithoutTheFieldKeepsTheDiagonal() {
        let toy = ToyStock.make()
        #expect(toy.exposureJacobian == nil && toy.printExposureMap.isDiagonal)
        #expect(toy.printExposureMap == PrintExposureMap(densityRange: toy.densityRange, exposurePerUnit: toy.exposurePerUnit))
    }
}
