import Foundation
import simd

/// How stops of print exposure and lab balance become an offset on the Print LUT's input, and how an offset reads back as
/// stops. One map serves both directions, so stops derived from a dye difference (Auto's level and filtration,
/// `RollControls.grayCompensation`) convert back to exactly that difference.
///
/// A stop of print exposure is one stop less paper exposure on every layer, log10(2) of log10 exposure, and a stop of lab
/// balance is one on the layer it names. The Print LUT reads the amount of each negative dye over the stock's density range,
/// and the paper's layers answer to those amounts through `jacobian`, d(log10 paper exposure) / d(Print LUT input) at the
/// daylight-reference mid-gray (`Stock.exposureJacobian`), rows the red, green and blue layers, columns the cyan, magenta
/// and yellow dyes. Each dye darkens more than the layer behind it: cyan and yellow also absorb in the green layer's band
/// and magenta in the blue's, so on Portra 400 the diagonal alone took 1.00, 1.32 and 1.12 stops off the three layers for
/// each stop asked (colour audit 2026-12-08, finding A2). The offset that moves layer k alone by a stop is column k of
/// `-log10(2) * jacobian⁻¹`, and an offset reads back as `-jacobian * offset / log10(2)` stops.
///
/// A stock without the Jacobian (schema 1 and 2, every schema 3 revision baked before it, Neutral, custom stocks) keeps
/// its diagonal alone, `exposurePerUnit * densityRange`, as every stock did before, bit for bit:
/// `offset_c = stops_c * log10(2) / (exposurePerUnit_c * densityRange)`. Each method's diagonal form is the expression its
/// callers have always used, rounding included.
public struct PrintExposureMap: Sendable, Equatable {
    public let densityRange: Float
    /// The magnitude of the Jacobian's diagonal over `densityRange`: log10 paper exposure of each layer per unit of the dye
    /// in front of it (`Stock.exposurePerUnit`).
    public let exposurePerUnit: SIMD3<Float>
    /// d(log10 paper exposure) / d(Print LUT input) in simd's column-major storage, so `jacobian * offset` is what the
    /// offset does to each layer; `nil` for the diagonal alone.
    public let jacobian: simd_float3x3?
    /// One paper stop per channel along the diagonal, `log10(2) / (exposurePerUnit * densityRange)`.
    public let units: SIMD3<Float>
    /// With the Jacobian, column k is the offset that moves paper layer k alone by one stop.
    public let offsetPerStop: simd_float3x3?
    /// With the Jacobian, the stops each layer moves per unit of offset: `offsetPerStop`'s inverse.
    public let stopsPerOffset: simd_float3x3?

    public init(densityRange: Float, exposurePerUnit: SIMD3<Float>, jacobian: simd_float3x3? = nil) {
        self.densityRange = densityRange
        self.exposurePerUnit = exposurePerUnit
        self.jacobian = jacobian
        units = SIMD3<Float>(repeating: Float(log10(2.0))) / (exposurePerUnit * densityRange)
        if let jacobian {
            // In double, so the two directions invert each other to the float's own rounding.
            let j = simd_double3x3(SIMD3<Double>(jacobian[0]), SIMD3<Double>(jacobian[1]), SIMD3<Double>(jacobian[2]))
            func float(_ m: simd_double3x3) -> simd_float3x3 {
                simd_float3x3(SIMD3<Float>(m[0]), SIMD3<Float>(m[1]), SIMD3<Float>(m[2]))
            }
            offsetPerStop = float(-log10(2.0) * j.inverse)
            stopsPerOffset = float(-(1 / log10(2.0)) * j)
        } else {
            offsetPerStop = nil
            stopsPerOffset = nil
        }
    }

    /// Whether the map is the diagonal alone: a stock with no `exposureJacobian`.
    public var isDiagonal: Bool { jacobian == nil }

    /// The Print LUT offset for `stops` of paper exposure per layer, (red, green, blue): what `DevelopSettings.printOffset`
    /// adds for print exposure plus lab balance. Positive lightens: less light through more dye.
    @inlinable
    public func offset(stops: SIMD3<Float>) -> SIMD3<Float> {
        if let offsetPerStop { return offsetPerStop * stops }
        return stops * Float(log10(2.0)) / (exposurePerUnit * densityRange)
    }

    /// The same offset with the diagonal's rounding of `stops * units`, which the tone step, a mask's balance and Auto's
    /// filtration check have always used for a direction in stops.
    @inlinable
    public func offset(along stops: SIMD3<Float>) -> SIMD3<Float> {
        if let offsetPerStop { return offsetPerStop * stops }
        return stops * units
    }

    /// The offset for one stop of print exposure on every layer: what a burn or dodge scales.
    public var uniformStop: SIMD3<Float> { offset(along: SIMD3<Float>(repeating: 1)) }

    /// The stops of paper exposure per layer an offset of the Print LUT's input makes: `offset(stops:)` read back.
    @inlinable
    public func stops(offset: SIMD3<Float>) -> SIMD3<Float> {
        if let stopsPerOffset { return stopsPerOffset * offset }
        return offset * exposurePerUnit * densityRange / Float(log10(2.0))
    }

    /// How far a print channel moves for one paper stop on its own layer alone, from `columns`, the print's derivatives against
    /// each Print LUT input (column c is d(print) / d(input c)): `columns[c][c] * units[c]` along the diagonal, and through
    /// the offset `offsetPerStop` gives that stop with the Jacobian.
    public func printSlopePerStop(_ channel: Int, columns: [SIMD3<Float>]) -> Float {
        guard let offsetPerStop else { return columns[channel][channel] * units[channel] }
        let step = offsetPerStop[channel]
        return columns[0][channel] * step.x + columns[1][channel] * step.y + columns[2][channel] * step.z
    }
}
