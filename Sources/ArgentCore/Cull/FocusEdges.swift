import Accelerate
import CoreGraphics

/// Brightness in rows from the top, as the file encodes it: 0 to 255.
protocol FocusPlane {
    var width: Int { get }
    var height: Int { get }
    func values(rows: Range<Int>) -> [Float]
}

extension FocusPlane {
    /// At half the size, each value the mean of four.
    func halved() -> FocusMeasure.Plane? {
        let halfWidth = width / 2, halfHeight = height / 2
        guard halfWidth >= 16, halfHeight >= 16 else { return nil }
        var quarter: Float = 0.25
        let n = vDSP_Length(halfWidth)
        let half = [Float](unsafeUninitializedCapacity: halfWidth * halfHeight) { out, count in
            for first in stride(from: 0, to: halfHeight, by: 64) {
                let rows = first..<min(first + 64, halfHeight)
                values(rows: (2 * rows.lowerBound)..<(2 * rows.upperBound)).withUnsafeBufferPointer { source in
                    for row in rows {
                        let upper = source.baseAddress! + 2 * (row - first) * width, lower = upper + width
                        let target = out.baseAddress! + row * halfWidth
                        vDSP_vadd(upper, 2, upper + 1, 2, target, 1, n)
                        vDSP_vadd(target, 1, lower, 2, target, 1, n)
                        vDSP_vadd(target, 1, lower + 1, 2, target, 1, n)
                        vDSP_vsmul(target, 1, &quarter, target, 1, n)
                    }
                }
            }
            count = halfWidth * halfHeight
        }
        return FocusMeasure.Plane(width: halfWidth, height: halfHeight, values: half)
    }
}

extension FocusMeasure {
    /// The picture's brightness as the file encodes it, one byte a pixel, upper row first.
    struct Luma: FocusPlane {
        let width: Int
        let height: Int
        let bytes: [UInt8]

        init(width: Int, height: Int, bytes: [UInt8]) {
            precondition(bytes.count == width * height)
            self.width = width
            self.height = height
            self.bytes = bytes
        }

        init?(_ image: CGImage) {
            let width = image.width, height = image.height
            let layout = CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)
            let space = image.colorSpace.flatMap { $0.model == .rgb ? $0 : nil } ?? CGColorSpace(name: CGColorSpace.sRGB)!
            guard width > 0, height > 0,
                  let format = vImage_CGImageFormat(bitsPerComponent: 8, bitsPerPixel: 32, colorSpace: space, bitmapInfo: layout)
            else { return nil }
            var filled = true
            bytes = [UInt8](unsafeUninitializedCapacity: width * height) { out, count in
                // In strips, so that a full-size picture is not held twice in colour.
                for top in stride(from: 0, to: height, by: 512) where filled {
                    let strip = CGRect(x: 0, y: top, width: width, height: min(512, height - top))
                    guard let part = image.cropping(to: strip), var pixels = try? vImage_Buffer(cgImage: part, format: format)
                    else { filled = false; break }
                    defer { pixels.free() }
                    var gray = vImage_Buffer(data: out.baseAddress! + top * width, height: vImagePixelCount(part.height),
                                             width: vImagePixelCount(width), rowBytes: width)
                    let weights: [Int16] = [0, 77, 150, 29]
                    filled = vImageMatrixMultiply_ARGB8888ToPlanar8(&pixels, &gray, weights, 256, nil, 128,
                                                                    vImage_Flags(kvImageDoNotTile)) == kvImageNoError
                }
                count = filled ? width * height : 0
            }
            guard filled else { return nil }
            self.width = width
            self.height = height
        }

        func values(rows: Range<Int>) -> [Float] {
            let count = rows.count * width
            return [Float](unsafeUninitializedCapacity: count) { out, filled in
                bytes.withUnsafeBufferPointer {
                    vDSP_vfltu8($0.baseAddress! + rows.lowerBound * width, 1, out.baseAddress!, 1, vDSP_Length(count))
                }
                filled = count
            }
        }
    }

    struct Plane: FocusPlane {
        let width: Int
        let height: Int
        let values: [Float]

        func values(rows: Range<Int>) -> [Float] {
            Array(values[(rows.lowerBound * width)..<(rows.upperBound * width)])
        }
    }

    /// The picture cut into tiles of about 128 of its pixels, the same parts of it at every level.
    struct Grid {
        let columns: Int
        let rows: Int

        init(width: Int, height: Int) {
            columns = max(1, Int((Double(width) / Double(tile)).rounded()))
            rows = max(1, Int((Double(height) / Double(tile)).rounded()))
        }

        var tiles: Int { columns * rows }

        /// The parts are as many tiles each way as fit, up to `partTiles`, and start at every tile they can.
        private var across: Int { min(partTiles, columns) }
        private var down: Int { min(partTiles, rows) }
        private var starts: Int { columns - across + 1 }
        var parts: Int { starts * (rows - down + 1) }

        func tiles(of part: Int, around spare: Int = 0) -> (columns: Range<Int>, rows: Range<Int>) {
            let column = part % starts, row = part / starts
            return (max(0, column - spare)..<min(columns, column + across + spare), max(0, row - spare)..<min(rows, row + down + spare))
        }

        func part(_ index: Int) -> CGRect {
            let (across, down) = tiles(of: index)
            return CGRect(x: Double(across.lowerBound) / Double(columns), y: Double(down.lowerBound) / Double(rows),
                          width: Double(across.count) / Double(columns), height: Double(down.count) / Double(rows))
        }
    }

    struct Edge {
        let direction: UInt8
        let ratio: Float
        let contrast: Float
    }

    /// The edges of one level, by tile and direction, counted by how much of their slope another blur leaves.
    struct EdgeTable {
        static let lowest: Float = 0.4
        static let step: Float = 0.01
        static let bins = 60
        static let leastEdges = 60

        let grid: Grid
        var counts: [Float]

        init(_ grid: Grid) {
            self.grid = grid
            counts = [Float](repeating: 0, count: grid.tiles * directions * Self.bins)
        }

        mutating func add(_ edge: Edge, tile: Int) {
            let bin = min(Self.bins - 1, max(0, Int((edge.ratio - Self.lowest) / Self.step)))
            counts[(tile * directions + Int(edge.direction)) * Self.bins + bin] += 1
        }

        /// The median of the edges in the most blurred direction, where edges in two directions at right angles can say.
        func ratio(columns: Range<Int>, rows: Range<Int>) -> Double? {
            let length = directions * Self.bins
            var sum = [Float](repeating: 0, count: length)
            counts.withUnsafeBufferPointer { counts in
                for row in rows {
                    for column in columns {
                        vDSP_vadd(sum, 1, counts.baseAddress! + (row * grid.columns + column) * length, 1, &sum, 1, vDSP_Length(length))
                    }
                }
            }
            let medians = (0..<directions).map { median(sum[($0 * Self.bins)..<(($0 + 1) * Self.bins)]) }
            guard (medians[0] != nil && medians[2] != nil) || (medians[1] != nil && medians[3] != nil) else { return nil }
            return medians.compactMap(\.self).max()
        }

        private func median(_ bins: ArraySlice<Float>) -> Double? {
            let total = vDSP.sum(bins)
            guard total >= Float(Self.leastEdges) else { return nil }
            var below: Float = 0
            for (index, count) in bins.enumerated() {
                if below + count >= total / 2 {
                    return Double(Self.lowest + (Float(index) + (total / 2 - below) / count) * Self.step)
                }
                below += count
            }
            return nil
        }
    }

    /// One level's edges, found a row of tiles at a time so that a full-size picture needs only that much again in memory.
    struct Pass {
        private static let leastContrast: Float = 8
        private static let noiseContrast: Float = 24
        /// The widest edge a level reads, in its own pixels, and how far to its foot.
        private static let widest: Float = 3.5
        private static let rootTwoPi = (2 * Float.pi).squareRoot()
        private static let margin = 16
        private static let reach = 5

        let grid: Grid
        private(set) var noise: Float = 0
        private var found: [[Edge]]

        init(_ plane: any FocusPlane, grid: Grid) {
            self.grid = grid
            found = [[Edge]](repeating: [], count: grid.tiles)
            var activity: [Float] = []
            activity.reserveCapacity(grid.tiles)
            for row in 0..<grid.rows { scan(row, of: plane, activity: &activity) }
            // The quietest tiles show the noise. The median of a squared slope with noise alone is 1.386 variances.
            noise = (FocusMeasure.value(at: 0.05, of: &activity) / 1.386).squareRoot()
        }

        /// The strong edges of each tile, well over the noise.
        func table(noise: Float) -> EdgeTable {
            var table = EdgeTable(grid)
            let least = max(Self.leastContrast, Self.noiseContrast * noise)
            for (tile, edges) in found.enumerated() where !edges.isEmpty {
                let clear = edges.filter { $0.contrast >= least }
                guard !clear.isEmpty else { continue }
                var contrasts = clear.map(\.contrast)
                let strong = FocusMeasure.value(at: 0.9, of: &contrasts) / 2
                for edge in clear where edge.contrast >= strong { table.add(edge, tile: tile) }
            }
            return table
        }

        private mutating func scan(_ row: Int, of plane: any FocusPlane, activity: inout [Float]) {
            let width = plane.width
            let top = row * plane.height / grid.rows, bottom = (row + 1) * plane.height / grid.rows
            let first = max(0, top - Self.margin), last = min(plane.height, bottom + Self.margin)
            let height = last - first
            let source = plane.values(rows: first..<last)
            let fine = convolved(source, width: width, height: height, kernel: FocusMeasure.finerKernel)
            let coarse = convolved(fine, width: width, height: height, kernel: FocusMeasure.coarserKernel)
            let slopes = squaredSlopes(of: fine, width: width, height: height)
            for column in 0..<grid.columns {
                let columns = (column * width / grid.columns)..<((column + 1) * width / grid.columns)
                activity.append(typical(slopes, width: width, columns: columns, rows: max(1, top - first)..<min(height - 1, bottom - first)))
            }
            findEdges(source: source, fine: fine, coarse: coarse, slopes: slopes, width: width,
                      rows: max(Self.margin / 2, top - first)..<min(height - Self.margin / 2, bottom - first), tileRow: row)
        }

        private func convolved(_ values: [Float], width: Int, height: Int, kernel: [Float]) -> [Float] {
            [Float](unsafeUninitializedCapacity: values.count) { out, count in
                values.withUnsafeBufferPointer { values in
                    let rows = vImagePixelCount(height), columns = vImagePixelCount(width)
                    var source = vImage_Buffer(data: UnsafeMutableRawPointer(mutating: values.baseAddress!), height: rows,
                                               width: columns, rowBytes: width * 4)
                    var target = vImage_Buffer(data: out.baseAddress!, height: rows, width: columns, rowBytes: width * 4)
                    vImageSepConvolve_PlanarF(&source, &target, nil, 0, 0, kernel, UInt32(kernel.count), kernel, UInt32(kernel.count),
                                              0, 0, vImage_Flags(kvImageEdgeExtend | kvImageDoNotTile))
                }
                count = values.count
            }
        }

        private func squaredSlopes(of values: [Float], width: Int, height: Int) -> [Float] {
            var slopes = [Float](repeating: 0, count: values.count)
            var across = [Float](repeating: 0, count: width), down = across
            var quarter: Float = 0.25
            let n = vDSP_Length(width - 2)
            values.withUnsafeBufferPointer { values in
                slopes.withUnsafeMutableBufferPointer { slopes in
                    for row in 1..<(height - 1) {
                        let line = values.baseAddress! + row * width + 1, target = slopes.baseAddress! + row * width + 1
                        vDSP_vsub(line - 1, 1, line + 1, 1, &across, 1, n)
                        vDSP_vsub(line - width, 1, line + width, 1, &down, 1, n)
                        vDSP_vsq(across, 1, target, 1, n)
                        vDSP_vma(down, 1, down, 1, target, 1, target, 1, n)
                        vDSP_vsmul(target, 1, &quarter, target, 1, n)
                    }
                }
            }
            return slopes
        }

        private func typical(_ slopes: [Float], width: Int, columns: Range<Int>, rows: Range<Int>) -> Float {
            let step = max(1, columns.count / 24)
            var sample: [Float] = []
            sample.reserveCapacity(1024)
            for row in stride(from: rows.lowerBound, to: rows.upperBound, by: step) {
                for column in stride(from: columns.lowerBound, to: columns.upperBound, by: step) {
                    sample.append(slopes[row * width + column])
                }
            }
            return sample.isEmpty ? 0 : FocusMeasure.value(at: 0.5, of: &sample)
        }

        private mutating func findEdges(source: [Float], fine: [Float], coarse: [Float], slopes: [Float], width: Int,
                                        rows: Range<Int>, tileRow: Int) {
            // Below this no edge narrow enough for the level has the least contrast; a wider one is for a coarser level.
            let leastSlope = Self.leastContrast / (Self.rootTwoPi * Self.widest), leastSquare = leastSlope * leastSlope
            let finer = Float(FocusMeasure.finerVariance), coarser = Float(FocusMeasure.coarserVariance)
            let edge = Self.margin / 2, steps = [1, width + 1, width, width - 1]
            source.withUnsafeBufferPointer { source in fine.withUnsafeBufferPointer { fine in
            coarse.withUnsafeBufferPointer { coarse in slopes.withUnsafeBufferPointer { slopes in
                for row in rows {
                    // Every other pixel, staggered so that no straight edge falls between those read.
                    var column = edge + (row >> 1) & 1
                    let line = slopes.baseAddress! + row * width
                    while column < width - edge {
                        let square = line[column]
                        guard square > leastSquare else { column += 2; continue }
                        defer { column += 2 }
                        let i = row * width + column
                        let x = 0.5 * (fine[i + 1] - fine[i - 1]), y = 0.5 * (fine[i + width] - fine[i - width])
                        let direction = abs(x) > 2.414 * abs(y) ? 0 : abs(y) > 2.414 * abs(x) ? 2 : x * y > 0 ? 1 : 3
                        let step = steps[direction]
                        guard slopes[i + step] <= square, slopes[i - step] < square else { continue }
                        let reach = direction & 1 == 0 ? Self.reach : Self.reach - 1
                        let contrast = abs(fine[i + reach * step] - fine[i - reach * step])
                        guard contrast >= Self.leastContrast else { continue }
                        // A clipped light has a hard rim however soft the picture is.
                        guard max(source[i + (reach - 1) * step], source[i - (reach - 1) * step]) < 250 else { continue }
                        let ratio = (0.5 * (coarse[i + 1] - coarse[i - 1]) * x + 0.5 * (coarse[i + width] - coarse[i - width]) * y) / square
                        guard ratio >= EdgeTable.lowest else { continue }
                        // On a lone step the width that the second blur tells is the one its height and slope tell.
                        let kept = min(ratio, 0.999) * min(ratio, 0.999)
                        let told = max(finer, (kept * coarser - finer) / (1 - kept) + finer).squareRoot()
                        guard abs(told - contrast / (Self.rootTwoPi * square.squareRoot())) <= 0.2 * told else { continue }
                        found[tileRow * grid.columns + min(grid.columns - 1, column * grid.columns / width)]
                            .append(Edge(direction: UInt8(direction), ratio: ratio, contrast: contrast))
                    }
                }
            } } } }
        }
    }
}
