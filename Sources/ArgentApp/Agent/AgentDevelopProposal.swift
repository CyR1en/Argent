import ArgentAgent
import ArgentCore
import ArgentRoll
import Foundation

/// The settings an agent suggests for a develop. They fill in Argent's question, where the person can change them.
struct AgentDevelopProposal: Equatable, Sendable {
    private var format: OutputSettings.Format?
    private var quality: Int?
    private var size: OutputSettings.Size?
    private var space: OutputSpace?
    private var subfolder: String?

    init(_ fields: AgentObject) throws {
        guard !fields.isEmpty else { throw Self.refusal(.invalidArguments, "output") }
        for (name, value) in fields.sorted(by: { $0.key < $1.key }) {
            let field = "output.\(name)"
            switch (name, value) {
            case ("format", .string(let raw)): format = OutputSettings.Format(rawValue: raw)
            case ("color_space", .string(let raw)): space = OutputSpace(rawValue: raw)
            case ("long_edge_px", .null): size = .full
            case ("long_edge_px", _):
                size = try OutputSettings.Size.LongEdge(Self.whole(value, field)).map(OutputSettings.Size.custom)
                if size == nil { throw Self.refusal(.outOfRange, field) }
            case ("quality", _):
                let number = try Self.whole(value, field)
                guard OutputSettings.qualityRange.contains(number) else { throw Self.refusal(.outOfRange, field) }
                quality = number
            case ("subfolder", .string(let raw)):
                guard Self.isPlainFolderName(raw) else { throw AgentFrameEditRefusal(.subfolderName, field: field) }
                subfolder = raw
            default: throw Self.refusal(.invalidArguments, field)
            }
            if name == "format" && format == nil || name == "color_space" && space == nil {
                throw Self.refusal(.invalidArguments, field)
            }
        }
        if quality != nil, format?.hasQuality == false { throw AgentFrameEditRefusal(.formatHasNoQuality, field: "output.quality") }
    }

    func applied(to draft: QuickDevelop) -> QuickDevelop {
        var draft = draft
        if let format { draft.output.format = format }
        if let quality { draft.output.quality = quality }
        if let size { draft.output.size = size }
        if let space { draft.output.space = space }
        if let subfolder {
            draft.folder.usesSubfolder = true
            draft.folder.subfolderName = subfolder
        }
        return draft
    }

    /// What the question says the agent suggested, whatever the person has since made of it.
    var summary: String {
        [format?.title, quality.map { "Quality \($0)" }, size?.title, space?.title, subfolder.map { "Subfolder “\($0)”" }]
            .compactMap(\.self).joined(separator: " · ")
    }

    /// One visible folder name that reads as it is stored: no path, hidden folder or character that changes how the rest is shown.
    private static func isPlainFolderName(_ name: String) -> Bool {
        name == name.trimmingCharacters(in: .whitespacesAndNewlines) && !name.isEmpty && !name.hasPrefix(".")
            && name.utf8.count <= 255 && !name.contains { "/:\\".contains($0) }
            && AgentResultBuilder.singleLine(name, maximum: AgentCatalogue.resultLabelMaximum) == name
    }

    private static func whole(_ value: AgentValue, _ field: String) throws -> Int {
        switch value {
        case .integer(let number): if let whole = Int(exactly: number) { return whole }
        case .number(let number): if let whole = Int(exactly: number) { return whole }
        default: break
        }
        throw refusal(.invalidArguments, field)
    }

    private static func refusal(_ code: AgentCode, _ field: String) -> AgentFrameEditRefusal {
        AgentFrameEditRefusal(code: code, fields: ["field": .string(field)])
    }
}
