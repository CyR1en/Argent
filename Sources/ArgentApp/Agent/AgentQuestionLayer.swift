import SwiftUI

struct AgentQuestionLayer: View {
    @Environment(AgentState.self) private var state: AgentState?

    var body: some View {
        if case .develop(_, let content) = state?.questions.first {
            content()
        }
    }
}

struct AgentTitleButton: View {
    let compact: Bool

    static func isVisible(in state: AgentState?) -> Bool { false }

    var body: some View { EmptyView() }
}

struct AgentMenuCommands: Commands {
    let model: RollModel
    let state: AgentState

    var body: some Commands { CommandGroup(after: .appSettings) {} }
}
