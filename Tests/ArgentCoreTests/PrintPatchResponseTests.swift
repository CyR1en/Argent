import Foundation
import simd
import Testing
@testable import ArgentCore

@Suite struct PrintPatchResponseTests {
    private typealias RGB = SIMD3<Float>

    /// Independent scene-log reference. Both LUTs and both render attachments store half floats.
    private func storedDye(_ rgb: RGB, _ stock: Stock, _ settings: DevelopSettings) -> RGB {
        let encoding = stock.negative.encoding
        let floor = min(1e-6, encoding.decode(0))
        let stops = settings.exposureStops(boxSpeed: stock.boxSpeed)
        func address(_ x: Float) -> Float {
            let rated = log2(max(x, floor) / encoding.midGray) + stops
            return min(max((rated + encoding.stopsBelowMidGray) / encoding.range, 0), 1)
        }
        let input = GamutCompression.compress(rgb)
        if let film = stock.monochrome {
            let gray = (input * film.weights(for: settings.monochromeFilter)).sum()
            return stock.negative.storedSample(RGB(repeating: address(gray)))
        }
        return stock.negative.storedSample(RGB(address(input.x), address(input.y), address(input.z)))
    }

    @Test func silverLinesMatchFullTetrahedraIncludingBothEndpoints() throws {
        let wide = try LUT3D.parseCube("DOMAIN_MIN -1 -2 -1\nDOMAIN_MAX 2 3 2\n" + ToyStock.make(size: 5).print.cubeText(title: "Wide"))
        for table in [wide, ToyStock.make(size: 2).print, ToyStock.make(size: 9).negative, MonochromeFilm.triX.stock().negative] {
            table.withSampler { sampler in
                var mismatches = 0
                for i in -1...513 {
                    let x = Float(i) / 512
                    let clipped = min(1, max(0, x))
                    if sampler.storedMonochrome(x, diagonal: false) != table.storedSample(RGB(clipped, 0, 0)) { mismatches += 1 }
                    if sampler.storedMonochrome(x, diagonal: true) != table.storedSample(RGB(repeating: clipped)) { mismatches += 1 }
                }
                #expect(mismatches == 0)
            }
        }
    }

    /// Metal uses the same half-float local base for the colour taken before the negative and the print's offset.
    /// Exercise both sides of the table and bases between entries, including values that round onto an entry.
    @Test(arguments: PrintTone.versions)
    func samplesUseTheStoredBaseForBothPasses(version: String) throws {
        let stock = ToyStock.make(size: 9)
        let tone = PrintTone(burn: 1.2, dodge: 0.5, referenceStops: -0.3, version: version)
        let settings = DevelopSettings(ratedAt: 284, labBalance: RGB(0.1, -0.05, 0.03), tone: tone)
        let table = try tone.table(stock: stock, settings: settings)
        let response = try PrintPatchResponse(stock: stock, settings: settings)
        let offset = settings.printOffset(for: stock)
        response.withFastSample { sample in
            for base: Float in [-20, -3.861, -1.7498, -0.01, 1.2499, 2.413, 4.753, 8, 21] {
                let stored = Float(Float16(base))
                let t = min(max((stored - PrintToneTableInfo.firstStops) / PrintToneTableInfo.stepStops, 0), Float(table.count - 1))
                let i = min(Int(t), table.count - 2)
                let adjustment = table[i] + (t - Float(i)) * (table[i + 1] - table[i])
                for rgb in [RGB(0.25, 0.2, 0.15), RGB(-0.01, 0.07, 0.02), RGB(repeating: 0.18)] {
                    let scene = PrintTone.takingColour(from: rgb, share: adjustment.w, gray: nil)
                    let dye = storedDye(scene, stock, settings)
                    let amounts = dye + offset + RGB(adjustment.x, adjustment.y, adjustment.z)
                    let expected = stock.print.storedSample(amounts.clamped(lowerBound: .zero, upperBound: .one))
                    let single = response.sample(rgb, baseStops: base)
                    let fast = sample(rgb, base)
                    #expect(single.rgb == expected && fast.rgb == expected)
                    #expect(single.clamped == (amounts.min() < 0 || amounts.max() > 1))
                    #expect(fast.clamped == single.clamped)
                }
            }
        }
    }

    @Test func fractionalRatingUsesMetalSceneLogOrder() throws {
        let stock = Stock(id: "rated", displayName: "Rated", status: "synthetic", boxSpeed: 400,
                          densityRange: 2, negative: .identity(size: 9), print: .identity(size: 9))
        let settings = DevelopSettings(ratedAt: 284)
        let rgb = RGB(0, 0.18, 0.02)
        let dye = storedDye(rgb, stock, settings)
        let response = try PrintPatchResponse(stock: stock, settings: settings)
        let patch = response.sample(rgb, baseStops: 0)
        #expect(patch.rgb == stock.print.storedSample(dye))

        let batch = PrintPatchBatch(resolvedStock: stock, baseSettings: settings, burn: 0, offsets: [.zero], toneTables: [])
        let single = batch.evaluate(samples: [rgb], weights: [1], bases: [])
        let repeated = batch.evaluate(samples: Array(repeating: rgb, count: 256), weights: Array(repeating: 1, count: 256), bases: [])
        #expect(repeated.sumL[0] == single.sumL[0] * 256)
    }

    /// A sequence can see the same patches in another order. Their weighted L* sums should round to the
    /// same Float as a wider sum of independent prints at each level, including when the burn takes no colour.
    @Test func batchMatchesIndependentPrintsInEitherOrder() throws {
        let toy = ToyStock.make(size: 9)
        let gray = RGB(1.35, 1, 0.65)
        let negative = try LUT3D.parseCube("DOMAIN_MIN -8 -8 -8\nDOMAIN_MAX 5 5 5\n" + toy.negative.cubeText(title: "Layer log"))
        let stock = Stock(id: "layer", displayName: "Layer", status: "synthetic", boxSpeed: 400,
                          densityRange: toy.densityRange, negative: negative, print: toy.print,
                          manifestSchema: 3, negativeCoordinateSpace: .layerLog,
                          exposureTransform: ExposureTransform(matrix: matrix_identity_float3x3, nativeReferenceGray: gray))
        let levels: [Float] = [-4, -0.6, 0, 0.6, 4]
        let settings = levels.map {
            DevelopSettings(printExposure: $0, tone: PrintTone(burn: 1, dodge: 0.3, referenceStops: $0))
        }
        let offsets = settings.map { $0.printOffset(for: stock) }
        let tables = try settings.flatMap { try $0.tone.table(stock: stock, settings: $0) }
        let batch = PrintPatchBatch(resolvedStock: stock, baseSettings: settings[0], burn: 1,
                                    offsets: offsets, toneTables: tables)
        let bases = (0..<256).map { Float(($0 * 37) % 251) / 31 - 4 }
        let tints = [gray, gray * RGB(1.12, 1, 0.82), RGB(1, 0.1, 0.02), RGB(repeating: 1)]
        let samples = bases.indices.map { tints[$0 % tints.count] * (0.18 * exp2(bases[$0])) }
        let weights: [Float] = bases.indices.map { $0 % 4 == 0 ? 2 : 1 }
        let forward = batch.evaluate(samples: samples, weights: weights, bases: bases)
        let backward = batch.evaluate(samples: samples.reversed(), weights: weights.reversed(), bases: bases.reversed())
        #expect(forward.sumL == backward.sumL)
        #expect(forward.sumC == backward.sumC)
        #expect(forward.sumC.contains(0) && forward.sumC.contains { $0 > 0 })
        for level in levels.indices {
            let response = try PrintPatchResponse(stock: stock, settings: settings[level])
            var sum = 0.0
            var clipped: Float = 0
            for i in samples.indices {
                let patch = response.sample(samples[i], baseStops: bases[i])
                let y = min(max((patch.rgb * Rec2020.luma).sum(), 0), 1)
                let lightness = y > 0.008856 ? 116 * cbrt(y) - 16 : 903.3 * y
                sum += Double(weights[i]) * Double(lightness)
                if patch.clamped { clipped += weights[i] }
            }
            #expect(forward.sumL[level] == Float(sum))
            #expect(forward.sumC[level] == clipped)
        }
    }

    @Test func silverMatchesTheSelectedPaperAndGradeThroughItsEnds() throws {
        let film = MonochromeFilm.triX.stock()
        for paper in BWPaper.allCases {
            let stock = try film.resolved(processID: nil, printMediumID: paper.rawValue)
            for grade in PaperGrade.allCases {
                var settings = DevelopSettings(monochromeFilter: .orange, paperGrade: grade)
                settings.printMediumID = paper.rawValue
                let rgb = RGB(0.14, 0.21, 0.08)
                var offsets: [RGB] = []
                var lightness: [Float] = []
                for exposure: Float in [-10, -0.27, 0, 0.55, 10] {
                    settings.printExposure = exposure
                    let response = try PrintPatchResponse(stock: film, settings: settings)
                    let offset = settings.printOffset(for: stock)
                    let amount = storedDye(rgb, stock, settings).x + offset.x
                    let h = paper.aim - (amount - 0.5) * stock.densityRange
                    let t = min(max(0, (h + 1.5) * (1023 / 4)), 1023)
                    let i = min(1022, Int(t))
                    let start = (grade.rawValue + 1) * 1024 + i
                    let a = Float(Float16(paper.densities[start]))
                    let b = Float(Float16(paper.densities[start + 1]))
                    let expected = Float(Float16(pow(10, -(a + (t - Float(i)) * (b - a)))))
                    let patch = response.sample(rgb, baseStops: 0)
                    #expect(patch.rgb == RGB(repeating: expected) && !patch.clamped)
                    offsets.append(offset)
                    let y = (RGB(repeating: expected) * Rec2020.luma).sum()
                    lightness.append(y > 0.008856 ? 116 * cbrt(y) - 16 : 903.3 * y)
                }
                let batch = PrintPatchBatch(resolvedStock: stock, baseSettings: settings, burn: 0, offsets: offsets, toneTables: [])
                let curve = batch.evaluate(samples: [rgb], weights: [1], bases: [])
                #expect(curve.sumL == lightness && curve.sumC.allSatisfy { $0 == 0 })
            }
        }
    }

    @Test func sceneLogEncodingSaturatesBeforeANonUnitNegativeLookup() throws {
        let wide = try LUT3D.parseCube("DOMAIN_MIN -1 -1 -1\nDOMAIN_MAX 2 2 2\n" + LUT3D.identity(size: 5).cubeText(title: "Wide"))
        let stock = Stock(id: "wide", displayName: "Wide", status: "synthetic", boxSpeed: 400,
                          densityRange: 2, negative: wide, print: .identity(size: 9))
        let settings = DevelopSettings(ratedAt: 284)
        let response = try PrintPatchResponse(stock: stock, settings: settings)
        for rgb in [RGB.zero, RGB(-1, 0, -2), RGB(65, 70, 90), RGB(0.1, 0.18, 0.7)] {
            let expected = stock.print.storedSample(storedDye(rgb, stock, settings) + settings.printOffset(for: stock))
            #expect(response.sample(rgb, baseStops: 0).rgb == expected)
            response.withFastSample { sample in
                #expect(sample(rgb, 0).rgb == expected)
            }
        }
    }

    @Test func widerPrintDomainStillClipsDyesAtZeroAndOne() throws {
        let print = try LUT3D.parseCube("DOMAIN_MIN -1 -1 -1\nDOMAIN_MAX 2 2 2\n" + LUT3D.identity(size: 2).cubeText(title: "Wide"))
        let encoding = LogEncoding(stopsBelowMidGray: 22, stopsAboveMidGray: 6)
        let stock = Stock(id: "wide", displayName: "Wide", status: "synthetic", boxSpeed: 400, densityRange: 1,
                          negative: .identity(size: 9, encoding: encoding), print: print)
        let rgb = RGB(0, 0.0625, 0.18)
        for exposure: Float in [-10, 0, 10] {
            let settings = DevelopSettings(printExposure: exposure)
            let response = try PrintPatchResponse(stock: stock, settings: settings)
            let patch = response.sample(rgb, baseStops: 0)
            let amounts = storedDye(rgb, stock, settings) + settings.printOffset(for: stock)
            #expect(patch.rgb == print.storedSample(amounts.clamped(lowerBound: .zero, upperBound: .one)))
            #expect(patch.clamped == (exposure != 0))
        }
    }

    @Test func anActiveInvalidToneStillFailsBeforeSampling() {
        let stock = ToyStock.make(size: 5)
        #expect(throws: PrintToneError.invalidValues) {
            try PrintPatchResponse(stock: stock, settings: DevelopSettings(tone: PrintTone(burn: -1)))
        }
        #expect(throws: PrintToneError.unsupportedVersion("future")) {
            try PrintPatchResponse(stock: stock, settings: DevelopSettings(tone: PrintTone(burn: 1, version: "future")))
        }
    }
}
