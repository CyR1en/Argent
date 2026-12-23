import Foundation
import Testing
@testable import ArgentRemoveHelper

/// Every vectorised form against `PlainArithmetic`, bit for bit.
@Suite struct ObjectClearArithmeticTests {
    /// Every finite half, the ties between neighbours and the floats either side of a tie, both signs, and what overflows a half.
    static let halves: [Float] = {
        var out: [Float] = []
        for bits in UInt16(0)..<0x7C00 {
            let x = Float(Float16(bitPattern: bits)), next = bits < 0x7BFF ? Float(Float16(bitPattern: bits + 1)) : 65536
            let tie = x + (next - x) / 2
            for value in [x, tie, tie.nextUp, tie.nextDown] { out += [value, -value] }
        }
        return out + [70_000, -70_000, 1e10, -1e10, .leastNonzeroMagnitude, -.leastNonzeroMagnitude, .leastNormalMagnitude]
    }()

    static func random(_ count: Int, seed: UInt64) -> [Float] {
        var draws = NoiseDraws(seed: seed)
        return draws.normal(count)
    }

    static func bytes(_ count: Int, seed: UInt64) -> [UInt8] {
        random(count, seed: seed).map { UInt8(min(max($0 * 90 + 128, 0), 255)) }
    }

    static func same(_ a: [Float], _ b: [Float]) -> Bool {
        a.count == b.count && zip(a, b).allSatisfy { $0.bitPattern == $1.bitPattern || ($0.isNaN && $1.isNaN) }
    }

    @Test func roundingToHalvesIsTheSameAtEveryTie() {
        #expect(Self.same(ObjectClear.half(Self.halves), Self.halves.map(PlainArithmetic.half)))
    }

    @Test func bytesBecomeTheSameTensors() {
        let width = 48, height = 32
        let rgb = (0..<(3 * width * height)).map { UInt8(truncatingIfNeeded: $0 / 3 + 85 * ($0 % 3)) }
        let gray = (0..<(width * height)).map { UInt8(truncatingIfNeeded: $0) }
        let picture = ObjectClear.pictureTensor(rgb, width: width, height: height), mask = ObjectClear.maskTensor(gray)
        #expect(Self.same(picture, PlainArithmetic.pictureTensor(rgb, width: width, height: height)))
        #expect(Self.same(mask, PlainArithmetic.maskTensor(gray)))
        #expect(Self.same(ObjectClear.objectAlone(picture, mask: mask), PlainArithmetic.objectAlone(picture, mask: mask)))
    }

    @Test(arguments: [(640, 512), (96, 64), (144, 336), (224, 224)]) func theObjectIsResizedTheSame(_ size: (width: Int, height: Int)) {
        let x = Self.random(3 * size.width * size.height, seed: 3)
        #expect(Self.same(ObjectClear.resizeAntialias(x, channels: 3, width: size.width, height: size.height),
                          PlainArithmetic.resizeAntialias(x, channels: 3, width: size.width, height: size.height)))
    }

    @Test func aStepIsTheSameAtEverySigma() {
        let edges = Self.halves.filter { abs($0) <= 65504 }, plane = 16 * 1024
        let latents = Array((Self.random(3 * plane, seed: 5) + edges).prefix(4 * plane))
        let noise = Array((edges.reversed() + Self.random(4 * plane, seed: 6)).prefix(4 * plane))
        let mask = (0..<plane).map { Float($0 / 7 % 2) }, masked = Self.random(4 * plane, seed: 7)
        let schedule = EulerSchedule(steps: 20)
        #expect(Self.same(ObjectClear.initialLatents(noise: noise, factor: schedule.initialFactor),
                          PlainArithmetic.initialLatents(noise: noise, factor: schedule.initialFactor)))
        #expect(Self.same(ObjectClear.decoderLatents(latents), latents.map { PlainArithmetic.half($0 / ObjectClear.scaling) }))
        for guidance: Float in [1.5, 2.5, 7] {
            #expect(Self.same(ObjectClear.guide(unconditional: latents, conditional: noise, guidance: guidance),
                              PlainArithmetic.guide(unconditional: latents, conditional: noise, guidance: guidance)))
        }
        for i in 0..<20 {
            let sigma = schedule.sigmas[i], next = schedule.sigmas[i + 1]
            #expect(Self.same(ObjectClear.unetSample(latents: latents, sigma: sigma, maskLatents: mask, maskedPictureLatents: masked),
                              PlainArithmetic.unetSample(latents: latents, sigma: sigma, maskLatents: mask, maskedPictureLatents: masked)))
            #expect(Self.same(ObjectClear.eulerStep(latents: latents, noise: noise, sigma: sigma, next: next),
                              PlainArithmetic.eulerStep(latents: latents, noise: noise, sigma: sigma, next: next)))
        }
        #expect(Self.same(ObjectClear.afterFirstStep(latents, pictureLatents: masked, noise: noise, nextSigma: schedule.sigmas[1], maskLatents: mask),
                          PlainArithmetic.afterFirstStep(latents, pictureLatents: masked, noise: noise, nextSigma: schedule.sigmas[1], maskLatents: mask)))
    }

    @Test func theDecodersFloatsBecomeTheSameBytes() {
        let width = 512, height = 176
        let decoded = Array((Self.halves + Self.random(3 * width * height, seed: 8)).prefix(3 * width * height))
        #expect(ObjectClear.pictureBytes(decoded, width: width, height: height) == PlainArithmetic.pictureBytes(decoded, width: width, height: height))
    }

    @Test(arguments: [(64, 64), (128, 80), (80, 208)]) func theFusionIsTheSame(_ size: (width: Int, height: Int)) {
        let width = size.width, height = size.height, w = width / 8, h = height / 8
        let original = Self.bytes(3 * width * height, seed: 11), removed = Self.bytes(3 * width * height, seed: 12)
        let blob = (0..<(w * h)).map { i -> UInt8 in abs(i % w - w / 2) + abs(i / w - h / 2) < 3 ? 255 : 128 }
        let corner = (0..<(w * h)).map { i -> UInt8 in i % w < 2 && i / w < 2 || i == w * h - 1 ? 129 : 0 }
        for attention in [blob, corner, Self.bytes(w * h, seed: 13), [UInt8](repeating: 0, count: w * h), [UInt8](repeating: 255, count: w * h)] {
            #expect(AttentionGuidedFusion.fuse(original: original, removed: removed, attention: attention, width: width, height: height)
                == PlainArithmetic.fuse(original: original, removed: removed, attention: attention, width: width, height: height))
        }
    }

    /// Of any floats, not only the byte ones a picture starts from: the later blurs see sums whose order shows in the last bit.
    @Test(arguments: [1, 2, 4, 8, 16]) func aBlurOfAnyFloatsIsTheSame(_ radius: Int) {
        let width = 80, height = 64
        let x = zip(Self.random(width * height, seed: 21), Self.random(width * height, seed: 22)).map { $0 * Foundation.exp(12 * $1) }
        var out = [Float](repeating: 0, count: x.count)
        out.withUnsafeMutableBufferPointer { AttentionGuidedFusion.waveletBlur(x, width: width, height: height, radius: radius, into: $0.baseAddress!) }
        #expect(Self.same(out, PlainArithmetic.waveletBlur(x, channels: 1, width: width, height: height, radius: radius)))
    }

    @Test(arguments: [(80, 80, 640, 640), (64, 42, 512, 336), (100, 60, 40, 30), (8, 8, 64, 64)])
    func theAttentionIsResizedTheSame(_ size: (width: Int, height: Int, toWidth: Int, toHeight: Int)) {
        let checks = (0..<(size.width * size.height)).map { UInt8(($0 % size.width + $0 / size.width) % 2 * 255) }
        for gray in [checks, Self.bytes(size.width * size.height, seed: 31)] {
            #expect(AttentionGuidedFusion.resizeBicubic(gray, width: size.width, height: size.height, toWidth: size.toWidth, toHeight: size.toHeight)
                == PlainArithmetic.resizeBicubic(gray, width: size.width, height: size.height, toWidth: size.toWidth, toHeight: size.toHeight))
        }
    }

    @Test(arguments: [1, 3]) func aStoredPictureIsReadBackAsItWas(_ channels: Int) throws {
        // Over 65535 bytes, so the pixels take more than one stored block.
        let width = 336, height = 208, bytes = Self.bytes(width * height * channels, seed: 41)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: url) }
        try Pictures.png(bytes, width: width, height: height, channels: channels).write(to: url)
        #expect(Pictures.pixels(of: url, width: width, height: height, channels: channels) == bytes)
        #expect(Pictures.pixels(of: url, width: height, height: width, channels: channels) == nil)
        #expect(throws: ObjectClearError.self) { try Pictures.png(bytes, width: width + 1, height: height, channels: channels) }
    }
}
