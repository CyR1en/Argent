import ArgentAgent
import ArgentCore
import ArgentRoll
import Foundation

extension AgentToolHandler {
    static let viewRoll = AgentRollView.handler(limits: .live, cache: AgentRollView.cache)
}

@MainActor
enum AgentRollView {
    static func handler(limits: AgentFrameView.Limits = .init(),
                        cache: TileCache? = nil,
                        render: @escaping AgentFrameLook.Render = AgentFrameLook.render) -> AgentToolHandler {
        AgentToolHandler("view_roll") { call, context in
            if let error = AgentCatalogue.rollViewInputError(call.arguments, tool: call.tool) { return error }
            let roll = try openedRoll(in: context)
            let size = switch call.arguments["page_size"] {
            case .integer(let value): Int(value)
            case .number(let value): Int(value)
            default: AgentCatalogue.rollViewDefaultPageSize
            }
            let start: Int
            if let cursor = call.arguments["cursor"] {
                do throws(AgentCode) {
                    start = try AgentRollCursor.start(cursor, opening: context.openingID, count: roll.frames.count)
                } catch {
                    return refusal(error, field: "cursor")
                }
            } else {
                start = 0
            }
            let end = start + min(size, roll.frames.count - start)
            let tiles = roll.frames[start..<end].map { Target(frame: $0, look: .contact, title: "") }
            guard !tiles.isEmpty else { throw AgentCode.notReady }
            let next = end < roll.frames.count ? AgentRollCursor.value(opening: context.openingID, start: end) : .null
            return try await reply(tiles, kind: .sheet, fields: ["next_cursor": next], context: context,
                                   limits: limits, cache: cache, render: render)
        }
    }

    enum Kind {
        case sheet, comparison

        var side: Int { self == .sheet ? 256 : 512 }
        var mapKey: String { self == .sheet ? "tiles" : "panels" }

        func columns(for count: Int) -> Int {
            self == .sheet ? min(count, count <= 12 ? 4 : 8) : count
        }
    }

    struct StockChoice: Sendable {
        let index: Int
        let id: String
        let revision: String
        let name: AgentValue

        @MainActor init?(index: Int, in model: RollModel) {
            guard let stock = model.installedStocks[safe: index] else { return nil }
            self.init(index: index, stock: stock, renderDigest: model.stockDigests[safe: index])
        }

        @MainActor init?(index: Int, stock: Stock, renderDigest: String?) {
            guard let id = agentReadStockID(stock.id, installed: true),
                  let revision = AgentReferences.stockRevision(stock, renderDigest: renderDigest)
            else { return nil }
            self.index = index
            self.id = id
            self.revision = revision
            name = AgentResultBuilder.label(stock.displayName)
        }

        var value: AgentValue { .object(["id": .string(id), "revision": .string(revision), "name": name]) }
    }

    struct Target {
        enum Look {
            case contact, edited, startingPoint
            case trial(StockChoice, exposure: Float?)

            var allowsFallback: Bool { if case .contact = self { true } else { false } }
        }

        let frame: Frame
        let look: Look
        let title: String

        var fileName: AgentValue { AgentResultBuilder.label(frame.name) }
    }

    fileprivate struct RenderKey: Hashable {
        enum Look: Hashable {
            case film(Int, DevelopSettings, String?)
            case neutral(LensSettings)
        }

        let frame: UUID
        let revision: String
        let pixels: Int
        let look: Look
    }

    @MainActor final class TileCache {
        private weak var films: FilmPreviews?
        private var opening: UUID?
        private var stockVersion: Int?
        private var tiles: [RenderKey: AgentSheetComposer.Tile] = [:]
        private var recentlyUsed: [RenderKey] = []

        fileprivate func use(_ films: FilmPreviews, opening: UUID, stockVersion: Int) {
            guard self.films !== films || self.opening != opening || self.stockVersion != stockVersion else { return }
            self.films = films
            self.opening = opening
            self.stockVersion = stockVersion
            tiles.removeAll()
            recentlyUsed.removeAll()
        }

        fileprivate func tile(for key: RenderKey) -> AgentSheetComposer.Tile? {
            guard let tile = tiles[key] else { return nil }
            recentlyUsed.removeAll { $0 == key }
            recentlyUsed.append(key)
            return tile
        }

        fileprivate func store(_ tile: AgentSheetComposer.Tile, for key: RenderKey) {
            // A comparison must not evict any part of the page the agent is surveying.
            let sameSize = recentlyUsed.filter { $0.pixels == key.pixels }
            let capacity = key.pixels == Kind.sheet.side ? AgentCatalogue.rollViewMaximumPageSize : 4
            if sameSize.count >= capacity, let oldest = sameSize.first {
                tiles.removeValue(forKey: oldest)
                recentlyUsed.removeAll { $0 == oldest }
            }
            tiles[key] = tile
            recentlyUsed.append(key)
        }
    }

    static let cache = TileCache()

    private struct Tile {
        let id: String
        let target: Target
        let reference: AgentFrameReference
        let source: SourceStamp?
        let aim: PrintAim
        let measured: Bool
        let request: OffWindowPreviews.Request?
        let picture: AgentFramePicture?
        let stock: StockChoice?
        let startingPoint: String?
        let issue: AgentCode?

        var renderKey: RenderKey? {
            guard let revision = reference.revision, let request else { return nil }
            let look: RenderKey.Look = switch request.picture {
            case .film(let stock, let settings, let pinned): .film(stock, settings, pinned?.digest)
            case .neutral(let lens): .neutral(lens)
            }
            return RenderKey(frame: reference.frameID, revision: revision, pixels: request.pixels, look: look)
        }

        func label(picture: AgentFramePicture?) -> String {
            let startingLabel = switch startingPoint {
            case "auto": "Auto"
            case "original": "Original"
            default: ""
            }
            let filmLabel = picture == .neutral || picture == nil ? "Not yet film" : ""
            let marks = [id, target.title, startingLabel, filmLabel]
            return marks.filter { !$0.isEmpty }.joined(separator: "  ")
        }
    }

    private struct RenderedTile {
        let tile: Tile
        let sample: AgentSheetComposer.Sample?
        let issue: AgentCode?

        @MainActor func fields(in context: AgentToolContext, withStock: Bool, stockChanged: Bool) -> AgentValue {
            let model = context.model
            let revision = context.state.references.revision(of: tile.target.frame, in: model)
            let changed = stockChanged || revision != tile.reference.revision || model.printAim(for: tile.target.frame) != tile.aim
                || model.isMeasured(tile.target.frame) != tile.measured
            var fields: AgentObject = [
                "id": .string(tile.id),
                "name": tile.target.fileName,
                "reference": tile.reference.value,
                "picture": sample.flatMap { _ in tile.picture }.map { .string($0.rawValue) } ?? .null,
                "frame_changed": .bool(changed),
                "pixel_size": sample?.size ?? .null,
                "measurements": sample?.measurements ?? .null,
            ]
            fields["issue"] = issue.map { .string($0.rawValue) }
            if withStock {
                fields["stock"] = tile.stock?.value
                fields["starting_point"] = tile.startingPoint.map(AgentValue.string)
            }
            return .object(fields)
        }
    }

    static func refusal(_ code: AgentCode, field: String? = nil, limit: Int? = nil,
                        reference: AgentFrameReference? = nil, rawSettling: Bool = false) -> AgentToolResult {
        var fields = AgentResultBuilder.error(code, busy: code == .developing ? .developing : nil).fields
        fields["field"] = field.map(AgentValue.string)
        fields["limit"] = limit.map { .integer(Int64($0)) }
        fields["reference"] = reference?.value
        if rawSettling { fields["reason"] = .string("raw_settling") }
        return AgentToolResult(fields: fields, code: code)
    }

    static func openedRoll(in context: AgentToolContext) throws -> Roll {
        try Task.checkCancellation()
        try checkAccess(context)
        let model = context.model
        guard !model.isQuitting, !model.isOpeningRoll, !model.isScanning, model.frameMove == nil
        else { throw AgentCode.appBusy }
        guard let roll = model.roll else { throw AgentCode.noRoll }
        guard context.state.references.synchronize(with: model) == context.openingID else { throw AgentCode.rollChanged }
        return roll
    }

    static func reply(_ targets: [Target], kind: Kind, fields initialFields: AgentObject, context: AgentToolContext,
                      limits: AgentFrameView.Limits, cache: TileCache?,
                      render: @escaping AgentFrameLook.Render) async throws -> AgentToolResult {
        guard !composing else { return AgentResultBuilder.RefusalAdvice.composingPreviews.result }
        composing = true
        defer { composing = false }

        let model = context.model
        guard let films = model.films else { return refusal(.notReady) }
        let stockVersion = model.stockVersion
        cache?.use(films, opening: context.openingID, stockVersion: stockVersion)
        // Leave time to label unfinished cells, encode the sheet and release the reply.
        let renderDeadline = context.deadline.advanced(by: .seconds(-1))
        let references = context.state.references
        var inputs: [(target: Target, reference: AgentFrameReference, stamp: SourceStamp?)] = []
        for target in targets {
            guard let reference = references.reference(for: target.frame, in: model),
                  reference.openingID == context.openingID else { throw AgentCode.rollChanged }
            let source: SourceStamp?
            do throws(AgentCode) {
                let frame = try references.resolve(reference, in: model)
                source = SourceStamp.of(frame.url)
            } catch .sourceUnavailable where target.look.allowsFallback {
                source = nil
            } catch {
                return refusal(error, reference: reference)
            }
            inputs.append((target, reference, source))
        }

        for index in inputs.indices {
            let (target, reference, stamp) = inputs[index]
            guard reference.revision == nil, let stamp else { continue }
            do {
                try Task.checkCancellation()
                try checkAccess(context)
                try checkRenderInputs(films, stockVersion: stockVersion, context: context)
                let frame = try references.resolve(reference, in: model)
                let raw = try await AgentFrameLook.verify(frame.url, deadline: renderDeadline)
                try checkAccess(context)
                guard raw.source == stamp, SourceStamp.of(target.frame.url) == stamp
                else { throw AgentCode.sourceUnavailable }
                guard let settled = references.reference(for: frame, in: model), settled.openingID == context.openingID
                else { throw AgentCode.rollChanged }
                guard settled.revision != nil else { return refusal(.notReady, reference: reference, rawSettling: true) }
            } catch let code as AgentCode {
                guard code == .sourceUnavailable, target.look.allowsFallback
                else { return refusal(code, reference: reference) }
                try Task.checkCancellation()
                try checkAccess(context)
                try checkRenderInputs(films, stockVersion: stockVersion, context: context)
                let current = try references.resolve(reference, in: model)
                guard SourceStamp.of(current.url) == stamp else { return refusal(code, reference: reference) }
                inputs[index].stamp = nil
            }
        }

        // All settings are taken together after any missing digests have settled.
        try checkRenderInputs(films, stockVersion: stockVersion, context: context)
        var ids: Set<String> = []
        var tiles: [Tile] = []
        for (index, (target, initial, stamp)) in inputs.enumerated() {
            guard let reference = references.reference(for: target.frame, in: model),
                  reference.openingID == context.openingID else { throw AgentCode.rollChanged }
            if let stamp {
                guard SourceStamp.of(target.frame.url) == stamp else { return refusal(.sourceUnavailable, reference: initial) }
                guard reference.revision != nil else { return refusal(.notReady, reference: initial, rawSettling: true) }
            }
            let id = kind == .comparison ? ["A", "B", "C", "D"][index] : shortID(reference, used: &ids)
            do throws(AgentCode) {
                tiles.append(try makeTile(target, reference: reference, source: stamp, id: id, side: kind.side, model: model))
            } catch {
                return refusal(error, reference: reference)
            }
        }

        let composer = try AgentSheetComposer(count: tiles.count, columns: kind.columns(for: tiles.count), side: kind.side)
        var rendered: [RenderedTile] = []
        var pending = 0
        for (index, tile) in tiles.enumerated() {
            do {
                try Task.checkCancellation()
                try checkAccess(context)
                try checkRenderInputs(films, stockVersion: stockVersion, context: context)
                let result = try await add(tile, at: index, to: composer, films: films, context: context,
                                           cache: cache, deadline: renderDeadline, render: render)
                pending += result.issue == .notReady ? 1 : 0
                rendered.append(result)
                try checkRenderInputs(films, stockVersion: stockVersion, context: context)
            } catch let code as AgentCode {
                return refusal(code, reference: tile.reference)
            }
        }
        if pending > 0, !rendered.contains(where: { $0.sample != nil }) { return refusal(.timedOut) }

        guard let picture = try await composer.picture(limit: limits.pictureBytes) else {
            return refusal(.tooLarge, field: "picture_bytes", limit: limits.pictureBytes)
        }

        let sources = tiles.compactMap { tile in tile.source.map { (tile.reference, $0) } }
        if let code = releaseError(context, sources: sources) { return refusal(code) }
        try Task.checkCancellation()
        var fields = initialFields
        let stockChanged = model.stockVersion != stockVersion
        fields[kind.mapKey] = .array(rendered.map {
            $0.fields(in: context, withStock: kind == .comparison, stockChanged: stockChanged)
        })
        fields["pixel_size"] = picture.size
        fields["pending"] = .integer(Int64(pending))
        if pending > 0 { fields["next"] = .string("Repeat the same call to fill the remaining pictures.") }
        guard try JSONEncoder().encode(fields).count <= limits.textBytes
        else { return refusal(.tooLarge, field: "text_bytes", limit: limits.textBytes) }

        context.setReplyRelease { releaseError(context, sources: sources) }
        return AgentToolResult(fields: fields, pictures: [picture.jpeg])
    }

    private static var composing = false

    private static func shortID(_ reference: AgentFrameReference, used: inout Set<String>) -> String {
        let key = reference.frameID.uuidString.replacingOccurrences(of: "-", with: "")
        for length in 8...key.count {
            let id = String(key.prefix(length))
            if used.insert(id).inserted { return id }
        }
        return key
    }

    private static func makeTile(_ target: Target, reference: AgentFrameReference, source: SourceStamp?, id: String,
                                 side: Int, model: RollModel) throws(AgentCode) -> Tile {
        let frame = target.frame
        let measured = model.isMeasured(frame)
        let aim = model.printAim(for: frame)

        var stock: StockChoice?
        var starting: String?
        var request: OffWindowPreviews.Request?
        var picture: AgentFramePicture?
        var issue: AgentCode?
        if source != nil {
            let exposure: Float?
            let usePinnedStock: Bool
            switch target.look {
            case .trial(let choice, let trialExposure):
                stock = choice
                exposure = trialExposure
                usePinnedStock = false
            case .contact, .edited, .startingPoint:
                usePinnedStock = true
                if model.unavailableStockReason(for: frame) == nil {
                    stock = StockChoice(index: model.stockIndex(for: frame), in: model)
                }
                exposure = nil
            }
            if case .startingPoint = target.look { starting = model.startingPoint(for: frame).rawValue }

            if target.look.allowsFallback, stock == nil || (!measured && AgentReferences.committedEdit(for: frame, in: model) == nil) {
                let lens = AgentReferences.committedEdit(for: frame, in: model)?.adjustments.lens ?? .default
                request = OffWindowPreviews.Request(frame: frame, picture: .neutral(lens: lens), space: .sRGB, pixels: side)
                picture = .neutral
                if stock == nil { issue = .stockMissing }
                stock = nil
            } else if let choice = stock {
                do {
                    let look = try AgentFrameLook.film(for: frame, stock: choice.index, startingPoint: starting != nil,
                                                       exposure: exposure, usePinnedStock: usePinnedStock, in: model)
                    if case .film(_, _, let pin?) = look {
                        guard let resolved = StockChoice(index: choice.index, stock: pin.stock, renderDigest: pin.digest)
                        else { throw AgentCode.stockMissing }
                        stock = resolved
                    }
                    request = OffWindowPreviews.Request(frame: frame, picture: look, space: .sRGB, pixels: side, printLimits: true)
                    picture = starting == nil ? .edited : .startingPoint
                } catch {
                    issue = .previewUnavailable
                }
            } else {
                issue = .stockMissing
            }
        } else {
            issue = .sourceUnavailable
        }
        if request == nil, !target.look.allowsFallback { throw issue ?? .internalError }
        return Tile(id: id, target: target, reference: reference, source: source, aim: aim,
                    measured: measured, request: request, picture: picture, stock: stock, startingPoint: starting, issue: issue)
    }

    private static func add(_ tile: Tile, at index: Int, to composer: AgentSheetComposer, films: FilmPreviews,
                            context: AgentToolContext, cache: TileCache?, deadline: ContinuousClock.Instant,
                            render: @escaping AgentFrameLook.Render) async throws -> RenderedTile {
        var issue = tile.issue
        if let request = tile.request, let source = tile.source {
            do {
                let frame = try context.state.references.resolve(tile.reference, in: context.model)
                guard SourceStamp.of(frame.url) == source else { throw AgentCode.sourceUnavailable }
                let key = tile.renderKey
                let prepared: AgentSheetComposer.Tile
                if let key, let hit = cache?.tile(for: key) {
                    prepared = hit
                } else {
                    let rendered = try await renderUntil(deadline, films: films, request: request, render: render)
                    try Task.checkCancellation()
                    try checkAccess(context)
                    guard rendered.source == source, SourceStamp.of(frame.url) == source else { throw AgentCode.sourceUnavailable }
                    prepared = try await composer.prepare(rendered)
                    try Task.checkCancellation()
                    if let key { cache?.store(prepared, for: key) }
                }
                await composer.add(prepared, at: index, label: tile.label(picture: tile.picture))
                return RenderedTile(tile: tile, sample: prepared.sample, issue: issue)
            } catch AgentCode.timedOut {
                issue = .notReady
            } catch let failure as OffWindowPreviews.Failure {
                let code = AgentFrameLook.renderFailure(failure)
                guard tile.target.look.allowsFallback, code == .previewUnavailable else { throw code }
                issue = code
            }
        }
        await composer.addPlaceholder(at: index, label: tile.label(picture: nil))
        return RenderedTile(tile: tile, sample: nil, issue: issue)
    }

    private static func renderUntil(_ deadline: ContinuousClock.Instant, films: FilmPreviews,
                                    request: OffWindowPreviews.Request,
                                    render: @escaping AgentFrameLook.Render) async throws -> AgentFrameLook.Rendered {
        guard ContinuousClock.now < deadline else { throw AgentCode.timedOut }
        let (stream, response) = AsyncThrowingStream<AgentFrameLook.Rendered, any Error>.makeStream(bufferingPolicy: .bufferingOldest(1))
        let work = Task {
            do {
                response.yield(try await render(films, request))
                response.finish()
            } catch {
                response.finish(throwing: error)
            }
        }
        let timer = Task {
            try await ContinuousClock().sleep(until: deadline)
            response.finish(throwing: AgentCode.timedOut)
        }
        // The off-window operation can stop at its next checkpoint without holding up this reply.
        defer {
            timer.cancel()
            work.cancel()
        }
        var replies = stream.makeAsyncIterator()
        guard let rendered = try await replies.next() else { throw CancellationError() }
        return rendered
    }

    private static func checkAccess(_ context: AgentToolContext) throws(AgentCode) {
        try context.checkAccess(.previews)
        guard ContinuousClock.now < context.deadline else { throw .timedOut }
    }

    private static func checkRenderInputs(_ films: FilmPreviews, stockVersion: Int, context: AgentToolContext) throws(AgentCode) {
        guard !context.model.isOpeningRoll, !context.model.isScanning, context.model.frameMove == nil,
              context.state.references.synchronize(with: context.model) == context.openingID
        else { throw .rollChanged }
        guard context.model.films === films, context.model.stockVersion == stockVersion else { throw .stockChanged }
    }

    private static func releaseError(_ context: AgentToolContext, sources: [(AgentFrameReference, SourceStamp)]) -> AgentCode? {
        do throws(AgentCode) {
            try checkAccess(context)
            let model = context.model
            let references = context.state.references
            guard !model.isOpeningRoll, !model.isScanning, model.frameMove == nil,
                  references.synchronize(with: model) == context.openingID else { return .rollChanged }
            guard !model.isQuitting else { return .appBusy }
            for (reference, source) in sources {
                let frame = try references.resolve(reference, in: model)
                guard SourceStamp.of(frame.url) == source else { return .sourceUnavailable }
            }
            return nil
        } catch {
            return error
        }
    }
}
