import Foundation
import Testing
@testable import ArgentCore

@Suite struct DevelopSettingsTests {
    @Test func ratedAtBelowBoxSpeedAddsExposure() {
        #expect(DevelopSettings(ratedAt: 200).exposureStops(boxSpeed: 400) == 1)
        #expect(DevelopSettings(ratedAt: 800).exposureStops(boxSpeed: 400) == -1)
        #expect(DevelopSettings(ratedAt: 400).exposureStops(boxSpeed: 400) == 0)
        #expect(DevelopSettings().exposureStops(boxSpeed: 400) == 0)
    }

    @Test func printOffsetIsLog10OfTwoPerStopOverTheRange() {
        let stop = Float(log10(2.0)) / 3
        let diagonal = PrintExposureMap(densityRange: 3, exposurePerUnit: SIMD3(repeating: 1))
        let overall = DevelopSettings(printExposure: 1).printOffset(diagonal)
        #expect(max(abs(overall.x - stop), abs(overall.y - stop), abs(overall.z - stop)) < 1e-6)

        let balanced = DevelopSettings(labBalance: SIMD3(1, 0, -2), printExposure: 0.5).printOffset(diagonal)
        #expect(abs(balanced.x - 1.5 * stop) < 1e-6)
        #expect(abs(balanced.y - 0.5 * stop) < 1e-6)
        #expect(abs(balanced.z - -1.5 * stop) < 1e-6)
    }

    @Test func printOffsetDividesByTheStocksExposurePerUnit() {
        let perUnit = SIMD3<Float>(0.5, 0.8, 2)
        let settings = DevelopSettings(labBalance: SIMD3(1, 0, -2), printExposure: 0.5)
        let offset = settings.printOffset(PrintExposureMap(densityRange: 2.5, exposurePerUnit: perUnit))
        let stop = Float(log10(2.0)) / 2.5
        #expect(abs(offset.x - 1.5 * stop / 0.5) < 1e-6)
        #expect(abs(offset.y - 0.5 * stop / 0.8) < 1e-6)
        #expect(abs(offset.z - -1.5 * stop / 2) < 1e-6)
    }

    @Test func defaultSettingsLeaveTheFilmAlone() {
        let settings = DevelopSettings()
        #expect(settings.exposureStops(boxSpeed: 400) == 0)
        #expect(settings.printOffset(PrintExposureMap(densityRange: 3, exposurePerUnit: SIMD3(repeating: 1))) == .zero)
        #expect(settings.printOffset(for: ToyStock.make()) == .zero)
        #expect(settings.printOffset(PrintExposureMapTests.crossTalk) == .zero)
    }
}

@Suite struct StockLoadingTests {
    @Test func repeatedStockViewsShareOnlyTheirOwnRevisionAndVariants() throws {
        let process = ProcessVariant(id: "push", displayName: "Push", provenance: "test",
                                     densityRange: 1.8, negative: .identity(size: 3))
        let paper = PrintMediumVariant(id: "paper", displayName: "Paper", medium: .reflection,
                                       print: .identity(size: 3), exposurePerUnit: SIMD3(repeating: 1))
        func load() -> Stock {
            Stock(id: "film", displayName: "Film", status: "test", boxSpeed: 400, densityRange: 2.4,
                  negative: .identity(size: 3), print: .identity(size: 3), manifestSchema: 3,
                  processVariants: [process], printVariants: [paper])
        }
        func views(of stock: Stock) throws -> [Stock] {
            try [stock, stock.resolved(processID: process.id, printMediumID: nil),
                 stock.resolved(processID: nil, printMediumID: paper.id),
                 stock.resolved(processID: process.id, printMediumID: paper.id)]
        }
        let first = load()
        let keys = try views(of: first).map(\.cacheID)
        let repeated = try views(of: first).map(\.cacheID)
        let reloaded = try views(of: load()).map(\.cacheID)
        #expect(Set(keys).count == 4)
        #expect(keys == repeated)
        #expect(Set(keys).isDisjoint(with: reloaded))
    }

    @Test func loadsWhatTheBakeToolWrites() throws {
        let directory = try ToyStock.write(size: 9, binary: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let stock = try Stock.load(from: directory)
        #expect(stock.id == "toy")
        #expect(stock.status == "synthetic")
        #expect(stock.boxSpeed == 400)
        #expect(stock.densityRange == 3)
        #expect(stock.exposurePerUnit == ToyStock.exposurePerUnit)
        #expect(stock.negative.size == 9 && stock.print.size == 9)
        #expect(stock.negative.encoding == LogEncoding())
        #expect(stock.negative.encoding.stopsAboveMidGray == 5)

        let expected = ToyStock.lut(size: 9, ToyStock.negative)
        #expect(stock.negative.values == expected.values)
    }

    @Test func fallsBackToTheCubeWhenTheBinaryFileIsMissing() throws {
        let directory = try ToyStock.write(size: 9)
        defer { try? FileManager.default.removeItem(at: directory) }

        let stock = try Stock.load(from: directory)
        #expect(stock.exposurePerUnit == ToyStock.exposurePerUnit)
        let expected = ToyStock.lut(size: 9, ToyStock.negative)
        for (a, b) in zip(stock.negative.values, expected.values) {
            #expect(abs(a - b) < 1e-5)
        }
    }

    @Test func fallsBackToATabSeparatedCube() throws {
        let directory = try ToyStock.write(size: 9)
        defer { try? FileManager.default.removeItem(at: directory) }
        let spaced = try Stock.load(from: directory)
        for name in ["negative.cube", "print.cube"] {
            let url = directory.appendingPathComponent(name)
            try String(contentsOf: url, encoding: .utf8).replacingOccurrences(of: " ", with: "\t")
                .write(to: url, atomically: true, encoding: .utf8)
        }

        let tabbed = try Stock.load(from: directory)
        #expect(tabbed.negative.values == spaced.negative.values)
        #expect(tabbed.print.values == spaced.print.values)
    }

    @Test func fallsBackToACRLFCube() throws {
        let directory = try ToyStock.write(size: 2)
        defer { try? FileManager.default.removeItem(at: directory) }
        let lf = try Stock.load(from: directory)
        for name in ["negative.cube", "print.cube"] {
            let url = directory.appendingPathComponent(name)
            try String(contentsOf: url, encoding: .utf8).replacingOccurrences(of: "\n", with: "\r\n")
                .write(to: url, atomically: true, encoding: .utf8)
        }

        let crlf = try Stock.load(from: directory)
        #expect(crlf.negative.values == lf.negative.values)
        #expect(crlf.print.values == lf.print.values)
    }

    @Test func prefersTheBinaryFileOverTheCube() throws {
        let directory = try ToyStock.write(size: 9, binary: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        for name in ["negative.cube", "print.cube"] {
            try "LUT_3D_SIZE 9\nnot a number\n".write(to: directory.appendingPathComponent(name),
                                                       atomically: true, encoding: .utf8)
        }

        let stock = try Stock.load(from: directory)
        #expect(stock.print.values == ToyStock.lut(size: 9, ToyStock.print).values)
    }

    @Test func aBrokenBinaryFileIsAnErrorNotAFallback() throws {
        let directory = try ToyStock.write(size: 9, binary: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let binary = directory.appendingPathComponent("print.lut3d")
        try Data(contentsOf: binary).prefix(100).write(to: binary)

        #expect(throws: StockError.self) { try Stock.load(from: directory) }
    }

    @Test func loadsASchema1ManifestWithUnitExposurePerUnit() throws {
        let directory = try ToyStock.write(manifest: ToyStock.manifest(schema: 1))
        defer { try? FileManager.default.removeItem(at: directory) }

        let stock = try Stock.load(from: directory)
        #expect(stock.exposurePerUnit == SIMD3<Float>(repeating: 1))
        #expect(stock.negative.size == 9)
    }

    @Test func readsTheFilmTheStockModelsApartFromItsName() throws {
        var manifest = ToyStock.manifest()
        manifest["displayName"] = "Portra 400"
        manifest["modelledFilm"] = "Kodak Portra 400"
        manifest["status"] = "datasheet"
        let directory = try ToyStock.write(manifest: manifest)
        defer { try? FileManager.default.removeItem(at: directory) }
        let stock = try Stock.load(from: directory)
        #expect(stock.displayName == "Portra 400" && stock.modelledFilm == "Kodak Portra 400")
        #expect(stock.afterLine == "After Kodak Portra 400: Argent's model of the film, built from its published datasheet.")

        for film in [nil, NSNull(), ""] as [Any?] {
            var other = ToyStock.manifest()
            other["modelledFilm"] = film
            let folder = try ToyStock.write(manifest: other)
            defer { try? FileManager.default.removeItem(at: folder) }
            let unnamed = try Stock.load(from: folder)
            #expect(unnamed.displayName == "Toy" && unnamed.modelledFilm == nil && unnamed.afterLine == nil)
        }
    }

    @Test func readsTheLogEncodingFromTheManifest() throws {
        var manifest = ToyStock.manifest()
        manifest["negative"] = [
            "file": "negative.cube", "size": 9,
            "logEncoding": ["stopsBelowMidGray": 6, "stopsAboveMidGray": 6, "midGray": 0.2],
        ]
        let directory = try ToyStock.write(manifest: manifest)
        defer { try? FileManager.default.removeItem(at: directory) }

        let stock = try Stock.load(from: directory)
        #expect(stock.negative.encoding == LogEncoding(stopsBelowMidGray: 6, stopsAboveMidGray: 6, midGray: 0.2))
    }

    @Test func rejectsAMissingManifest() throws {
        let empty = FileManager.default.temporaryDirectory.appendingPathComponent("argent-empty-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: empty) }
        #expect(throws: StockError.self) { try Stock.load(from: empty) }
    }

    @Test func rejectsAnUnknownSchema() throws {
        for schema in [0, 4] {
            var manifest = ToyStock.manifest()
            manifest["schema"] = schema
            let directory = try ToyStock.write(manifest: manifest)
            defer { try? FileManager.default.removeItem(at: directory) }
            #expect(throws: StockError.self, "schema \(schema)") { try Stock.load(from: directory) }
        }
    }

    @Test func rejectsASizeThatDisagreesWithTheCube() throws {
        var manifest = ToyStock.manifest(size: 9)
        manifest["print"] = ["file": "print.cube", "size": 17, "exposurePerUnit": ToyStock.exposurePerUnitList]
        let directory = try ToyStock.write(size: 9, manifest: manifest)
        defer { try? FileManager.default.removeItem(at: directory) }
        let error = #expect(throws: StockError.self) { try Stock.load(from: directory) }
        guard case .sizeMismatch = error else { Issue.record("expected sizeMismatch, got \(String(describing: error))"); return }
    }

    @Test func rejectsASizeThatDisagreesWithTheBinary() throws {
        var manifest = ToyStock.manifest(size: 9)
        manifest["print"] = ["file": "print.cube", "binary": "print.lut3d", "size": 17,
                             "exposurePerUnit": ToyStock.exposurePerUnitList]
        let directory = try ToyStock.write(size: 9, manifest: manifest, binary: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let error = #expect(throws: StockError.self) { try Stock.load(from: directory) }
        guard case .sizeMismatch = error else { Issue.record("expected sizeMismatch, got \(String(describing: error))"); return }
    }

    @Test func rejectsASchema2ManifestWithoutExposurePerUnit() throws {
        var manifest = ToyStock.manifest()
        manifest["print"] = ["file": "print.cube", "binary": "print.lut3d", "size": 9]
        let directory = try ToyStock.write(manifest: manifest, binary: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let error = #expect(throws: StockError.self) { try Stock.load(from: directory) }
        guard case .badValue(let what) = error, what.contains("exposurePerUnit") else {
            Issue.record("expected a badValue naming exposurePerUnit, got \(String(describing: error))")
            return
        }
    }

    @Test func rejectsNonPositiveDensityRangeAndBoxSpeed() throws {
        for (key, value) in [("densityRange", 0.0), ("boxSpeed", -400.0)] {
            var manifest = ToyStock.manifest()
            manifest[key] = value
            let directory = try ToyStock.write(manifest: manifest)
            defer { try? FileManager.default.removeItem(at: directory) }
            #expect(throws: StockError.self, "\(key) = \(value)") { try Stock.load(from: directory) }
        }
    }

    @Test func rejectsABadExposurePerUnit() throws {
        for values in [[0.8, 0.8], [0.8, 0, 0.8], [0.8, -1, 0.8]] as [[Double]] {
            var manifest = ToyStock.manifest()
            manifest["print"] = ["file": "print.cube", "size": 9, "exposurePerUnit": values]
            let directory = try ToyStock.write(manifest: manifest)
            defer { try? FileManager.default.removeItem(at: directory) }
            #expect(throws: StockError.self, "exposurePerUnit \(values)") { try Stock.load(from: directory) }
        }
    }

    @Test func rejectsInvalidHalationBeforeItCanReachTheGPU() throws {
        let invalid: [(String, Double)] = [("strength", -0.01), ("greenShare", -0.1),
                                          ("greenShare", 1.1), ("radiusMicrometres", 0),
                                          ("radiusMicrometres", -180)]
        for (key, value) in invalid {
            var manifest = ToyStock.manifest()
            var halation = ["strength": 0.015, "greenShare": 0.25, "radiusMicrometres": 180.0]
            halation[key] = value
            manifest["halation"] = halation
            let directory = try ToyStock.write(manifest: manifest)
            defer { try? FileManager.default.removeItem(at: directory) }
            let error = #expect(throws: StockError.self, "\(key) = \(value)") { try Stock.load(from: directory) }
            guard case .badValue(let what) = error else {
                Issue.record("expected badValue, got \(String(describing: error))")
                continue
            }
            #expect(what.contains("halation"))
        }
    }

    @Test func loadsEnabledHalationAndAcceptsTheBakesDisabledZeroRadius() throws {
        for strength in [0.0, 0.015] {
            var manifest = ToyStock.manifest()
            manifest["halation"] = ["strength": strength, "greenShare": 0.25,
                                    "radiusMicrometres": strength > 0 ? 180.0 : 0.0]
            let directory = try ToyStock.write(manifest: manifest)
            defer { try? FileManager.default.removeItem(at: directory) }
            let stock = try Stock.load(from: directory)
            if strength == 0 {
                #expect(stock.halation == nil)
            } else {
                #expect(stock.halation == Stock.Halation(strength: 0.015, greenShare: 0.25, radiusMicrometres: 180))
            }
        }
    }

    @Test func rejectsFilesOutsideTheStockFolder() throws {
        for (key, file) in [("file", "../negative.cube"), ("binary", "../negative.lut3d")] {
            var manifest = ToyStock.manifest()
            var negative = manifest["negative"] as! [String: Any]
            negative[key] = file
            manifest["negative"] = negative
            let directory = try ToyStock.write(manifest: manifest, binary: true)
            defer { try? FileManager.default.removeItem(at: directory) }
            #expect(throws: StockError.self, "\(key) \(file)") { try Stock.load(from: directory) }
        }
    }

    @Test func loadsABinaryStockMuchFasterThanTheCube() throws {
        let directory = try ToyStock.write(size: 65, manifest: ToyStock.manifest(size: 65), binary: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let clock = ContinuousClock()

        var start = clock.now
        let fromBinary = try Stock.load(from: directory)
        let binaryMilliseconds = (clock.now - start).milliseconds

        for name in ["negative.lut3d", "print.lut3d"] {
            try FileManager.default.removeItem(at: directory.appendingPathComponent(name))
        }
        start = clock.now
        let fromCube = try Stock.load(from: directory)
        let cubeMilliseconds = (clock.now - start).milliseconds

        print(String(format: "MEASURE 65^3 stock load: binary %.1f ms, cube %.1f ms", binaryMilliseconds, cubeMilliseconds))
        #expect(fromBinary.negative.size == 65 && fromCube.negative.size == 65)
        #expect(binaryMilliseconds < cubeMilliseconds)
        for (a, b) in zip(fromBinary.print.values, fromCube.print.values) where abs(a - b) >= 1e-5 {
            Issue.record("binary and cube tables differ: \(a) versus \(b)")
            break
        }
    }

    @Test func readsOptionalCanisterColorCharacterLineAndSpecPresence() throws {
        var manifest = ToyStock.manifest()
        manifest["id"] = "user-warm-gold"
        manifest["displayName"] = "Warm Gold"
        manifest["canisterColor"] = [0.85, 0.65, 0.30]
        manifest["characterLine"] = "  warm shadows, golden highlights  "
        let directory = try ToyStock.write(manifest: manifest, binary: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try Data("{}".utf8).write(to: directory.appendingPathComponent(Stock.specFileName))

        let stock = try Stock.load(from: directory, origin: .userBuilt)
        #expect(stock.origin == .userBuilt)
        #expect(stock.isUserStock)
        #expect(stock.hasSpec)
        #expect(stock.canisterColor == Stock.CanisterColor(red: 0.85, green: 0.65, blue: 0.30))
        #expect(stock.characterLine == "warm shadows, golden highlights")
    }

    @Test func rejectsOutOfRangeCanisterColor() throws {
        for badColor in [[1.2, 0.5, 0.5], [-0.1, 0.5, 0.5], [0.5, 0.5]] {
            var manifest = ToyStock.manifest()
            manifest["canisterColor"] = badColor
            let directory = try ToyStock.write(manifest: manifest)
            defer { try? FileManager.default.removeItem(at: directory) }
            #expect(throws: StockError.self) { try Stock.load(from: directory) }
        }
    }

    @Test func writesAndReloadsASchema2StockFolder() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("argent-write-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }

        let grain = GrainTable(amounts: [[0.1, 0.1, 0.1], [0.9, 0.9, 0.9]],
                               sigma48: [[0.01, 0.012, 0.015], [0.02, 0.022, 0.025]])
        let halation = Stock.Halation(strength: 0.02, greenShare: 0.3, radiusMicrometres: 160)
        let original = Stock(
            id: "user-roundtrip",
            displayName: "Roundtrip 400",
            status: "custom",
            boxSpeed: 400,
            densityRange: 3.1,
            exposurePerUnit: SIMD3<Float>(1.1, 1.0, 0.95),
            negative: LUT3D.identity(size: 5),
            print: LUT3D.identity(size: 5),
            grain: grain,
            halation: halation,
            origin: .userImported,
            canisterColor: Stock.CanisterColor(red: 0.4, green: 0.6, blue: 0.8),
            characterLine: "cool midtones, crisp shadows"
        )
        try original.write(to: directory)

        let loaded = try Stock.load(from: directory, origin: .userImported)
        #expect(loaded.id == original.id)
        #expect(loaded.displayName == original.displayName)
        #expect(loaded.status == original.status)
        #expect(loaded.boxSpeed == original.boxSpeed)
        #expect(loaded.densityRange == original.densityRange)
        #expect(loaded.exposurePerUnit == original.exposurePerUnit)
        #expect(loaded.grain == original.grain)
        #expect(loaded.halation == original.halation)
        #expect(loaded.canisterColor == original.canisterColor)
        #expect(loaded.characterLine == original.characterLine)
        #expect(!loaded.hasSpec)
        #expect(loaded.negative.size == 5 && loaded.print.size == 5)
    }
}
