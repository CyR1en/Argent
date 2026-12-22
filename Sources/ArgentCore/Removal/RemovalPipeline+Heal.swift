import Foundation

extension RemovalPipeline {
    public static let healEngine = "heal"

    static let healRingRange = 32...96
    static let healJudgeBlur = 4
    static let healDepartureRange: ClosedRange<Float> = 0.008...0.025
    static let healLargest: Float = 6
    static let healGrainLimit: Float = 0.04
    static let healTextureRatio: Float = 2
    static let healOverreach: Float = 1
    static let healOverreachSlack: Float = 0.01
    static let healCarryBlur = 6
    static let healTile = 16

    struct Surround {
        var ring: [UInt8]
        var trend: [Float]
        var departure: Float
        var largest: Float
        var grain: Float
        var total: Float
        var beyond: Float

        var isSmooth: Bool {
            let limit = min(max(grain, healDepartureRange.lowerBound), healDepartureRange.upperBound)
            let fine = total <= max(healTextureRatio * grain, healDepartureRange.lowerBound)
            return total <= healGrainLimit && fine && departure <= limit && largest <= healLargest * limit && beyond <= 0
        }
    }

    public static func healed(_ prepared: Prepared, faces: [FaceMeasure], made: Date = Date()) throws -> RemovalPatch? {
        let job = prepared.job, plan = prepared.plan, width = job.width, height = job.height
        let hole = changedArea(object: job.mask, attention: [UInt8](repeating: 0, count: width * height), width: width,
                               height: height, growth: changedGrowth(shortSide: min(width, height)))
        try Task.checkCancellation()
        guard let surround = surround(of: hole, in: prepared.original, width: width, height: height), surround.isSmooth else { return nil }
        try Task.checkCancellation()
        guard let fill = healFill(prepared.original, hole: hole, surround: surround, width: width, height: height, seed: job.seed) else {
            return nil
        }
        try Task.checkCancellation()
        let objectAlpha = feathered(job.mask, width: width, height: height, by: feather)
        var effectsAlpha = feathered(hole, width: width, height: height, by: feather)
        for i in effectsAlpha.indices where effectsAlpha[i] < objectAlpha[i] { effectsAlpha[i] = objectAlpha[i] }
        let notes = RemovalPatch.Notes(engine: healEngine, seed: job.seed, decoder: prepared.crop.decoder,
                                       frameWidth: plan.frameWidth, frameHeight: plan.frameHeight,
                                       face: redrawnFace(faces, changed: hole, object: job.mask, width: width, height: height, plan: plan),
                                       made: made, growth: maskGrowth)
        return try RemovalPatch(box: plan.box, width: width, height: height, rgb: halves(fill),
                                objectAlpha: objectAlpha, effectsAlpha: effectsAlpha, notes: notes)
    }

    static func surround(of hole: [UInt8], in original: [Float], width w: Int, height h: Int) -> Surround? {
        let count = w * h
        let holeCount = hole.reduce(0) { $0 + ($1 != 0 ? 1 : 0) }
        guard holeCount > 0, holeCount < count else { return nil }
        let reach = min(healRingRange.upperBound, max(healRingRange.lowerBound, Int((Float(holeCount) / .pi).squareRoot() / 2)))
        var ring = grown(hole, width: w, height: h, by: reach)
        var ringCount = 0
        for i in 0..<count {
            if hole[i] != 0 { ring[i] = 0 } else if ring[i] != 0 { ring[i] = 255; ringCount += 1 }
        }
        guard ringCount >= max(2000, holeCount / 4) else { return nil }

        @Sendable func terms(_ p: Int) -> SIMD8<Double> {
            let x = (Double(p % w) + 0.5) / Double(w) - 0.5, y = (Double(p / w) + 0.5) / Double(h) - 0.5
            return SIMD8(1, x, y, x * x, x * y, y * y, 0, 0)
        }
        // Whole rows of the products at once; the sums are of the same pixels in the same order.
        var products = [SIMD8<Double>](repeating: .zero, count: 6), answers = [SIMD8<Double>](repeating: .zero, count: 3)
        original.withUnsafeBufferPointer { original in
            products.withUnsafeMutableBufferPointer { products in answers.withUnsafeMutableBufferPointer { answers in
                for p in 0..<count where ring[p] != 0 {
                    let t = terms(p)
                    for i in 0..<6 { products[i] += t[i] * t }
                    for k in 0..<3 { answers[k] += t * Double(original[p * 3 + k]) }
                }
            } }
        }
        var matrix = products.map { row in (0..<6).map { row[$0] } }
        for i in 0..<6 { for j in 0..<i { matrix[i][j] = matrix[j][i] } }
        guard let fits = solved(matrix, answers.map { side in (0..<6).map { side[$0] } }) else { return nil }
        let fit = (0..<6).map { SIMD4<Double>(fits[0][$0], fits[1][$0], fits[2][$0], 0) }
        let trend: [Float] = made(count * 3) { trend in
            nonisolated(unsafe) let trend = trend
            inBands(count, each: 6) { for p in $0 {
                let t = terms(p)
                var value = SIMD4<Double>.zero
                for i in 0..<6 { value += fit[i] * t[i] }
                for k in 0..<3 { trend[p * 3 + k] = Float(value[k]) }
            } }
        }
        var level = [Float](repeating: 0, count: count), ringLevel = 0.0
        var ringLow = [Float](repeating: .infinity, count: 3), ringHigh = [Float](repeating: -.infinity, count: 3)
        var holeLow = ringLow, holeHigh = ringHigh
        for p in 0..<count where ring[p] != 0 || hole[p] != 0 {
            var sum: Float = 0
            for k in 0..<3 {
                let fitted = trend[p * 3 + k]
                sum += fitted
                if ring[p] != 0 {
                    ringLow[k] = min(ringLow[k], fitted); ringHigh[k] = max(ringHigh[k], fitted)
                } else if hole[p] != 0 {
                    holeLow[k] = min(holeLow[k], fitted); holeHigh[k] = max(holeHigh[k], fitted)
                }
            }
            level[p] = sum / 3
            if ring[p] != 0 { ringLevel += Double(sum / 3) }
        }
        let mean = Float(ringLevel / Double(ringCount))
        guard mean.isFinite, mean > 0 else { return nil }
        var beyond: Float = 0
        for k in 0..<3 {
            let allowed = healOverreach * (ringHigh[k] - ringLow[k]) + healOverreachSlack * mean
            beyond = max(beyond, (ringLow[k] - holeLow[k] - allowed) / mean, (holeHigh[k] - ringHigh[k] - allowed) / mean)
        }

        var share = [Float](repeating: 0, count: count * 3), inRing = [Float](repeating: 0, count: count)
        for p in 0..<count where ring[p] != 0 {
            inRing[p] = 1
            let under = max(level[p], mean / 4)
            for k in 0..<3 { share[p * 3 + k] = (original[p * 3 + k] - trend[p * 3 + k]) / under }
        }
        let smooth = blurred(share, width: w, height: h, channels: 3, radius: healJudgeBlur)
        let cover = blurred(inRing, width: w, height: h, channels: 1, radius: healJudgeBlur)
        let near = blurred(share, width: w, height: h, channels: 3, radius: 1)
        let nearCover = blurred(inRing, width: w, height: h, channels: 1, radius: 1)
        var squares = 0.0, fineSquares = 0.0, allSquares = 0.0, largest: Float = 0, judged = 0
        for p in 0..<count where ring[p] != 0 && cover[p] > 0.6 {
            judged += 1
            for k in 0..<3 {
                let s = smooth[p * 3 + k] / cover[p]
                squares += Double(s * s); largest = max(largest, abs(s))
                let fine = share[p * 3 + k] - near[p * 3 + k] / max(nearCover[p], 1e-3)
                fineSquares += Double(fine * fine)
                allSquares += Double(share[p * 3 + k] * share[p * 3 + k])
            }
        }
        guard judged >= 400 else { return nil }
        let values = Double(judged * 3)
        let departure = Float((squares / values).squareRoot()), grain = Float((fineSquares / values).squareRoot())
        let total = Float((allSquares / values).squareRoot())
        guard departure.isFinite, grain.isFinite, total.isFinite, largest.isFinite, beyond.isFinite else { return nil }
        return Surround(ring: ring, trend: trend, departure: departure, largest: largest, grain: grain, total: total,
                        beyond: max(beyond, 0))
    }

    static func healFill(_ original: [Float], hole: [UInt8], surround: Surround, width w: Int, height h: Int, seed: UInt64) -> [Float]? {
        let count = w * h, trend = surround.trend, ring = surround.ring, tile = healTile
        var left = [Float](repeating: 0, count: count * 3), known = [Float](repeating: 0, count: count)
        for p in 0..<count where ring[p] != 0 {
            known[p] = 1
            for k in 0..<3 { left[p * 3 + k] = original[p * 3 + k] - trend[p * 3 + k] }
        }
        let smoothed = blurred(left, width: w, height: h, channels: 3, radius: healCarryBlur)
        let weight = blurred(known, width: w, height: h, channels: 1, radius: healCarryBlur)
        var carried = [Float](repeating: 0, count: count * 3)
        for p in 0..<count where ring[p] != 0 {
            for k in 0..<3 { carried[p * 3 + k] = smoothed[p * 3 + k] / max(weight[p], 1e-3) }
        }
        carried = membrane(carried, hole: hole, width: w, height: h, channels: 3)

        guard w >= tile, h >= tile else { return nil }
        var table = [Int32](repeating: 0, count: (w + 1) * (h + 1))
        for y in 0..<h {
            var row: Int32 = 0
            for x in 0..<w {
                row += ring[y * w + x] != 0 ? 1 : 0
                table[(y + 1) * (w + 1) + x + 1] = table[y * (w + 1) + x + 1] + row
            }
        }
        var corners: [Int32] = []
        let whole = Int32(tile * tile)
        for y in 0...(h - tile) { for x in 0...(w - tile) {
            let sum = table[(y + tile) * (w + 1) + x + tile] - table[y * (w + 1) + x + tile]
                - table[(y + tile) * (w + 1) + x] + table[y * (w + 1) + x]
            if sum == whole { corners.append(Int32(y * w + x)) }
        } }
        guard !corners.isEmpty else { return nil }

        var fill = original
        var minX = w, maxX = -1, minY = h, maxY = -1
        for p in 0..<count where hole[p] != 0 {
            minX = min(minX, p % w); maxX = max(maxX, p % w); minY = min(minY, p / w); maxY = max(maxY, p / w)
        }
        var state = seed
        func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
        for top in stride(from: minY, through: maxY, by: tile) { for start in stride(from: minX, through: maxX, by: tile) {
            let corner = Int(corners[Int(next() % UInt64(corners.count))])
            for dy in 0..<min(tile, h - top) { for dx in 0..<min(tile, w - start) {
                let p = (top + dy) * w + start + dx
                guard hole[p] != 0 else { continue }
                let q = corner + dy * w + dx
                for k in 0..<3 {
                    let grain = original[q * 3 + k] - trend[q * 3 + k] - carried[q * 3 + k]
                    fill[p * 3 + k] = trend[p * 3 + k] + carried[p * 3 + k] + grain
                }
            } }
        } }
        return fill
    }

    private static func solved(_ matrix: [[Double]], _ sides: [[Double]]) -> [[Double]]? {
        let n = matrix.count
        var a = matrix, b = sides
        for column in 0..<n {
            var pivot = column
            for row in (column + 1)..<n where abs(a[row][column]) > abs(a[pivot][column]) { pivot = row }
            guard abs(a[pivot][column]) > 1e-12 else { return nil }
            if pivot != column {
                a.swapAt(pivot, column)
                for k in b.indices { b[k].swapAt(pivot, column) }
            }
            for row in (column + 1)..<n {
                let factor = a[row][column] / a[column][column]
                guard factor != 0 else { continue }
                for j in column..<n { a[row][j] -= factor * a[column][j] }
                for k in b.indices { b[k][row] -= factor * b[k][column] }
            }
        }
        var out = b
        for k in b.indices {
            for row in stride(from: n - 1, through: 0, by: -1) {
                var value = b[k][row]
                for j in (row + 1)..<n { value -= a[row][j] * out[k][j] }
                out[k][row] = value / a[row][row]
            }
        }
        return out
    }
}
