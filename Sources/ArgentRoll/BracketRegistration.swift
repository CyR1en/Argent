import Accelerate
import ArgentCore
import Foundation
import simd

/// Step 2 of the merge law and the measured half of step 1 (docs/bracket-merge-plan.md section 3.3): one
/// homography from the base to a member, and the member's exposure over the base's as the pixels say it.
///
/// It runs on two decodes of one size, 2048 pixels long, before the lens stage. The coarse fit comes from
/// `SceneColorFeatures`' corners on log luminance at a quarter of that size, where an exposure change is a
/// constant, matched and then held to a similarity by RANSAC; the fine fit is a homography and an exposure
/// offset refined by Gauss-Newton on log luminance at a quarter, a half and the whole size (Lucas and Kanade's
/// alignment), over the edges of the pixels both frames hold well. A fit that moves no corner of the frame by more than
/// `Constants.identityPixels` is stored as exact identity, so a bracket on a tripod is never resampled.
public enum BracketRegistration {
    public static let version = 1

    public struct Fit: Sendable, Equatable {
        /// 9, row-major: the base's normalised coordinates to the member's, as `BracketMerge.Member.toMember`.
        public var toMember: [Double]
        /// The member's exposure over the base's, in stops, over the pixels both frames hold well.
        public var measuredStops: Double
        /// Pixels at the size fitted: the root mean square of what is left of the fit in tiles across the frame,
        /// each tile's own shift after it.
        public var residual: Double
        /// Within `Constants.identityPixels` everywhere: stored as exact identity.
        public var isIdentity: Bool

        public init(toMember: [Double], measuredStops: Double, residual: Double, isIdentity: Bool) {
            self.toMember = toMember
            self.measuredStops = measuredStops
            self.residual = residual
            self.isIdentity = isIdentity
        }
    }

    public enum Failure: Error, Equatable {
        case differentScene
        case exposureDisagrees(header: Double, measured: Double)
    }

    public enum Constants {
        /// A fit this close to identity everywhere is exact identity (the plan, section 5.2).
        public static let identityPixels = 0.1
        /// A measured exposure this far from the headers' refuses the member (the plan, section 3.3, *proposed*).
        public static let exposureTolerance = 0.3
        /// Corners are found at a quarter of the fitted size, 512 pixels long: `SceneColorFeatures`' windows are
        /// pixels of a small picture (its other users give it 1440 and less), and the fine fit takes over from
        /// there. Chosen.
        static let featureFactor = 4
        /// RANSAC's inlier distance at the feature size: two pixels, inside `SceneColorRegistration`'s three at
        /// 1440, since a bracket's frames differ by exposure alone. Chosen.
        static let inlierPixels: Float = 2
        /// Fewer agreeing corners than this is not one scene. Chosen: twelve, so a chance agreement of a few
        /// repeated textures cannot pass.
        static let minimumInliers = 12
        /// A hand-held bracket turns and zooms far less than this; a fit beyond it is another picture. Chosen.
        static let maximumTurn: Float = 10 * .pi / 180
        static let maximumZoom: Float = 0.1
        /// A pixel is held well when it is under 0.8 of its clip (G1's trusted range, `BracketMerge.Law.trustEnd`)
        /// and over 5 stops under mid-gray in its own light, where its modelled noise is under 6 percent at ISO 100
        /// to 800. Chosen.
        static let heldClip: Float = 0.8
        static let heldFloor: Float = 0.18 / 32
        /// Log luminance is floored 10 stops under mid-gray, under every pixel held well at the base's exposure.
        static let logFloor: Float = 0.18 / 1024
        /// Under this share of the frame held well by both, or a median disagreement over this many stops after
        /// the fit, the frames are not one scene. Chosen.
        static let minimumOverlap: Float = 0.25
        static let maximumDisagreement: Float = 0.25
        /// Gauss-Newton's robust weight: residuals past this many stops weigh less (Huber), so movement and
        /// noise do not pull the fit. Chosen.
        static let huberStops: Float = 0.1
        /// The fit reads the base's pixels with an edge: log luminance changing by more than this a pixel. Flat
        /// pixels say nothing of where they lie. Chosen.
        static let edge: Float = 0.02
        /// Gauss-Newton reads about this many pixels a level, on a grid, before it keeps the edges: thousands of
        /// edges fix eight parameters to a hundredth of a pixel. Chosen for speed.
        static let samplesPerLevel = 40_000
    }

    public static func fit(member: LinearFrame, to base: LinearFrame, headerStops: Double,
                           baseISO: Double? = nil, memberISO: Double? = nil, model: String? = nil) throws -> Fit {
        guard member.width == base.width, member.height == base.height else { throw Failure.differentScene }
        let factor = Constants.featureFactor
        let (basePlane, baseCorners) = prepare(ExposureAnalyzer.pixels(of: base.texture), width: base.width, height: base.height,
                                               gain: 1, clip: clipLevel(of: base, iso: baseISO, model: model), factor: factor)
        let (memberPlane, memberCorners) = prepare(ExposureAnalyzer.pixels(of: member.texture), width: member.width,
                                                   height: member.height, gain: Float(exp2(-headerStops)),
                                                   clip: clipLevel(of: member, iso: memberISO, model: model), factor: factor)

        // Coarse: corners at a quarter of the size, a similarity by RANSAC.
        let matches = SceneColorFeatures(baseCorners, stopped: { false }).matches(SceneColorFeatures(memberCorners, stopped: { false }))
        guard let similarity = consensus(matches) else { throw Failure.differentScene }

        // Fine: Gauss-Newton on log luminance, a quarter, a half and the whole size.
        let baseHalf = basePlane.halved(), memberHalf = memberPlane.halved()
        let levels = [(baseHalf.halved(), memberHalf.halved(), 10), (baseHalf, memberHalf, 6), (basePlane, memberPlane, 4)]
        var h = Homography(similarity: similarity, scale: 1).atScale(Double(levels[0].0.width) / Double(baseCorners.width))
        var offset: Float = 0
        for (index, level) in levels.enumerated() {
            if index > 0 { h = h.atScale(Double(level.0.width) / Double(levels[index - 1].0.width)) }
            refine(&h, offset: &offset, base: level.0, member: level.1, iterations: level.2)
        }
        // The last level's size is the base's own.
        h = h.atScale(Double(base.width) / Double(basePlane.width))

        // One scene: enough held by both, agreeing once fitted.
        let agreement = basePlane.agreement(memberPlane, through: h)
        guard agreement.overlap >= Constants.minimumOverlap,
              agreement.disagreement <= Constants.maximumDisagreement else { throw Failure.differentScene }
        let measured = headerStops + Double(agreement.medianStops)
        if abs(measured - headerStops) > Constants.exposureTolerance {
            throw Failure.exposureDisagrees(header: headerStops, measured: measured)
        }

        let width = Double(base.width), height = Double(base.height)
        let corners = [SIMD2<Double>(0, 0), SIMD2(width - 1, 0), SIMD2(0, height - 1), SIMD2(width - 1, height - 1)]
        let reach = corners.map { simd_distance(h.apply($0), $0) }.max() ?? 0
        let isIdentity = reach <= Constants.identityPixels
        let residual = isIdentity ? 0 : basePlane.residual(memberPlane, through: h)
        return Fit(toMember: isIdentity ? BracketMerge.Member.identity : h.normalised(width: width, height: height),
                   measuredStops: measured, residual: residual, isIdentity: isIdentity)
    }

    /// A decode's plane at the base's exposure, and its picture `factor` times smaller for corners.
    static func prepare(_ pixels: [Float16], width: Int, height: Int, gain: Float, clip: Float,
                        factor: Int) -> (Plane, SceneColorRaster) {
        let n = width * height
        var rgba = [Float](repeating: 0, count: 4 * n)
        pixels.withUnsafeBufferPointer { source in
            rgba.withUnsafeMutableBufferPointer { target in
                var s = vImage_Buffer(data: UnsafeMutableRawPointer(mutating: source.baseAddress!), height: 1,
                                      width: vImagePixelCount(4 * n), rowBytes: 8 * n)
                var t = vImage_Buffer(data: target.baseAddress!, height: 1, width: vImagePixelCount(4 * n), rowBytes: 16 * n)
                vImageConvert_Planar16FtoPlanarF(&s, &t, vImage_Flags(kvImageNoFlags))
            }
        }
        // Luminance, and the clip level: the largest of the camera channels behind each pixel.
        let length = vDSP_Length(n)
        var light = [Float](repeating: 0, count: n), level = light, channel = light
        let basis = BracketMerge.clipBasis.transpose
        rgba.withUnsafeBufferPointer { v in
            light.withUnsafeMutableBufferPointer { y in
                level.withUnsafeMutableBufferPointer { l in
                    channel.withUnsafeMutableBufferPointer { c in
                        let r = v.baseAddress!, y = y.baseAddress!, l = l.baseAddress!, c = c.baseAddress!
                        func combine(_ k: SIMD3<Float>, into out: UnsafeMutablePointer<Float>) {
                            var (k0, k1, k2) = (k.x, k.y, k.z)
                            vDSP_vsmul(r, 4, &k0, out, 1, length)
                            vDSP_vsma(r + 1, 4, &k1, out, 1, out, 1, length)
                            vDSP_vsma(r + 2, 4, &k2, out, 1, out, 1, length)
                        }
                        combine(Rec2020.luma, into: y)
                        combine(basis[0], into: l)
                        combine(basis[1], into: c)
                        vDSP_vmax(l, 1, c, 1, l, 1, length)
                        combine(basis[2], into: c)
                        vDSP_vmax(l, 1, c, 1, l, 1, length)
                    }
                }
            }
        }
        var held = [UInt8](repeating: 0, count: n)
        let limit = Constants.heldClip * clip, floor = Constants.heldFloor
        var log = [Float](repeating: 0, count: n)
        var g = gain
        light.withUnsafeBufferPointer { y in
            level.withUnsafeBufferPointer { l in
                held.withUnsafeMutableBufferPointer { out in
                    let y = y.baseAddress!, l = l.baseAddress!, o = out.baseAddress!
                    for i in 0..<n where l[i] < limit && y[i] > floor { o[i] = 1 }
                }
            }
            log.withUnsafeMutableBufferPointer { out in
                var least = Constants.logFloor, count = Int32(n)
                let o = out.baseAddress!
                vDSP_vsmul(y.baseAddress!, 1, &g, o, 1, length)
                vDSP_vthr(o, 1, &least, o, 1, length)
                vvlog2f(o, o, &count)
            }
        }

        // The picture for corners, at the base's exposure.
        let w = width / factor, h = height / factor
        var small = [Float](repeating: 0, count: 4 * w * h)
        rgba.withUnsafeMutableBufferPointer { source in
            vDSP_vsmul(source.baseAddress!, 1, &g, source.baseAddress!, 1, vDSP_Length(4 * n))
            small.withUnsafeMutableBufferPointer { target in
                var s = vImage_Buffer(data: source.baseAddress!, height: vImagePixelCount(height), width: vImagePixelCount(width),
                                      rowBytes: 16 * width)
                var t = vImage_Buffer(data: target.baseAddress!, height: vImagePixelCount(h), width: vImagePixelCount(w), rowBytes: 16 * w)
                vImageScale_ARGBFFFF(&s, &t, nil, vImage_Flags(kvImageEdgeExtend))
            }
        }
        var halves = [Float16](repeating: 0, count: 4 * w * h)
        small.withUnsafeMutableBufferPointer { source in
            halves.withUnsafeMutableBufferPointer { target in
                var s = vImage_Buffer(data: source.baseAddress!, height: 1, width: vImagePixelCount(4 * w * h), rowBytes: 16 * w * h)
                var t = vImage_Buffer(data: target.baseAddress!, height: 1, width: vImagePixelCount(4 * w * h), rowBytes: 8 * w * h)
                vImageConvert_PlanarFtoPlanar16F(&s, &t, vImage_Flags(kvImageNoFlags))
            }
        }
        return (Plane(width: width, height: height, log: log, held: held), SceneColorRaster(width: w, height: h, pixels: halves))
    }

    /// The clip of the frame's raw mode, from its pins, or the uncompressed mode's, scaled below ISO 100 as
    /// `BodyProfile.clip(for:iso:)` scales it.
    static func clipLevel(of frame: LinearFrame, iso: Double? = nil, model: String? = nil) -> Float {
        let body = model.flatMap(BodyProfile.named) ?? .a7IV
        let fallback = body.modes.first?.clip ?? BracketMerge.neutralClip
        let clip = frame.pins?.rawMode.flatMap { name in body.modes.first { $0.name == name }?.clip } ?? fallback
        let lowISOStops = ExposureAnchor.gainStops(iso: iso.map(Float.init)) - ExposureAnchor.gainStops()
        return clip * exp2(lowISOStops)
    }

    // MARK: Coarse

    struct Similarity {
        var rotation: SIMD2<Float>
        var translation: SIMD2<Float>
        func point(_ p: SIMD2<Float>) -> SIMD2<Float> {
            SIMD2(rotation.x * p.x - rotation.y * p.y, rotation.y * p.x + rotation.x * p.y) + translation
        }

        /// The least-squares similarity taking each `a` to its `b`.
        init?(_ pairs: [(a: SIMD2<Float>, b: SIMD2<Float>)]) {
            guard pairs.count >= 2 else { return nil }
            let n = Float(pairs.count)
            let ca = pairs.reduce(SIMD2<Float>.zero) { $0 + $1.a } / n, cb = pairs.reduce(SIMD2<Float>.zero) { $0 + $1.b } / n
            var dot: Float = 0, cross: Float = 0, energy: Float = 0
            for pair in pairs {
                let p = pair.a - ca, q = pair.b - cb
                dot += simd_dot(p, q)
                cross += p.x * q.y - p.y * q.x
                energy += simd_length_squared(p)
            }
            guard energy > 1 else { return nil }
            rotation = SIMD2(dot, cross) / energy
            translation = cb - SIMD2(rotation.x * ca.x - rotation.y * ca.y, rotation.y * ca.x + rotation.x * ca.y)
        }

        var plausible: Bool {
            let zoom = simd_length(rotation), turn = abs(atan2(rotation.y, rotation.x))
            return abs(zoom - 1) <= Constants.maximumZoom && turn <= Constants.maximumTurn
        }
    }

    /// The similarity most matched corners agree on, within the inlier distance, refitted to all of them.
    static func consensus(_ matches: [SceneColorFeatures.Match]) -> Similarity? {
        let pairs = matches.map { (a: $0.a.position, b: $0.b.position) }
        guard pairs.count >= Constants.minimumInliers else { return nil }
        let tolerance = Constants.inlierPixels * Constants.inlierPixels
        func agreeing(_ model: Similarity) -> [Int] {
            pairs.indices.filter { simd_distance_squared(model.point(pairs[$0].a), pairs[$0].b) <= tolerance }
        }
        var best: [Int] = []
        // Matches come best first; every pair of the first 64 that stands apart is a hypothesis.
        let head = Array(pairs.indices.prefix(64))
        for i in head {
            for j in head where j > i && simd_distance_squared(pairs[i].a, pairs[j].a) > 32 * 32 {
                guard let model = Similarity([pairs[i], pairs[j]]), model.plausible else { continue }
                let support = agreeing(model)
                if support.count > best.count { best = support }
            }
        }
        guard best.count >= Constants.minimumInliers, var model = Similarity(best.map { pairs[$0] }) else { return nil }
        for _ in 0..<2 {
            let support = agreeing(model)
            guard support.count >= Constants.minimumInliers, let refit = Similarity(support.map { pairs[$0] }) else { return nil }
            model = refit
        }
        return model.plausible ? model : nil
    }

    // MARK: Homography

    /// A homography in pixel coordinates (a pixel's centre is its whole-number index), base to member.
    struct Homography {
        var m: simd_double3x3

        init(_ m: simd_double3x3) { self.m = m }

        /// A similarity fitted at `1 / scale` of the size, at full size.
        init(similarity: Similarity, scale s: Float) {
            let r = SIMD2<Double>(similarity.rotation), t = SIMD2<Double>(similarity.translation), k = Double(s)
            // x' = (x + 0.5) / k - 0.5;  y = k (R x' + t + 0.5) - 0.5.
            let small = simd_double3x3(rows: [SIMD3(r.x, -r.y, t.x), SIMD3(r.y, r.x, t.y), SIMD3(0, 0, 1)])
            let toSmall = simd_double3x3(rows: [SIMD3(1 / k, 0, 0.5 / k - 0.5), SIMD3(0, 1 / k, 0.5 / k - 0.5), SIMD3(0, 0, 1)])
            m = toSmall.inverse * small * toSmall
        }

        func apply(_ p: SIMD2<Double>) -> SIMD2<Double> {
            let v = m * SIMD3(p.x, p.y, 1)
            return SIMD2(v.x, v.y) / v.z
        }

        /// The same map on a picture `k` times the size.
        func atScale(_ k: Double) -> Homography {
            let to = simd_double3x3(rows: [SIMD3(k, 0, 0.5 * k - 0.5), SIMD3(0, k, 0.5 * k - 0.5), SIMD3(0, 0, 1)])
            return Homography(to * m * to.inverse)
        }

        /// Row-major, in normalised coordinates: 0 to 1 across the width and height, origin at the texture's origin.
        func normalised(width: Double, height: Double) -> [Double] {
            let toPixels = simd_double3x3(rows: [SIMD3(width, 0, -0.5), SIMD3(0, height, -0.5), SIMD3(0, 0, 1)])
            var n = toPixels.inverse * m * toPixels
            n = n * (1 / n[2][2])
            return [n[0][0], n[1][0], n[2][0], n[0][1], n[1][1], n[2][1], n[0][2], n[1][2], n[2][2]]
        }
    }

    /// Refines `h` and a constant offset of log luminance by Gauss-Newton over the base's held pixels with an
    /// edge, on a grid of about `Constants.samplesPerLevel`. The eight parameters are the homography's in
    /// centred coordinates, half the long side to one, so they stand on one scale.
    static func refine(_ h: inout Homography, offset: inout Float, base: Plane, member: Plane, iterations: Int) {
        let cx = Double(base.width - 1) / 2, cy = Double(base.height - 1) / 2, s = Double(max(base.width, base.height)) / 2
        let center = simd_double3x3(rows: [SIMD3(1 / s, 0, -cx / s), SIMD3(0, 1 / s, -cy / s), SIMD3(0, 0, 1)])
        var c = center * h.m * center.inverse
        c = c * (1 / c[2][2])
        let step = max(1, Int((Double(base.width * base.height) / Double(Constants.samplesPerLevel)).squareRoot().rounded(.up)))
        let samples = base.edges(step: step)
        let mw = Double(member.width - 1), mh = Double(member.height - 1)
        member.log.withUnsafeBufferPointer { ml in
            member.held.withUnsafeBufferPointer { mheld in
                base.log.withUnsafeBufferPointer { bl in
                    let m = Sampler(values: ml.baseAddress!, held: mheld.baseAddress!, width: member.width, height: member.height)
                    let b = bl.baseAddress!
                    var j = [Double](repeating: 0, count: 9)
                    for _ in 0..<iterations {
                        var normal = [Double](repeating: 0, count: 81), right = [Double](repeating: 0, count: 9)
                        for i in samples {
                            let x = i % base.width, y = i / base.width
                            let u = (Double(x) - cx) / s, v = (Double(y) - cy) / s
                            let w = c * SIMD3(u, v, 1)
                            let d = 1 / w.z
                            let mu = w.x * d, mv = w.y * d
                            let px = mu * s + cx, py = mv * s + cy
                            guard px >= 1, py >= 1, px <= mw - 1, py <= mh - 1, m.held(px, py) else { continue }
                            let r = Double(m.value(px, py) - b[i] - offset)
                            let weight = abs(r) <= Double(Constants.huberStops) ? 1 : Double(Constants.huberStops) / abs(r)
                            // Through the pixel's gradient in centred units; the offset lowers the residual.
                            let g = m.gradient(px, py)
                            let gx = Double(g.x) * s, gy = Double(g.y) * s, along = gx * mu + gy * mv
                            j[0] = gx * u * d; j[1] = gx * v * d; j[2] = gx * d
                            j[3] = gy * u * d; j[4] = gy * v * d; j[5] = gy * d
                            j[6] = -along * u * d; j[7] = -along * v * d; j[8] = -1
                            for a in 0..<9 {
                                let wa = weight * j[a]
                                right[a] -= wa * r
                                for k in a..<9 { normal[a * 9 + k] += wa * j[k] }
                            }
                        }
                        for a in 0..<9 { for k in 0..<a { normal[a * 9 + k] = normal[k * 9 + a] } }
                        guard let delta = solve(normal, right) else { break }
                        c[0][0] += delta[0]; c[1][0] += delta[1]; c[2][0] += delta[2]
                        c[0][1] += delta[3]; c[1][1] += delta[4]; c[2][1] += delta[5]
                        c[0][2] += delta[6]; c[1][2] += delta[7]
                        offset += Float(delta[8])
                        // Under a hundredth of a pixel at the frame's edge: done.
                        let move = (abs(delta[0]) + abs(delta[1]) + abs(delta[2]) + abs(delta[3]) + abs(delta[4]) + abs(delta[5])
                            + abs(delta[6]) + abs(delta[7])) * s
                        if move < 0.01 { break }
                    }
                }
            }
        }
        h = Homography(center.inverse * c * center)
    }

    /// Bilinear reads of a plane through a raw pointer.
    struct Sampler {
        let values: UnsafePointer<Float>
        let heldValues: UnsafePointer<UInt8>
        let width: Int
        let height: Int

        init(values: UnsafePointer<Float>, held: UnsafePointer<UInt8>, width: Int, height: Int) {
            self.values = values
            heldValues = held
            self.width = width
            self.height = height
        }

        func value(_ x: Double, _ y: Double) -> Float {
            let x0 = min(Int(x), width - 2), y0 = min(Int(y), height - 2)
            let fx = Float(x - Double(x0)), fy = Float(y - Double(y0))
            let p = values + y0 * width + x0
            let top = p[0] + (p[1] - p[0]) * fx
            let bottom = p[width] + (p[width + 1] - p[width]) * fx
            return top + (bottom - top) * fy
        }

        /// Central differences of the bilinear surface, a pixel either side.
        func gradient(_ x: Double, _ y: Double) -> SIMD2<Float> {
            SIMD2(value(x + 1, y) - value(x - 1, y), value(x, y + 1) - value(x, y - 1)) / 2
        }

        func held(_ x: Double, _ y: Double) -> Bool {
            heldValues[min(Int(y.rounded()), height - 1) * width + min(Int(x.rounded()), width - 1)] != 0
        }
    }

    /// Gaussian elimination with partial pivoting, or `nil` for a singular system.
    static func solve(_ a: [Double], _ b: [Double]) -> [Double]? {
        let n = b.count
        var m = a, r = b
        for col in 0..<n {
            let pivot = (col..<n).max { abs(m[$0 * n + col]) < abs(m[$1 * n + col]) }!
            guard abs(m[pivot * n + col]) > 1e-12 else { return nil }
            if pivot != col {
                for k in 0..<n { m.swapAt(col * n + k, pivot * n + k) }
                r.swapAt(col, pivot)
            }
            for row in (col + 1)..<n {
                let f = m[row * n + col] / m[col * n + col]
                guard f != 0 else { continue }
                for k in col..<n { m[row * n + k] -= f * m[col * n + k] }
                r[row] -= f * r[col]
            }
        }
        var x = [Double](repeating: 0, count: n)
        for row in stride(from: n - 1, through: 0, by: -1) {
            var sum = r[row]
            for k in (row + 1)..<n { sum -= m[row * n + k] * x[k] }
            x[row] = sum / m[row * n + row]
        }
        return x
    }

    // MARK: Planes

    /// A decode's log luminance at the base's exposure, and which pixels it holds well.
    struct Plane {
        let width: Int
        let height: Int
        let log: [Float]
        let held: [UInt8]

        /// Half the size: log luminance averaged, held where all four were.
        func halved() -> Plane {
            let w = width / 2, h = height / 2
            var log = [Float](repeating: 0, count: w * h), held = [UInt8](repeating: 0, count: w * h)
            self.log.withUnsafeBufferPointer { l in
                self.held.withUnsafeBufferPointer { k in
                    log.withUnsafeMutableBufferPointer { lo in
                        held.withUnsafeMutableBufferPointer { ko in
                            let l = l.baseAddress!, k = k.baseAddress!, lo = lo.baseAddress!, ko = ko.baseAddress!
                            for y in 0..<h {
                                for x in 0..<w {
                                    let i = 2 * y * width + 2 * x
                                    lo[y * w + x] = (l[i] + l[i + 1] + l[i + width] + l[i + width + 1]) / 4
                                    ko[y * w + x] = k[i] & k[i + 1] & k[i + width] & k[i + width + 1]
                                }
                            }
                        }
                    }
                }
            }
            return Plane(width: w, height: h, log: log, held: held)
        }

        /// The held pixels on a grid of `step` with an edge to them.
        func edges(step: Int) -> [Int] {
            var out: [Int] = []
            let least = 4 * Constants.edge * Constants.edge
            log.withUnsafeBufferPointer { l in
                held.withUnsafeBufferPointer { k in
                    let l = l.baseAddress!, k = k.baseAddress!
                    for y in Swift.stride(from: 1, to: height - 1, by: step) {
                        for x in Swift.stride(from: 1, to: width - 1, by: step) {
                            let i = y * width + x
                            let gx = l[i + 1] - l[i - 1], gy = l[i + width] - l[i - width]
                            if k[i] != 0, gx * gx + gy * gy > least { out.append(i) }
                        }
                    }
                }
            }
            return out
        }

        /// Over the pixels both hold well once the member is read through `h`, on a grid of four: their share of
        /// the frame, the median difference of log luminance (the member's exposure over the headers'), and the
        /// median distance from it.
        func agreement(_ member: Plane, through h: Homography) -> (overlap: Float, medianStops: Float, disagreement: Float) {
            var differences: [Float] = []
            var cells = 0
            let mw = Double(member.width - 1), mh = Double(member.height - 1)
            member.log.withUnsafeBufferPointer { ml in
                member.held.withUnsafeBufferPointer { mk in
                    log.withUnsafeBufferPointer { l in
                        held.withUnsafeBufferPointer { k in
                            let m = Sampler(values: ml.baseAddress!, held: mk.baseAddress!, width: member.width, height: member.height)
                            let l = l.baseAddress!, k = k.baseAddress!
                            for y in Swift.stride(from: 0, to: height, by: 4) {
                                for x in Swift.stride(from: 0, to: width, by: 4) {
                                    cells += 1
                                    let i = y * width + x
                                    guard k[i] != 0 else { continue }
                                    let p = h.apply(SIMD2(Double(x), Double(y)))
                                    guard p.x >= 0, p.y >= 0, p.x <= mw, p.y <= mh, m.held(p.x, p.y) else { continue }
                                    differences.append(m.value(p.x, p.y) - l[i])
                                }
                            }
                        }
                    }
                }
            }
            guard !differences.isEmpty else { return (0, 0, .infinity) }
            let median = Self.median(differences)
            var spread = differences
            spread.withUnsafeMutableBufferPointer { d in
                var negative = -median
                vDSP_vsadd(d.baseAddress!, 1, &negative, d.baseAddress!, 1, vDSP_Length(d.count))
                vDSP_vabs(d.baseAddress!, 1, d.baseAddress!, 1, vDSP_Length(d.count))
            }
            return (Float(differences.count) / Float(cells), median, Self.median(spread))
        }

        /// What a tile-by-tile shift finds left of the fit, root mean square over a 4 by 3 grid of tiles with
        /// texture enough to say, in pixels, read on a grid of four.
        func residual(_ member: Plane, through h: Homography) -> Double {
            var squares: [Double] = []
            let mw = Double(member.width - 1), mh = Double(member.height - 1)
            member.log.withUnsafeBufferPointer { ml in
                member.held.withUnsafeBufferPointer { mk in
                    log.withUnsafeBufferPointer { l in
                        let m = Sampler(values: ml.baseAddress!, held: mk.baseAddress!, width: member.width, height: member.height)
                        let l = l.baseAddress!, all = edges(step: 4)
                        for ty in 0..<3 {
                            for tx in 0..<4 {
                                let x0 = tx * width / 4, x1 = (tx + 1) * width / 4, y0 = ty * height / 3, y1 = (ty + 1) * height / 3
                                let points = all.filter {
                                    let x = $0 % width, y = $0 / width
                                    return x >= x0 && x < x1 && y >= y0 && y < y1
                                }
                                // A tile with fewer edges than this says little of its shift. Chosen.
                                guard points.count > 200 else { continue }
                                var shift = SIMD2<Double>.zero, offset: Double = 0, solved = true
                                for _ in 0..<4 {
                                    var n = [Double](repeating: 0, count: 9), r = [Double](repeating: 0, count: 3)
                                    for i in points {
                                        let p = h.apply(SIMD2(Double(i % width), Double(i / width))) + shift
                                        guard p.x >= 1, p.y >= 1, p.x <= mw - 1, p.y <= mh - 1, m.held(p.x, p.y) else { continue }
                                        let g = m.gradient(p.x, p.y)
                                        let e = Double(m.value(p.x, p.y) - l[i]) - offset
                                        let j = SIMD3(Double(g.x), Double(g.y), -1)
                                        for a in 0..<3 {
                                            r[a] -= j[a] * e
                                            for b in 0..<3 { n[a * 3 + b] += j[a] * j[b] }
                                        }
                                    }
                                    guard let d = BracketRegistration.solve(n, r) else { solved = false; break }
                                    shift += SIMD2(d[0], d[1])
                                    offset += d[2]
                                }
                                if solved { squares.append(simd_length_squared(shift)) }
                            }
                        }
                    }
                }
            }
            guard !squares.isEmpty else { return 0 }
            return (squares.reduce(0, +) / Double(squares.count)).squareRoot()
        }

        static func median(_ values: [Float]) -> Float {
            var sorted = values
            vDSP_vsort(&sorted, vDSP_Length(sorted.count), 1)
            return sorted[sorted.count / 2]
        }
    }
}
