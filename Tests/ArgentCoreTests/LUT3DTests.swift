import Foundation
import Metal
import Testing
@testable import ArgentCore

@Suite struct LogEncodingTests {
    @Test func midGrayLandsAtItsStopFraction() {
        let encoding = LogEncoding()
        #expect(encoding.stopsBelowMidGray == 8 && encoding.stopsAboveMidGray == 5)
        #expect(abs(encoding.encode(0.18) - 8.0 / 13.0) < 1e-5)
    }

    @Test func topOfTheRangeClearsHighlightRecovery() {
        // Apple's highlight recovery reaches about +4.95 EV over 0.18 after the anchor.
        let encoding = LogEncoding()
        #expect(encoding.encode(0.18 * exp2(4.95)) < 1)
        #expect(encoding.encode(0.18 * exp2(5.05)) == 1)
    }

    @Test func roundTripsAcrossTheRange() {
        let encoding = LogEncoding()
        for linear: Float in [0.001, 0.01, 0.05, 0.18, 0.5, 1.0, 2.8] {
            let back = encoding.decode(encoding.encode(linear))
            #expect(abs(back - linear) / linear < 1e-4)
        }
    }

    @Test func clampsOutsideTheRange() {
        let encoding = LogEncoding()
        #expect(encoding.encode(0) == 0)
        #expect(encoding.encode(1000) == 1)
    }

    @Test func defaultsMatchTheBakesEncoding() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(contentsOf: root.appendingPathComponent("bake/argent_bake/encoding.py"), encoding: .utf8)
        let encoding = LogEncoding()
        #expect(source.contains("\n    stops_below_mid_gray: float = \(encoding.stopsBelowMidGray)\n"))
        #expect(source.contains("\n    stops_above_mid_gray: float = \(encoding.stopsAboveMidGray)\n"))
        #expect(source.contains("\n    mid_gray: float = \(encoding.midGray)\n"))
    }
}

@Suite struct LUT3DTests {
    @Test func halfSamplersNormalizeNarrowDomainsBeforeScalingToTheGrid() throws {
        let text = "DOMAIN_MAX 2e-38 1 1\n" + LUT3D.identity(size: 17).cubeText(title: "narrow")
        let lut = try LUT3D.parseCube(text)
        lut.withSampler { reference in
            lut.withHalfSampler(lut.cachedHalfTable()) { sampler in
                var cache = LUT3D.HalfSampler.TetCache()
                for x: Float in [-1, 0, 1.5e-38, 2e-38, 1] {
                    let address = SIMD3(x, 0.5, 0.75)
                    let expected = reference.storedSample(address)
                    #expect(sampler.storedSample(address) == expected)
                    #expect(sampler.storedSampleFinite(address) == expected)
                    #expect(cache.sampleFinite(address, from: sampler) == expected)
                    let sample = cache.sampleRawWithTet(address, from: sampler)
                    #expect(LUT3D.half(sample.raw) == expected)
                }
            }
        }
    }

    @Test func finiteDifferencesAgreeWithSamplingAcrossTetrahedronTies() throws {
        var values: [Float] = []
        for z: Float in [0, 1] {
            for y: Float in [0, 1] {
                for x: Float in [0, 1] { values += [x * z, y * z, x * y] }
            }
        }
        let lut = try LUT3D(size: 2, values: values)
        lut.withSampler { sampler in
            let h: Float = 0.25
            for i in 0..<125 {
                let p = SIMD3(Float(i % 5), Float(i / 5 % 5), Float(i / 25)) * h
                let jacobian = sampler.finiteDiffJacobianUnitFinite(at: p, h: h)
                for (axis, column) in [jacobian.c0, jacobian.c1, jacobian.c2].enumerated() {
                    var delta = SIMD3<Float>.zero
                    delta[axis] = h
                    let difference = sampler.sample(encoded: p + delta) - sampler.sample(encoded: p - delta)
                    #expect(column == difference / (2 * h), "axis \(axis) at \(p)")
                }
            }
        }
    }

    @Test func concurrentHalfTablesStayWithTheirOriginalValues() {
        let original = LUT3D.identity(size: 41)
        let expected = original.makeHalfTable()
        DispatchQueue.concurrentPerform(iterations: 8) { _ in
            #expect(original.cachedHalfTable() == expected)
        }
        var edited = original
        edited.values[0] = 1
        #expect(edited.cachedHalfTable()[0].x == 1)
        #expect(original.cachedHalfTable()[0].x == 0)
    }

    @Test func cubeUsesPerChannelDomainAndClampsOutsideIt() throws {
        let text = "DOMAIN_MIN -1 0.25 0\r\nDOMAIN_MAX 1 0.75 2\r\n"
            + LUT3D.identity(size: 2).cubeText(title: "identity").replacingOccurrences(of: "\n", with: "\r\n")
        let lut = try LUT3D.parseCube(text)
        #expect(lut.sample(encoded: SIMD3(0, 0.375, 1)) == SIMD3(0.5, 0.25, 0.5))
        #expect(lut.sample(encoded: SIMD3(-10, 2, 0.5)) == SIMD3(0, 1, 0.25))
        let roundTrip = try LUT3D.parseCube(lut.cubeText(title: "domain"))
        #expect(roundTrip.domainMin == SIMD3(-1, 0.25, 0))
        #expect(roundTrip.domainMax == SIMD3(1, 0.75, 2))
        let binary = try LUT3D.parseBinary(lut.binaryData())
        #expect(binary.sample(encoded: SIMD3(0.5, 0, 1)) == SIMD3(0.75, 0, 0.5))
        #expect(binary.values == lut.values)
        #expect(binary.sample(encoded: SIMD3(0, 0.125, 1)) == SIMD3(0.5, 0, 0.5))
        #expect(binary.sample(encoded: SIMD3(0, 0.375, 1)) == SIMD3(0.5, 0.25, 0.5))
    }

    @Test(arguments: ["DOMAIN_MIN 0 0", "DOMAIN_MAX 0 1 1", "DOMAIN_MAX 1 -1 1",
                      "DOMAIN_MIN nan 0 0", "DOMAIN_MAX 1 inf 1", "DOMAIN_MIN 0 0 0\nDOMAIN_MIN 0 0 0"])
    func cubeRejectsInvalidDomain(_ header: String) {
        let text = header + "\n" + LUT3D.identity(size: 2).cubeText(title: "identity")
        #expect(throws: LUTError.self) { try LUT3D.parseCube(text) }
    }

    @Test func resolveInputRangeAppliesToAllChannels() throws {
        let text = "LUT_3D_INPUT_RANGE -0.5 1.5\n" + LUT3D.identity(size: 2).cubeText(title: "Resolve")
        let lut = try LUT3D.parseCube(text)
        #expect(lut.sample(encoded: SIMD3(-1, 0.5, 0)) == SIMD3(0, 0.5, 0.25))
        #expect(throws: LUTError.self) { try LUT3D.parseCube("DOMAIN_MIN 0 0 0\n" + text) }
        #expect(throws: LUTError.self) { try LUT3D.parseCube(text.replacingOccurrences(of: "-0.5 1.5", with: "1 0")) }
    }

    @Test func cubeRoundTrip() throws {
        let lut = LUT3D.identity(size: 5)
        let parsed = try LUT3D.parseCube(lut.cubeText(title: "identity"))
        #expect(parsed.size == 5)
        for (a, b) in zip(parsed.values, lut.values) {
            #expect(abs(a - b) < 1e-5)
        }
    }

    @Test func bundledIdentityCubeParses() throws {
        let url = try #require(Bundle.module.url(forResource: "identity-2", withExtension: "cube", subdirectory: "Resources"))
        let lut = try LUT3D.parseCube(String(contentsOf: url, encoding: .utf8))
        #expect(lut.size == 2)
        #expect(lut.sample(encoded: SIMD3<Float>(0.5, 0.25, 1)) == SIMD3<Float>(0.5, 0.25, 1))
    }

    @Test func crlfCubeMatchesLFCube() throws {
        let text = """
        LUT_3D_SIZE 2
        0 0 0
        1 0 0
        0 1 0
        1 1 0
        0 0 1
        1 0 1
        0 1 1
        1 1 1
        """
        let lf = try LUT3D.parseCube(text)
        let crlf = try LUT3D.parseCube(text.replacingOccurrences(of: "\n", with: "\r\n"))
        #expect(crlf.size == lf.size)
        #expect(crlf.values == lf.values)
    }

    @Test func crlfCubeCountsBlankAndCommentLinesInErrors() throws {
        let text = "LUT_3D_SIZE 2\r\n\r\n# bad row follows\r\n0 0\r\n"
        let error = #expect(throws: LUTError.self) { try LUT3D.parseCube(text) }
        guard case .malformedCube(let line, let row) = error else {
            Issue.record("expected malformedCube, got \(String(describing: error))")
            return
        }
        #expect(line == 4)
        #expect(row == "0 0")
    }

    @Test func cubeCommentCanContainAFormFeed() throws {
        let lut = LUT3D.identity(size: 2)
        let text = "# comment\u{000C}still a comment\n" + lut.cubeText(title: "identity")
        #expect(try LUT3D.parseCube(text).values == lut.values)
    }

    @Test func tabSeparatedCubeMatchesSpaceSeparatedCube() throws {
        let spaced = LUT3D.identity(size: 2).cubeText(title: "identity")
        let expected = try LUT3D.parseCube(spaced).values
        for separator in ["\t", " \t ", "\t\t"] {
            let lut = try LUT3D.parseCube(spaced.replacingOccurrences(of: " ", with: separator))
            #expect(lut.size == 2)
            #expect(lut.values == expected)
        }
    }

    @Test func tabSeparatedRowsStillNeedThreeNumbers() throws {
        let text = "LUT_3D_SIZE\t2\n0\t0\n" + String(repeating: "0\t0\t0\n", count: 8)
        let error = #expect(throws: LUTError.self) { try LUT3D.parseCube(text) }
        guard case .malformedCube(let line, _) = error else {
            Issue.record("expected malformedCube, got \(String(describing: error))")
            return
        }
        #expect(line == 2)
    }

    @Test func identityTetrahedralSamplingReturnsItsInput() {
        let lut = LUT3D.identity(size: 17)
        for point in [SIMD3<Float>(0, 0, 0), SIMD3<Float>(1, 1, 1), SIMD3<Float>(0.3, 0.7, 0.1),
                      SIMD3<Float>(0.9, 0.2, 0.5), SIMD3<Float>(0.5, 0.5, 0.5), SIMD3<Float>(0.02, 0.98, 0.51)] {
            let sampled = lut.sample(encoded: point)
            #expect(abs(sampled.x - point.x) < 1e-5)
            #expect(abs(sampled.y - point.y) < 1e-5)
            #expect(abs(sampled.z - point.z) < 1e-5)
        }
    }

    @Test func neutralPrintIsMonotonicOnTheGrayAxis() {
        let lut = LUT3D.neutralPrint(size: 33)
        var previous: Float = -1
        for i in 0..<33 {
            let e = Float(i) / 32
            let v = lut.sample(encoded: SIMD3<Float>(repeating: e)).x
            #expect(v >= previous)
            previous = v
        }
        #expect(previous <= 1)
    }

    @Test func rejectsBadSizes() {
        #expect(throws: LUTError.self) { try LUT3D(size: 1, values: [0, 0, 0]) }
        #expect(throws: LUTError.self) { try LUT3D(size: 2, values: [0, 0, 0]) }
    }

    @Test(arguments: [Float.nan, .infinity, -.infinity, 65536, -65536])
    func rejectsCubeValuesThatCannotBeStoredAsFiniteHalves(value: Float) throws {
        let text = "LUT_3D_SIZE 2\n\(value) 0 0\n" + String(repeating: "0 0 0\n", count: 7)
        let error = #expect(throws: LUTError.self) { try LUT3D.parseCube(text) }
        guard case .invalidValue(let index, _) = error else {
            Issue.record("expected invalidValue, got \(String(describing: error))")
            return
        }
        #expect(index == 0)
    }

    @Test(arguments: [Float.nan, .infinity, -.infinity, 65536, -65536])
    func rejectsBinaryValuesThatCannotBeStoredAsFiniteHalves(value: Float) throws {
        var data = LUT3D.identity(size: 2).binaryData()
        var bits = value.bitPattern.littleEndian
        withUnsafeBytes(of: &bits) { data.replaceSubrange(16..<20, with: $0) }
        let error = #expect(throws: LUTError.self) { try LUT3D.parseBinary(data) }
        guard case .invalidValue(let index, _) = error else {
            Issue.record("expected invalidValue, got \(String(describing: error))")
            return
        }
        #expect(index == 0)
    }

    @Test func acceptsFiniteSignedAndOverWhiteValues() throws {
        let values: [Float] = [-65504, -0.25, 0, 1, 1.25, 65504]
        let lut = try LUT3D(size: 2, values: Array(repeating: values, count: 4).flatMap { $0 })
        #expect(try LUT3D.parseBinary(lut.binaryData()).values == lut.values)
        #expect(try LUT3D.parseCube(lut.cubeText(title: "signed")).values == lut.values)
    }

    @Test func rejectsTablesMutatedAfterInitializationBeforeUploading() throws {
        let gpu = try GPU()
        var nonfinite = LUT3D.identity(size: 2)
        nonfinite.values[0] = .nan
        #expect(throws: LUTError.self) { try nonfinite.makeTexture(device: gpu.device) }

        var truncated = LUT3D.identity(size: 2)
        truncated.values.removeLast()
        #expect(throws: LUTError.self) { try truncated.makeTexture(device: gpu.device) }
    }

    @Test func binaryRoundTripIsExact() throws {
        let lut = ToyStock.lut(size: 7, ToyStock.negative)
        let data = lut.binaryData()
        #expect(data.count == 16 + 7 * 7 * 7 * 3 * 4)
        let parsed = try LUT3D.parseBinary(data, encoding: LogEncoding(stopsBelowMidGray: 6, stopsAboveMidGray: 6))
        #expect(parsed.size == 7)
        #expect(parsed.values == lut.values)
        #expect(parsed.encoding.stopsAboveMidGray == 6)
    }

    @Test func binaryLayoutIsTheContract() throws {
        let data = LUT3D.identity(size: 2).binaryData()
        #expect(Array(data.prefix(8)) == Array("ARGLUT3D".utf8))
        #expect(Array(data[8..<16]) == [1, 0, 0, 0, 2, 0, 0, 0])
        let floats = stride(from: 16, to: data.count, by: 4).map { offset -> Float in
            data[offset..<offset + 4].withUnsafeBytes { Float(bitPattern: UInt32(littleEndian: $0.loadUnaligned(as: UInt32.self))) }
        }
        #expect(floats.count == 24)
        #expect(Array(floats[0..<6]) == [0, 0, 0, 1, 0, 0])
        #expect(Array(floats[6..<9]) == [0, 1, 0])
        #expect(Array(floats[21..<24]) == [1, 1, 1])
    }

    @Test func rejectsABinaryThatIsNotTheContract() throws {
        let good = LUT3D.identity(size: 3).binaryData()

        var badMagic = good
        badMagic[0] = UInt8(ascii: "X")
        #expect(throws: LUTError.self) { try LUT3D.parseBinary(badMagic) }

        var badVersion = good
        badVersion[8] = 3
        #expect(throws: LUTError.self) { try LUT3D.parseBinary(badVersion) }
        var missingDomain = good
        missingDomain[8] = 2
        #expect(throws: LUTError.self) { try LUT3D.parseBinary(missingDomain) }
        #expect(throws: LUTError.self) {
            try LUT3D.parseBinary(missingDomain + Data(repeating: 0, count: 24))
        }

        var badSize = good
        badSize[12] = 1
        #expect(throws: LUTError.self) { try LUT3D.parseBinary(badSize) }

        #expect(throws: LUTError.self) { try LUT3D.parseBinary(good.prefix(good.count - 4)) }
        #expect(throws: LUTError.self) { try LUT3D.parseBinary(good + Data([0, 0, 0, 0])) }
        #expect(throws: LUTError.self) { try LUT3D.parseBinary(Data()) }
        #expect(throws: LUTError.self) { try LUT3D.parseBinary(Data("ARGLUT3D".utf8)) }
    }
}

@Suite struct LUTPassGPUTests {
    @Test(arguments: [false, true])
    func identityLUTReturnsLogEncodedInput(customDomain: Bool) throws {
        let gpu = try GPU()
        let pass = try LUTPass(gpu: gpu)
        let identity = LUT3D.identity(size: 17)
        let lut = customDomain
            ? try LUT3D.parseCube("DOMAIN_MIN 0.143 0.11 0.19\nDOMAIN_MAX 0.66 0.85 0.74\n" + identity.cubeText(title: "identity"))
            : identity
        let lutTexture = try lut.makeTexture(device: gpu.device)

        let samples: [Float] = [0.001, 0.01, 0.05, 0.18, 0.5, 1, 2, 4, 8, 0, 0.18, 0.18, 0.3, 0.6, 0.9, 1.2]
        let input = try gpu.makeTexture(width: 4, height: 4)
        var pixels = [Float16](repeating: 0, count: 16 * 4)
        for i in 0..<16 {
            pixels[i * 4] = Float16(samples[i])
            pixels[i * 4 + 1] = Float16(samples[i])
            pixels[i * 4 + 2] = Float16(samples[i])
            pixels[i * 4 + 3] = 1
        }
        pixels.withUnsafeBytes { buffer in
            input.replace(region: MTLRegionMake2D(0, 0, 4, 4), mipmapLevel: 0,
                          withBytes: buffer.baseAddress!, bytesPerRow: 4 * 8)
        }

        let (output, gpuSeconds) = try pass.run(input: input, lut: lutTexture, params: lut.params)
        #expect(gpuSeconds >= 0)

        var result = [Float16](repeating: 0, count: 16 * 4)
        result.withUnsafeMutableBytes { buffer in
            output.texture.getBytes(buffer.baseAddress!, bytesPerRow: 4 * 8, from: MTLRegionMake2D(0, 0, 4, 4), mipmapLevel: 0)
        }
        for i in 0..<16 {
            let encoded = lut.encoding.encode(Float(Float16(samples[i])))
            let expected = lut.sample(encoded: SIMD3(repeating: encoded))
            #expect(abs(Float(result[i * 4]) - expected.x) < 0.01, "sample \(samples[i])")
            #expect(abs(Float(result[i * 4 + 2]) - expected.z) < 0.01, "sample \(samples[i]) blue")
        }
    }
}
