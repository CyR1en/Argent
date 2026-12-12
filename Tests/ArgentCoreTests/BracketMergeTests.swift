import Foundation
import Metal
import simd
import Testing
@testable import ArgentCore

/// The merge law (docs/bracket-merge-plan.md section 3.3) on frames with known light.
/// By default a frame is 192 by 128, under the movement grid's size, so each pixel is a cell.
@Suite(.serialized) struct BracketMergeTests {
    static let width = 192, height = 128
    static let clip: Float = 2.26

    let gpu: GPU
    let merger: BracketMerge

    init() throws {
        gpu = try GPU()
        merger = try BracketMerge(gpu: gpu)
    }

    /// A smooth scene of mid-tones, warm, from 0.05 to 0.9.
    static func scene(_ x: Int, _ y: Int) -> SIMD3<Float> {
        let level = 0.05 + 0.85 * Float(x) / Float(width - 1) * (0.5 + 0.5 * Float(y) / Float(height - 1))
        return level * SIMD3(1, 0.9, 0.8)
    }

    func frame(width: Int = Self.width, decoder: String = "test", pool: TexturePool? = nil,
               _ fill: (Int, Int) -> SIMD3<Float>) throws -> LinearFrame {
        let image = try pool.map { try $0.acquire(width: width, height: Self.height) }
            ?? PooledTexture(unpooled: try gpu.makeTexture(width: width, height: Self.height))
        var halves = [Float16](repeating: 1, count: width * Self.height * 4)
        for y in 0..<Self.height {
            for x in 0..<width {
                let v = fill(x, y), i = (y * width + x) * 4
                halves[i] = Float16(v.x); halves[i + 1] = Float16(v.y); halves[i + 2] = Float16(v.z)
            }
        }
        halves.withUnsafeBytes {
            image.texture.replace(region: MTLRegionMake2D(0, 0, width, Self.height), mipmapLevel: 0,
                                  withBytes: $0.baseAddress!, bytesPerRow: width * 8)
        }
        return LinearFrame(image: image, decoderVersion: decoder, scale: 1)
    }

    static func pixels(_ frame: LinearFrame, width: Int = Self.width,
                       sourceLocation: SourceLocation = #_sourceLocation) throws -> [Float16] {
        let texture = frame.texture
        try #require(texture.width == width, sourceLocation: sourceLocation)
        try #require(texture.height == Self.height, sourceLocation: sourceLocation)
        try #require(texture.pixelFormat == .rgba16Float, sourceLocation: sourceLocation)
        let values = ExposureAnalyzer.pixels(of: texture)
        try #require(values.count == width * Self.height * 4, sourceLocation: sourceLocation)
        return values
    }

    static func rgb(_ pixels: [Float16], _ x: Int, _ y: Int, width: Int = Self.width) -> SIMD3<Float> {
        let i = (y * width + x) * 4
        return SIMD3(Float(pixels[i]), Float(pixels[i + 1]), Float(pixels[i + 2]))
    }

    static func member(_ stops: Double, toMember: [Double]? = nil) -> BracketMerge.Member {
        BracketMerge.Member(stops: stops, toMember: toMember ?? BracketMerge.Member.identity, isIdentity: toMember == nil,
                            iso: 100, clip: clip)
    }

    /// The scene as a member `stops` over the base sees it: its light times `2^stops`, clipped where its
    /// nearest channel to clip passes the clip, as a recovered highlight would read: brighter and grayer.
    static func exposed(_ light: SIMD3<Float>, stops: Double) -> SIMD3<Float> {
        let v = light * Float(exp2(stops))
        guard BracketMerge.clipLevel(v) > clip else { return v }
        let y = min(simd_dot(v, Rec2020.luma), 5.5)
        return SIMD3(repeating: y)
    }

    // MARK: Identity

    @Test func oneMemberIsTheBaseItself() throws {
        let base = try frame(Self.scene)
        let result = try merger.merge(base: 0, members: [Self.member(0)], wantsMoved: true) { _ in base }
        #expect(result.frame.image === base.image)
        #expect(result.movedRegions == 0)
        let moved = try #require(result.moved)
        let mask = try Self.mask(moved.texture)
        #expect(mask.allSatisfy { $0 == 0 })
        #expect(abs(result.ceilingStops - Double(log2(Self.clip / 0.18))) < 1e-6)
    }

    /// A member that covers none of the base, and a brighter one clipped everywhere, have nothing to give: the
    /// base's own decode comes back.
    @Test func membersWithNothingToGiveLeaveTheBase() throws {
        let base = try frame(Self.scene)
        let away = try frame { Self.scene($0, $1) * 0.5 }
        let clipped = try frame { _, _ in SIMD3(repeating: 5.5) }
        let frames = [base, away, clipped]
        let members = [Self.member(0), Self.member(-1, toMember: [1, 0, 2, 0, 1, 0, 0, 0, 1]), Self.member(3)]
        let result = try merger.merge(base: 0, members: members, wantsMoved: false) { frames[$0] }
        #expect(result.frame.image === base.image)
    }

    /// Where only the base gives a pixel, the merged pixel is the base's, bit for bit, even when other pixels
    /// take a member's light.
    @Test func aPixelOnlyTheBaseGivesKeepsItsBits() throws {
        let base = try frame(Self.scene)
        // Half the member lies off the base's right edge.
        let shifted = try frame { x, y in x < Self.width / 2 ? Self.scene(x + Self.width / 2, y) * 0.5 : SIMD3(repeating: 0.01) }
        let toMember = [1, 0, -0.5, 0, 1, 0, 0, 0, 1.0]
        let frames = [base, shifted]
        let result = try merger.merge(base: 0, members: [Self.member(0), Self.member(-1, toMember: toMember)], wantsMoved: false) { frames[$0] }
        #expect(result.frame.image !== base.image)
        let merged = try Self.pixels(result.frame), original = try Self.pixels(base)
        for y in 0..<Self.height {
            for x in 0..<(Self.width / 2 - 1) {
                let i = (y * Self.width + x) * 4
                #expect(merged[i..<(i + 4)] == original[i..<(i + 4)], "(\(x), \(y))")
            }
        }
    }

    // MARK: Gain

    /// Members a stop under and a stop over, brought to the base's exposure, merge to the base's light.
    @Test func membersMeetAtTheBasesExposure() throws {
        let frames = try [-1.0, 0, 1].map { stops in try frame { Self.exposed(Self.scene($0, $1), stops: stops) } }
        let members = [-1.0, 0, 1].map { Self.member($0) }
        let result = try merger.merge(base: 1, members: members, wantsMoved: false) { frames[$0] }
        let merged = try Self.pixels(result.frame)
        var worst: Float = 0
        for y in 0..<Self.height {
            for x in 0..<Self.width {
                let expected = Self.scene(x, y), got = Self.rgb(merged, x, y)
                worst = max(worst, (simd_abs(got - expected) / expected).max())
            }
        }
        #expect(worst < 2e-3, "worst \(worst)")
        #expect(result.movedRegions == 0)
    }

    /// A member read through its fit: shifted 3.25 pixels right and 1.5 down, it merges to the base's light,
    /// resampled, and the strip it does not cover keeps the base's bits.
    @Test func aShiftedMemberIsReadThroughItsFit() throws {
        let dx = 3.25, dy = 1.5
        let base = try frame(Self.scene)
        // The member's pixel (x, y) saw the scene at (x - dx, y - dy); a smooth scene, extended past its edges.
        let member = try frame { x, y in
            let sx = Float(x) - Float(dx), sy = Float(y) - Float(dy)
            let level = 0.05 + 0.85 * sx / Float(Self.width - 1) * (0.5 + 0.5 * sy / Float(Self.height - 1))
            return level * SIMD3(1, 0.9, 0.8) * 2
        }
        let toMember = [1, 0, dx / Double(Self.width), 0, 1, dy / Double(Self.height), 0, 0, 1]
        let frames = [base, member]
        let result = try merger.merge(base: 0, members: [Self.member(0), Self.member(1, toMember: toMember)], wantsMoved: false) { frames[$0] }
        let merged = try Self.pixels(result.frame), original = try Self.pixels(base)
        var worst: Float = 0
        for y in 8..<(Self.height - 8) {
            for x in 8..<(Self.width - 12) {
                let expected = Self.scene(x, y)
                worst = max(worst, (simd_abs(Self.rgb(merged, x, y) - expected) / expected).max())
            }
        }
        #expect(worst < 4e-3, "worst \(worst)")
        // The member's picture ends 3.25 pixels inside the base's right edge.
        for y in 0..<Self.height {
            let i = (y * Self.width + Self.width - 1) * 4
            #expect(merged[i..<(i + 4)] == original[i..<(i + 4)])
        }
    }

    // MARK: Detail

    /// The long exposure caught four times the light but smeared the fine lines. Its mean is
    /// right, as is the registration. The same member has useful clean shadow data beside them.
    @Test(arguments: [("test", 100.0, Float(0.08)), (AppleRawDecoder.learnedDecoderVersion, 100, 0.08),
                      (AppleRawDecoder.learnedDecoderVersion, 800, 0.035)])
    func aSoftLongExposureCleansShadowsWithoutWashingOutFineLines(_ decoder: String, _ iso: Double, _ amplitude: Float) throws {
        let width = 1920 // Each four-pixel cell covers exactly one period of the lines.
        func line(_ x: Int) -> Float { [amplitude, 0, -amplitude, 0][x % 4] }
        let base = try frame(width: width, decoder: decoder) { x, y in
            let shadow: Float = (x + y).isMultiple(of: 2) ? 0.0066 : 0.0054
            return SIMD3(repeating: x < width / 2 ? 0.2 + line(x) : shadow)
        }
        let bright = try frame(width: width, decoder: decoder) { x, _ in
            SIMD3(repeating: 4 * (x < width / 2 ? 0.2 + 0.25 * line(x) : 0.006))
        }
        let members = [0.0, 2.0].map { BracketMerge.Member(stops: $0, iso: iso, clip: Self.clip) }
        let result = try merger.merge(base: 0, members: members, wantsMoved: false) {
            $0 == 0 ? base : bright
        }
        let merged = try Self.pixels(result.frame, width: width)
        let original = try Self.pixels(base, width: width)
        func contrast(_ p: [Float16]) -> Float {
            stride(from: 40, to: 920, by: 4).reduce(Float(0)) { sum, x in
                sum + Self.rgb(p, x, 60, width: width).y - Self.rgb(p, x + 2, 60, width: width).y
            }
        }
        let retained = contrast(merged) / contrast(original)
        #expect((0.95...1.01).contains(retained), "line contrast \(retained)")
        #expect(result.movedRegions == 0)
        for x in 1400...1401 {
            let got = Self.rgb(merged, x, 60, width: width).y
            #expect(abs(got - 0.006) < 0.00025, "shadow \(got)")
        }
    }

    /// The silhouette shifted by a cell against a bright sky. The sky is on the trust
    /// ramp, so the fully trusted pixels alone cannot reveal this disagreement.
    @Test func aMovingEdgeAgainstAnAlmostClippedSkyKeepsOneOutline() throws {
        let width = 1920
        let base = try frame(width: width) { x, _ in SIMD3(repeating: x < 700 ? 0.03 : 1.65) }
        let dark = try frame(width: width) { x, _ in SIMD3(repeating: x < 704 ? 0.015 : 0.825) }
        let result = try merger.merge(base: 0, members: [Self.member(0), Self.member(-1)], wantsMoved: false) {
            $0 == 0 ? base : dark
        }
        let merged = try Self.pixels(result.frame, width: width), original = try Self.pixels(base, width: width)
        for x in 696...708 {
            #expect(Self.rgb(merged, x, 64, width: width) == Self.rgb(original, x, 64, width: width), "at \(x)")
        }
    }

    /// A one-pixel registration error spans half a cell in the sheet and an eighth
    /// on a larger decode. Test a dark edge and a midtone just below half the base's
    /// clip, where capping both readings can make a displaced sky look like a match.
    @Test(arguments: [960, 3840], [Float(0.2), 1.1])
    func aThinEdgeKeepsItsPositionAndTheSkyStillRecovers(_ width: Int, _ foreground: Float) throws {
        let base = try frame(width: width) { x, _ in SIMD3(repeating: (480..<720).contains(x) ? 2.3 : foreground) }
        let dark = try frame(width: width) { x, _ in SIMD3(repeating: (479..<719).contains(x) ? 0.75 : foreground / 4) }
        let result = try merger.merge(base: 0, members: [Self.member(0), Self.member(-2)], wantsMoved: false) {
            $0 == 0 ? base : dark
        }
        #expect(result.movedRegions == 0)
        let merged = try Self.pixels(result.frame, width: width)
        let original = try Self.pixels(base, width: width)
        // At either boundary the two exposures disagree. One pixel inside, both see sky.
        for x in [479, 719] {
            #expect(Self.rgb(merged, x, 64, width: width) == Self.rgb(original, x, 64, width: width), "at \(x)")
        }
        for x in [480, 718] {
            #expect(Self.rgb(merged, x, 64, width: width) == SIMD3<Float>(repeating: 3), "at \(x)")
        }
    }

    /// A pair of lines at a cell boundary differ only in hue. The member has the
    /// right mean in every cell, and no red/green detail left. Agreement in the
    /// neighboring flat cells must not wash out the lines.
    @Test func fineColorDetailSurvivesEvenAtConstantLuminance() throws {
        let width = 1920
        let line = SIMD3<Float>(0.1, -0.1 * Rec2020.luma.x / Rec2020.luma.y, 0)
        let base = try frame(width: width) { x, _ in
            SIMD3(repeating: 0.2) + (x == 800 ? line : x == 801 ? -line : .zero)
        }
        let bright = try frame(width: width) { _, _ in SIMD3(repeating: 0.8) }
        let result = try merger.merge(base: 0, members: [Self.member(0), Self.member(2)], wantsMoved: false) {
            $0 == 0 ? base : bright
        }
        #expect(result.movedRegions == 0)
        let merged = try Self.pixels(result.frame, width: width)
        let redContrast = Self.rgb(merged, 800, 64, width: width).x - Self.rgb(merged, 801, 64, width: width).x
        #expect(abs(redContrast - 0.2) < 0.01)
    }

    /// A faint stripe is within the noise of a single ISO 5000 pixel. Across a
    /// full-size cell the difference has the same sign, unlike independent noise.
    @Test func faintDetailAtHighISOSurvivesASofterExposure() throws {
        let width = 7680
        let base = try frame(width: width, decoder: AppleRawDecoder.learnedDecoderVersion) { x, _ in
            SIMD3(repeating: x % 32 < 16 ? 0.041 : 0.029)
        }
        let bright = try frame(width: width) { _, _ in SIMD3(repeating: 4 * 0.035) }
        let members = [0.0, 2.0].map { BracketMerge.Member(stops: $0, iso: 5000, clip: Self.clip) }
        let result = try merger.merge(base: 0, members: members, wantsMoved: false) { $0 == 0 ? base : bright }
        #expect(result.movedRegions == 0)
        let merged = try Self.pixels(result.frame, width: width)
        let contrast = Self.rgb(merged, 808, 64, width: width).y - Self.rgb(merged, 824, 64, width: width).y
        #expect(contrast >= 0.9 * 0.012)
    }

    // MARK: Trust

    /// A sky three times the base's clip: the base and a brighter member clip it, the member two stops under
    /// holds it. The merge takes the darker member's light there, never the recovered guesses, and the base's
    /// light elsewhere.
    @Test func clippedPixelsNeverReachTheResultWhereADarkerMemberHoldsThem() throws {
        let sky = SIMD3<Float>(3.3, 3.0, 2.6)
        func light(_ x: Int, _ y: Int) -> SIMD3<Float> { y >= 80 ? sky : Self.scene(x, y) }
        let stops: [Double] = [-2, 0, 2]
        let frames = try stops.map { s in try frame { Self.exposed(light($0, $1), stops: s) } }
        let result = try merger.merge(base: 1, members: stops.map { Self.member($0) }, wantsMoved: false) { frames[$0] }
        let merged = try Self.pixels(result.frame)
        for y in [86, 100, 127] {
            for x in [0, 50, 191] {
                let got = Self.rgb(merged, x, y)
                #expect(simd_abs(got - sky).max() < 0.01, "(\(x), \(y)): \(got)")
            }
        }
        for y in [10, 40, 70] {
            for x in [0, 50, 191] {
                let expected = Self.scene(x, y), got = Self.rgb(merged, x, y)
                #expect((simd_abs(got - expected) / expected).max() < 2e-3, "(\(x), \(y)): \(got)")
            }
        }
        #expect(abs(result.ceilingStops - (Double(log2(Self.clip / 0.18)) + 2)) < 1e-6)
    }

    /// A base pixel whose highlight recovery rebuilt it under the clip, where the darker member's light says it
    /// clipped: the darker member's light stands.
    @Test func aRecoveredPixelUnderTheClipIsNotTrusted() throws {
        let truth = SIMD3<Float>(3, 3, 3), recovered = SIMD3<Float>(1.4, 1.3, 1.2)
        // Under the trust ramp, so the base's own light would trust it, and near enough the clip to be recovery.
        let level = BracketMerge.clipLevel(recovered)
        try #require(level > 0.5 * Self.clip && level < 0.6 * Self.clip, "\(level)")
        func inPatch(_ x: Int, _ y: Int) -> Bool { (60..<100).contains(x) && (40..<80).contains(y) }
        let base = try frame { x, y in inPatch(x, y) ? recovered : Self.scene(x, y) }
        let dark = try frame { x, y in (inPatch(x, y) ? truth : Self.scene(x, y)) * 0.25 }
        let frames = [dark, base]
        let result = try merger.merge(base: 1, members: [Self.member(-2), Self.member(0)], wantsMoved: false) { frames[$0] }
        let got = Self.rgb(try Self.pixels(result.frame), 80, 60)
        #expect(simd_abs(got - truth).max() < 0.01, "\(got)")
    }

    /// The same when the darkest member is the base: a brighter member's recovered pixel under its clip is not
    /// trusted where the base's light says it clipped.
    @Test func aBrighterMembersRecoveredPixelIsNotTrustedWhenTheBaseIsDarkest() throws {
        let truth = SIMD3<Float>(0.75, 0.75, 0.75), recovered = SIMD3<Float>(1.4, 1.3, 1.2)
        let level = BracketMerge.clipLevel(recovered)
        try #require(level > 0.5 * Self.clip && level < 0.6 * Self.clip, "\(level)")
        func inPatch(_ x: Int, _ y: Int) -> Bool { (60..<100).contains(x) && (40..<80).contains(y) }
        let base = try frame { x, y in inPatch(x, y) ? truth : Self.scene(x, y) }
        let bright = try frame { x, y in inPatch(x, y) ? recovered : Self.exposed(Self.scene(x, y), stops: 2) }
        let frames = [base, bright]
        let result = try merger.merge(base: 0, members: [Self.member(0), Self.member(2)], wantsMoved: false) { frames[$0] }
        #expect(result.movedRegions == 0)
        let got = Self.rgb(try Self.pixels(result.frame), 80, 60)
        #expect(simd_abs(got - truth).max() < 0.01, "\(got)")
    }

    /// Where every member clips, the darkest one's pixel stands, as it decodes, at the base's exposure.
    @Test func whereEveryMemberClipsTheDarkestStands() throws {
        let stops: [Double] = [0, -1, 1]
        let frames = try stops.map { s in
            try frame { x, y in x >= 100 ? SIMD3(5.5, 5.25, 5.0) * Float(s == -1 ? 0.5 : 1) : Self.scene(x, y) * Float(exp2(s)) }
        }
        let result = try merger.merge(base: 0, members: stops.map { Self.member($0) }, wantsMoved: false) { frames[$0] }
        let merged = try Self.pixels(result.frame)
        for (x, y) in [(110, 10), (150, 64), (191, 127)] {
            #expect(Self.rgb(merged, x, y) == SIMD3(5.5, 5.25, 5.0), "(\(x), \(y))")
        }
    }

    // MARK: Movement

    /// Gate G3 on a hand-filled bracket: a patch in the brighter member only is shown as the base has it, with
    /// no seam, and is one moved region.
    @Test func aPatchInOneMemberShowsAsTheBaseHasIt() throws {
        func inPatch(_ x: Int, _ y: Int) -> Bool { (40..<64).contains(x) && (50..<74).contains(y) }
        let base = try frame(Self.scene)
        let bright = try frame { x, y in Self.scene(x, y) * 2 * (inPatch(x, y) ? 0.4 : 1) }
        let dark = try frame { x, y in Self.scene(x, y) * 0.5 }
        let frames = [dark, base, bright]
        let result = try merger.merge(base: 1, members: [Self.member(-1), Self.member(0), Self.member(1)], wantsMoved: true) { frames[$0] }
        #expect(result.movedRegions == 1)
        let merged = try Self.pixels(result.frame)
        var worst: Float = 0
        for y in 0..<Self.height {
            for x in 0..<Self.width {
                let expected = Self.scene(x, y)
                worst = max(worst, (simd_abs(Self.rgb(merged, x, y) - expected) / expected).max())
            }
        }
        #expect(worst < 2e-3, "worst \(worst)")
        let moved = try #require(result.moved)
        let mask = try Self.mask(moved.texture)
        #expect(mask[60 * Self.width + 50] > 200)
        #expect(mask[10 * Self.width + 150] == 0)
    }

    /// A member the fit missed by a third of a pixel, over texture finer than the cells: its pixels differ
    /// from the base's by far more than the noise, but by no more than that much misalignment can, so nothing
    /// counts as moved.
    @Test func aMemberAFractionOfAPixelOffIsNotMoved() throws {
        func texture(_ x: Double, _ y: Double) -> SIMD3<Float> {
            let level = 0.3 + 0.2 * sin(2 * .pi * x / 6) * sin(2 * .pi * y / 5)
            return Float(level) * SIMD3(1, 0.9, 0.8)
        }
        let base = try frame { texture(Double($0), Double($1)) }
        let bright = try frame { texture(Double($0) - 0.3, Double($1) + 0.2) * 2 }
        let frames = [base, bright]
        let result = try merger.merge(base: 0, members: [Self.member(0), Self.member(1)], wantsMoved: false) { frames[$0] }
        #expect(result.movedRegions == 0)
        // This is within the movement detector's alignment allowance. It must still keep
        // the texture at the base's position, including where the two patterns cross.
        let merged = try Self.pixels(result.frame), original = try Self.pixels(base)
        var squared: Float = 0
        let rows = 10..<110, columns = 12..<180
        for y in rows {
            for x in columns {
                let error = Self.rgb(merged, x, y).y - Self.rgb(original, x, y).y
                squared += error * error
            }
        }
        #expect((squared / Float(rows.count * columns.count)).squareRoot() < 0.006)
    }

    /// One connected moving subject spans a shadow and a well exposed face. The longer
    /// exposure sees more of the shadow, but the subject has turned during that exposure.
    /// Test both a usable majority in the base and a small gain that crosses halfway.
    @Test(arguments: [(48, 192), (104, 108)])
    func aDarkPartOfAMovingSubjectDoesNotReplaceItsUsableBaseDetail(_ shadow: Int, _ clean: Int) throws {
        let base = try frame { x, _ in
            SIMD3(repeating: x < shadow ? 0.0002 : (120..<124).contains(x) ? 0.08 : 0.2)
        }
        let bright = try frame { x, _ in SIMD3(repeating: x < clean ? 4 * 0.04 : 0) }
        let result = try merger.merge(base: 0, members: [Self.member(0), Self.member(2)], wantsMoved: true) {
            $0 == 0 ? base : bright
        }
        #expect(result.movedRegions == 1)
        let merged = try Self.pixels(result.frame), original = try Self.pixels(base)
        for x in 118...126 {
            #expect(Self.rgb(merged, x, 64) == Self.rgb(original, x, 64), "at \(x)")
        }
    }

    /// Where the base clips, a moved region goes whole to one member: a bird in the sky of the darkest member
    /// only, which the middle member holds without it.
    @Test func aMovedRegionWhereTheBaseClipsGoesToOneMember() throws {
        let sky = SIMD3<Float>(2.6, 2.6, 2.6)
        func light(_ x: Int, _ y: Int) -> SIMD3<Float> { y >= 64 ? sky : Self.scene(x, y) }
        func bird(_ x: Int, _ y: Int) -> Bool { (90..<110).contains(x) && (90..<104).contains(y) }
        let darkest = try frame { x, y in bird(x, y) ? SIMD3(repeating: 0.02) : light(x, y) * 0.25 }
        let middle = try frame { Self.exposed(light($0, $1), stops: -1) }
        let base = try frame { Self.exposed(light($0, $1), stops: 0) }
        let frames = [darkest, middle, base]
        let result = try merger.merge(base: 2, members: [Self.member(-2), Self.member(-1), Self.member(0)], wantsMoved: false) { frames[$0] }
        #expect(result.movedRegions == 1)
        let merged = try Self.pixels(result.frame)
        for (x, y) in [(100, 96), (92, 92), (108, 102)] {
            let got = Self.rgb(merged, x, y)
            #expect(simd_abs(got - sky).max() < 0.01, "(\(x), \(y)): \(got)")
        }
    }

    /// An excluded moved darker member never takes the all-clipped fallback over a clipped base pixel when the
    /// base holds the moved region as a whole.
    @Test func aMovedDarkerMemberDoesNotOverwriteClippedBasePixels() throws {
        func inMoved(_ x: Int, _ y: Int) -> Bool { (40..<90).contains(x) && (40..<90).contains(y) }
        func inSpecular(_ x: Int, _ y: Int) -> Bool { (60..<62).contains(x) && (60..<62).contains(y) }
        let baseClip = SIMD3<Float>(5.5, 5.25, 5.0)
        let base = try frame { x, y in inSpecular(x, y) ? baseClip : Self.scene(x, y) }
        let dark = try frame { x, y in inMoved(x, y) ? SIMD3(repeating: 4.0) : Self.scene(x, y) * 0.25 }
        let frames = [dark, base]
        let result = try merger.merge(base: 1, members: [Self.member(-2), Self.member(0)], wantsMoved: false) { frames[$0] }
        #expect(result.movedRegions == 1)
        let merged = try Self.pixels(result.frame)
        for (x, y) in [(60, 60), (61, 60), (60, 61), (61, 61)] {
            #expect(Self.rgb(merged, x, y) == baseClip, "(\(x), \(y))")
        }
    }

    /// A darker member moved everywhere contributes nothing even where the base has a clipped pixel, so the base's
    /// own decode comes back untouched.
    @Test func aDarkerMemberMovedEverywhereLeavesTheBaseEvenWhereItClips() throws {
        func inSpecular(_ x: Int, _ y: Int) -> Bool { (60..<62).contains(x) && (60..<62).contains(y) }
        let base = try frame { x, y in inSpecular(x, y) ? SIMD3(repeating: 5.5) : SIMD3(repeating: 0.4) }
        let dark = try frame { _, _ in SIMD3(repeating: 5.5) }
        let frames = [dark, base]
        let result = try merger.merge(base: 1, members: [Self.member(-2), Self.member(0)], wantsMoved: false) { frames[$0] }
        #expect(result.frame.image === base.image)
    }

    static func mask(_ texture: MTLTexture, sourceLocation: SourceLocation = #_sourceLocation) throws -> [UInt8] {
        try #require(texture.width == Self.width && texture.height == Self.height, sourceLocation: sourceLocation)
        try #require(texture.pixelFormat == .r8Unorm, sourceLocation: sourceLocation)
        var bytes = [UInt8](repeating: 0, count: Self.width * Self.height)
        bytes.withUnsafeMutableBytes {
            texture.getBytes($0.baseAddress!, bytesPerRow: texture.width, from: MTLRegionMake2D(0, 0, texture.width, texture.height),
                             mipmapLevel: 0)
        }
        return bytes
    }

    // MARK: Streaming

    /// The base is asked for first and held, the darkest next; each other member is asked for once and let go
    /// before the next, so a bracket of nine holds no more decodes at once than a bracket of three.
    @Test func membersStreamOneAtATime() throws {
        func run(_ count: Int) throws -> (allocations: Int, asked: [Int]) {
            let pool = TexturePool(device: gpu.device)
            let stops = (0..<count).map { Double($0 - count / 2) * 0.5 }
            var asked: [Int] = []
            let result = try merger.merge(base: count / 2, members: stops.map { Self.member($0) }, wantsMoved: false) { i in
                asked.append(i)
                return try frame(pool: pool) { Self.exposed(Self.scene($0, $1), stops: stops[i]) }
            }
            #expect(result.movedRegions == 0)
            return (pool.allocationCount, asked)
        }
        let three = try run(3), nine = try run(9)
        #expect(three.allocations == 2)
        #expect(nine.allocations == three.allocations)
        #expect(three.asked == [1, 0, 2])
        #expect(nine.asked == [4, 0, 1, 2, 3, 5, 6, 7, 8])
    }
}
