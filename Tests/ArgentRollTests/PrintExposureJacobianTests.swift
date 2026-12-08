import ArgentCore
import Foundation
import simd
import Testing
@testable import ArgentRoll

/// The bake's `print.exposureJacobian` (colour audit 2026-12-08, A2) through the stock loader, its variants, the manifest's
/// round trip, the digests a recipe pins, and Auto's level read back through the same map.
@Suite struct PrintExposureJacobianTests {
    /// Rows the red, green and blue paper layers, columns the cyan, magenta and yellow dyes, with `Schema3Fixture`'s
    /// `-exposurePerUnit * densityRange` on the diagonal; asymmetric, so a transposed read would show.
    static let base: [[Double]] = [[-2.0, -0.04, -0.002], [-0.37, -2.05, -0.31], [-0.06, -0.22, -1.975]]
    /// Endura's, for its exposurePerUnit [0.7, 0.72, 0.69] in the stock's density range of 2.5.
    static let endura: [[Double]] = [[-1.75, -0.03, -0.001], [-0.33, -1.8, -0.28], [-0.05, -0.2, -1.725]]
    /// The push's own exposurePerUnit and Jacobian, in its density range of 2.7.
    static let pushExposure: [Double] = [0.78, 0.8, 0.77]
    static let push: [[Double]] = [[-2.106, -0.04, -0.002], [-0.38, -2.16, -0.32], [-0.06, -0.23, -2.079]]

    static func matrix(_ rows: [[Double]]) -> simd_float3x3 {
        simd_float3x3(rows: rows.map { SIMD3(Float($0[0]), Float($0[1]), Float($0[2])) })
    }

    static func close(_ a: simd_float3x3?, _ b: simd_float3x3, within tolerance: Float = 1e-5) -> Bool {
        guard let a else { return false }
        return (0..<3).allSatisfy { simd_reduce_max(abs(a[$0] - b[$0])) <= tolerance }
    }

    static func scratch() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("argent-jacobian-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// The fixture with a Jacobian on the base print, on Endura (not on Vision 2383), and on a push that brings its own
    /// exposurePerUnit.
    static func withJacobians(_ manifest: inout [String: Any]) {
        Schema3Fixture.set(&manifest, ["print", "exposureJacobian"], base)
        var variants = manifest["printVariants"] as! [[String: Any]]
        variants[0]["exposureJacobian"] = endura
        manifest["printVariants"] = variants
        var processes = manifest["processVariants"] as! [[String: Any]]
        processes[0]["exposurePerUnit"] = pushExposure
        processes[0]["exposureJacobian"] = push
        manifest["processVariants"] = processes
    }

    @Test func readsRowsAsPaperLayersAndColumnsAsDyes() throws {
        let root = try Self.scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let stock = try Stock.load(from: Schema3Fixture.write(to: root) {
            Schema3Fixture.set(&$0, ["print", "exposureJacobian"], Self.base)
        })
        let jacobian = try #require(stock.exposureJacobian)
        for layer in 0..<3 {
            for dye in 0..<3 {
                #expect(abs(jacobian[dye][layer] - Float(Self.base[layer][dye])) < 1e-7, "layer \(layer), dye \(dye)")
            }
        }
        // A unit of cyan dye darkens the red layer most, and the green and blue layers a little.
        #expect(simd_reduce_max(abs(jacobian * SIMD3(1, 0, 0) - SIMD3(-2.0, -0.37, -0.06))) < 1e-7)
        let map = stock.printExposureMap
        #expect(map.jacobian == jacobian && map.densityRange == 2.5 && map.exposurePerUnit == SIMD3(0.8, 0.82, 0.79))

        // A stop of print exposure is one on every layer, and Warm's lab balance moves red and blue alone.
        let stop = Float(log10(2.0))
        let exposure = -(jacobian * DevelopSettings(printExposure: 1).printOffset(for: stock)) / stop
        #expect(simd_reduce_max(abs(exposure - SIMD3(repeating: 1))) < 1e-5, "\(exposure)")
        let warm = SIMD3<Float>(0.062, 0, -0.062)
        let warmed = -(jacobian * DevelopSettings(labBalance: warm).printOffset(for: stock)) / stop
        #expect(simd_reduce_max(abs(warmed - warm)) < 1e-5, "\(warmed) for \(warm)")
    }

    @Test func variantsBringTheirOwnAndAnotherDensityRangeRescalesIt() throws {
        let root = try Self.scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let stock = try Stock.load(from: Schema3Fixture.write(to: root.appendingPathComponent("all"), edit: Self.withJacobians))
        let base = Self.matrix(Self.base), endura = Self.matrix(Self.endura), push = Self.matrix(Self.push)
        #expect(Self.close(stock.exposureJacobian, base))
        #expect(Self.close(stock.printVariants[0].exposureJacobian, endura) && stock.printVariants[1].exposureJacobian == nil)
        #expect(Self.close(stock.processVariants[0].exposureJacobian, push))

        let onEndura = try stock.resolved(processID: nil, printMediumID: "endura")
        #expect(Self.close(onEndura.exposureJacobian, endura))
        // Vision 2383 carries none, so its print keeps the diagonal of its own exposurePerUnit.
        let onVision = try stock.resolved(processID: nil, printMediumID: "vision-2383")
        #expect(onVision.exposureJacobian == nil && onVision.printExposureMap.isDiagonal)
        let pushed = try stock.resolved(processID: "push1", printMediumID: nil)
        #expect(Self.close(pushed.exposureJacobian, push) && pushed.densityRange == 2.7)
        // Endura under the push: Endura's, in the push's density range, as its diagonal is.
        let both = try stock.resolved(processID: "push1", printMediumID: "endura")
        #expect(Self.close(both.exposureJacobian, endura * Float(2.7 / 2.5)))
        for view in [stock, onEndura, pushed, both] {
            let jacobian = try #require(view.exposureJacobian)
            let diagonal = SIMD3(jacobian[0][0], jacobian[1][1], jacobian[2][2])
            #expect(simd_reduce_max(abs(diagonal + view.exposurePerUnit * view.densityRange)) < 1e-5,
                    "\(String(describing: view.resolvedProcessID)), \(String(describing: view.resolvedPrintMediumID))")
        }

        // A process with no exposurePerUnit keeps the stock's print and its Jacobian, in the process's density range.
        let plainPush = try Stock.load(from: Schema3Fixture.write(to: root.appendingPathComponent("base")) {
            Schema3Fixture.set(&$0, ["print", "exposureJacobian"], Self.base)
        }).resolved(processID: "push1", printMediumID: nil)
        #expect(plainPush.exposurePerUnit == SIMD3(0.8, 0.82, 0.79) && Self.close(plainPush.exposureJacobian, base * Float(2.7 / 2.5)))
        // One with its own exposurePerUnit and no Jacobian keeps the diagonal of that exposurePerUnit.
        let diagonalPush = try Stock.load(from: Schema3Fixture.write(to: root.appendingPathComponent("diagonal")) { manifest in
            Schema3Fixture.set(&manifest, ["print", "exposureJacobian"], Self.base)
            var processes = manifest["processVariants"] as! [[String: Any]]
            processes[0]["exposurePerUnit"] = Self.pushExposure
            manifest["processVariants"] = processes
        }).resolved(processID: "push1", printMediumID: nil)
        #expect(diagonalPush.exposureJacobian == nil && diagonalPush.exposurePerUnit == SIMD3(0.78, 0.8, 0.77))
    }

    @Test func writesAndReloadsEveryJacobianWithTheSameDigests() throws {
        let root = try Self.scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let stock = try Stock.load(from: Schema3Fixture.write(to: root.appendingPathComponent("source"), edit: Self.withJacobians))
        try stock.write(to: root.appendingPathComponent("copy"))
        let reloaded = try Stock.load(from: root.appendingPathComponent("copy"))
        #expect(reloaded.exposureJacobian == stock.exposureJacobian && reloaded.exposureJacobian != nil)
        #expect(reloaded.printVariants.map(\.exposureJacobian) == stock.printVariants.map(\.exposureJacobian))
        #expect(reloaded.processVariants.map(\.exposureJacobian) == stock.processVariants.map(\.exposureJacobian))
        #expect(reloaded.digest == stock.digest)
        for process in [nil, "push1"] {
            for medium in [nil, "endura", "vision-2383"] {
                #expect(try reloaded.resolvedLookDigest(processID: process, printMediumID: medium)
                        == stock.resolvedLookDigest(processID: process, printMediumID: medium))
            }
        }
    }

    @Test func rejectsAJacobianTheRenderCannotTrust() throws {
        let root = try Self.scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let breaks: [(String, (inout [String: Any]) -> Void)] = [
            ("two rows", { Schema3Fixture.set(&$0, ["print", "exposureJacobian"], Array(Self.base.prefix(2))) }),
            ("a row of four", { Schema3Fixture.set(&$0, ["print", "exposureJacobian"], [Self.base[0] + [0]] + Self.base.dropFirst()) }),
            ("a diagonal that is not exposurePerUnit's", {
                Schema3Fixture.set(&$0, ["print", "exposureJacobian"], [[-2.1, -0.04, -0.002]] + Self.base.dropFirst())
            }),
            ("a positive diagonal", {
                Schema3Fixture.set(&$0, ["print", "exposureJacobian"], Self.base.map { $0.map { -$0 } })
            }),
            ("a singular Jacobian", {
                Schema3Fixture.set(&$0, ["print", "exposureJacobian"], [[-2.0, -2.0, 0], [-2.05, -2.05, 0], [0, 0, -1.975]])
            }),
            ("an ill-conditioned Jacobian", {
                Schema3Fixture.set(&$0, ["print", "exposureJacobian"], [[-2.0, -1.9, 0], [-2.05, -2.05, 0], [0, 0, -1.975]])
            }),
            ("a process's without its exposurePerUnit", { manifest in
                var processes = manifest["processVariants"] as! [[String: Any]]
                processes[0]["exposureJacobian"] = Self.push
                manifest["processVariants"] = processes
            }),
            ("a process's in the stock's density range", { manifest in
                var processes = manifest["processVariants"] as! [[String: Any]]
                processes[0]["exposurePerUnit"] = [0.8, 0.82, 0.79]
                processes[0]["exposureJacobian"] = Self.base
                manifest["processVariants"] = processes
            }),
            ("a print variant's that is the base print's", { manifest in
                var variants = manifest["printVariants"] as! [[String: Any]]
                variants[0]["exposureJacobian"] = Self.base
                manifest["printVariants"] = variants
            }),
        ]
        for (label, edit) in breaks {
            let folder = try Schema3Fixture.write(to: root.appendingPathComponent(UUID().uuidString), edit: edit)
            #expect(throws: StockError.self, "\(label)") { try Stock.load(from: folder) }
        }
        // No float holds it, so the manifest does not decode.
        let huge = try Schema3Fixture.write(to: root.appendingPathComponent(UUID().uuidString)) {
            Schema3Fixture.set(&$0, ["print", "exposureJacobian"], [[-2.0, 1e39, 0]] + Self.base.dropFirst())
        }
        #expect(throws: (any Error).self) { try Stock.load(from: huge) }
    }

    /// Schema 1 and 2 have no place for it: a schema 2 manifest's is not read, and a schema 2 stock that carries one cannot
    /// be written, which would drop it.
    @Test func schema2NeitherReadsNorWritesIt() throws {
        let root = try Self.scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("legacy")
        let legacy = try Schema3Fixture.legacy(id: "kodak-legacy", kelvin: nil)
        try legacy.write(to: folder)
        let before = try Stock.load(from: folder)
        let manifestURL = folder.appendingPathComponent(Stock.manifestName)
        var manifest = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: manifestURL)) as? [String: Any])
        Schema3Fixture.set(&manifest, ["print", "exposureJacobian"], Self.base)
        try JSONSerialization.data(withJSONObject: manifest).write(to: manifestURL)
        let after = try Stock.load(from: folder)
        #expect(after.manifestSchema == 2 && after.exposureJacobian == nil && after.digest == before.digest)

        let carrying = Stock(id: legacy.id, displayName: legacy.displayName, status: legacy.status, boxSpeed: legacy.boxSpeed,
                             densityRange: legacy.densityRange, exposurePerUnit: legacy.exposurePerUnit,
                             exposureJacobian: Self.matrix(Self.base), negative: legacy.negative, print: legacy.print,
                             grain: legacy.grain, halation: legacy.halation)
        #expect(throws: StockError.self) { try carrying.write(to: root.appendingPathComponent("carrying")) }
        // Made in code, it is another look than the same stock without it.
        #expect(carrying.digest != legacy.digest)
    }

    @Test func theJacobianIsPartOfTheLookAndAStockWithoutItKeepsItsDigests() throws {
        let root = try Self.scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        func load(_ edit: @escaping (inout [String: Any]) -> Void = { _ in }) throws -> Stock {
            try Stock.load(from: Schema3Fixture.write(to: root.appendingPathComponent(UUID().uuidString), edit: edit))
        }
        let plain = try load()
        // The fixture's digests as `main` computed them at 08870c3e, before the field existed.
        #expect(plain.digest == Self.digestBeforeTheField)
        #expect(try plain.resolvedLookDigest(processID: "push1", printMediumID: "endura") == Self.pushedEnduraDigestBeforeTheField)

        let withBase = try load { Schema3Fixture.set(&$0, ["print", "exposureJacobian"], Self.base) }
        #expect(withBase.digest != plain.digest)
        let other = try load {
            Schema3Fixture.set(&$0, ["print", "exposureJacobian"], [[-2.0, -0.05, -0.002]] + Self.base.dropFirst())
        }
        #expect(other.digest != withBase.digest)
        // A print variant's is that print's look, not the base print's.
        let withEndura = try load { manifest in
            var variants = manifest["printVariants"] as! [[String: Any]]
            variants[0]["exposureJacobian"] = Self.endura
            manifest["printVariants"] = variants
        }
        #expect(withEndura.digest == plain.digest)
        #expect(try withEndura.resolvedLookDigest(printMediumID: "endura") != plain.resolvedLookDigest(printMediumID: "endura"))
        #expect(try withEndura.resolvedLookDigest(printMediumID: "vision-2383") == plain.resolvedLookDigest(printMediumID: "vision-2383"))
    }

    static let digestBeforeTheField = "d0e52490ef36c06127a74a6bddd64bb378e402b6f5c91cc90b8cd429b5e8e018"
    static let pushedEnduraDigestBeforeTheField = "d7124c49ffb413b6d71706461369a3aec37785337aecd77a7f7bf22499dc7f49"

    /// Auto's level and filtration read a dye difference back as stops through the map the render turns them into an offset
    /// with, so the offset cancels the difference exactly, on a stock with cross-talk as on one without.
    @Test func autoLevelThroughTheJacobianPrintsMidGrayBackToItsDensity() throws {
        let stock = Stock(id: "toy", displayName: "Toy", status: "synthetic", boxSpeed: 400, densityRange: 2.5,
                          exposurePerUnit: SIMD3(0.8, 0.82, 0.79), exposureJacobian: Self.matrix(Self.base),
                          negative: LUT3D.identity(size: 9), print: LUT3D.identity(size: 9))
        let encoding = stock.negative.encoding
        for position in RollControls.RatedAt.allCases where position != .boxSpeed {
            let settings = RollControls(ratedAt: position).settings(for: stock)
            let shift = encoding.encode(encoding.midGray * exp2(Float(position.stops))) - encoding.encode(encoding.midGray)
            let offset = settings.printOffset(for: stock)
            #expect(simd_reduce_max(abs(offset + SIMD3(repeating: shift))) < 1e-5, "\(position): \(offset) for \(shift)")
        }
        for stops in [SIMD3<Float>(0.4, -0.2, -0.7), SIMD3(-1.1, 0.3, 0.9)] {
            let balance = RollControls.grayCompensation(stock, exposureStops: stops)
            let offset = DevelopSettings(labBalance: balance).printOffset(for: stock)
            let shifted = SIMD3(encoding.encode(encoding.midGray * exp2(stops.x)), encoding.encode(encoding.midGray * exp2(stops.y)),
                                encoding.encode(encoding.midGray * exp2(stops.z)))
            let difference = shifted - SIMD3(repeating: encoding.encode(encoding.midGray))
            #expect(simd_reduce_max(abs(offset + difference)) < 1e-5, "\(stops): \(offset) for \(difference)")
        }
    }
}
