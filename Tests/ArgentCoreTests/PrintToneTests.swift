import Foundation
import Metal
import simd
import Testing
@testable import ArgentCore

/// The tone step's contract: identity is the old render, its offset is print exposure's lightness, a local
/// base moves regions, a burn takes colour as it burns, a dodge respects what the negative holds, and recipes keep what
/// they recorded.
@Suite struct PrintToneTests {
    private static let side = 96

    private func frame(_ gpu: GPU, gray: SIMD3<Float> = SIMD3(repeating: 1), _ light: (Int, Int) -> Float) throws -> LinearFrame {
        let side = Self.side
        let texture = try gpu.makeTexture(width: side, height: side)
        var halves = [Float16](repeating: 1, count: side * side * 4)
        for y in 0..<side {
            for x in 0..<side {
                let value = light(x, y), i = (y * side + x) * 4
                halves[i] = Float16(value * gray.x); halves[i + 1] = Float16(value * gray.y); halves[i + 2] = Float16(value * gray.z)
            }
        }
        halves.withUnsafeBytes {
            texture.replace(region: MTLRegionMake2D(0, 0, side, side), mipmapLevel: 0, withBytes: $0.baseAddress!, bytesPerRow: side * 8)
        }
        return LinearFrame(image: PooledTexture(unpooled: texture), decoderVersion: "test", scale: 1)
    }

    private func flat(_ gpu: GPU, stops: Float, gray: SIMD3<Float> = SIMD3(repeating: 1)) throws -> LinearFrame {
        try frame(gpu, gray: gray) { _, _ in 0.18 * pow(2, stops) }
    }

    /// The gray `stock` is timed to print neutral under its native light, as a share of the scene's: the scene's own on every
    /// stock but a layer-log one of another native light, whose three layers a gray of that light exposes alike
    /// (`exposureTransform.nativeReferenceGray`: the 3200 K gray on the three tungsten stocks of a schema 3 bake). The scene's
    /// gray is daylight to such a stock and prints blue, 0.09, 0.21 and 0.46 at mid-gray on CineStill 800T (2026-12-10).
    ///
    /// It is read from the manifest here, not from `Stock.toneGray`, so the tone step is held to the stock and not to itself.
    /// Until 2026-12-10-1 the step held the scene's gray on every stock and tinted this one where the two differ: a flat field
    /// of it through the app's settings at burn 1 and dodge 0.5 on CineStill 800T printed blue over luminance 2.07 against
    /// 1.02 at 0.75 stops under mid-gray, and 0.68 against 1.00 at 2.5 over (GPU, 2026-12-10).
    private static func ownGray(_ stock: Stock) -> SIMD3<Float> {
        guard stock.negativeCoordinateSpace == .layerLog, let gray = stock.exposureTransform?.nativeReferenceGray else { return SIMD3(repeating: 1) }
        return gray
    }

    /// The capture lights `stock` offers that are not its native one, and no light, which is the native one.
    private static func captureLights(_ stock: Stock) -> [String?] {
        [nil] + (stock.captureResponse?.illuminants.keys.sorted() ?? []).filter { stock.captureIlluminant($0) != nil }
    }

    private func pixels(_ texture: MTLTexture) -> [Float16] {
        var values = [Float16](repeating: 0, count: Self.side * Self.side * 4)
        values.withUnsafeMutableBytes {
            texture.getBytes($0.baseAddress!, bytesPerRow: Self.side * 8, from: MTLRegionMake2D(0, 0, Self.side, Self.side), mipmapLevel: 0)
        }
        return values
    }

    private func render(_ gpu: GPU, _ renderer: FilmRenderer, _ frame: LinearFrame, _ settings: DevelopSettings) throws -> [Float16] {
        pixels(try renderer.render(frame, settings: settings).image.texture)
    }

    /// The same pixel in two renders, channel by channel, within half-float rounding through a LUT.
    private func expectClose(_ a: [Float16], _ b: [Float16], tolerance: Float, _ comment: Comment) {
        var worst: Float = 0
        for i in stride(from: 0, to: a.count, by: 4) {
            for c in 0..<3 { worst = max(worst, abs(Float(a[i + c]) - Float(b[i + c]))) }
        }
        #expect(worst <= tolerance, "\(comment): differs by \(worst)")
    }

    @Test func aToneWithNoStrengthIsTheOldRender() throws {
        let gpu = try GPU()
        let renderer = try FilmRenderer(gpu: gpu, stock: ToyStock.make())
        let source = try frame(gpu) { x, y in 0.01 + 2 * Float((x * 7 + y * 3) % 31) / 31 }
        let plain = try render(gpu, renderer, source, DevelopSettings())
        var settings = DevelopSettings()
        settings.tone = PrintTone(burn: 0, dodge: 0, referenceStops: 1.5)
        #expect(!settings.tone.isActive)
        #expect(try render(gpu, renderer, source, settings) == plain, "no strength takes the original path, bit for bit")
    }

    private func luminance(_ p: [Float16]) -> Float {
        0.2627 * Float(p[0]) + 0.6780 * Float(p[1]) + 0.0593 * Float(p[2])
    }

    /// In a flat field the base is the field's own level, so the print must land at the lightness the same stops of print
    /// exposure give, with the colour the frame prints without a tone step.
    @Test(arguments: [Float(-3), -2, -1, 0, 1, 2, 3, 4.5, 6])
    func aFlatFieldPrintsAtThatPrintExposuresLightnessInItsOwnColour(stops: Float) throws {
        let gpu = try GPU()
        let renderer = try FilmRenderer(gpu: gpu, stock: ToyStock.make())
        let tone = PrintTone(burn: 0.8, dodge: 0.4)
        let source = try flat(gpu, stops: stops)
        let plain = try render(gpu, renderer, source, DevelopSettings())
        var toned = DevelopSettings()
        toned.tone = tone
        var global = DevelopSettings()
        global.printExposure = try tone.stops(baseLog2: log2(0.18) + stops, ratedStops: 0)
        let out = try render(gpu, renderer, source, toned), lit = try render(gpu, renderer, source, global)
        #expect(abs(luminance(out) - luminance(lit)) < 3e-3, "lightness at \(stops) stops")
        for c in 0..<3 {
            let held = Float(out[c]) / max(luminance(out), 1e-4), own = Float(plain[c]) / max(luminance(plain), 1e-4)
            #expect(abs(held - own) < 6e-3, "channel \(c)'s share at \(stops) stops: \(held) against \(own)")
        }
    }

    /// The defect this guards: a burn on Portra 400 turned a white sky lavender, and only an eye could see it. The white is
    /// each stock's own (`ownGray`): a tungsten stock's is the 3200 K white, which the step tinted until 2026-12-10-1.
    @Test func aBurnedWhiteKeepsItsColourOnEveryBakedStock() throws {
        let gpu = try GPU()
        for url in LightCompilerBaselineTests.bakedStocks {
            let stock = try Stock.load(from: url)
            let renderer = try FilmRenderer(gpu: gpu, stock: stock)
            for stops in [Float(1.5), 2.5, 3.5, 4.5] {
                let source = try flat(gpu, stops: stops, gray: Self.ownGray(stock))
                let plain = try render(gpu, renderer, source, DevelopSettings())
                var settings = DevelopSettings()
                settings.tone = PrintTone(burn: 0.6, dodge: 0)
                let held = try render(gpu, renderer, source, settings)
                settings.tone.holdsColour = false
                let uneven = try render(gpu, renderer, source, settings)
                func tilt(_ p: [Float16]) -> Float {
                    let y = max(luminance(p), 1e-4)
                    return max(abs(Float(p[0]) / y - Float(plain[0]) / max(luminance(plain), 1e-4)),
                               abs(Float(p[2]) / y - Float(plain[2]) / max(luminance(plain), 1e-4)))
                }
                #expect(tilt(held) <= tilt(uneven) + 1e-3, "\(stock.id) at \(stops) stops: held \(tilt(held)), plain offset \(tilt(uneven))")
                #expect(tilt(held) < 0.02, "\(stock.id) at \(stops) stops: a gray stays its own colour, moved \(tilt(held))")
                #expect(luminance(held) < luminance(plain), "\(stock.id) at \(stops) stops still darkens")
            }
        }
    }

    @Test func thePrintsAlphaStaysOpaque() throws {
        let gpu = try GPU()
        let renderer = try FilmRenderer(gpu: gpu, stock: ToyStock.make())
        var settings = DevelopSettings()
        settings.tone = PrintTone(burn: 1, dodge: 0.5)
        for sharpen in [false, true] {
            settings.sharpen = sharpen
            let out = try render(gpu, renderer, try flat(gpu, stops: 2), settings)
            for i in stride(from: 3, to: out.count, by: 4) where out[i] != 1 {
                Issue.record("alpha \(out[i]) with sharpen \(sharpen)")
                return
            }
        }
    }

    @Test func burnDarkensBrightRegionsAndDodgeLightensDimOnes() throws {
        let gpu = try GPU()
        let renderer = try FilmRenderer(gpu: gpu, stock: ToyStock.make())
        // Sky over ground, with texture in each.
        let source = try frame(gpu) { x, y in
            let wave = 1 + 0.15 * sin(Float(x) * 0.9) * sin(Float(y) * 0.7)
            return (y < Self.side / 2 ? 0.18 * pow(2, -1.5) : 0.18 * pow(2, 2.5)) * wave
        }
        let plain = try render(gpu, renderer, source, DevelopSettings())
        var settings = DevelopSettings()
        settings.tone = PrintTone(burn: 0.8, dodge: 0.4)
        let out = try render(gpu, renderer, source, settings)
        func mean(_ p: [Float16], _ rows: Range<Int>) -> Float {
            var sum: Float = 0, n: Float = 0
            for y in rows { for x in 0..<Self.side { sum += Float(p[(y * Self.side + x) * 4 + 1]); n += 1 } }
            return sum / n
        }
        func spread(_ p: [Float16], _ rows: Range<Int>) -> Float {
            let m = mean(p, rows)
            var sum: Float = 0, n: Float = 0
            for y in rows { for x in 0..<Self.side { let d = Float(p[(y * Self.side + x) * 4 + 1]) - m; sum += d * d; n += 1 } }
            return (sum / n).squareRoot()
        }
        let dim = 8..<(Self.side / 2 - 8), bright = (Self.side / 2 + 8)..<(Self.side - 8)
        #expect(mean(out, dim) > mean(plain, dim) + 1e-3, "the dim half lightens")
        #expect(mean(out, bright) < mean(plain, bright) - 1e-3, "the bright half darkens")
        #expect(spread(out, dim) > 0.5 * spread(plain, dim), "texture stays in the dim half")
        #expect(spread(out, bright) > 0.5 * spread(plain, bright), "texture stays in the bright half")
    }

    /// Every entry of the table on every stock: finite, no step between neighbours beyond what the plain offset takes, and
    /// a gray at every level the frame's light reaches keeps its colour. A solve that gave up would show here, not just
    /// at the levels a test happens to name. The gray is each stock's own (`ownGray`).
    @Test(arguments: [(burn: Float(0.3), dodge: Float(0.1)), (0.6, 0.3), (1, 0.5)])
    func theTableHoldsOnEveryBakedStockAtEveryLevel(strength: (burn: Float, dodge: Float)) throws {
        for url in LightCompilerBaselineTests.bakedStocks {
            let stock = try Stock.load(from: url)
            for rating: Float? in [nil, stock.boxSpeed * 4] {
                let settings = DevelopSettings(ratedAt: rating, labBalance: SIMD3(0.05, 0, -0.05))
                let tone = PrintTone(burn: strength.burn, dodge: strength.dodge)
                var plainTone = tone
                plainTone.holdsColour = false
                let table = try tone.table(stock: stock, settings: settings), plain = try plainTone.table(stock: stock, settings: settings)
                #expect(table.count == PrintToneTableInfo.entries)
                var worstStep: Float = 0, worstPlainStep: Float = 0, worstHeld: Float = 0
                let offset = settings.printOffset(for: stock)
                let encoding = stock.negative.encoding
                let rated = settings.exposureStops(boxSpeed: stock.boxSpeed)
                func share(_ rgb: SIMD3<Float>) -> SIMD3<Float> { rgb / max(0.2627 * rgb.x + 0.6780 * rgb.y + 0.0593 * rgb.z, 1e-4) }
                for i in table.indices {
                    #expect(table[i].x.isFinite && table[i].y.isFinite && table[i].z.isFinite, "\(stock.id) entry \(i)")
                    if i > 0 {
                        for c in 0..<3 {
                            worstStep = max(worstStep, abs(table[i][c] - table[i - 1][c]))
                            worstPlainStep = max(worstPlainStep, abs(plain[i][c] - plain[i - 1][c]))
                        }
                    }
                    let scene = PrintToneTableInfo.firstStops + Float(i) * PrintToneTableInfo.stepStops
                    // Where the negative's encoding ends the print cannot move, so the check stops with it.
                    guard scene + rated > -encoding.stopsBelowMidGray, scene + rated < encoding.stopsAboveMidGray else { continue }
                    let film = Self.negativeGray(stock, scene: scene, rated: rated, settings: settings, gray: Self.ownGray(stock)) + offset
                    func printed(_ a: SIMD3<Float>) -> SIMD3<Float> { stock.print.sample(encoded: a.clamped(lowerBound: .zero, upperBound: SIMD3(repeating: 1))) }
                    let unmoved = printed(film)
                    guard 0.2627 * unmoved.x + 0.6780 * unmoved.y + 0.0593 * unmoved.z > 0.01 else { continue }
                    let moved = printed(film + SIMD3(table[i].x, table[i].y, table[i].z))
                    let tilt = abs(share(moved) - share(unmoved))
                    worstHeld = max(worstHeld, max(tilt.x, max(tilt.y, tilt.z)))
                }
                #expect(worstStep <= 3 * worstPlainStep + 0.004, "\(stock.id) rated \(String(describing: rating)): step \(worstStep), plain \(worstPlainStep)")
                #expect(worstHeld < 0.06, "\(stock.id) rated \(String(describing: rating)) at \(strength): a gray's colour moves \(worstHeld)")
                print("TONETABLE \(stock.id) rated \(rating.map { Int($0) } ?? 0) burn \(strength.burn): step \(worstStep), plain step \(worstPlainStep), colour \(worstHeld)")
            }
        }
    }

    /// The sharpened kernel and the halation kernel are the ones every app render takes.
    @Test(arguments: [Float(-2), 0.5, 3])
    func theKernelsAppRendersTakeAgreeWithThePlainOnes(stops: Float) throws {
        let gpu = try GPU()
        let renderer = try FilmRenderer(gpu: gpu, stock: ToyStock.make())
        let tone = PrintTone(burn: 0.7, dodge: 0.35)
        let source = try flat(gpu, stops: stops)
        var plain = DevelopSettings()
        plain.tone = tone
        var sharpened = plain
        sharpened.sharpen = true
        // A flat field has no detail to sharpen, so the two kernels must print it alike.
        expectClose(try render(gpu, renderer, source, plain), try render(gpu, renderer, source, sharpened), tolerance: 2e-3, "sharpened at \(stops)")
        // Grain stays keyed to the film's own amounts: its noise is the same with the tone as without, around each print.
        var grained = sharpened
        grained.grain = 1; grained.grainSeed = 7
        let out = try render(gpu, renderer, source, grained)
        var moved = false
        let flatPrint = try render(gpu, renderer, source, sharpened)
        for i in stride(from: 1, to: out.count, by: 4) where out[i] != flatPrint[i] { moved = true }
        if ToyStock.make().grain != nil { #expect(moved, "grain still shows") }
        for url in LightCompilerBaselineTests.bakedStocks where url.lastPathComponent == "kodak-portra-400" {
            let stock = try Stock.load(from: url)
            let baked = try FilmRenderer(gpu: gpu, stock: stock)
            var settings = DevelopSettings(halation: stock.halation != nil, sharpen: true)
            let before = try render(gpu, baked, source, settings)
            settings.tone = tone
            let after = try render(gpu, baked, source, settings)
            let shift = try tone.stops(baseLog2: log2(0.18) + stops, ratedStops: 0)
            if shift != 0 { #expect((luminance(after) > luminance(before)) == (shift > 0), "\(stock.id) moves the right way") }
            for i in stride(from: 3, to: after.count, by: 4) where after[i] != 1 { Issue.record("alpha \(after[i]) through halation"); break }
        }
    }

    /// A preview and its develop read the same base, so a frame prints alike at either size.
    @Test func aPreviewAndItsDevelopAgree() throws {
        let gpu = try GPU()
        let renderer = try FilmRenderer(gpu: gpu, stock: ToyStock.make())
        let side = Self.side
        func light(_ x: Int, _ y: Int, _ scale: Int) -> Float {
            0.18 * pow(2, (Float(y * scale) / Float(side)) * 6 - 3)
        }
        func makeFrame(_ size: Int, _ scale: Int) throws -> LinearFrame {
            let texture = try gpu.makeTexture(width: size, height: size)
            var halves = [Float16](repeating: 1, count: size * size * 4)
            for y in 0..<size { for x in 0..<size {
                let v = Float16(light(x, y, scale)), i = (y * size + x) * 4
                halves[i] = v; halves[i + 1] = v; halves[i + 2] = v
            } }
            halves.withUnsafeBytes { texture.replace(region: MTLRegionMake2D(0, 0, size, size), mipmapLevel: 0, withBytes: $0.baseAddress!, bytesPerRow: size * 8) }
            return LinearFrame(image: PooledTexture(unpooled: texture), decoderVersion: "test", scale: 1)
        }
        var settings = DevelopSettings()
        settings.tone = PrintTone(burn: 0.8, dodge: 0.4)
        let large = try renderer.render(try makeFrame(side, 1), settings: settings).image.texture
        let small = try renderer.render(try makeFrame(side / 2, 2), settings: settings).image.texture
        var a = [Float16](repeating: 0, count: side * side * 4), b = [Float16](repeating: 0, count: side * side)
        a.withUnsafeMutableBytes { large.getBytes($0.baseAddress!, bytesPerRow: side * 8, from: MTLRegionMake2D(0, 0, side, side), mipmapLevel: 0) }
        b.withUnsafeMutableBytes { small.getBytes($0.baseAddress!, bytesPerRow: side / 2 * 8, from: MTLRegionMake2D(0, 0, side / 2, side / 2), mipmapLevel: 0) }
        var worst: Float = 0
        for y in 2..<(side / 2 - 2) {
            let big = (Float(a[(y * 2 * side + 40) * 4 + 1]) + Float(a[((y * 2 + 1) * side + 40) * 4 + 1])) / 2
            worst = max(worst, abs(big - Float(b[(y * (side / 2) + 20) * 4 + 1])))
        }
        #expect(worst < 0.02, "worst difference \(worst)")
    }

    @Test func aFrameRenderedInPlaceKeepsItsTone() throws {
        let gpu = try GPU()
        let renderer = try FilmRenderer(gpu: gpu, stock: ToyStock.make())
        var settings = DevelopSettings()
        settings.tone = PrintTone(burn: 0.8, dodge: 0.4)
        let aside = try render(gpu, renderer, try flat(gpu, stops: 2.5), settings)
        let inPlace = pixels(try renderer.render(try flat(gpu, stops: 2.5), settings: settings, inPlace: true).image.texture)
        expectClose(aside, inPlace, tolerance: 0, "in place")
    }

    @Test func aDodgeFadesWhereTheNegativeHoldsLittle() throws {
        let tone = PrintTone(burn: 0, dodge: 0.5)
        let base = log2(Float(0.18)) - 2
        let box = try tone.stops(baseLog2: base, ratedStops: 0)
        let twoUnder = try tone.stops(baseLog2: base, ratedStops: -2)
        #expect(box > 0.4, "two stops under at box speed: the negative holds it, so nearly the full dodge")
        #expect(twoUnder < 0.15, "the same scene rated two under sits deep in the toe, so little is lifted")
        #expect(try tone.stops(baseLog2: log2(Float(0.18)) - 6, ratedStops: 0) == 0, "nothing to lift deep in the toe")
    }

    @Test func aBurnSparesThePapersWhite() throws {
        let tone = PrintTone(burn: 1, dodge: 0)
        func stops(_ scene: Float) throws -> Float { try tone.stops(baseLog2: log2(Float(0.18)) + scene, ratedStops: 0) }
        #expect(abs(try stops(4.5) + 1) < 1e-5, "full strength at the top of the sky")
        #expect(abs(try stops(7) + 0.4) < 1e-5, "some of it left past the white")
        #expect(try stops(-0.25) == 0, "nothing below the print's mid-gray")
        #expect(abs(try stops(0)) < 0.02, "mid-gray stays about where the aim put it")
    }

    /// The defect this guards: a burn that rose over a stop and three quarters flattened the tones it crossed, and doubled
    /// it printed a dark ring round the sun on a river, since a paper stop is about two scene stops through the negative.
    @Test func theStrongestBurnNeverReversesTheTonesItCrosses() throws {
        let tone = PrintTone(burn: 1.25, dodge: 0)
        var previous = try tone.stops(baseLog2: log2(Float(0.18)) - 1, ratedStops: 0)
        for step in 1...160 {
            let scene = -1 + Float(step) * 0.05
            let here = try tone.stops(baseLog2: log2(Float(0.18)) + scene, ratedStops: 0)
            #expect((previous - here) / 0.05 <= 0.41, "falls \((previous - here) / 0.05) paper stops per scene stop at \(scene)")
            previous = here
        }
    }

    /// The defects this guards: a burn brought a pale sky down off the paper's shoulder into a deep blue the scene never had,
    /// and taking colour from all it burned bleached a patch of orange lamplight on a night street to pink.
    @Test func aBurnTakesColourAsItBurnsAndADodgeTakesNone() throws {
        let gpu = try GPU()
        let renderer = try FilmRenderer(gpu: gpu, stock: ToyStock.make())
        func tinted(stops: Float, _ tint: SIMD3<Float> = SIMD3(0.9, 1, 1.25)) throws -> LinearFrame {
            let side = Self.side, texture = try gpu.makeTexture(width: side, height: side)
            let y = 0.18 * pow(2, stops)
            let light = tint * (y / (0.2627 * tint.x + 0.6780 * tint.y + 0.0593 * tint.z))
            var halves = [Float16](repeating: 1, count: side * side * 4)
            for i in stride(from: 0, to: halves.count, by: 4) {
                halves[i] = Float16(light.x); halves[i + 1] = Float16(light.y); halves[i + 2] = Float16(light.z)
            }
            halves.withUnsafeBytes {
                texture.replace(region: MTLRegionMake2D(0, 0, side, side), mipmapLevel: 0, withBytes: $0.baseAddress!, bytesPerRow: side * 8)
            }
            return LinearFrame(image: PooledTexture(unpooled: texture), decoderVersion: "test", scale: 1)
        }
        func colour(_ p: [Float16]) -> Float { abs(Float(p[2]) - Float(p[0])) / max(luminance(p), 1e-4) }
        func withColour(_ share: Float, burn: Float, dodge: Float) -> DevelopSettings {
            var settings = DevelopSettings()
            settings.tone = PrintTone(burn: burn, dodge: dodge)
            var shape = PrintTone.Shape.v2026_11_05_2
            shape.burnColour = share
            settings.tone.shapeOverride = shape
            return settings
        }
        let sky = try tinted(stops: 2.5)
        let kept = try render(gpu, renderer, sky, withColour(0, burn: 0.8, dodge: 0))
        let taken = try render(gpu, renderer, sky, withColour(0.5, burn: 0.8, dodge: 0))
        #expect(colour(taken) < 0.9 * colour(kept), "the burned sky loses colour: \(colour(taken)) against \(colour(kept))")
        let lamp = try tinted(stops: 2.5, SIMD3(2.13, 0.63, 0.21))
        expectClose(try render(gpu, renderer, lamp, withColour(0, burn: 0.8, dodge: 0)), try render(gpu, renderer, lamp, withColour(0.5, burn: 0.8, dodge: 0)),
                    tolerance: 0, "a lamp's saturated orange keeps its colour under the same burn")
        let dim = try tinted(stops: -1.5)
        expectClose(try render(gpu, renderer, dim, withColour(0, burn: 0, dodge: 0.4)), try render(gpu, renderer, dim, withColour(0.5, burn: 0, dodge: 0.4)),
                    tolerance: 0, "a dodge takes no colour")
        let tone = withColour(0.5, burn: 0.8, dodge: 0.4)
        for (i, entry) in try tone.tone.table(stock: ToyStock.make(), settings: tone).enumerated() {
            let scene = PrintToneTableInfo.firstStops + Float(i) * PrintToneTableInfo.stepStops
            let stops = try tone.tone.stops(baseLog2: log2(Float(0.18)) + scene, ratedStops: 0)
            #expect(abs(entry.w - max(-stops, 0) * 0.5) < 1e-5, "entry \(i)")
        }
    }

    @Test func theCurveFollowsTheAim() throws {
        let aimed = PrintTone(burn: 1, dodge: 0.5, referenceStops: 0.75)
        let plain = PrintTone(burn: 1, dodge: 0.5)
        let difference = abs(try aimed.stops(baseLog2: log2(Float(0.18)) + 1.75, ratedStops: 0) - plain.stops(baseLog2: log2(Float(0.18)) + 1, ratedStops: 0))
        #expect(difference < 1e-5, "the highlights are counted from the print's mid-gray")
    }

    @Test func theRenderVersionNamesAToneOnlyWhenThereIsOne() {
        var settings = DevelopSettings()
        #expect(RenderGraph.version(for: settings) == RenderGraph.version, "an older develop keeps its version")
        settings.tone = PrintTone(burn: 0.5, dodge: 0)
        #expect(RenderGraph.version(for: settings) == RenderGraph.version + "+tone-" + PrintTone.currentVersion)
        settings.tone.version = "2026-11-05-2"
        #expect(RenderGraph.version(for: settings) == RenderGraph.version + "+tone-2026-11-05-2", "a develop on the first table keeps its name")
    }

    @Test func recipesRoundTripAndRefuseWhatTheyCannotHonour() throws {
        let tone = PrintTone(burn: 0.5, dodge: 0.25, referenceStops: -0.3)
        let data = try JSONEncoder().encode(tone)
        #expect(try JSONDecoder().decode(PrintTone.self, from: data) == tone)
        let negative = Data(#"{"burn":-1,"dodge":0,"referenceStops":0,"version":"2026-11-05-2"}"#.utf8)
        #expect(throws: (any Error).self) { try JSONDecoder().decode(PrintTone.self, from: negative) }
        #expect(PrintTone.currentVersion == "2026-12-10-1"
                && PrintTone.versions == ["2026-11-05-2", "2026-11-23-1", "2026-12-05-1", "2026-12-10-1"])
        let first = Data(#"{"burn":0.5,"dodge":0.25,"referenceStops":-0.3,"version":"2026-11-05-2"}"#.utf8)
        let recorded = try JSONDecoder().decode(PrintTone.self, from: first)
        #expect(recorded.version == "2026-11-05-2" && PrintTone.supports(version: recorded.version), "a recipe on the first version keeps it")
        #expect(try JSONDecoder().decode(PrintTone.self, from: JSONEncoder().encode(recorded)) == recorded)
        #expect(try recorded.shape() == PrintTone(version: PrintTone.currentVersion).shape(), "the two versions share their curve")
        let future = PrintTone(burn: 0.5, dodge: 0, referenceStops: 0, version: "future")
        #expect(throws: PrintToneError.unsupportedVersion("future")) { try future.stops(baseLog2: 0, ratedStops: 0) }
        #expect(throws: PrintToneError.unsupportedVersion("future")) { try future.table(stock: ToyStock.make(), settings: DevelopSettings()) }
    }

    /// The negative's dye amounts for a gray `scene` stops from mid-gray at `settings`' rating, as the tone solve reads them:
    /// through the layer exposure on a layer-log stock (`Stock.sampleNegative`), which a schema 3 bake is, and by the log
    /// encoding on any other. `rated` is the rating's stops, which the layer exposure takes from `settings` itself.
    private static func negativeGray(_ stock: Stock, scene: Float, rated: Float, settings: DevelopSettings,
                                     gray: SIMD3<Float> = SIMD3(repeating: 1)) -> SIMD3<Float> {
        let encoding = stock.negative.encoding
        return stock.negativeCoordinateSpace == .layerLog
            ? stock.sampleNegative(scene: gray * (encoding.midGray * exp2(scene)), settings: settings)
            : stock.negative.sample(encoded: SIMD3(repeating: encoding.encode(encoding.midGray * exp2(scene + rated))))
    }

    /// The first version's table as it was solved until 2026-11-23, kept here so `2026-11-05-2` is held to it.
    private static func firstVersionTable(_ tone: PrintTone, stock: Stock, settings: DevelopSettings) throws -> [SIMD4<Float>] {
        let rated = settings.exposureStops(boxSpeed: stock.boxSpeed)
        let offset = settings.printOffset(for: stock)
        let units = stock.printExposureMap.uniformStop
        let encoding = stock.negative.encoding
        let luma = SIMD3<Float>(0.2627, 0.6780, 0.0593)
        let burnColour = try tone.shape().burnColour
        func printed(_ amounts: SIMD3<Float>) -> SIMD3<Float> {
            stock.print.sample(encoded: amounts.clamped(lowerBound: .zero, upperBound: SIMD3(repeating: 1)))
        }
        var values: [SIMD4<Float>] = []
        for index in 0..<PrintToneTableInfo.entries {
            let scene = PrintToneTableInfo.firstStops + Float(index) * PrintToneTableInfo.stepStops
            let stopsHere = try tone.stops(baseLog2: log2(Float(0.18)) + scene, ratedStops: rated)
            guard stopsHere != 0 else { values.append(.zero); continue }
            let colourShare = min(max(-stopsHere, 0) * burnColour, 1)
            let film = Self.negativeGray(stock, scene: scene, rated: rated, settings: settings) + offset
            let plain = stopsHere * units
            let unmoved = printed(film)
            let wanted = dot(printed(film + plain), luma)
            let base = dot(unmoved, luma)
            guard base > 1e-5, wanted > 1e-6 else { values.append(SIMD4(plain, colourShare)); continue }
            let target = unmoved * (wanted / base)
            var delta = plain
            let limit = abs(plain) + SIMD3(repeating: 0.002)
            func error(_ d: SIMD3<Float>) -> SIMD3<Float> { printed(film + d) - target }
            var best = delta, bestError = simd_length(error(delta))
            for _ in 0..<8 {
                let e = error(delta)
                let h: Float = 0.004
                func column(_ c: Int) -> SIMD3<Float> {
                    var up = delta, down = delta
                    up[c] += h; down[c] -= h
                    return (error(up) - error(down)) / (2 * h)
                }
                let jacobian = simd_float3x3(column(0), column(1), column(2))
                guard abs(jacobian.determinant) > 1e-9 else { break }
                let step = jacobian.inverse * e
                guard step.x.isFinite, step.y.isFinite, step.z.isFinite else { break }
                delta = (delta - step).clamped(lowerBound: plain - limit, upperBound: plain + limit)
                let size = simd_length(error(delta))
                if size < bestError { best = delta; bestError = size }
            }
            values.append(SIMD4(best, colourShare))
        }
        return values
    }

    /// Settings as Auto makes them and past them: ratings over and under, the lab balance of aims a stop and a half either way
    /// (its print offset in paper stops), and a print exposure.
    private static func settingsAcrossAims(_ stock: Stock) -> [DevelopSettings] {
        var all: [DevelopSettings] = []
        for rating: Float? in [nil, stock.boxSpeed * 4] {
            for lab in [SIMD3<Float>(0.05, 0, -0.05), SIMD3(-0.8, -0.75, -0.7), SIMD3(1.1, 1, 0.95)] {
                for exposure in [Float(0), 0.3] { all.append(DevelopSettings(ratedAt: rating, labBalance: lab, printExposure: exposure)) }
            }
        }
        return all
    }

    private static let tonesAcrossStrengths: [(burn: Float, dodge: Float, reference: Float)] = [(0.3, 0.1, 0), (0.6, 0.4, -0.3), (1.25, 0.5, 1.5), (1, 0, -1.5)]

    private static var everyStock: [Stock] {
        get throws { [LightCompilerBaselineTests.toyStock()] + (try LightCompilerBaselineTests.bakedStocks.map { try Stock.load(from: $0) }) }
    }

    /// A frame saved on the first version renders as it did: its table is the first solve's, to the bit, on every stock.
    @Test func theFirstVersionKeepsItsTableToTheBit() throws {
        for stock in try Self.everyStock {
            for settings in Self.settingsAcrossAims(stock) {
                for strength in Self.tonesAcrossStrengths {
                    let tone = PrintTone(burn: strength.burn, dodge: strength.dodge, referenceStops: strength.reference, version: "2026-11-05-2")
                    let table = try tone.table(stock: stock, settings: settings)
                    let first = try Self.firstVersionTable(tone, stock: stock, settings: settings)
                    #expect(table == first, "\(stock.id) \(settings.labBalance) \(settings.printExposure) \(strength)")
                    #expect(try tone.solved(stock: stock, settings: settings).heldAtWhite.allSatisfy { !$0 }, "the first version holds nothing")
                }
            }
        }
    }

    /// The second version moves only the entries where a channel of the print is at the paper's white, and there it stays
    /// within the solve's own box; every entry the solve answers is the first version's, to the bit.
    @Test func theSecondVersionMovesOnlyWhereThePrintIsAtWhite() throws {
        var held = 0, moved = 0
        for stock in try Self.everyStock {
            let white = stock.print.sample(encoded: SIMD3(repeating: 1))
            let units = stock.printExposureMap.uniformStop
            for settings in Self.settingsAcrossAims(stock) {
                let rated = settings.exposureStops(boxSpeed: stock.boxSpeed), encoding = stock.negative.encoding
                let offset = settings.printOffset(for: stock)
                for strength in Self.tonesAcrossStrengths {
                    let tone = PrintTone(burn: strength.burn, dodge: strength.dodge, referenceStops: strength.reference, version: "2026-11-23-1")
                    var firstTone = tone
                    firstTone.version = "2026-11-05-2"
                    let first = try firstTone.table(stock: stock, settings: settings)
                    let second = try tone.solved(stock: stock, settings: settings)
                    for i in first.indices {
                        guard second.heldAtWhite[i] else {
                            #expect(second.values[i] == first[i], "\(stock.id) entry \(i) is answered, so it is the first version's")
                            continue
                        }
                        held += 1
                        if second.values[i] != first[i] { moved += 1 }
                        let scene = PrintToneTableInfo.firstStops + Float(i) * PrintToneTableInfo.stepStops
                        let plain = try tone.stops(baseLog2: log2(Float(0.18)) + scene, ratedStops: rated) * units
                        let film = Self.negativeGray(stock, scene: scene, rated: rated, settings: settings) + offset
                        let print = stock.print.sample(encoded: (film + plain).clamped(lowerBound: .zero, upperBound: SIMD3(repeating: 1)))
                        #expect(simd_reduce_min(white - print) <= 0.05, "\(stock.id) entry \(i) is held with no channel near the paper's white")
                        #expect(0.2627 * print.x + 0.6780 * print.y + 0.0593 * print.z > 0.9, "\(stock.id) entry \(i) is held off the paper's white")
                        let value = SIMD3(second.values[i].x, second.values[i].y, second.values[i].z)
                        #expect(simd_reduce_max(abs(value - plain) - (abs(plain) + 0.002)) <= 1e-6, "\(stock.id) entry \(i) leaves the solve's box")
                        #expect(second.values[i].w == first[i].w, "the burn's share of colour is the curve's")
                    }
                }
            }
        }
        if !LightCompilerBaselineTests.bakedStocks.isEmpty { #expect(held > 0 && moved > 0, "the baked stocks reach white: \(held) held, \(moved) moved") }
    }

    /// Where a stock's table does not move between the versions, a frame renders the same bytes on either.
    @Test func aTableThatDoesNotMoveRendersTheSameBytesOnEitherVersion() throws {
        let gpu = try GPU()
        var unmoved: [String] = []
        for stock in try Self.everyStock {
            let renderer = try FilmRenderer(gpu: gpu, stock: stock)
            let settings = DevelopSettings(ratedAt: stock.boxSpeed, labBalance: SIMD3(0.05, 0, -0.05), grain: 1, grainSeed: 37,
                                           halation: stock.halation != nil, sharpen: true)
            let second = PrintTone(burn: 0.6, dodge: 0.3), first = PrintTone(burn: 0.6, dodge: 0.3, version: "2026-11-05-2")
            guard try first.table(stock: stock, settings: settings) == second.table(stock: stock, settings: settings) else { continue }
            unmoved.append(stock.id)
            var a = settings, b = settings
            a.tone = first
            b.tone = second
            let frame = try LightCompilerBaselineTests.frame(gpu)
            #expect(try render(gpu, renderer, frame, a, LightCompilerBaselineTests.width, LightCompilerBaselineTests.height)
                    == render(gpu, renderer, frame, b, LightCompilerBaselineTests.width, LightCompilerBaselineTests.height), "\(stock.id)")
        }
        #expect(unmoved.contains(LightCompilerBaselineTests.toyStock().id), "the toy stock never reaches white")
        if !LightCompilerBaselineTests.bakedStocks.isEmpty { #expect(unmoved.count > 1, "some baked stock's table does not move: \(unmoved)") }
    }

    /// The gray the current version holds is the one that exposes the stock's three layers alike under the capture light, at
    /// luminance 1: the scene's own, exactly, on a stock that is not layer-log, on a monochrome one and on a daylight stock
    /// under its native light, and the native light's gray on a tungsten one. No earlier version has one.
    @Test func theStocksGrayExposesItsLayersAlikeUnderEveryCaptureLight() throws {
        let scene = SIMD3<Float>(repeating: 1)
        #expect(LightCompilerBaselineTests.toyStock().toneGray(illuminantID: nil) == scene, "a stock that is not layer-log")
        // Whether the bake has a gray that is not the scene's, read from its manifests and not from `toneGray`: a colour stock
        // whose native gray is another, or one that offers a capture light beside its native one. A bake of daylight stocks under
        // their native light alone has none, and is right to find none.
        var others = 0, expected = false
        for stock in try Self.everyStock {
            if stock.negativeCoordinateSpace == .layerLog, stock.monochrome == nil,
               Self.ownGray(stock) != scene || Self.captureLights(stock).count > 1 { expected = true }
            for light in Self.captureLights(stock) {
                let gray = stock.toneGray(illuminantID: light), name = "\(stock.id) under \(light ?? "its native light")"
                var settings = DevelopSettings()
                settings.captureIlluminantID = light
                for version in PrintTone.versions.dropLast() {
                    #expect(PrintTone(burn: 0.6, dodge: 0.3, version: version).stockGray(stock: stock, settings: settings) == nil, "\(name) on \(version)")
                }
                let held = PrintTone(burn: 0.6, dodge: 0.3).stockGray(stock: stock, settings: settings)
                #expect(held == (gray == scene ? nil : gray), "\(name)")
                guard stock.negativeCoordinateSpace == .layerLog, stock.monochrome == nil else {
                    #expect(gray == scene, "\(name) is not a layer-log colour stock")
                    continue
                }
                #expect(abs(simd_dot(gray, Rec2020.luma) - 1) < 1e-5, "\(name): luminance \(simd_dot(gray, Rec2020.luma))")
                let exposed = LayerExposureParameters(stock: stock, illuminantID: light).exposure(compressed: gray * 0.18, gain: 1)
                #expect((exposed.max() - exposed.min()) / exposed.max() < 1e-3, "\(name): the layers take \(exposed)")
                if light == nil {
                    let native = Self.ownGray(stock)
                    #expect(simd_reduce_max(abs(gray - native / simd_dot(native, Rec2020.luma))) < 1e-5, "\(name): \(gray) against \(native)")
                    #expect((gray == scene) == (native == scene), "\(name): the scene's gray is the scene's exactly")
                }
                if gray != scene { others += 1 }
            }
        }
        #expect((others > 0) == expected, "\(others) grays that are not the scene's, where the manifests \(expected ? "have" : "have none of") them")
    }

    /// A frame saved on 2026-12-05-1 keeps its table on every stock, and the current version solves that table again wherever
    /// the stock's gray is the scene's, to the bit, so those frames render as they did; where it is not, the table moves.
    @Test func theCurrentVersionMovesOnlyWhereTheStocksGrayIsNotTheScenes() throws {
        var moved = 0, same = 0
        for stock in try Self.everyStock {
            for light in Self.captureLights(stock) {
                var hasGray = false, movedUnrated = 0, movedRated = 0
                for var settings in Self.settingsAcrossAims(stock) {
                    settings.captureIlluminantID = light
                    let tone = PrintTone(burn: 0.6, dodge: 0.3, referenceStops: -0.3)
                    var previous = tone
                    previous.version = "2026-12-05-1"
                    let table = try tone.table(stock: stock, settings: settings), before = try previous.table(stock: stock, settings: settings)
                    if tone.stockGray(stock: stock, settings: settings) == nil {
                        #expect(table == before, "\(stock.id) under \(light ?? "its native light"), \(settings.labBalance) \(settings.printExposure)")
                        same += 1
                    } else {
                        hasGray = true
                        if table != before {
                            if settings.ratedAt == nil { movedUnrated += 1 } else { movedRated += 1 }
                        }
                    }
                }
                // Under every light, not on one stock alone: a table left as it was would hold the scene's gray. At one aim the
                // two solves can agree, where both come to the same answer whatever the gray, so no one aim is asked for. But the
                // rating has a path of its own through the solve, so the table has to move at box speed and at four times it:
                // a solve that forgot the gray once a rating is set would pass on the unrated aims alone. Measured 2026-12-10:
                // all twelve aims move under each of the bake's 62 stocks and lights of another gray.
                if hasGray {
                    let name = "\(stock.id) under \(light ?? "its native light")"
                    #expect(movedUnrated > 0, "\(name): the table follows the stock's gray at box speed")
                    #expect(movedRated > 0, "\(name): the table follows the stock's gray rated at \(stock.boxSpeed * 4)")
                    moved += 1
                }
            }
        }
        #expect(same > 0, "the toy stock's gray is the scene's")
        if LightCompilerBaselineTests.bakedStocks.contains(where: { $0.lastPathComponent == "cinestill-800t" }) {
            #expect(moved > 0, "a tungsten stock's table follows its gray")
        }
    }

    /// Under a capture light that is not the stock's native one, the gray that keeps its colour is that light's
    /// (`Stock.toneGray`): daylight through an 85B on a tungsten stock, tungsten light on a daylight one. Every entry of the
    /// table holds it, and a burned white of it stays its colour in the render.
    @Test func theStocksGrayKeepsItsColourUnderEveryCaptureLight() throws {
        let gpu = try GPU()
        for url in LightCompilerBaselineTests.bakedStocks {
            let stock = try Stock.load(from: url)
            let renderer = try FilmRenderer(gpu: gpu, stock: stock)
            for light in Self.captureLights(stock) where light != nil {
                let gray = stock.toneGray(illuminantID: light), name = "\(stock.id) under \(light ?? "")"
                var settings = DevelopSettings(labBalance: SIMD3(0.05, 0, -0.05))
                settings.captureIlluminantID = light
                let table = try PrintTone(burn: 1, dodge: 0.5).table(stock: stock, settings: settings)
                let offset = settings.printOffset(for: stock), encoding = stock.negative.encoding
                func share(_ rgb: SIMD3<Float>) -> SIMD3<Float> { rgb / max(simd_dot(rgb, Rec2020.luma), 1e-4) }
                func printed(_ a: SIMD3<Float>) -> SIMD3<Float> { stock.print.sample(encoded: a.clamped(lowerBound: .zero, upperBound: SIMD3(repeating: 1))) }
                var worstHeld: Float = 0
                for i in table.indices {
                    let scene = PrintToneTableInfo.firstStops + Float(i) * PrintToneTableInfo.stepStops
                    guard scene > -encoding.stopsBelowMidGray, scene < encoding.stopsAboveMidGray else { continue }
                    let film = Self.negativeGray(stock, scene: scene, rated: 0, settings: settings, gray: gray) + offset
                    let unmoved = printed(film)
                    guard simd_dot(unmoved, Rec2020.luma) > 0.01 else { continue }
                    worstHeld = max(worstHeld, simd_reduce_max(abs(share(printed(film + SIMD3(table[i].x, table[i].y, table[i].z))) - share(unmoved))))
                }
                #expect(worstHeld < 0.06, "\(name): a gray's colour moves \(worstHeld) in the table")

                var lit = DevelopSettings()
                lit.captureIlluminantID = light
                let source = try flat(gpu, stops: 2.5, gray: gray)
                let plain = try render(gpu, renderer, source, lit)
                lit.tone = PrintTone(burn: 0.6, dodge: 0)
                let held = try render(gpu, renderer, source, lit)
                let tilt = max(abs(Float(held[0]) / max(luminance(held), 1e-4) - Float(plain[0]) / max(luminance(plain), 1e-4)),
                               abs(Float(held[2]) / max(luminance(held), 1e-4) - Float(plain[2]) / max(luminance(plain), 1e-4)))
                #expect(tilt < 0.02, "\(name): a burned white of that light moved \(tilt)")
                #expect(luminance(held) < luminance(plain), "\(name) still darkens")
            }
        }
    }

    /// A burn takes pale light's colour and not its exposure (`PrintTone.takingColour`, which `print_tone_colour` mirrors): the
    /// light keeps its luminance whatever share it gives, against the scene's gray and against a stock's own, where the colour
    /// goes toward that gray. Light of that gray is left as it is, and so is light whose brightest channel is its luminance
    /// above its darkest, as a share of that gray. Checked on the step itself, apart from how the CPU and the render agree.
    @Test func aBurnTakesPaleLightsColourAndKeepsItsLuminance() throws {
        func luminance(_ light: SIMD3<Float>) -> Float { simd_dot(light, Rec2020.luma) }
        func range(_ light: SIMD3<Float>) -> Float { light.max() - light.min() }
        // The scene's gray and the kinds of gray the bake has beside it, written out so the step is checked without a stock: a
        // tungsten stock's under its native light, under daylight through an 85B, and a daylight stock's under tungsten light.
        // All the step needs of a gray is luminance 1, which `theStocksGrayExposesItsLayersAlikeUnderEveryCaptureLight` holds
        // for every stock and light.
        var grays: [SIMD3<Float>?] = [nil]
        for gray in [SIMD3<Float>(1.2903513, 0.9227914, 0.4699929), SIMD3(0.907, 1.013, 1.269), SIMD3(0.986, 0.992, 1.149)] {
            grays.append(gray / luminance(gray))
        }
        let pale = [SIMD3<Float>(1.1, 1, 0.95), SIMD3(0.95, 1, 1.1), SIMD3(1.2, 1, 0.85), SIMD3(0.9, 1.1, 0.9)]
        let between = [SIMD3<Float>(1.45, 1, 0.75)], coloured = [SIMD3<Float>(2.2, 1, 0.4), SIMD3(0.3, 1, 2.5)]
        var worst: Float = 0
        for gray in grays {
            let neutral = gray ?? SIMD3(repeating: 1), name = "against \(gray.map { "\($0)" } ?? "the scene's gray")"
            for level in [Float(0.02), 0.18, 1.4, 6] {
                for share in [Float(0.25), 0.6, 1] {
                    for tint in pale + between + coloured + [SIMD3(repeating: 1)] {
                        let light = neutral * tint * level
                        let left = PrintTone.takingColour(from: light, share: share, gray: gray)
                        let moved = abs(luminance(left) / luminance(light) - 1)
                        worst = max(worst, moved)
                        #expect(moved < 2e-6, "\(name), tint \(tint) at \(level), share \(share): luminance \(luminance(light)) became \(luminance(left))")
                        if coloured.contains(tint) {
                            #expect(left == light, "\(name): coloured light \(tint) keeps its colour")
                        } else if tint == SIMD3(repeating: 1) {
                            #expect(simd_reduce_max(abs(left - light)) <= 2e-6 * level, "\(name): the gray itself, \(light), became \(left)")
                        } else {
                            // Nearer the gray, as a share of it, by the share it gave: all the way for pale light that gives it all,
                            // and by less for light half its luminance and more from channel to channel.
                            let before = range(light / neutral), after = range(left / neutral)
                            #expect(after < before, "\(name), tint \(tint), share \(share): \(before) apart became \(after)")
                            if pale.contains(tint) {
                                #expect(abs(after - (1 - share) * before) < 1e-5 * level, "\(name), tint \(tint), share \(share): \(before) apart became \(after)")
                            } else {
                                #expect(after > (1 - share) * before + 1e-3 * level, "\(name), tint \(tint), share \(share): \(before) apart became \(after)")
                            }
                        }
                    }
                }
                // No share to give: the light as it is, to the bit.
                let light = neutral * SIMD3<Float>(1.1, 1, 0.95) * level
                #expect(PrintTone.takingColour(from: light, share: 0, gray: gray) == light, "\(name) at \(level)")
            }
        }
        print("TONEKEEP a burn's share of colour moves the light's luminance by \(worst) of itself at the most, over \(grays.count) grays")
    }

    /// The CPU's reading of a print (`PrintPatchResponse`, which Auto's sequence and detail measures predict with) is the
    /// render's under the tone step on every baked stock: a dodged and a burned flat field of the stock's gray, and of a pale
    /// colour against it, whose colour the burn takes toward that gray on both paths (`print_tone_colour`).
    /// With matching half-float storage, allow two half-float steps near white on every stock, including Neutral.
    /// Taking colour toward the scene's gray instead misses by 0.023 to 0.037 on the tungsten stocks' burned fields.
    @Test func theCPUResponseIsTheRendersUnderTheToneStepOnEveryBakedStock() throws {
        let gpu = try GPU()
        var worst: Float = 0
        for url in LightCompilerBaselineTests.bakedStocks {
            let stock = try Stock.load(from: url)
            let renderer = try FilmRenderer(gpu: gpu, stock: stock)
            let gray = stock.toneGray(illuminantID: nil)
            var settings = DevelopSettings()
            settings.tone = PrintTone(burn: 0.8, dodge: 0.4)
            let response = try PrintPatchResponse(stock: stock, settings: settings)
            for tint in [SIMD3<Float>(repeating: 1), SIMD3(1.12, 1, 0.82)] {
                for stops in [Float(-2.5), 2.5] {
                    let out = try render(gpu, renderer, try flat(gpu, stops: stops, gray: gray * tint), settings)
                    // The pixel as the frame's half floats hold it, and its own level for the base, which a flat field's is.
                    let light = gray * tint * (0.18 * exp2(stops))
                    let pixel = SIMD3(Float(Float16(light.x)), Float(Float16(light.y)), Float(Float16(light.z)))
                    let predicted = response.sample(pixel, baseStops: log2(simd_dot(pixel, Rec2020.luma) / 0.18)).rgb
                    let apart = simd_reduce_max(abs(predicted - SIMD3(Float(out[0]), Float(out[1]), Float(out[2]))))
                    worst = max(worst, apart)
                    #expect(apart <= 1.0 / 1024, "\(stock.id) tint \(tint) at \(stops) stops: CPU \(predicted), render \(out[0]) \(out[1]) \(out[2])")
                }
            }
        }
        print("TONECPU the CPU response and the render under the tone step: \(worst) apart at the most")
    }

    @Test func silverPatchPredictionFollowsMetalWithFractionalRatingAndFilters() throws {
        let gpu = try GPU()
        for film in MonochromeFilm.stocks {
            let papers: [String?] = [nil] + BWPaper.allCases.map(\.rawValue)
            for paper in papers {
                let stock = try film.resolved(processID: nil, printMediumID: paper)
                let renderer = try FilmRenderer(gpu: gpu, stock: stock)
                var settings = DevelopSettings(ratedAt: 284, printExposure: -0.25,
                                               tone: PrintTone(burn: 1.2, dodge: 0.5, referenceStops: -0.3),
                                               monochromeFilter: .orange)
                settings.printMediumID = paper
                let response = try PrintPatchResponse(stock: film, settings: settings)
                for stops: Float in [-3.2, -0.25, 0.75, 2.8] {
                    let tint = SIMD3<Float>(1.13, 0.98, 0.91)
                    let field = try flat(gpu, stops: stops, gray: tint)
                    let output = try render(gpu, renderer, field, settings)
                    let input = LUT3D.half(tint * (0.18 * exp2(stops)))
                    let base = log2(simd_dot(input, Rec2020.luma) / 0.18)
                    let patch = response.sample(input, baseStops: base)
                    let actual = SIMD3(Float(output[0]), Float(output[1]), Float(output[2]))
                    #expect(simd_abs(actual - patch.rgb).max() <= 1.0 / 1024)
                }
            }
        }
    }

    @Test func indoorCoolingLabBalanceDoesNotInjectWarmthIntoToneTable() throws {
        guard let portraURL = LightCompilerBaselineTests.bakedStocks.first(where: { $0.lastPathComponent == "kodak-portra-400" }) else { return }
        let stock = try Stock.load(from: portraURL)
        // An entry reads back as paper stops through the stock's own map (`PrintExposureMap`).
        func stops(_ entry: SIMD4<Float>) -> SIMD3<Float> { stock.printExposureMap.stops(offset: SIMD3(entry.x, entry.y, entry.z)) }
        let indoor = DevelopSettings(labBalance: SIMD3(-0.4234, 0.1052, 0.9378))
        let current = try PrintTone(burn: 0.8, dodge: 0.2, referenceStops: -0.5).table(stock: stock, settings: indoor)
        let previous = try PrintTone(burn: 0.8, dodge: 0.2, referenceStops: -0.5, version: "2026-11-23-1").table(stock: stock, settings: indoor)
        let indexAtHighlight = Int(((1.5 - PrintToneTableInfo.firstStops) / PrintToneTableInfo.stepStops).rounded())
        let indexAtShadow = Int(((-2.5 - PrintToneTableInfo.firstStops) / PrintToneTableInfo.stepStops).rounded())
        let curHi = stops(current[indexAtHighlight])
        let prevHi = stops(previous[indexAtHighlight])
        let curLo = stops(current[indexAtShadow])
        let prevLo = stops(previous[indexAtShadow])
        #expect(prevHi.x - prevHi.z > 0.3, "2026-11-23-1 injected strong orange shift on indoor highlights")
        #expect(abs(curHi.x - curHi.z) < 0.12, "2026-12-05-1 keeps indoor burned highlights neutral: \(curHi)")
        #expect(abs(curLo.x - curLo.z) < 0.08, "2026-12-05-1 keeps indoor dodged shadows neutral: \(curLo) vs \(prevLo)")

        // Deep 2000 K indoor cooling (spread > 0.6 paper stops) tapers fully to the achromatic exposure axis.
        let deepIndoor = DevelopSettings(labBalance: SIMD3(-0.63, 0.40, 1.61))
        let deepCurrent = try PrintTone(burn: 0.9, dodge: 0.3, referenceStops: -0.6).table(stock: stock, settings: deepIndoor)
        let deepHi = stops(deepCurrent[indexAtHighlight])
        #expect(abs(deepHi.x - deepHi.z) < 0.12, "2026-12-05-1 keeps deep candlelit burned highlights neutral: \(deepHi)")
    }

    private func render(_ gpu: GPU, _ renderer: FilmRenderer, _ frame: LinearFrame, _ settings: DevelopSettings, _ width: Int, _ height: Int) throws -> [UInt8] {
        let texture = try renderer.render(frame, settings: settings).image.texture
        var bytes = [UInt8](repeating: 0, count: width * height * 8)
        bytes.withUnsafeMutableBytes { texture.getBytes($0.baseAddress!, bytesPerRow: width * 8, from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0) }
        return bytes
    }
}
