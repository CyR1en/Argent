import CoreImage
import Foundation
import Metal
import simd
import Testing
@testable import ArgentCore
@testable import ArgentRoll

/// Gate G1 of docs/bracket-merge-plan.md section 6, measured before the merge is built on it: is the
/// app's default decode (Apple's RAW 9 for the a7 IV's Bayer modes) linear across exposures, where does
/// each raw mode clip in decode units, and what does highlight recovery put above the clip. On
/// `BracketSynth`'s brackets of the CC0 uncompressed sample and on flat patches written into a copy of
/// it, the only raw that can be rewritten; the other modes' clips are derived from their own samples and
/// levels. Gated like the other measurement suites:
///
///     ARGENT_MEASURE=1 swift test -c release -Xswiftc -enable-testing --filter BracketMeasureTests/<test>
@Suite(.serialized, .syntheticRaws) struct BracketMeasureTests {
    static var enabled: Bool { ProcessInfo.processInfo.environment["ARGENT_MEASURE"] != nil }
    static let samples = InHouseDecoderMeasureTests.root.appendingPathComponent("samples")

    static func folder(_ name: String) -> URL {
        let url = SyntheticRaw.folder.appendingPathComponent(name)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    static func options(longSide: Int?, version: AppleDecoderVersion = .learned) -> DecodeOptions {
        var options = DecodeOptions()
        options.maxLongSide = longSide
        options.lensCorrection = false
        options.appleDecoder = version
        // The develop's own tiles at full size, as a develop decodes a member.
        if longSide == nil { options.tileSize = RollDeveloper.decodeTile; options.learnedTileSize = RollDeveloper.learnedDecodeTile }
        return options
    }

    /// A frame's pixels as RGB, or the means of `side` by `side` blocks of them.
    static func rgb(_ frame: LinearFrame, side: Int = 1) -> (values: [SIMD3<Float>], width: Int, height: Int) {
        let pixels = ExposureAnalyzer.pixels(of: frame.texture)
        let w = frame.width / side, h = frame.height / side
        var out = [SIMD3<Float>](repeating: .zero, count: w * h)
        for by in 0..<h {
            for bx in 0..<w {
                var sum = SIMD3<Float>.zero
                for y in (by * side)..<((by + 1) * side) {
                    for x in (bx * side)..<((bx + 1) * side) {
                        let i = (y * frame.width + x) * 4
                        sum += SIMD3(Float(pixels[i]), Float(pixels[i + 1]), Float(pixels[i + 2]))
                    }
                }
                out[by * w + bx] = sum / Float(side * side)
            }
        }
        return (out, w, h)
    }

    static func luminance(_ v: SIMD3<Float>) -> Float { simd_dot(v, Rec2020.luma) }

    /// A histogram of values in thousandths of a stop over ±2 stops, for medians and spreads of many
    /// millions of pixels without holding them.
    struct Histogram {
        var bins = [Int](repeating: 0, count: 4001)
        var count = 0
        mutating func add(_ value: Float) {
            guard value.isFinite else { return }
            bins[min(4000, max(0, Int((value * 1000).rounded()) + 2000))] += 1
            count += 1
        }
        func quantile(_ q: Double) -> Float {
            guard count > 0 else { return .nan }
            let target = Int(Double(count - 1) * q)
            var seen = 0
            for (i, n) in bins.enumerated() {
                seen += n
                if seen > target { return Float(i - 2000) / 1000 }
            }
            return 2
        }
        var median: Float { quantile(0.5) }
    }

    /// The light of a pair's pixels in one band: their luminance ratio and their chromaticity's
    /// difference, red and blue against green, in stops.
    struct Band {
        var light = Histogram()
        var red = Histogram()
        var blue = Histogram()
        mutating func add(_ a: SIMD3<Float>, _ b: SIMD3<Float>) {
            light.add(log2(luminance(b) / luminance(a)))
            if a.min() > 1e-3, b.min() > 1e-3 {
                red.add(log2(b.x / b.y) - log2(a.x / a.y))
                blue.add(log2(b.z / b.y) - log2(a.z / a.y))
            }
        }
        var line: String {
            String(format: "n %8d  light %+.3f (%+.3f..%+.3f)  red/green %+.3f  blue/green %+.3f", light.count, light.median,
                   light.quantile(0.25), light.quantile(0.75), red.median, blue.median)
        }
    }

    /// Chessboard distance from every cell to the nearest set one, capped at `cap`.
    static func distances(_ set: [Bool], width: Int, height: Int, cap: Int) -> [UInt8] {
        var d = set.map { $0 ? UInt8(0) : UInt8(cap) }
        for y in 0..<height {
            for x in 0..<width {
                let i = y * width + x
                var v = Int(d[i])
                if x > 0 { v = min(v, Int(d[i - 1]) + 1) }
                if y > 0 {
                    v = min(v, Int(d[i - width]) + 1)
                    if x > 0 { v = min(v, Int(d[i - width - 1]) + 1) }
                    if x < width - 1 { v = min(v, Int(d[i - width + 1]) + 1) }
                }
                d[i] = UInt8(min(v, cap))
            }
        }
        for y in stride(from: height - 1, through: 0, by: -1) {
            for x in stride(from: width - 1, through: 0, by: -1) {
                let i = y * width + x
                var v = Int(d[i])
                if x < width - 1 { v = min(v, Int(d[i + 1]) + 1) }
                if y < height - 1 {
                    v = min(v, Int(d[i + width]) + 1)
                    if x < width - 1 { v = min(v, Int(d[i + width + 1]) + 1) }
                    if x > 0 { v = min(v, Int(d[i + width - 1]) + 1) }
                }
                d[i] = UInt8(min(v, cap))
            }
        }
        return d
    }

    // MARK: Linearity

    /// The uncompressed mode's clip, which every member here shares.
    static let clip = BodyProfile.a7IV.modes[0].clip!

    /// The least of `values` over a square `radius` around each cell.
    static func eroded(_ values: [Float], width: Int, height: Int, radius: Int) -> [Float] {
        var rows = values
        for y in 0..<height {
            for x in 0..<width {
                var v: Float = 1
                for dx in -radius...radius { v = min(v, values[y * width + min(max(x + dx, 0), width - 1)]) }
                rows[y * width + x] = v
            }
        }
        var out = rows
        for y in 0..<height {
            for x in 0..<width {
                var v: Float = 1
                for dy in -radius...radius { v = min(v, rows[min(max(y + dy, 0), height - 1) * width + x]) }
                out[y * width + x] = v
            }
        }
        return out
    }

    static func ramp(_ fraction: Float) -> Float {
        let t = min(max((fraction - BracketMerge.Law.trustStart) / (BracketMerge.Law.trustEnd - BracketMerge.Law.trustStart), 0), 1)
        return 1 - t * t * (3 - 2 * t)
    }

    /// Members from -3 to +3 stops, each against the middle one after gain, by the middle one's luminance band,
    /// where both hold the light well: each under 0.8 of its clip by its own light and by the other's, and over
    /// 2^-7 of mid-gray in its own light. Then the brighter of each pair as it nears its clip and past it, where
    /// the darker holds the light at under half its clip; the same by distance from the brighter's nearest
    /// clipped pixel; and the same by the trust `BracketMerge` gives the brighter: its ramp, the darker's light's
    /// ramp, and the least of both over the clip's reach. The sample's own noise scaled, which leaves the decoder
    /// the only difference, and modelled noise, as a camera's frames are. The pins hold what was measured on
    /// 2026-12-04 (macOS 27.2), with room for a few thousandths.
    @Test(.enabled(if: enabled))
    func linearity() throws {
        let gpu = try GPU()
        let decoder = ChosenDecoder(gpu: gpu, choices: DecoderChoices(route: .raw9))
        let clip = Self.clip
        let sizes = (ProcessInfo.processInfo.environment["ARGENT_SIZES"] ?? "2048,full").split(separator: ",")
        let noises = ProcessInfo.processInfo.environment["ARGENT_NOISE"] == "scaled" ? [BracketSynth.Noise.scaled]
            : [BracketSynth.Noise.scaled, .modelled(seed: 11)]
        for noise in noises {
            let members = BracketSynth.evenly(count: 7, span: 3)
            let urls = try BracketSynth.write(from: SyntheticRaw.base, into: Self.folder("linearity"), members: members,
                                              noise: noise, firstNumber: 1)
            for size in sizes {
                let longSide = size == "full" ? nil : Int(size)
                let side = longSide == nil ? 2 : 1
                let referenceFrame = try decoder.decode(urls[3], options: Self.options(longSide: longSide))
                let reference = Self.rgb(referenceFrame, side: side)
                // The merge's reach at this decode, in this measurement's cells.
                let reach = max(1, Int((BracketMerge.Law.clipReach * referenceFrame.scale / Float(side)).rounded(.up)))
                print("G1 \(noise) at \(size)\(side > 1 ? ", 2 by 2 blocks" : ""), clip \(clip), reach \(reach)")
                for k in [0, 1, 2, 4, 5, 6] {
                    let stops = Float(members[k].stops)
                    let other = Self.rgb(try decoder.decode(urls[k], options: Self.options(longSide: longSide)), side: side)
                    #expect(other.values.count == reference.values.count)
                    let gain = exp2(-stops)
                    var bands: [Int: Band] = [:], near: [Int: Band] = [:], byDistance: [Int: Band] = [:], trusted: [Int: Band] = [:]
                    var hidden = 0
                    // Which of the two is brighter, and its clipped pixels for the distances.
                    let brighterIsOther = stops > 0
                    let ratio = exp2(abs(stops))
                    let count = reference.values.count
                    var clipped = [Bool](repeating: false, count: count)
                    var pointTrust = [Float](repeating: 1, count: count)
                    for i in 0..<count {
                        let bright = brighterIsOther ? other.values[i] : reference.values[i]
                        let dark = brighterIsOther ? reference.values[i] : other.values[i]
                        let level = BracketMerge.clipLevel(bright) / clip
                        clipped[i] = level >= 1
                        pointTrust[i] = min(Self.ramp(level), Self.ramp(BracketMerge.clipLevel(dark) / clip * ratio))
                    }
                    let trust = Self.eroded(pointTrust, width: reference.width, height: reference.height, radius: reach)
                    let distance = Self.distances(clipped, width: reference.width, height: reference.height, cap: 24)
                    let fractions: [Float] = [0.5, 0.6, 0.7, 0.8, 0.85, 0.9, 0.95, 1.0, 1.1, 1.25, 1.5, 2, 3, 100]
                    for i in 0..<count {
                        let a = reference.values[i], raw = other.values[i], b = raw * gain
                        let levelA = BracketMerge.clipLevel(a) / clip, levelB = BracketMerge.clipLevel(raw) / clip
                        let dim: Float = 0.18 * exp2(-7)
                        let ya = Self.luminance(a), yb = Self.luminance(raw)
                        guard ya > 0, yb > 0 else { continue }
                        // Each one's light as the other reads it.
                        let aSays = levelA / gain, bSays = levelB * gain
                        if levelA < 0.8, levelB < 0.8, ya > dim, yb > dim {
                            if aSays < 0.8, bSays < 0.8 {
                                bands[Int(floor(log2(ya / 0.18))), default: Band()].add(a, b)
                                byDistance[Int(distance[i]), default: Band()].add(a, b)
                            } else {
                                hidden += 1
                            }
                        }
                        let (brightLevel, darkLevel, darkFloor) = brighterIsOther ? (levelB, levelA, ya) : (levelA, levelB, yb)
                        if brightLevel >= 0.5, darkLevel < 0.5, darkFloor > dim {
                            let bucket = fractions.firstIndex { brightLevel < $0 } ?? fractions.count - 1
                            // The darker is the truth: a's place goes to it.
                            let (truth, test) = brighterIsOther ? (a, b) : (b, a)
                            near[bucket, default: Band()].add(truth, test)
                            if trust[i] > 0 { trusted[trust[i] >= 1 ? 2 : trust[i] >= 0.5 ? 1 : 0, default: Band()].add(truth, test) }
                        }
                    }
                    print(String(format: "  member %+.0f stops against 0, after gain", stops))
                    for band in bands.keys.sorted() where bands[band]!.light.count >= 500 {
                        let line = bands[band]!
                        print(String(format: "    band %+3d stops   ", band) + line.line)
                        // Pinned: light and hue within 0.03 stop from 3 stops under mid-gray to 2 over, 0.04 in the
                        // bands at either end, which the cuts choose on each frame's own noisy light: the darkest by
                        // the floor, the brightest by 0.8 of the clip, where the merge's trust already falls.
                        // Measured on 2026-12-04: at most 0.024 between, 0.036 and 0.033 at the ends (the -3
                        // member at full size).
                        let bound: Float = (-3...2).contains(band) ? 0.03 : 0.04
                        if band >= -4 {
                            #expect(abs(line.light.median) <= bound && abs(line.red.median) <= bound && abs(line.blue.median) <= bound,
                                    "\(noise) \(size) member \(stops) band \(band)")
                        }
                    }
                    print("    pixels one frame's light says the other clipped, that reads under 0.8 of its clip: \(hidden)")
                    print("    the brighter near its clip, against the darker:")
                    for bucket in near.keys.sorted() where near[bucket]!.light.count >= 100 {
                        let low = bucket == 0 ? 0.5 : fractions[bucket - 1]
                        print(String(format: "    clip %.2f..%-5.2f  ", low, fractions[bucket]) + near[bucket]!.line)
                    }
                    print("    the brighter near its clip, by the trust the merge gives it:")
                    for bucket in trusted.keys.sorted() where trusted[bucket]!.light.count >= 100 {
                        let line = trusted[bucket]!
                        print("    trust " + ["under 0.5 ", "0.5 to 1  ", "1         "][bucket] + "  " + line.line)
                        // Pinned: what the merge trusts agrees within 0.015 stop, light and hue, at the median
                        // (measured: at most 0.010).
                        #expect(abs(line.light.median) <= 0.015 && abs(line.red.median) <= 0.015 && abs(line.blue.median) <= 0.015,
                                "\(noise) \(size) member \(stops) trust bucket \(bucket)")
                    }
                    print("    by distance from the brighter's nearest clipped pixel:")
                    for d in byDistance.keys.sorted() where byDistance[d]!.light.count >= 100 && d <= 12 {
                        print(String(format: "    %2d px            ", d) + byDistance[d]!.line)
                    }
                }
            }
            for url in urls { try? FileManager.default.removeItem(at: url) }
        }
    }

    // MARK: Clip

    /// Flat patches, noise-free, of a D55 neutral and of a red and a blue that clip their own channel
    /// first, from 0.1 to 3 times green's clip: the decoded light against the line through the patches
    /// that clip nothing, and `BracketMerge.clipLevel` against the raw's own nearest channel to clip.
    /// RAW 9 at full size and 2048 pixels, RAW 8 and the in-house decoder at full size, and RAW 9 with
    /// highlight recovery off.
    @Test(.enabled(if: enabled))
    func clipPatches() throws {
        let levels: [Double] = [0.1, 0.2, 0.3, 0.4, 0.5, 0.6, 0.7, 0.8, 0.85, 0.9, 0.95, 1.0, 1.05, 1.1, 1.2, 1.4, 1.7, 2.0, 2.5, 3.0]
        let tints: [(String, SIMD3<Double>)] = [("neutral", SIMD3(1, 1, 1)), ("red", SIMD3(3, 1, 0.5)), ("blue", SIMD3(0.5, 1, 2.2))]
        let side = 320
        let l = try SyntheticRaw.layout(try Data(contentsOf: SyntheticRaw.base))
        struct Patch { var x: Int; var y: Int; var tint: Int; var level: Double; var raw: SIMD3<Double> }
        var patches: [Patch] = []
        for (t, tint) in tints.enumerated() {
            for (c, level) in levels.enumerated() {
                let raw = SyntheticRaw.neutral * tint.1 * level
                patches.append(Patch(x: l.cropX + 100 + c * side, y: l.cropY + 200 + t * (side + 200), tint: t, level: level, raw: raw))
            }
        }
        let url = try SyntheticRaw.write("bracket-clip-patches.ARW", iso: 250) { samples, l in
            let range = Double(l.white - l.black)
            func colour(_ x: Int, _ y: Int) -> Int { l.cfa[(y & 1) * 2 + (x & 1)] }
            for i in samples.indices { samples[i] = UInt16(Double(l.black) + 0.05 * range * SyntheticRaw.neutral[colour(i % l.width, i / l.width)]) }
            for p in patches {
                for y in p.y..<(p.y + side) {
                    for x in p.x..<(p.x + side) {
                        let v = min(1, p.raw[colour(x, y)])
                        samples[y * l.width + x] = UInt16((Double(l.black) + v * range).rounded())
                    }
                }
            }
        }
        let gpu = try GPU()
        let apple = AppleRawDecoder(gpu: gpu)
        let inHouse = try InHouseDecoder(gpu: gpu)
        var runs: [(String, () throws -> (frame: MTLTexture, scale: Double))] = [
            ("RAW 9 full", { let f = try apple.decode(url, options: Self.options(longSide: nil)); return (f.texture, 1) }),
            ("RAW 9 2048", { let f = try apple.decode(url, options: Self.options(longSide: 2048)); return (f.texture, Double(f.scale)) }),
            ("RAW 8 full", { let f = try apple.decode(url, options: Self.options(longSide: nil, version: .classic)); return (f.texture, 1) }),
            ("in-house full", { let f = try inHouse.decode(url, options: Self.options(longSide: nil)); return (f.texture, 1) }),
        ]
        runs.append(("RAW 9 full, recovery off", { (try Self.decodeWithoutRecovery(url, gpu: gpu), 1) }))
        for (name, run) in runs {
            let (texture, scale) = try run()
            let pixels = ExposureAnalyzer.pixels(of: texture)
            func patchRGB(_ p: Patch) -> SIMD3<Float> {
                let x0 = Int(Double(p.x - l.cropX + side / 4) * scale), x1 = Int(Double(p.x - l.cropX + 3 * side / 4) * scale)
                // The texture's first row is the picture's bottom, as Core Image lays it.
                let y0 = texture.height - Int(Double(p.y - l.cropY + 3 * side / 4) * scale)
                let y1 = texture.height - Int(Double(p.y - l.cropY + side / 4) * scale)
                var values: [[Float]] = [[], [], []]
                for y in y0..<y1 {
                    for x in x0..<x1 {
                        let i = (y * texture.width + x) * 4
                        for c in 0..<3 { values[c].append(Float(pixels[i + c])) }
                    }
                }
                return SIMD3(values.map { $0.sorted()[$0.count / 2] }[0], values.map { $0.sorted()[$0.count / 2] }[1],
                             values.map { $0.sorted()[$0.count / 2] }[2])
            }
            print("G1 clip patches, \(name)")
            for (t, tint) in tints.enumerated() {
                let row = patches.filter { $0.tint == t }
                let decoded = row.map(patchRGB)
                // The line through the patches whose raw clips nowhere and stands clear of black.
                let clear = row.indices.filter { row[$0].raw.max() < 0.8 && row[$0].level >= 0.2 }
                let slope = clear.reduce(SIMD3<Float>.zero) { $0 + decoded[$1] / Float(row[$1].level) } / Float(clear.count)
                print("  \(tint.0): decoded at 1.0 of green's clip \(slope)")
                for (i, p) in row.enumerated() {
                    let expected = slope * Float(p.level)
                    let light = log2(Self.luminance(decoded[i]) / Self.luminance(expected))
                    let redShift = log2(decoded[i].x / decoded[i].y) - log2(expected.x / expected.y)
                    let blueShift = log2(decoded[i].z / decoded[i].y) - log2(expected.z / expected.y)
                    let estimate = BracketMerge.clipLevel(decoded[i]) / BracketMerge.neutralClip
                    // Pinned for RAW 9, at either size: the estimate follows the raw's nearest channel to clip
                    // within 0.01, a neutral's light is linear within 0.01 stop to 0.8 of the clip, and a neutral
                    // at green's clip reads the profile's clip within 0.01.
                    if name.hasPrefix("RAW 9"), !name.contains("recovery off") {
                        if p.raw.max() < 1 { #expect(abs(estimate - Float(p.raw.max())) <= 0.01, "\(name) \(tint.0) \(p.level)") }
                        if t == 0, p.level <= 0.8 { #expect(abs(light) <= 0.01, "\(name) \(p.level)") }
                        if t == 0, p.level == 1 { #expect(abs(BracketMerge.clipLevel(decoded[i]) - Self.clip) <= 0.01, "\(name)") }
                    }
                    print(String(format: "    green %.2f  raw nearest clip %.3f  estimate %.3f  light %+.3f stops  red/green %+.3f  blue/green %+.3f  decoded %@",
                                 p.level, min(1, p.raw.max()), estimate, light, redShift, blueShift, "\(decoded[i])"))
                }
            }
        }
    }

    /// The patch file through RAW 9 under Argent's pins with highlight recovery off, whole, in the
    /// working space: whether the decode can be told not to rebuild what clipped.
    static func decodeWithoutRecovery(_ url: URL, gpu: GPU) throws -> MTLTexture {
        let filter = try #require(CIRAWFilter(imageURL: url))
        var options = DecodeOptions()
        options.appleDecoder = .learned
        options.lensCorrection = false
        AppleRawDecoder.configure(filter, options: options, iso: AppleRawDecoder.isoSpeed(of: filter), layout: try? ARWLayout.read(from: url))
        filter.isHighlightRecoveryEnabled = false
        let image = try #require(filter.outputImage)
        let extent = image.extent.integral
        let texture = try gpu.makeTexture(width: Int(extent.width), height: Int(extent.height))
        let destination = CIRenderDestination(mtlTexture: texture, commandBuffer: nil)
        destination.colorSpace = gpu.workingColorSpace
        _ = try gpu.learnedContext.startTask(toRender: image, from: extent, to: destination, at: .zero).waitUntilCompleted()
        print("  recovery off: the filter reports isHighlightRecoveryEnabled \(filter.isHighlightRecoveryEnabled), version \(filter.decoderVersion.rawValue)")
        return texture
    }

    // MARK: The modes

    /// Each CC0 sample through the app's route at full size: its black and white levels, and where its
    /// brightest light decodes, by `BracketMerge.clipLevel` and by channel. The Bayer modes share the
    /// sensor's levels, so their clip is the uncompressed one's; lossless M and S go to RAW 8, which
    /// clips them at a hard ceiling (docs/decoder.md, section 8).
    @Test(.enabled(if: enabled))
    func modes() throws {
        let gpu = try GPU()
        let decoder = ChosenDecoder(gpu: gpu, choices: DecoderChoices(route: .raw9))
        for url in RollScanner.rawFiles(in: Self.samples).sorted(by: { $0.path < $1.path }) {
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            let reader = try TIFFReader(handle: handle)
            let ifd0 = try reader.readIFD(at: reader.firstIFDOffset)
            var levels = "levels unread"
            for offset in try ifd0[0x014A].map({ try reader.integers($0) }) ?? [] {
                let ifd = try reader.readIFD(at: offset)
                if let black = ifd[0x7310], let white = ifd[0xC61D] {
                    levels = "black \(try reader.integers(black)) white \(try reader.integers(white))"
                }
            }
            let layout = try ARWLayout.read(from: url)
            let frame = try decoder.decode(url, options: Self.options(longSide: nil))
            let pixels = ExposureAnalyzer.pixels(of: frame.texture)
            var maxima = SIMD3<Float>(repeating: 0)
            var clipLevels: [Float] = []
            clipLevels.reserveCapacity(pixels.count / 16)
            for i in stride(from: 0, to: pixels.count, by: 4) {
                let v = SIMD3(Float(pixels[i]), Float(pixels[i + 1]), Float(pixels[i + 2]))
                maxima = simd_max(maxima, v)
                if (i / 4) % 4 == 0 { clipLevels.append(BracketMerge.clipLevel(v)) }
            }
            clipLevels.sort()
            func q(_ f: Double) -> Float { clipLevels[min(clipLevels.count - 1, Int(Double(clipLevels.count) * f))] }
            let mode = BodyProfile.a7IV.mode(for: layout)
            print("G1 mode \(url.lastPathComponent): \(mode?.name ?? "?"), decoder \(frame.decoderVersion), \(levels)")
            // Pinned: the Bayer modes share the uncompressed sample's levels, so its measured clip; RAW 8 stops
            // lossless M and S at the profile's clip.
            if mode?.learned == true { #expect(levels == "black [512, 512, 512, 512] white [16383]", "\(url.lastPathComponent)") }
            if layout.encoding == .losslessYCbCr, let clip = mode?.clip {
                #expect(abs((clipLevels.last ?? 0) - clip) <= 0.005, "\(url.lastPathComponent)")
            }
            print(String(format: "  clip level 99.9%% %.3f  99.99%% %.3f  max %.3f;  channel maxima %@", q(0.999), q(0.9999),
                         clipLevels.last ?? 0, "\(maxima)"))
        }
    }
}
