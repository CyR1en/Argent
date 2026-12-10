import Foundation
import simd

/// A frame's sensor noise, read from its own mosaic: a sample `s` digital numbers above black
/// varies by `shot * s + read` squared digital numbers.
///
/// Shot noise grows with the signal and read noise does not. The three colours of one sensor share
/// the conversion gain at a given ISO, so one pair covers them all. The pair is estimated blind,
/// so no camera or ISO table is needed: the two greens of a Bayer quad are diagonal neighbours,
/// and their difference is noise plus whatever detail changes over a pixel. Over 16 by 16 blocks
/// (64 quads) the variance of that difference, halved for one sample, is binned by the block's
/// green level in quarter stops. The lowest tenth of each bin are the flat blocks; their value,
/// corrected for taking the lowest tenth of a chi-square spread, is the noise at that level, and a
/// line is fitted through the bins, dropping bins that sit well above it, which are texture
/// (docs/decoder.md, section 10).
public struct SensorNoise: Sendable, Equatable, Codable {
    /// Variance per digital number of signal: the conversion gain.
    public var shot: Double
    /// Variance at black.
    public var read: Double

    public init(shot: Double, read: Double) {
        self.shot = shot
        self.read = read
    }

    /// The variance of a sample `level` digital numbers above black.
    public func variance(at level: Double) -> Double { shot * max(level, 0) + read }

    /// Samples a block side.
    static let block = 16
    /// Quarter-stop bins of the block's level in digital numbers above black, from 1.
    static let binsPerStop = 4.0
    static let bins = 64
    /// The share of a bin's blocks taken as flat, and the chi-square quantile it reads: the
    /// variance of 64 differences, their mean removed, is a chi-square of 63 degrees of freedom
    /// over 63, whose 10th percentile is 0.7796 (Wilson-Hilferty).
    static let flatShare = 0.1
    static let flatQuantile = 0.7796
    /// A bin needs this many blocks to count.
    static let minimumBlocks = 24

    /// The read noise is at least this: a frame need not reach black, and then the line's
    /// intercept is a poor estimate (0 on the CC0 samples, whose flattest blocks sit above 100
    /// digital numbers, measured). At the a7 IV's base ISO the conversion gain is 0.243 digital
    /// numbers an electron and the read noise 4.6 electrons (PhotonsToPhotos, reported), about 1.25
    /// digital numbers squared. Until 2026-10-07 this said 0.355, read from the CC0 sample at ISO 250
    /// (`BodyNoise`); 3 electrons came to about 1 then too.
    static let minimumRead = 1.0

    /// The noise of `samples`, laid out as `layout`, from the blocks inside the crop.
    public static func estimate(_ samples: UnsafePointer<UInt16>, layout: BayerMosaicLayout) -> SensorNoise {
        var noise = fit(levels(samples, layout: layout))
        noise.read = max(noise.read, minimumRead)
        return noise
    }

    /// Each bin's level and flat-block variance, in digital numbers, and its block count.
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
        // The smallest mantissas at or above 2^0.25, 2^0.5 and 2^0.75, so a bin starts where
        // floor(4 log2(mean)) steps: 0x1837F0 and 0x3504F3 lie just below their roots and put a block
        // of mean 4870.9921875 or 9741.984375 a bin up (every 1/128 step from -1024 to 16384 checked).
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
        // Blocks start on an even sample so every quad has the CFA's phase.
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

        var blockBins = [Int8](unsafeUninitializedCapacity: totalBlocks) { _, count in count = totalBlocks }
        var variances = [Float](unsafeUninitializedCapacity: totalBlocks) { _, count in count = totalBlocks }
        var workerCounts = [Int](repeating: 0, count: workers * numBins)
        var workerLevelSums = [Double](repeating: 0, count: workers * numBins)

        blockBins.withUnsafeMutableBufferPointer { binOut in
            variances.withUnsafeMutableBufferPointer { varianceOut in
                workerCounts.withUnsafeMutableBufferPointer { wcOut in
                    workerLevelSums.withUnsafeMutableBufferPointer { wlOut in
                        let out = BlockOutput(bins: binOut.baseAddress!, variances: varianceOut.baseAddress!,
                                              workerCounts: wcOut.baseAddress!, workerLevelSums: wlOut.baseAddress!)
                        let source = UncheckedSamples(pointer: samples)
                        DispatchQueue.concurrentPerform(iterations: workers) { w in
                            let byStart = w * rowsPerWorker
                            let byEnd = min(down, byStart + rowsPerWorker)
                            guard byStart < byEnd else { return }
                            let myCounts = out.workerCounts + w * numBins
                            let mySums = out.workerLevelSums + w * numBins
                            let mask16 = SIMD8<UInt32>(repeating: 0xFFFF)

                            // 16-block tile (4 cache lines per row, 2 KB L1 accumulator tile):
                            // streams contiguous cache lines across qy = 0..<8 with zero horizontal
                            // reductions inside the inner loop and zero register spills.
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

        var grouped = [Float](unsafeUninitializedCapacity: totalValid) { _, count in count = totalValid }
        blockBins.withUnsafeBufferPointer { binIn in
            variances.withUnsafeBufferPointer { varIn in
                grouped.withUnsafeMutableBufferPointer { groupOut in
                    workerStarts.withUnsafeMutableBufferPointer { wsOut in
                        let scatter = ScatterContext(bins: binIn.baseAddress!, variances: varIn.baseAddress!,
                                                     grouped: groupOut.baseAddress!, workerStarts: wsOut.baseAddress!)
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
                }
            }
        }

        let activeBins = (0..<numBins).filter { counts[$0] >= minimumBlocks }
        guard !activeBins.isEmpty else { return [] }
        let finalStarts = starts
        let finalCounts = counts
        var quantiles = [Double](repeating: 0, count: activeBins.count)
        grouped.withUnsafeMutableBufferPointer { all in
            quantiles.withUnsafeMutableBufferPointer { qOut in
                let selectCtx = SelectContext(grouped: all.baseAddress!, quantiles: qOut.baseAddress!)
                DispatchQueue.concurrentPerform(iterations: activeBins.count) { idx in
                    let b = activeBins[idx]
                    let group = UnsafeMutableBufferPointer(start: selectCtx.grouped + finalStarts[b], count: finalCounts[b])
                    selectCtx.quantiles[idx] = Double(select(group, Int(flatShare * Double(finalCounts[b] - 1))))
                }
            }
        }
        var out: [Bin] = []
        out.reserveCapacity(activeBins.count)
        for (idx, b) in activeBins.enumerated() {
            out.append(Bin(level: levelSums[b] / Double(counts[b]), variance: quantiles[idx] / flatQuantile, blocks: counts[b]))
        }
        return out
    }

    /// The `k`th smallest of `values`, which it reorders: Hoare's selection, the median of three as
    /// the pivot.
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

    /// The line through the bins, weighted by their block counts and relative error; bins more
    /// than a quarter above the line are texture and are dropped, up to four times.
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

/// Where each block's statistics go; each block is written by one worker only.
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

/// The mosaic, read by the workers.
private struct UncheckedSamples: @unchecked Sendable {
    let pointer: UnsafePointer<UInt16>
}
