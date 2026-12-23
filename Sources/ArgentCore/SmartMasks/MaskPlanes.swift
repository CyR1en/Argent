import CoreAI
import CryptoKit
import Foundation

/// The loops over whole planes a smart mask click runs, written through pointers so that the compiler makes them vector code. What they
/// make is stored or hashed, so each gives the bits of the plain form (`MaskPlanesTests`).
enum MaskPlanes {
    @inline(__always) static func made<T>(_ count: Int, _ fill: (UnsafeMutablePointer<T>) -> Void) -> [T] {
        [T](unsafeUninitializedCapacity: count) { buffer, made in
            if count > 0 { fill(buffer.baseAddress!) }
            made = count
        }
    }

    static func widen(_ halves: UnsafePointer<Float16>, to floats: UnsafeMutablePointer<Float>, count: Int) {
        for i in 0..<count { floats[i] = Float(halves[i]) }
    }

    static func narrow(_ floats: UnsafePointer<Float>, to halves: UnsafeMutablePointer<Float16>, count: Int) {
        for i in 0..<count { halves[i] = Float16(floats[i]) }
    }

    /// A finite float's bits without its sign are under infinity's; the largest of them answers for a whole plane.
    static func areFinite(_ values: [Float]) -> Bool {
        values.withUnsafeBufferPointer { values in
            var largest: UInt32 = 0
            for i in 0..<values.count { largest = max(largest, values[i].bitPattern & 0x7FFF_FFFF) }
            return largest < Float.infinity.bitPattern
        }
    }

    /// A whole number from 0 to 255 as a byte. `UInt8(_:)` checks its range at every element, which keeps a loop scalar; added to
    /// 1.5 × 2²³ the number is the sum's low bits.
    @inline(__always) static func byte(_ whole: Float) -> UInt8 { UInt8(truncatingIfNeeded: (whole + 12_582_912).bitPattern) }

    /// Calls `take` with the place in the array's storage, the place in row-major order and the length of each unbroken run.
    static func runs(shape: Span<Int>, strides: Span<Int>, _ take: (_ stored: Int, _ ordered: Int, _ count: Int) -> Void) {
        var length = 1, outer = shape.count
        while outer > 0, strides[outer - 1] == length || shape[outer - 1] == 1 { outer -= 1; length *= shape[outer] }
        var total = length
        for d in 0..<outer { total *= shape[d] }
        var index = [Int](repeating: 0, count: outer), stored = 0, ordered = 0
        while ordered < total {
            take(stored, ordered, length)
            ordered += length
            var d = outer - 1
            while d >= 0 {
                index[d] += 1
                stored += strides[d]
                if index[d] < shape[d] { break }
                stored -= shape[d] * strides[d]
                index[d] = 0
                d -= 1
            }
        }
    }
}

extension MaskModelError {
    static func array(_ values: [Float16], descriptor: NDArrayDescriptor) throws -> NDArray {
        var array = NDArray(descriptor: descriptor)
        guard array.scalarType == .float16 else { throw badInput("the model wants \(array.scalarType), not half floats") }
        guard array.shape.reduce(1, *) == values.count else { throw badInput("\(values.count) values for a model that takes \(array.shape)") }
        array.mutableView(as: Float16.self).withUnsafeMutablePointer { pointer, shape, strides in
            values.withUnsafeBufferPointer { values in
                MaskPlanes.runs(shape: shape, strides: strides) { (pointer + $0).update(from: values.baseAddress! + $1, count: $2) }
            }
        }
        return array
    }

    /// An output array as floats, row-major; honours strides, because Core AI may pad rows.
    static func flatten(_ array: NDArray) throws -> [Float] {
        let total = array.shape.reduce(1, *)
        switch array.scalarType {
        case .float16:
            return array.view(as: Float16.self).withUnsafePointer { pointer, shape, strides in
                MaskPlanes.made(total) { out in MaskPlanes.runs(shape: shape, strides: strides) { MaskPlanes.widen(pointer + $0, to: out + $1, count: $2) } }
            }
        case .float32:
            return array.view(as: Float.self).withUnsafePointer { pointer, shape, strides in
                MaskPlanes.made(total) { out in MaskPlanes.runs(shape: shape, strides: strides) { (out + $1).update(from: pointer + $0, count: $2) } }
            }
        default: throw unsupportedScalarType("\(array.scalarType)")
        }
    }

    static func digest(of planes: [[Float]]) -> String { digest(ofHalves: planes, thenFloats: []) }

    static func digest(ofHalves halves: [[Float]], thenFloats floats: [[Float]]) -> String {
        var hash = SHA256()
        withUnsafeTemporaryAllocation(of: Float16.self, capacity: 1 << 14) { piece in
            let half = piece.baseAddress!
            for plane in halves {
                plane.withUnsafeBufferPointer { plane in
                    for start in stride(from: 0, to: plane.count, by: piece.count) {
                        let count = min(piece.count, plane.count - start)
                        MaskPlanes.narrow(plane.baseAddress! + start, to: half, count: count)
                        hash.update(bufferPointer: UnsafeRawBufferPointer(start: half, count: count * MemoryLayout<Float16>.stride))
                    }
                }
            }
        }
        for plane in floats { plane.withUnsafeBytes { hash.update(bufferPointer: $0) } }
        return MaskSet.hex(hash.finalize())
    }
}
