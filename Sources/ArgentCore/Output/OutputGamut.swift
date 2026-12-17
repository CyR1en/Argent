import Foundation
import simd

public enum OutputGamut: String, Sendable, Hashable, CaseIterable {
    case clip
    case v2026_12_08_1 = "2026-12-08-1"

    case v2026_12_12_1 = "2026-12-12-1"

    public static let current = OutputGamut.v2026_12_12_1
    public static let currentVersion = current.rawValue
    public static let versions = [v2026_12_08_1.rawValue, v2026_12_12_1.rawValue]

    public var version: String? { self == .clip ? nil : rawValue }

    public init?(version: String?) {
        guard let version else { self = .clip; return }
        guard Self.versions.contains(version), let known = OutputGamut(rawValue: version) else { return nil }
        self = known
    }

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

    public func mapped(_ rgb: SIMD3<Float>, into space: OutputSpace) -> SIMD3<Float> {
        guard let parameters = parameters(for: space) else { return rgb }
        return Self.map(rgb, parameters)
    }
}

extension OutputGamut {
    public struct Parameters: Sendable, Equatable {
        public var lmsFromWorking: simd_float3x3
        public var workingFromLMS: simd_float3x3
        public var spaceFromLMS: simd_float3x3
        public var labFromRoots: simd_float3x3
        public var rootsFromLab: simd_float3x3
        public var threshold: Float
        public var power: Float
        public var alpha: Float
        public var saturationReach: Float
        public var workingReach: Float
        public var marchSteps: Int32
        public var halvings: Int32
        public var blueTangent: Int32 = 0
    }

    static let blueStart: Float = -0.10452846
    static let blueNormal = SIMD2<Float>(23.37486, -0.72287405)

    static func blueLimit(_ hueA: Float, _ hueB: Float, _ p: Parameters) -> Float {
        guard p.blueTangent != 0, hueB < 0, hueA >= blueStart else { return 0 }
        let inverse = -(blueNormal.x * hueA + blueNormal.y * hueB)
        return inverse * p.saturationReach > 1 ? inverse : 0
    }

    static func map(_ rgb: SIMD3<Float>, _ p: Parameters) -> SIMD3<Float> {
        let lab = p.labFromRoots * cubeRoot(p.lmsFromWorking * rgb)
        let lightness = lab.x, chroma = (lab.y * lab.y + lab.z * lab.z).squareRoot()
        guard chroma > 1e-5, lightness.isFinite, chroma.isFinite else { return rgb }
        let steps = Int(p.marchSteps), halvings = Int(p.halvings)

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

        let offset = lightness - cuspL
        let side: Float = offset > 0 ? 1 : (offset < 0 ? -1 : 0)
        let k = max(2 * (offset > 0 ? 1 - cuspL : cuspL), 1e-4)
        let e1 = 0.5 * k + abs(offset) + p.alpha * chroma / k
        let focal = min(max(cuspL + 0.5 * side * (e1 - max(e1 * e1 - 2 * k * abs(offset), 0).squareRoot()), 1e-4), 1 - 1e-4)

        let toward = SIMD3<Float>(lightness - focal, lab.y, lab.z)
        func light(_ s: Float, _ matrix: simd_float3x3) -> SIMD3<Float> {
            matrix * cube(p.rootsFromLab * SIMD3<Float>(focal + s * toward.x, s * toward.y, s * toward.z))
        }
        func inside(_ v: SIMD3<Float>) -> Bool { v.min() >= 0 && v.max() <= 1 }
        var reach = 1 / p.threshold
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

    static let rec2020: [SIMD2<Double>] = [SIMD2(0.708, 0.292), SIMD2(0.170, 0.797), SIMD2(0.131, 0.046)]
    static let d65 = SIMD2<Double>(0.3127, 0.3290)

    static func xyzFromRGB(_ primaries: [SIMD2<Double>]) -> simd_double3x3 {
        func xyz(_ xy: SIMD2<Double>) -> SIMD3<Double> { SIMD3(xy.x / xy.y, 1, (1 - xy.x - xy.y) / xy.y) }
        let columns = simd_double3x3(xyz(primaries[0]), xyz(primaries[1]), xyz(primaries[2]))
        let scale = columns.inverse * xyz(d65)
        return simd_double3x3(columns.columns.0 * scale.x, columns.columns.1 * scale.y, columns.columns.2 * scale.z)
    }

    static let lmsFromRec2020: simd_double3x3 = {
        let m1 = simd_double3x3(rows: [SIMD3(0.8189330101, 0.3618667424, -0.1288597137),
                                       SIMD3(0.0329845436, 0.9293118715, 0.0361456387),
                                       SIMD3(0.0482003018, 0.2643662691, 0.6338517070)])
        let rows = (m1 * xyzFromRGB(rec2020)).transpose
        return simd_double3x3(rows: [rows.columns.0 / rows.columns.0.sum(), rows.columns.1 / rows.columns.1.sum(),
                                     rows.columns.2 / rows.columns.2.sum()])
    }()

    static let m2 = simd_double3x3(rows: [SIMD3(0.2104542553, 0.7936177850, -0.0040720468),
                                          SIMD3(1.9779984951, -2.4285922050, 0.4505937099),
                                          SIMD3(0.0259040371, 0.7827717662, -0.8086757660)])

    private static func single(_ m: simd_double3x3) -> simd_float3x3 {
        simd_float3x3(SIMD3<Float>(m.columns.0), SIMD3<Float>(m.columns.1), SIMD3<Float>(m.columns.2))
    }
}

extension OutputSpace {
    var primaries: [SIMD2<Double>] {
        switch self {
        case .sRGB: return [SIMD2(0.64, 0.33), SIMD2(0.30, 0.60), SIMD2(0.15, 0.06)]
        case .displayP3: return [SIMD2(0.680, 0.320), SIMD2(0.265, 0.690), SIMD2(0.150, 0.060)]
        case .adobeRGB: return [SIMD2(0.64, 0.33), SIMD2(0.21, 0.71), SIMD2(0.15, 0.06)]
        }
    }
}
