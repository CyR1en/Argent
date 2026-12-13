import Foundation
import Testing
@testable import ArgentCore

@Suite struct LUTImportFidelityTests {
    @Test func cubeRowsPreserveFloatPrecisionAndSignedZero() throws {
        let header = "# écru\r\nTITLE \"涼しい\"\nLUT_3D_SIZE\t2\r\n"
        let row = "\t -0\t 1.23456789e-4  +1.25E+0\t"
        let text = header + String(repeating: row + "\r\n", count: 7) + "\u{2002}-.25 0 2\u{2002}"
        let values = try LUT3D.parseCube(text).values
        let triplet: [Float] = [-0.0, 1.23456789e-4, 1.25]
        let expected: [Float] = Array(repeating: triplet, count: 7).flatMap { $0 } + [-0.25, 0, 2]
        #expect(values.map(\.bitPattern) == expected.map(\.bitPattern))
    }

    @Test(arguments: ["0 1 0 extra", "0 1 1e-", "0 1\t", "0 1 0 # extra", "0 1 0\0"])
    func malformedNumericRowReportsPhysicalLine(_ row: String) {
        let text = "LUT_3D_SIZE 2\r\n# note\n\r\n0 0 0\n  \(row)  \r\n"
        let error = #expect(throws: LUTError.self) { try LUT3D.parseCube(text) }
        guard case .malformedCube(let line, let text) = error else {
            Issue.record("Expected a malformed row, got \(String(describing: error))")
            return
        }
        #expect(line == 5)
        #expect(text == row.trimmingCharacters(in: .whitespaces))
    }

    @Test func truncatedSourceThrowsBeforeSampling() {
        var cube = LUT3D.identity(size: 2)
        cube.values.removeLast()
        let error = #expect(throws: LUTError.self) {
            try CubeImporter.bake(cube, id: "user-short", name: "Short", size: 2)
        }
        guard case .wrongEntryCount(expected: 8, found: 7) = error else {
            Issue.record("Expected the truncated source to fail its count check")
            return
        }
    }

    @Test func trilinearReadWeightsAllEightCorners() throws {
        let p = SIMD3<Float>(0.25, 0.5, 0.75)
        for corner in 0..<8 {
            var values = [Float](repeating: 0, count: 24)
            values[corner * 3] = 1
            let cube = try LUT3D(size: 2, values: values)
            let r = corner & 1 == 0 ? 1 - p.x : p.x
            let g = corner & 2 == 0 ? 1 - p.y : p.y
            let b = corner & 4 == 0 ? 1 - p.z : p.z
            #expect(cube.sampleTrilinear(encoded: p).x == r * g * b)
        }
    }

    @Test(arguments: CubeImporter.InputSpace.allCases)
    func importMatchesIndividualSamplesAcrossEveryBluePlane(_ space: CubeImporter.InputSpace) throws {
        let text = "DOMAIN_MIN -0.25 0.1 0\nDOMAIN_MAX 1 0.7 1.5\n" + LUT3D.identity(size: 5).cubeText(title: "Range")
        let cube = try LUT3D.parseCube(text)
        let n = 34
        let stock = try CubeImporter.bake(cube, id: "user-planes", name: "Planes", options: .init(inputSpace: space), size: n)
        let values = stock.print.values
        for b in 0..<n {
            for (r, g) in [(0, 0), (n - 1, n - 1), (b, n - 1 - b), (7, 19)] {
                let p = SIMD3(Float(r), Float(g), Float(b)) / Float(n - 1)
                let expected = CubeImporter.printValue(at: p, of: cube, from: space, encoding: LogEncoding())
                let i = ((b * n + g) * n + r) * 3
                let actual = SIMD3(values[i], values[i + 1], values[i + 2])
                #expect(actual == expected)
            }
        }
    }

    @Test func customGridKeepsItsReciprocalStepThroughTheLastBatch() throws {
        let size = 38
        let stock = try CustomStockCompiler.compile(.init(), id: "user-grid", name: "Grid", size: size)
        let encoding = LogEncoding()
        let step = 1 / Float(size - 1)
        let values = stock.print.values
        for b in 0..<size {
            for (r, g) in [(7, 13), (size - 1 - b, b), (size - 1, size - 1)] {
                let scene = SIMD3(encoding.decode(Float(r) * step), encoding.decode(Float(g) * step),
                                  encoding.decode(Float(b) * step))
                let i = ((b * size + g) * size + r) * 3
                #expect(SIMD3(values[i], values[i + 1], values[i + 2]) == CubeImporter.neutralDisplay(scene))
            }
        }
    }

    @Test func cancelledCustomCompileDoesNotStartItsGrid() async {
        let job = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try CustomStockCompiler.compile(.init(), id: "user-cancelled", name: "Cancelled")
        }
        await #expect(throws: CancellationError.self) { _ = try await job.value }
    }

    private func foundation(print: LUT3D) -> Stock {
        Stock(id: "user-test", displayName: "Test", status: "custom", boxSpeed: 400, densityRange: 2,
              negative: .identity(size: 2), print: print)
    }

    @Test func matchingGridUsesTheExactFoundationNodesBeforeFinishing() throws {
        // On this small grid, node 7 has the same reciprocal rounding error as node 56 on a 97-point grid.
        var lut = LUT3D.identity(size: 13)
        lut.values[7 * 3] = -0.25
        lut.values[8 * 3] = 1.5
        let base = foundation(print: lut)
        var spec = CustomStockSpec(derivedFrom: base)
        let copy = try CustomStockCompiler.compile(spec, id: "user-copy", name: "Copy", base: base, size: lut.size)
        #expect(copy.print.values == lut.values)

        let paper = SIMD3<Float>(1.5, 1, 0.75)
        spec.paperTone = paper
        let toned = try CustomStockCompiler.compile(spec, id: "user-paper", name: "Paper", base: base, size: lut.size)
        let expected = lut.values.enumerated().map { $0.element * paper[$0.offset % 3] }
        #expect(toned.print.values == expected)
    }

    @Test func matchingNodesStillRespectTheAuthorDomainAndPrintOffset() throws {
        let unit = LUT3D.identity(size: 5)
        let custom = try LUT3D.parseCube("DOMAIN_MIN -1 0 0\nDOMAIN_MAX 1 2 1\n" + unit.cubeText(title: "Range"))
        for (lut, exposure) in [(custom, Float(0)), (unit, Float(1))] {
            let base = foundation(print: lut)
            let settings = DevelopSettings(printExposure: exposure)
            let spec = try CustomStockSpec(baking: base, settings: settings)
            let gray = SIMD3<Float>(repeating: 0.5)
            for size in [3, lut.size] {
                let stock = try CustomStockCompiler.compile(spec, id: "user-edit", name: "Edit", base: base, size: size)
                #expect(stock.print.sample(encoded: gray) == lut.sample(encoded: gray + settings.printOffset(for: base)))
            }
        }
    }

    @Test func draftUsesExactNodesOfEachFinerPrintGrid() throws {
        // The 13-point case also catches the reciprocal error at coordinate 7.
        for (side, size) in [(65, 17), (97, 17), (25, 13)] {
            let step = (side - 1) / (size - 1)
            var lut = LUT3D.identity(size: side)
            let paper = SIMD3<Float>(1.5, 1, 0.75)
            var expected: [Float] = []
            for b in stride(from: 0, to: side, by: step) {
                for g in stride(from: 0, to: side, by: step) {
                    for r in stride(from: 0, to: side, by: step) {
                        let i = ((b * side + g) * side + r) * 3
                        let rgb = SIMD3(Float(2 * r - b), Float(3 * g - r), Float(5 * b - g)) / 256
                        for channel in 0..<3 {
                            lut.values[i + channel] = rgb[channel]
                            expected.append(rgb[channel] * paper[channel])
                        }
                    }
                }
            }
            let base = foundation(print: lut)
            var spec = CustomStockSpec(derivedFrom: base)
            spec.paperTone = paper
            let draft = try CustomStockCompiler.compile(spec, id: "user-draft", name: "Draft", base: base, size: size)
            #expect(draft.print.values == expected)
        }
    }

    @Test func draftInterpolatesBetweenNoncoincidentNodes() throws {
        var lut = LUT3D.identity(size: 6)
        lut.values[2 * 3] = 0.25
        lut.values[3 * 3] = 1.5
        let base = foundation(print: lut)
        let draft = try CustomStockCompiler.compile(.init(derivedFrom: base), id: "user-draft", name: "Draft",
                                                    base: base, size: 3)
        #expect(draft.print.values[3] == 0.875)
    }
}
