import Foundation
import simd

/// How a picture's colours that its output space cannot hold come into it: after the film model, crop and resize, and before
/// Core Image converts the working space's display-linear light into the output space (docs/SPEC.md, Output).
///
/// A print's colours reach past sRGB, Display P3 and Adobe RGB, and the clip Core Image makes of each channel as it converts
/// turns their hue (19 degrees in CIELAB on the 2026-12-08 audit's samples into sRGB, 12 into Display P3) and folds a
/// saturated gradient onto the boundary. The mapping keeps each colour's Oklab hue and brings it in along a line toward a gray
/// of its own (Ottosson's adaptive focal point toward the hue's cusp, 2021), through ACES's gamut compression curve: a colour
/// inside `threshold` of the way from that gray to the space's boundary is left exactly as it is, and the part of the line
/// beyond it, out to where the line leaves Rec. 2020, is compressed into the rest of the way. So every colour the working space
/// holds lands inside the space, and a ramp in saturation stays a ramp. Measured with the alternatives in
/// `colour-fixes-20261208/output-gamut` (docs/provenance.md).
///
/// A frame keeps the mapping its recipe first recorded (`Recipe.Render.outputGamut`): a recipe made before it has none and
/// keeps the clip, bit for bit, so saved edits keep their look. Settings clip unless given the mapping; the app gives a frame
/// new to it the current one (`Recipe.outputGamut(of:)`). Light above paper white goes the same way as every other
/// colour, so a highlight that crosses the paper's white has no seam; a gray above it still comes out white, as the clip made it.
public enum OutputGamut: String, Sendable, Hashable, CaseIterable {
    /// Core Image's clip of each channel: every frame, recipe and develop made before the mapping (a render without
    /// `outputGamut`).
    case clip
    /// 2026-12-08-1: Oklab, the adaptive focal point toward the cusp at alpha 0.5, threshold 0.95, power 1.2, limit Rec. 2020.
    case v2026_12_08_1 = "2026-12-08-1"

    /// The same shoulder with a continuous inner boundary at the fold of the sRGB blue primary.
    case v2026_12_12_1 = "2026-12-12-1"

    /// What a new frame takes.
    public static let current = OutputGamut.v2026_12_12_1
    public static let currentVersion = current.rawValue
    /// Every mapping version this build renders, oldest first; the clip has none.
    public static let versions = [v2026_12_08_1.rawValue, v2026_12_12_1.rawValue]

    /// The mapping as a recipe names it (`Recipe.Render.outputGamut`), `nil` for the clip.
    public var version: String? { self == .clip ? nil : rawValue }

    /// The mapping named `version`, the clip for none, and `nil` for a version this build does not know.
    public init?(version: String?) {
        guard let version else { self = .clip; return }
        guard Self.versions.contains(version), let known = OutputGamut(rawValue: version) else { return nil }
        self = known
    }

    /// The numbers the mapping reads for `space`, `nil` for the clip.
    public func parameters(for space: OutputSpace) -> Parameters? {
        switch self {
        case .clip: return nil
        case .v2026_12_08_1: return Parameters.v2026_12_08_1[space]
        case .v2026_12_12_1:
            var parameters = Parameters.v2026_12_08_1[space]
            if space == .sRGB { parameters?.blueTangent = 1 }
            return parameters
        }
    }

    /// `rgb`, display-linear light in the working space, as it comes into `space`: the CPU reference of the GPU's stage
    /// (`OutputGamutStage`). The clip returns it as it is, for Core Image to clip.
    public func mapped(_ rgb: SIMD3<Float>, into space: OutputSpace) -> SIMD3<Float> {
        guard let parameters = parameters(for: space) else { return rgb }
        return Self.map(rgb, parameters)
    }
}

extension OutputGamut {
    /// What the mapping reads for one output space, laid out as the Metal kernel's `OutputGamutParameters` reads it, so the CPU
    /// reference and the GPU share one copy of every number.
    public struct Parameters: Sendable, Equatable {
        /// Linear Rec. 2020 to Oklab's LMS and back: Ottosson's M1 from Rec. 2020's XYZ, each row scaled to sum to 1, so the
        /// working space's white is LMS (1, 1, 1) and every gray has a = b = 0, as Presence's matrices do.
        public var lmsFromWorking: simd_float3x3
        public var workingFromLMS: simd_float3x3
        /// LMS to the output space's linear RGB, both at D65.
        public var spaceFromLMS: simd_float3x3
        /// Ottosson's M2, from the cube roots of LMS to L, a and b, and its inverse.
        public var labFromRoots: simd_float3x3
        public var rootsFromLab: simd_float3x3
        /// The share of the way from the focal gray to the space's boundary a colour keeps exactly.
        public var threshold: Float
        /// ACES's curve's power.
        public var power: Float
        /// How far a saturated colour's focal gray moves toward the cusp's lightness (Ottosson's alpha).
        public var alpha: Float
        /// The saturation (chroma over lightness) the cusp's search reaches: every hue leaves each space before it (0.693 at
        /// most, measured).
        public var saturationReach: Float
        /// How far the search for Rec. 2020's boundary reaches, as a multiple of the way to the space's: 3.23 at most into
        /// sRGB on 200,000 rays (measured). A line still inside Rec. 2020 there takes this for its limit.
        public var workingReach: Float
        /// Each search marches this many even steps to its first point outside, then halves the step between it and the last
        /// inside this many times: a march, so a line that leaves the space and comes back finds where it first left.
        public var marchSteps: Int32
        public var halvings: Int32
        public var blueTangent: Int32 = 0
    }

    // In sRGB near 264.2°, red as a function of C/L dips below zero and returns before green reaches
    // zero. Even a perfect first-root search would jump at the double root. Continue the red boundary
    // on its tangent at 264°, just before re-entry becomes possible, until it meets green = 0.
    // At L = 1 the first red zero is C = 0.579904. The gradient of linear red with respect to Lab
    // there, divided by its L component, gives the plane L + 23.37486 a − 0.722874 b = 0.
    // The reciprocal saturation limit is zero outside that arc. The GPU uses these same constants.
    static let blueStart: Float = -0.10452846 // cos(264°)
    static let blueNormal = SIMD2<Float>(23.37486, -0.72287405)

    static func blueLimit(_ hueA: Float, _ hueB: Float, _ p: Parameters) -> Float {
        guard p.blueTangent != 0, hueB < 0, hueA >= blueStart else { return 0 }
        let inverse = -(blueNormal.x * hueA + blueNormal.y * hueB)
        return inverse * p.saturationReach > 1 ? inverse : 0
    }

    /// The CPU reference: the Metal source (`ShaderSource.outputGamut`) step for step, so the two agree to rounding.
    static func map(_ rgb: SIMD3<Float>, _ p: Parameters) -> SIMD3<Float> {
        let lab = p.labFromRoots * cubeRoot(p.lmsFromWorking * rgb)
        let lightness = lab.x, chroma = (lab.y * lab.y + lab.z * lab.z).squareRoot()
        // A gray, and what is not light at all, as it is: Core Image clips a gray as it always has, white above white.
        guard chroma > 1e-5, lightness.isFinite, chroma.isFinite else { return rgb }
        let steps = Int(p.marchSteps), halvings = Int(p.halvings)

        // The hue's cusp: its most saturated colour at full lightness, then scaled to where its largest channel is 1.
        let hueA = lab.y / chroma, hueB = lab.z / chroma
        let white = p.rootsFromLab.columns.0
        let step = p.rootsFromLab.columns.1 * hueA + p.rootsFromLab.columns.2 * hueB
        func saturated(_ s: Float) -> SIMD3<Float> { p.spaceFromLMS * cube(white + s * step) }
        var lo: Float = 0, hi = p.saturationReach
        for i in 1...steps {
            let s = p.saturationReach * Float(i) / Float(steps)
            if saturated(s).min() < 0 { hi = s; break }
            lo = s
        }
        for _ in 0..<halvings {
            let mid = (lo + hi) * 0.5
            if saturated(mid).min() < 0 { hi = mid } else { lo = mid }
        }
        let blue = blueLimit(hueA, hueB, p)
        if blue > 0 { lo = min(lo, 1 / blue) }
        let cuspL = Foundation.cbrt(1 / saturated(lo).max())

        // The focal gray (Ottosson's adaptive L0 toward the cusp).
        let offset = lightness - cuspL
        let side: Float = offset > 0 ? 1 : (offset < 0 ? -1 : 0)
        let k = max(2 * (offset > 0 ? 1 - cuspL : cuspL), 1e-4)
        let e1 = 0.5 * k + abs(offset) + p.alpha * chroma / k
        let focal = min(max(cuspL + 0.5 * side * (e1 - max(e1 * e1 - 2 * k * abs(offset), 0).squareRoot()), 1e-4), 1 - 1e-4)

        // Along the line from the focal gray through the colour: `s` 1 is the colour.
        let toward = SIMD3<Float>(lightness - focal, lab.y, lab.z)
        func light(_ s: Float, _ matrix: simd_float3x3) -> SIMD3<Float> {
            matrix * cube(p.rootsFromLab * SIMD3<Float>(focal + s * toward.x, s * toward.y, s * toward.z))
        }
        func inside(_ v: SIMD3<Float>) -> Bool { v.min() >= 0 && v.max() <= 1 }
        var reach = 1 / p.threshold
        // Intersect the line with the same plane used for the cusp. Shorten the search only
        // when it would cross the plane, still checking for an earlier exit through another channel.
        if blue > 0 && reach * (chroma * blue - toward.x) > focal {
            reach = focal / (chroma * blue - toward.x)
        } else if inside(light(reach, p.spaceFromLMS)) { return rgb }
        lo = 0
        hi = reach
        for i in 1...steps {
            let s = reach * Float(i) / Float(steps)
            if !inside(light(s, p.spaceFromLMS)) { hi = s; break }
            lo = s
        }
        for _ in 0..<halvings {
            let mid = (lo + hi) * 0.5
            if inside(light(mid, p.spaceFromLMS)) { lo = mid } else { hi = mid }
        }
        let exit = max(lo, 1e-6)

        // Where the line leaves Rec. 2020, past the space's boundary: the limit that lands on it.
        let far = exit * p.workingReach
        var outer = far
        lo = exit
        hi = far
        for i in 1...steps {
            let s = exit + (far - exit) * Float(i) / Float(steps)
            if !inside(light(s, p.workingFromLMS)) { hi = s; outer = -1; break }
            lo = s
        }
        if outer < 0 {
            for _ in 0..<halvings {
                let mid = (lo + hi) * 0.5
                if inside(light(mid, p.workingFromLMS)) { lo = mid } else { hi = mid }
            }
            outer = lo
        }
        let limit = max(outer / exit, 1 + 1e-3)

        // ACES's curve on the share of the way to the boundary, `distance` 1 on it.
        let distance = 1 / exit, threshold = p.threshold, power = p.power
        let scale = (limit - threshold) / pow(pow((1 - threshold) / (limit - threshold), -power) - 1, 1 / power)
        let x = (distance - threshold) / scale
        let compressed = min(threshold + scale * x / pow(1 + pow(x, power), 1 / power), 1)
        let f = compressed / distance
        return p.workingFromLMS * cube(p.rootsFromLab * SIMD3<Float>(focal + f * toward.x, f * toward.y, f * toward.z))
    }

    private static func cube(_ v: SIMD3<Float>) -> SIMD3<Float> { v * v * v }

    private static func cubeRoot(_ v: SIMD3<Float>) -> SIMD3<Float> {
        SIMD3(Foundation.cbrt(v.x), Foundation.cbrt(v.y), Foundation.cbrt(v.z))
    }
}

extension OutputGamut.Parameters {
    /// 2026-12-08-1's, for each output space.
    static let v2026_12_08_1: [OutputSpace: OutputGamut.Parameters] = Dictionary(uniqueKeysWithValues: OutputSpace.allCases.map {
        ($0, OutputGamut.Parameters(space: $0, threshold: 0.95, power: 1.2, alpha: 0.5, saturationReach: 0.75, workingReach: 4,
                                    marchSteps: 8, halvings: 20))
    })

    init(space: OutputSpace, threshold: Float, power: Float, alpha: Float, saturationReach: Float, workingReach: Float,
         marchSteps: Int32, halvings: Int32) {
        let lms = Self.lmsFromRec2020
        let toSpace = Self.xyzFromRGB(space.primaries).inverse * Self.xyzFromRGB(Self.rec2020)
        self.init(lmsFromWorking: Self.single(lms), workingFromLMS: Self.single(lms.inverse),
                  spaceFromLMS: Self.single(toSpace * lms.inverse),
                  labFromRoots: Self.single(Self.m2), rootsFromLab: Self.single(Self.m2.inverse),
                  threshold: threshold, power: power, alpha: alpha, saturationReach: saturationReach, workingReach: workingReach,
                  marchSteps: marchSteps, halvings: halvings)
    }

    /// The CIE 1931 chromaticities of Rec. 2020's red, green and blue (ITU-R BT.2020).
    static let rec2020: [SIMD2<Double>] = [SIMD2(0.708, 0.292), SIMD2(0.170, 0.797), SIMD2(0.131, 0.046)]
    /// D65 as the bake has it (`argent_bake.spectral.D65_XY`), every space's white.
    static let d65 = SIMD2<Double>(0.3127, 0.3290)

    /// Linear RGB to XYZ for `primaries` at D65, equal RGB at D65's XYZ with Y 1.
    static func xyzFromRGB(_ primaries: [SIMD2<Double>]) -> simd_double3x3 {
        func xyz(_ xy: SIMD2<Double>) -> SIMD3<Double> { SIMD3(xy.x / xy.y, 1, (1 - xy.x - xy.y) / xy.y) }
        let columns = simd_double3x3(xyz(primaries[0]), xyz(primaries[1]), xyz(primaries[2]))
        let scale = columns.inverse * xyz(d65)
        return simd_double3x3(columns.columns.0 * scale.x, columns.columns.1 * scale.y, columns.columns.2 * scale.z)
    }

    /// Ottosson's M1 (XYZ to LMS) from Rec. 2020, each row scaled to sum to 1.
    static let lmsFromRec2020: simd_double3x3 = {
        let m1 = simd_double3x3(rows: [SIMD3(0.8189330101, 0.3618667424, -0.1288597137),
                                       SIMD3(0.0329845436, 0.9293118715, 0.0361456387),
                                       SIMD3(0.0482003018, 0.2643662691, 0.6338517070)])
        let rows = (m1 * xyzFromRGB(rec2020)).transpose
        return simd_double3x3(rows: [rows.columns.0 / rows.columns.0.sum(), rows.columns.1 / rows.columns.1.sum(),
                                     rows.columns.2 / rows.columns.2.sum()])
    }()

    /// Ottosson's M2: the cube roots of LMS to L, a and b.
    static let m2 = simd_double3x3(rows: [SIMD3(0.2104542553, 0.7936177850, -0.0040720468),
                                          SIMD3(1.9779984951, -2.4285922050, 0.4505937099),
                                          SIMD3(0.0259040371, 0.7827717662, -0.8086757660)])

    private static func single(_ m: simd_double3x3) -> simd_float3x3 {
        simd_float3x3(SIMD3<Float>(m.columns.0), SIMD3<Float>(m.columns.1), SIMD3<Float>(m.columns.2))
    }
}

extension OutputSpace {
    /// The CIE 1931 chromaticities of the space's red, green and blue; every space's white is D65.
    var primaries: [SIMD2<Double>] {
        switch self {
        case .sRGB: return [SIMD2(0.64, 0.33), SIMD2(0.30, 0.60), SIMD2(0.15, 0.06)]
        case .displayP3: return [SIMD2(0.680, 0.320), SIMD2(0.265, 0.690), SIMD2(0.150, 0.060)]
        case .adobeRGB: return [SIMD2(0.64, 0.33), SIMD2(0.21, 0.71), SIMD2(0.15, 0.06)]
        }
    }
}
