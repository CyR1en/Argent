import AppKit
import SwiftUI

struct AgentConsentRequest: Equatable {
    let connection: UUID
    let opening: UUID

    @MainActor static func next(in state: AgentState?, canPresent: Bool) -> Self? {
        guard canPresent, let state, state.isEnabled,
              case .consent(let connection, let opening) = state.questions.first,
              state.openingID == opening, state.connections[connection]?.grant == .waiting(opening: opening)
        else { return nil }
        return Self(connection: connection, opening: opening)
    }
}

enum AgentConsentAnswer {
    case allow(changeEdits: Bool, seePreviews: Bool)
    case decline
}

struct AgentConsentQuestion: View {
    let host: AgentConnection
    let rollName: String
    let answer: (AgentConsentAnswer) -> Void

    @State private var changeEdits = false
    @State private var seePreviews = false
    @FocusState private var focused: Bool

    var body: some View {
        ZStack {
            Color.black.opacity(0.3)
                .contentShape(Rectangle())
                .onTapGesture {}
                .accessibilityHidden(true)
            card
                .padding(Graphite.Metric.l)
        }
    }

    private var card: some View {
        VStack(alignment: .leading, spacing: Graphite.Metric.l) {
            VStack(alignment: .leading, spacing: Graphite.Metric.xs) {
                Text(verbatim: host.hostName)
                    .font(Graphite.Typeface.panelTitle)
                    .lineLimit(1)
                    .help(host.hostName)
                Text(verbatim: host.attribution)
                    .font(Graphite.Typeface.small)
                    .foregroundStyle(Graphite.secondaryText)
                Text("Asks to work on \(rollName)")
                    .font(Graphite.Typeface.body)
                    .lineLimit(2)
                    .help(rollName)
            }
            .accessibilityAddTraits(.isHeader)
            Text("Allow shares details and measurements from this roll. Choose whether the host can also change edits or see pictures.")
                .font(Graphite.Typeface.body)
                .foregroundStyle(Graphite.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
            SectionDivider()
            VStack(alignment: .leading, spacing: Graphite.Metric.s) {
                Toggle("Change edits", isOn: $changeEdits)
                    .help("Allow edits to this roll and requests to develop")
                Toggle("See previews", isOn: $seePreviews)
                    .help("Allow the host to receive the preview pictures it asks for")
            }
            .toggleStyle(.checkbox)
            SectionDivider()
            HStack(spacing: Graphite.Metric.s) {
                Spacer()
                Button("Not Now") { answer(.decline) }
                    .buttonStyle(.graphite(.secondary))
                    .keyboardShortcut(.cancelAction)
                Button("Allow") { answer(.allow(changeEdits: changeEdits, seePreviews: seePreviews)) }
                    .buttonStyle(.graphite(.primary))
            }
        }
        .padding(24)
        .frame(maxWidth: 424)
        .graphiteCard(cornerRadius: 18)
        .focusable()
        .focused($focused)
        .focusEffectDisabled()
        .onAppear { focused = true }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Agent connection request")
        .accessibilityAddTraits(.isModal)
    }
}
