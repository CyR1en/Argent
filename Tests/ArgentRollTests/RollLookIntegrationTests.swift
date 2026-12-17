import Foundation
import simd
import Testing
@testable import ArgentCore
@testable import ArgentRoll

@Suite struct RollLookIntegrationTests {
    private static func scratch(_ label: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("argent-look-\(label)-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private static func layered() throws -> Stock {
        try Stock.load(from: Schema3Fixture.write(to: scratch("layered")))
    }

    private static let filmLook = RollControls(processID: "push1", printMediumID: "vision-2383", filmFormat: .mm120,
                                               captureIlluminantID: "tungsten-3200", spatialOptics: true)

    @Test func controlsWithoutAFilmLookKeepTheirBytes() throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        for controls in [RollControls(), RollControls(ratedAt: .oneStopOver, labBalance: .warm, monochromeFilter: .red, paperGrade: .hard)] {
            let data = try encoder.encode(controls)
            let keys = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any]).keys
            #expect(Set(keys).isSubset(of: ["ratedAt", "labBalance", "monochromeFilter", "paperGrade"]))
            #expect(try JSONDecoder().decode(RollControls.self, from: data) == controls)
        }
        let old = Data(#"{"labBalance":"auto","ratedAt":0}"#.utf8)
        let read = try JSONDecoder().decode(RollControls.self, from: old)
        #expect(read == RollControls() && !read.choosesFilmLook)
        #expect(try encoder.encode(read) == old)
    }

    @Test func aFilmLookRoundTrips() throws {
        let data = try JSONEncoder().encode(Self.filmLook)
        let read = try JSONDecoder().decode(RollControls.self, from: data)
        #expect(read == Self.filmLook && read.choosesFilmLook)
        let object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(object["filmFormat"] as? String == "120" && object["spatialOptics"] as? Bool == true)
    }

    @Test func settingsCarryTheFilmLookTheStockOffers() throws {
        let stock = try Self.layered()
        let settings = Self.filmLook.settings(for: stock)
        #expect(settings.processID == "push1")
        #expect(settings.printMediumID == "vision-2383")
        #expect(settings.filmFormat == .mm120)
        #expect(settings.captureIlluminantID == "tungsten-3200")
        #expect(settings.spatialOptics)
        let render = Recipe.Render(settings: settings, grain: .off)
        #expect(render.settings.processID == "push1" && render.settings.filmFormat == .mm120 && render.settings.spatialOptics)
    }

    @Test func aStockWithoutTheChoicesRendersAsItAlwaysDid() throws {
        let legacy = try Schema3Fixture.legacy(id: "legacy", kelvin: 3200)
        #expect(!RollControls.offersFilmLook(legacy))
        let plain = RollControls(ratedAt: .oneStopUnder, labBalance: .neutral)
        var chosen = Self.filmLook
        chosen.ratedAt = .oneStopUnder
        chosen.labBalance = .neutral
        let settings = chosen.settings(for: legacy)
        #expect(settings == plain.settings(for: legacy))
        #expect(settings.processID == nil && settings.printMediumID == nil && settings.filmFormat == .mm35
                && settings.captureIlluminantID == nil && !settings.spatialOptics)
    }

    @Test func switchingStockDropsOnlyWhatTheNewStockLacks() throws {
        let stock = try Self.layered()
        let legacy = try Schema3Fixture.legacy(id: "legacy", kelvin: nil)
        var controls = Self.filmLook
        controls.ratedAt = .oneStopOver
        #expect(controls.filmLook(for: stock) == controls)
        #expect(controls.offeredFilmLook(for: stock) == controls)
        let dropped = controls.filmLook(for: legacy)
        #expect(dropped == RollControls(ratedAt: .oneStopOver))
        #expect(controls.offeredFilmLook(for: legacy) == dropped)
        var unknown = controls
        unknown.processID = "push9"
        unknown.printMediumID = "glossy"
        unknown.captureIlluminantID = "sodium"
        let kept = unknown.filmLook(for: stock)
        #expect(kept.processID == nil && kept.printMediumID == nil && kept.captureIlluminantID == nil)
        #expect(kept.filmFormat == .mm120 && kept.spatialOptics && kept.ratedAt == .oneStopOver)
        #expect(unknown.offeredFilmLook(for: stock) == kept)
    }

    @Test func aFrameFollowsTheRollsFilmLook() throws {
        let own = FrameControls(ratedAt: .twoStopsUnder, labBalance: .cool)
        let applied = own.applied(to: Self.filmLook)
        #expect(applied.ratedAt == .twoStopsUnder && applied.labBalance == .cool)
        #expect(applied.processID == "push1" && applied.printMediumID == "vision-2383" && applied.filmFormat == .mm120
                && applied.captureIlluminantID == "tungsten-3200" && applied.spatialOptics)
    }

    @Test func theStockOffersItsChoices() throws {
        let stock = try Self.layered()
        #expect(RollControls.offersFilmLook(stock) && RollControls.offersOptics(stock))
        #expect(RollControls.filmFormats(for: stock) == [.mm35, .mm120])
        #expect(RollControls.captureIlluminants(for: stock).map(\.id) == ["tungsten-3200"])
        #expect(Self.filmLook.resolvedStock(stock).resolvedProcessID == "push1")
        #expect(Self.filmLook.resolvedStock(stock).resolvedPrintMediumID == "vision-2383")
    }

    @Test func aLayerLogReferenceIsTheTransformsGrayAlone() throws {
        let stock = try Self.layered()
        #expect(stock.captureIlluminantKelvin == 3200 && AutoBalance.stockReferenceCast(for: stock) != .zero)
        let gray = try #require(stock.exposureTransform?.nativeReferenceGray)
        let stops = SIMD3(log2(gray.x), log2(gray.y), log2(gray.z))
        let native = RollControls.referenceCast(for: stock)
        #expect(simd_reduce_max(simd_abs(native - (stops - SIMD3(repeating: stops.sum() / 3)))) < 1e-5)
        #expect(simd_reduce_max(simd_abs(native - (native + AutoBalance.stockReferenceCast(for: stock)))) > 0.1)
        for light in [nil, "tungsten-3200"] as [String?] {
            let cast = RollControls.referenceCast(for: stock, captureIlluminantID: light)
            let layer = try #require(LayerExposure(stock: stock, captureIlluminantID: light))
            let scene = SIMD3<Float>(repeating: 0.18) * SIMD3(exp2(cast.x), exp2(cast.y), exp2(cast.z))
            let exposed = layer.exposure(scene)
            #expect((exposed.max() - exposed.min()) / exposed.max() < 1e-3, "\(light ?? "native")")
        }
        let neutral = RollControls(labBalance: .neutral).settings(for: stock)
        let expected = RollControls.grayCompensation(stock, exposureStops: AutoBalance.luminanceNormalized(native))
        #expect(simd_reduce_max(simd_abs(neutral.labBalance - expected)) < 1e-5)
    }

    @Test func aLayerLogGrayIsAddressedOnceOnItsDomain() throws {
        let stock = try Self.layered()
        let layer = try #require(LayerExposure(stock: stock, captureIlluminantID: nil))
        let gray = try #require(stock.exposureTransform?.nativeReferenceGray) * 0.18
        let address = layer.address(layer.exposure(gray), lut: stock.negative)
        #expect(simd_reduce_max(simd_abs(address)) < 0.05)
        let dye = RollControls.negativeDye(stock, exposureStops: .zero, captureIlluminantID: nil)
        #expect(simd_reduce_max(simd_abs(dye - stock.negativeAmounts(exposed: SIMD3(repeating: 0.18), filter: .none))) < 2e-3)
    }

    @Test func aSceneLogGrayCompensationIsUnchanged() throws {
        let legacy = try Schema3Fixture.legacy(id: "legacy", kelvin: 3200)
        #expect(RollControls.referenceCast(for: legacy) == AutoBalance.stockReferenceCast(for: legacy))
        let stops = SIMD3<Float>(0.4, -0.1, -0.6)
        let encoding = legacy.negative.encoding
        let atBox = legacy.negative.sample(encoded: SIMD3(repeating: encoding.encode(encoding.midGray)))
        let channels = GamutCompression.compress(encoding.midGray * SIMD3(exp2(stops.x), exp2(stops.y), exp2(stops.z)))
        let shifted = legacy.negative.sample(encoded: SIMD3(encoding.encode(channels.x), encoding.encode(channels.y),
                                                            encoding.encode(channels.z)))
        let expected = -(shifted - atBox) * legacy.exposurePerUnit * legacy.densityRange / Float(log10(2.0))
        #expect(RollControls.grayCompensation(legacy, exposureStops: stops) == expected)
        #expect(RollControls.grayCompensation(legacy, exposureStops: .zero) == .zero)
    }

    @Test func previewsRenderTheExactVariant() async throws {
        let stock = try Self.layered()
        let films = try FilmPreviews(stocks: [stock])
        var settings = DevelopSettings()
        _ = await films.printLimits(stock: 0, settings: settings, space: .displayP3)
        settings.printMediumID = "vision-2383"
        _ = await films.printLimits(stock: 0, settings: settings, space: .displayP3)
        settings.processID = "push1"
        _ = await films.printLimits(stock: 0, settings: settings, space: .displayP3)
        let keys = films.rendererKeys
        let variants = [(nil, nil), (nil, "vision-2383"), ("push1", "vision-2383")] as [(String?, String?)]
        let digests = try variants.map { try stock.resolved(processID: $0.0, printMediumID: $0.1).digest }
        #expect(Set(digests).count == 3)
        #expect(keys == Set(digests.map { [stock.id, $0, RenderGraph.version] }))
    }

    private static let pro400H = EmulsionOptics(
        turbidity: .init(sigmaUm: SIMD3(repeating: 2.26), wideWeight: SIMD3(repeating: 0.45), wideRatio: 2.5),
        adjacency: .init(gain: SIMD3(repeating: 0.21), radiusUm: SIMD3(repeating: 59.51), narrowRatio: 0.35))

    @Test func developBudgetOpticsStripsFollowTheirHalo() {
        #expect(DevelopBudget.stripHaloRows(sigmasUm: [SIMD3(repeating: 59.51)], filmFormat: .mm35, longSide: 7008) == 47)
        let adjacency = DevelopBudget.opticsPassStripBytes(Self.pro400H, adjacency: true, filmFormat: .mm35, width: 7008, height: 4672)
        #expect(adjacency == 2 * 7008 * (128 + 2 * 47) * 8)
        #expect(abs(Double(adjacency) / Double(1 << 20) - 23.74) < 0.01)
        #expect(DevelopBudget.stripHaloRows(sigmasUm: [SIMD3(repeating: 59.51)], filmFormat: .mm120, longSide: 7008) == 30)
        let turbidity = DevelopBudget.opticsPassStripBytes(Self.pro400H, adjacency: false, filmFormat: .mm35, width: 7008, height: 4672)
        #expect(turbidity == 2 * 7008 * (128 + 2 * 5) * 8)
        #expect(DevelopBudget.stripHaloRows(sigmasUm: [SIMD3(repeating: 2)], filmFormat: .mm35, longSide: 7008) == 2)
        #expect(DevelopBudget.stripHaloRows(sigmasUm: [SIMD3(repeating: 0.75 * 36_000 / 7008)], filmFormat: .mm35, longSide: 7008) == 3)
        #expect(DevelopBudget.stripHaloRows(sigmasUm: [.zero], filmFormat: .mm35, longSide: 7008) == 0)
        #expect(DevelopBudget.opticsStripBytes(Self.pro400H, filmFormat: .mm35, width: 7008, height: 4672) == adjacency + turbidity)
        #expect(DevelopBudget.opticsPassStripBytes(Self.pro400H, adjacency: true, filmFormat: .mm35, width: 7008, height: 100)
                == 2 * 7008 * 100 * 8)
        let glare = DevelopBudget.opticsStripBytes(Self.pro400H, enlargerGlare: true, filmFormat: .mm35, width: 7008, height: 4672)
        #expect(glare == adjacency + turbidity + 2 * 7008 * min(4672, 128 + 2 * 195) * 8)
    }

    @Test func developBudgetChargesTheFilmLookInEveryFormat() throws {
        let stock = try Self.layered()
        let legacy = try Schema3Fixture.legacy(id: "legacy", kelvin: nil)
        var settings = DevelopSettings(grain: 0.4, halation: true)
        settings.halationAmount = 1
        let old = DevelopBudget.filmLookWorking(stock: legacy, settings: settings, width: 7008, height: 4672)
        #expect(old == .init(halationField: DevelopBudget.legacyHalationFieldBytes, grainBricks: DevelopBudget.legacyGrainTileBytes))
        #expect(abs(Double(old.halationField) / Double(1 << 20) - 44.25) < 0.01)
        #expect(abs(Double(old.grainBricks) / Double(1 << 20) - 15.95) < 0.01)
        #expect(DevelopBudget.filmLookCost(stock: legacy, settings: settings, width: 7008, height: 4672) == 0)
        let layered = DevelopBudget.filmLookWorking(stock: stock, settings: settings, width: 7008, height: 4672)
        let grainStrips = try #require(FilmRenderer.grainStripBytes(stock: stock, settings: settings, width: 7008, height: 4672))
        #expect(layered == .init(halationField: DevelopBudget.layerHalationFieldBytes, grainBricks: grainStrips))
        #expect(abs(Double(layered.halationField) / Double(1 << 20) - 18.5) < 0.01)
        #expect(abs(Double(layered.grainBricks) / Double(1 << 20) - 17.31) < 0.01)
        settings.spatialOptics = true
        let optics = try #require(stock.optics)
        let strips = DevelopBudget.opticsStripBytes(optics, filmFormat: .mm35, width: 9504, height: 6336)
        #expect(DevelopBudget.filmLookWorking(stock: stock, settings: settings, width: 9504, height: 6336).opticsStrips == strips)
        settings.printMediumID = "endura"
        let glare = DevelopBudget.filmLookWorking(stock: stock, settings: settings, width: 9504, height: 6336).opticsStrips
        #expect(glare == DevelopBudget.opticsStripBytes(optics, enlargerGlare: true, filmFormat: .mm35, width: 9504, height: 6336))
        let working = DevelopBudget.filmLookWorking(stock: stock, settings: settings, width: 9504, height: 6336)
        let cost = DevelopBudget.filmLookCost(stock: stock, settings: settings, width: 9504, height: 6336)
        #expect(cost == max(0, working.total - old.total) && cost > 0)
        for format in OutputSettings.Format.allCases {
            let admission = DevelopBudget.filmPassAdmission(format: format, width: 9504, height: 6336, stock: stock, settings: settings)
            #expect(admission.everyFormat == cost, "\(format)")
            #expect(admission.filmPasses == (format == .heic
                ? DevelopBudget.filmPassesCost(width: 9504, height: 6336, format: format) : 0), "\(format)")
            #expect(admission.floatDyes == (format == .tiff16
                ? 9504 * 6336 * 8 + DevelopBudget.opticsStripBytes(optics, filmFormat: .mm35, width: 9504, height: 6336) : 0), "\(format)")
        }
        settings.spatialOptics = false
        #expect(DevelopBudget.filmLookWorking(stock: stock, settings: settings, width: 9504, height: 6336).opticsStrips == 0)
        settings.spatialOptics = true
        #expect(DevelopBudget.filmLookWorking(stock: legacy, settings: settings, width: 9504, height: 6336).opticsStrips == 0)
    }

    @Test func customStockKeepsALayerLogFoundation() throws {
        let stock = try Self.layered()
        let spec = CustomStockSpec(derivedFrom: stock, foundationDigest: stock.digest)
        #expect(spec.foundationDigest == stock.digest)
        let derived = try CustomStockCompiler.compile(spec, id: "user-derived", name: "Derived", base: stock, size: 5)
        #expect(derived.negativeCoordinateSpace == .layerLog)
        #expect(derived.negative.values == stock.negative.values)
        #expect(derived.negative.domainMin == stock.negative.domainMin && derived.negative.domainMax == stock.negative.domainMax)
        #expect(derived.exposureTransform == stock.exposureTransform)
        #expect(derived.captureResponse == stock.captureResponse)
        #expect(derived.optics == stock.optics && derived.structuralGrain == stock.structuralGrain)
        #expect(derived.halation == stock.halation)
        #expect(derived.processVariants.isEmpty && derived.printVariants.isEmpty)
        #expect(derived.manifestSchema == 3)
        let folder = try Self.scratch("derived")
        try derived.write(to: folder)
        let read = try Stock.load(from: folder, origin: .userBuilt)
        #expect(read.negativeCoordinateSpace == .layerLog && read.exposureTransform == stock.exposureTransform)
        #expect(read.negative.values == stock.negative.values && read.optics == stock.optics)
        #expect(read.negativeAmounts(exposed: SIMD3(0.3, 0.18, 0.1), filter: .none)
                == stock.negativeAmounts(exposed: SIMD3(0.3, 0.18, 0.1), filter: .none))
    }

    @Test func customStockEvaluatesALayerLogFoundationThroughItsTransform() throws {
        let stock = try Self.layered()
        let spec = try CustomStockSpec(baking: stock, settings: DevelopSettings(ratedAt: 800))
        let rating = DevelopSettings(ratedAt: 800).exposureStops(boxSpeed: stock.boxSpeed)
        #expect(rating != 0)
        let baked = try CustomStockCompiler.compile(spec, id: "user-baked", name: "Baked", base: stock, size: 17)
        #expect(baked.negativeCoordinateSpace == .sceneLog && baked.exposureTransform == nil)
        #expect(baked.optics == nil && baked.structuralGrain == nil && baked.captureResponse == nil && baked.manifestSchema == 2)
        let encoding = baked.negative.encoding
        for node in [4, 8, 12] {
            let input = Float(node) / 16
            let scene = SIMD3<Float>(repeating: encoding.decode(input))
            let expected = stock.negativeAmounts(exposed: scene * exp2(rating), filter: .none)
            let actual = baked.negative.sample(encoded: SIMD3(repeating: input))
            #expect(simd_reduce_max(simd_abs(actual - expected)) < 1e-5, "\(node)")
        }
    }

    @Test func customStockFromNeutralStaysSceneLog() throws {
        var spec = CustomStockSpec()
        spec.grain = .init(preset: .medium)
        let neutral = try CustomStockCompiler.compile(spec, id: "user-neutral", name: "Neutral", size: 5)
        #expect(neutral.negativeCoordinateSpace == .sceneLog && neutral.exposureTransform == nil)
        #expect(neutral.optics == nil && neutral.structuralGrain == nil && neutral.halation == nil)
        #expect(neutral.manifestSchema == 2 && !RollControls.offersFilmLook(neutral))
        #expect(CustomStockSpec().foundationDigest == nil)
        let encoded = try JSONEncoder().encode(CustomStockSpec(derivedFrom: neutral))
        #expect(!String(decoding: encoded, as: UTF8.self).contains("foundationDigest"))
        #expect(try JSONDecoder().decode(CustomStockSpec.self, from: encoded).foundationDigest == nil)
    }
}
