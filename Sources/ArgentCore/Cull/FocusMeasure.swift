import CoreGraphics
import Foundation

/// How sharp a picture is where it is sharpest.
public struct FocusEstimate: Sendable, Equatable {
    /// The blur there as a radius in the picture's own pixels: the standard deviation of the Gaussian that softens a
    /// clean edge as much. A picture sharp to the pixel measures 0.3 to 0.5.
    public var blur: Double
    /// Where that is, in fractions of the picture from its upper left corner.
    public var region: CGRect

    public init(blur: Double, region: CGRect) {
        self.blur = blur
        self.region = region
    }
}

/// The blur of every part of a picture that has edges enough to judge by.
public struct FocusMap: Sendable {
    let grid: FocusMeasure.Grid
    /// By the upper left tile of each part, row by row.
    let blurs: [Float?]

    /// The sharpest of the parts wanted, or nil where none of them can be judged.
    public func sharpest(where isWanted: (CGRect) -> Bool = { _ in true }) -> FocusEstimate? {
        var best: FocusEstimate?
        for (index, blur) in blurs.enumerated() {
            guard let blur = blur.map(Double.init), blur < best?.blur ?? .infinity else { continue }
            let region = grid.part(index)
            if isWanted(region) { best = FocusEstimate(blur: blur, region: region) }
        }
        return best
    }
}

/// Blurs the picture again by a known amount and compares the slope of each edge before and after. An edge already soft
/// loses little, whatever its contrast and brightness, so the ratio gives its width. Only lone steps count: fine texture
/// and noise lose more than any step can. A part's blur is that of the direction it is most blurred in, so that camera
/// shake, which leaves the edges along it sharp, shows.
public enum FocusMeasure {
    /// Least blur told apart from none.
    public static let sharpest = 0.3

    static let tile = 128
    static let partTiles = 4
    static let levels = 4
    static let directions = 4

    /// Nil where the picture is too small to have parts.
    public static func map(_ image: CGImage) -> FocusMap? {
        Luma(image).flatMap(map)
    }

    static func map(_ luma: Luma) -> FocusMap? {
        guard min(luma.width, luma.height) >= tile else { return nil }
        let grid = Grid(width: luma.width, height: luma.height)
        var plane: any FocusPlane = luma
        var edges: [EdgeTable] = []
        var noise = Float.infinity
        for level in 0..<levels {
            if level > 0 {
                guard let half = plane.halved() else { break }
                plane = half
            }
            let pass = Pass(plane, grid: grid)
            // Averaging pixels never adds noise, so a coarser level that seems noisier has texture in every tile.
            noise = min(noise, pass.noise)
            edges.append(pass.table(noise: noise))
        }
        let blurs = (0..<grid.parts).map { part in
            joined(edges.count) { level in
                // A coarse level has fewer edges in the same part of the picture, so it looks around it.
                let (columns, rows) = grid.tiles(of: part, around: level < 2 ? 0 : partTiles << (level - 2))
                return edges[level].ratio(columns: columns, rows: rows)
            }.map(Float.init)
        }
        return FocusMap(grid: grid, blurs: blurs)
    }

    /// The frame sharper than every other by more than the measure errs, or nil. It compares the blur as a share of the
    /// picture's side, since frames of one scene can differ in pixel size.
    public static func sharpest(of frames: [(blur: Double, side: Double)]) -> Int? {
        let shares = frames.map { $0.blur / $0.side }
        guard let best = shares.indices.min(by: { shares[$0] < shares[$1] }) else { return nil }
        let isClear = shares.indices.allSatisfy { other in
            let error = max(leastError / min(frames[best].side, frames[other].side), shareOfError * shares[other])
            return other == best || shares[other] - shares[best] > error
        }
        return isClear ? best : nil
    }

    /// The same scene shot again reads within a tenth of a pixel; two stops of exposure or ISO 12,800 move it by up to a tenth.
    private static let leastError = 0.15
    private static let shareOfError = 0.15

    /// Each level reads best the blurs of about one to two of its own pixels: a finer one is misled by noise there, and a
    /// coarser one cannot see less.
    private static func joined(_ levels: Int, ratio: (Int) -> Double?) -> Double? {
        var result: Double?
        for level in 0..<levels {
            let pixel = Double(1 << level)
            if let result, result < pixel / 4 { break }
            guard let ratio = ratio(level) else { continue }
            let blur = blur(ratio: ratio, sharpening: sharpening / (pixel * pixel)) * pixel
            if let finer = result {
                result = finer + (blur - finer) * min(max(blur / pixel - 0.75, 0) / 0.5, 1)
            } else if level == 0 || blur >= pixel {
                // Without a finer level, less than a pixel here says only that the blur is no greater.
                result = blur
            }
        }
        return result.map { max(sharpest, $0) }
    }

    static let finer: Float = 1
    static let coarser: Float = 2
    static let finerKernel = kernel(finer)
    static let coarserKernel = kernel((coarser * coarser - finer * finer).squareRoot())
    /// The blur behind each slope: the Gaussian's, and the central difference's own third of a pixel squared.
    static let finerVariance = variance(of: finerKernel) + 1.0 / 3
    static let coarserVariance = finerVariance + variance(of: coarserKernel)
    /// What a camera's sharpening takes off the edges of its JPEG, in square pixels. With it a blur of one pixel reads
    /// right to a fifth of a pixel, sharpened or not.
    private static let sharpening = 0.3

    static func blur(ratio: Double, sharpening: Double) -> Double {
        let square = min(ratio, 0.999) * min(ratio, 0.999)
        return max(0, (square * coarserVariance - finerVariance + sharpening) / (1 - square)).squareRoot()
    }

    private static func kernel(_ sigma: Float) -> [Float] {
        let radius = Int((3 * sigma).rounded(.up))
        let weights = (-radius...radius).map { exp(-Float($0 * $0) / (2 * sigma * sigma)) }
        let total = weights.reduce(0, +)
        return weights.map { $0 / total }
    }

    private static func variance(of kernel: [Float]) -> Double {
        let middle = kernel.count / 2
        return kernel.enumerated().reduce(0) { $0 + Double($1.element) * Double(($1.offset - middle) * ($1.offset - middle)) }
    }

    /// The value a fraction of the way up the sorted values, which are left in another order.
    static func value(at fraction: Double, of values: inout [Float]) -> Float {
        let index = Int(fraction * Double(values.count - 1))
        return values.withUnsafeMutableBufferPointer { SensorNoise.select($0, index) }
    }
}
