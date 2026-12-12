import Foundation

/// A coarse picture of the decode Auto measured, built from the same analysis grid as its
/// `ExposureAnalysis` (`ExposureAnalyzer.measure`): for telling whether nearby frames of a roll
/// show the same subject in the same light, and for rendering the regions they share through the
/// print (docs/auto-exposure-consistency-plan.md, steps 1 to 3).
///
/// It has `longSide` cells on its long side and the grid's aspect on its short side, rounded to
/// the nearest cell and one at least; a grid with no more than `longSide` cells on its long side is
/// kept cell for cell. Rows run from the picture's bottom, as the grid's do, and an upright portrait
/// decode gives a portrait descriptor. Each cell holds the block of grid cells `gridSpan` gives on
/// each axis, so every grid cell is in exactly one descriptor cell and each descriptor cell holds
/// one at least; each grid cell counts once, whatever its pixels.
public struct SequenceDescriptor: Sendable, Equatable {
    /// Changes when what a descriptor holds changes, so a cache knows its value is stale.
    /// 2026-10-22-1: the first.
    public static let version = "2026-11-25-1"
    /// The cells on the descriptor's long side.
    public static let longSide = 64

    /// The descriptor's size in cells.
    public var width: Int
    public var height: Int
    /// Each cell's mean light over all its pixels, clipped ones too, as the renderer sees them:
    /// linear red, green and blue in the working space, interleaved, row by row. It is the mean of
    /// the grid's `all`, so with the decoder's lift of dark noise taken out where the analysis takes
    /// it out (`DecodedNoise`).
    public var rgb: [Float]
    /// The share of each cell's pixels that are not clipped: the mean of the grid's `unclipped`.
    public var unclipped: [Float]
    /// Each cell's texture: the standard deviation of the log2 luminance of the grid cells it holds,
    /// each floored at `ExposureAnalyzer.floorStops` as the level is. Zero on a flat cell, and the
    /// same a stop brighter or darker while the light stays over the floor.
    public var detail: [Float]
    /// Calibrated only for supported decoders and RAW modes.
    public var noise: DecodedNoise?

    /// The descriptor of an analysis grid.
    public init(grid: ExposureAnalyzer.Grid, noise: DecodedNoise? = nil) {
        self.init(grid: grid, noise: noise, stops: ExposureAnalyzer.luminanceStops(grid))
    }

    /// The descriptor of an analysis grid whose cells' floored log2 luminance, `stops`, the caller has
    /// already taken (`ExposureAnalyzer.luminanceStops`).
    init(grid: ExposureAnalyzer.Grid, noise: DecodedNoise?, stops: [Float]) {
        self.noise = noise
        let gridWidth = grid.width, gridHeight = grid.height
        if gridWidth < 1 || gridHeight < 1 {
            (width, height) = (0, 0)
        } else if max(gridWidth, gridHeight) <= Self.longSide {
            (width, height) = (gridWidth, gridHeight)
        } else {
            // The short side, rounded half up in integers.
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

    /// The means of RGB and unclipped share, and the spread of the stops. The fourth lane lets
    /// the share use the same adds and division as the light, each in the grid's original order.
    @inline(__always)
    private static func block(rows: Range<Int>, columns: Range<Int>, stride: Int, all: UnsafePointer<SIMD3<Float>>,
                              unclipped: UnsafePointer<Float>, stops: UnsafePointer<Float>) -> (SIMD4<Float>, Float) {
        // Measure offsets from the first cell so a flat block's spread is exactly zero.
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

        // A 240-cell grid gives blocks three or four columns wide. The analyzer's long side
        // can reach 479 cells, or eight per block. Constant widths let both loops unroll
        // without regrouping the sums. Rounding on a narrow portrait can give wider blocks.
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

    /// The grid columns or rows that descriptor column or row `index` of `count` holds over a grid
    /// of `gridCount`: from `index * gridCount / count` up to `(index + 1) * gridCount / count`, in
    /// integer division. Over `index` from 0 to `count - 1` these cover the grid's cells once each,
    /// and none is empty while `count` is no more than `gridCount`.
    public static func gridSpan(_ index: Int, of count: Int, over gridCount: Int) -> Range<Int> {
        index * gridCount / count..<(index + 1) * gridCount / count
    }
}
