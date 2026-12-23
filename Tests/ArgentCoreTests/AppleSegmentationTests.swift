import CoreGraphics
import Foundation
import ImageIO
import Testing
import Vision
@testable import ArgentCore

enum NeutralPrintFixture {
    static let samples = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appendingPathComponent("samples")
    static let sample = samples.appendingPathComponent("ILCE-7M4_DSC06673_FullFrame-Raw-Uncompressed.ARW")
    static var hasSamples: Bool { FileManager.default.fileExists(atPath: sample.path) }

    static let print: Result<AppleSegmentation.Picture, any Error> = Result { try make(sample) }

    static func make(_ raw: URL) throws -> AppleSegmentation.Picture {
        let gpu = try GPU()
        let pipeline = try DevelopPipeline(gpu: gpu, decoder: AppleRawDecoder(gpu: gpu), lut: LUT3D.neutralPrint())
        var options = DecodeOptions()
        options.appleDecoder = .learned
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("argent-neutral-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("print.tif")
        try pipeline.develop(raw, to: file, options: options, format: .tiff16, longEdge: 2560)
        guard let source = CGImageSourceCreateWithURL(file as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { throw MaskError.invalid("the print can be read") }
        return try AppleSegmentation.Picture(image)
    }
}

private enum Make {
    static let model = ModelProvenance(recipeID: "da3-test", weightsSHA256: String(repeating: "1", count: 64),
                                       canarySHA256: String(repeating: "2", count: 64), fileSHA256: String(repeating: "3", count: 64))
    static let source = SeedSource(sourceSHA256: String(repeating: "f", count: 64), decoderVersion: "raw9-test", pinsVersion: "pins-test",
                                   app: "ArgentCoreTests", created: Date(timeIntervalSince1970: 1_793_000_000))

    static func image(width: Int, height: Int, space: CGColorSpace, bitmapInfo: UInt32, bitsPerComponent: Int = 8,
                      seed: UInt64 = 7) -> CGImage {
        let bytesPerPixel = 4 * bitsPerComponent / 8
        var state = seed
        let bytes = (0..<(width * height * bytesPerPixel)).map { _ -> UInt8 in
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return UInt8(truncatingIfNeeded: state >> 56)
        }
        let provider = CGDataProvider(data: Data(bytes) as CFData)!
        return CGImage(width: width, height: height, bitsPerComponent: bitsPerComponent, bitsPerPixel: 8 * bytesPerPixel,
                       bytesPerRow: width * bytesPerPixel, space: space, bitmapInfo: CGBitmapInfo(rawValue: bitmapInfo),
                       provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)!
    }

    static func rgb(_ image: CGImage) -> [UInt8] {
        let data = image.dataProvider!.data! as Data
        return data.enumerated().compactMap { $0.offset % 4 == 3 ? nil : $0.element }
    }

    static func picture() throws -> AppleSegmentation.Picture {
        try AppleSegmentation.Picture(image(width: 96, height: 64, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
    }

    static func sky(_ value: (Int, Int) -> Float) throws -> SkySeed {
        try SkySeed(width: 756, height: 504, values: (0..<(756 * 504)).map { value($0 % 756, $0 / 756) }, model: model)
    }
}

@Suite struct AppleSegmentationTests {
    @Test func everyPictureTakesOneFixedPixelPath() throws {
        let srgb = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let rgbx = Make.image(width: 61, height: 37, space: srgb, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        let picture = try AppleSegmentation.Picture(rgbx)
        #expect(picture.width == 61 && picture.height == 37)
        #expect(Make.rgb(picture.image) == Make.rgb(rgbx))
        #expect(picture.bytes.enumerated().allSatisfy { $0.offset % 4 != 3 || $0.element == 255 })
        #expect(picture.image.bitsPerComponent == 8 && picture.image.colorSpace?.name == CGColorSpace.sRGB)
        let again = try AppleSegmentation.Picture(picture.image)
        #expect(again.image === picture.image && again.sha256 == picture.sha256, "a picture already on the path is not drawn again")
        let rgb = Make.rgb(rgbx)
        var bgra = [UInt8](repeating: 255, count: 61 * 37 * 4)
        for i in 0..<(61 * 37) { bgra[i * 4] = rgb[i * 3 + 2]; bgra[i * 4 + 1] = rgb[i * 3 + 1]; bgra[i * 4 + 2] = rgb[i * 3] }
        let swapped = try #require(CGImage(width: 61, height: 37, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: 61 * 4, space: srgb,
                                           bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
                                           provider: CGDataProvider(data: Data(bgra) as CFData)!, decode: nil, shouldInterpolate: false,
                                           intent: .defaultIntent))
        #expect(try AppleSegmentation.Picture(swapped).sha256 == picture.sha256)
        let p3 = Make.image(width: 61, height: 37, space: try #require(CGColorSpace(name: CGColorSpace.displayP3)),
                            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder16Little.rawValue,
                            bitsPerComponent: 16)
        let once = try AppleSegmentation.Picture(p3), twice = try AppleSegmentation.Picture(p3)
        #expect(once.sha256 == twice.sha256 && once.sha256 != picture.sha256 && once.image.bitsPerComponent == 8)
        #expect(picture.sha256.count == 64 && RasterID(hex: picture.sha256) != nil)
    }

    @Test func warmingChangesNothingThatIsFound() throws {
        let picture = try Make.picture()
        let subject = try AppleSegmentation.subject(picture, source: Make.source), person = try AppleSegmentation.person(picture, source: Make.source)
        let water = try AppleSegmentation.waterScore(picture)
        AppleSegmentation.warm()
        let subjectAgain = try AppleSegmentation.subject(picture, source: Make.source), personAgain = try AppleSegmentation.person(picture, source: Make.source)
        #expect(subjectAgain.seed?.raster == subject.seed?.raster && subjectAgain.provenance == subject.provenance)
        #expect(personAgain.seed?.raster == person.seed?.raster && personAgain.provenance == person.provenance)
        #expect(try AppleSegmentation.waterScore(picture) == water)
    }

    @Test func anEmptyResultIsAResult() throws {
        let picture = try Make.picture()
        let decision = WaterVeto.Decision(gate: WaterScore(labels: [:]), ran: false, fired: false, candidateShare: 0, removedPixels: 0,
                                          removedSelectedShare: 0, removedSoftShare: 0,
                                          seedBefore: WaterVeto.quantize([Float](repeating: 0.49, count: 756 * 504), width: 756, height: 504).identity)
        let none = SmartSeed.sky(try Make.sky { _, _ in 0.49 }, decision: decision, picture: picture, source: Make.source)
        #expect(none.seed == nil && none.kind == .sky && none.provenance.parameters["veto"] == WaterVeto.version)
        #expect(SmartResult.nothingFoundMessage(.sky) == "No sky found in this frame")
        for kind in SmartKind.allCases { #expect(!SmartResult.nothingFoundMessage(kind).isEmpty) }
        let noSubject = SmartResult.nothingFound(.subject, none.provenance)
        let background = AppleSegmentation.background(from: noSubject)
        #expect(background.kind == .background && background.seed == nil && background.provenance == none.provenance)
        let one = SmartSeed.sky(try Make.sky { x, y in x == 10 && y == 10 ? 0.5 : 0 }, decision: decision, picture: picture, source: Make.source)
        #expect(one.seed?.raster.plane.filter { $0 >= SmartSeed.selectedLevel }.count == 1)
    }

    @Test func backgroundIsSubjectsRaster() throws {
        let raster = try MaskRaster(width: 512, height: 512, plane: (0..<(512 * 512)).map { $0 % 512 < 200 ? 255 : 0 })
        let provenance = Make.source.provenance(engine: AppleSegmentation.subjectEngine, revision: 1, parameters: [:], picture: try Make.picture())
        let subject = SmartResult.seed(SmartSeed(kind: .subject, raster: raster, provenance: provenance))
        let background = try #require(AppleSegmentation.background(from: subject).seed)
        #expect(background.kind == .background && background.raster == raster && background.raster.ref == subject.seed?.raster.ref)
        #expect(background.provenance == provenance)
    }

    @Test func provenanceRoundTripsThroughTheRecipesTypes() async throws {
        let picture = try Make.picture()
        let gate = WaterScore(labels: ["lake": 0.125, "ocean": 0.0625])
        let water = try WaterMap(side: 192, values: (0..<(192 * 192)).map { $0 / 192 >= 120 ? 0.9 : 0 }, square: 768, contentWidth: 768,
                                 contentHeight: 512, originX: 0, originY: 128,
                                 model: ModelProvenance(recipeID: "eomt-dinov3-l-ade150-sq768-f16-maps3-1", weightsSHA256: String(repeating: "4", count: 64),
                                                        canarySHA256: "63bdb66c474ed611e32d5ddcc274da3acae07a00b6270fbbcb136dcfd77e7a46",
                                                        fileSHA256: String(repeating: "5", count: 64)),
                                 mapsSHA256: String(repeating: "6", count: 64))
        let seed = try Make.sky { _, y in y < 200 ? 1 : y > 300 ? 0.9 : 0.2 }
        let result = await SmartSeed.sky(seed, picture: picture, source: Make.source, gate: gate) { water }
        let made = try #require(result.seed)
        #expect(made.kind == .sky && made.raster.width == 756 && made.raster.height == 504)
        let p = made.provenance
        #expect(p.engine == "coreai:da3-test" && p.engineRevision == "da3-test@sha256:" + String(repeating: "1", count: 64))
        #expect(p.input.kind == "neutral-print" && p.input.width == 96 && p.input.height == 64 && p.input.colorSpace == "sRGB")
        #expect(p.input.sourceSHA256 == Make.source.sourceSHA256 && p.input.decoderVersion == "raw9-test" && p.input.pinsVersion == "pins-test")
        #expect(p.parameters["input.sha256"] == picture.sha256 && p.operatingSystem == Make.source.operatingSystem)
        #expect(p.parameters["model.canary"] == String(repeating: "2", count: 64))
        let decision = try #require(WaterVeto.Decision(parameters: p.parameters))
        #expect(decision.fired && decision.ran && decision.gate == gate && decision.mapsSHA256 == water.mapsSHA256 && decision.waterModel == water.model)
        #expect(decision.seedBefore == WaterVeto.quantize(seed.values, width: 756, height: 504).identity)
        #expect(made.raster.plane[100 * 756 + 10] == 255 && made.raster.plane[400 * 756 + 10] == 0)

        let notes = MaskNotes(names: [:], rasters: [made.raster.identity.hex: p])
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let decoded = try JSONDecoder().decode(MaskNotes.self, from: encoder.encode(notes))
        #expect(decoded == notes)
        let back = try #require(decoded.rasters[made.raster.identity.hex])
        #expect(WaterVeto.Decision(parameters: back.parameters) == decision && WaterScore(parameters: back.parameters) == gate)
        var other = back.parameters
        other["veto"] = "water-veto-0"
        #expect(WaterVeto.Decision(parameters: other) == nil)

        let frame = try MaskFrame(orientation: 1, width: 7008, height: 4672, decoder: .raw9, lensCorrection: true)
        let mask = Mask(components: [MaskComponent(shape: .smart(made.selection(frame: frame)))])
        let set = try MaskSet(masks: [mask])
        #expect(set.rasters == [made.raster.ref] && notes.keeping(set) == notes)
        #expect(made.selection(frame: frame) == SmartSelection(kind: .sky, raster: made.raster.ref, frame: frame))
    }
}

@Suite(.serialized) struct AppleSegmentationSampleTests {
    static var hasSamples: Bool { NeutralPrintFixture.hasSamples }
    static let source = SeedSource(sourceSHA256: String(repeating: "0", count: 64), decoderVersion: "raw9", app: "ArgentCoreTests",
                                   created: Date(timeIntervalSince1970: 1_793_000_000))

    static let bush = CGRect(x: 0, y: 512, width: 1024, height: 683)
    static let signs = CGRect(x: 896, y: 1229, width: 308, height: 205)
    static let barrier = CGRect(x: 1689, y: 1280, width: 871, height: 427)

    static func crop(_ rect: CGRect) throws -> AppleSegmentation.Picture {
        try AppleSegmentation.Picture(try #require(try NeutralPrintFixture.print.get().image.cropping(to: rect)))
    }

    static func digests() throws -> [String] {
        var out: [String] = []
        for picture in [try NeutralPrintFixture.print.get(), try crop(bush), try crop(signs), try crop(barrier)] {
            let subject = try AppleSegmentation.subject(picture, source: source)
            let person = try AppleSegmentation.person(picture, source: source)
            out += [picture.sha256, subject.seed?.raster.identity.hex ?? "none", person.seed?.raster.identity.hex ?? "none",
                    person.provenance.parameters["maximum"] ?? "-", String(try AppleSegmentation.waterScore(picture).score.bitPattern, radix: 16)]
        }
        return out
    }

    @Test(.enabled(if: AppleSegmentationSampleTests.hasSamples))
    func visionGivesTheSameBytesEveryTime() throws {
        let first = try Self.digests()
        #expect(first.contains { $0 == "none" } && first.filter { $0 != "none" && $0.count == 64 }.count >= 7)
        for _ in 0..<4 { #expect(try Self.digests() == first) }
        let again = try AppleSegmentation.Picture(try NeutralPrintFixture.print.get().image)
        #expect(try AppleSegmentation.subject(again, source: Self.source) == AppleSegmentation.subject(try NeutralPrintFixture.print.get(), source: Self.source))
        print("MEASURE vision digests: \(first.joined(separator: " "))")
    }

    @Test(.enabled(if: AppleSegmentationSampleTests.hasSamples))
    func eachKindsSeedOnTheSample() throws {
        let whole = try NeutralPrintFixture.print.get()
        #expect(whole.width == 2560 && whole.height == 1707)

        let none = try AppleSegmentation.subject(whole, source: Self.source)
        #expect(none.seed == nil && none.kind == .subject && none.provenance.parameters["instances"] == "0")
        #expect(none.provenance.engine == "vision.foreground-instance" && none.provenance.engineRevision == "1")
        #expect(none.provenance.input.width == 2560 && none.provenance.input.height == 1707 && none.provenance.parameters["input.sha256"] == whole.sha256)
        #expect(try AppleSegmentation.background(whole, source: Self.source) == .nothingFound(.background, none.provenance))
        let nobody = try AppleSegmentation.person(whole, source: Self.source)
        #expect(nobody.seed == nil && nobody.provenance.parameters["returned"] == "2016x1512")
        #expect(Int(nobody.provenance.parameters["maximum"] ?? "") ?? 255 < 128)
        #expect(nobody.provenance.engine == "vision.person-segmentation" && nobody.provenance.parameters["quality"] == "accurate")

        let bush = try Self.crop(Self.bush)
        let subject = try #require(try AppleSegmentation.subject(bush, source: Self.source).seed)
        #expect(subject.kind == .subject && subject.raster.width == 512 && subject.raster.height == 512)
        #expect(subject.raster.plane.allSatisfy { $0 == 0 || $0 == 255 } && subject.raster.plane.contains(255))
        #expect(subject.provenance.parameters["instances"] == "1" && subject.provenance.input.width == 1024)
        let background = try #require(try AppleSegmentation.background(bush, source: Self.source).seed)
        #expect(background.kind == .background && background.raster == subject.raster && background.provenance == subject.provenance)

        let signs = try Self.crop(Self.signs)
        let both = try #require(try AppleSegmentation.subject(signs, source: Self.source).seed)
        #expect(both.provenance.parameters["instances"] == "2")
        let labels = try Self.labels(signs)
        #expect(Set(labels.plane.filter { $0 > 0 }).count == 2)
        #expect(both.raster.plane == labels.plane.map { $0 > 0 ? 255 : 0 })

        let barrier = try Self.crop(Self.barrier)
        let person = try #require(try AppleSegmentation.person(barrier, source: Self.source).seed)
        #expect(person.kind == .person && person.raster.width == 2016 && person.raster.height == 1512)
        #expect(person.raster.plane.contains { $0 > 0 && $0 < 255 } && person.provenance.parameters["maximum"] == nil)

        let water = try AppleSegmentation.waterScore(whole)
        #expect(water.labels.count == WaterGate.identifiers.count && !water.passes)
        print("MEASURE vision on DSC06673: whole print subject none, person none (matte maximum \(nobody.provenance.parameters["maximum"] ?? "?")); "
              + "bush subject \(subject.raster.plane.filter { $0 > 0 }.count) of 512 x 512 set, confidence \(subject.provenance.parameters["confidence"] ?? "?"); "
              + "signs 2 instances, \(both.raster.plane.filter { $0 > 0 }.count) set; barrier person \(person.raster.plane.filter { $0 >= 128 }.count) selected of 2016 x 1512; "
              + "water score \(water.score) (\(water.parameters["gate.labels"] ?? ""))")
    }

    static func labels(_ picture: AppleSegmentation.Picture) throws -> (width: Int, height: Int, plane: [UInt8]) {
        let request = VNGenerateForegroundInstanceMaskRequest()
        try VNImageRequestHandler(cgImage: picture.image, orientation: .up, options: [:]).perform([request])
        return try AppleSegmentation.plane(of: try #require(request.results?.first).instanceMask)
    }

    @Test(.enabled(if: AppleSegmentationSampleTests.hasSamples))
    func aPortraitPictureGetsAPortraitMatte() throws {
        for (rect, name) in [(CGRect(x: 0, y: 0, width: 2560, height: 1707), "print"), (Self.signs, "signs")] {
            let landscape = try Self.crop(rect)
            let w = landscape.height, h = landscape.width
            let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
            let context = try #require(CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: space,
                                                 bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
            context.translateBy(x: CGFloat(w), y: 0)
            context.rotate(by: .pi / 2)
            context.draw(landscape.image, in: CGRect(x: 0, y: 0, width: h, height: w))
            let portrait = try AppleSegmentation.Picture(try #require(context.makeImage()))
            #expect(portrait.width == landscape.height && portrait.height == landscape.width)
            #expect(try AppleSegmentation.person(portrait, source: Self.source).provenance.parameters["returned"] == "1512x2016", "\(name)")
            if name == "signs" {
                let seed = try #require(try AppleSegmentation.subject(portrait, source: Self.source).seed)
                #expect(seed.raster.width == 512 && seed.raster.height == 512)
            }
        }
    }

    @Test(.enabled(if: AppleSegmentationSampleTests.hasSamples))
    func aSkyClickBelowTheGateNeverLoadsEoMT() async throws {
        let picture = try NeutralPrintFixture.print.get()
        let gate = try AppleSegmentation.waterScore(picture)
        #expect(!gate.passes, "the sample, a garden wall, has no water: \(gate.score)")
        let seed = try Make.sky { _, y in y < 60 ? 0.9 : 0.1 }
        let asked = Counter()
        let result = try await SmartSeed.sky(seed, picture: picture, source: Self.source, gate: gate) {
            asked.add()
            throw MaskError.invalid("EoMT was asked for")
        }
        #expect(asked.value == 0)
        let made = try #require(result.seed)
        #expect(made.raster == WaterVeto.quantize(seed.values, width: 756, height: 504))
        let decision = try #require(WaterVeto.Decision(parameters: made.provenance.parameters))
        #expect(!decision.ran && !decision.fired && decision.gate == gate && made.provenance.parameters["eomt.maps"] == nil)
    }

    @Test(.enabled(if: AppleSegmentationSampleTests.hasSamples))
    func visionGivesTheSameBytesInEveryProcess() throws {
        let got = try Self.digests()
        let os = ProcessInfo.processInfo.operatingSystemVersionString
        guard os == Pinned.operatingSystem else {
            print("MEASURE vision pins are stale: \(os), print \(got[0]); pinned \(Pinned.operatingSystem), print \(Pinned.digests[0]). Now: \(got)")
            return
        }
        #expect(got.first == Pinned.digests.first, "the print changed on the pinned build; pin again from it if that was meant. Now: \(got)")
        #expect(got == Pinned.digests)
    }

    enum Pinned {
        static let operatingSystem = "Version 27.2 (Build 26B123)"
        static let digests = [
            "37adb0470708fb46845385b54ff8b5c281b63298e73ef550434064013d090fbb", "none", "none", "51", "399837f0",
            "d6908aea023d4c02f3d6be135315f3d57ebfe81882fd95dd55bfdfb5e1c260fb", "855d11787541d5c1aed1fc2b8df06cd3e3acedae0f0a5a6031541a056632263c", "none", "6", "3ac965f4",
            "9ea7ec8b929e6e8d8a791912c4537e30851a0808196968b2c937c44c5c3bf4ed", "28a782b90249ae64d996c3bf03a17fd2926b830fec6520ea99e53e85ba5743db", "none", "7", "399837f0",
            "42b89d6165368c982f3f510ea833637c7e8eba046525785afef065f14adcf9ca", "944418c155be98d2d6c72c2374208c74dc2765ea5a083263c168981ab38e9541", "50d368f1aecf4c1bb22dd4500cd5a38cf8f0d73209fbda130023e5253ee2ff78", "-", "3b1088e5",
        ]
    }
}
