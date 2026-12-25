import ArgentAgent
import ArgentCore
import ArgentRoll
import CoreGraphics
import Foundation

enum AgentFrameLook {
    struct Rendered: Sendable {
        let image: CGImage
        let source: SourceStamp
        let limits: PrintLimits?
        let cover: RegionCoverage?
        let retained: OffWindowPreviews.Preview?

        init(image: CGImage, source: SourceStamp, limits: PrintLimits? = nil, cover: RegionCoverage? = nil,
             retained: OffWindowPreviews.Preview? = nil) {
            self.image = image
            self.source = source
            self.limits = limits
            self.cover = cover
            self.retained = retained
        }
    }

    typealias Render = @MainActor (FilmPreviews, OffWindowPreviews.Request) async throws -> Rendered

    static let render: Render = { films, request in
        let preview = try await films.offWindowPreview(request)
        return Rendered(image: preview.image, source: preview.source, limits: preview.printLimits,
                        cover: preview.cover, retained: preview)
    }

    static func renderFailure(_ failure: OffWindowPreviews.Failure) -> AgentCode {
        switch failure {
        case .invalidRequest: .internalError
        case .sourceUnavailable, .sourceChanged: .sourceUnavailable
        case .developing: .developing
        case .busy: .appBusy
        case .unavailable: .previewUnavailable
        }
    }

    @MainActor
    static func film(for frame: Frame, stock: Int, startingPoint: Bool, trial: AgentFrameValues? = nil,
                     usePinnedStock: Bool = true, in model: RollModel) throws -> OffWindowPreviews.Picture {
        guard let installedStock = model.installedStocks[safe: stock], let installedDigest = model.stockDigests[safe: stock]
        else { throw AgentCode.stockMissing }
        let committed = AgentReferences.committedEdit(for: frame, in: model)
        var edit = startingPoint ? committed?.startingPointForComparison : committed
        if let trial, let held = edit?.adjustments {
            edit?.adjustments = try trial.applying(to: held, for: frame)
            // Saving an edit that changes nothing drops it, and with it the Auto and stock it was pinned to.
            if edit?.isEmpty == true { edit = nil }
        }
        let (resolved, digest) = model.archivedBaselineStock(for: usePinnedStock ? edit : nil,
                                                            installed: installedStock, digest: installedDigest)
        try trial?.checkBalance(on: resolved)
        let aim = model.printAim(for: frame)
        var settings = try DevelopmentResolver.resolve(
            stock: resolved, stockDigest: digest, controls: model.controls(for: frame), aim: aim,
            manual: RollModel.printable(edit), grain: model.grain(for: frame).amount,
            halation: OutputSettings.halationAmount(model.halation(for: frame)), grainSeed: frame.grainSeed,
            isStockTrial: !usePinnedStock
        )
        if edit == nil, let trial, !trial.isEmpty {
            let adjustments = try trial.applying(to: .identity, for: frame)
            if !adjustments.isIdentity {
                if resolved.monochrome == nil { settings.labBalance += adjustments.balance.paperStops }
                settings.manual = try ManualRenderSettings(adjustments: adjustments, referenceStops: aim.level, version: settings.manual.version)
            }
        }
        settings.outputGamut = model.outputGamut(for: frame)
        return .film(stock: stock, settings: settings, stockOverride: digest == installedDigest ? nil : (resolved, digest))
    }

    @concurrent static func verify(_ url: URL, deadline: ContinuousClock.Instant) async throws -> SourceDigests.Verified {
        do {
            return try SourceDigests.shared.digest(of: url) {
                Task.isCancelled || ContinuousClock.now >= deadline
            }
        } catch {
            try Task.checkCancellation()
            if ContinuousClock.now >= deadline { throw AgentCode.timedOut }
            throw AgentCode.sourceUnavailable
        }
    }

    typealias Verify = @Sendable (URL, ContinuousClock.Instant) async throws -> SourceDigests.Verified

    /// Gives `frames` the revisions that a write needs, where they have none. A revision takes a digest of the raw, which Argent makes with
    /// the frame's preview, but does not keep where the raw had changed moments before. Has two raws read at a time until `deadline`. A raw
    /// that is not read by then, cannot be read or is still changing leaves its frame without.
    @MainActor
    static func fillRevisions(of frames: [Frame], until deadline: ContinuousClock.Instant, in context: AgentToolContext,
                              verify: @escaping Verify = { try await AgentFrameLook.verify($0, deadline: $1) }) async throws {
        let model = context.model, references = context.state.references, raws = context.state.raws
        var unread = frames.filter { frame in
            guard let reference = references.reference(for: frame, in: model), reference.revision == nil else { return false }
            return (try? references.resolve(reference, in: model)) != nil
        }.map(\.url).makeIterator()
        await withTaskGroup(of: Void.self) { group in
            var reading = 0
            while true {
                while reading < 2, !Task.isCancelled, ContinuousClock.now < deadline, let raw = unread.next() {
                    group.addTask(priority: .utility) { _ = try? await raws.verify(raw, deadline: deadline, read: verify) }
                    reading += 1
                }
                guard await group.next() != nil else { return }
                reading -= 1
            }
        }
        try Task.checkCancellation()
        try context.checkAccess(.details)
        guard references.synchronize(with: model) == context.openingID else { throw AgentCode.rollChanged }
    }

    struct Crop: Sendable {
        static let full = CGRect(x: 0, y: 0, width: 1, height: 1)

        let pixels: CGRect
        let fullWidth: Int
        let fullHeight: Int

        init?(region: CGRect, maximum: Int, image: CGImage) {
            fullWidth = image.width
            fullHeight = image.height
            guard let rect = MaskRegion(frameWidth: fullWidth, frameHeight: fullHeight,
                                        left: region.minX, top: region.minY, right: region.maxX, bottom: region.maxY)
            else { return nil }
            let width = min(rect.texelWidth, maximum)
            let height = min(rect.texelHeight, maximum)
            pixels = CGRect(x: rect.x + (rect.texelWidth - width) / 2, y: rect.y + (rect.texelHeight - height) / 2,
                            width: width, height: height)
        }

        var fractions: CGRect {
            CGRect(x: pixels.minX / Double(fullWidth), y: pixels.minY / Double(fullHeight),
                   width: pixels.width / Double(fullWidth), height: pixels.height / Double(fullHeight))
        }

        static func renderSize(for region: CGRect, cropSide: Int) -> Int {
            let maximum = Double(OffWindowPreviews.maximumLongSide)
            let whole = Double(cropSide) / max(region.width, region.height)
            return Int(min(maximum, whole.rounded(.up)))
        }
    }

    static func size(_ width: Int, _ height: Int) -> AgentValue {
        .object(["width": .integer(Int64(width)), "height": .integer(Int64(height))])
    }

    static func rectangle(_ rect: CGRect) -> AgentValue {
        .object(["x": .number(rect.minX), "y": .number(rect.minY),
                 "width": .number(rect.width), "height": .number(rect.height)])
    }

    static func measurements(_ measurement: FrameMeasurements, region: CGRect) -> AgentValue {
        func percentiles(_ p: FrameMeasurements.Percentiles) -> AgentValue {
            .object(["p05": .number(p.p05), "p50": .number(p.p50), "p95": .number(p.p95)])
        }
        let means = measurement.channelMeans
        var result: AgentObject = [
            "luminance": percentiles(measurement.luminance),
            "shadows_clipped": .number(measurement.shadowsClipped),
            "highlights_clipped": .number(measurement.highlightsClipped),
            "channel_means": .object(["red": .number(means.red), "green": .number(means.green), "blue": .number(means.blue)]),
            "sample_count": .integer(Int64(measurement.sampleCount)),
            "ends": .string(measurement.ends.rawValue),
            "region": rectangle(region),
        ]
        if let channels = measurement.channelPercentiles {
            result["channel_percentiles"] = .object(["red": percentiles(channels.red), "green": percentiles(channels.green),
                                                     "blue": percentiles(channels.blue)])
        }
        return .object(result)
    }

    static func resized(_ image: CGImage, longSide: Int) -> CGImage? {
        let ratio = Double(longSide) / Double(max(image.width, image.height))
        let width = max(1, Int((Double(image.width) * ratio).rounded()))
        let height = max(1, Int((Double(image.height) * ratio).rounded()))
        guard let context = canvas(width: width, height: height) else { return nil }
        context.interpolationQuality = .none
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()
    }

    /// A mask's cover of the frame as it falls on this region of the picture, once the frame's geometry has moved it.
    static func placed(_ cover: RegionCoverage, on image: CGImage, region: CGRect, geometry: ResolvedGeometry) -> RegionCoverage {
        RegionCoverage(values: GeometryCoverageWarp.warp(cover.values, sourceWidth: cover.width, sourceHeight: cover.height,
                                                         sourceFrame: cover.fractions, resolved: geometry,
                                                         outputWidth: image.width, outputHeight: image.height, outputFrame: region),
                       width: image.width, height: image.height, fractions: region)
    }

    static func overlay(_ cover: RegionCoverage, on image: CGImage, region: CGRect) -> CGImage? {
        guard let context = canvas(width: image.width, height: image.height),
              let provider = CGDataProvider(data: Data(cover.values) as CFData),
              let mask = CGImage(width: cover.width, height: cover.height, bitsPerComponent: 8, bitsPerPixel: 8,
                                 bytesPerRow: cover.width, space: CGColorSpaceCreateDeviceGray(),
                                 bitmapInfo: [], provider: provider, decode: nil, shouldInterpolate: false,
                                 intent: .defaultIntent)
        else { return nil }
        let width = Double(image.width), height = Double(image.height)
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        let placement = CGRect(x: (cover.fractions.minX - region.minX) / region.width * width,
                               y: (region.maxY - cover.fractions.maxY) / region.height * height,
                               width: cover.fractions.width / region.width * width,
                               height: cover.fractions.height / region.height * height)
        context.draw(image, in: bounds)
        context.clip(to: placement, mask: mask)
        context.setFillColor(red: 1, green: 0.1, blue: 0.1, alpha: 0.5)
        context.fill(bounds)
        return context.makeImage()
    }

    private static func canvas(width: Int, height: Int) -> CGContext? {
        CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                  space: OutputSpace.sRGB.colorSpace,
                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)
    }
}
