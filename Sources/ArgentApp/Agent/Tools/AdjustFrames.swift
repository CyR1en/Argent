import ArgentAgent
import ArgentCore
import ArgentRoll
import Foundation

extension AgentToolHandler {
    static let adjustFrames = AgentToolHandler("adjust_frames") { call, context in
        guard context.stage >= .two, call.arguments["references"] != nil || call.arguments["edits"] != nil else {
            return try await adjustOneFrame(call, context)
        }
        if let issue = AgentCatalogue.batchAdjustmentInputError(call.arguments, stage: context.stage) { return issue }
        do {
            let batch = try FrameAdjustments(call.arguments)
            let model = context.model, references = context.state.references
            var aims: [URL: PrintAim]?
            return try await AgentEditTransaction(context: context).runBatch(batch.references, actionName: batch.actionName,
                needsAutoDescriptors: batch.pinsUnderNewControls,
                needsSettledAuto: { model.manualEdits[$0.url] == nil && batch.editsAdjustments(of: references.frameID(of: $0)) },
                validate: { try batch.checkStocks(in: model) },
                plan: { frame in
                    guard let id = references.frameID(of: frame) else { throw AgentCode.rollChanged }
                    if aims == nil, batch.pinsUnderNewControls {
                        var proposedControls: [URL: FrameControls] = [:]
                        var pinningTargets: Set<URL> = []
                        for reference in batch.references {
                            guard let target = try? references.resolve(reference, in: model, forWrite: true),
                                  !model.agentFrameHasGesture(target),
                                  model.manualLoaded.contains(target.url),
                                  model.heldManualEdits[target.url] == nil,
                                  model.adjustmentIssue(for: target) == nil,
                                  model.analysis(for: target) != nil,
                                  model.manualReadySources[target.url]?.source == SourceStamp.of(target.url),
                                  let (targetValues, targetOwn) = try? batch.edited(target, id: reference.frameID, in: model)
                            else { continue }
                            let proposedEdit: ManualEdit? = if var existing = model.manualEdits[target.url] {
                                { existing.adjustments = targetValues; return existing.isEmpty ? nil : existing }()
                            } else {
                                nil
                            }
                            guard model.canCommitAgentOwnChange(for: target, edit: proposedEdit, own: targetOwn) else { continue }
                            proposedControls[target.url] = targetOwn
                            if model.manualEdits[target.url] == nil, !targetValues.isIdentity {
                                pinningTargets.insert(target.url)
                            }
                        }
                        aims = pinningTargets.isEmpty
                            ? [:]
                            : model.autoAims(applying: proposedControls, pinning: pinningTargets)
                    }
                    let (values, own) = try batch.edited(frame, id: id, in: model)
                    return try model.agentFrameEdit(for: frame, values: values, own: own, autoAim: aims?[frame.url])
                })
        } catch let refusal as AgentFrameEditRefusal {
            return refusal.result
        }
    }

    private static func adjustOneFrame(_ call: AgentCall, _ context: AgentToolContext) async throws -> AgentToolResult {
        if context.stage >= .two, call.arguments["geometry"] != nil,
           let issue = AgentCatalogue.batchAdjustmentInputError(call.arguments, stage: context.stage) { return issue }
        let request: SingleFrameAdjustment
        do {
            request = try SingleFrameAdjustment(call.arguments, stage: context.stage)
        } catch let refusal as AgentFrameEditRefusal {
            return refusal.result
        } catch let violation as AgentFrameValues.RangeViolation {
            var fields = AgentResultBuilder.error(.outOfRange).fields
            fields["field"] = .string(violation.field)
            return AgentToolResult(fields: fields, code: .outOfRange)
        }

        do {
            do {
                return try await applyToOpenFrame(request, context: context)
            } catch let code as AgentCode where context.stage >= .two && (code == .noFrameOpen || code == .frameNotOpen) {
                // Nothing is written before that refusal, even when the person leaves the frame while it prepares.
                return try await applyToClosedFrame(request, context: context)
            }
        } catch let refusal as AgentFrameEditRefusal {
            var fields = refusal.result.fields
            fields["reference"] = request.reference.value
            return AgentToolResult(fields: fields, code: refusal.code)
        } catch let code as AgentCode {
            switch code {
            case .rollChanged, .unknownReference, .editChanged, .notReady, .timedOut,
                 .sourceUnavailable, .frameBusy, .noFrameOpen, .frameNotOpen:
                var fields = AgentResultBuilder.error(code).fields
                fields["reference"] = request.reference.value
                return AgentToolResult(fields: fields, code: code)
            default:
                throw code
            }
        }
    }

    private static func applyToOpenFrame(_ request: SingleFrameAdjustment,
                                         context: AgentToolContext) async throws -> AgentToolResult {
        let model = context.model
        let transaction = AgentEditTransaction(context: context)
        var admitted = false
        let receipt = AsyncStream<ManualSaveOutcome>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let reply = try await transaction.run(validate: {
            _ = try transaction.openFrame(request.reference, afterAdmission: admitted)
            admitted = true
        }, prepare: {
            try await transaction.waitForOpenFrame(request.reference)
        }, commit: { frame in
            guard model.canAdjust(frame) else { throw AgentCode.notReady }
            let before = model.manualAdjustments(for: frame)
            let after = try request.applying(to: before, for: frame, stock: model.stock(for: frame))
            guard before != after else { return request.result(values: before, reference: request.reference, step: nil) }

            let id = UUID(), actionName = request.actionName
            let previous = AgentUndoHistory.top(in: model)
            let prior = AgentUndoValues(manual: [frame.url: .init(frame: frame, snapshot: model.undoState(for: frame))])
            let (reference, change) = try transaction.withUndoGroup {
                model.commitAgentManualEdit(after, for: frame, actionName: actionName) { outcome in
                    receipt.continuation.yield(outcome)
                    receipt.continuation.finish()
                }
                let reference = context.state.references.reference(for: frame, in: model)
                let revisions: [URL: AgentChange.Revisions]
                if let beforeRevision = request.reference.revision, let afterRevision = reference?.revision {
                    revisions = [frame.url: .init(before: beforeRevision, after: afterRevision)]
                } else {
                    revisions = [:]
                }
                let change = AgentChange(id: id, connectionID: context.connectionID, openingID: context.openingID,
                                         title: actionName, frames: [frame.url], revisions: revisions)
                let next = AgentUndoValues(manual: [frame.url: .init(frame: frame, snapshot: model.undoState(for: frame))])
                AgentUndoHistory.register(change, before: prior, after: next, previous: previous, in: context)
                return (reference, change)
            }
            context.state.changes.append(change)
            guard let reference, reference.revision != nil else { throw AgentCode.internalError }
            return request.result(values: model.manualAdjustments(for: frame), reference: reference, step: id)
        })
        guard reply.fields["step_id"] != nil else { return reply }

        try context.checkAccess(.details)
        let deadline = context.deadline, outcomes = receipt.stream
        let save = await withTaskGroup(of: ManualSaveOutcome?.self) { group in
            group.addTask {
                var iterator = outcomes.makeAsyncIterator()
                return await iterator.next()
            }
            group.addTask {
                try? await ContinuousClock().sleep(until: deadline)
                return nil
            }
            let first = await group.next()
            group.cancelAll()
            return first ?? nil
        }
        try Task.checkCancellation()
        try context.checkAccess(.details)
        var fields = reply.fields
        switch save {
        case .saved(let published):
            fields["save"] = .string("saved")
            fields["published"] = .bool(published)
        case .failed:
            fields["save"] = .string("save_failed")
            fields["published"] = .bool(false)
        case nil:
            fields["save"] = .string("saving")
            fields["published"] = .null
        }
        return AgentToolResult(fields: fields)
    }

    /// Writes the edit as a batch of one, and answers as for the open frame.
    private static func applyToClosedFrame(_ request: SingleFrameAdjustment,
                                           context: AgentToolContext) async throws -> AgentToolResult {
        let model = context.model
        var values = ManualAdjustments.identity
        let reply = try await AgentEditTransaction(context: context).runBatch(
            [request.reference], actionName: { _ in request.actionName },
            needsSettledAuto: { model.manualEdits[$0.url] == nil },
            plan: { frame in
                values = try request.applying(to: model.manualAdjustments(for: frame), for: frame, stock: model.stock(for: frame))
                return try model.agentFrameEdit(for: frame, values: values, own: model.frameControls(frame))
            })
        guard case .array(let outcomes)? = reply.fields["outcomes"], case .object(var outcome)? = outcomes.first,
              let reference = outcome["reference"] else { throw AgentCode.internalError }
        if case .string(let raw)? = outcome.removeValue(forKey: "code") {
            outcome["outcome"] = nil
            return AgentToolResult(fields: outcome, code: AgentCode(rawValue: raw) ?? .internalError)
        }
        outcome["step_id"] = reply.fields["step_id"]
        let result = request.result(values: values, reference: try AgentFrameReference(reference), step: nil)
        return AgentToolResult(fields: result.fields.merging(outcome) { _, new in new })
    }
}

private struct SingleFrameAdjustment {
    let reference: AgentFrameReference
    private let values: AgentFrameValues

    init(_ arguments: AgentObject, stage: AgentStage) throws {
        let allowed = ["reference", "light", "presence"] + (stage >= .two ? ["balance", "geometry"] : [])
        guard arguments.keys.allSatisfy(allowed.contains),
              let value = arguments["reference"], case .object(let fields) = value, fields.count == 3
        else { throw AgentCode.invalidArguments }
        reference = try AgentFrameReference(value)
        guard reference.revision != nil else { throw AgentCode.invalidArguments }
        values = try AgentFrameValues(arguments, stage: stage)
        guard !values.isEmpty else { throw AgentCode.invalidArguments }
    }

    func applying(to current: ManualAdjustments, for frame: Frame, stock: Stock?) throws -> ManualAdjustments {
        try values.checkBalance(on: stock)
        return try values.applying(to: current, for: frame)
    }

    var actionName: String {
        var groups: [String] = []
        if !values.light.isEmpty {
            let single = ManualAdjustments.Control.allCases.first { values.light[$0.rawValue] != nil }
            groups.append(values.light.count == 1 ? single?.title ?? "Light" : "Light")
        }
        if !values.presence.isEmpty {
            let single = Presence.Control.allCases.first { values.presence[$0.rawValue] != nil }
            groups.append(values.presence.count == 1 ? single?.title ?? "Presence" : "Presence")
        }
        if groups.count == 2, values.balance.isEmpty, values.geometry == nil { return "Agent: Light and Presence on 1 Frame" }
        if !values.balance.isEmpty { groups.append(AgentFrameValues.balanceTitle(values.balance.keys)) }
        if values.geometry != nil { groups.append("Geometry") }
        return "Agent: \(groups.count == 1 ? groups[0] : "Adjustments") on 1 Frame"
    }

    func result(values: ManualAdjustments, reference: AgentFrameReference, step: UUID?) -> AgentToolResult {
        let light = ManualAdjustments.Control.allCases.map { ($0.rawValue, AgentResultBuilder.decimal(values.value(for: $0))) }
        let presence = Presence.Control.allCases.map { ($0.rawValue, AgentResultBuilder.decimal(values.presence.value(for: $0))) }
        var fields: AgentObject = [
            "reference": reference.value,
            "outcome": .string(step == nil ? "unchanged" : "applied"),
            "light": .object(AgentObject(uniqueKeysWithValues: light)),
            "presence": .object(AgentObject(uniqueKeysWithValues: presence)),
        ]
        fields["step_id"] = step.map { .string($0.uuidString) }
        if !self.values.balance.isEmpty { fields["balance"] = AgentResultBuilder.balance(values.balance) }
        if self.values.geometry != nil { fields["geometry"] = AgentGeometryCodec.encode(values.geometry) }
        return AgentToolResult(fields: fields)
    }
}

/// A call on several frames, as one edit for each. `references` gives every frame the edit beside it. An entry of `edits`
/// adds groups of its own to that.
private struct FrameAdjustments {
    private struct Edit {
        let adjustment: FrameAdjustment
        let place: Place
    }

    private struct Place {
        var entry = "arguments"
        var groups: Set<String> = []

        /// Names a refused field where the call gave it: in the frame's entry, or beside `edits`.
        func naming<Output>(_ body: () throws -> Output) throws -> Output {
            do {
                return try body()
            } catch var refusal as AgentFrameEditRefusal {
                guard case .string(let field)? = refusal.fields["field"] else { throw refusal }
                let names = field.split(separator: ".").dropFirst()
                if let group = names.first, groups.contains(String(group)) {
                    refusal.fields["field"] = .string(([entry] + names.map(String.init)).joined(separator: "."))
                }
                throw refusal
            }
        }
    }

    let references: [AgentFrameReference]
    private let edits: [Edit]
    private let positions: [UUID: Int]

    init(_ arguments: AgentObject) throws {
        var shared = arguments
        shared["references"] = nil
        shared["edits"] = nil
        if case .array(let targets)? = arguments["references"] {
            references = try targets.map { try AgentFrameReference($0) }
            edits = [Edit(adjustment: try Self.adjustment([:], beside: shared), place: Place())]
            positions = Dictionary(references.map { ($0.frameID, 0) }, uniquingKeysWith: { first, _ in first })
            return
        }
        guard case .array(let entries)? = arguments["edits"] else { throw AgentCode.invalidArguments }
        var references: [AgentFrameReference] = [], edits: [Edit] = [], positions: [UUID: Int] = [:]
        for (index, entry) in entries.enumerated() {
            guard var own = entry.editObject, let target = own.removeValue(forKey: "reference") else { throw AgentCode.invalidArguments }
            let reference = try AgentFrameReference(target)
            let place = Place(entry: "arguments.edits[\(index)]", groups: Set(own.keys))
            guard positions.updateValue(index, forKey: reference.frameID) == nil else {
                throw AgentFrameEditRefusal(.frameGivenTwice, field: "\(place.entry).reference")
            }
            guard !own.isEmpty || !shared.isEmpty else { throw AgentFrameEditRefusal(.entryWithoutEdit, field: place.entry) }
            edits.append(Edit(adjustment: try place.naming { try Self.adjustment(own, beside: shared) }, place: place))
            references.append(reference)
        }
        self.references = references
        self.edits = edits
        self.positions = positions
    }

    private static func adjustment(_ own: AgentObject, beside shared: AgentObject) throws -> FrameAdjustment {
        if let group = own.keys.sorted().first(where: { shared[$0] != nil }) {
            throw AgentFrameEditRefusal(.groupGivenTwice, field: "arguments.\(group)")
        }
        let groups = shared.merging(own) { _, own in own }
        for group in ["light", "presence", "balance"] {
            let offset = "\(group)_offset"
            guard let values = groups[group]?.editObject, let offsets = groups[offset]?.editObject,
                  let control = values.keys.sorted().first(where: { offsets[$0] != nil }) else { continue }
            let given = own[offset] == nil && own[group] != nil ? group : offset
            throw AgentFrameEditRefusal(.valueAndOffset, field: "arguments.\(given).\(control)")
        }
        return try FrameAdjustment(groups)
    }

    /// Whether a frame can take a first Automatic pin while a frame's film controls change, here or on another frame.
    var pinsUnderNewControls: Bool {
        edits.contains { $0.adjustment.editsAdjustments } && edits.contains { $0.adjustment.changesAutomaticControls }
    }

    func editsAdjustments(of frame: UUID?) -> Bool {
        edit(of: frame)?.adjustment.editsAdjustments ?? false
    }

    func actionName(_ count: Int) -> String {
        FrameAdjustment.actionName(edits.map(\.adjustment), count)
    }

    @MainActor
    func checkStocks(in model: RollModel) throws {
        for edit in edits { try edit.place.naming { try edit.adjustment.checkStock(in: model) } }
    }

    @MainActor
    func edited(_ frame: Frame, id: UUID, in model: RollModel) throws -> (values: ManualAdjustments, own: FrameControls) {
        guard let edit = edit(of: id) else { throw AgentCode.internalError }
        return try edit.place.naming {
            (try edit.adjustment.applying(to: model.manualAdjustments(for: frame), for: frame),
             try edit.adjustment.look(for: frame, in: model))
        }
    }

    private func edit(of frame: UUID?) -> Edit? {
        frame.flatMap { positions[$0] }.map { edits[$0] }
    }
}

private struct FrameAdjustment {
    private let light: AgentObject
    private let presence: AgentObject
    private let lightOffset: AgentObject
    private let presenceOffset: AgentObject
    private let balance: AgentObject
    private let balanceOffset: AgentObject
    private let curves: [ToneCurves.Channel: CurvePatch]
    private let lens: LensPatch
    private let geometry: AgentGeometryPatch?
    private let own: AgentObject

    init(_ arguments: AgentObject) throws {
        light = arguments["light"]?.editObject ?? [:]
        presence = arguments["presence"]?.editObject ?? [:]
        lightOffset = arguments["light_offset"]?.editObject ?? [:]
        presenceOffset = arguments["presence_offset"]?.editObject ?? [:]
        balance = arguments["balance"]?.editObject ?? [:]
        balanceOffset = arguments["balance_offset"]?.editObject ?? [:]
        let curveValues = arguments["curves"]?.editObject ?? [:]
        curves = try Dictionary(uniqueKeysWithValues: ToneCurves.Channel.allCases.compactMap { channel in
            guard let patch = curveValues[channel.rawValue]?.editObject else { return nil }
            return (channel, try CurvePatch(patch, path: "arguments.curves.\(channel.rawValue).points"))
        })
        lens = try LensPatch(arguments["lens"]?.editObject ?? [:])
        geometry = try (arguments["geometry"]?.editObject).map(AgentGeometryPatch.init)
        own = arguments["look"]?.editObject ?? [:]
    }

    var editsAdjustments: Bool {
        !light.isEmpty || !lightOffset.isEmpty || !presence.isEmpty || !presenceOffset.isEmpty
            || !balance.isEmpty || !balanceOffset.isEmpty || !curves.isEmpty || !lens.isEmpty || geometry != nil
    }

    var changesAutomaticControls: Bool {
        own["stock"] != nil || own["rated_at"] != nil || own["lab_balance"] != nil
            || own["monochrome_filter"] != nil || own["paper_grade"] != nil
    }

    static func actionName(_ edits: [Self], _ count: Int) -> String {
        let lightKeys = Set(edits.flatMap { [$0.light, $0.lightOffset] }.flatMap(\.keys))
        let presenceKeys = Set(edits.flatMap { [$0.presence, $0.presenceOffset] }.flatMap(\.keys))
        let balanceKeys = Set(edits.flatMap { [$0.balance, $0.balanceOffset] }.flatMap(\.keys))
        var groups: [String] = []
        if !lightKeys.isEmpty {
            let single = ManualAdjustments.Control.allCases.first { lightKeys.contains($0.rawValue) }
            groups.append(lightKeys.count == 1 ? single?.title ?? "Light" : "Light")
        }
        if !presenceKeys.isEmpty {
            let single = Presence.Control.allCases.first { presenceKeys.contains($0.rawValue) }
            groups.append(presenceKeys.count == 1 ? single?.title ?? "Presence" : "Presence")
        }
        if !balanceKeys.isEmpty { groups.append(AgentFrameValues.balanceTitle(balanceKeys)) }
        if edits.contains(where: { !$0.curves.isEmpty }) { groups.append("Curve") }
        if edits.contains(where: { !$0.lens.isEmpty }) { groups.append("Lens") }
        if edits.contains(where: { $0.geometry != nil }) { groups.append("Geometry") }
        if edits.contains(where: { !$0.own.isEmpty }) { groups.append("Look") }
        let label = groups.count == 1 ? groups[0] : "Adjustments"
        return "Agent: \(label) on \(count) \(count == 1 ? "Frame" : "Frames")"
    }

    func applying(to current: ManualAdjustments, for frame: Frame) throws -> ManualAdjustments {
        var values = current
        for control in ManualAdjustments.Control.allCases {
            if let move = try Self.value(control.rawValue, absolute: light, offset: lightOffset,
                                         current: current.value(for: control), range: control.range, group: "light") {
                values = try values.setting(control, to: move)
            }
        }
        for control in Presence.Control.allCases {
            if let move = try Self.value(control.rawValue, absolute: presence, offset: presenceOffset,
                                         current: current.presence.value(for: control), range: control.range, group: "presence") {
                values = values.settingPresence(try values.presence.setting(control, to: move))
            }
        }
        for control in PrintBalance.Control.allCases {
            if let move = try Self.value(control.rawValue, absolute: balance, offset: balanceOffset,
                                         current: current.balance.value(for: control), range: control.range, group: "balance") {
                values = values.settingBalance(try values.balance.setting(control, to: move))
            }
        }
        if !curves.isEmpty {
            var next = current.curves
            for channel in ToneCurves.Channel.allCases {
                if let patch = curves[channel] { next = try next.setting(channel, to: patch.applying(to: next.curve(for: channel))) }
            }
            values = values.settingCurves(next)
        }
        if !lens.isEmpty { values = values.settingLens(try lens.applying(to: current.lens)) }
        if let geometry { values = values.settingGeometry(try geometry.applying(to: current.geometry, for: frame)) }
        return values
    }

    @MainActor
    func checkStock(in model: RollModel) throws {
        guard let stock = own["stock"]?.editObject, case .string(let id) = stock["id"],
              case .string(let expected) = stock["revision"] else { return }
        let field = ["field": AgentValue.string("arguments.look.stock")]
        guard let index = model.installedStocks.firstIndex(where: { $0.id == id }), let digest = model.stockDigests[safe: index] else {
            throw AgentFrameEditRefusal(code: .stockMissing, fields: field)
        }
        guard AgentReferences.stockRevision(model.installedStocks[index], renderDigest: digest) == expected else {
            throw AgentFrameEditRefusal(code: .stockChanged, fields: field)
        }
    }

    @MainActor
    func look(for frame: Frame, in model: RollModel) throws -> FrameControls {
        var result = model.frameControls(frame)
        if let stock = own["stock"] {
            let id: String?
            if case .string(let value) = stock.editObject?["id"] { id = value } else { id = nil }
            result.setStock(id, roll: model.missingRollStockID ?? model.currentStock?.id)
        }
        if let value = own["rated_at"] {
            result.setRatedAt(try value.editOptional(RollControls.RatedAt.init(rawValue:)), roll: model.controls)
        }
        if let value = own["lab_balance"] {
            let balance = try value.editOptional { (raw: String) -> RollControls.LabBalance? in
                guard let choice = AgentLabBalance(rawValue: raw), AgentLabBalance.frameCases.contains(choice) else { return nil }
                return RollControls.LabBalance(choice)
            }
            result.setLabBalance(balance, roll: model.controls)
        }
        if let value = own["grain"] {
            result.setGrain(try value.editOptional(OutputSettings.Grain.init(rawValue:)), roll: model.output.grain)
        }
        if let value = own["halation"] {
            result.setHalation(try value.editOptional { (value: Int) in value }, roll: model.output.halation)
        }
        if let value = own["monochrome_filter"] {
            let filter = try value.editOptional(MonochromeFilter.init(rawValue:))
            let roll = model.controls.monochromeFilter ?? MonochromeFilter.none
            result.monochromeFilter = filter == roll ? nil : filter
        }
        if let value = own["paper_grade"] {
            let grade = try value.editOptional(PaperGrade.init(rawValue:))
            let roll = model.controls.paperGrade ?? .normal
            result.paperGrade = grade == roll ? nil : grade
        }
        let have = model.stockIndex(own: result)
        if !balance.isEmpty || !balanceOffset.isEmpty {
            try AgentFrameValues.checkBalance(on: model.installedStocks[safe: have], field: balance.isEmpty ? "balance_offset" : "balance")
        }
        let grayOnly = result.monochromeFilter != nil && own["monochrome_filter"] != nil ? "monochrome_filter"
            : result.paperGrade != nil && own["paper_grade"] != nil ? "paper_grade" : nil
        if let grayOnly, model.installedStocks[safe: have]?.monochrome == nil {
            throw AgentFrameEditRefusal(code: .invalidArguments, fields: ["field": .string("arguments.look.\(grayOnly)")])
        }
        return result
    }

    private static func value(_ key: String, absolute: AgentObject, offset: AgentObject, current: Float,
                              range: ClosedRange<Float>, group: String) throws -> Float? {
        if let value = absolute[key]?.editNumber { return Float(value) }
        guard let delta = offset[key]?.editNumber else { return nil }
        let now = AgentResultBuilder.double(current)
        let value = Float(now + delta)
        guard range.contains(value) else {
            // Six decimals, and never so many that the limit itself would be refused.
            func room(to bound: Float) -> Double {
                let exact = (Double(bound) - now) * 1e6, near = exact.rounded() / 1e6
                return range.contains(Float(now + near)) ? near : exact.rounded(.towardZero) / 1e6
            }
            let minimum = room(to: range.lowerBound), maximum = room(to: range.upperBound)
            throw AgentFrameEditRefusal(code: .outOfRange, fields: [
                "field": .string("arguments.\(group)_offset.\(key)"),
                "minimum": .number(minimum), "maximum": .number(maximum),
                "next": .string("Use an offset from \(minimum) to \(maximum) for this frame."),
            ])
        }
        return value
    }
}

private struct CurvePatch {
    let points: [CurvePoint]?
    let regions: AgentObject

    init(_ fields: AgentObject, path: String) throws {
        if case .array(let raw) = fields["points"] {
            do {
                let decoded = try raw.map { point in
                    guard let fields = point.editObject, let input = fields["input"]?.editInteger,
                          let output = fields["output"]?.editInteger else { throw AgentCode.invalidArguments }
                    return try CurvePoint(input: input, output: output)
                }
                points = try ChannelCurve(points: decoded).points
            } catch {
                throw AgentFrameEditRefusal(code: .invalidArguments, fields: ["field": .string(path)])
            }
        } else { points = nil }
        regions = fields["regions"]?.editObject ?? [:]
    }

    func applying(to channel: ChannelCurve) throws -> ChannelCurve {
        var next = try points.map { try channel.setting(points: $0) } ?? channel
        for region in CurveRegion.allCases {
            if let value = regions[region.rawValue]?.editNumber { next = try next.setting(region, to: Float(value)) }
        }
        return next
    }
}

private struct LensPatch {
    let distortion: AgentObject
    let defringe: AgentObject
    let vignetting: AgentObject
    let purple: ClosedRange<Float>?
    let green: ClosedRange<Float>?

    init(_ fields: AgentObject) throws {
        distortion = fields["distortion"]?.editObject ?? [:]
        defringe = fields["defringe"]?.editObject ?? [:]
        vignetting = fields["vignetting"]?.editObject ?? [:]
        purple = try Self.hue("purple_hue", in: defringe)
        green = try Self.hue("green_hue", in: defringe)
    }

    var isEmpty: Bool { distortion.isEmpty && defringe.isEmpty && vignetting.isEmpty }

    func applying(to lens: LensSettings) throws -> LensSettings {
        let on: Bool
        if case .bool(let value) = distortion["on"] { on = value } else { on = lens.distortion.isOn }
        return LensSettings(
            distortion: try .init(isOn: on, amount: distortion["amount"]?.editNumber.map(Float.init) ?? lens.distortion.amount),
            defringe: try .init(purpleAmount: defringe["purple_amount"]?.editNumber.map(Float.init) ?? lens.defringe.purpleAmount,
                                purpleHue: purple ?? lens.defringe.purpleHue,
                                greenAmount: defringe["green_amount"]?.editNumber.map(Float.init) ?? lens.defringe.greenAmount,
                                greenHue: green ?? lens.defringe.greenHue),
            vignetting: try .init(amount: vignetting["amount"]?.editNumber.map(Float.init) ?? lens.vignetting.amount,
                                 midpoint: vignetting["midpoint"]?.editNumber.map(Float.init) ?? lens.vignetting.midpoint))
    }

    private static func hue(_ key: String, in defringe: AgentObject) throws -> ClosedRange<Float>? {
        guard let pair = defringe[key]?.editObject, let low = pair["low"]?.editNumber, let high = pair["high"]?.editNumber else { return nil }
        let minimum = LensSettings.Defringe.minimumHueWidth
        guard high - low >= Double(minimum), Float(high) - Float(low) >= minimum else {
            throw AgentFrameEditRefusal(code: .outOfRange, fields: ["field": .string("arguments.lens.defringe.\(key)"),
                "minimum": .number(Double(minimum)), "maximum": .integer(100)])
        }
        return Float(low)...Float(high)
    }
}

private extension AgentValue {
    var editObject: AgentObject? {
        if case .object(let fields) = self { return fields }
        return nil
    }

    var editNumber: Double? {
        switch self {
        case .integer(let value): Double(value)
        case .number(let value): value
        default: nil
        }
    }

    var editInteger: Int? { editNumber.flatMap(Int.init(exactly:)) }

    func editOptional<Raw, Value>(_ make: (Raw) -> Value?) throws -> Value? {
        if self == .null { return nil }
        let raw: Raw?
        switch self {
        case .string(let value): raw = value as? Raw
        default: raw = editInteger as? Raw
        }
        guard let raw, let value = make(raw) else { throw AgentCode.invalidArguments }
        return value
    }
}
