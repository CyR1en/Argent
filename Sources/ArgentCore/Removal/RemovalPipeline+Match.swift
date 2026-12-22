import Foundation

extension RemovalPipeline {
    static let membraneSweeps = 24
    static let matchLift: Float = 1e-4
    static let matchLimit: Float = 2
    static let faceReach: Float = 0.1
    static let faceOwned: Float = 0.5

    static func changedArea(object: [UInt8], attention: [UInt8], width: Int, height: Int, growth: Int) -> [UInt8] {
        let joined = zip(object, attention).map { $0 >= 128 || $1 >= attentionThreshold ? UInt8(255) : 0 }
        return grown(joined, width: width, height: height, by: growth)
    }

    static func match(_ fill: inout [Float], to original: [Float], hole: [UInt8], width: Int, height: Int, blur: Int) {
        let count = width * height
        hole.withUnsafeBufferPointer { gone in original.withUnsafeBufferPointer { original in fill.withUnsafeMutableBufferPointer { fill in
            nonisolated(unsafe) let gone = gone, original = original, fill = UnsafeMutableBufferPointer(rebasing: fill[...])
            let ratio: [Float] = made(count * 3) { ratio in
                nonisolated(unsafe) let ratio = ratio
                inBands(count, each: 3) { for p in $0 { for k in p * 3..<p * 3 + 3 {
                    let q = (original[k] + matchLift) / (fill[k] + matchLift)
                    ratio[k] = gone[p] != 0 ? 0 : q > 0 ? min(matchLimit, max(-matchLimit, log2(q))) : -matchLimit
                } } }
            }
            let known = gone.map { $0 == 0 ? Float(1) : 0 }
            let smoothed = blurred(ratio, width: width, height: height, channels: 3, radius: blur)
            let weight = blurred(known, width: width, height: height, channels: 1, radius: blur)
            var carried: [Float] = made(count * 3) { carried in
                nonisolated(unsafe) let carried = carried
                inBands(count, each: 3) { for p in $0 { for k in p * 3..<p * 3 + 3 {
                    carried[k] = gone[p] != 0 ? 0 : smoothed[k] / max(weight[p], 1e-3)
                } } }
            }
            carried = membrane(carried, hole: hole, width: width, height: height, channels: 3)
            carried.withUnsafeBufferPointer { carried in
                nonisolated(unsafe) let carried = carried
                inBands(count, each: 3) { for p in $0 { for k in p * 3..<p * 3 + 3 {
                    if gone[p] != 0 { fill[k] *= exp2(carried[k]) } else { fill[k] = original[k] }
                } } }
            }
        } } }
    }

    /// Shares independent rows out among the cores. Nothing is summed across them, so how many there are moves no value.
    static func inBands(_ rows: Int, each: Int = 1, _ work: @Sendable (Range<Int>) -> Void) {
        let bands = min(rows, ProcessInfo.processInfo.activeProcessorCount, rows * each / 16384)
        guard bands > 1 else { return work(0..<rows) }
        DispatchQueue.concurrentPerform(iterations: bands) { work(($0 * rows / bands)..<(($0 + 1) * rows / bands)) }
    }

    static func made<T: BitwiseCopyable>(_ count: Int, _ fill: (UnsafeMutableBufferPointer<T>) -> Void) -> [T] {
        [T](unsafeUninitializedCapacity: count) { buffer, filled in
            fill(UnsafeMutableBufferPointer(rebasing: buffer[0..<count]))
            filled = count
        }
    }

    static func blurred(_ values: [Float], width w: Int, height h: Int, channels c: Int, radius r: Int) -> [Float] {
        guard r > 0 else { return values }
        let n = Float(2 * r + 1), line = w * c
        let rows: [Float] = made(values.count) { rows in
            values.withUnsafeBufferPointer { values in
                nonisolated(unsafe) let values = values, rows = rows
                inBands(h, each: line) { for y in $0 { for k in 0..<c {
                    let from = values.baseAddress! + y * line + k, to = rows.baseAddress! + y * line + k
                    var sum: Float = 0
                    for i in -r...r { sum += from[min(max(i, 0), w - 1) * c] }
                    for x in 0..<w {
                        to[x * c] = sum / n
                        sum += from[min(x + r + 1, w - 1) * c] - from[max(x - r, 0) * c]
                    }
                } } }
            }
        }
        return made(values.count) { out in
            rows.withUnsafeBufferPointer { rows in
                nonisolated(unsafe) let rows = rows, out = out
                // Each column's running sum is its own; the columns of a band go down together, a row at a time.
                inBands(line, each: h) { columns in
                    withUnsafeTemporaryAllocation(of: Float.self, capacity: columns.count) { sums in
                        func row(_ y: Int) -> UnsafePointer<Float> { rows.baseAddress! + min(max(y, 0), h - 1) * line + columns.lowerBound }
                        sums.initialize(repeating: 0)
                        for i in -r...r {
                            let from = row(i)
                            for x in 0..<columns.count { sums[x] += from[x] }
                        }
                        for y in 0..<h {
                            let to = out.baseAddress! + y * line + columns.lowerBound, entering = row(y + r + 1), leaving = row(y - r)
                            for x in 0..<columns.count {
                                to[x] = sums[x] / n
                                sums[x] += entering[x] - leaving[x]
                            }
                        }
                    }
                }
            }
        }
    }

    static func membrane(_ values: [Float], hole: [UInt8], width w: Int, height h: Int, channels c: Int) -> [Float] {
        guard hole.contains(where: { $0 != 0 }) else { return values }
        var cells: [SIMD4<Float>] = made(w * h) { cells in
            values.withUnsafeBufferPointer { values in
                nonisolated(unsafe) let values = values, cells = cells
                inBands(w * h, each: c) { for i in $0 {
                    var cell = SIMD4<Float>.zero
                    for k in 0..<c { cell[k] = values[i * c + k] }
                    cells[i] = cell
                } }
            }
        }
        settle(&cells, hole: hole, width: w, height: h)
        var out = values
        for i in 0..<w * h where hole[i] != 0 { for k in 0..<c { out[i * c + k] = cells[i][k] } }
        return out
    }

    /// Every cell in the hole becomes the mean of the four beside it, `membraneSweeps` times over, from the answer at half the size.
    private static func settle(_ cells: inout [SIMD4<Float>], hole: [UInt8], width w: Int, height h: Int) {
        var area: Bounds?
        for y in 0..<h {
            let row = hole[y * w..<(y + 1) * w]
            guard let first = row.firstIndex(where: { $0 != 0 }), let last = row.lastIndex(where: { $0 != 0 }) else { continue }
            let here = Bounds(x0: first - y * w, y0: y, x1: last - y * w, y1: y)
            area = area?.joined(here) ?? here
        }
        guard let area else { return }
        if w > 2 && h > 2 {
            let nw = (w + 1) / 2, nh = (h + 1) / 2
            var small = [SIMD4<Float>](repeating: .zero, count: nw * nh), smallHole = [UInt8](repeating: 0, count: nw * nh)
            for y in 0..<nh { for x in 0..<nw {
                var sum = SIMD4<Float>.zero, known: Float = 0
                for sy in y * 2..<min(y * 2 + 2, h) { for sx in x * 2..<min(x * 2 + 2, w) where hole[sy * w + sx] == 0 {
                    sum += cells[sy * w + sx]
                    known += 1
                } }
                if known > 0 { small[y * nw + x] = sum / known } else { smallHole[y * nw + x] = 255 }
            } }
            settle(&small, hole: smallHole, width: nw, height: nh)
            let sx = Float(nw) / Float(w), sy = Float(nh) / Float(h)
            for y in area.y0...area.y1 {
                let fy = min(max((Float(y) + 0.5) * sy - 0.5, 0), Float(nh - 1))
                let y0 = Int(fy), y1 = min(y0 + 1, nh - 1), wy = fy - Float(y0)
                for x in area.x0...area.x1 where hole[y * w + x] != 0 {
                    let fx = min(max((Float(x) + 0.5) * sx - 0.5, 0), Float(nw - 1))
                    let x0 = Int(fx), x1 = min(x0 + 1, nw - 1), wx = fx - Float(x0)
                    let top = small[y0 * nw + x0] * (1 - wx) + small[y0 * nw + x1] * wx
                    let bottom = small[y1 * nw + x0] * (1 - wx) + small[y1 * nw + x1] * wx
                    cells[y * w + x] = top * (1 - wy) + bottom * wy
                }
            }
        }
        cells.withUnsafeMutableBufferPointer { cells in hole.withUnsafeBufferPointer { hole in
            sweep(cells.baseAddress!, hole: hole.baseAddress!, area: area, width: w, height: h)
        } }
    }

    /// A cell waits for the one to its left, so one sweep leaves most of a core idle. Four go down together, each a row behind the
    /// one before it: every cell still reads the neighbours it would have read had each sweep ended before the next began.
    private static func sweep(_ cells: UnsafeMutablePointer<SIMD4<Float>>, hole: UnsafePointer<UInt8>, area: Bounds, width w: Int, height h: Int) {
        let together = 4
        @inline(__always) func settled(_ x: Int, _ y: Int, left: SIMD4<Float>, below: SIMD4<Float>) -> SIMD4<Float> {
            let i = y * w + x
            guard hole[i] != 0 else { return cells[i] }
            let mean = 0.25 * (left + cells[x < w - 1 ? i + 1 : i] + cells[y > 0 ? i - w : i] + below)
            cells[i] = mean
            return mean
        }
        func start(_ y: Int) -> SIMD4<Float> { cells[y * w + max(area.x0 - 1, 0)] }
        func below(_ x: Int, _ y: Int) -> SIMD4<Float> { cells[(y < h - 1 ? y + 1 : y) * w + x] }
        for _ in 0..<membraneSweeps / together {
            for y in area.y0...area.y1 + together - 1 {
                if y <= area.y1, y - together + 1 >= area.y0 {
                    var a = start(y), b = start(y - 1), c = start(y - 2), d = start(y - 3)
                    for x in area.x0...area.x1 {
                        a = settled(x, y, left: a, below: below(x, y))
                        b = settled(x, y - 1, left: b, below: a)
                        c = settled(x, y - 2, left: c, below: b)
                        d = settled(x, y - 3, left: d, below: c)
                    }
                } else {
                    for y in stride(from: y, to: y - together, by: -1) where y >= area.y0 && y <= area.y1 {
                        var left = start(y)
                        for x in area.x0...area.x1 { left = settled(x, y, left: left, below: below(x, y)) }
                    }
                }
            }
        }
    }

    static func feathered(_ mask: [UInt8], width: Int, height: Int, by feather: Int) -> [UInt8] {
        var alpha = mask.map { $0 >= 128 ? UInt8(255) : 0 }
        var inner = alpha, outer = alpha
        var ring = 1
        while Float(ring) - 0.5 < Float(feather) / 2 {
            let step = (Float(ring) - 0.5) / Float(feather)
            let inside = UInt8((255 * (0.5 + step)).rounded()), outside = UInt8((255 * (0.5 - step)).rounded())
            let within = shrunk(inner, width: width, height: height, by: 1), around = grown(outer, width: width, height: height, by: 1)
            alpha.withUnsafeMutableBufferPointer { alpha in
                for i in alpha.indices {
                    if inner[i] != 0 && within[i] == 0 { alpha[i] = inside }
                    if outer[i] == 0 && around[i] != 0 { alpha[i] = outside }
                }
            }
            inner = within; outer = around; ring += 1
        }
        return alpha
    }

    static func redrawnFace(_ faces: [FaceMeasure], changed: [UInt8], object: [UInt8], width: Int, height: Int, plan: Plan) -> [Float]? {
        let box = plan.box, fw = Float(plan.frameWidth), fh = Float(plan.frameHeight)
        let across = Float(width) / Float(box.width), down = Float(height) / Float(box.height)
        var noted: (share: Float, box: [Float])?
        for face in faces {
            guard face.box.count == 4, face.box.allSatisfy(\.isFinite), face.box[2] > 0, face.box[3] > 0 else { continue }
            let left = (max(face.box[0], 0) * fw - Float(box.x)) * across, right = (min(face.box[0] + face.box[2], 1) * fw - Float(box.x)) * across
            let top = (max(face.box[1], 0) * fh - Float(box.y)) * down, bottom = (min(face.box[1] + face.box[3], 1) * fh - Float(box.y)) * down
            guard right > left, bottom > top else { continue }
            let x0 = max(0, Int((left - 0.5).rounded(.up))), x1 = min(width - 1, Int((right - 0.5).rounded(.down)))
            let y0 = max(0, Int((top - 0.5).rounded(.up))), y1 = min(height - 1, Int((bottom - 0.5).rounded(.down)))
            guard x0 <= x1, y0 <= y1 else { continue }
            var redrawn = 0, owned = 0
            for y in y0...y1 { for x in x0...x1 {
                if changed[y * width + x] != 0 { redrawn += 1 }
                if object[y * width + x] >= 128 { owned += 1 }
            } }
            let area = max((right - left) * (bottom - top), Float((x1 - x0 + 1) * (y1 - y0 + 1)))
            let share = Float(redrawn) / area, own = Float(owned) / area
            guard share >= faceReach, faceOwned > own, share > (noted?.share ?? 0) else { continue }
            noted = (share, face.box)
        }
        return noted?.box
    }
}
