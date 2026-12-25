import ArgentAgent
import ArgentCore
import ArgentRoll
import CoreGraphics
import Foundation

extension AgentToolHandler {
    static let viewFrame = AgentFrameView.handler(limits: .live)
}

@MainActor
enum AgentFrameView {
    struct Limits: Sendable {
        var pictureBytes = AgentFrameViewLimits.pictureBytes
        var textBytes = AgentFrameViewLimits.textBytes

        static var live: Self {
            #if DEBUG
            var limits = Self()
            let arguments = ProcessInfo.processInfo.arguments
            func lowered(_ name: String, from maximum: Int) -> Int {
                guard let index = arguments.firstIndex(of: name), index + 1 < arguments.count,
                      let value = Int(arguments[index + 1]), (1...maximum).contains(value) else { return maximum }
                return value
            }
            limits.pictureBytes = lowered("--agent-picture-bytes", from: limits.pictureBytes)
            limits.textBytes = lowered("--agent-text-bytes", from: limits.textBytes)
            return limits
            #else
            return Self()
            #endif
        }
    }

    static func handler(limits: Limits = .init(), render: @escaping AgentFrameLook.Render = AgentFrameLook.render) -> AgentToolHandler {
        AgentToolHandler("view_frame") { call, context in
            do {
                return try await view(call, in: context, limits: limits, render: render)
            } catch let refusal as Refusal {
                var fields = AgentResultBuilder.error(refusal.code, busy: refusal.code == .developing ? .developing : nil).fields
                fields["field"] = refusal.field.map(AgentValue.string)
                fields["limit"] = refusal.limit.map { .integer(Int64($0)) }
                if let next = refusal.next { fields["next"] = next }
                fields["reference"] = refusal.reference?.value
                if refusal.rawSettling { fields["reason"] = .string("raw_settling") }
                return AgentToolResult(fields: fields, code: refusal.code)
            }
        }.inLine(\.views)
    }

    private struct Refusal: Error {
        let code: AgentCode
        var field: String?
        var limit: Int?
        var reference: AgentFrameReference?
        var rawSettling = false
        var next: AgentValue?

        init(code: AgentCode, field: String? = nil, limit: Int? = nil, reference: AgentFrameReference? = nil, rawSettling: Bool = false) {
            self.code = code
            self.field = field
            self.limit = limit
            self.reference = reference
            self.rawSettling = rawSettling
        }

        /// A refusal of tried settings, which are adjust_frames' own under another name.
        init(trial refusal: AgentFrameEditRefusal) {
            self.init(code: refusal.code, field: refusal.fields["field"]?.string.map {
                $0.replacing("arguments.", with: "try_settings.", maxReplacements: 1)
            })
            next = refusal.fields["next"]
        }
    }

    private struct Options: Sendable {
        let reference: AgentFrameReference?
        let picture: AgentFramePicture
        let longSide: Int
        let measurementsOnly: Bool
        let channelPercentiles: Bool
        let crop: CGRect?
        let stock: StockReference?
        let trial: AgentFrameValues?
        let overlay: UUID?

        struct StockReference: Sendable {
            let id: String
            let revision: String
        }

        init(_ fields: AgentObject, stage: AgentStage) throws {
            if let issue = AgentCatalogue.viewFrameInputError(fields, stage: stage) {
                throw Refusal(code: issue.code, field: issue.field)
            }
            reference = try fields["reference"].map(AgentFrameReference.init)
            picture = fields["picture"]?.string.flatMap(AgentFramePicture.init(rawValue:)) ?? .edited
            longSide = fields["long_side_px"]?.number.map(Int.init) ?? AgentFrameViewLimits.defaultLongSide
            measurementsOnly = fields["measurements_only"] == .bool(true)
            channelPercentiles = fields["channel_percentiles"] == .bool(true)
            let trial = fields["try_settings"]?.object
            stock = trial?["stock"]?.object.flatMap { stock in
                guard let id = stock["id"]?.string, let revision = stock["revision"]?.string else { return nil }
                return StockReference(id: id, revision: revision)
            }
            self.trial = try trial.map { try Self.values(in: $0, stage: stage) }
            overlay = fields["overlay_mask_id"]?.string.flatMap(UUID.init(uuidString:))
            if let box = fields["crop"]?.object {
                guard reference != nil else { throw Refusal(code: .invalidArguments, field: "reference") }
                guard let x = box["x"]?.number, let y = box["y"]?.number,
                      let width = box["width"]?.number, let height = box["height"]?.number,
                      width > 0, height > 0, x + width <= 1, y + height <= 1
                else { throw Refusal(code: .outOfRange, field: "crop") }
                crop = CGRect(x: x, y: y, width: width, height: height)
            } else {
                crop = nil
            }
            if picture == .neutral, trial != nil { throw Refusal(code: .invalidArguments, field: "try_settings") }
            if overlay != nil, picture != .edited || measurementsOnly {
                throw Refusal(code: .invalidArguments, field: "overlay_mask_id")
            }
        }

        private static func values(in trial: AgentObject, stage: AgentStage) throws -> AgentFrameValues {
            var fields = trial
            fields["stock"] = nil
            if let exposure = fields.removeValue(forKey: "exposure") {
                var light = fields["light"]?.object ?? [:]
                guard light["exposure"] == nil else { throw Refusal(code: .invalidArguments, field: "try_settings.exposure") }
                light["exposure"] = exposure
                fields["light"] = .object(light)
            }
            do {
                return try AgentFrameValues(fields, stage: stage)
            } catch let refusal as AgentFrameEditRefusal {
                throw Refusal(trial: refusal)
            }
        }

        var cropSide: Int { min(longSide, AgentFrameViewLimits.maximumCropSide) }

        var renderSide: Int {
            if let crop { return AgentFrameLook.Crop.renderSize(for: crop, cropSide: cropSide) }
            return longSide
        }
    }

    private static func view(_ call: AgentCall, in context: AgentToolContext, limits: Limits,
                             render: AgentFrameLook.Render) async throws -> AgentToolResult {
        let options = try Options(call.arguments, stage: context.stage)
        let access: AgentAccess = options.measurementsOnly ? .details : .previews
        try check(context, access: access)
        let model = context.model
        let references = context.state.references
        let frame = try frame(for: options, in: context)
        guard let source = SourceStamp.of(frame.url) else { throw Refusal(code: .sourceUnavailable, reference: options.reference) }
        guard var reference = references.reference(for: frame, in: model), reference.openingID == context.openingID
        else { throw Refusal(code: .rollChanged, reference: options.reference) }
        if reference.revision == nil {
            let verified = try await context.state.raws.verify(frame.url, deadline: context.deadline)
            try check(context, access: access)
            guard verified.source == source, SourceStamp.of(frame.url) == source
            else { throw Refusal(code: .sourceUnavailable, reference: reference) }
            guard let settled = references.reference(for: frame, in: model), settled.openingID == context.openingID
            else { throw Refusal(code: .rollChanged, reference: reference) }
            guard settled.revision != nil
            else { throw Refusal(code: .notReady, reference: reference, rawSettling: true) }
            reference = settled
        }
        if options.crop != nil, let supplied = options.reference?.revision, supplied != reference.revision {
            throw Refusal(code: .editChanged, reference: reference)
        }
        guard let films = model.films else { throw Refusal(code: .notReady, reference: reference) }
        let picture = try picture(for: frame, options: options, in: model)
        let starting = options.picture == .startingPoint ? model.startingPoint(for: frame).rawValue : nil
        let geometry = try overlayGeometry(for: frame, picture: picture, options: options)
        let shown = options.crop ?? AgentFrameLook.Crop.full
        let covered = geometry.flatMap { GeometryCoverageWarp.sourceFractions(for: shown, resolved: $0) } ?? shown
        let cover = options.overlay.map { OffWindowPreviews.Cover(maskID: $0, fractions: covered) }
        let request = OffWindowPreviews.Request(frame: frame, picture: picture, space: .sRGB, pixels: options.renderSide,
                                                printLimits: options.picture != .neutral, cover: cover)
        let rendered: AgentFrameLook.Rendered
        do {
            rendered = try await render(films, request)
        } catch let failure as OffWindowPreviews.Failure {
            throw Refusal(code: AgentFrameLook.renderFailure(failure), reference: reference)
        }
        try check(context, access: access)
        guard rendered.source == source, SourceStamp.of(frame.url) == source
        else { throw Refusal(code: .sourceUnavailable, reference: reference) }
        let result = try await makeResult(rendered, reference: reference, picture: picture, starting: starting,
                                          options: options, limits: limits, geometry: geometry)
        try check(context, access: access)
        guard SourceStamp.of(frame.url) == source else { throw Refusal(code: .sourceUnavailable, reference: reference) }
        let currentRevision = references.revision(of: frame, in: model)
        let currentPicture = try? Self.picture(for: frame, options: options, in: model)
        let changed = currentRevision != reference.revision || (currentPicture.map { !samePicture($0, picture) } ?? true)
        var fields = result.fields
        fields["frame_changed"] = .bool(changed)
        if !result.pictures.isEmpty {
            let releasedReference = reference
            context.setReplyRelease {
                do throws(AgentCode) {
                    try context.checkAccess(.previews)
                    if ContinuousClock.now >= context.deadline { return .timedOut }
                    if model.isOpeningRoll || model.isScanning { return .rollChanged }
                    _ = try references.resolve(releasedReference, in: model)
                    return SourceStamp.of(frame.url) == source ? nil : .sourceUnavailable
                } catch {
                    return error
                }
            }
        }
        return AgentToolResult(fields: fields, pictures: result.pictures)
    }

    private static func check(_ context: AgentToolContext, access: AgentAccess) throws {
        try Task.checkCancellation()
        try context.checkAccess(access)
        guard ContinuousClock.now < context.deadline else { throw AgentCode.timedOut }
        guard !context.model.isQuitting, !context.model.isOpeningRoll,
              !context.model.isScanning, context.model.frameMove == nil else { throw AgentCode.appBusy }
        guard !context.model.isRestoringManual else { throw AgentCode.notReady }
    }

    private static func frame(for options: Options, in context: AgentToolContext) throws -> Frame {
        let model = context.model
        let frame: Frame
        if let reference = options.reference {
            do {
                frame = try context.state.references.resolve(reference, in: model)
            } catch {
                throw Refusal(code: error, reference: reference)
            }
            if context.stage == .one, context.openFrame?.frame.url != frame.url {
                throw Refusal(code: .frameNotOpen, reference: reference)
            }
        } else {
            guard let shown = context.openFrame else { throw AgentCode.noFrameOpen }
            frame = try context.state.references.resolve(shown.reference, in: model)
        }
        return frame
    }

    private static func picture(for frame: Frame, options: Options, in model: RollModel) throws -> OffWindowPreviews.Picture {
        if options.picture == .neutral {
            return .neutral(lens: AgentReferences.committedEdit(for: frame, in: model)?.adjustments.lens ?? .default)
        }
        let stock: Int
        if let requested = options.stock {
            guard let index = model.installedStocks.firstIndex(where: { $0.id == requested.id }),
                  let installed = model.installedStocks[safe: index]
            else { throw Refusal(code: .stockMissing, field: "try_settings") }
            guard AgentReferences.stockRevision(installed, renderDigest: model.stockDigests[safe: index]) == requested.revision
            else { throw Refusal(code: .stockChanged, field: "try_settings") }
            stock = index
        } else {
            guard model.unavailableStockReason(for: frame) == nil, model.stock(for: frame) != nil else { throw AgentCode.stockMissing }
            stock = model.stockIndex(for: frame)
        }
        let look: OffWindowPreviews.Picture
        do {
            look = try AgentFrameLook.film(for: frame, stock: stock, startingPoint: options.picture == .startingPoint,
                                           trial: options.trial, usePinnedStock: options.stock == nil, in: model)
        } catch let refusal as AgentFrameEditRefusal {
            throw Refusal(trial: refusal)
        } catch {
            throw AgentCode.previewUnavailable
        }
        if let id = options.overlay {
            guard case .film(_, let settings, _) = look,
                  let mask = settings.manual.adjustments.masks.masks.first(where: { $0.id == id })
            else { throw Refusal(code: .unknownReference, field: "overlay_mask_id") }
            if !mask.pendingSmart.isEmpty { throw Refusal(code: .maskPending, field: "overlay_mask_id") }
            guard mask.isEnabled, !mask.components.isEmpty
            else { throw Refusal(code: .previewUnavailable, field: "overlay_mask_id") }
        }
        return look
    }

    /// The geometry between the frame, which a mask covers, and the picture it is drawn on. Nil where the two are the same.
    private static func overlayGeometry(for frame: Frame, picture: OffWindowPreviews.Picture, options: Options) throws -> ResolvedGeometry? {
        guard options.overlay != nil, case .film(_, let settings, _) = picture, !settings.geometry.isIdentity else { return nil }
        let source = AgentGeometryCodec.validationSourceDimensions(for: frame)
        guard let resolved = try? ResolvedGeometry(settings.geometry, sourceWidth: source.width, sourceHeight: source.height)
        else { throw Refusal(code: .previewUnavailable, field: "overlay_mask_id") }
        return resolved
    }

    private static func samePicture(_ first: OffWindowPreviews.Picture, _ second: OffWindowPreviews.Picture) -> Bool {
        switch (first, second) {
        case (.film(let a, let settingsA, let pinA), .film(let b, let settingsB, let pinB)):
            a == b && settingsA == settingsB && pinA?.digest == pinB?.digest
        case (.neutral(let a), .neutral(let b)): a == b
        default: false
        }
    }

    @concurrent private nonisolated static func makeResult(_ rendered: AgentFrameLook.Rendered, reference: AgentFrameReference,
                                               picture: OffWindowPreviews.Picture, starting: String?,
                                               options: Options, limits: Limits,
                                               geometry: ResolvedGeometry?) async throws -> AgentToolResult {
        defer { withExtendedLifetime(rendered.retained) {} }
        let image = rendered.image
        let fullSize = AgentFrameLook.size(image.width, image.height)
        let grain: Bool
        if case .film(_, let settings, _) = picture { grain = settings.grain > 0 } else { grain = false }
        var fields: AgentObject = ["reference": reference.value, "picture": .string(options.picture.rawValue),
                                   "frame_changed": .bool(false)]
        if let starting { fields["starting_point"] = .string(starting) }
        if options.trial?.geometry != nil, case .film(_, let settings, _) = picture {
            fields["geometry"] = AgentGeometryCodec.encode(settings.geometry)
        }
        if let overlay = options.overlay { fields["overlay_mask_id"] = .string(overlay.uuidString) }
        var side = options.crop == nil ? max(image.width, image.height) : options.cropSide
        while true {
            try Task.checkCancellation()
            let sampled: CGImage
            let region: CGRect
            if let requested = options.crop {
                guard let crop = AgentFrameLook.Crop(region: requested, maximum: side, image: image),
                      let cut = image.cropping(to: crop.pixels) else { throw AgentCode.previewUnavailable }
                sampled = cut
                region = crop.fractions
                fields["crop"] = .object(["rectangle": AgentFrameLook.rectangle(region),
                                          "full_pixel_size": fullSize, "grain_on": .bool(grain)])
            } else {
                region = AgentFrameLook.Crop.full
                if side == max(image.width, image.height) {
                    sampled = image
                } else {
                    guard let smaller = AgentFrameLook.resized(image, longSide: side)
                    else { throw AgentCode.previewUnavailable }
                    sampled = smaller
                }
            }
            guard let measurement = FrameMeasurements.measure(sampled, printLimits: rendered.limits,
                                                               includeChannelPercentiles: options.channelPercentiles)
            else { throw AgentCode.previewUnavailable }
            fields["pixel_size"] = AgentFrameLook.size(sampled.width, sampled.height)
            fields["measurements"] = AgentFrameLook.measurements(measurement, region: region)
            let textFits = try JSONEncoder().encode(fields).count <= limits.textBytes
            if textFits {
                if options.measurementsOnly { return AgentToolResult(fields: fields) }
                let output: CGImage
                if options.overlay != nil {
                    let cover = rendered.cover.map { cover in
                        geometry.map { AgentFrameLook.placed(cover, on: sampled, region: region, geometry: $0) } ?? cover
                    }
                    guard let cover, let overlaid = AgentFrameLook.overlay(cover, on: sampled, region: region)
                    else { throw Refusal(code: .previewUnavailable, field: "overlay_mask_id", reference: reference) }
                    output = overlaid
                } else {
                    output = sampled
                }
                guard let jpeg = AgentPreviewEncoder.encode(output) else { throw AgentCode.previewUnavailable }
                if jpeg.count <= limits.pictureBytes { return AgentToolResult(fields: fields, pictures: [jpeg]) }
            }
            let sampledSide = max(sampled.width, sampled.height)
            guard sampledSide > 1 else {
                throw Refusal(code: .tooLarge, field: textFits ? "picture_bytes" : "text_bytes",
                              limit: textFits ? limits.pictureBytes : limits.textBytes)
            }
            side = sampledSide / 2
        }
    }
}

private extension AgentValue {
    var string: String? { if case .string(let value) = self { value } else { nil } }
    var object: AgentObject? { if case .object(let value) = self { value } else { nil } }
    var number: Double? {
        switch self {
        case .number(let value): value
        case .integer(let value): Double(value)
        default: nil
        }
    }
}
