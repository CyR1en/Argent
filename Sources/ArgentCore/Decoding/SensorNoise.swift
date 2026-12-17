import Foundation
import simd

public struct SensorNoise: Sendable, Equatable, Codable {
    public var shot: Double
    public var read: Double

    public init(shot: Double, read: Double) {
        self.shot = shot
        self.read = read
    }

    public func variance(at level: Double) -> Double { shot * max(level, 0) + read }

    static let block = 16
    static let binsPerStop = 4.0
    static let bins = 64
    static let flatShare = 0.1
    static let flatQuantile = 0.7796
    static let minimumBlocks = 24

    static let minimumRead = 1.0

    public static func estimate(_ samples: UnsafePointer<UInt16>, layout: BayerMosaicLayout) -> SensorNoise {
        var noise = fit(levels(samples, layout: layout))
        noise.read = max(noise.read, minimumRead)
        return noise
    }

    struct Bin: Equatable {
        var level: Double
        var variance: Double
        var blocks: Int
    }

    @inline(__always)
    private static func quarterStopBin(_ mean: Double) -> Int {
        let x = Float(mean)
        if x <= 1.0 { return 0 }
        let bits = x.bitPattern
        let exp = Int(bits >> 23) &- 127
        let frac = bits & 0x007F_FFFF
        let sub = (frac >= 0x0018_37F1 ? 1 : 0) &+ (frac >= 0x0035_04F4 ? 1 : 0) &+ (frac >= 0x0057_44FD ? 1 : 0)
        let bin = (exp &<< 2) &+ sub
        return bin >= Self.bins ? Self.bins - 1 : (bin < 0 ? 0 : bin)
    }

    static func levels(_ samples: UnsafePointer<UInt16>, layout: BayerMosaicLayout) -> [Bin] {
        let greens = (0..<4).filter { layout.cfa[$0] == 1 }
        guard greens.count == 2 else { return [] }
        let (g1x, g1y) = (greens[0] & 1, greens[0] >> 1), (g2x, g2y) = (greens[1] & 1, greens[1] >> 1)
        let blackMean = (Double(layout.blackLevels[greens[0]]) + Double(layout.blackLevels[greens[1]])) * 0.5
        let clip = UInt16(clamping: layout.whiteLevel - (layout.whiteLevel - layout.blackLevels[greens[0]]) / 20)
        let x0 = (layout.cropOrigin.x + 1) & ~1, y0 = (layout.cropOrigin.y + 1) & ~1
        let across = (layout.cropOrigin.x + layout.cropSize.width - x0) / block
        let down = (layout.cropOrigin.y + layout.cropSize.height - y0) / block
        guard across > 0, down > 0 else { return [] }
        let pitch = layout.pitch
        let totalBlocks = across * down
        let workers = min(down, max(1, ProcessInfo.processInfo.activeProcessorCount))
        let rowsPerWorker = (down + workers - 1) / workers
        let numBins = Self.bins
        let clipInt32 = Int32(clip)
        let fitsInt32Squares = clip <= 16384
        let shift1 = g1x == 1
        let shift2 = g2x == 1
        let inv128 = 1.0 / 128.0
        let inv64 = 1.0 / 64.0
        let g1RowOff = g1y * pitch
        let g2RowOff = g2y * pitch
        let rowStride = 2 * pitch

        let binScratch = UnsafeMutableBufferPointer<Int8>.allocate(capacity: totalBlocks)
        let varianceScratch = UnsafeMutableBufferPointer<Float>.allocate(capacity: totalBlocks)
        defer {
            binScratch.deallocate()
            varianceScratch.deallocate()
        }
        var workerCounts = [Int](repeating: 0, count: workers * numBins)
        var workerLevelSums = [Double](repeating: 0, count: workers * numBins)

        workerCounts.withUnsafeMutableBufferPointer { wcOut in
            workerLevelSums.withUnsafeMutableBufferPointer { wlOut in
                let out = BlockOutput(bins: binScratch.baseAddress!, variances: varianceScratch.baseAddress!,
                                      workerCounts: wcOut.baseAddress!, workerLevelSums: wlOut.baseAddress!)
                let source = UncheckedSamples(pointer: samples)
                DispatchQueue.concurrentPerform(iterations: workers) { w in
                    let byStart = w * rowsPerWorker
                    let byEnd = min(down, byStart + rowsPerWorker)
                    guard byStart < byEnd else { return }
                    let myCounts = out.workerCounts + w * numBins
                    let mySums = out.workerLevelSums + w * numBins
                    let mask16 = SIMD8<UInt32>(repeating: 0xFFFF)

                    let tile = 16
                    let tSum = UnsafeMutablePointer<SIMD8<Int32>>.allocate(capacity: tile)
                    let tSq = UnsafeMutablePointer<SIMD8<Int32>>.allocate(capacity: tile)
                    let tLevel = UnsafeMutablePointer<SIMD8<Int32>>.allocate(capacity: tile)
                    let tTop = UnsafeMutablePointer<SIMD8<Int32>>.allocate(capacity: tile)
                    defer {
                        tSum.deallocate(); tSq.deallocate(); tLevel.deallocate(); tTop.deallocate()
                    }

                    for by in byStart..<byEnd {
                        let baseRow = (y0 + by * block) * pitch + x0
                        let rowIndexBase = by * across

                        if fitsInt32Squares && (shift1 != shift2) {
                            var bx0 = 0
                            while bx0 < across {
                                let count = min(tile, across - bx0)
                                let r1Row0 = source.pointer + baseRow + (bx0 &<< 4) + g1RowOff
                                let r2Row0 = source.pointer + baseRow + (bx0 &<< 4) + g2RowOff
                                if shift1 {
                                    for k in 0..<count {
                                        let off = k &<< 4
                                        let r1 = UnsafeRawPointer(r1Row0 + off).loadUnaligned(as: SIMD8<UInt32>.self)
                                        let r2 = UnsafeRawPointer(r2Row0 + off).loadUnaligned(as: SIMD8<UInt32>.self)
                                        let a = SIMD8<Int32>(truncatingIfNeeded: r1 &>> 16)
                                        let b = SIMD8<Int32>(truncatingIfNeeded: r2 & mask16)
                                        let d = a &- b
                                        tTop[k] = simd_max(a, b)
                                        tSum[k] = d
                                        tSq[k] = d &* d
                                        tLevel[k] = a &+ b
                                    }
                                    for qy in 1..<8 {
                                        let r1Base = r1Row0 + qy * rowStride
                                        let r2Base = r2Row0 + qy * rowStride
                                        for k in 0..<count {
                                            let off = k &<< 4
                                            let r1 = UnsafeRawPointer(r1Base + off).loadUnaligned(as: SIMD8<UInt32>.self)
                                            let r2 = UnsafeRawPointer(r2Base + off).loadUnaligned(as: SIMD8<UInt32>.self)
                                            let a = SIMD8<Int32>(truncatingIfNeeded: r1 &>> 16)
                                            let b = SIMD8<Int32>(truncatingIfNeeded: r2 & mask16)
                                            let d = a &- b
                                            tTop[k] = simd_max(tTop[k], simd_max(a, b))
                                            tSum[k] &+= d
                                            tSq[k] &+= d &* d
                                            tLevel[k] &+= a &+ b
                                        }
                                    }
                                } else {
                                    for k in 0..<count {
                                        let off = k &<< 4
                                        let r1 = UnsafeRawPointer(r1Row0 + off).loadUnaligned(as: SIMD8<UInt32>.self)
                                        let r2 = UnsafeRawPointer(r2Row0 + off).loadUnaligned(as: SIMD8<UInt32>.self)
                                        let a = SIMD8<Int32>(truncatingIfNeeded: r1 & mask16)
                                        let b = SIMD8<Int32>(truncatingIfNeeded: r2 &>> 16)
                                        let d = a &- b
                                        tTop[k] = simd_max(a, b)
                                        tSum[k] = d
                                        tSq[k] = d &* d
                                        tLevel[k] = a &+ b
                                    }
                                    for qy in 1..<8 {
                                        let r1Base = r1Row0 + qy * rowStride
                                        let r2Base = r2Row0 + qy * rowStride
                                        for k in 0..<count {
                                            let off = k &<< 4
                                            let r1 = UnsafeRawPointer(r1Base + off).loadUnaligned(as: SIMD8<UInt32>.self)
                                            let r2 = UnsafeRawPointer(r2Base + off).loadUnaligned(as: SIMD8<UInt32>.self)
                                            let a = SIMD8<Int32>(truncatingIfNeeded: r1 & mask16)
                                            let b = SIMD8<Int32>(truncatingIfNeeded: r2 &>> 16)
                                            let d = a &- b
                                            tTop[k] = simd_max(tTop[k], simd_max(a, b))
                                            tSum[k] &+= d
                                            tSq[k] &+= d &* d
                                            tLevel[k] &+= a &+ b
                                        }
                                    }
                                }
                                for k in 0..<count {
                                    let index = rowIndexBase + bx0 + k
                                    if tTop[k].max() >= clipInt32 {
                                        out.bins[index] = -1
                                    } else {
                                        let sum = Double(tSum[k].wrappedSum())
                                        let level = Double(tLevel[k].wrappedSum())
                                        let qv = tSq[k]
                                        let squares = Double(qv[0]) + Double(qv[1]) + Double(qv[2]) + Double(qv[3])
                                            + Double(qv[4]) + Double(qv[5]) + Double(qv[6]) + Double(qv[7])
                                        let mean = level * inv128 - blackMean
                                        let bin = Self.quarterStopBin(mean)
                                        out.bins[index] = Int8(bin)
                                        out.variances[index] = Float((squares - sum * sum * inv64) / 63 / 2)
                                        myCounts[bin] &+= 1
                                        mySums[bin] += Double(Float(mean))
                                    }
                                }
                                bx0 &+= tile
                            }
                        } else {
                            for bx in 0..<across {
                                var p1 = source.pointer + baseRow + (bx &<< 4) + g1RowOff
                                var p2 = source.pointer + baseRow + (bx &<< 4) + g2RowOff
                                var sumVec = SIMD8<Int32>.zero
                                var levelVec = SIMD8<Int32>.zero
                                var topVec = SIMD8<Int32>.zero
                                var sqLo = SIMD4<Int64>.zero
                                var sqHi = SIMD4<Int64>.zero
                                for _ in 0..<8 {
                                    let r1 = UnsafeRawPointer(p1).loadUnaligned(as: SIMD8<UInt32>.self)
                                    let r2 = UnsafeRawPointer(p2).loadUnaligned(as: SIMD8<UInt32>.self)
                                    let a = SIMD8<Int32>(truncatingIfNeeded: shift1 ? (r1 &>> 16) : (r1 & mask16))
                                    let b = SIMD8<Int32>(truncatingIfNeeded: shift2 ? (r2 &>> 16) : (r2 & mask16))
                                    topVec = simd_max(topVec, simd_max(a, b))
                                    let d = a &- b
                                    sumVec &+= d
                                    let dLo = SIMD4<Int64>(Int64(d[0]), Int64(d[1]), Int64(d[2]), Int64(d[3]))
                                    let dHi = SIMD4<Int64>(Int64(d[4]), Int64(d[5]), Int64(d[6]), Int64(d[7]))
                                    sqLo &+= dLo &* dLo
                                    sqHi &+= dHi &* dHi
                                    levelVec &+= a &+ b
                                    p1 += rowStride
                                    p2 += rowStride
                                }
                                let index = rowIndexBase + bx
                                if topVec.max() >= clipInt32 {
                                    out.bins[index] = -1
                                } else {
                                    let sum = Double(sumVec.wrappedSum())
                                    let level = Double(levelVec.wrappedSum())
                                    let sqSum = sqLo &+ sqHi
                                    let squares = Double(sqSum[0] &+ sqSum[1] &+ sqSum[2] &+ sqSum[3])
                                    let mean = level * inv128 - blackMean
                                    let bin = Self.quarterStopBin(mean)
                                    out.bins[index] = Int8(bin)
                                    out.variances[index] = Float((squares - sum * sum * inv64) / 63 / 2)
                                    myCounts[bin] &+= 1
                                    mySums[bin] += Double(Float(mean))
                                }
                            }
                        }
                    }
                }
            }
        }

        var counts = [Int](repeating: 0, count: numBins)
        var levelSums = [Double](repeating: 0, count: numBins)
        for b in 0..<numBins {
            var c = 0
            var ls = 0.0
            for w in 0..<workers {
                c += workerCounts[w * numBins + b]
                ls += workerLevelSums[w * numBins + b]
            }
            counts[b] = c
            levelSums[b] = ls
        }
        var starts = [Int](repeating: 0, count: numBins + 1)
        for b in 0..<numBins { starts[b + 1] = starts[b] + counts[b] }
        let totalValid = starts[numBins]
        guard totalValid > 0 else { return [] }

        var workerStarts = [Int](repeating: 0, count: workers * numBins)
        for b in 0..<numBins {
            var offset = starts[b]
            for w in 0..<workers {
                workerStarts[w * numBins + b] = offset
                offset += workerCounts[w * numBins + b]
            }
        }

        let grouped = UnsafeMutableBufferPointer<Float>.allocate(capacity: totalValid)
        defer { grouped.deallocate() }
        workerStarts.withUnsafeMutableBufferPointer { wsOut in
            let scatter = ScatterContext(bins: UnsafePointer(binScratch.baseAddress!), variances: UnsafePointer(varianceScratch.baseAddress!),
                                         grouped: grouped.baseAddress!, workerStarts: wsOut.baseAddress!)
            DispatchQueue.concurrentPerform(iterations: workers) { w in
                let byStart = w * rowsPerWorker
                let byEnd = min(down, byStart + rowsPerWorker)
                guard byStart < byEnd else { return }
                let fill = scatter.workerStarts + w * numBins
                let startIdx = byStart * across
                let endIdx = byEnd * across
                let bp = scatter.bins, vp = scatter.variances, gp = scatter.grouped
                for i in startIdx..<endIdx {
                    let b = Int(bp[i])
                    if b >= 0 {
                        let pos = fill[b]
                        gp[pos] = vp[i]
                        fill[b] = pos &+ 1
                    }
                }
            }
        }

        let activeBins = (0..<numBins).filter { counts[$0] >= minimumBlocks }
        guard !activeBins.isEmpty else { return [] }
        let finalStarts = starts
        let finalCounts = counts
        var quantiles = [Double](repeating: 0, count: activeBins.count)
        quantiles.withUnsafeMutableBufferPointer { qOut in
            let selectCtx = SelectContext(grouped: grouped.baseAddress!, quantiles: qOut.baseAddress!)
            DispatchQueue.concurrentPerform(iterations: activeBins.count) { idx in
                let b = activeBins[idx]
                let group = UnsafeMutableBufferPointer(start: selectCtx.grouped + finalStarts[b], count: finalCounts[b])
                selectCtx.quantiles[idx] = Double(select(group, Int(flatShare * Double(finalCounts[b] - 1))))
            }
        }
        var out: [Bin] = []
        out.reserveCapacity(activeBins.count)
        for (idx, b) in activeBins.enumerated() {
            out.append(Bin(level: levelSums[b] / Double(counts[b]), variance: quantiles[idx] / flatQuantile, blocks: counts[b]))
        }
        return out
    }

    static func select(_ values: UnsafeMutableBufferPointer<Float>, _ k: Int) -> Float {
        guard let p = values.baseAddress else { return 0 }
        var lo = 0, hi = values.count &- 1
        while lo < hi {
            let mid = (lo &+ hi) >> 1
            if p[mid] < p[lo] { let t = p[mid]; p[mid] = p[lo]; p[lo] = t }
            if p[hi] < p[lo] { let t = p[hi]; p[hi] = p[lo]; p[lo] = t }
            if p[hi] < p[mid] { let t = p[hi]; p[hi] = p[mid]; p[mid] = t }
            let pivot = p[mid]
            var i = lo, j = hi
            while i <= j {
                while p[i] < pivot { i &+= 1 }
                while p[j] > pivot { j &-= 1 }
                if i <= j {
                    let t = p[i]; p[i] = p[j]; p[j] = t
                    i &+= 1
                    j &-= 1
                }
            }
            if k <= j { hi = j } else if k >= i { lo = i } else { break }
        }
        return p[k]
    }

    static func fit(_ bins: [Bin]) -> SensorNoise {
        var kept = bins.filter { $0.variance > 0 }
        var noise = SensorNoise(shot: 0, read: 0)
        for _ in 0..<5 {
            guard !kept.isEmpty else { break }
            var sw = 0.0, sx = 0.0, sy = 0.0, sxx = 0.0, sxy = 0.0
            for bin in kept {
                let w = Double(bin.blocks) / (bin.variance * bin.variance)
                sw += w; sx += w * bin.level; sy += w * bin.variance
                sxx += w * bin.level * bin.level; sxy += w * bin.level * bin.variance
            }
            let det = sw * sxx - sx * sx
            var shot = det > 0 ? (sw * sxy - sx * sy) / det : 0
            var read = det > 0 ? (sy - shot * sx) / sw : sy / sw
            if read < 0 {
                read = 0
                shot = sxx > 0 ? sxy / sxx : 0
            }
            if shot < 0 {
                shot = 0
                read = sy / sw
            }
            noise = SensorNoise(shot: shot, read: read)
            let next = kept.filter { $0.variance <= 1.25 * noise.variance(at: $0.level) }
            if next.count == kept.count || next.count < 2 { break }
            kept = next
        }
        return noise
    }
}

private struct BlockOutput: @unchecked Sendable {
    let bins: UnsafeMutablePointer<Int8>
    let variances: UnsafeMutablePointer<Float>
    let workerCounts: UnsafeMutablePointer<Int>
    let workerLevelSums: UnsafeMutablePointer<Double>
}

private struct ScatterContext: @unchecked Sendable {
    let bins: UnsafePointer<Int8>
    let variances: UnsafePointer<Float>
    let grouped: UnsafeMutablePointer<Float>
    let workerStarts: UnsafeMutablePointer<Int>
}

private struct SelectContext: @unchecked Sendable {
    let grouped: UnsafeMutablePointer<Float>
    let quantiles: UnsafeMutablePointer<Double>
}

private struct UncheckedSamples: @unchecked Sendable {
    let pointer: UnsafePointer<UInt16>
}
