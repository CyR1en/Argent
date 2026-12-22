import ArgentAgent
import ArgentCore
import ArgentRoll

/// The Light, Presence, Balance and Geometry an agent sets outright on one frame, in an edit or in a picture of one.
struct AgentFrameValues: Sendable {
    struct RangeViolation: Error {
        let field: String
    }

    let light: [String: Float]
    let presence: [String: Float]
    let balance: [String: Float]
    let geometry: AgentGeometryPatch?

    var isEmpty: Bool { light.isEmpty && presence.isEmpty && balance.isEmpty && geometry == nil }

    init(exposure: Float) {
        light = [ManualAdjustments.Control.exposure.rawValue: exposure]
        presence = [:]
        balance = [:]
        geometry = nil
    }

    init(_ arguments: AgentObject, stage: AgentStage) throws {
        light = try Self.values(in: arguments, group: "light", limits: AgentCatalogue.lightLimits)
        presence = try Self.values(in: arguments, group: "presence", limits: AgentCatalogue.presenceLimits)
        guard stage >= .two || (arguments["balance"] == nil && arguments["geometry"] == nil) else { throw AgentCode.invalidArguments }
        balance = try Self.values(in: arguments, group: "balance", limits: AgentCatalogue.balanceLimits)
        geometry = try arguments["geometry"].map { value in
            guard case .object(let fields) = value else { throw AgentCode.invalidArguments }
            return try AgentGeometryPatch(fields)
        }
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
        for control in PrintBalance.Control.allCases {
            if let value = balance[control.rawValue] {
                values = values.settingBalance(try values.balance.setting(control, to: value))
            }
        }
        if let geometry { values = values.settingGeometry(try geometry.applying(to: current.geometry, for: frame)) }
        return values
    }

    /// What an edit of these Balance controls is called: the slider for one, the group for both.
    static func balanceTitle(_ keys: some Collection<String>) -> String {
        keys.count == 1 ? keys.first.flatMap(PrintBalance.Control.init(rawValue:))?.title ?? "Balance" : "Balance"
    }

    func checkBalance(on stock: Stock?) throws {
        if !balance.isEmpty { try Self.checkBalance(on: stock) }
    }

    /// The inspector offers no Warmth or Magenta on a black-and-white stock, where they do nothing.
    static func checkBalance(on stock: Stock?, field: String = "balance") throws {
        guard stock?.monochrome != nil else { return }
        throw AgentFrameEditRefusal(.balanceOnMonochrome, field: "arguments.\(field)")
    }
}
