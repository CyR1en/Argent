import Foundation
import simd

public struct PrintTone: Sendable, Equatable, Hashable {
    public static let currentVersion = "2026-12-10-1"

    public static let versions = ["2026-11-05-2", "2026-11-23-1", "2026-12-05-1", "2026-12-10-1"]

    public static let identity = PrintTone()

    public struct Shape: Sendable, Equatable, Hashable {
        public var burnRise: ClosedRange<Float>
        public var burnFall: ClosedRange<Float>
        public var burnKeep: Float
        public var dodgeRise: ClosedRange<Float>
        public var dodgeFall: ClosedRange<Float>
        public var support: ClosedRange<Float>
        public var burnColour: Float

        public init(burnRise: ClosedRange<Float>, burnFall: ClosedRange<Float>, burnKeep: Float, burnColour: Float,
                    dodgeRise: ClosedRange<Float>, dodgeFall: ClosedRange<Float>, support: ClosedRange<Float>) {
            precondition(burnRise.upperBound > burnRise.lowerBound && burnFall.upperBound > burnFall.lowerBound
                         && dodgeRise.upperBound > dodgeRise.lowerBound && dodgeFall.upperBound > dodgeFall.lowerBound
                         && support.upperBound > support.lowerBound && (0...1).contains(burnKeep) && burnColour >= 0, "invalid tone shape")
            self.burnRise = burnRise
            self.burnFall = burnFall
            self.burnKeep = burnKeep
            self.burnColour = burnColour
            self.dodgeRise = dodgeRise
            self.dodgeFall = dodgeFall
            self.support = support
        }

        public static let v2026_11_05_2 = Shape(burnRise: -0.25...4.5, burnFall: 4.5...5.5, burnKeep: 0.4, burnColour: 0.7,
                                                dodgeRise: -4.0 ... -2.0, dodgeFall: -0.75...0.5, support: -4.6 ... -2.9)
    }

    struct WhiteHold: Sendable, Equatable {
        var slope: Float
        var margin: Float

        static let v2026_11_23_1 = WhiteHold(slope: 0.003, margin: 0.05)
    }

    public var burn: Float
    public var dodge: Float
    public var referenceStops: Float
    public var version: String
    var shapeOverride: Shape?
    var holdsColour = true

    public init(burn: Float = 0, dodge: Float = 0, referenceStops: Float = 0,
                version: String = PrintTone.currentVersion) {
        self.burn = burn
        self.dodge = dodge
        self.referenceStops = referenceStops
        self.version = version
    }

    public var usesNeutralOffset: Bool { version == "2026-12-05-1" || version == "2026-12-10-1" }

    var followsStockGray: Bool { version == "2026-12-10-1" }

    func stockGray(stock: Stock, settings: DevelopSettings) -> SIMD3<Float>? {
        guard followsStockGray else { return nil }
        let gray = stock.toneGray(illuminantID: settings.captureIlluminantID)
        return gray == SIMD3(repeating: 1) ? nil : gray
    }

    public var isActive: Bool { burn != 0 || dodge != 0 }

    public static func supports(version: String) -> Bool { versions.contains(version) }

    public func shape() throws -> Shape {
        if let shapeOverride { return shapeOverride }
        switch version {
        case "2026-11-05-2", "2026-11-23-1", "2026-12-05-1", "2026-12-10-1": return .v2026_11_05_2
        default: throw PrintToneError.unsupportedVersion(version)
        }
    }

    func whiteHold() throws -> WhiteHold? {
        switch version {
        case "2026-11-05-2": return nil
        case "2026-11-23-1", "2026-12-05-1", "2026-12-10-1": return .v2026_11_23_1
        default: throw PrintToneError.unsupportedVersion(version)
        }
    }

    public func stops(baseLog2: Float, ratedStops: Float) throws -> Float {
        Self.stops(baseLog2: baseLog2, ratedStops: ratedStops, burn: burn, dodge: dodge,
                   referenceStops: referenceStops, shape: try shape())
    }

    @inline(__always)
    private static func stops(baseLog2: Float, ratedStops: Float, burn: Float, dodge: Float,
                              referenceStops: Float, shape: Shape) -> Float {
        @inline(__always)
        func smooth(_ range: ClosedRange<Float>, _ x: Float) -> Float {
            let t = min(max((x - range.lowerBound) / (range.upperBound - range.lowerBound), 0), 1)
            return t * t * (3 - 2 * t)
        }
        let scene = baseLog2 - log2(Float(0.18))
        let u = scene - referenceStops
        let burning = smooth(shape.burnRise, u) * (1 - (1 - shape.burnKeep) * smooth(shape.burnFall, u))
        let dodging = smooth(shape.dodgeRise, u) * (1 - smooth(shape.dodgeFall, u)) * smooth(shape.support, scene + ratedStops)
        return dodge * dodging - burn * burning
    }

    package struct NegativeTable: Sendable {
        package let values: [SIMD3<Float>]
        package let gray: SIMD3<Float>?
    }

    package struct BatchWriter: Sendable {
        package var burn: Float
        package var dodge: Float
        let rated: Float
        let ratedGain: Float
        let map: PrintExposureMap
        let uniformStop: SIMD3<Float>
        let encoding: LogEncoding
        let shape: Shape
        @inline(__always)
        package func firstBurnEntry(minReferenceStops: Float) -> Int {
            guard burn > 0, !isMonochrome else { return PrintToneTableInfo.entries }
            let thresholdScene = minReferenceStops + shape.burnRise.lowerBound
            let rawIdx = Int(floor((thresholdScene - PrintToneTableInfo.firstStops) / PrintToneTableInfo.stepStops)) + 1
            return max(0, min(PrintToneTableInfo.entries, rawIdx))
        }
        @inline(__always)
        package func firstBurnFallEntry(minReferenceStops: Float) -> Int {
            guard burn > 0, !isMonochrome else { return PrintToneTableInfo.entries }
            let thresholdScene = minReferenceStops + min(shape.burnRise.upperBound, shape.burnFall.lowerBound)
            let rawIdx = Int(floor((thresholdScene - PrintToneTableInfo.firstStops) / PrintToneTableInfo.stepStops)) + 1
            return max(0, min(PrintToneTableInfo.entries, rawIdx))
        }
        let burnColour: Float
        let whiteHold: WhiteHold?
        let usesNeutralOffset: Bool
        let isMonochrome: Bool
        let isLayerLog: Bool
        let solveColour: Bool
        package let gray: SIMD3<Float>?
        let layerExposure: LayerExposureFast?

        @inline(__always)
        package func writeTable(referenceStops: Float, labBalance: SIMD3<Float>, printExposure: Float,
                                white: SIMD3<Float>,
                                negSampler: LUT3D.Sampler, printSampler: LUT3D.Sampler,
                                negValues: UnsafePointer<SIMD3<Float>>?,
                                neededMask: (UInt64, UInt64),
                                entryBase: Int = 0,
                                entryLimit: Int = PrintToneTableInfo.entries,
                                entryStride: Int = 1,
                                addPrintOffset: SIMD3<Float> = .zero,
                                into destPtr: UnsafeMutablePointer<SIMD4<Float>>) throws {
            guard referenceStops.isFinite else { throw PrintToneError.invalidValues }
            let luma = SIMD3<Float>(0.2627, 0.6780, 0.0593)
            let offset: SIMD3<Float>
            if usesNeutralOffset {
                let paperStops = labBalance + SIMD3<Float>(repeating: printExposure)
                let neutralStops = SIMD3<Float>(repeating: dot(paperStops, luma))
                let chroma = paperStops - neutralStops
                let spread = chroma.max() - chroma.min()
                let t = min(max((spread - 0.20) / (0.60 - 0.20), 0), 1)
                let keep = 1 - t * t * (3 - 2 * t)
                offset = map.offset(along: keep == 1 && !map.isDiagonal ? paperStops : neutralStops + chroma * keep)
            } else {
                offset = map.offset(stops: SIMD3<Float>(repeating: printExposure) + labBalance)
            }
            let logMidGray = log2(Float(0.18))
            let entries = PrintToneTableInfo.entries
            let h: Float = 0.004
            let twoH: Float = 2 * h
            let dx = SIMD3<Float>(h, 0, 0)
            let dy = SIMD3<Float>(0, h, 0)
            let dz = SIMD3<Float>(0, 0, h)

            let printIsUnit = printSampler.isUnitDomain

            @inline(__always)
            func printed(_ amounts: SIMD3<Float>) -> SIMD3<Float> {
                printIsUnit ? printSampler.sampleUnitFinite(amounts)
                    : printSampler.sample(encoded: LUT3D.clamp(amounts, .zero, SIMD3(repeating: 1)))
            }

            @inline(__always)
            func sampleJac(_ amounts: SIMD3<Float>)
                -> (value: SIMD3<Float>, dx: SIMD3<Float>, dy: SIMD3<Float>, dz: SIMD3<Float>) {
                printIsUnit ? printSampler.sampleWithJacobianUnitFinite(amounts)
                    : printSampler.sampleWithJacobian(unitEncoded: amounts)
            }

            @inline(__always)
            func solveEntry(_ index: Int)
                -> (value: SIMD4<Float>, held: Bool, answered: (value: SIMD3<Float>, plain: SIMD3<Float>)?,
                    needsPrevious: Bool, plain: SIMD3<Float>, lowBound: SIMD3<Float>, highBound: SIMD3<Float>, colourShare: Float) {
                let scene = PrintToneTableInfo.firstStops + Float(index) * PrintToneTableInfo.stepStops
                let stopsHere = PrintTone.stops(baseLog2: logMidGray + scene, ratedStops: rated, burn: burn, dodge: dodge,
                                                referenceStops: referenceStops, shape: shape)
                guard stopsHere != 0 else { return (.zero, false, nil, false, .zero, .zero, .zero, 0) }
                let colourShare = !isMonochrome ? min(max(-stopsHere, 0) * burnColour, 1) : 0
                let plain = stopsHere * uniformStop
                guard solveColour else { return (SIMD4(plain, colourShare), false, nil, false, plain, plain, plain, colourShare) }
                let negative: SIMD3<Float>
                if let negValues {
                    negative = negValues[index]
                } else if let layerExposure {
                    let level = encoding.midGray * exp2(scene)
                    let exposed = GamutCompression.compress(gray.map { $0 * level } ?? SIMD3(repeating: level)) * ratedGain
                    negative = negSampler.storedSample(layerExposure.address(exposed: exposed))
                } else {
                    negative = negSampler.sample(encoded: SIMD3<Float>(repeating: encoding.encode(encoding.midGray * exp2(scene + rated))))
                }
                let film = negative + offset
                let unmoved = printed(film)
                let s0 = sampleJac(film + plain)
                let movedPlain = s0.value
                let wanted = dot(movedPlain, luma)
                let base = dot(unmoved, luma)
                guard base > 1e-5, wanted > 1e-6 else {
                    return (SIMD4(plain, colourShare), false, nil, false, plain, plain, plain, colourShare)
                }
                let target = unmoved * (wanted / base)
                var delta = plain
                let limit = abs(plain) + SIMD3(repeating: 0.002)
                let lowBound = plain - limit
                let highBound = plain + limit

                @inline(__always)
                func columnAt(_ d: SIMD3<Float>, _ axis: SIMD3<Float>) -> SIMD3<Float> {
                    ((printed(film + (d + axis)) - target) - (printed(film + (d - axis)) - target)) / twoH
                }

                var cachedCol0: SIMD3<Float>?
                var cachedCol1: SIMD3<Float>?
                var cachedCol2: SIMD3<Float>?

                if let whiteHold {
                    let here = movedPlain
                    let nearX = here.x >= white.x - whiteHold.margin
                    let nearY = here.y >= white.y - whiteHold.margin
                    let nearZ = here.z >= white.z - whiteHold.margin
                    var atWhite = false
                    if nearX || nearY || nearZ {
                        if map.isDiagonal {
                            if nearX {
                                let c0 = columnAt(delta, dx); cachedCol0 = c0
                                if c0.x * map.units.x <= whiteHold.slope { atWhite = true }
                            }
                            if !atWhite && nearY {
                                let c1 = columnAt(delta, dy); cachedCol1 = c1
                                if c1.y * map.units.y <= whiteHold.slope { atWhite = true }
                            }
                            if !atWhite && nearZ {
                                let c2 = columnAt(delta, dz); cachedCol2 = c2
                                if c2.z * map.units.z <= whiteHold.slope { atWhite = true }
                            }
                        } else {
                            let c0: SIMD3<Float>, c1: SIMD3<Float>, c2: SIMD3<Float>
                            if printIsUnit {
                                (c0, c1, c2) = printSampler.finiteDiffJacobianUnitFinite(at: film + delta, h: h)
                            } else {
                                c0 = columnAt(delta, dx); c1 = columnAt(delta, dy); c2 = columnAt(delta, dz)
                            }
                            cachedCol0 = c0; cachedCol1 = c1; cachedCol2 = c2
                            if let ops = map.offsetPerStop {
                                if nearX {
                                    let s = ops[0]
                                    if c0.x * s.x + c1.x * s.y + c2.x * s.z <= whiteHold.slope { atWhite = true }
                                }
                                if !atWhite && nearY {
                                    let s = ops[1]
                                    if c0.y * s.x + c1.y * s.y + c2.y * s.z <= whiteHold.slope { atWhite = true }
                                }
                                if !atWhite && nearZ {
                                    let s = ops[2]
                                    if c0.z * s.x + c1.z * s.y + c2.z * s.z <= whiteHold.slope { atWhite = true }
                                }
                            } else {
                                if nearX && c0.x * map.units.x <= whiteHold.slope { atWhite = true }
                                else if nearY && c1.y * map.units.y <= whiteHold.slope { atWhite = true }
                                else if nearZ && c2.z * map.units.z <= whiteHold.slope { atWhite = true }
                            }
                        }
                    }
                    if atWhite {
                        return (.zero, true, nil, true, plain, lowBound, highBound, colourShare)
                    }
                }

                var curError = movedPlain - target
                var best = delta
                var bestErrSq = simd_length_squared(curError)
                var c0 = s0.dx, c1 = s0.dy, c2 = s0.dz
                var stale = 0
                for _ in 0..<8 {
                    if bestErrSq <= 1e-12 { break }
                    let r0 = simd_cross(c1, c2)
                    let det = simd_dot(c0, r0)
                    guard abs(det) > 1e-9 else { break }
                    let invDet = 1.0 / det
                    let r1 = simd_cross(c2, c0)
                    let r2 = simd_cross(c0, c1)
                    let step = SIMD3<Float>(
                        simd_dot(r0, curError),
                        simd_dot(r1, curError),
                        simd_dot(r2, curError)
                    ) * invDet
                    guard step.x.isFinite, step.y.isFinite, step.z.isFinite else { break }
                    let nextDelta = simd_clamp(delta - step, lowBound, highBound)
                    if nextDelta == delta { break }
                    delta = nextDelta
                    let sample = sampleJac(film + delta)
                    c0 = sample.dx; c1 = sample.dy; c2 = sample.dz
                    curError = sample.value - target
                    let errSq = simd_length_squared(curError)
                    if errSq < bestErrSq {
                        best = delta; bestErrSq = errSq; stale = 0
                    } else {
                        stale &+= 1
                        if stale >= 2 { break }
                    }
                }
                if bestErrSq > 1e-12 {
                    delta = plain
                    curError = movedPlain - target
                    best = plain
                    var bestErrorSq = simd_length_squared(curError)
                    for iter in 0..<8 {
                        if curError == .zero { break }
                        let fc0: SIMD3<Float>, fc1: SIMD3<Float>, fc2: SIMD3<Float>
                        if printIsUnit && (iter > 0 || (cachedCol0 == nil && cachedCol1 == nil && cachedCol2 == nil)) {
                            (fc0, fc1, fc2) = printSampler.finiteDiffJacobianUnitFinite(at: film + delta, h: h)
                        } else {
                            fc0 = iter == 0 ? (cachedCol0 ?? columnAt(delta, dx)) : columnAt(delta, dx)
                            fc1 = iter == 0 ? (cachedCol1 ?? columnAt(delta, dy)) : columnAt(delta, dy)
                            fc2 = iter == 0 ? (cachedCol2 ?? columnAt(delta, dz)) : columnAt(delta, dz)
                        }
                        let r0 = simd_cross(fc1, fc2)
                        let det = simd_dot(fc0, r0)
                        guard abs(det) > 1e-9 else { break }
                        let invDet = 1.0 / det
                        let r1 = simd_cross(fc2, fc0)
                        let r2 = simd_cross(fc0, fc1)
                        let step = SIMD3<Float>(
                            simd_dot(r0, curError),
                            simd_dot(r1, curError),
                            simd_dot(r2, curError)
                        ) * invDet
                        guard step.x.isFinite, step.y.isFinite, step.z.isFinite else { break }
                        let nextDelta = simd_clamp(delta - step, lowBound, highBound)
                        if nextDelta == delta { break }
                        delta = nextDelta
                        curError = printed(film + delta) - target
                        let errSq = simd_length_squared(curError)
                        if errSq < bestErrorSq { best = delta; bestErrorSq = errSq }
                    }
                }
                return (SIMD4(best, colourShare), false, (best, plain), false, plain, lowBound, highBound, colourShare)
            }

            var compLo: UInt64 = 0, compHi: UInt64 = 0
            var heldLo: UInt64 = 0, heldHi: UInt64 = 0
            var hasAnsLo: UInt64 = 0, hasAnsHi: UInt64 = 0
            @inline(__always) func testBit(_ lo: UInt64, _ hi: UInt64, _ i: Int) -> Bool {
                i < 64 ? ((lo & (UInt64(1) << UInt64(i))) != 0) : ((hi & (UInt64(1) << UInt64(i - 64))) != 0)
            }
            @inline(__always) func setBit(_ lo: inout UInt64, _ hi: inout UInt64, _ i: Int) {
                if i < 64 { lo |= UInt64(1) << UInt64(i) } else { hi |= UInt64(1) << UInt64(i - 64) }
            }
            withUnsafeTemporaryAllocation(of: (SIMD3<Float>, SIMD3<Float>).self, capacity: entries) { ansBuf in
                let ansPtr = ansBuf.baseAddress!
                @inline(__always) func store(_ index: Int, _ value: SIMD4<Float>, _ held: Bool,
                                             _ answered: (value: SIMD3<Float>, plain: SIMD3<Float>)?) {
                    if index >= entryBase && index < entryLimit {
                        destPtr[(index &- entryBase) &* entryStride] = SIMD4(
                            value.x + addPrintOffset.x,
                            value.y + addPrintOffset.y,
                            value.z + addPrintOffset.z,
                            value.w
                        )
                    }
                    if held { setBit(&heldLo, &heldHi, index) }
                    if let answered {
                        ansPtr[index] = (answered.value, answered.plain)
                        setBit(&hasAnsLo, &hasAnsHi, index)
                    }
                    setBit(&compLo, &compHi, index)
                }
                func ensure(_ index: Int) {
                    if testBit(compLo, compHi, index) { return }
                    let res = solveEntry(index)
                    if !res.needsPrevious {
                        store(index, res.value, res.held, res.answered)
                        return
                    }
                    var prev: (value: SIMD3<Float>, plain: SIMD3<Float>)? = nil
                    var j = index - 1
                    while j >= 0 {
                        if testBit(compLo, compHi, j) {
                            if !testBit(heldLo, heldHi, j) {
                                if testBit(hasAnsLo, hasAnsHi, j) {
                                    let a = ansPtr[j]
                                    prev = (a.0, a.1)
                                }
                                break
                            }
                        } else {
                            let r = solveEntry(j)
                            if !r.needsPrevious {
                                store(j, r.value, r.held, r.answered)
                                prev = r.answered
                                break
                            }
                            setBit(&heldLo, &heldHi, j)
                            setBit(&compLo, &compHi, j)
                        }
                        j -= 1
                    }
                    let kept = prev.map { res.plain * $0.value / $0.plain } ?? res.plain
                    store(index, SIMD4(LUT3D.clamp(kept, res.lowBound, res.highBound), res.colourShare), true, prev)
                }
                var lo = neededMask.0
                while lo != 0 {
                    let bit = lo.trailingZeroBitCount
                    lo &= lo &- 1
                    if bit < entries { ensure(bit) }
                }
                var hi = neededMask.1
                while hi != 0 {
                    let bit = 64 + hi.trailingZeroBitCount
                    hi &= hi &- 1
                    if bit < entries { ensure(bit) }
                }
            }
        }
    }

    package func makeBatchWriter(resolvedStock stock: Stock, settings: DevelopSettings,
                                 hasPrecomputedNegatives: Bool) throws -> BatchWriter {
        guard burn.isFinite, dodge.isFinite, burn >= 0, dodge >= 0 else { throw PrintToneError.invalidValues }
        let shape = try self.shape()
        let wh = try whiteHold()
        let rated = settings.exposureStops(boxSpeed: stock.boxSpeed)
        let map = stock.printExposureMap
        let isMonochrome = stock.monochrome != nil
        let isLayerLog = stock.negativeCoordinateSpace == .layerLog
        let gray = stockGray(stock: stock, settings: settings)
        let layerExposure = (!hasPrecomputedNegatives && isLayerLog)
            ? LayerExposureFast(stock: stock, illuminantID: settings.captureIlluminantID) : nil
        return BatchWriter(burn: burn, dodge: dodge, rated: rated, ratedGain: exp2(rated),
                           map: map, uniformStop: map.uniformStop, encoding: stock.negative.encoding,
                           shape: shape, burnColour: shape.burnColour, whiteHold: wh,
                           usesNeutralOffset: usesNeutralOffset, isMonochrome: isMonochrome,
                           isLayerLog: isLayerLog, solveColour: holdsColour && !isMonochrome,
                           gray: gray, layerExposure: layerExposure)
    }

    package static func negativeTable(resolvedStock stock: Stock, settings: DevelopSettings) -> NegativeTable {
        let rated = settings.exposureStops(boxSpeed: stock.boxSpeed)
        let encoding = stock.negative.encoding
        let isLayerLog = stock.negativeCoordinateSpace == .layerLog
        let gray = settings.tone.stockGray(stock: stock, settings: settings)
        let entries = PrintToneTableInfo.entries
        let values = [SIMD3<Float>](unsafeUninitializedCapacity: entries) { buf, initialized in
            stock.negative.withSampler { negSampler in
                if isLayerLog {
                    let layer = LayerExposureFast(stock: stock, illuminantID: settings.captureIlluminantID)
                    let gain = exp2(rated)
                    for index in 0..<entries {
                        let scene = PrintToneTableInfo.firstStops + Float(index) * PrintToneTableInfo.stepStops
                        let level = encoding.midGray * exp2(scene)
                        let exposed = GamutCompression.compress(gray.map { $0 * level } ?? SIMD3(repeating: level)) * gain
                        buf[index] = negSampler.storedSample(layer.address(exposed: exposed))
                    }
                } else {
                    for index in 0..<entries {
                        let scene = PrintToneTableInfo.firstStops + Float(index) * PrintToneTableInfo.stepStops
                        buf[index] = negSampler.sample(encoded: SIMD3<Float>(repeating: encoding.encode(encoding.midGray * exp2(scene + rated))))
                    }
                }
            }
            initialized = entries
        }
        return NegativeTable(values: values, gray: gray)
    }

    func table(stock: Stock, settings: DevelopSettings) throws -> [SIMD4<Float>] {
        try solved(stock: stock, settings: settings).values
    }

    package func table(resolvedStock stock: Stock, settings: DevelopSettings,
                       precomputedNegatives: NegativeTable? = nil) throws -> [SIMD4<Float>] {
        try solved(stock: stock, settings: settings, isResolved: true, precomputedNegatives: precomputedNegatives).values
    }

    package func table(resolvedStock stock: Stock, settings: DevelopSettings,
                       precomputedNegatives: NegativeTable? = nil,
                       neededMask: (UInt64, UInt64)) throws -> [SIMD4<Float>] {
        try solved(stock: stock, settings: settings, isResolved: true, precomputedNegatives: precomputedNegatives, neededMask: neededMask).values
    }

    package func writeTable(resolvedStock stock: Stock, settings: DevelopSettings,
                            precomputedNegatives: NegativeTable? = nil,
                            neededMask: (UInt64, UInt64),
                            into destination: UnsafeMutableBufferPointer<SIMD4<Float>>) throws {
        try solveInto(stock: stock, settings: settings, isResolved: true,
                      precomputedNegatives: precomputedNegatives, neededMask: neededMask,
                      analyticalJacobian: true,
                      destination: destination)
    }

    func solved(stock: Stock, settings: DevelopSettings, isResolved: Bool = false,
                precomputedNegatives: NegativeTable? = nil,
                neededMask: (UInt64, UInt64)? = nil) throws -> (values: [SIMD4<Float>], heldAtWhite: [Bool]) {
        let entries = PrintToneTableInfo.entries
        var values = [SIMD4<Float>](repeating: .zero, count: entries)
        var heldAtWhite = [Bool](repeating: false, count: entries)
        try values.withUnsafeMutableBufferPointer { valBuf in
            try heldAtWhite.withUnsafeMutableBufferPointer { heldBuf in
                try solveInto(stock: stock, settings: settings, isResolved: isResolved,
                              precomputedNegatives: precomputedNegatives, neededMask: neededMask,
                              analyticalJacobian: false,
                              destination: valBuf, heldAtWhite: heldBuf)
            }
        }
        return (values, heldAtWhite)
    }

    private func solveInto(stock: Stock, settings: DevelopSettings, isResolved: Bool,
                           precomputedNegatives: NegativeTable?,
                           neededMask: (UInt64, UInt64)?,
                           analyticalJacobian: Bool,
                           destination: UnsafeMutableBufferPointer<SIMD4<Float>>,
                           heldAtWhite: UnsafeMutableBufferPointer<Bool>? = nil) throws {
        guard burn.isFinite, dodge.isFinite, referenceStops.isFinite, burn >= 0, dodge >= 0 else { throw PrintToneError.invalidValues }
        let stock = isResolved ? stock : ((try? stock.resolved(processID: settings.processID, printMediumID: settings.printMediumID)) ?? stock)
        let rated = settings.exposureStops(boxSpeed: stock.boxSpeed)
        let map = stock.printExposureMap
        let encoding = stock.negative.encoding
        let luma = SIMD3<Float>(0.2627, 0.6780, 0.0593)
        let offset: SIMD3<Float>
        if usesNeutralOffset {
            let paperStops = settings.labBalance + SIMD3<Float>(repeating: settings.printExposure)
            let neutralStops = SIMD3<Float>(repeating: dot(paperStops, luma))
            let chroma = paperStops - neutralStops
            let spread = chroma.max() - chroma.min()
            let t = min(max((spread - 0.20) / (0.60 - 0.20), 0), 1)
            let keep = 1 - t * t * (3 - 2 * t)
            offset = map.offset(along: keep == 1 && !map.isDiagonal ? paperStops : neutralStops + chroma * keep)
        } else {
            offset = settings.printOffset(map)
        }
        let shape = try self.shape()
        let burnColour = shape.burnColour
        let whiteHold = try whiteHold()
        let isMonochrome = stock.monochrome != nil
        let isLayerLog = stock.negativeCoordinateSpace == .layerLog
        let solveColour = holdsColour && !isMonochrome
        let uniformStop = map.uniformStop
        let logMidGray = log2(Float(0.18))
        let gray = stockGray(stock: stock, settings: settings)
        let negValues = precomputedNegatives.flatMap { $0.gray == gray ? $0.values : nil }
        let layerExposure = (negValues == nil && isLayerLog)
            ? LayerExposureFast(stock: stock, illuminantID: settings.captureIlluminantID) : nil
        let ratedGain = exp2(rated)

        let entries = PrintToneTableInfo.entries
        let destPtr = destination.baseAddress!
        let heldPtr = heldAtWhite?.baseAddress

        stock.negative.withSampler { negSampler in
            stock.print.withSampler { printSampler in
                @inline(__always)
                func printed(_ amounts: SIMD3<Float>) -> SIMD3<Float> {
                    printSampler.sample(encoded: LUT3D.clamp(amounts, .zero, SIMD3(repeating: 1)))
                }
                let white = solveColour && whiteHold != nil ? printed(SIMD3(repeating: 1)) : .zero
                let h: Float = 0.004
                let twoH: Float = 2 * h
                let dx = SIMD3<Float>(h, 0, 0)
                let dy = SIMD3<Float>(0, h, 0)
                let dz = SIMD3<Float>(0, 0, h)

                @inline(__always)
                func solveEntry(_ index: Int, previousAnswered: (value: SIMD3<Float>, plain: SIMD3<Float>)?)
                    -> (value: SIMD4<Float>, held: Bool, answered: (value: SIMD3<Float>, plain: SIMD3<Float>)?, needsPrevious: Bool) {
                    let scene = PrintToneTableInfo.firstStops + Float(index) * PrintToneTableInfo.stepStops
                    let stopsHere = Self.stops(baseLog2: logMidGray + scene, ratedStops: rated, burn: burn, dodge: dodge,
                                               referenceStops: referenceStops, shape: shape)
                    guard stopsHere != 0 else { return (.zero, false, nil, false) }
                    let colourShare = !isMonochrome ? min(max(-stopsHere, 0) * burnColour, 1) : 0
                    let plain = stopsHere * uniformStop
                    guard solveColour else { return (SIMD4(plain, colourShare), false, previousAnswered, false) }
                    let negative: SIMD3<Float>
                    if let negValues {
                        negative = negValues[index]
                    } else if let layerExposure {
                        let level = encoding.midGray * exp2(scene)
                        let exposed = GamutCompression.compress(gray.map { $0 * level } ?? SIMD3(repeating: level)) * ratedGain
                        negative = negSampler.storedSample(layerExposure.address(exposed: exposed))
                    } else {
                        negative = negSampler.sample(encoded: SIMD3<Float>(repeating: encoding.encode(encoding.midGray * exp2(scene + rated))))
                    }
                    let film = negative + offset
                    let unmoved = printed(film)
                    let movedPlain: SIMD3<Float>
                    var initC0 = SIMD3<Float>.zero
                    var initC1 = SIMD3<Float>.zero
                    var initC2 = SIMD3<Float>.zero
                    if analyticalJacobian {
                        let s0 = printSampler.sampleWithJacobian(unitEncoded: film + plain)
                        movedPlain = s0.value
                        initC0 = s0.dx
                        initC1 = s0.dy
                        initC2 = s0.dz
                    } else {
                        movedPlain = printed(film + plain)
                    }
                    let wanted = dot(movedPlain, luma)
                    let base = dot(unmoved, luma)
                    guard base > 1e-5, wanted > 1e-6 else { return (SIMD4(plain, colourShare), false, nil, false) }
                    let target = unmoved * (wanted / base)
                    var delta = plain
                    let limit = abs(plain) + SIMD3(repeating: 0.002)
                    let lowBound = plain - limit
                    let highBound = plain + limit

                    @inline(__always)
                    func columnAt(_ d: SIMD3<Float>, _ axis: SIMD3<Float>) -> SIMD3<Float> {
                        ((printed(film + (d + axis)) - target) - (printed(film + (d - axis)) - target)) / twoH
                    }

                    var cachedCol0: SIMD3<Float>?
                    var cachedCol1: SIMD3<Float>?
                    var cachedCol2: SIMD3<Float>?

                    if let whiteHold {
                        let here = movedPlain
                        let nearX = here.x >= white.x - whiteHold.margin
                        let nearY = here.y >= white.y - whiteHold.margin
                        let nearZ = here.z >= white.z - whiteHold.margin
                        var atWhite = false
                        if nearX || nearY || nearZ {
                            if map.isDiagonal {
                                if nearX {
                                    let c0 = columnAt(delta, dx); cachedCol0 = c0
                                    if c0.x * map.units.x <= whiteHold.slope { atWhite = true }
                                }
                                if !atWhite && nearY {
                                    let c1 = columnAt(delta, dy); cachedCol1 = c1
                                    if c1.y * map.units.y <= whiteHold.slope { atWhite = true }
                                }
                                if !atWhite && nearZ {
                                    let c2 = columnAt(delta, dz); cachedCol2 = c2
                                    if c2.z * map.units.z <= whiteHold.slope { atWhite = true }
                                }
                            } else {
                                let c0 = columnAt(delta, dx)
                                let c1 = columnAt(delta, dy)
                                let c2 = columnAt(delta, dz)
                                cachedCol0 = c0; cachedCol1 = c1; cachedCol2 = c2
                                if let ops = map.offsetPerStop {
                                    if nearX {
                                        let s = ops[0]
                                        if c0.x * s.x + c1.x * s.y + c2.x * s.z <= whiteHold.slope { atWhite = true }
                                    }
                                    if !atWhite && nearY {
                                        let s = ops[1]
                                        if c0.y * s.x + c1.y * s.y + c2.y * s.z <= whiteHold.slope { atWhite = true }
                                    }
                                    if !atWhite && nearZ {
                                        let s = ops[2]
                                        if c0.z * s.x + c1.z * s.y + c2.z * s.z <= whiteHold.slope { atWhite = true }
                                    }
                                } else {
                                    if nearX && c0.x * map.units.x <= whiteHold.slope { atWhite = true }
                                    else if nearY && c1.y * map.units.y <= whiteHold.slope { atWhite = true }
                                    else if nearZ && c2.z * map.units.z <= whiteHold.slope { atWhite = true }
                                }
                            }
                        }
                        if atWhite {
                            let kept = previousAnswered.map { plain * $0.value / $0.plain } ?? plain
                            return (SIMD4(LUT3D.clamp(kept, lowBound, highBound), colourShare), true, previousAnswered, true)
                        }
                    }

                    var curError = movedPlain - target
                    var best = delta
                    var runFiniteDifference = !analyticalJacobian
                    if analyticalJacobian {
                        var bestErrSq = simd_length_squared(curError)
                        var c0 = initC0, c1 = initC1, c2 = initC2
                        for _ in 0..<8 {
                            if bestErrSq <= 1e-14 { break }
                            let r0 = simd_cross(c1, c2)
                            let det = simd_dot(c0, r0)
                            guard abs(det) > 1e-9 else { break }
                            let invDet = 1.0 / det
                            let r1 = simd_cross(c2, c0)
                            let r2 = simd_cross(c0, c1)
                            let step = SIMD3<Float>(
                                simd_dot(r0, curError),
                                simd_dot(r1, curError),
                                simd_dot(r2, curError)
                            ) * invDet
                            guard step.x.isFinite, step.y.isFinite, step.z.isFinite else { break }
                            let nextDelta = LUT3D.clamp(delta - step, lowBound, highBound)
                            if nextDelta == delta { break }
                            delta = nextDelta
                            let sample = printSampler.sampleWithJacobian(unitEncoded: film + delta)
                            c0 = sample.dx; c1 = sample.dy; c2 = sample.dz
                            curError = sample.value - target
                            let errSq = simd_length_squared(curError)
                            if errSq < bestErrSq { best = delta; bestErrSq = errSq }
                        }
                        if bestErrSq > 1e-12 {
                            delta = plain
                            curError = movedPlain - target
                            best = plain
                            runFiniteDifference = true
                        }
                    }
                    if runFiniteDifference {
                        var bestError = simd_length(curError)
                        for iter in 0..<8 {
                            if curError == .zero { break }
                            let c0: SIMD3<Float>
                            let c1: SIMD3<Float>
                            let c2: SIMD3<Float>
                            if iter == 0 {
                                c0 = cachedCol0 ?? columnAt(delta, dx)
                                c1 = cachedCol1 ?? columnAt(delta, dy)
                                c2 = cachedCol2 ?? columnAt(delta, dz)
                            } else {
                                c0 = columnAt(delta, dx)
                                c1 = columnAt(delta, dy)
                                c2 = columnAt(delta, dz)
                            }
                            let jacobian = simd_float3x3(c0, c1, c2)
                            guard abs(jacobian.determinant) > 1e-9 else { break }
                            let step = jacobian.inverse * curError
                            guard step.x.isFinite, step.y.isFinite, step.z.isFinite else { break }
                            let nextDelta = LUT3D.clamp(delta - step, lowBound, highBound)
                            if nextDelta == delta { break }
                            delta = nextDelta
                            curError = printed(film + delta) - target
                            let size = simd_length(curError)
                            if size < bestError { best = delta; bestError = size }
                        }
                    }
                    return (SIMD4(best, colourShare), false, (best, plain), false)
                }

                if let mask = neededMask {
                    var compLo: UInt64 = 0, compHi: UInt64 = 0
                    var heldLo: UInt64 = 0, heldHi: UInt64 = 0
                    var hasAnsLo: UInt64 = 0, hasAnsHi: UInt64 = 0
                    @inline(__always) func testBit(_ lo: UInt64, _ hi: UInt64, _ i: Int) -> Bool {
                        i < 64 ? ((lo & (UInt64(1) << UInt64(i))) != 0) : ((hi & (UInt64(1) << UInt64(i - 64))) != 0)
                    }
                    @inline(__always) func setBit(_ lo: inout UInt64, _ hi: inout UInt64, _ i: Int) {
                        if i < 64 { lo |= UInt64(1) << UInt64(i) } else { hi |= UInt64(1) << UInt64(i - 64) }
                    }
                    withUnsafeTemporaryAllocation(of: (SIMD3<Float>, SIMD3<Float>).self, capacity: entries) { ansBuf in
                        let ansPtr = ansBuf.baseAddress!
                        @inline(__always) func store(_ index: Int, _ value: SIMD4<Float>, _ held: Bool,
                                                     _ answered: (value: SIMD3<Float>, plain: SIMD3<Float>)?) {
                            destPtr[index] = value
                            if held {
                                setBit(&heldLo, &heldHi, index)
                                heldPtr?[index] = true
                            }
                            if let answered {
                                ansPtr[index] = (answered.value, answered.plain)
                                setBit(&hasAnsLo, &hasAnsHi, index)
                            }
                            setBit(&compLo, &compHi, index)
                        }
                        func ensure(_ index: Int) {
                            if testBit(compLo, compHi, index) { return }
                            let res = solveEntry(index, previousAnswered: nil)
                            if !res.needsPrevious {
                                store(index, res.value, res.held, res.answered)
                                return
                            }
                            var prev: (value: SIMD3<Float>, plain: SIMD3<Float>)? = nil
                            var j = index - 1
                            while j >= 0 {
                                if testBit(compLo, compHi, j) {
                                    if !testBit(heldLo, heldHi, j) {
                                        if testBit(hasAnsLo, hasAnsHi, j) {
                                            let a = ansPtr[j]
                                            prev = (a.0, a.1)
                                        }
                                        break
                                    }
                                } else {
                                    let r = solveEntry(j, previousAnswered: nil)
                                    if !r.needsPrevious {
                                        store(j, r.value, r.held, r.answered)
                                        prev = r.answered
                                        break
                                    }
                                }
                                j -= 1
                            }
                            let resolved = solveEntry(index, previousAnswered: prev)
                            store(index, resolved.value, resolved.held, prev)
                        }
                        var lo = mask.0
                        while lo != 0 {
                            let bit = lo.trailingZeroBitCount
                            lo &= lo &- 1
                            if bit < entries { ensure(bit) }
                        }
                        var hi = mask.1
                        while hi != 0 {
                            let bit = 64 + hi.trailingZeroBitCount
                            hi &= hi &- 1
                            if bit < entries { ensure(bit) }
                        }
                    }
                } else {
                    var answered: (value: SIMD3<Float>, plain: SIMD3<Float>)?
                    for index in 0..<entries {
                        let res = solveEntry(index, previousAnswered: answered)
                        destPtr[index] = res.value
                        if res.held { heldPtr?[index] = true }
                        answered = res.answered
                    }
                }
            }
        }
    }
}

public enum PrintToneError: Error, LocalizedError, Equatable {
    case unsupportedVersion(String)
    case invalidValues

    public var errorDescription: String? {
        switch self {
        case .unsupportedVersion(let version): return "This recipe's tone step needs version \(version), which this build does not have."
        case .invalidValues: return "This recipe's tone step has invalid values."
        }
    }
}

extension PrintTone: Codable {
    private enum CodingKeys: String, CodingKey { case burn, dodge, referenceStops, version }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        burn = try values.decode(Float.self, forKey: .burn)
        dodge = try values.decode(Float.self, forKey: .dodge)
        referenceStops = try values.decode(Float.self, forKey: .referenceStops)
        version = try values.decode(String.self, forKey: .version)
        guard burn.isFinite, dodge.isFinite, referenceStops.isFinite, burn >= 0, dodge >= 0 else {
            throw DecodingError.dataCorruptedError(forKey: .burn, in: values, debugDescription: "A tone step must have finite values, zero or more.")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(burn, forKey: .burn)
        try values.encode(dodge, forKey: .dodge)
        try values.encode(referenceStops, forKey: .referenceStops)
        try values.encode(version, forKey: .version)
    }
}

struct PrintToneTableInfo {
    static let firstStops: Float = -10
    static let stepStops: Float = 0.25
    static let entries = 73

    var start: Float = PrintToneTableInfo.firstStops
    var step: Float = PrintToneTableInfo.stepStops
    var count: UInt32 = UInt32(PrintToneTableInfo.entries)
    var followsGray: UInt32 = 0
    var gray = SIMD3<Float>(repeating: 1)

    init(gray: SIMD3<Float>? = nil) {
        if let gray {
            followsGray = 1
            self.gray = gray
        }
    }
}

extension PrintTone {
    static func takingColour(from scene: SIMD3<Float>, share: Float, gray: SIMD3<Float>?) -> SIMD3<Float> {
        let balanced = gray.map { scene / $0 } ?? scene
        let level = (balanced * Rec2020.luma).sum()
        let spread = (balanced.max() - balanced.min()) / max(level, 1e-4)
        let x = min(max((spread - 0.5) * 2, 0), 1)
        let taken = share * (1 - x * x * (3 - 2 * x))
        guard let gray else { return scene + taken * (SIMD3(repeating: level) - scene) }
        return scene + taken * (gray * (scene * Rec2020.luma).sum() - scene)
    }
}

extension Stock {
    func toneGray(illuminantID: String?) -> SIMD3<Float> {
        let scene = SIMD3<Float>(repeating: 1)
        guard negativeCoordinateSpace == .layerLog, monochrome == nil else { return scene }
        let layer = LayerExposureParameters(stock: self, illuminantID: illuminantID)
        var gray = layer.cameraGray
        let alike = layer.matrix.inverse * (scene / layer.targetGain)
        if alike.min() > 0, alike.x.isFinite, alike.y.isFinite, alike.z.isFinite, simd_reduce_max(simd_abs(alike - scene)) > 1e-5 {
            gray = layer.cameraGray * alike
        }
        guard gray != scene, gray.min() > 0 else { return scene }
        return gray / simd_dot(gray, Rec2020.luma)
    }
}
