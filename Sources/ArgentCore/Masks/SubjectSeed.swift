import Foundation

public enum SubjectDesign {
    public static let version = "v7-x3-z1-1"
    public static let select: Float = 0.5
    public static let found = 0.001
    public static let stuff: Set<Int> = [0, 2, 3, 4, 5, 6, 9, 11, 13, 16, 17, 21, 26, 29, 34, 46, 52, 53, 54, 59, 60, 68, 72, 91, 94, 128]
    public static let stuffMaximum = 0.80
    public static let cover = 0.9

    public static func stuffShare(selected: [Float], layout: ModelSquareLayout, maps: EomtMaps) -> Double {
        let cell = maps.layout.side / EomtModelRunner.mapSide
        let x0 = Int((Double(maps.layout.originX) / Double(cell)).rounded()), y0 = Int((Double(maps.layout.originY) / Double(cell)).rounded())
        let mw = max(1, Int((Double(maps.layout.contentWidth) / Double(cell)).rounded())), mh = max(1, Int((Double(maps.layout.contentHeight) / Double(cell)).rounded()))
        let cw = layout.contentWidth, ch = layout.contentHeight, side = EomtModelRunner.mapSide
        precondition(cellCount(cw, ch) == selected.count && cellCount(side, side) == maps.classIndex.count, "the selection and the classes are whole planes")
        let isStuff = (0..<256).map { Self.stuff.contains($0) }
        let cells = maps.classIndex.map { $0 > -1 && $0 < 256 ? isStuff[Int($0)] : false }
        let columns = (0..<cw).map { min(mw - 1, Int((Double($0) + 0.5) * Double(mw) / Double(cw))) + x0 }
        var stuff = 0, on = 0
        selected.withUnsafeBufferPointer { selected in
            for y in 0..<ch {
                let row = (min(mh - 1, Int((Double(y) + 0.5) * Double(mh) / Double(ch))) + y0) * side
                for x in 0..<cw where selected[y * cw + x] >= select {
                    on += 1
                    if cells[row + columns[x]] { stuff += 1 }
                }
            }
        }
        return on > 0 ? Double(stuff) / Double(on) : 0
    }

    static func selectedCount(_ values: [Float]) -> Int {
        values.withUnsafeBufferPointer { values in
            var count: UInt32 = 0
            for i in 0..<values.count { count &+= values[i] >= select ? 1 : 0 }
            return Int(count)
        }
    }

    static func eightBits(_ values: [Float]) -> [UInt8] {
        values.withUnsafeBufferPointer { values in
            MaskPlanes.made(values.count) { out in
                for i in 0..<values.count { out[i] = MaskPlanes.byte((min(max(values[i], 0), 1) * 255).rounded()) }
            }
        }
    }

    /// A hole is a 4-connected region under the selected level that touches no edge of the frame. Its rows' runs are joined, not its pixels.
    public static func fillHoles(seed: [UInt8], width w: Int, height h: Int, vision: MaskRaster?) -> [UInt8] {
        guard let vision else { return seed }
        precondition(cellCount(w, h) == seed.count, "a seed is width times height")
        struct Run { var y: Int, start: Int, end: Int, hole: Int }
        struct Hole { var parent: Int, count: Int, touchesEdge: Bool }
        var runs: [Run] = [], holes: [Hole] = []
        func root(_ hole: Int) -> Int {
            var i = hole
            while holes[i].parent != i { holes[i].parent = holes[holes[i].parent].parent; i = holes[i].parent }
            return i
        }
        seed.withUnsafeBufferPointer { seed in
            var above = 0..<0
            for y in 0..<h {
                let first = runs.count, row = y * w
                var x = 0, over = above.lowerBound
                while x < w {
                    while x < w, seed[row + x] >= 128 { x += 1 }
                    guard x < w else { break }
                    let start = x
                    while x < w, seed[row + x] < 128 { x += 1 }
                    var hole = -1
                    while over < above.upperBound, runs[over].end <= start { over += 1 }
                    var i = over
                    while i < above.upperBound, runs[i].start < x {
                        let other = root(runs[i].hole)
                        if hole < 0 {
                            hole = other
                        } else if other != hole {
                            holes[other].parent = hole
                            holes[hole].count += holes[other].count
                            holes[hole].touchesEdge = holes[hole].touchesEdge || holes[other].touchesEdge
                        }
                        i += 1
                    }
                    if hole < 0 {
                        hole = holes.count
                        holes.append(Hole(parent: hole, count: 0, touchesEdge: false))
                    }
                    holes[hole].count += x - start
                    if y == 0 || y == h - 1 || start == 0 || x == w { holes[hole].touchesEdge = true }
                    runs.append(Run(y: y, start: start, end: x, hole: hole))
                }
                above = first..<runs.count
            }
        }
        for i in runs.indices { runs[i].hole = root(runs[i].hole) }
        runs.removeAll { holes[$0.hole].touchesEdge }
        guard !runs.isEmpty else { return seed }
        let visionOnSeed = nearestNeighbour(vision.plane, width: vision.width, height: vision.height, toWidth: w, height: h)
        var inVision = [Int](repeating: 0, count: holes.count)
        for run in runs { for x in run.start..<run.end where visionOnSeed[run.y * w + x] > 0 { inVision[run.hole] += 1 } }
        var out = seed
        for run in runs where Double(inVision[run.hole]) / Double(holes[run.hole].count) >= cover {
            for x in run.start..<run.end { out[run.y * w + x] = 255 }
        }
        return out
    }

    /// OpenCV's `INTER_NEAREST` from `width` by `height` to `toWidth` by `toHeight`: sampled at `floor(i × 1 / (toW / w))`, clamped.
    static func nearestNeighbour(_ plane: [UInt8], width w: Int, height h: Int, toWidth W: Int, height H: Int) -> [UInt8] {
        let fx = Double(W) / Double(w), fy = Double(H) / Double(h)
        let ifx = 1.0 / fx, ify = 1.0 / fy
        let xs = (0..<W).map { min(Int((Double($0) * ifx).rounded(.down)), w - 1) }
        let ys = (0..<H).map { min(Int((Double($0) * ify).rounded(.down)), h - 1) }
        return plane.withUnsafeBufferPointer { plane in
            MaskPlanes.made(W * H) { out in
                for y in 0..<H {
                    let row = ys[y] * w
                    for x in 0..<W { out[y * W + x] = plane[row + xs[x]] }
                }
            }
        }
    }
}

extension SmartSeed {
    public struct SubjectModels: Sendable {
        public var region: ModelProvenance
        public var gate: ModelProvenance
        public var matte: ModelProvenance
        public var runRegion: @Sendable () async throws -> S3odOutputs
        public var runGate: @Sendable () async throws -> EomtMaps
        public var runMatte: @Sendable (MaskRaster) async throws -> SubjectMatte.Result

        public init(region: ModelProvenance, gate: ModelProvenance, matte: ModelProvenance, runRegion: @escaping @Sendable () async throws -> S3odOutputs,
                    runGate: @escaping @Sendable () async throws -> EomtMaps, runMatte: @escaping @Sendable (MaskRaster) async throws -> SubjectMatte.Result) {
            self.region = region; self.gate = gate; self.matte = matte
            self.runRegion = runRegion; self.runGate = runGate; self.runMatte = runMatte
        }
    }

    public static func subject(vision: SmartResult, picture: AppleSegmentation.Picture, source: SeedSource, rule: LowLightRule.Decision, models: SubjectModels) async throws -> SmartResult {
        let visionRaster = vision.seed?.raster
        let visionFound = visionRaster != nil
        let visionPlane = visionRaster?.plane ?? []
        let visionShare = visionFound ? Double(visionPlane.count - visionPlane.count { $0 == 0 }) / Double(visionPlane.count) : 0

        let outputs = try await models.runRegion()
        let k = outputs.selectedIndex
        let selected = outputs.selectedContent, layout = outputs.layout
        let (cw, ch) = (layout.contentWidth, layout.contentHeight)
        let on = SubjectDesign.selectedCount(selected)
        let share = Double(on) / Double(cw * ch)

        var keep = share >= SubjectDesign.found
        var why = keep ? "kept" : "empty"
        var parameters = rule.parameters
        parameters.merge(models.region.parameters(prefix: "model")) { a, _ in a }
        parameters["design"] = SubjectDesign.version
        parameters["model.square"] = S3odModelRunner.squareRecipe
        parameters["seed"] = "s3od-sod masks[argmax iou], content of the 1024 square, black padded, 8 bits"
        parameters["iou"] = outputs.iou.map { String(Double($0)) }.joined(separator: ",")
        parameters["iou.argmax"] = String(k)
        parameters["selected.share"] = String(share)
        parameters["select"] = String(SubjectDesign.select)
        parameters["found"] = String(SubjectDesign.found)
        parameters["vision.found"] = String(visionFound)
        parameters["gate.ran"] = String(!visionFound)
        parameters["gate.stuffMax"] = String(SubjectDesign.stuffMaximum)

        if !visionFound {
            let maps = try await models.runGate()
            parameters.merge(models.gate.parameters(prefix: "eomt")) { a, _ in a }
            let stuff = SubjectDesign.stuffShare(selected: selected, layout: layout, maps: maps)
            parameters["gate.stuffShare"] = String(stuff)
            if stuff > SubjectDesign.stuffMaximum {
                keep = false
                why = "gate"
            }
        }
        parameters["selection"] = why

        let provenance: (String) -> RasterProvenance = { outcome in
            var parameters = parameters
            parameters["outcome"] = outcome
            return source.provenance(engine: "coreai:\(models.region.recipeID)", revision: "\(models.region.recipeID)@sha256:\(models.region.weightsSHA256)",
                                     parameters: parameters, picture: picture)
        }

        let frozenSeed = keep ? SubjectDesign.eightBits(selected) : nil
        if let frozenSeed { parameters["seed.frozen"] = try MaskRaster(width: cw, height: ch, plane: frozenSeed).identity.hex }
        if !rule.inRule {
            guard let frozenSeed else { return .nothingFound(.subject, provenance("none (\(why))")) }
            let raster = try MaskRaster(width: cw, height: ch, plane: frozenSeed)
            parameters["edge"] = SmartEdge.crisp.rawValue
            parameters["seed.identity"] = raster.identity.hex
            return .seed(SmartSeed(kind: .subject, raster: raster, provenance: provenance("rule off"), edge: .crisp))
        }

        var seed: MaskRaster
        var outcome: String
        if let frozenSeed {
            let filled = SubjectDesign.fillHoles(seed: frozenSeed, width: cw, height: ch, vision: visionRaster)
            seed = try MaskRaster(width: cw, height: ch, plane: filled)
            outcome = "fill"
        } else if why == "empty", visionFound, let visionRaster, visionShare >= SubjectDesign.found {
            seed = visionRaster
            outcome = "vision fallback"
        } else {
            return .nothingFound(.subject, provenance("none (\(why))"))
        }

        parameters["seed.identity"] = seed.identity.hex
        let matte = try await models.runMatte(seed)
        parameters["edge"] = SmartEdge.matte.rawValue
        parameters.merge(models.matte.parameters(prefix: "matte")) { a, _ in a }
        parameters["matte.design"] = SubjectMatte.version
        parameters["matte.tiles"] = String(matte.tiles)
        parameters["matte.unknown"] = String(matte.unknownShare)
        return .seed(SmartSeed(kind: .subject, raster: matte.alpha, provenance: provenance(outcome), edge: .matte))
    }
}
