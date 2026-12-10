import ArgentCore
import CoreGraphics
import Foundation
import simd
import Testing
@testable import ArgentRoll

/// A stock with identity LUTs: the Negative LUT returns its log-encoded input as dye amounts.
private func identityStock(boxSpeed: Float = 400) throws -> Stock {
    Stock(id: "toy", displayName: "Toy", status: "synthetic", boxSpeed: boxSpeed, densityRange: 2.5,
          exposurePerUnit: SIMD3(0.8, 0.85, 0.8), negative: LUT3D.identity(size: 9), print: LUT3D.identity(size: 9))
}

@Suite struct RollControlsTests {
    @Test func ratedAtPositionsAndSpeeds() {
        #expect(RollControls.RatedAt.allCases == [.boxSpeed, .oneStopOver, .oneStopUnder, .twoStopsUnder])
        #expect(RollControls.RatedAt.boxSpeed.iso(boxSpeed: 400) == 400)
        #expect(RollControls.RatedAt.oneStopOver.iso(boxSpeed: 400) == 200)
        #expect(RollControls.RatedAt.oneStopUnder.iso(boxSpeed: 400) == 800)
        #expect(RollControls.RatedAt.twoStopsUnder.iso(boxSpeed: 160) == 640)
        #expect(RollControls().ratedAt == .boxSpeed && RollControls().labBalance == .auto)
    }

    @Test func boxSpeedAndNeutralLeaveTheFilmAlone() throws {
        let stock = try identityStock()
        for balance in [RollControls.LabBalance.auto, .neutral] {
            let settings = RollControls(ratedAt: .boxSpeed, labBalance: balance).settings(for: stock)
            #expect(settings == DevelopSettings())
        }
    }

    @Test func warmAndCoolAreMirrorImages() throws {
        let stock = try identityStock()
        let warm = RollControls(labBalance: .warm).settings(for: stock).labBalance
        let cool = RollControls(labBalance: .cool).settings(for: stock).labBalance
        #expect(warm.x > 0 && warm.z < 0 && warm.y == 0)
        #expect(warm == -cool)
    }

    /// The compensation's print offset cancels the extra dye a rated-at shift puts on a
    /// metered mid-gray, exactly, for the identity stock.
    @Test func ratingOffBoxSpeedPrintsMidGrayBackToItsDensity() throws {
        let stock = try identityStock()
        let encoding = stock.negative.encoding
        for position in RollControls.RatedAt.allCases where position != .boxSpeed {
            let settings = RollControls(ratedAt: position).settings(for: stock)
            #expect(settings.exposureStops(boxSpeed: stock.boxSpeed) == Float(position.stops))
            let shift = encoding.encode(encoding.midGray * exp2(Float(position.stops))) - encoding.encode(encoding.midGray)
            let offset = settings.printOffset(for: stock)
            for channel in 0..<3 {
                #expect(abs(offset[channel] + shift) < 1e-5, "\(position) channel \(channel)")
            }
        }
    }

    @Test func aFrameOverridesEachControlOnItsOwn() {
        var roll = RollControls()
        var own = FrameControls()
        own.setLabBalance(.warm, roll: roll)
        #expect(own == FrameControls(labBalance: .warm))
        #expect(own.applied(to: roll) == RollControls(ratedAt: .boxSpeed, labBalance: .warm))
        // The roll's Rated at still reaches a frame that has only its own Lab balance.
        roll.ratedAt = .oneStopUnder
        #expect(own.applied(to: roll) == RollControls(ratedAt: .oneStopUnder, labBalance: .warm))
        own.setRatedAt(.twoStopsUnder, roll: roll)
        roll.ratedAt = .boxSpeed
        #expect(own.applied(to: roll) == RollControls(ratedAt: .twoStopsUnder, labBalance: .warm))
    }

    @Test func choosingTheRollsValueFollowsTheRollAgain() {
        let roll = RollControls(ratedAt: .oneStopOver, labBalance: .neutral)
        var own = FrameControls(ratedAt: .twoStopsUnder, labBalance: .cool)
        own.setRatedAt(.oneStopOver, roll: roll)
        #expect(own.ratedAt == nil && own.labBalance == .cool)
        own.setLabBalance(nil, roll: roll)
        #expect(own.isEmpty)
        #expect(own.applied(to: roll) == roll)
    }

    @Test func legacySceneMatchingLabBalancesDecodeToAuto() throws {
        #expect(RollControls.LabBalance.allCases == [.auto, .neutral, .warm, .cool])
        for legacy in ["auto", "autoSceneColor", "autoCommonPrint", "autoMaterialPrint"] {
            let decoded = try JSONDecoder().decode(RollControls.LabBalance.self, from: Data("\"\(legacy)\"".utf8))
            #expect(decoded == .auto)
        }
        #expect(throws: DecodingError.self) {
            _ = try JSONDecoder().decode(RollControls.LabBalance.self, from: Data("\"unknown\"".utf8))
        }
    }

    @Test func anOverrideStaysWhenTheRollComesToTheSameValue() {
        var roll = RollControls()
        var own = FrameControls()
        own.setRatedAt(.oneStopUnder, roll: roll)
        roll.ratedAt = .oneStopUnder
        #expect(own.ratedAt == .oneStopUnder)
        roll.ratedAt = .boxSpeed
        #expect(own.applied(to: roll).ratedAt == .oneStopUnder)
    }

    static let bakedStock: URL? = {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let folder = root.appendingPathComponent("build/stocks/kodak-portra-400")
        return FileManager.default.fileExists(atPath: folder.appendingPathComponent("stock.json").path) ? folder : nil
    }()

    /// Runs where scripts/build-app.sh has baked the stocks: the library shows the films' names
    /// in the spec's order, and each film's full name in the stock's descriptive line.
    @Test(.enabled(if: RollControlsTests.bakedStock != nil))
    func theBakedLibraryShowsTheFilmsNamesAndEachFilmInFullInItsLine() throws {
        let stocks = StockLibrary.load(from: try #require(Self.bakedStock).deletingLastPathComponent()).stocks
        #expect(stocks.map(\.id) == StockLibrary.order)
        #expect(stocks.map(\.displayName) == [
            "Neutral",
            "Portra 160", "Portra Natural", "Portra 400", "Portra 800",
            "Ektar 100", "Gold 200", "ColorPlus 200", "UltraMax 400",
            "Pro 400H", "C200", "Superia 400", "Tungsten 500", "Cinema 500", "Tungsten 800",
        ])
        let neutral = try #require(stocks.first { $0.id == "argent-neutral" })
        #expect(neutral.status == "digital" && neutral.afterLine == nil)
        #expect(neutral.grain == nil && neutral.halation == nil)
        let films = [
            "Kodak Portra 160", "Kodak Portra 400", "Kodak Portra 800", "Kodak Ektar 100", "Kodak Gold 200",
            "Kodak UltraMax 400", "Fujifilm Fujicolor Pro 400H", "Fujifilm Fujicolor C200", "Fujifilm Fujicolor Superia X-TRA 400",
            "Kodak VISION3 500T",
        ]
        #expect(stocks.filter { $0.status == "datasheet" && $0.modelledPrint == nil }.map(\.afterLine) == films.map {
            "After \($0): Argent's model of the film, built from its published datasheet."
        })
        #expect(stocks.filter { $0.status == "approximation" }.compactMap(\.afterLine) == ["Kodak Portra 160", "Kodak ColorPlus 200", "CineStill 800T"].map {
            "After \($0): Argent's approximation, using proxy data and not fitted to scans."
        })
        let vision = try #require(stocks.first { $0.id == "kodak-vision3-500t" }?.halation)
        let cine = try #require(stocks.first { $0.id == "cinestill-800t" }?.halation)
        #expect(cine.strength > 5 * vision.strength)
        #expect(cine.radiusMicrometres > vision.radiusMicrometres)
        #expect(cine.greenShare < vision.greenShare)
        // A scene-log negative is addressed 8 stops each side of mid-gray. A layer-log one, which a schema 3 bake of a film is,
        // is addressed through its layer exposure, 12 stops below and 11 above (`negative.exposureEncoding`).
        #expect(stocks.allSatisfy {
            $0.negative.encoding == ($0.negativeCoordinateSpace == .layerLog
                ? LogEncoding(stopsBelowMidGray: 12, stopsAboveMidGray: 11) : LogEncoding(stopsAboveMidGray: 8))
        })
    }

    @Test(.enabled(if: RollControlsTests.bakedStock != nil))
    func cinema500PrintsTheSameNegativeThroughItsOwnLook() throws {
        let stocks = StockLibrary.load(from: try #require(Self.bakedStock).deletingLastPathComponent()).stocks
        let tungsten = try #require(stocks.first { $0.id == "kodak-vision3-500t" })
        let cinema = try #require(stocks.first { $0.id == "kodak-vision3-500t-cinema" })
        #expect(tungsten.modelledPrint == nil)
        #expect(cinema.afterLine == "After Kodak VISION3 500T on Kodak VISION Color Print Film 2383: Argent's projection model, based on published data.")
        #expect(cinema.boxSpeed == tungsten.boxSpeed)
        #expect(cinema.halation == tungsten.halation)
        // Mid-gray's dye amounts as each stock's own negative gives them (`Stock.negativeAmounts`, through the layer exposure on a
        // layer-log stock, which a schema 3 bake is). Such a stock's mid-gray is a gray of its native light, which exposes its
        // three layers alike (`exposureTransform.nativeReferenceGray`): 3200 K for these two, to which the scene's own gray is
        // daylight, and prints blue (green 0.209 on paper, 2026-12-10).
        let gray = 0.18 * (tungsten.exposureTransform?.nativeReferenceGray ?? SIMD3(repeating: 1))
        let amounts = tungsten.negativeAmounts(exposed: gray, filter: .none)
        #expect(cinema.negativeAmounts(exposed: gray, filter: .none) == amounts)
        let paperGray = tungsten.print.sample(encoded: amounts)
        let projectedGray = cinema.print.sample(encoded: amounts)
        #expect(abs(paperGray.y - 0.18) < 0.002)
        #expect(abs(projectedGray.y - 0.115) < 0.005)
    }

    /// Runs where scripts/build-app.sh has baked the stocks. Through Portra 400 a metered gray
    /// prints the same at every rating once the lab prints it back. One stop over prints
    /// almost as box speed does, the latitude the spec asks of Portra; two stops under lifts
    /// the blacks by about a stop, the milky shadows of a thin negative printed to normal
    /// density (measured: 0.0046 at box speed, 0.0097 two under, four stops below gray).
    @Test(.enabled(if: RollControlsTests.bakedStock != nil))
    func onPortraTheRatingChangesTheCurveNotTheGray() throws {
        let stock = try Stock.load(from: try #require(Self.bakedStock))
        func printed(_ linear: Float, _ settings: DevelopSettings) -> SIMD3<Float> {
            let exposed = linear * exp2(settings.exposureStops(boxSpeed: stock.boxSpeed))
            let dyes = stock.negativeAmounts(exposed: SIMD3(repeating: exposed), filter: settings.monochromeFilter,
                                             illuminantID: settings.captureIlluminantID)
            let offset = settings.printOffset(for: stock)
            return stock.print.sample(encoded: (dyes + offset).clamped(lowerBound: .zero, upperBound: SIMD3(repeating: 1)))
        }
        let box = RollControls().settings(for: stock)
        for position in RollControls.RatedAt.allCases {
            let settings = RollControls(ratedAt: position).settings(for: stock)
            let gray = printed(0.18, settings), reference = printed(0.18, box)
            #expect(abs(log2(gray.y / reference.y)) < 0.02, "\(position): \(gray) against \(reference)")
            #expect(abs(gray.x - gray.z) / gray.y < 0.02, "\(position) stays neutral: \(gray)")
        }
        let over = RollControls(ratedAt: .oneStopOver).settings(for: stock)
        let under = RollControls(ratedAt: .twoStopsUnder).settings(for: stock)
        // Four stops under gray the Portras' softer print since 2026-10-08 (a tone stage from US5300381 FIG. 2,
        // docs/research/film-sim/print.md) keeps more of the extra stop's shadow density: 0.14 stops there
        // (measured), within 0.1 everywhere else.
        for stops in [-4, -2, -1, 1, 2, 3] {
            let linear = 0.18 * exp2(Float(stops))
            #expect(abs(log2(printed(linear, over).y / printed(linear, box).y)) < (stops == -4 ? 0.2 : 0.1), "one stop over at \(stops)")
        }
        let warm = printed(0.18, RollControls(labBalance: .warm).settings(for: stock))
        let cool = printed(0.18, RollControls(labBalance: .cool).settings(for: stock))
        let warmth = log2(warm.x / warm.z) - log2(cool.x / cool.z)
        print(String(format: "MEASURE Portra 400 mid-gray, Warm against Cool: %.2f stops of red against blue on the print", warmth))
        #expect(warmth > 0.1)
        let blackLift = log2(printed(0.18 / 16, under).y / printed(0.18 / 16, box).y)
        print(String(format: "MEASURE Portra 400 two stops under lifts the black four stops below gray by %.2f stops", blackLift))
        #expect(blackLift > 0.7)
    }
}

@Suite struct AutoPrintTests {
    private func stock() throws -> Stock {
        let directory = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: directory) }
        try writeToyStock(id: "kodak-portra-400", in: directory)
        return try #require(StockLibrary.load(from: directory).stocks.first)
    }

    /// Auto's aim prints as a metered gray would, on top of the rating.
    @Test func printsTheLevelAsAGrayOnTopOfTheRating() throws {
        let stock = try stock()
        let analysis = ExposureAnalysis(meanStops: 0.7, validWeight: 1)
        let settings = RollControls(ratedAt: .oneStopOver).settings(for: stock, analysis: analysis)
        let expected = RollControls.grayCompensation(stock, exposureStops: SIMD3(repeating: 1 + AutoPrint.levelStops(analysis)))
        #expect(simd_distance(settings.labBalance, expected) < 1e-5)
        // Before it is measured a frame prints as the rating alone puts it.
        #expect(RollControls().settings(for: stock, analysis: nil) == RollControls().settings(for: stock))
    }
}

@Suite struct AutoBalanceTests {
    @Test func castsSplitIntoTwoAxesAndBack() {
        let cast = AutoBalance.cast(redBlue: 0.8, greenMagenta: -0.2)
        #expect(abs(cast.sum()) < 1e-6)
        let (redBlue, greenMagenta) = AutoBalance.axes(cast)
        #expect(abs(redBlue - 0.8) < 1e-6 && abs(greenMagenta + 0.2) < 1e-6)
        // 130 mired is 1.24 stops of red against blue through the D55 pin.
        #expect(abs(AutoBalance.mired(AutoBalance.cast(redBlue: 1.24, greenMagenta: 0)) - 130) < 0.01)
        // The estimate's level does not count, only its colour.
        let analysis = ExposureAnalysis(meanStops: 0, validWeight: 1, grayEstimate: [1.4, 1, 0.6])
        #expect(abs(AutoBalance.axes(AutoBalance.cast(analysis)).redBlue - 0.8) < 1e-6)
        #expect(AutoBalance.cast(nil) == .zero)
    }

    /// The lab takes out 0.7 of a cast, at most 60 mired of red against blue and half that of
    /// green against magenta.
    @Test func correctsSevenTenthsWithinTheBounds() {
        let small = AutoBalance.axes(AutoBalance.correction(for: AutoBalance.cast(redBlue: 0.2, greenMagenta: 0.1)))
        #expect(abs(small.redBlue - 0.14) < 1e-5 && abs(small.greenMagenta - 0.07) < 1e-5)
        // A 3200 K scene on daylight film: 130 mired, of which the lab takes out 60.
        let tungsten = AutoBalance.correction(for: AutoBalance.cast(redBlue: 1.24, greenMagenta: -1))
        #expect(abs(AutoBalance.mired(tungsten) - 60) < 0.01)
        #expect(abs(AutoBalance.axes(tungsten).greenMagenta + AutoBalance.greenMagentaLimit) < 1e-5)
    }

    /// Through Portra 400 a gray under tungsten prints with less of its cast on Auto, the
    /// same on Neutral, and Warm and Cool step from Auto.
    @Test(.enabled(if: RollControlsTests.bakedStock != nil))
    func autoTrimsACastOnPortraAndTheOtherPositionsIgnoreIt() throws {
        let stock = try Stock.load(from: try #require(RollControlsTests.bakedStock))
        let cast = AutoBalance.cast(redBlue: 1.24, greenMagenta: 0)
        func printed(_ settings: DevelopSettings) -> SIMD3<Float> {
            let exposed = GamutCompression.compress(SIMD3<Float>(repeating: 0.18) * SIMD3(exp2(cast.x), exp2(cast.y), exp2(cast.z)))
            let dyes = stock.negativeAmounts(exposed: exposed, filter: settings.monochromeFilter, illuminantID: settings.captureIlluminantID)
            let offset = settings.printOffset(for: stock)
            return stock.print.sample(encoded: (dyes + offset).clamped(lowerBound: .zero, upperBound: SIMD3(repeating: 1)))
        }
        func warmth(_ p: SIMD3<Float>) -> Float { log2(p.x / p.z) }
        let aim = PrintAim(cast: cast)
        let auto = printed(RollControls(labBalance: .auto).settings(for: stock, aim: aim))
        let neutral = printed(RollControls(labBalance: .neutral).settings(for: stock, aim: aim))
        let untouched = printed(RollControls(labBalance: .neutral).settings(for: stock))
        print(String(format: "MEASURE Portra 400, a 3200 K gray: %.2f stops red against blue on Neutral, %.2f on Auto", warmth(neutral), warmth(auto)))
        #expect(warmth(neutral) == warmth(untouched))
        #expect(warmth(auto) < warmth(neutral) * 0.75 && warmth(auto) > 0)
        let warm = printed(RollControls(labBalance: .warm).settings(for: stock, aim: aim))
        let cool = printed(RollControls(labBalance: .cool).settings(for: stock, aim: aim))
        #expect(warmth(warm) > warmth(auto) && warmth(auto) > warmth(cool))
        #expect(warmth(cool) < warmth(neutral))
    }

    @Test func planckianClampingPreservesBlackbodyHueAndCleansFluorescentTint() {
        // Pure 2700 K blackbody cast (rb +2.123, gm +0.373) clamped at 60 mired (indoor = 0)
        // scales green proportionally with rb rather than over-stripping green into orange-red.
        let bulb2700 = AutoBalance.cast(redBlue: 2.123, greenMagenta: 0.373)
        let outdoorCap = AutoBalance.axes(AutoBalance.correction(for: bulb2700, indoor: 0))
        let expectedRatio = outdoorCap.redBlue / 2.123
        #expect(abs(outdoorCap.greenMagenta - expectedRatio * 0.373) < 1e-4)

        // Indoor corroboration removes ~82% of the 2700 K cast while keeping Planckian alignment.
        let indoorFix = AutoBalance.axes(AutoBalance.correction(for: bulb2700, indoor: 1))
        #expect(abs(indoorFix.redBlue - 0.82 * 2.123) < 1e-3)
        #expect(abs(indoorFix.greenMagenta - 0.82 * 0.373) < 1e-3)

        // Off-locus fluorescent green above the Planckian locus is still cleaned independently.
        let fluorescent = AutoBalance.cast(redBlue: 1.5, greenMagenta: 0.55)
        let fluorFix = AutoBalance.axes(AutoBalance.correction(for: fluorescent, indoor: 0))
        let locus = GrayGamut.locusGreenMagenta(redBlue: 1.5)
        let expectedGM = (fluorFix.redBlue / 1.5) * locus + 0.7 * (0.55 - locus)
        #expect(abs(fluorFix.greenMagenta - expectedGM) < 1e-4)
    }

    @Test func indoorWeightSeparatesIndoorTungstenFromSunlitWarmSubjects() {
        let warmCast = AutoBalance.cast(redBlue: 1.8, greenMagenta: 0.32)
        let warmGray = [warmCast.x, warmCast.y, warmCast.z]
        // Warm camera AWB + indoor EV -> full indoor weight.
        let indoorAWB = ExposureAnalysis(meanStops: -0.4, validWeight: 1, asShotTemperature: 2900, sceneEV100: 6.5, grayEstimate: warmGray)
        #expect(AutoBalance.indoorWeight(indoorAWB) > 0.99)
        // Manual 5500 K WB indoors with dim EV + strong tungsten cast -> full indoor weight.
        let indoorManualWB = ExposureAnalysis(meanStops: -0.4, validWeight: 1, asShotTemperature: 5500, sceneEV100: 6.5, grayEstimate: warmGray)
        #expect(AutoBalance.indoorWeight(indoorManualWB) > 0.99)
        // Manual lens without EV + warm AWB -> full indoor weight.
        let manualLens = ExposureAnalysis(meanStops: -0.4, validWeight: 1, asShotTemperature: 2900, sceneEV100: nil, grayEstimate: warmGray)
        #expect(AutoBalance.indoorWeight(manualLens) > 0.99)
        // Sunlit sunflower field (5500 K, EV 13) -> stays at 0.
        let sunflowers = ExposureAnalysis(meanStops: 0.2, validWeight: 1, asShotTemperature: 5500, sceneEV100: 13.0, grayEstimate: warmGray)
        #expect(AutoBalance.indoorWeight(sunflowers) == 0)
        // Bright sunset (4800 K, EV 10.5, rb +0.78) -> stays at 0.
        let sunsetCast = AutoBalance.cast(redBlue: 0.78, greenMagenta: 0)
        let sunset = ExposureAnalysis(meanStops: -0.5, validWeight: 1, asShotTemperature: 4800, sceneEV100: 10.5,
                                      grayEstimate: [sunsetCast.x, sunsetCast.y, sunsetCast.z])
        #expect(AutoBalance.indoorWeight(sunset) == 0)
        // Dark museum case exposed for bright highlights (EV 7.56, mean -3.8 -> effEV 3.76) -> full indoor weight.
        let darkMuseum = ExposureAnalysis(meanStops: -3.8, validWeight: 1, asShotTemperature: 3740, sceneEV100: 7.56, grayEstimate: warmGray)
        #expect(AutoBalance.indoorWeight(darkMuseum) > 0.99)
        // Dim cafe with moderate camera temp (EV 4.88, mean -1.88, 4367 K, rb +1.2) -> strong indoor weight.
        let cafeCast = AutoBalance.cast(redBlue: 1.2, greenMagenta: 0.2)
        let dimCafe = ExposureAnalysis(meanStops: -1.88, validWeight: 1, asShotTemperature: 4367, sceneEV100: 4.88,
                                       grayEstimate: [cafeCast.x, cafeCast.y, cafeCast.z])
        #expect(AutoBalance.indoorWeight(dimCafe) > 0.9)
    }

    @Test func deepWarmIndoorCorrectionClears2000KCandlelightAndKeepsLegacy2026_12_05_1Cap() throws {
        let candle = AutoBalance.cast(redBlue: 3.5, greenMagenta: 0.65)
        let currentFilm = AutoBalance.axes(AutoBalance.correction(for: candle, indoor: 1))
        let legacyFilm = AutoBalance.axes(AutoBalance.legacy2026_12_05_1Correction(for: candle, indoor: 1))
        #expect(abs(currentFilm.redBlue - 0.82 * 3.5) < 1e-3 && currentFilm.redBlue > legacyFilm.redBlue + 0.8)
        #expect(abs(legacyFilm.redBlue - 1.95) < 1e-4)

        let currentNeutral = AutoBalance.axes(NeutralAuto.whiteBalanceCorrection(for: candle, indoor: 1))
        let legacyNeutral = AutoBalance.axes(NeutralAuto.legacy2026_12_05_1WhiteBalanceCorrection(for: candle, indoor: 1))
        #expect(abs(currentNeutral.redBlue - 0.85 * (3.5 - NeutralAuto.redBlueDeadband)) < 1e-3)
        #expect(abs(legacyNeutral.redBlue - 2.1) < 1e-4)

        let stock = Stock(id: "kodak-portra-400", displayName: "Portra 400", status: "synthetic", boxSpeed: 400, densityRange: 2.5,
                          exposurePerUnit: SIMD3(repeating: 1), negative: LUT3D.identity(size: 5), print: LUT3D.identity(size: 5))
        let aim = PrintAim(level: -0.5, cast: candle, burn: 0.7, dodge: 0.2, indoorBalance: 1)
        let legacyBase = RollControls(labBalance: .auto).legacy2026_12_05_1Settings(for: stock, aim: aim)
        let pin = AutomaticBaseline(sourceSHA256: String(repeating: "a", count: 64), stockID: stock.id, stockDigest: stock.digest,
                                    controls: RollControls(labBalance: .auto), aim: aim,
                                    analysisVersion: "2026-12-05-1", resolverVersion: "2026-12-05-1",
                                    baseRender: Recipe.Render(settings: legacyBase, grain: .off))
        let edit = ManualEdit(adjustments: try ManualAdjustments(exposureEV: 0.1), baseline: pin)
        let switchedLegacy = try DevelopmentResolver.resolve(stock: stock, stockDigest: stock.digest,
                                                             controls: RollControls(labBalance: .cool), aim: PrintAim(),
                                                             manual: edit, grain: 0, grainSeed: 0)
        let switchedCurrent = RollControls(labBalance: .cool).settings(for: stock, aim: aim)
        #expect(switchedLegacy.labBalance == RollControls(labBalance: .cool).legacy2026_12_05_1Settings(for: stock, aim: aim).labBalance)
        #expect(switchedLegacy.labBalance != switchedCurrent.labBalance)

        // Frozen 2026-12-05-1 resolver also preserves its symmetric negative branch when indoor > 0
        // and the scene cast is cooler than a 3200 K tungsten stock's reference.
        let tungsten = Stock(id: "kodak-vision3-500t", displayName: "Tungsten 500", status: "synthetic", boxSpeed: 500, densityRange: 2.0,
                             exposurePerUnit: SIMD3(repeating: 1), negative: LUT3D.identity(size: 5), print: LUT3D.identity(size: 5),
                             captureIlluminantKelvin: 3200)
        let coolIndoorCast = AutoBalance.cast(redBlue: 0.6, greenMagenta: GrayGamut.locusGreenMagenta(redBlue: 0.6))
        let tungstenAim = PrintAim(level: -0.3, cast: coolIndoorCast, indoorBalance: 1)
        let ref = AutoBalance.illuminantCast(kelvin: 3200)
        let rel = AutoBalance.axes(coolIndoorCast - ref)
        // Recorded 2026-12-05-1 symmetric indoor formula: share = 0.82, limit = 1.95 on both signs.
        let expectedRelRB = min(max(0.82 * rel.redBlue, -1.95), 1.95)
        let relLocus = GrayGamut.locusGreenMagenta(redBlue: rel.redBlue)
        let relLocusShare: Float = relLocus > 0 ? min(max(rel.greenMagenta, 0), relLocus)
            : relLocus < 0 ? max(min(rel.greenMagenta, 0), relLocus) : 0
        let relDuv = rel.greenMagenta - relLocusShare
        let expectedRelGM = (expectedRelRB / rel.redBlue) * relLocusShare
            + min(max(0.82 * relDuv, -AutoBalance.greenMagentaLimit), AutoBalance.greenMagentaLimit)
        let expectedFiltration = AutoBalance.luminanceNormalized(ref + AutoBalance.cast(redBlue: expectedRelRB, greenMagenta: expectedRelGM))
        let expectedLabBalance = RollControls.grayCompensation(tungsten, exposureStops: SIMD3(repeating: 1 + tungstenAim.level) + expectedFiltration)

        let tungstenBase = RollControls(labBalance: .auto).legacy2026_12_05_1Settings(for: tungsten, aim: tungstenAim)
        let tungstenPin = AutomaticBaseline(sourceSHA256: String(repeating: "b", count: 64), stockID: tungsten.id, stockDigest: tungsten.digest,
                                            controls: RollControls(labBalance: .auto), aim: tungstenAim,
                                            analysisVersion: "2026-12-05-1", resolverVersion: "2026-12-05-1",
                                            baseRender: Recipe.Render(settings: tungstenBase, grain: .off))
        let tungstenEdit = ManualEdit(adjustments: try ManualAdjustments(exposureEV: 0.1), baseline: tungstenPin)
        let ratedLegacy = try DevelopmentResolver.resolve(stock: tungsten, stockDigest: tungsten.digest,
                                                          controls: RollControls(ratedAt: .oneStopOver, labBalance: .auto),
                                                          aim: PrintAim(), manual: tungstenEdit, grain: 0, grainSeed: 0)
        let ratedCurrent = RollControls(ratedAt: .oneStopOver, labBalance: .auto).settings(for: tungsten, aim: tungstenAim)
        #expect(simd_length(ratedLegacy.labBalance - expectedLabBalance) < 1e-4)
        #expect(simd_length(ratedLegacy.labBalance - ratedCurrent.labBalance) > 0.05)
    }

    @Test func coolBlueHourAndMisSetManualWBStayProtectedAndNonFiniteInputsStayZero() {
        // Cool twilight/blue-hour cast stays bounded to -60 mired even when indoor weight is 1.
        let blueHour = AutoBalance.cast(redBlue: -1.6, greenMagenta: -0.35)
        let fix = AutoBalance.axes(AutoBalance.correction(for: blueHour, indoor: 1))
        #expect(abs(fix.redBlue + AutoBalance.redBlueLimit) < 1e-4)

        let mildCool = AutoBalance.cast(redBlue: -0.4, greenMagenta: 0)
        let mildFix = AutoBalance.axes(AutoBalance.correction(for: mildCool, indoor: 1))
        #expect(abs(mildFix.redBlue - AutoBalance.correctionShare * (-0.4)) < 1e-4)

        // Mis-set manual 3000 K WB on a cool/neutral scene does not fire indoorWeight.
        let coolGray = [blueHour.x, blueHour.y, blueHour.z]
        let wrongManualWB = ExposureAnalysis(meanStops: -0.8, validWeight: 1, asShotTemperature: 3000,
                                             sceneEV100: 6.5, grayEstimate: coolGray)
        #expect(AutoBalance.indoorWeight(wrongManualWB) == 0)

        // Non-finite inputs never propagate NaN/Inf.
        let nanCast = SIMD3<Float>(.nan, 0, -.infinity)
        #expect(AutoBalance.correction(for: nanCast, indoor: 1) == .zero)
        #expect(NeutralAuto.whiteBalanceCorrection(for: nanCast, indoor: 1) == .zero)
        let nanMean = ExposureAnalysis(meanStops: .nan, validWeight: 1, asShotTemperature: 3000,
                                       sceneEV100: 6.0, grayEstimate: [0.9, 0.2, -0.9])
        #expect(AutoBalance.indoorWeight(nanMean).isFinite)
    }

    @Test(.enabled(if: RollControlsTests.bakedStock != nil))
    func stockSafeFiltrationProtectsBlueShadowsAndCrosstalkAcrossAllBakedStocks() throws {
        let stocksDir = try #require(RollControlsTests.bakedStock).deletingLastPathComponent()
        let candle = AutoBalance.cast(redBlue: 3.41, greenMagenta: 0.65)
        let aim = PrintAim(level: -0.6, cast: candle, indoorBalance: 1)
        let controls = RollControls(labBalance: .auto)
        let stocks = try FileManager.default.contentsOfDirectory(at: stocksDir, includingPropertiesForKeys: nil)
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
            .compactMap { try? Stock.load(from: $0) }
            .filter { $0.monochrome == nil }
        #expect(!stocks.isEmpty)

        func printed(_ stock: Stock, _ exposure: SIMD3<Float>, labBalance: SIMD3<Float>) -> SIMD3<Float> {
            let encoding = stock.negative.encoding
            let compressed = GamutCompression.compress(encoding.midGray * SIMD3(exp2(exposure.x), exp2(exposure.y), exp2(exposure.z)))
            let neg = stock.negativeAmounts(exposed: compressed, filter: .none)
            let balance = stock.printExposureMap.offset(along: labBalance)
            return stock.print.sample(encoded: (neg + balance).clamped(lowerBound: .zero, upperBound: SIMD3(repeating: 1)))
        }

        let sceneWarm = AutoBalance.luminanceNormalized(candle)
        for stock in stocks {
            let settings = controls.settings(for: stock, aim: aim)
            let baseBalance = RollControls.grayCompensation(stock, exposureStops: SIMD3(repeating: aim.level))
            let baseBlack = printed(stock, SIMD3(repeating: aim.level - 4.5), labBalance: baseBalance)
            let shadow = printed(stock, SIMD3(repeating: aim.level - 4.5) + sceneWarm, labBalance: settings.labBalance)
            #expect(shadow.z <= baseBlack.z + 0.022, "\(stock.id) lifted shadow blue to \(shadow.z) from \(baseBlack.z)")
            #expect(shadow.z - max(shadow.x, shadow.y) <= 0.022, "\(stock.id) produced navy shadow cast \(shadow)")

            // Also verify very dark tungsten frames (-1.5 stops) keep shadows clean.
            let darkTungsten = AutoBalance.cast(redBlue: 1.8, greenMagenta: 0.32)
            let darkAim = PrintAim(level: -1.5, cast: darkTungsten, indoorBalance: 1)
            let darkSettings = controls.settings(for: stock, aim: darkAim)
            let darkBase = RollControls.grayCompensation(stock, exposureStops: SIMD3(repeating: darkAim.level))
            let darkBaseBlack = printed(stock, SIMD3(repeating: darkAim.level - 4.5), labBalance: darkBase)
            let darkShadow = printed(stock, SIMD3(repeating: darkAim.level - 4.5) + AutoBalance.luminanceNormalized(darkTungsten),
                                     labBalance: darkSettings.labBalance)
            #expect(darkShadow.z <= darkBaseBlack.z + 0.022, "\(stock.id) dark tungsten shadow blue \(darkShadow.z)")
        }

        // Scaling back warm cooling preserves off-locus fluorescent green Duv tint.
        if let gold = stocks.first(where: { $0.id == "kodak-gold-200" }) {
            let raw = AutoBalance.cast(redBlue: 2.80, greenMagenta: GrayGamut.locusGreenMagenta(redBlue: 2.80) + 0.22)
            let safe = RollControls.stockSafeFiltration(stock: gold, baseLevel: -0.6, rawFiltration: raw,
                                                        stockReference: .zero, sceneCast: candle)
            let (safeRB, safeGM) = AutoBalance.axes(safe)
            let safeDuv = safeGM - GrayGamut.locusGreenMagenta(redBlue: safeRB)
            #expect(safeRB < 2.4 && abs(safeDuv - 0.22) < 0.02, "expected Duv 0.22 preserved, got \(safeDuv)")
        }
    }

    @Test(.enabled(if: RollControlsTests.bakedStock != nil))
    func indoorPortraAndTungstenStocksStayCleanAndPreserveBrightness() throws {
        let stocksDir = try #require(RollControlsTests.bakedStock).deletingLastPathComponent()
        let portra = try Stock.load(from: stocksDir.appendingPathComponent("kodak-portra-400"))
        let tungsten500 = try Stock.load(from: stocksDir.appendingPathComponent("kodak-vision3-500t"))
        let tungsten800 = try Stock.load(from: stocksDir.appendingPathComponent("cinestill-800t"))
        #expect(portra.captureIlluminantKelvin == nil)
        #expect(tungsten500.captureIlluminantKelvin == 3200)
        #expect(tungsten800.captureIlluminantKelvin == 3200)

        func printRGB(_ stock: Stock, _ linear: SIMD3<Float>, _ settings: DevelopSettings) -> SIMD3<Float> {
            let compressed = GamutCompression.compress(linear)
            let dyes = stock.negativeAmounts(exposed: compressed, filter: settings.monochromeFilter, illuminantID: settings.captureIlluminantID)
            let offset = settings.printOffset(for: stock)
            return stock.print.sample(encoded: (dyes + offset).clamped(lowerBound: .zero, upperBound: SIMD3(repeating: 1)))
        }

        // 2700 K neutral gray card in D55-pinned Rec. 2020 (Y = 0.18).
        let gray2700 = SIMD3<Float>(0.258, 0.160, 0.059)
        let log2700 = SIMD3(log2(gray2700.x / 0.18), log2(gray2700.y / 0.18), log2(gray2700.z / 0.18))
        let cast2700 = log2700 - SIMD3(repeating: log2700.sum() / 3)
        let indoorAim = PrintAim(cast: cast2700, indoorBalance: 1)
        let portraIndoor = printRGB(portra, gray2700, RollControls(labBalance: .auto).settings(for: portra, aim: indoorAim))
        let portraCool = printRGB(portra, gray2700, RollControls(labBalance: .cool).settings(for: portra, aim: indoorAim))
        let portraLuma = simd_dot(portraIndoor, Rec2020.luma)
        #expect(abs(log2(portraLuma / 0.18)) < 0.08, "luminance-normalized indoor filtration keeps mid-gray brightness")
        #expect(log2(portraIndoor.x / portraIndoor.z) < 0.75, "2700 K indoor Portra keeps mild warmth instead of deep orange")
        #expect(log2(portraCool.x / portraCool.z) < log2(portraIndoor.x / portraIndoor.z), "Cool cools further than Auto")

        // 3200 K neutral gray card in D55-pinned Rec. 2020 (Y = 0.18) on Tungsten 500 prints near-neutral,
        // while 5500 K daylight gray prints cool blue.
        let gray3200 = SIMD3<Float>(0.234, 0.167, 0.085)
        let log3200 = SIMD3(log2(gray3200.x / 0.18), log2(gray3200.y / 0.18), log2(gray3200.z / 0.18))
        let cast3200 = log3200 - SIMD3(repeating: log3200.sum() / 3)
        let t500Tungsten = printRGB(tungsten500, gray3200,
                                    RollControls(labBalance: .auto).settings(for: tungsten500, aim: PrintAim(cast: cast3200, indoorBalance: 1)))
        let t500Daylight = printRGB(tungsten500, SIMD3(repeating: 0.18),
                                    RollControls(labBalance: .neutral).settings(for: tungsten500, aim: PrintAim()))
        #expect(abs(log2(t500Tungsten.x / t500Tungsten.z)) < 0.1, "3200 K gray prints neutral on Tungsten 500")
        #expect(abs(log2(simd_dot(t500Tungsten, Rec2020.luma) / 0.18)) < 0.08)
        #expect(log2(t500Daylight.x / t500Daylight.z) < -0.5, "5500 K daylight prints cool blue on Tungsten 500 Neutral")
    }
}

/// How the analysis weighs a frame's faces: the box meter, the faces' aggregate level, and the
/// fitted aim's bounds at extreme measurements.
@Suite struct FaceWeightingTests {
    private func analysis(mean: Float, face: Float?, area: Float) -> ExposureAnalysis {
        let faces = face.map { [FaceMeasure(box: [0.4, 0.3, 0.2, 0.3], levelStops: $0, area: area)] } ?? []
        return ExposureAnalysis(meanStops: mean, validWeight: 1, faces: faces)
    }

    @Test func facesAggregateByInsetArea() throws {
        let faces = [FaceMeasure(box: [0, 0, 0.1, 0.1], levelStops: 0, area: 0.01, skinArea: 0.001),
                     FaceMeasure(box: [0.5, 0.5, 0.2, 0.2], levelStops: -2, area: 0.03, skinArea: 0.02)]
        let multiple = ExposureAnalysis(meanStops: 3, validWeight: 1, faces: faces)
        #expect(abs(try #require(multiple.faceLevelStops) + 1.5) < 1e-5)
        #expect(abs(multiple.faceArea - 0.04) < 1e-6)
    }

    @Test func extremeFiniteMeasurementsStayWithinTheExistingBounds() {
        for mean: Float in [-1e20, -20, 0, 20, 1e20] {
            for face: Float in [-1e20, -20, 0, 20, 1e20] {
                for area: Float in [0.001, 0.015, 0.04, 1] {
                    let a = analysis(mean: mean, face: face, area: area)
                    let level = AutoPrint.levelStops(a)
                    #expect(level.isFinite)
                    #expect(level >= -AutoPrint.bound && level <= AutoPrint.darkenLimit)
                }
            }
        }
    }

    @Test func metersTheMiddleOfABox() {
        let width = 100, height = 80
        var pixels = [Float16](repeating: Float16(0.18), count: width * height * 4)
        // A face box over x 40..<60, y 20..<60 whose middle is a stop over mid-gray.
        for y in 23..<57 { for x in 43..<57 { for c in 0..<3 { pixels[(y * width + x) * 4 + c] = Float16(0.36) } } }
        let faces = FaceMeter.meter([CGRect(x: 0.4, y: 0.25, width: 0.2, height: 0.5)], pixels: pixels, width: width, height: height)
        #expect(faces.count == 1)
        #expect(abs(faces[0].levelStops - 1) < 0.05)
        #expect(abs(faces[0].area - Float(14 * 35) / Float(width * height)) < 0.01)

        // Rows run from the picture's bottom: a box near the top meters the last rows.
        var top = [Float16](repeating: Float16(0.18), count: width * height * 4)
        for y in 66..<78 { for x in 43..<57 { for c in 0..<3 { top[(y * width + x) * 4 + c] = Float16(0.72) } } }
        let high = FaceMeter.meter([CGRect(x: 0.4, y: 0.025, width: 0.2, height: 0.15)], pixels: top, width: width, height: height)
        #expect(abs(high[0].levelStops - 2) < 0.05)
        #expect(high[0].box == [0.4, 0.025, 0.2, 0.15])
    }

    /// An analysis an older build wrote still decodes, stale, so its recipe opens.
    @Test func readsAnOlderAnalysis() throws {
        let old = Data(#"{"version":"2026-10-06-1","meanStops":-0.3,"validWeight":1}"#.utf8)
        let decoded = try JSONDecoder().decode(ExposureAnalysis.self, from: old)
        #expect(decoded.meanStops == -0.3 && decoded.faces.isEmpty && !decoded.isCurrent)
    }
}
