import ArgentAgent
import ArgentCore
import ArgentRoll
import Foundation

extension AgentToolHandler {
    static let setRollLook = AgentToolHandler("set_roll_look", run: applyRollLook)

    private static func applyRollLook(_ call: AgentCall, _ context: AgentToolContext) async throws -> AgentToolResult {
        do {
            let request = try RollLookRequest(call.arguments)
            let model = context.model
            let transaction = AgentEditTransaction(context: context)
            let reply = try await transaction.run(validate: {
                try request.validate(in: context)
            }, prepare: { () }, commit: { _ in
                guard let roll = model.roll else { throw AgentCode.rollChanged }
                let before = model.rollLook
                let title = "Agent: Roll Look"
                var recorded: AgentChange?
                let save = try request.write(in: transaction, folder: roll.folder, current: before, actionName: title) { capture in
                    guard let revision = context.state.references.rollLook(in: model).revision else { return }
                    let look = AgentChange.RollLookChange(folder: roll.folder, before: before,
                        revisions: .init(before: request.revision, after: revision))
                    let change = AgentChange(id: UUID(), connectionID: context.connectionID, openingID: context.openingID,
                                             title: title, frames: [], rollLook: look)
                    recorded = AgentUndoHistory.registerRollLook(change, capture: capture, in: context)
                }
                let (look, lookRevision) = context.state.references.rollLook(in: model)
                guard let revision = lookRevision else { throw AgentCode.internalError }
                var fields = request.result(look, revision: revision, monochrome: model.currentStock?.monochrome != nil)
                if case .saveFailed = save {
                    fields["save"] = .string("save_failed")
                    fields["next"] = AgentResultBuilder.error(.saveFailed).fields["next"]
                } else if recorded != nil {
                    fields["save"] = .string("saved")
                }
                if let recorded {
                    fields["outcome"] = .string("applied")
                    fields["step_id"] = .string(recorded.id.uuidString)
                    context.state.changes.append(recorded)
                }
                return AgentToolResult(fields: fields)
            })
            try context.checkAccess(.details)
            return reply
        } catch let refusal as RollLookRefusal {
            return refusal.result
        }
    }
}

private struct RollLookRefusal: Error {
    let code: AgentCode
    let field: String
    let range: ClosedRange<Int64>?
    let reason: String?
    let frameCount: Int?
    let references: [AgentFrameReference]

    init(_ code: AgentCode, field: String, range: ClosedRange<Int64>? = nil,
         reason: String? = nil, frameCount: Int? = nil, references: [AgentFrameReference] = []) {
        self.code = code
        self.field = field
        self.range = range
        self.reason = reason
        self.frameCount = frameCount
        self.references = references
    }

    var result: AgentToolResult {
        var fields = AgentResultBuilder.error(code).fields
        fields["field"] = .string(field)
        fields["reason"] = reason.map(AgentValue.string)
        if let frameCount {
            fields["frame_count"] = .integer(Int64(frameCount))
            fields["references"] = .array(references.map(\.value))
        }
        if let range {
            fields["minimum"] = .integer(range.lowerBound)
            fields["maximum"] = .integer(range.upperBound)
        }
        return AgentToolResult(fields: fields, code: code)
    }
}

private struct RollLookRequest {
    struct StockReference {
        let id: String
        let revision: String

        init(_ value: AgentValue) throws {
            guard case .object(let fields) = value, fields.count == 2,
                  case .string(let id)? = fields["id"], !id.isEmpty,
                  case .string(let revision)? = fields["revision"], AgentFrameReference.isRevision(revision)
            else { throw RollLookRefusal(.invalidArguments, field: "stock") }
            self.id = id
            self.revision = revision
        }
    }

    let opening: UUID
    let revision: String
    let stock: StockReference?
    let rating: RollControls.RatedAt?
    let balance: RollControls.LabBalance?
    let filter: MonochromeFilter?
    let grade: PaperGrade?
    /// The film look's choices, each `nil` when the call leaves it: an ID, or `.some(nil)` for the stock's own.
    let process: String??
    let printMedium: String??
    let format: FilmFormat?
    let captureIlluminant: String??
    let optics: Bool?

    init(_ arguments: AgentObject) throws {
        guard case .string(let opening)? = arguments["opening_id"], let id = UUID(uuidString: opening) else {
            throw RollLookRefusal(.invalidArguments, field: "opening_id")
        }
        guard case .string(let revision)? = arguments["revision"], AgentFrameReference.isRevision(revision) else {
            throw RollLookRefusal(.invalidArguments, field: "revision")
        }
        let allowed = AgentCatalogue.setRollLook.inputSchema.properties ?? [:]
        guard arguments.count >= 3, arguments.keys.allSatisfy({ allowed[$0] != nil }) else {
            throw AgentCode.invalidArguments
        }

        self.opening = id
        self.revision = revision
        stock = try arguments["stock"].map(StockReference.init)
        rating = try Self.integerChoice(arguments["rated_at_stops"], key: "rated_at_stops", range: -2...1)
        let balanceChoice: AgentLabBalance? = try Self.stringChoice(arguments["lab_balance"], key: "lab_balance")
        balance = balanceChoice.map(RollControls.LabBalance.init)
        filter = try Self.stringChoice(arguments["monochrome_filter"], key: "monochrome_filter")
        grade = try Self.integerChoice(arguments["paper_grade"], key: "paper_grade", range: -1...5)
        process = try Self.nullableID(arguments["process_id"], key: "process_id")
        printMedium = try Self.nullableID(arguments["print_medium_id"], key: "print_medium_id")
        format = try Self.stringChoice(arguments["film_format"], key: "film_format")
        captureIlluminant = try Self.nullableID(arguments["capture_illuminant_id"], key: "capture_illuminant_id")
        switch arguments["spatial_optics"] {
        case nil: optics = nil
        case .bool(let value)?: optics = value
        default: throw RollLookRefusal(.invalidArguments, field: "spatial_optics")
        }
    }

    private static func nullableID(_ value: AgentValue?, key: String) throws -> String?? {
        switch value {
        case nil: return nil
        case .null?: return .some(nil)
        case .string(let id)? where !id.isEmpty: return .some(id)
        default: throw RollLookRefusal(.invalidArguments, field: key)
        }
    }

    /// Refuses a film look choice the roll's stock, or the stock the call sets, does not offer, naming its field: an
    /// unknown process, print medium or capture light, 120 for a stock that renders only 35 mm, and optics for a stock
    /// without them. Returning to the stock's own is always allowed.
    private func validateFilmLook(for target: Stock?) throws {
        if case let id?? = process, target?.processVariant(id) == nil {
            throw RollLookRefusal(.invalidArguments, field: "process_id")
        }
        if case let id?? = printMedium, target?.printVariant(id) == nil {
            throw RollLookRefusal(.invalidArguments, field: "print_medium_id")
        }
        if let format, format != .mm35, !(target.map(RollControls.filmFormats(for:))?.contains(format) ?? false) {
            throw RollLookRefusal(.invalidArguments, field: "film_format")
        }
        if case let id?? = captureIlluminant, target?.captureResponse?.illuminants[id] == nil {
            throw RollLookRefusal(.invalidArguments, field: "capture_illuminant_id")
        }
        if optics == true, !(target.map(RollControls.offersOptics) ?? false) {
            throw RollLookRefusal(.invalidArguments, field: "spatial_optics")
        }
    }

    private static func integerChoice<Value: RawRepresentable>(_ value: AgentValue?, key: String,
        range: ClosedRange<Int64>) throws -> Value? where Value.RawValue == Int {
        guard let value else { return nil }
        let number: Double
        switch value {
        case .integer(let actual):
            number = Double(actual)
        case .number(let actual) where actual.isFinite && actual.rounded(.towardZero) == actual:
            number = actual
        default:
            throw RollLookRefusal(.invalidArguments, field: key)
        }
        guard (Double(range.lowerBound)...Double(range.upperBound)).contains(number) else {
            throw RollLookRefusal(.outOfRange, field: "arguments.\(key)", range: range)
        }
        guard let choice = Value(rawValue: Int(number)) else { throw RollLookRefusal(.invalidArguments, field: key) }
        return choice
    }

    private static func stringChoice<Value: RawRepresentable>(_ value: AgentValue?, key: String) throws -> Value?
    where Value.RawValue == String {
        guard let value else { return nil }
        guard case .string(let text) = value, let choice = Value(rawValue: text) else {
            throw RollLookRefusal(.invalidArguments, field: key)
        }
        return choice
    }

    @MainActor
    func validate(in context: AgentToolContext) throws {
        let model = context.model, references = context.state.references
        guard opening == context.openingID, references.synchronize(with: model) == opening, let roll = model.roll
        else { throw AgentCode.rollChanged }
        guard model.canChangeRollLook(for: roll.folder) else { throw AgentCode.appBusy }
        guard model.halationAdjusting != .roll, !roll.frames.contains(where: model.agentFrameHasGesture)
        else { throw AgentCode.frameBusy }

        let target: Stock?
        if let stock {
            let installed = model.installedStocks
            guard let index = installed.firstIndex(where: { $0.id == stock.id }) else {
                throw RollLookRefusal(.stockMissing, field: "stock")
            }
            let candidate = installed[index]
            guard let current = AgentReferences.stockRevision(candidate, renderDigest: model.stockDigests[safe: index])
            else { throw AgentCode.internalError }
            guard stock.revision == current else { throw RollLookRefusal(.stockChanged, field: "stock") }
            target = candidate
        } else {
            target = model.missingRollStockID == nil ? model.currentStock : nil
        }

        guard let current = references.rollLook(in: model).revision else { throw AgentCode.internalError }
        guard revision == current else { throw RollLookRefusal(.editChanged, field: "revision") }
        if target?.monochrome == nil {
            if filter != nil { throw RollLookRefusal(.invalidArguments, field: "monochrome_filter") }
            if grade != nil { throw RollLookRefusal(.invalidArguments, field: "paper_grade") }
        }
        try validateFilmLook(for: target)
    }

    /// The controls the call leaves the roll with, its look rendering on `stock` (`nil` when the roll's stock is missing).
    private func controls(applyingTo current: RollControls, on stock: Stock?) -> RollControls {
        var updated = current
        if let rating { updated.ratedAt = rating }
        if let balance { updated.labBalance = balance }
        if let filter, filter != (current.monochromeFilter ?? .none) { updated.monochromeFilter = filter }
        if let grade, grade != (current.paperGrade ?? .normal) { updated.paperGrade = grade }
        if let process { updated.processID = process }
        if let printMedium { updated.printMediumID = printMedium }
        if let format { updated.filmFormat = format }
        if let captureIlluminant {
            // A native light that renders as no light is kept as none, as the picker keeps it (`Stock.captureIlluminant`).
            updated.captureIlluminantID = captureIlluminant.flatMap { id in
                guard let stock else { return id }
                return stock.captureIlluminant(id)
            }
        }
        if let optics { updated.spatialOptics = optics }
        return updated
    }

    @MainActor
    func write(in transaction: AgentEditTransaction, folder: URL, current: RollLook,
               actionName: String, record: (AgentUndoHistory.LookCapture) -> Void) throws -> RollLookResult {
        guard transaction.idleUndoManager != nil else { throw AgentCode.appBusy }
        let model = transaction.context.model
        let lookStock: Stock?
        if let stock {
            lookStock = model.installedStocks.first { $0.id == stock.id }
        } else {
            lookStock = model.missingRollStockID == nil ? model.currentStock : nil
        }
        let planned = controls(applyingTo: current.controls, on: lookStock)
        try checkStockChange(in: transaction.context, controls: planned)
        func setLook() throws -> RollLookResult {
            do {
                let result = try model.setRollLook(for: folder, stockID: stock?.id,
                    controls: planned, actionName: actionName, selecting: [])
                guard result != .pendingRestore else { throw AgentCode.internalError }
                return result
            } catch RollLookError.rollChanged {
                throw AgentCode.rollChanged
            } catch RollLookError.stockMissing {
                throw RollLookRefusal(.stockMissing, field: "stock")
            } catch {
                throw AgentCode.internalError
            }
        }

        let target = stock.flatMap { requested in model.installedStocks.first { $0.id == requested.id } }
        let changesStock = target.map { $0.id != current.stockID || $0.displayName != current.stockDisplayName } ?? false
        guard planned != current.controls || changesStock else { return try setLook() }

        let capture = AgentUndoHistory.captureLook(in: transaction.context)
        let write = try transaction.withUndoGroup {
            Result {
                let result = try setLook()
                if model.rollLook != current { record(capture) }
                return result
            }
        }
        return try write.get()
    }

    @MainActor
    private func checkStockChange(in context: AgentToolContext, controls: RollControls) throws {
        let model = context.model
        guard let id = stock?.id, id != model.currentStock?.id, let roll = model.roll else { return }
        let installed = model.installedStocks
        guard let index = installed.firstIndex(where: { $0.id == id }), let digest = model.stockDigests[safe: index]
        else { throw AgentCode.internalError }
        let target = installed[index]
        let installedIDs = Set(installed.map(\.id))
        var frameCount = 0
        var references: [AgentFrameReference] = []
        var allBaselinesOutdated = true
        for frame in roll.frames {
            guard let edit = model.manualEdits[frame.url] else { continue }
            let own = model.frameControls(frame)
            if let ownStock = own.stock, installedIDs.contains(ownStock) { continue }
            do {
                _ = try DevelopmentResolver.resolve(stock: target, stockDigest: digest,
                    controls: own.applied(to: controls), aim: edit.baseline.aim, manual: edit,
                    grain: (own.grain ?? model.output.grain).amount, grainSeed: frame.grainSeed)
            } catch {
                switch error {
                case DevelopmentResolver.Failure.stockChanged, DevelopmentResolver.Failure.retiredBaseline: break
                default: allBaselinesOutdated = false
                }
                frameCount += 1
                if references.count < AgentCatalogue.rollLookBlockingReferenceLimit,
                   let reference = context.state.references.reference(for: frame, in: model) {
                    references.append(reference)
                }
            }
        }
        if frameCount > 0 {
            let reason: AgentResultBuilder.FrameReadiness = allBaselinesOutdated ? .baselineOutdated : .adjustmentUnavailable
            throw RollLookRefusal(.notReady, field: "stock", reason: reason.rawValue,
                                  frameCount: frameCount, references: references)
        }
    }

    func result(_ look: AgentLook, revision: String, monochrome: Bool) -> AgentObject {
        [
            "opening_id": .string(opening.uuidString),
            "outcome": .string("unchanged"),
            "look": .object([
                "revision": .string(revision),
                "stock_id": look.stockID.map(AgentValue.string) ?? .null,
                "rendered_stock_id": look.renderedStockID.map(AgentValue.string) ?? .null,
                "rated_at_stops": .integer(Int64(look.controls.ratedAt.stops)),
                "lab_balance": .string(look.controls.labBalance.agentValue.rawValue),
                "monochrome_filter": monochrome ? .string((look.controls.monochromeFilter ?? .none).rawValue) : .null,
                "paper_grade": monochrome ? .integer(Int64((look.controls.paperGrade ?? .normal).rawValue)) : .null,
                "process_id": look.controls.processID.map(AgentValue.string) ?? .null,
                "print_medium_id": look.controls.printMediumID.map(AgentValue.string) ?? .null,
                "film_format": .string(look.controls.filmFormat.rawValue),
                "capture_illuminant_id": look.controls.captureIlluminantID.map(AgentValue.string) ?? .null,
                "spatial_optics": .bool(look.controls.spatialOptics),
            ]),
        ]
    }
}
