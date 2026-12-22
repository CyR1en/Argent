import ArgentAgent
import ArgentCore
import ArgentRoll
import Foundation

extension AgentToolHandler {
    static let adjustFrames = AgentToolHandler("adjust_frames") { call, context in
        guard context.stage >= .two, call.arguments["references"] != nil else {
            return try await adjustOpenFrame(call, context)
        }
        if let issue = AgentCatalogue.batchAdjustmentInputError(call.arguments, stage: context.stage) { return issue }
        do {
            let request = try BatchFrameAdjustment(call.arguments)
            let model = context.model
            var aims: [URL: PrintAim]?
            return try await AgentEditTransaction(context: context).runBatch(request.references, actionName: request.actionName,
                needsAutoDescriptors: request.editsAdjustments && request.changesAutomaticControls,
                needsSettledAuto: { request.editsAdjustments && model.manualEdits[$0.url] == nil },
                validate: { try request.checkStock(in: model) },
                plan: { frame in
                    if aims == nil, request.editsAdjustments, request.changesAutomaticControls {
                        var proposedControls: [URL: FrameControls] = [:]
                        var pinningTargets: Set<URL> = []
                        for reference in request.references {
                            guard let target = try? context.state.references.resolve(reference, in: model, forWrite: true),
                                  !model.agentFrameHasGesture(target),
                                  model.manualLoaded.contains(target.url),
                                  model.heldManualEdits[target.url] == nil,
                                  model.adjustmentIssue(for: target) == nil,
                                  model.analysis(for: target) != nil,
                                  model.manualReadySources[target.url]?.source == SourceStamp.of(target.url),
                                  let targetValues = try? request.applying(to: model.manualAdjustments(for: target), for: target),
                                  let targetOwn = try? request.look(for: target, in: model)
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
                    let values = try request.applying(to: model.manualAdjustments(for: frame), for: frame)
                    let own = try request.look(for: frame, in: model)
                    return try model.agentFrameEdit(for: frame, values: values, own: own, autoAim: aims?[frame.url])
                })
        } catch let refusal as AgentFrameEditRefusal {
            return refusal.result
        }
    }

    private static func adjustOpenFrame(_ call: AgentCall, _ context: AgentToolContext) async throws -> AgentToolResult {
        if context.stage >= .two, call.arguments["geometry"] != nil,
           let issue = AgentCatalogue.batchAdjustmentInputError(call.arguments, stage: context.stage) { return issue }
        let request: OpenFrameAdjustment
        do {
            request = try OpenFrameAdjustment(call.arguments, stage: context.stage)
        } catch let refusal as AgentFrameEditRefusal {
            return refusal.result
        } catch let violation as OpenFrameAdjustment.RangeViolation {
            var fields = AgentResultBuilder.error(.outOfRange).fields
            fields["field"] = .string(violation.field)
            return AgentToolResult(fields: fields, code: .outOfRange)
        }

        do {
            return try await applyOpenFrameAdjustment(request, context: context)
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

    private static func applyOpenFrameAdjustment(_ request: OpenFrameAdjustment,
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
            let after = try request.applying(to: before, for: frame)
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
}

private struct OpenFrameAdjustment {
    struct RangeViolation: Error {
        let field: String
    }

    let reference: AgentFrameReference
    let light: [String: Float]
    let presence: [String: Float]
    let geometry: AgentGeometryPatch?

    init(_ arguments: AgentObject, stage: AgentStage) throws {
        let allowed = stage >= .two ? ["reference", "light", "presence", "geometry"] : ["reference", "light", "presence"]
        guard arguments.keys.allSatisfy(allowed.contains),
              let value = arguments["reference"], case .object(let fields) = value, fields.count == 3
        else { throw AgentCode.invalidArguments }
        reference = try AgentFrameReference(value)
        guard reference.revision != nil else { throw AgentCode.invalidArguments }
        light = try Self.values(in: arguments, group: "light", limits: AgentCatalogue.lightLimits)
        presence = try Self.values(in: arguments, group: "presence", limits: AgentCatalogue.presenceLimits)
        geometry = try (arguments["geometry"]?.editObject).map(AgentGeometryPatch.init)
        guard !light.isEmpty || !presence.isEmpty || geometry != nil else { throw AgentCode.invalidArguments }
    }

    private static func values(in arguments: AgentObject, group: String, limits: [String: Int64]) throws -> [String: Float] {
        guard let value = arguments[group] else { return [:] }
        guard case .object(let fields) = value, !fields.isEmpty else { throw AgentCode.invalidArguments }
        var values: [String: Float] = [:]
        for key in fields.keys.sorted() {
            guard let limit = limits[key] else { throw AgentCode.invalidArguments }
            let number: Double
            switch fields[key] {
            case .integer(let value): number = Double(value)
            case .number(let value): number = value
            default: throw AgentCode.invalidArguments
            }
            guard (-Double(limit)...Double(limit)).contains(number) else {
                throw RangeViolation(field: "arguments.\(group).\(key)")
            }
            values[key] = Float(number)
        }
        return values
    }

    func applying(to current: ManualAdjustments, for frame: Frame) throws -> ManualAdjustments {
        var values = current
        for control in ManualAdjustments.Control.allCases {
            if let value = light[control.rawValue] { values = try values.setting(control, to: value) }
        }
        for control in Presence.Control.allCases {
            if let value = presence[control.rawValue] {
                values = values.settingPresence(try values.presence.setting(control, to: value))
            }
        }
        if let geometry { values = values.settingGeometry(try geometry.applying(to: current.geometry, for: frame)) }
        return values
    }

    var actionName: String {
        if geometry != nil {
            return light.isEmpty && presence.isEmpty ? "Agent: Geometry on 1 Frame" : "Agent: Adjustments on 1 Frame"
        }
        let lightControl = ManualAdjustments.Control.allCases.first { light[$0.rawValue] != nil }
        let presenceControl = Presence.Control.allCases.first { presence[$0.rawValue] != nil }
        let group: String
        switch (light.count, presence.count) {
        case (1, 0): group = lightControl?.title ?? "Light"
        case (0, 1): group = presenceControl?.title ?? "Presence"
        case (_, 0): group = "Light"
        case (0, _): group = "Presence"
        default: group = "Light and Presence"
        }
        return "Agent: \(group) on 1 Frame"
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
        if geometry != nil { fields["geometry"] = AgentGeometryCodec.encode(values.geometry) }
        return AgentToolResult(fields: fields)
    }
}

private struct BatchFrameAdjustment {
    let references: [AgentFrameReference]
    private let light: AgentObject
    private let presence: AgentObject
    private let lightOffset: AgentObject
    private let presenceOffset: AgentObject
    private let curves: [ToneCurves.Channel: CurvePatch]
    private let lens: LensPatch
    private let geometry: AgentGeometryPatch?
    private let own: AgentObject

    init(_ arguments: AgentObject) throws {
        guard arguments["reference"] == nil, case .array(let targets) = arguments["references"] else {
            throw AgentCode.invalidArguments
        }
        references = try targets.map { try AgentFrameReference($0) }
        light = arguments["light"]?.editObject ?? [:]
        presence = arguments["presence"]?.editObject ?? [:]
        lightOffset = arguments["light_offset"]?.editObject ?? [:]
        presenceOffset = arguments["presence_offset"]?.editObject ?? [:]
        let curveValues = arguments["curves"]?.editObject ?? [:]
        curves = try Dictionary(uniqueKeysWithValues: ToneCurves.Channel.allCases.compactMap { channel in
            guard let patch = curveValues[channel.rawValue]?.editObject else { return nil }
            return (channel, try CurvePatch(patch, path: "arguments.curves.\(channel.rawValue).points"))
        })
        lens = try LensPatch(arguments["lens"]?.editObject ?? [:])
        geometry = try (arguments["geometry"]?.editObject).map(AgentGeometryPatch.init)
        own = arguments["look"]?.editObject ?? [:]
        guard Set(light.keys).isDisjoint(with: lightOffset.keys), Set(presence.keys).isDisjoint(with: presenceOffset.keys) else {
            throw AgentCode.invalidArguments
        }
    }

    var editsAdjustments: Bool {
        !light.isEmpty || !lightOffset.isEmpty || !presence.isEmpty || !presenceOffset.isEmpty
            || !curves.isEmpty || !lens.isEmpty || geometry != nil
    }

    var changesAutomaticControls: Bool {
        own["stock"] != nil || own["rated_at"] != nil || own["lab_balance"] != nil
            || own["monochrome_filter"] != nil || own["paper_grade"] != nil
    }

    func actionName(_ count: Int) -> String {
        let lightKeys = Set(light.keys).union(lightOffset.keys)
        let presenceKeys = Set(presence.keys).union(presenceOffset.keys)
        var groups: [String] = []
        if !lightKeys.isEmpty {
            let single = ManualAdjustments.Control.allCases.first { lightKeys.contains($0.rawValue) }
            groups.append(lightKeys.count == 1 ? single?.title ?? "Light" : "Light")
        }
        if !presenceKeys.isEmpty {
            let single = Presence.Control.allCases.first { presenceKeys.contains($0.rawValue) }
            groups.append(presenceKeys.count == 1 ? single?.title ?? "Presence" : "Presence")
        }
        if !curves.isEmpty { groups.append("Curve") }
        if !lens.isEmpty { groups.append("Lens") }
        if geometry != nil { groups.append("Geometry") }
        if !own.isEmpty { groups.append("Look") }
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
        if (result.monochromeFilter != nil && own["monochrome_filter"] != nil)
            || (result.paperGrade != nil && own["paper_grade"] != nil) {
            guard model.installedStocks[safe: have]?.monochrome != nil else { throw AgentCode.invalidArguments }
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
            let minimum = ((Double(range.lowerBound) - now) * 1e6).rounded() / 1e6
            let maximum = ((Double(range.upperBound) - now) * 1e6).rounded() / 1e6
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
