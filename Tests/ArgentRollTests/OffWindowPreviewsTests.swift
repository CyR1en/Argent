import ArgentCore
import CoreGraphics
import Foundation
import QuartzCore
import Synchronization
import Testing
@testable import ArgentRoll

@Suite(.serialized, .timeLimit(.minutes(1)))
struct OffWindowPreviewsTests {
    private struct Fixture {
        let directory: URL
        let films: FilmPreviews
        let frame: Frame

        init(renderedBudget: Int = RenderedImageCache.maximumBytes, raw data: Data = Self.raw()) throws {
            directory = try temporaryFolder()
            let raw = directory.appendingPathComponent("Fixture.dng")
            do {
                try data.write(to: raw)
                frame = try Frame(id: 0, url: raw, info: ARWFrameInfo.read(from: raw))
                try writeToyStock(id: "toy", in: directory)
                films = try FilmPreviews(stocks: StockLibrary.load(from: directory).stocks,
                                         filmCacheBytes: renderedBudget, frameImageBytes: 0,
                                         decoderChoices: DecoderChoices(route: .apple))
            } catch {
                try? FileManager.default.removeItem(at: directory)
                throw error
            }
        }

        func remove() { try? FileManager.default.removeItem(at: directory) }

        func replaceRaw() throws {
            var data = Self.raw()
            data[data.index(before: data.endIndex)] ^= 1
            try data.write(to: frame.url, options: .atomic)
        }

        func request(pixels: Int = 144, space: OutputSpace = .displayP3,
                     settings: DevelopSettings = DevelopSettings(), printLimits: Bool = false,
                     cover: OffWindowPreviews.Cover? = nil) -> OffWindowPreviews.Request {
            .init(frame: frame, picture: .film(stock: 0, settings: settings), space: space,
                  pixels: pixels, printLimits: printLimits, cover: cover)
        }

        func windowFilm(pixels: Int = 144, settings: DevelopSettings = DevelopSettings()) async throws -> CGImage {
            try #require(await films.frameFilm(frame, stock: 0, settings: settings, space: .displayP3, pixels: pixels))
        }

        static func raw(width: UInt32 = 320, height: UInt32 = 224, _ value: (UInt32) -> UInt32 = { 700 + $0 % 1200 }) -> Data {
            func short(_ values: UInt16...) -> Data { words(values) }
            func long(_ values: UInt32...) -> Data { words(values) }
            func words<T: FixedWidthInteger>(_ values: [T]) -> Data {
                values.reduce(into: Data()) { bytes, value in
                    withUnsafeBytes(of: value.littleEndian) { bytes.append(contentsOf: $0) }
                }
            }
            let count = width * height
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
            return data + long(0) + extra + words((0..<count).map { UInt16(value($0)) })
        }
    }

    @Test func windowHitsAndIndependentRendersKeepTheShownFilmAndDecode() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let films = fixture.films, shown = try await fixture.windowFilm()
        let kept = try #require(films.frameDecode(of: fixture.frame, lens: .default, pixels: 144))
        let before = (films.decodeCount, films.renderTimes(since: 0).count, films.renderedCacheBytes)
        let hit = try await films.offWindowPreview(fixture.request())
        #expect(hit.work.isEmpty && hit.image === shown)

        for request in [fixture.request(pixels: 128), fixture.request(space: .sRGB)] {
            #expect(try films.offWindowWork(for: request) == [.decode, .render])
            let picture = try await films.offWindowPreview(request)
            #expect(picture.work == [.decode, .render])
            #expect(max(picture.image.width, picture.image.height) == request.pixels)
            #expect(picture.image.colorSpace?.name == request.space.colorSpace.name)
        }

        #expect(try await fixture.windowFilm() === shown)
        #expect(films.frameDecode(of: fixture.frame, lens: .default, pixels: 144)?.image === kept.image)
        #expect(films.decodeCount == before.0 && films.renderTimes(since: 0).count == before.1 && films.renderedCacheBytes == before.2)
    }

    /// How much a picture's pixels differ from their neighbours, which a picture loses as it softens.
    private static func detail(_ image: CGImage, reducedBy k: Int = 1) throws -> Double {
        let wide = image.width
        var bytes = [UInt8](repeating: 0, count: wide * image.height)
        let context = try #require(CGContext(data: &bytes, width: wide, height: image.height, bitsPerComponent: 8, bytesPerRow: wide,
                                             space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue))
        context.draw(image, in: CGRect(x: 0, y: 0, width: wide, height: image.height))
        let w = wide / k, h = image.height / k
        let pixels = (0..<w * h).map { i in
            var sum = 0
            for y in 0..<k { for x in 0..<k { sum += Int(bytes[(i / w * k + y) * wide + i % w * k + x]) } }
            return Double(sum) / Double(k * k)
        }
        var sum = 0.0
        for y in 4..<h - 4 {
            for x in 4..<w - 4 {
                let i = y * w + x, edge = 4 * pixels[i] - pixels[i - 1] - pixels[i + 1] - pixels[i - w] - pixels[i + w]
                sum += edge * edge
            }
        }
        return (sum / Double((w - 8) * (h - 8))).squareRoot()
    }

    @Test func croppedAndStraightenedPicturesKeepTheirDetail() async throws {
        let raw = Fixture.raw(width: 1536, height: 1024) { index in
            let quad = (index / 1536 / 2) &* 768 &+ index % 1536 / 2
            return 700 + (quad &* 2_654_435_761) >> 21
        }
        let fixture = try Fixture(raw: raw)
        defer { fixture.remove() }
        for (side, turn) in [(1, 0), (0.98, 0), (0.8, 0), (0.98, -0.77), (0.8, -1.31)] as [(Float, Float)] {
            let geometry = try GeometrySettings(crop: .init(x: (1 - side) / 2, y: (1 - side) / 2, width: side, height: side), straighten: turn)
            let settings = DevelopSettings(manual: try ManualRenderSettings(adjustments: .identity.settingGeometry(geometry), referenceStops: 0))
            let small = try await fixture.films.offWindowPreview(fixture.request(pixels: 240, settings: settings)).image
            let large = try await fixture.films.offWindowPreview(fixture.request(pixels: 960, settings: settings)).image
            try #require(max(small.width, small.height) == 240 && max(large.width, large.height) == 960)
            let kept = try Self.detail(small) / Self.detail(large, reducedBy: 4)
            #expect(kept > 0.85, "a \(side) crop at \(turn)° keeps \(kept) of its detail")
        }
    }

    private static func cropped(_ side: Float, straighten: Float = 0) throws -> DevelopSettings {
        let geometry = try GeometrySettings(crop: .init(x: (1 - side) / 2, y: (1 - side) / 2, width: side, height: side), straighten: straighten)
        return DevelopSettings(manual: try ManualRenderSettings(adjustments: .identity.settingGeometry(geometry), referenceStops: 0))
    }

    @Test func aCloserLookAtACropDecodesThePixelsTheRawHas() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        func side(_ settings: DevelopSettings) -> Int {
            OffWindowPreviews.decodeSide(forPixels: 4096, frame: fixture.frame, geometry: settings.geometry)
        }
        #expect(side(DevelopSettings()) == 4096)
        #expect(try abs(side(Self.cropped(0.6)) - 6827) <= 1)
        #expect(try side(Self.cropped(0.6, straighten: 1)) == 8192)
    }

    @Test func theAppsOwnPicturesServeOnlyWhereTheyHoldTheDetail() async throws {
        let fixture = try Fixture(raw: Fixture.raw(width: 1536, height: 1024))
        defer { fixture.remove() }
        let films = fixture.films
        let plain = try Self.cropped(0.8), window = try await fixture.windowFilm(pixels: 240, settings: plain)
        #expect(try await films.offWindowPreview(fixture.request(pixels: 240, settings: plain)).image === window)

        let turned = try Self.cropped(0.8, straighten: -1.31), resampled = try await fixture.windowFilm(pixels: 240, settings: turned)
        #expect(try await films.offWindowPreview(fixture.request(pixels: 240, settings: turned)).image !== resampled)

        let sheet = try #require(await films.film(fixture.frame, stock: 0, settings: turned, space: .displayP3, maxPixelSize: 600))
        try #require(max(sheet.width, sheet.height) == 600)
        #expect(try await films.offWindowPreview(fixture.request(pixels: 600, settings: turned)).image !== sheet)

        let tight = try Self.cropped(0.3)
        let cell = try #require(await films.film(fixture.frame, stock: 0, settings: tight, space: .displayP3, maxPixelSize: 440))
        try #require(max(cell.width, cell.height) < 300)
        let picture = try await films.offWindowPreview(fixture.request(pixels: 440, settings: tight)).image
        #expect(max(picture.width, picture.height) == 440)
    }

    @Test func archivedFilmUsesTheWindowsPinnedStockAndCacheKey() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let films = fixture.films
        let installed = try await fixture.windowFilm()
        let black = try LUT3D(size: 2, values: Array(repeating: 0, count: 24))
        let archived = Stock(id: "toy", displayName: "Toy", status: "synthetic", boxSpeed: 400, densityRange: 2.5,
                             negative: .identity(size: 2), print: black)
        let pin = (stock: archived, digest: archived.digest)
        let request = OffWindowPreviews.Request(frame: fixture.frame, picture: .film(stock: 0, settings: .init(), stockOverride: pin),
                                                space: .displayP3, pixels: 144)
        let miss = try await films.offWindowPreview(request)
        #expect(miss.work.contains(.render))
        let window = try #require(await films.frameFilm(fixture.frame, stock: 0, stockOverride: pin, settings: .init(),
                                                        space: .displayP3, pixels: 144))
        #expect(window !== installed)
        let hit = try await films.offWindowPreview(request)
        #expect(hit.work.isEmpty && hit.image === window)
        #expect(try await films.offWindowPreview(fixture.request()).image === installed)
    }

    @Test func hitDoesNotRefreshTheWindowsEvictionOrder() throws {
        let cache = RenderedImageCache(entryLimit: 2)
        let space = OutputSpace.displayP3
        let a = RenderedImageKey.neutral("a", space: space, pixels: 2)
        let b = RenderedImageKey.neutral("b", space: space, pixels: 2)
        let c = RenderedImageKey.neutral("c", space: space, pixels: 2)
        let context = try #require(CGContext(data: nil, width: 2, height: 2, bitsPerComponent: 8, bytesPerRow: 8,
                                            space: space.colorSpace, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        let image = try #require(context.makeImage())
        #expect(cache.store(image, for: a))
        #expect(cache.store(image, for: b))
        #expect(cache.peek(a) === image)
        #expect(cache.store(image, for: c))
        #expect(cache.peek(a) == nil && cache.peek(b) === image && cache.peek(c) === image)
    }

    @Test func developingAllowsHitsButRefusesNewWork() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let films = fixture.films, shown = try await fixture.windowFilm()
        let probe = fixture.request(printLimits: true)
        let neutral = OffWindowPreviews.Request(frame: fixture.frame, picture: .neutral(lens: .default),
                                                space: .displayP3, pixels: 144, printLimits: true)
        let windowNeutral = try #require(await films.frameNeutral(fixture.frame, lens: .default, space: .displayP3, pixels: 144))
        #expect(try films.offWindowWork(for: probe) == [.printLimits])
        let probed = try await films.offWindowPreview(probe)
        #expect(probed.image === shown && probed.printLimits != nil && probed.work == [.printLimits])
        #expect(try films.offWindowWork(for: probe) == [.printLimits])
        films.isDevelopRunning = true
        #expect(try await films.offWindowPreview(fixture.request()).image === shown)
        #expect(try await films.offWindowPreview(neutral).image === windowNeutral)
        await #expect(throws: OffWindowPreviews.Failure.developing) { try await films.offWindowPreview(probe) }
        await #expect(throws: OffWindowPreviews.Failure.developing) { try await films.offWindowPreview(fixture.request(pixels: 128)) }
        _ = try #require(await films.printLimits(stock: 0, settings: DevelopSettings(), space: .displayP3))
        #expect(try await films.offWindowPreview(probe).work.isEmpty)
    }

    @Test func coverCanBeReadFromTheWindowAndAChangedRegionNeedsWork() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let films = fixture.films
        let mask = Mask(components: [MaskComponent(shape: .linear(.init(full: .init(x: 0.5, y: 0), zero: .init(x: 0.5, y: 0.5))))])
        let masks = try MaskSet(masks: [mask])
        let settings = DevelopSettings(manual: try ManualRenderSettings(adjustments: .identity.settingMasks(masks), referenceStops: 0))
        let full = CGRect(x: 0, y: 0, width: 1, height: 1)
        let cropped = CGRect(x: 0.2, y: 0, width: 0.5, height: 0.6)
        let hit = fixture.request(settings: settings, cover: .init(maskID: mask.id, fractions: full))
        let miss = fixture.request(settings: settings, cover: .init(maskID: mask.id, fractions: cropped))
        _ = try await fixture.windowFilm(settings: settings)
        try #require(await films.refineFrame(fixture.frame, lens: .default, pixels: 144))
        let shown = try await fixture.windowFilm(settings: settings)
        let window = try #require(await films.regionCoverage(of: mask, version: masks.version, on: fixture.frame,
                                                             lens: .default, pixels: 144, fractions: full))
        films.isDevelopRunning = true
        let kept = try await films.offWindowPreview(hit)
        #expect(kept.work.isEmpty && kept.image === shown && kept.cover?.values == window.values)
        #expect(try films.offWindowWork(for: miss) == [.cover])
        await #expect(throws: OffWindowPreviews.Failure.developing) { try await films.offWindowPreview(miss) }
        films.isDevelopRunning = false

        let windowBytes = films.renderedCacheBytes
        let work = Mutex(0)
        films.observeWork = { if $0.hasPrefix("off-window "), $0.hasSuffix(" +") { work.withLock { $0 += 1 } } }
        let cover: RegionCoverage
        do {
            let rendered = try await films.offWindowPreview(miss)
            cover = try #require(rendered.cover)
            #expect(rendered.image === shown && rendered.work == [.cover])
            #expect(cover.width < rendered.image.width && cover.height < rendered.image.height)
        }
        #expect(films.renderedCacheBytes == windowBytes + cover.values.count)
        #expect(films.renderedCacheBytes <= films.renderedCacheLimit)
        #expect(try films.offWindowWork(for: miss).isEmpty)
        do {
            let repeated = try await films.offWindowPreview(miss)
            #expect(repeated.work.isEmpty && repeated.cover?.values == cover.values)
        }
        #expect(work.withLock { $0 } == 1)
        #expect(try films.offWindowWork(for: hit).isEmpty)
        films.isDevelopRunning = true
        let stillKept = try await films.offWindowPreview(hit)
        #expect(stillKept.work.isEmpty && stillKept.image === shown && stillKept.cover?.values == window.values)
        films.isDevelopRunning = false

        let fromWindow = try #require(await films.regionCoverage(of: mask, version: masks.version, on: fixture.frame,
                                                                 lens: .default, pixels: 144, fractions: cropped))
        #expect(fromWindow.values == cover.values && fromWindow.fractions == cover.fractions)
        #expect(cover.values.count == cover.width * cover.height)
        #expect(cover.fractions.minX <= cropped.minX && cover.fractions.maxX >= cropped.maxX)
        _ = await films.regionCoverage(of: mask, version: masks.version, on: fixture.frame,
                                       lens: .default, pixels: 144, fractions: full)
        _ = try await fixture.windowFilm(pixels: 160, settings: settings)
        #expect(!films.keepsFrameDecode(fixture.frame, lens: .default, pixels: 144))
        let cachedCrop = try await films.offWindowPreview(miss)
        #expect(cachedCrop.work.isEmpty && cachedCrop.cover?.values == cover.values)
        let anotherCrop = fixture.request(settings: settings, cover: .init(maskID: mask.id,
            fractions: CGRect(x: 0.1, y: 0.1, width: 0.4, height: 0.4)))
        #expect(try await films.offWindowPreview(anotherCrop).work.contains(.cover))
        #expect(try films.offWindowWork(for: miss) == [.decode, .cover])
        let replay = try await films.offWindowPreview(miss)
        #expect(replay.image === shown && replay.work == [.decode, .cover])
        #expect(replay.cover?.values == cover.values && replay.cover?.fractions == cover.fractions)
        #expect(try await fixture.windowFilm(settings: settings) === shown)
    }

    enum CoverChange: CaseIterable, Sendable { case mask, frameEdit, raw }

    @Test(arguments: CoverChange.allCases)
    func coveredPictureStartsNewWorkWhenInputsChange(_ changed: CoverChange) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let films = fixture.films
        var mask = Mask(components: [MaskComponent(shape: .linear(.init(full: .init(x: 0.5, y: 0), zero: .init(x: 0.5, y: 0.5))))])
        var settings = DevelopSettings(manual: try ManualRenderSettings(
            adjustments: .identity.settingMasks(MaskSet(masks: [mask])), referenceStops: 0))
        _ = try await fixture.windowFilm(settings: settings)
        let cover = OffWindowPreviews.Cover(maskID: mask.id, fractions: CGRect(x: 0.2, y: 0, width: 0.5, height: 0.6))
        let work = Mutex(0)
        films.observeWork = { if $0.hasPrefix("off-window "), $0.hasSuffix(" +") { work.withLock { $0 += 1 } } }
        do {
            let first = try await films.offWindowPreview(fixture.request(settings: settings, cover: cover))
            #expect(first.cover != nil)
        }
        switch changed {
        case .mask:
            mask.components[0].invert = true
            settings.manual = try ManualRenderSettings(adjustments: .identity.settingMasks(MaskSet(masks: [mask])), referenceStops: 0)
        case .frameEdit:
            let values = try settings.manual.adjustments.setting(.exposure, to: 1)
            settings.manual = try ManualRenderSettings(adjustments: values, referenceStops: 0)
        case .raw:
            try fixture.replaceRaw()
        }
        let changedPreview = try await films.offWindowPreview(fixture.request(settings: settings, cover: cover))
        #expect(changedPreview.cover != nil && !changedPreview.work.isEmpty)
        #expect(work.withLock { $0 } == 2)
    }

    @Test func offWindowCoverCannotDisplaceTheWindowCoverWhenOverBudget() async throws {
        let sizing = try Fixture()
        defer { sizing.remove() }
        let shown = try await sizing.windowFilm()
        let fixture = try Fixture(renderedBudget: shown.bytesPerRow * shown.height + 512)
        defer { fixture.remove() }
        let films = fixture.films
        let mask = Mask(components: [MaskComponent(shape: .linear(.init(full: .init(x: 0.5, y: 0), zero: .init(x: 0.5, y: 0.5))))])
        let masks = try MaskSet(masks: [mask])
        let settings = DevelopSettings(manual: try ManualRenderSettings(adjustments: .identity.settingMasks(masks), referenceStops: 0))
        _ = try await fixture.windowFilm(settings: settings)
        let small = CGRect(x: 0.2, y: 0.2, width: 0.02, height: 0.02)
        let full = CGRect(x: 0, y: 0, width: 1, height: 1)
        let window = try #require(await films.regionCoverage(of: mask, version: masks.version, on: fixture.frame,
                                                             lens: .default, pixels: 144, fractions: small))
        let large = try await films.offWindowPreview(fixture.request(settings: settings, cover: .init(maskID: mask.id, fractions: full)))
        #expect((large.cover?.values.count ?? 0) > 512)
        let repeatWindow = try await films.offWindowPreview(fixture.request(settings: settings, cover: .init(maskID: mask.id, fractions: small)))
        #expect(repeatWindow.work.isEmpty && repeatWindow.cover?.values == window.values)
        #expect(films.renderedCacheBytes <= films.renderedCacheLimit)
    }

    @Test func onlyTwoRequestsWaitBehindTheActiveRender() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let films = fixture.films, release = DispatchSemaphore(value: 0)
        let (events, event) = AsyncStream<Void>.makeStream()
        films.observeWork = { line in
            if line == "off-window Fixture 144 +" {
                event.yield(())
                event.finish()
                _ = release.wait(timeout: .now() + 30)
            }
        }
        defer { release.signal(); films.observeWork = nil }
        let first = Task { try await films.offWindowPreview(fixture.request()) }
        let timeout = Task {
            try? await Task.sleep(for: .seconds(20))
            event.finish()
        }
        defer { timeout.cancel() }
        var iterator = events.makeAsyncIterator()
        _ = try #require(await iterator.next())
        enum Outcome { case rendered, busy, failed }
        let offered = 19
        await withTaskGroup(of: Outcome.self) { group in
            for index in 0..<offered {
                group.addTask {
                    do {
                        _ = try await films.offWindowPreview(fixture.request(pixels: 145 + index))
                        return .rendered
                    } catch {
                        return error as? OffWindowPreviews.Failure == .busy ? .busy : .failed
                    }
                }
            }
            for _ in 0..<(offered - OffWindowPreviews.maximumWaiting) { #expect(await group.next() == .busy) }
            release.signal()
            for _ in 0..<OffWindowPreviews.maximumWaiting { #expect(await group.next() == .rendered) }
        }
        #expect(try await first.value.work == [.decode, .render])
    }

    @Test func waitingForTheWindowDoesNotTakeADevelopTurn() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let films = fixture.films, release = DispatchSemaphore(value: 0)
        let block = BlockOperation { _ = release.wait(timeout: .now() + 30) }
        block.queuePriority = .veryHigh
        films.decodeQueue.addOperation(block)
        let (events, event) = AsyncStream<Void>.makeStream()
        films.observeWork = { line in
            if line == "off-window Fixture 144 waiting" {
                event.yield(())
                event.finish()
            }
        }
        defer { release.signal(); films.observeWork = nil }
        let work = Task { try await films.offWindowPreview(fixture.request()) }
        let timeout = Task {
            try? await Task.sleep(for: .seconds(20))
            event.finish()
        }
        defer { timeout.cancel() }
        var iterator = events.makeAsyncIterator()
        _ = try #require(await iterator.next())
        #expect(films.decodeTurns.counts.previewsWaiting == 0 && films.decodeTurns.counts.previewsRunning == 0)
        films.isDevelopRunning = true
        let waited = films.decodeTurns.admitFrame(fits: { _ in true }, stopped: { true })
        #expect(waited == false)
        if waited != nil { films.decodeTurns.frameLeft() }
        await #expect(throws: OffWindowPreviews.Failure.developing) { try await work.value }
    }

    @Test func aMissWaitsForTheWindowsRefinement() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let films = fixture.films, release = DispatchSemaphore(value: 0)
        _ = try await fixture.windowFilm()
        let (events, event) = AsyncStream<String>.makeStream()
        films.observeWork = { line in
            event.yield(line)
            if line == "refine Fixture 144 +" { _ = release.wait(timeout: .now() + 20) }
        }
        let timeout = Task {
            try? await Task.sleep(for: .seconds(15))
            event.finish()
        }
        defer { release.signal(); films.observeWork = nil; timeout.cancel() }
        let refinement = Task { await films.refineFrame(fixture.frame, lens: .default, pixels: 144) }
        var observed = events.makeAsyncIterator()
        #expect(await observed.next() == "refine Fixture 144 +")
        let miss = Task { try await films.offWindowPreview(fixture.request(pixels: 128)) }
        #expect(await observed.next() == "off-window Fixture 128 waiting")
        release.signal()
        #expect(await refinement.value)
        #expect(try await miss.value.work == [.decode, .render])
        #expect(await observed.next() == "refine Fixture 144 -")
        #expect(await observed.next() == "off-window Fixture 128 +")
    }

    @Test func aRawReplacedBeforeTheRenderReturnsDropsThePicture() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let films = fixture.films, raw = fixture.frame.url
        let before = try #require(SourceStamp.of(raw))
        films.observeWork = { line in
            if line == "off-window Fixture 144 -" {
                try? Data("replacement".utf8).write(to: raw, options: .atomic)
            }
        }
        defer { films.observeWork = nil }
        await #expect(throws: OffWindowPreviews.Failure.sourceChanged) { try await films.offWindowPreview(fixture.request()) }
        #expect(SourceStamp.of(raw) != before && films.renderedCacheCount == 0 && films.decodeCount == 0)
    }
}
