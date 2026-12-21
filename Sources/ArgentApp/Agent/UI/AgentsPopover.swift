import ArgentAgent
import ArgentRoll
import SwiftUI

struct AgentsPopover: View {
    let dismiss: () -> Void
    @Environment(AgentState.self) private var state
    @Environment(RollModel.self) private var model

    var body: some View {
        let undoableIDs = AgentUndoHistory.undoableAgentEditIDs(in: model, state: state)
        VStack(alignment: .leading, spacing: Graphite.Metric.m) {
            Text("Agent activity")
                .font(Graphite.Typeface.sectionTitle)
                .accessibilityAddTraits(.isHeader)
            SectionDivider()
            ScrollView {
                connections(undoableIDs: undoableIDs)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 344)
            .fixedSize(horizontal: false, vertical: true)
            if AgentCatalogue.activeStage >= .two {
                Button("Undo Agent Edits") {
                    do {
                        try AgentUndoHistory.undoAgentEdits(in: model, state: state)
                        dismiss()
                        model.announce("Undid agent edits")
                    } catch {
                        model.announce("Agent edits can’t be undone now")
                    }
                }
                .buttonStyle(.graphite(.secondary, size: .small))
                .help("Undo the agent’s recent edits on this roll")
                .disabled(undoableIDs.isEmpty)
            }
        }
        .padding(Graphite.Metric.l)
        .frame(width: 360)
        .foregroundStyle(Graphite.text)
        .focusEffectDisabled()
    }

    private func connections(undoableIDs: Set<UUID>) -> some View {
        VStack(alignment: .leading, spacing: Graphite.Metric.m) {
            ForEach(state.allowedConnections) { host in
                HStack(alignment: .center, spacing: Graphite.Metric.s) {
                    VStack(alignment: .leading, spacing: Graphite.Metric.xs) {
                        Text(verbatim: host.hostName)
                            .font(Graphite.Typeface.row)
                            .lineLimit(1)
                            .help(host.hostName)
                        Text(verbatim: host.attribution)
                            .font(Graphite.Typeface.small)
                            .foregroundStyle(Graphite.secondaryText)
                        Text(verbatim: host.activity)
                            .font(Graphite.Typeface.small)
                            .foregroundStyle(Graphite.secondaryText)
                    }
                    Spacer(minLength: 0)
                    Button("Disconnect") {
                        AgentService.current(for: model)?.disconnect(host.id)
                        model.announce("Disconnected \(host.displayName)")
                    }
                    .buttonStyle(.graphite(.secondary, size: .small))
                    .help("End the connection to \(host.displayName)")
                    .accessibilityLabel("Disconnect \(host.displayName)")
                }
                changes(for: host, undoableIDs: undoableIDs)
                SectionDivider()
            }
        }
    }

    @ViewBuilder private func changes(for host: AgentConnection, undoableIDs: Set<UUID>) -> some View {
        let steps = state.changes.reversed().filter { $0.connectionID == host.id && $0.openingID == state.openingID }
        if steps.isEmpty {
            Text("No edits recorded")
                .font(Graphite.Typeface.small)
                .foregroundStyle(Graphite.secondaryText)
        } else {
            let frames = Dictionary(uniqueKeysWithValues: (model.roll?.frames ?? []).map { ($0.url, $0) })
            let marksUndoScope = AgentCatalogue.activeStage >= .two
            VStack(alignment: .leading, spacing: Graphite.Metric.s) {
                ForEach(steps) { step in
                    let inUndoRun = !marksUndoScope || undoableIDs.contains(step.id)
                    HStack(spacing: Graphite.Metric.xs) {
                        Text(verbatim: step.title)
                            .font(Graphite.Typeface.label)
                            .foregroundStyle(inUndoRun ? Graphite.text : Graphite.secondaryText)
                            .accessibilityAddTraits(.isHeader)
                        if !inUndoRun {
                            Spacer(minLength: 0)
                            Text("Earlier")
                                .font(Graphite.Typeface.small)
                                .foregroundStyle(Graphite.secondaryText)
                        }
                    }
                    if step.frames.isEmpty {
                        Text("Roll settings")
                            .font(Graphite.Typeface.small)
                            .foregroundStyle(Graphite.secondaryText)
                    }
                    ForEach(step.frames, id: \.self) { url in
                        frameRow(url: url, frame: frames[url], opening: step.openingID)
                    }
                }
            }
        }
    }

    private func frameRow(url: URL, frame: Frame?, opening: UUID) -> some View {
        let name = frame?.name ?? url.deletingPathExtension().lastPathComponent
        return HStack(spacing: Graphite.Metric.s) {
            Text(verbatim: name)
                .font(Graphite.Typeface.small)
                .lineLimit(1)
                .truncationMode(.middle)
                .help(name)
            Spacer(minLength: 0)
            if let frame {
                Button("Show Frame") { show(frame, opening: opening) }
                    .buttonStyle(.graphite(.quiet, size: .small))
                    .accessibilityLabel("Show frame \(name)")
                    .disabled(!Self.canShowFrame(in: model))
            }
        }
    }

    static func canShowFrame(in model: RollModel) -> Bool {
        !model.isSheetShown && model.frameMove == nil
            && (model.importSession == .idle || model.importSession.isCopying)
    }

    private func show(_ frame: Frame, opening: UUID) {
        guard Self.canShowFrame(in: model), let service = AgentService.current(for: model) else { return }
        service.refreshOpening()
        guard state.openingID == opening else { return }
        dismiss()
        if !model.isShown(frame) { model.flagFilter = .all }
        model.select(frame)
        model.showFrame()
    }
}
