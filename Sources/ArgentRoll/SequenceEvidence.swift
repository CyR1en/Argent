import Accelerate
import ArgentCore
import Foundation
import simd

public enum SequenceEvidence {
    public static func links(_ input: SequenceAims.Input, parameters: SequenceAims.Parameters) -> [SequenceAims.Link] {
        links(input, parameters: parameters, tuning: .standard)
    }

    struct Tuning: Sendable, Equatable {
        var candidates = 4
        var blockSide = 10
        var blockCells = 16
        var structuredShare: Float = 0.5
        var blockSpread: Float = 0.1
        var blockShift: Float = 0.25
        var cellShift: Float = 0.5
        var agreeingBlocks = 3
        var agreeingShare: Float = 0.25
        var detailCorrelation: Float = 0.2
        var redBlue: Float = 0.2
        var greenMagenta: Float = 0.15
        var faceOverlap: Float = 0.3
        var faceShift: Float = 0.5

        static let standard = Tuning()
    }

    static func links(_ input: SequenceAims.Input, parameters: SequenceAims.Parameters, tuning: Tuning,
                      sceneSegments: [Int?]? = nil) -> [SequenceAims.Link] {
        let frames = input.frames
        let reach = min(max(parameters.neighbours, 0), frames.count)
        guard reach > 0 else { return [] }
        var pyramids = [Pyramid?](repeating: nil, count: frames.count)
        let readInput = ParallelRead(value: input), readSegments = ParallelRead(value: sceneSegments)
        pyramids.withUnsafeMutableBufferPointer { buffer in
            let out = ParallelOutput(storage: buffer)
            DispatchQueue.concurrentPerform(iterations: frames.count) { index in
                if let segments = readSegments.value, segments[index] == nil { return }
                let input = readInput.value, frame = input.frames[index]
                guard input.analyses[frame.url] != nil, let descriptor = input.descriptors[frame.url] else { return }
                out.write(Pyramid(descriptor, minimumDetail: parameters.minimumDetail), at: index)
            }
        }
        struct Pair { let i, j: Int; let gap: Double }
        var pairs: [Pair] = []
        for i in frames.indices {
            guard pyramids[i] != nil, let start = frames[i].info.captureDate else { continue }
            for j in (i + 1)..<min(frames.count, i + 1 + reach) {
                if let sceneSegments, sceneSegments[i] != sceneSegments[j] { break }
                if sceneSegments != nil && SceneColor.captureBoundary(frames[i], frames[j], analyses: input.analyses) {
                    continue
                }
                guard pyramids[j] != nil, let end = frames[j].info.captureDate else { continue }
                let gap = abs(end.timeIntervalSince(start))
                guard gap <= parameters.maximumGap else { continue }
                pairs.append(Pair(i: i, j: j, gap: gap))
            }
        }
        guard !pairs.isEmpty else { return [] }
        let stops = sceneSegments != nil
        var found = [SequenceAims.Link??](repeating: nil, count: pairs.count)
        let readPyramids = ParallelRead(value: pyramids), readPairs = ParallelRead(value: pairs)
        found.withUnsafeMutableBufferPointer { buffer in
            let out = ParallelOutput(storage: buffer)
            DispatchQueue.concurrentPerform(iterations: pairs.count) { k in
                if stops && Task.isCancelled { return }
                let pair = readPairs.value[k], input = readInput.value, pyramids = readPyramids.value
                let frames = input.frames
                out.write(.some(link(earlier: (pair.i, frames[pair.i].info, input.analyses[frames[pair.i].url]!, pyramids[pair.i]!),
                                     later: (pair.j, frames[pair.j].info, input.analyses[frames[pair.j].url]!, pyramids[pair.j]!),
                                     gap: pair.gap, parameters: parameters, tuning: tuning, sceneColor: stops)), at: k)
            }
        }
        var links: [SequenceAims.Link] = []
        for (k, pair) in pairs.enumerated() {
            guard let outcome = found[k] else {
                let row = pair.i
                while let last = links.last, last.earlier >= row { links.removeLast() }
                break
            }
            if let link = outcome { links.append(link) }
        }
        return links
    }

    typealias Side = (index: Int, info: ARWFrameInfo, analysis: ExposureAnalysis, pyramid: Pyramid)

    static func link(earlier: Side, later: Side, gap: Double, parameters: SequenceAims.Parameters,
                     tuning: Tuning, sceneColor: Bool = false) -> SequenceAims.Link? {
        if let a = earlier.info.flashFired, let b = later.info.flashFired, a != b { return nil }
        guard let match = match(earlier.pyramid, later.pyramid, parameters: parameters, tuning: tuning) else { return nil }
        var lightChange: Float?
        if let a = earlier.info.sceneEV100, let b = later.info.sceneEV100 {
            let light = match.shift - Float(a - b)
            guard abs(light) <= parameters.lightTolerance else { return nil }
            lightChange = light
        }
        guard abs(match.colour.x) <= tuning.redBlue, abs(match.colour.y) <= tuning.greenMagenta else { return nil }

        let correlationMargin = clamp((match.correlation - parameters.minimumCorrelation) / max(1 - parameters.minimumCorrelation, 1e-6))
        let overlapMargin = clamp((match.overlap - parameters.minimumOverlap) / max(1 - parameters.minimumOverlap, 1e-6))
        let agreement = Float(match.agreeingBlocks) / Float(match.structuredBlocks)
        let time = Float(1 - gap / max(2 * parameters.maximumGap, 1e-9))
        let ramp = lightChange.map { clamp(2 * (1 - abs($0) / parameters.lightTolerance)) } ?? 1
        let flags: Float = (earlier.info.flashFired == nil || later.info.flashFired == nil ? 0.5 : 1)
            * (lightChange == nil ? 0.5 : 1)
        let confidence = clamp(agreement * (3 + correlationMargin) / 4 * (3 + overlapMargin) / 4 * time * ramp * flags)
        guard confidence > 0 else { return nil }

        let points = samples(match, earlier: earlier, later: later, limit: parameters.maximumSamples,
                             tuning: tuning, sceneColor: sceneColor)
        var link = SequenceAims.Link(earlier: earlier.index, later: later.index, shift: match.shift, lightChange: lightChange,
                                    confidence: confidence, overlap: match.overlap, correlation: match.correlation,
                                    earlierSamples: points.earlier, laterSamples: points.later, weights: points.weights)
        link.regions = points.regions
        return link
    }

    static func clamp(_ x: Float) -> Float { x.isNaN ? 0 : min(max(x, 0), 1) }

    struct Pyramid: Sendable {
        struct DenseFeatures: Sendable {
            var points: [SIMD2<Float>]
            var descriptors: [Float]
        }

        struct Level: Sendable {
            var width: Int
            var height: Int
            var log: [Float]
            var cleanLog: [Float]
            var rgb: [SIMD3<Float>]
            var cells: [(point: SIMD2<Float>, log: Float, index: Int)]
            var scale: Float
            var hasInvalid: Bool
            var rowInvalidMask: UInt64
            var invalidRowStart: [Int32]
            var invalidCols: [Int32]
            var cellColumn: [Int32]
            var cellLog: [Double]
            var cellLogSquared: [Double]
            var firstCell: [Int32]
            var prefixCount: [Int32]
            var prefixLog: [Double]
            var prefixLogSquared: [Double]
            var corners: [SIMD2<Float>]
        }

        var levels: [Level]
        var structured: [Bool]
        var detail: [Float]
        var logDetail: [Double]
        var baseFeatures: DenseFeatures

        var width: Int { levels[0].width }
        var height: Int { levels[0].height }

        init?(_ descriptor: SequenceDescriptor, minimumDetail: Float) {
            let width = descriptor.width, height = descriptor.height, count = width * height
            guard width > 0, height > 0, descriptor.rgb.count == 3 * count, descriptor.unclipped.count == count,
                  descriptor.detail.count == count else { return nil }
            let floor = 0.18 * exp2(ExposureAnalyzer.floorStops)
            let rgb = [SIMD3<Float>](unsafeUninitializedCapacity: count) { buffer, initialized in
                descriptor.rgb.withUnsafeBufferPointer { source in
                    for i in 0..<count { buffer[i] = SIMD3(source[3 * i], source[3 * i + 1], source[3 * i + 2]) }
                }
                initialized = count
            }
            var log = [Float](repeating: .nan, count: count), structured = [Bool](repeating: false, count: count)
            rgb.withUnsafeBufferPointer { rgb in
                descriptor.unclipped.withUnsafeBufferPointer { unclipped in
                    descriptor.detail.withUnsafeBufferPointer { detail in
                        log.withUnsafeMutableBufferPointer { log in
                            structured.withUnsafeMutableBufferPointer { structured in
                                func masked(_ cell: Int) -> Bool { rgb[cell] == .zero }
                                for v in 0..<height {
                                    for u in 0..<width {
                                        let cell = v * width + u, light = rgb[cell]
                                        guard light.x.isFinite, light.y.isFinite, light.z.isFinite, !masked(cell),
                                              !((u > 0 && masked(cell - 1)) || (u + 1 < width && masked(cell + 1))
                                                || (v > 0 && masked(cell - width)) || (v + 1 < height && masked(cell + width))),
                                              unclipped[cell] >= 0.9 else { continue }
                                        let luma = (light * Rec2020.luma).sum()
                                        guard luma > floor, luma.isFinite else { continue }
                                        log[cell] = log2(luma)
                                        structured[cell] = detail[cell] >= minimumDetail
                                    }
                                }
                            }
                        }
                    }
                }
            }
            self.structured = structured
            detail = descriptor.detail
            logDetail = descriptor.detail.map { log2(Double($0.isFinite ? max($0, 0.005) : 0.005)) }
            levels = [Self.level(width: width, height: height, log: log, rgb: rgb, scale: 1)]
            while levels.count < 4, levels[levels.count - 1].width >= 4, levels[levels.count - 1].height >= 4 {
                let fine = levels[levels.count - 1]
                let w = fine.width / 2, h = fine.height / 2
                var coarseLog = [Float](repeating: .nan, count: w * h), coarseRGB = [SIMD3<Float>](repeating: .zero, count: w * h)
                fine.log.withUnsafeBufferPointer { fineLog in
                    fine.rgb.withUnsafeBufferPointer { fineRGB in
                        for v in 0..<h {
                            for u in 0..<w {
                                var n: Float = 0, sum: Float = 0, light = SIMD3<Float>(repeating: 0)
                                func add(_ child: Int) {
                                    guard !fineLog[child].isNaN else { return }
                                    n += 1
                                    sum += fineLog[child]
                                    light += fineRGB[child]
                                }
                                let low = (2 * v) * fine.width + 2 * u, high = low + fine.width
                                add(low)
                                add(low + 1)
                                add(high)
                                add(high + 1)
                                guard n >= 3 else { continue }
                                coarseLog[v * w + u] = sum / n
                                coarseRGB[v * w + u] = light / n
                            }
                        }
                    }
                }
                levels.append(Self.level(width: w, height: h, log: coarseLog, rgb: coarseRGB, scale: Float(1 << levels.count)))
            }
            baseFeatures = SequenceEvidence.denseFeatures(levels[0], level: 0, turns: 0, scale: 1, onTarget: false)
        }

        static func level(width: Int, height: Int, log: [Float], rgb: [SIMD3<Float>], scale: Float) -> Level {
            var cells: [(point: SIMD2<Float>, log: Float, index: Int)] = []
            var column: [Int32] = [], logs: [Double] = [], squares: [Double] = []
            let stride = width + 1
            var firstCell = [Int32](repeating: 0, count: height * stride)
            var prefixCount = [Int32](repeating: 0, count: (height + 1) * stride)
            var prefixLog = [Double](repeating: 0, count: (height + 1) * stride)
            var prefixLogSquared = [Double](repeating: 0, count: (height + 1) * stride)
            var invalidRowStart = [Int32](repeating: 0, count: height + 1)
            var invalidCols: [Int32] = []
            cells.reserveCapacity(log.count)
            column.reserveCapacity(log.count)
            logs.reserveCapacity(log.count)
            squares.reserveCapacity(log.count)
            var hasInvalid = false
            var rowInvalidMask: UInt64 = 0
            for v in 0..<height {
                let rowBase = v * stride
                let prevP = v * stride
                let currP = (v + 1) * stride
                var rowCount: Int32 = 0
                var rowSum = 0.0, rowSqSum = 0.0
                invalidRowStart[v] = Int32(invalidCols.count)
                for u in 0..<width {
                    firstCell[rowBase + u] = Int32(cells.count)
                    let index = v * width + u
                    let val = log[index]
                    if !val.isNaN {
                        cells.append((SIMD2(Float(u) + 0.5, Float(v) + 0.5) * scale, val, index))
                        let a = Double(val)
                        let aa = a * a
                        column.append(Int32(u))
                        logs.append(a)
                        squares.append(aa)
                        rowCount &+= 1
                        rowSum += a
                        rowSqSum += aa
                    } else {
                        hasInvalid = true
                        if v < 64 { rowInvalidMask |= (UInt64(1) &<< UInt64(v)) }
                        invalidCols.append(Int32(u))
                    }
                    prefixCount[currP + u + 1] = prefixCount[prevP + u + 1] &+ rowCount
                    prefixLog[currP + u + 1] = prefixLog[prevP + u + 1] + rowSum
                    prefixLogSquared[currP + u + 1] = prefixLogSquared[prevP + u + 1] + rowSqSum
                }
                firstCell[rowBase + width] = Int32(cells.count)
            }
            invalidRowStart[height] = Int32(invalidCols.count)
            var paddedLog = log
            paddedLog.append(contentsOf: [0, 0, 0, 0])
            let cleanLog: [Float]
            if hasInvalid {
                cleanLog = [Float](unsafeUninitializedCapacity: log.count + 4) { buf, initCount in
                    log.withUnsafeBufferPointer { src in
                        for i in 0..<log.count {
                            let v = src[i]
                            buf[i] = v.isNaN ? 0 : v
                        }
                    }
                    buf[log.count] = 0; buf[log.count + 1] = 0; buf[log.count + 2] = 0; buf[log.count + 3] = 0
                    initCount = log.count + 4
                }
            } else {
                cleanLog = paddedLog
            }
            let levelCorners = SequenceEvidence.corners(width: width, height: height, log: log, unit: scale)
            return Level(width: width, height: height, log: paddedLog, cleanLog: cleanLog, rgb: rgb, cells: cells, scale: scale,
                         hasInvalid: hasInvalid, rowInvalidMask: rowInvalidMask, invalidRowStart: invalidRowStart,
                         invalidCols: invalidCols, cellColumn: column, cellLog: logs, cellLogSquared: squares,
                         firstCell: firstCell, prefixCount: prefixCount, prefixLog: prefixLog,
                         prefixLogSquared: prefixLogSquared, corners: levelCorners)
        }

        var isPortrait: Bool { height > width }
    }

    struct Alignment: Sendable, Equatable {
        var turns: Int
        var scale: Float
        var centre: SIMD2<Float>

        func turnedSize(_ width: Int, _ height: Int) -> SIMD2<Float> {
            turns % 2 == 0 ? SIMD2(Float(width), Float(height)) : SIMD2(Float(height), Float(width))
        }

        static func turned(_ p: SIMD2<Float>, turns: Int, size: SIMD2<Float>) -> SIMD2<Float> {
            switch turns & 3 {
            case 1: SIMD2(size.y - p.y, p.x)
            case 2: SIMD2(size.x - p.x, size.y - p.y)
            case 3: SIMD2(p.y, size.x - p.x)
            default: p
            }
        }

        func map(_ p: SIMD2<Float>, width: Int, height: Int) -> SIMD2<Float> {
            let size = turnedSize(width, height)
            return centre + scale * (Self.turned(p, turns: turns, size: SIMD2(Float(width), Float(height))) - size / 2)
        }

        func inverse(_ q: SIMD2<Float>, width: Int, height: Int) -> SIMD2<Float> {
            let size = turnedSize(width, height)
            return Self.turned((q - centre) / scale + size / 2, turns: (4 - turns & 3) & 3, size: size)
        }

        func overlap(source: (Int, Int), target: (Int, Int)) -> Float {
            let size = turnedSize(source.0, source.1) * scale
            let low = centre - size / 2, high = centre + size / 2
            let w = min(high.x, Float(target.0)) - max(low.x, 0), h = min(high.y, Float(target.1)) - max(low.y, 0)
            guard w > 0, h > 0 else { return 0 }
            return w * h / min(Float(target.0 * target.1), size.x * size.y)
        }
    }

    struct Candidate {
        var score: Double
        var centreX: Float
        var centreY: Float
        var scale: Float
        private var meta: UInt32

        init(alignment: Alignment, score: Double, earlierIsSource: Bool, k: Int) {
            self.score = score
            self.centreX = alignment.centre.x
            self.centreY = alignment.centre.y
            self.scale = alignment.scale
            self.meta = UInt32(alignment.turns & 3)
                | (earlierIsSource ? 4 : 0)
                | (UInt32(bitPattern: Int32(k)) &<< 3)
        }

        @inline(__always) var turns: Int { Int(meta & 3) }
        @inline(__always) var earlierIsSource: Bool { (meta & 4) != 0 }
        @inline(__always) var k: Int { Int(Int32(bitPattern: meta) >> 3) }
        @inline(__always) var alignment: Alignment {
            Alignment(turns: turns, scale: scale, centre: SIMD2(centreX, centreY))
        }
    }

    private static let sqrtNMinus3Table: [Double] = (0...1024).map { n in
        n > 3 ? Double(n - 3).squareRoot() : 0
    }

    static func level(for scale: Float, in pyramid: Pyramid, above base: Int) -> Int {
        min(base + max(0, Int(log2(scale).rounded())), pyramid.levels.count - 1)
    }

    static func score(n: Double, sa: Double, sb: Double, saa: Double, sbb: Double, sab: Double, minimum: Int) -> (z: Double, r: Double)? {
        guard n >= Double(max(minimum, 4)) else { return nil }
        let va = saa - sa * sa / n, vb = sbb - sb * sb / n
        guard va > 1e-4 * n, vb > 1e-4 * n else { return nil }
        let r = (sab - sa * sb / n) / (va * vb).squareRoot()
        return (atanh(min(r, 1 - 1e-6)) * (n - 3).squareRoot(), r)
    }

    @inline(__always)
    static func taps(_ l: Pyramid.Level, level: Int, at q: SIMD2<Float>) -> (SIMD4<Int32>, SIMD4<Float>)? {
        let unit = Float(1 << level)
        let fx = q.x / unit - 0.5, fy = q.y / unit - 0.5
        guard fx >= -0.5, fy >= -0.5, fx <= Float(l.width) - 0.5, fy <= Float(l.height) - 0.5 else { return nil }
        let cx = min(max(fx, 0), Float(l.width - 1)), cy = min(max(fy, 0), Float(l.height - 1))
        let x0 = Int(cx), y0 = Int(cy), x1 = min(x0 + 1, l.width - 1), y1 = min(y0 + 1, l.height - 1)
        let wx = cx - Float(x0), wy = cy - Float(y0)
        let indices = SIMD4<Int32>(Int32(y0 * l.width + x0), Int32(y0 * l.width + x1), Int32(y1 * l.width + x0), Int32(y1 * l.width + x1))
        let weights = SIMD4<Float>((1 - wx) * (1 - wy), wx * (1 - wy), (1 - wx) * wy, wx * wy)
        return (indices, weights)
    }

    struct Tap {
        var valid: Bool
        var low: Int
        var high: Int
        var weight: Float

        @inline(__always)
        init(_ f: Float, count: Int) {
            guard f >= -0.5, f <= Float(count) - 0.5 else {
                valid = false; low = 0; high = 0; weight = 0
                return
            }
            let c = min(max(f, 0), Float(count - 1))
            let i = Int(c)
            valid = true
            low = i
            high = min(i + 1, count - 1)
            weight = c - Float(i)
        }
    }

    @inline(__always)
    static func read(_ log: UnsafePointer<Float>, width: Int, x: Tap, y: Tap, checksValid: Bool) -> Float? {
        let wx = x.weight, wy = y.weight
        let w00 = (1 - wx) * (1 - wy), w10 = wx * (1 - wy), w01 = (1 - wx) * wy, w11 = wx * wy
        let r0 = y.low * width, r1 = y.high * width
        var value: Float = 0
        if w00 > 0 { let v = log[r0 + x.low]; if checksValid && v.isNaN { return nil }; value += w00 * v }
        if w10 > 0 { let v = log[r0 + x.high]; if checksValid && v.isNaN { return nil }; value += w10 * v }
        if w01 > 0 { let v = log[r1 + x.low]; if checksValid && v.isNaN { return nil }; value += w01 * v }
        if w11 > 0 { let v = log[r1 + x.high]; if checksValid && v.isNaN { return nil }; value += w11 * v }
        return value
    }

    @inline(__always)
    static func sampledLog(_ l: Pyramid.Level, level: Int, at q: SIMD2<Float>) -> Float? {
        let unit = Float(1 << level)
        let x = Tap(q.x / unit - 0.5, count: l.width), y = Tap(q.y / unit - 0.5, count: l.height)
        guard x.valid, y.valid else { return nil }
        return l.log.withUnsafeBufferPointer { read($0.baseAddress!, width: l.width, x: x, y: y, checksValid: true) }
    }

    @inline(__always)
    private static func readRGB(_ rgb: UnsafePointer<SIMD3<Float>>, width: Int, x: Tap, y: Tap) -> SIMD3<Float> {
        let wx = x.weight, wy = y.weight
        let w00 = (1 - wx) * (1 - wy), w10 = wx * (1 - wy), w01 = (1 - wx) * wy, w11 = wx * wy
        let r0 = y.low &* width, r1 = y.high &* width
        var value = SIMD3<Float>.zero
        if w00 > 0 { value += w00 * rgb[r0 &+ x.low] }
        if w10 > 0 { value += w10 * rgb[r0 &+ x.high] }
        if w01 > 0 { value += w01 * rgb[r1 &+ x.low] }
        if w11 > 0 { value += w11 * rgb[r1 &+ x.high] }
        return value
    }

    static func sampledLight(_ l: Pyramid.Level, level: Int, at q: SIMD2<Float>) -> SIMD3<Float> {
        let unit = Float(1 << level)
        let x = Tap(q.x / unit - 0.5, count: l.width), y = Tap(q.y / unit - 0.5, count: l.height)
        guard x.valid, y.valid else { return .zero }
        return l.rgb.withUnsafeBufferPointer { rgb in
            readRGB(rgb.baseAddress!, width: l.width, x: x, y: y)
        }
    }

    @inline(__always)
    static func mapped(_ alignment: Alignment, width: Int, height: Int, levelScale: Float, columns: Int, rows: Int,
                       intoColumns: UnsafeMutablePointer<Float>, intoRows: UnsafeMutablePointer<Float>) -> Bool {
        let half = alignment.turnedSize(width, height) / 2
        let full = SIMD2(Float(width), Float(height))
        let turns = alignment.turns & 3, scale = alignment.scale, centre = alignment.centre
        for x in 0..<columns {
            let p = (Float(x) + 0.5) * levelScale
            switch turns {
            case 1: intoColumns[x] = centre.y + scale * (p - half.y)
            case 2: intoColumns[x] = centre.x + scale * ((full.x - p) - half.x)
            case 3: intoColumns[x] = centre.y + scale * ((full.x - p) - half.y)
            default: intoColumns[x] = centre.x + scale * (p - half.x)
            }
        }
        for y in 0..<rows {
            let p = (Float(y) + 0.5) * levelScale
            switch turns {
            case 1: intoRows[y] = centre.x + scale * ((full.y - p) - half.x)
            case 2: intoRows[y] = centre.y + scale * ((full.y - p) - half.y)
            case 3: intoRows[y] = centre.x + scale * (p - half.x)
            default: intoRows[y] = centre.y + scale * (p - half.y)
            }
        }
        return turns & 1 == 1
    }

    private struct CoarsePruner {
        var b0, b1, b2, b3, b4, b5, b6, b7: Candidate
        var count: Int = 0
        let keepCount: Int
        let nearRadius: Float
        var threshold: Double = -.infinity

        @inline(__always)
        init(keepCount: Int, nearRadius: Float) {
            let empty = Candidate(alignment: Alignment(turns: 0, scale: 1, centre: .zero), score: -.infinity, earlierIsSource: true, k: 0)
            b0 = empty; b1 = empty; b2 = empty; b3 = empty
            b4 = empty; b5 = empty; b6 = empty; b7 = empty
            self.keepCount = keepCount <= 8 ? keepCount : 0
            self.nearRadius = nearRadius
        }

        @inline(__always)
        private subscript(index: Int) -> Candidate {
            get {
                switch index {
                case 0: return b0; case 1: return b1; case 2: return b2; case 3: return b3
                case 4: return b4; case 5: return b5; case 6: return b6; default: return b7
                }
            }
            set {
                switch index {
                case 0: b0 = newValue; case 1: b1 = newValue; case 2: b2 = newValue; case 3: b3 = newValue
                case 4: b4 = newValue; case 5: b5 = newValue; case 6: b6 = newValue; default: b7 = newValue
                }
            }
        }

        @inline(__always)
        mutating func accept(_ c: Candidate) -> Bool {
            guard keepCount > 0 else { return true }
            if c.score < threshold { return false }
            var conflictIdx = -1
            var conflictCount = 0
            for i in 0..<count {
                let b = self[i]
                if b.earlierIsSource == c.earlierIsSource && b.turns == c.turns && abs(b.k &- c.k) <= 2 {
                    let lim = nearRadius * (b.scale + c.scale) + 1e-3
                    if max(abs(b.centreX - c.centreX), abs(b.centreY - c.centreY)) <= lim {
                        conflictIdx = i
                        conflictCount &+= 1
                        if conflictCount > 1 { break }
                    }
                }
            }
            if conflictCount == 0 {
                if count < keepCount {
                    self[count] = c
                    count &+= 1
                } else {
                    var minI = 0
                    var minS = self[0].score
                    for i in 1..<keepCount {
                        let s = self[i].score
                        if s < minS { minS = s; minI = i }
                    }
                    if c.score > minS { self[minI] = c }
                }
            } else if conflictCount == 1 && c.score > self[conflictIdx].score {
                self[conflictIdx] = c
            }
            if count == keepCount {
                var m = self[0].score
                for i in 1..<keepCount {
                    let s = self[i].score
                    if s < m { m = s }
                }
                if m > threshold { threshold = m }
            }
            return true
        }
    }

    static func coarse(_ source: Pyramid, onto target: Pyramid, level: Int, turns: [Int], ks: ClosedRange<Int>,
                       minimumOverlap: Float, earlierIsSource: Bool, into candidates: inout [Candidate]) {
        var dummy = CoarsePruner(keepCount: 0, nearRadius: 0)
        coarse(source, onto: target, level: level, turns: turns, ks: ks,
               minimumOverlap: minimumOverlap, earlierIsSource: earlierIsSource,
               pruner: &dummy, into: &candidates)
    }

    private static func coarse(_ source: Pyramid, onto target: Pyramid, level: Int, turns: [Int], ks: ClosedRange<Int>,
                               minimumOverlap: Float, earlierIsSource: Bool,
                               pruner: inout CoarsePruner, into candidates: inout [Candidate]) {
        let from = source.levels[level]
        guard from.cells.count >= 12 else { return }
        let sourceSize = SIMD2(Float(source.width), Float(source.height))
        let targetArea = Float(target.width * target.height)
        let targetW = Float(target.width), targetH = Float(target.height)
        let columns = from.width, rows = from.height
        let maxN = columns &* rows
        let invSqrtMaxN = maxN > 3 ? (1.0 / Double(maxN &- 3).squareRoot()) : 0.0
        @inline(__always) func computeMinR2(_ t: Double) -> Double {
            guard t > 1e-4, invSqrtMaxN > 0 else { return 0 }
            let r = tanh((t - 1e-4) * invSqrtMaxN)
            return r * r * (1.0 - 1e-6)
        }

        var maxNumTx = 1, maxNumTy = 1, maxMapW = 1
        var anyChecksValid = false
        for turn in turns {
            let turned = turn % 2 == 0 ? sourceSize : SIMD2(sourceSize.y, sourceSize.x)
            for k in ks {
                let scale = exp2(Float(k) / 8)
                let l = Self.level(for: scale, in: target, above: level)
                let map = target.levels[l], unit = Float(1 << l)
                let st = scale * turned
                let lx = Int((-st.x / unit).rounded(.down)), hx = Int((targetW / unit).rounded(.up))
                let ly = Int((-st.y / unit).rounded(.down)), hy = Int((targetH / unit).rounded(.up))
                let ntx = hx - lx + 1, nty = hy - ly + 1
                if ntx > maxNumTx { maxNumTx = ntx }
                if nty > maxNumTy { maxNumTy = nty }
                if map.width > maxMapW { maxMapW = map.width }
                if map.hasInvalid { anyChecksValid = true }
            }
        }
        let batchCap = 128
        let maxRuns = max(maxNumTx, maxNumTy)
        let strideCols = columns &+ 1
        let padNumTx = (maxNumTx &+ 7) & ~3
        let padMapW = (maxMapW &+ 7) & ~3
        @inline(__always) func align16(_ n: Int) -> Int { (n &+ 15) & ~15 }
        let dblOff = 0
        let dblCount = batchCap &* 2 &+ strideCols &* 2
        let fltOff = align16(dblCount &* MemoryLayout<Double>.stride)
        let fltCount = padNumTx &* (anyChecksValid ? 5 : 3) &+ padMapW &* 2 &+ batchCap &* 2 &+ columns &* rows
        let i32Off = align16(fltOff &+ fltCount &* MemoryLayout<Float>.stride)
        let i32Count = (anyChecksValid ? maxNumTx : 1) &+ batchCap &+ columns &+ rows &* 2 &+ strideCols &+ maxRuns &* 4
        let totalBytes = i32Off &+ i32Count &* MemoryLayout<Int32>.stride

        withUnsafeTemporaryAllocation(byteCount: totalBytes, alignment: 16) { slab in
            let slabBase = slab.baseAddress!
            let ratioBuf = slabBase.advanced(by: dblOff).assumingMemoryBound(to: Double.self)
            let logBuf = ratioBuf + batchCap
            let rowLog = logBuf + batchCap
            let rowLogSq = rowLog + strideCols
            let fltBase = slabBase.advanced(by: fltOff).assumingMemoryBound(to: Float.self)
            let aLogT = fltBase
            let workFlt = aLogT + columns &* rows
            let i32Base = slabBase.advanced(by: i32Off).assumingMemoryBound(to: Int32.self)
            let subN = i32Base
            let bN = subN + (anyChecksValid ? maxNumTx : 1)
            let colOff = bN + batchCap
            let rowOff = colOff + columns
            let bRowOff = rowOff + rows
            let rowCnt = bRowOff + rows
            let colRunFirst = rowCnt + strideCols
            let colRunLast = colRunFirst + maxRuns
            let rowRunFirst = colRunLast + maxRuns
            let rowRunLast = rowRunFirst + maxRuns

            @inline(__always)
            func computeRuns(_ offsets: UnsafePointer<Int32>, len: Int, descending: Bool,
                             from low: Int, through high: Int, count: Int,
                             outFirst: UnsafeMutablePointer<Int32>, outLast: UnsafeMutablePointer<Int32>) {
                let n = high &- low &+ 1
                if !descending {
                    var f = len, l = len &- 1
                    for idx in 0..<n {
                        let t = low &+ idx
                        while f > 0 && Int(offsets[f &- 1]) &+ t >= 0 { f &-= 1 }
                        while l >= 0 && Int(offsets[l]) &+ t >= count { l &-= 1 }
                        if f <= l {
                            outFirst[idx] = Int32(f)
                            outLast[idx] = Int32(l)
                        } else {
                            outFirst[idx] = -1
                            outLast[idx] = -2
                        }
                    }
                } else {
                    var f = 0, l = -1
                    for idx in 0..<n {
                        let t = low &+ idx
                        while f < len && Int(offsets[f]) &+ t >= count { f &+= 1 }
                        while l &+ 1 < len && Int(offsets[l &+ 1]) &+ t >= 0 { l &+= 1 }
                        if f <= l {
                            outFirst[idx] = Int32(f)
                            outLast[idx] = Int32(l)
                        } else {
                            outFirst[idx] = -1
                            outLast[idx] = -2
                        }
                    }
                }
            }

            let mask1 = SIMDMask<SIMD4<Int32>>(SIMD4(-1, 0, 0, 0))
            let mask2 = SIMDMask<SIMD4<Int32>>(SIMD4(-1, -1, 0, 0))
            let mask3 = SIMDMask<SIMD4<Int32>>(SIMD4(-1, -1, -1, 0))
            let maskAll = SIMDMask<SIMD4<Int32>>(SIMD4(-1, -1, -1, -1))
            let z4 = SIMD4<Float>.zero

            from.firstCell.withUnsafeBufferPointer { firstCell in
                from.cellColumn.withUnsafeBufferPointer { cellColumn in
                    from.cellLog.withUnsafeBufferPointer { cellLog in
                        from.cellLogSquared.withUnsafeBufferPointer { cellLogSquared in
                            from.log.withUnsafeBufferPointer { fromRawLogBuf in
                                from.cleanLog.withUnsafeBufferPointer { fromCleanLogBuf in
                                    from.prefixCount.withUnsafeBufferPointer { prefixCountBuf in
                                        from.prefixLog.withUnsafeBufferPointer { prefixLog in
                                            from.prefixLogSquared.withUnsafeBufferPointer { prefixLogSq in
                                                let aRawBase = fromRawLogBuf.baseAddress!
                                                let aLogBase = fromCleanLogBuf.baseAddress!
                                                for y in 0..<rows {
                                                    let srcRow = aLogBase + y &* columns
                                                    for x in 0..<columns {
                                                        aLogT[x &* rows &+ y] = srcRow[x]
                                                    }
                                                }
                                                let pCnt = prefixCountBuf.baseAddress!
                                                let pLog = prefixLog.baseAddress!
                                                let pLogSq = prefixLogSq.baseAddress!
                                                let fromHasInv = from.hasInvalid
                                                let fromFewInv = from.invalidCols.count * 4 <= columns * rows
                                                var minR2 = computeMinR2(pruner.threshold)

                                                for turn in turns {
                                                    let colDesc = (turn & 2) != 0
                                                    let rowDesc = (turn & 3 == 1 || turn & 3 == 2)
                                                    for k in ks {
                                                        let scale = exp2(Float(k) / 8)
                                                        let l = Self.level(for: scale, in: target, above: level)
                                                        let map = target.levels[l], unit = Float(1 << l)
                                                        let turned = turn % 2 == 0 ? sourceSize : SIMD2(sourceSize.y, sourceSize.x)
                                                        let scaledTurned = scale * turned
                                                        let halfScaledTurned = scaledTurned / 2
                                                        let minArea = min(targetArea, scaledTurned.x * scaledTurned.y)
                                                        let minOverlapArea = minimumOverlap * minArea
                                                        let swapped = turn & 1 == 1
                                                        for x in 0..<columns {
                                                            let p = (Float(x) + 0.5) * from.scale
                                                            let t = colDesc ? sourceSize.x - p : p
                                                            colOff[x] = Int32(((scale * t) / unit).rounded(.down))
                                                        }
                                                        for y in 0..<rows {
                                                            let p = (Float(y) + 0.5) * from.scale
                                                            let t = rowDesc ? sourceSize.y - p : p
                                                            rowOff[y] = Int32(((scale * t) / unit).rounded(.down))
                                                        }
                                                        let lowX = Int((-scaledTurned.x / unit).rounded(.down)), highX = Int((targetW / unit).rounded(.up))
                                                        let lowY = Int((-scaledTurned.y / unit).rounded(.down)), highY = Int((targetH / unit).rounded(.up))
                                                        if swapped {
                                                            computeRuns(colOff, len: columns, descending: colDesc, from: lowY, through: highY, count: map.height, outFirst: colRunFirst, outLast: colRunLast)
                                                            computeRuns(rowOff, len: rows, descending: rowDesc, from: lowX, through: highX, count: map.width, outFirst: rowRunFirst, outLast: rowRunLast)
                                                        } else {
                                                            computeRuns(colOff, len: columns, descending: colDesc, from: lowX, through: highX, count: map.width, outFirst: colRunFirst, outLast: colRunLast)
                                                            computeRuns(rowOff, len: rows, descending: rowDesc, from: lowY, through: highY, count: map.height, outFirst: rowRunFirst, outLast: rowRunLast)
                                                        }
                                                        let checksValid = map.hasInvalid, mapWidth = map.width, stride = columns + 1
                                                        let mapFewInv = map.invalidCols.count * 4 <= mapWidth * map.height
                                                        let fastPath = !swapped && fromFewInv && mapFewInv
                                                        map.log.withUnsafeBufferPointer { log in
                                                            let mLog = log.baseAddress!
                                                            map.cleanLog.withUnsafeBufferPointer { mCleanBuf in
                                                                let mClean = mCleanBuf.baseAddress!
                                                                if fastPath {
                                                                    let numTxPad = ((highX - lowX + 1) &+ 7) & ~3
                                                                    let mapWPad = (mapWidth &+ 7) & ~3
                                                                    let accSb = workFlt
                                                                    let accSbb = accSb + numTxPad
                                                                    let accSab = accSbb + numTxPad
                                                                    let colSumB = accSab + numTxPad
                                                                    let colSumBB = colSumB + mapWPad
                                                                    let subSa = colSumBB + mapWPad
                                                                    let subSaa = subSa + numTxPad
                                                                    let bCX = workFlt + (numTxPad &* (checksValid ? 5 : 3) &+ mapWPad &* 2)
                                                                    let bCY = bCX + batchCap
                                                                    var batchCount = 0
                                                                    @inline(__always) func flushBatch() {
                                                                        guard batchCount > 0 else { return }
                                                                        var cnt = Int32(batchCount)
                                                                        vvlog(logBuf, ratioBuf, &cnt)
                                                                        let tableCount = sqrtNMinus3Table.count
                                                                        let prevThresh = pruner.threshold
                                                                        sqrtNMinus3Table.withUnsafeBufferPointer { sqBuf in
                                                                            let sqPtr = sqBuf.baseAddress!
                                                                            for i in 0..<batchCount {
                                                                                let ni = Int(bN[i])
                                                                                let s = ni < tableCount ? sqPtr[ni] : Double(ni - 3).squareRoot()
                                                                                let z = 0.5 * logBuf[i] * s
                                                                                let cand = Candidate(
                                                                                    alignment: Alignment(turns: turn, scale: scale, centre: SIMD2(bCX[i], bCY[i])),
                                                                                    score: z, earlierIsSource: earlierIsSource, k: k)
                                                                                if pruner.accept(cand) {
                                                                                    candidates.append(cand)
                                                                                }
                                                                            }
                                                                        }
                                                                        if pruner.threshold > prevThresh {
                                                                            minR2 = computeMinR2(pruner.threshold)
                                                                        }
                                                                        batchCount = 0
                                                                    }
                                                                    let mapW4 = mapWidth & ~3
                                                                    let invUnit = 1.0 / unit
                                                                    for ty in lowY...highY {
                                                                        let cornerY = Float(ty) * unit
                                                                        let oh = min(cornerY + scaledTurned.y, targetH) - max(cornerY, 0)
                                                                        guard oh > 0 else { continue }
                                                                        let firstRow = Int(rowRunFirst[ty &- lowY]), lastRow = Int(rowRunLast[ty &- lowY])
                                                                        guard firstRow <= lastRow else { continue }
                                                                        let rowCount = lastRow &- firstRow &+ 1
                                                                        let minOw = minOverlapArea / oh
                                                                        guard scaledTurned.x >= minOw && targetW >= minOw else { continue }
                                                                        var validLowX = max(lowX, Int(((minOw - scaledTurned.x) * invUnit).rounded(.up)) &- 1)
                                                                        var validHighX = min(highX, Int(((targetW - minOw) * invUnit).rounded(.down)) &+ 1)
                                                                        while validLowX <= validHighX {
                                                                            let cx = Float(validLowX) * unit
                                                                            let ow = min(cx + scaledTurned.x, targetW) - max(cx, 0)
                                                                            let fc = Int(colRunFirst[validLowX &- lowX]), lc = Int(colRunLast[validLowX &- lowX])
                                                                            if ow > 0 && ow * oh >= minOverlapArea && fc <= lc && (lc &- fc &+ 1) &* rowCount >= 12 { break }
                                                                            validLowX &+= 1
                                                                        }
                                                                        while validHighX >= validLowX {
                                                                            let cx = Float(validHighX) * unit
                                                                            let ow = min(cx + scaledTurned.x, targetW) - max(cx, 0)
                                                                            let fc = Int(colRunFirst[validHighX &- lowX]), lc = Int(colRunLast[validHighX &- lowX])
                                                                            if ow > 0 && ow * oh >= minOverlapArea && fc <= lc && (lc &- fc &+ 1) &* rowCount >= 12 { break }
                                                                            validHighX &-= 1
                                                                        }
                                                                        guard validLowX <= validHighX else { continue }
                                                                        let validCount = validHighX &- validLowX &+ 1
                                                                        var bxZ = 0
                                                                        while bxZ < mapWPad {
                                                                            UnsafeMutableRawPointer(colSumB + bxZ).storeBytes(of: z4, as: SIMD4<Float>.self)
                                                                            UnsafeMutableRawPointer(colSumBB + bxZ).storeBytes(of: z4, as: SIMD4<Float>.self)
                                                                            bxZ &+= 4
                                                                        }
                                                                        for yi in 0..<rowCount {
                                                                            let rowBase = (Int(rowOff[firstRow &+ yi]) &+ ty) &* mapWidth
                                                                            bRowOff[yi] = Int32(rowBase)
                                                                            let bRow = mClean + rowBase
                                                                            var bx = 0
                                                                            while bx < mapW4 {
                                                                                let vb = UnsafeRawPointer(bRow + bx).loadUnaligned(as: SIMD4<Float>.self)
                                                                                let sbPrev = UnsafeRawPointer(colSumB + bx).loadUnaligned(as: SIMD4<Float>.self)
                                                                                let sbbPrev = UnsafeRawPointer(colSumBB + bx).loadUnaligned(as: SIMD4<Float>.self)
                                                                                UnsafeMutableRawPointer(colSumB + bx).storeBytes(of: sbPrev + vb, as: SIMD4<Float>.self)
                                                                                UnsafeMutableRawPointer(colSumBB + bx).storeBytes(of: sbbPrev + vb * vb, as: SIMD4<Float>.self)
                                                                                bx &+= 4
                                                                            }
                                                                            while bx < mapWidth {
                                                                                let b = bRow[bx]
                                                                                colSumB[bx] += b
                                                                                colSumBB[bx] += b * b
                                                                                bx &+= 1
                                                                            }
                                                                        }
                                                                        let vcPad = (validCount &+ 7) & ~3
                                                                        var tZ = 0
                                                                        while tZ < vcPad {
                                                                            UnsafeMutableRawPointer(accSb + tZ).storeBytes(of: z4, as: SIMD4<Float>.self)
                                                                            UnsafeMutableRawPointer(accSbb + tZ).storeBytes(of: z4, as: SIMD4<Float>.self)
                                                                            UnsafeMutableRawPointer(accSab + tZ).storeBytes(of: z4, as: SIMD4<Float>.self)
                                                                            tZ &+= 4
                                                                        }
                                                                        for x in 0..<columns {
                                                                            let co = Int(colOff[x])
                                                                            let tStart = max(validLowX, -co)
                                                                            let tEnd = min(validHighX &+ 1, mapWidth &- co)
                                                                            guard tStart < tEnd else { continue }
                                                                            let len = tEnd &- tStart
                                                                            let dst = tStart &- validLowX
                                                                            let src = co &+ tStart
                                                                            let aCol = aLogT + (x &* rows &+ firstRow)
                                                                            var c = 0
                                                                            while c &+ 16 <= len {
                                                                                let dc = dst &+ c, sc = src &+ c
                                                                                UnsafeMutableRawPointer(accSb + dc).storeBytes(of: UnsafeRawPointer(accSb + dc).loadUnaligned(as: SIMD4<Float>.self) + UnsafeRawPointer(colSumB + sc).loadUnaligned(as: SIMD4<Float>.self), as: SIMD4<Float>.self)
                                                                                UnsafeMutableRawPointer(accSb + dc + 4).storeBytes(of: UnsafeRawPointer(accSb + dc + 4).loadUnaligned(as: SIMD4<Float>.self) + UnsafeRawPointer(colSumB + sc + 4).loadUnaligned(as: SIMD4<Float>.self), as: SIMD4<Float>.self)
                                                                                UnsafeMutableRawPointer(accSb + dc + 8).storeBytes(of: UnsafeRawPointer(accSb + dc + 8).loadUnaligned(as: SIMD4<Float>.self) + UnsafeRawPointer(colSumB + sc + 8).loadUnaligned(as: SIMD4<Float>.self), as: SIMD4<Float>.self)
                                                                                UnsafeMutableRawPointer(accSb + dc + 12).storeBytes(of: UnsafeRawPointer(accSb + dc + 12).loadUnaligned(as: SIMD4<Float>.self) + UnsafeRawPointer(colSumB + sc + 12).loadUnaligned(as: SIMD4<Float>.self), as: SIMD4<Float>.self)
                                                                                UnsafeMutableRawPointer(accSbb + dc).storeBytes(of: UnsafeRawPointer(accSbb + dc).loadUnaligned(as: SIMD4<Float>.self) + UnsafeRawPointer(colSumBB + sc).loadUnaligned(as: SIMD4<Float>.self), as: SIMD4<Float>.self)
                                                                                UnsafeMutableRawPointer(accSbb + dc + 4).storeBytes(of: UnsafeRawPointer(accSbb + dc + 4).loadUnaligned(as: SIMD4<Float>.self) + UnsafeRawPointer(colSumBB + sc + 4).loadUnaligned(as: SIMD4<Float>.self), as: SIMD4<Float>.self)
                                                                                UnsafeMutableRawPointer(accSbb + dc + 8).storeBytes(of: UnsafeRawPointer(accSbb + dc + 8).loadUnaligned(as: SIMD4<Float>.self) + UnsafeRawPointer(colSumBB + sc + 8).loadUnaligned(as: SIMD4<Float>.self), as: SIMD4<Float>.self)
                                                                                UnsafeMutableRawPointer(accSbb + dc + 12).storeBytes(of: UnsafeRawPointer(accSbb + dc + 12).loadUnaligned(as: SIMD4<Float>.self) + UnsafeRawPointer(colSumBB + sc + 12).loadUnaligned(as: SIMD4<Float>.self), as: SIMD4<Float>.self)
                                                                                var v0 = UnsafeRawPointer(accSab + dc).loadUnaligned(as: SIMD4<Float>.self)
                                                                                var v1 = UnsafeRawPointer(accSab + dc + 4).loadUnaligned(as: SIMD4<Float>.self)
                                                                                var v2 = UnsafeRawPointer(accSab + dc + 8).loadUnaligned(as: SIMD4<Float>.self)
                                                                                var v3 = UnsafeRawPointer(accSab + dc + 12).loadUnaligned(as: SIMD4<Float>.self)
                                                                                for yi in 0..<rowCount {
                                                                                    let vA = SIMD4<Float>(repeating: aCol[yi])
                                                                                    let bPtr = mClean + (Int(bRowOff[yi]) &+ sc)
                                                                                    v0 += vA * UnsafeRawPointer(bPtr).loadUnaligned(as: SIMD4<Float>.self)
                                                                                    v1 += vA * UnsafeRawPointer(bPtr + 4).loadUnaligned(as: SIMD4<Float>.self)
                                                                                    v2 += vA * UnsafeRawPointer(bPtr + 8).loadUnaligned(as: SIMD4<Float>.self)
                                                                                    v3 += vA * UnsafeRawPointer(bPtr + 12).loadUnaligned(as: SIMD4<Float>.self)
                                                                                }
                                                                                UnsafeMutableRawPointer(accSab + dc).storeBytes(of: v0, as: SIMD4<Float>.self)
                                                                                UnsafeMutableRawPointer(accSab + dc + 4).storeBytes(of: v1, as: SIMD4<Float>.self)
                                                                                UnsafeMutableRawPointer(accSab + dc + 8).storeBytes(of: v2, as: SIMD4<Float>.self)
                                                                                UnsafeMutableRawPointer(accSab + dc + 12).storeBytes(of: v3, as: SIMD4<Float>.self)
                                                                                c &+= 16
                                                                            }
                                                                            let rem = len &- c
                                                                            if rem > 0 {
                                                                                let dc = dst &+ c, sc = src &+ c
                                                                                let tail = rem & 3
                                                                                let lastMask = tail == 0 ? maskAll : (tail == 1 ? mask1 : (tail == 2 ? mask2 : mask3))
                                                                                if rem > 12 {
                                                                                    UnsafeMutableRawPointer(accSb + dc).storeBytes(of: UnsafeRawPointer(accSb + dc).loadUnaligned(as: SIMD4<Float>.self) + UnsafeRawPointer(colSumB + sc).loadUnaligned(as: SIMD4<Float>.self), as: SIMD4<Float>.self)
                                                                                    UnsafeMutableRawPointer(accSb + dc + 4).storeBytes(of: UnsafeRawPointer(accSb + dc + 4).loadUnaligned(as: SIMD4<Float>.self) + UnsafeRawPointer(colSumB + sc + 4).loadUnaligned(as: SIMD4<Float>.self), as: SIMD4<Float>.self)
                                                                                    UnsafeMutableRawPointer(accSb + dc + 8).storeBytes(of: UnsafeRawPointer(accSb + dc + 8).loadUnaligned(as: SIMD4<Float>.self) + UnsafeRawPointer(colSumB + sc + 8).loadUnaligned(as: SIMD4<Float>.self), as: SIMD4<Float>.self)
                                                                                    let oSb3 = UnsafeRawPointer(accSb + dc + 12).loadUnaligned(as: SIMD4<Float>.self)
                                                                                    UnsafeMutableRawPointer(accSb + dc + 12).storeBytes(of: oSb3.replacing(with: oSb3 + UnsafeRawPointer(colSumB + sc + 12).loadUnaligned(as: SIMD4<Float>.self), where: lastMask), as: SIMD4<Float>.self)
                                                                                    UnsafeMutableRawPointer(accSbb + dc).storeBytes(of: UnsafeRawPointer(accSbb + dc).loadUnaligned(as: SIMD4<Float>.self) + UnsafeRawPointer(colSumBB + sc).loadUnaligned(as: SIMD4<Float>.self), as: SIMD4<Float>.self)
                                                                                    UnsafeMutableRawPointer(accSbb + dc + 4).storeBytes(of: UnsafeRawPointer(accSbb + dc + 4).loadUnaligned(as: SIMD4<Float>.self) + UnsafeRawPointer(colSumBB + sc + 4).loadUnaligned(as: SIMD4<Float>.self), as: SIMD4<Float>.self)
                                                                                    UnsafeMutableRawPointer(accSbb + dc + 8).storeBytes(of: UnsafeRawPointer(accSbb + dc + 8).loadUnaligned(as: SIMD4<Float>.self) + UnsafeRawPointer(colSumBB + sc + 8).loadUnaligned(as: SIMD4<Float>.self), as: SIMD4<Float>.self)
                                                                                    let oSbb3 = UnsafeRawPointer(accSbb + dc + 12).loadUnaligned(as: SIMD4<Float>.self)
                                                                                    UnsafeMutableRawPointer(accSbb + dc + 12).storeBytes(of: oSbb3.replacing(with: oSbb3 + UnsafeRawPointer(colSumBB + sc + 12).loadUnaligned(as: SIMD4<Float>.self), where: lastMask), as: SIMD4<Float>.self)
                                                                                    var v0 = UnsafeRawPointer(accSab + dc).loadUnaligned(as: SIMD4<Float>.self)
                                                                                    var v1 = UnsafeRawPointer(accSab + dc + 4).loadUnaligned(as: SIMD4<Float>.self)
                                                                                    var v2 = UnsafeRawPointer(accSab + dc + 8).loadUnaligned(as: SIMD4<Float>.self)
                                                                                    let old3 = UnsafeRawPointer(accSab + dc + 12).loadUnaligned(as: SIMD4<Float>.self)
                                                                                    var v3 = old3
                                                                                    for yi in 0..<rowCount {
                                                                                        let vA = SIMD4<Float>(repeating: aCol[yi])
                                                                                        let bPtr = mClean + (Int(bRowOff[yi]) &+ sc)
                                                                                        v0 += vA * UnsafeRawPointer(bPtr).loadUnaligned(as: SIMD4<Float>.self)
                                                                                        v1 += vA * UnsafeRawPointer(bPtr + 4).loadUnaligned(as: SIMD4<Float>.self)
                                                                                        v2 += vA * UnsafeRawPointer(bPtr + 8).loadUnaligned(as: SIMD4<Float>.self)
                                                                                        v3 += vA * UnsafeRawPointer(bPtr + 12).loadUnaligned(as: SIMD4<Float>.self)
                                                                                    }
                                                                                    UnsafeMutableRawPointer(accSab + dc).storeBytes(of: v0, as: SIMD4<Float>.self)
                                                                                    UnsafeMutableRawPointer(accSab + dc + 4).storeBytes(of: v1, as: SIMD4<Float>.self)
                                                                                    UnsafeMutableRawPointer(accSab + dc + 8).storeBytes(of: v2, as: SIMD4<Float>.self)
                                                                                    UnsafeMutableRawPointer(accSab + dc + 12).storeBytes(of: old3.replacing(with: v3, where: lastMask), as: SIMD4<Float>.self)
                                                                                } else if rem > 8 {
                                                                                    UnsafeMutableRawPointer(accSb + dc).storeBytes(of: UnsafeRawPointer(accSb + dc).loadUnaligned(as: SIMD4<Float>.self) + UnsafeRawPointer(colSumB + sc).loadUnaligned(as: SIMD4<Float>.self), as: SIMD4<Float>.self)
                                                                                    UnsafeMutableRawPointer(accSb + dc + 4).storeBytes(of: UnsafeRawPointer(accSb + dc + 4).loadUnaligned(as: SIMD4<Float>.self) + UnsafeRawPointer(colSumB + sc + 4).loadUnaligned(as: SIMD4<Float>.self), as: SIMD4<Float>.self)
                                                                                    let oSb2 = UnsafeRawPointer(accSb + dc + 8).loadUnaligned(as: SIMD4<Float>.self)
                                                                                    UnsafeMutableRawPointer(accSb + dc + 8).storeBytes(of: oSb2.replacing(with: oSb2 + UnsafeRawPointer(colSumB + sc + 8).loadUnaligned(as: SIMD4<Float>.self), where: lastMask), as: SIMD4<Float>.self)
                                                                                    UnsafeMutableRawPointer(accSbb + dc).storeBytes(of: UnsafeRawPointer(accSbb + dc).loadUnaligned(as: SIMD4<Float>.self) + UnsafeRawPointer(colSumBB + sc).loadUnaligned(as: SIMD4<Float>.self), as: SIMD4<Float>.self)
                                                                                    UnsafeMutableRawPointer(accSbb + dc + 4).storeBytes(of: UnsafeRawPointer(accSbb + dc + 4).loadUnaligned(as: SIMD4<Float>.self) + UnsafeRawPointer(colSumBB + sc + 4).loadUnaligned(as: SIMD4<Float>.self), as: SIMD4<Float>.self)
                                                                                    let oSbb2 = UnsafeRawPointer(accSbb + dc + 8).loadUnaligned(as: SIMD4<Float>.self)
                                                                                    UnsafeMutableRawPointer(accSbb + dc + 8).storeBytes(of: oSbb2.replacing(with: oSbb2 + UnsafeRawPointer(colSumBB + sc + 8).loadUnaligned(as: SIMD4<Float>.self), where: lastMask), as: SIMD4<Float>.self)
                                                                                    var v0 = UnsafeRawPointer(accSab + dc).loadUnaligned(as: SIMD4<Float>.self)
                                                                                    var v1 = UnsafeRawPointer(accSab + dc + 4).loadUnaligned(as: SIMD4<Float>.self)
                                                                                    let old2 = UnsafeRawPointer(accSab + dc + 8).loadUnaligned(as: SIMD4<Float>.self)
                                                                                    var v2 = old2
                                                                                    for yi in 0..<rowCount {
                                                                                        let vA = SIMD4<Float>(repeating: aCol[yi])
                                                                                        let bPtr = mClean + (Int(bRowOff[yi]) &+ sc)
                                                                                        v0 += vA * UnsafeRawPointer(bPtr).loadUnaligned(as: SIMD4<Float>.self)
                                                                                        v1 += vA * UnsafeRawPointer(bPtr + 4).loadUnaligned(as: SIMD4<Float>.self)
                                                                                        v2 += vA * UnsafeRawPointer(bPtr + 8).loadUnaligned(as: SIMD4<Float>.self)
                                                                                    }
                                                                                    UnsafeMutableRawPointer(accSab + dc).storeBytes(of: v0, as: SIMD4<Float>.self)
                                                                                    UnsafeMutableRawPointer(accSab + dc + 4).storeBytes(of: v1, as: SIMD4<Float>.self)
                                                                                    UnsafeMutableRawPointer(accSab + dc + 8).storeBytes(of: old2.replacing(with: v2, where: lastMask), as: SIMD4<Float>.self)
                                                                                } else if rem > 4 {
                                                                                    UnsafeMutableRawPointer(accSb + dc).storeBytes(of: UnsafeRawPointer(accSb + dc).loadUnaligned(as: SIMD4<Float>.self) + UnsafeRawPointer(colSumB + sc).loadUnaligned(as: SIMD4<Float>.self), as: SIMD4<Float>.self)
                                                                                    let oSb1 = UnsafeRawPointer(accSb + dc + 4).loadUnaligned(as: SIMD4<Float>.self)
                                                                                    UnsafeMutableRawPointer(accSb + dc + 4).storeBytes(of: oSb1.replacing(with: oSb1 + UnsafeRawPointer(colSumB + sc + 4).loadUnaligned(as: SIMD4<Float>.self), where: lastMask), as: SIMD4<Float>.self)
                                                                                    UnsafeMutableRawPointer(accSbb + dc).storeBytes(of: UnsafeRawPointer(accSbb + dc).loadUnaligned(as: SIMD4<Float>.self) + UnsafeRawPointer(colSumBB + sc).loadUnaligned(as: SIMD4<Float>.self), as: SIMD4<Float>.self)
                                                                                    let oSbb1 = UnsafeRawPointer(accSbb + dc + 4).loadUnaligned(as: SIMD4<Float>.self)
                                                                                    UnsafeMutableRawPointer(accSbb + dc + 4).storeBytes(of: oSbb1.replacing(with: oSbb1 + UnsafeRawPointer(colSumBB + sc + 4).loadUnaligned(as: SIMD4<Float>.self), where: lastMask), as: SIMD4<Float>.self)
                                                                                    var v0 = UnsafeRawPointer(accSab + dc).loadUnaligned(as: SIMD4<Float>.self)
                                                                                    let old1 = UnsafeRawPointer(accSab + dc + 4).loadUnaligned(as: SIMD4<Float>.self)
                                                                                    var v1 = old1
                                                                                    for yi in 0..<rowCount {
                                                                                        let vA = SIMD4<Float>(repeating: aCol[yi])
                                                                                        let bPtr = mClean + (Int(bRowOff[yi]) &+ sc)
                                                                                        v0 += vA * UnsafeRawPointer(bPtr).loadUnaligned(as: SIMD4<Float>.self)
                                                                                        v1 += vA * UnsafeRawPointer(bPtr + 4).loadUnaligned(as: SIMD4<Float>.self)
                                                                                    }
                                                                                    UnsafeMutableRawPointer(accSab + dc).storeBytes(of: v0, as: SIMD4<Float>.self)
                                                                                    UnsafeMutableRawPointer(accSab + dc + 4).storeBytes(of: old1.replacing(with: v1, where: lastMask), as: SIMD4<Float>.self)
                                                                                } else {
                                                                                    let oSb0 = UnsafeRawPointer(accSb + dc).loadUnaligned(as: SIMD4<Float>.self)
                                                                                    UnsafeMutableRawPointer(accSb + dc).storeBytes(of: oSb0.replacing(with: oSb0 + UnsafeRawPointer(colSumB + sc).loadUnaligned(as: SIMD4<Float>.self), where: lastMask), as: SIMD4<Float>.self)
                                                                                    let oSbb0 = UnsafeRawPointer(accSbb + dc).loadUnaligned(as: SIMD4<Float>.self)
                                                                                    UnsafeMutableRawPointer(accSbb + dc).storeBytes(of: oSbb0.replacing(with: oSbb0 + UnsafeRawPointer(colSumBB + sc).loadUnaligned(as: SIMD4<Float>.self), where: lastMask), as: SIMD4<Float>.self)
                                                                                    let old0 = UnsafeRawPointer(accSab + dc).loadUnaligned(as: SIMD4<Float>.self)
                                                                                    var v0 = old0
                                                                                    for yi in 0..<rowCount {
                                                                                        let vA = SIMD4<Float>(repeating: aCol[yi])
                                                                                        let bPtr = mClean + (Int(bRowOff[yi]) &+ sc)
                                                                                        v0 += vA * UnsafeRawPointer(bPtr).loadUnaligned(as: SIMD4<Float>.self)
                                                                                    }
                                                                                    UnsafeMutableRawPointer(accSab + dc).storeBytes(of: old0.replacing(with: v0, where: lastMask), as: SIMD4<Float>.self)
                                                                                }
                                                                            }
                                                                        }
                                                                        if fromHasInv {
                                                                            from.invalidRowStart.withUnsafeBufferPointer { fStart in
                                                                                from.invalidCols.withUnsafeBufferPointer { fCols in
                                                                                    for y in firstRow...lastRow {
                                                                                        let beg = Int(fStart[y]), end = Int(fStart[y &+ 1])
                                                                                        guard beg < end else { continue }
                                                                                        let bRow = mClean + Int(bRowOff[y &- firstRow])
                                                                                        for m in beg..<end {
                                                                                            let x = Int(fCols[m])
                                                                                            let co = Int(colOff[x])
                                                                                            let tStart = max(validLowX, -co)
                                                                                            let tEnd = min(validHighX &+ 1, mapWidth &- co)
                                                                                            guard tStart < tEnd else { continue }
                                                                                            for tx in tStart..<tEnd {
                                                                                                let b = bRow[co &+ tx]
                                                                                                let idx = tx &- validLowX
                                                                                                accSb[idx] -= b
                                                                                                accSbb[idx] -= b * b
                                                                                            }
                                                                                        }
                                                                                    }
                                                                                }
                                                                            }
                                                                        }
                                                                        if checksValid {
                                                                            for t in 0..<validCount { subN[t] = 0; subSa[t] = 0; subSaa[t] = 0 }
                                                                            map.invalidRowStart.withUnsafeBufferPointer { mStart in
                                                                                map.invalidCols.withUnsafeBufferPointer { mCols in
                                                                                    for y in firstRow...lastRow {
                                                                                        let by = Int(rowOff[y]) &+ ty
                                                                                        let beg = Int(mStart[by]), end = Int(mStart[by &+ 1])
                                                                                        guard beg < end else { continue }
                                                                                        let aRow = aRawBase + (y &* columns)
                                                                                        for m in beg..<end {
                                                                                            let bx = Int(mCols[m])
                                                                                            for x in 0..<columns {
                                                                                                let tx = bx &- Int(colOff[x])
                                                                                                guard tx >= validLowX, tx <= validHighX else { continue }
                                                                                                let a = aRow[x]
                                                                                                guard !a.isNaN else { continue }
                                                                                                let idx = tx &- validLowX
                                                                                                subN[idx] &+= 1
                                                                                                subSa[idx] += a
                                                                                                subSaa[idx] += a * a
                                                                                            }
                                                                                        }
                                                                                    }
                                                                                }
                                                                            }
                                                                        }
                                                                        let pTop = firstRow &* stride
                                                                        let pBot = (lastRow &+ 1) &* stride
                                                                        for c in 0...columns {
                                                                            rowCnt[c] = pCnt[pBot &+ c] &- pCnt[pTop &+ c]
                                                                            rowLog[c] = pLog[pBot &+ c] - pLog[pTop &+ c]
                                                                            rowLogSq[c] = pLogSq[pBot &+ c] - pLogSq[pTop &+ c]
                                                                        }
                                                                        let cyVal = cornerY + halfScaledTurned.y
                                                                        if !checksValid {
                                                                            for tx in validLowX...validHighX {
                                                                                let firstColumn = Int(colRunFirst[tx &- lowX]), lastColumn = Int(colRunLast[tx &- lowX])
                                                                                let c1 = lastColumn &+ 1
                                                                                let countInt = Int(rowCnt[c1] &- rowCnt[firstColumn])
                                                                                guard countInt >= 12 else { continue }
                                                                                let idx = tx &- validLowX
                                                                                let n = Double(countInt)
                                                                                let sa = rowLog[c1] - rowLog[firstColumn]
                                                                                let sb = Double(accSb[idx]), sab = Double(accSab[idx])
                                                                                let nCov = n * sab - sa * sb
                                                                                guard nCov > 0 else { continue }
                                                                                let n2Eps = 1e-4 * n * n
                                                                                let saa = rowLogSq[c1] - rowLogSq[firstColumn]
                                                                                let nVa = n * saa - sa * sa
                                                                                guard nVa > n2Eps else { continue }
                                                                                let sbb = Double(accSbb[idx])
                                                                                let nVb = n * sbb - sb * sb
                                                                                guard nVb > n2Eps else { continue }
                                                                                let n2Vab = nVa * nVb
                                                                                guard nCov * nCov >= minR2 * n2Vab else { continue }
                                                                                let r = nCov / n2Vab.squareRoot()
                                                                                guard r > 0 else { continue }
                                                                                let rc = min(r, 1 - 1e-6)
                                                                                ratioBuf[batchCount] = (1.0 + rc) / (1.0 - rc)
                                                                                bN[batchCount] = Int32(countInt)
                                                                                bCX[batchCount] = Float(tx) * unit + halfScaledTurned.x
                                                                                bCY[batchCount] = cyVal
                                                                                batchCount &+= 1
                                                                                if batchCount == batchCap { flushBatch() }
                                                                            }
                                                                        } else {
                                                                            for tx in validLowX...validHighX {
                                                                                let firstColumn = Int(colRunFirst[tx &- lowX]), lastColumn = Int(colRunLast[tx &- lowX])
                                                                                let idx = tx &- validLowX
                                                                                let c1 = lastColumn &+ 1
                                                                                let countInt = Int(rowCnt[c1] &- rowCnt[firstColumn]) &- Int(subN[idx])
                                                                                guard countInt >= 12 else { continue }
                                                                                let n = Double(countInt)
                                                                                let sa = (rowLog[c1] - rowLog[firstColumn]) - Double(subSa[idx])
                                                                                let sb = Double(accSb[idx]), sab = Double(accSab[idx])
                                                                                let nCov = n * sab - sa * sb
                                                                                guard nCov > 0 else { continue }
                                                                                let n2Eps = 1e-4 * n * n
                                                                                let saa = (rowLogSq[c1] - rowLogSq[firstColumn]) - Double(subSaa[idx])
                                                                                let nVa = n * saa - sa * sa
                                                                                guard nVa > n2Eps else { continue }
                                                                                let sbb = Double(accSbb[idx])
                                                                                let nVb = n * sbb - sb * sb
                                                                                guard nVb > n2Eps else { continue }
                                                                                let n2Vab = nVa * nVb
                                                                                guard nCov * nCov >= minR2 * n2Vab else { continue }
                                                                                let r = nCov / n2Vab.squareRoot()
                                                                                guard r > 0 else { continue }
                                                                                let rc = min(r, 1 - 1e-6)
                                                                                ratioBuf[batchCount] = (1.0 + rc) / (1.0 - rc)
                                                                                bN[batchCount] = Int32(countInt)
                                                                                bCX[batchCount] = Float(tx) * unit + halfScaledTurned.x
                                                                                bCY[batchCount] = cyVal
                                                                                batchCount &+= 1
                                                                                if batchCount == batchCap { flushBatch() }
                                                                            }
                                                                        }
                                                                    }
                                                                    flushBatch()
                                                                } else {
                                                                    for ty in lowY...highY {
                                                                        for tx in lowX...highX {
                                                                            let corner = SIMD2(Float(tx), Float(ty)) * unit
                                                                            let alignment = Alignment(turns: turn, scale: scale, centre: corner + halfScaledTurned)
                                                                            guard alignment.overlap(source: (source.width, source.height), target: (target.width, target.height))
                                                                                    >= minimumOverlap else { continue }
                                                                            let firstColumn = Int(colRunFirst[swapped ? ty &- lowY : tx &- lowX])
                                                                            let lastColumn = Int(colRunLast[swapped ? ty &- lowY : tx &- lowX])
                                                                            let firstRow = Int(rowRunFirst[swapped ? tx &- lowX : ty &- lowY])
                                                                            let lastRow = Int(rowRunLast[swapped ? tx &- lowX : ty &- lowY])
                                                                            guard firstColumn <= lastColumn, firstRow <= lastRow else { continue }
                                                                            var n = 0.0, sa = 0.0, sb = 0.0, saa = 0.0, sbb = 0.0, sab = 0.0
                                                                            for y in firstRow...lastRow {
                                                                                let begin = Int(firstCell[y * stride + firstColumn]), end = Int(firstCell[y * stride + lastColumn + 1])
                                                                                guard begin < end else { continue }
                                                                                let along = Int(rowOff[y]) + (swapped ? tx : ty)
                                                                                for c in begin..<end {
                                                                                    let across = Int(colOff[Int(cellColumn[c])]) + (swapped ? ty : tx)
                                                                                    let b = swapped ? mLog[across * mapWidth + along] : mLog[along * mapWidth + across]
                                                                                    guard !checksValid || !b.isNaN else { continue }
                                                                                    let a = cellLog[c], bb = Double(b)
                                                                                    n += 1; sa += a; sb += bb; saa += cellLogSquared[c]; sbb += bb * bb; sab += a * bb
                                                                                }
                                                                            }
                                                                            guard let s = score(n: n, sa: sa, sb: sb, saa: saa, sbb: sbb, sab: sab, minimum: 12), s.r > 0 else { continue }
                                                                            let cand = Candidate(alignment: alignment, score: s.z, earlierIsSource: earlierIsSource, k: k)
                                                                            if pruner.accept(cand) { candidates.append(cand) }
                                                                        }
                                                                    }
                                                                    minR2 = computeMinR2(pruner.threshold)
                                                                }
                                                            }
                                                        }
                                                    }
                                                }
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    @inline(__always)
    private static func fillRow(_ mLog: UnsafePointer<Float>, _ mapWidth: Int, _ targetRow: Int,
                                _ cLow: UnsafePointer<Int32>, _ cHigh: UnsafePointer<Int32>, _ cW: UnsafePointer<Float>,
                                _ span: Int, _ unitCol: Bool, _ unitBase: Int, _ unitW: Float,
                                clean: Bool = false,
                                into dst: UnsafeMutablePointer<Float>) {
        let r = mLog + (targetRow &* mapWidth)
        let span4 = span & ~3
        if unitCol {
            let rBase = r + unitBase
            if unitW == 0 {
                var k = 0
                while k < span4 {
                    let lo = UnsafeRawPointer(rBase + k).loadUnaligned(as: SIMD4<Float>.self)
                    UnsafeMutableRawPointer(dst + k).storeBytes(of: lo, as: SIMD4<Float>.self)
                    k &+= 4
                }
                while k < span {
                    dst[k] = rBase[k]
                    k &+= 1
                }
            } else {
                let vW = SIMD4<Float>(repeating: unitW)
                var k = 0
                while k &+ 8 <= span {
                    let lo0 = UnsafeRawPointer(rBase + k).loadUnaligned(as: SIMD4<Float>.self)
                    let hi0 = UnsafeRawPointer(rBase + k + 1).loadUnaligned(as: SIMD4<Float>.self)
                    let lo1 = UnsafeRawPointer(rBase + k + 4).loadUnaligned(as: SIMD4<Float>.self)
                    let hi1 = UnsafeRawPointer(rBase + k + 5).loadUnaligned(as: SIMD4<Float>.self)
                    UnsafeMutableRawPointer(dst + k).storeBytes(of: lo0 + vW * (hi0 - lo0), as: SIMD4<Float>.self)
                    UnsafeMutableRawPointer(dst + k + 4).storeBytes(of: lo1 + vW * (hi1 - lo1), as: SIMD4<Float>.self)
                    k &+= 8
                }
                while k < span4 {
                    let lo = UnsafeRawPointer(rBase + k).loadUnaligned(as: SIMD4<Float>.self)
                    let hi = UnsafeRawPointer(rBase + k + 1).loadUnaligned(as: SIMD4<Float>.self)
                    UnsafeMutableRawPointer(dst + k).storeBytes(of: lo + vW * (hi - lo), as: SIMD4<Float>.self)
                    k &+= 4
                }
                while k < span {
                    let lo = rBase[k]
                    dst[k] = lo + unitW * (rBase[k &+ 1] - lo)
                    k &+= 1
                }
            }
        } else if clean {
            var k = 0
            while k &+ 8 <= span {
                let p0 = UnsafeRawPointer(r + Int(cLow[k])).loadUnaligned(as: SIMD2<Float>.self)
                let p1 = UnsafeRawPointer(r + Int(cLow[k &+ 1])).loadUnaligned(as: SIMD2<Float>.self)
                let p2 = UnsafeRawPointer(r + Int(cLow[k &+ 2])).loadUnaligned(as: SIMD2<Float>.self)
                let p3 = UnsafeRawPointer(r + Int(cLow[k &+ 3])).loadUnaligned(as: SIMD2<Float>.self)
                let p4 = UnsafeRawPointer(r + Int(cLow[k &+ 4])).loadUnaligned(as: SIMD2<Float>.self)
                let p5 = UnsafeRawPointer(r + Int(cLow[k &+ 5])).loadUnaligned(as: SIMD2<Float>.self)
                let p6 = UnsafeRawPointer(r + Int(cLow[k &+ 6])).loadUnaligned(as: SIMD2<Float>.self)
                let p7 = UnsafeRawPointer(r + Int(cLow[k &+ 7])).loadUnaligned(as: SIMD2<Float>.self)
                let q0 = SIMD4<Float>(lowHalf: p0, highHalf: p1)
                let q1 = SIMD4<Float>(lowHalf: p2, highHalf: p3)
                let q2 = SIMD4<Float>(lowHalf: p4, highHalf: p5)
                let q3 = SIMD4<Float>(lowHalf: p6, highHalf: p7)
                let vLo0 = SIMD4<Float>(q0.x, q0.z, q1.x, q1.z)
                let vHi0 = SIMD4<Float>(q0.y, q0.w, q1.y, q1.w)
                let vLo1 = SIMD4<Float>(q2.x, q2.z, q3.x, q3.z)
                let vHi1 = SIMD4<Float>(q2.y, q2.w, q3.y, q3.w)
                let vW0 = UnsafeRawPointer(cW + k).loadUnaligned(as: SIMD4<Float>.self)
                let vW1 = UnsafeRawPointer(cW + k + 4).loadUnaligned(as: SIMD4<Float>.self)
                UnsafeMutableRawPointer(dst + k).storeBytes(of: vLo0 + vW0 * (vHi0 - vLo0), as: SIMD4<Float>.self)
                UnsafeMutableRawPointer(dst + k + 4).storeBytes(of: vLo1 + vW1 * (vHi1 - vLo1), as: SIMD4<Float>.self)
                k &+= 8
            }
            while k < span4 {
                let p0 = UnsafeRawPointer(r + Int(cLow[k])).loadUnaligned(as: SIMD2<Float>.self)
                let p1 = UnsafeRawPointer(r + Int(cLow[k &+ 1])).loadUnaligned(as: SIMD2<Float>.self)
                let p2 = UnsafeRawPointer(r + Int(cLow[k &+ 2])).loadUnaligned(as: SIMD2<Float>.self)
                let p3 = UnsafeRawPointer(r + Int(cLow[k &+ 3])).loadUnaligned(as: SIMD2<Float>.self)
                let q0 = SIMD4<Float>(lowHalf: p0, highHalf: p1)
                let q1 = SIMD4<Float>(lowHalf: p2, highHalf: p3)
                let vLo = SIMD4<Float>(q0.x, q0.z, q1.x, q1.z)
                let vHi = SIMD4<Float>(q0.y, q0.w, q1.y, q1.w)
                let vW = UnsafeRawPointer(cW + k).loadUnaligned(as: SIMD4<Float>.self)
                UnsafeMutableRawPointer(dst + k).storeBytes(of: vLo + vW * (vHi - vLo), as: SIMD4<Float>.self)
                k &+= 4
            }
            while k < span {
                let p = UnsafeRawPointer(r + Int(cLow[k])).loadUnaligned(as: SIMD2<Float>.self)
                dst[k] = p.x + cW[k] * (p.y - p.x)
                k &+= 1
            }
        } else {
            var k = 0
            while k < span4 {
                let vLo = SIMD4<Float>(r[Int(cLow[k])], r[Int(cLow[k &+ 1])], r[Int(cLow[k &+ 2])], r[Int(cLow[k &+ 3])])
                let vHi = SIMD4<Float>(r[Int(cHigh[k])], r[Int(cHigh[k &+ 1])], r[Int(cHigh[k &+ 2])], r[Int(cHigh[k &+ 3])])
                let vW = UnsafeRawPointer(cW + k).loadUnaligned(as: SIMD4<Float>.self)
                UnsafeMutableRawPointer(dst + k).storeBytes(of: vLo + vW * (vHi - vLo), as: SIMD4<Float>.self)
                k &+= 4
            }
            while k < span {
                let lo = r[Int(cLow[k])]
                dst[k] = lo + cW[k] * (r[Int(cHigh[k])] - lo)
                k &+= 1
            }
        }
    }

    @inline(__always)
    private static func accumulateRowClean(_ aRow: UnsafePointer<Float>, _ rowPtr0: UnsafePointer<Float>,
                                           _ rowPtr1: UnsafePointer<Float>, _ sameRow: Bool, _ wy: Float,
                                           _ span: Int,
                                           _ rSb0: inout SIMD4<Float>, _ rSbb0: inout SIMD4<Float>, _ rSab0: inout SIMD4<Float>,
                                           _ rSb1: inout SIMD4<Float>, _ rSbb1: inout SIMD4<Float>, _ rSab1: inout SIMD4<Float>,
                                           _ sB: inout Float, _ sBB: inout Float, _ sAB: inout Float) {
        let span4 = span & ~3
        if sameRow {
            var k = 0
            while k &+ 8 <= span {
                let vf0 = UnsafeRawPointer(rowPtr0 + k).loadUnaligned(as: SIMD4<Float>.self)
                let va0 = UnsafeRawPointer(aRow + k).loadUnaligned(as: SIMD4<Float>.self)
                let vf1 = UnsafeRawPointer(rowPtr0 + k + 4).loadUnaligned(as: SIMD4<Float>.self)
                let va1 = UnsafeRawPointer(aRow + k + 4).loadUnaligned(as: SIMD4<Float>.self)
                rSb0 += vf0; rSbb0 += vf0 * vf0; rSab0 += va0 * vf0
                rSb1 += vf1; rSbb1 += vf1 * vf1; rSab1 += va1 * vf1
                k &+= 8
            }
            while k < span4 {
                let vf = UnsafeRawPointer(rowPtr0 + k).loadUnaligned(as: SIMD4<Float>.self)
                let va = UnsafeRawPointer(aRow + k).loadUnaligned(as: SIMD4<Float>.self)
                rSb0 += vf; rSbb0 += vf * vf; rSab0 += va * vf
                k &+= 4
            }
            while k < span {
                let b = rowPtr0[k]
                sB += b; sBB += b * b; sAB += aRow[k] * b
                k &+= 1
            }
        } else {
            let vWy = SIMD4<Float>(repeating: wy)
            var k = 0
            while k &+ 8 <= span {
                let top0 = UnsafeRawPointer(rowPtr0 + k).loadUnaligned(as: SIMD4<Float>.self)
                let bot0 = UnsafeRawPointer(rowPtr1 + k).loadUnaligned(as: SIMD4<Float>.self)
                let top1 = UnsafeRawPointer(rowPtr0 + k + 4).loadUnaligned(as: SIMD4<Float>.self)
                let bot1 = UnsafeRawPointer(rowPtr1 + k + 4).loadUnaligned(as: SIMD4<Float>.self)
                let vf0 = top0 + vWy * (bot0 - top0)
                let vf1 = top1 + vWy * (bot1 - top1)
                let va0 = UnsafeRawPointer(aRow + k).loadUnaligned(as: SIMD4<Float>.self)
                let va1 = UnsafeRawPointer(aRow + k + 4).loadUnaligned(as: SIMD4<Float>.self)
                rSb0 += vf0; rSbb0 += vf0 * vf0; rSab0 += va0 * vf0
                rSb1 += vf1; rSbb1 += vf1 * vf1; rSab1 += va1 * vf1
                k &+= 8
            }
            while k < span4 {
                let top = UnsafeRawPointer(rowPtr0 + k).loadUnaligned(as: SIMD4<Float>.self)
                let bot = UnsafeRawPointer(rowPtr1 + k).loadUnaligned(as: SIMD4<Float>.self)
                let vf = top + vWy * (bot - top)
                let va = UnsafeRawPointer(aRow + k).loadUnaligned(as: SIMD4<Float>.self)
                rSb0 += vf; rSbb0 += vf * vf; rSab0 += va * vf
                k &+= 4
            }
            while k < span {
                let t0 = rowPtr0[k]
                let b = t0 + wy * (rowPtr1[k] - t0)
                sB += b; sBB += b * b; sAB += aRow[k] * b
                k &+= 1
            }
        }
    }

    @inline(__always)
    private static func accumulateRowDirty(_ aRow: UnsafePointer<Float>, _ rowPtr0: UnsafePointer<Float>,
                                           _ rowPtr1: UnsafePointer<Float>, _ sameRow: Bool, _ wy: Float,
                                           _ span: Int, _ mapDirty: Bool,
                                           _ validCount: inout Int, _ sa: inout Double, _ saa: inout Double,
                                           _ rSb0: inout SIMD4<Float>, _ rSbb0: inout SIMD4<Float>, _ rSab0: inout SIMD4<Float>,
                                           _ rSb1: inout SIMD4<Float>, _ rSbb1: inout SIMD4<Float>, _ rSab1: inout SIMD4<Float>,
                                           _ sB: inout Float, _ sBB: inout Float, _ sAB: inout Float) {
        let zero4 = SIMD4<Float>.zero
        let span4 = span & ~3
        if !mapDirty {
            if sameRow {
                var k = 0
                while k &+ 8 <= span {
                    let va0 = UnsafeRawPointer(aRow + k).loadUnaligned(as: SIMD4<Float>.self)
                    let vf0 = UnsafeRawPointer(rowPtr0 + k).loadUnaligned(as: SIMD4<Float>.self)
                    let va1 = UnsafeRawPointer(aRow + k + 4).loadUnaligned(as: SIMD4<Float>.self)
                    let vf1 = UnsafeRawPointer(rowPtr0 + k + 4).loadUnaligned(as: SIMD4<Float>.self)
                    let inv0 = va0 .!= va0, inv1 = va1 .!= va1
                    let mv0 = vf0.replacing(with: zero4, where: inv0), ma0 = va0.replacing(with: zero4, where: inv0)
                    let mv1 = vf1.replacing(with: zero4, where: inv1), ma1 = va1.replacing(with: zero4, where: inv1)
                    rSb0 += mv0; rSbb0 += mv0 * mv0; rSab0 += ma0 * mv0
                    rSb1 += mv1; rSbb1 += mv1 * mv1; rSab1 += ma1 * mv1
                    k &+= 8
                }
                while k < span4 {
                    let va = UnsafeRawPointer(aRow + k).loadUnaligned(as: SIMD4<Float>.self)
                    let vf = UnsafeRawPointer(rowPtr0 + k).loadUnaligned(as: SIMD4<Float>.self)
                    let inv = va .!= va
                    let mv = vf.replacing(with: zero4, where: inv), ma = va.replacing(with: zero4, where: inv)
                    rSb0 += mv; rSbb0 += mv * mv; rSab0 += ma * mv
                    k &+= 4
                }
                while k < span {
                    let a = aRow[k]
                    if !a.isNaN {
                        let b = rowPtr0[k]
                        sB += b; sBB += b * b; sAB += a * b
                    }
                    k &+= 1
                }
            } else {
                let vWy = SIMD4<Float>(repeating: wy)
                var k = 0
                while k &+ 8 <= span {
                    let va0 = UnsafeRawPointer(aRow + k).loadUnaligned(as: SIMD4<Float>.self)
                    let top0 = UnsafeRawPointer(rowPtr0 + k).loadUnaligned(as: SIMD4<Float>.self)
                    let bot0 = UnsafeRawPointer(rowPtr1 + k).loadUnaligned(as: SIMD4<Float>.self)
                    let vf0 = top0 + vWy * (bot0 - top0)
                    let va1 = UnsafeRawPointer(aRow + k + 4).loadUnaligned(as: SIMD4<Float>.self)
                    let top1 = UnsafeRawPointer(rowPtr0 + k + 4).loadUnaligned(as: SIMD4<Float>.self)
                    let bot1 = UnsafeRawPointer(rowPtr1 + k + 4).loadUnaligned(as: SIMD4<Float>.self)
                    let vf1 = top1 + vWy * (bot1 - top1)
                    let inv0 = va0 .!= va0, inv1 = va1 .!= va1
                    let mv0 = vf0.replacing(with: zero4, where: inv0), ma0 = va0.replacing(with: zero4, where: inv0)
                    let mv1 = vf1.replacing(with: zero4, where: inv1), ma1 = va1.replacing(with: zero4, where: inv1)
                    rSb0 += mv0; rSbb0 += mv0 * mv0; rSab0 += ma0 * mv0
                    rSb1 += mv1; rSbb1 += mv1 * mv1; rSab1 += ma1 * mv1
                    k &+= 8
                }
                while k < span4 {
                    let va = UnsafeRawPointer(aRow + k).loadUnaligned(as: SIMD4<Float>.self)
                    let top = UnsafeRawPointer(rowPtr0 + k).loadUnaligned(as: SIMD4<Float>.self)
                    let vf = top + vWy * (UnsafeRawPointer(rowPtr1 + k).loadUnaligned(as: SIMD4<Float>.self) - top)
                    let inv = va .!= va
                    let mv = vf.replacing(with: zero4, where: inv), ma = va.replacing(with: zero4, where: inv)
                    rSb0 += mv; rSbb0 += mv * mv; rSab0 += ma * mv
                    k &+= 4
                }
                while k < span {
                    let a = aRow[k]
                    if !a.isNaN {
                        let b = rowPtr0[k] + wy * (rowPtr1[k] - rowPtr0[k])
                        sB += b; sBB += b * b; sAB += a * b
                    }
                    k &+= 1
                }
            }
        } else {
            let vWy = SIMD4<Float>(repeating: wy)
            var k = 0
            while k < span4 {
                let va = UnsafeRawPointer(aRow + k).loadUnaligned(as: SIMD4<Float>.self)
                let top = UnsafeRawPointer(rowPtr0 + k).loadUnaligned(as: SIMD4<Float>.self)
                let vf = sameRow ? top : (top + vWy * (UnsafeRawPointer(rowPtr1 + k).loadUnaligned(as: SIMD4<Float>.self) - top))
                let aOk = va .== va
                let bOk = vf .== vf
                let bad = .!(aOk .& bOk)
                let mv = vf.replacing(with: zero4, where: bad)
                let ma = va.replacing(with: zero4, where: bad)
                rSb0 += mv; rSbb0 += mv * mv; rSab0 += ma * mv
                let dropA = aOk .& (.!bOk)
                if any(dropA) {
                    for lane in 0..<4 where dropA[lane] {
                        let ad = Double(va[lane])
                        validCount &-= 1
                        sa -= ad
                        saa -= ad * ad
                    }
                }
                k &+= 4
            }
            while k < span {
                let a = aRow[k]
                if !a.isNaN {
                    let b = sameRow ? rowPtr0[k] : (rowPtr0[k] + wy * (rowPtr1[k] - rowPtr0[k]))
                    if !b.isNaN {
                        sB += b; sBB += b * b; sAB += a * b
                    } else {
                        let ad = Double(a)
                        validCount &-= 1
                        sa -= ad
                        saa -= ad * ad
                    }
                }
                k &+= 1
            }
        }
    }

    @inline(__always)
    private static func computeColTaps(_ turns: Int, _ scale: Float, _ levelScale: Float,
                                       _ centreX: Float, _ halfX: Float, _ fullX: Float,
                                       _ invUnit: Float, _ columns: Int, _ colCount: Int,
                                       _ cLow: UnsafeMutablePointer<Int32>,
                                       _ cHigh: UnsafeMutablePointer<Int32>,
                                       _ cW: UnsafeMutablePointer<Float>) -> (first: Int, last: Int, span: Int, unitCol: Bool, unitBase: Int, unitW: Float) {
        var first = columns, last = -1, span = 0
        var checkUnit = true
        if turns == 0 && colCount > 0 {
            let scaleLS = scale * levelScale
            let baseX = (centreX + scale * (0.5 * levelScale - halfX)) * invUnit - 0.5
            let stepX = scaleLS * invUnit
            let maxQ = Float(colCount) - 0.5
            let invStep = 1.0 / stepX
            var f = max(0, Int(ceil((-0.5 - baseX) * invStep)))
            while f > 0 && baseX + Float(f &- 1) * stepX >= -0.5 { f &-= 1 }
            while f < columns && baseX + Float(f) * stepX < -0.5 { f &+= 1 }
            var l = min(columns &- 1, Int(floor((maxQ - baseX) * invStep)))
            while l &+ 1 < columns && baseX + Float(l &+ 1) * stepX <= maxQ { l &+= 1 }
            while l >= f && baseX + Float(l) * stepX > maxQ { l &-= 1 }
            if f <= l {
                first = f
                last = l
                span = l &- f &+ 1
                let maxIdx = Float(colCount &- 1)
                let vZero = SIMD4<Float>.zero
                let vMax = SIMD4<Float>(repeating: maxIdx)
                let vBase = SIMD4<Float>(repeating: baseX)
                let vStep = SIMD4<Float>(repeating: stepX)
                let vMaxI = SIMD4<Int32>(repeating: Int32(colCount &- 1))
                let vOneI = SIMD4<Int32>(repeating: 1)
                var j = 0
                var fx = Float(f)
                while j &+ 4 <= span {
                    let vx = SIMD4<Float>(fx, fx + 1, fx + 2, fx + 3)
                    let q = vBase + vx * vStep
                    let clamped = simd_min(simd_max(q, vZero), vMax)
                    let loI = simd_int(clamped)
                    let w = clamped - simd_float(loI)
                    let hiI = simd_min(loI &+ vOneI, vMaxI).replacing(with: loI, where: w .== vZero)
                    UnsafeMutableRawPointer(cLow + j).storeBytes(of: loI, as: SIMD4<Int32>.self)
                    UnsafeMutableRawPointer(cHigh + j).storeBytes(of: hiI, as: SIMD4<Int32>.self)
                    UnsafeMutableRawPointer(cW + j).storeBytes(of: w, as: SIMD4<Float>.self)
                    j &+= 4
                    fx += 4
                }
                while j < span {
                    let q = baseX + fx * stepX
                    let clamped = min(max(q, 0), maxIdx)
                    let lo = Int(clamped)
                    let w = clamped - Float(lo)
                    cLow[j] = Int32(lo)
                    cHigh[j] = Int32(w == 0 ? lo : min(lo &+ 1, colCount &- 1))
                    cW[j] = w
                    j &+= 1
                    fx += 1
                }
            }
            checkUnit = abs(stepX - 1.0) <= 1e-5
        } else {
            for x in 0..<columns {
                let p = (Float(x) + 0.5) * levelScale
                let qx = centreX + scale * ((fullX - p) - halfX)
                let tap = Tap(qx * invUnit - 0.5, count: colCount)
                if tap.valid {
                    if first == columns { first = x }
                    last = x
                    cLow[span] = Int32(tap.low)
                    cHigh[span] = Int32(tap.weight == 0 ? tap.low : tap.high)
                    cW[span] = tap.weight
                    span &+= 1
                }
            }
        }
        var unitCol = false, unitBase = 0
        var unitW: Float = 0
        if checkUnit && span >= 4 {
            let b0 = Int(cLow[0]), w0 = cW[0]
            if w0 == 0 {
                if b0 &+ span <= colCount {
                    unitCol = true
                    for j in 1..<span {
                        if Int(cLow[j]) != b0 &+ j || cW[j] != 0 {
                            unitCol = false
                            break
                        }
                    }
                    if unitCol { unitBase = b0; unitW = 0 }
                }
            } else if Int(cHigh[0]) == b0 &+ 1 && b0 &+ span < colCount {
                unitCol = true
                for j in 1..<span {
                    if Int(cLow[j]) != b0 &+ j || Int(cHigh[j]) != b0 &+ j &+ 1 || abs(cW[j] - w0) > 1e-6 {
                        unitCol = false
                        break
                    }
                }
                if unitCol { unitBase = b0; unitW = w0 }
            }
        }
        return (first, last, span, unitCol, unitBase, unitW)
    }

    @inline(__always)
    private static func computeRowTaps(_ turns: Int, _ scale: Float, _ levelScale: Float,
                                       _ centreY: Float, _ halfY: Float, _ fullY: Float,
                                       _ invUnit: Float, _ rows: Int, _ rowCount: Int,
                                       _ rLow: UnsafeMutablePointer<Int32>,
                                       _ rHigh: UnsafeMutablePointer<Int32>,
                                       _ rW: UnsafeMutablePointer<Float>) -> (firstRow: Int, lastRow: Int) {
        var firstRow = rows, lastRow = -1
        if turns == 0 && rowCount > 0 {
            let scaleLS = scale * levelScale
            let baseY = (centreY + scale * (0.5 * levelScale - halfY)) * invUnit - 0.5
            let stepY = scaleLS * invUnit
            let maxQ = Float(rowCount) - 0.5
            let invStep = 1.0 / stepY
            var f = max(0, Int(ceil((-0.5 - baseY) * invStep)))
            while f > 0 && baseY + Float(f &- 1) * stepY >= -0.5 { f &-= 1 }
            while f < rows && baseY + Float(f) * stepY < -0.5 { f &+= 1 }
            var l = min(rows &- 1, Int(floor((maxQ - baseY) * invStep)))
            while l &+ 1 < rows && baseY + Float(l &+ 1) * stepY <= maxQ { l &+= 1 }
            while l >= f && baseY + Float(l) * stepY > maxQ { l &-= 1 }
            if f <= l {
                firstRow = f
                lastRow = l
                let maxIdx = Float(rowCount &- 1)
                let vZero = SIMD4<Float>.zero
                let vMax = SIMD4<Float>(repeating: maxIdx)
                let vBase = SIMD4<Float>(repeating: baseY)
                let vStep = SIMD4<Float>(repeating: stepY)
                let vMaxI = SIMD4<Int32>(repeating: Int32(rowCount &- 1))
                let vOneI = SIMD4<Int32>(repeating: 1)
                var y = f
                var fy = Float(f)
                while y &+ 4 <= l &+ 1 {
                    let vy = SIMD4<Float>(fy, fy + 1, fy + 2, fy + 3)
                    let q = vBase + vy * vStep
                    let clamped = simd_min(simd_max(q, vZero), vMax)
                    let loI = simd_int(clamped)
                    let w = clamped - simd_float(loI)
                    let hiI = simd_min(loI &+ vOneI, vMaxI).replacing(with: loI, where: w .== vZero)
                    UnsafeMutableRawPointer(rLow + y).storeBytes(of: loI, as: SIMD4<Int32>.self)
                    UnsafeMutableRawPointer(rHigh + y).storeBytes(of: hiI, as: SIMD4<Int32>.self)
                    UnsafeMutableRawPointer(rW + y).storeBytes(of: w, as: SIMD4<Float>.self)
                    y &+= 4
                    fy += 4
                }
                while y <= l {
                    let q = baseY + fy * stepY
                    let clamped = min(max(q, 0), maxIdx)
                    let lo = Int(clamped)
                    let w = clamped - Float(lo)
                    rLow[y] = Int32(lo)
                    rHigh[y] = Int32(w == 0 ? lo : min(lo &+ 1, rowCount &- 1))
                    rW[y] = w
                    y &+= 1
                    fy += 1
                }
            }
        } else {
            for y in 0..<rows {
                let p = (Float(y) + 0.5) * levelScale
                let qy = centreY + scale * ((fullY - p) - halfY)
                let tap = Tap(qy * invUnit - 0.5, count: rowCount)
                if tap.valid {
                    if firstRow == rows { firstRow = y }
                    lastRow = y
                    rLow[y] = Int32(tap.low)
                    rHigh[y] = Int32(tap.weight == 0 ? tap.low : tap.high)
                    rW[y] = tap.weight
                }
            }
        }
        return (firstRow, lastRow)
    }

    static func evaluate(_ alignment: Alignment, source: Pyramid, target: Pyramid, level: Int, minimumOverlap: Float, maximumScale: Float = 2.1) -> Double? {
        guard alignment.scale >= 0.99, alignment.scale <= maximumScale,
              alignment.overlap(source: (source.width, source.height), target: (target.width, target.height)) >= minimumOverlap
        else { return nil }
        let l = Self.level(for: alignment.scale, in: target, above: level)
        let map = target.levels[l], from = source.levels[level]
        let invUnit = 1.0 / Float(1 << l), columns = from.width, rows = from.height
        let checksValid = map.hasInvalid, mapWidth = map.width, stride = columns + 1
        let swapped = (alignment.turns & 1) == 1

        if !swapped && rows <= 64 && map.height <= 64 {
            let half = alignment.turnedSize(source.width, source.height) / 2
            let scale = alignment.scale, levelScale = from.scale
            let turns = alignment.turns & 3
            let centreX = alignment.centre.x, centreY = alignment.centre.y
            let fullX = Float(source.width), fullY = Float(source.height)
            var n = 0.0, sa = 0.0, sb = 0.0, saa = 0.0, sbb = 0.0, sab = 0.0
            withUnsafeTemporaryAllocation(of: Int32.self, capacity: columns * 2 + rows * 2) { idxBuf in
                withUnsafeTemporaryAllocation(of: Float.self, capacity: columns * 3 + rows) { fBuf in
                    let cLow = idxBuf.baseAddress!
                    let cHigh = cLow + columns
                    let rLow = cHigh + columns
                    let rHigh = rLow + rows
                    let cW = fBuf.baseAddress!
                    var rowBuf0 = cW + columns
                    var rowBuf1 = rowBuf0 + columns
                    let rW = rowBuf1 + columns

                    let ct = computeColTaps(turns, scale, levelScale, centreX, half.x, fullX,
                                            invUnit, columns, mapWidth, cLow, cHigh, cW)
                    guard ct.first <= ct.last else { return }
                    let first = ct.first, last = ct.last, span = ct.span
                    let unitCol = ct.unitCol, unitBase = ct.unitBase, unitW = ct.unitW

                    let rt = computeRowTaps(turns, scale, levelScale, centreY, half.y, fullY,
                                            invUnit, rows, map.height, rLow, rHigh, rW)
                    guard rt.firstRow <= rt.lastRow else { return }
                    let firstRow = rt.firstRow, lastRow = rt.lastRow

                    let fMask = from.rowInvalidMask
                    let mMask = map.rowInvalidMask
                    let directUnit = unitCol && unitW == 0

                    from.log.withUnsafeBufferPointer { fromLogBuf in
                        from.prefixCount.withUnsafeBufferPointer { prefixCountBuf in
                            from.prefixLog.withUnsafeBufferPointer { prefixLog in
                                from.prefixLogSquared.withUnsafeBufferPointer { prefixLogSq in
                                    map.log.withUnsafeBufferPointer { log in
                                        let aBase = fromLogBuf.baseAddress!
                                        let pCnt = prefixCountBuf.baseAddress!
                                        let pLog = prefixLog.baseAddress!
                                        let pLogSq = prefixLogSq.baseAddress!
                                        let mLog = log.baseAddress!
                                        let pTop = firstRow &* stride
                                        let pBot = (lastRow &+ 1) &* stride
                                        let c1 = last &+ 1
                                        var validCount = Int(pCnt[pBot &+ c1] &- pCnt[pBot &+ first] &- pCnt[pTop &+ c1] &+ pCnt[pTop &+ first])
                                        sa = pLog[pBot &+ c1] - pLog[pBot &+ first] - pLog[pTop &+ c1] + pLog[pTop &+ first]
                                        saa = pLogSq[pBot &+ c1] - pLogSq[pBot &+ first] - pLogSq[pTop &+ c1] + pLogSq[pTop &+ first]
                                        var idx0 = -1, idx1 = -1

                                        for y in firstRow...lastRow {
                                            let loRow = Int(rLow[y]), hiRow = Int(rHigh[y])
                                            let rowPtr0: UnsafePointer<Float>
                                            let rowPtr1: UnsafePointer<Float>
                                            if directUnit {
                                                rowPtr0 = mLog + (loRow &* mapWidth &+ unitBase)
                                                rowPtr1 = mLog + (hiRow &* mapWidth &+ unitBase)
                                            } else {
                                                if loRow == idx1 {
                                                    swap(&rowBuf0, &rowBuf1)
                                                    swap(&idx0, &idx1)
                                                } else if loRow != idx0 {
                                                    fillRow(mLog, mapWidth, loRow, cLow, cHigh, cW, span, unitCol, unitBase, unitW, clean: mMask == 0, into: rowBuf0)
                                                    idx0 = loRow
                                                }
                                                if hiRow != loRow && hiRow != idx1 {
                                                    fillRow(mLog, mapWidth, hiRow, cLow, cHigh, cW, span, unitCol, unitBase, unitW, clean: mMask == 0, into: rowBuf1)
                                                    idx1 = hiRow
                                                }
                                                rowPtr0 = UnsafePointer(rowBuf0)
                                                rowPtr1 = UnsafePointer(rowBuf1)
                                            }
                                            let aRow = aBase + (y &* columns &+ first)
                                            let fromDirty = (fMask & (UInt64(1) &<< UInt64(y))) != 0
                                            let mapDirty = (mMask & ((UInt64(1) &<< UInt64(loRow)) | (UInt64(1) &<< UInt64(hiRow)))) != 0
                                            if !fromDirty && !mapDirty {
                                                var rSb0 = SIMD4<Float>.zero, rSbb0 = SIMD4<Float>.zero, rSab0 = SIMD4<Float>.zero
                                                var rSb1 = SIMD4<Float>.zero, rSbb1 = SIMD4<Float>.zero, rSab1 = SIMD4<Float>.zero
                                                var sB: Float = 0, sBB: Float = 0, sAB: Float = 0
                                                accumulateRowClean(aRow, rowPtr0, rowPtr1, hiRow == loRow, rW[y], span,
                                                                   &rSb0, &rSbb0, &rSab0, &rSb1, &rSbb1, &rSab1, &sB, &sBB, &sAB)
                                                sb += Double((rSb0 + rSb1).sum() + sB)
                                                sbb += Double((rSbb0 + rSbb1).sum() + sBB)
                                                sab += Double((rSab0 + rSab1).sum() + sAB)
                                            } else {
                                                var rSb0 = SIMD4<Float>.zero, rSbb0 = SIMD4<Float>.zero, rSab0 = SIMD4<Float>.zero
                                                var rSb1 = SIMD4<Float>.zero, rSbb1 = SIMD4<Float>.zero, rSab1 = SIMD4<Float>.zero
                                                var sB: Float = 0, sBB: Float = 0, sAB: Float = 0
                                                accumulateRowDirty(aRow, rowPtr0, rowPtr1, hiRow == loRow, rW[y], span, mapDirty,
                                                                   &validCount, &sa, &saa,
                                                                   &rSb0, &rSbb0, &rSab0, &rSb1, &rSbb1, &rSab1, &sB, &sBB, &sAB)
                                                sb += Double((rSb0 + rSb1).sum() + sB)
                                                sbb += Double((rSbb0 + rSbb1).sum() + sBB)
                                                sab += Double((rSab0 + rSab1).sum() + sAB)
                                            }
                                        }
                                        n = Double(validCount)
                                    }
                                }
                            }
                        }
                    }
                }
            }
            return score(n: n, sa: sa, sb: sb, saa: saa, sbb: sbb, sab: sab, minimum: 24)?.z
        }

        var n = 0.0, sa = 0.0, sb = 0.0, saa = 0.0, sbb = 0.0, sab = 0.0
        withUnsafeTemporaryAllocation(of: Float.self, capacity: columns + rows) { q in
            withUnsafeTemporaryAllocation(of: Tap.self, capacity: columns + rows) { taps in
                let columnQ = q.baseAddress!, rowQ = columnQ + columns
                let columnTap = taps.baseAddress!, rowTap = columnTap + columns
                let swapped = mapped(alignment, width: source.width, height: source.height, levelScale: from.scale,
                                     columns: columns, rows: rows, intoColumns: columnQ, intoRows: rowQ)
                var first = columns, last = -1
                let colCount = swapped ? map.height : map.width
                for x in 0..<columns {
                    let tap = Tap(columnQ[x] * invUnit - 0.5, count: colCount)
                    columnTap[x] = tap
                    if tap.valid {
                        if first == columns { first = x }
                        last = x
                    }
                }
                guard first <= last else { return }
                let rowCount = swapped ? map.width : map.height
                var firstRow = rows, lastRow = -1
                for y in 0..<rows {
                    let tap = Tap(rowQ[y] * invUnit - 0.5, count: rowCount)
                    rowTap[y] = tap
                    if tap.valid {
                        if firstRow == rows { firstRow = y }
                        lastRow = y
                    }
                }
                guard firstRow <= lastRow else { return }
                from.firstCell.withUnsafeBufferPointer { firstCell in
                    from.cellColumn.withUnsafeBufferPointer { cellColumn in
                        from.cellLog.withUnsafeBufferPointer { cellLog in
                            from.cellLogSquared.withUnsafeBufferPointer { cellLogSquared in
                                map.log.withUnsafeBufferPointer { log in
                                    let log = log.baseAddress!
                                    for y in firstRow...lastRow where rowTap[y].valid {
                                        let row = rowTap[y]
                                        let begin = Int(firstCell[y * stride + first]), end = Int(firstCell[y * stride + last + 1])
                                        for c in begin..<end {
                                            let column = columnTap[Int(cellColumn[c])]
                                            guard column.valid,
                                                  let b = swapped ? read(log, width: mapWidth, x: row, y: column, checksValid: checksValid)
                                                                  : read(log, width: mapWidth, x: column, y: row, checksValid: checksValid)
                                            else { continue }
                                            let a = cellLog[c], bb = Double(b)
                                            n += 1; sa += a; sb += bb; saa += cellLogSquared[c]; sbb += bb * bb; sab += a * bb
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
        return score(n: n, sa: sa, sb: sb, saa: saa, sbb: sbb, sab: sab, minimum: 24)?.z
    }

    private static let refineScaleUp16: Float = exp2(1.0 / 16)
    private static let refineScaleDown16: Float = exp2(-1.0 / 16)
    private static let refineScaleUp32: Float = exp2(1.0 / 32)
    private static let refineScaleDown32: Float = exp2(-1.0 / 32)
    private static let refineScaleUp64: Float = exp2(1.0 / 64)
    private static let refineScaleDown64: Float = exp2(-1.0 / 64)

    private static let refineScratchBytes = 256 * 8 * 3 + 64 * 8 * 4 + 64 * 6 * 4 + (64 * 64 + 64 * 65) * 4 + 256
    private struct VerifyBlock {
        var shift: Float
        var correlation: Float
        var flags: UInt32 // bit 0: valid, bit 1: structured
        var pad: UInt32
    }

    private static let verifyLiteScratchBytes =
        256 * 16 +                  // blocks[256] (VerifyBlock)
        (4096 * 5 + 640) * 4 +      // bPtr, shiftScratch, matchedW, wmVals, wmWts, structShifts, columnQ, rowQ, cW, rW, rowBuf0, rowBuf1 (Float)
        (4096 + 768) * 4            // matchedXY, cLow, cHigh, rLow, rHigh, colDet, rowDet, colTile, rowTile, colStart, colEnd, rowStart, rowEnd (Int32)

    private static let verifyCleanScratchBytes =
        verifyLiteScratchBytes +
        8192 * 8 +                  // rbVals[4096], gmVals[4096] (Double)
        8192 * 4                    // rbIdx[4096], gmIdx[4096] (Int32)

    private static let matchScratchBytes = max(refineScratchBytes, verifyCleanScratchBytes)
    private static let matchLiteScratchBytes = max(refineScratchBytes, verifyLiteScratchBytes)

    @inline(__always)
    private static func medianPingPong(_ bufA: UnsafeMutablePointer<Float>, _ bufB: UnsafeMutablePointer<Float>, count: Int) -> Float {
        guard count > 0 else { return .nan }
        if count == 1 { return bufA[0] }
        var src = bufA
        var dst = bufB
        var n = count
        var k = count &>> 1
        var maxLess = -Float.infinity
        var haveMaxLess = false
        while n > 1 {
            let a = src[0], b = src[n &>> 1], c = src[n &- 1]
            let p = a <= b ? (b <= c ? b : (a <= c ? c : a)) : (a <= c ? a : (b <= c ? c : b))
            var nLo = 0, nHi = n &- 1
            var i = 0
            while i < n {
                let v = src[i]
                dst[nLo] = v; nLo &+= (v < p ? 1 : 0)
                dst[nHi] = v; nHi &-= (v > p ? 1 : 0)
                i &+= 1
            }
            let nEq = nHi &- nLo &+ 1
            if k < nLo {
                let tmp = src; src = dst; dst = tmp
                n = nLo
            } else if k < nLo &+ nEq {
                if (count & 1) == 0 {
                    if k > nLo { return p }
                    var lower = maxLess
                    if nLo > 0 {
                        var j = 0
                        var vMax = SIMD4<Float>(repeating: -Float.infinity)
                        while j &+ 4 <= nLo {
                            vMax = pointwiseMax(vMax, UnsafeRawPointer(dst + j).loadUnaligned(as: SIMD4<Float>.self))
                            j &+= 4
                        }
                        var m = vMax.max()
                        while j < nLo { let v = dst[j]; if v > m { m = v }; j &+= 1 }
                        if !haveMaxLess || m > lower { lower = m }
                    }
                    return (lower + p) * 0.5
                }
                return p
            } else {
                maxLess = p; haveMaxLess = true
                let hiCount = (n &- 1) &- nHi
                let tmp = src; src = dst + (nHi &+ 1); dst = tmp
                n = hiCount
                k &-= (nLo &+ nEq)
            }
        }
        let upper = src[0]
        return (count & 1) == 0 ? (maxLess + upper) * 0.5 : upper
    }

    @inline(__always)
    private static func selectPingPong(_ bufA: UnsafeMutablePointer<Float>, _ bufB: UnsafeMutablePointer<Float>,
                                       count: Int, target kInit: Int) -> Float {
        var src = bufA, dst = bufB
        var n = count, k = kInit
        while n > 1 {
            let a = src[0], b = src[n &>> 1], c = src[n &- 1]
            let p = a <= b ? (b <= c ? b : (a <= c ? c : a)) : (a <= c ? a : (b <= c ? c : b))
            var nLo = 0, nHi = n &- 1
            var i = 0
            while i < n {
                let v = src[i]
                dst[nLo] = v; nLo &+= (v < p ? 1 : 0)
                dst[nHi] = v; nHi &-= (v > p ? 1 : 0)
                i &+= 1
            }
            let nEq = nHi &- nLo &+ 1
            if k < nLo {
                let tmp = src; src = dst; dst = tmp
                n = nLo
            } else if k < nLo &+ nEq {
                return p
            } else {
                let hiCount = (n &- 1) &- nHi
                let tmp = src; src = dst + (nHi &+ 1); dst = tmp
                n = hiCount
                k &-= (nLo &+ nEq)
            }
        }
        return src[0]
    }

    @inline(__always)
    private static func weightedMedianPingPong(_ vA: UnsafeMutablePointer<Float>, _ wA: UnsafeMutablePointer<Float>,
                                               _ vB: UnsafeMutablePointer<Float>, _ wB: UnsafeMutablePointer<Float>,
                                               count: Int, uniformWeights: Bool) -> Float {
        guard count > 0 else { return .nan }
        if uniformWeights {
            return selectPingPong(vA, vB, count: count, target: (count &- 1) &>> 1)
        }
        var total: Double = 0
        var i0 = 0
        while i0 < count {
            total += Double(wA[i0])
            i0 &+= 1
        }
        let half = Float(total) / 2
        var sv = vA, sw = wA, dv = vB, dw = wB
        var n = count
        var acc: Double = 0
        var remTotal = total
        while n > 1 {
            let a = sv[0], b = sv[n &>> 1], c = sv[n &- 1]
            let p = a <= b ? (b <= c ? b : (a <= c ? c : a)) : (a <= c ? a : (b <= c ? c : b))
            var nLo = 0, nHi = n &- 1
            var wLo: Double = 0, wHi: Double = 0
            var i = 0
            while i < n {
                let v = sv[i], w = sw[i]
                let isLt = v < p
                let isGt = v > p
                dv[nLo] = v; dw[nLo] = w; nLo &+= (isLt ? 1 : 0)
                dv[nHi] = v; dw[nHi] = w; nHi &-= (isGt ? 1 : 0)
                wLo += isLt ? Double(w) : 0
                wHi += isGt ? Double(w) : 0
                i &+= 1
            }
            let afterLess = acc + wLo
            if Float(afterLess) >= half {
                let tv = sv; sv = dv; dv = tv
                let tw = sw; sw = dw; dw = tw
                n = nLo
                remTotal = wLo
            } else {
                let wEq = remTotal - wLo - wHi
                if Float(afterLess + wEq) >= half {
                    return p
                }
                acc = afterLess + wEq
                remTotal = wHi
                let hiCount = (n &- 1) &- nHi
                let tv = sv; sv = dv + (nHi &+ 1); dv = tv
                let tw = sw; sw = dw + (nHi &+ 1); dw = tw
                n = hiCount
            }
        }
        return sv[0]
    }

    @inline(__always)
    private static func fillVRow(_ mLog: UnsafePointer<Float>, _ mapWidth: Int, _ loRow: Int, _ hiRow: Int, _ wy: Float,
                                 into dst: UnsafeMutablePointer<Float>) {
        let rLo = mLog + (loRow &* mapWidth)
        let rHi = mLog + (hiRow &* mapWidth)
        let vWy = SIMD4<Float>(repeating: wy)
        let w4 = mapWidth & ~3
        var k = 0
        while k &+ 8 <= mapWidth {
            let t0 = UnsafeRawPointer(rLo + k).loadUnaligned(as: SIMD4<Float>.self)
            let b0 = UnsafeRawPointer(rHi + k).loadUnaligned(as: SIMD4<Float>.self)
            let t1 = UnsafeRawPointer(rLo + k + 4).loadUnaligned(as: SIMD4<Float>.self)
            let b1 = UnsafeRawPointer(rHi + k + 4).loadUnaligned(as: SIMD4<Float>.self)
            UnsafeMutableRawPointer(dst + k).storeBytes(of: t0 + vWy * (b0 - t0), as: SIMD4<Float>.self)
            UnsafeMutableRawPointer(dst + k + 4).storeBytes(of: t1 + vWy * (b1 - t1), as: SIMD4<Float>.self)
            k &+= 8
        }
        while k < w4 {
            let t = UnsafeRawPointer(rLo + k).loadUnaligned(as: SIMD4<Float>.self)
            let b = UnsafeRawPointer(rHi + k).loadUnaligned(as: SIMD4<Float>.self)
            UnsafeMutableRawPointer(dst + k).storeBytes(of: t + vWy * (b - t), as: SIMD4<Float>.self)
            k &+= 4
        }
        while k < mapWidth {
            let t = rLo[k]
            dst[k] = t + wy * (rHi[k] - t)
            k &+= 1
        }
        dst[mapWidth] = 0
    }

    @inline(__always)
    private static func accumulateFromVRowClean(_ aRow: UnsafePointer<Float>, _ vRow: UnsafePointer<Float>,
                                                _ cLow: UnsafePointer<Int32>, _ cHigh: UnsafePointer<Int32>, _ cW: UnsafePointer<Float>,
                                                _ span: Int, _ unitCol: Bool, _ unitBase: Int, _ unitW: Float,
                                                _ vRowClean: Bool,
                                                _ rSb0: inout SIMD4<Float>, _ rSbb0: inout SIMD4<Float>, _ rSab0: inout SIMD4<Float>,
                                                _ rSb1: inout SIMD4<Float>, _ rSbb1: inout SIMD4<Float>, _ rSab1: inout SIMD4<Float>,
                                                _ sB: inout Float, _ sBB: inout Float, _ sAB: inout Float) {
        let span4 = span & ~3
        if unitCol {
            let vBase = vRow + unitBase
            if unitW == 0 {
                var k = 0
                while k &+ 8 <= span {
                    let vf0 = UnsafeRawPointer(vBase + k).loadUnaligned(as: SIMD4<Float>.self)
                    let va0 = UnsafeRawPointer(aRow + k).loadUnaligned(as: SIMD4<Float>.self)
                    let vf1 = UnsafeRawPointer(vBase + k + 4).loadUnaligned(as: SIMD4<Float>.self)
                    let va1 = UnsafeRawPointer(aRow + k + 4).loadUnaligned(as: SIMD4<Float>.self)
                    rSb0 += vf0; rSbb0 += vf0 * vf0; rSab0 += va0 * vf0
                    rSb1 += vf1; rSbb1 += vf1 * vf1; rSab1 += va1 * vf1
                    k &+= 8
                }
                while k < span4 {
                    let vf = UnsafeRawPointer(vBase + k).loadUnaligned(as: SIMD4<Float>.self)
                    let va = UnsafeRawPointer(aRow + k).loadUnaligned(as: SIMD4<Float>.self)
                    rSb0 += vf; rSbb0 += vf * vf; rSab0 += va * vf
                    k &+= 4
                }
                while k < span {
                    let b = vBase[k]
                    sB += b; sBB += b * b; sAB += aRow[k] * b
                    k &+= 1
                }
            } else {
                let vW = SIMD4<Float>(repeating: unitW)
                var k = 0
                while k &+ 8 <= span {
                    let lo0 = UnsafeRawPointer(vBase + k).loadUnaligned(as: SIMD4<Float>.self)
                    let hi0 = UnsafeRawPointer(vBase + k + 1).loadUnaligned(as: SIMD4<Float>.self)
                    let lo1 = UnsafeRawPointer(vBase + k + 4).loadUnaligned(as: SIMD4<Float>.self)
                    let hi1 = UnsafeRawPointer(vBase + k + 5).loadUnaligned(as: SIMD4<Float>.self)
                    let vf0 = lo0 + vW * (hi0 - lo0)
                    let vf1 = lo1 + vW * (hi1 - lo1)
                    let va0 = UnsafeRawPointer(aRow + k).loadUnaligned(as: SIMD4<Float>.self)
                    let va1 = UnsafeRawPointer(aRow + k + 4).loadUnaligned(as: SIMD4<Float>.self)
                    rSb0 += vf0; rSbb0 += vf0 * vf0; rSab0 += va0 * vf0
                    rSb1 += vf1; rSbb1 += vf1 * vf1; rSab1 += va1 * vf1
                    k &+= 8
                }
                while k < span4 {
                    let lo = UnsafeRawPointer(vBase + k).loadUnaligned(as: SIMD4<Float>.self)
                    let hi = UnsafeRawPointer(vBase + k + 1).loadUnaligned(as: SIMD4<Float>.self)
                    let vf = lo + vW * (hi - lo)
                    let va = UnsafeRawPointer(aRow + k).loadUnaligned(as: SIMD4<Float>.self)
                    rSb0 += vf; rSbb0 += vf * vf; rSab0 += va * vf
                    k &+= 4
                }
                while k < span {
                    let lo = vBase[k]
                    let b = lo + unitW * (vBase[k &+ 1] - lo)
                    sB += b; sBB += b * b; sAB += aRow[k] * b
                    k &+= 1
                }
            }
        } else if vRowClean {
            var k = 0
            while k &+ 8 <= span {
                let p0 = UnsafeRawPointer(vRow + Int(cLow[k])).loadUnaligned(as: SIMD2<Float>.self)
                let p1 = UnsafeRawPointer(vRow + Int(cLow[k &+ 1])).loadUnaligned(as: SIMD2<Float>.self)
                let p2 = UnsafeRawPointer(vRow + Int(cLow[k &+ 2])).loadUnaligned(as: SIMD2<Float>.self)
                let p3 = UnsafeRawPointer(vRow + Int(cLow[k &+ 3])).loadUnaligned(as: SIMD2<Float>.self)
                let p4 = UnsafeRawPointer(vRow + Int(cLow[k &+ 4])).loadUnaligned(as: SIMD2<Float>.self)
                let p5 = UnsafeRawPointer(vRow + Int(cLow[k &+ 5])).loadUnaligned(as: SIMD2<Float>.self)
                let p6 = UnsafeRawPointer(vRow + Int(cLow[k &+ 6])).loadUnaligned(as: SIMD2<Float>.self)
                let p7 = UnsafeRawPointer(vRow + Int(cLow[k &+ 7])).loadUnaligned(as: SIMD2<Float>.self)
                let q0 = SIMD4<Float>(lowHalf: p0, highHalf: p1)
                let q1 = SIMD4<Float>(lowHalf: p2, highHalf: p3)
                let q2 = SIMD4<Float>(lowHalf: p4, highHalf: p5)
                let q3 = SIMD4<Float>(lowHalf: p6, highHalf: p7)
                let vLo0 = SIMD4<Float>(q0.x, q0.z, q1.x, q1.z)
                let vHi0 = SIMD4<Float>(q0.y, q0.w, q1.y, q1.w)
                let vLo1 = SIMD4<Float>(q2.x, q2.z, q3.x, q3.z)
                let vHi1 = SIMD4<Float>(q2.y, q2.w, q3.y, q3.w)
                let vW0 = UnsafeRawPointer(cW + k).loadUnaligned(as: SIMD4<Float>.self)
                let vW1 = UnsafeRawPointer(cW + k + 4).loadUnaligned(as: SIMD4<Float>.self)
                let vf0 = vLo0 + vW0 * (vHi0 - vLo0)
                let vf1 = vLo1 + vW1 * (vHi1 - vLo1)
                let va0 = UnsafeRawPointer(aRow + k).loadUnaligned(as: SIMD4<Float>.self)
                let va1 = UnsafeRawPointer(aRow + k + 4).loadUnaligned(as: SIMD4<Float>.self)
                rSb0 += vf0; rSbb0 += vf0 * vf0; rSab0 += va0 * vf0
                rSb1 += vf1; rSbb1 += vf1 * vf1; rSab1 += va1 * vf1
                k &+= 8
            }
            while k < span4 {
                let p0 = UnsafeRawPointer(vRow + Int(cLow[k])).loadUnaligned(as: SIMD2<Float>.self)
                let p1 = UnsafeRawPointer(vRow + Int(cLow[k &+ 1])).loadUnaligned(as: SIMD2<Float>.self)
                let p2 = UnsafeRawPointer(vRow + Int(cLow[k &+ 2])).loadUnaligned(as: SIMD2<Float>.self)
                let p3 = UnsafeRawPointer(vRow + Int(cLow[k &+ 3])).loadUnaligned(as: SIMD2<Float>.self)
                let q0 = SIMD4<Float>(lowHalf: p0, highHalf: p1)
                let q1 = SIMD4<Float>(lowHalf: p2, highHalf: p3)
                let vLo = SIMD4<Float>(q0.x, q0.z, q1.x, q1.z)
                let vHi = SIMD4<Float>(q0.y, q0.w, q1.y, q1.w)
                let vW = UnsafeRawPointer(cW + k).loadUnaligned(as: SIMD4<Float>.self)
                let vf = vLo + vW * (vHi - vLo)
                let va = UnsafeRawPointer(aRow + k).loadUnaligned(as: SIMD4<Float>.self)
                rSb0 += vf; rSbb0 += vf * vf; rSab0 += va * vf
                k &+= 4
            }
            while k < span {
                let p = UnsafeRawPointer(vRow + Int(cLow[k])).loadUnaligned(as: SIMD2<Float>.self)
                let b = p.x + cW[k] * (p.y - p.x)
                sB += b; sBB += b * b; sAB += aRow[k] * b
                k &+= 1
            }
        } else {
            var k = 0
            while k < span4 {
                let vLo = SIMD4<Float>(vRow[Int(cLow[k])], vRow[Int(cLow[k &+ 1])], vRow[Int(cLow[k &+ 2])], vRow[Int(cLow[k &+ 3])])
                let vHi = SIMD4<Float>(vRow[Int(cHigh[k])], vRow[Int(cHigh[k &+ 1])], vRow[Int(cHigh[k &+ 2])], vRow[Int(cHigh[k &+ 3])])
                let vW = UnsafeRawPointer(cW + k).loadUnaligned(as: SIMD4<Float>.self)
                let vf = vLo + vW * (vHi - vLo)
                let va = UnsafeRawPointer(aRow + k).loadUnaligned(as: SIMD4<Float>.self)
                rSb0 += vf; rSbb0 += vf * vf; rSab0 += va * vf
                k &+= 4
            }
            while k < span {
                let lo = vRow[Int(cLow[k])]
                let b = lo + cW[k] * (vRow[Int(cHigh[k])] - lo)
                sB += b; sBB += b * b; sAB += aRow[k] * b
                k &+= 1
            }
        }
    }

    static func refine(_ alignment: Alignment, source: Pyramid, target: Pyramid, from level: Int,
                       minimumOverlap: Float, maximumScale: Float = 2.1) -> (Alignment, Double)? {
        withUnsafeTemporaryAllocation(byteCount: refineScratchBytes, alignment: 16) { raw in
            refineWithScratch(alignment, source: source, target: target, from: level,
                              minimumOverlap: minimumOverlap, maximumScale: maximumScale, scratch: raw.baseAddress!)
        }
    }

    private static func refineWithScratch(_ alignment: Alignment, source: Pyramid, target: Pyramid, from level: Int,
                                          minimumOverlap: Float, maximumScale: Float,
                                          scratch rawBase: UnsafeMutableRawPointer) -> (Alignment, Double)? {
        let cap = 256, mask = cap - 1
        let srcW = source.width, srcH = source.height
        let dstW = target.width, dstH = target.height
        let fullX = Float(srcW), fullY = Float(srcH)

        let k0s = rawBase.bindMemory(to: UInt64.self, capacity: cap * 2)
        let k1s = k0s + cap
        let vals = UnsafeMutableRawPointer(k1s + cap).bindMemory(to: Double.self, capacity: cap)
        let hcLow = UnsafeMutableRawPointer(vals + cap).bindMemory(to: Int32.self, capacity: 64 * 8)
        let hcHigh = hcLow + 64
        let tcLow = hcHigh + 64
        let tcHigh = tcLow + 64
        let rLow = tcHigh + 64
        let rHigh = rLow + 64
        let vrLow = rHigh + 64
        let vrHigh = vrLow + 64
        let hcW = UnsafeMutableRawPointer(vrHigh + 64).bindMemory(to: Float.self, capacity: 64 * 6 + 64 * 64 + 64 * 65)
        let tcW = hcW + 64
        var rowBuf0 = tcW + 64
        var rowBuf1 = rowBuf0 + 64
        let rW = rowBuf1 + 64
        let vrW = rW + 64
        let hMap = vrW + 64
        let vMap = hMap + 64 * 64
        let states = UnsafeMutableRawPointer(vMap + 64 * 65).bindMemory(to: UInt8.self, capacity: cap)

        var best = alignment, bestScore = -Double.infinity
        for l in stride(from: max(level - 1, 0), through: 0, by: -1) {
            states.initialize(repeating: 0, count: cap)
            let from = source.levels[l]
            let columns = from.width, rows = from.height
            let stride = columns + 1, levelScale = from.scale
            let fMask = from.rowInvalidMask
            let canFastFrom = columns <= 64 && rows <= 64

            var hValid = false
            var hTurns = -1
            var hScaleBits: UInt32 = 0
            var hCentreXBits: UInt32 = 0
            var hTargetLevel = -1
            var hFirst = 0, hLast = -1, hSpan = 0
            var hUnitCol = false, hUnitBase = 0
            var hUnitW: Float = 0
            var hFilledMask: UInt64 = 0

            var vValid = false
            var vTurns = -1
            var vScaleBits: UInt32 = 0
            var vCentreYBits: UInt32 = 0
            var vTargetLevel = -1
            var vFirstRow = 0, vLastRow = -1
            var vFilledMask: UInt64 = 0

            from.log.withUnsafeBufferPointer { fromLogBuf in
                from.prefixCount.withUnsafeBufferPointer { prefixCountBuf in
                    from.prefixLog.withUnsafeBufferPointer { prefixLog in
                        from.prefixLogSquared.withUnsafeBufferPointer { prefixLogSq in
                            let aBase = fromLogBuf.baseAddress!
                            let pCnt = prefixCountBuf.baseAddress!
                            let pLog = prefixLog.baseAddress!
                            let pLogSq = prefixLogSq.baseAddress!

                            // cacheMode: 0 = none, 1 = hMap (y-probes/best), 2 = vMap (x-probes)
                            @inline(__always)
                            func evaluateInRefine(_ a: Alignment, cacheMode: Int) -> Double? {
                                guard a.scale >= 0.99, a.scale <= maximumScale,
                                      a.overlap(source: (srcW, srcH), target: (dstW, dstH)) >= minimumOverlap
                                else { return nil }
                                let swapped = (a.turns & 1) == 1
                                if !canFastFrom || swapped {
                                    return evaluate(a, source: source, target: target, level: l,
                                                    minimumOverlap: minimumOverlap, maximumScale: maximumScale)
                                }
                                let tl = Self.level(for: a.scale, in: target, above: l)
                                let map = target.levels[tl]
                                guard map.height <= 64 && map.width <= 64 else {
                                    return evaluate(a, source: source, target: target, level: l,
                                                    minimumOverlap: minimumOverlap, maximumScale: maximumScale)
                                }
                                let invUnit = 1.0 / Float(1 << tl)
                                let mapWidth = map.width
                                let turns = a.turns & 3
                                let half = a.turnedSize(srcW, srcH) / 2
                                let scale = a.scale
                                let centreX = a.centre.x, centreY = a.centre.y

                                let first: Int, last: Int, span: Int
                                let unitCol: Bool, unitBase: Int, unitW: Float
                                let useCLow: UnsafePointer<Int32>, useCHigh: UnsafePointer<Int32>, useCW: UnsafePointer<Float>

                                if cacheMode == 1 {
                                    let scaleBits = scale.bitPattern
                                    let centreXBits = centreX.bitPattern
                                    if hValid && hTurns == turns && hScaleBits == scaleBits
                                        && hCentreXBits == centreXBits && hTargetLevel == tl {
                                        first = hFirst; last = hLast; span = hSpan
                                        unitCol = hUnitCol; unitBase = hUnitBase; unitW = hUnitW
                                    } else {
                                        let ct = computeColTaps(turns, scale, levelScale, centreX, half.x, fullX,
                                                                invUnit, columns, mapWidth, hcLow, hcHigh, hcW)
                                        guard ct.first <= ct.last else {
                                            hValid = false
                                            return nil
                                        }
                                        hValid = true
                                        hTurns = turns; hScaleBits = scaleBits; hCentreXBits = centreXBits; hTargetLevel = tl
                                        hFirst = ct.first; hLast = ct.last; hSpan = ct.span
                                        hUnitCol = ct.unitCol; hUnitBase = ct.unitBase; hUnitW = ct.unitW
                                        hFilledMask = 0
                                        first = ct.first; last = ct.last; span = ct.span
                                        unitCol = ct.unitCol; unitBase = ct.unitBase; unitW = ct.unitW
                                    }
                                    useCLow = UnsafePointer(hcLow); useCHigh = UnsafePointer(hcHigh); useCW = UnsafePointer(hcW)
                                } else {
                                    let ct = computeColTaps(turns, scale, levelScale, centreX, half.x, fullX,
                                                            invUnit, columns, mapWidth, tcLow, tcHigh, tcW)
                                    guard ct.first <= ct.last else { return nil }
                                    first = ct.first; last = ct.last; span = ct.span
                                    unitCol = ct.unitCol; unitBase = ct.unitBase; unitW = ct.unitW
                                    useCLow = UnsafePointer(tcLow); useCHigh = UnsafePointer(tcHigh); useCW = UnsafePointer(tcW)
                                }

                                let firstRow: Int, lastRow: Int
                                if cacheMode == 2 {
                                    let scaleBits = scale.bitPattern
                                    let centreYBits = centreY.bitPattern
                                    if vValid && vTurns == turns && vScaleBits == scaleBits
                                        && vCentreYBits == centreYBits && vTargetLevel == tl {
                                        firstRow = vFirstRow; lastRow = vLastRow
                                    } else {
                                        let rt = computeRowTaps(turns, scale, levelScale, centreY, half.y, fullY,
                                                                invUnit, rows, map.height, vrLow, vrHigh, vrW)
                                        guard rt.firstRow <= rt.lastRow else {
                                            vValid = false
                                            return nil
                                        }
                                        vValid = true
                                        vTurns = turns; vScaleBits = scaleBits; vCentreYBits = centreYBits; vTargetLevel = tl
                                        vFirstRow = rt.firstRow; vLastRow = rt.lastRow
                                        vFilledMask = 0
                                        firstRow = rt.firstRow; lastRow = rt.lastRow
                                    }
                                } else {
                                    let rt = computeRowTaps(turns, scale, levelScale, centreY, half.y, fullY,
                                                            invUnit, rows, map.height, rLow, rHigh, rW)
                                    guard rt.firstRow <= rt.lastRow else { return nil }
                                    firstRow = rt.firstRow; lastRow = rt.lastRow
                                }

                                let mMask = map.rowInvalidMask
                                let allClean = (fMask | mMask) == 0
                                let directUnit = unitCol && unitW == 0

                                var n = 0.0, sa = 0.0, sb = 0.0, saa = 0.0, sbb = 0.0, sab = 0.0
                                map.log.withUnsafeBufferPointer { log in
                                    let mLog = log.baseAddress!
                                    let pTop = firstRow &* stride
                                    let pBot = (lastRow &+ 1) &* stride
                                    let c1 = last &+ 1
                                    var validCount = Int(pCnt[pBot &+ c1] &- pCnt[pBot &+ first] &- pCnt[pTop &+ c1] &+ pCnt[pTop &+ first])
                                    sa = pLog[pBot &+ c1] - pLog[pBot &+ first] - pLog[pTop &+ c1] + pLog[pTop &+ first]
                                    saa = pLogSq[pBot &+ c1] - pLogSq[pBot &+ first] - pLogSq[pTop &+ c1] + pLogSq[pTop &+ first]

                                    var rSb0 = SIMD4<Float>.zero, rSbb0 = SIMD4<Float>.zero, rSab0 = SIMD4<Float>.zero
                                    var rSb1 = SIMD4<Float>.zero, rSbb1 = SIMD4<Float>.zero, rSab1 = SIMD4<Float>.zero
                                    var sB: Float = 0, sBB: Float = 0, sAB: Float = 0
                                    if cacheMode == 2 {
                                        let vStride = mapWidth &+ 1
                                        if allClean {
                                            for y in firstRow...lastRow {
                                                let loRow = Int(vrLow[y]), hiRow = Int(vrHigh[y])
                                                let vRowPtr: UnsafePointer<Float>
                                                if loRow == hiRow {
                                                    vRowPtr = mLog + (loRow &* mapWidth)
                                                } else {
                                                    let dst = vMap + (y &* vStride)
                                                    let yBit = UInt64(1) &<< UInt64(y)
                                                    if (vFilledMask & yBit) == 0 {
                                                        fillVRow(mLog, mapWidth, loRow, hiRow, vrW[y], into: dst)
                                                        vFilledMask |= yBit
                                                    }
                                                    vRowPtr = UnsafePointer(dst)
                                                }
                                                let aRow = aBase + (y &* columns &+ first)
                                                accumulateFromVRowClean(aRow, vRowPtr, useCLow, useCHigh, useCW,
                                                                        span, unitCol, unitBase, unitW, true,
                                                                        &rSb0, &rSbb0, &rSab0, &rSb1, &rSbb1, &rSab1, &sB, &sBB, &sAB)
                                            }
                                        } else {
                                            for y in firstRow...lastRow {
                                                let loRow = Int(vrLow[y]), hiRow = Int(vrHigh[y])
                                                let vRowPtr: UnsafePointer<Float>
                                                if loRow == hiRow {
                                                    vRowPtr = mLog + (loRow &* mapWidth)
                                                } else {
                                                    let dst = vMap + (y &* vStride)
                                                    let yBit = UInt64(1) &<< UInt64(y)
                                                    if (vFilledMask & yBit) == 0 {
                                                        fillVRow(mLog, mapWidth, loRow, hiRow, vrW[y], into: dst)
                                                        vFilledMask |= yBit
                                                    }
                                                    vRowPtr = UnsafePointer(dst)
                                                }
                                                let aRow = aBase + (y &* columns &+ first)
                                                let fromDirty = (fMask & (UInt64(1) &<< UInt64(y))) != 0
                                                let loBit = UInt64(1) &<< UInt64(loRow)
                                                let mapDirty = (mMask & (loBit | (UInt64(1) &<< UInt64(hiRow)))) != 0
                                                let vClean = loRow == hiRow ? (mMask & (loBit | (loBit &<< 1))) == 0 : !mapDirty
                                                if !fromDirty && !mapDirty {
                                                    accumulateFromVRowClean(aRow, vRowPtr, useCLow, useCHigh, useCW,
                                                                            span, unitCol, unitBase, unitW, vClean,
                                                                            &rSb0, &rSbb0, &rSab0, &rSb1, &rSbb1, &rSab1, &sB, &sBB, &sAB)
                                                } else {
                                                    let rowPtr0: UnsafePointer<Float>
                                                    if directUnit {
                                                        rowPtr0 = vRowPtr + unitBase
                                                    } else {
                                                        fillRow(vRowPtr, 0, 0, useCLow, useCHigh, useCW, span, unitCol, unitBase, unitW, clean: vClean, into: rowBuf0)
                                                        rowPtr0 = UnsafePointer(rowBuf0)
                                                    }
                                                    accumulateRowDirty(aRow, rowPtr0, rowPtr0, true, 0, span, mapDirty,
                                                                       &validCount, &sa, &saa,
                                                                       &rSb0, &rSbb0, &rSab0, &rSb1, &rSbb1, &rSab1, &sB, &sBB, &sAB)
                                                }
                                            }
                                        }
                                    } else if directUnit {
                                        if allClean {
                                            for y in firstRow...lastRow {
                                                let loRow = Int(rLow[y]), hiRow = Int(rHigh[y])
                                                let rowPtr0 = mLog + (loRow &* mapWidth &+ unitBase)
                                                let rowPtr1 = mLog + (hiRow &* mapWidth &+ unitBase)
                                                let aRow = aBase + (y &* columns &+ first)
                                                accumulateRowClean(aRow, rowPtr0, rowPtr1, hiRow == loRow, rW[y], span,
                                                                   &rSb0, &rSbb0, &rSab0, &rSb1, &rSbb1, &rSab1, &sB, &sBB, &sAB)
                                            }
                                        } else {
                                            for y in firstRow...lastRow {
                                                let loRow = Int(rLow[y]), hiRow = Int(rHigh[y])
                                                let rowPtr0 = mLog + (loRow &* mapWidth &+ unitBase)
                                                let rowPtr1 = mLog + (hiRow &* mapWidth &+ unitBase)
                                                let aRow = aBase + (y &* columns &+ first)
                                                let fromDirty = (fMask & (UInt64(1) &<< UInt64(y))) != 0
                                                let mapDirty = (mMask & ((UInt64(1) &<< UInt64(loRow)) | (UInt64(1) &<< UInt64(hiRow)))) != 0
                                                if !fromDirty && !mapDirty {
                                                    accumulateRowClean(aRow, rowPtr0, rowPtr1, hiRow == loRow, rW[y], span,
                                                                       &rSb0, &rSbb0, &rSab0, &rSb1, &rSbb1, &rSab1, &sB, &sBB, &sAB)
                                                } else {
                                                    accumulateRowDirty(aRow, rowPtr0, rowPtr1, hiRow == loRow, rW[y], span, mapDirty,
                                                                       &validCount, &sa, &saa,
                                                                       &rSb0, &rSbb0, &rSab0, &rSb1, &rSbb1, &rSab1, &sB, &sBB, &sAB)
                                                }
                                            }
                                        }
                                    } else if cacheMode == 1 {
                                        if allClean {
                                            for y in firstRow...lastRow {
                                                let loRow = Int(rLow[y]), hiRow = Int(rHigh[y])
                                                let loBit = UInt64(1) &<< UInt64(loRow)
                                                let dst0 = hMap + (loRow &* span)
                                                if (hFilledMask & loBit) == 0 {
                                                    fillRow(mLog, mapWidth, loRow, useCLow, useCHigh, useCW, span, unitCol, unitBase, unitW, clean: true, into: dst0)
                                                    hFilledMask |= loBit
                                                }
                                                let rowPtr0 = UnsafePointer(dst0)
                                                let rowPtr1: UnsafePointer<Float>
                                                if hiRow != loRow {
                                                    let hiBit = UInt64(1) &<< UInt64(hiRow)
                                                    let dst1 = hMap + (hiRow &* span)
                                                    if (hFilledMask & hiBit) == 0 {
                                                        fillRow(mLog, mapWidth, hiRow, useCLow, useCHigh, useCW, span, unitCol, unitBase, unitW, clean: true, into: dst1)
                                                        hFilledMask |= hiBit
                                                    }
                                                    rowPtr1 = UnsafePointer(dst1)
                                                } else {
                                                    rowPtr1 = rowPtr0
                                                }
                                                let aRow = aBase + (y &* columns &+ first)
                                                accumulateRowClean(aRow, rowPtr0, rowPtr1, hiRow == loRow, rW[y], span,
                                                                   &rSb0, &rSbb0, &rSab0, &rSb1, &rSbb1, &rSab1, &sB, &sBB, &sAB)
                                            }
                                        } else {
                                            for y in firstRow...lastRow {
                                                let loRow = Int(rLow[y]), hiRow = Int(rHigh[y])
                                                let loBit = UInt64(1) &<< UInt64(loRow)
                                                let dst0 = hMap + (loRow &* span)
                                                if (hFilledMask & loBit) == 0 {
                                                    let loClean = (mMask & (loBit | (loBit &<< 1))) == 0
                                                    fillRow(mLog, mapWidth, loRow, useCLow, useCHigh, useCW, span, unitCol, unitBase, unitW, clean: loClean, into: dst0)
                                                    hFilledMask |= loBit
                                                }
                                                let rowPtr0 = UnsafePointer(dst0)
                                                let rowPtr1: UnsafePointer<Float>
                                                let hiBit = UInt64(1) &<< UInt64(hiRow)
                                                if hiRow != loRow {
                                                    let dst1 = hMap + (hiRow &* span)
                                                    if (hFilledMask & hiBit) == 0 {
                                                        let hiClean = (mMask & (hiBit | (hiBit &<< 1))) == 0
                                                        fillRow(mLog, mapWidth, hiRow, useCLow, useCHigh, useCW, span, unitCol, unitBase, unitW, clean: hiClean, into: dst1)
                                                        hFilledMask |= hiBit
                                                    }
                                                    rowPtr1 = UnsafePointer(dst1)
                                                } else {
                                                    rowPtr1 = rowPtr0
                                                }
                                                let aRow = aBase + (y &* columns &+ first)
                                                let fromDirty = (fMask & (UInt64(1) &<< UInt64(y))) != 0
                                                let mapDirty = (mMask & (loBit | hiBit)) != 0
                                                if !fromDirty && !mapDirty {
                                                    accumulateRowClean(aRow, rowPtr0, rowPtr1, hiRow == loRow, rW[y], span,
                                                                       &rSb0, &rSbb0, &rSab0, &rSb1, &rSbb1, &rSab1, &sB, &sBB, &sAB)
                                                } else {
                                                    accumulateRowDirty(aRow, rowPtr0, rowPtr1, hiRow == loRow, rW[y], span, mapDirty,
                                                                       &validCount, &sa, &saa,
                                                                       &rSb0, &rSbb0, &rSab0, &rSb1, &rSbb1, &rSab1, &sB, &sBB, &sAB)
                                                }
                                            }
                                        }
                                    } else {
                                        var idx0 = -1, idx1 = -1
                                        if allClean {
                                            for y in firstRow...lastRow {
                                                let loRow = Int(rLow[y]), hiRow = Int(rHigh[y])
                                                if loRow == idx1 {
                                                    swap(&rowBuf0, &rowBuf1)
                                                    swap(&idx0, &idx1)
                                                } else if loRow != idx0 {
                                                    fillRow(mLog, mapWidth, loRow, useCLow, useCHigh, useCW, span, unitCol, unitBase, unitW, clean: true, into: rowBuf0)
                                                    idx0 = loRow
                                                }
                                                if hiRow != loRow && hiRow != idx1 {
                                                    fillRow(mLog, mapWidth, hiRow, useCLow, useCHigh, useCW, span, unitCol, unitBase, unitW, clean: true, into: rowBuf1)
                                                    idx1 = hiRow
                                                }
                                                let rowPtr0 = UnsafePointer(rowBuf0)
                                                let rowPtr1 = UnsafePointer(rowBuf1)
                                                let aRow = aBase + (y &* columns &+ first)
                                                accumulateRowClean(aRow, rowPtr0, rowPtr1, hiRow == loRow, rW[y], span,
                                                                   &rSb0, &rSbb0, &rSab0, &rSb1, &rSbb1, &rSab1, &sB, &sBB, &sAB)
                                            }
                                        } else {
                                            for y in firstRow...lastRow {
                                                let loRow = Int(rLow[y]), hiRow = Int(rHigh[y])
                                                let loBit = UInt64(1) &<< UInt64(loRow)
                                                let hiBit = UInt64(1) &<< UInt64(hiRow)
                                                if loRow == idx1 {
                                                    swap(&rowBuf0, &rowBuf1)
                                                    swap(&idx0, &idx1)
                                                } else if loRow != idx0 {
                                                    let loClean = (mMask & (loBit | (loBit &<< 1))) == 0
                                                    fillRow(mLog, mapWidth, loRow, useCLow, useCHigh, useCW, span, unitCol, unitBase, unitW, clean: loClean, into: rowBuf0)
                                                    idx0 = loRow
                                                }
                                                if hiRow != loRow && hiRow != idx1 {
                                                    let hiClean = (mMask & (hiBit | (hiBit &<< 1))) == 0
                                                    fillRow(mLog, mapWidth, hiRow, useCLow, useCHigh, useCW, span, unitCol, unitBase, unitW, clean: hiClean, into: rowBuf1)
                                                    idx1 = hiRow
                                                }
                                                let rowPtr0 = UnsafePointer(rowBuf0)
                                                let rowPtr1 = UnsafePointer(rowBuf1)
                                                let aRow = aBase + (y &* columns &+ first)
                                                let fromDirty = (fMask & (UInt64(1) &<< UInt64(y))) != 0
                                                let mapDirty = (mMask & (loBit | hiBit)) != 0
                                                if !fromDirty && !mapDirty {
                                                    accumulateRowClean(aRow, rowPtr0, rowPtr1, hiRow == loRow, rW[y], span,
                                                                       &rSb0, &rSbb0, &rSab0, &rSb1, &rSbb1, &rSab1, &sB, &sBB, &sAB)
                                                } else {
                                                    accumulateRowDirty(aRow, rowPtr0, rowPtr1, hiRow == loRow, rW[y], span, mapDirty,
                                                                       &validCount, &sa, &saa,
                                                                       &rSb0, &rSbb0, &rSab0, &rSb1, &rSbb1, &rSab1, &sB, &sBB, &sAB)
                                                }
                                            }
                                        }
                                    }
                                    sb += Double((rSb0 + rSb1).sum() + sB)
                                    sbb += Double((rSbb0 + rSbb1).sum() + sBB)
                                    sab += Double((rSab0 + rSab1).sum() + sAB)
                                    n = Double(validCount)
                                }
                                return score(n: n, sa: sa, sb: sb, saa: saa, sbb: sbb, sab: sab, minimum: 24)?.z
                            }

                            @inline(__always)
                            func evaluated(_ a: Alignment, cacheMode: Int) -> Double? {
                                let k0 = (UInt64(UInt32(bitPattern: Int32(a.turns))) << 32) | UInt64(a.scale.bitPattern)
                                let k1 = (UInt64(a.centre.x.bitPattern) << 32) | UInt64(a.centre.y.bitPattern)
                                var h = (k0 &* 0x9E37_79B9_7F4A_7C15) ^ (k1 &* 0xBF58_476D_1CE4_E5B9)
                                h ^= h >> 30
                                var slot = Int(h & UInt64(mask))
                                while true {
                                    let st = states[slot]
                                    if st == 0 {
                                        let s = evaluateInRefine(a, cacheMode: cacheMode)
                                        k0s[slot] = k0
                                        k1s[slot] = k1
                                        if let s {
                                            vals[slot] = s
                                            states[slot] = 2
                                        } else {
                                            states[slot] = 1
                                        }
                                        return s
                                    }
                                    if k0s[slot] == k0 && k1s[slot] == k1 {
                                        return st == 2 ? vals[slot] : nil
                                    }
                                    slot = (slot &+ 1) & mask
                                }
                            }

                            bestScore = evaluated(best, cacheMode: 1) ?? -.infinity
                            let stepCount = l == 0 ? 2 : 1
                            for stepIdx in 0..<stepCount {
                                let fraction: Float = (l == 0 && stepIdx == 1) ? 0.25 : 0.5
                                let scaleUp: Float = l == 0 ? (stepIdx == 1 ? Self.refineScaleUp64 : Self.refineScaleUp32) : Self.refineScaleUp16
                                let scaleDown: Float = l == 0 ? (stepIdx == 1 ? Self.refineScaleDown64 : Self.refineScaleDown32) : Self.refineScaleDown16
                                let move = fraction * Float(1 << l) * best.scale
                                for _ in 0..<8 {
                                    var next = best, nextScore = bestScore
                                    @inline(__always)
                                    func probe(_ a: Alignment, cacheMode: Int) {
                                        if let s = evaluated(a, cacheMode: cacheMode), s > nextScore {
                                            next = a
                                            nextScore = s
                                        }
                                    }
                                    probe(Alignment(turns: best.turns, scale: best.scale, centre: SIMD2(best.centre.x + move, best.centre.y)), cacheMode: 2)
                                    probe(Alignment(turns: best.turns, scale: best.scale, centre: SIMD2(best.centre.x - move, best.centre.y)), cacheMode: 2)
                                    probe(Alignment(turns: best.turns, scale: best.scale, centre: SIMD2(best.centre.x, best.centre.y + move)), cacheMode: 1)
                                    probe(Alignment(turns: best.turns, scale: best.scale, centre: SIMD2(best.centre.x, best.centre.y - move)), cacheMode: 1)
                                    probe(Alignment(turns: best.turns, scale: best.scale * scaleUp, centre: best.centre), cacheMode: 0)
                                    probe(Alignment(turns: best.turns, scale: best.scale * scaleDown, centre: best.centre), cacheMode: 0)
                                    guard nextScore > bestScore else { break }
                                    best = next
                                    bestScore = nextScore
                                }
                            }
                        }
                    }
                }
            }
        }
        return bestScore.isFinite ? (best, bestScore) : nil
    }

    struct Match {
        var alignment: Alignment
        var earlierIsSource: Bool
        var overlap: Float
        var shift: Float
        var correlation: Float
        var structuredBlocks: Int
        var agreeingBlocks: Int
        var detailCorrelation: Float
        var colour: SIMD2<Float>
        var cells: [(cell: Int, at: SIMD2<Float>, weight: Float)]
        var targetLevel: Int
    }

    @inline(__always)
    private static func candidatePrecedes(_ a: Candidate, _ b: Candidate) -> Bool {
        if a.score != b.score { return a.score > b.score }
        if a.k != b.k { return a.k < b.k }
        if a.centreX != b.centreX { return a.centreX < b.centreX }
        return a.centreY < b.centreY
    }

    private static func partitionTop(_ items: inout [Candidate], from start: Int, count k: Int) {
        let total = items.count
        guard k > 0, start + k < total else { return }
        let target = start + k - 1
        items.withUnsafeMutableBufferPointer { buf in
            let ptr = buf.baseAddress!
            var low = start, high = total - 1
            while low < high {
                let mid = (low &+ high) >> 1
                if candidatePrecedes(ptr[mid], ptr[low]) { swap(&ptr[low], &ptr[mid]) }
                if candidatePrecedes(ptr[high], ptr[low]) { swap(&ptr[low], &ptr[high]) }
                if candidatePrecedes(ptr[high], ptr[mid]) { swap(&ptr[mid], &ptr[high]) }
                let pivot = ptr[mid]
                var i = low, j = high
                while i <= j {
                    while candidatePrecedes(ptr[i], pivot) { i &+= 1 }
                    while candidatePrecedes(pivot, ptr[j]) { j &-= 1 }
                    if i <= j {
                        swap(&ptr[i], &ptr[j])
                        i &+= 1
                        j &-= 1
                    }
                }
                if target <= j { high = j }
                else if target >= i { low = i }
                else { break }
            }
        }
    }

    static func match(_ earlier: Pyramid, _ later: Pyramid, parameters: SequenceAims.Parameters, tuning: Tuning,
                      focalRatio: Float? = nil, needDetails: Bool = true) -> Match? {
        var level = 0
        while level < 2, level + 1 < min(earlier.levels.count, later.levels.count),
              max(earlier.levels[level + 1].width, earlier.levels[level + 1].height) >= 12,
              max(later.levels[level + 1].width, later.levels[level + 1].height) >= 12 { level += 1 }
        let turns = earlier.isPortrait == later.isPortrait ? [0] : [0, 1, 3]
        let nearRadius = 1.5 * Float(1 << level)
        var pruner = CoarsePruner(keepCount: tuning.candidates, nearRadius: nearRadius)
        var candidates: [Candidate] = []
        candidates.reserveCapacity(256)
        coarse(earlier, onto: later, level: level, turns: turns, ks: 0...8, minimumOverlap: parameters.minimumOverlap,
               earlierIsSource: true, pruner: &pruner, into: &candidates)
        coarse(later, onto: earlier, level: level, turns: turns, ks: 1...8, minimumOverlap: parameters.minimumOverlap,
               earlierIsSource: false, pruner: &pruner, into: &candidates)
        if let ratio = focalRatio, ratio.isFinite, ratio > 0 {
            let zoom = max(ratio, 1 / ratio)
            if zoom > 1.9 {
                let k = Int((8 * log2(min(4, zoom))).rounded())
                let forward = ratio >= 1
                coarse(forward ? earlier : later, onto: forward ? later : earlier, level: max(0, level - 1),
                       turns: turns, ks: max(8, k - 1)...min(16, k + 1), minimumOverlap: parameters.minimumOverlap,
                       earlierIsSource: forward, pruner: &pruner, into: &candidates)
            }
        }
        var kept: [Candidate] = []
        kept.reserveCapacity(tuning.candidates)
        var consumed = 0
        var batch = 64
        while kept.count < tuning.candidates && consumed < candidates.count {
            let end = min(candidates.count, consumed + batch)
            partitionTop(&candidates, from: consumed, count: end - consumed)
            candidates[consumed..<end].sort(by: candidatePrecedes)
            for idx in consumed..<end where kept.count < tuning.candidates {
                let candidate = candidates[idx]
                let limit = nearRadius * candidate.scale
                let cEarlier = candidate.earlierIsSource
                let cTurns = candidate.turns
                let cK = candidate.k
                let cX = candidate.centreX, cY = candidate.centreY
                var near = false
                for other in kept {
                    if other.earlierIsSource == cEarlier && other.turns == cTurns
                        && abs(other.k - cK) <= 1
                        && max(abs(other.centreX - cX), abs(other.centreY - cY)) <= limit {
                        near = true; break
                    }
                }
                if !near { kept.append(candidate) }
            }
            consumed = end
            batch = min(candidates.count - consumed, batch * 4)
        }
        var best: Match?
        var seen: [(Bool, Int, Float, Float, Float)] = []
        seen.reserveCapacity(kept.count)
        let maxScale: Float = focalRatio == nil ? 2.1 : 4.01
        withUnsafeTemporaryAllocation(byteCount: needDetails ? matchScratchBytes : matchLiteScratchBytes, alignment: 16) { matchScratch in
            let scratchPtr = matchScratch.baseAddress!
            for candidate in kept {
                let cEarlier = candidate.earlierIsSource
                let (source, target) = cEarlier ? (earlier, later) : (later, earlier)
                guard let (alignment, _) = refineWithScratch(candidate.alignment, source: source, target: target, from: level,
                                                             minimumOverlap: parameters.minimumOverlap, maximumScale: maxScale,
                                                             scratch: scratchPtr) else { continue }
                let key = (cEarlier, alignment.turns, alignment.scale, alignment.centre.x, alignment.centre.y)
                if seen.contains(where: { $0 == key }) { continue }
                seen.append(key)
                let bestHint: (agreeingBlocks: Int, correlation: Float)? = best.map { ($0.agreeingBlocks, $0.correlation) }
                guard let match = verify(alignment, source: source, target: target, earlierIsSource: cEarlier,
                                         parameters: parameters, tuning: tuning, bestSoFar: bestHint,
                                         scratch: scratchPtr, needDetails: needDetails) else { continue }
                if best.map({ (match.agreeingBlocks, match.correlation) > ($0.agreeingBlocks, $0.correlation) }) ?? true { best = match }
            }
        }
        return best
    }

    static func median(_ values: [Float]) -> Float {
        let s = values.sorted()
        return s.isEmpty ? .nan : s.count % 2 == 1 ? s[s.count / 2] : (s[s.count / 2 - 1] + s[s.count / 2]) / 2
    }

    static func median(of values: UnsafeMutableBufferPointer<Float>) -> Float {
        let count = values.count
        guard count > 0, !values.contains(where: { $0.isNaN || ($0 == 0 && $0.sign == .minus) }) else {
            return median(Array(values))
        }
        func select(_ k: Int, _ low: Int, _ high: Int) -> Float {
            var low = low, high = high
            while low < high {
                let pivot = values[(low + high) / 2]
                var i = low, j = high
                while i <= j {
                    while values[i] < pivot { i += 1 }
                    while values[j] > pivot { j -= 1 }
                    if i <= j { values.swapAt(i, j); i += 1; j -= 1 }
                }
                if k <= j { high = j } else if k >= i { low = i } else { break }
            }
            return values[k]
        }
        let upper = select(count / 2, 0, count - 1)
        guard count % 2 == 0 else { return upper }
        var lower = values[0]
        for i in 1..<(count / 2) where values[i] > lower { lower = values[i] }
        return (lower + upper) / 2
    }

    private static func weightedMedianInPlace(_ values: UnsafeMutablePointer<Float>,
                                              _ weights: UnsafeMutablePointer<Float>,
                                              count: Int) -> Float {
        guard count > 0 else { return .nan }
        var total: Double = 0
        for i in 0..<count {
            if values[i].isNaN { return .nan }
            total += Double(weights[i])
        }
        let half = Float(total) / 2
        var low = 0, high = count - 1
        var acc: Double = 0
        while low < high {
            let mid = (low + high) >> 1
            let a = values[low], b = values[mid], c = values[high]
            let pivot: Float
            if a <= b {
                pivot = b <= c ? b : (a <= c ? c : a)
            } else {
                pivot = a <= c ? a : (b <= c ? c : b)
            }
            var lt = low, i = low, gt = high
            var wLess: Double = 0, wEq: Double = 0
            while i <= gt {
                let v = values[i]
                if v < pivot {
                    wLess += Double(weights[i])
                    if i != lt {
                        let tv = values[i]; values[i] = values[lt]; values[lt] = tv
                        let tw = weights[i]; weights[i] = weights[lt]; weights[lt] = tw
                    }
                    lt &+= 1
                    i &+= 1
                } else if v > pivot {
                    let tv = values[i]; values[i] = values[gt]; values[gt] = tv
                    let tw = weights[i]; weights[i] = weights[gt]; weights[gt] = tw
                    gt &-= 1
                } else {
                    wEq += Double(weights[i])
                    i &+= 1
                }
            }
            let afterLess = acc + wLess
            if Float(afterLess) >= half {
                high = lt &- 1
            } else if Float(afterLess + wEq) >= half {
                return pivot
            } else {
                acc = afterLess + wEq
                low = gt &+ 1
            }
        }
        return values[low]
    }

    private static func weightedQuickselectIndex(_ values: UnsafeMutablePointer<Double>,
                                                 _ weights: UnsafeMutablePointer<Float>,
                                                 _ indices: UnsafeMutablePointer<Int32>,
                                                 count: Int, half: Float) -> Int32 {
        var low = 0, high = count - 1
        var acc: Double = 0
        while low < high {
            let mid = (low + high) >> 1
            let a = values[low], b = values[mid], c = values[high]
            let pivot: Double
            if a <= b {
                pivot = b <= c ? b : (a <= c ? c : a)
            } else {
                pivot = a <= c ? a : (b <= c ? c : b)
            }
            var lt = low, i = low, gt = high
            var wLess: Double = 0, wEq: Double = 0
            while i <= gt {
                let v = values[i]
                if v < pivot {
                    wLess += Double(weights[i])
                    if i != lt {
                        let tv = values[i]; values[i] = values[lt]; values[lt] = tv
                        let tw = weights[i]; weights[i] = weights[lt]; weights[lt] = tw
                        let ti = indices[i]; indices[i] = indices[lt]; indices[lt] = ti
                    }
                    lt &+= 1
                    i &+= 1
                } else if v > pivot {
                    let tv = values[i]; values[i] = values[gt]; values[gt] = tv
                    let tw = weights[i]; weights[i] = weights[gt]; weights[gt] = tw
                    let ti = indices[i]; indices[i] = indices[gt]; indices[gt] = ti
                    gt &-= 1
                } else {
                    wEq += Double(weights[i])
                    i &+= 1
                }
            }
            let afterLess = acc + wLess
            if Float(afterLess) >= half {
                high = lt &- 1
            } else if Float(afterLess + wEq) >= half {
                return indices[lt]
            } else {
                acc = afterLess + wEq
                low = gt &+ 1
            }
        }
        return indices[low]
    }

    static func weightedMedian(_ values: [Float], _ weights: [Float]) -> Float {
        let count = values.count
        guard count > 0 else { return .nan }
        if values.contains(where: \.isNaN) {
            let order = values.indices.sorted { values[$0] < values[$1] || (values[$0] == values[$1] && $0 < $1) }
            let total = weights.reduce(0, +)
            var sum: Float = 0
            for index in order {
                sum += weights[index]
                if sum >= total / 2 { return values[index] }
            }
            return .nan
        }
        return withUnsafeTemporaryAllocation(of: Float.self, capacity: count * 2) { buf in
            let vPtr = buf.baseAddress!, wPtr = vPtr + count
            values.withUnsafeBufferPointer { vPtr.initialize(from: $0.baseAddress!, count: count) }
            weights.withUnsafeBufferPointer { wPtr.initialize(from: $0.baseAddress!, count: count) }
            return weightedMedianInPlace(vPtr, wPtr, count: count)
        }
    }

    static func correlation(_ s: (n: Double, x: Double, y: Double, xx: Double, yy: Double, xy: Double)) -> Float {
        let vx = s.xx - s.x * s.x / s.n, vy = s.yy - s.y * s.y / s.n
        return vx > 0 && vy > 0 ? Float((s.xy - s.x * s.y / s.n) / (vx * vy).squareRoot()) : 0
    }

    static func add(_ x: Double, _ y: Double, to s: inout (n: Double, x: Double, y: Double, xx: Double, yy: Double, xy: Double)) {
        s.n += 1; s.x += x; s.y += y; s.xx += x * x; s.yy += y * y; s.xy += x * y
    }

    @inline(__always)
    private static func readRGBClean(_ rgb: UnsafePointer<SIMD3<Float>>, width: Int,
                                     x0: Int, x1: Int, wx: Float, r0: Int, r1: Int, wy: Float) -> SIMD3<Float> {
        let oneMx = 1 - wx
        let c0 = wx == 0 ? rgb[r0 &+ x0] : (oneMx * rgb[r0 &+ x0] + wx * rgb[r0 &+ x1])
        if wy == 0 { return c0 }
        let c1 = wx == 0 ? rgb[r1 &+ x0] : (oneMx * rgb[r1 &+ x0] + wx * rgb[r1 &+ x1])
        return (1 - wy) * c0 + wy * c1
    }

    @inline(__always)
    private static func readRGBSafe(_ rgb: UnsafePointer<SIMD3<Float>>,
                                    x0: Int, x1: Int, wx: Float, r0: Int, r1: Int, wy: Float) -> SIMD3<Float> {
        let oneMx = 1 - wx, oneMy = 1 - wy
        let w00 = oneMx * oneMy, w10 = wx * oneMy, w01 = oneMx * wy, w11 = wx * wy
        var value = SIMD3<Float>.zero
        if w00 > 0 { value += w00 * rgb[r0 &+ x0] }
        if w10 > 0 { value += w10 * rgb[r0 &+ x1] }
        if w01 > 0 { value += w01 * rgb[r1 &+ x0] }
        if w11 > 0 { value += w11 * rgb[r1 &+ x1] }
        return value
    }

    private static func verifyFastWithScratch(_ alignment: Alignment, source: Pyramid, target: Pyramid,
                                              earlierIsSource: Bool, overlap: Float, targetLevel l: Int,
                                              parameters: SequenceAims.Parameters, tuning: Tuning,
                                              bestSoFar: (agreeingBlocks: Int, correlation: Float)?,
                                              scratch: UnsafeMutableRawPointer,
                                              needDetails: Bool) -> Match? {
        let map = target.levels[l], base = source.levels[0]
        let invUnit = 1.0 / Float(1 << l), baseColumns = base.width, baseRows = base.height
        let mapWidth = map.width, mapHeight = map.height
        let minCells = tuning.blockCells * tuning.agreeingBlocks
        let checksValid = map.hasInvalid
        let hasAnyInv = checksValid || base.hasInvalid

        let blocks = scratch.bindMemory(to: VerifyBlock.self, capacity: 256)
        let bPtr = UnsafeMutableRawPointer(blocks + 256).bindMemory(to: Float.self, capacity: 4096 * 5 + 640)
        let shiftScratch = bPtr + 4096
        let matchedW = shiftScratch + 4096
        let wmVals = matchedW + 4096
        let wmWts = wmVals + 4096
        let structShifts = wmWts + 4096
        let columnQ = structShifts + 256
        let rowQ = columnQ + 64
        let cW = rowQ + 64
        let rW = cW + 64
        var rowBuf0 = rW + 64
        var rowBuf1 = rowBuf0 + 64
        let matchedXY = UnsafeMutableRawPointer(rowBuf1 + 64).bindMemory(to: Int32.self, capacity: 4096 + 768)
        let cLow = matchedXY + 4096
        let cHigh = cLow + 64
        let rLow = cHigh + 64
        let rHigh = rLow + 64
        let colDet = rHigh + 64
        let rowDet = colDet + 64
        let colTile = rowDet + 64
        let rowTile = colTile + 64
        let colStart = rowTile + 64
        let colEnd = colStart + 64
        let rowStart = colEnd + 64
        let rowEnd = rowStart + 64
        let detailTail = scratch.advanced(by: verifyLiteScratchBytes)

        _ = mapped(alignment, width: source.width, height: source.height, levelScale: base.scale,
                   columns: baseColumns, rows: baseRows, intoColumns: columnQ, intoRows: rowQ)

        var firstCol = baseColumns, lastCol = -1, span = 0
        for x in 0..<baseColumns {
            let tap = Tap(columnQ[x] * invUnit - 0.5, count: mapWidth)
            if tap.valid {
                if firstCol == baseColumns { firstCol = x }
                lastCol = x
                cLow[span] = Int32(tap.low)
                cHigh[span] = Int32(tap.weight == 0 ? tap.low : tap.high)
                cW[span] = tap.weight
                span &+= 1
            }
        }
        guard firstCol <= lastCol else { return nil }

        var firstRow = baseRows, lastRow = -1
        for y in 0..<baseRows {
            let tap = Tap(rowQ[y] * invUnit - 0.5, count: mapHeight)
            if tap.valid {
                if firstRow == baseRows { firstRow = y }
                lastRow = y
                rLow[y] = Int32(tap.low)
                rHigh[y] = Int32(tap.weight == 0 ? tap.low : tap.high)
                rW[y] = tap.weight
            }
        }
        guard firstRow <= lastRow else { return nil }

        let rowSpan = lastRow &- firstRow &+ 1
        let maxRectCells = span &* rowSpan
        guard maxRectCells >= minCells else { return nil }

        let tw = target.width, th = target.height
        let twMax = tw &- 1, thMax = th &- 1
        for x in firstCol...lastCol {
            colDet[x] = Int32(min(max(Int(columnQ[x]), 0), twMax))
        }
        for y in firstRow...lastRow {
            rowDet[y] = Int32(min(max(Int(rowQ[y]), 0), thMax) &* tw)
        }

        var unitDet = span >= 4
        let d0 = Int(colDet[firstCol])
        if unitDet {
            for x in (firstCol &+ 1)...lastCol {
                if Int(colDet[x]) != d0 &+ (x &- firstCol) { unitDet = false; break }
            }
        }

        var unitCol = false, unitBase = 0
        var unitW: Float = 0
        if span >= 4 {
            let b0 = Int(cLow[0]), w0 = cW[0]
            if w0 == 0 {
                if b0 &+ span <= mapWidth {
                    unitCol = true
                    for j in 1..<span where Int(cLow[j]) != b0 &+ j || cW[j] != 0 {
                        unitCol = false; break
                    }
                    if unitCol { unitBase = b0; unitW = 0 }
                }
            } else if Int(cHigh[0]) == b0 &+ 1 && b0 &+ span < mapWidth {
                unitCol = true
                for j in 1..<span where Int(cLow[j]) != b0 &+ j || Int(cHigh[j]) != b0 &+ j &+ 1 || abs(cW[j] - w0) > 1e-6 {
                    unitCol = false; break
                }
                if unitCol { unitBase = b0; unitW = w0 }
            }
        }
        let directUnit = unitCol && unitW == 0

        var uMin = Int.max, uMax = Int.min, vMin = Int.max, vMax = Int.min
        var cellCount = 0
        var dirtyRowMask: UInt64 = 0
        var detail = (n: 0.0, x: 0.0, y: 0.0, xx: 0.0, yy: 0.0, xy: 0.0)
        let detailCorrelation: Float

        if !hasAnyInv {
            // All-clean: compute detail correlation FIRST so detail failures skip all map.log reads & interpolation!
            uMin = firstCol; uMax = lastCol; vMin = firstRow; vMax = lastRow
            cellCount = maxRectCells
            detail.n = Double(cellCount)
            source.logDetail.withUnsafeBufferPointer { sDetBuf in
                target.logDetail.withUnsafeBufferPointer { tDetBuf in
                    let sDet = sDetBuf.baseAddress!, tDet = tDetBuf.baseAddress!
                    var vDx0 = SIMD2<Double>.zero, vDy0 = SIMD2<Double>.zero
                    var vDxx0 = SIMD2<Double>.zero, vDyy0 = SIMD2<Double>.zero, vDxy0 = SIMD2<Double>.zero
                    var vDx1 = SIMD2<Double>.zero, vDy1 = SIMD2<Double>.zero
                    var vDxx1 = SIMD2<Double>.zero, vDyy1 = SIMD2<Double>.zero, vDxy1 = SIMD2<Double>.zero
                    var sDx = 0.0, sDy = 0.0, sDxx = 0.0, sDyy = 0.0, sDxy = 0.0
                    if unitDet {
                        for y in firstRow...lastRow {
                            let sRow = sDet + (y &* baseColumns &+ firstCol)
                            let tRow = tDet + (Int(rowDet[y]) &+ d0)
                            var k = 0
                            while k &+ 4 <= span {
                                let sx0 = UnsafeRawPointer(sRow + k).loadUnaligned(as: SIMD2<Double>.self)
                                let ty0 = UnsafeRawPointer(tRow + k).loadUnaligned(as: SIMD2<Double>.self)
                                let sx1 = UnsafeRawPointer(sRow + k + 2).loadUnaligned(as: SIMD2<Double>.self)
                                let ty1 = UnsafeRawPointer(tRow + k + 2).loadUnaligned(as: SIMD2<Double>.self)
                                vDx0 += sx0; vDy0 += ty0; vDxx0 += sx0 * sx0; vDyy0 += ty0 * ty0; vDxy0 += sx0 * ty0
                                vDx1 += sx1; vDy1 += ty1; vDxx1 += sx1 * sx1; vDyy1 += ty1 * ty1; vDxy1 += sx1 * ty1
                                k &+= 4
                            }
                            while k &+ 2 <= span {
                                let sx0 = UnsafeRawPointer(sRow + k).loadUnaligned(as: SIMD2<Double>.self)
                                let ty0 = UnsafeRawPointer(tRow + k).loadUnaligned(as: SIMD2<Double>.self)
                                vDx0 += sx0; vDy0 += ty0; vDxx0 += sx0 * sx0; vDyy0 += ty0 * ty0; vDxy0 += sx0 * ty0
                                k &+= 2
                            }
                            while k < span {
                                let sx = sRow[k], ty = tRow[k]
                                sDx += sx; sDy += ty; sDxx += sx * sx; sDyy += ty * ty; sDxy += sx * ty
                                k &+= 1
                            }
                        }
                    } else {
                        let cdRow = colDet + firstCol
                        for y in firstRow...lastRow {
                            let sRow = sDet + (y &* baseColumns &+ firstCol)
                            let tRow = tDet + Int(rowDet[y])
                            var k = 0
                            while k &+ 4 <= span {
                                let sx0 = UnsafeRawPointer(sRow + k).loadUnaligned(as: SIMD2<Double>.self)
                                let ty0 = SIMD2<Double>(tRow[Int(cdRow[k])], tRow[Int(cdRow[k &+ 1])])
                                let sx1 = UnsafeRawPointer(sRow + k + 2).loadUnaligned(as: SIMD2<Double>.self)
                                let ty1 = SIMD2<Double>(tRow[Int(cdRow[k &+ 2])], tRow[Int(cdRow[k &+ 3])])
                                vDx0 += sx0; vDy0 += ty0; vDxx0 += sx0 * sx0; vDyy0 += ty0 * ty0; vDxy0 += sx0 * ty0
                                vDx1 += sx1; vDy1 += ty1; vDxx1 += sx1 * sx1; vDyy1 += ty1 * ty1; vDxy1 += sx1 * ty1
                                k &+= 4
                            }
                            while k &+ 2 <= span {
                                let sx0 = UnsafeRawPointer(sRow + k).loadUnaligned(as: SIMD2<Double>.self)
                                let ty0 = SIMD2<Double>(tRow[Int(cdRow[k])], tRow[Int(cdRow[k &+ 1])])
                                vDx0 += sx0; vDy0 += ty0; vDxx0 += sx0 * sx0; vDyy0 += ty0 * ty0; vDxy0 += sx0 * ty0
                                k &+= 2
                            }
                            while k < span {
                                let sx = sRow[k], ty = tRow[Int(cdRow[k])]
                                sDx += sx; sDy += ty; sDxx += sx * sx; sDyy += ty * ty; sDxy += sx * ty
                                k &+= 1
                            }
                        }
                    }
                    let tDx = vDx0 + vDx1, tDy = vDy0 + vDy1
                    let tDxx = vDxx0 + vDxx1, tDyy = vDyy0 + vDyy1, tDxy = vDxy0 + vDxy1
                    detail.x = tDx.x + tDx.y + sDx
                    detail.y = tDy.x + tDy.y + sDy
                    detail.xx = tDxx.x + tDxx.y + sDxx
                    detail.yy = tDyy.x + tDyy.y + sDyy
                    detail.xy = tDxy.x + tDxy.y + sDxy
                }
            }
            detailCorrelation = correlation(detail)
            guard detailCorrelation >= tuning.detailCorrelation else { return nil }

            map.log.withUnsafeBufferPointer { logBuf in
                let mLog = logBuf.baseAddress!
                var idx0 = -1, idx1 = -1
                let span4 = span & ~3
                for y in firstRow...lastRow {
                    let loRow = Int(rLow[y]), hiRow = Int(rHigh[y])
                    let rowPtr0: UnsafePointer<Float>
                    let rowPtr1: UnsafePointer<Float>
                    if directUnit {
                        rowPtr0 = mLog + (loRow &* mapWidth &+ unitBase)
                        rowPtr1 = mLog + (hiRow &* mapWidth &+ unitBase)
                    } else {
                        if loRow == idx1 {
                            swap(&rowBuf0, &rowBuf1); swap(&idx0, &idx1)
                        } else if loRow != idx0 {
                            fillRow(mLog, mapWidth, loRow, cLow, cHigh, cW, span, unitCol, unitBase, unitW, clean: true, into: rowBuf0)
                            idx0 = loRow
                        }
                        if hiRow != loRow && hiRow != idx1 {
                            fillRow(mLog, mapWidth, hiRow, cLow, cHigh, cW, span, unitCol, unitBase, unitW, clean: true, into: rowBuf1)
                            idx1 = hiRow
                        }
                        rowPtr0 = UnsafePointer(rowBuf0)
                        rowPtr1 = UnsafePointer(rowBuf1)
                    }
                    let bDst = bPtr + ((y &- firstRow) &* span)
                    if hiRow == loRow {
                        bDst.update(from: rowPtr0, count: span)
                    } else {
                        let wy = rW[y]
                        let vWy = SIMD4<Float>(repeating: wy)
                        var k = 0
                        while k &+ 8 <= span {
                            let t0 = UnsafeRawPointer(rowPtr0 + k).loadUnaligned(as: SIMD4<Float>.self)
                            let b0 = UnsafeRawPointer(rowPtr1 + k).loadUnaligned(as: SIMD4<Float>.self)
                            let t1 = UnsafeRawPointer(rowPtr0 + k + 4).loadUnaligned(as: SIMD4<Float>.self)
                            let b1 = UnsafeRawPointer(rowPtr1 + k + 4).loadUnaligned(as: SIMD4<Float>.self)
                            UnsafeMutableRawPointer(bDst + k).storeBytes(of: t0 + vWy * (b0 - t0), as: SIMD4<Float>.self)
                            UnsafeMutableRawPointer(bDst + k + 4).storeBytes(of: t1 + vWy * (b1 - t1), as: SIMD4<Float>.self)
                            k &+= 8
                        }
                        while k < span4 {
                            let t0 = UnsafeRawPointer(rowPtr0 + k).loadUnaligned(as: SIMD4<Float>.self)
                            let b0 = UnsafeRawPointer(rowPtr1 + k).loadUnaligned(as: SIMD4<Float>.self)
                            UnsafeMutableRawPointer(bDst + k).storeBytes(of: t0 + vWy * (b0 - t0), as: SIMD4<Float>.self)
                            k &+= 4
                        }
                        while k < span {
                            let top = rowPtr0[k]
                            bDst[k] = top + wy * (rowPtr1[k] - top)
                            k &+= 1
                        }
                    }
                }
            }
        } else {
            // hasInvalid path: compute detail correlation FIRST without touching map.log on !mapDirty rows,
            // so detail failures skip all fillRow/vertical-lerp work on clean map rows!
            let fMask = base.rowInvalidMask
            let mMask = map.rowInvalidMask
            var mapDirtyMask: UInt64 = 0
            base.log.withUnsafeBufferPointer { bLogBuf in
                source.logDetail.withUnsafeBufferPointer { sDetBuf in
                    target.logDetail.withUnsafeBufferPointer { tDetBuf in
                        map.log.withUnsafeBufferPointer { logBuf in
                            let bLog = bLogBuf.baseAddress!
                            let sDet = sDetBuf.baseAddress!, tDet = tDetBuf.baseAddress!, mLog = logBuf.baseAddress!
                            var idx0 = -1, idx1 = -1
                            var vDx0 = SIMD2<Double>.zero, vDy0 = SIMD2<Double>.zero
                            var vDxx0 = SIMD2<Double>.zero, vDyy0 = SIMD2<Double>.zero, vDxy0 = SIMD2<Double>.zero
                            var vDx1 = SIMD2<Double>.zero, vDy1 = SIMD2<Double>.zero
                            var vDxx1 = SIMD2<Double>.zero, vDyy1 = SIMD2<Double>.zero, vDxy1 = SIMD2<Double>.zero
                            var sDx = 0.0, sDy = 0.0, sDxx = 0.0, sDyy = 0.0, sDxy = 0.0
                            let cdRow = colDet + firstCol
                            for y in firstRow...lastRow {
                                let loRow = Int(rLow[y]), hiRow = Int(rHigh[y])
                                let fromDirty = (fMask & (UInt64(1) &<< UInt64(y))) != 0
                                let mapDirty = (mMask & ((UInt64(1) &<< UInt64(loRow)) | (UInt64(1) &<< UInt64(hiRow)))) != 0
                                let sRow = sDet + (y &* baseColumns &+ firstCol)
                                let dr = Int(rowDet[y])
                                if !fromDirty && !mapDirty {
                                    if firstCol < uMin { uMin = firstCol }
                                    if lastCol > uMax { uMax = lastCol }
                                    if y < vMin { vMin = y }
                                    if y > vMax { vMax = y }
                                    if unitDet {
                                        let tRow = tDet + (dr &+ d0)
                                        var k = 0
                                        while k &+ 4 <= span {
                                            let sx0 = UnsafeRawPointer(sRow + k).loadUnaligned(as: SIMD2<Double>.self)
                                            let ty0 = UnsafeRawPointer(tRow + k).loadUnaligned(as: SIMD2<Double>.self)
                                            let sx1 = UnsafeRawPointer(sRow + k + 2).loadUnaligned(as: SIMD2<Double>.self)
                                            let ty1 = UnsafeRawPointer(tRow + k + 2).loadUnaligned(as: SIMD2<Double>.self)
                                            vDx0 += sx0; vDy0 += ty0; vDxx0 += sx0 * sx0; vDyy0 += ty0 * ty0; vDxy0 += sx0 * ty0
                                            vDx1 += sx1; vDy1 += ty1; vDxx1 += sx1 * sx1; vDyy1 += ty1 * ty1; vDxy1 += sx1 * ty1
                                            k &+= 4
                                        }
                                        while k &+ 2 <= span {
                                            let sx0 = UnsafeRawPointer(sRow + k).loadUnaligned(as: SIMD2<Double>.self)
                                            let ty0 = UnsafeRawPointer(tRow + k).loadUnaligned(as: SIMD2<Double>.self)
                                            vDx0 += sx0; vDy0 += ty0; vDxx0 += sx0 * sx0; vDyy0 += ty0 * ty0; vDxy0 += sx0 * ty0
                                            k &+= 2
                                        }
                                        while k < span {
                                            let sx = sRow[k], ty = tRow[k]
                                            sDx += sx; sDy += ty; sDxx += sx * sx; sDyy += ty * ty; sDxy += sx * ty
                                            k &+= 1
                                        }
                                    } else {
                                        let tRow = tDet + dr
                                        var k = 0
                                        while k &+ 4 <= span {
                                            let sx0 = UnsafeRawPointer(sRow + k).loadUnaligned(as: SIMD2<Double>.self)
                                            let ty0 = SIMD2<Double>(tRow[Int(cdRow[k])], tRow[Int(cdRow[k &+ 1])])
                                            let sx1 = UnsafeRawPointer(sRow + k + 2).loadUnaligned(as: SIMD2<Double>.self)
                                            let ty1 = SIMD2<Double>(tRow[Int(cdRow[k &+ 2])], tRow[Int(cdRow[k &+ 3])])
                                            vDx0 += sx0; vDy0 += ty0; vDxx0 += sx0 * sx0; vDyy0 += ty0 * ty0; vDxy0 += sx0 * ty0
                                            vDx1 += sx1; vDy1 += ty1; vDxx1 += sx1 * sx1; vDyy1 += ty1 * ty1; vDxy1 += sx1 * ty1
                                            k &+= 4
                                        }
                                        while k &+ 2 <= span {
                                            let sx0 = UnsafeRawPointer(sRow + k).loadUnaligned(as: SIMD2<Double>.self)
                                            let ty0 = SIMD2<Double>(tRow[Int(cdRow[k])], tRow[Int(cdRow[k &+ 1])])
                                            vDx0 += sx0; vDy0 += ty0; vDxx0 += sx0 * sx0; vDyy0 += ty0 * ty0; vDxy0 += sx0 * ty0
                                            k &+= 2
                                        }
                                        while k < span {
                                            let sx = sRow[k], ty = tRow[Int(cdRow[k])]
                                            sDx += sx; sDy += ty; sDxx += sx * sx; sDyy += ty * ty; sDxy += sx * ty
                                            k &+= 1
                                        }
                                    }
                                    cellCount &+= span
                                } else if !mapDirty {
                                    dirtyRowMask |= (UInt64(1) &<< UInt64(y))
                                    let aRow = bLog + (y &* baseColumns &+ firstCol)
                                    let tRow = tDet + dr
                                    for k in 0..<span {
                                        if aRow[k].isFinite {
                                            let x = firstCol &+ k
                                            if x < uMin { uMin = x }; if x > uMax { uMax = x }
                                            if y < vMin { vMin = y }; if y > vMax { vMax = y }
                                            let sx = sRow[k], ty = tRow[Int(cdRow[k])]
                                            sDx += sx; sDy += ty; sDxx += sx * sx; sDyy += ty * ty; sDxy += sx * ty
                                            cellCount &+= 1
                                        }
                                    }
                                } else {
                                    let yBit = UInt64(1) &<< UInt64(y)
                                    dirtyRowMask |= yBit
                                    mapDirtyMask |= yBit
                                    let rowPtr0: UnsafePointer<Float>
                                    let rowPtr1: UnsafePointer<Float>
                                    if directUnit {
                                        rowPtr0 = mLog + (loRow &* mapWidth &+ unitBase)
                                        rowPtr1 = mLog + (hiRow &* mapWidth &+ unitBase)
                                    } else {
                                        if loRow == idx1 {
                                            swap(&rowBuf0, &rowBuf1); swap(&idx0, &idx1)
                                        } else if loRow != idx0 {
                                            let loClean = (mMask & (UInt64(1) &<< UInt64(loRow))) == 0
                                            fillRow(mLog, mapWidth, loRow, cLow, cHigh, cW, span, unitCol, unitBase, unitW, clean: loClean, into: rowBuf0)
                                            idx0 = loRow
                                        }
                                        if hiRow != loRow && hiRow != idx1 {
                                            let hiClean = (mMask & (UInt64(1) &<< UInt64(hiRow))) == 0
                                            fillRow(mLog, mapWidth, hiRow, cLow, cHigh, cW, span, unitCol, unitBase, unitW, clean: hiClean, into: rowBuf1)
                                            idx1 = hiRow
                                        }
                                        rowPtr0 = UnsafePointer(rowBuf0)
                                        rowPtr1 = UnsafePointer(rowBuf1)
                                    }
                                    let bDst = bPtr + ((y &- firstRow) &* span)
                                    let aRow = bLog + (y &* baseColumns &+ firstCol)
                                    let tRow = tDet + dr
                                    let wy = rW[y]
                                    let sameRow = hiRow == loRow
                                    for k in 0..<span {
                                        let av = aRow[k]
                                        if av.isFinite {
                                            let bv = sameRow ? rowPtr0[k] : (rowPtr0[k] + wy * (rowPtr1[k] - rowPtr0[k]))
                                            if bv.isFinite {
                                                bDst[k] = bv
                                                let x = firstCol &+ k
                                                if x < uMin { uMin = x }; if x > uMax { uMax = x }
                                                if y < vMin { vMin = y }; if y > vMax { vMax = y }
                                                let sx = sRow[k], ty = tRow[Int(cdRow[k])]
                                                sDx += sx; sDy += ty; sDxx += sx * sx; sDyy += ty * ty; sDxy += sx * ty
                                                cellCount &+= 1
                                                continue
                                            }
                                        }
                                        bDst[k] = .nan
                                    }
                                }
                            }
                            let tDx = vDx0 + vDx1, tDy = vDy0 + vDy1
                            let tDxx = vDxx0 + vDxx1, tDyy = vDyy0 + vDyy1, tDxy = vDxy0 + vDxy1
                            detail.n = Double(cellCount)
                            detail.x = tDx.x + tDx.y + sDx
                            detail.y = tDy.x + tDy.y + sDy
                            detail.xx = tDxx.x + tDxx.y + sDxx
                            detail.yy = tDyy.x + tDyy.y + sDyy
                            detail.xy = tDxy.x + tDxy.y + sDxy
                        }
                    }
                }
            }
            guard cellCount >= minCells else { return nil }
            detailCorrelation = correlation(detail)
            guard detailCorrelation >= tuning.detailCorrelation else { return nil }

            // Detail passed: fill bPtr for all !mapDirty rows using clean SIMD fillRow + 8-wide vertical lerp.
            base.log.withUnsafeBufferPointer { bLogBuf in
                map.log.withUnsafeBufferPointer { logBuf in
                    let bLog = bLogBuf.baseAddress!, mLog = logBuf.baseAddress!
                    var idx0 = -1, idx1 = -1
                    let span4 = span & ~3
                    let nan4 = SIMD4<Float>(repeating: .nan)
                    for y in firstRow...lastRow {
                        let yBit = UInt64(1) &<< UInt64(y)
                        if (mapDirtyMask & yBit) != 0 { continue }
                        let loRow = Int(rLow[y]), hiRow = Int(rHigh[y])
                        let rowPtr0: UnsafePointer<Float>
                        let rowPtr1: UnsafePointer<Float>
                        if directUnit {
                            rowPtr0 = mLog + (loRow &* mapWidth &+ unitBase)
                            rowPtr1 = mLog + (hiRow &* mapWidth &+ unitBase)
                        } else {
                            if loRow == idx1 {
                                swap(&rowBuf0, &rowBuf1); swap(&idx0, &idx1)
                            } else if loRow != idx0 {
                                fillRow(mLog, mapWidth, loRow, cLow, cHigh, cW, span, unitCol, unitBase, unitW, clean: true, into: rowBuf0)
                                idx0 = loRow
                            }
                            if hiRow != loRow && hiRow != idx1 {
                                fillRow(mLog, mapWidth, hiRow, cLow, cHigh, cW, span, unitCol, unitBase, unitW, clean: true, into: rowBuf1)
                                idx1 = hiRow
                            }
                            rowPtr0 = UnsafePointer(rowBuf0)
                            rowPtr1 = UnsafePointer(rowBuf1)
                        }
                        let bDst = bPtr + ((y &- firstRow) &* span)
                        let fromDirty = (dirtyRowMask & yBit) != 0
                        if !fromDirty {
                            if hiRow == loRow {
                                bDst.update(from: rowPtr0, count: span)
                            } else {
                                let wy = rW[y]
                                let vWy = SIMD4<Float>(repeating: wy)
                                var k = 0
                                while k &+ 8 <= span {
                                    let t0 = UnsafeRawPointer(rowPtr0 + k).loadUnaligned(as: SIMD4<Float>.self)
                                    let b0 = UnsafeRawPointer(rowPtr1 + k).loadUnaligned(as: SIMD4<Float>.self)
                                    let t1 = UnsafeRawPointer(rowPtr0 + k + 4).loadUnaligned(as: SIMD4<Float>.self)
                                    let b1 = UnsafeRawPointer(rowPtr1 + k + 4).loadUnaligned(as: SIMD4<Float>.self)
                                    UnsafeMutableRawPointer(bDst + k).storeBytes(of: t0 + vWy * (b0 - t0), as: SIMD4<Float>.self)
                                    UnsafeMutableRawPointer(bDst + k + 4).storeBytes(of: t1 + vWy * (b1 - t1), as: SIMD4<Float>.self)
                                    k &+= 8
                                }
                                while k < span4 {
                                    let t0 = UnsafeRawPointer(rowPtr0 + k).loadUnaligned(as: SIMD4<Float>.self)
                                    let b0 = UnsafeRawPointer(rowPtr1 + k).loadUnaligned(as: SIMD4<Float>.self)
                                    UnsafeMutableRawPointer(bDst + k).storeBytes(of: t0 + vWy * (b0 - t0), as: SIMD4<Float>.self)
                                    k &+= 4
                                }
                                while k < span {
                                    let top = rowPtr0[k]
                                    bDst[k] = top + wy * (rowPtr1[k] - top)
                                    k &+= 1
                                }
                            }
                        } else {
                            let aRow = bLog + (y &* baseColumns &+ firstCol)
                            if hiRow == loRow {
                                var k = 0
                                while k < span4 {
                                    let va = UnsafeRawPointer(aRow + k).loadUnaligned(as: SIMD4<Float>.self)
                                    let vb = UnsafeRawPointer(rowPtr0 + k).loadUnaligned(as: SIMD4<Float>.self)
                                    UnsafeMutableRawPointer(bDst + k).storeBytes(of: vb.replacing(with: nan4, where: va .!= va), as: SIMD4<Float>.self)
                                    k &+= 4
                                }
                                while k < span {
                                    bDst[k] = aRow[k].isFinite ? rowPtr0[k] : .nan
                                    k &+= 1
                                }
                            } else {
                                let wy = rW[y]
                                let vWy = SIMD4<Float>(repeating: wy)
                                var k = 0
                                while k < span4 {
                                    let va = UnsafeRawPointer(aRow + k).loadUnaligned(as: SIMD4<Float>.self)
                                    let t0 = UnsafeRawPointer(rowPtr0 + k).loadUnaligned(as: SIMD4<Float>.self)
                                    let b0 = UnsafeRawPointer(rowPtr1 + k).loadUnaligned(as: SIMD4<Float>.self)
                                    let vb = t0 + vWy * (b0 - t0)
                                    UnsafeMutableRawPointer(bDst + k).storeBytes(of: vb.replacing(with: nan4, where: va .!= va), as: SIMD4<Float>.self)
                                    k &+= 4
                                }
                                while k < span {
                                    let top = rowPtr0[k]
                                    bDst[k] = aRow[k].isFinite ? (top + wy * (rowPtr1[k] - top)) : .nan
                                    k &+= 1
                                }
                            }
                        }
                    }
                }
            }
        }

        let uSpan = uMax &- uMin &+ 1, vSpan = vMax &- vMin &+ 1
        let columns = max(1, Int((Float(uSpan) / Float(tuning.blockSide)).rounded()))
        let rows = max(1, Int((Float(vSpan) / Float(tuning.blockSide)).rounded()))
        let blockCount = columns &* rows
        guard blockCount <= 256 else { return nil }

        // Rectangular block ranges matching (x - uMin) * columns / uSpan and (y - vMin) * rows / vSpan identically.
        for bx in 0..<columns { colStart[bx] = Int32(uMax &+ 1); colEnd[bx] = Int32(uMin) }
        for x in uMin...uMax {
            let bx = ((x &- uMin) &* columns) / uSpan
            if Int32(x) < colStart[bx] { colStart[bx] = Int32(x) }
            colEnd[bx] = Int32(x &+ 1)
        }
        for by in 0..<rows { rowStart[by] = Int32(vMax &+ 1); rowEnd[by] = Int32(vMin) }
        for y in vMin...vMax {
            let by = ((y &- vMin) &* rows) / vSpan
            if Int32(y) < rowStart[by] { rowStart[by] = Int32(y) }
            rowEnd[by] = Int32(y &+ 1)
        }

        var structuredCount = 0
        var region: Float = 0
        var agreeing = 0
        var matchedCount = 0
        var finalSums = (n: 0.0, x: 0.0, y: 0.0, xx: 0.0, yy: 0.0, xy: 0.0)
        var haveFinalSums = false

        let okBlocks: Bool = base.log.withUnsafeBufferPointer { bLogBuf in
            source.structured.withUnsafeBufferPointer { sStructBuf in
                let bLog = bLogBuf.baseAddress!
                let sStruct = sStructBuf.baseAddress!
                var index = 0
                for by in 0..<rows {
                    let ry0 = Int(rowStart[by]), ry1 = Int(rowEnd[by])
                    let rh = ry1 &- ry0
                    for bx in 0..<columns {
                        let rx0 = Int(colStart[bx]), rx1 = Int(colEnd[bx])
                        let rw = rx1 &- rx0
                        let maxBLen = rw &* rh
                        if rw <= 0 || rh <= 0 || maxBLen < tuning.blockCells {
                            blocks[index] = VerifyBlock(shift: 0, correlation: 0, flags: 0, pad: 0)
                            index &+= 1
                            continue
                        }
                        var sx = 0.0, sy = 0.0, sxx = 0.0, syy = 0.0, sxy = 0.0
                        var rSx = SIMD4<Float>.zero, rSy = SIMD4<Float>.zero
                        var rSxx = SIMD4<Float>.zero, rSyy = SIMD4<Float>.zero, rSxy = SIMD4<Float>.zero
                        var sA: Float = 0, sB: Float = 0, sAA: Float = 0, sBB: Float = 0, sAB: Float = 0
                        var vDet = SIMD4<UInt8>.zero
                        var detailed = 0
                        var n = 0
                        for y in ry0..<ry1 {
                            let aRow = bLog + (y &* baseColumns &+ rx0)
                            let bRow = bPtr + ((y &- firstRow) &* span &+ (rx0 &- firstCol))
                            let stRow = sStruct + (y &* baseColumns &+ rx0)
                            if (dirtyRowMask & (UInt64(1) &<< UInt64(y))) == 0 {
                                var k = 0
                                while k &+ 4 <= rw {
                                    let va = UnsafeRawPointer(aRow + k).loadUnaligned(as: SIMD4<Float>.self)
                                    let vb = UnsafeRawPointer(bRow + k).loadUnaligned(as: SIMD4<Float>.self)
                                    UnsafeMutableRawPointer(shiftScratch + n).storeBytes(of: vb - va, as: SIMD4<Float>.self)
                                    rSx += va; rSy += vb; rSxx += va * va; rSyy += vb * vb; rSxy += va * vb
                                    vDet &+= UnsafeRawPointer(stRow + k).loadUnaligned(as: SIMD4<UInt8>.self)
                                    k &+= 4; n &+= 4
                                }
                                while k < rw {
                                    let av = aRow[k], bv = bRow[k]
                                    shiftScratch[n] = bv - av
                                    sA += av; sB += bv; sAA += av * av; sBB += bv * bv; sAB += av * bv
                                    detailed &+= stRow[k] ? 1 : 0
                                    k &+= 1; n &+= 1
                                }
                            } else {
                                for k in 0..<rw {
                                    let bv = bRow[k]
                                    if bv.isNaN { continue }
                                    let av = aRow[k]
                                    let da = Double(av), db = Double(bv)
                                    sx += da; sy += db; sxx += da * da; syy += db * db; sxy += da * db
                                    detailed &+= stRow[k] ? 1 : 0
                                    shiftScratch[n] = bv - av
                                    n &+= 1
                                }
                            }
                        }
                        guard n >= tuning.blockCells else {
                            blocks[index] = VerifyBlock(shift: 0, correlation: 0, flags: 0, pad: 0)
                            index &+= 1
                            continue
                        }
                        sx += Double(rSx.sum() + sA); sy += Double(rSy.sum() + sB)
                        sxx += Double(rSxx.sum() + sAA); syy += Double(rSyy.sum() + sBB); sxy += Double(rSxy.sum() + sAB)
                        detailed &+= Int(vDet[0]) &+ Int(vDet[1]) &+ Int(vDet[2]) &+ Int(vDet[3])
                        let dn = Double(n)
                        let spread = Float(max(min(sxx - sx * sx / dn, syy - sy * sy / dn), 0) / dn).squareRoot()
                        let isStructured = Float(detailed) >= tuning.structuredShare * Float(n) && spread >= tuning.blockSpread
                        if isStructured {
                            let sums = (n: dn, x: sx, y: sy, xx: sxx, yy: syy, xy: sxy)
                            let shift = medianPingPong(shiftScratch, wmVals, count: n)
                            blocks[index] = VerifyBlock(shift: shift, correlation: correlation(sums), flags: 3, pad: 0)
                            structShifts[structuredCount] = shift
                            structuredCount &+= 1
                        } else {
                            blocks[index] = VerifyBlock(shift: .nan, correlation: 0, flags: 1, pad: 0)
                        }
                        index &+= 1
                    }
                }
                guard structuredCount >= tuning.agreeingBlocks else { return false }

                region = medianPingPong(structShifts, wmVals, count: structuredCount)
                let minAgreeShare = tuning.agreeingShare * Float(structuredCount)
                var computedNonStruct = false

                for pass in 0..<2 {
                    agreeing = 0
                    for idx in 0..<blockCount {
                        let block = blocks[idx]
                        if (block.flags & 2) != 0 && block.correlation >= parameters.minimumCorrelation && abs(block.shift - region) <= tuning.blockShift {
                            agreeing &+= 1
                        }
                    }
                    guard agreeing >= tuning.agreeingBlocks, Float(agreeing) >= minAgreeShare else { return false }
                    if pass == 1, let best = bestSoFar, agreeing < best.agreeingBlocks { return false }

                    // Lazily compute shifts for non-structured valid blocks only once agreeing gate passes.
                    if !computedNonStruct {
                        computedNonStruct = true
                        var bIdx = 0
                        for by in 0..<rows {
                            let ry0 = Int(rowStart[by]), ry1 = Int(rowEnd[by])
                            for bx in 0..<columns {
                                if blocks[bIdx].flags == 1 {
                                    let rx0 = Int(colStart[bx]), rx1 = Int(colEnd[bx])
                                    let rw = rx1 &- rx0
                                    var bn = 0
                                    for y in ry0..<ry1 {
                                        let aRow = bLog + (y &* baseColumns &+ rx0)
                                        let bRow = bPtr + ((y &- firstRow) &* span &+ (rx0 &- firstCol))
                                        if (dirtyRowMask & (UInt64(1) &<< UInt64(y))) == 0 {
                                            var k = 0
                                            while k &+ 4 <= rw {
                                                let va = UnsafeRawPointer(aRow + k).loadUnaligned(as: SIMD4<Float>.self)
                                                let vb = UnsafeRawPointer(bRow + k).loadUnaligned(as: SIMD4<Float>.self)
                                                UnsafeMutableRawPointer(shiftScratch + bn).storeBytes(of: vb - va, as: SIMD4<Float>.self)
                                                k &+= 4; bn &+= 4
                                            }
                                            while k < rw {
                                                shiftScratch[bn] = bRow[k] - aRow[k]
                                                k &+= 1; bn &+= 1
                                            }
                                        } else {
                                            for k in 0..<rw {
                                                let bv = bRow[k]
                                                if bv.isNaN { continue }
                                                shiftScratch[bn] = bv - aRow[k]
                                                bn &+= 1
                                            }
                                        }
                                    }
                                    blocks[bIdx].shift = medianPingPong(shiftScratch, wmVals, count: bn)
                                }
                                bIdx &+= 1
                            }
                        }
                    }

                    matchedCount = 0
                    var allUniformWeights = true
                    var fsX = 0.0, fsY = 0.0, fsXX = 0.0, fsYY = 0.0, fsXY = 0.0
                    var idx = 0
                    for by in 0..<rows {
                        let ry0 = Int(rowStart[by]), ry1 = Int(rowEnd[by])
                        for bx in 0..<columns {
                            let block = blocks[idx]
                            idx &+= 1
                            guard (block.flags & 1) != 0, abs(block.shift - region) <= tuning.blockShift else { continue }
                            let isStruct = (block.flags & 2) != 0
                            let agrees = isStruct && block.correlation >= parameters.minimumCorrelation
                            if !agrees && isStruct { continue }
                            let w: Float = agrees ? 1 : 0.5
                            if !agrees { allUniformWeights = false }
                            let rx0 = Int(colStart[bx]), rx1 = Int(colEnd[bx])
                            if pass == 0 {
                                for y in ry0..<ry1 {
                                    let aRow = bLog + (y &* baseColumns)
                                    let bRow = bPtr + ((y &- firstRow) &* span &- firstCol)
                                    let yPack = Int32(y &<< 8)
                                    for x in rx0..<rx1 {
                                        let diff = bRow[x] - aRow[x]
                                        if abs(diff - region) <= tuning.cellShift {
                                            matchedXY[matchedCount] = yPack | Int32(x)
                                            if needDetails { matchedW[matchedCount] = w }
                                            wmVals[matchedCount] = diff
                                            wmWts[matchedCount] = w
                                            matchedCount &+= 1
                                        }
                                    }
                                }
                            } else {
                                for y in ry0..<ry1 {
                                    let aRow = bLog + (y &* baseColumns)
                                    let bRow = bPtr + ((y &- firstRow) &* span &- firstCol)
                                    let yPack = Int32(y &<< 8)
                                    for x in rx0..<rx1 {
                                        let av = aRow[x], bv = bRow[x]
                                        if abs((bv - av) - region) <= tuning.cellShift {
                                            matchedXY[matchedCount] = yPack | Int32(x)
                                            if needDetails { matchedW[matchedCount] = w }
                                            let da = Double(av), db = Double(bv)
                                            fsX += da; fsY += db; fsXX += da * da; fsYY += db * db; fsXY += da * db
                                            matchedCount &+= 1
                                        }
                                    }
                                }
                            }
                        }
                    }
                    if pass == 0 {
                        let wtB = needDetails ? detailTail.bindMemory(to: Float.self, capacity: 4096) : matchedW
                        let nextRegion = weightedMedianPingPong(wmVals, wmWts, shiftScratch, wtB, count: matchedCount, uniformWeights: allUniformWeights)
                        if nextRegion == region { break }
                        region = nextRegion
                    } else {
                        finalSums = (Double(matchedCount), fsX, fsY, fsXX, fsYY, fsXY)
                        haveFinalSums = true
                    }
                }
                if let best = bestSoFar, agreeing < best.agreeingBlocks { return false }
                if !haveFinalSums {
                    var fsX = 0.0, fsY = 0.0, fsXX = 0.0, fsYY = 0.0, fsXY = 0.0
                    for m in 0..<matchedCount {
                        let xy = Int(matchedXY[m])
                        let x = xy & 0xFF, y = xy &>> 8
                        let da = Double(bLog[y &* baseColumns &+ x])
                        let db = Double(bPtr[(y &- firstRow) &* span &+ (x &- firstCol)])
                        fsX += da; fsY += db; fsXX += da * da; fsYY += db * db; fsXY += da * db
                    }
                    finalSums = (Double(matchedCount), fsX, fsY, fsXX, fsYY, fsXY)
                }
                return true
            }
        }
        guard okBlocks else { return nil }

        let matchCorrelation = correlation(finalSums)
        if let best = bestSoFar, agreeing == best.agreeingBlocks, matchCorrelation <= best.correlation { return nil }

        let invTW = 4 / Float(target.width), invTH = 4 / Float(target.height)
        for x in firstCol...lastCol { colTile[x] = Int32(min(3, Int(columnQ[x] * invTW))) }
        for y in firstRow...lastRow { rowTile[y] = Int32(4 &* min(3, Int(rowQ[y] * invTH))) }

        var chromaTiles: UInt16 = 0
        var chromaCount = 0
        var totalChromaWeight: Double = 0
        var fallbackLogs = false

        if !needDetails {
            let hasChroma: Bool = base.rgb.withUnsafeBufferPointer { bRgbBuf in
                map.rgb.withUnsafeBufferPointer { mRgbBuf in
                    let bRgb = bRgbBuf.baseAddress!, mRgb = mRgbBuf.baseAddress!
                    var prevV = -1, r0 = 0, r1 = 0, rTile = 0
                    var wy: Float = 0
                    for m in 0..<matchedCount {
                        let xy = matchedXY[m]
                        let u = Int(xy & 0xFF), v = Int(xy &>> 8)
                        if v != prevV {
                            prevV = v
                            r0 = Int(rLow[v]) &* mapWidth
                            r1 = Int(rHigh[v]) &* mapWidth
                            wy = rW[v]
                            rTile = Int(rowTile[v])
                        }
                        let bit = UInt16(1) &<< UInt16(rTile &+ Int(colTile[u]))
                        if (chromaTiles & bit) != 0 { continue }
                        let cIdx = u &- firstCol
                        let p = bRgb[v &* baseColumns &+ u]
                        guard p.min() > 0, p.max().isFinite else { continue }
                        let q = checksValid
                            ? readRGBSafe(mRgb, x0: Int(cLow[cIdx]), x1: Int(cHigh[cIdx]), wx: cW[cIdx], r0: r0, r1: r1, wy: wy)
                            : readRGBClean(mRgb, width: mapWidth, x0: Int(cLow[cIdx]), x1: Int(cHigh[cIdx]), wx: cW[cIdx], r0: r0, r1: r1, wy: wy)
                        guard q.min() > 0, q.max().isFinite else { continue }
                        chromaTiles |= bit
                        if chromaTiles.nonzeroBitCount >= 2 { return true }
                    }
                    return false
                }
            }
            guard hasChroma else { return nil }
            let sign: Float = earlierIsSource ? 1 : -1
            return Match(alignment: alignment, earlierIsSource: earlierIsSource, overlap: min(overlap, 1),
                         shift: region * sign, correlation: matchCorrelation,
                         structuredBlocks: structuredCount, agreeingBlocks: agreeing,
                         detailCorrelation: detailCorrelation, colour: .zero,
                         cells: [], targetLevel: l)
        }

        let rbVals = detailTail.bindMemory(to: Double.self, capacity: 8192)
        let gmVals = rbVals + 4096
        let rbIdx = UnsafeMutableRawPointer(gmVals + 4096).bindMemory(to: Int32.self, capacity: 8192)
        let gmIdx = rbIdx + 4096

        let colourOpt: SIMD2<Float>? = base.rgb.withUnsafeBufferPointer { bRgbBuf in
            map.rgb.withUnsafeBufferPointer { mRgbBuf in
                let bRgb = bRgbBuf.baseAddress!, mRgb = mRgbBuf.baseAddress!
                var prevV = -1, r0 = 0, r1 = 0, rTile = 0
                var wy: Float = 0
                for m in 0..<matchedCount {
                    let xy = matchedXY[m]
                    let u = Int(xy & 0xFF), v = Int(xy &>> 8)
                    if v != prevV {
                        prevV = v
                        r0 = Int(rLow[v]) &* mapWidth
                        r1 = Int(rHigh[v]) &* mapWidth
                        wy = rW[v]
                        rTile = Int(rowTile[v])
                    }
                    let cIdx = u &- firstCol
                    let p = bRgb[v &* baseColumns &+ u]
                    let q = checksValid
                        ? readRGBSafe(mRgb, x0: Int(cLow[cIdx]), x1: Int(cHigh[cIdx]), wx: cW[cIdx], r0: r0, r1: r1, wy: wy)
                        : readRGBClean(mRgb, width: mapWidth, x0: Int(cLow[cIdx]), x1: Int(cHigh[cIdx]), wx: cW[cIdx], r0: r0, r1: r1, wy: wy)
                    guard p.min() > 0, q.min() > 0, p.max().isFinite, q.max().isFinite else { continue }
                    chromaTiles |= UInt16(1) &<< UInt16(rTile &+ Int(colTile[u]))
                    let rb = (Double(q.x) * Double(p.z)) / (Double(p.x) * Double(q.z))
                    let gm = (Double(q.y) * Double(q.y) * Double(p.x) * Double(p.z))
                        / (Double(p.y) * Double(p.y) * Double(q.x) * Double(q.z))
                    if !rb.isFinite || rb <= 0 || !gm.isFinite || gm <= 0 {
                        fallbackLogs = true
                    }
                    let weight = matchedW[m]
                    rbVals[chromaCount] = rb
                    gmVals[chromaCount] = gm
                    rbIdx[chromaCount] = xy
                    gmIdx[chromaCount] = xy
                    wmWts[chromaCount] = weight
                    totalChromaWeight += Double(weight)
                    chromaCount &+= 1
                }
                guard chromaTiles.nonzeroBitCount >= 2, chromaCount > 0 else { return nil }
                if !fallbackLogs {
                    let half = Float(totalChromaWeight) / 2
                    wmVals.initialize(from: wmWts, count: chromaCount)
                    let xyRB = Int(weightedQuickselectIndex(rbVals, wmWts, rbIdx, count: chromaCount, half: half))
                    let xyGM = Int(weightedQuickselectIndex(gmVals, wmVals, gmIdx, count: chromaCount, half: half))
                    let uRB = xyRB & 0xFF, vRB = xyRB &>> 8, cRB = uRB &- firstCol
                    let pRB = bRgb[vRB &* baseColumns &+ uRB]
                    let qRB = checksValid
                        ? readRGBSafe(mRgb, x0: Int(cLow[cRB]), x1: Int(cHigh[cRB]), wx: cW[cRB],
                                      r0: Int(rLow[vRB]) &* mapWidth, r1: Int(rHigh[vRB]) &* mapWidth, wy: rW[vRB])
                        : readRGBClean(mRgb, width: mapWidth, x0: Int(cLow[cRB]), x1: Int(cHigh[cRB]), wx: cW[cRB],
                                       r0: Int(rLow[vRB]) &* mapWidth, r1: Int(rHigh[vRB]) &* mapWidth, wy: rW[vRB])
                    let dRB = SIMD3(log2(qRB.x), log2(qRB.y), log2(qRB.z)) - SIMD3(log2(pRB.x), log2(pRB.y), log2(pRB.z))
                    let uGM = xyGM & 0xFF, vGM = xyGM &>> 8, cGM = uGM &- firstCol
                    let pGM = bRgb[vGM &* baseColumns &+ uGM]
                    let qGM = checksValid
                        ? readRGBSafe(mRgb, x0: Int(cLow[cGM]), x1: Int(cHigh[cGM]), wx: cW[cGM],
                                      r0: Int(rLow[vGM]) &* mapWidth, r1: Int(rHigh[vGM]) &* mapWidth, wy: rW[vGM])
                        : readRGBClean(mRgb, width: mapWidth, x0: Int(cLow[cGM]), x1: Int(cHigh[cGM]), wx: cW[cGM],
                                       r0: Int(rLow[vGM]) &* mapWidth, r1: Int(rHigh[vGM]) &* mapWidth, wy: rW[vGM])
                    let dGM = SIMD3(log2(qGM.x), log2(qGM.y), log2(qGM.z)) - SIMD3(log2(pGM.x), log2(pGM.y), log2(pGM.z))
                    return SIMD2(dRB.x - dRB.z, dGM.y - (dGM.x + dGM.z) / 2)
                } else {
                    var redBlue: [Float] = [], greenMagenta: [Float] = [], wts: [Float] = []
                    redBlue.reserveCapacity(chromaCount); greenMagenta.reserveCapacity(chromaCount); wts.reserveCapacity(chromaCount)
                    for i in 0..<chromaCount {
                        let xy = Int(rbIdx[i])
                        let u = xy & 0xFF, v = xy &>> 8, cIdx = u &- firstCol
                        let p = bRgb[v &* baseColumns &+ u]
                        let q = checksValid
                            ? readRGBSafe(mRgb, x0: Int(cLow[cIdx]), x1: Int(cHigh[cIdx]), wx: cW[cIdx],
                                          r0: Int(rLow[v]) &* mapWidth, r1: Int(rHigh[v]) &* mapWidth, wy: rW[v])
                            : readRGBClean(mRgb, width: mapWidth, x0: Int(cLow[cIdx]), x1: Int(cHigh[cIdx]), wx: cW[cIdx],
                                           r0: Int(rLow[v]) &* mapWidth, r1: Int(rHigh[v]) &* mapWidth, wy: rW[v])
                        let d = SIMD3(log2(q.x), log2(q.y), log2(q.z)) - SIMD3(log2(p.x), log2(p.y), log2(p.z))
                        redBlue.append(d.x - d.z)
                        greenMagenta.append(d.y - (d.x + d.z) / 2)
                        wts.append(wmWts[i])
                    }
                    return SIMD2(weightedMedian(redBlue, wts), weightedMedian(greenMagenta, wts))
                }
            }
        }
        guard let rawColour = colourOpt else { return nil }
        let sign: Float = earlierIsSource ? 1 : -1
        let colour = rawColour * sign
        var outCells: [(cell: Int, at: SIMD2<Float>, weight: Float)] = []
        outCells.reserveCapacity(matchedCount)
        for m in 0..<matchedCount {
            let xy = Int(matchedXY[m])
            let u = xy & 0xFF, v = xy &>> 8
            outCells.append((v &* baseColumns &+ u, SIMD2(columnQ[u], rowQ[v]), matchedW[m]))
        }
        return Match(alignment: alignment, earlierIsSource: earlierIsSource, overlap: min(overlap, 1),
                     shift: region * sign, correlation: matchCorrelation,
                     structuredBlocks: structuredCount, agreeingBlocks: agreeing,
                     detailCorrelation: detailCorrelation, colour: colour,
                     cells: outCells, targetLevel: l)
    }

    static func verify(_ alignment: Alignment, source: Pyramid, target: Pyramid, earlierIsSource: Bool,
                       parameters: SequenceAims.Parameters, tuning: Tuning,
                       bestSoFar: (agreeingBlocks: Int, correlation: Float)? = nil,
                       scratch: UnsafeMutableRawPointer? = nil,
                       needDetails: Bool = true) -> Match? {
        let overlap = alignment.overlap(source: (source.width, source.height), target: (target.width, target.height))
        guard overlap >= parameters.minimumOverlap else { return nil }
        let l = level(for: alignment.scale, in: target, above: 0)
        let map = target.levels[l], base = source.levels[0]
        let invUnit = 1.0 / Float(1 << l), baseColumns = base.width, baseRows = base.height
        let maxCells = base.cells.count
        let minCells = tuning.blockCells * tuning.agreeingBlocks
        guard maxCells >= minCells else { return nil }

        if (alignment.turns & 1) == 0 && baseColumns <= 64 && baseRows <= 64 && map.height <= 64 {
            let approxCols = max(1, Int((Float(baseColumns) / Float(tuning.blockSide)).rounded()))
            let approxRows = max(1, Int((Float(baseRows) / Float(tuning.blockSide)).rounded()))
            if approxCols &* approxRows <= 256 {
                if let scratch {
                    return verifyFastWithScratch(alignment, source: source, target: target,
                                                 earlierIsSource: earlierIsSource, overlap: overlap, targetLevel: l,
                                                 parameters: parameters, tuning: tuning, bestSoFar: bestSoFar,
                                                 scratch: scratch, needDetails: needDetails)
                }
                return withUnsafeTemporaryAllocation(byteCount: needDetails ? verifyCleanScratchBytes : verifyLiteScratchBytes, alignment: 16) { raw in
                    verifyFastWithScratch(alignment, source: source, target: target,
                                          earlierIsSource: earlierIsSource, overlap: overlap, targetLevel: l,
                                          parameters: parameters, tuning: tuning, bestSoFar: bestSoFar,
                                          scratch: raw.baseAddress!, needDetails: needDetails)
                }
            }
        }

        return withUnsafeTemporaryAllocation(of: Float.self, capacity: baseColumns + baseRows) { qBuf in
            withUnsafeTemporaryAllocation(of: Tap.self, capacity: baseColumns + baseRows) { tapBuf in
                let columnQ = qBuf.baseAddress!, rowQ = columnQ + baseColumns
                let columnTap = tapBuf.baseAddress!, rowTap = columnTap + baseColumns
                let swapped = mapped(alignment, width: source.width, height: source.height, levelScale: base.scale,
                                     columns: baseColumns, rows: baseRows, intoColumns: columnQ, intoRows: rowQ)
                let colCount = swapped ? map.height : map.width
                let rowCount = swapped ? map.width : map.height
                var firstCol = baseColumns, lastCol = -1
                for x in 0..<baseColumns {
                    let tap = Tap(columnQ[x] * invUnit - 0.5, count: colCount)
                    columnTap[x] = tap
                    if tap.valid {
                        if firstCol == baseColumns { firstCol = x }
                        lastCol = x
                    }
                }
                guard firstCol <= lastCol else { return nil }
                var firstRow = baseRows, lastRow = -1
                for y in 0..<baseRows {
                    let tap = Tap(rowQ[y] * invUnit - 0.5, count: rowCount)
                    rowTap[y] = tap
                    if tap.valid {
                        if firstRow == baseRows { firstRow = y }
                        lastRow = y
                    }
                }
                guard firstRow <= lastRow else { return nil }

                return withUnsafeTemporaryAllocation(of: Int.self, capacity: baseColumns + baseRows) { detBuf in
                    let colDet = detBuf.baseAddress!, rowDet = colDet + baseColumns
                    let tw = target.width, th = target.height
                    if swapped {
                        for x in firstCol...lastCol where columnTap[x].valid {
                            colDet[x] = min(max(Int(columnQ[x]), 0), th - 1) &* tw
                        }
                        for y in firstRow...lastRow where rowTap[y].valid {
                            rowDet[y] = min(max(Int(rowQ[y]), 0), tw - 1)
                        }
                    } else {
                        for x in firstCol...lastCol where columnTap[x].valid {
                            colDet[x] = min(max(Int(columnQ[x]), 0), tw - 1)
                        }
                        for y in firstRow...lastRow where rowTap[y].valid {
                            rowDet[y] = min(max(Int(rowQ[y]), 0), th - 1) &* tw
                        }
                    }

                    let span = swapped ? 0 : (lastCol - firstCol + 1)
                    return withUnsafeTemporaryAllocation(of: Int32.self, capacity: maxCells * 3 + span * 2) { cellBuf in
                        withUnsafeTemporaryAllocation(of: Float.self, capacity: maxCells * 2 + span * 3) { valBuf in
                            let cellsPtr = cellBuf.baseAddress!
                            let cellU = cellsPtr + maxCells
                            let cellV = cellU + maxCells
                            let aPtr = valBuf.baseAddress!
                            let bPtr = aPtr + maxCells

                            var cellCount = 0
                            var uMin = Int.max, uMax = Int.min, vMin = Int.max, vMax = Int.min
                            var detail = (n: 0.0, x: 0.0, y: 0.0, xx: 0.0, yy: 0.0, xy: 0.0)
                            let checksValid = map.hasInvalid, mapWidth = map.width

                            source.logDetail.withUnsafeBufferPointer { sDetBuf in
                                target.logDetail.withUnsafeBufferPointer { tDetBuf in
                                    map.log.withUnsafeBufferPointer { logBuf in
                                        let sDet = sDetBuf.baseAddress!, tDet = tDetBuf.baseAddress!, mLog = logBuf.baseAddress!
                                        if !swapped {
                                            let cLow = cellV + maxCells
                                            let cHigh = cLow + span
                                            let cW = bPtr + maxCells
                                            var rowBuf0 = cW + span
                                            var rowBuf1 = rowBuf0 + span
                                            for k in 0..<span {
                                                let t = columnTap[firstCol &+ k]
                                                cLow[k] = Int32(t.low)
                                                cHigh[k] = Int32(t.weight == 0 ? t.low : t.high)
                                                cW[k] = t.weight
                                            }
                                            var unitCol = false, unitBase = 0
                                            var unitW: Float = 0
                                            if span >= 4 {
                                                let b0 = Int(cLow[0]), w0 = cW[0]
                                                if w0 == 0 {
                                                    if b0 &+ span <= mapWidth {
                                                        unitCol = true
                                                        for j in 1..<span where Int(cLow[j]) != b0 &+ j || cW[j] != 0 {
                                                            unitCol = false; break
                                                        }
                                                        if unitCol { unitBase = b0; unitW = 0 }
                                                    }
                                                } else if Int(cHigh[0]) == b0 &+ 1 && b0 &+ span < mapWidth {
                                                    unitCol = true
                                                    for j in 1..<span where Int(cLow[j]) != b0 &+ j || Int(cHigh[j]) != b0 &+ j &+ 1 || abs(cW[j] - w0) > 1e-6 {
                                                        unitCol = false; break
                                                    }
                                                    if unitCol { unitBase = b0; unitW = w0 }
                                                }
                                            }
                                            base.log.withUnsafeBufferPointer { bLogBuf in
                                                let bLog = bLogBuf.baseAddress!
                                                let hasAnyInv = checksValid || base.hasInvalid
                                                var idx0 = -1, idx1 = -1
                                                let fMask = base.rowInvalidMask
                                                let mMask = map.rowInvalidMask
                                                let masksValid = baseRows <= 64 && map.height <= 64
                                                for y in firstRow...lastRow {
                                                    let row = rowTap[y]
                                                    let loRow = row.low, hiRow = row.weight == 0 ? row.low : row.high
                                                    if loRow == idx1 {
                                                        swap(&rowBuf0, &rowBuf1); swap(&idx0, &idx1)
                                                    } else if loRow != idx0 {
                                                        fillRow(mLog, mapWidth, loRow, cLow, cHigh, cW, span, unitCol, unitBase, unitW, into: rowBuf0)
                                                        idx0 = loRow
                                                    }
                                                    if hiRow != loRow && hiRow != idx1 {
                                                        fillRow(mLog, mapWidth, hiRow, cLow, cHigh, cW, span, unitCol, unitBase, unitW, into: rowBuf1)
                                                        idx1 = hiRow
                                                    }
                                                    let baseRow = y &* baseColumns
                                                    let dr = rowDet[y]
                                                    let rowClean = !hasAnyInv || (masksValid
                                                        && ((fMask & (UInt64(1) &<< UInt64(y))) == 0)
                                                        && ((mMask & ((UInt64(1) &<< UInt64(loRow)) | (UInt64(1) &<< UInt64(hiRow)))) == 0))
                                                    if rowClean {
                                                        if firstCol < uMin { uMin = firstCol }
                                                        if lastCol > uMax { uMax = lastCol }
                                                        if y < vMin { vMin = y }
                                                        if y > vMax { vMax = y }
                                                        let bRowPtr = bLog + baseRow + firstCol
                                                        let sRowPtr = sDet + baseRow + firstCol
                                                        let tRowPtr = tDet + dr
                                                        let colDetRow = colDet + firstCol
                                                        let outStart = cellCount
                                                        (aPtr + outStart).update(from: bRowPtr, count: span)
                                                        if hiRow == loRow {
                                                            (bPtr + outStart).update(from: rowBuf0, count: span)
                                                        } else {
                                                            let wy = row.weight
                                                            let vWy = SIMD4<Float>(repeating: wy)
                                                            var k = 0
                                                            let bDst = bPtr + outStart
                                                            while k &+ 4 <= span {
                                                                let t0 = SIMD4<Float>(rowBuf0[k], rowBuf0[k &+ 1], rowBuf0[k &+ 2], rowBuf0[k &+ 3])
                                                                let t1 = SIMD4<Float>(rowBuf1[k], rowBuf1[k &+ 1], rowBuf1[k &+ 2], rowBuf1[k &+ 3])
                                                                let v = t0 + vWy * (t1 - t0)
                                                                bDst[k] = v[0]; bDst[k &+ 1] = v[1]; bDst[k &+ 2] = v[2]; bDst[k &+ 3] = v[3]
                                                                k &+= 4
                                                            }
                                                            while k < span {
                                                                let top = rowBuf0[k]
                                                                bDst[k] = top + wy * (rowBuf1[k] - top)
                                                                k &+= 1
                                                            }
                                                        }
                                                        let y32 = Int32(y)
                                                        let baseIdx0 = Int32(baseRow &+ firstCol)
                                                        let fc32 = Int32(firstCol)
                                                        var dn = detail.n, dx = detail.x, dy = detail.y
                                                        var dxx = detail.xx, dyy = detail.yy, dxy = detail.xy
                                                        for k in 0..<span {
                                                            let out = outStart &+ k
                                                            cellsPtr[out] = baseIdx0 &+ Int32(k)
                                                            cellU[out] = fc32 &+ Int32(k)
                                                            cellV[out] = y32
                                                            let sx = sRowPtr[k], ty = tRowPtr[colDetRow[k]]
                                                            dn += 1; dx += sx; dy += ty
                                                            dxx += sx * sx; dyy += ty * ty; dxy += sx * ty
                                                        }
                                                        detail = (dn, dx, dy, dxx, dyy, dxy)
                                                        cellCount = outStart &+ span
                                                    } else {
                                                        let wy = row.weight
                                                        let sameRow = hiRow == loRow
                                                        for k in 0..<span {
                                                            let x = firstCol &+ k
                                                            let idx = baseRow &+ x
                                                            let av = bLog[idx]
                                                            guard av.isFinite else { continue }
                                                            let bv = sameRow ? rowBuf0[k] : (rowBuf0[k] + wy * (rowBuf1[k] - rowBuf0[k]))
                                                            guard bv.isFinite else { continue }
                                                            cellsPtr[cellCount] = Int32(idx)
                                                            cellU[cellCount] = Int32(x)
                                                            cellV[cellCount] = Int32(y)
                                                            aPtr[cellCount] = av
                                                            bPtr[cellCount] = bv
                                                            if x < uMin { uMin = x }; if x > uMax { uMax = x }
                                                            if y < vMin { vMin = y }; if y > vMax { vMax = y }
                                                            let sx = sDet[idx], ty = tDet[dr &+ colDet[x]]
                                                            detail.n += 1; detail.x += sx; detail.y += ty
                                                            detail.xx += sx * sx; detail.yy += ty * ty; detail.xy += sx * ty
                                                            cellCount &+= 1
                                                        }
                                                    }
                                                }
                                            }
                                        } else {
                                            base.cells.withUnsafeBufferPointer { cBuf in
                                                base.cellColumn.withUnsafeBufferPointer { ccBuf in
                                                    let cPtr = cBuf.baseAddress!, ccPtr = ccBuf.baseAddress!
                                                    for c in 0..<maxCells {
                                                        let cell = cPtr[c]
                                                        let u = Int(ccPtr[c]), v = cell.index / baseColumns
                                                        let column = columnTap[u], row = rowTap[v]
                                                        guard column.valid, row.valid,
                                                              let value = read(mLog, width: mapWidth, x: row, y: column, checksValid: checksValid)
                                                        else { continue }
                                                        cellsPtr[cellCount] = Int32(cell.index)
                                                        cellU[cellCount] = Int32(u)
                                                        cellV[cellCount] = Int32(v)
                                                        aPtr[cellCount] = cell.log
                                                        bPtr[cellCount] = value
                                                        if u < uMin { uMin = u }; if u > uMax { uMax = u }
                                                        if v < vMin { vMin = v }; if v > vMax { vMax = v }
                                                        let sx = sDet[cell.index], ty = tDet[rowDet[v] &+ colDet[u]]
                                                        detail.n += 1; detail.x += sx; detail.y += ty
                                                        detail.xx += sx * sx; detail.yy += ty * ty; detail.xy += sx * ty
                                                        cellCount &+= 1
                                                    }
                                                }
                                            }
                                        }
                                    }
                                }
                            }
                            guard cellCount >= minCells else { return nil }
                            let detailCorrelation = correlation(detail)
                            guard detailCorrelation >= tuning.detailCorrelation else { return nil }

                            let uSpan = uMax - uMin + 1, vSpan = vMax - vMin + 1
                            let columns = max(1, Int((Float(uSpan) / Float(tuning.blockSide)).rounded()))
                            let rows = max(1, Int((Float(vSpan) / Float(tuning.blockSide)).rounded()))
                            let blockCount = columns * rows

                            struct Block { var valid: Bool; var structured: Bool; var shift: Float; var correlation: Float }

                            return withUnsafeTemporaryAllocation(of: Int32.self, capacity: baseColumns + baseRows + cellCount * 5 + (blockCount + 1) * 2) { blkIdxBuf in
                                let colBlk = blkIdxBuf.baseAddress!
                                let rowBlk = colBlk + baseColumns
                                let blockOf = rowBlk + baseRows
                                let memberList = blockOf + cellCount
                                let memberStart = memberList + cellCount
                                let filled = memberStart + blockCount + 1
                                let matchedK = filled + blockCount + 1
                                let rbIdx = matchedK + cellCount
                                let gmIdx = rbIdx + cellCount

                                for x in uMin...uMax { colBlk[x] = Int32((x - uMin) * columns / uSpan) }
                                for y in vMin...vMax { rowBlk[y] = Int32(((y - vMin) * rows / vSpan) * columns) }
                                for i in 0...(blockCount) { memberStart[i] = 0 }
                                for k in 0..<cellCount {
                                    let bIdx = rowBlk[Int(cellV[k])] &+ colBlk[Int(cellU[k])]
                                    blockOf[k] = bIdx
                                    memberStart[Int(bIdx) &+ 1] &+= 1
                                }
                                for i in 0..<blockCount { memberStart[i &+ 1] &+= memberStart[i] }
                                for i in 0...blockCount { filled[i] = memberStart[i] }
                                for k in 0..<cellCount {
                                    let bIdx = Int(blockOf[k])
                                    let pos = Int(filled[bIdx])
                                    memberList[pos] = Int32(k)
                                    filled[bIdx] = Int32(pos &+ 1)
                                }

                                return withUnsafeTemporaryAllocation(of: Block.self, capacity: blockCount) { blkBuf in
                                    let blocks = blkBuf.baseAddress!
                                    return withUnsafeTemporaryAllocation(of: Float.self, capacity: cellCount * 4 + blockCount) { tmpFloat in
                                        let shiftScratch = tmpFloat.baseAddress!
                                        let structShifts = shiftScratch + cellCount
                                        let matchedW = structShifts + blockCount
                                        let wmVals = matchedW + cellCount
                                        let wmWts = wmVals + cellCount
                                        var structuredCount = 0
                                        source.structured.withUnsafeBufferPointer { sStructBuf in
                                            let sStruct = sStructBuf.baseAddress!
                                            for index in 0..<blockCount {
                                                let start = Int(memberStart[index]), end = Int(memberStart[index &+ 1])
                                                let bLen = end - start
                                                guard bLen >= tuning.blockCells else {
                                                    blocks[index] = Block(valid: false, structured: false, shift: 0, correlation: 0)
                                                    continue
                                                }
                                                var sums = (n: 0.0, x: 0.0, y: 0.0, xx: 0.0, yy: 0.0, xy: 0.0)
                                                var detailed = 0
                                                var n = 0
                                                for m in start..<end {
                                                    let k = Int(memberList[m])
                                                    let av = aPtr[k], bv = bPtr[k]
                                                    let da = Double(av), db = Double(bv)
                                                    sums.n += 1; sums.x += da; sums.y += db
                                                    sums.xx += da * da; sums.yy += db * db; sums.xy += da * db
                                                    if sStruct[Int(cellsPtr[k])] { detailed &+= 1 }
                                                    shiftScratch[n] = bv - av
                                                    n &+= 1
                                                }
                                                let spread = Float(max(min(sums.xx - sums.x * sums.x / sums.n, sums.yy - sums.y * sums.y / sums.n), 0) / sums.n).squareRoot()
                                                let shift = median(of: UnsafeMutableBufferPointer(start: shiftScratch, count: bLen))
                                                let isStructured = Float(detailed) >= tuning.structuredShare * Float(bLen) && spread >= tuning.blockSpread
                                                blocks[index] = Block(valid: true, structured: isStructured, shift: shift, correlation: correlation(sums))
                                                if isStructured {
                                                    structShifts[structuredCount] = shift
                                                    structuredCount &+= 1
                                                }
                                            }
                                        }
                                        guard structuredCount >= tuning.agreeingBlocks else { return nil }

                                        var region = median(of: UnsafeMutableBufferPointer(start: structShifts, count: structuredCount))
                                        var agreeing = 0
                                        var matchedCount = 0

                                        for pass in 0..<2 {
                                            agreeing = 0
                                            matchedCount = 0
                                            for index in 0..<blockCount {
                                                let block = blocks[index]
                                                guard block.valid, abs(block.shift - region) <= tuning.blockShift else { continue }
                                                let agrees = block.structured && block.correlation >= parameters.minimumCorrelation
                                                if agrees { agreeing &+= 1 } else if block.structured { continue }
                                                let w: Float = agrees ? 1 : 0.5
                                                let start = Int(memberStart[index]), end = Int(memberStart[index &+ 1])
                                                for m in start..<end {
                                                    let k = Int(memberList[m])
                                                    let diff = bPtr[k] - aPtr[k]
                                                    if abs(diff - region) <= tuning.cellShift {
                                                        matchedK[matchedCount] = Int32(k)
                                                        matchedW[matchedCount] = w
                                                        if pass == 0 {
                                                            wmVals[matchedCount] = diff
                                                            wmWts[matchedCount] = w
                                                        }
                                                        matchedCount &+= 1
                                                    }
                                                }
                                            }
                                            guard agreeing >= tuning.agreeingBlocks,
                                                  Float(agreeing) >= tuning.agreeingShare * Float(structuredCount) else { return nil }
                                            if pass == 0 {
                                                let nextRegion = weightedMedianInPlace(wmVals, wmWts, count: matchedCount)
                                                if nextRegion == region { break }
                                                region = nextRegion
                                            }
                                        }

                                        if let best = bestSoFar, agreeing < best.agreeingBlocks { return nil }
                                        var sums = (n: 0.0, x: 0.0, y: 0.0, xx: 0.0, yy: 0.0, xy: 0.0)
                                        for m in 0..<matchedCount {
                                            let k = Int(matchedK[m])
                                            let da = Double(aPtr[k]), db = Double(bPtr[k])
                                            sums.n += 1; sums.x += da; sums.y += db
                                            sums.xx += da * da; sums.yy += db * db; sums.xy += da * db
                                        }
                                        let matchCorrelation = correlation(sums)
                                        if let best = bestSoFar, agreeing == best.agreeingBlocks, matchCorrelation <= best.correlation { return nil }

                                        var chromaTiles: UInt16 = 0
                                        var chromaCount = 0
                                        var totalChromaWeight: Double = 0
                                        let invTW = 4 / Float(target.width), invTH = 4 / Float(target.height)
                                        var fallbackLogs = false

                                        let colourOpt: SIMD2<Float>? = withUnsafeTemporaryAllocation(of: Double.self, capacity: matchedCount * 2) { ratioBuf in
                                            let rbVals = ratioBuf.baseAddress!
                                            let gmVals = rbVals + matchedCount
                                            base.rgb.withUnsafeBufferPointer { bRgbBuf in
                                                map.rgb.withUnsafeBufferPointer { mRgbBuf in
                                                    let bRgb = bRgbBuf.baseAddress!, mRgb = mRgbBuf.baseAddress!
                                                    for m in 0..<matchedCount {
                                                        let k = Int(matchedK[m]), weight = matchedW[m]
                                                        let u = Int(cellU[k]), v = Int(cellV[k])
                                                        let p = bRgb[Int(cellsPtr[k])]
                                                        let q = swapped ? readRGB(mRgb, width: mapWidth, x: rowTap[v], y: columnTap[u])
                                                                        : readRGB(mRgb, width: mapWidth, x: columnTap[u], y: rowTap[v])
                                                        guard p.min() > 0, q.min() > 0, p.max().isFinite, q.max().isFinite else { continue }
                                                        let px = swapped ? rowQ[v] : columnQ[u]
                                                        let py = swapped ? columnQ[u] : rowQ[v]
                                                        let col = min(3, Int(px * invTW))
                                                        let row = min(3, Int(py * invTH))
                                                        chromaTiles |= 1 << (4 &* row &+ col)
                                                        let rb = (Double(q.x) * Double(p.z)) / (Double(p.x) * Double(q.z))
                                                        let gm = (Double(q.y) * Double(q.y) * Double(p.x) * Double(p.z))
                                                            / (Double(p.y) * Double(p.y) * Double(q.x) * Double(q.z))
                                                        if !rb.isFinite || rb <= 0 || !gm.isFinite || gm <= 0 {
                                                            fallbackLogs = true
                                                        }
                                                        rbVals[chromaCount] = rb
                                                        gmVals[chromaCount] = gm
                                                        rbIdx[chromaCount] = Int32(k)
                                                        gmIdx[chromaCount] = Int32(k)
                                                        wmWts[chromaCount] = weight
                                                        totalChromaWeight += Double(weight)
                                                        chromaCount &+= 1
                                                    }
                                                }
                                            }
                                            guard chromaTiles.nonzeroBitCount >= 2, chromaCount > 0 else { return nil }
                                            if !fallbackLogs {
                                                let half = Float(totalChromaWeight) / 2
                                                wmVals.initialize(from: wmWts, count: chromaCount)
                                                let kRB = Int(weightedQuickselectIndex(rbVals, wmWts, rbIdx, count: chromaCount, half: half))
                                                let kGM = Int(weightedQuickselectIndex(gmVals, wmVals, gmIdx, count: chromaCount, half: half))
                                                return base.rgb.withUnsafeBufferPointer { bRgbBuf in
                                                    map.rgb.withUnsafeBufferPointer { mRgbBuf in
                                                        let bRgb = bRgbBuf.baseAddress!, mRgb = mRgbBuf.baseAddress!
                                                        let uRB = Int(cellU[kRB]), vRB = Int(cellV[kRB])
                                                        let pRB = bRgb[Int(cellsPtr[kRB])]
                                                        let qRB = swapped ? readRGB(mRgb, width: mapWidth, x: rowTap[vRB], y: columnTap[uRB])
                                                                          : readRGB(mRgb, width: mapWidth, x: columnTap[uRB], y: rowTap[vRB])
                                                        let dRB = SIMD3(log2(qRB.x), log2(qRB.y), log2(qRB.z)) - SIMD3(log2(pRB.x), log2(pRB.y), log2(pRB.z))
                                                        let uGM = Int(cellU[kGM]), vGM = Int(cellV[kGM])
                                                        let pGM = bRgb[Int(cellsPtr[kGM])]
                                                        let qGM = swapped ? readRGB(mRgb, width: mapWidth, x: rowTap[vGM], y: columnTap[uGM])
                                                                          : readRGB(mRgb, width: mapWidth, x: columnTap[uGM], y: rowTap[vGM])
                                                        let dGM = SIMD3(log2(qGM.x), log2(qGM.y), log2(qGM.z)) - SIMD3(log2(pGM.x), log2(pGM.y), log2(pGM.z))
                                                        return SIMD2(dRB.x - dRB.z, dGM.y - (dGM.x + dGM.z) / 2)
                                                    }
                                                }
                                            } else {
                                                var redBlue: [Float] = [], greenMagenta: [Float] = [], wts: [Float] = []
                                                redBlue.reserveCapacity(chromaCount); greenMagenta.reserveCapacity(chromaCount); wts.reserveCapacity(chromaCount)
                                                base.rgb.withUnsafeBufferPointer { bRgbBuf in
                                                    map.rgb.withUnsafeBufferPointer { mRgbBuf in
                                                        let bRgb = bRgbBuf.baseAddress!, mRgb = mRgbBuf.baseAddress!
                                                        for i in 0..<chromaCount {
                                                            let k = Int(rbIdx[i])
                                                            let u = Int(cellU[k]), v = Int(cellV[k])
                                                            let p = bRgb[Int(cellsPtr[k])]
                                                            let q = swapped ? readRGB(mRgb, width: mapWidth, x: rowTap[v], y: columnTap[u])
                                                                            : readRGB(mRgb, width: mapWidth, x: columnTap[u], y: rowTap[v])
                                                            let d = SIMD3(log2(q.x), log2(q.y), log2(q.z)) - SIMD3(log2(p.x), log2(p.y), log2(p.z))
                                                            redBlue.append(d.x - d.z)
                                                            greenMagenta.append(d.y - (d.x + d.z) / 2)
                                                            wts.append(wmWts[i])
                                                        }
                                                    }
                                                }
                                                return SIMD2(weightedMedian(redBlue, wts), weightedMedian(greenMagenta, wts))
                                            }
                                        }
                                        guard let rawColour = colourOpt else { return nil }
                                        let sign: Float = earlierIsSource ? 1 : -1
                                        let colour = rawColour * sign
                                        var outCells: [(cell: Int, at: SIMD2<Float>, weight: Float)] = []
                                        outCells.reserveCapacity(matchedCount)
                                        if swapped {
                                            for m in 0..<matchedCount {
                                                let k = Int(matchedK[m])
                                                outCells.append((Int(cellsPtr[k]), SIMD2(rowQ[Int(cellV[k])], columnQ[Int(cellU[k])]), matchedW[m]))
                                            }
                                        } else {
                                            for m in 0..<matchedCount {
                                                let k = Int(matchedK[m])
                                                outCells.append((Int(cellsPtr[k]), SIMD2(columnQ[Int(cellU[k])], rowQ[Int(cellV[k])]), matchedW[m]))
                                            }
                                        }
                                        return Match(alignment: alignment, earlierIsSource: earlierIsSource, overlap: min(overlap, 1),
                                                     shift: region * sign, correlation: matchCorrelation,
                                                     structuredBlocks: structuredCount, agreeingBlocks: agreeing,
                                                     detailCorrelation: detailCorrelation, colour: colour,
                                                     cells: outCells, targetLevel: l)
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    static func cells(of box: [Float], width: Int, height: Int, inset: Bool = false) -> (low: SIMD2<Float>, high: SIMD2<Float>)? {
        guard box.count == 4, box.allSatisfy(\.isFinite), box[2] > 0, box[3] > 0 else { return nil }
        let w = Float(width), h = Float(height)
        var low = SIMD2(box[0] * w, (1 - box[1] - box[3]) * h), high = SIMD2((box[0] + box[2]) * w, (1 - box[1]) * h)
        if inset {
            let middle = (low + high) / 2, half = (high - low) / 2 * SIMD2(FaceMeter.insetWidth, FaceMeter.insetHeight)
            low = middle - half
            high = middle + half
        }
        return (low, high)
    }

    static func intersectionOverUnion(_ a: (low: SIMD2<Float>, high: SIMD2<Float>), _ b: (low: SIMD2<Float>, high: SIMD2<Float>)) -> Float {
        let w = min(a.high.x, b.high.x) - max(a.low.x, b.low.x), h = min(a.high.y, b.high.y) - max(a.low.y, b.low.y)
        guard w > 0, h > 0 else { return 0 }
        let area = { (r: (low: SIMD2<Float>, high: SIMD2<Float>)) in (r.high.x - r.low.x) * (r.high.y - r.low.y) }
        return w * h / (area(a) + area(b) - w * h)
    }

    static func samples(_ match: Match, earlier: Side, later: Side, limit: Int, tuning: Tuning,
                        sceneColor: Bool = false) -> (earlier: [SIMD3<Float>], later: [SIMD3<Float>],
                                                      weights: [Float], regions: [Int]) {
        let (source, target) = match.earlierIsSource ? (earlier, later) : (later, earlier)
        let sp = source.pyramid, tp = target.pyramid
        let alignment = match.alignment
        let sourceFaces = source.analysis.faces.map { cells(of: $0.box, width: sp.width, height: sp.height) }
        let targetFaces = target.analysis.faces.map { face -> (low: SIMD2<Float>, high: SIMD2<Float>)? in
            guard let box = cells(of: face.box, width: tp.width, height: tp.height) else { return nil }
            let corners = [box.low, box.high, SIMD2(box.low.x, box.high.y), SIMD2(box.high.x, box.low.y)]
                .map { alignment.inverse($0, width: sp.width, height: sp.height) }
            return (SIMD2(corners.map(\.x).min()!, corners.map(\.y).min()!), SIMD2(corners.map(\.x).max()!, corners.map(\.y).max()!))
        }
        var pairs: [(Int, Int, Float)] = []
        for (i, s) in sourceFaces.enumerated() {
            guard let s else { continue }
            for (j, t) in targetFaces.enumerated() {
                guard let t else { continue }
                let iou = intersectionOverUnion(s, t)
                if iou >= tuning.faceOverlap { pairs.append((i, j, iou)) }
            }
        }
        pairs.sort { $0.2 > $1.2 || ($0.2 == $1.2 && ($0.0, $0.1) < ($1.0, $1.1)) }
        var pairedSource = Set<Int>(), pairedTarget = Set<Int>()
        var faceCells: [(cell: Int, weight: Float)] = []
        let sign: Float = match.earlierIsSource ? 1 : -1
        for (i, j, _) in pairs where !pairedSource.contains(i) && !pairedTarget.contains(j) {
            pairedSource.insert(i)
            pairedTarget.insert(j)
            let s = source.analysis.faces[i], t = target.analysis.faces[j]
            guard abs((t.levelStops - s.levelStops) * sign - match.shift) <= tuning.faceShift,
                  let inset = cells(of: s.box, width: sp.width, height: sp.height, inset: true) else { continue }
            let reliability = min(s.confidence ?? 1, t.confidence ?? 1)
            var inside = sp.levels[0].cells.filter { cell in
                cell.point.x >= inset.low.x && cell.point.x < inset.high.x && cell.point.y >= inset.low.y && cell.point.y < inset.high.y
            }.map(\.index)
            // Clamped in floating point before converting: a finite box far off the frame lies past Int.
            let middle = (inset.low + inset.high) / 2
            if inside.isEmpty, !middle.x.isNaN, !middle.y.isNaN {
                let u = Int(min(max(middle.x, 0), Float(sp.width - 1))), v = Int(min(max(middle.y, 0), Float(sp.height - 1)))
                if !sp.levels[0].log[v * sp.width + u].isNaN { inside = [v * sp.width + u] }
            }
            faceCells += inside.map { ($0, 2 * min(max(reliability, 0), 1)) }
        }
        let unpairedSource = sourceFaces.indices.filter { !pairedSource.contains($0) }.compactMap { sourceFaces[$0] }
        let unpairedTarget = targetFaces.indices.filter { !pairedTarget.contains($0) }.compactMap { targetFaces[$0] }
        func onStranger(_ p: SIMD2<Float>) -> Bool {
            (unpairedSource + unpairedTarget).contains { p.x >= $0.low.x && p.x < $0.high.x && p.y >= $0.low.y && p.y < $0.high.y }
        }

        var earlierSamples: [SIMD3<Float>] = [], laterSamples: [SIMD3<Float>] = [], weights: [Float] = []
        var regions: [Int] = []
        func add(_ cell: Int, _ weight: Float) {
            let point = SIMD2(Float(cell % sp.width) + 0.5, Float(cell / sp.width) + 0.5)
            let q = alignment.map(point, width: sp.width, height: sp.height)
            guard sampledLog(tp.levels[match.targetLevel], level: match.targetLevel, at: q) != nil, !sp.levels[0].log[cell].isNaN else { return }
            let s = sp.levels[0].rgb[cell], t = sampledLight(tp.levels[match.targetLevel], level: match.targetLevel, at: q)
            earlierSamples.append(match.earlierIsSource ? s : t)
            laterSamples.append(match.earlierIsSource ? t : s)
            weights.append(weight)
            if sceneColor {
                let column = (cell % sp.width) * 4 / sp.width, row = (cell / sp.width) * 4 / sp.height
                regions.append(row * 4 + column)
            }
        }
        let faceLimit = sceneColor ? 0 : min(faceCells.count, max(0, limit) / 2)
        for k in spread(faceCells.count, faceLimit) { add(faceCells[k].cell, faceCells[k].weight) }
        let taken = sceneColor ? Set<Int>() : Set(faceCells.map(\.cell))
        let region = match.cells.filter { (!sceneColor || $0.weight == 1) && !taken.contains($0.cell)
            && !onStranger(SIMD2(Float($0.cell % sp.width) + 0.5,
                                                                                       Float($0.cell / sp.width) + 0.5)) }
            .sorted { $0.cell < $1.cell }
        for k in spread(region.count, max(0, limit - weights.count)) { add(region[k].cell, 1) }
        return (earlierSamples, laterSamples, weights, regions)
    }

    static func spread(_ count: Int, _ limit: Int) -> [Int] {
        guard limit > 0, count > 0 else { return [] }
        guard count > limit else { return Array(0..<count) }
        return (0..<limit).map { (2 * $0 + 1) * count / (2 * limit) }
    }
}

extension SequenceEvidence {
    typealias XY = SIMD2<Double>
    typealias Warp = BracketRegistration.Homography
    typealias Correspondence = (a: XY, b: XY)

    static func focalRatio(_ a: ARWFrameInfo, _ b: ARWFrameInfo) -> Float? {
        func effective(_ frame: ARWFrameInfo) -> Double? {
            guard let f = frame.lensMetadata.focalLength, f.isFinite, f > 0 else { return nil }
            return f * (frame.lensMetadata.crop == .apsC ? 1.5 : 1)
        }
        guard let x = effective(a), let y = effective(b) else { return nil }
        return Float(y / x)
    }

    static func captureBoundary(_ a: Frame, _ b: Frame, confirmed: Set<URL>) -> Bool {
        if a.isMerged || b.isMerged || confirmed.contains(a.url) || confirmed.contains(b.url)
            || a.info.flashFired == true || b.info.flashFired == true { return true }
        if let x = a.info.exposureBias, let y = b.info.exposureBias, abs(x - y) > 0.01 { return true }
        return false
    }

    static func cycleChecked(_ links: [SequenceAims.Link]) -> [SequenceAims.Link] {
        var outgoing: [Int: [Int: Int]] = [:]
        for (k, e) in links.enumerated() { outgoing[e.earlier, default: [:]][e.later] = k }
        var rejected = Set<Int>()
        for (ab, e) in links.enumerated() {
            guard let acs = outgoing[e.earlier], let bcs = outgoing[e.later] else { continue }
            for (c, bc) in bcs {
                if let ac = acs[c], abs(links[ab].shift + links[bc].shift - links[ac].shift) > 0.20 {
                    rejected.formUnion([ab, bc, ac])
                }
            }
        }
        return links.indices.compactMap { rejected.contains($0) ? nil : links[$0] }
    }

    static func tile(_ p: XY, size: XY) -> Int {
        let t = simd_clamp((p + 0.5) / size * 4, .zero, XY(repeating: 3.99999))
        return 4 * Int(t.y) + Int(t.x)
    }

    static func area(_ polygon: [XY]) -> Double {
        guard polygon.count >= 3 else { return 0 }
        var twice = 0.0
        for i in polygon.indices {
            let p = polygon[i], q = polygon[(i + 1) % polygon.count]
            twice += p.x * q.y - p.y * q.x
        }
        return abs(twice) / 2
    }

    static func hull(_ points: [XY]) -> [XY] {
        let sorted = points.sorted { ($0.x, $0.y) < ($1.x, $1.y) }
        func chain(_ points: [XY]) -> [XY] {
            var stack: [XY] = []
            for p in points {
                while stack.count >= 2 {
                    let q = stack[stack.count - 2], u = stack.last! - q, v = p - q
                    if u.x * v.y > u.y * v.x { break }
                    stack.removeLast()
                }
                stack.append(p)
            }
            return stack
        }
        return Array(chain(sorted).dropLast()) + chain(Array(sorted.reversed())).dropLast()
    }

    static func coverage(_ warp: Warp, a: XY, b: XY) -> (overlap: Double, tightB: Bool, tightArea: Double)? {
        let corners: [XY] = [.zero, XY(a.x, 0), a, XY(0, a.y)].map { $0 - 0.5 }
        let depths = corners.map { (warp.m * SIMD3($0.x, $0.y, 1)).z }
        guard depths.allSatisfy({ $0 > 1e-8 }) || depths.allSatisfy({ $0 < -1e-8 }) else { return nil }
        var polygon = corners.map(warp.apply)
        let projected = area(polygon), full = b.x * b.y
        guard projected.isFinite, projected > 0 else { return nil }
        for axis in 0..<2 {
            for sign in [-1.0, 1.0] {
                guard var previous = polygon.last else { return nil }
                let bound = sign < 0 ? -0.5 : b[axis] - 0.5
                var clipped: [XY] = []
                for next in polygon {
                    let inside = sign * (next[axis] - bound) <= 0
                    if inside != (sign * (previous[axis] - bound) <= 0) {
                        clipped.append(previous + (next - previous) * ((bound - previous[axis]) / (next[axis] - previous[axis])))
                    }
                    if inside { clipped.append(next) }
                    previous = next
                }
                polygon = clipped
            }
        }
        return (area(polygon) / min(projected, full), full <= projected, min(projected, full))
    }

    static func fit(_ pairs: [Correspondence], projective: Bool) -> Warp? {
        let count = pairs.count
        guard count >= (projective ? 4 : 3) else { return nil }
        var meanA = XY.zero, meanB = XY.zero
        for (p, q) in pairs { meanA += p; meanB += q }
        let invCount = 1.0 / Double(count)
        meanA *= invCount; meanB *= invCount
        var radA = 0.0, radB = 0.0
        for (p, q) in pairs {
            radA += simd_length_squared(p - meanA)
            radB += simd_length_squared(q - meanB)
        }
        radA *= invCount; radB *= invCount
        guard radA > 1e-8, radB > 1e-8 else { return nil }
        let sA = sqrt(2 / radA), sB = sqrt(2 / radB)
        let a = simd_double3x3(rows: [SIMD3(sA, 0, -meanA.x * sA), SIMD3(0, sA, -meanA.y * sA), SIMD3(0, 0, 1)])
        let b = simd_double3x3(rows: [SIMD3(sB, 0, -meanB.x * sB), SIMD3(0, sB, -meanB.y * sB), SIMD3(0, 0, 1)])
        let n = projective ? 8 : 6
        var normal = [Double](repeating: 0, count: n * n), rhs = [Double](repeating: 0, count: n)
        normal.withUnsafeMutableBufferPointer { normBuf in
            rhs.withUnsafeMutableBufferPointer { rhsBuf in
                let norm = normBuf.baseAddress!, r = rhsBuf.baseAddress!
                for (p, q) in pairs {
                    let x = a * SIMD3(p.x, p.y, 1), y = b * SIMD3(q.x, q.y, 1)
                    let xx = x.x, xy = x.y, yx = y.x, yy = y.y
                    if projective {
                        let c6 = -yx * xx, c7 = -yx * xy
                        r[0] += xx * yx; r[1] += xy * yx; r[2] += yx; r[6] += c6 * yx; r[7] += c7 * yx
                        norm[0] += xx * xx; norm[1] += xx * xy; norm[2] += xx; norm[6] += xx * c6; norm[7] += xx * c7
                        norm[8] += xy * xx; norm[9] += xy * xy; norm[10] += xy; norm[14] += xy * c6; norm[15] += xy * c7
                        norm[16] += xx; norm[17] += xy; norm[18] += 1; norm[22] += c6; norm[23] += c7
                        norm[48] += c6 * xx; norm[49] += c6 * xy; norm[50] += c6; norm[54] += c6 * c6; norm[55] += c6 * c7
                        norm[56] += c7 * xx; norm[57] += c7 * xy; norm[58] += c7; norm[62] += c7 * c6; norm[63] += c7 * c7

                        let d6 = -yy * xx, d7 = -yy * xy
                        r[3] += xx * yy; r[4] += xy * yy; r[5] += yy; r[6] += d6 * yy; r[7] += d7 * yy
                        norm[27] += xx * xx; norm[28] += xx * xy; norm[29] += xx; norm[30] += xx * d6; norm[31] += xx * d7
                        norm[35] += xy * xx; norm[36] += xy * xy; norm[37] += xy; norm[38] += xy * d6; norm[39] += xy * d7
                        norm[43] += xx; norm[44] += xy; norm[45] += 1; norm[46] += d6; norm[47] += d7
                        norm[51] += d6 * xx; norm[52] += d6 * xy; norm[53] += d6; norm[54] += d6 * d6; norm[55] += d6 * d7
                        norm[59] += d7 * xx; norm[60] += d7 * xy; norm[61] += d7; norm[62] += d7 * d6; norm[63] += d7 * d7
                    } else {
                        r[0] += xx * yx; r[1] += xy * yx; r[2] += yx
                        norm[0] += xx * xx; norm[1] += xx * xy; norm[2] += xx
                        norm[6] += xy * xx; norm[7] += xy * xy; norm[8] += xy
                        norm[12] += xx; norm[13] += xy; norm[14] += 1

                        r[3] += xx * yy; r[4] += xy * yy; r[5] += yy
                        norm[21] += xx * xx; norm[22] += xx * xy; norm[23] += xx
                        norm[27] += xy * xx; norm[28] += xy * xy; norm[29] += xy
                        norm[33] += xx; norm[34] += xy; norm[35] += 1
                    }
                }
            }
        }
        guard let c = BracketRegistration.solve(normal, rhs), c.allSatisfy(\.isFinite) else { return nil }
        let h = simd_double3x3(rows: [SIMD3(c[0], c[1], c[2]), SIMD3(c[3], c[4], c[5]),
                                      SIMD3(projective ? c[6] : 0, projective ? c[7] : 0, 1)])
        let m = b.inverse * h * a
        return abs(m.determinant) > 1e-8 ? Warp(m) : nil
    }

    struct Registration {
        let warp: Warp
        let overlap: Float
        let confidence: Float
        let tightB: Bool
    }

    static func registration(_ pairs: [Correspondence], sizeA: XY, sizeB: XY, seed: Warp? = nil) -> Registration? {
        guard pairs.count >= 12 else { return nil }
        @inline(__always)
        func similarity(_ ps: [Correspondence]) -> Warp? {
            let count = ps.count
            guard count >= 2 else { return nil }
            var sumA = SIMD2<Float>.zero, sumB = SIMD2<Float>.zero
            for (a, b) in ps {
                sumA += SIMD2<Float>(a)
                sumB += SIMD2<Float>(b)
            }
            let n = Float(count)
            let ca = sumA / n, cb = sumB / n
            var dot: Float = 0, cross: Float = 0, energy: Float = 0
            for (a, b) in ps {
                let p = SIMD2<Float>(a) - ca, q = SIMD2<Float>(b) - cb
                dot += simd_dot(p, q)
                cross += p.x * q.y - p.y * q.x
                energy += simd_length_squared(p)
            }
            guard energy > 1 else { return nil }
            let rot = SIMD2(dot, cross) / energy
            let trans = cb - SIMD2(rot.x * ca.x - rot.y * ca.y, rot.y * ca.x + rot.x * ca.y)
            return Warp(simd_double3x3(rows: [
                SIMD3(Double(rot.x), Double(-rot.y), Double(trans.x)),
                SIMD3(Double(rot.y), Double(rot.x), Double(trans.y)),
                SIMD3(0, 0, 1),
            ]))
        }
        @inline(__always)
        func computeErrors(_ warp: Warp, _ ps: [Correspondence], into out: UnsafeMutablePointer<Double>) {
            let inv = Warp(warp.m.inverse)
            let isAffine = warp.m.columns.0.z == 0 && warp.m.columns.1.z == 0 && warp.m.columns.2.z == 1
                && inv.m.columns.0.z == 0 && inv.m.columns.1.z == 0 && inv.m.columns.2.z == 1
            let n = ps.count
            ps.withUnsafeBufferPointer { buf in
                let src = buf.baseAddress!
                if isAffine {
                    let m0x = warp.m.columns.0.x, m0y = warp.m.columns.0.y
                    let m1x = warp.m.columns.1.x, m1y = warp.m.columns.1.y
                    let m2x = warp.m.columns.2.x, m2y = warp.m.columns.2.y
                    let i0x = inv.m.columns.0.x, i0y = inv.m.columns.0.y
                    let i1x = inv.m.columns.1.x, i1y = inv.m.columns.1.y
                    let i2x = inv.m.columns.2.x, i2y = inv.m.columns.2.y
                    for k in 0..<n {
                        let p = src[k].a, q = src[k].b
                        let fpX = m0x * p.x + m1x * p.y + m2x - q.x
                        let fpY = m0y * p.x + m1y * p.y + m2y - q.y
                        let iqX = i0x * q.x + i1x * q.y + i2x - p.x
                        let iqY = i0y * q.x + i1y * q.y + i2y - p.y
                        out[k] = sqrt(0.5 * (fpX * fpX + fpY * fpY + iqX * iqX + iqY * iqY))
                    }
                } else {
                    for k in 0..<n {
                        let p = src[k].a, q = src[k].b
                        out[k] = sqrt(0.5 * (simd_distance_squared(warp.apply(p), q) + simd_distance_squared(inv.apply(q), p)))
                    }
                }
            }
        }
        let preliminary = seed ?? similarity(pairs)
        let tightB = preliminary.flatMap { coverage($0, a: sizeA, b: sizeB)?.tightB } ?? true
        let regionSize = tightB ? sizeB : sizeA
        let nPairs = pairs.count
        var train: [Correspondence] = []
        var valid: [Correspondence] = []
        train.reserveCapacity(nPairs)
        valid.reserveCapacity(nPairs / 2 + 4)
        withUnsafeTemporaryAllocation(of: UInt8.self, capacity: nPairs) { regBuf in
            let regs = regBuf.baseAddress!
            var tileMask: UInt16 = 0
            for idx in 0..<nPairs {
                let pt = tightB ? pairs[idx].b : pairs[idx].a
                let r = tile(pt, size: regionSize)
                regs[idx] = UInt8(r)
                tileMask |= UInt16(1) &<< UInt16(r)
            }
            var holdoutMask: UInt16 = 0
            var seen = 0
            for t in 0..<16 where (tileMask & (UInt16(1) &<< UInt16(t))) != 0 {
                if seen % 3 == 0 { holdoutMask |= UInt16(1) &<< UInt16(t) }
                seen &+= 1
            }
            for idx in 0..<nPairs {
                if (holdoutMask & (UInt16(1) &<< UInt16(regs[idx]))) != 0 {
                    valid.append(pairs[idx])
                } else {
                    train.append(pairs[idx])
                }
            }
        }
        guard train.count >= 4, valid.count >= 3 else { return nil }
        let trainCount = train.count
        let (bestCount, bestModel): (Int, Warp?) = withUnsafeTemporaryAllocation(of: Double.self, capacity: trainCount &* 4) { soaBuf in
            withUnsafeTemporaryAllocation(of: Float.self, capacity: trainCount &* 4) { fSoaBuf in
                let tPx = soaBuf.baseAddress!
                let tPy = tPx + trainCount
                let tQx = tPy + trainCount
                let tQy = tQx + trainCount
                let fPx = fSoaBuf.baseAddress!
                let fPy = fPx + trainCount
                let fQx = fPy + trainCount
                let fQy = fQx + trainCount
                train.withUnsafeBufferPointer { trainBuf in
                    let src = trainBuf.baseAddress!
                    for k in 0..<trainCount {
                        let pair = src[k]
                        tPx[k] = pair.a.x; tPy[k] = pair.a.y
                        tQx[k] = pair.b.x; tQy[k] = pair.b.y
                        fPx[k] = Float(pair.a.x); fPy[k] = Float(pair.a.y)
                        fQx[k] = Float(pair.b.x); fQy[k] = Float(pair.b.y)
                    }
                }
                var bestCount = 0
                var bestCost = Double.infinity
                var bestModel: Warp? = nil
                let vOne = SIMD4<Int32>(repeating: 1)
                let vZeroI = SIMD4<Int32>.zero
                let vZeroF = SIMD4<Float>.zero

                @inline(__always)
                func considerSimilarity(_ rotF: SIMD2<Float>, _ transF: SIMD2<Float>,
                                        _ rx: Double, _ ry: Double, _ tx: Double, _ ty: Double, _ invDet: Double) {
                    let maxMisses = trainCount &- bestCount
                    let halfScale = 0.5 * (1.0 + invDet)
                    let threshSq = 36.0 / halfScale
                    let thHiF = Float(threshSq) * 1.0005 + 1e-3
                    let thLoF = Float(threshSq) * 0.9995 - 1e-3
                    let costLimitRaw = bestCost.isFinite ? (Float(bestCost / sqrt(halfScale)) * 1.001 + 1e-2) : Float.infinity
                    let vRxF = SIMD4<Float>(repeating: rotF.x), vRyF = SIMD4<Float>(repeating: rotF.y)
                    let vTxF = SIMD4<Float>(repeating: transF.x), vTyF = SIMD4<Float>(repeating: transF.y)
                    let vThHi = SIMD4<Float>(repeating: thHiF), vThLo = SIMD4<Float>(repeating: thLoF)
                    var misses = 0
                    var vCost = vZeroF
                    var k = 0
                    while k &+ 4 <= trainCount {
                        let px = UnsafeRawPointer(fPx + k).loadUnaligned(as: SIMD4<Float>.self)
                        let py = UnsafeRawPointer(fPy + k).loadUnaligned(as: SIMD4<Float>.self)
                        let qx = UnsafeRawPointer(fQx + k).loadUnaligned(as: SIMD4<Float>.self)
                        let qy = UnsafeRawPointer(fQy + k).loadUnaligned(as: SIMD4<Float>.self)
                        let fx = vRxF * px - vRyF * py + vTxF - qx
                        let fy = vRyF * px + vRxF * py + vTyF - qy
                        let fpSq = fx * fx + fy * fy
                        misses &+= Int(vZeroI.replacing(with: vOne, where: fpSq .> vThHi).wrappedSum())
                        if misses > maxMisses { return }
                        vCost += vZeroF.replacing(with: fpSq.squareRoot(), where: fpSq .<= vThLo)
                        if misses == maxMisses && vCost.sum() >= costLimitRaw { return }
                        k &+= 4
                    }
                    var costRaw = vCost.sum()
                    while k < trainCount {
                        let fx = rotF.x * fPx[k] - rotF.y * fPy[k] + transF.x - fQx[k]
                        let fy = rotF.y * fPx[k] + rotF.x * fPy[k] + transF.y - fQy[k]
                        let fpSq = fx * fx + fy * fy
                        if fpSq > thHiF {
                            misses &+= 1
                            if misses > maxMisses { return }
                        } else if fpSq <= thLoF {
                            costRaw += fpSq.squareRoot()
                            if misses == maxMisses && costRaw >= costLimitRaw { return }
                        }
                        k &+= 1
                    }
                    let vRx = SIMD2<Double>(repeating: rx), vRy = SIMD2<Double>(repeating: ry)
                    let vTx = SIMD2<Double>(repeating: tx), vTy = SIMD2<Double>(repeating: ty)
                    var count = 0, exactMisses = 0, cost = 0.0
                    k = 0
                    while k &+ 2 <= trainCount {
                        let px = UnsafeRawPointer(tPx + k).loadUnaligned(as: SIMD2<Double>.self)
                        let py = UnsafeRawPointer(tPy + k).loadUnaligned(as: SIMD2<Double>.self)
                        let qx = UnsafeRawPointer(tQx + k).loadUnaligned(as: SIMD2<Double>.self)
                        let qy = UnsafeRawPointer(tQy + k).loadUnaligned(as: SIMD2<Double>.self)
                        let fpX = vRx * px - vRy * py + vTx - qx
                        let fpY = vRy * px + vRx * py + vTy - qy
                        let fpSq = fpX * fpX + fpY * fpY
                        if fpSq.x <= threshSq {
                            let e0 = sqrt(fpSq.x * halfScale)
                            if e0 <= 6 { count &+= 1; cost += e0 } else { exactMisses &+= 1 }
                        } else { exactMisses &+= 1 }
                        if fpSq.y <= threshSq {
                            let e1 = sqrt(fpSq.y * halfScale)
                            if e1 <= 6 { count &+= 1; cost += e1 } else { exactMisses &+= 1 }
                        } else { exactMisses &+= 1 }
                        if exactMisses > maxMisses || (exactMisses == maxMisses && cost >= bestCost) { return }
                        k &+= 2
                    }
                    if k < trainCount {
                        let px = tPx[k], py = tPy[k], qx = tQx[k], qy = tQy[k]
                        let fpX = rx * px - ry * py + tx - qx
                        let fpY = ry * px + rx * py + ty - qy
                        let fpSq = fpX * fpX + fpY * fpY
                        if fpSq <= threshSq {
                            let e = sqrt(fpSq * halfScale)
                            if e <= 6 { count &+= 1; cost += e } else { exactMisses &+= 1 }
                        } else { exactMisses &+= 1 }
                        if exactMisses > maxMisses { return }
                    }
                    if count > bestCount || (count == bestCount && cost < bestCost) {
                        bestCount = count; bestCost = cost
                        bestModel = Warp(simd_double3x3(rows: [SIMD3(rx, -ry, tx), SIMD3(ry, rx, ty), SIMD3(0, 0, 1)]))
                    }
                }

                @inline(__always)
                func consider(_ model: Warp) {
                    let inv = Warp(model.m.inverse)
                    let isAffine = model.m.columns.0.z == 0 && model.m.columns.1.z == 0 && model.m.columns.2.z == 1
                        && inv.m.columns.0.z == 0 && inv.m.columns.1.z == 0 && inv.m.columns.2.z == 1
                    let maxMisses = trainCount &- bestCount
                    var count = 0, misses = 0, cost = 0.0
                    if isAffine {
                        let m0x = model.m.columns.0.x, m0y = model.m.columns.0.y
                        let m1x = model.m.columns.1.x, m1y = model.m.columns.1.y
                        let m2x = model.m.columns.2.x, m2y = model.m.columns.2.y
                        let i0x = inv.m.columns.0.x, i0y = inv.m.columns.0.y
                        let i1x = inv.m.columns.1.x, i1y = inv.m.columns.1.y
                        let i2x = inv.m.columns.2.x, i2y = inv.m.columns.2.y
                        for k in 0..<trainCount {
                            let px = tPx[k], py = tPy[k], qx = tQx[k], qy = tQy[k]
                            let fpX = m0x * px + m1x * py + m2x - qx
                            let fpY = m0y * px + m1y * py + m2y - qy
                            let iqX = i0x * qx + i1x * qy + i2x - px
                            let iqY = i0y * qx + i1y * qy + i2y - py
                            let sq = fpX * fpX + fpY * fpY + iqX * iqX + iqY * iqY
                            if sq <= 72.0 {
                                let error = sqrt(0.5 * sq)
                                if error <= 6 {
                                    count &+= 1; cost += error
                                    if misses == maxMisses && cost >= bestCost { return }
                                    continue
                                }
                            }
                            misses &+= 1
                            if misses > maxMisses { return }
                        }
                    } else {
                        for k in 0..<trainCount {
                            let p = XY(tPx[k], tPy[k]), q = XY(tQx[k], tQy[k])
                            let sq = simd_distance_squared(model.apply(p), q) + simd_distance_squared(inv.apply(q), p)
                            if sq <= 72.0 {
                                let error = sqrt(0.5 * sq)
                                if error <= 6 {
                                    count &+= 1; cost += error
                                    if misses == maxMisses && cost >= bestCost { return }
                                    continue
                                }
                            }
                            misses &+= 1
                            if misses > maxMisses { return }
                        }
                    }
                    if count > bestCount || (count == bestCount && cost < bestCost) {
                        bestCount = count; bestCost = cost; bestModel = model
                    }
                }

                if let seed { consider(seed) }
                let iLimit = min(24, trainCount), jLimit = min(32, trainCount)
                for i in 0..<iLimit {
                    let ax0 = tPx[i], ay0 = tPy[i]
                    let a0 = SIMD2<Float>(fPx[i], fPy[i]), b0 = SIMD2<Float>(fQx[i], fQy[i])
                    for j in (i &+ 1)..<jLimit {
                        let dx = ax0 - tPx[j], dy = ay0 - tPy[j]
                        if dx * dx + dy * dy > 25 {
                            let a1 = SIMD2<Float>(fPx[j], fPy[j]), b1 = SIMD2<Float>(fQx[j], fQy[j])
                            let ca = (a0 + a1) * 0.5, cb = (b0 + b1) * 0.5
                            let p0 = a0 - ca, q0 = b0 - cb
                            let p1 = a1 - ca, q1 = b1 - cb
                            let energy = simd_length_squared(p0) + simd_length_squared(p1)
                            guard energy > 1 else { continue }
                            let dot = simd_dot(p0, q0) + simd_dot(p1, q1)
                            let cross = (p0.x * q0.y - p0.y * q0.x) + (p1.x * q1.y - p1.y * q1.x)
                            let rot = SIMD2(dot, cross) / energy
                            let trans = cb - SIMD2(rot.x * ca.x - rot.y * ca.y, rot.y * ca.x + rot.x * ca.y)
                            let rx = Double(rot.x), ry = Double(rot.y), tx = Double(trans.x), ty = Double(trans.y)
                            let det = rx * rx + ry * ry
                            guard det > 0 else { continue }
                            considerSimilarity(rot, trans, rx, ry, tx, ty, 1.0 / det)
                        }
                    }
                }
                return (bestCount, bestModel)
            }
        }
        guard let winningModel = bestModel, bestCount >= 4 else { return nil }
        return withUnsafeTemporaryAllocation(of: Double.self, capacity: nPairs) { errBuf in
            let errs = errBuf.baseAddress!
            computeErrors(winningModel, train, into: errs)
            var best: [Correspondence] = []
            best.reserveCapacity(bestCount)
            for k in 0..<trainCount where errs[k] <= 6 { best.append(train[k]) }
            guard best.count >= 4, var model = similarity(best) else { return nil }
            enum Model { case similarity, affine, projective }
            var kind = Model.similarity
            let validCount = valid.count
            @inline(__always)
            func score(_ m: Warp) -> Double {
                computeErrors(m, valid, into: errs)
                var slice = UnsafeMutableBufferPointer(start: errs, count: validCount)
                slice.sort()
                return errs[validCount / 2]
            }
            var baseline = score(model)
            for projective in [false, true] {
                guard baseline > 1e-5 else { break }
                guard let candidate = fit(best, projective: projective) else { continue }
                let candScore = score(candidate)
                if candScore <= 0.75 * baseline {
                    model = candidate
                    kind = projective ? .projective : .affine
                    computeErrors(model, train, into: errs)
                    best.removeAll(keepingCapacity: true)
                    for k in 0..<trainCount where errs[k] <= 6 { best.append(train[k]) }
                    baseline = candScore
                }
            }
            computeErrors(model, pairs, into: errs)
            var support: [Correspondence] = []
            support.reserveCapacity(nPairs)
            for k in 0..<nPairs where errs[k] <= 3 { support.append(pairs[k]) }
            guard support.count >= 12 else { return nil }
            let refit: Warp?
            switch kind {
            case .similarity: refit = similarity(support)
            case .affine: refit = fit(support, projective: false)
            case .projective: refit = fit(support, projective: true)
            }
            guard let refit, let footprint = coverage(refit, a: sizeA, b: sizeB), footprint.overlap >= 0.4 else { return nil }
            computeErrors(refit, pairs, into: errs)
            let size = footprint.tightB ? sizeB : sizeA
            var coverMask: UInt16 = 0
            var bPts: [XY] = []
            bPts.reserveCapacity(nPairs)
            var inlierCount = 0
            for idx in 0..<nPairs where errs[idx] <= 3 {
                errs[inlierCount] = errs[idx]
                inlierCount &+= 1
                let pt = footprint.tightB ? pairs[idx].b : pairs[idx].a
                coverMask |= UInt16(1) &<< UInt16(tile(pt, size: size))
                bPts.append(pairs[idx].b)
            }
            let ratio = Float(inlierCount) / Float(nPairs)
            guard inlierCount >= 12, ratio >= 0.55 else { return nil }
            var inlierSlice = UnsafeMutableBufferPointer(start: errs, count: inlierCount)
            inlierSlice.sort()
            guard errs[inlierCount / 2] <= 1.25, errs[Int(ceil(0.9 * Double(inlierCount))) - 1] <= 2.5 else { return nil }
            guard coverMask.nonzeroBitCount >= 4 else { return nil }
            let projectedHull = hull(bPts)
            guard area(projectedHull) >= 0.18 * footprint.tightArea else { return nil }
            return Registration(warp: refit, overlap: Float(footprint.overlap), confidence: ratio, tightB: footprint.tightB)
        }
    }
}

extension SequenceEvidence {
    static func rasterSize(_ p: Pyramid) -> XY {
        XY(Double(p.width), Double(p.height)) * (240 / Double(max(p.width, p.height)))
    }

    static func warp(_ match: Match, a: Pyramid, b: Pyramid) -> Warp {
        let (s, t) = match.earlierIsSource ? (a, b) : (b, a)
        let ks = Double(max(s.width, s.height)) / 240, kt = 240 / Double(max(t.width, t.height))
        func point(_ p: XY) -> XY {
            XY(match.alignment.map(SIMD2<Float>((p + 0.5) * ks), width: s.width, height: s.height)) * kt - 0.5
        }
        let o = point(.zero), x = point(XY(1, 0)) - o, y = point(XY(0, 1)) - o
        let m = simd_double3x3(columns: (SIMD3(x.x,x.y,0), SIMD3(y.x,y.y,0), SIMD3(o.x,o.y,1)))
        return Warp(match.earlierIsSource ? m : m.inverse)
    }

    static func corners(width w: Int, height h: Int, log: [Float], unit: Float) -> [SIMD2<Float>] {
        guard w >= 5, h >= 5 else { return [] }
        var result: [SIMD2<Float>] = []
        withUnsafeTemporaryAllocation(of: Float.self, capacity: w * h) { strBuf in
            strBuf.initialize(repeating: 0)
            let s = strBuf.baseAddress!
            log.withUnsafeBufferPointer { logBuf in
                let lg = logBuf.baseAddress!
                for y in 1..<(h - 1) {
                    let row = y * w
                    for x in 1..<(w - 1) {
                        let i = row &+ x, z = lg[i]
                        let xx = lg[i &+ 1] + lg[i &- 1] - 2 * z
                        let yy = lg[i &+ w] + lg[i &- w] - 2 * z
                        let xy = (lg[i &+ w &+ 1] + lg[i &- w &- 1] - lg[i &+ w &- 1] - lg[i &- w &+ 1]) * 0.25
                        let determinant = xx * yy - xy * xy
                        if determinant.isFinite && determinant > 0.0001 { s[i] = determinant }
                    }
                }
            }
            for y in 2..<(h - 2) {
                let row = y * w
                for x in 2..<(w - 2) {
                    let i = row &+ x, value = s[i]
                    guard value > 0 else { continue }
                    let up = i &- w, dn = i &+ w
                    if s[up &- 1] < value && s[up] < value && s[up &+ 1] < value
                        && s[i &- 1] < value && s[i &+ 1] < value
                        && s[dn &- 1] < value && s[dn] < value && s[dn &+ 1] < value {
                        let lx = s[i &- 1], hx = s[i &+ 1]
                        let px = (lx - hx) / (2 * (lx + hx - 2 * value))
                        let ly = s[up], hy = s[dn]
                        let py = (ly - hy) / (2 * (ly + hy - 2 * value))
                        result.append((SIMD2(Float(x), Float(y)) + 0.5 + SIMD2(px, py)) * unit)
                    }
                }
            }
        }
        return result
    }

    static func denseFeatures(_ level: Pyramid.Level, level l: Int, turns: Int, scale: Float, onTarget: Bool) -> Pyramid.DenseFeatures {
        let pts = level.corners
        let nPts = pts.count
        guard nPts > 0 else { return Pyramid.DenseFeatures(points: [], descriptors: []) }
        var outPoints: [SIMD2<Float>] = []
        outPoints.reserveCapacity(nPts)
        let unit = Float(1 << l), invUnit = 1 / unit
        let w = level.width, h = level.height, checksValid = level.hasInvalid
        let step = onTarget ? scale : 1
        let isAxisAligned = (!onTarget) || (turns & 3 == 0)

        let outDesc = [Float](unsafeUninitializedCapacity: nPts &* 25) { descBuf, initCount in
            let dOut = descBuf.baseAddress!
            var outCount = 0
            level.log.withUnsafeBufferPointer { logBuf in
                let lg = logBuf.baseAddress!
                if isAxisAligned {
                    let sInv = step * invUnit
                    let d0 = -2 * sInv, d1 = -sInv, d2: Float = 0, d3 = sInv, d4 = 2 * sInv
                    if !checksValid {
                        for p in pts {
                            let cx = p.x * invUnit - 0.5
                            let cy = p.y * invUnit - 0.5
                            let tx0 = Tap(cx + d0, count: w), tx4 = Tap(cx + d4, count: w)
                            let ty0 = Tap(cy + d0, count: h), ty4 = Tap(cy + d4, count: h)
                            guard tx0.valid, tx4.valid, ty0.valid, ty4.valid else { continue }
                            let tx1 = Tap(cx + d1, count: w), tx2 = Tap(cx + d2, count: w), tx3 = Tap(cx + d3, count: w)
                            let ty1 = Tap(cy + d1, count: h), ty2 = Tap(cy + d2, count: h), ty3 = Tap(cy + d3, count: h)
                            guard tx1.valid, tx2.valid, tx3.valid, ty1.valid, ty2.valid, ty3.valid else { continue }
                            let xLo0 = tx0.low, xHi0 = tx0.high, wx0 = tx0.weight
                            let xLo1 = tx1.low, xHi1 = tx1.high, wx1 = tx1.weight
                            let xLo2 = tx2.low, xHi2 = tx2.high, wx2 = tx2.weight
                            let xLo3 = tx3.low, xHi3 = tx3.high, wx3 = tx3.weight
                            let xLo4 = tx4.low, xHi4 = tx4.high, wx4 = tx4.weight
                            let vWx = SIMD4<Float>(wx0, wx1, wx2, wx3)
                            let vWx0 = SIMD4<Float>.one - vWx
                            let wx40 = 1 - wx4

                            @inline(__always) func sampleRow4(_ yt: Tap) -> (SIMD4<Float>, Float) {
                                let r0 = yt.low &* w, r1 = yt.high &* w
                                let wy = yt.weight, wy0 = 1 - wy
                                let lo0 = SIMD4<Float>(lg[r0 &+ xLo0], lg[r0 &+ xLo1], lg[r0 &+ xLo2], lg[r0 &+ xLo3])
                                let hi0 = SIMD4<Float>(lg[r0 &+ xHi0], lg[r0 &+ xHi1], lg[r0 &+ xHi2], lg[r0 &+ xHi3])
                                let lo1 = SIMD4<Float>(lg[r1 &+ xLo0], lg[r1 &+ xLo1], lg[r1 &+ xLo2], lg[r1 &+ xLo3])
                                let hi1 = SIMD4<Float>(lg[r1 &+ xHi0], lg[r1 &+ xHi1], lg[r1 &+ xHi2], lg[r1 &+ xHi3])
                                let top4 = vWx0 * lo0 + vWx * hi0
                                let bot4 = vWx0 * lo1 + vWx * hi1
                                let r4 = SIMD4<Float>(repeating: wy0) * top4 + SIMD4<Float>(repeating: wy) * bot4
                                let topL = wx40 * lg[r0 &+ xLo4] + wx4 * lg[r0 &+ xHi4]
                                let botL = wx40 * lg[r1 &+ xLo4] + wx4 * lg[r1 &+ xHi4]
                                return (r4, wy0 * topL + wy * botL)
                            }

                            let (row0, r04) = sampleRow4(ty0)
                            let (row1, r14) = sampleRow4(ty1)
                            let (row2, r24) = sampleRow4(ty2)
                            let (row3, r34) = sampleRow4(ty3)
                            let (row4, r44) = sampleRow4(ty4)
                            let col4 = SIMD4<Float>(r04, r14, r24, r34)
                            let sum = (row0 + row1 + row2 + row3 + row4 + col4).sum() + r44
                            let mean = sum * (1.0 / 25.0)
                            let vMean = SIMD4<Float>(repeating: mean)
                            let dRow0 = row0 - vMean
                            let dRow1 = row1 - vMean
                            let dRow2 = row2 - vMean
                            let dRow3 = row3 - vMean
                            let dRow4 = row4 - vMean
                            let dCol4 = col4 - vMean
                            let d44 = r44 - mean
                            let sq = ((dRow0 * dRow0 + dRow1 * dRow1) + (dRow2 * dRow2 + dRow3 * dRow3)
                                      + (dRow4 * dRow4 + dCol4 * dCol4)).sum() + d44 * d44
                            let norm = sqrt(sq)
                            guard norm > 0.15 else { continue }
                            outPoints.append(p)
                            let invNorm = 1.0 / norm
                            let vInv = SIMD4<Float>(repeating: invNorm)
                            let dst = dOut + outCount &* 25
                            UnsafeMutableRawPointer(dst).storeBytes(of: dRow0 * vInv, as: SIMD4<Float>.self)
                            dst[4] = dCol4.x * invNorm
                            UnsafeMutableRawPointer(dst + 5).storeBytes(of: dRow1 * vInv, as: SIMD4<Float>.self)
                            dst[9] = dCol4.y * invNorm
                            UnsafeMutableRawPointer(dst + 10).storeBytes(of: dRow2 * vInv, as: SIMD4<Float>.self)
                            dst[14] = dCol4.z * invNorm
                            UnsafeMutableRawPointer(dst + 15).storeBytes(of: dRow3 * vInv, as: SIMD4<Float>.self)
                            dst[19] = dCol4.w * invNorm
                            UnsafeMutableRawPointer(dst + 20).storeBytes(of: dRow4 * vInv, as: SIMD4<Float>.self)
                            dst[24] = d44 * invNorm
                            outCount &+= 1
                        }
                    } else {
                        withUnsafeTemporaryAllocation(of: Float.self, capacity: 28) { sampleBuf in
                            let sample = sampleBuf.baseAddress!
                            for p in pts {
                                let cx = p.x * invUnit - 0.5
                                let cy = p.y * invUnit - 0.5
                                let tx0 = Tap(cx + d0, count: w), tx4 = Tap(cx + d4, count: w)
                                let ty0 = Tap(cy + d0, count: h), ty4 = Tap(cy + d4, count: h)
                                guard tx0.valid, tx4.valid, ty0.valid, ty4.valid else { continue }
                                let tx1 = Tap(cx + d1, count: w), tx2 = Tap(cx + d2, count: w), tx3 = Tap(cx + d3, count: w)
                                let ty1 = Tap(cy + d1, count: h), ty2 = Tap(cy + d2, count: h), ty3 = Tap(cy + d3, count: h)
                                guard tx1.valid, tx2.valid, tx3.valid, ty1.valid, ty2.valid, ty3.valid else { continue }
                                let xTaps = (tx0, tx1, tx2, tx3, tx4)
                                let yTaps = (ty0, ty1, ty2, ty3, ty4)
                                var sum: Float = 0
                                @inline(__always) func evalRow(_ yt: Tap, _ rowIdx: Int) -> Bool {
                                    let r0 = yt.low &* w, r1 = yt.high &* w
                                    let wy = yt.weight, wy0 = 1 - wy
                                    @inline(__always) func evalCol(_ xt: Tap, _ k: Int) -> Bool {
                                        let wx = xt.weight, wx0 = 1 - wx
                                        let w00 = wx0 * wy0, w10 = wx * wy0, w01 = wx0 * wy, w11 = wx * wy
                                        var acc: Float = 0
                                        if w00 > 0 { let v = lg[r0 &+ xt.low]; if v.isNaN { return false }; acc += w00 * v }
                                        if w10 > 0 { let v = lg[r0 &+ xt.high]; if v.isNaN { return false }; acc += w10 * v }
                                        if w01 > 0 { let v = lg[r1 &+ xt.low]; if v.isNaN { return false }; acc += w01 * v }
                                        if w11 > 0 { let v = lg[r1 &+ xt.high]; if v.isNaN { return false }; acc += w11 * v }
                                        sample[k] = acc
                                        sum += acc
                                        return true
                                    }
                                    let base = rowIdx &* 5
                                    return evalCol(xTaps.0, base) && evalCol(xTaps.1, base &+ 1) && evalCol(xTaps.2, base &+ 2)
                                        && evalCol(xTaps.3, base &+ 3) && evalCol(xTaps.4, base &+ 4)
                                }
                                guard evalRow(yTaps.0, 0) && evalRow(yTaps.1, 1) && evalRow(yTaps.2, 2)
                                    && evalRow(yTaps.3, 3) && evalRow(yTaps.4, 4) else { continue }
                                let mean = sum * (1.0 / 25.0)
                                let vMean = SIMD4<Float>(repeating: mean)
                                let v0 = UnsafeRawPointer(sample).loadUnaligned(as: SIMD4<Float>.self) - vMean
                                let v1 = UnsafeRawPointer(sample + 4).loadUnaligned(as: SIMD4<Float>.self) - vMean
                                let v2 = UnsafeRawPointer(sample + 8).loadUnaligned(as: SIMD4<Float>.self) - vMean
                                let v3 = UnsafeRawPointer(sample + 12).loadUnaligned(as: SIMD4<Float>.self) - vMean
                                let v4 = UnsafeRawPointer(sample + 16).loadUnaligned(as: SIMD4<Float>.self) - vMean
                                let v5 = UnsafeRawPointer(sample + 20).loadUnaligned(as: SIMD4<Float>.self) - vMean
                                let s24 = sample[24] - mean
                                let sq = (v0 * v0 + v1 * v1 + v2 * v2 + v3 * v3 + v4 * v4 + v5 * v5).sum() + s24 * s24
                                let norm = sqrt(sq)
                                guard norm > 0.15 else { continue }
                                outPoints.append(p)
                                let vInv = SIMD4<Float>(repeating: 1.0 / norm)
                                let dst = dOut + outCount &* 25
                                UnsafeMutableRawPointer(dst).storeBytes(of: v0 * vInv, as: SIMD4<Float>.self)
                                UnsafeMutableRawPointer(dst + 4).storeBytes(of: v1 * vInv, as: SIMD4<Float>.self)
                                UnsafeMutableRawPointer(dst + 8).storeBytes(of: v2 * vInv, as: SIMD4<Float>.self)
                                UnsafeMutableRawPointer(dst + 12).storeBytes(of: v3 * vInv, as: SIMD4<Float>.self)
                                UnsafeMutableRawPointer(dst + 16).storeBytes(of: v4 * vInv, as: SIMD4<Float>.self)
                                UnsafeMutableRawPointer(dst + 20).storeBytes(of: v5 * vInv, as: SIMD4<Float>.self)
                                dst[24] = s24 / norm
                                outCount &+= 1
                            }
                        }
                    }
                } else {
                    withUnsafeTemporaryAllocation(of: SIMD2<Float>.self, capacity: 25) { offBuf in
                        var idx = 0
                        for y in -2...2 {
                            for x in -2...2 {
                                let delta = SIMD2<Float>(Float(x), Float(y))
                                offBuf[idx] = Alignment.turned(delta, turns: turns, size: .zero) * scale
                                idx &+= 1
                            }
                        }
                        let offs = offBuf.baseAddress!
                        withUnsafeTemporaryAllocation(of: Float.self, capacity: 28) { sampleBuf in
                            let sample = sampleBuf.baseAddress!
                            for p in pts {
                                var sum: Float = 0
                                var ok = true
                                for k in 0..<25 {
                                    let q = p + offs[k]
                                    let tx = Tap(q.x * invUnit - 0.5, count: w)
                                    let ty = Tap(q.y * invUnit - 0.5, count: h)
                                    guard tx.valid, ty.valid,
                                          let v = read(lg, width: w, x: tx, y: ty, checksValid: checksValid)
                                    else { ok = false; break }
                                    sample[k] = v
                                    sum += v
                                }
                                guard ok else { continue }
                                let mean = sum / 25
                                var sq: Float = 0
                                for k in 0..<25 {
                                    let d = sample[k] - mean
                                    sample[k] = d
                                    sq += d * d
                                }
                                let norm = sqrt(sq)
                                guard norm > 0.15 else { continue }
                                outPoints.append(p)
                                let dst = dOut + outCount &* 25
                                for k in 0..<25 { dst[k] = sample[k] / norm }
                                outCount &+= 1
                            }
                        }
                    }
                }
            }
            initCount = outCount &* 25
        }
        return Pyramid.DenseFeatures(points: outPoints, descriptors: outDesc)
    }

    static func denseRegistration(_ match: Match, a: Pyramid, b: Pyramid) -> Registration? {
        let (s, t) = match.earlierIsSource ? (a, b) : (b, a)
        let target = t.levels[match.targetLevel], alignment = match.alignment
        let sScale = 240 / Double(max(s.width, s.height)), tScale = 240 / Double(max(t.width, t.height))
        let first = s.baseFeatures
        let second = (match.targetLevel == 0 && alignment.turns == 0 && alignment.scale == 1)
            ? t.baseFeatures
            : denseFeatures(target, level: match.targetLevel, turns: alignment.turns, scale: alignment.scale, onTarget: true)
        let nFirst = first.points.count, nSecond = second.points.count
        guard nFirst > 0, nSecond > 0 else { return nil }
        struct Choice {
            var best = -1, distance = Float.infinity, runnerUp = Float.infinity
            @inline(__always)
            mutating func offer(_ i: Int, _ d: Float) {
                if d < distance { runnerUp = distance; best = i; distance = d }
                else if d < runnerUp { runnerUp = d }
            }
            var distinct: Bool { best >= 0 && distance < 0.15 && distance < 0.75 * runnerUp }
        }
        let radius = 4 * alignment.scale, r2 = radius * radius
        let sW = s.width, sH = s.height
        let tH = target.height, tW = target.width
        let tInvUnit = 1.0 / Float(1 << match.targetLevel)
        let nBins = 16
        let xBinScale = Float(nBins) * tInvUnit / Float(max(1, tW))
        let totalCells = tH &* nBins
        let srcSize = SIMD2(Float(sW), Float(sH))
        let halfTurned = alignment.turnedSize(sW, sH) * 0.5
        let alScale = alignment.scale, alCentre = alignment.centre, alTurns3 = alignment.turns & 3
        var pairs: [Correspondence] = []
        withUnsafeTemporaryAllocation(of: Choice.self, capacity: nFirst &+ nSecond) { choiceBuf in
            withUnsafeTemporaryAllocation(of: Int32.self, capacity: totalCells &+ 1) { cellBuf in
                let fb = choiceBuf.baseAddress!
                let bb = fb + nFirst
                for i in 0..<(nFirst &+ nSecond) { (fb + i).initialize(to: Choice()) }
                let cellStart = cellBuf.baseAddress!
                first.points.withUnsafeBufferPointer { fPts in
                    first.descriptors.withUnsafeBufferPointer { fDesc in
                        second.points.withUnsafeBufferPointer { sPts in
                            second.descriptors.withUnsafeBufferPointer { sDesc in
                                let fp = fPts.baseAddress!, fd = fDesc.baseAddress!
                                let sp = sPts.baseAddress!, sd = sDesc.baseAddress!
                                // second.points are ordered by strictly non-decreasing (row, x)
                                var curCell = 0
                                cellStart[0] = 0
                                for j in 0..<nSecond {
                                    let g = sp[j]
                                    let r = min(tH &- 1, max(0, Int(g.y * tInvUnit)))
                                    let bx = min(nBins &- 1, max(0, Int(g.x * xBinScale)))
                                    let cell = r &* nBins &+ bx
                                    while curCell < cell {
                                        curCell &+= 1
                                        cellStart[curCell] = Int32(j)
                                    }
                                }
                                while curCell < totalCells {
                                    curCell &+= 1
                                    cellStart[curCell] = Int32(nSecond)
                                }
                                for i in 0..<nFirst {
                                    let p0 = fp[i]
                                    let tp: SIMD2<Float>
                                    switch alTurns3 {
                                    case 1: tp = SIMD2(srcSize.y - p0.y, p0.x)
                                    case 2: tp = SIMD2(srcSize.x - p0.x, srcSize.y - p0.y)
                                    case 3: tp = SIMD2(p0.y, srcSize.x - p0.x)
                                    default: tp = p0
                                    }
                                    let at = alCentre + alScale * (tp - halfTurned)
                                    let atX = at.x, atY = at.y
                                    let rLo = max(0, Int(floor((atY - radius) * tInvUnit)))
                                    let rHi = min(tH &- 1, Int(floor((atY + radius) * tInvUnit)))
                                    guard rLo <= rHi else { continue }
                                    let xMin = atX - radius, xMax = atX + radius
                                    let bxLo = min(nBins &- 1, max(0, Int(floor(xMin * xBinScale))))
                                    let bxHi = min(nBins &- 1, max(0, Int(floor(xMax * xBinScale))))
                                    guard bxLo <= bxHi else { continue }
                                    let fdRow = fd + i &* 25
                                    let f0 = UnsafeRawPointer(fdRow).loadUnaligned(as: SIMD4<Float>.self)
                                    let f1 = UnsafeRawPointer(fdRow + 4).loadUnaligned(as: SIMD4<Float>.self)
                                    let f2 = UnsafeRawPointer(fdRow + 8).loadUnaligned(as: SIMD4<Float>.self)
                                    let f3 = UnsafeRawPointer(fdRow + 12).loadUnaligned(as: SIMD4<Float>.self)
                                    let f4 = UnsafeRawPointer(fdRow + 16).loadUnaligned(as: SIMD4<Float>.self)
                                    let f5 = UnsafeRawPointer(fdRow + 20).loadUnaligned(as: SIMD4<Float>.self)
                                    let f24 = fdRow[24]
                                    var fBest = -1, fDist = Float.infinity, fRun = Float.infinity
                                    for r in rLo...rHi {
                                        let rowCell = r &* nBins
                                        let rStart = Int(cellStart[rowCell &+ bxLo])
                                        let rEnd = Int(cellStart[rowCell &+ bxHi &+ 1])
                                        if rStart >= rEnd { continue }
                                        for j in rStart..<rEnd {
                                            let g = sp[j]
                                            let dx = atX - g.x
                                            let dy = atY - g.y
                                            if dx * dx + dy * dy < r2 {
                                                let sdRow = sd + j &* 25
                                                let a0 = f0 * UnsafeRawPointer(sdRow).loadUnaligned(as: SIMD4<Float>.self)
                                                    + f1 * UnsafeRawPointer(sdRow + 4).loadUnaligned(as: SIMD4<Float>.self)
                                                let a1 = f2 * UnsafeRawPointer(sdRow + 8).loadUnaligned(as: SIMD4<Float>.self)
                                                    + f3 * UnsafeRawPointer(sdRow + 12).loadUnaligned(as: SIMD4<Float>.self)
                                                let a2 = f4 * UnsafeRawPointer(sdRow + 16).loadUnaligned(as: SIMD4<Float>.self)
                                                    + f5 * UnsafeRawPointer(sdRow + 20).loadUnaligned(as: SIMD4<Float>.self)
                                                let dot = (a0 + a1 + a2).sum() + f24 * sdRow[24]
                                                let distance = max(0, 1 - dot)
                                                if distance < fDist { fRun = fDist; fBest = j; fDist = distance }
                                                else if distance < fRun { fRun = distance }
                                                bb[j].offer(i, distance)
                                            }
                                        }
                                    }
                                    fb[i] = Choice(best: fBest, distance: fDist, runnerUp: fRun)
                                }
                                for i in 0..<nFirst {
                                    let choice = fb[i], j = choice.best
                                    guard choice.distinct, bb[j].distinct, bb[j].best == i else { continue }
                                    let p = XY(fp[i]) * sScale - 0.5, q = XY(sp[j]) * tScale - 0.5
                                    pairs.append(match.earlierIsSource ? (p, q) : (q, p))
                                }
                            }
                        }
                    }
                }
            }
        }
        return registration(pairs, sizeA: rasterSize(a), sizeB: rasterSize(b), seed: warp(match, a: a, b: b))
    }

    struct Patches {
        var a: [SIMD3<Float>] = []
        var b: [SIMD3<Float>] = []
        var tiles: [Int] = []
        var basesA: [Float] = []
        var basesB: [Float] = []
    }

    @inline(__always)
    private static func localBaseFast(_ log: UnsafePointer<Float>, width: Int, height: Int, index i: Int) -> Float {
        let center = log[i]
        var sum = center, weight: Float = 1
        let y = i / width
        let x = i &- y &* width
        if x > 0 {
            let v = log[i &- 1]
            if v.isFinite { let d = v - center; let w = 1 / (1 + 4 * d * d); sum += w * v; weight += w }
        }
        if x &+ 1 < width {
            let v = log[i &+ 1]
            if v.isFinite { let d = v - center; let w = 1 / (1 + 4 * d * d); sum += w * v; weight += w }
        }
        if y > 0 {
            let v = log[i &- width]
            if v.isFinite { let d = v - center; let w = 1 / (1 + 4 * d * d); sum += w * v; weight += w }
        }
        if y &+ 1 < height {
            let v = log[i &+ width]
            if v.isFinite { let d = v - center; let w = 1 / (1 + 4 * d * d); sum += w * v; weight += w }
        }
        return sum / weight - log2(Float(0.18))
    }

    @inline(__always)
    private static func selectNth(_ values: UnsafeMutablePointer<Float>, count: Int, k: Int) -> Float {
        var low = 0, high = count &- 1
        while low < high {
            let pivot = values[(low &+ high) >> 1]
            var i = low, j = high
            while i <= j {
                while values[i] < pivot { i &+= 1 }
                while values[j] > pivot { j &-= 1 }
                if i <= j {
                    let t = values[i]; values[i] = values[j]; values[j] = t
                    i &+= 1; j &-= 1
                }
            }
            if k <= j { high = j } else if k >= i { low = i } else { break }
        }
        return values[k]
    }

    private static func measuredShiftFast(a aPtr: UnsafePointer<SIMD3<Float>>,
                                          b bPtr: UnsafePointer<SIMD3<Float>>,
                                          tiles tPtr: UnsafePointer<UInt8>,
                                          count n: Int,
                                          expected: Float) -> (light: Float, cast: SIMD2<Float>)? {
        guard n >= 16 else { return nil }
        return withUnsafeTemporaryAllocation(of: Float.self, capacity: n &* 4) { lumaBuf -> (light: Float, cast: SIMD2<Float>)? in
            withUnsafeTemporaryAllocation(of: Int32.self, capacity: n &+ 34) { idxBuf -> (light: Float, cast: SIMD2<Float>)? in
                let logIn = lumaBuf.baseAddress!
                let logOut = logIn + n &* 2
                let resFlat = logIn // reused after vvlog2f
                let validTile = idxBuf.baseAddress!
                let counts = validTile + n
                let offsets = counts + 17
                for t in 0..<16 { counts[t] = 0 }

                var validCount = 0
                for i in 0..<n {
                    let a = aPtr[i], b = bPtr[i]
                    let ya = simd_dot(a, Rec2020.luma), yb = simd_dot(b, Rec2020.luma)
                    if ya > 0 && yb > 0 && ya.isFinite && yb.isFinite {
                        let o = validCount &* 2
                        logIn[o] = ya
                        logIn[o &+ 1] = yb
                        let t = Int(tPtr[i])
                        validTile[validCount] = Int32(t)
                        counts[t] &+= 1
                        validCount &+= 1
                    }
                }
                var activeTileCount = 0
                var totalOff: Int32 = 0
                for t in 0..<16 {
                    offsets[t] = totalOff
                    totalOff &+= counts[t]
                    if counts[t] >= 4 { activeTileCount &+= 1 }
                }
                offsets[16] = totalOff
                guard activeTileCount >= 4 else { return nil }

                var nLog = Int32(validCount &* 2)
                vvlog2f(logOut, logIn, &nLog)

                // Scatter residuals into per-tile contiguous slices in resFlat
                var cursors = (Int32(0), Int32(0), Int32(0), Int32(0), Int32(0), Int32(0), Int32(0), Int32(0),
                               Int32(0), Int32(0), Int32(0), Int32(0), Int32(0), Int32(0), Int32(0), Int32(0))
                withUnsafeMutablePointer(to: &cursors) { cTuple in
                    cTuple.withMemoryRebound(to: Int32.self, capacity: 16) { cur in
                        for t in 0..<16 { cur[t] = offsets[t] }
                        for i in 0..<validCount {
                            let t = Int(validTile[i])
                            let pos = Int(cur[t])
                            cur[t] = Int32(pos &+ 1)
                            let o = i &* 2
                            resFlat[pos] = logOut[o &+ 1] - logOut[o] - expected
                        }
                    }
                }

                // Compute per-tile medians (on a copy? No: we only need |res - middle| afterwards, order doesn't matter!)
                var shifts = (Float(0), Float(0), Float(0), Float(0), Float(0), Float(0), Float(0), Float(0),
                              Float(0), Float(0), Float(0), Float(0), Float(0), Float(0), Float(0), Float(0))
                var middle: Float = 0
                let shiftsOK: Bool = withUnsafeMutablePointer(to: &shifts) { sTuple in
                    sTuple.withMemoryRebound(to: Float.self, capacity: 16) { sPtr in
                        var sCount = 0
                        for t in 0..<16 {
                            let cnt = Int(counts[t])
                            guard cnt >= 4 else { continue }
                            let base = resFlat + Int(offsets[t])
                            let med = median(of: UnsafeMutableBufferPointer(start: base, count: cnt))
                            if abs(med) > 0.33 { return false }
                            sPtr[sCount] = med
                            sCount &+= 1
                        }
                        middle = median(of: UnsafeMutableBufferPointer(start: sPtr, count: sCount))
                        return abs(middle) <= 1.0 / 3
                    }
                }
                guard shiftsOK else { return nil }

                for t in 0..<16 {
                    let cnt = Int(counts[t])
                    guard cnt >= 4 else { continue }
                    let base = resFlat + Int(offsets[t])
                    for k in 0..<cnt { base[k] = abs(base[k] - middle) }
                    let p80Idx = Int(ceil(0.8 * Double(cnt))) &- 1
                    if selectNth(base, count: cnt, k: p80Idx) > 0.33 { return nil }
                }

                // Now chromatic check on active luminance tiles
                return withUnsafeTemporaryAllocation(of: Float.self, capacity: n &* 6) { cInBuf in
                    withUnsafeTemporaryAllocation(of: Float.self, capacity: n &* 6) { cOutBuf in
                        let cIn = cInBuf.baseAddress!
                        let cOut = cOutBuf.baseAddress!
                        var cCounts = (Int32(0), Int32(0), Int32(0), Int32(0), Int32(0), Int32(0), Int32(0), Int32(0),
                                       Int32(0), Int32(0), Int32(0), Int32(0), Int32(0), Int32(0), Int32(0), Int32(0))
                        var cOffsets = (Int32(0), Int32(0), Int32(0), Int32(0), Int32(0), Int32(0), Int32(0), Int32(0),
                                        Int32(0), Int32(0), Int32(0), Int32(0), Int32(0), Int32(0), Int32(0), Int32(0))
                        return withUnsafeMutablePointer(to: &cCounts) { ccTuple in
                            ccTuple.withMemoryRebound(to: Int32.self, capacity: 16) { cc in
                                withUnsafeMutablePointer(to: &cOffsets) { coTuple in
                                    coTuple.withMemoryRebound(to: Int32.self, capacity: 16) { co in
                                        var cValid = 0
                                        for i in 0..<n {
                                            let a = aPtr[i], b = bPtr[i]
                                            let ya = simd_dot(a, Rec2020.luma), yb = simd_dot(b, Rec2020.luma)
                                            guard ya > 0, yb > 0, ya.isFinite, yb.isFinite,
                                                  a.min() > 0, b.min() > 0, a.max().isFinite, b.max().isFinite else { continue }
                                            let t = Int(tPtr[i])
                                            guard counts[t] >= 4 else { continue }
                                            let o = cValid &* 6
                                            cIn[o] = a.x; cIn[o &+ 1] = a.y; cIn[o &+ 2] = a.z
                                            cIn[o &+ 3] = b.x; cIn[o &+ 4] = b.y; cIn[o &+ 5] = b.z
                                            validTile[cValid] = Int32(t)
                                            cc[t] &+= 1
                                            cValid &+= 1
                                        }
                                        var chromTiles = 0
                                        var off: Int32 = 0
                                        for t in 0..<16 {
                                            co[t] = off
                                            off &+= cc[t]
                                            if counts[t] >= 4 && cc[t] >= 4 { chromTiles &+= 1 }
                                        }
                                        guard chromTiles >= 4 else { return nil }
                                        var nCLog = Int32(cValid &* 6)
                                        vvlog2f(cOut, cIn, &nCLog)

                                        // Reuse cIn for redFlat [0..<cValid] and greenFlat [cValid..<2*cValid]
                                        let redFlat = cIn
                                        let grnFlat = cIn + cValid
                                        var cCur = (Int32(0), Int32(0), Int32(0), Int32(0), Int32(0), Int32(0), Int32(0), Int32(0),
                                                    Int32(0), Int32(0), Int32(0), Int32(0), Int32(0), Int32(0), Int32(0), Int32(0))
                                        withUnsafeMutablePointer(to: &cCur) { curTuple in
                                            curTuple.withMemoryRebound(to: Int32.self, capacity: 16) { cur in
                                                for t in 0..<16 { cur[t] = co[t] }
                                                for i in 0..<cValid {
                                                    let t = Int(validTile[i])
                                                    let pos = Int(cur[t])
                                                    cur[t] = Int32(pos &+ 1)
                                                    let o = i &* 6
                                                    let dx = cOut[o &+ 3] - cOut[o]
                                                    let dy = cOut[o &+ 4] - cOut[o &+ 1]
                                                    let dz = cOut[o &+ 5] - cOut[o &+ 2]
                                                    redFlat[pos] = dx - dz
                                                    grnFlat[pos] = dy - (dx + dz) * 0.5
                                                }
                                            }
                                        }
                                        var rsBuf = (Float(0), Float(0), Float(0), Float(0), Float(0), Float(0), Float(0), Float(0),
                                                     Float(0), Float(0), Float(0), Float(0), Float(0), Float(0), Float(0), Float(0))
                                        var gsBuf = (Float(0), Float(0), Float(0), Float(0), Float(0), Float(0), Float(0), Float(0),
                                                     Float(0), Float(0), Float(0), Float(0), Float(0), Float(0), Float(0), Float(0))
                                        return withUnsafeMutablePointer(to: &rsBuf) { rTuple in
                                            rTuple.withMemoryRebound(to: Float.self, capacity: 16) { rs in
                                                withUnsafeMutablePointer(to: &gsBuf) { gTuple in
                                                    gTuple.withMemoryRebound(to: Float.self, capacity: 16) { gs in
                                                        var mCount = 0
                                                        for t in 0..<16 {
                                                            let cnt = Int(cc[t])
                                                            guard counts[t] >= 4 && cnt >= 4 else { continue }
                                                            let base = Int(co[t])
                                                            rs[mCount] = median(of: UnsafeMutableBufferPointer(start: redFlat + base, count: cnt))
                                                            gs[mCount] = median(of: UnsafeMutableBufferPointer(start: grnFlat + base, count: cnt))
                                                            mCount &+= 1
                                                        }
                                                        // Copy for median since median(of:) mutates in place, or check after (order doesn't matter!)
                                                        let rb = median(of: UnsafeMutableBufferPointer(start: rs, count: mCount))
                                                        let gm = median(of: UnsafeMutableBufferPointer(start: gs, count: mCount))
                                                        guard abs(rb) <= 0.20, abs(gm) <= 0.15 else { return nil }
                                                        for i in 0..<mCount {
                                                            let rv = rs[i], gv = gs[i]
                                                            if abs(rv - rb) > 0.12 || abs(rv) > 0.12 || abs(gv - gm) > 0.10 || abs(gv) > 0.10 {
                                                                return nil
                                                            }
                                                        }
                                                        func supported(_ ptr: UnsafePointer<Float>, _ count: Int, _ center: Float) -> Float {
                                                            guard abs(center) >= 0.005, abs(center) <= 0.05, count >= 14 else { return 0 }
                                                            var c = 0
                                                            for i in 0..<count where ptr[i] * center > 0 { c &+= 1 }
                                                            return c >= 14 ? center : 0
                                                        }
                                                        return (middle + expected, SIMD2(supported(rs, mCount, rb), supported(gs, mCount, gm)))
                                                    }
                                                }
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    static func patches(_ r: Registration, _ a: Pyramid, _ b: Pyramid, sizeA: XY, sizeB: XY) -> Patches {
        let (s, t) = r.tightB ? (a, b) : (b, a)
        let (ss, ts) = r.tightB ? (sizeA, sizeB) : (sizeB, sizeA)
        let w = r.tightB ? r.warp : Warp(r.warp.m.inverse)
        let sg = XY(Double(s.width), Double(s.height)), tg = XY(Double(t.width), Double(t.height))
        let middle = ss / 2 - 0.5, o = w.apply(middle)
        let zoom = simd_distance(o, w.apply(middle + XY(ss.x / sg.x, 0))) * tg.x / ts.x
        guard zoom.isFinite, zoom >= 0.5, zoom <= 4.2 else { return Patches() }
        let l = level(for: Float(zoom), in: t, above: 0)
        let sLevel = s.levels[0]
        let tLevel = t.levels[l]
        let unit = Float(1 << l), invUnit = 1.0 / unit
        let tW = tLevel.width, tH = tLevel.height, tHasInv = tLevel.hasInvalid
        let sW = sLevel.width, sH = sLevel.height
        var result = Patches()
        let maxCells = sLevel.cells.count
        result.a.reserveCapacity(maxCells)
        result.b.reserveCapacity(maxCells)
        result.tiles.reserveCapacity(maxCells)
        result.basesA.reserveCapacity(maxCells)
        result.basesB.reserveCapacity(maxCells)
        sLevel.cells.withUnsafeBufferPointer { cellsBuf in
            sLevel.rgb.withUnsafeBufferPointer { sRgbBuf in
                sLevel.log.withUnsafeBufferPointer { sLogBuf in
                    tLevel.log.withUnsafeBufferPointer { tLogBuf in
                        tLevel.rgb.withUnsafeBufferPointer { tRgbBuf in
                            let cells = cellsBuf.baseAddress!, sRgb = sRgbBuf.baseAddress!, sLog = sLogBuf.baseAddress!
                            let tLog = tLogBuf.baseAddress!, tRgb = tRgbBuf.baseAddress!
                            let tsX = ts.x, tsY = ts.y
                            let tightB = r.tightB
                            for ci in 0..<maxCells {
                                let cell = cells[ci]
                                let p = XY(cell.point) / sg * ss - 0.5
                                let q = w.apply(p)
                                guard q.x.isFinite, q.y.isFinite, q.x >= 0, q.y >= 0, tsX - q.x > 1, tsY - q.y > 1 else { continue }
                                let target = SIMD2<Float>((q + 0.5) / ts * tg)
                                let xt = Tap(target.x * invUnit - 0.5, count: tW)
                                let yt = Tap(target.y * invUnit - 0.5, count: tH)
                                guard xt.valid, yt.valid else { continue }
                                let wx = xt.weight, wy = yt.weight
                                let w00 = (1 - wx) * (1 - wy), w10 = wx * (1 - wy), w01 = (1 - wx) * wy, w11 = wx * wy
                                let r0 = yt.low &* tW, r1 = yt.high &* tW
                                if tHasInv {
                                    if (w00 > 0 && tLog[r0 &+ xt.low].isNaN)
                                        || (w10 > 0 && tLog[r0 &+ xt.high].isNaN)
                                        || (w01 > 0 && tLog[r1 &+ xt.low].isNaN)
                                        || (w11 > 0 && tLog[r1 &+ xt.high].isNaN) { continue }
                                }
                                var yRgb = SIMD3<Float>.zero
                                if w00 > 0 { yRgb += w00 * tRgb[r0 &+ xt.low] }
                                if w10 > 0 { yRgb += w10 * tRgb[r0 &+ xt.high] }
                                if w01 > 0 { yRgb += w01 * tRgb[r1 &+ xt.low] }
                                if w11 > 0 { yRgb += w11 * tRgb[r1 &+ xt.high] }
                                let xRgb = sRgb[cell.index]
                                result.a.append(tightB ? xRgb : yRgb)
                                result.b.append(tightB ? yRgb : xRgb)
                                result.tiles.append(tile(q, size: ts))
                                let pbase = localBaseFast(sLog, width: sW, height: sH, index: cell.index)
                                let tx = min(tW &- 1, Int(target.x * invUnit)), ty = min(tH &- 1, Int(target.y * invUnit))
                                let qbase = localBaseFast(tLog, width: tW, height: tH, index: ty &* tW &+ tx)
                                result.basesA.append(tightB ? pbase : qbase)
                                result.basesB.append(tightB ? qbase : pbase)
                            }
                        }
                    }
                }
            }
        }
        return result
    }

    static func measuredShift(_ samples: Patches, expected: Float) -> (light: Float, cast: SIMD2<Float>)? {
        let n = samples.tiles.count
        guard n >= 16 else { return nil }
        return samples.a.withUnsafeBufferPointer { aBuf in
            samples.b.withUnsafeBufferPointer { bBuf in
                samples.tiles.withUnsafeBufferPointer { tBuf in
                    withUnsafeTemporaryAllocation(of: UInt8.self, capacity: n) { u8Buf in
                        let dst = u8Buf.baseAddress!, src = tBuf.baseAddress!
                        for i in 0..<n { dst[i] = UInt8(truncatingIfNeeded: src[i]) }
                        return measuredShiftFast(a: aBuf.baseAddress!, b: bBuf.baseAddress!, tiles: dst, count: n, expected: expected)
                    }
                }
            }
        }
    }

    static func verified(_ r: Registration, a: Side, b: Side, sizeA: XY, sizeB: XY, limit: Int) -> SequenceAims.Link? {
        guard limit > 0, let ei = a.info.sceneEV100, let ej = b.info.sceneEV100, ei.isFinite, ej.isFinite else { return nil }
        let expected = Float(ei - ej)
        let tightB = r.tightB
        let (s, t) = tightB ? (a.pyramid, b.pyramid) : (b.pyramid, a.pyramid)
        let (ss, ts) = tightB ? (sizeA, sizeB) : (sizeB, sizeA)
        let w = tightB ? r.warp : Warp(r.warp.m.inverse)
        let sg = XY(Double(s.width), Double(s.height)), tg = XY(Double(t.width), Double(t.height))
        let middle = ss / 2 - 0.5, o = w.apply(middle)
        let zoom = simd_distance(o, w.apply(middle + XY(ss.x / sg.x, 0))) * tg.x / ts.x
        guard zoom.isFinite, zoom >= 0.5, zoom <= 4.2 else { return nil }
        let l = level(for: Float(zoom), in: t, above: 0)
        let sLevel = s.levels[0]
        let tLevel = t.levels[l]
        let maxCells = sLevel.cells.count
        guard maxCells >= 16 else { return nil }
        let unit = Float(1 << l), invUnit = 1.0 / unit
        let tW = tLevel.width, tH = tLevel.height, tHasInv = tLevel.hasInvalid
        let sW = sLevel.width, sH = sLevel.height

        return withUnsafeTemporaryAllocation(of: SIMD3<Float>.self, capacity: maxCells &* 2) { rgbBuf in
            withUnsafeTemporaryAllocation(of: UInt8.self, capacity: maxCells) { tileBuf in
                withUnsafeTemporaryAllocation(of: Int32.self, capacity: maxCells &* 2) { idxBuf in
                    let aPtr = rgbBuf.baseAddress!
                    let bPtr = aPtr + maxCells
                    let tPtr = tileBuf.baseAddress!
                    let sIdxPtr = idxBuf.baseAddress!
                    let tIdxPtr = sIdxPtr + maxCells

                    var count = 0
                    sLevel.cells.withUnsafeBufferPointer { cellsBuf in
                        sLevel.rgb.withUnsafeBufferPointer { sRgbBuf in
                            tLevel.log.withUnsafeBufferPointer { tLogBuf in
                                tLevel.rgb.withUnsafeBufferPointer { tRgbBuf in
                                    let cells = cellsBuf.baseAddress!, sRgb = sRgbBuf.baseAddress!
                                    let tLog = tLogBuf.baseAddress!, tRgb = tRgbBuf.baseAddress!
                                    let tsX = ts.x, tsY = ts.y
                                    for ci in 0..<maxCells {
                                        let cell = cells[ci]
                                        let p = XY(cell.point) / sg * ss - 0.5
                                        let q = w.apply(p)
                                        guard q.x.isFinite, q.y.isFinite, q.x >= 0, q.y >= 0, tsX - q.x > 1, tsY - q.y > 1 else { continue }
                                        let target = SIMD2<Float>((q + 0.5) / ts * tg)
                                        let xt = Tap(target.x * invUnit - 0.5, count: tW)
                                        let yt = Tap(target.y * invUnit - 0.5, count: tH)
                                        guard xt.valid, yt.valid else { continue }
                                        let wx = xt.weight, wy = yt.weight
                                        let w00 = (1 - wx) * (1 - wy), w10 = wx * (1 - wy), w01 = (1 - wx) * wy, w11 = wx * wy
                                        let r0 = yt.low &* tW, r1 = yt.high &* tW
                                        if tHasInv {
                                            if (w00 > 0 && tLog[r0 &+ xt.low].isNaN)
                                                || (w10 > 0 && tLog[r0 &+ xt.high].isNaN)
                                                || (w01 > 0 && tLog[r1 &+ xt.low].isNaN)
                                                || (w11 > 0 && tLog[r1 &+ xt.high].isNaN) { continue }
                                        }
                                        var yRgb = SIMD3<Float>.zero
                                        if w00 > 0 { yRgb += w00 * tRgb[r0 &+ xt.low] }
                                        if w10 > 0 { yRgb += w10 * tRgb[r0 &+ xt.high] }
                                        if w01 > 0 { yRgb += w01 * tRgb[r1 &+ xt.low] }
                                        if w11 > 0 { yRgb += w11 * tRgb[r1 &+ xt.high] }
                                        let xRgb = sRgb[cell.index]
                                        aPtr[count] = tightB ? xRgb : yRgb
                                        bPtr[count] = tightB ? yRgb : xRgb
                                        tPtr[count] = UInt8(truncatingIfNeeded: tile(q, size: ts))
                                        sIdxPtr[count] = Int32(cell.index)
                                        let tx = min(tW &- 1, Int(target.x * invUnit)), ty = min(tH &- 1, Int(target.y * invUnit))
                                        tIdxPtr[count] = Int32(ty &* tW &+ tx)
                                        count &+= 1
                                    }
                                }
                            }
                        }
                    }

                    guard let change = measuredShiftFast(a: aPtr, b: bPtr, tiles: tPtr, count: count, expected: expected) else { return nil }
                    let ids = spread(count, limit)
                    let outN = ids.count
                    var earlierSamples: [SIMD3<Float>] = []
                    var laterSamples: [SIMD3<Float>] = []
                    var regions: [Int] = []
                    var earlierBases: [Float] = []
                    var laterBases: [Float] = []
                    earlierSamples.reserveCapacity(outN)
                    laterSamples.reserveCapacity(outN)
                    regions.reserveCapacity(outN)
                    earlierBases.reserveCapacity(outN)
                    laterBases.reserveCapacity(outN)
                    sLevel.log.withUnsafeBufferPointer { sLogBuf in
                        tLevel.log.withUnsafeBufferPointer { tLogBuf in
                            let sLog = sLogBuf.baseAddress!, tLog = tLogBuf.baseAddress!
                            for id in ids {
                                earlierSamples.append(aPtr[id])
                                laterSamples.append(bPtr[id])
                                regions.append(Int(tPtr[id]))
                                let pb = localBaseFast(sLog, width: sW, height: sH, index: Int(sIdxPtr[id]))
                                let qb = localBaseFast(tLog, width: tW, height: tH, index: Int(tIdxPtr[id]))
                                earlierBases.append(tightB ? pb : qb)
                                laterBases.append(tightB ? qb : pb)
                            }
                        }
                    }
                    var link = SequenceAims.Link(earlier: a.index, later: b.index, shift: change.light, lightChange: change.light - expected,
                                                 confidence: r.confidence, overlap: r.overlap, correlation: r.confidence,
                                                 earlierSamples: earlierSamples, laterSamples: laterSamples,
                                                 weights: [Float](repeating: 1, count: outN))
                    link.regions = regions
                    link.castChange = change.cast
                    link.earlierBaseStops = earlierBases
                    link.laterBaseStops = laterBases
                    return link
                }
            }
        }
    }
}

extension SequenceEvidence {
    struct SparseWindow {
        static let reach = 12
        struct Entry {
            let raster: SequenceRaster
            let features: SceneColorFeatures
        }
        private var entries: [Int: Entry] = [:]
        private var absent = Set<Int>()
        private(set) var peakBytes = 0
        private(set) var peakFrames = 0

        mutating func advance(to index: Int) {
            entries = entries.filter { $0.key >= index - Self.reach }
            absent = absent.filter { $0 >= index - Self.reach }
        }

        func contains(_ i: Int) -> Bool { entries[i] != nil || absent.contains(i) }

        mutating func entry(_ i: Int, preloaded: Entry? = nil, load: () -> SequenceRaster?) -> Entry? {
            if let existing = entries[i] { return existing }
            if let preloaded {
                entries[i] = preloaded
                account()
                return preloaded
            }
            guard !absent.contains(i), let raster = load() else { absent.insert(i); return nil }
            let entry = Entry(raster: raster, features: SceneColorFeatures(sequence: raster))
            entries[i] = entry
            account()
            return entry
        }

        mutating func account(temporary: Int = 0) {
            peakBytes = max(peakBytes, temporary + entries.values.reduce(0) { $0 + $1.features.descriptorBytes })
            peakFrames = max(peakFrames, entries.count)
        }
    }

    static func sparseRegistration(_ a: SparseWindow.Entry, _ b: SparseWindow.Entry, zoom: Float?,
                                   seed: Warp?, window: inout SparseWindow, parallel: Bool = true) -> Registration? {
        let x = a.raster, y = b.raster
        if let zoom, zoom.isFinite, zoom >= 0.249, zoom <= 4.01, max(zoom, 1 / zoom) > 1.6 {
            let forward = zoom >= 1
            let (wide, tight) = forward ? (x, y) : (y, x)
            let scale = Double(forward ? zoom : 1 / zoom)
            let fromWide = seed.map { forward ? $0 : Warp($0.m.inverse) }
            let inverse = fromWide.map { Warp($0.m.inverse) }
            func toWide(_ p: XY) -> XY {
                inverse?.apply(p) ?? ((p + 0.5 - tight.size / 2) / scale + wide.size / 2 - 0.5)
            }
            if let expanded = wide.projected(width: tight.width, height: tight.height, map: toWide) {
                let features = SceneColorFeatures(sequence: expanded, parallel: parallel)
                window.account(temporary: features.descriptorBytes)
                let matches = features.matches(forward ? b.features : a.features, ratio: 0.84, parallel: parallel)
                let pairs: [Correspondence] = matches.map {
                    let p = toWide(XY($0.a.position)), q = XY($0.b.position)
                    return forward ? (p, q) : (q, p)
                }
                if let found = registration(pairs, sizeA: x.size, sizeB: y.size, seed: seed) { return found }
            }
        }
        let matches = a.features.matches(b.features, ratio: 0.84, parallel: parallel)
        return registration(matches.map { (XY($0.a.position), XY($0.b.position)) }, sizeA: x.size, sizeB: y.size, seed: seed)
    }

    private struct ParallelOutput<Element>: @unchecked Sendable {
        let storage: UnsafeMutableBufferPointer<Element>
        func write(_ value: Element, at index: Int) { storage[index] = value }
    }

    private struct ParallelRead<Element>: @unchecked Sendable {
        let value: Element
    }

    static func consistentLinks(_ input: SequenceAims.Input, parameters: SequenceAims.Parameters) -> [SequenceAims.Link] {
        var window = SparseWindow()
        return consistentLinks(input, parameters: parameters, load: SequenceRaster.preview, window: &window, parallelLoad: true)
    }

    private static func rescuePriority(_ a: Side, _ b: Side) -> Float {
        let ratio = focalRatio(a.info, b.info) ?? 1
        guard ratio.isFinite, ratio > 0 else { return -1 }
        let sa = SIMD2(Float(a.pyramid.width),Float(a.pyramid.height))
        let sb = SIMD2(Float(b.pyramid.width),Float(b.pyramid.height))
        let scale = min(4,max(0.25,ratio))
        let la = min(1,a.pyramid.levels.count-1), lb = min(1,b.pyramid.levels.count-1)
        var sums = (n: 0.0,x: 0.0,y: 0.0,xx: 0.0,yy: 0.0,xy: 0.0)
        for row in 0..<4 {
            for col in 0..<6 {
                let uv = SIMD2((Float(col)+0.5)/6-0.5,(Float(row)+0.5)/4-0.5)
                let p = sa * (0.5 + uv/max(1,scale))
                let q = sb * (0.5 + uv*min(1,scale))
                if let x = sampledLog(a.pyramid.levels[la],level: la,at: p),
                   let y = sampledLog(b.pyramid.levels[lb],level: lb,at: q) { add(Double(x),Double(y),to: &sums) }
            }
        }
        return sums.n >= 12 ? correlation(sums) : -1
    }

    static func consistentLinks(_ input: SequenceAims.Input, parameters: SequenceAims.Parameters,
                                load: (Frame) -> SequenceRaster?, window: inout SparseWindow) -> [SequenceAims.Link] {
        consistentLinks(input, parameters: parameters, load: load, window: &window, parallelLoad: false)
    }

    private static func consistentLinks(_ input: SequenceAims.Input, parameters: SequenceAims.Parameters,
                                        load: (Frame) -> SequenceRaster?, window: inout SparseWindow,
                                        parallelLoad: Bool) -> [SequenceAims.Link] {
        let frames = input.frames
        guard !frames.isEmpty, !Task.isCancelled else { return [] }
        let count = frames.count
        var segments = [Int](repeating: 0, count: count)
        var segment = 0
        var lastBias: Double?
        for j in frames.indices {
            let frame = frames[j]
            if j > 0, captureBoundary(frames[j - 1], frame, confirmed: input.confirmedBracketMembers) { segment = j }
            if let bias = frame.info.exposureBias, bias.isFinite {
                if let previous = lastBias, abs(bias - previous) > 0.01 { segment = j }
                lastBias = bias
            }
            segments[j] = segment
        }

        struct DensePair { let i, j: Int }
        enum DenseOutcome { case edge(SequenceAims.Link), rescue(Warp?) }
        struct SparseJob {
            let a, b: Side
            let x, y: SparseWindow.Entry
            let seed: Warp?
            let zoom: Float?
        }

        let maxDenseGap = min(600, parameters.maximumGap)
        let readInput = ParallelRead(value: input)
        let readFrames = ParallelRead(value: frames)
        var sides = [Side?](repeating: nil, count: count)
        var links: [SequenceAims.Link] = []
        var localUsed = Set<Int>(), skipUsed = Set<Int>()
        let superChunk = 120

        for chunkStart in stride(from: 0, to: count, by: superChunk) {
            if Task.isCancelled { return [] }
            let chunkEnd = min(count, chunkStart + superChunk)
            let chunk = chunkStart..<chunkEnd
            let keepFrom = max(0, chunkStart - SparseWindow.reach)
            if keepFrom > 0 {
                for idx in max(0, keepFrom - superChunk)..<keepFrom { sides[idx] = nil }
            }

            // Wave 1: build pyramids for this super-chunk in parallel.
            sides.withUnsafeMutableBufferPointer { sidesBuffer in
                let outSides = ParallelOutput(storage: sidesBuffer)
                DispatchQueue.concurrentPerform(iterations: chunk.count) { offset in
                    guard !Task.isCancelled else { return }
                    let j = chunkStart + offset
                    let inp = readInput.value
                    let frame = inp.frames[j]
                    guard frame.info.captureDate != nil, frame.info.sceneEV100?.isFinite == true,
                          let analysis = inp.analyses[frame.url], let d = inp.descriptors[frame.url],
                          let pyramid = Pyramid(d, minimumDetail: parameters.minimumDetail) else { return }
                    outSides.write((j, frame.info, analysis, pyramid), at: j)
                }
            }
            if Task.isCancelled { return [] }

            // Collect dense pairs for this super-chunk and schedule zoom pairs first.
            var pairs: [DensePair] = []
            var ranges = [Range<Int>](repeating: 0..<0, count: chunk.count)
            var zoomIndices: [Int] = []
            var stdIndices: [Int] = []
            for j in chunk {
                guard let b = sides[j], let end = b.info.captureDate, j > segments[j] else { continue }
                let lower = pairs.count
                let start = max(segments[j], j - 6)
                for i in (start..<j).reversed() {
                    guard let a = sides[i], let date = a.info.captureDate,
                          !captureBoundary(frames[i], frames[j], confirmed: input.confirmedBracketMembers),
                          abs(end.timeIntervalSince(date)) <= maxDenseGap else { continue }
                    let pIdx = pairs.count
                    pairs.append(DensePair(i: i, j: j))
                    let ratio = focalRatio(a.info, b.info) ?? 1
                    if max(ratio, 1 / ratio) > 1.9 { zoomIndices.append(pIdx) } else { stdIndices.append(pIdx) }
                }
                ranges[j - chunkStart] = lower..<pairs.count
            }
            var outcomes = [DenseOutcome?](repeating: nil, count: pairs.count)

            // Wave 2: run all dense match + registration + verification pairs in one flat parallel pass.
            if !pairs.isEmpty {
                let pairOrder = zoomIndices + stdIndices
                sides.withUnsafeBufferPointer { sidesBuffer in
                    pairs.withUnsafeBufferPointer { pairsBuffer in
                        pairOrder.withUnsafeBufferPointer { orderBuffer in
                            outcomes.withUnsafeMutableBufferPointer { outcomesBuffer in
                                let sidesRef = ParallelRead(value: sidesBuffer)
                                let pairsRef = ParallelRead(value: pairsBuffer)
                                let orderRef = ParallelRead(value: orderBuffer)
                                let outOutcomes = ParallelOutput(storage: outcomesBuffer)
                                DispatchQueue.concurrentPerform(iterations: pairOrder.count) { k in
                                    guard !Task.isCancelled else { return }
                                    let p = orderRef.value[k]
                                    let pair = pairsRef.value[p]
                                    guard let a = sidesRef.value[pair.i], let b = sidesRef.value[pair.j] else { return }
                                    let ratio = focalRatio(a.info, b.info)
                                    let candidate = match(a.pyramid, b.pyramid, parameters: parameters, tuning: .standard,
                                                          focalRatio: ratio, needDetails: false)
                                    guard !Task.isCancelled else { return }
                                    if let candidate, let r = denseRegistration(candidate, a: a.pyramid, b: b.pyramid),
                                       !Task.isCancelled,
                                       let edge = verified(r, a: a, b: b, sizeA: rasterSize(a.pyramid), sizeB: rasterSize(b.pyramid),
                                                           limit: parameters.maximumSamples) {
                                        outOutcomes.write(.edge(edge), at: p)
                                    } else {
                                        outOutcomes.write(.rescue(candidate.map { warp($0, a: a.pyramid, b: b.pyramid) }), at: p)
                                    }
                                }
                            }
                        }
                    }
                }
            }
            if Task.isCancelled { return [] }

            // Wave 3 (parallelLoad only): decode & extract ONLY the exact frames needed by sparse rescue.
            var preloaded: [SparseWindow.Entry?] = []
            if parallelLoad {
                var toExtract = Set<Int>()
                var simLocalUsed = localUsed, simSkipUsed = skipUsed
                for j in chunk {
                    guard let b = sides[j], let end = b.info.captureDate, j > segments[j] else { continue }
                    var local: [(Int, Warp?)] = [], skip: [(Int, Warp?)] = []
                    let skipStart = max(segments[j], j - SparseWindow.reach)
                    if j - 6 > skipStart {
                        for i in (skipStart..<(j - 6)).reversed() {
                            guard let a = sides[i], let date = a.info.captureDate,
                                  !captureBoundary(frames[i], frames[j], confirmed: input.confirmedBracketMembers) else { continue }
                            if abs(end.timeIntervalSince(date)) <= 120 && !simSkipUsed.contains(i) { skip.append((i, nil)) }
                        }
                    }
                    for p in ranges[j - chunkStart] {
                        let i = pairs[p].i
                        if case .rescue(let seed) = outcomes[p], !simLocalUsed.contains(i) {
                            local.append((i, seed))
                        }
                    }
                    for isSkip in [false, true] {
                        guard !(isSkip ? simSkipUsed : simLocalUsed).contains(j) else { continue }
                        let candidates = isSkip ? skip : local
                        let ranked = candidates.compactMap { (i, seed) -> (Int, Float)? in
                            guard let a = sides[i] else { return nil }
                            return (i, rescuePriority(a, b) + (seed == nil ? 0 : 3))
                        }
                        if let best = ranked.max(by: { ($0.1, $0.0) < ($1.1, $1.0) }) {
                            toExtract.insert(j)
                            toExtract.insert(best.0)
                            if isSkip { simSkipUsed.formUnion([best.0, j]) } else { simLocalUsed.formUnion([best.0, j]) }
                        }
                    }
                }
                let extract = toExtract.filter { !window.contains($0) && frames[$0].info.preview != nil }.sorted()
                if !extract.isEmpty {
                    var extracted = [SparseWindow.Entry?](repeating: nil, count: extract.count)
                    extract.withUnsafeBufferPointer { extractBuffer in
                        extracted.withUnsafeMutableBufferPointer { extractedBuffer in
                            let extractRef = ParallelRead(value: extractBuffer)
                            let outExtracted = ParallelOutput(storage: extractedBuffer)
                            DispatchQueue.concurrentPerform(iterations: extract.count) { item in
                                guard !Task.isCancelled else { return }
                                let idx = extractRef.value[item]
                                guard let raster = SequenceRaster.preview(readFrames.value[idx]) else { return }
                                outExtracted.write(SparseWindow.Entry(raster: raster, features: SceneColorFeatures(sequence: raster, parallel: false)),
                                                   at: item)
                            }
                        }
                    }
                    if Task.isCancelled { return [] }
                    preloaded = [SparseWindow.Entry?](repeating: nil, count: chunkEnd - keepFrom)
                    for (n, idx) in extract.enumerated() {
                        if let entry = extracted[n], idx >= keepFrom { preloaded[idx - keepFrom] = entry }
                    }
                }
            }

            // Deterministic collect of dense edges and sparse rescue selection.
            var sparseJobs: [SparseJob] = []
            for j in chunk {
                if Task.isCancelled { return [] }
                window.advance(to: j)
                guard let b = sides[j], let end = b.info.captureDate, j > segments[j] else { continue }
                var local: [(Int, Warp?)] = [], skip: [(Int, Warp?)] = []
                let skipStart = max(segments[j], j - SparseWindow.reach)
                if j - 6 > skipStart {
                    for i in (skipStart..<(j - 6)).reversed() {
                        guard let a = sides[i], let date = a.info.captureDate,
                              !captureBoundary(frames[i], frames[j], confirmed: input.confirmedBracketMembers) else { continue }
                        if abs(end.timeIntervalSince(date)) <= 120 && !skipUsed.contains(i) { skip.append((i, nil)) }
                    }
                }
                for p in ranges[j - chunkStart] {
                    let i = pairs[p].i
                    switch outcomes[p] {
                    case .edge(let edge):
                        links.append(edge)
                    case .rescue(let seed):
                        if !localUsed.contains(i) { local.append((i, seed)) }
                    case nil:
                        break
                    }
                }
                for isSkip in [false, true] {
                    if Task.isCancelled { return [] }
                    let candidates = isSkip ? skip : local
                    guard !(isSkip ? skipUsed : localUsed).contains(j) else { continue }
                    let ranked = candidates.compactMap { (i, seed) -> (Int, Warp?, Float)? in
                        guard let a = sides[i] else { return nil }
                        return (i, seed, rescuePriority(a, b) + (seed == nil ? 0 : 3))
                    }
                    let preJ: SparseWindow.Entry? = preloaded.isEmpty ? nil : preloaded[j - keepFrom]
                    guard !ranked.isEmpty,
                          let y = window.entry(j, preloaded: preJ, load: { load(frames[j]) }) else { continue }
                    var selected: (Int, Warp?, Side, SparseWindow.Entry)? = nil
                    for (i, seed, _) in ranked.sorted(by: { ($0.2, $0.0) > ($1.2, $1.0) }) {
                        let preI: SparseWindow.Entry? = (!preloaded.isEmpty && i >= keepFrom) ? preloaded[i - keepFrom] : nil
                        guard let a = sides[i],
                              let x = window.entry(i, preloaded: preI, load: { load(frames[i]) }) else { continue }
                        selected = (i, seed, a, x)
                        break
                    }
                    guard let (i, seed, a, x) = selected else { continue }
                    if isSkip { skipUsed.formUnion([i, j]) } else { localUsed.formUnion([i, j]) }
                    let zoom = focalRatio(a.info, b.info)
                    if parallelLoad {
                        sparseJobs.append(SparseJob(a: a, b: b, x: x, y: y, seed: seed, zoom: zoom))
                    } else {
                        guard let r = sparseRegistration(x, y, zoom: zoom, seed: seed, window: &window),
                              let edge = verified(r, a: a, b: b, sizeA: x.raster.size, sizeB: y.raster.size,
                                                  limit: parameters.maximumSamples)
                        else { continue }
                        links.append(edge)
                    }
                }
            }

            // Wave 4 (parallelLoad only): run all sparse jobs for this super-chunk, zoom-heavy first.
            if !sparseJobs.isEmpty {
                var zoomJobs: [Int] = [], normalJobs: [Int] = []
                for idx in sparseJobs.indices {
                    if let z = sparseJobs[idx].zoom, z.isFinite, z >= 0.249, z <= 4.01, max(z, 1 / z) > 1.6 {
                        zoomJobs.append(idx)
                    } else {
                        normalJobs.append(idx)
                    }
                }
                let sparseOrder = zoomJobs + normalJobs
                var sparseResults = [SequenceAims.Link?](repeating: nil, count: sparseJobs.count)
                sparseJobs.withUnsafeBufferPointer { jobsBuffer in
                    sparseOrder.withUnsafeBufferPointer { orderBuffer in
                        sparseResults.withUnsafeMutableBufferPointer { sparseBuffer in
                            let jobsRef = ParallelRead(value: jobsBuffer)
                            let orderRef = ParallelRead(value: orderBuffer)
                            let outSparse = ParallelOutput(storage: sparseBuffer)
                            DispatchQueue.concurrentPerform(iterations: sparseOrder.count) { k in
                                guard !Task.isCancelled else { return }
                                let idx = orderRef.value[k]
                                let job = jobsRef.value[idx]
                                var scratchWindow = SparseWindow()
                                guard let r = sparseRegistration(job.x, job.y, zoom: job.zoom,
                                                                 seed: job.seed, window: &scratchWindow, parallel: false),
                                      !Task.isCancelled,
                                      let edge = verified(r, a: job.a, b: job.b, sizeA: job.x.raster.size,
                                                          sizeB: job.y.raster.size, limit: parameters.maximumSamples)
                                else { return }
                                outSparse.write(edge, at: idx)
                            }
                        }
                    }
                }
                if Task.isCancelled { return [] }
                for edge in sparseResults.compactMap({ $0 }) { links.append(edge) }
            }
        }
        return cycleChecked(links).sorted(by: SequenceAims.precedes)
    }
}
