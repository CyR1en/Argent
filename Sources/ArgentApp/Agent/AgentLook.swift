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
        // The renderer's lease counts the retained pixels through encoding.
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
    static func film(for frame: Frame, stock: Int, startingPoint: Bool, exposure: Float?,
                     in model: RollModel) throws -> DevelopSettings {
        guard let installedStock = model.installedStocks[safe: stock], let digest = model.stockDigests[safe: stock]
        else { throw AgentCode.stockMissing }
        let edit = AgentReferences.committedEdit(for: frame, in: model)
        let aim = model.printAim(for: frame)
        var settings = try DevelopmentResolver.resolve(
            stock: installedStock, stockDigest: digest, controls: model.controls(for: frame), aim: aim,
            manual: RollModel.printable(edit), grain: model.grain(for: frame).amount,
            halation: OutputSettings.halationAmount(model.halation(for: frame)), grainSeed: frame.grainSeed
        )
        if startingPoint || exposure != nil {
            var adjustments = settings.manual.adjustments
            if startingPoint { adjustments = .identity.setting(.lens, from: adjustments) }
            if let exposure { adjustments = try adjustments.setting(.exposure, to: exposure) }
            settings.manual = try ManualRenderSettings(adjustments: adjustments,
                                                       referenceStops: edit?.baseline.aim.level ?? aim.level,
                                                       version: settings.manual.version)
        }
        return settings
    }

    struct Revision: Sendable {
        let edit: ManualEdit?
        let own: FrameControls
        let look: AgentLook

        @MainActor init(frame: Frame, model: RollModel) {
            edit = AgentReferences.committedEdit(for: frame, in: model)
            own = model.frameControls(frame)
            look = AgentLook(stockID: own.stock ?? model.missingRollStockID ?? model.currentStock?.id,
                             renderedStockID: model.stock(for: frame)?.id,
                             renderDigest: model.stockDigests[safe: model.stockIndex(for: frame)],
                             controls: model.controls(for: frame), grain: model.grain(for: frame),
                             halation: model.halation(for: frame))
        }

        @MainActor func digest(_ verified: SourceDigests.Verified) -> String? {
            AgentReferences.frameRevision(raw: verified, edit: edit, own: own, look: look)
        }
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
