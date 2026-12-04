import ArgentCore
import CoreImage
import Foundation
import simd
import Vision

/// The same scene can be established from texture even when light or print evidence is weak.
public struct SceneRepeatReceipt: Codable, Equatable, Sendable {
    public enum Match: String, Codable, Sendable { case registeredSurfaces, portraitOverlap }
    public enum Background: String, Codable, Sendable { case reframedOverlap }
    public enum Color: String, Codable, Sendable {
        case insufficientLocalLight, changedLocalLight, changedPose, captureIntent, previouslyResolved
        case insufficientSetting, insufficientPrintEvidence, commonPrint, materialField
    }

    public let reference: String
    public let target: String
    public let match: Match
    public let color: Color
    public var background: Background? = nil

    package func contains(_ name: String) -> Bool { reference == name || target == name }
}

enum SceneRepeat {
    static let version = "scene-repeat-4"
    static let maximumGap: TimeInterval = 20

    struct Proposal: Encodable, Sendable {
        let earlier: Int
        let later: Int
        let seconds: Double
        let coarseSupport: Int
        let portraitReframe: Bool
        let captureIntent: Bool

        var rank: Int {
            min(coarseSupport, 36) + (portraitReframe ? 16 : 0) + (later - earlier == 1 ? 4 : 0)
                - (captureIntent ? 6 : 0)
        }
    }

    struct Shortlist: Sendable {
        var eligible = 0
        var screened = 0
        var proposals: [Proposal] = []
    }

    static func proposals(_ input: SequenceAims.Input, aims: [URL: PrintAim], stopped: () -> Bool) -> Shortlist {
        let frames = input.frames
        guard SceneColorSelection.compatibleStock(input.stock) else { return Shortlist() }
        let available = SceneColor.available(input, aims: aims)
        let segments = SceneColor.segments(input, aims: aims)
        var coarse: [Int: SceneColorFeatures] = [:], attempted = Set<Int>()
        var result = Shortlist()

        func features(_ index: Int) -> SceneColorFeatures? {
            if attempted.insert(index).inserted, let descriptor = input.descriptors[frames[index].url] {
                coarse[index] = SceneColorFeatures(descriptor: descriptor, stopped: stopped)
            }
            return coarse[index]
        }

        for later in frames.indices.dropFirst() where available[later] {
            if stopped() { return result }
            let first = max(0, later - SceneColor.neighbours)
            coarse = coarse.filter { $0.key >= first }
            var choices: [Proposal] = []
            for earlier in first..<later where available[earlier] {
                let a = frames[earlier], b = frames[later]
                guard let start = a.info.captureDate, let end = b.info.captureDate else { continue }
                let gap = end.timeIntervalSince(start)
                guard (0...maximumGap).contains(gap), available[earlier...later].allSatisfy({ $0 }) else { continue }
                result.eligible += 1
                let captureIntent = segments[earlier] != segments[later] || (earlier..<later).contains { i in
                    ((i + 1)...later).contains { j in SceneColor.captureBoundary(frames[i], frames[j], analyses: input.analyses) }
                }
                let support: Int
                if let one = features(earlier), let two = features(later), let descriptor = input.descriptors[a.url] {
                    support = SceneColorRegistration.coarseSupport(one, two, side: 3 * max(descriptor.width, descriptor.height),
                                                                   stopped: stopped)
                } else {
                    support = 0
                }
                let portrait = faceReframe(input.analyses[a.url], input.analyses[b.url])
                if support >= 6 || portrait {
                    choices.append(.init(earlier: earlier, later: later, seconds: gap,
                                         coarseSupport: support, portraitReframe: portrait, captureIntent: captureIntent))
                } else {
                    result.screened += 1
                }
            }
            let ordered = choices.sorted { ($0.rank, $0.earlier) > ($1.rank, $1.earlier) }
            result.proposals += ordered.prefix(2)
            result.screened += max(0, ordered.count - 2)
        }
        return result
    }

    private static func faceReframe(_ a: ExposureAnalysis?, _ b: ExposureAnalysis?) -> Bool {
        func primary(_ analysis: ExposureAnalysis?) -> [Float]? {
            let faces = analysis?.faces.filter { ($0.confidence ?? 0) >= 0.60 && $0.box.count == 4 } ?? []
            guard faces.count == 1, let box = faces.first?.box, min(box[2], box[3]) >= 0.055 else { return nil }
            return box
        }
        guard let a = primary(a), let b = primary(b) else { return false }
        let ratio = (b[2] * b[3] / (a[2] * a[3])).squareRoot()
        let move = SIMD2(b[0] + b[2] / 2 - a[0] - a[2] / 2, b[1] + b[3] / 2 - a[1] - a[3] / 2)
        return abs(log2(ratio)) >= 0.32 || simd_length(move) >= 0.12
    }

    struct Head: Sendable {
        let center: SIMD2<Float>
        let size: SIMD2<Float>
        let roll: Float?
        let yaw: Float?
        let pitch: Float?

        static func detect(_ raw: LinearFrame, space: CGColorSpace) -> [Self]? {
            guard let image = CIImage(mtlTexture: raw.texture, options: [.colorSpace: space]) else { return nil }
            let request = VNDetectFaceRectanglesRequest()
            request.revision = VNDetectFaceRectanglesRequestRevision3
            guard (try? VNImageRequestHandler(ciImage: image).perform([request])) != nil else { return nil }
            let extent = SIMD2(Float(raw.width), Float(raw.height))
            return (request.results ?? []).filter { $0.confidence >= 0.65 }.map { face in
                let box = face.boundingBox
                return Self(center: SIMD2(Float(box.midX), Float(box.midY)) * extent,
                            size: SIMD2(Float(box.width), Float(box.height)) * extent,
                            roll: face.roll?.floatValue, yaw: face.yaw?.floatValue, pitch: face.pitch?.floatValue)
            }
        }

        func point(_ unit: SIMD2<Float>, angle: Float) -> SIMD2<Float> {
            let p = unit * size
            return center + SIMD2(cos(angle) * p.x - sin(angle) * p.y, sin(angle) * p.x + cos(angle) * p.y)
        }
    }

    struct Check: Encodable, Sendable {
        var match: SceneRepeatReceipt.Match?
        var colorVeto: SceneRepeatReceipt.Color?
        var reason = "insufficient-registered-texture"
        var registeredSurfaces = 0
        var subjectSurfaces = 0
        var reframed = false
        var faceScale: Float?
        var rollChange: Float?
        var faceCorrelations: [Float] = []
        var faceLightResiduals: [Float] = []
        var faceChromaShifts: [Float] = []
    }

    struct WindowDecision: Equatable, Sendable {
        let authorized: Bool
        let match: SceneRepeatReceipt.Match?
        let veto: SceneRepeatReceipt.Color?
        let status: String
    }

    static func hasCaptureIntent(_ first: Frame, _ second: Frame, boundary: Bool = false) -> Bool {
        boundary || first.info.flashFired == true || second.info.flashFired == true
            || (first.info.exposureBias == nil) != (second.info.exposureBias == nil)
    }

    static func windowDecision(evidence: SceneColorRegistration.Evidence, check: Check?,
                               captureIntent: Bool = false) -> WindowDecision {
        guard evidence.authorizesMaterialPrint else {
            return WindowDecision(authorized: false, match: nil, veto: nil,
                                  status: evidence.verifiesScene ? "insufficient-setting" : "registration-abstained")
        }
        guard let check else {
            return WindowDecision(authorized: false, match: nil, veto: nil, status: "repeat-verification-unavailable")
        }
        guard let match = check.match else {
            return WindowDecision(authorized: false, match: nil, veto: nil, status: check.reason)
        }
        if captureIntent {
            return WindowDecision(authorized: false, match: match, veto: .captureIntent,
                                  status: SceneRepeatReceipt.Color.captureIntent.rawValue)
        }
        if let veto = check.colorVeto {
            return WindowDecision(authorized: false, match: match, veto: veto, status: veto.rawValue)
        }
        return WindowDecision(authorized: true, match: match, veto: nil, status: check.reason)
    }

    static func verifyWindow(_ a: SceneColorRaster, headsA: [Head]?, _ b: SceneColorRaster, headsB: [Head]?,
                             registration: SceneColorRegistration.Evidence, cameraShift: Float) -> Check {
        let surfaces = registration.surfaces.filter { $0.correlation >= 0.83 }
        var check = Check(registeredSurfaces: surfaces.count)
        guard let headsA, let headsB else {
            check.reason = "face-detection-unavailable"
            return check
        }
        if headsA.count == 1, headsB.count == 1, let p = headsA.first, let q = headsB.first,
           min(p.size.min(), q.size.min()) >= 36 {
            let scale = sqrt((q.size / p.size).x * (q.size / p.size).y)
            check.faceScale = scale
            check.rollChange = difference(p.roll, q.roll)
            let move = simd_distance(p.center / SIMD2(Float(a.width), Float(a.height)),
                                     q.center / SIMD2(Float(b.width), Float(b.height)))
            check.reframed = abs(log2(scale)) >= 0.20 || move >= 0.085 || (check.rollChange ?? 0) >= 0.12
            let yaw = difference(p.yaw, q.yaw), pitch = difference(p.pitch, q.pitch)
            if (yaw ?? .infinity) > 0.24 || (pitch ?? .infinity) > 0.25 {
                check.match = .portraitOverlap
                check.reason = "verified-same-scene"
                check.colorVeto = .changedPose
                return check
            }
            guard (0.45...2.22).contains(scale), (check.rollChange ?? 0) <= 0.65 else {
                check.reason = "unconfirmed-portrait-overlap"
                return check
            }
            let tiles = portraitTiles(a, p, b, q)
            check.faceCorrelations = tiles.map(\.correlation)
            check.faceLightResiduals = tiles.compactMap(\.exposure).map { $0 - cameraShift }
            check.faceChromaShifts = tiles.compactMap(\.chroma)
            guard tiles.count == 6, SceneColorRegistration.median(check.faceCorrelations) >= 0.65 else {
                check.reason = "unconfirmed-portrait-overlap"
                return check
            }
            check.match = .portraitOverlap
            check.reason = "verified-same-scene"
            if check.faceLightResiduals.count < 4 || check.faceChromaShifts.count < 4 {
                check.colorVeto = .insufficientLocalLight
            } else if let low = check.faceLightResiduals.min(), let high = check.faceLightResiduals.max(),
                      high - low > 0.35 || max(abs(low), abs(high)) > 0.32
                        || check.faceChromaShifts.contains(where: { $0 > 5 }) {
                check.colorVeto = .changedLocalLight
            }
            return check
        }
        check.match = .registeredSurfaces
        check.reason = "verified-same-scene"
        return check
    }

    static func verify(_ a: SceneColorRaster, headsA: [Head]?, _ b: SceneColorRaster, headsB: [Head]?,
                       registration: SceneColorRegistration.Evidence, cameraShift: Float) -> Check {
        var check = verifyRepeat(a, headsA: headsA, b, headsB: headsB, registration: registration, cameraShift: cameraShift)
        if check.match == nil, registration.setting?.overlap?.isVerified == true {
            check.match = .registeredSurfaces
            check.reason = "verified-backdrop-overlap"
            check.colorVeto = registration.status.hasPrefix("inconsistent-") ? .changedLocalLight : .insufficientSetting
        }
        return check
    }

    private static func verifyRepeat(_ a: SceneColorRaster, headsA: [Head]?, _ b: SceneColorRaster, headsB: [Head]?,
                                     registration: SceneColorRegistration.Evidence, cameraShift: Float) -> Check {
        let surfaces = registration.surfaces.filter { $0.correlation >= 0.83 }
        var check = Check(registeredSurfaces: surfaces.count)
        guard let headsA, let headsB else {
            check.reason = "face-detection-unavailable"
            return check
        }
        if (headsA.isEmpty && headsB.isEmpty)
            || (headsA.count != 1 || headsB.count != 1) && registration.setting?.isVerified == true {
            let (spanA, spanB) = (span(surfaces.map(\.a)), span(surfaces.map(\.b)))
            let spreadA = spanA / Float(min(a.width, a.height)), spreadB = spanB / Float(min(b.width, b.height))
            // Use the tighter view's coverage. Each surface was sampled inside both images.
            let coverage = max(spreadA, spreadB)
            guard registration.setting?.isVerified == true
                || (surfaces.count >= 12 && registration.geometric >= 12 && coverage >= 0.16
                    && ((!a.hasPerson && !b.hasPerson) || strongPersonAndBackground(surfaces))) else { return check }
            check.match = .registeredSurfaces
            let displacement = surfaces.map {
                simd_distance($0.a / SIMD2(Float(a.width), Float(a.height)), $0.b / SIMD2(Float(b.width), Float(b.height)))
            }
            check.reframed = SceneColorRegistration.percentile(displacement, at: 0.75).map { $0 >= 0.08 } ?? false
        } else {
            check.reason = "unconfirmed-portrait-overlap"
            guard headsA.count == 1, headsB.count == 1, let p = headsA.first, let q = headsB.first,
                  min(p.size.min(), q.size.min()) >= 36 else { return check }
            let scale = sqrt((q.size / p.size).x * (q.size / p.size).y)
            check.faceScale = scale
            check.rollChange = difference(p.roll, q.roll)
            guard (0.45...2.22).contains(scale), (check.rollChange ?? 0) <= 0.65 else { return check }
            // Independently tracked points must agree with the head's locality and scale.
            // The crop can remove the surroundings, but a similarly posed face is not evidence on its own.
            let nearby = surfaces.filter { surface in
                let u = (surface.a - p.center) / p.size, v = (surface.b - q.center) / q.size
                return surface.layer == .person && abs(u.x) <= 0.75 && abs(v.x) <= 0.75
                    && abs(u.y) <= 1.0 && abs(v.y) <= 1.0 && simd_distance(u, v) <= 0.40
            }
            check.subjectSurfaces = nearby.count
            guard nearby.count >= 4, registration.geometric >= 8,
                  span(nearby.map { ($0.a - p.center) / p.size }) >= 0.23,
                  span(nearby.map { ($0.b - q.center) / q.size }) >= 0.23 else { return check }
            let tiles = portraitTiles(a, p, b, q)
            check.faceCorrelations = tiles.map(\.correlation)
            check.faceLightResiduals = tiles.compactMap(\.exposure).map { $0 - cameraShift }
            check.faceChromaShifts = tiles.compactMap(\.chroma)
            guard tiles.count == 6, (check.faceCorrelations.min() ?? 0) >= 0.58,
                  SceneColorRegistration.median(check.faceCorrelations) >= 0.75 else { return check }
            check.match = .portraitOverlap
            let move = simd_distance(p.center / SIMD2(Float(a.width), Float(a.height)),
                                     q.center / SIMD2(Float(b.width), Float(b.height)))
            check.reframed = abs(log2(scale)) >= 0.20 || move >= 0.085 || (check.rollChange ?? 0) >= 0.12
            let yaw = difference(p.yaw, q.yaw), pitch = difference(p.pitch, q.pitch)
            if (yaw ?? .infinity) > 0.24 || (pitch ?? .infinity) > 0.25 {
                check.colorVeto = .changedPose
            } else if check.faceLightResiduals.count < 6 || check.faceChromaShifts.count < 6 {
                check.colorVeto = .insufficientLocalLight
            } else if let low = check.faceLightResiduals.min(), let high = check.faceLightResiduals.max(),
                      high - low > 0.35 || max(abs(low), abs(high)) > 0.32
                        || check.faceChromaShifts.contains(where: { $0 > 5 }) {
                check.colorVeto = .changedLocalLight
            }
        }
        check.reason = "verified-same-scene"
        if registration.status.hasPrefix("inconsistent-") {
            check.colorVeto = .changedLocalLight
        } else if !registration.verifiesScene {
            check.colorVeto = .insufficientLocalLight
        } else if check.colorVeto == nil,
                  (registration.regionalExposureShift ?? .infinity) > 0.32
                || (registration.exposureSpread ?? .infinity) > 0.34
                || (registration.chromaShift ?? .infinity) > 4.5
                || (registration.chromaSpread ?? .infinity) > 3.8 {
            check.colorVeto = .changedLocalLight
        }
        return check
    }

    private static func strongPersonAndBackground(_ surfaces: [SceneColorRegistration.Surface]) -> Bool {
        let person = surfaces.filter { $0.layer == .person }
        let background = surfaces.count - person.count
        return person.count >= 6 && background >= 4 && Set(person.map(\.cellA)).count >= 3
            && Set(person.map(\.cellB)).count >= 3
    }

    private static func difference(_ a: Float?, _ b: Float?) -> Float? {
        guard let a, let b, a.isFinite, b.isFinite else { return nil }
        return abs(atan2(sin(b - a), cos(b - a)))
    }

    private static func span(_ points: [SIMD2<Float>]) -> Float {
        guard let first = points.first else { return 0 }
        var lo = first, hi = first
        for p in points.dropFirst() { lo = simd_min(lo, p); hi = simd_max(hi, p) }
        return (hi - lo).min()
    }

    private struct Tile {
        let correlation: Float
        var exposure: Float?
        var chroma: Float?
    }

    private static func portraitTiles(_ a: SceneColorRaster, _ p: Head, _ b: SceneColorRaster, _ q: Head) -> [Tile] {
        let units = (0..<6).map { i in
            (0..<64).map { j in
                let x = -0.35 + 0.35 * (Float(i % 2) + (Float(j % 8) + 0.5) / 8)
                let y = -0.36 + 0.24 * (Float(i / 2) + (Float(j / 8) + 0.5) / 8)
                return SIMD2(x, y)
            }
        }
        // Test the detector's upright crop and its roll-normalized crop. They are small
        // alternative hypotheses, verified against the raw texture in every tile.
        var poses: [(Float, Float)] = [(0, 0)]
        if let left = p.roll, let right = q.roll, abs(right - left) > 0.075 {
            poses += [(-left, -right), (left, right)]
        }
        var best: [Tile] = [], bestScore: Float = -.infinity
        for (rollA, rollB) in poses {
            let source = units.map { $0.map { p.point($0, angle: rollA) } }
            for y in -1...1 {
                for x in -1...1 {
                    let offset = SIMD2(Float(x), Float(y)) * 0.035
                    let target = units.map { $0.map { q.point($0 + offset, angle: rollB) } }
                    let tiles = zip(source, target).compactMap { tile(a, $0, b, $1) }
                    guard tiles.count == 6 else { continue }
                    let score = tiles.reduce(Float.zero) { $0 + $1.correlation } - simd_length(offset)
                    if score > bestScore { best = tiles; bestScore = score }
                }
            }
        }
        return best
    }

    private static func tile(_ a: SceneColorRaster, _ p: [SIMD2<Float>], _ b: SceneColorRaster, _ q: [SIMD2<Float>]) -> Tile? {
        guard p.allSatisfy({ a.contains($0, margin: 1) }), q.allSatisfy({ b.contains($0, margin: 1) }) else { return nil }
        let x = p.map(a.luminance), y = q.map(b.luminance), n = Float(x.count)
        let meanX = x.reduce(0, +) / n, meanY = y.reduce(0, +) / n
        var xx: Float = 0, yy: Float = 0, xy: Float = 0
        for (u, v) in zip(x, y) {
            let dx = u - meanX, dy = v - meanY
            xx += dx * dx; yy += dy * dy; xy += dx * dy
        }
        guard min(xx, yy) >= 0.0036 * n else { return nil }
        var tile = Tile(correlation: xy / sqrt(xx * yy))
        let raw = zip(p, q).map { (a.rgb(at: $0), b.rgb(at: $1)) }.filter {
            let lo = min($0.0.min(), $0.1.min()), hi = max($0.0.max(), $0.1.max())
            return lo >= 0.003 && hi <= 1.83
                && (0.015...1.30).contains(simd_dot($0.0, Rec2020.luma))
                && (0.015...1.30).contains(simd_dot($0.1, Rec2020.luma))
        }
        if raw.count >= 48 {
            func center(_ pixels: [SIMD3<Float>]) -> SIMD3<Float> {
                SIMD3(SceneColorRegistration.median(pixels.map(\.x)), SceneColorRegistration.median(pixels.map(\.y)),
                      SceneColorRegistration.median(pixels.map(\.z)))
            }
            let u = center(raw.map { $0.0 }), v = center(raw.map { $0.1 })
            tile.exposure = log2(simd_dot(v, Rec2020.luma) / simd_dot(u, Rec2020.luma))
            tile.chroma = simd_distance(SceneColorRegistration.chroma(u, atY: 0.184),
                                       SceneColorRegistration.chroma(v, atY: 0.184))
        }
        return tile
    }
}
