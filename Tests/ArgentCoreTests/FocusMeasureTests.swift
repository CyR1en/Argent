import Accelerate
import CoreGraphics
import Foundation
import ImageIO
import Testing
@testable import ArgentCore

@Suite struct FocusMeasureTests {
    @Test func aBlurReadsAsItsOwnRadius() throws {
        let blurs: [Float] = [0.5, 1, 1.5, 2, 3, 4, 6]
        let read = try blurs.map { try #require(Self.scene.blurred($0).developed().measured).blur }
        for (blur, read) in zip(blurs, read) { #expect(abs(read - Double(blur)) < 0.25 + 0.08 * Double(blur), "\(blur) read \(read)") }
        #expect(read == read.sorted())
    }

    @Test(arguments: [0, 45]) func aShakenFrameReadsSofterTheLongerTheShake(_ degrees: Float) throws {
        let read = try [0, 1, 2, 4, 6].map { try #require(Self.scene.shaken($0, degrees).developed().measured).blur }
        for (less, more) in zip(read, read.dropFirst()) { #expect(more > less, "\(read)") }
        // An even line of six pixels spreads as much as a Gaussian of six divided by the root of 12.
        #expect(abs(read[4] - 6 / 12.0.squareRoot()) < 0.5, "\(read)")
    }

    @Test(arguments: [0.5, 2, 4] as [Float]) func exposureAndContrastBarelyMoveIt(_ blur: Float) throws {
        let linear = Self.scene.blurred(blur)
        let plain = try #require(linear.developed().measured).blur
        for (exposure, contrast) in [(-2, 1), (2, 1), (0, 0.4), (0, 1.4)] as [(Float, Float)] {
            let changed = linear.developed(exposure: exposure, contrast: contrast).measured
            let read = try #require(changed).blur
            #expect(abs(read - plain) < 0.12 * max(1, plain), "\(exposure) EV, contrast \(contrast): \(read) for \(plain)")
        }
    }

    @Test(arguments: [0.5, 2, 4] as [Float]) func noiseBarelyMovesIt(_ blur: Float) throws {
        let linear = Self.scene.blurred(blur)
        let plain = try #require(linear.developed().measured).blur
        let noisy = linear.noisy(iso: 3_200).developed().measured, noisier = linear.noisy(iso: 25_600).developed().measured
        #expect(abs(try #require(noisy).blur - plain) < 0.15 * max(1, plain), "\(plain)")
        // So noisy that a sharp frame's edges may not stand out, but then there is no reading rather than a wrong one.
        #expect(noisier.map { abs($0.blur - plain) < 0.2 * max(1, plain) } ?? (blur < 1), "\(plain)")
    }

    @Test func aFrameWithNothingToJudgeHasNoReading() {
        let gray = Field(repeating: 0.18), black = Field(repeating: 0.0002)
        #expect(gray.developed().measured == nil)
        #expect(black.noisy(iso: 12_800).developed().measured == nil)
        for iso in [400, 12_800, 51_200] as [Float] {
            #expect(gray.noisy(iso: iso).developed().measured == nil, "ISO \(iso)")
            #expect(gray.noisy(iso: iso).blurred(1.5).developed().measured == nil, "ISO \(iso), smoothed")
        }
        var sky = gray
        for row in 0..<Field.height { for column in 0..<Field.width { sky[column, row] = 0.1 + 0.4 * Float(row) / Float(Field.height) } }
        #expect(sky.noisy(iso: 400).developed().measured == nil)
    }

    @Test(arguments: [(0, 0), (512, 256), (300, 130)]) func theSharpPartOfASoftFrameIsFound(_ column: Int, _ row: Int) throws {
        var frame = Self.scene.blurred(5)
        for y in row..<(row + 512) { for x in column..<(column + 512) { frame[x, y] = Self.scene[x, y] } }
        let found = try #require(frame.developed().measured)
        #expect(found.blur < 0.8)
        let sharp = CGRect(x: Double(column) / Double(Field.width), y: Double(row) / Double(Field.height),
                           width: 512 / Double(Field.width), height: 512 / Double(Field.height))
        let shared = found.region.intersection(sharp)
        #expect(shared.width * shared.height > 0.6 * found.region.width * found.region.height, "\(found.region) in \(sharp)")
    }

    @Test func onlyTheWantedPartsAreCompared() throws {
        var frame = Self.scene.blurred(3)
        for y in 0..<Field.height { for x in 0..<(Field.width / 2) { frame[x, y] = Self.scene[x, y] } }
        let map = try #require(FocusMeasure.map(frame.developed().luma))
        #expect(map.sharpest().map { $0.region.minX < 0.3 } == true)
        let right = try #require(map.sharpest { $0.minX >= 0.5 })
        #expect(right.region.minX >= 0.5 && abs(right.blur - 3) < 0.5, "\(right)")
        #expect(map.sharpest { _ in false } == nil)
    }

    @Test func theSharpestStandsOutByMoreThanTheMeasureErrs() {
        #expect(FocusMeasure.sharpest(of: [(0.9, 7_008), (0.5, 7_008), (3, 7_008)]) == 1)
        #expect(FocusMeasure.sharpest(of: [(0.6, 7_008), (0.5, 7_008), (3, 7_008)]) == nil)
        #expect(FocusMeasure.sharpest(of: [(2, 7_008), (2.3, 7_008)]) == nil)
        #expect(FocusMeasure.sharpest(of: [(2, 7_008), (2.5, 7_008)]) == 0)
        // Half the pixels: the same blur in them is twice as much of the picture, and so is the error.
        #expect(FocusMeasure.sharpest(of: [(0.8, 7_008), (0.8, 3_504)]) == 0)
        #expect(FocusMeasure.sharpest(of: [(0.7, 7_008), (0.48, 3_504)]) == nil)
        #expect(FocusMeasure.sharpest(of: [(2, 7_008)]) == 0 && FocusMeasure.sharpest(of: []) == nil)
    }

    @Test func aPictureIsReadTheRightWayUpAndInColour() throws {
        let canvas = try #require(CGContext(data: nil, width: 300, height: 1_100, bitsPerComponent: 8, bytesPerRow: 0,
                                           space: CGColorSpace(name: CGColorSpace.displayP3)!,
                                           bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue))
        canvas.setFillColor(CGColor(colorSpace: canvas.colorSpace!, components: [1, 0, 0, 1])!)
        canvas.fill(CGRect(x: 0, y: 0, width: 300, height: 1_100))
        canvas.setFillColor(CGColor(colorSpace: canvas.colorSpace!, components: [0, 1, 0, 1])!)
        canvas.fill(CGRect(x: 0, y: 1_000, width: 300, height: 100))
        canvas.setFillColor(CGColor(colorSpace: canvas.colorSpace!, components: [0, 0, 1, 1])!)
        canvas.fill(CGRect(x: 0, y: 0, width: 300, height: 10))
        let image = try #require(canvas.makeImage())
        let luma = try #require(FocusMeasure.Luma(image))
        #expect(luma.width == 300 && luma.height == 1_100)
        func shades(_ rows: Range<Int>) -> Set<UInt8> { Set(luma.bytes[(300 * rows.lowerBound)..<(300 * rows.upperBound)]) }
        #expect(shades(0..<100).isSubset(of: [149, 150]) && shades(100..<1_090).isSubset(of: [76, 77]))
        #expect(shades(1_090..<1_100).isSubset(of: [28, 29]))
        #expect(FocusMeasure.map(FocusMeasure.Luma(width: 100, height: 100, bytes: [UInt8](repeating: 0, count: 10_000))) == nil)
    }

    private static let samples = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appendingPathComponent("samples")

    /// One scene from a tripod at five sizes and compressions. The second frame was shaken: its upright edges are doubled.
    @Test(.enabled(if: FileManager.default.fileExists(atPath: samples.path)),
          arguments: zip(["73_FullFrame-Raw-Uncompressed", "74_FullFrame-LossLess-Compressed-Large", "75_FullFrame-LossLess-Compressed-Medium",
                          "76_FullFrame-LossLess-Compressed-Small", "77_FullFrame-Raw-Compressed"], [0.35, 0.8, 0.44, 0.34, 0.44]))
    func theSampleRawsReadTheSame(_ name: String, _ blur: Double) throws {
        let file = Self.samples.appendingPathComponent("ILCE-7M4_DSC066\(name).ARW")
        let info = try ARWFrameInfo.read(from: file)
        let range = try #require(info.fullSizePreview)
        let image = try EmbeddedJPEG.undecodedImage(at: range, in: file)
        let found = try #require(FocusMeasure.map(image)?.sharpest())
        #expect(abs(found.blur - blur) < 0.05, "\(found.blur)")
    }

    /// Discs two to three times as dark or bright as the ground, in linear light, all under middle grey.
    private static let scene: Field = {
        var random = SplitMix(state: 7)
        let canvas = CGContext(data: nil, width: Field.width, height: Field.height, bitsPerComponent: 8, bytesPerRow: Field.width,
                               space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)!
        canvas.setFillColor(gray: 0.4, alpha: 1)
        canvas.fill(CGRect(x: 0, y: 0, width: Field.width, height: Field.height))
        for y in stride(from: 48.0, to: Double(Field.height), by: 96) {
            for x in stride(from: 48.0, to: Double(Field.width), by: 96) {
                let radius = Double.random(in: 26...40, using: &random)
                let gray = Bool.random(using: &random) ? Double.random(in: 0.14...0.2, using: &random) : .random(in: 0.8...1, using: &random)
                canvas.setFillColor(gray: gray, alpha: 1)
                canvas.fillEllipse(in: CGRect(x: x - radius + .random(in: -8...8, using: &random), y: y - radius + .random(in: -8...8, using: &random),
                                              width: 2 * radius, height: 2 * radius))
            }
        }
        let bytes = canvas.data!.bindMemory(to: UInt8.self, capacity: Field.width * Field.height)
        return Field(values: (0..<(Field.width * Field.height)).map { 0.2 * Float(bytes[$0]) / 255 })
    }()
}

private struct Field {
    static let width = 1_024, height = 768
    var values: [Float]

    init(values: [Float]) { self.values = values }
    init(repeating value: Float) { values = [Float](repeating: value, count: Self.width * Self.height) }

    subscript(_ column: Int, _ row: Int) -> Float {
        get { values[row * Self.width + column] }
        set { values[row * Self.width + column] = newValue }
    }

    var luma: FocusMeasure.Luma {
        FocusMeasure.Luma(width: Self.width, height: Self.height, bytes: values.map { UInt8(min(255, max(0, ($0 * 255).rounded()))) })
    }

    var measured: FocusEstimate? { FocusMeasure.map(luma)?.sharpest() }

    func blurred(_ radius: Float) -> Self {
        let reach = Int((4 * radius).rounded(.up))
        let weights = (-reach...reach).map { exp(-Float($0 * $0) / (2 * radius * radius)) }
        return convolved(weights, weights)
    }

    /// The path of an even shake, as a kernel that shares each sample among the four pixels around it.
    func shaken(_ length: Float, _ degrees: Float) -> Self {
        let reach = Int((length / 2).rounded(.up)) + 1, side = 2 * reach + 1, samples = 64
        var kernel = [Float](repeating: 0, count: side * side)
        for sample in 0..<samples {
            let along = length * ((Float(sample) + 0.5) / Float(samples) - 0.5)
            let x = Float(reach) + along * cos(degrees * .pi / 180), y = Float(reach) + along * sin(degrees * .pi / 180)
            let column = Int(x), row = Int(y), right = x - Float(column), low = y - Float(row)
            kernel[row * side + column] += (1 - right) * (1 - low)
            kernel[row * side + column + 1] += right * (1 - low)
            kernel[(row + 1) * side + column] += (1 - right) * low
            kernel[(row + 1) * side + column + 1] += right * low
        }
        return filtered { source, target in
            vImageConvolve_PlanarF(&source, &target, nil, 0, 0, kernel.map { $0 / Float(samples) }, UInt32(side), UInt32(side), 0,
                                   vImage_Flags(kvImageEdgeExtend))
        }
    }

    private func convolved(_ across: [Float], _ down: [Float]) -> Self {
        let across = across.map { $0 / across.reduce(0, +) }, down = down.map { $0 / down.reduce(0, +) }
        return filtered { source, target in
            vImageSepConvolve_PlanarF(&source, &target, nil, 0, 0, across, UInt32(across.count), down, UInt32(down.count), 0, 0,
                                      vImage_Flags(kvImageEdgeExtend))
        }
    }

    private func filtered(_ body: (inout vImage_Buffer, inout vImage_Buffer) -> vImage_Error) -> Self {
        var source = values, target = self
        source.withUnsafeMutableBufferPointer { from in
            target.values.withUnsafeMutableBufferPointer { to in
                var from = vImage_Buffer(data: from.baseAddress!, height: vImagePixelCount(Self.height), width: vImagePixelCount(Self.width),
                                         rowBytes: Self.width * 4)
                var to = vImage_Buffer(data: to.baseAddress!, height: from.height, width: from.width, rowBytes: from.rowBytes)
                precondition(body(&from, &to) == kvImageNoError)
            }
        }
        return target
    }

    /// Shot and read noise for a sensor that holds 50,000 electrons at ISO 100.
    func noisy(iso: Float) -> Self {
        var random = SplitMix(state: UInt64(iso)), noisy = self
        let full = 50_000 * 100 / iso
        for index in values.indices {
            let electrons = values[index] * full
            let angle = 2 * Float.pi * .random(in: 0..<1, using: &random)
            let normal = (-2 * log(Float.random(in: 1e-6..<1, using: &random))).squareRoot() * cos(angle)
            noisy.values[index] = max(0, electrons + (electrons + 9).squareRoot() * normal) / full
        }
        return noisy
    }

    /// As a camera encodes and sharpens it, with the contrast changed about middle grey.
    func developed(exposure: Float = 0, contrast: Float = 1) -> Self {
        let gain = pow(2, exposure)
        var encoded = Self(values: values.map {
            let light = min(1, $0 * gain), encoded = light <= 0.0031308 ? 12.92 * light : 1.055 * pow(light, 1 / 2.4) - 0.055
            return 0.46 + (encoded - 0.46) * contrast
        })
        let soft = encoded.blurred(1)
        for index in values.indices { encoded.values[index] += 0.6 * (encoded.values[index] - soft.values[index]) }
        return encoded
    }
}

private struct SplitMix: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var bits = state
        bits = (bits ^ (bits >> 30)) &* 0xBF58_476D_1CE4_E5B9
        bits = (bits ^ (bits >> 27)) &* 0x94D0_49BB_1331_11EB
        return bits ^ (bits >> 31)
    }
}
