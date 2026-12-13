import Foundation
import Testing
@testable import ArgentCore

/// The constants are data with a version: written by `scripts/presence/emit_constants.py` from the inputs in Git, read as the fit
/// scripts read them.
@Suite struct PresenceConstantsTests {
    private static let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    /// The generator's output for `version`, from the repository's `.venv` where there is one and the system's python3 otherwise: it
    /// needs no package, and both give the same bytes.
    private static func generated(_ version: String) throws -> String {
        let venv = root.appendingPathComponent(".venv/bin/python")
        let process = Process()
        process.executableURL = FileManager.default.isExecutableFile(atPath: venv.path) ? venv : URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = ["-I", root.appendingPathComponent("scripts/presence/emit_constants.py").path, version]
        let output = Pipe(), errors = Pipe()
        process.standardOutput = output
        process.standardError = errors
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        let failure = errors.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        #expect(process.terminationStatus == 0, "\(String(decoding: failure, as: UTF8.self))")
        return String(decoding: data, as: UTF8.self)
    }

    @Test func rerunningTheGeneratorReproducesEveryCommittedVersion() throws {
        for constants in PresenceConstants.all {
            let file = Self.root.appendingPathComponent("Sources/ArgentCore/Film/PresenceConstants+\(constants.version).swift")
            let committed = try String(contentsOf: file, encoding: .utf8)
            #expect(try Self.generated(constants.version) == committed, "\(constants.version): run emit_constants.py again")
        }
    }

    private static func distance(_ a: SIMD3<Float>, _ b: SIMD3<Float>) -> Float {
        let d = a - b
        return max(abs(d.x), abs(d.y), abs(d.z))
    }

    @Test func everyVersionIsWellFormed() {
        #expect(PresenceConstants.named(Presence.currentVersion) != nil)
        #expect(Set(PresenceConstants.all.map(\.version)).count == PresenceConstants.all.count)
        for c in PresenceConstants.all {
            let laws = [c.clarity.positive.strength, c.clarity.negative.strength, c.texture.positive.strength, c.texture.negative.strength,
                        c.dehaze.kappa, c.dehaze.hazeShare, c.dehaze.hazePower]
            for law in laws {
                #expect(law.magnitudes.first == 0 && law.magnitudes.last == 100 && law.magnitudes.count == law.values.count)
                #expect(zip(law.magnitudes, law.magnitudes.dropFirst()).allSatisfy { $0 < $1 })
            }
            for side in [c.clarity.positive, c.clarity.negative, c.texture.positive, c.texture.negative] {
                #expect(side.weight.values.count == PresenceConstants.ToneWeight.lightness.count && side.strength.at(0) == 0)
            }
            #expect(c.clarity.positive.strength.at(100) > 0 && c.clarity.negative.strength.at(-100) < 0)
            #expect(c.dehaze.kappa.at(0) == 0 && c.dehaze.hazeShare.at(0) == 0)
            #expect((0.0001...1).contains(c.dehaze.minimumTransmission) && c.detailLimitStops > 0)
            let v = c.vibrance
            for x in [SIMD3<Float>(1, 0, 0), SIMD3(0, 1, 0), SIMD3(0.2, 0.5, 0.9)] {
                let back = v.fromProPhoto.applied(to: v.toProPhoto.applied(to: x))
                #expect(Self.distance(back, x) < 1e-6)
            }
            // Oklab's M1 is scaled so a grey has no hue: ProPhoto's white reaches LMS (1, 1, 1).
            #expect(Self.distance(v.proPhotoToLMS.applied(to: SIMD3(1, 1, 1)), SIMD3(1, 1, 1)) < 1e-6)
            #expect(v.strength(for: "kodak-portra-400") == v.strengths["kodak-portra-400"] ?? v.defaultStrength)
        }
    }

    /// `np.interp` on `|v|`: the knots themselves, a straight line between, the ends held.
    @Test func lawsReadAsTheFitScriptsInterpolate() throws {
        let c = try #require(PresenceConstants.named("2026-11-11-1"))
        let positive = c.clarity.positive.strength, negative = c.clarity.negative.strength
        #expect(positive.at(25) == 0.1744 && positive.at(100) == 0.7077 && positive.at(0) == 0)
        #expect(abs(positive.at(37.5) - (0.1744 + 0.3739) / 2) < 1e-6)
        #expect(abs(positive.at(10) - 0.1744 * 0.4) < 1e-6)
        #expect(negative.at(-50) == -0.3987 && negative.at(50) == -0.3987)
        #expect(c.dehaze.hazePower.at(0) == c.dehaze.hazePower.values[0] && c.dehaze.hazePower.at(5) == c.dehaze.hazePower.values[0])
        #expect(c.dehaze.kappa.at(150) == c.dehaze.kappa.values.last)
        let weight = c.clarity.positive.weight
        #expect(weight.at(lightness: 50) == weight.values[5] && weight.at(lightness: -5) == weight.values[0])
        #expect(weight.at(lightness: 120) == weight.values[10])
        #expect(abs(weight.at(lightness: 45) - (weight.values[4] + weight.values[5]) / 2) < 1e-6)
    }

    /// V3's six fitted strengths stay in `2026-11-11-1` and `2026-11-23-1` (validate/colour/report.md, section 3.1); `2026-11-23-1`
    /// adds the eight newer stocks' rule-derived strengths (test-baselines-20261123.noindex/vibrance/current-bake-chroma-ratios.json),
    /// while `2026-11-11-1` leaves them at the default 1 and 1 so recipes saved on it render the same. Seven of the eight lie below
    /// the chroma ratios the rule was fitted on, and where its value did not cut the chroma-ratio error on the 20 held-out frames the
    /// stock keeps 1 for that sign: the negative strength of the three tungsten stocks, whose rule values (1.40, 1.33 and 1.22) raised
    /// the error at -100 from 93.1 to 99.2, 70.1 to 81.9 and 62.9 to 67.7 percent, and Cinema 500's positive, whose 0.99 changed nothing
    /// (measured 2026-11-23, `method.json`'s `heldOut`).
    @Test func novemberStrengthsStayAtTheirRecordedValues() throws {
        let current = try #require(PresenceConstants.named("2026-11-23-1")).vibrance
        let expected: [String: PresenceConstants.Vibrance.Strength] = [
            "cinestill-800t": .init(positive: 1.16, negative: 1),
            "fujifilm-c200": .init(positive: 1.29, negative: 1.53),
            "fujifilm-pro-400h": .init(positive: 1.28, negative: 1.52),
            "fujifilm-superia-400": .init(positive: 1.32, negative: 1.55),
            "kodak-colorplus-200": .init(positive: 1.65, negative: 1.89),
            "kodak-ektar-100": .init(positive: 1.77, negative: 2),
            "kodak-gold-200": .init(positive: 1.74, negative: 1.96),
            "kodak-portra-160": .init(positive: 1.41, negative: 1.61),
            "kodak-portra-160-natural": .init(positive: 1.30, negative: 1.54),
            "kodak-portra-400": .init(positive: 1.45, negative: 1.72),
            "kodak-portra-800": .init(positive: 1.46, negative: 1.74),
            "kodak-ultramax-400": .init(positive: 1.64, negative: 1.92),
            "kodak-vision3-500t": .init(positive: 1.10, negative: 1),
            "kodak-vision3-500t-cinema": .init(positive: 1, negative: 1),
        ]
        #expect(current.strengths.count == 14)
        for (stockID, strength) in expected {
            #expect(current.strength(for: stockID) == strength, "\(stockID)")
        }
        #expect(current.strength(for: LightCompilerBaselineTests.toyStock().id) == .init(positive: 1, negative: 1))
        #expect(current.strength(for: "argent-neutral") == .init(positive: 1, negative: 1))

        let legacy = try #require(PresenceConstants.named("2026-11-11-1")).vibrance
        #expect(legacy.strengths.count == 6)
        for stockID in expected.keys where legacy.strengths[stockID] == nil {
            #expect(legacy.strength(for: stockID) == .init(positive: 1, negative: 1), "2026-11-11-1 keeps default strength for \(stockID)")
        }
    }

    @Test func remeasuredStrengthsKeepTheOtherLawsAndTheRecordedVersion() throws {
        let previous = try #require(PresenceConstants.named("2026-11-23-1"))
        let current = try #require(PresenceConstants.named("2026-12-12-1"))
        let v = current.vibrance
        #expect(current.texture == previous.texture && current.clarity == previous.clarity)
        #expect(current.dehaze == previous.dehaze && current.saturation == previous.saturation)
        #expect(v.positive == previous.vibrance.positive && v.negative == previous.vibrance.negative)
        #expect(v.strengths.count == 15)
        #expect(v.strength(for: "argent-neutral") == .init(positive: 1.11, negative: 1.20))
        #expect(v.strength(for: "kodak-portra-400") == .init(positive: 1.24, negative: 1.34))
        #expect(v.strength(for: "fujifilm-pro-400h").positive == previous.vibrance.strength(for: "fujifilm-pro-400h").positive)
        #expect(v.strength(for: "kodak-portra-160-natural").negative == 1)
        #expect(v.strength(for: LightCompilerBaselineTests.toyStock().id) == .init(positive: 1, negative: 1))
        for url in LightCompilerBaselineTests.bakedStocks {
            let stock = try Stock.load(from: url)
            #expect(v.strengths[stock.id] != nil, "\(stock.id) needs a measured strength")
        }
        for c in [previous, current] {
            let edit = try Presence([.vibrance: 20], version: c.version)
            let restored = try JSONDecoder().decode(Presence.self, from: JSONEncoder().encode(edit))
            for value: Float in [-100, -50, -15, 25, 100] {
                let step = try restored.setting(.vibrance, to: value)
                let constants = try PresenceConstants.required(step.version)
                let neutral = try PresencePrint.parameters(step, constants: constants, stockID: "argent-neutral")
                let unit = try PresencePrint.parameters(step, constants: constants, stockID: "unknown")
                let strength = c.vibrance.strength(for: "argent-neutral")
                #expect(step.version == c.version)
                if value > 0 { #expect(neutral.gainAmplitude == unit.gainAmplitude * strength.positive) }
                else if value == -100 && c.version == current.version {
                    #expect(neutral.keep == unit.keep / (strength.negative * 1.16))
                    #expect(neutral.keepPower == 1.2)
                    #expect(unit.keepPower == previous.vibrance.negative.q)
                } else {
                    #expect(neutral.keep == unit.keep / strength.negative)
                    #expect(neutral.keepPower == unit.keepPower)
                }
            }
        }
    }

    @Test func strongerNegativeVibranceNeverAddsSaturation() throws {
        let fit = try #require(PresenceConstants.named("2026-12-12-1")), v = fit.vibrance
        let old = try #require(PresenceConstants.named("2026-11-23-1"))
        let samples: [Float] = [0.002, 0.01, 0.1, 0.3, 0.5, 0.75, 0.95, 1]
        let colors = samples.map { v.fromProPhoto.applied(to: 0.4 * SIMD3<Float>(1, 1 - 0.5 * $0, 1 - $0)) }
        for stock in v.strengths.keys.sorted() + ["unlisted"] {
            var last = samples
            for amount in 1...100 {
                let edit = try Presence([.vibrance: -Float(amount)], version: fit.version)
                let q = try PresencePrint.parameters(edit, constants: fit, stockID: stock)
                if stock == "unlisted" {
                    #expect(q.keep == old.vibrance.negative.c)
                    #expect(q.keepPower == old.vibrance.negative.q)
                } else if amount <= 50 {
                    #expect(q.keep == v.negative.c / v.strength(for: stock).negative)
                    #expect(q.keepPower == v.negative.q)
                }
                for i in colors.indices {
                    let result = PresencePrint.applying(to: colors[i], parameters: q)
                    let p = v.toProPhoto.applied(to: result)
                    let saturation = (p.max() - p.min()) / p.max()
                    #expect(saturation >= 0 && saturation <= last[i] + 1e-6, "\(stock) at −\(amount), S = \(samples[i])")
                    last[i] = saturation
                }
            }
        }
    }

    @Test func aChangedStrengthImprovesTheValidationErrorForItsSign() throws {
        struct Record: Decodable {
            struct Stock: Decodable {
                let validation: [String: [String: Double]]
            }
            struct Limit: Decodable {
                struct Comparison: Decodable {
                    let basePercent, endPercent, baseChroma, endChroma: Double
                }
                let validation: [String: Comparison]
            }
            let negativeLimit: Limit
            let stocks: [String: Stock]
        }
        let file = Self.root.appendingPathComponent("scripts/presence/2026-12-12-1/method.json")
        let study = try JSONDecoder().decode(Record.self, from: Data(contentsOf: file))
        let records = study.stocks, limit = study.negativeLimit.validation
        let old = try #require(PresenceConstants.named("2026-11-23-1")).vibrance
        let current = try #require(PresenceConstants.named("2026-12-12-1")).vibrance
        #expect(Set(records.keys) == Set(current.strengths.keys))
        #expect(Set(limit.keys) == Set(records.keys))
        #expect(limit.values.reduce(0.0) { $0 + $1.endChroma - $1.baseChroma } < 0)
        for (stock, record) in records {
            let endpoint = try #require(limit[stock])
            #expect(endpoint.endPercent < endpoint.basePercent, "\(stock) −100")
            let before = old.strength(for: stock), after = current.strength(for: stock)
            for v in [-100, 50, 100] {
                let a = v > 0 ? before.positive : before.negative
                let b = v > 0 ? after.positive : after.negative
                let samples = try #require(record.validation[String(v)])
                let baseline = try #require(samples[String(format: "%.2f", a)])
                let measured = try #require(samples[String(format: "%.2f", b)])
                let unit = try #require(samples["1.00"])
                #expect(measured <= min(baseline, unit), "\(stock) \(v)")
                if v == -100 { #expect(endpoint.endPercent < min(baseline, unit), "\(stock) endpoint") }
                if a != b { #expect(measured < baseline, "\(stock) \(v)") }
            }
        }
    }

    @Test func theChromaRatioRuleGivesTheNovemberStrengths() throws {
        let legacyStocks = Set(try #require(PresenceConstants.named("2026-11-11-1")).vibrance.strengths.keys)
        let twoDecimals = 0.005
        for constants in [PresenceConstants.v2026_11_11_1, .v2026_11_23_1] {
            let method = Self.root.appendingPathComponent("scripts/presence/\(constants.version)/method.json")
            let json = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: method)) as? [String: Any])
            let strength = try #require((json["vibrance"] as? [String: Any])?["strength"] as? [String: Any])
            let rule = try #require(strength["rule"] as? [String: Any]), ratios = try #require(rule["chromaRatio"] as? [String: Double])
            let vibrance = constants.vibrance
            #expect(Set(ratios.keys) == Set(vibrance.strengths.keys), "\(constants.version)")
            // The held-out check on the stocks added since V3: a sign is kept at 1 exactly where the rule's strength did not cut the
            // chroma-ratio error, at -100 for the negative sign and at both +50 and +100 for the positive.
            let heldOut = strength["heldOut"] as? [String: Any] ?? [:]
            let keptAtOne = heldOut["keptAtOne"] as? [String: Any] ?? [:]
            for (stock, values) in heldOut["ratioErrorPercent"] as? [String: [String: [String: Double]]] ?? [:] {
                func cut(_ value: String) throws -> Bool { try #require(values[value]?["atRule"]) < (try #require(values[value]?["atOne"])) }
                let kept = keptAtOne[stock] as? [String: Any] ?? [:]
                #expect((kept["negative"] != nil) == !(try cut("-100")), "\(constants.version) \(stock) negative")
                #expect((kept["positive"] != nil) == !(try cut("50") && cut("100")), "\(constants.version) \(stock) positive")
            }
            for (sign, read) in [("positive", \PresenceConstants.Vibrance.Strength.positive), ("negative", \.negative)] {
                let fit = try #require(rule[sign] as? [String: Double])
                let slope = try #require(fit["slope"]), intercept = try #require(fit["intercept"]), worst = try #require(fit["leaveOneOutMax"])
                for (stock, c) in ratios {
                    let listed = Double(try #require(vibrance.strengths[stock])[keyPath: read])
                    // A sign the held-out check turned down keeps 1, and the file still says what the rule gave it.
                    if let kept = (keptAtOne[stock] as? [String: Any])?[sign] as? [String: Double] {
                        #expect(listed == Double(vibrance.defaultStrength[keyPath: read]), "\(constants.version) \(stock) \(sign) keeps the default")
                        #expect(abs(slope * c + intercept - (try #require(kept["rule"]))) <= twoDecimals, "\(constants.version) \(stock) \(sign)'s rule value")
                        continue
                    }
                    let limit = legacyStocks.contains(stock) ? worst + twoDecimals : twoDecimals
                    #expect(abs(slope * c + intercept - listed) <= limit, "\(constants.version) \(stock) \(sign)")
                }
            }
        }
    }

    /// A frame saved under `2026-11-11-1` renders Vibrance on a newer stock with default strength 1 and 1, while a frame under
    /// `2026-11-23-1` renders it with that stock's measured strength.
    @Test func printParametersKeepLegacyDefaultStrengthOnNewerStocks() throws {
        let legacy = try #require(PresenceConstants.named("2026-11-11-1"))
        let current = try #require(PresenceConstants.named("2026-11-23-1"))
        let toy = LightCompilerBaselineTests.toyStock().id
        for stockID in ["kodak-colorplus-200", "fujifilm-pro-400h", "kodak-vision3-500t-cinema"] {
            let legacyPos = try PresencePrint.parameters(try Presence([.vibrance: 50], version: legacy.version), constants: legacy, stockID: stockID)
            let toyPos = try PresencePrint.parameters(try Presence([.vibrance: 50], version: legacy.version), constants: legacy, stockID: toy)
            let currentPos = try PresencePrint.parameters(try Presence([.vibrance: 50], version: current.version), constants: current, stockID: stockID)
            #expect(legacyPos.gainAmplitude == toyPos.gainAmplitude, "\(stockID) +50 under 2026-11-11-1")
            let expectedPos = toyPos.gainAmplitude * current.vibrance.strength(for: stockID).positive
            #expect(abs(currentPos.gainAmplitude - expectedPos) <= 1e-6, "\(stockID) +50 under 2026-11-23-1")

            let legacyNeg = try PresencePrint.parameters(try Presence([.vibrance: -50], version: legacy.version), constants: legacy, stockID: stockID)
            let toyNeg = try PresencePrint.parameters(try Presence([.vibrance: -50], version: legacy.version), constants: legacy, stockID: toy)
            let currentNeg = try PresencePrint.parameters(try Presence([.vibrance: -50], version: current.version), constants: current, stockID: stockID)
            #expect(legacyNeg.keep == toyNeg.keep, "\(stockID) -50 under 2026-11-11-1")
            let expectedNeg = toyNeg.keep / current.vibrance.strength(for: stockID).negative
            #expect(abs(currentNeg.keep - expectedNeg) <= 1e-6, "\(stockID) -50 under 2026-11-23-1")
        }
    }

    /// The band's field follows the fit's `texture_band`: half the full-size frame, capped at the decode, the radius in full-size
    /// pixels.
    @Test func texturesFieldFollowsTheDecode() throws {
        let texture = try #require(PresenceConstants.named("2026-11-11-1")).texture
        let cases: [(decode: Int, field: Int, radius: Int)] = [(7008, 3504, 10), (4912, 3504, 10), (2190, 2190, 6), (960, 960, 3)]
        for item in cases {
            let field = texture.field(decodeLongSide: item.decode, fullLongSide: 7008)
            #expect(field.fieldLongSide == item.field && field.radius(fieldLong: field.fieldLongSide) == item.radius, "\(item.decode)")
            #expect(field.epsilon == 0.25 && field.coefficientRadiusShare == 0.5)
        }
        #expect(texture.field(decodeLongSide: 20, fullLongSide: 24).fieldLongSide == 16)
    }
}
