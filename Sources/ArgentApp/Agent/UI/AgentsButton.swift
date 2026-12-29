import ArgentAgent
import SwiftUI

struct AgentTitleButton: View {
    let compact: Bool
    /// Only measured. Another copy is the one shown, and answers the menu's command.
    var isTried = false

    @Environment(AgentState.self) private var state: AgentState?
    @Environment(RollModel.self) private var model
    @State private var isShown = false

    static func isVisible(in state: AgentState?) -> Bool {
        state?.allowedConnections.isEmpty == false
    }

    var body: some View {
        if let state {
            let connections = state.allowedConnections
            let status = if let host = connections.first, connections.count == 1 {
                "\(host.displayName) · \(host.activity)"
            } else {
                "\(connections.count) agents connected"
            }

            Button { isShown.toggle() } label: {
                HStack(spacing: Graphite.Metric.s) {
                    Pill(text: "Agents")
                    if !compact {
                        Text(verbatim: status)
                            .font(Graphite.Typeface.small)
                            .lineLimit(1)
                            .frame(maxWidth: 256)
                    }
                }
            }
            .buttonStyle(.graphite(.secondary))
            .help("Agent activity")
            .accessibilityLabel("Agent activity")
            .accessibilityValue(status)
            .disabled(model.isSheetShown)
            .background { if !isTried { Color.clear.focusedSceneValue(\.agentActivityShown, $isShown) } }
            .popover(isPresented: $isShown, arrowEdge: .bottom) {
                AgentsPopover { isShown = false }
                    .environment(state)
                    .environment(model)
            }
            .onChange(of: model.isSheetShown) { _, shown in
                if shown { isShown = false }
            }
            .focusEffectDisabled()
        }
    }
}

extension FocusedValues {
    @Entry var agentActivityShown: Binding<Bool>?
}

struct AgentMenuCommands: Commands {
    let model: RollModel
    let state: AgentState

    @FocusedBinding(\.agentActivityShown) private var isActivityShown

    var body: some Commands {
        CommandGroup(after: .appSettings) {
            Button("Agent Activity…") { isActivityShown = true }
                .disabled(isActivityShown == nil || !AgentTitleButton.isVisible(in: state) || model.isSheetShown)
        }
    }
}

extension AgentState {
    var orderedConnections: [AgentConnection] {
        connections.values.sorted { $0.number < $1.number }
    }

    var allowedConnections: [AgentConnection] {
        guard isEnabled, let openingID else { return [] }
        return orderedConnections.filter {
            if case .allowed(let grant) = $0.grant { return grant.openingID == openingID }
            return false
        }
    }
}

extension AgentConnection {
    var displayName: String { "\(hostName) · #\(number)" }
    var attribution: String { "Name supplied by the host · Connection \(number)" }

    var activity: String {
        switch lastAction {
        case "view_frame", "get_frame": "Viewed a frame"
        case "view_roll", "list_frames": "Looked at the roll"
        case "compare_frames": "Compared frames"
        case "review_frames": "Reviewed frames"
        case "adjust_frames": "Adjusted frames"
        case "set_roll_look": "Set the roll look"
        case "paste_adjustments": "Pasted adjustments"
        case "reset_frames": "Reset edits"
        case "set_flags": "Set flags"
        case "undo": "Undid an edit"
        case "list_stocks": "Listed stocks"
        case "list_presets": "Listed presets"
        case "add_mask": "Added a mask"
        case "update_mask": "Updated a mask"
        case "delete_mask": "Removed a mask"
        case "develop": "Asked to develop"
        case "develop_status": "Checked develop status"
        default: "Connected"
        }
    }
}
