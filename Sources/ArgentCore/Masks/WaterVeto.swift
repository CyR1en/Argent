import Foundation

public enum WaterGate {
    public static let identifiers = ["water_body", "lake", "river", "ocean", "harbour", "waterways", "creek", "wetland"]
    public static let threshold: Float = 0.03

    public static func score(_ confidences: [String: Float]) -> Float {
        identifiers.compactMap { confidences[$0] }.filter(\.isFinite).max() ?? 0
    }

    public static func passes(_ score: Float) -> Bool { score >= threshold }
}

/// Vision's water score for one picture, kept with the Sky seed it gated, because it is Apple's classifier and may change with
/// macOS: the canary re-runs it after each update.
public struct WaterScore: Sendable, Equatable {
    public static let engine = "vision.classify-image"
    /// `VNClassifyImageRequestRevision2`, pinned: the newest and the only one the Swift API offers on macOS 27.
    public static let revision = 2

    public let score: Float
    public let labels: [String: Float]

    public init(labels: [String: Float]) {
        var kept: [String: Float] = [:]
        for identifier in WaterGate.identifiers { kept[identifier] = labels[identifier] ?? 0 }
        self.labels = kept
        score = WaterGate.score(kept)
    }

    public var passes: Bool { WaterGate.passes(score) }
}

/// What made a model's output, as the model's runner reports it: a converted model is named by its recipe and weights, and
/// a canary frame's output hash, since its file's bytes differ from one conversion to the next (S1b, S5). It goes into the
/// seed's provenance; nothing reads it to make a seed again.
public struct ModelProvenance: Sendable, Equatable, Codable {
    public var recipeID: String
    public var weightsSHA256: String
    public var canarySHA256: String
    public var fileSHA256: String
    public var options: String

    public init(recipeID: String, weightsSHA256: String, canarySHA256: String, fileSHA256: String, options: String = "default") {
        self.recipeID = recipeID; self.weightsSHA256 = weightsSHA256; self.canarySHA256 = canarySHA256
        self.fileSHA256 = fileSHA256; self.options = options
    }
}

public struct SkySeed: Sendable, Equatable {
    public static let clip: Float = 0.6

    public let width: Int
    public let height: Int
    public let values: [Float]
    public let model: ModelProvenance
    public let square: String?

    public init(width: Int, height: Int, values: [Float], model: ModelProvenance, square: String? = nil) throws {
        guard RasterRef.sideRange.contains(width), RasterRef.sideRange.contains(height), cellCount(width, height) == values.count else {
            throw MaskError.invalid("a sky seed is width times height values")
        }
        let outside = values.withUnsafeBufferPointer { values in
            var outside: UInt32 = 0
            for i in 0..<values.count { outside |= (values[i] >= 0 ? 0 : 1) | (values[i] <= 1 ? 0 : 1) }
            return outside != 0
        }
        guard !outside else { throw MaskError.invalid("a sky seed's values are 0 to 1") }
        self.width = width; self.height = height; self.values = values; self.model = model; self.square = square
    }

    public init(skyHead: [Float], width: Int, height: Int, model: ModelProvenance, square: String? = nil) throws {
        let values = skyHead.withUnsafeBufferPointer { head in
            MaskPlanes.made(head.count) { out in
                for i in 0..<head.count { out[i] = head[i].isNaN ? 0 : min(max(head[i], 0), Self.clip) / Self.clip }
            }
        }
        try self.init(width: width, height: height, values: values, model: model, square: square)
    }

    func with(values: [Float]) -> SkySeed { SkySeed(width: width, height: height, checked: values, model: model, square: square) }
    private init(width: Int, height: Int, checked values: [Float], model: ModelProvenance, square: String?) {
        self.width = width; self.height = height; self.values = values; self.model = model; self.square = square
    }
}

public struct WaterMap: Sendable, Equatable {
    public let side: Int
    public let values: [Float]
    public let square: Int
    public let contentWidth: Int
    public let contentHeight: Int
    public let originX: Int
    public let originY: Int
    public let model: ModelProvenance
    public let mapsSHA256: String

    public init(side: Int, values: [Float], square: Int, contentWidth: Int, contentHeight: Int, originX: Int, originY: Int,
                model: ModelProvenance, mapsSHA256: String) throws {
        guard side > 1, cellCount(side, side) == values.count, square >= side, square % side == 0 else {
            throw MaskError.invalid("a water map is side times side values over a square a whole multiple of it")
        }
        guard ModelSquareLayout(side: square, contentWidth: contentWidth, contentHeight: contentHeight, originX: originX, originY: originY).isInside else {
            throw MaskError.invalid("a water map's picture lies inside its square")
        }
        self.side = side; self.values = values; self.square = square
        self.contentWidth = contentWidth; self.contentHeight = contentHeight; self.originX = originX; self.originY = originY
        self.model = model; self.mapsSHA256 = mapsSHA256
    }
}

public enum WaterVeto {
    public static let version = "water-veto-1"
    public static let gate = WaterGate.threshold
    public static let selected: Float = 0.5
    public static let waterThreshold: Float = 0.5
    public static let minimumShare: Double = 0.01
    public static let opening = 3
    public static let fringeRadius = 6
    public static let constants = "gate 0.03; sel 0.5; water 0.5; amin 0.01; opening 3x3; fringe 6 (13x13 ellipse); clear-soft"

    public struct Decision: Sendable, Equatable {
        public var gate: WaterScore
        public var ran: Bool
        public var fired: Bool
        public var candidateShare: Double
        public var removedPixels: Int
        public var removedSelectedShare: Double
        public var removedSoftShare: Double
        public var seedBefore: RasterID
        public var waterModel: ModelProvenance?
        public var mapsSHA256: String?

        public init(gate: WaterScore, ran: Bool, fired: Bool, candidateShare: Double, removedPixels: Int,
                    removedSelectedShare: Double, removedSoftShare: Double, seedBefore: RasterID,
                    waterModel: ModelProvenance? = nil, mapsSHA256: String? = nil) {
            self.gate = gate; self.ran = ran; self.fired = fired; self.candidateShare = candidateShare
            self.removedPixels = removedPixels; self.removedSelectedShare = removedSelectedShare
            self.removedSoftShare = removedSoftShare; self.seedBefore = seedBefore
            self.waterModel = waterModel; self.mapsSHA256 = mapsSHA256
        }
    }

    public static func apply(to seed: SkySeed, gate score: WaterScore,
                             water: () async throws -> WaterMap) async rethrows -> (seed: SkySeed, decision: Decision) {
        let before = quantize(seed.values, width: seed.width, height: seed.height).identity
        guard score.passes else {
            return (seed, Decision(gate: score, ran: false, fired: false, candidateShare: 0, removedPixels: 0,
                                   removedSelectedShare: 0, removedSoftShare: 0, seedBefore: before))
        }
        let map = try await water()
        let onSeed = resample(map, toWidth: seed.width, height: seed.height)
        let (veto, share) = candidates(seed: seed.values, water: onSeed, width: seed.width, height: seed.height)
        let fired = share >= minimumShare
        let out = fired ? clear(seed: seed.values, veto: veto, water: onSeed, width: seed.width, height: seed.height) : seed.values
        var removedSelected = 0, removedMass = 0.0
        if fired {
            for i in seed.values.indices {
                if seed.values[i] >= selected && out[i] < selected { removedSelected += 1 }
                removedMass += Double(seed.values[i] - out[i])
            }
        }
        let n = Double(seed.values.count)
        let decision = Decision(gate: score, ran: true, fired: fired, candidateShare: share,
                                removedPixels: fired ? veto.reduce(0) { $0 + ($1 ? 1 : 0) } : 0,
                                removedSelectedShare: Double(removedSelected) / n, removedSoftShare: removedMass / n,
                                seedBefore: before, waterModel: map.model, mapsSHA256: map.mapsSHA256)
        return (fired ? seed.with(values: out) : seed, decision)
    }

    public static func resample(_ map: WaterMap, toWidth sw: Int, height sh: Int) -> [Float] {
        ModelSquare.resample(map.values, planeSide: map.side,
                             layout: ModelSquareLayout(side: map.square, contentWidth: map.contentWidth, contentHeight: map.contentHeight,
                                                       originX: map.originX, originY: map.originY), toWidth: sw, height: sh)
    }

    public static func candidates(seed: [Float], water: [Float], width w: Int, height h: Int) -> (mask: [Bool], share: Double) {
        precondition(cellCount(w, h) == seed.count && water.count == seed.count, "a seed and its water are width times height values")
        let on = seed.withUnsafeBufferPointer { seed in
            water.withUnsafeBufferPointer { water in
                MaskPlanes.made(w * h) { (out: UnsafeMutablePointer<Bool>) in
                    for i in 0..<(w * h) { out[i] = (seed[i] >= selected) & (water[i] >= waterThreshold) }
                }
            }
        }
        let opened = dilate3x3(erode3x3(on, width: w, height: h), width: w, height: h)
        let count = opened.withUnsafeBytes { bytes in
            var count: UInt32 = 0
            for i in 0..<bytes.count { count &+= UInt32(bytes[i]) }
            return Int(count)
        }
        let share = Double(count) / Double(w * h)
        return share >= minimumShare ? (opened, share) : ([Bool](repeating: false, count: w * h), share)
    }

    public static func clear(seed: [Float], veto: [Bool], water: [Float], width w: Int, height h: Int) -> [Float] {
        precondition(cellCount(w, h) == seed.count && veto.count == seed.count && water.count == seed.count, "a seed, its veto and its water are width times height values")
        guard veto.contains(true) else { return seed }
        let grow = dilateEllipse(veto, width: w, height: h, radius: fringeRadius)
        return seed.withUnsafeBufferPointer { seed in
            veto.withUnsafeBufferPointer { veto in
                grow.withUnsafeBufferPointer { grow in
                    water.withUnsafeBufferPointer { water in
                        MaskPlanes.made(w * h) { out in
                            for i in 0..<(w * h) {
                                let goes = (grow[i] & (seed[i] < selected)) | veto[i] | (water[i] >= waterThreshold)
                                out[i] = goes ? 0 : seed[i]
                            }
                        }
                    }
                }
            }
        }
    }

    public static func quantize(_ values: [Float], width: Int, height: Int) -> MaskRaster {
        let plane = values.withUnsafeBufferPointer { values in
            MaskPlanes.made(values.count) { out in
                for i in 0..<values.count { out[i] = MaskPlanes.byte(min(max((values[i] * 255).rounded(.toNearestOrEven), 0), 255)) }
            }
        }
        return try! MaskRaster(width: width, height: height, plane: plane)
    }

    /// Half-widths of OpenCV's elliptical structuring element of diameter 2r + 1 (`getStructuringElement(MORPH_ELLIPSE)`), one a
    /// row offset from −r to r.
    static func ellipseHalfWidths(radius r: Int) -> [Int] {
        let inverse = r > 0 ? 1.0 / Double(r * r) : 0
        return (0...(2 * r)).map { i in
            let dy = i - r
            return Int((Double(r) * (Double(r * r - dy * dy) * inverse).squareRoot()).rounded(.toNearestOrEven))
        }
    }

    /// 3 × 3 erosion, the outside counting as set (OpenCV's default border for erosion).
    static func erode3x3(_ m: [Bool], width w: Int, height h: Int) -> [Bool] { box3x3(m, width: w, height: h) { $0 & $1 } }

    static func dilate3x3(_ m: [Bool], width w: Int, height h: Int) -> [Bool] { box3x3(m, width: w, height: h) { $0 | $1 } }

    /// Joins each pixel with its eight neighbours; one past the edge says nothing.
    @inline(__always) private static func box3x3(_ m: [Bool], width w: Int, height h: Int, _ join: (Bool, Bool) -> Bool) -> [Bool] {
        precondition(cellCount(w, h) == m.count, "a mask is width times height")
        return m.withUnsafeBufferPointer { m in
            withUnsafeTemporaryAllocation(of: Bool.self, capacity: w) { column in
                MaskPlanes.made(w * h) { (out: UnsafeMutablePointer<Bool>) in
                    let column = column.baseAddress!
                    for y in 0..<h {
                        let row = m.baseAddress! + y * w, above = y > 0 ? row - w : row, below = y < h - 1 ? row + w : row, to = out + y * w
                        for x in 0..<w { column[x] = join(join(above[x], row[x]), below[x]) }
                        if w == 1 { to[0] = column[0]; continue }
                        to[0] = join(column[0], column[1])
                        for x in 1..<(w - 1) { to[x] = join(join(column[x - 1], column[x]), column[x + 1]) }
                        to[w - 1] = join(column[w - 2], column[w - 1])
                    }
                }
            }
        }
    }

    static func dilateEllipse(_ m: [Bool], width w: Int, height h: Int, radius r: Int) -> [Bool] {
        precondition(cellCount(w, h) == m.count && r >= 0 && r < 255, "a mask is width times height, and the ellipse smaller than a byte counts")
        let half = ellipseHalfWidths(radius: r).map(UInt8.init)
        var out = [Bool](repeating: false, count: w * h)
        // How far along its row each pixel is from one that is set, or 255 past the ellipse's reach; the row stands in a margin of `r`.
        var on = [UInt8](repeating: 255, count: w + 2 * r), away = [UInt8](repeating: 255, count: w)
        m.withUnsafeBufferPointer { m in
            out.withUnsafeMutableBufferPointer { out in
                on.withUnsafeMutableBufferPointer { on in
                    away.withUnsafeMutableBufferPointer { away in
                        for y in 0..<h {
                            let row = UnsafeBufferPointer(rebasing: m[(y * w)..<((y + 1) * w)])
                            guard row.contains(true) else { continue }
                            for x in 0..<w { on[r + x] = row[x] ? 0 : 255; away[x] = on[r + x] }
                            if r > 0 {
                                for k in 1...r {
                                    let left = on.baseAddress! + r - k, right = on.baseAddress! + r + k, step = UInt8(k)
                                    for x in 0..<w { away[x] = min(away[x], max(min(left[x], right[x]), step)) }
                                }
                            }
                            for i in 0...(2 * r) where y + i - r >= 0 && y + i - r < h {
                                let to = out.baseAddress! + (y + i - r) * w, reach = half[i]
                                for x in 0..<w { to[x] = to[x] | (away[x] <= reach) }
                            }
                        }
                    }
                }
            }
        }
        return out
    }
}

/// `&&` and `||` branch, which keeps a loop scalar.
@inline(__always) private func & (a: Bool, b: Bool) -> Bool { unsafeBitCast(unsafeBitCast(a, to: UInt8.self) & unsafeBitCast(b, to: UInt8.self), to: Bool.self) }
@inline(__always) private func | (a: Bool, b: Bool) -> Bool { unsafeBitCast(unsafeBitCast(a, to: UInt8.self) | unsafeBitCast(b, to: UInt8.self), to: Bool.self) }

extension WaterScore {
    public var parameters: [String: String] {
        var p = ["gate.engine": Self.engine, "gate.revision": String(Self.revision), "gate.threshold": "\(WaterGate.threshold)",
                 "gate.score": "\(score)"]
        p["gate.labels"] = WaterGate.identifiers.map { "\($0) \(labels[$0] ?? 0)" }.joined(separator: "; ")
        return p
    }

    public init?(parameters p: [String: String]) {
        guard let text = p["gate.labels"] else { return nil }
        var labels: [String: Float] = [:]
        for entry in text.split(separator: ";") {
            let parts = entry.split(separator: " ", omittingEmptySubsequences: true)
            guard parts.count == 2, let value = Float(parts[1]) else { return nil }
            labels[String(parts[0])] = value
        }
        self.init(labels: labels)
        guard p["gate.score"].flatMap(Float.init) == score else { return nil }
    }
}

extension ModelProvenance {
    func parameters(prefix: String) -> [String: String] {
        ["\(prefix).recipe": recipeID, "\(prefix).weights": weightsSHA256, "\(prefix).canary": canarySHA256,
         "\(prefix).file": fileSHA256, "\(prefix).options": options]
    }

    init?(parameters p: [String: String], prefix: String) {
        guard let recipe = p["\(prefix).recipe"], let weights = p["\(prefix).weights"], let canary = p["\(prefix).canary"],
              let file = p["\(prefix).file"], let options = p["\(prefix).options"] else { return nil }
        self.init(recipeID: recipe, weightsSHA256: weights, canarySHA256: canary, fileSHA256: file, options: options)
    }
}

extension WaterVeto.Decision {
    public var parameters: [String: String] {
        var p = gate.parameters
        p["veto"] = WaterVeto.version
        p["veto.constants"] = WaterVeto.constants
        p["veto.ran"] = String(ran)
        p["veto.fired"] = String(fired)
        p["veto.candidateShare"] = "\(candidateShare)"
        p["veto.removedPixels"] = String(removedPixels)
        p["veto.removedSelectedShare"] = "\(removedSelectedShare)"
        p["veto.removedSoftShare"] = "\(removedSoftShare)"
        p["veto.seedBefore"] = seedBefore.hex
        if let waterModel { p.merge(waterModel.parameters(prefix: "eomt")) { a, _ in a } }
        if let mapsSHA256 { p["eomt.maps"] = mapsSHA256 }
        return p
    }

    public init?(parameters p: [String: String]) {
        guard p["veto"] == WaterVeto.version, let gate = WaterScore(parameters: p),
              let ran = p["veto.ran"].flatMap(Bool.init), let fired = p["veto.fired"].flatMap(Bool.init),
              let candidate = p["veto.candidateShare"].flatMap(Double.init), let pixels = p["veto.removedPixels"].flatMap(Int.init),
              let selected = p["veto.removedSelectedShare"].flatMap(Double.init),
              let soft = p["veto.removedSoftShare"].flatMap(Double.init),
              let before = p["veto.seedBefore"].flatMap(RasterID.init(hex:)) else { return nil }
        self.init(gate: gate, ran: ran, fired: fired, candidateShare: candidate, removedPixels: pixels,
                  removedSelectedShare: selected, removedSoftShare: soft, seedBefore: before,
                  waterModel: ModelProvenance(parameters: p, prefix: "eomt"), mapsSHA256: p["eomt.maps"])
    }
}
