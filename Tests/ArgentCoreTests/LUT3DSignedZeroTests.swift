import Foundation
import Testing
@testable import ArgentCore

/// The CPU sample is the tetrahedral read it always was, bit for bit, the sign of a zero included: a domain whose
/// minimum is -0 is addressed through `input - domainMin`, which makes an input of -0 a +0, like any other domain.
@Suite struct LUT3DSignedZeroTests {
    /// The read as it was written before it was vectorized: clamp, address, cube, and the six tetrahedra.
    private func reference(_ lut: LUT3D, _ encoded: SIMD3<Float>) -> SIMD3<Float> {
        let n = lut.size
        let input = encoded.clamped(lowerBound: lut.domainMin, upperBound: lut.domainMax)
        let p = ((input - lut.domainMin) / (lut.domainMax - lut.domainMin)) * Float(n - 1)
        var i0 = SIMD3<Int>(Int(p.x), Int(p.y), Int(p.z))
        i0 = i0.clamped(lowerBound: .zero, upperBound: SIMD3<Int>(repeating: n - 2))
        let i1 = i0 &+ 1
        let f = p - SIMD3<Float>(Float(i0.x), Float(i0.y), Float(i0.z))
        func fetch(_ x: Int, _ y: Int, _ z: Int) -> SIMD3<Float> {
            let i = (((z * n) + y) * n + x) * 3
            return SIMD3<Float>(lut.values[i], lut.values[i + 1], lut.values[i + 2])
        }
        let c000 = fetch(i0.x, i0.y, i0.z), c111 = fetch(i1.x, i1.y, i1.z)
        if f.x > f.y {
            if f.y > f.z {
                return (1 - f.x) * c000 + (f.x - f.y) * fetch(i1.x, i0.y, i0.z) + (f.y - f.z) * fetch(i1.x, i1.y, i0.z) + f.z * c111
            } else if f.x > f.z {
                return (1 - f.x) * c000 + (f.x - f.z) * fetch(i1.x, i0.y, i0.z) + (f.z - f.y) * fetch(i1.x, i0.y, i1.z) + f.y * c111
            } else {
                return (1 - f.z) * c000 + (f.z - f.x) * fetch(i0.x, i0.y, i1.z) + (f.x - f.y) * fetch(i1.x, i0.y, i1.z) + f.y * c111
            }
        } else {
            if f.z > f.y {
                return (1 - f.z) * c000 + (f.z - f.y) * fetch(i0.x, i0.y, i1.z) + (f.y - f.x) * fetch(i0.x, i1.y, i1.z) + f.x * c111
            } else if f.z > f.x {
                return (1 - f.y) * c000 + (f.y - f.z) * fetch(i0.x, i1.y, i0.z) + (f.z - f.x) * fetch(i0.x, i1.y, i1.z) + f.x * c111
            } else {
                return (1 - f.y) * c000 + (f.y - f.x) * fetch(i0.x, i1.y, i0.z) + (f.x - f.z) * fetch(i1.x, i1.y, i0.z) + f.z * c111
            }
        }
    }

    @Test(arguments: ["", "DOMAIN_MIN 0 0 0\nDOMAIN_MAX 1 1 1\n", "DOMAIN_MIN -0 -0 -0\nDOMAIN_MAX 1 1 1\n",
                      "DOMAIN_MIN -0 0 -0\nDOMAIN_MAX 1 1 1\n", "DOMAIN_MIN -1 0 -0.5\nDOMAIN_MAX 0 2 0.5\n"])
    func samplesAsTheTetrahedralReadDid(domain: String) throws {
        var state: UInt64 = 0x5EED
        func next() -> UInt64 {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return state >> 33
        }
        let specials: [Float] = [0, -0, 1, -1, 0.5, 0.25, 2, -0.5, .leastNonzeroMagnitude, -.leastNonzeroMagnitude, .infinity, -.infinity]
        for size in [2, 3, 9] {
            // Tables of zeros of both signs, halves and ones, so that many samples are exactly zero.
            var text = "LUT_3D_SIZE \(size)\n" + domain
            for _ in 0..<(size * size * size) {
                text += (0..<3).map { _ in ["0", "-0", "1", "0.5"][Int(next() % 4)] }.joined(separator: " ") + "\n"
            }
            let lut = try LUT3D.parseCube(text)
            var points: [SIMD3<Float>] = []
            for x in specials { for y in specials { for z in specials { points.append(SIMD3(x, y, z)) } } }
            for _ in 0..<2000 { points.append(SIMD3((0..<3).map { _ in Float(Int(next() % 4001) - 2000) / 1000 })) }
            for p in points {
                let got = lut.sample(encoded: p), want = reference(lut, p)
                let same = (0..<3).allSatisfy { got[$0].bitPattern == want[$0].bitPattern }
                #expect(same, "size \(size), at \(p): \(got) against \(want)")
                if !same { return }
                // Every fixture node is representable in half. Only the final storage rounds.
                let stored = lut.withSampler { $0.storedSample(p) }
                let matches = (0..<3).allSatisfy { stored[$0].bitPattern == Float(Float16(want[$0])).bitPattern }
                #expect(matches, "stored size \(size), at \(p): \(stored) against \(want)")
                if !matches { return }
            }
        }
    }
}
