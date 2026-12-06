import CoreGraphics
import Foundation
import simd

/// `GeometrySettings` resolved for one frame size: the output's size and the homographies `GeometryStage` samples through.
///
/// The solver works in *centred isotropic* coordinates. A source of `W × H` pixels with long side `L` covers
/// `[-w/2, w/2] × [-h/2, h/2]`, `w = W/L`, `h = H/L`, +u right and +v down; the oriented canvas likewise covers
/// `[-w_o/2, w_o/2] × [-h_o/2, h_o/2]`. The forward map is `M = R(straighten) · H_warp · O` (`GeometrySolver.transform`).
///
/// Metal texture coordinates are continuous, `[0, width] × [0, height]`, with texel `(column, row)` centred at
/// `(column + 0.5, row + 0.5)`. A frame texture holds the picture's bottom row in row 0 (`MaskSpace.textureRow`), so a texture
/// `y` is `height - yTop`; the homographies take that flip in, and shaders need not know of it.
public struct ResolvedGeometry: Sendable, Equatable {
    public let sourceWidth: Int
    public let sourceHeight: Int
    /// The oriented canvas, `W_o × H_o`: the source's size, its sides swapped by an odd number of quarter turns.
    public let canvasWidth: Int
    public let canvasHeight: Int
    public let outputWidth: Int
    public let outputHeight: Int
    /// The output's top-left corner on the canvas, in whole canvas pixels: one output pixel is one canvas pixel.
    public let cropOriginX: Int
    public let cropOriginY: Int
    /// Whether the output is the source, pixel for pixel: `GeometryStage` hands its input back.
    public let isIdentity: Bool
    /// Whether every output pixel is one source pixel, or black outside it: a crop, quarter turns and flips.
    public let isExactPixelMap: Bool
    /// Output texture coordinates to source texture coordinates (texel centres at +0.5).
    public let inverseHomography: simd_float3x3
    /// Source texture coordinates to output texture coordinates.
    public let forwardHomography: simd_float3x3
    /// The source's four corners (its top left, top right, bottom right and bottom left, as decoded) on the oriented canvas,
    /// normalized to `[0, 1]` from its top left: where the turned and warped picture lands, for the crop's bounds.
    public let orientedQuadInCanvas: [SIMD2<Float>]

    /// Source centred coordinates to canvas centred coordinates, and back.
    let transform: simd_double3x3
    let inverseTransform: simd_double3x3
    private let orientationMatrix: simd_double3x3
    /// Output texture coordinates to source texture coordinates, at full precision.
    let inverseTexture: simd_double3x3
    /// The integer map an exact pixel map copies through.
    let pixelMap: PixelMap?

    /// `source = (m00·x + m01·y + ox, m10·x + m11·y + oy)` on texel indices.
    struct PixelMap: Sendable, Equatable {
        var m00: Int32, m01: Int32, m10: Int32, m11: Int32, ox: Int32, oy: Int32
    }

    /// Per-edge and per-source-side distances (in source pixels) by which a crop extends past coverage.
    public struct CropEdgeOverflow: Sendable, Equatable {
        /// Maximum overflow past each source boundary: `(minX, maxX, minY, maxY)`.
        public let sourceSides: SIMD4<Double>
        /// Maximum overflow along each crop edge: `(left, right, top, bottom)`.
        public let cropEdges: SIMD4<Double>

        public static let zero = CropEdgeOverflow(sourceSides: .zero, cropEdges: .zero)
        public static let infinite = CropEdgeOverflow(sourceSides: SIMD4(repeating: .infinity),
                                                      cropEdges: SIMD4(repeating: .infinity))

        public var maximum: Double {
            max(max(sourceSides.x, sourceSides.y), max(sourceSides.z, sourceSides.w))
        }

        public var isCovered: Bool { maximum == 0 }
    }

    /// Combined geometric and rounded-pixel sampling coverage of a crop against the warped source.
    public struct CropCoverage: Sendable, Equatable {
        /// Unrounded normalized crop corners against `[0, W] × [0, H]`.
        public let geometric: CropEdgeOverflow
        /// Rounded output pixel sampling taps matching `geometry_warp` against full source coverage.
        public let sampling: CropEdgeOverflow

        public var isCovered: Bool { geometric.isCovered && sampling.isCovered }
        public var maximum: Double { max(geometric.maximum, sampling.maximum) }
    }

    /// `applyCrop: false` resolves the whole warped canvas, for the Crop tab, which shows what lies outside the crop.
    /// `snapConstrainedToCoverage: true` nudges a geometrically inside constrained crop inward by whole pixels when a reduced
    /// render grid would otherwise round an outer edge past full source coverage.
    public init(_ settings: GeometrySettings, sourceWidth: Int, sourceHeight: Int,
                applyCrop: Bool = true, snapConstrainedToCoverage: Bool = false) throws {
        guard sourceWidth > 0, sourceHeight > 0 else { throw ManualDevelopmentError.invalidGeometry("A frame has a size.") }
        self.sourceWidth = sourceWidth
        self.sourceHeight = sourceHeight
        let swaps = settings.orientation.swapsAxes
        canvasWidth = swaps ? sourceHeight : sourceWidth
        canvasHeight = swaps ? sourceWidth : sourceHeight
        let W = Double(sourceWidth), H = Double(sourceHeight), L = max(W, H)
        let Wo = Double(canvasWidth), Ho = Double(canvasHeight)
        let w = W / L, h = H / L, wo = Wo / L, ho = Ho / L

        let o = settings.orientation.linear
        orientationMatrix = simd_double3x3(rows: [SIMD3(Double(o.xx), Double(o.xy), 0),
                                                  SIMD3(Double(o.yx), Double(o.yy), 0), SIMD3(0, 0, 1)])
        let M = try GeometrySolver.transform(settings, sourceExtent: SIMD2(w, h), canvasExtent: SIMD2(wo, ho), orientation: orientationMatrix)
        transform = M
        inverseTransform = M.inverse

        if applyCrop {
            let crop = settings.crop
            let minW = min(16, canvasWidth), minH = min(16, canvasHeight)
            var outW = min(canvasWidth, max(minW, Int((Wo * Double(crop.width)).rounded())))
            var outH = min(canvasHeight, max(minH, Int((Ho * Double(crop.height)).rounded())))
            var ox = min(max(Int((Wo * Double(crop.x)).rounded()), 0), max(0, canvasWidth - outW))
            var oy = min(max(Int((Ho * Double(crop.y)).rounded()), 0), max(0, canvasHeight - outH))
            if snapConstrainedToCoverage, settings.constrainToImage, !settings.isExactPixelMap {
                let geometric = Self.geometricOverflow(crop, sourceWidth: sourceWidth, sourceHeight: sourceHeight,
                                                       canvasWidth: canvasWidth, canvasHeight: canvasHeight,
                                                       inverseTransform: inverseTransform)
                // Allow a small geometric margin (<= 2 source px) for aspect-ratio rounding of downscaled preview dimensions.
                if geometric.maximum <= 2.0 {
                    (ox, oy, outW, outH) = Self.snappedBoxToCoverage(
                        x0: ox, y0: oy, x1: ox + outW, y1: oy + outH, minW: minW, minH: minH,
                        sourceWidth: sourceWidth, sourceHeight: sourceHeight,
                        canvasWidth: canvasWidth, canvasHeight: canvasHeight,
                        inverseTransform: inverseTransform
                    )
                }
            }
            outputWidth = outW
            outputHeight = outH
            cropOriginX = ox
            cropOriginY = oy
        } else {
            outputWidth = canvasWidth
            outputHeight = canvasHeight
            cropOriginX = 0
            cropOriginY = 0
        }

        // The horizon may not reach a constrained cropped output: every output corner comes from in front of the virtual camera.
        // The whole uncropped canvas on the Crop tab, or an unconstrained crop, may extend past it; the stage paints beyond black.
        let x0 = Double(cropOriginX), y0 = Double(cropOriginY), x1 = x0 + Double(outputWidth), y1 = y0 + Double(outputHeight)
        for (x, y) in (applyCrop && settings.constrainToImage) ? [(x0, y0), (x1, y0), (x1, y1), (x0, y1)] : [] {
            let p = inverseTransform * SIMD3((x - Wo / 2) / L, (y - Ho / 2) / L, 1)
            guard p.z > GeometrySolver.minimumDepth, p.x.isFinite, p.y.isFinite else {
                throw ManualDevelopmentError.invalidGeometry("The warp folds the picture over its horizon; ease it off.")
            }
        }

        // Texture coordinates to centred coordinates, each side's rows counted from its bottom.
        let sourceFrame = simd_double3x3(rows: [SIMD3(1 / L, 0, -W / (2 * L)), SIMD3(0, -1 / L, H / (2 * L)), SIMD3(0, 0, 1)])
        let outputFrame = simd_double3x3(rows: [SIMD3(1 / L, 0, (x0 - Wo / 2) / L),
                                                SIMD3(0, -1 / L, (y0 + Double(outputHeight) - Ho / 2) / L), SIMD3(0, 0, 1)])
        let inverseTex = sourceFrame.inverse * inverseTransform * outputFrame
        let forwardTex = outputFrame.inverse * M * sourceFrame
        inverseTexture = inverseTex
        inverseHomography = GeometrySolver.float(inverseTex)
        forwardHomography = GeometrySolver.float(forwardTex)

        orientedQuadInCanvas = [SIMD2(-w / 2, -h / 2), SIMD2(w / 2, -h / 2), SIMD2(w / 2, h / 2), SIMD2(-w / 2, h / 2)].map { corner in
            let p = M * SIMD3(corner.x, corner.y, 1)
            return SIMD2(Float(p.x / p.z / wo + 0.5), Float(p.y / p.z / ho + 0.5))
        }

        pixelMap = settings.isExactPixelMap ? GeometrySolver.pixelMap(inverseTex) : nil
        isExactPixelMap = pixelMap != nil
        isIdentity = settings.isExactPixelMap && settings.orientation == .identity
            && outputWidth == sourceWidth && outputHeight == sourceHeight && cropOriginX == 0 && cropOriginY == 0
    }

    private var longSide: Double { Double(max(sourceWidth, sourceHeight)) }

    /// Maps a point from the pre-warp oriented canvas to the warped, uncropped canvas, both normalized from the top left.
    public func orientedToCanvas(_ point: MaskPoint) -> MaskPoint? {
        let wo = Double(canvasWidth) / longSide, ho = Double(canvasHeight) / longSide
        let p = SIMD3((Double(point.x) - 0.5) * wo, (Double(point.y) - 0.5) * ho, 1)
        let q = transform * (orientationMatrix.transpose * p)
        guard q.z > GeometrySolver.minimumDepth, q.allFinite else { return nil }
        return MaskPoint(x: Float(q.x / q.z / wo + 0.5), y: Float(q.y / q.z / ho + 0.5))
    }

    /// Maps a point from the warped, uncropped canvas back to the pre-warp oriented canvas.
    public func canvasToOriented(_ point: CGPoint) -> MaskPoint? {
        let wo = Double(canvasWidth) / longSide, ho = Double(canvasHeight) / longSide
        let p = SIMD3((Double(point.x) - 0.5) * wo, (Double(point.y) - 0.5) * ho, 1)
        let r = orientationMatrix * (inverseTransform * p)
        guard r.z > GeometrySolver.minimumDepth, r.allFinite else { return nil }
        return MaskPoint(x: Float(r.x / r.z / wo + 0.5), y: Float(r.y / r.z / ho + 0.5))
    }

    /// Whether `crop` stays inside the warped source boundary and every output texel sampled by `GeometryStage` retains full
    /// coverage (exact texel bounds for exact pixel maps; `[0.5, W - 0.5] × [0.5, H - 0.5]` for resampled warps, evaluating
    /// quarter-pixel taps only at pixels where `geometry_warp` supersamples).
    public func containsCrop(_ crop: GeometrySettings.CropRect) -> Bool {
        cropCoverage(crop).isCovered
    }

    /// Geometric and rounded-pixel sampling coverage for `crop`.
    public func cropCoverage(_ crop: GeometrySettings.CropRect) -> CropCoverage {
        let Wo = Double(canvasWidth), Ho = Double(canvasHeight)
        let minW = min(16, canvasWidth), minH = min(16, canvasHeight)
        let outW = min(canvasWidth, max(minW, Int((Wo * Double(crop.width)).rounded())))
        let outH = min(canvasHeight, max(minH, Int((Ho * Double(crop.height)).rounded())))
        let ox = min(max(Int((Wo * Double(crop.x)).rounded()), 0), max(0, canvasWidth - outW))
        let oy = min(max(Int((Ho * Double(crop.y)).rounded()), 0), max(0, canvasHeight - outH))
        let geometric = Self.geometricOverflow(crop, sourceWidth: sourceWidth, sourceHeight: sourceHeight,
                                               canvasWidth: canvasWidth, canvasHeight: canvasHeight,
                                               inverseTransform: inverseTransform)
        let sampling = Self.boxSamplingOverflow(x0: ox, y0: oy, x1: ox + outW, y1: oy + outH,
                                                sourceWidth: sourceWidth, sourceHeight: sourceHeight,
                                                canvasWidth: canvasWidth, canvasHeight: canvasHeight,
                                                inverseTransform: inverseTransform, isExactPixelMap: isExactPixelMap)
        return CropCoverage(geometric: geometric, sampling: sampling)
    }

    /// Maximum source-pixel distance by which any sampled pixel of `crop` extends past full source coverage
    /// (`0` when fully covered, `.infinity` if a sampled pixel crosses behind the horizon).
    public func cropSamplingOverflow(_ crop: GeometrySettings.CropRect) -> Double {
        cropCoverage(crop).sampling.maximum
    }

    /// Maximum source-pixel distance by which any sampled pixel of `self`'s resolved output box extends past full coverage.
    public var resolvedSamplingOverflow: Double {
        Self.boxSamplingOverflow(x0: cropOriginX, y0: cropOriginY, x1: cropOriginX + outputWidth, y1: cropOriginY + outputHeight,
                                 sourceWidth: sourceWidth, sourceHeight: sourceHeight,
                                 canvasWidth: canvasWidth, canvasHeight: canvasHeight,
                                 inverseTransform: inverseTransform, isExactPixelMap: isExactPixelMap).maximum
    }

    private static func maxComponent(_ v: SIMD4<Double>) -> Double {
        max(max(v.x, v.y), max(v.z, v.w))
    }

    private static func geometricOverflow(_ crop: GeometrySettings.CropRect, sourceWidth: Int, sourceHeight: Int,
                                          canvasWidth: Int, canvasHeight: Int,
                                          inverseTransform: simd_double3x3) -> CropEdgeOverflow {
        let W = Double(sourceWidth), H = Double(sourceHeight), L = max(W, H)
        let Wo = Double(canvasWidth), Ho = Double(canvasHeight)
        let tolerance = 1e-4
        let minX = -tolerance, maxX = W + tolerance
        let minY = -tolerance, maxY = H + tolerance
        func sides(_ cx: Double, _ cy: Double) -> SIMD4<Double> {
            let p = inverseTransform * SIMD3((cx - Wo / 2) / L, (cy - Ho / 2) / L, 1)
            guard p.z > GeometrySolver.minimumDepth, p.allFinite else { return SIMD4(repeating: .infinity) }
            let sx = p.x / p.z * L + W / 2
            let sy = p.y / p.z * L + H / 2
            return SIMD4(max(0, minX - sx), max(0, sx - maxX), max(0, minY - sy), max(0, sy - maxY))
        }
        let x0 = Double(crop.x) * Wo, y0 = Double(crop.y) * Ho
        let x1 = (Double(crop.x) + Double(crop.width)) * Wo, y1 = (Double(crop.y) + Double(crop.height)) * Ho
        let tl = sides(x0, y0), tr = sides(x1, y0), br = sides(x1, y1), bl = sides(x0, y1)
        let sourceSides = simd_max(simd_max(tl, tr), simd_max(br, bl))
        let cropEdges = SIMD4(max(maxComponent(tl), maxComponent(bl)),
                              max(maxComponent(tr), maxComponent(br)),
                              max(maxComponent(tl), maxComponent(tr)),
                              max(maxComponent(bl), maxComponent(br)))
        return CropEdgeOverflow(sourceSides: sourceSides, cropEdges: cropEdges)
    }

    private static func boxSamplingOverflow(x0: Int, y0: Int, x1: Int, y1: Int,
                                            sourceWidth: Int, sourceHeight: Int,
                                            canvasWidth: Int, canvasHeight: Int,
                                            inverseTransform: simd_double3x3,
                                            isExactPixelMap: Bool) -> CropEdgeOverflow {
        let W = Double(sourceWidth), H = Double(sourceHeight), L = max(W, H)
        let Wo = Double(canvasWidth), Ho = Double(canvasHeight)
        let outW = x1 - x0, outH = y1 - y0
        guard outW > 0, outH > 0 else { return .infinite }
        let margin = isExactPixelMap ? 0.0 : 0.5
        let tolerance = 1e-4
        let minX = margin - tolerance, maxX = W - margin + tolerance
        let minY = margin - tolerance, maxY = H - margin + tolerance
        let threshold = Double(GeometryStage.supersampleThreshold) - 1e-5

        func pointSides(_ cx: Double, _ cy: Double) -> SIMD4<Double> {
            let p = inverseTransform * SIMD3((cx - Wo / 2) / L, (cy - Ho / 2) / L, 1)
            guard p.z > GeometrySolver.minimumDepth, p.allFinite else { return SIMD4(repeating: .infinity) }
            let sx = p.x / p.z * L + W / 2
            let sy = p.y / p.z * L + H / 2
            return SIMD4(max(0, minX - sx), max(0, sx - maxX), max(0, minY - sy), max(0, sy - maxY))
        }

        struct PixelMetrics { var depth: Double; var numeratorNorm: Double; var largest: Double }
        func pixelMetrics(_ cx: Double, _ cy: Double) -> PixelMetrics? {
            let p = inverseTransform * SIMD3((cx - Wo / 2) / L, (cy - Ho / 2) / L, 1)
            guard p.z > GeometrySolver.minimumDepth, p.allFinite else { return nil }
            let nx = SIMD2(p.z * inverseTransform[0].x - p.x * inverseTransform[0].z,
                           p.z * inverseTransform[0].y - p.y * inverseTransform[0].z)
            let ny = SIMD2(p.z * inverseTransform[1].x - p.x * inverseTransform[1].z,
                           p.z * inverseTransform[1].y - p.y * inverseTransform[1].z)
            let norm = 0.5 * (hypot(nx.x + ny.y, nx.y - ny.x) + hypot(nx.x - ny.y, nx.y + ny.x))
            return PixelMetrics(depth: p.z, numeratorNorm: norm, largest: norm / (p.z * p.z))
        }

        let centerCoords = [
            (Double(x0) + 0.5, Double(y0) + 0.5),
            (Double(x1) - 0.5, Double(y0) + 0.5),
            (Double(x1) - 0.5, Double(y1) - 0.5),
            (Double(x0) + 0.5, Double(y1) - 0.5),
        ]
        var centerSides = [SIMD4<Double>]()
        centerSides.reserveCapacity(4)
        var maxNumeratorNorm = 0.0
        var minDepth = Double.infinity
        for (cx, cy) in centerCoords {
            let sides = pointSides(cx, cy)
            guard sides.x.isFinite else { return .infinite }
            centerSides.append(sides)
            if !isExactPixelMap {
                guard let m = pixelMetrics(cx, cy) else { return .infinite }
                minDepth = min(minDepth, m.depth)
                maxNumeratorNorm = max(maxNumeratorNorm, m.numeratorNorm)
            }
        }
        var leftSource = simd_max(centerSides[0], centerSides[3])
        var rightSource = simd_max(centerSides[1], centerSides[2])
        var topSource = simd_max(centerSides[0], centerSides[1])
        var bottomSource = simd_max(centerSides[3], centerSides[2])

        func finish() -> CropEdgeOverflow {
            let sourceSides = simd_max(simd_max(leftSource, rightSource), simd_max(topSource, bottomSource))
            let cropEdges = SIMD4(maxComponent(leftSource), maxComponent(rightSource),
                                  maxComponent(topSource), maxComponent(bottomSource))
            return CropEdgeOverflow(sourceSides: sourceSides, cropEdges: cropEdges)
        }

        // Exact pixel maps and warps whose crop-wide Jacobian upper bound never reaches the supersampling threshold
        // only ever sample inside the convex hull of the four pixel-center corners.
        if isExactPixelMap || (maxNumeratorNorm / (minDepth * minDepth)) <= threshold {
            return finish()
        }

        // Fast O(1) pass: if the four expanded quarter-pixel corners are already inside full coverage,
        // every pixel tap (supersampled or not) is covered.
        let expandedCoords = [
            (Double(x0) + 0.25, Double(y0) + 0.25),
            (Double(x1) - 0.25, Double(y0) + 0.25),
            (Double(x1) - 0.25, Double(y1) - 0.25),
            (Double(x0) + 0.25, Double(y1) - 0.25),
        ]
        var expandedCovered = true
        for (cx, cy) in expandedCoords {
            if maxComponent(pointSides(cx, cy)) > 0 {
                expandedCovered = false
                break
            }
        }
        if expandedCovered {
            return finish()
        }

        // Every interior pixel's +/-0.25 taps lie inside the center rectangle, so only the four 1D border rows/columns
        // can exceed the center-corner overflow when supersampling. Adaptive 1D subdivision evaluates taps only where
        // pixels actually cross the shader's local threshold.
        func scanEdge(count: Int, initial: SIMD4<Double>,
                      center: (Int) -> (Double, Double),
                      stripCorners: (Int, Int) -> [(Double, Double)]) -> SIMD4<Double> {
            var worst = initial
            func evaluate(_ index: Int) -> PixelMetrics? {
                let (cx, cy) = center(index)
                guard let m = pixelMetrics(cx, cy) else {
                    worst = SIMD4(repeating: .infinity)
                    return nil
                }
                if m.largest > threshold {
                    for (dx, dy) in [(-0.25, -0.25), (0.25, -0.25), (0.25, 0.25), (-0.25, 0.25)] {
                        worst = simd_max(worst, pointSides(cx + dx, cy + dy))
                    }
                }
                return m
            }
            guard let mFirst = evaluate(0) else { return worst }
            if count <= 1 { return worst }
            guard let mLast = evaluate(count - 1) else { return worst }

            func refine(_ lo: Int, _ mLo: PixelMetrics, _ hi: Int, _ mHi: PixelMetrics) {
                if hi - lo <= 1 || !worst.x.isFinite { return }
                let segMinDepth = min(mLo.depth, mHi.depth)
                let segMaxNorm = max(mLo.numeratorNorm, mHi.numeratorNorm)
                if segMaxNorm / (segMinDepth * segMinDepth) <= threshold { return }
                var bound = SIMD4<Double>.zero
                for (cx, cy) in stripCorners(lo, hi) {
                    bound = simd_max(bound, pointSides(cx, cy))
                }
                if bound.x.isFinite && bound.y.isFinite && bound.z.isFinite && bound.w.isFinite,
                   bound.x <= worst.x + 1e-9, bound.y <= worst.y + 1e-9,
                   bound.z <= worst.z + 1e-9, bound.w <= worst.w + 1e-9 {
                    return
                }
                let mid = (lo + hi) / 2
                guard let mMid = evaluate(mid) else { return }
                refine(lo, mLo, mid, mMid)
                refine(mid, mMid, hi, mHi)
            }
            refine(0, mFirst, count - 1, mLast)
            return worst
        }

        let leftX = Double(x0) + 0.5, rightX = Double(x1) - 0.5
        let topY = Double(y0) + 0.5, bottomY = Double(y1) - 0.5
        leftSource = scanEdge(count: outH, initial: leftSource,
                              center: { (leftX, Double(y0 + $0) + 0.5) },
                              stripCorners: { lo, hi in
                                  let t = Double(y0 + lo) + 0.25, b = Double(y0 + hi) + 0.75
                                  return [(Double(x0) + 0.25, t), (Double(x0) + 0.75, t),
                                          (Double(x0) + 0.75, b), (Double(x0) + 0.25, b)]
                              })
        rightSource = scanEdge(count: outH, initial: rightSource,
                               center: { (rightX, Double(y0 + $0) + 0.5) },
                               stripCorners: { lo, hi in
                                   let t = Double(y0 + lo) + 0.25, b = Double(y0 + hi) + 0.75
                                   return [(Double(x1) - 0.75, t), (Double(x1) - 0.25, t),
                                           (Double(x1) - 0.25, b), (Double(x1) - 0.75, b)]
                               })
        topSource = scanEdge(count: outW, initial: topSource,
                             center: { (Double(x0 + $0) + 0.5, topY) },
                             stripCorners: { lo, hi in
                                 let l = Double(x0 + lo) + 0.25, r = Double(x0 + hi) + 0.75
                                 return [(l, Double(y0) + 0.25), (r, Double(y0) + 0.25),
                                         (r, Double(y0) + 0.75), (l, Double(y0) + 0.75)]
                             })
        bottomSource = scanEdge(count: outW, initial: bottomSource,
                                center: { (Double(x0 + $0) + 0.5, bottomY) },
                                stripCorners: { lo, hi in
                                    let l = Double(x0 + lo) + 0.25, r = Double(x0 + hi) + 0.75
                                    return [(l, Double(y1) - 0.75), (r, Double(y1) - 0.75),
                                            (r, Double(y1) - 0.25), (l, Double(y1) - 0.25)]
                                })
        return finish()
    }

    private static func snappedBoxToCoverage(x0: Int, y0: Int, x1: Int, y1: Int, minW: Int, minH: Int,
                                             sourceWidth: Int, sourceHeight: Int,
                                             canvasWidth: Int, canvasHeight: Int,
                                             inverseTransform: simd_double3x3) -> (Int, Int, Int, Int) {
        var bx0 = x0, by0 = y0, bx1 = x1, by1 = y1
        func measure(_ lx0: Int, _ ly0: Int, _ lx1: Int, _ ly1: Int) -> CropEdgeOverflow {
            boxSamplingOverflow(x0: lx0, y0: ly0, x1: lx1, y1: ly1,
                                sourceWidth: sourceWidth, sourceHeight: sourceHeight,
                                canvasWidth: canvasWidth, canvasHeight: canvasHeight,
                                inverseTransform: inverseTransform, isExactPixelMap: false)
        }
        func edgeSum(_ o: CropEdgeOverflow) -> Double {
            o.cropEdges.x + o.cropEdges.y + o.cropEdges.z + o.cropEdges.w
        }
        for _ in 0..<12 {
            let current = measure(bx0, by0, bx1, by1)
            if current.isCovered { break }
            let curMax = current.maximum, curSum = edgeSum(current)
            var candidates: [(Int, Int, Int, Int, Bool)] = []
            if current.cropEdges.x > 0 {
                if bx1 < canvasWidth { candidates.append((bx0 + 1, by0, bx1 + 1, by1, true)) }
                if bx1 - bx0 > minW { candidates.append((bx0 + 1, by0, bx1, by1, false)) }
            }
            if current.cropEdges.y > 0 {
                if bx0 > 0 { candidates.append((bx0 - 1, by0, bx1 - 1, by1, true)) }
                if bx1 - bx0 > minW { candidates.append((bx0, by0, bx1 - 1, by1, false)) }
            }
            if current.cropEdges.z > 0 {
                if by1 < canvasHeight { candidates.append((bx0, by0 + 1, bx1, by1 + 1, true)) }
                if by1 - by0 > minH { candidates.append((bx0, by0 + 1, bx1, by1, false)) }
            }
            if current.cropEdges.w > 0 {
                if by0 > 0 { candidates.append((bx0, by0 - 1, bx1, by1 - 1, true)) }
                if by1 - by0 > minH { candidates.append((bx0, by0, bx1, by1 - 1, false)) }
            }
            var best: (box: (Int, Int, Int, Int), overflow: CropEdgeOverflow, sum: Double, isShift: Bool)?
            for (cx0, cy0, cx1, cy1, isShift) in candidates {
                let overflow = measure(cx0, cy0, cx1, cy1)
                let sum = edgeSum(overflow)
                let improves = overflow.isCovered
                    || overflow.maximum < curMax - 1e-9
                    || (overflow.maximum <= curMax + 1e-9 && sum < curSum - 1e-9)
                guard improves else { continue }
                if let existing = best {
                    let better: Bool
                    if overflow.isCovered != existing.overflow.isCovered {
                        better = overflow.isCovered
                    } else if overflow.isCovered {
                        better = isShift && !existing.isShift
                    } else if abs(overflow.maximum - existing.overflow.maximum) > 1e-9 {
                        better = overflow.maximum < existing.overflow.maximum
                    } else if abs(sum - existing.sum) > 1e-9 {
                        better = sum < existing.sum
                    } else {
                        better = isShift && !existing.isShift
                    }
                    if !better { continue }
                }
                best = ((cx0, cy0, cx1, cy1), overflow, sum, isShift)
            }
            guard let best else { break }
            (bx0, by0, bx1, by1) = best.box
        }
        return (bx0, by0, bx1 - bx0, by1 - by0)
    }

    /// The source point (in its `MaskSpace`) shown at `normalizedOutput`, `[0, 1]` from the output's top left.
    public func outputToSource(_ normalizedOutput: CGPoint) -> MaskPoint {
        let L = longSide
        let x = Double(cropOriginX) + Double(normalizedOutput.x) * Double(outputWidth)
        let y = Double(cropOriginY) + Double(normalizedOutput.y) * Double(outputHeight)
        let p = inverseTransform * SIMD3((x - Double(canvasWidth) / 2) / L, (y - Double(canvasHeight) / 2) / L, 1)
        return MaskPoint(x: Float(p.x / p.z + Double(sourceWidth) / (2 * L)), y: Float(p.y / p.z + Double(sourceHeight) / (2 * L)))
    }

    /// Where the source point `sourcePoint` (in its `MaskSpace`) is shown, `[0, 1]` from the output's top left; outside that
    /// range when it is cropped away.
    public func sourceToOutput(_ sourcePoint: MaskPoint) -> CGPoint {
        let L = longSide
        let p = transform * SIMD3(Double(sourcePoint.x) - Double(sourceWidth) / (2 * L),
                                  Double(sourcePoint.y) - Double(sourceHeight) / (2 * L), 1)
        let x = (p.x / p.z) * L + Double(canvasWidth) / 2, y = (p.y / p.z) * L + Double(canvasHeight) / 2
        return CGPoint(x: (x - Double(cropOriginX)) / Double(outputWidth), y: (y - Double(cropOriginY)) / Double(outputHeight))
    }
}

/// The geometry's mathematics: the forward map, its warps, and the largest crop inside the warped picture. Double precision
/// throughout; only the stage's matrices are rounded to `Float`.
enum GeometrySolver {
    /// The least homogeneous depth a source corner or an output corner may have, as a share of the corners' mean.
    static let minimumDepth: Double = 0.05
    /// Vertical and Horizontal at ±100 pitch or yaw the virtual camera by 30°.
    static let maximumTilt: Double = 30 * .pi / 180
    /// The virtual camera's focal length, in long sides.
    static let focalLength: Double = 1.5
    /// How far inside the source's edge a resampled constrained crop stays, in source pixels: past the half texel the stage fades
    /// to black over.
    static let sourceConstraintInset: Double = 0.5
    /// Additional inward margin in canvas pixels on mapped polygon edges, covering integer crop rounding and supersampling offsets.
    static let canvasConstraintInset: Double = 1.0

    // MARK: The forward map

    /// `M = R(straighten) · H_warp · O` from source centred coordinates to canvas centred coordinates, scaled so the source corners'
    /// mean depth is 1. Throws when the map is singular or a source corner lies on or behind the horizon.
    static func transform(_ settings: GeometrySettings, sourceExtent: SIMD2<Double>, canvasExtent: SIMD2<Double>,
                          orientation: simd_double3x3) throws -> simd_double3x3 {
        let warp = try self.warp(settings, canvasExtent: canvasExtent)
        var m = rotation(degrees: Double(settings.straighten)) * warp * orientation

        let w = sourceExtent.x, h = sourceExtent.y
        let depths = [SIMD2(-w / 2, -h / 2), SIMD2(w / 2, -h / 2), SIMD2(w / 2, h / 2), SIMD2(-w / 2, h / 2)]
            .map { (m * SIMD3($0.x, $0.y, 1)).z }
        if depths.allSatisfy({ $0 < 0 }) { m = -1 * m }
        let positive = depths.map { abs($0) }
        guard depths.allSatisfy({ $0 > 0 }) || depths.allSatisfy({ $0 < 0 }) else {
            throw ManualDevelopmentError.invalidGeometry("The warp folds the picture over its horizon; ease it off.")
        }
        let mean = positive.reduce(0, +) / 4
        guard mean.isFinite, mean > 0 else { throw ManualDevelopmentError.invalidGeometry("The warp is singular.") }
        m = (1 / mean) * m
        guard positive.allSatisfy({ $0 / mean > minimumDepth }) else {
            throw ManualDevelopmentError.invalidGeometry("The warp folds the picture over its horizon; ease it off.")
        }
        let determinant = m.determinant
        guard determinant.isFinite, abs(determinant) > 1e-6 else { throw ManualDevelopmentError.invalidGeometry("The warp is singular.") }
        return m
    }

    /// The warp on the oriented canvas: the keystone, a quad's or the guides' homography, then the aspect, scale and offset.
    static func warp(_ settings: GeometrySettings, canvasExtent: SIMD2<Double>) throws -> simd_double3x3 {
        let p = settings.perspective
        let projective: simd_double3x3
        switch settings.warpMode {
        case .sliders: projective = keystone(vertical: Double(p.vertical), horizontal: Double(p.horizontal))
        case .quad(let quad): projective = try self.quad(quad, canvasExtent: canvasExtent)
        case .guided(let lines): projective = try guided(lines, canvasExtent: canvasExtent)
        }
        return refinement(p, canvasExtent: canvasExtent) * projective
    }

    /// Clockwise as seen, on y-down coordinates.
    static func rotation(degrees: Double) -> simd_double3x3 {
        guard degrees != 0 else { return matrix_identity_double3x3 }
        let a = degrees * .pi / 180, c = cos(a), s = sin(a)
        return simd_double3x3(rows: [SIMD3(c, -s, 0), SIMD3(s, c, 0), SIMD3(0, 0, 1)])
    }

    /// Aspect, then scale, then the offset, a share of the canvas's half sides.
    static func refinement(_ p: GeometrySettings.Perspective, canvasExtent: SIMD2<Double>) -> simd_double3x3 {
        guard !p.hasIdentityRefinement else { return matrix_identity_double3x3 }
        let s = Double(p.scale) / 100
        let sx = s * exp2(Double(p.aspect) / 200), sy = s * exp2(-Double(p.aspect) / 200)
        let tx = Double(p.offsetX) / 100 * canvasExtent.x / 2, ty = Double(p.offsetY) / 100 * canvasExtent.y / 2
        return simd_double3x3(rows: [SIMD3(sx, 0, tx), SIMD3(0, sy, ty), SIMD3(0, 0, 1)])
    }

    /// A virtual camera turned about the canvas's centre, `K · R_y(yaw) · R_x(pitch) · K⁻¹`, moved back so the centre stays where
    /// it was and scaled so the area there does too. Negative Vertical widens the top, straightening verticals that converge
    /// upward; positive Horizontal widens the right.
    static func keystone(vertical: Double, horizontal: Double) -> simd_double3x3 {
        guard vertical != 0 || horizontal != 0 else { return matrix_identity_double3x3 }
        let pitch = -vertical / 100 * maximumTilt, yaw = horizontal / 100 * maximumTilt
        let f = focalLength
        let k = simd_double3x3(diagonal: SIMD3(f, f, 1)), kInverse = simd_double3x3(diagonal: SIMD3(1 / f, 1 / f, 1))
        let rx = simd_double3x3(rows: [SIMD3(1, 0, 0), SIMD3(0, cos(pitch), -sin(pitch)), SIMD3(0, sin(pitch), cos(pitch))])
        let ry = simd_double3x3(rows: [SIMD3(cos(yaw), 0, sin(yaw)), SIMD3(0, 1, 0), SIMD3(-sin(yaw), 0, cos(yaw))])
        return centred(k * ry * rx * kInverse)
    }

    /// `h` moved so the centre maps to itself at depth 1, and scaled so a small area there keeps its size.
    static func centred(_ h: simd_double3x3) -> simd_double3x3 {
        var m = (1 / (h * SIMD3(0, 0, 1)).z) * h
        let c = m * SIMD3(0, 0, 1)
        m = simd_double3x3(rows: [SIMD3(1, 0, -c.x), SIMD3(0, 1, -c.y), SIMD3(0, 0, 1)]) * m
        // At the centre, now fixed at depth 1, the Jacobian is the upper-left block less the translation times the depth's slope,
        // and the translation is zero.
        let j = m.rows2x2
        let det = j.x * j.w - j.y * j.z
        guard det > 0 else { return m }
        let s = 1 / sqrt(det)
        return simd_double3x3(diagonal: SIMD3(s, s, 1)) * m
    }

    /// The homography taking the quad's corners to the canvas's corners, by the direct linear transform's exact 8 × 8 system.
    static func quad(_ quad: GeometrySettings.CornerQuad, canvasExtent: SIMD2<Double>) throws -> simd_double3x3 {
        let wo = canvasExtent.x, ho = canvasExtent.y
        let source = quad.corners.map { SIMD2((Double($0.x) - 0.5) * wo, (Double($0.y) - 0.5) * ho) }
        let target = [SIMD2(-wo / 2, -ho / 2), SIMD2(wo / 2, -ho / 2), SIMD2(wo / 2, ho / 2), SIMD2(-wo / 2, ho / 2)]
        guard let h = homography(from: source, to: target) else {
            throw ManualDevelopmentError.invalidGeometry("The quad's corners do not make a warp.")
        }
        return h
    }

    /// The homography with `h33 = 1` taking each of four points to its target, or `nil` when three of them are in line.
    static func homography(from source: [SIMD2<Double>], to target: [SIMD2<Double>]) -> simd_double3x3? {
        precondition(source.count == 4 && target.count == 4)
        var a = [[Double]](repeating: [Double](repeating: 0, count: 9), count: 8)
        for i in 0..<4 {
            let (x, y) = (source[i].x, source[i].y), (u, v) = (target[i].x, target[i].y)
            a[2 * i] = [x, y, 1, 0, 0, 0, -x * u, -y * u, u]
            a[2 * i + 1] = [0, 0, 0, x, y, 1, -x * v, -y * v, v]
        }
        guard let h = solve(&a, unknowns: 8) else { return nil }
        return simd_double3x3(rows: [SIMD3(h[0], h[1], h[2]), SIMD3(h[3], h[4], h[5]), SIMD3(h[6], h[7], 1)])
    }

    /// Gaussian elimination with partial pivoting on an augmented `n × (n + 1)` system.
    static func solve(_ a: inout [[Double]], unknowns n: Int) -> [Double]? {
        let scale = a.joined().reduce(0) { max($0, abs($1)) }
        guard scale > 0 else { return nil }
        for column in 0..<n {
            guard let pivot = (column..<n).max(by: { abs(a[$0][column]) < abs(a[$1][column]) }),
                  abs(a[pivot][column]) > 1e-12 * scale else { return nil }
            a.swapAt(column, pivot)
            for row in 0..<n where row != column {
                let factor = a[row][column] / a[column][column]
                guard factor != 0 else { continue }
                for k in column...n { a[row][k] -= factor * a[column][k] }
            }
        }
        let x = (0..<n).map { a[$0][n] / a[$0][$0] }
        return x.allSatisfy(\.isFinite) ? x : nil
    }

    // MARK: Guided Upright

    /// The least projective change that makes the vertical guides vertical and the horizontal ones horizontal, keeping the
    /// centre where it is and the area there.
    ///
    /// Each set of guides meets at its vanishing point, the least-squares intersection of two or more lines (one guide is taken as
    /// parallel lines). With both sets, the line through the two vanishing points goes to infinity and their directions to the
    /// axes. With one set, the line through its vanishing point square to the centre goes to infinity, and a shear turns the
    /// lines' common direction to the axis, leaving the other axis as it was.
    static func guided(_ lines: [GeometrySettings.GuideLine], canvasExtent: SIMD2<Double>) throws -> simd_double3x3 {
        let wo = canvasExtent.x, ho = canvasExtent.y
        let invalid = ManualDevelopmentError.invalidGeometry("These guides do not make a warp; draw them along edges that are truly vertical or horizontal.")
        func line(_ guide: GeometrySettings.GuideLine) -> SIMD3<Double> {
            let p = SIMD3((Double(guide.start.x) - 0.5) * wo, (Double(guide.start.y) - 0.5) * ho, 1)
            let q = SIMD3((Double(guide.end.x) - 0.5) * wo, (Double(guide.end.y) - 0.5) * ho, 1)
            let l = cross(p, q)
            return l / hypot(l.x, l.y)
        }
        func vanishing(_ axis: GeometrySettings.GuideLine.Axis) throws -> SIMD3<Double>? {
            let set = lines.filter { $0.axis == axis }.map(line)
            switch set.count {
            case 0: return nil
            case 1: return SIMD3(set[0].y, -set[0].x, 0)
            default:
                let scatter = set.reduce(simd_double3x3()) { sum, l in
                    sum + simd_double3x3(columns: (l * l.x, l * l.y, l * l.z))
                }
                let eigen = smallestEigenvector(scatter)
                // Collinear or duplicate guides leave a 2D nullspace (two near-zero eigenvalues) and define no vanishing point.
                guard eigen.values.z > 0, eigen.values.y > 1e-10 * eigen.values.z else { throw invalid }
                return eigen.vector
            }
        }
        func isFinitePoint(_ p: SIMD3<Double>) -> Bool { abs(p.z) > 1e-9 * hypot(p.x, p.y) }

        var projective = matrix_identity_double3x3, linear = matrix_identity_double3x3
        switch (try vanishing(.vertical), try vanishing(.horizontal)) {
        case (let v?, let h?):
            var horizon = cross(v, h)
            guard length(horizon) > 1e-12, abs(horizon.z) > 1e-9 * length(horizon) else { throw invalid }
            horizon /= horizon.z
            projective = simd_double3x3(rows: [SIMD3(1, 0, 0), SIMD3(0, 1, 0), SIMD3(horizon.x, horizon.y, 1)])
            var dv = (projective * v).xy, dh = (projective * h).xy
            guard length(dv) > 0, length(dh) > 0 else { throw invalid }
            dv = normalize(dv.y < 0 ? -dv : dv)
            dh = normalize(dh.x < 0 ? -dh : dh)
            // The two directions as columns; their determinant is the sine of the angle between them.
            let det = dh.x * dv.y - dv.x * dh.y
            guard det > 0.1 else { throw invalid }
            linear = simd_double3x3(rows: [SIMD3(dv.y / det, -dv.x / det, 0), SIMD3(-dh.y / det, dh.x / det, 0), SIMD3(0, 0, 1)])
        case (let v?, nil):
            var dv = v.xy
            if isFinitePoint(v) {
                let e = v.xy / v.z
                let norm2 = dot(e, e)
                guard norm2 > 1e-12 else { throw invalid }
                let horizon = -e / norm2
                projective = simd_double3x3(rows: [SIMD3(1, 0, 0), SIMD3(0, 1, 0), SIMD3(horizon.x, horizon.y, 1)])
                dv = e
            }
            dv = normalize(dv.y < 0 ? -dv : dv)
            guard dv.y >= 0.5 else { throw invalid }
            linear = simd_double3x3(rows: [SIMD3(1, -dv.x / dv.y, 0), SIMD3(0, 1, 0), SIMD3(0, 0, 1)])
        case (nil, let h?):
            var dh = h.xy
            if isFinitePoint(h) {
                let e = h.xy / h.z
                let norm2 = dot(e, e)
                guard norm2 > 1e-12 else { throw invalid }
                let horizon = -e / norm2
                projective = simd_double3x3(rows: [SIMD3(1, 0, 0), SIMD3(0, 1, 0), SIMD3(horizon.x, horizon.y, 1)])
                dh = e
            }
            dh = normalize(dh.x < 0 ? -dh : dh)
            guard dh.x >= 0.5 else { throw invalid }
            linear = simd_double3x3(rows: [SIMD3(1, 0, 0), SIMD3(-dh.y / dh.x, 1, 0), SIMD3(0, 0, 1)])
        case (nil, nil): throw invalid
        }
        let m = linear * projective
        let j = m.rows2x2
        let det = j.x * j.w - j.y * j.z
        guard det.isFinite, det > 1e-6 else { throw invalid }
        let s = 1 / sqrt(det)
        return simd_double3x3(diagonal: SIMD3(s, s, 1)) * m
    }

    /// The unit eigenvector of a symmetric 3 × 3 matrix with the least eigenvalue and all three sorted ascending, by cyclic Jacobi rotations.
    static func smallestEigenvector(_ m: simd_double3x3) -> (vector: SIMD3<Double>, values: SIMD3<Double>) {
        var a = (0..<3).map { r in (0..<3).map { c in m[c][r] } }
        var v: [[Double]] = [[1, 0, 0], [0, 1, 0], [0, 0, 1]]
        for _ in 0..<64 {
            let off = a[0][1] * a[0][1] + a[0][2] * a[0][2] + a[1][2] * a[1][2]
            if off < 1e-30 { break }
            for (p, q) in [(0, 1), (0, 2), (1, 2)] where a[p][q] != 0 {
                let theta = (a[q][q] - a[p][p]) / (2 * a[p][q])
                let t = (theta >= 0 ? 1 : -1) / (abs(theta) + sqrt(theta * theta + 1))
                let c = 1 / sqrt(t * t + 1), s = t * c
                for k in 0..<3 {
                    let akp = a[k][p], akq = a[k][q]
                    a[k][p] = c * akp - s * akq
                    a[k][q] = s * akp + c * akq
                }
                for k in 0..<3 {
                    let apk = a[p][k], aqk = a[q][k]
                    a[p][k] = c * apk - s * aqk
                    a[q][k] = s * apk + c * aqk
                }
                for k in 0..<3 {
                    let vkp = v[k][p], vkq = v[k][q]
                    v[k][p] = c * vkp - s * vkq
                    v[k][q] = s * vkp + c * vkq
                }
            }
        }
        let order = (0..<3).sorted { a[$0][$0] < a[$1][$1] }
        let i = order[0]
        return (normalize(SIMD3(v[0][i], v[1][i], v[2][i])), SIMD3(a[order[0]][order[0]], a[order[1]][order[1]], a[order[2]][order[2]]))
    }

    // MARK: The stage's matrices

    static func float(_ m: simd_double3x3) -> simd_float3x3 {
        simd_float3x3(columns: (SIMD3<Float>(m.columns.0), SIMD3<Float>(m.columns.1), SIMD3<Float>(m.columns.2)))
    }

    /// The integer copy behind an exact pixel map: from output texel indices to source texel indices. `nil` when the inverse is
    /// not a whole-pixel affine map.
    static func pixelMap(_ inverse: simd_double3x3) -> ResolvedGeometry.PixelMap? {
        let rows = (0..<3).map { r in SIMD3(inverse[0][r], inverse[1][r], inverse[2][r]) }
        guard abs(rows[2].x) < 1e-9, abs(rows[2].y) < 1e-9, abs(rows[2].z - 1) < 1e-9 else { return nil }
        // At texel centres: s + 0.5 = A (q + 0.5) + t.
        let offset = SIMD2(rows[0].x * 0.5 + rows[0].y * 0.5 + rows[0].z - 0.5, rows[1].x * 0.5 + rows[1].y * 0.5 + rows[1].z - 0.5)
        let values = [rows[0].x, rows[0].y, rows[1].x, rows[1].y, offset.x, offset.y]
        guard values.allSatisfy({ abs($0 - $0.rounded()) < 1e-6 && abs($0) < Double(Int32.max) }) else { return nil }
        let i = values.map { Int32($0.rounded()) }
        return ResolvedGeometry.PixelMap(m00: i[0], m01: i[1], m10: i[2], m11: i[3], ox: i[4], oy: i[5])
    }

    // MARK: Constrain to Image

    /// A half-plane on canvas pixels for a rectangle centred at `c` with half sides `(ratio · t, t)`: `n·c + k·t ≤ d`.
    struct Constraint {
        var n: SIMD2<Double>, k: Double, d: Double
        func slack(_ c: SIMD2<Double>, _ t: Double) -> Double { d - dot(n, c) - k * t }
    }

    /// `GeometrySettings.constrainedCrop`: the largest crop of the locked shape inside the warped picture and the canvas, no larger
    /// than the crop now, as near its centre as can be. Exact: the largest size is a linear programme in the centre and the half
    /// height, solved at its vertices, and the centre is the nearest point of the polygon the centres of that size may take.
    static func constrainedCrop(_ settings: GeometrySettings, sourceWidth: Int, sourceHeight: Int) throws -> GeometrySettings.CropRect {
        let resolved = try ResolvedGeometry(settings, sourceWidth: sourceWidth, sourceHeight: sourceHeight, applyCrop: false)
        let W = Double(sourceWidth), H = Double(sourceHeight), L = max(W, H)
        let Wo = Double(resolved.canvasWidth), Ho = Double(resolved.canvasHeight)
        // An exact pixel map copies whole pixels and fades nothing, so its crop may reach the edge.
        // A resampled crop stays 0.5 source px inside (where coverage is 1.0) plus 1.0 canvas px inside the mapped edges
        // (covering independent rounding of origin and extent and the 0.25-px supersample offset at any minification factor).
        let sourceInset = settings.isExactPixelMap ? 0 : min(sourceConstraintInset, W / 4, H / 4)
        let canvasInset: Double = settings.isExactPixelMap ? 0 : canvasConstraintInset
        let corners = [SIMD2(sourceInset, sourceInset), SIMD2(W - sourceInset, sourceInset),
                       SIMD2(W - sourceInset, H - sourceInset), SIMD2(sourceInset, H - sourceInset)].map { p in
            let q = resolved.transform * SIMD3((p.x - W / 2) / L, (p.y - H / 2) / L, 1)
            return SIMD2(q.x / q.z * L + Wo / 2, q.y / q.z * L + Ho / 2)
        }
        let crop = settings.crop
        let ratio = settings.aspectLock.ratio(canvasWidth: resolved.canvasWidth, canvasHeight: resolved.canvasHeight)
            ?? (Double(crop.width) * Wo) / (Double(crop.height) * Ho)
        let rect = try largestRectangle(inside: corners, canvas: SIMD2(Wo, Ho), ratio: ratio,
                                        centre: SIMD2(Double(crop.midX) * Wo, Double(crop.midY) * Ho),
                                        largestHalfHeight: min(Double(crop.width) * Wo / 2 / ratio, Double(crop.height) * Ho / 2),
                                        polygonInset: canvasInset)
        var width = max(rect.halfSize.x * 2 / Wo, Double(GeometrySettings.CropRect.minimumExtent))
        var height = max(rect.halfSize.y * 2 / Ho, Double(GeometrySettings.CropRect.minimumExtent))
        width = min(width, 1); height = min(height, 1)
        var centre = rect.centre
        if width > rect.halfSize.x * 2 / Wo + 1e-12 || height > rect.halfSize.y * 2 / Ho + 1e-12,
           let shifted = nearestCentre(forHalfSize: SIMD2(width * Wo / 2, height * Ho / 2), inside: corners,
                                       canvas: SIMD2(Wo, Ho), target: rect.centre, polygonInset: canvasInset) {
            centre = shifted
        }
        let x = min(max(centre.x / Wo - width / 2, 0), 1 - width)
        let y = min(max(centre.y / Ho - height / 2, 0), 1 - height)
        return try GeometrySettings.CropRect(x: Float(x), y: Float(y), width: Float(width), height: Float(height))
    }

    /// The nearest centre to `target` for a fixed rectangle of half-sides `half` inside `polygon` and `[0, canvas.x] × [0, canvas.y]`.
    static func nearestCentre(forHalfSize half: SIMD2<Double>, inside polygon: [SIMD2<Double>], canvas: SIMD2<Double>,
                              target: SIMD2<Double>, polygonInset: Double = 0) -> SIMD2<Double>? {
        guard polygon.count >= 3 else { return nil }
        var area: Double = 0
        for i in polygon.indices {
            let a = polygon[i], b = polygon[(i + 1) % polygon.count]
            area += a.x * b.y - b.x * a.y
        }
        guard abs(area) > 1e-9 else { return nil }
        func shifted(_ n: SIMD2<Double>, _ d: Double, inset: Double = 0) -> Constraint {
            let length = simd.length(n)
            let unit = n / length
            let margin = abs(unit.x) * half.x + abs(unit.y) * half.y
            return Constraint(n: unit, k: 0, d: d / length - inset - margin)
        }
        var constraints = [shifted(SIMD2(-1, 0), 0), shifted(SIMD2(1, 0), canvas.x),
                           shifted(SIMD2(0, -1), 0), shifted(SIMD2(0, 1), canvas.y)]
        for i in polygon.indices {
            let a = polygon[i], b = polygon[(i + 1) % polygon.count], e = b - a
            guard simd.length(e) > 1e-12 else { continue }
            let outward = area > 0 ? SIMD2(e.y, -e.x) : SIMD2(-e.y, e.x)
            constraints.append(shifted(outward, dot(outward, a), inset: polygonInset))
        }
        let tolerance = 1e-9 * max(canvas.x, canvas.y)
        func feasible(_ c: SIMD2<Double>) -> Bool { constraints.allSatisfy { $0.slack(c, 0) >= -tolerance } }
        var candidates = [target]
        for a in constraints { candidates.append(target - (dot(a.n, target) - a.d) * a.n) }
        for i in constraints.indices {
            for j in (i + 1)..<constraints.count {
                let a = constraints[i], b = constraints[j]
                let det = a.n.x * b.n.y - a.n.y * b.n.x
                guard abs(det) > 1e-12 else { continue }
                candidates.append(SIMD2((a.d * b.n.y - a.n.y * b.d) / det, (a.n.x * b.d - a.d * b.n.x) / det))
            }
        }
        return candidates.filter(feasible).min { simd.distance_squared($0, target) < simd.distance_squared($1, target) }
    }

    /// The largest rectangle with sides `(ratio · 2t, 2t)`, `t` at most `largestHalfHeight`, inside the convex polygon `polygon`
    /// and the canvas `[0, canvas.x] × [0, canvas.y]`, centred as near `centre` as it can be.
    static func largestRectangle(inside polygon: [SIMD2<Double>], canvas: SIMD2<Double>, ratio: Double, centre: SIMD2<Double>,
                                 largestHalfHeight: Double, polygonInset: Double = 0) throws -> (centre: SIMD2<Double>, halfSize: SIMD2<Double>) {
        let invalid = ManualDevelopmentError.invalidGeometry("No crop fits inside this warp.")
        guard ratio.isFinite, ratio > 0, polygon.count >= 3 else { throw invalid }
        var area: Double = 0
        for i in polygon.indices {
            let a = polygon[i], b = polygon[(i + 1) % polygon.count]
            area += a.x * b.y - b.x * a.y
        }
        guard abs(area) > 1e-9 else { throw invalid }
        func constraint(_ n: SIMD2<Double>, _ d: Double, inset: Double = 0) -> Constraint {
            let length = simd.length(n)
            let unit = n / length
            return Constraint(n: unit, k: abs(unit.x) * ratio + abs(unit.y), d: d / length - inset)
        }
        var constraints = [constraint(SIMD2(-1, 0), 0), constraint(SIMD2(1, 0), canvas.x),
                           constraint(SIMD2(0, -1), 0), constraint(SIMD2(0, 1), canvas.y)]
        for i in polygon.indices {
            let a = polygon[i], b = polygon[(i + 1) % polygon.count], e = b - a
            guard simd.length(e) > 1e-12 else { continue }
            let outward = area > 0 ? SIMD2(e.y, -e.x) : SIMD2(-e.y, e.x)
            constraints.append(constraint(outward, dot(outward, a), inset: polygonInset))
        }
        let tolerance = 1e-9 * max(canvas.x, canvas.y)
        func feasible(_ c: SIMD2<Double>, _ t: Double) -> Bool { constraints.allSatisfy { $0.slack(c, t) >= -tolerance } }

        // The largest size: the best vertex of the programme over (c.x, c.y, t).
        var best: (centre: SIMD2<Double>, t: Double)?
        for i in constraints.indices {
            for j in (i + 1)..<constraints.count {
                for k in (j + 1)..<constraints.count {
                    let a = [constraints[i], constraints[j], constraints[k]]
                    let m = simd_double3x3(rows: a.map { SIMD3($0.n.x, $0.n.y, $0.k) })
                    guard abs(m.determinant) > 1e-12 else { continue }
                    let s = m.inverse * SIMD3(a[0].d, a[1].d, a[2].d)
                    let c = SIMD2(s.x, s.y)
                    guard s.z > 0, s.allFinite, feasible(c, s.z), s.z > best?.t ?? 0 else { continue }
                    best = (c, s.z)
                }
            }
        }
        guard let best else { throw invalid }
        let t = min(largestHalfHeight, best.t)

        // The nearest centre to `centre` at that size: `centre` itself, its foot on one constraint's line, or two lines' meeting.
        var candidates = [centre]
        let shifted = constraints.map { Constraint(n: $0.n, k: 0, d: $0.d - $0.k * t) }
        for a in shifted { candidates.append(centre - (dot(a.n, centre) - a.d) * a.n) }
        for i in shifted.indices {
            for j in (i + 1)..<shifted.count {
                let a = shifted[i], b = shifted[j]
                let det = a.n.x * b.n.y - a.n.y * b.n.x
                guard abs(det) > 1e-12 else { continue }
                candidates.append(SIMD2((a.d * b.n.y - a.n.y * b.d) / det, (a.n.x * b.d - a.d * b.n.x) / det))
            }
        }
        let chosen = candidates.filter { feasible($0, t) }.min { simd.distance_squared($0, centre) < simd.distance_squared($1, centre) }
            ?? best.centre
        return (chosen, SIMD2(ratio * t, t))
    }
}

private extension simd_double3x3 {
    /// The upper-left 2 × 2 block, row by row.
    var rows2x2: SIMD4<Double> { SIMD4(self[0][0], self[1][0], self[0][1], self[1][1]) }
}

private extension SIMD3 where Scalar == Double {
    var xy: SIMD2<Double> { SIMD2(x, y) }
    var allFinite: Bool { x.isFinite && y.isFinite && z.isFinite }
}
