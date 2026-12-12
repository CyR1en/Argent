import Testing
@testable import ArgentCore

@Suite struct GrainResizeExactnessTests {
    /// Form every output pixel's weights on the original white noise directly, without folding
    /// periods or limiting the tap pairs. Powers of two keep every term exact until the final mean.
    @Test(arguments: [1, 7, 8, 12, 31])
    func resizedGrainMatchesDirectAreaAveraging(to: Int) {
        let from = 32
        let kernel: [Float] = [0.0625, 0.125, 0.5, 0.25, 0.0625]
        let actual = GrainModel.resizedAutocorrelation(kernel, from: from, to: to)
        let outputs = to + actual.count - 1
        let sources = (outputs * from + to - 1) / to
        let rows = (0..<outputs).map { j in
            var row = [Double](repeating: 0, count: sources + kernel.count - 1)
            let left = j * from, right = left + from
            for x in left / to..<((right + to - 1) / to) {
                let overlap = min(right, (x + 1) * to) - max(left, x * to)
                for k in kernel.indices { row[x + k] += Double(kernel[k]) * Double(overlap) / Double(from) }
            }
            return row
        }
        #expect(!actual.isEmpty)
        for lag in actual.indices {
            var total = 0.0
            for j in 0..<to {
                for x in rows[j].indices { total += rows[j][x] * rows[j + lag][x] }
            }
            #expect(actual[lag] == total / Double(to))
        }
    }
}
