import Foundation
import simd

/// Auto's tone step: a local burn and dodge in print exposure, the darkroom's own way of holding a
/// bright sky and lifting a dim foreground on one sheet of paper (docs/research/auto/balance-research.md,
/// section 7b).
///
/// It acts on the print, so grain, halation and the film's toe stay what the negative recorded, and only
/// a burn also reaches the negative, for colour (below). Each pixel's offset comes from its local tone base
/// (`ToneBaseField`), so a region moves as one and keeps its texture. `burn` darkens light above the print's mid-gray and
/// `dodge` lightens light below it, both in paper stops at their strongest, like the print exposure
/// and lab balance they add to. A dodge fades out where the negative holds too little to show, since
/// lifting there only prints a flat gray: `local-tone`'s measurements through the baked stocks keep a
/// half of a scene gain's texture 3.7 stops under the metered gray and 0.15 at 4.5 under.
///
/// A burn squeezes a sky's range of light by about half, but the film's contrast still applies to the sky's colour, so
/// a pale sky brought down off the paper's shoulder turned a deep blue that the scene never had. So a burn takes a share
/// of pale light's colour away before the negative, keeping its luminance. Saturated light keeps its own: a flower, or a
/// lamp's patch of orange on a night street, is not a sky.
public struct PrintTone: Sendable, Equatable, Hashable {
    /// The curve and table a recipe's values were made for. A new curve or a new table is a new version, and a recipe keeps
    /// the one it recorded, so a frame saved on an older one renders as it did.
    /// 2026-11-05-2: the first.
    /// 2026-11-23-1: the same curve; the table no longer solves where a channel of the print is already at the paper's white
    /// (`WhiteHold`).
    /// 2026-12-05-1: the same curve and white hold; the table solves around the achromatic exposure offset of `settings`
    /// rather than adding chromatic `labBalance` to a daylight gray, so burning and dodging an indoor-balanced frame stays
    /// neutral instead of shifting warm highlights and shadows orange.
    /// 2026-12-10-1: the same curve, white hold and offset; the gray the table holds and a burn takes colour toward is the
    /// stock's own (`Stock.toneGray`), not the scene's. They are one gray wherever the scene's gray exposes the stock's three
    /// layers alike, so a daylight stock under its native light renders the bytes of 2026-12-05-1. A schema 3 tungsten stock
    /// prints the scene's gray blue and a 3200 K gray neutral: there the earlier versions held the blue's colour and tinted
    /// the neutral, blue in a dodged shadow and yellow in a burned highlight.
    public static let currentVersion = "2026-12-10-1"

    /// Every version this build renders, oldest first.
    public static let versions = ["2026-11-05-2", "2026-11-23-1", "2026-12-05-1", "2026-12-10-1"]

    public static let identity = PrintTone()

    /// How far a pixel's weights reach, in stops. `u` is the base against the print's mid-gray, the
    /// aim; `negative` is the base against a metered gray as the negative received it.
    public struct Shape: Sendable, Equatable, Hashable {
        /// A burn rises over `burnRise` in `u`, long and gently, since a steep rise flattens the tones it crosses and past
        /// the negative's own contrast reverses them into halos. Above `burnFall` it falls to `burnKeep` of itself, so the
        /// paper's white stays white.
        public var burnRise: ClosedRange<Float>
        public var burnFall: ClosedRange<Float>
        public var burnKeep: Float
        /// A dodge rises over `dodgeRise` in `u` and falls away over `dodgeFall` toward mid-gray.
        public var dodgeRise: ClosedRange<Float>
        public var dodgeFall: ClosedRange<Float>
        /// The dodge's share follows the negative's signal, from none to all over this range.
        public var support: ClosedRange<Float>
        /// The share of the scene's colour a burn takes away, for each paper stop it burns.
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

        /// The shape of 2026-11-05-2 and 2026-11-23-1 (docs/research/auto/balance-research.md, section 7d).
        public static let v2026_11_05_2 = Shape(burnRise: -0.25...4.5, burnFall: 4.5...5.5, burnKeep: 0.4, burnColour: 0.7,
                                                dodgeRise: -4.0 ... -2.0, dodgeFall: -0.75...0.5, support: -4.6 ... -2.9)
    }

    /// Where the table stops solving: a channel of the print is at the paper's white when a paper stop of print exposure moves
    /// it by no more than `slope` there, or the wrong way, and it is within `margin` of the print of the densest negative the
    /// stock's Print LUT holds.
    ///
    /// There a burn cannot hold a gray's colour, since that channel no longer answers to its dye, and the solve has no answer:
    /// its Jacobian is singular (on Pro 400H the red column falls to a fifteenth of the green and parallel to it) or a channel
    /// has turned over (the 2383 print's green on Vision3 500T Cinema, at 0.97), and Newton's steps land on the corners of
    /// their box, a different one from one entry to the next: (+0.002, -0.045, +0.002) beside (-0.017, -0.017, -0.017) on
    /// Pro 400H, 0.062 between neighbours where the plain offset takes 0.009. The table is read at a pixel's base, so a small
    /// dark detail under a white sky takes the corner: on Pro 400H, dots 4 stops under a sky at +5.75 to +6.25 swing to a* +8.6
    /// and back. So those entries keep the last answer below them, as a share of the plain offset in each channel, within the
    /// solve's own box. The plain offset itself would not do: just below white the solve has Pro 400H's red at its bound,
    /// twice the plain offset, and dropping to the plain offset jumps 0.040 between neighbours where the table's test allows
    /// 0.031.
    ///
    /// Measured 2026-11-23 on the 14 baked stocks (`~/Documents/ArgentResearch/test-baselines-20261123.noindex/print-tone/`).
    /// Over the settings Auto makes, 2,520 a stock (four ratings, aims from -1.5 to 1.5 with their gray compensation, casts,
    /// Warm, burns 0.1 to 1.25, dodges up to 0.5), a step beyond the table test's limit at the light end goes from 3,766
    /// settings on the ten stocks other than Portra to 30: 18 on Ektar, where the solve keeps the plain offset on the way to
    /// white, 10 on Cinema, and Vision3 500T's 2, which the solve alone had too. The Portra stocks' steps, at their print's
    /// flat points, are the same before and after. Every stock reaches white at some aim, Portra 800 on 6 of its 183,960
    /// entries. A held channel is within 0.011 of white, and the Portra stocks' flat points, 0.09 to 0.11 under it, never
    /// are. At print offset 0, the table test's settings, a slope of 0.001 leaves eight of Cinema's settings with a step
    /// beyond the limit and 0.002 to 0.006 none; at 0.006 ColorPlus and Gold, whose tables have no such step there, begin to
    /// move.
    struct WhiteHold: Sendable, Equatable {
        var slope: Float
        var margin: Float

        static let v2026_11_23_1 = WhiteHold(slope: 0.003, margin: 0.05)
    }

    /// Paper stops of darkening at the burn's strongest, zero or more.
    public var burn: Float
    /// Paper stops of lightening at the dodge's strongest, zero or more.
    public var dodge: Float
    /// The print's mid-gray in scene stops against 0.18: the aim the print brings to density.
    public var referenceStops: Float
    public var version: String
    /// The curve when a measurement tries another, else the version's.
    var shapeOverride: Shape?
    /// Whether the offset keeps a gray's colour; a measurement turns it off to show what it costs.
    var holdsColour = true

    public init(burn: Float = 0, dodge: Float = 0, referenceStops: Float = 0,
                version: String = PrintTone.currentVersion) {
        self.burn = burn
        self.dodge = dodge
        self.referenceStops = referenceStops
        self.version = version
    }

    public var usesNeutralOffset: Bool { version == "2026-12-05-1" || version == "2026-12-10-1" }

    /// Whether the table is solved around the stock's own gray and a burn takes colour toward it (2026-12-10-1).
    var followsStockGray: Bool { version == "2026-12-10-1" }

    /// The gray this tone step holds on `stock` under `settings`' capture light, at luminance 1, where it is not the scene's
    /// own: `nil` on every version before 2026-12-10-1 and wherever the stock's gray is the scene's, so those renders take
    /// the path they always took, bit for bit. `stock` is resolved to the settings' process and print medium.
    func stockGray(stock: Stock, settings: DevelopSettings) -> SIMD3<Float>? {
        guard followsStockGray else { return nil }
        let gray = stock.toneGray(illuminantID: settings.captureIlluminantID)
        return gray == SIMD3(repeating: 1) ? nil : gray
    }

    /// Whether the render reads the tone base and offsets the print. Identity takes the original render
    /// path, bit for bit.
    public var isActive: Bool { burn != 0 || dodge != 0 }

    public static func supports(version: String) -> Bool { versions.contains(version) }

    /// The curve of `version`, or the measurement's.
    public func shape() throws -> Shape {
        if let shapeOverride { return shapeOverride }
        switch version {
        case "2026-11-05-2", "2026-11-23-1", "2026-12-05-1", "2026-12-10-1": return .v2026_11_05_2
        default: throw PrintToneError.unsupportedVersion(version)
        }
    }

    /// Where `version`'s table stops solving at the paper's white; 2026-11-05-2 solves every entry.
    func whiteHold() throws -> WhiteHold? {
        switch version {
        case "2026-11-05-2": return nil
        case "2026-11-23-1", "2026-12-05-1", "2026-12-10-1": return .v2026_11_23_1
        default: throw PrintToneError.unsupportedVersion(version)
        }
    }

    /// The offset in paper stops for a pixel whose base is `baseLog2`, log2 of its local luminance:
    /// what `table` holds for the GPU. `ratedStops` is what the rating adds to the negative.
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

    /// Precomputes the negative dye amounts for all `PrintToneTableInfo.entries` scene levels.
    /// Invariant across print exposure, lab balance, burn, dodge, and referenceStops for a given
    /// resolved stock, rating, monochrome filter, and capture illuminant.
    package static func negativeTable(resolvedStock stock: Stock, settings: DevelopSettings) -> [SIMD3<Float>] {
        let rated = settings.exposureStops(boxSpeed: stock.boxSpeed)
        let encoding = stock.negative.encoding
        let isLayerLog = stock.negativeCoordinateSpace == .layerLog
        let entries = PrintToneTableInfo.entries
        return [SIMD3<Float>](unsafeUninitializedCapacity: entries) { buf, initialized in
            stock.negative.withSampler { negSampler in
                if isLayerLog {
                    let layer = LayerExposureFast(stock: stock, illuminantID: settings.captureIlluminantID)
                    let gain = exp2(rated)
                    for index in 0..<entries {
                        let scene = PrintToneTableInfo.firstStops + Float(index) * PrintToneTableInfo.stepStops
                        let exposed = GamutCompression.compress(SIMD3<Float>(repeating: encoding.midGray * exp2(scene))) * gain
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
    }

    /// The render's table for this tone through `stock` with `settings`' rating and print offset: for each scene level,
    /// the offset in dye amounts per channel that moves a gray there by `stops` of print exposure in lightness and keeps the
    /// colour it prints without the tone step, and in `w` the share of the scene's colour its burn takes away.
    ///
    /// The same stops on all three channels would not: at print exposure a highlight sits on the paper's shoulder, which
    /// takes the negative's three layers to one white, and a burn brings it down off the shoulder to where they differ, so
    /// a white sky printed lavender on Portra 400 (found by eye, docs/research/auto/balance-research.md, section 7c).
    /// So each entry solves the three channels through the stock's own LUTs for the lightness the plain offset gives, with
    /// the unmoved print's chromaticity. What a burn does to coloured light stays the print exposure it is. Since 2026-11-23-1
    /// an entry where a channel is already at the paper's white keeps the answer below it instead (`WhiteHold`). Since
    /// 2026-12-10-1 the gray is the stock's own (`stockGray`).
    func table(stock: Stock, settings: DevelopSettings) throws -> [SIMD4<Float>] {
        try solved(stock: stock, settings: settings).values
    }

    package func table(resolvedStock stock: Stock, settings: DevelopSettings,
                       precomputedNegatives: [SIMD3<Float>]? = nil) throws -> [SIMD4<Float>] {
        try solved(stock: stock, settings: settings, isResolved: true, precomputedNegatives: precomputedNegatives).values
    }

    /// `table`, and for each entry whether it kept the answer below it at the paper's white.
    func solved(stock: Stock, settings: DevelopSettings, isResolved: Bool = false,
                precomputedNegatives: [SIMD3<Float>]? = nil) throws -> (values: [SIMD4<Float>], heldAtWhite: [Bool]) {
        guard burn.isFinite, dodge.isFinite, referenceStops.isFinite, burn >= 0, dodge >= 0 else { throw PrintToneError.invalidValues }
        let stock = isResolved ? stock : ((try? stock.resolved(processID: settings.processID, printMediumID: settings.printMediumID)) ?? stock)
        let rated = settings.exposureStops(boxSpeed: stock.boxSpeed)
        // Stops become dye offsets through the stock's map, so a burn or dodge is one on every paper layer (`PrintExposureMap`).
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
            // Keeping all the chroma is the stops themselves. Through the Jacobian the split's last-bit rounding would move
            // every channel's offset, so there they are taken as they are, and the table is the earlier versions' to the
            // bit wherever the split does not act. The diagonal keeps the split's rounding, as every table had it.
            offset = map.offset(along: keep == 1 && !map.isDiagonal ? paperStops : neutralStops + chroma * keep)
        } else {
            offset = settings.printOffset(map)
        }
        let shape = try self.shape()
        let burnColour = shape.burnColour
        let whiteHold = try whiteHold()
        let isMonochrome = stock.monochrome != nil
        let isLayerLog = stock.negativeCoordinateSpace == .layerLog
        let gradeContrast = settings.paperGrade.contrast
        let uniformStop = map.uniformStop
        let logMidGray = log2(Float(0.18))
        // Negatives worked out ahead are the scene's gray (`negativeTable`): where the stock's own is another, each entry's is
        // read here, on that gray.
        let gray = stockGray(stock: stock, settings: settings)
        let precomputedNegatives = gray == nil ? precomputedNegatives : nil
        let layerExposure = (precomputedNegatives == nil && isLayerLog)
            ? LayerExposureFast(stock: stock, illuminantID: settings.captureIlluminantID) : nil
        let ratedGain = exp2(rated)

        let entries = PrintToneTableInfo.entries
        var values = [SIMD4<Float>]()
        values.reserveCapacity(entries)
        var heldAtWhite = [Bool](repeating: false, count: entries)

        stock.negative.withSampler { negSampler in
            stock.print.withSampler { printSampler in
                @inline(__always)
                func printed(_ amounts: SIMD3<Float>) -> SIMD3<Float> {
                    let adjusted = isMonochrome
                        ? SIMD3<Float>(repeating: 0.5 + (amounts.x - 0.5) * gradeContrast)
                        : amounts
                    return printSampler.sample(encoded: LUT3D.clamp(adjusted, .zero, SIMD3(repeating: 1)))
                }
                let white = printed(SIMD3(repeating: 1))
                // The last entry below that the solve answered, and its plain offset.
                var answered: (value: SIMD3<Float>, plain: SIMD3<Float>)?
                let h: Float = 0.004
                let twoH: Float = 2 * h
                let dx = SIMD3<Float>(h, 0, 0)
                let dy = SIMD3<Float>(0, h, 0)
                let dz = SIMD3<Float>(0, 0, h)

                for index in 0..<entries {
                    let scene = PrintToneTableInfo.firstStops + Float(index) * PrintToneTableInfo.stepStops
                    let stopsHere = Self.stops(baseLog2: logMidGray + scene, ratedStops: rated, burn: burn, dodge: dodge,
                                               referenceStops: referenceStops, shape: shape)
                    guard stopsHere != 0 else { values.append(.zero); answered = nil; continue }
                    let colourShare = !isMonochrome ? min(max(-stopsHere, 0) * burnColour, 1) : 0
                    let negative: SIMD3<Float>
                    if let precomputedNegatives {
                        negative = precomputedNegatives[index]
                    } else if let layerExposure {
                        // `gray` is only ever a layer-log stock's (`Stock.toneGray`).
                        let level = encoding.midGray * exp2(scene)
                        let exposed = GamutCompression.compress(gray.map { $0 * level } ?? SIMD3(repeating: level)) * ratedGain
                        negative = negSampler.storedSample(layerExposure.address(exposed: exposed))
                    } else {
                        negative = negSampler.sample(encoded: SIMD3<Float>(repeating: encoding.encode(encoding.midGray * exp2(scene + rated))))
                    }
                    let film = negative + offset
                    let plain = stopsHere * uniformStop
                    guard holdsColour, !isMonochrome else { values.append(SIMD4(plain, colourShare)); continue }
                    let unmoved = printed(film)
                    let movedPlain = printed(film + plain)
                    let wanted = dot(movedPlain, luma)
                    let base = dot(unmoved, luma)
                    guard base > 1e-5, wanted > 1e-6 else { values.append(SIMD4(plain, colourShare)); answered = nil; continue }
                    let target = unmoved * (wanted / base)
                    // Newton on the three channels from the plain offset, each kept within its own size of it.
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
                            let kept = answered.map { plain * $0.value / $0.plain } ?? plain
                            values.append(SIMD4(LUT3D.clamp(kept, lowBound, highBound), colourShare))
                            heldAtWhite[index] = true
                            continue
                        }
                    }

                    var curError = movedPlain - target
                    var best = delta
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
                    values.append(SIMD4(best, colourShare))
                    answered = (best, plain)
                }
            }
        }
        return (values, heldAtWhite)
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

/// Mirrors `struct PrintToneTableInfo` in the Metal source: the table's scene levels, in stops against 0.18, past the
/// range of every stock's Negative LUT and every aim's reach, and for the Negative LUT pass the gray a burn takes colour
/// toward where it is not the scene's (`PrintTone.stockGray`).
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
    /// What a burn leaves of the light `scene` when its table gives `share` of the colour to take (`print_tone_colour` in the
    /// Metal source, which this mirrors for `PrintPatchResponse`). Pale light goes toward gray and keeps its luminance: a burn
    /// takes its colour, not its exposure. Light whose brightest channel is half its luminance above its darkest begins to keep
    /// its colour, and at its whole luminance keeps all of it.
    ///
    /// With `gray` (`stockGray`, of luminance 1) pale is measured on the light as a share of that gray, and the colour goes
    /// toward that gray at the light's own luminance. Of the two neutrals a pale light could go to on a tungsten stock, that
    /// gray at the light's luminance and that gray at the luminance of the light as a share of it, the first prints nearer the
    /// light's own lightness: 0.2 L* from it against 1.1 at mid-gray for the gray with a fifth more red and a seventh less
    /// blue, and 0.6 to 0.7 against 0.7 to 0.9 on average over eight tints and five levels on the three tungsten stocks
    /// (2026-12-10).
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
    /// The scene gray this stock is timed to print neutral under the capture light `illuminantID` (`nil` for its native
    /// light), at luminance 1: the gray that exposes its three layers alike, which is the gray `RollControls.referenceCast`
    /// has the cast of. It is the scene's own gray, exactly, on a stock that is not layer-log or is monochrome, and on a
    /// daylight stock under its native light.
    ///
    /// Under the native light it is the light's own gray (`exposureTransform.nativeReferenceGray`: the 3200 K gray on a
    /// tungsten stock, which prints the scene's gray blue). Under another light that light's gray exposes the layers as its
    /// `targetGain`, so the gray that exposes them alike is that gray through the inverse of the gain and the matrix: under
    /// daylight through an 85B on a tungsten stock it is within 0.35 stop of the scene's gray again, 1.4 stops from the
    /// stock's native gray (2026-12-10, CineStill 800T).
    ///
    /// Alike before the exposure's soft floor (`LayerExposureParameters.exposure`), whose term follows each layer's gain. Under
    /// the native light, of one gain, that is alike exactly. Under a light of unequal gains the floor leaves the layers 0.0005
    /// of their exposure apart at the most, over the 59 pairs of stock and light in the bake (2026-12-10): a half-float step,
    /// which `PrintToneTests` holds under 0.001 through the whole transform on every pair, so a bake with a deeper floor shows.
    func toneGray(illuminantID: String?) -> SIMD3<Float> {
        let scene = SIMD3<Float>(repeating: 1)
        guard negativeCoordinateSpace == .layerLog, monochrome == nil else { return scene }
        let layer = LayerExposureParameters(stock: self, illuminantID: illuminantID)
        var gray = layer.cameraGray
        let alike = layer.matrix.inverse * (scene / layer.targetGain)
        // A matrix whose rows sum to one and a gain of one leave the light's gray as it is, to rounding.
        if alike.min() > 0, alike.x.isFinite, alike.y.isFinite, alike.z.isFinite, simd_reduce_max(simd_abs(alike - scene)) > 1e-5 {
            gray = layer.cameraGray * alike
        }
        guard gray != scene, gray.min() > 0 else { return scene }
        return gray / simd_dot(gray, Rec2020.luma)
    }
}
