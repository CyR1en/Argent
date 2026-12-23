import Foundation

extension RemovalPipeline {
    static let medianStride = 11
    static let medianFloor: Float = 1e-4
    static let shoulderWhite: Float = 6

    private struct Rows: @unchecked Sendable {
        let source: UnsafePointer<Float16>
        let out: UnsafeMutablePointer<Float>
        let columns: UnsafePointer<Range<Int>>
    }

    private struct Shares: Sendable {
        let first: Int
        let parts: [Float]
    }

    private struct SharedRows: @unchecked Sendable {
        let source: UnsafePointer<Float16>
        let out: UnsafeMutablePointer<Float>
        let columns: UnsafePointer<Shares>
    }

    static func gain(for crop: Crop) -> Float {
        let pixels = crop.box.width * crop.box.height, luma = Rec2020.luma
        var lights = [Float]()
        lights.reserveCapacity(pixels / medianStride + 1)
        crop.rgb.withUnsafeBufferPointer { rgb in
            for i in stride(from: 0, to: pixels, by: medianStride) {
                let light = luma.x * Float(rgb[i * 3]) + luma.y * Float(rgb[i * 3 + 1]) + luma.z * Float(rgb[i * 3 + 2])
                lights.append(light.isNaN ? 0 : light)
            }
        }
        return medianTarget / max(ordered(&lights, at: lights.count / 2), medianFloor)
    }

    static func ordered(_ values: inout [Float], at index: Int) -> Float {
        values.withUnsafeMutableBufferPointer { v in
            var low = 0, high = v.count - 1
            while low < high {
                let pivot = v[(low + high) / 2]
                var i = low, j = high
                while i <= j {
                    while v[i] < pivot { i += 1 }
                    while v[j] > pivot { j -= 1 }
                    if i <= j { v.swapAt(i, j); i += 1; j -= 1 }
                }
                if index <= j { high = j } else if index >= i { low = i } else { break }
            }
            return v[index]
        }
    }

    static func resized(_ rgb: [Float16], width: Int, height: Int, to size: (width: Int, height: Int), wholePixels: Bool = false) -> [Float] {
        let nw = size.width, nh = size.height
        if nw >= width && nh >= height {
            return enlarged(made(rgb.count) { finite in
                rgb.withUnsafeBufferPointer { rgb in
                    nonisolated(unsafe) let rgb = rgb, finite = finite
                    inBands(rgb.count) { for i in $0 { finite[i] = rgb[i].isFinite ? Float(rgb[i]) : 0 } }
                }
            }, width: width, height: height, channels: 3, to: size)
        }
        guard wholePixels else { return areaMean(rgb, width: width, height: height, to: size) }
        let sx = Float(width) / Float(nw), sy = Float(height) / Float(nh)
        let columns = (0..<nw).map { under($0, sx, width) }
        var out = [Float](repeating: 0, count: nw * nh * 3)
        rgb.withUnsafeBufferPointer { source in
            out.withUnsafeMutableBufferPointer { out in
                columns.withUnsafeBufferPointer { columns in
                    let at = Rows(source: source.baseAddress!, out: out.baseAddress!, columns: columns.baseAddress!)
                    DispatchQueue.concurrentPerform(iterations: nh) { y in
                        let rows = under(y, sy, height)
                        for x in 0..<nw {
                            let span = at.columns[x]
                            var red: Float = 0, green: Float = 0, blue: Float = 0
                            for row in rows {
                                var pixel = at.source + (row * width + span.lowerBound) * 3
                                for _ in span {
                                    red += Float(pixel[0]); green += Float(pixel[1]); blue += Float(pixel[2])
                                    pixel += 3
                                }
                            }
                            let count = Float(rows.count * span.count), to = at.out + (y * nw + x) * 3
                            to[0] = red.isFinite ? red / count : 0
                            to[1] = green.isFinite ? green / count : 0
                            to[2] = blue.isFinite ? blue / count : 0
                        }
                    }
                }
            }
        }
        return out
    }

    private static func areaMean(_ rgb: [Float16], width: Int, height: Int, to size: (width: Int, height: Int)) -> [Float] {
        let nw = size.width, nh = size.height
        let across = Double(width) / Double(nw), down = Double(height) / Double(nh)
        let columns = (0..<nw).map { shares($0, across, width) }
        var out = [Float](repeating: 0, count: nw * nh * 3)
        rgb.withUnsafeBufferPointer { source in
            out.withUnsafeMutableBufferPointer { out in
                columns.withUnsafeBufferPointer { columns in
                    let at = SharedRows(source: source.baseAddress!, out: out.baseAddress!, columns: columns.baseAddress!)
                    DispatchQueue.concurrentPerform(iterations: nh) { y in
                        let rows = shares(y, down, height)
                        for x in 0..<nw {
                            let span = at.columns[x]
                            var red: Float = 0, green: Float = 0, blue: Float = 0
                            for (row, tall) in rows.parts.enumerated() {
                                var pixel = at.source + ((rows.first + row) * width + span.first) * 3
                                for wide in span.parts {
                                    let part = tall * wide
                                    red += Float(pixel[0]) * part; green += Float(pixel[1]) * part; blue += Float(pixel[2]) * part
                                    pixel += 3
                                }
                            }
                            let to = at.out + (y * nw + x) * 3
                            to[0] = red.isFinite ? red : 0
                            to[1] = green.isFinite ? green : 0
                            to[2] = blue.isFinite ? blue : 0
                        }
                    }
                }
            }
        }
        return out
    }

    private static func shares(_ index: Int, _ scale: Double, _ limit: Int) -> Shares {
        let start = Double(index) * scale, end = min(Double(limit), Double(index + 1) * scale)
        let first = min(limit - 1, Int(start)), last = min(limit - 1, max(first, Int(end.rounded(.up)) - 1))
        let lengths = (first...last).map { max(0, min(end, Double($0 + 1)) - max(start, Double($0))) }
        let whole = lengths.reduce(0, +)
        guard whole > 0 else { return Shares(first: first, parts: [1]) }
        return Shares(first: first, parts: lengths.map { Float($0 / whole) })
    }

    private static func under(_ index: Int, _ scale: Float, _ limit: Int) -> Range<Int> {
        let first = Int(Float(index) * scale)
        return first..<max(first + 1, min(limit, Int((Float(index + 1) * scale).rounded(.up))))
    }

    static func enlarged(_ values: [Float], width: Int, height: Int, channels c: Int, to size: (width: Int, height: Int)) -> [Float] {
        let nw = size.width, nh = size.height
        let sx = Float(width) / Float(nw), sy = Float(height) / Float(nh)
        return made(nw * nh * c) { out in
            values.withUnsafeBufferPointer { source in
                nonisolated(unsafe) let source = source, out = out
                inBands(nh, each: nw * c) { for y in $0 {
                    let fy = min(max((Float(y) + 0.5) * sy - 0.5, 0), Float(height - 1))
                    let y0 = Int(fy), y1 = min(y0 + 1, height - 1), wy = fy - Float(y0)
                    for x in 0..<nw {
                        let fx = min(max((Float(x) + 0.5) * sx - 0.5, 0), Float(width - 1))
                        let x0 = Int(fx), x1 = min(x0 + 1, width - 1), wx = fx - Float(x0)
                        let a = (y0 * width + x0) * c, b = (y0 * width + x1) * c, e = (y1 * width + x0) * c, f = (y1 * width + x1) * c
                        let to = (y * nw + x) * c
                        for k in 0..<c {
                            let top = source[a + k] * (1 - wx) + source[b + k] * wx
                            let bottom = source[e + k] * (1 - wx) + source[f + k] * wx
                            out[to + k] = top * (1 - wy) + bottom * wy
                        }
                    }
                } }
            }
        }
    }

    static func encoded(_ rgb: [Float], gain: Float) -> [UInt8] {
        let white = shoulderWhite * shoulderWhite
        @Sendable func byte(_ light: Float) -> UInt8 {
            // Past ten thousand the curve is white whatever the value, and this keeps an infinity from becoming no number.
            let x = light > 0 ? min(light, 1e4) : 0
            let y = x * (1 + x / white) / (1 + x)
            let s = y <= 0.0031308 ? 12.92 * y : 1.055 * powf(y, 1 / 2.4) - 0.055
            return UInt8(min(max(s, 0), 1) * 255 + 0.5)
        }
        return made(rgb.count) { out in
            rgb.withUnsafeBufferPointer { rgb in
                nonisolated(unsafe) let rgb = rgb, out = out
                inBands(rgb.count / 3, each: 3) { for i in $0 {
                    let p = i * 3, r = rgb[p], g = rgb[p + 1], b = rgb[p + 2]
                    out[p] = byte((1.6605 * r - 0.5876 * g - 0.0728 * b) * gain)
                    out[p + 1] = byte((-0.1246 * r + 1.1329 * g - 0.0083 * b) * gain)
                    out[p + 2] = byte((-0.0182 * r - 0.1006 * g + 1.1187 * b) * gain)
                } }
            }
        }
    }

    static func decoded(_ image: [UInt8], gain: Float) -> [Float] {
        let white = shoulderWhite * shoulderWhite
        let light = (0...255).map { byte -> Float in
            let s = Float(byte) / 255
            let y = min(s <= 0.04045 ? s / 12.92 : powf((s + 0.055) / 1.055, 2.4), 0.999)
            return white / 2 * (-(1 - y) + ((1 - y) * (1 - y) + 4 * y / white).squareRoot()) / gain
        }
        return made(image.count) { out in
            image.withUnsafeBufferPointer { image in
                nonisolated(unsafe) let image = image, out = out
                inBands(image.count / 3, each: 3) { for i in $0 {
                    let p = i * 3, r = light[Int(image[p])], g = light[Int(image[p + 1])], b = light[Int(image[p + 2])]
                    out[p] = 0.6274 * r + 0.3293 * g + 0.0433 * b
                    out[p + 1] = 0.0691 * r + 0.9195 * g + 0.0114 * b
                    out[p + 2] = 0.0164 * r + 0.0880 * g + 0.8956 * b
                } }
            }
        }
    }

    static func resampled(_ mask: [UInt8], width: Int, height: Int, to size: (width: Int, height: Int)) -> [UInt8] {
        let nw = size.width, nh = size.height
        func pairs(_ source: Int, _ target: Int) -> [Int] {
            source >= target ? (0..<source).map { min(target - 1, $0 * target / source) } : (0..<target).map { min(source - 1, $0 * source / target) }
        }
        let across = pairs(width, nw), down = pairs(height, nh)
        var rows = [UInt8](repeating: 0, count: nw * height)
        for y in 0..<height {
            if width >= nw {
                for x in 0..<width where mask[y * width + x] >= 128 { rows[y * nw + across[x]] = 255 }
            } else {
                for x in 0..<nw where mask[y * width + across[x]] >= 128 { rows[y * nw + x] = 255 }
            }
        }
        var out = [UInt8](repeating: 0, count: nw * nh)
        if height >= nh {
            for y in 0..<height { for x in 0..<nw where rows[y * nw + x] != 0 { out[down[y] * nw + x] = 255 } }
        } else {
            for y in 0..<nh { for x in 0..<nw where rows[down[y] * nw + x] != 0 { out[y * nw + x] = 255 } }
        }
        return out
    }

    static func grown(_ mask: [UInt8], width: Int, height: Int, by reach: Int) -> [UInt8] {
        guard reach > 0 else { return mask.map { $0 >= 128 ? 255 : 0 } }
        var rows = [UInt8](repeating: 0, count: mask.count), out = rows
        mask.withUnsafeBufferPointer { mask in
            rows.withUnsafeMutableBufferPointer { rows in
                nonisolated(unsafe) let mask = mask, rows = UnsafeMutableBufferPointer(rebasing: rows[...])
                inBands(height, each: width) { for y in $0 {
                    var away = reach + 1
                    for x in 0..<width {
                        away = mask[y * width + x] >= 128 ? 0 : min(away + 1, reach + 1)
                        if away <= reach { rows[y * width + x] = 255 }
                    }
                    away = reach + 1
                    for x in stride(from: width - 1, through: 0, by: -1) {
                        away = mask[y * width + x] >= 128 ? 0 : min(away + 1, reach + 1)
                        if away <= reach { rows[y * width + x] = 255 }
                    }
                } }
                out.withUnsafeMutableBufferPointer { out in
                    nonisolated(unsafe) let out = UnsafeMutableBufferPointer(rebasing: out[...])
                    let limit = Int32(reach + 1)
                    inBands(width, each: height) { columns in
                        withUnsafeTemporaryAllocation(of: Int32.self, capacity: columns.count) { away in
                            func pass(_ y: Int) {
                                let from = rows.baseAddress! + y * width + columns.lowerBound, to = out.baseAddress! + y * width + columns.lowerBound
                                for x in 0..<columns.count {
                                    let near = from[x] != 0 ? 0 : min(away[x] &+ 1, limit)
                                    away[x] = near
                                    to[x] |= near < limit ? 255 : 0
                                }
                            }
                            away.initialize(repeating: limit)
                            for y in 0..<height { pass(y) }
                            away.update(repeating: limit)
                            for y in stride(from: height - 1, through: 0, by: -1) { pass(y) }
                        }
                    }
                }
            }
        }
        return out
    }

    static func shrunk(_ mask: [UInt8], width: Int, height: Int, by reach: Int) -> [UInt8] {
        grown(mask.map { $0 >= 128 ? 0 : 255 }, width: width, height: height, by: reach).map { $0 != 0 ? 0 : 255 }
    }
}
