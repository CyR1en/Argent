import Foundation

public enum LowLightRule {
    public static let evSceneMaximum = 7.0
    public static let isoMinimum = 6400.0
    public static let version = "x1-ev7-iso6400-1"

    public struct Metadata: Sendable, Equatable {
        public var iso: Double?
        public var exposureTime: Double?
        public var fNumber: Double?
        public init(iso: Double? = nil, exposureTime: Double? = nil, fNumber: Double? = nil) { self.iso = iso; self.exposureTime = exposureTime; self.fNumber = fNumber }
    }

    public struct Decision: Sendable, Equatable {
        public var inRule: Bool
        public var evScene: Double?
        public var iso: Double?
        public var exposureTime: Double?
        public var fNumber: Double?
        public var p50: Float?
        public var isDim: Bool { evScene.map { $0 <= LowLightRule.evSceneMaximum } ?? false }
        public var isHighISO: Bool { iso.map { $0 >= LowLightRule.isoMinimum } ?? false }

        public init(inRule: Bool, evScene: Double?, iso: Double?, exposureTime: Double?, fNumber: Double?, p50: Float?) {
            self.inRule = inRule; self.evScene = evScene; self.iso = iso; self.exposureTime = exposureTime; self.fNumber = fNumber; self.p50 = p50
        }

        public var parameters: [String: String] {
            var out = ["rule.version": LowLightRule.version, "rule.in": String(inRule), "rule.clause": inRule ? (isDim ? (isHighISO ? "dim,iso" : "dim") : "iso") : "none"]
            if let evScene { out["rule.evScene"] = String(evScene) }
            if let iso { out["rule.iso"] = String(iso) }
            if let exposureTime { out["rule.exposureTime"] = String(exposureTime) }
            if let fNumber { out["rule.fNumber"] = String(fNumber) }
            if let p50 { out["rule.p50"] = String(p50) }
            return out
        }
    }

    public static func decide(_ metadata: Metadata, medianLuminance p50: Float?) -> Decision {
        var evScene: Double?
        let iso = metadata.iso
        if let iso, let t = metadata.exposureTime, let n = metadata.fNumber, iso > 0, t > 0, n > 0, let p50 {
            let ev100 = log2(n * n / t) - log2(iso / 100)
            evScene = ev100 + log2(max(Double(p50), 1e-4) / 0.18)
        }
        let dim = evScene.map { $0 <= evSceneMaximum } ?? false
        let highISO = iso.map { $0 >= isoMinimum } ?? false
        return Decision(inRule: dim || highISO, evScene: evScene, iso: iso, exposureTime: metadata.exposureTime, fNumber: metadata.fNumber, p50: p50)
    }

    /// The median of `values`, destroying their order, in 32-bit floats as `np.median` computes it on a float32 array: the middle value, or for an even count the mean of the
    /// two middle values. `nil` when it is not a finite number.
    public static func median(_ values: inout [Float]) -> Float? {
        guard !values.isEmpty else { return nil }
        let n = values.count, upper = n / 2
        let middle: Float = values.withUnsafeMutableBufferPointer { selectValue($0, k: upper) }
        let result: Float
        if n % 2 == 1 {
            result = middle
        } else {
            let other: Float = values.withUnsafeBufferPointer { b in
                var best = b[0]
                for i in 0..<upper where b[i] > best { best = b[i] }
                return best
            }
            result = (other + middle) / 2
        }
        return result.isFinite ? result : nil
    }

    public static func median(counting each: ((UnsafeBufferPointer<Float>) -> Void) -> Void) -> Float? {
        var coarse = [UInt32](repeating: 0, count: 1 << 16)
        var total = 0, sawNaN = false
        coarse.withUnsafeMutableBufferPointer { coarse in
            each { values in
                total += values.count
                for value in values {
                    if value.isNaN { sawNaN = true }
                    coarse[Int(key(value) >> 16)] &+= 1
                }
            }
        }
        guard total > 0, !sawNaN else { return nil }
        let upper = total / 2
        let low = place(total % 2 == 1 ? upper : upper - 1, in: coarse), high = place(upper, in: coarse)
        let lowBucket = UInt32(low.index), highBucket = UInt32(high.index)
        var fineLow = [UInt32](repeating: 0, count: 1 << 16), fineHigh = [UInt32](repeating: 0, count: 1 << 16)
        fineLow.withUnsafeMutableBufferPointer { fineLow in
            fineHigh.withUnsafeMutableBufferPointer { fineHigh in
                each { values in
                    for value in values {
                        let folded = key(value), bucket = folded >> 16
                        if bucket == lowBucket { fineLow[Int(folded & 0xFFFF)] &+= 1 }
                        if bucket == highBucket { fineHigh[Int(folded & 0xFFFF)] &+= 1 }
                    }
                }
            }
        }
        let below = value(lowBucket << 16 | UInt32(place(low.within, in: fineLow).index))
        let above = value(highBucket << 16 | UInt32(place(high.within, in: fineHigh).index))
        let result = total % 2 == 1 ? above : (below + above) / 2
        return result.isFinite ? result : nil
    }

    @inline(__always) static func key(_ value: Float) -> UInt32 {
        let bits = value.bitPattern
        return bits & 0x8000_0000 != 0 ? ~bits : bits | 0x8000_0000
    }

    @inline(__always) static func value(_ key: UInt32) -> Float {
        Float(bitPattern: key & 0x8000_0000 != 0 ? key & 0x7FFF_FFFF : ~key)
    }

    private static func place(_ rank: Int, in counts: [UInt32]) -> (index: Int, within: Int) {
        counts.withUnsafeBufferPointer { counts in
            var before = 0
            for index in 0..<counts.count {
                let count = Int(counts[index])
                if rank < before + count { return (index, rank - before) }
                before += count
            }
            preconditionFailure("a rank past the values counted: the two passes were not handed the same values")
        }
    }

    private static func selectValue(_ buffer: UnsafeMutableBufferPointer<Float>, k: Int) -> Float {
        var low = 0, high = buffer.count - 1
        while low < high {
            let pivot = buffer[low + (high - low) / 2]
            var i = low, j = high
            while i <= j {
                while buffer[i] < pivot { i += 1 }
                while buffer[j] > pivot { j -= 1 }
                if i <= j {
                    buffer.swapAt(i, j)
                    i += 1
                    j -= 1
                }
            }
            if k <= j { high = j } else if k >= i { low = i } else { return buffer[k] }
        }
        return buffer[k]
    }
}
