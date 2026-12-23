import CoreGraphics
import Foundation
import ImageIO
import Testing
@testable import ArgentCore
@testable import ArgentRoll

@Suite(.serialized, .timeLimit(.minutes(1)))
struct GeometryDevelopTests {
    private static let sourceWidth = 320
    private static let sourceHeight = 224

    private struct Fixture {
        let directory: URL
        let library: URL
        let frame: Frame
        let stock: Stock
        let digests: SourceDigests
        let writer: RecipeWriter

        init() throws {
            directory = try temporaryFolder()
            library = directory.appendingPathComponent("library")
            digests = SourceDigests(settle: 0)
            writer = RecipeWriter(digests: digests)
            let raw = directory.appendingPathComponent("Fixture.dng")
            do {
                try Self.raw().write(to: raw)
                frame = try Frame(id: 0, url: raw, info: ARWFrameInfo.read(from: raw))
                try writeToyStock(id: "toy", in: directory)
                stock = try #require(StockLibrary.load(from: directory).stocks.first)
            } catch {
                try? FileManager.default.removeItem(at: directory)
                throw error
            }
        }

        func remove() { try? FileManager.default.removeItem(at: directory) }

        func previews() throws -> FilmPreviews {
            try FilmPreviews(stocks: [stock], frameImageBytes: 0, decoderChoices: DecoderChoices(route: .apple), digests: digests)
        }

        func developer() throws -> RollDeveloper {
            try RollDeveloper(stocks: [stock], software: "Argent test", library: library, digests: digests,
                              maxIdlePoolBytes: 0, decoderChoices: DecoderChoices(route: .apple), recipeWriter: writer)
        }

        func job(geometry: GeometrySettings) async throws -> RollDeveloper.Job {
            let digest = try RecipeStore.sha256(of: frame.url)
            let roll = RollControls()
            let baseline = AutomaticBaseline(sourceSHA256: digest, stockID: stock.id, stockDigest: stock.digest,
                controls: roll, aim: PrintAim(), analysisVersion: ExposureAnalysis.currentVersion,
                baseRender: Recipe.Render(settings: DevelopSettings(), grain: .off))
            let edit = ManualEdit(adjustments: .identity.settingGeometry(geometry), baseline: baseline)
            let recipe = try Recipe.make(frame: frame, byteCount: RecipeStore.byteCount(of: frame.url), stock: stock,
                                         stockDigest: stock.digest, roll: roll, own: FrameControls(), manual: edit)
            let saved = try await writer.commit(recipe: recipe, for: frame, library: library)
            return RollDeveloper.Job(frame: frame, recipe: saved)
        }

        private static func raw() -> Data {
            func short(_ values: UInt16...) -> Data { words(values) }
            func long(_ values: UInt32...) -> Data { words(values) }
            func words<T: FixedWidthInteger>(_ values: [T]) -> Data {
                values.reduce(into: Data()) { bytes, value in
                    withUnsafeBytes(of: value.littleEndian) { bytes.append(contentsOf: $0) }
                }
            }
            let width: UInt32 = 320, height: UInt32 = 224, count = width * height
            let tags: [(UInt16, UInt16, UInt32, Data)] = [
                (254, 4, 1, long(0)), (256, 4, 1, long(width)), (257, 4, 1, long(height)),
                (258, 3, 1, short(16)), (259, 3, 1, short(1)), (262, 3, 1, short(32803)),
                (271, 2, 7, Data("Argent\0".utf8)), (272, 2, 8, Data("Fixture\0".utf8)),
                (273, 4, 1, Data()), (274, 3, 1, short(1)), (277, 3, 1, short(1)),
                (278, 4, 1, long(height)), (279, 4, 1, long(count * 2)), (284, 3, 1, short(1)),
                (33421, 3, 2, short(2, 2)), (33422, 1, 4, Data([0, 1, 1, 2])),
                (50706, 1, 4, Data([1, 4, 0, 0])), (50707, 1, 4, Data([1, 1, 0, 0])),
                (50708, 2, 15, Data("Argent Fixture\0".utf8)), (50710, 1, 3, Data([0, 1, 2])),
                (50711, 3, 1, short(1)), (50714, 3, 1, short(0)), (50717, 4, 1, long(4095)),
                (50721, 10, 9, long(1, 1, 0, 1, 0, 1, 0, 1, 1, 1, 0, 1, 0, 1, 0, 1, 1, 1)),
                (50728, 5, 3, long(1, 1, 1, 1, 1, 1)), (50778, 3, 1, short(21))
            ]
            let extraStart = 8 + 2 + 12 * tags.count + 4
            let stripStart = extraStart + tags.reduce(0) { $0 + ($1.3.count > 4 ? $1.3.count : 0) }
            var data = Data("II".utf8) + short(42) + long(8) + short(UInt16(tags.count))
            var extra = Data()
            for (tag, type, count, value) in tags {
                data += short(tag, type) + long(count)
                if tag == 273 {
                    data += long(UInt32(stripStart))
                } else if value.count > 4 {
                    data += long(UInt32(extraStart + extra.count))
                    extra += value
                } else {
                    data += value + Data(count: 4 - value.count)
                }
            }
            let pixels = (0..<count).map { index -> UInt16 in
                let x = index % width, y = index / width
                let checker: UInt32 = (x / 24 + y / 24) % 2 == 0 ? 0 : 350
                return UInt16(500 + 3 * x + 5 * y + checker)
            }
            return data + long(0) + extra + words(pixels)
        }
    }

    private func halfCrop() throws -> GeometrySettings.CropRect {
        try .init(x: 0.25, y: 0.25, width: 0.5, height: 0.5)
    }

    private func warp(straighten: Float = 7.5) throws -> GeometrySettings {
        try GeometrySettings(crop: halfCrop(), straighten: straighten, perspective: .init(vertical: -20))
    }

    private func settings(_ geometry: GeometrySettings) throws -> DevelopSettings {
        DevelopSettings(manual: try ManualRenderSettings(adjustments: .identity.settingGeometry(geometry), referenceStops: 0))
    }

    private func resolve(_ geometry: GeometrySettings, cropped: Bool = true) throws -> ResolvedGeometry {
        try ResolvedGeometry(geometry, sourceWidth: Self.sourceWidth, sourceHeight: Self.sourceHeight, applyCrop: cropped)
    }

    private func writtenFile(_ outcomes: [RollDeveloper.Outcome]) throws -> URL {
        let file = try #require(outcomes.first?.file, "\(outcomes)")
        try #require(outcomes == [.developed(file)], "\(outcomes)")
        return file
    }

    private func expectSize(_ image: CGImage, _ geometry: ResolvedGeometry) {
        #expect(image.width == geometry.outputWidth)
        #expect(image.height == geometry.outputHeight)
    }

    private func expectExport(_ file: URL, geometry: ResolvedGeometry, fixture: Fixture) async throws {
        #expect(FileManager.default.fileExists(atPath: file.path))
        let source = try #require(CGImageSourceCreateWithURL(file as CFURL, nil))
        let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        expectSize(image, geometry)
        let properties = try #require(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
        let exif = try #require(properties[kCGImagePropertyExifDictionary] as? [CFString: Any])
        #expect(exif[kCGImagePropertyExifPixelXDimension] as? Int == geometry.outputWidth)
        #expect(exif[kCGImagePropertyExifPixelYDimension] as? Int == geometry.outputHeight)
        let tiff = try #require(properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any])
        #expect(tiff[kCGImagePropertyTIFFOrientation] as? Int == 1)

        let persisted = try #require(try await fixture.writer.load(for: fixture.frame, library: fixture.library))
        #expect(persisted.version == 23)
        let developed = try #require(persisted.develops.last)
        #expect(developed.file == file.path)
        #expect(developed.width == geometry.outputWidth && developed.height == geometry.outputHeight)
        #expect(developed.renderVersion?.contains("+geometry-\(GeometryStage.version)") == true)
    }

    private static let formats: [OutputSettings.Format] = [.jpeg, .heic, .tiff16]

    @Test(arguments: formats)
    func cropAndClockwiseRotationWriteUprightDimensions(format: OutputSettings.Format) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let developer = try fixture.developer()
        let output = OutputSettings(format: format, grain: .off)
        let variants: [(name: String, geometry: GeometrySettings, width: Int, height: Int)] = [
            ("crop", try GeometrySettings(crop: halfCrop()), 160, 112),
            ("rotate", try GeometrySettings(orientation: .init(quarterTurns: 1)), 224, 320)
        ]

        for variant in variants {
            let resolved = try resolve(variant.geometry)
            #expect(resolved.outputWidth == variant.width && resolved.outputHeight == variant.height)
            let job = try await fixture.job(geometry: variant.geometry)
            let destination = fixture.directory.appendingPathComponent(variant.name)
            let file = try writtenFile(await developer.develop([job], to: destination, output: output))
            try await expectExport(file, geometry: resolved, fixture: fixture)
        }
    }

    @Test(arguments: formats)
    func warpedExportResumesUntilStraightenChanges(format: OutputSettings.Format) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let developer = try fixture.developer()
        let output = OutputSettings(format: format, grain: .off)
        let destination = fixture.directory.appendingPathComponent("export")
        let geometry = try warp()
        let job = try await fixture.job(geometry: geometry)
        let file = try writtenFile(await developer.develop([job], to: destination, output: output))
        try await expectExport(file, geometry: resolve(geometry), fixture: fixture)
        #expect(await developer.develop([job], to: destination, output: output) == [.alreadyDeveloped(file)])

        let changed = try warp(straighten: 10)
        let edited = try await fixture.job(geometry: changed)
        #expect(await developer.develop([edited], to: destination, output: output) == [.developed(file)])
        try await expectExport(file, geometry: resolve(changed), fixture: fixture)
        let persisted = try #require(try await fixture.writer.load(for: fixture.frame, library: fixture.library))
        #expect(persisted.develops.last?.render.manual?.adjustments.geometry == changed)
    }

    @Test(arguments: formats)
    func customSizeResumesSeparatelyAndKeepsTheLargerFile(format: OutputSettings.Format) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let developer = try fixture.developer()
        let geometry = try GeometrySettings(crop: halfCrop(), orientation: .init(quarterTurns: 1))
        let job = try await fixture.job(geometry: geometry)
        let all = OutputSettings(format: format, grain: .off)
        let destination = fixture.directory.appendingPathComponent("export")
        let full = try writtenFile(await developer.develop([job], to: destination, output: all))
        let original = try Data(contentsOf: full)
        for edge in [100, 2048] {
            let limit = try #require(OutputSettings.Size.LongEdge(edge))
            let output = OutputSettings(format: format, size: .custom(limit), grain: .off)
            let file = try writtenFile(await developer.develop([job], to: destination, output: output))
            #expect(file != full && file.deletingPathExtension().lastPathComponent.hasSuffix("-\(edge)px"))
            let source = try #require(CGImageSourceCreateWithURL(file as CFURL, nil))
            let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
            #expect(image.width == min(edge, 160) * 7 / 10 && image.height == min(edge, 160))
            let props = try #require(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
            let exif = try #require(props[kCGImagePropertyExifDictionary] as? [CFString: Any])
            #expect(exif[kCGImagePropertyExifPixelXDimension] as? Int == image.width)
            #expect(exif[kCGImagePropertyExifPixelYDimension] as? Int == image.height)
            let persisted = try #require(try await fixture.writer.load(for: fixture.frame, library: fixture.library))
            #expect(persisted.version == 28 && persisted.requiredVersion == 28)
            let bytes = try persisted.encoded()
            #expect(throws: Recipe.ReadFailure.unsupportedVersion(28)) {
                try Recipe.decodeStrict(bytes, readerVersion: 27)
            }
            var mislabelled = persisted
            mislabelled.version = 27
            #expect(throws: Recipe.ReadFailure.invalid("a custom export size requires recipe version 28")) {
                try mislabelled.validate()
            }
            let receipt = try #require(persisted.develops.last)
            #expect(receipt.width == image.width && receipt.height == image.height && receipt.output == output)
            #expect(await developer.develop([job], to: destination, output: output) == [.alreadyDeveloped(file)])
        }
        #expect(try Data(contentsOf: full) == original)
        #expect(await developer.develop([job], to: destination, output: all) == [.developed(full)])
        #expect(await developer.develop([job], to: destination, output: all) == [.alreadyDeveloped(full)])
    }

    @Test func theThreeFourPresetFindsAFileDevelopedAtATypedLongEdge() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let developer = try fixture.developer()
        let job = try await fixture.job(geometry: try GeometrySettings(crop: halfCrop(), orientation: .init(quarterTurns: 1)))
        let destination = fixture.directory.appendingPathComponent("export")
        let typed = OutputSettings(size: .custom(try #require(.init(1440))), grain: .off, quality: 90)
        let file = try writtenFile(await developer.develop([job], to: destination, output: typed))
        #expect(file.deletingPathExtension().lastPathComponent.hasSuffix("-1440px"))
        let source = try #require(CGImageSourceCreateWithURL(file as CFURL, nil))
        let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        #expect(image.width == 112 && image.height == 160)

        let preset = OutputSettings(format: .heic, space: .displayP3, grain: .off).applyingInstagramPreset(.instagramThreeFour)
        #expect(await developer.develop([job], to: destination, output: preset) == [.alreadyDeveloped(file)])
    }

    @Test func customSizePreservesPresetBytesAndValidatesTheLongEdge() throws {
        typealias Size = OutputSettings.Size
        for (size, raw) in [(Size.full, 0), (.instagramFeed, 1080), (.instagramPortrait, 1350),
                            (.longEdge2048, 2048), (.longEdge4096, 4096)] {
            let bytes = Data(String(raw).utf8)
            #expect(try JSONDecoder().decode(Size.self, from: bytes) == size)
            #expect(try JSONEncoder().encode(size) == bytes)
        }
        for n in [1, 1000, 1350, 2048, 4096, Size.LongEdge.range.upperBound] {
            let size = Size.custom(try #require(Size.LongEdge(n)))
            let value = OutputSettings(size: size)
            #expect(size.longEdge == n && size.fileSuffix == "-\(n)px")
            let data = try JSONEncoder().encode(value)
            #expect(try JSONDecoder().decode(OutputSettings.self, from: data) == value)
        }
        for n in [0, -1, Size.LongEdge.range.upperBound + 1, Int.max] {
            #expect(Size.LongEdge(n) == nil)
            let bad = Data("{\"longEdge\":\(n)}".utf8)
            #expect(throws: DecodingError.self) { try JSONDecoder().decode(Size.self, from: bad) }
        }
    }

    @Test func longEdgeResizeUsesTheRotatedAndCroppedTexture() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let geometry = try GeometrySettings(crop: .init(x: 0.25, y: 0.25, width: 0.5, height: 0.25),
                                            orientation: .init(quarterTurns: 1))
        let gpu = try GPU(maxIdlePoolBytes: 0)
        let decoded = try AppleRawDecoder(gpu: gpu).decode(fixture.frame.url, options: DecodeOptions())
        let transformed = try GeometryStage(gpu: gpu).apply(decoded.image, resolved: resolve(geometry))
        #expect(transformed.width == 112 && transformed.height == 80)
        let picture = try ImageEncoder(gpu: gpu).picture(transformed.texture, colorSpace: gpu.workingColorSpace,
                                                         format: .jpeg(quality: 0.92), longEdge: 56)
        #expect(picture.width == 56 && picture.height == 40)
    }

    @Test func geometryNeedsNoExtraBudgetAndTrimLeavesNoIdlePool() async throws {
        let geometry = try warp()
        for settings in [DevelopSettings(), try settings(geometry)] {
            #expect(DevelopBudget.geometryCost(settings: settings, width: 7008, height: 4672) == 0)
        }

        let fixture = try Fixture()
        defer { fixture.remove() }
        let developer = try fixture.developer()
        let job = try await fixture.job(geometry: geometry)
        let destination = fixture.directory.appendingPathComponent("export")
        _ = try writtenFile(await developer.develop([job], to: destination, output: OutputSettings(grain: .off)))
        developer.trim()
        #expect(developer.heldReport.contains("developer pool idle 0 MB"), "\(developer.heldReport)")
    }

    @Test func frameDecodeSideOversamplesCropsUpToTheInteractiveLimit() throws {
        let crop = try GeometrySettings(crop: halfCrop())
        #expect(FilmPreviews.maximumInteractiveCropDecodeSide == 4912)
        #expect(FilmPreviews.frameDecodeSide(forPixels: 2560, geometry: .identity) == 2560)
        #expect(FilmPreviews.frameDecodeSide(forPixels: 2560, geometry: crop) == 4912)
        #expect(FilmPreviews.frameDecodeSide(forPixels: 1000, geometry: crop) == 2000)
        #expect(FilmPreviews.frameDecodeSide(forPixels: 1000, geometry: crop, cropped: false) == 1000)
        #expect(FilmPreviews.frameDecodeSide(forPixels: 7008, geometry: crop) == 7008)
    }

    @Test func aCropOfItsDecodeHasThePixelsAskedFor() throws {
        for (width, height) in [(0.98, 0.98), (0.8, 0.8), (0.77, 0.77), (0.5, 1), (0.49, 0.98), (0.3, 0.6)] as [(Float, Float)] {
            for turns in [0, 1] {
                let geometry = try GeometrySettings(crop: .init(width: turns == 0 ? width : height, height: turns == 0 ? height : width),
                                                    orientation: .init(quarterTurns: turns))
                let missed = (200...1536).filter { pixels in
                    let side = FilmPreviews.frameDecodeSide(forPixels: pixels, geometry: geometry)
                    let decode = InHouseDecoder.scaledSize(width: 7008, height: 4672, scale: Float(side) / 7008)
                    let (long, short) = (decode.width, decode.height)
                    let crop = geometry.crop.pixelSize(canvasWidth: turns == 0 ? long : short, canvasHeight: turns == 0 ? short : long)
                    return max(crop.width, crop.height) != pixels
                }
                #expect(missed.isEmpty, "\(width) by \(height), \(turns) turns: \(missed.prefix(5))")
            }
        }
    }

    @Test func frameDecodeSideAccountsForCanvasAspectAndActualSize() throws {
        let url = URL(fileURLWithPath: "/fixture.ARW")
        let landscape = Frame(id: 0, url: url, info: .init(orientation: .up))
        let portrait = Frame(id: 1, url: url, info: .init(orientation: .right))
        let square = try GeometrySettings(crop: .init(width: 2 / 3))
        let fourByFive = try GeometrySettings(crop: .init(width: 8 / 15))
        let turnedSquare = try GeometrySettings(crop: .init(height: 2 / 3), orientation: .init(quarterTurns: 1))
        let sixteenByNine = try GeometrySettings(crop: .init(height: 3 / 8))

        #expect(FilmPreviews.sourceAspect(for: landscape) == 3.0 / 2.0)
        #expect(FilmPreviews.sourceAspect(for: portrait) == 2.0 / 3.0)
        #expect(FilmPreviews.frameDecodeSide(forPixels: 2560, frame: landscape, geometry: square) == 3840)
        #expect(FilmPreviews.frameDecodeSide(forPixels: 2560, frame: landscape, geometry: fourByFive) == 3840)
        #expect(FilmPreviews.frameDecodeSide(forPixels: 2560, frame: landscape, geometry: turnedSquare) == 3840)
        #expect(FilmPreviews.frameDecodeSide(forPixels: 2560, frame: portrait, geometry: sixteenByNine) == 3840)
        #expect(FilmPreviews.frameDecodeSide(forPixels: 4672, frame: landscape, geometry: square) == 4912)
        #expect(FilmPreviews.frameDecodeSide(forPixels: 4672, frame: landscape, geometry: square, maximumSide: 7008) == 7008)
    }

    @Test func cacheKeysSeparateCroppedCanvasesAndIgnoreNeutralEditingIntent() throws {
        let geometry = try GeometrySettings(crop: halfCrop())
        let settings = try settings(geometry)
        let cropped = RenderedImageKey.film("raw", stock: 0, stockID: "toy", settings: settings,
                                            space: .sRGB, pixels: 160, frameSized: true)
        let uncropped = RenderedImageKey.film("raw", stock: 0, stockID: "toy", settings: settings,
                                              space: .sRGB, pixels: 160, frameSized: true, cropped: false)
        #expect(cropped != uncropped && cropped.slot != uncropped.slot)

        let neutral = RenderedImageKey.neutral("raw", space: .sRGB, pixels: 160, geometry: geometry)
        let full = RenderedImageKey.neutral("raw", space: .sRGB, pixels: 160)
        let uncroppedNeutral = RenderedImageKey.neutral("raw", space: .sRGB, pixels: 160, geometry: geometry, cropped: false)
        #expect(neutral != full)
        #expect(neutral != uncroppedNeutral && neutral.slot != uncroppedNeutral.slot)
        for intent in [try GeometrySettings(crop: geometry.crop, aspectLock: .square),
                       try GeometrySettings(crop: geometry.crop, constrainToImage: false)] {
            #expect(RenderedImageKey.neutral("raw", space: .sRGB, pixels: 160, geometry: intent) == neutral)
        }
    }

    @Test func croppedFilmEditAndAutomaticComparisonCanRenderTogether() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let films = try fixture.previews()
        let geometry = try GeometrySettings(crop: halfCrop())
        let cropOnly = try settings(geometry)
        var edited = cropOnly
        edited.manual = try ManualRenderSettings(adjustments: cropOnly.manual.adjustments.setting(.exposure, to: 0.75),
                                                 referenceStops: cropOnly.manual.referenceStops)

        func automatic(_ settings: DevelopSettings) throws -> DevelopSettings {
            var automatic = settings
            automatic.manual = try ManualRenderSettings(
                adjustments: .identity.setting([.lens, .geometry], from: settings.manual.adjustments),
                referenceStops: settings.manual.referenceStops, version: settings.manual.version)
            return automatic
        }

        func key(_ settings: DevelopSettings) -> RenderedImageKey {
            RenderedImageKey.film("raw", stock: 0, stockID: fixture.stock.id, settings: settings,
                                  space: .sRGB, pixels: 160, frameSized: true)
        }

        let comparison = try automatic(edited)
        let editedKey = key(edited), comparisonKey = key(comparison)
        #expect(editedKey.isManual)
        #expect(!comparisonKey.isManual)
        #expect(editedKey.family == comparisonKey.family && editedKey.slot != comparisonKey.slot)
        let cropOnlyKey = key(cropOnly), cropOnlyComparisonKey = key(try automatic(cropOnly))
        #expect(cropOnlyKey == cropOnlyComparisonKey && cropOnlyKey.slot == cropOnlyComparisonKey.slot)

        async let editedRender = films.frameFilm(fixture.frame, stock: 0, settings: edited, space: .sRGB, pixels: 160)
        async let comparisonRender = films.frameFilm(fixture.frame, stock: 0, settings: comparison, space: .sRGB, pixels: 160)
        let (editedImage, comparisonImage) = await (editedRender, comparisonRender)
        let editedPicture = try #require(editedImage)
        let comparisonPicture = try #require(comparisonImage)
        #expect(editedPicture !== comparisonPicture)
        #expect(try #require(editedPicture.dataProvider?.data) as Data != #require(comparisonPicture.dataProvider?.data) as Data)

        let cropOnlyImage = await films.frameFilm(fixture.frame, stock: 0, settings: cropOnly, space: .sRGB, pixels: 160)
        #expect(cropOnlyImage === comparisonPicture)
    }

    @Test func cropSessionReusesFilmWhileGeometryChangesAndReleasesItOnClearOrTrim() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let films = try fixture.previews()
        let crop = try halfCrop()
        let initial = try settings(GeometrySettings(crop: crop))
        let first = try #require(await films.frameFilm(fixture.frame, stock: 0, settings: initial,
                                                       space: .sRGB, pixels: 320, cropped: false))
        let firstPixels = try #require(first.dataProvider?.data) as Data
        #expect(films.hasCropSessionFilm)
        #expect(films.cropSessionStatistics.misses == 1)

        let shiftedCrop = try GeometrySettings.CropRect(x: 0.125, y: 0.25, width: 0.5, height: 0.5)
        let straighter = try settings(GeometrySettings(crop: shiftedCrop, straighten: 7.5))
        let warped = try settings(GeometrySettings(crop: shiftedCrop, straighten: 7.5, perspective: .init(vertical: -20)))
        var previousPixels = firstPixels
        for changed in [straighter, warped] {
            let image = try #require(await films.frameFilm(fixture.frame, stock: 0, settings: changed,
                                                           space: .sRGB, pixels: 320, cropped: false))
            let pixels = try #require(image.dataProvider?.data) as Data
            #expect(pixels != previousPixels)
            previousPixels = pixels
        }
        #expect(films.cropSessionStatistics.hits >= 2)
        #expect(films.cropSessionStatistics.misses == 1)
        let held = films.heldBytes
        films.clearCropSession()
        #expect(!films.hasCropSessionFilm)
        #expect(films.heldBytes < held)

        _ = try #require(await films.frameFilm(fixture.frame, stock: 0, settings: initial,
                                               space: .sRGB, pixels: 320, cropped: false))
        #expect(films.hasCropSessionFilm)
        films.trimForDevelop()
        #expect(!films.hasCropSessionFilm)
    }

    @Test func neutralAndFilmFramePreviewsShareGeometryAndCacheTheirPictures() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let films = try fixture.previews()
        let cases: [(geometry: GeometrySettings, pixels: Int, cropped: Bool)] = [
            (try GeometrySettings(crop: halfCrop()), 160, true),
            (try GeometrySettings(orientation: .init(quarterTurns: 1)), 320, true),
            (try warp(), 320, false)
        ]
        for item in cases {
            let settings = try settings(item.geometry)
            let film = try #require(await films.frameFilm(fixture.frame, stock: 0, settings: settings,
                                                          space: .sRGB, pixels: item.pixels, cropped: item.cropped))
            let neutral = try #require(await films.frameNeutral(fixture.frame, lens: settings.lens,
                space: .sRGB, pixels: item.pixels, geometry: item.geometry, cropped: item.cropped))
            let resolved = try resolve(item.geometry, cropped: item.cropped)
            expectSize(film, resolved)
            expectSize(neutral, resolved)
            #expect(neutral.width == film.width && neutral.height == film.height)
            #expect(films.cachedFrameFilm(fixture.frame, stock: 0, settings: settings, space: .sRGB,
                                           pixels: item.pixels, cropped: item.cropped) === film)
            #expect(films.cachedFrameNeutral(fixture.frame, lens: settings.lens, space: .sRGB,
                pixels: item.pixels, geometry: item.geometry, cropped: item.cropped) === neutral)
        }
    }

    @Test func contactSheetThumbnailsRotateAndCrop() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let films = try fixture.previews()
        let rotation = GeometrySettings.Orientation(quarterTurns: 1)
        for geometry in [GeometrySettings.identity, try GeometrySettings(orientation: rotation),
                         try GeometrySettings(crop: halfCrop(), orientation: rotation)] {
            let image = try #require(await films.film(fixture.frame, stock: 0, settings: settings(geometry),
                                                      space: .sRGB, maxPixelSize: 320))
            expectSize(image, try resolve(geometry))
        }
    }

    @Test func printLimitsProbeStripsGeometry() throws {
        var edited = try settings(warp())
        edited.printExposure = 0.5
        let probe = try #require(FilmPreviews.printLimitsProbe(edited))
        #expect(probe.geometry == .identity)
        #expect(probe.printExposure == edited.printExposure)
    }

    @Test func offWindowFilmPreviewRotatesAndCrops() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let films = try fixture.previews()
        let geometry = try GeometrySettings(crop: halfCrop(), orientation: .init(quarterTurns: 1))
        let request = OffWindowPreviews.Request(frame: fixture.frame, picture: .film(stock: 0, settings: try settings(geometry)),
                                                space: .sRGB, pixels: 160)
        let preview = try await films.offWindowPreview(request)
        #expect(preview.image.width == 112 && preview.image.height == 160)
        expectSize(preview.image, try resolve(geometry))
    }

    @Test func zoomedCropLiftsDecodeCapInsteadOfReusingCappedFitRender() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let films = try fixture.previews()
        let tightCrop = try GeometrySettings(crop: .init(x: 0.375, y: 0.375, width: 0.25, height: 0.25))
        let cropSettings = try settings(tightCrop)
        let outputPixels = 80
        let cappedMaxSide = 160
        let nativeMaxSide = Self.sourceWidth

        #expect(FilmPreviews.frameDecodeSide(forPixels: outputPixels, frame: fixture.frame, geometry: tightCrop,
                                             maximumSide: cappedMaxSide) == cappedMaxSide)
        #expect(FilmPreviews.frameDecodeSide(forPixels: outputPixels, frame: fixture.frame, geometry: tightCrop,
                                             maximumSide: nativeMaxSide) == nativeMaxSide)

        let fittedFilm = try #require(await films.frameFilm(fixture.frame, stock: 0, settings: cropSettings, space: .sRGB,
                                                            pixels: outputPixels, maximumDecodeSide: cappedMaxSide))
        let fittedNeutral = try #require(await films.frameNeutral(fixture.frame, lens: cropSettings.lens, space: .sRGB,
                                                                  pixels: outputPixels, geometry: tightCrop,
                                                                  maximumDecodeSide: cappedMaxSide))
        #expect(fittedFilm.width == 40 && fittedFilm.height == 28)
        #expect(fittedNeutral.width == 40 && fittedNeutral.height == 28)
        #expect(films.cachedFrameFilm(fixture.frame, stock: 0, settings: cropSettings, space: .sRGB,
                                      pixels: outputPixels, maximumDecodeSide: cappedMaxSide) === fittedFilm)
        #expect(films.cachedFrameFilm(fixture.frame, stock: 0, settings: cropSettings, space: .sRGB,
                                      pixels: outputPixels, maximumDecodeSide: nativeMaxSide) == nil)
        #expect(films.cachedFrameNeutral(fixture.frame, lens: cropSettings.lens, space: .sRGB,
                                         pixels: outputPixels, geometry: tightCrop,
                                         maximumDecodeSide: cappedMaxSide) === fittedNeutral)
        #expect(films.cachedFrameNeutral(fixture.frame, lens: cropSettings.lens, space: .sRGB,
                                         pixels: outputPixels, geometry: tightCrop,
                                         maximumDecodeSide: nativeMaxSide) == nil)

        #expect(await films.refineFrame(fixture.frame, lens: cropSettings.lens, pixels: outputPixels,
                                        geometry: tightCrop, maximumDecodeSide: cappedMaxSide))
        let refinedFittedFilm = try #require(await films.frameFilm(fixture.frame, stock: 0, settings: cropSettings, space: .sRGB,
                                                                   pixels: outputPixels, maximumDecodeSide: cappedMaxSide))
        let refinedFittedNeutral = try #require(await films.frameNeutral(fixture.frame, lens: cropSettings.lens, space: .sRGB,
                                                                         pixels: outputPixels, geometry: tightCrop,
                                                                         maximumDecodeSide: cappedMaxSide))
        #expect(refinedFittedFilm.width == 40 && refinedFittedFilm.height == 28)
        #expect(refinedFittedNeutral.width == 40 && refinedFittedNeutral.height == 28)
        #expect(films.isRefinedFrameFilm(refinedFittedFilm, frame: fixture.frame, stock: 0, settings: cropSettings,
                                         space: .sRGB, pixels: outputPixels, maximumDecodeSide: cappedMaxSide))
        #expect(!films.isRefinedFrameFilm(refinedFittedFilm, frame: fixture.frame, stock: 0, settings: cropSettings,
                                          space: .sRGB, pixels: outputPixels, maximumDecodeSide: nativeMaxSide))

        let zoomedFilm = try #require(await films.frameFilm(fixture.frame, stock: 0, settings: cropSettings, space: .sRGB,
                                                            pixels: outputPixels, maximumDecodeSide: nativeMaxSide))
        let zoomedNeutral = try #require(await films.frameNeutral(fixture.frame, lens: cropSettings.lens, space: .sRGB,
                                                                  pixels: outputPixels, geometry: tightCrop,
                                                                  maximumDecodeSide: nativeMaxSide))
        #expect(zoomedFilm.width == 80 && zoomedFilm.height == 56)
        #expect(zoomedNeutral.width == 80 && zoomedNeutral.height == 56)
        #expect(films.cachedFrameFilm(fixture.frame, stock: 0, settings: cropSettings, space: .sRGB,
                                      pixels: outputPixels, maximumDecodeSide: nativeMaxSide) === zoomedFilm)
        #expect(films.cachedFrameFilm(fixture.frame, stock: 0, settings: cropSettings, space: .sRGB,
                                      pixels: outputPixels, maximumDecodeSide: cappedMaxSide) == nil)
        #expect(films.cachedFrameNeutral(fixture.frame, lens: cropSettings.lens, space: .sRGB,
                                         pixels: outputPixels, geometry: tightCrop,
                                         maximumDecodeSide: nativeMaxSide) === zoomedNeutral)
        #expect(films.cachedFrameNeutral(fixture.frame, lens: cropSettings.lens, space: .sRGB,
                                         pixels: outputPixels, geometry: tightCrop,
                                         maximumDecodeSide: cappedMaxSide) == nil)
    }
}
