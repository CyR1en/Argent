import Foundation

public struct SequenceDescriptor: Sendable, Equatable {
    public static let version = "2026-11-25-1"
    public static let longSide = 64

    public var width: Int
    public var height: Int
    public var rgb: [Float]
    public var unclipped: [Float]
    public var detail: [Float]
    public var noise: DecodedNoise?

    public init(grid: ExposureAnalyzer.Grid, noise: DecodedNoise? = nil) {
        self.init(grid: grid, noise: noise, stops: ExposureAnalyzer.luminanceStops(grid))
    }

    init(grid: ExposureAnalyzer.Grid, noise: DecodedNoise?, stops: [Float]) {
        self.noise = noise
        let gridWidth = grid.width, gridHeight = grid.height
        if gridWidth < 1 || gridHeight < 1 {
            (width, height) = (0, 0)
        } else if max(gridWidth, gridHeight) <= Self.longSide {
            (width, height) = (gridWidth, gridHeight)
        } else {
            let long = max(gridWidth, gridHeight), short = min(gridWidth, gridHeight)
            let side = max(1, (2 * Self.longSide * short + long) / (2 * long))
            (width, height) = gridWidth >= gridHeight ? (Self.longSide, side) : (side, Self.longSide)
        }
        let width = self.width, height = self.height
        let count = width * height
        guard count > 0 else {
            rgb = []; unclipped = []; detail = []
            return
        }
        let cells = gridWidth * gridHeight
        precondition(grid.all.count >= cells && grid.unclipped.count >= cells && stops.count >= cells,
                     "a grid's cells hold light, a share and a level each")
        var unclippedCells: [Float] = [], detailCells: [Float] = []
        rgb = grid.all.withUnsafeBufferPointer { all in
            grid.unclipped.withUnsafeBufferPointer { gridUnclipped in
                stops.withUnsafeBufferPointer { stops in
                    [Float](unsafeUninitializedCapacity: count * 3) { rgbOut, rgbCount in
                        unclippedCells = [Float](unsafeUninitializedCapacity: count) { unclippedOut, unclippedCount in
                            detailCells = [Float](unsafeUninitializedCapacity: count) { detailOut, detailCount in
                                let all = all.baseAddress!, gridUnclipped = gridUnclipped.baseAddress!, stops = stops.baseAddress!
                                for v in 0..<height {
                                    let rows = Self.gridSpan(v, of: height, over: gridHeight)
                                    for u in 0..<width {
                                        let columns = Self.gridSpan(u, of: width, over: gridWidth)
                                        let (means, detail) = Self.block(rows: rows, columns: columns, stride: gridWidth,
                                                                         all: all, unclipped: gridUnclipped, stops: stops)
                                        let cell = v * width + u
                                        rgbOut[3 * cell] = means.x; rgbOut[3 * cell + 1] = means.y; rgbOut[3 * cell + 2] = means.z
                                        unclippedOut[cell] = means.w
                                        detailOut[cell] = detail
                                    }
                                }
                                detailCount = count
                            }
                            unclippedCount = count
                        }
                        rgbCount = count * 3
                    }
                }
            }
        }
        unclipped = unclippedCells
        detail = detailCells
    }

    @inline(__always)
    private static func block(rows: Range<Int>, columns: Range<Int>, stride: Int, all: UnsafePointer<SIMD3<Float>>,
                              unclipped: UnsafePointer<Float>, stops: UnsafePointer<Float>) -> (SIMD4<Float>, Float) {
        let first = stops[rows.lowerBound * stride + columns.lowerBound]

        @inline(__always)
        func measure(_ width: Int) -> (SIMD4<Float>, Float) {
            let n = Float(width * rows.count)
            var sum = SIMD4<Float>.zero, offset: Float = 0
            for row in rows {
                let base = row * stride + columns.lowerBound
                let light = all + base, share = unclipped + base, levels = stops + base
                for column in 0..<width {
                    sum += SIMD4(light[column], share[column])
                    offset += levels[column] - first
                }
            }
            let mean = offset / n
            var spread: Float = 0
            for row in rows {
                let levels = stops + (row * stride + columns.lowerBound)
                for column in 0..<width {
                    let d = levels[column] - first - mean
                    spread += d * d
                }
            }
            return (sum / n, (spread / n).squareRoot())
        }

        switch columns.count {
        case 1: return measure(1)
        case 2: return measure(2)
        case 3: return measure(3)
        case 4: return measure(4)
        case 5: return measure(5)
        case 6: return measure(6)
        case 7: return measure(7)
        case 8: return measure(8)
        default: return measure(columns.count)
        }
    }

    public static func gridSpan(_ index: Int, of count: Int, over gridCount: Int) -> Range<Int> {
        index * gridCount / count..<(index + 1) * gridCount / count
    }
}
