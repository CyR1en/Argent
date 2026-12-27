import AppKit
import ArgentCore
import ArgentRoll
import SwiftUI

struct QuickDevelopSheet: View {
    let asked: QuickDevelop
    let frames: [Frame]
    let canDevelop: Bool
    var question: AgentDevelopQuestion?
    var replacementReview: AgentDevelopQuestion.ReplacementReview?
    @Environment(RollModel.self) private var model
    @FocusState private var focused: Bool

    private static let padding: CGFloat = 24

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(verbatim: question?.title ?? Self.title(frames))
                .font(Graphite.Typeface.panelTitle)
                .foregroundStyle(Graphite.text)
                .lineLimit(1)
                .truncationMode(question == nil ? .middle : .tail)
                .accessibilityAddTraits(.isHeader)
            if let question, !question.isResume {
                Text("Name supplied by the host")
                    .font(Graphite.Typeface.small)
                    .foregroundStyle(Graphite.tertiaryText)
                    .padding(.top, Graphite.Metric.xs)
            }
            Text(verbatim: DevelopStatusText.wrapping(DevelopStatusText.summary(model, frames: frames)))
                .font(Graphite.Typeface.body)
                .foregroundStyle(Graphite.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 6)
                .padding(.bottom, 18)
            SectionDivider()
            FittingScrollView(outset: Self.padding) { settings }
            SectionDivider()
            HStack(spacing: Graphite.Metric.s) {
                Text(question == nil ? "The Develop page keeps these settings." : "These settings apply to this develop.")
                    .font(Graphite.Typeface.small)
                    .foregroundStyle(Graphite.tertiaryText)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button(question == nil ? "Cancel" : "Not now") {
                    if let question { question.decline() } else { model.cancelQuickDevelop(id: asked.id) }
                }
                    .buttonStyle(.graphite(.secondary))
                    .keyboardShortcut(.cancelAction)
                // A click on this button does not take the keys from a field: it lets go first, so a number typed out of range
                // settles on the one the develop uses.
                Button(question == nil ? DevelopPrimary.develop(count: frames.count).title : "Develop") {
                    NSApp.keyWindow?.makeFirstResponder(nil)
                    if let question {
                        if let replacementReview { question.approve(reviewing: replacementReview.files) }
                    } else {
                        model.confirmQuickDevelop(id: asked.id)
                    }
                }
                    .buttonStyle(.graphite(.primary))
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canDevelop)
                    .help(Self.help(frames))
                    .accessibilityLabel(DevelopPrimary.develop(count: frames.count).accessibilityLabel)
            }
            .padding(.top, 18)
        }
        .padding(Self.padding)
        .frame(maxWidth: 440)
        .graphiteCard(cornerRadius: 18)
        .padding(.horizontal, Graphite.Metric.l)
        .focusable()
        .focused($focused)
        .focusEffectDisabled()
        .onAppear { focused = true }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Develop settings")
        .accessibilityAddTraits(.isModal)
    }

    private var settings: some View {
        VStack(alignment: .leading, spacing: 0) {
            if question != nil {
                VStack(alignment: .leading, spacing: Graphite.Metric.s) {
                    Text(verbatim: agentFrameNames)
                        .foregroundStyle(Graphite.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                    if let suggestion = question?.suggestion {
                        Text(verbatim: "Suggested settings: \(suggestion)")
                            .foregroundStyle(Graphite.text)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if replacementReview?.changed == true {
                        Text("The list of files to replace has changed. Review the destination and choose Develop again.")
                            .foregroundStyle(Graphite.text)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if let replacementReview, !replacementReview.files.isEmpty {
                        Text(frames.count == 1 ? "This develop may replace an existing file for this frame."
                             : "This develop may replace existing files for these frames.")
                            .foregroundStyle(Graphite.text)
                            .fixedSize(horizontal: false, vertical: true)
                        Text(verbatim: replacementReview.names.joined(separator: ", "))
                            .foregroundStyle(Graphite.secondaryText)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .font(Graphite.Typeface.body)
                .padding(.vertical, 16)
                SectionDivider()
            }
            DevelopFolderField(choice: folder) { folder in
                if let question {
                    question.chooseFolder(folder)
                } else if model.quickDevelop?.id == asked.id {
                    model.quickDevelop?.folder.base = folder
                }
            }
                .padding(.vertical, 16)
            SectionDivider()
            DevelopOutputRows(output: output, frame: frames.count == 1 ? frames[0] : nil,
                              ownGrain: model.quickDevelopGrain(for: frames))
                .padding(.vertical, 18)
        }
    }

    private var folder: Binding<DevelopFolder> {
        choices.folder
    }

    private var output: Binding<OutputSettings> {
        choices.output
    }

    private var agentFrameNames: String {
        let names = Dictionary(grouping: frames, by: \.name)
        return frames.map { frame in
            names[frame.name]?.count == 1 ? frame.name : "\(frame.name) (frame \(frame.id + 1))"
        }.joined(separator: ", ")
    }

    private var choices: Binding<QuickDevelop> {
        Binding(get: {
            if let question { return question.draft }
            return model.quickDevelop.flatMap { $0.id == asked.id ? $0 : nil } ?? asked
        }, set: { value in
            if let question {
                question.updateDraft(value)
            } else if model.quickDevelop?.id == asked.id {
                model.quickDevelop = value
            }
        })
    }

    static func title(_ frames: [Frame]) -> String {
        frames.count == 1 ? "Develop \(frames[0].name)" : "Develop \(DevelopStatusText.frames(frames.count))"
    }

    static func help(_ frames: [Frame]) -> String {
        "Develop \(frames.count == 1 ? "this frame" : "these \(frames.count) frames") into the folder shown, with these settings. Return."
    }
}

struct QuickDevelopLayer: View {
    @Environment(RollModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let asked = model.quickDevelop
        ZStack {
            if let asked {
                Color.black.opacity(0.3)
                    .contentShape(Rectangle())
                    .onTapGesture { model.cancelQuickDevelop(id: asked.id) }
                    .transition(.opacity)
                    .accessibilityHidden(true)
                QuickDevelopSheet(asked: asked, frames: model.quickDevelopFrames, canDevelop: model.canConfirmQuickDevelop)
                    .transition(.opacity.combined(with: .scale(scale: 0.98)))
            }
        }
        .animation(reduceMotion ? nil : Graphite.Motion.panel, value: asked != nil)
    }
}

extension View {
    func restoreWorkspaceFocus(_ focus: @escaping () -> Void) -> some View {
        background { WorkspaceFocusWatch(focus: focus) }
    }
}

private struct WorkspaceFocusWatch: View {
    @Environment(RollModel.self) private var model
    let focus: () -> Void

    var body: some View {
        let dialogShown = model.isSheetShown
        Color.clear
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .onChange(of: dialogShown) { if !dialogShown { focus() } }
            .onChange(of: model.isStockShelfVisible) { _, shown in
                if !shown, !dialogShown, model.workspacePage == .roll { focus() }
            }
    }
}
