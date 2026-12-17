import Foundation
import simd

public struct PrintExposureMap: Sendable, Equatable {
    public let densityRange: Float
    public let exposurePerUnit: SIMD3<Float>
    /// d(log10 paper exposure) / d(Print LUT input) in simd's column-major storage, so `jacobian * offset` is what the
    /// offset does to each layer; `nil` for the diagonal alone.
    public let jacobian: simd_float3x3?
    public let units: SIMD3<Float>
    public let offsetPerStop: simd_float3x3?
    public let stopsPerOffset: simd_float3x3?

    public init(densityRange: Float, exposurePerUnit: SIMD3<Float>, jacobian: simd_float3x3? = nil) {
        self.densityRange = densityRange
        self.exposurePerUnit = exposurePerUnit
        self.jacobian = jacobian
        units = SIMD3<Float>(repeating: Float(log10(2.0))) / (exposurePerUnit * densityRange)
        if let jacobian {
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

    public var isDiagonal: Bool { jacobian == nil }

    @inlinable
    public func offset(stops: SIMD3<Float>) -> SIMD3<Float> {
        if let offsetPerStop { return offsetPerStop * stops }
        return stops * Float(log10(2.0)) / (exposurePerUnit * densityRange)
    }

    @inlinable
    public func offset(along stops: SIMD3<Float>) -> SIMD3<Float> {
        if let offsetPerStop { return offsetPerStop * stops }
        return stops * units
    }

    public var uniformStop: SIMD3<Float> { offset(along: SIMD3<Float>(repeating: 1)) }

    @inlinable
    public func stops(offset: SIMD3<Float>) -> SIMD3<Float> {
        if let stopsPerOffset { return stopsPerOffset * offset }
        return offset * exposurePerUnit * densityRange / Float(log10(2.0))
    }

    public func printSlopePerStop(_ channel: Int, columns: [SIMD3<Float>]) -> Float {
        guard let offsetPerStop else { return columns[channel][channel] * units[channel] }
        let step = offsetPerStop[channel]
        return columns[0][channel] * step.x + columns[1][channel] * step.y + columns[2][channel] * step.z
    }
}
