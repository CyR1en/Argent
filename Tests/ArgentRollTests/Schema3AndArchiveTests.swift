import ArgentCore
import CryptoKit
import Foundation
import Testing
@testable import ArgentRoll

/// A schema 3 stock folder written from a manifest dictionary, so a test can break one field at a time: a layer-log
/// negative on an `ARGLUT3D` v2 domain, a reflection print, a push process, a softer paper and a projection print film,
/// every schema 3 block, and `assets` with the SHA-256 of each LUT.
enum Schema3Fixture {
    static let size = 3
    static let domainMin = SIMD3<Float>(repeating: -12)
    static let domainMax = SIMD3<Float>(repeating: 11)

    static func values(_ seed: Float) -> [Float] {
        (0..<(size * size * size * 3)).map { index in min(1, max(0, seed + Float(index % 17) / 20)) }
    }

    /// A layer-log Negative LUT: raw stops `[-12, +11]` in its v2 trailer.
    static func negative(_ seed: Float, min: SIMD3<Float> = domainMin, max: SIMD3<Float> = domainMax) throws -> LUT3D {
        try LUT3D.parseBinary(binaryV2(values: values(seed), min: min, max: max),
                              encoding: LogEncoding(stopsBelowMidGray: 12, stopsAboveMidGray: 11, midGray: 0.18))
    }

    static func print(_ seed: Float) throws -> LUT3D { try LUT3D(size: size, values: values(seed)) }

    static func binaryV2(values: [Float], min: SIMD3<Float>, max: SIMD3<Float>) -> Data {
        var data = LUT3D.binaryMagic
        withUnsafeBytes(of: UInt32(2).littleEndian) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: UInt32(size).littleEndian) { data.append(contentsOf: $0) }
        for value in values + [min.x, min.y, min.z, max.x, max.y, max.z] {
            withUnsafeBytes(of: value.bitPattern.littleEndian) { data.append(contentsOf: $0) }
        }
        return data
    }

    static func files() throws -> [String: Data] {
        [
            "negative.lut3d": try negative(0.1).binaryData(),
            "print.lut3d": try print(0.05).binaryData(),
            "push1-negative.lut3d": try negative(0.2).binaryData(),
            "endura.lut3d": try print(0.15).binaryData(),
            "vision-2383.lut3d": try print(0.25).binaryData(),
        ]
    }

    static func manifest(id: String, assets: [String: String]) -> [String: Any] {
        let identity: [[Double]] = [[1, 0, 0], [0, 1, 0], [0, 0, 1]]
        return [
            "schema": 3, "id": id, "displayName": "Schema Three", "modelledFilm": "Synthetic 400", "status": "datasheet",
            "boxSpeed": 400, "densityRange": 2.5, "emulationRevision": "2026-12-06-1",
            "negative": [
                "file": "negative.cube", "binary": "negative.lut3d", "size": size, "coordinateSpace": "layerLog",
                "exposureEncoding": ["stopsBelowMidGray": 12, "stopsAboveMidGray": 11, "midGray": 0.18],
                "exposureTransform": [
                    "matrix": [[0.9, 0.08, 0.02], [0.05, 0.9, 0.05], [0.01, 0.09, 0.9]],
                    "softFloorEpsilon": 0.02, "nativeReferenceGray": [1.367, 0.865, 0.478],
                ],
            ],
            "print": ["file": "print.cube", "binary": "print.lut3d", "size": size, "exposurePerUnit": [0.8, 0.82, 0.79],
                      "medium": "reflection"],
            "grain": ["amounts": [[0, 0, 0], [0.5, 0.5, 0.5], [1, 1, 1]],
                      "sigma48": [[0.01, 0.01, 0.02], [0.008, 0.008, 0.016], [0.006, 0.006, 0.012]]],
            "halation": ["strength": 0.015, "greenShare": 0.25, "radiusMicrometres": 180,
                         "greenShareMode": "transportFraction", "thresholdStops": 2.5,
                         "ringWeights": [0.1, 0.2, 0.3, 0.2, 0.1, 0.1], "baseThicknessMicrometres": 122],
            "optics": ["turbidity": ["sigmaUm": [3, 4, 5], "wideWeight": [0.2, 0.2, 0.25], "wideRatio": 2.5],
                       "adjacency": ["gain": [0.3, 0.3, 0.2], "radiusUm": [20, 25, 30], "narrowRatio": 0.35]],
            "structuralGrain": ["modelVersion": 1, "positiveToeLaw": "gammaQuantile", "bandCloudDiametersUm": [8, 24],
                                "fineVarianceShare48": [0.5377, 0.55, 0.6], "densityKnotsNet": [0, 0.5, 1.5],
                                "fogSigma48": [0.001, 0.001, 0.002]],
            "captureResponse": [
                "nativeIlluminant": "D55",
                "illuminants": [
                    "D55": ["displayName": "Daylight", "matrix": identity, "targetGain": [1, 1, 1], "cameraGray": [1, 1, 1]],
                    "tungsten-3200": ["displayName": "Tungsten 3200 K", "matrix": [[0.95, 0.05, 0], [0.02, 0.96, 0.02], [0, 0.1, 0.9]],
                                      "targetGain": [1.367, 0.865, 0.478], "cameraGray": [1.5, 1, 0.55]],
                ],
            ],
            "processVariants": [[
                "id": "push1", "displayName": "Push +1", "provenance": "Kodak E-4040", "densityRange": 2.7,
                "negative": ["file": "push1-negative.cube", "binary": "push1-negative.lut3d", "size": size],
                "grain": ["amounts": [[0, 0, 0], [1, 1, 1]], "sigma48": [[0.012, 0.012, 0.024], [0.008, 0.008, 0.016]]],
            ]],
            "printVariants": [
                ["id": "endura", "displayName": "Portra Endura", "medium": "reflection", "file": "endura.cube",
                 "binary": "endura.lut3d", "size": size, "exposurePerUnit": [0.7, 0.72, 0.69], "enlargerGlare": 0.003],
                ["id": "vision-2383", "displayName": "Vision 2383", "medium": "projection",
                 "modelledPrint": "Kodak VISION Color Print Film 2383", "file": "vision-2383.cube",
                 "binary": "vision-2383.lut3d", "size": size, "exposurePerUnit": [0.91, 0.83, 0.82]],
            ],
            "bake": ["captureIlluminantKelvin": 3200],
            "assets": assets,
        ]
    }

    /// Writes the fixture into `folder`, letting `edit` change its manifest after the assets are hashed.
    @discardableResult
    static func write(id: String = "user-schema-three", to folder: URL,
                      edit: (inout [String: Any]) -> Void = { _ in }) throws -> URL {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var assets: [String: String] = [:]
        for (name, data) in try files() {
            try data.write(to: folder.appendingPathComponent(name))
            assets[name] = Stock.sha256Hex(data)
        }
        var manifest = manifest(id: id, assets: assets)
        edit(&manifest)
        try JSONSerialization.data(withJSONObject: manifest, options: [.sortedKeys])
            .write(to: folder.appendingPathComponent(Stock.manifestName))
        return folder
    }

    /// `manifest[path]` set to `value`, `nil` removing it, through nested objects.
    static func set(_ manifest: inout [String: Any], _ path: [String], _ value: Any?) {
        guard let key = path.first else { return }
        if path.count == 1 {
            manifest[key] = value
            return
        }
        var nested = manifest[key] as? [String: Any] ?? [:]
        set(&nested, Array(path.dropFirst()), value)
        manifest[key] = nested
    }

    /// A legacy schema 2 stock as a bundle writes it.
    static func legacy(id: String, kelvin: Float?, seed: Float = 0.1) throws -> Stock {
        Stock(id: id, displayName: "Legacy", modelledFilm: "Synthetic 400", status: "datasheet", boxSpeed: 400,
              densityRange: 2.5, exposurePerUnit: SIMD3(0.8, 0.82, 0.79), negative: try print(seed), print: try print(0.05),
              grain: GrainTable(amounts: [[0, 0, 0], [1, 1, 1]], sigma48: [[0.01, 0.01, 0.02], [0.006, 0.006, 0.012]]),
              halation: Stock.Halation(strength: 0.015, greenShare: 0.25, radiusMicrometres: 180),
              captureIlluminantKelvin: kelvin)
    }
}

/// Schema 3 manifests, resolved-look digests, the legacy revision archive, schema 3 user stock archives, and the recipe
/// versions a film look requires.
@Suite enum Schema3AndArchiveTests {}

private func scratch(_ label: String) throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("argent-\(label)-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

/// The digest as `Stock.digest` computed it at `Recipe` v22, kept here to prove schema 1 and 2 digests never move.
private func v22Digest(_ stock: Stock) -> String {
    var hash = SHA256()
    hash.update(data: stock.negative.binaryData())
    hash.update(data: stock.print.binaryData())
    let numbers = [stock.boxSpeed, stock.densityRange, stock.exposurePerUnit.x, stock.exposurePerUnit.y, stock.exposurePerUnit.z]
    numbers.withUnsafeBufferPointer { hash.update(bufferPointer: UnsafeRawBufferPointer($0)) }
    if stock.hasSpec {
        let encoding = stock.negative.encoding
        let values = [encoding.stopsBelowMidGray, encoding.stopsAboveMidGray, encoding.midGray]
        hash.update(data: Data("builder-log-encoding-v1".utf8))
        values.withUnsafeBufferPointer { hash.update(bufferPointer: UnsafeRawBufferPointer($0)) }
    }
    if let grain = stock.grain {
        hash.update(data: Data("grain".utf8))
        let rows = zip(grain.amounts, grain.sigma48).flatMap { $0 + $1 }
        rows.withUnsafeBufferPointer { hash.update(bufferPointer: UnsafeRawBufferPointer($0)) }
    }
    if let halation = stock.halation {
        hash.update(data: Data("halation".utf8))
        let values = [halation.strength, halation.greenShare, halation.radiusMicrometres]
        values.withUnsafeBufferPointer { hash.update(bufferPointer: UnsafeRawBufferPointer($0)) }
    }
    if let monochrome = stock.monochrome {
        hash.update(data: Data("silver-v1:\(monochrome.rawValue)".utf8))
        let weights = MonochromeFilter.allCases.flatMap { filter -> [Float] in
            let w = monochrome.weights(for: filter)
            return [w.x, w.y, w.z]
        }
        weights.withUnsafeBufferPointer { hash.update(bufferPointer: UnsafeRawBufferPointer($0)) }
    }
    if stock.monochromeGrain { hash.update(data: Data("monochrome-grain-v1".utf8)) }
    return hash.finalize().map { String(format: "%02x", $0) }.joined()
}

extension Schema3AndArchiveTests {
    @Suite struct Schema3ManifestTests {
        @Test func schema1And2LoadExactlyAsBefore() throws {
            let folder = try scratch("schema2")
            defer { try? FileManager.default.removeItem(at: folder) }
            let written = try Schema3Fixture.legacy(id: "kodak-legacy", kelvin: 3200)
            try written.write(to: folder)
            let manifest = try #require(JSONSerialization.jsonObject(
                with: Data(contentsOf: folder.appendingPathComponent(Stock.manifestName))) as? [String: Any])
            #expect(manifest["schema"] as? Int == 2 && manifest["assets"] == nil && manifest["emulationRevision"] == nil)
            let stock = try Stock.load(from: folder)
            #expect(stock.manifestSchema == 2 && stock.emulationRevision == nil)
            #expect(stock.negativeCoordinateSpace == .sceneLog && stock.exposureTransform == nil)
            #expect(stock.printMedium == .reflection && stock.processVariants.isEmpty && stock.printVariants.isEmpty)
            #expect(stock.halation == Stock.Halation(strength: 0.015, greenShare: 0.25, radiusMicrometres: 180))
            #expect(stock.halation?.greenShareMode == .returnRatio && stock.halation?.thresholdStops == 2.5)
            #expect(stock.captureIlluminantKelvin == 3200 && stock.sourceDirectory == folder)
            #expect(stock.declaredAssetFiles == ["negative.cube", "negative.lut3d", "print.cube", "print.lut3d"])

            // Schema 1: cubes only, no exposurePerUnit.
            let schema1 = try scratch("schema1")
            defer { try? FileManager.default.removeItem(at: schema1) }
            try written.negative.cubeText(title: "n").write(to: schema1.appendingPathComponent("negative.cube"), atomically: true, encoding: .utf8)
            try written.print.cubeText(title: "p").write(to: schema1.appendingPathComponent("print.cube"), atomically: true, encoding: .utf8)
            let legacyManifest: [String: Any] = [
                "schema": 1, "id": "kodak-one", "displayName": "One", "status": "synthetic", "boxSpeed": 100, "densityRange": 2,
                "negative": ["file": "negative.cube", "size": Schema3Fixture.size,
                             "logEncoding": ["stopsBelowMidGray": 8, "stopsAboveMidGray": 5, "midGray": 0.18]],
                "print": ["file": "print.cube", "size": Schema3Fixture.size],
                // Schema 3's fields mean nothing to schema 1 and 2, which never read them.
                "emulationRevision": "ignored", "processVariants": "not even a list",
            ]
            try JSONSerialization.data(withJSONObject: legacyManifest).write(to: schema1.appendingPathComponent(Stock.manifestName))
            let one = try Stock.load(from: schema1)
            #expect(one.manifestSchema == 1 && one.exposurePerUnit == SIMD3(repeating: 1) && one.emulationRevision == nil)
        }

        @Test func loadsEverySchema3Block() throws {
            let folder = try Schema3Fixture.write(to: try scratch("schema3"))
            defer { try? FileManager.default.removeItem(at: folder) }
            let stock = try Stock.load(from: folder)
            #expect(stock.manifestSchema == 3 && stock.emulationRevision == "2026-12-06-1")
            #expect(stock.negativeCoordinateSpace == .layerLog)
            #expect(stock.negative.encoding == LogEncoding(stopsBelowMidGray: 12, stopsAboveMidGray: 11, midGray: 0.18))
            // The v2 trailer's domain survives exactly, and the binary is byte for byte the asset.
            #expect(stock.negative.domainMin == Schema3Fixture.domainMin && stock.negative.domainMax == Schema3Fixture.domainMax)
            #expect(Stock.sha256Hex(stock.negative.binaryData()) == stock.assetDigests["negative.lut3d"])

            let transform = try #require(stock.exposureTransform)
            // Row-major in the manifest, applied as rows.
            #expect(transform.row(0) == SIMD3(0.9, 0.08, 0.02) && transform.row(2) == SIMD3(0.01, 0.09, 0.9))
            #expect(transform.column(0) == SIMD3(0.9, 0.05, 0.01))
            #expect(transform.apply(SIMD3(1, 0, 0)) == SIMD3(0.9, 0.05, 0.01))
            #expect(transform.rows == [[0.9, 0.08, 0.02], [0.05, 0.9, 0.05], [0.01, 0.09, 0.9]])
            #expect(transform.softFloorEpsilon == 0.02 && transform.nativeReferenceGray == SIMD3(1.367, 0.865, 0.478))

            let halation = try #require(stock.halation)
            #expect(halation.greenShareMode == .transportFraction && halation.thresholdStops == 2.5)
            #expect(halation.ringWeights?.count == 6 && halation.baseThicknessMicrometres == 122)
            #expect(stock.optics?.turbidity.sigmaUm == SIMD3(3, 4, 5) && stock.optics?.adjacency.narrowRatio == 0.35)
            #expect(stock.structuralGrain?.densityKnotsNet == [0, 0.5, 1.5] && stock.structuralGrain?.modelVersion == 1)
            #expect(stock.captureResponse?.nativeIlluminant == "D55" && stock.captureResponse?.illuminants.count == 2)
            #expect(stock.captureResponse?.illuminants["tungsten-3200"]?.targetGain == SIMD3(1.367, 0.865, 0.478))
            #expect(stock.captureIlluminantKelvin == 3200 && stock.printMedium == .reflection)
            #expect(stock.processVariants.map(\.id) == ["push1"] && stock.printVariants.map(\.id) == ["endura", "vision-2383"])
            #expect(stock.processVariants[0].negative.domainMax == Schema3Fixture.domainMax)
            #expect(stock.printVariants[0].enlargerGlare == 0.003 && stock.printVariants[1].medium == .projection)
            #expect(Set(stock.declaredAssetFiles).isSuperset(of: stock.assetDigests.keys))
            #expect(stock.declaredAssetFiles.contains("push1-negative.cube"))

            // Resolving swaps in the variant's tables and keeps the rest.
            let pushed = try stock.resolved(processID: "push1", printMediumID: "vision-2383")
            #expect(pushed.densityRange == 2.7 && pushed.negative.binaryData() == stock.processVariants[0].negative.binaryData())
            #expect(pushed.grain == stock.processVariants[0].grain)
            #expect(pushed.print.binaryData() == stock.printVariants[1].print.binaryData())
            #expect(pushed.exposurePerUnit == SIMD3(0.91, 0.83, 0.82) && pushed.printMedium == .projection)
            #expect(pushed.modelledPrint == "Kodak VISION Color Print Film 2383")
            #expect(pushed.resolvedProcessID == "push1" && pushed.resolvedPrintMediumID == "vision-2383")
            #expect(try pushed.resolved(processID: "push1", printMediumID: "vision-2383").digest == pushed.digest)
            #expect(throws: StockError.self) { try pushed.resolved(processID: nil, printMediumID: "endura") }
            #expect(throws: StockError.self) { try stock.resolved(processID: "push9", printMediumID: nil) }
            #expect(throws: StockError.self) { try stock.resolved(processID: nil, printMediumID: "glossy") }
        }

        @Test func writesAndReloadsASchema3StockWithTheSameDigest() throws {
            let source = try Schema3Fixture.write(to: try scratch("schema3-source"))
            let copy = try scratch("schema3-copy")
            defer {
                try? FileManager.default.removeItem(at: source)
                try? FileManager.default.removeItem(at: copy)
            }
            let stock = try Stock.load(from: source)
            try stock.write(to: copy)
            let reloaded = try Stock.load(from: copy)
            #expect(reloaded.digest == stock.digest)
            for process in [nil, "push1"] {
                for medium in [nil, "endura", "vision-2383"] {
                    #expect(try reloaded.resolvedLookDigest(processID: process, printMediumID: medium)
                            == stock.resolvedLookDigest(processID: process, printMediumID: medium))
                }
            }
            #expect(Set(reloaded.assetDigests.keys) == Set(stock.assetDigests.keys))
        }

        /// Each break of the fixture's manifest or files, and what it breaks.
        private static let breaks: [(String, @Sendable (inout [String: Any]) -> Void)] = [
            ("no emulationRevision", { Schema3Fixture.set(&$0, ["emulationRevision"], nil) }),
            ("an empty emulationRevision", { Schema3Fixture.set(&$0, ["emulationRevision"], " ") }),
            ("an unknown coordinate space", { Schema3Fixture.set(&$0, ["negative", "coordinateSpace"], "sceneLinear") }),
            ("a non-unit-row matrix", { Schema3Fixture.set(&$0, ["negative", "exposureTransform", "matrix"],
                                                           [[1.2, 0, 0], [0, 1, 0], [0, 0, 1]]) }),
            ("a singular matrix", { Schema3Fixture.set(&$0, ["negative", "exposureTransform", "matrix"],
                                                       [[0.5, 0.5, 0], [0.5, 0.5, 0], [0, 0, 1]]) }),
            ("a two-row matrix", { Schema3Fixture.set(&$0, ["negative", "exposureTransform", "matrix"], [[1, 0, 0], [0, 1, 0]]) }),
            ("a negative soft floor", { Schema3Fixture.set(&$0, ["negative", "exposureTransform", "softFloorEpsilon"], -0.01) }),
            ("a zero native gray", { Schema3Fixture.set(&$0, ["negative", "exposureTransform", "nativeReferenceGray"], [1, 0, 1]) }),
            ("a layer-log negative without a transform", { Schema3Fixture.set(&$0, ["negative", "exposureTransform"], nil) }),
            ("a scene-log negative with a transform", { Schema3Fixture.set(&$0, ["negative", "coordinateSpace"], "sceneLog") }),
            ("an encoding that disagrees with the trailer", {
                Schema3Fixture.set(&$0, ["negative", "exposureEncoding", "stopsAboveMidGray"], 9) }),
            ("duplicate process ids", { manifest in
                let process = (manifest["processVariants"] as! [[String: Any]])[0]
                manifest["processVariants"] = [process, process]
            }),
            ("duplicate print ids", { manifest in
                let variant = (manifest["printVariants"] as! [[String: Any]])[0]
                manifest["printVariants"] = [variant, variant]
            }),
            ("a variant id with a path", { manifest in
                var variants = manifest["printVariants"] as! [[String: Any]]
                variants[0]["id"] = "../endura"
                manifest["printVariants"] = variants
            }),
            ("an unknown print medium", { manifest in
                var variants = manifest["printVariants"] as! [[String: Any]]
                variants[0]["medium"] = "metallic"
                manifest["printVariants"] = variants
            }),
            ("glare of one", { manifest in
                var variants = manifest["printVariants"] as! [[String: Any]]
                variants[0]["enlargerGlare"] = 1
                manifest["printVariants"] = variants
            }),
            ("a process without provenance", { manifest in
                var processes = manifest["processVariants"] as! [[String: Any]]
                processes[0]["provenance"] = ""
                manifest["processVariants"] = processes
            }),
            ("five ring weights", { Schema3Fixture.set(&$0, ["halation", "ringWeights"], [0.2, 0.2, 0.2, 0.2, 0.2]) }),
            ("a threshold out of range", { Schema3Fixture.set(&$0, ["halation", "thresholdStops"], 20) }),
            ("an unknown green share mode", { Schema3Fixture.set(&$0, ["halation", "greenShareMode"], "ratio") }),
            ("a zero base thickness", { Schema3Fixture.set(&$0, ["halation", "baseThicknessMicrometres"], 0) }),
            ("a wide weight over one", { Schema3Fixture.set(&$0, ["optics", "turbidity", "wideWeight"], [1.2, 0.2, 0.2]) }),
            ("a narrow ratio of one", { Schema3Fixture.set(&$0, ["optics", "adjacency", "narrowRatio"], 1) }),
            ("unordered density knots", { Schema3Fixture.set(&$0, ["structuralGrain", "densityKnotsNet"], [0, 1.5, 0.5]) }),
            ("unordered grain amounts", { Schema3Fixture.set(&$0, ["grain", "amounts"], [[0, 0, 0], [0.5, 0.6, 0.5], [1, 0.4, 1]]) }),
            ("a missing native illuminant", { Schema3Fixture.set(&$0, ["captureResponse", "nativeIlluminant"], "D65") }),
            ("an asset digest that does not match", { manifest in
                var assets = manifest["assets"] as! [String: String]
                assets["endura.lut3d"] = String(repeating: "0", count: 64)
                manifest["assets"] = assets
            }),
            ("a read file left out of assets", { manifest in
                var assets = manifest["assets"] as! [String: String]
                assets["endura.lut3d"] = nil
                manifest["assets"] = assets
            }),
            ("an asset outside the folder", { manifest in
                var assets = manifest["assets"] as! [String: String]
                assets["../endura.lut3d"] = assets["endura.lut3d"]
                manifest["assets"] = assets
            }),
            ("an uppercase digest", { manifest in
                var assets = manifest["assets"] as! [String: String]
                assets["endura.lut3d"] = assets["endura.lut3d"]!.uppercased()
                manifest["assets"] = assets
            }),
            ("a variant LUT outside the folder", { manifest in
                var variants = manifest["printVariants"] as! [[String: Any]]
                variants[0]["binary"] = "../endura.lut3d"
                manifest["printVariants"] = variants
            }),
        ]

        @Test func rejectsEveryBrokenSchema3Manifest() throws {
            for (label, edit) in Self.breaks {
                let folder = try Schema3Fixture.write(to: try scratch("schema3-broken"), edit: edit)
                defer { try? FileManager.default.removeItem(at: folder) }
                #expect(throws: StockError.self, "\(label)") { try Stock.load(from: folder) }
            }
        }

        @Test func rejectsALayerLogNegativeWithoutItsV2Domain() throws {
            let folder = try Schema3Fixture.write(to: try scratch("schema3-v1"))
            defer { try? FileManager.default.removeItem(at: folder) }
            // A v1 binary of the same table: unit domain, which a layer-log negative must not have.
            let v1 = try LUT3D(size: Schema3Fixture.size, values: Schema3Fixture.values(0.1)).binaryData()
            try v1.write(to: folder.appendingPathComponent("negative.lut3d"))
            var manifest = try #require(JSONSerialization.jsonObject(
                with: Data(contentsOf: folder.appendingPathComponent(Stock.manifestName))) as? [String: Any])
            var assets = manifest["assets"] as! [String: String]
            assets["negative.lut3d"] = Stock.sha256Hex(v1)
            manifest["assets"] = assets
            try JSONSerialization.data(withJSONObject: manifest).write(to: folder.appendingPathComponent(Stock.manifestName))
            #expect(throws: StockError.self) { try Stock.load(from: folder) }
        }
    }
}

extension Schema3AndArchiveTests {
    @Suite struct ResolvedLookDigestTests {
        @Test func legacyDigestIsFrozenForSchema1And2() throws {
            let folder = try scratch("legacy-digest")
            defer { try? FileManager.default.removeItem(at: folder) }
            let monochrome = try #require(MonochromeFilm.stocks.first)
            for stock in [try Schema3Fixture.legacy(id: "kodak-legacy", kelvin: nil), try Schema3Fixture.legacy(id: "kodak-legacy", kelvin: 3200),
                          monochrome] {
                #expect(stock.digest == v22Digest(stock) && stock.digest == stock.legacyDigest)
                #expect(try stock.lookDigest(for: DevelopSettings()) == stock.digest)
            }
            // A spec beside the manifest adds the builder's encoding, as it always did.
            let built = try Schema3Fixture.legacy(id: "user-built", kelvin: nil)
            try built.write(to: folder)
            try Data("{}".utf8).write(to: folder.appendingPathComponent(Stock.specFileName))
            let loaded = try Stock.load(from: folder)
            #expect(loaded.hasSpec && loaded.digest == v22Digest(loaded))
        }

        @Test func captureIlluminantSeparatesSchema3DigestsButNotTheFrozenLegacyOne() throws {
            let daylight = try Schema3Fixture.legacy(id: "kodak-legacy", kelvin: 5503)
            let tungsten = try Schema3Fixture.legacy(id: "kodak-legacy", kelvin: 3200)
            // Frozen: what recipes before schema 3 recorded, which the archive's manifest disambiguates.
            #expect(daylight.digest == tungsten.digest)
            #expect(try daylight.resolvedLookDigest() != tungsten.resolvedLookDigest())

            let folders = try (0..<2).map { _ in try scratch("kelvin") }
            defer { folders.forEach { try? FileManager.default.removeItem(at: $0) } }
            for (folder, kelvin) in zip(folders, [5503, 3200]) {
                try Schema3Fixture.write(to: folder) { Schema3Fixture.set(&$0, ["bake", "captureIlluminantKelvin"], kelvin) }
            }
            let schema3 = try folders.map { try Stock.load(from: $0) }
            #expect(schema3[0].digest != schema3[1].digest)
        }

        /// Where the native light's entry is the native transform, as every stock baked since 2026-12-08 has, choosing it
        /// is choosing no light: a frame's look resolves it to `nil`, and the digest and settings are the stock's own. The
        /// roll keeps it by id (`offeredFilmLook`), since a frame on another stock may render it. Where the entry is a fit of
        /// its own, as in the fixture and the archived 2026-12-06-schema3 stocks, the choice stays as it was.
        @Test func theNativeLightIsNoLightWhereItsEntryIsTheNativeTransform() throws {
            let root = try scratch("native-light")
            defer { try? FileManager.default.removeItem(at: root) }
            let current = try Stock.load(from: Schema3Fixture.write(to: root.appendingPathComponent("current")) {
                Schema3Fixture.set(&$0, ["captureResponse", "illuminants", "D55"], [
                    "displayName": "Daylight", "matrix": [[0.9, 0.08, 0.02], [0.05, 0.9, 0.05], [0.01, 0.09, 0.9]],
                    "targetGain": [1, 1, 1], "cameraGray": [1.367, 0.865, 0.478]])
            })
            let archived = try Stock.load(from: Schema3Fixture.write(to: root.appendingPathComponent("archived")))
            let choice = RollControls(captureIlluminantID: "D55")

            #expect(current.captureIlluminant("D55") == nil && current.captureIlluminant("tungsten-3200") == "tungsten-3200")
            #expect(try current.resolvedLookDigest(captureIlluminantID: "D55") == current.digest)
            #expect(choice.filmLook(for: current).captureIlluminantID == nil)
            #expect(choice.offeredFilmLook(for: current) == choice)
            let settings = choice.settings(for: current)
            #expect(settings.captureIlluminantID == nil && settings == RollControls().settings(for: current))
            #expect(try current.lookDigest(for: settings) == current.digest)
            #expect(RollControls(captureIlluminantID: "tungsten-3200").filmLook(for: current).captureIlluminantID == "tungsten-3200")

            #expect(archived.captureIlluminant("D55") == "D55")
            #expect(try archived.resolvedLookDigest(captureIlluminantID: "D55") != archived.digest)
            #expect(choice.filmLook(for: archived).captureIlluminantID == "D55")
            #expect(choice.settings(for: archived).captureIlluminantID == "D55")
        }

        @Test func schema3DigestCoversEveryChoiceAndRenderAffectingField() throws {
            let root = try scratch("digest")
            defer { try? FileManager.default.removeItem(at: root) }
            func load(_ edit: @escaping (inout [String: Any]) -> Void = { _ in }) throws -> Stock {
                try Stock.load(from: Schema3Fixture.write(to: root.appendingPathComponent(UUID().uuidString), edit: edit))
            }
            let stock = try load()
            let base = stock.digest
            #expect(base == (try stock.resolvedLookDigest()) && base != stock.legacyDigest)

            // Every choice moves it, and the resolved view's own digest is the choice's.
            let choices = [
                try stock.resolvedLookDigest(processID: "push1"),
                try stock.resolvedLookDigest(printMediumID: "endura"),
                try stock.resolvedLookDigest(printMediumID: "vision-2383"),
                try stock.resolvedLookDigest(processID: "push1", printMediumID: "endura"),
                try stock.resolvedLookDigest(filmFormat: .mm120),
                try stock.resolvedLookDigest(captureIlluminantID: "tungsten-3200"),
            ]
            #expect(Set(choices + [base]).count == choices.count + 1)
            #expect(try stock.resolved(processID: "push1", printMediumID: "endura").digest
                    == stock.resolvedLookDigest(processID: "push1", printMediumID: "endura"))
            var settings = DevelopSettings()
            settings.processID = "push1"
            settings.filmFormat = .mm120
            settings.captureIlluminantID = "tungsten-3200"
            #expect(try stock.lookDigest(for: settings)
                    == stock.resolvedLookDigest(processID: "push1", filmFormat: .mm120, captureIlluminantID: "tungsten-3200"))
            #expect(throws: StockError.self) { try stock.resolvedLookDigest(processID: "push9") }
            #expect(throws: StockError.self) { try stock.resolvedLookDigest(captureIlluminantID: "sodium") }
            #expect(throws: StockError.self) { try Schema3Fixture.legacy(id: "kodak-legacy", kelvin: nil).lookDigest(for: settings) }

            // Every render-affecting field moves it.
            let edits: [(String, (inout [String: Any]) -> Void)] = [
                ("optics", { Schema3Fixture.set(&$0, ["optics"], nil) }),
                ("optics gain", { Schema3Fixture.set(&$0, ["optics", "adjacency", "gain"], [0.3, 0.3, 0.3]) }),
                ("ring weights", { Schema3Fixture.set(&$0, ["halation", "ringWeights"], [0.1, 0.2, 0.3, 0.2, 0.1, 0.2]) }),
                ("halation threshold", { Schema3Fixture.set(&$0, ["halation", "thresholdStops"], 2.0) }),
                ("green share mode", { Schema3Fixture.set(&$0, ["halation", "greenShareMode"], "returnRatio") }),
                ("halation strength", { Schema3Fixture.set(&$0, ["halation", "strength"], 0.016) }),
                ("structural grain", { Schema3Fixture.set(&$0, ["structuralGrain", "fogSigma48"], [0.001, 0.001, 0.001]) }),
                ("exposure transform", { Schema3Fixture.set(&$0, ["negative", "exposureTransform", "softFloorEpsilon"], 0.03) }),
                ("native gray", { Schema3Fixture.set(&$0, ["negative", "exposureTransform", "nativeReferenceGray"], [1, 1, 1]) }),
                ("emulation revision", { Schema3Fixture.set(&$0, ["emulationRevision"], "2026-12-06-2") }),
                ("capture illuminant kelvin", { Schema3Fixture.set(&$0, ["bake", "captureIlluminantKelvin"], nil) }),
                ("native illuminant transform", { Schema3Fixture.set(&$0, ["captureResponse", "nativeIlluminant"], "tungsten-3200") }),
                ("print medium", { Schema3Fixture.set(&$0, ["print", "medium"], "projection") }),
                ("density range", { Schema3Fixture.set(&$0, ["densityRange"], 2.6) }),
                ("grain", { Schema3Fixture.set(&$0, ["grain"], nil) }),
            ]
            for (label, edit) in edits {
                #expect(try load(edit).digest != base, "\(label)")
            }
            // Display metadata and the id are not the look.
            let renamed = try load { manifest in
                manifest["id"] = "user-renamed"
                manifest["displayName"] = "Renamed"
                manifest["characterLine"] = "A different line"
            }
            #expect(renamed.digest == base)
            // An unselected variant's glare is not this look's; the selected one's is.
            let glare = try load { manifest in
                var variants = manifest["printVariants"] as! [[String: Any]]
                variants[0]["enlargerGlare"] = 0.004
                manifest["printVariants"] = variants
            }
            #expect(glare.digest == base)
            #expect(try glare.resolvedLookDigest(printMediumID: "endura") != stock.resolvedLookDigest(printMediumID: "endura"))
        }
    }
}

extension Schema3AndArchiveTests {
    @Suite struct StockArchiveTests {
        /// A bundle whose `kodak-test-400` was released as a legacy tungsten stock, archived, then rebaked to schema 3.
        private static func rebakedBundle() throws -> (root: URL, legacy: Stock, current: Stock) {
            let root = try scratch("bundle")
            let stocks = root.appendingPathComponent("Stocks", isDirectory: true)
            let folder = stocks.appendingPathComponent("kodak-test-400", isDirectory: true)
            try Schema3Fixture.legacy(id: "kodak-test-400", kelvin: 3200).write(to: folder)
            let legacy = try Stock.load(from: folder)
            try StockArchive.archive(stockAt: folder, into: stocks.appendingPathComponent("Archive"))
            try FileManager.default.removeItem(at: folder)
            try Schema3Fixture.write(id: "kodak-test-400", to: folder)
            return (root, legacy, try Stock.load(from: folder))
        }

        @Test func libraryLoadsTheRebakeAndTheArchiveKeepsTheReleasedRevision() throws {
            let (root, legacy, current) = try Self.rebakedBundle()
            defer { try? FileManager.default.removeItem(at: root) }
            let stocks = root.appendingPathComponent("Stocks")
            let library = StockLibrary.load(from: stocks)
            #expect(library.failures.isEmpty)
            #expect(library.stocks.map(\.id) == ["kodak-test-400"] && library.stocks[0].manifestSchema == 3)
            #expect(current.digest != legacy.digest)

            let archive = StockArchive.inferred(from: library.stocks)
            #expect(archive.roots.contains { $0.lastPathComponent == "Archive" })
            let archived = try #require(archive.revision(id: "kodak-test-400", digest: legacy.digest))
            #expect(archived.manifestSchema == 2 && archived.digest == legacy.digest)
            // The manifest keeps what the frozen digest leaves out.
            #expect(archived.captureIlluminantKelvin == 3200)
            #expect(archived.negative.binaryData() == legacy.negative.binaryData())
            #expect(archive.revision(id: "kodak-test-400", digest: current.digest) == nil)
            #expect(archive.revision(id: "kodak-test-400", digest: String(repeating: "a", count: 64)) == nil)
            #expect(archive.revision(id: "../kodak-test-400", digest: legacy.digest) == nil)
            #expect(archive.revision(id: "kodak-portra-400", digest: legacy.digest) == nil)

            // A revision folder named by a prefix of its digest is found by the full digest, and only by it.
            let revisions = stocks.appendingPathComponent("Archive/kodak-test-400")
            try FileManager.default.moveItem(at: revisions.appendingPathComponent(legacy.digest),
                                             to: revisions.appendingPathComponent(String(legacy.digest.prefix(16))))
            #expect(StockArchive.beside(stocks).revision(id: "kodak-test-400", digest: legacy.digest)?.digest == legacy.digest)
            // Archiving the same revision again is idempotent.
            let again = try scratch("again")
            defer { try? FileManager.default.removeItem(at: again) }
            try Schema3Fixture.legacy(id: "kodak-test-400", kelvin: 3200).write(to: again)
            let first = try StockArchive.archive(stockAt: again, into: root.appendingPathComponent("Other"))
            #expect(try StockArchive.archive(stockAt: again, into: root.appendingPathComponent("Other")) == first)
        }

        @Test func developerResolvesByIDAndDigestAndKeysRenderersByTheResolvedLook() throws {
            let (root, legacy, current) = try Self.rebakedBundle()
            defer { try? FileManager.default.removeItem(at: root) }
            let library = StockLibrary.load(from: root.appendingPathComponent("Stocks"))
            let digests = SourceDigests(settle: 0)
            let developer = try RollDeveloper(stocks: library.stocks, software: "Argent test",
                                              library: root.appendingPathComponent("recipes"), digests: digests,
                                              decoderChoices: DecoderChoices(route: .apple), recipeWriter: RecipeWriter(digests: digests))
            #expect(developer.digest(ofStock: "kodak-test-400") == current.digest)
            guard case .success(let installed) = developer.stock(id: "kodak-test-400", digest: current.digest),
                  case .success(let archived) = developer.stock(id: "kodak-test-400", digest: legacy.digest) else {
                Issue.record("both revisions should resolve")
                return
            }
            #expect(installed.manifestSchema == 3 && archived.manifestSchema == 2 && archived.captureIlluminantKelvin == 3200)
            #expect(developer.stock(id: "kodak-test-400", digest: String(repeating: "b", count: 64)).failureValue == .changed(hasArchive: true))
            #expect(developer.stock(id: "kodak-gone", digest: legacy.digest).failureValue == .notInstalled)

            // One renderer per (id, resolved look, render graph): the archived revision and a process are other tables.
            var pushed = DevelopSettings()
            pushed.processID = "push1"
            let first = try developer.renderer(for: installed, settings: DevelopSettings())
            #expect(try developer.renderer(for: installed, settings: DevelopSettings()) === first)
            _ = try developer.renderer(for: archived, settings: DevelopSettings())
            _ = try developer.renderer(for: installed, settings: pushed)
            let keys = developer.rendererKeys
            #expect(keys.count == 3 && Set(keys.map(\.stockID)) == ["kodak-test-400"])
            #expect(Set(keys.map(\.resolvedDigest)) == [current.digest, legacy.digest, try current.resolvedLookDigest(processID: "push1")])
            #expect(keys.allSatisfy { $0.renderGraphVersion == RenderGraph.version })
            #expect(throws: StockError.self) {
                var unknown = DevelopSettings()
                unknown.printMediumID = "glossy"
                _ = try developer.renderer(for: installed, settings: unknown)
            }
        }

        @Test func aRecipeOnAnArchivedRevisionDevelopsPastTheStockCheck() async throws {
            let (root, legacy, _) = try Self.rebakedBundle()
            defer { try? FileManager.default.removeItem(at: root) }
            let library = StockLibrary.load(from: root.appendingPathComponent("Stocks"))
            let raw = root.appendingPathComponent("DSC1.ARW")
            try Data("raw stand-in; any attempt to decode it fails".utf8).write(to: raw)
            let frame = Frame(id: 0, url: raw, info: ARWFrameInfo())
            func job(_ digest: String) throws -> RollDeveloper.Job {
                var recipe = Recipe(frame: frame, byteCount: RecipeStore.byteCount(of: raw), stock: legacy, stockDigest: digest,
                                    roll: RollControls(), own: FrameControls())
                recipe.raw.sha256 = try RecipeStore.sha256(of: raw)
                recipe.editRevision = 1
                return RollDeveloper.Job(frame: frame, recipe: recipe)
            }
            let digests = SourceDigests(settle: 0)
            let developer = try RollDeveloper(stocks: library.stocks, software: "Argent test",
                                              library: root.appendingPathComponent("recipes"), digests: digests,
                                              decoderChoices: DecoderChoices(route: .apple), recipeWriter: RecipeWriter(digests: digests))
            let outcomes = await developer.develop([try job(legacy.digest)], to: root, output: OutputSettings())
            guard case .failed(let reason) = try #require(outcomes.first) else {
                Issue.record("the stand-in raw cannot decode, so the develop fails after the stock resolves")
                return
            }
            #expect(!reason.contains("the stock changed") && !reason.contains("not installed"), "\(reason)")

            let missing = String(repeating: "c", count: 64)
            let gone = await developer.develop([try job(missing)], to: root, output: OutputSettings())
            #expect(gone == [.failed("DSC1: the stock changed and the revision it was made with (\(missing.prefix(12))) is not archived; develop again to use its current version")])
        }
    }
}

extension Schema3AndArchiveTests {
    /// Archived revisions whose folders hold their manifest and only the files no bundled stock holds, as
    /// `scripts/stock-archive.py` bundles them: every other declared asset is read from a bundled stock by its SHA-256.
    @Suite struct SharedArchiveAssetTests {
        static let id = "kodak-test-400"

        /// A bundle whose `kodak-test-400` was rebaked to a revision that changed only its manifest, and the released
        /// revision filed beside it as its manifest alone.
        private static func manifestOnlyBundle() throws -> (root: URL, released: Stock, folder: URL) {
            let root = try scratch("shared-assets")
            let stocks = root.appendingPathComponent("Stocks", isDirectory: true)
            let released = try Stock.load(from: Schema3Fixture.write(id: id, to: root.appendingPathComponent("released")))
            try Schema3Fixture.write(id: id, to: stocks.appendingPathComponent(id)) { manifest in
                Schema3Fixture.set(&manifest, ["emulationRevision"], "2026-12-08-1")
            }
            let folder = stocks.appendingPathComponent("Archive/\(id)/\(released.digest)", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: root.appendingPathComponent("released/\(Stock.manifestName)"),
                                             to: folder.appendingPathComponent(Stock.manifestName))
            return (root, released, folder)
        }

        /// `name` in `folder` holds `data`, its manifest declaring it, as a later bake writes a LUT it changed.
        private static func rebake(_ name: String, to data: Data, in folder: URL, declaring: Bool = true) throws {
            try data.write(to: folder.appendingPathComponent(name))
            guard declaring else { return }
            let url = folder.appendingPathComponent(Stock.manifestName)
            var manifest = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
            var assets = try #require(manifest["assets"] as? [String: String])
            assets[name] = Stock.sha256Hex(data)
            manifest["assets"] = assets
            try JSONSerialization.data(withJSONObject: manifest, options: [.sortedKeys]).write(to: url)
        }

        private static func luts(_ stock: Stock) -> [Data] {
            [stock.negative.binaryData(), stock.print.binaryData()] + stock.processVariants.map { $0.negative.binaryData() }
                + stock.printVariants.map { $0.print.binaryData() }
        }

        private static func assetError(_ load: () throws -> Stock) -> String? {
            do {
                _ = try load()
                return nil
            } catch StockError.assetMismatch(let file, _) {
                return file
            } catch {
                return "\(error)"
            }
        }

        private static func developer(_ stocks: [Stock], in root: URL) throws -> RollDeveloper {
            let digests = SourceDigests(settle: 0)
            return try RollDeveloper(stocks: stocks, software: "Argent test", library: root.appendingPathComponent("recipes"),
                                     digests: digests, decoderChoices: DecoderChoices(route: .apple),
                                     recipeWriter: RecipeWriter(digests: digests))
        }

        @Test func aRevisionOfItsManifestAloneReadsEveryLUTFromTheBundledStockByItsDigest() throws {
            let (root, released, folder) = try Self.manifestOnlyBundle()
            defer { try? FileManager.default.removeItem(at: root) }
            let stocks = root.appendingPathComponent("Stocks")
            #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == [Stock.manifestName])

            // Alone it is no stock.
            #expect(Self.assetError { try Stock.load(from: folder) } != nil)
            #expect(StockArchive(roots: [stocks.appendingPathComponent("Archive")]).revision(id: Self.id, digest: released.digest) == nil)

            // Beside the bundled stocks it is the released revision, read from the bundled stock's bytes.
            let beside = StockArchive.beside(stocks)
            #expect(beside.sharedAssets.map(\.lastPathComponent) == [Self.id])
            let archived = try #require(beside.revision(id: Self.id, digest: released.digest))
            #expect(archived.digest == released.digest && archived.emulationRevision == "2026-12-06-1")
            #expect(Self.luts(archived) == Self.luts(released))

            // As the app finds it: beside the library's bundled stocks, and through the developer.
            let library = StockLibrary.load(from: stocks)
            #expect(library.failures.isEmpty && library.stocks.map(\.emulationRevision) == ["2026-12-08-1"])
            let inferred = StockArchive.inferred(from: library.stocks)
            #expect(inferred.sharedAssets.map(\.lastPathComponent) == [Self.id])
            #expect(inferred.revision(id: Self.id, digest: released.digest)?.digest == released.digest)
            let developer = try Self.developer(library.stocks, in: root)
            guard case .success(let developed) = developer.stock(id: Self.id, digest: released.digest) else {
                Issue.record("the developer should resolve the manifest-only revision")
                return
            }
            #expect(developed.digest == released.digest)
        }

        @Test func aBundledLUTThatNoLongerMatchesTheRevisionIsNeverReadInItsPlace() throws {
            let (root, released, folder) = try Self.manifestOnlyBundle()
            defer { try? FileManager.default.removeItem(at: root) }
            let stocks = root.appendingPathComponent("Stocks")
            let bundled = stocks.appendingPathComponent(Self.id)
            let changed = try Schema3Fixture.negative(0.3).binaryData()

            // A later bake changes the negative, its manifest declaring the new bytes: the revision's are gone.
            try Self.rebake("negative.lut3d", to: changed, in: bundled)
            let current = try Stock.load(from: bundled)
            #expect(current.negative.binaryData() == changed)
            let archive = StockArchive.beside(stocks)
            #expect(Self.assetError { try Stock.load(from: folder, sharedAssets: archive.sharedAssets) } == "negative.lut3d")
            #expect(archive.revision(id: Self.id, digest: released.digest) == nil)
            let developer = try Self.developer([current], in: root)
            #expect(developer.stock(id: Self.id, digest: released.digest).failureValue == .changed(hasArchive: true))

            // Nor are a bundled file's bytes taken on its manifest's word: one changed under its old digest is passed over.
            try Self.rebake("negative.lut3d", to: released.negative.binaryData(), in: bundled)
            try Self.rebake("negative.lut3d", to: changed, in: bundled, declaring: false)
            #expect(Self.assetError { try Stock.load(from: folder, sharedAssets: archive.sharedAssets) } == "negative.lut3d")

            // The bundle step keeps the file the bundled stocks no longer hold, and the revision loads from it again.
            try released.negative.binaryData().write(to: folder.appendingPathComponent("negative.lut3d"))
            let restored = try #require(StockArchive.beside(stocks).revision(id: Self.id, digest: released.digest))
            #expect(restored.digest == released.digest && Self.luts(restored) == Self.luts(released))
        }

        @Test func aSharedAssetIsFoundUnderAnyStockOrNameButNeverThroughALink() throws {
            let root = try scratch("shared-elsewhere")
            defer { try? FileManager.default.removeItem(at: root) }
            let released = try Stock.load(from: Schema3Fixture.write(id: Self.id, to: root.appendingPathComponent("released")))
            let folder = root.appendingPathComponent("Archive/\(Self.id)/\(released.digest)", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: root.appendingPathComponent("released/\(Stock.manifestName)"),
                                             to: folder.appendingPathComponent(Stock.manifestName))

            // Another stock holds every LUT, the print under another name.
            let sibling = try Schema3Fixture.write(id: "kodak-sibling", to: root.appendingPathComponent("Stocks/kodak-sibling"))
            let print = try Data(contentsOf: sibling.appendingPathComponent("print.lut3d"))
            try FileManager.default.removeItem(at: sibling.appendingPathComponent("print.lut3d"))
            try Self.rebake("print-sibling.lut3d", to: print, in: sibling)
            let archive = StockArchive(roots: [root.appendingPathComponent("Archive")], sharedAssets: [sibling])
            let archived = try #require(archive.revision(id: Self.id, digest: released.digest))
            #expect(Self.luts(archived) == Self.luts(released))

            // A link to the right bytes is not a file the stock holds.
            let outside = root.appendingPathComponent("outside.lut3d")
            try FileManager.default.moveItem(at: sibling.appendingPathComponent("print-sibling.lut3d"), to: outside)
            try FileManager.default.createSymbolicLink(at: sibling.appendingPathComponent("print-sibling.lut3d"),
                                                       withDestinationURL: outside)
            #expect(Self.assetError { try Stock.load(from: folder, sharedAssets: [sibling]) } == "print.lut3d")
        }

        @Test func aFolderThatHoldsItsOwnFilesLoadsFromThemAlone() throws {
            let root = try scratch("shared-complete")
            defer { try? FileManager.default.removeItem(at: root) }
            let complete = try Schema3Fixture.write(id: Self.id, to: root.appendingPathComponent("complete"))
            let alone = try Stock.load(from: complete)
            let twin = try Schema3Fixture.write(id: Self.id, to: root.appendingPathComponent("Stocks/\(Self.id)"))
            let shared = try Stock.load(from: complete, sharedAssets: [twin])
            #expect(shared.digest == alone.digest && Self.luts(shared) == Self.luts(alone))

            // A file of its own that is corrupt fails it still, though a bundled stock holds the right bytes.
            var endura = try Data(contentsOf: complete.appendingPathComponent("endura.lut3d"))
            endura[endura.count - 1] ^= 0x01
            try endura.write(to: complete.appendingPathComponent("endura.lut3d"))
            #expect(Self.assetError { try Stock.load(from: complete, sharedAssets: [twin]) } == "endura.lut3d")

            // A Schema 2 stock declares no digest, so it shares nothing, whatever it is given.
            let legacy = root.appendingPathComponent("legacy")
            try Schema3Fixture.legacy(id: Self.id, kelvin: 3200).write(to: legacy)
            #expect(try Stock.load(from: legacy, sharedAssets: [twin]).digest == Stock.load(from: legacy).digest)
            try FileManager.default.removeItem(at: legacy.appendingPathComponent("print.lut3d"))
            #expect(throws: StockError.self) { try Stock.load(from: legacy, sharedAssets: [twin]) }
        }
    }
}

private extension Result {
    var failureValue: Failure? {
        if case .failure(let failure) = self { return failure }
        return nil
    }
}

extension Schema3AndArchiveTests {
    @Suite struct Schema3UserStockArchiveTests {
        @Test func exportAndImportRoundTripEveryDeclaredAssetAndTheDigest() throws {
            let root = try scratch("schema3-archive")
            defer { try? FileManager.default.removeItem(at: root) }
            let source = try Schema3Fixture.write(to: root.appendingPathComponent("unpacked"))
            let sending = UserStockStore(folder: root.appendingPathComponent("sending"))
            let receiving = UserStockStore(folder: root.appendingPathComponent("receiving"))
            let original = try Stock.load(from: source)

            let installed = try sending.importStock(from: source)
            #expect(installed.id == "user-schema-three" && installed.manifestSchema == 3 && installed.origin == .userImported)
            #expect(installed.digest == original.digest)
            let installedFolder = try sending.stockDirectory(for: installed.id)
            let expectedFiles = Set(try Schema3Fixture.files().keys).union([Stock.manifestName])
            #expect(Set(try FileManager.default.contentsOfDirectory(atPath: installedFolder.path)) == expectedFiles)
            for (name, data) in try Schema3Fixture.files() {
                #expect(try Data(contentsOf: installedFolder.appendingPathComponent(name)) == data, "\(name)")
            }
            // Untouched: the manifest is the package's own bytes.
            #expect(try Data(contentsOf: installedFolder.appendingPathComponent(Stock.manifestName))
                    == Data(contentsOf: source.appendingPathComponent(Stock.manifestName)))

            let package = root.appendingPathComponent("Schema Three.argentstock")
            try sending.exportStock(id: installed.id, to: package)
            let imported = try receiving.importStock(from: package)
            #expect(imported.id == installed.id && imported.digest == original.digest)
            for process in [nil, "push1"] {
                for medium in [nil, "endura", "vision-2383"] {
                    #expect(try imported.resolvedLookDigest(processID: process, printMediumID: medium)
                            == original.resolvedLookDigest(processID: process, printMediumID: medium))
                }
            }
            let importedFolder = try receiving.stockDirectory(for: imported.id)
            #expect(Set(try FileManager.default.contentsOfDirectory(atPath: importedFolder.path)) == expectedFiles)

            // A second import takes another id; only its manifest's id changes, and its look does not.
            let copy = try receiving.importStock(from: package)
            #expect(copy.id != imported.id && copy.digest == original.digest)
            #expect(copy.processVariants.map(\.id) == ["push1"] && copy.printVariants.count == 2)
        }

        @Test func rejectsMissingCorruptAndUndeclaredSchema3AssetsWithoutInstalling() throws {
            let root = try scratch("schema3-reject")
            defer { try? FileManager.default.removeItem(at: root) }
            let store = UserStockStore(folder: root.appendingPathComponent("Stocks"))
            let cases: [(String, (URL) throws -> Void)] = [
                ("a corrupt variant LUT", { folder in
                    var data = try Data(contentsOf: folder.appendingPathComponent("endura.lut3d"))
                    data[data.count - 1] ^= 0x01
                    try data.write(to: folder.appendingPathComponent("endura.lut3d"))
                }),
                ("a missing variant LUT", { folder in
                    try FileManager.default.removeItem(at: folder.appendingPathComponent("push1-negative.lut3d"))
                }),
                ("a declared asset that is missing", { folder in
                    // Declared in assets but never read: only the package check finds it.
                    let url = folder.appendingPathComponent(Stock.manifestName)
                    var manifest = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
                    var assets = manifest["assets"] as! [String: String]
                    assets["negative.cube"] = String(repeating: "d", count: 64)
                    manifest["assets"] = assets
                    try JSONSerialization.data(withJSONObject: manifest).write(to: url)
                }),
                ("undeclared executable junk", { folder in
                    try Data("#!/bin/sh\necho hi\n".utf8).write(to: folder.appendingPathComponent("install.command"))
                }),
                ("an undeclared LUT", { folder in
                    try Data(contentsOf: folder.appendingPathComponent("endura.lut3d"))
                        .write(to: folder.appendingPathComponent("extra.lut3d"))
                }),
            ]
            for (label, breakPackage) in cases {
                let source = try Schema3Fixture.write(to: root.appendingPathComponent(UUID().uuidString))
                try breakPackage(source)
                #expect(throws: (any Error).self, "\(label)") { try store.importStock(from: source) }
                #expect(store.loadAll().stocks.isEmpty, "\(label)")
            }

            // The same junk inside a ZIP.
            let sending = UserStockStore(folder: root.appendingPathComponent("sending"))
            let installed = try sending.importStock(from: Schema3Fixture.write(to: root.appendingPathComponent("good")))
            let package = root.appendingPathComponent("good.argentstock")
            try sending.exportStock(id: installed.id, to: package)
            let junk = root.appendingPathComponent("junk")
            try FileManager.default.createDirectory(at: junk, withIntermediateDirectories: true)
            try Data("#!/bin/sh\n".utf8).write(to: junk.appendingPathComponent("run.sh"))
            let zip = Process()
            zip.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
            zip.arguments = ["-q", package.path, "run.sh"]
            zip.currentDirectoryURL = junk
            try zip.run()
            zip.waitUntilExit()
            #expect(zip.terminationStatus == 0)
            #expect(throws: UserStockStore.ArchiveError.self) { try store.importStock(from: package) }
            #expect(store.loadAll().stocks.isEmpty)
        }
    }
}

extension Schema3AndArchiveTests {
    @Suite struct FilmLookRecipeVersionTests {
        private static let legacyStock = Stock(id: "toy", displayName: "Toy", status: "synthetic", boxSpeed: 400, densityRange: 2.5,
                                               exposurePerUnit: SIMD3(0.8, 0.85, 0.8), negative: LUT3D.identity(size: 3),
                                               print: LUT3D.identity(size: 3))

        private static func recipe(fileName: String = "DSC00601.ARW", stock: Stock = legacyStock) -> Recipe {
            let frame = Frame(id: 0, url: URL(fileURLWithPath: "/tmp/roll").appendingPathComponent(fileName),
                              info: ARWFrameInfo(captureDate: Date(timeIntervalSince1970: 1_697_732_028.776)))
            return Recipe(frame: frame, byteCount: 1, stock: stock, stockDigest: stock.digest, roll: RollControls(),
                          own: FrameControls())
        }

        @Test func anUntouchedV22SidecarOpensAndSavesByteForByte() throws {
            for fileName in ["DSC00601.ARW", "DSC04101-merged.argentmerge"] {
                var recipe = Self.recipe(fileName: fileName)
                recipe.version = 22
                let bytes = try recipe.encoded()
                let text = try #require(String(data: bytes, encoding: .utf8))
                for key in ["emulationRevision", "processID", "printMediumID", "filmFormat", "optics", "captureIlluminantID"] {
                    #expect(!text.contains(key), "\(key)")
                }
                let opened = try Recipe.decodeStrict(bytes)
                #expect(opened.version == 22 && opened.requiredVersion <= 22)
                // Nothing asks for a migration: the record saves as it was read.
                #expect(try opened.encoded() == bytes)
                #expect(try Recipe.decodeStrict(bytes, readerVersion: 22) == opened)
            }
        }

        @Test func eachFilmLookFeatureRequiresItsVersionWhereverARenderIsKept() throws {
            let base = Self.recipe()
            #expect(base.requiredVersion < 23)
            func required(_ edit: (inout Recipe) -> Void) -> Int {
                var recipe = base
                edit(&recipe)
                return recipe.requiredVersion
            }
            #expect(required { $0.render.processID = "push1" } == 24)
            #expect(required { $0.render.printMediumID = "endura" } == 24)
            #expect(required { $0.render.filmFormat = .mm120 } == 24)
            #expect(required { $0.render.filmFormat = .mm35 } == base.requiredVersion)
            #expect(required { $0.render.optics = "on" } == 25)
            #expect(required { $0.render.captureIlluminantID = "tungsten-3200" } == 26)
            #expect(required {
                $0.render.processID = "push1"
                $0.render.optics = "on"
            } == 25)

            // A develop receipt's render counts.
            var receiptRender = base.render
            receiptRender.optics = "on"
            #expect(required {
                $0.develops = [Recipe.Develop(date: Date(timeIntervalSince1970: 1_700_000_000), software: "Argent test",
                                              output: OutputSettings(), file: "/tmp/a.jpg", width: 1, height: 1,
                                              render: receiptRender, decode: nil, readback: nil, stockDigest: "x")]
            } == 25)

            // A held manual baseline's render counts.
            var heldRender = base.render
            heldRender.captureIlluminantID = "tungsten-3200"
            let baseline = AutomaticBaseline(sourceSHA256: String(repeating: "a", count: 64), stockID: "toy",
                                             stockDigest: Self.legacyStock.digest, controls: RollControls(), aim: PrintAim(),
                                             analysisVersion: ExposureAnalysis.currentVersion, baseRender: heldRender)
            let held = ManualEdit(adjustments: try ManualAdjustments(exposureEV: 0.7), baseline: baseline)
            #expect(required { $0.heldManual = held } == 26)

            // A merged frame stays 22 until it chooses a film look.
            var merged = Self.recipe(fileName: "DSC04101-merged.argentmerge")
            #expect(merged.requiredVersion == 22)
            merged.render.printMediumID = "endura"
            #expect(merged.requiredVersion == 24)

            // A schema 3 stock records its revision, which requires v24 with no choice made.
            let folder = try Schema3Fixture.write(to: try scratch("recipe-stock"))
            defer { try? FileManager.default.removeItem(at: folder) }
            let schema3 = Self.recipe(stock: try Stock.load(from: folder))
            #expect(schema3.stock.emulationRevision == "2026-12-06-1" && schema3.requiredVersion == 24 && schema3.version == 24)
            #expect(base.stock.emulationRevision == nil)
        }

        @Test func aRecordBelowItsFilmLookVersionIsRefusedAndAnOlderReaderPreservesIt() throws {
            var recipe = Self.recipe()
            recipe.render.captureIlluminantID = "tungsten-3200"
            recipe.version = 25
            #expect(throws: Recipe.ReadFailure.invalid("a capture light requires recipe version 26")) { try recipe.validate() }
            recipe.render.captureIlluminantID = nil
            recipe.render.optics = "on"
            recipe.version = 24
            #expect(throws: Recipe.ReadFailure.invalid("emulsion optics require recipe version 25")) { try recipe.validate() }
            recipe.render.optics = nil
            recipe.render.processID = "push1"
            recipe.version = 23
            #expect(throws: Recipe.ReadFailure.invalid("a schema 3 film look requires recipe version 24")) { try recipe.validate() }
            recipe.version = 24
            try recipe.validate()
            let bytes = try recipe.encoded()
            #expect(throws: Recipe.ReadFailure.unsupportedVersion(24)) { try Recipe.decodeStrict(bytes, readerVersion: 23) }
            #expect(try Recipe.decodeStrict(bytes).render.processID == "push1")

            recipe.render.processID = "../push1"
            #expect(throws: Recipe.ReadFailure.invalid("invalid film look choice")) { try recipe.validate() }
            recipe.render.processID = nil
            recipe.render.optics = "yes"
            recipe.version = 25
            #expect(throws: Recipe.ReadFailure.invalid("invalid film look choice")) { try recipe.validate() }
        }

        @Test func renderCarriesTheFilmLookChoicesBothWays() {
            var settings = DevelopSettings()
            #expect(!settings.choosesFilmLook)
            settings.processID = "push1"
            settings.printMediumID = "endura"
            settings.filmFormat = .mm120
            settings.captureIlluminantID = "tungsten-3200"
            settings.spatialOptics = true
            #expect(settings.choosesFilmLook)
            let render = Recipe.Render(settings: settings, grain: .off)
            #expect(render.processID == "push1" && render.filmFormat == .mm120 && render.optics == "on")
            #expect(render.settings == settings)
            let plain = Recipe.Render(settings: DevelopSettings(), grain: .off)
            #expect(plain.filmFormat == nil && plain.optics == nil && plain.processID == nil)
            #expect(plain != render)
            #expect(FilmFormat.mm35.longEdgeMicrometres == 36_000 && FilmFormat.mm120.longEdgeMicrometres == 56_000)
        }
    }

    @Suite struct ReviewSecurityAndRoundTripTests {
        @Test func rejectsUnboundedOpticsSceneLogCaptureResponseAndSymlinkedLUTs() throws {
            let root = try scratch("review-sec")
            defer { try? FileManager.default.removeItem(at: root) }

            // Oversized optics radii are rejected at load time.
            let badOptics = try Schema3Fixture.write(to: root.appendingPathComponent("bad-optics")) { manifest in
                manifest["optics"] = [
                    "turbidity": ["sigmaUm": [500.0, 500.0, 500.0], "wideWeight": [0.5, 0.5, 0.5], "wideRatio": 2.0],
                    "adjacency": ["gain": [0.2, 0.2, 0.2], "radiusUm": [20.0, 20.0, 20.0], "narrowRatio": 0.4],
                ]
            }
            #expect(throws: StockError.self) { try Stock.load(from: badOptics) }

            // sceneLog stocks cannot declare captureResponse that rendering would ignore.
            let sceneCapture = try Schema3Fixture.write(to: root.appendingPathComponent("scene-capture")) { manifest in
                var negative = manifest["negative"] as! [String: Any]
                negative["coordinateSpace"] = "sceneLog"
                negative["exposureTransform"] = nil
                negative["exposureEncoding"] = nil
                negative["logEncoding"] = ["stopsBelowMidGray": 8.0, "stopsAboveMidGray": 5.0, "midGray": 0.18]
                manifest["negative"] = negative
            }
            #expect(throws: StockError.self) { try Stock.load(from: sceneCapture) }

            // Symlinked LUT files pointing outside the stock directory are rejected.
            let symlinked = try Schema3Fixture.write(to: root.appendingPathComponent("symlinked"))
            let outside = root.appendingPathComponent("outside.lut3d")
            let target = symlinked.appendingPathComponent("negative.lut3d")
            try FileManager.default.moveItem(at: target, to: outside)
            try FileManager.default.createSymbolicLink(at: target, withDestinationURL: outside)
            #expect(throws: StockError.self) { try Stock.load(from: symlinked) }
        }

        @Test func monochromeFilmRoundTripsThroughSchema3Manifest() throws {
            let root = try scratch("mono-roundtrip")
            defer { try? FileManager.default.removeItem(at: root) }
            let triX = MonochromeFilm.triX.stock()
            let folder = root.appendingPathComponent("trix")
            try triX.write(to: folder)
            let reloaded = try Stock.load(from: folder)
            #expect(reloaded.monochrome == .triX)
            #expect(reloaded.printMedium == .silver)
        }

        @Test func importAcceptsDeclaredSchema3AssetsIncludingDeclaredDotfiles() throws {
            let root = try scratch("declared-asset")
            defer { try? FileManager.default.removeItem(at: root) }
            let extraData = Data("calibrated-table-payload".utf8)
            let dotData = Data("declared-dotfile-payload".utf8)
            let folder = try Schema3Fixture.write(to: root.appendingPathComponent("pkg")) { manifest in
                var assets = manifest["assets"] as! [String: String]
                assets["profile.bin"] = Stock.sha256Hex(extraData)
                assets[".profile.bin"] = Stock.sha256Hex(dotData)
                manifest["assets"] = assets
            }
            try extraData.write(to: folder.appendingPathComponent("profile.bin"))
            try dotData.write(to: folder.appendingPathComponent(".profile.bin"))
            let store = UserStockStore(folder: root.appendingPathComponent("store"))
            let imported = try store.importStock(from: folder)
            #expect(imported.declaredAssetFiles.contains("profile.bin"))
            #expect(imported.declaredAssetFiles.contains(".profile.bin"))
            let exported = root.appendingPathComponent("exported.zip")
            try store.exportStock(id: imported.id, to: exported)
            let reimported = try store.importStock(from: exported)
            #expect(reimported.digest == imported.digest)
            #expect(reimported.declaredAssetFiles.contains(".profile.bin"))
        }

        @Test func previewsRenderAndCacheArchivedStockOverrideSeparatelyFromInstalledStock() async throws {
            let root = try scratch("archived-preview")
            defer { try? FileManager.default.removeItem(at: root) }
            let installed = try Stock.load(from: try Schema3Fixture.write(to: root.appendingPathComponent("installed")))
            let archived = try Schema3Fixture.legacy(id: installed.id, kelvin: nil)
            #expect(installed.digest != archived.digest)
            let films = try FilmPreviews(stocks: [installed])
            let settings = DevelopSettings()
            _ = await films.printLimits(stock: 0, settings: settings, space: .displayP3)
            _ = await films.printLimits(stock: 0, stockOverride: (archived, archived.digest), settings: settings, space: .displayP3)
            let digests = Set(films.rendererKeys.map { $0[1] })
            #expect(digests.contains(installed.digest) && digests.contains(archived.digest))

            // Verify distinct insertion, LRU touch survival (not FIFO), and bounded archived cache size.
            let archivedCapacity = 8
            let revisions = (0..<12).map { step in
                Stock(
                    id: installed.id, displayName: "Archived \(step)", status: "fixture",
                    boxSpeed: Float(100 + step * 50), densityRange: 2.5,
                    negative: .identity(size: 2), print: .identity(size: 2))
            }
            var seenDigests = digests
            let touchSettings = DevelopSettings(ratedAt: 200)
            for (step, rev) in revisions.enumerated() {
                let isDistinct = seenDigests.insert(rev.digest).inserted
                try #require(isDistinct)

                // The original archived revision plus seven new ones fill the archived cache.
                let testsEviction = step == archivedCapacity - 1
                if testsEviction {
                    let beforeTouch = Set(films.rendererKeys.map { $0[1] })
                    try #require(beforeTouch.contains(archived.digest))
                    try #require(beforeTouch.contains(revisions[0].digest))
                    // Use distinct probe settings so printLimitsMade misses and renderer(for:settings:) touches the LRU.
                    _ = await films.printLimits(stock: 0, stockOverride: (archived, archived.digest),
                                                settings: touchSettings, space: .displayP3)
                }

                _ = await films.printLimits(stock: 0, stockOverride: (rev, rev.digest), settings: settings, space: .displayP3)
                let cachedDigests = Set(films.rendererKeys.map { $0[1] })
                try #require(cachedDigests.contains(rev.digest))
                if testsEviction {
                    // FIFO would evict `archived.digest` despite the touch; LRU keeps it and evicts `revisions[0].digest`.
                    #expect(cachedDigests.contains(archived.digest))
                    #expect(!cachedDigests.contains(revisions[0].digest))
                }
            }
            let afterDigests = Set(films.rendererKeys.map { $0[1] })
            #expect(afterDigests.contains(installed.digest))
            #expect(afterDigests.count <= archivedCapacity + 1)
        }

        @Test func developerTrimClearsCachedRenderers() throws {
            let root = try scratch("dev-trim")
            defer { try? FileManager.default.removeItem(at: root) }
            let stock = try Stock.load(from: try Schema3Fixture.write(to: root.appendingPathComponent("s")))
            let developer = try RollDeveloper(stocks: [stock], software: "test", library: root.appendingPathComponent("lib"))
            _ = try developer.renderer(for: stock, settings: DevelopSettings())
            #expect(developer.rendererKeys.count == 1)
            developer.trim()
            #expect(developer.rendererKeys.isEmpty)
        }
    }
}

extension Schema3AndArchiveTests {
    /// The released revisions `scripts/archive-legacy-stocks.sh` files under `build/stock-archives` (or
    /// `ARGENT_STOCK_ARCHIVE_DIR`), which `scripts/build-app.sh` bundles; enabled where the script has run.
    @Suite struct ArchivedRevisionTests {
        private static var archiveRoot: URL {
            if let folder = ProcessInfo.processInfo.environment["ARGENT_STOCK_ARCHIVE_DIR"] {
                return URL(fileURLWithPath: folder).appendingPathComponent("Archive", isDirectory: true)
            }
            return URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
                .deletingLastPathComponent().appendingPathComponent("build/stock-archives/Archive", isDirectory: true)
        }

        /// The bundled stocks `scripts/build-app.sh` bundles beside the archive.
        private static var bundledStocks: URL {
            URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
                .deletingLastPathComponent().appendingPathComponent("build/stocks", isDirectory: true)
        }

        /// Each archived revision whose manifest `matches`: its stock id and the folder its digest names.
        private static func revisions(where matches: ([String: Any]) -> Bool = { _ in true }) -> [(id: String, digest: String)] {
            let fm = FileManager.default
            let names = { (url: URL) in ((try? fm.contentsOfDirectory(atPath: url.path)) ?? []).filter { !$0.hasPrefix(".") }.sorted() }
            return names(archiveRoot).flatMap { id in
                names(archiveRoot.appendingPathComponent(id)).compactMap { digest -> (id: String, digest: String)? in
                    let manifest = archiveRoot.appendingPathComponent("\(id)/\(digest)/\(Stock.manifestName)")
                    guard let data = try? Data(contentsOf: manifest),
                          let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any], matches(object) else { return nil }
                    return (id, digest)
                }
            }
        }

        /// Each archived revision of `emulationRevision`.
        private static func revisions(of emulationRevision: String) -> [(id: String, digest: String)] {
            revisions { $0["emulationRevision"] as? String == emulationRevision }
        }

        private static var hasSchema3Archive: Bool { !revisions(of: "2026-12-06-schema3").isEmpty }
        private static var hasBundledStocks: Bool { !StockArchive.beside(bundledStocks).sharedAssets.isEmpty }

        /// Every archived revision loads as the app bundles it, its folder holding only the files no bundled stock holds with
        /// the SHA-256 it declares (`scripts/stock-archive.py bundle`) and every other asset read from `build/stocks`.
        @Test(.enabled(if: Self.hasSchema3Archive && Self.hasBundledStocks))
        func everyArchivedRevisionLoadsFromTheFilesTheBundledStocksDoNotHold() throws {
            let fm = FileManager.default
            let declared = { (folder: URL) throws -> [String: String] in
                let manifest = try JSONSerialization.jsonObject(with: Data(contentsOf: folder.appendingPathComponent(Stock.manifestName)))
                return (manifest as? [String: Any])?["assets"] as? [String: String] ?? [:]
            }
            let bundled = StockArchive.beside(Self.bundledStocks).sharedAssets
            var held = Set<String>()
            for folder in bundled {
                for (name, digest) in try declared(folder)
                where (try? Data(contentsOf: folder.appendingPathComponent(name))).map(Stock.sha256Hex) == digest {
                    held.insert(digest)
                }
            }
            let root = try scratch("bundled-archive")
            defer { try? fm.removeItem(at: root) }
            let revisions = Self.revisions()
            #expect(!revisions.isEmpty)
            for (id, digest) in revisions {
                let source = Self.archiveRoot.appendingPathComponent("\(id)/\(digest)")
                let folder = root.appendingPathComponent("\(id)/\(digest)")
                try fm.createDirectory(at: folder, withIntermediateDirectories: true)
                let assets = try declared(source)
                for name in try fm.contentsOfDirectory(atPath: source.path) where !(assets[name].map(held.contains) ?? false) {
                    try fm.copyItem(at: source.appendingPathComponent(name), to: folder.appendingPathComponent(name))
                }
            }
            let archive = StockArchive(roots: [root], sharedAssets: bundled)
            for (id, digest) in revisions {
                let stock = try #require(archive.revision(id: id, digest: digest), "\(id) \(digest.prefix(12))")
                #expect(stock.digest == digest, "\(id)")
            }
        }

        @Test(.enabled(if: !Self.revisions(of: "2026-12-08-schema3").isEmpty))
        func nativeMatrixRevisionIsAvailableForEveryPinnedStock() throws {
            let archive = StockArchive(roots: [Self.archiveRoot])
            let revisions = Self.revisions(of: "2026-12-08-schema3")
            #expect(revisions.count == 15)
            for (id, digest) in revisions {
                let stock = try #require(archive.revision(id: id, digest: digest), "\(id)")
                #expect(stock.digest == digest)
                guard let response = stock.captureResponse else { continue }
                #expect(stock.captureIlluminant(response.nativeIlluminant) == nil)
                for (key, entry) in response.illuminants {
                    #expect(entry.matrix == stock.exposureTransform?.matrix, "\(id) \(key)")
                    let layer = try #require(LayerExposure(stock: stock, captureIlluminantID: key))
                    #expect(layer.matrix == entry.matrix && layer.cameraGray == entry.cameraGray
                            && layer.targetGain == entry.targetGain, "\(id) \(key)")
                }
            }
        }

        /// Edits pinned to a 2026-12-06-schema3 digest keep rendering as they did: each stock resolves by the digest the
        /// script filed it under, and every capture light it offers, its native one included, keeps its id and exposes
        /// through its own entry (a simplex fit then), as before every light took the stock's own matrix.
        @Test(.enabled(if: Self.hasSchema3Archive)) func schema3RevisionsKeepEveryCaptureLightTheyWereReleasedWith() throws {
            let archive = StockArchive(roots: [Self.archiveRoot])
            let revisions = Self.revisions(of: "2026-12-06-schema3")
            #expect(revisions.count == 15)
            for (id, digest) in revisions {
                let stock = try #require(archive.revision(id: id, digest: digest), "\(id)")
                #expect(stock.digest == digest, "\(id)")
                guard let response = stock.captureResponse else { continue }
                for (key, entry) in response.illuminants {
                    let layer = try #require(LayerExposure(stock: stock, captureIlluminantID: key), "\(id) \(key)")
                    #expect(stock.captureIlluminant(key) == key, "\(id) \(key)")
                    #expect(layer.matrix == entry.matrix && layer.cameraGray == entry.cameraGray
                            && layer.targetGain == entry.targetGain, "\(id) \(key)")
                    #expect(RollControls(captureIlluminantID: key).filmLook(for: stock).captureIlluminantID == key, "\(id) \(key)")
                    #expect(try stock.resolvedLookDigest(captureIlluminantID: key) != stock.digest, "\(id) \(key)")
                }
            }
        }
    }
}
