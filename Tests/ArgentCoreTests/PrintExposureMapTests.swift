import Foundation
import simd
import Testing
@testable import ArgentCore

@Suite struct PrintExposureMapTests {
    static let rows: [SIMD3<Float>] = [SIMD3(-2.107, -0.035, -0.001), SIMD3(-0.366, -2.125, -0.312), SIMD3(-0.062, -0.222, -2.031)]
    static let densityRange: Float = 2.5
    static var crossTalk: PrintExposureMap {
        PrintExposureMap(densityRange: densityRange, exposurePerUnit: -SIMD3(rows[0].x, rows[1].y, rows[2].z) / densityRange,
                         jacobian: simd_float3x3(rows: rows))
    }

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
        let diagonal = PrintExposureMap(densityRange: map.densityRange, exposurePerUnit: map.exposurePerUnit)
        let skewed = -(jacobian * diagonal.uniformStop) / stop
        #expect(simd_reduce_max(abs(skewed - SIMD3(1.017, 1.327, 1.134))) < 0.002, "\(skewed)")
    }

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

    @Test func aStockWithoutTheFieldKeepsTheDiagonal() {
        let toy = ToyStock.make()
        #expect(toy.exposureJacobian == nil && toy.printExposureMap.isDiagonal)
        #expect(toy.printExposureMap == PrintExposureMap(densityRange: toy.densityRange, exposurePerUnit: toy.exposurePerUnit))
    }
}
