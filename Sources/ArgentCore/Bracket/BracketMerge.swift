import Foundation
import Metal
import simd

/// The merge law of docs/bracket-merge-plan.md section 3.3, steps 1 and 3 to 5: a bracket's decodes, each
/// brought to the base's exposure and weighed by the light it caught, merged into one `LinearFrame` in the
/// base's geometry. It knows nothing of files: the caller decodes each member when asked, and supplies each
/// member's exposure over the base's, its fit to the base, its ISO and its clip.
///
/// The merge streams. The base is decoded and held; each other member is asked for, compared with the base,
/// weighed, added to the sums and let go before the next is asked for. The darkest member is asked for first,
/// so every brighter one, the base included, knows where the darkest says it clipped. A member is asked for a
/// second time only when it is the one chosen to fill a moved region where the base cannot (step 4). What it
/// holds at once is the base, one member, the sums (16 bytes a pixel, `float4`: the weighted sum of light and
/// the sum of weights, at full precision so a pixel only the base gives returns the base's bits) and three
/// half-float planes of trust, 38 bytes a pixel at its peak whatever the member count.
///
/// The law, pixel by pixel:
/// - **Gain.** A member's light times `2^-stops`.
/// - **Trust.** One where the pixel's `clipLevel` is under `Law.trustStart` of the member's clip, falling
///   smoothly to zero at `Law.trustEnd`, and the least of that over `Law.clipReach` sensor pixels around it.
///   Where the darkest member's light says a brighter member clipped, that member's trust falls the same way,
///   however its own decode reads: Apple's highlight recovery can rebuild a clipped pixel below the clip.
/// - **Weight.** Weigh members at the same light in each cell, by their noise and by how closely their
///   detail agrees with the base. The latter uses pixel differences before averaging, so a blurred or
///   slightly displaced edge loses weight even when the means match.
/// - **Edges near clips.** Where a clip suppressed the base, check the result against the base up to
///   the light both can represent. Keep the base's outline on a disagreement narrower than a cell.
/// - **All clipped.** Where no member has weight, the darkest member that covers the pixel stands, as it
///   decodes today.
/// - **Movement.** Each member against the base on a grid of cells (`Law.cellsOnLongSide`), over the pixels
///   both trust whole: where they differ by more than both frames' noise plus what `Law.alignmentPixels` of
///   misalignment can change, and by more than `Law.movedStops`, or one nears clipping where the other
///   sees a dark subject, the member's weight falls to zero over a feathered edge. Where the base
///   cannot hold most of such a region (it clips there, or sits in noise), one member can take it whole.
public struct BracketMerge {
    public static let lawVersion = 2

    public struct Member: Sendable {
        /// This member's exposure over the base's, in stops; 0 for the base.
        public var stops: Double
        /// 9, row-major: the base's normalised coordinates to the member's.
        public var toMember: [Double]
        /// True: the member is read pixel for pixel, never resampled.
        public var isIdentity: Bool
        public var iso: Double
        /// Where this member's raw mode clips, in decode units (`BodyProfile.clip(for:iso:)`).
        public var clip: Float

        public init(stops: Double, toMember: [Double] = Self.identity, isIdentity: Bool = true, iso: Double, clip: Float) {
            self.stops = stops
            self.toMember = toMember
            self.isIdentity = isIdentity
            self.iso = iso
            self.clip = clip
        }

        public static let identity: [Double] = [1, 0, 0, 0, 1, 0, 0, 0, 1]
    }

    public struct Result {
        /// The base's geometry, exposure, pins, picture and lens.
        public var frame: LinearFrame
        /// Real light held, in stops over mid-gray: the darkest member's clip at the base's exposure.
        public var ceilingStops: Double
        public var movedRegions: Int
        /// `r8Unorm` at the frame's size, when asked for: 1 where a member was left out or a region was given to
        /// one member for movement.
        public var moved: PooledTexture?
    }

    public enum Failure: Error, CustomStringConvertible {
        case noMembers
        case baseOutOfRange(Int)
        case notAFit(member: Int)
        case sizesDiffer(member: Int)
        case lensApplied(member: Int)
        case noNoiseModel

        public var description: String {
            switch self {
            case .noMembers: return "A merge needs at least one member."
            case .baseOutOfRange(let base): return "The base, \(base), is not one of the members."
            case .notAFit(let member): return "Member \(member)'s fit is not a 3 by 3 matrix."
            case .sizesDiffer(let member): return "Member \(member) decoded at a size other than the base's."
            case .lensApplied(let member): return "Member \(member) was decoded with its lens corrected; a merge takes decodes before the lens stage."
            case .noNoiseModel: return "The body has no noise model to weigh its frames by."
            }
        }
    }

    /// The law's constants.
    public enum Law {
        /// Where a member's trust starts to fall and where it is gone, as fractions of its clip. G1 measured
        /// RAW 9 against itself a stop and more apart: up to 0.8 of the clip a pixel's light agrees within 0.003
        /// stop at the median and its hue within 0.003 (members ±1 to ±3, 2048 pixels and full size, scaled
        /// and modelled noise); from 0.8 to 0.85 the brighter reads +0.011 stop and 0.017 to 0.021 stop greener,
        /// and clipped pixels recovered below the clip appear from 0.85 at full size. So trust is gone by 0.8, and
        /// starts falling at 0.6, a third of a stop under it, so no weight steps.
        public static let trustStart: Float = 0.6
        public static let trustEnd: Float = 0.8
        /// How far a clipped pixel reaches into its neighbours' decode, in sensor pixels. G1: by distance from
        /// the brighter member's nearest clipped pixel, at full size in 2 by 2 blocks, the first block (1 to 2
        /// pixels) reads 0.03 to 0.06 stop off in hue, the second (3 to 4) 0.010 to 0.013, the third none; at
        /// 2048 pixels the first pixel is off and the second clean. Five pixels covers both.
        public static let clipReach: Float = 5
        /// The movement grid's cells on the long side, at every decode size so a preview and the develop decide
        /// in the same places (G6): half the 960-pixel preview, so a cell is at least 2 by 2 of its pixels.
        /// Chosen, not measured; the owner's moving brackets may move it.
        public static let cellsOnLongSide = 480
        /// A cell moved when a channel's means differ by more than this many standard deviations of both
        /// frames' modelled noise: at 5, about one cell in 3.5 million by chance per channel. Chosen.
        public static let movedZ: Float = 5
        /// ...plus what this much misalignment can change a cell's mean by, in pixels at the merge's size: the
        /// base's light changing from pixel to pixel in the cell, over what its modelled noise alone would
        /// change it by, times this. One pixel: G2 holds a fit within a quarter pixel at 2048 (under a pixel at
        /// full size), a member resampled at a fraction of a pixel is smoothed by about half a pixel against a
        /// base read where it lies, and two decodes that met the sensor at different phases alias fine texture
        /// differently. Chosen from that budget, not from a bracket's count.
        public static let alignmentPixels: Float = 1
        /// ...and by more than this, in stops of the cell's light: three times G1's 0.03-stop pass, so the
        /// decoder's own disagreement between exposures never reads as movement. Chosen.
        public static let movedStops: Float = 0.1
        /// The share of a cell both frames must hold before their means are compared, and the share of it where
        /// one frame clips against the other's light before the cell counts as moved. Chosen.
        public static let comparableShare: Float = 0.25
        public static let inconsistentShare: Float = 0.25
        /// At the end of the trust ramp, a reading below this fraction of clip disagrees by over
        /// 0.68 stop. Use the same ratio along the ramp. Cap the comparison at the ramp's end
        /// so recovered highlights (down to 0.56 of clip in G1) do not count as movement.
        public static let inconsistentLevel: Float = 0.5
        /// Neighbouring pixels share noise through the demosaic and the decoder's noise reduction: a cell's
        /// `n` sensor pixels count as `n / 4` independent ones, a Bayer quad's worth each. Chosen.
        public static let correlatedSamples: Float = 4
        /// Allow 0.02 stop between decodes even at high signal to noise, above the
        /// 0.003-stop median difference in G1.
        public static let detailTolerance: Float = exp2(0.02) - 1
        /// A moved cell's exclusion grows by one cell and then feathers over two, so the edge falls between
        /// cells' worth of pixels, not on a cell's edge. Chosen.
        public static let growCells = 1
        public static let featherCells = 2
        /// With almost the entire region usable, excluding just the moving members suffices.
        public static let baseHoldsShare: Float = 0.9
        /// Otherwise use one exposure for the whole region. Switch away from the selected
        /// moment only if another exposure rescues a quarter of the region and holds a
        /// majority where the base did not.
        public static let minimumHoldShare: Float = 0.5
        public static let minimumHoldGain: Float = 0.25
        public static let holdsSNR: Float = 4
    }

    /// How near a decoded pixel's raw channels came to their clip, as a decoded neutral's light: the
    /// largest of the white-balanced camera channels behind `rgb`, each over its D55 gain, where a neutral
    /// reads its own value. A pixel whose nearest channel to clip reached it reads the mode's neutral clip.
    ///
    /// Apple's decode under the D55 pin is a gain per camera channel and a fixed 3 by 3 matrix, the one
    /// `InHouseColor` fits to it (docs/decoder.md, section 2), and RAW 9's colour stays within 0.05 stop of
    /// RAW 8's (section 18), so the inverse of that matrix brings a decode of either back to the camera's
    /// channels. G1 measured it on flat patches: within 0.003 of the raw's own nearest channel to clip, for a
    /// neutral, a red and a blue, up to the clip.
    public static let clipBasis: simd_float3x3 = {
        let m = InHouseColor.cameraToWorking
        let forward = simd_double3x3(rows: m.map { SIMD3($0[0], $0[1], $0[2]) })
        let inverse = forward.inverse
        // Each row of the matrix sums to the level of a neutral at green's clip; a neutral reads its own value.
        let rowSum = m[1].reduce(0, +)
        let gains = InHouseColor.daylightGains
        var rows: [SIMD3<Float>] = []
        for c in 0..<3 {
            let row = SIMD3(inverse[0][c], inverse[1][c], inverse[2][c]) * rowSum / gains[c]
            rows.append(SIMD3<Float>(row))
        }
        return simd_float3x3(rows: rows)
    }()

    public static func clipLevel(_ rgb: SIMD3<Float>) -> Float { (clipBasis * rgb).max() }

    /// A neutral's light at green's clip in a decode at the anchor's gain, ISO 100 and above:
    /// derived, `InHouseColor`'s neutral level at green's clip times the anchor's gain. G1 measured 1.008 of it.
    public static let neutralClip: Float = 0.998214 * exp2(ExposureAnchor.gainStops())

    /// Luminance per camera channel through the basis' inverse: what each channel's noise adds to a pixel's
    /// luminance noise.
    static let noiseLuma: SIMD3<Float> = {
        let inverse = clipBasis.inverse
        return SIMD3((0..<3).map { simd_dot(Rec2020.luma, inverse[$0]) })
    }()

    /// The rows of the basis' inverse, squared: what each camera channel's variance adds to each working channel's.
    static let channelVarianceRows: [SIMD3<Float>] = {
        let inverse = clipBasis.inverse
        return (0..<3).map { i in
            let row = SIMD3(inverse[0][i], inverse[1][i], inverse[2][i])
            return row * row
        }
    }()

    let gpu: GPU
    let noise: BodyNoise
    private let pipelines: Pipelines

    public init(gpu: GPU, body: BodyProfile = .a7IV) throws {
        guard let noise = body.noise else { throw Failure.noNoiseModel }
        self.gpu = gpu
        self.noise = noise
        pipelines = try Pipelines(device: gpu.device)
    }

    /// Merges `members` onto `members[base]`. `decode(i)` decodes member `i` before the lens stage, all at one
    /// size. With one member, or none of the others giving a pixel anything, it returns the base's own decode.
    public func merge(base: Int, members: [Member], wantsMoved: Bool,
                      decode: (Int) throws -> LinearFrame) throws -> Result {
        guard !members.isEmpty else { throw Failure.noMembers }
        guard members.indices.contains(base) else { throw Failure.baseOutOfRange(base) }
        for (i, member) in members.enumerated() where member.toMember.count != 9 { throw Failure.notAFit(member: i) }
        let baseStops = members[base].stops
        let darkest = members.indices.min { (members[$0].stops, $0 == base ? 0 : 1) < (members[$1].stops, $1 == base ? 0 : 1) }!
        let ceiling = Double(log2(members[darkest].clip / ExposureAnchor.filmMidGray)) - (members[darkest].stops - baseStops)

        let baseImage = try decode(base)
        try Self.check(baseImage, member: base, against: nil)
        let width = baseImage.width, height = baseImage.height
        if members.count == 1 {
            return Result(frame: baseImage, ceilingStops: ceiling, movedRegions: 0,
                          moved: wantsMoved ? try emptyMask(width: width, height: height) : nil)
        }

        // The darkest first, so every brighter member knows where it clipped; then the base; then the rest.
        let order = (darkest == base ? [base] : [darkest, base])
            + members.indices.filter { $0 != base && $0 != darkest }.sorted { members[$0].stops < members[$1].stops }
        let darkness = Dictionary(uniqueKeysWithValues: members.indices
            .sorted { (members[$0].stops, $0) < (members[$1].stops, $1) }.enumerated().map { ($0.element, Float($0.offset + 1)) })
        let scale = max(baseImage.scale, 1e-3)
        let radius = max(1, Int((Law.clipReach * scale).rounded(.up)))
        let grid = Self.grid(width: width, height: height)
        let constants = constants(base: members[base], grid: grid, scale: scale,
                                  learned: baseImage.decoderVersion == AppleRawDecoder.learnedDecoderVersion)
        func parameters(_ i: Int) -> Parameters {
            parameterSet(members[i], stops: members[i].stops - baseStops, darkness: darkness[i]!, radius: radius,
                         usesReference: i != darkest, isBase: i == base)
        }

        let device = gpu.device
        let pixels = width * height
        guard let sums = device.makeBuffer(length: pixels * MemoryLayout<SIMD4<Float>>.stride, options: .storageModePrivate),
              let gave = device.makeBuffer(length: 4, options: .storageModeShared),
              let baseStats = device.makeBuffer(length: 3 * grid.count * 16, options: .storageModeShared),
              let memberStats = device.makeBuffer(length: 3 * grid.count * 16, options: .storageModeShared)
        else { throw GPUError.textureAllocation }
        gave.contents().storeBytes(of: UInt32(0), as: UInt32.self)
        let rows = try plane(width: width, height: height, format: .r16Float)
        let baseTrust = try plane(width: width, height: height, format: .r16Float)
        let reference = try plane(width: width, height: height, format: .r16Float)
        let baseCells = try plane(width: grid.width, height: grid.height, format: .rgba16Float)
        let noKeep = try coarse([1], width: 1, height: 1)

        try run { encoder in
            var count = UInt32(pixels)
            encoder.setComputePipelineState(pipelines.clear)
            encoder.setBuffer(sums, offset: 0, index: 0)
            encoder.setBytes(&count, length: 4, index: 1)
            encoder.dispatchThreads(MTLSize(width: pixels, height: 1, depth: 1),
                                    threadsPerThreadgroup: MTLSize(width: pipelines.clear.threadExecutionWidth, height: 1, depth: 1))
            var k = constants, b = parameters(base)
            // The base's own trust, whole, for the pixels each member is compared over.
            encoder.setComputePipelineState(pipelines.trustRows)
            encoder.setTexture(baseImage.texture, index: 0)
            encoder.setTexture(rows, index: 1)
            encoder.setBytes(&k, length: MemoryLayout<Constants>.stride, index: 0)
            encoder.setBytes(&b, length: MemoryLayout<Parameters>.stride, index: 1)
            encoder.dispatchPixels(pipelines.trustRows, width: width, height: height)
            encoder.setComputePipelineState(pipelines.trustColumns)
            encoder.setTexture(rows, index: 0)
            encoder.setTexture(baseTrust, index: 1)
            encoder.setBytes(&b, length: MemoryLayout<Parameters>.stride, index: 0)
            encoder.dispatchPixels(pipelines.trustColumns, width: width, height: height)
            encoder.setComputePipelineState(pipelines.baseCells)
            encoder.setTexture(baseImage.texture, index: 0)
            encoder.setTexture(baseCells, index: 1)
            encoder.setBuffer(baseStats, offset: 0, index: 0)
            encoder.setBytes(&k, length: MemoryLayout<Constants>.stride, index: 1)
            encoder.setBytes(&b, length: MemoryLayout<Parameters>.stride, index: 2)
            encoder.dispatchPixels(pipelines.baseCells, width: grid.width, height: grid.height)
        }
        let baseCellStats = Self.read(baseStats, count: 3 * grid.count)
        let slack = alignmentSlack(baseCellStats, grid: grid, base: members[base], scale: scale)
        var cellsOf: [Int: CellReport] = [:]
        var keeps: [Int: [Float]] = [:]

        for i in order {
            let isBase = i == base
            var frameHolder: LinearFrame? = isBase ? nil : try decode(i)
            let frame = isBase ? baseImage : frameHolder!
            if !isBase { try Self.check(frame, member: i, against: baseImage) }
            var p = parameters(i)
            var k = constants
            var keepTexture = noKeep
            try run { encoder in
                encoder.setComputePipelineState(pipelines.trustRows)
                encoder.setTexture(frame.texture, index: 0)
                encoder.setTexture(rows, index: 1)
                encoder.setBytes(&k, length: MemoryLayout<Constants>.stride, index: 0)
                encoder.setBytes(&p, length: MemoryLayout<Parameters>.stride, index: 1)
                encoder.dispatchPixels(pipelines.trustRows, width: width, height: height)
                if !isBase {
                    encoder.setComputePipelineState(pipelines.memberCells)
                    encoder.setTexture(baseImage.texture, index: 0)
                    encoder.setTexture(frame.texture, index: 1)
                    encoder.setTexture(baseTrust, index: 2)
                    encoder.setTexture(rows, index: 3)
                    encoder.setTexture(baseCells, index: 4)
                    encoder.setBuffer(memberStats, offset: 0, index: 0)
                    encoder.setBytes(&k, length: MemoryLayout<Constants>.stride, index: 1)
                    encoder.setBytes(&p, length: MemoryLayout<Parameters>.stride, index: 2)
                    encoder.dispatchPixels(pipelines.memberCells, width: grid.width, height: grid.height)
                }
            }
            if !isBase {
                // Read where the GPU wrote them, before the next member's cells take the buffer.
                let report = withExtendedLifetime(memberStats) {
                    cellReport(Self.stats(memberStats, count: 3 * grid.count), grid: grid, member: members[i],
                               stops: members[i].stops - baseStops, base: members[base], scale: scale, slack: slack)
                }
                cellsOf[i] = report
                let keep = Self.feathered(report.moved, grid: grid, grow: Law.growCells, feather: Law.featherCells).map { 1 - $0 }
                keeps[i] = keep
                if report.moved.contains(true) {
                    keepTexture = try coarse(keep, width: grid.width, height: grid.height)
                    p.keeps = 1
                }
            }
            try run { encoder in
                var size = SIMD2<UInt32>(UInt32(width), UInt32(height))
                encoder.setComputePipelineState(pipelines.accumulate)
                encoder.setTexture(frame.texture, index: 0)
                encoder.setTexture(rows, index: 1)
                encoder.setTexture(reference, index: 2)
                encoder.setTexture(keepTexture, index: 3)
                encoder.setTexture(baseCells, index: 4)
                encoder.setTexture(baseTrust, index: 5)
                encoder.setBuffer(sums, offset: 0, index: 0)
                encoder.setBytes(&k, length: MemoryLayout<Constants>.stride, index: 1)
                encoder.setBytes(&p, length: MemoryLayout<Parameters>.stride, index: 2)
                encoder.setBuffer(gave, offset: 0, index: 3)
                encoder.setBytes(&size, length: MemoryLayout<SIMD2<UInt32>>.stride, index: 4)
                encoder.dispatchPixels(pipelines.accumulate, width: width, height: height)
                if i == darkest {
                    // Where the darkest member says the light stood, grown by the clip's reach.
                    encoder.setComputePipelineState(pipelines.referenceLevels)
                    encoder.setTexture(frame.texture, index: 0)
                    encoder.setTexture(reference, index: 1)
                    encoder.setTexture(keepTexture, index: 2)
                    encoder.setBytes(&k, length: MemoryLayout<Constants>.stride, index: 0)
                    encoder.setBytes(&p, length: MemoryLayout<Parameters>.stride, index: 1)
                    encoder.dispatchPixels(pipelines.referenceLevels, width: width, height: height)
                    for (source, destination, vertical) in [(reference, rows, UInt32(0)), (rows, reference, UInt32(1))] {
                        var r = Int32(radius), v = vertical
                        encoder.setComputePipelineState(pipelines.reachMax)
                        encoder.setTexture(source, index: 0)
                        encoder.setTexture(destination, index: 1)
                        encoder.setBytes(&r, length: 4, index: 0)
                        encoder.setBytes(&v, length: 4, index: 1)
                        encoder.dispatchPixels(pipelines.reachMax, width: width, height: height)
                    }
                }
            }
            frameHolder = nil
        }

        // Step 4's regions: every member's moved cells, grown, in connected regions. Prefer
        // the selected moment even when another member has slightly cleaner shadows.
        var movedAny = [Bool](repeating: false, count: grid.count)
        for report in cellsOf.values where report.moved.contains(true) {
            for c in 0..<grid.count where report.moved[c] { movedAny[c] = true }
        }
        let regionCells = Self.grown(movedAny, grid: grid, by: Law.growCells)
        let (labels, regionCount) = Self.regions(regionCells, grid: grid)
        // Each region's cells in order, gathered in one pass over the grid.
        var cellsOfRegion = [[Int]](repeating: [], count: regionCount)
        for c in 0..<grid.count where labels[c] >= 0 { cellsOfRegion[labels[c]].append(c) }
        var painted: [Int: [Bool]] = [:]
        for region in 0..<regionCount {
            let cells = cellsOfRegion[region]
            let baseN = cells.reduce(Float(0)) { $0 + baseCellStats[$1].w }
            let baseHolds = cells.reduce(Float(0)) { $0 + baseCellStats[grid.count + $1].x }
            guard baseN > 0, baseHolds < Law.baseHoldsShare * baseN else { continue }
            let baseShare = baseHolds / baseN
            var best = (member: base, share: baseShare)
            for i in members.indices where i != base && baseShare < Law.minimumHoldShare {
                guard let report = cellsOf[i] else { continue }
                let n = cells.reduce(Float(0)) { $0 + report.covered[$1] }
                let holds = cells.reduce(Float(0)) { $0 + report.holds[$1] }
                // Only a member that covers the whole region may take it. Prefer the nearer exposure on a tie.
                guard n >= baseN else { continue }
                let share = holds / n
                guard share >= Law.minimumHoldShare, share - baseShare >= Law.minimumHoldGain else { continue }
                if share > best.share || (share == best.share
                                          && abs(members[i].stops - baseStops) < abs(members[best.member].stops - baseStops)) {
                    best = (i, share)
                }
            }
            var mask = painted[best.member] ?? [Bool](repeating: false, count: grid.count)
            for c in cells { mask[c] = true }
            painted[best.member] = mask
        }

        let contributed = gave.contents().load(as: UInt32.self) != 0
        var movedCoarse = [Float](repeating: 0, count: grid.count)
        for keep in keeps.values { for c in 0..<grid.count { movedCoarse[c] = max(movedCoarse[c], 1 - keep[c]) } }
        var paintMasks: [Int: [Float]] = [:]
        for (i, cells) in painted {
            let mask = Self.feathered(cells, grid: grid, grow: 0, feather: Law.featherCells)
            paintMasks[i] = mask
            for c in 0..<grid.count { movedCoarse[c] = max(movedCoarse[c], mask[c]) }
        }
        let moved = wantsMoved ? try movedMask(movedCoarse, grid: grid, width: width, height: height) : nil

        if !contributed && paintMasks.keys.allSatisfy({ $0 == base }) {
            return Result(frame: baseImage, ceilingStops: ceiling, movedRegions: regionCount, moved: moved)
        }
        let out = try gpu.texturePool.acquire(width: width, height: height)
        try run { encoder in
            var k = constants
            encoder.setComputePipelineState(pipelines.finish)
            encoder.setBuffer(sums, offset: 0, index: 0)
            encoder.setBytes(&k, length: MemoryLayout<Constants>.stride, index: 1)
            encoder.setTexture(baseImage.texture, index: 0)
            encoder.setTexture(out.texture, index: 1)
            encoder.setTexture(baseTrust, index: 2)
            encoder.setTexture(reference, index: 3)
            encoder.dispatchPixels(pipelines.finish, width: width, height: height)
        }
        for (i, mask) in paintMasks.sorted(by: { $0.key < $1.key }) {
            let maskTexture = try coarse(mask, width: grid.width, height: grid.height)
            var holder: LinearFrame? = i == base ? nil : try decode(i)
            let frame = i == base ? baseImage : holder!
            if i != base { try Self.check(frame, member: i, against: baseImage) }
            var p = parameters(i)
            try run { encoder in
                encoder.setComputePipelineState(pipelines.paint)
                encoder.setTexture(frame.texture, index: 0)
                encoder.setTexture(out.texture, index: 1)
                encoder.setTexture(maskTexture, index: 2)
                encoder.setBytes(&p, length: MemoryLayout<Parameters>.stride, index: 0)
                encoder.dispatchPixels(pipelines.paint, width: width, height: height)
            }
            holder = nil
        }
        let merged = LinearFrame(image: out, decoderVersion: baseImage.decoderVersion, scale: baseImage.scale,
                                 pins: baseImage.pins, readback: baseImage.readback, picture: baseImage.picture,
                                 lens: baseImage.lens)
        return Result(frame: merged, ceilingStops: ceiling, movedRegions: regionCount, moved: moved)
    }

    // MARK: Parameters

    struct Constants {
        var basis0: SIMD4<Float>, basis1: SIMD4<Float>, basis2: SIMD4<Float>
        var noiseLuma: SIMD4<Float>
        var var0: Float, baseShot: Float, baseRead: Float
        var baseRampLow: Float, baseRampHigh: Float, inconsistentRatio: Float, holdsSNR: Float
        var gridWidth: UInt32, gridHeight: UInt32, alignmentRadius: UInt32
        var noiseArea: Float, detailTolerance: Float, learned: UInt32
    }

    struct Parameters {
        var h0: SIMD4<Float>, h1: SIMD4<Float>, h2: SIMD4<Float>
        var gain: Float, rampLow: Float, rampHigh: Float, predictLow: Float, predictHigh: Float
        var shot: Float, read: Float, darkness: Float
        var radius: Int32, identity: UInt32, usesReference: UInt32, keeps: UInt32, isBase: UInt32
    }

    struct Grid {
        var width: Int, height: Int
        var count: Int { width * height }
    }

    /// The movement grid: `Law.cellsOnLongSide` on the long side, or one cell a pixel on a smaller decode.
    static func grid(width: Int, height: Int) -> Grid {
        let long = max(width, height)
        guard long > Law.cellsOnLongSide else { return Grid(width: width, height: height) }
        let k = Double(Law.cellsOnLongSide) / Double(long)
        return Grid(width: max(1, Int((Double(width) * k).rounded())), height: max(1, Int((Double(height) * k).rounded())))
    }

    /// The sensor's noise for a member, at the base's exposure: green's decode units per digital number at its
    /// ISO, times its gain.
    struct NoiseTerms {
        var shot: Float, read: Float, units: Float

        // The same variance model in decoded light, ready to use at every pixel.
        var decodedShot: Float { shot * units }
        var decodedRead: Float { read * units * units }
    }

    func noiseTerms(_ member: Member, stops: Double) -> NoiseTerms {
        let sensor = noise.sensorNoise(iso: member.iso)
        let lowISOStops = ExposureAnchor.gainStops(iso: Float(member.iso)) - ExposureAnchor.gainStops()
        let units = noise.decodedUnitsPerDN.y * exp2(lowISOStops) * Float(exp2(-stops))
        return NoiseTerms(shot: Float(sensor.shot), read: Float(sensor.read), units: units)
    }

    func constants(base: Member, grid: Grid, scale: Float, learned: Bool) -> Constants {
        let b = noiseTerms(base, stops: 0)
        let l2 = Self.noiseLuma * Self.noiseLuma
        let var0 = b.decodedRead * simd_reduce_add(l2)
        let basis = Self.clipBasis.transpose
        return Constants(basis0: SIMD4(basis[0], 0), basis1: SIMD4(basis[1], 0), basis2: SIMD4(basis[2], 0),
                         noiseLuma: SIMD4(Self.noiseLuma, 0), var0: var0, baseShot: b.decodedShot, baseRead: b.decodedRead,
                         baseRampLow: Law.trustStart * base.clip, baseRampHigh: Law.trustEnd * base.clip,
                         inconsistentRatio: Law.inconsistentLevel / Law.trustEnd, holdsSNR: Law.holdsSNR,
                         gridWidth: UInt32(grid.width), gridHeight: UInt32(grid.height), alignmentRadius: UInt32(Law.alignmentPixels),
                         noiseArea: Law.correlatedSamples * scale * scale, detailTolerance: Law.detailTolerance, learned: learned ? 1 : 0)
    }

    func parameterSet(_ member: Member, stops: Double, darkness: Float, radius: Int, usesReference: Bool,
                      isBase: Bool) -> Parameters {
        let h = member.toMember.map(Float.init)
        let gain = Float(exp2(-stops))
        let terms = noiseTerms(member, stops: stops)
        return Parameters(h0: SIMD4(h[0], h[1], h[2], 0), h1: SIMD4(h[3], h[4], h[5], 0), h2: SIMD4(h[6], h[7], h[8], 0),
                          gain: gain, rampLow: Law.trustStart * member.clip, rampHigh: Law.trustEnd * member.clip,
                          predictLow: Law.trustStart * member.clip * gain, predictHigh: Law.trustEnd * member.clip * gain,
                          shot: terms.decodedShot, read: terms.decodedRead, darkness: darkness,
                          radius: Int32(radius), identity: member.isIdentity ? 1 : 0, usesReference: usesReference ? 1 : 0,
                          keeps: 0, isBase: isBase ? 1 : 0)
    }

    // MARK: Movement

    /// One member's cells against the base's.
    struct CellReport {
        var moved: [Bool]
        var covered: [Float]
        var holds: [Float]
    }

    /// What `Law.alignmentPixels` of misalignment can change each cell's mean by, per channel: the base's
    /// light at each pixel against its steeper neighbour across and along, on average over the cell, less what
    /// its modelled noise alone would give, times that many pixels. The noise is taken as independent from
    /// pixel to pixel, which over-counts it where the decode shares it between neighbours, so the slack is
    /// never more than the texture's.
    func alignmentSlack(_ baseStats: [SIMD4<Float>], grid: Grid, base: Member, scale: Float) -> [SIMD3<Float>] {
        let terms = noiseTerms(base, stops: 0)
        // A pixel at the decode's size averages 1 / scale^2 sensor pixels, a Bayer quad's worth of them sharing noise.
        let share = min(1, Law.correlatedSamples * scale * scale)
        // The mean of the larger of a pixel's two differences along an axis, for independent pixels of variance
        // v, is 1.542 sqrt(v) (by simulation, 400,000 draws); two axes.
        let perDeviation: Float = 2 * 1.542
        let basis = Self.clipBasis, rows = Self.varianceRows
        let count = grid.count
        guard count > 0 else { return [] }
        precondition(baseStats.count >= 3 * count, "three statistics for every cell")
        return baseStats.withUnsafeBufferPointer { stats in
            [SIMD3<Float>](unsafeUninitializedCapacity: count) { out, initialized in
                let cells = SlackCells(stats: stats.baseAddress!, out: out.baseAddress!)
                Self.forEachBand(count) { range in
                    for c in range {
                        let s = cells.stats[c], change = cells.stats[2 * count + c]
                        guard s.w > 0 else { cells.out[c] = .zero; continue }
                        let mean = SIMD3(s.x, s.y, s.z) / s.w
                        let noise = perDeviation * (Self.channelVariance(mean, terms, basis: basis, rows: rows) * share).squareRoot()
                        cells.out[c] = Law.alignmentPixels * simd_max(SIMD3(change.x, change.y, change.z) / s.w - noise, .zero)
                    }
                }
                initialized = count
            }
        }
    }

    /// Runs `body` over `count` cells in contiguous bands at once, one band for a small grid. Each cell
    /// is worked out alone, so the bands give what one pass gives.
    static func forEachBand(_ count: Int, _ body: @Sendable (Range<Int>) -> Void) {
        let bands = min(2 * ProcessInfo.processInfo.activeProcessorCount, max(1, count / 4_096))
        guard bands > 1 else {
            if count > 0 { body(0..<count) }
            return
        }
        DispatchQueue.concurrentPerform(iterations: bands) { band in
            let lower = band * count / bands, upper = (band + 1) * count / bands
            if lower < upper { body(lower..<upper) }
        }
    }

    func cellReport(_ stats: UnsafeBufferPointer<SIMD4<Float>>, grid: Grid, member: Member, stops: Double, base: Member,
                    scale: Float, slack: [SIMD3<Float>]) -> CellReport {
        let count = grid.count
        let baseTerms = noiseTerms(base, stops: 0), memberTerms = noiseTerms(member, stops: stops)
        var report = CellReport(moved: [Bool](repeating: false, count: count), covered: [Float](repeating: 0, count: count),
                                holds: [Float](repeating: 0, count: count))
        let floor = exp2(Law.movedStops) - 1
        let basis = Self.clipBasis, rows = Self.varianceRows
        guard count > 0 else { return report }
        precondition(stats.count >= 3 * count && slack.count >= count, "three statistics and a slack for every cell")
        slack.withUnsafeBufferPointer { slack in
            report.moved.withUnsafeMutableBufferPointer { movedOut in
                report.covered.withUnsafeMutableBufferPointer { coveredOut in
                    report.holds.withUnsafeMutableBufferPointer { holdsOut in
                        let cells = ReportCells(stats: stats.baseAddress!, slack: slack.baseAddress!, moved: movedOut.baseAddress!,
                                                covered: coveredOut.baseAddress!, holds: holdsOut.baseAddress!)
                        Self.forEachBand(count) { range in
                            for c in range {
                                let a = cells.stats[c], b = cells.stats[count + c], d = cells.stats[2 * count + c]
                                let n = b.w
                                cells.covered[c] = n
                                cells.holds[c] = d.z
                                guard n > 0 else { continue }
                                var moved = d.x >= Law.inconsistentShare * n
                                let both = a.w
                                if !moved, both >= max(1, Law.comparableShare * n) {
                                    let meanB = SIMD3(a.x, a.y, a.z) / both, meanM = SIMD3(b.x, b.y, b.z) / both
                                    let effective = max(1, both / (Law.correlatedSamples * scale * scale))
                                    let variance = (Self.channelVariance(meanB, baseTerms, basis: basis, rows: rows)
                                                    + Self.channelVariance(meanM, memberTerms, basis: basis, rows: rows)) / effective
                                    let light = max(simd_dot(meanB, Rec2020.luma), simd_dot(meanM, Rec2020.luma), 1e-6)
                                    let difference = simd_abs(meanM - meanB)
                                    let allowed = Law.movedZ * variance.squareRoot() + cells.slack[c]
                                    for ch in 0..<3 where difference[ch] > allowed[ch] && difference[ch] > floor * light {
                                        moved = true
                                    }
                                }
                                cells.moved[c] = moved
                            }
                        }
                    }
                }
            }
        }
        return report
    }

    /// `channelVarianceRows`, held apart so a cell's variance takes no array.
    private static let varianceRows: (SIMD3<Float>, SIMD3<Float>, SIMD3<Float>) =
        (channelVarianceRows[0], channelVarianceRows[1], channelVarianceRows[2])

    /// The modelled variance of each working channel of a full-size pixel whose light is `rgb` at the base's exposure.
    static func channelVariance(_ rgb: SIMD3<Float>, _ t: NoiseTerms) -> SIMD3<Float> {
        channelVariance(rgb, t, basis: clipBasis, rows: varianceRows)
    }

    /// The same with the basis and the rows at hand, for a loop over the cells.
    @inline(__always)
    static func channelVariance(_ rgb: SIMD3<Float>, _ t: NoiseTerms, basis: simd_float3x3,
                                rows: (SIMD3<Float>, SIMD3<Float>, SIMD3<Float>)) -> SIMD3<Float> {
        let dn = simd_max(basis * rgb, .zero) / t.units
        let v = t.shot * dn + t.read
        return SIMD3(t.units * t.units * simd_dot(rows.0, v), t.units * t.units * simd_dot(rows.1, v),
                     t.units * t.units * simd_dot(rows.2, v))
    }

    /// Chessboard distance from every cell to the nearest set one, capped at `cap`.
    static func distances(_ set: [Bool], grid: Grid, cap: Int) -> [Int] {
        let w = grid.width, h = grid.height
        var d = set.map { $0 ? 0 : cap }
        d.withUnsafeMutableBufferPointer { buffer in
            guard w > 0, h > 0, let d = buffer.baseAddress else { return }
            precondition(buffer.count >= w * h, "a distance for every cell")
            for y in 0..<h {
                for x in 0..<w {
                    let i = y * w + x
                    var v = d[i]
                    if x > 0 { v = min(v, d[i - 1] + 1) }
                    if y > 0 {
                        v = min(v, d[i - w] + 1)
                        if x > 0 { v = min(v, d[i - w - 1] + 1) }
                        if x < w - 1 { v = min(v, d[i - w + 1] + 1) }
                    }
                    d[i] = min(v, cap)
                }
            }
            for y in stride(from: h - 1, through: 0, by: -1) {
                for x in stride(from: w - 1, through: 0, by: -1) {
                    let i = y * w + x
                    var v = d[i]
                    if x < w - 1 { v = min(v, d[i + 1] + 1) }
                    if y < h - 1 {
                        v = min(v, d[i + w] + 1)
                        if x < w - 1 { v = min(v, d[i + w + 1] + 1) }
                        if x > 0 { v = min(v, d[i + w - 1] + 1) }
                    }
                    d[i] = min(v, cap)
                }
            }
        }
        return d
    }

    static func grown(_ set: [Bool], grid: Grid, by cells: Int) -> [Bool] {
        guard cells > 0, set.contains(true) else { return set }
        return distances(set, grid: grid, cap: cells + 1).map { $0 <= cells }
    }

    /// 1 on the set cells grown by `grow`, falling to 0 over `feather` cells beyond them.
    static func feathered(_ set: [Bool], grid: Grid, grow: Int, feather: Int) -> [Float] {
        guard set.contains(true) else { return [Float](repeating: 0, count: set.count) }
        return distances(set, grid: grid, cap: grow + feather + 1).map {
            min(1, max(0, 1 - Float($0 - grow) / Float(feather)))
        }
    }

    /// Connected regions of the set cells, touching at a side or a corner.
    static func regions(_ set: [Bool], grid: Grid) -> (labels: [Int], count: Int) {
        var labels = [Int](repeating: -1, count: set.count)
        var count = 0
        var stack: [Int] = []
        precondition(set.count >= grid.count, "a cell for every grid cell")
        set.withUnsafeBufferPointer { set in
            labels.withUnsafeMutableBufferPointer { labels in
                for start in set.indices where set[start] && labels[start] < 0 {
                    stack.append(start)
                    labels[start] = count
                    while let i = stack.popLast() {
                        let x = i % grid.width, y = i / grid.width
                        for dy in -1...1 {
                            for dx in -1...1 {
                                let nx = x + dx, ny = y + dy
                                guard nx >= 0, ny >= 0, nx < grid.width, ny < grid.height else { continue }
                                let j = ny * grid.width + nx
                                if set[j] && labels[j] < 0 {
                                    labels[j] = count
                                    stack.append(j)
                                }
                            }
                        }
                    }
                    count += 1
                }
            }
        }
        return (labels, count)
    }

    // MARK: GPU

    static func check(_ frame: LinearFrame, member: Int, against base: LinearFrame?) throws {
        if frame.lens != nil || frame.pins?.lensCorrection == true { throw Failure.lensApplied(member: member) }
        if let base, frame.width != base.width || frame.height != base.height { throw Failure.sizesDiffer(member: member) }
    }

    /// The buffer's first `count` statistics where they lie; hold the buffer while reading them.
    static func stats(_ buffer: MTLBuffer, count: Int) -> UnsafeBufferPointer<SIMD4<Float>> {
        UnsafeBufferPointer(start: buffer.contents().bindMemory(to: SIMD4<Float>.self, capacity: count), count: count)
    }

    static func read(_ buffer: MTLBuffer, count: Int) -> [SIMD4<Float>] {
        let pointer = buffer.contents().bindMemory(to: SIMD4<Float>.self, capacity: count)
        return Array(UnsafeBufferPointer(start: pointer, count: count))
    }

    private func run(_ encode: (MTLComputeCommandEncoder) throws -> Void) throws {
        guard let buffer = gpu.queue.makeCommandBuffer() else { throw GPUError.noCommandQueue }
        guard let encoder = buffer.makeComputeCommandEncoder() else { throw GPUError.noEncoder }
        try encode(encoder)
        encoder.endEncoding()
        buffer.commit()
        buffer.waitUntilCompleted()
        if let error = buffer.error { throw error }
    }

    private func plane(width: Int, height: Int, format: MTLPixelFormat) throws -> MTLTexture {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: width, height: height, mipmapped: false)
        descriptor.usage = [.shaderRead, .shaderWrite]
        descriptor.storageMode = .private
        guard let texture = gpu.device.makeTexture(descriptor: descriptor) else { throw GPUError.textureAllocation }
        return texture
    }

    /// A half-float plane of the grid's values, read with a linear filter.
    private func coarse(_ values: [Float], width: Int, height: Int) throws -> MTLTexture {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r16Float, width: width, height: height, mipmapped: false)
        descriptor.usage = [.shaderRead]
        descriptor.storageMode = .shared
        guard let texture = gpu.device.makeTexture(descriptor: descriptor) else { throw GPUError.textureAllocation }
        let halves = values.map(Float16.init)
        halves.withUnsafeBytes {
            texture.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0, withBytes: $0.baseAddress!,
                            bytesPerRow: width * 2)
        }
        return texture
    }

    private func emptyMask(width: Int, height: Int) throws -> PooledTexture {
        try movedMask([0], grid: Grid(width: 1, height: 1), width: width, height: height)
    }

    private func movedMask(_ values: [Float], grid: Grid, width: Int, height: Int) throws -> PooledTexture {
        let source = try coarse(values, width: grid.width, height: grid.height)
        let texture = try GPU.makeTexture(device: gpu.device, width: width, height: height, usage: [.shaderRead, .shaderWrite],
                                          pixelFormat: .r8Unorm)
        try run { encoder in
            encoder.setComputePipelineState(pipelines.moved)
            encoder.setTexture(source, index: 0)
            encoder.setTexture(texture, index: 1)
            encoder.dispatchPixels(pipelines.moved, width: width, height: height)
        }
        return PooledTexture(unpooled: texture)
    }

    private struct Pipelines {
        let clear, trustRows, trustColumns, baseCells, memberCells, referenceLevels, reachMax, accumulate, finish, paint, moved: MTLComputePipelineState

        init(device: MTLDevice) throws {
            let library = try device.makeLibrary(source: ShaderSource.bracketMerge, options: nil)
            func pipeline(_ name: String) throws -> MTLComputePipelineState {
                guard let function = library.makeFunction(name: name) else { throw GPUError.shaderFunctionMissing(name) }
                return try device.makeComputePipelineState(function: function)
            }
            clear = try pipeline("merge_clear")
            trustRows = try pipeline("merge_trust_rows")
            trustColumns = try pipeline("merge_trust_columns")
            baseCells = try pipeline("merge_base_cells")
            memberCells = try pipeline("merge_member_cells")
            referenceLevels = try pipeline("merge_reference_levels")
            reachMax = try pipeline("merge_reach_max")
            accumulate = try pipeline("merge_accumulate")
            finish = try pipeline("merge_finish")
            paint = try pipeline("merge_paint")
            moved = try pipeline("merge_moved")
        }
    }
}

/// The pointers a band of `alignmentSlack` reads and writes; each band writes only its own cells.
private struct SlackCells: @unchecked Sendable {
    let stats: UnsafePointer<SIMD4<Float>>
    let out: UnsafeMutablePointer<SIMD3<Float>>
}

/// The pointers a band of `cellReport` reads and writes; each band writes only its own cells.
private struct ReportCells: @unchecked Sendable {
    let stats: UnsafePointer<SIMD4<Float>>
    let slack: UnsafePointer<SIMD3<Float>>
    let moved: UnsafeMutablePointer<Bool>
    let covered: UnsafeMutablePointer<Float>
    let holds: UnsafeMutablePointer<Float>
}
