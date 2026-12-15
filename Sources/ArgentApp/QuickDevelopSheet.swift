import AppKit
import ArgentCore
import ArgentRoll
import SwiftUI

/// The quick develop dialog, over the roll: what Develop This Frame and Develop N Frames ask before they develop, from
/// a frame's menu or the Frame menu (`RollModel.askToDevelop`; docs/M2-shell.md, section 26). The frames it is for, the
/// folder their files go to with Choose…, and Format, Quality, Color space and Grain, as the Develop page's panel has
/// them (`DevelopFolderField`, `DevelopOutputRows`). They are the dialog's own until its Develop is pressed, which makes
/// them the roll's folder and the choices kept for every roll and develops the frames (`confirmQuickDevelop`). Escape,
/// Cancel or a click beside it closes it with nothing changed.
struct QuickDevelopSheet: View {
    /// The dialog's choices, its frames as the roll has them and whether its Develop can start, given by the layer that
    /// shows it (`QuickDevelopLayer`): on its way out the card keeps the last it was given, so it fades as it stood.
    let asked: QuickDevelop
    let frames: [Frame]
    let canDevelop: Bool
    var question: AgentDevelopQuestion?
    var replacementReview: AgentDevelopQuestion.ReplacementReview?
    @Environment(RollModel.self) private var model
    /// The dialog has the keys while it is up, so none reaches the sheet or the frame under it.
    @FocusState private var focused: Bool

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
            }
            Text(verbatim: DevelopStatusText.summary(model, frames: frames))
                .font(Graphite.Typeface.body)
                .foregroundStyle(Graphite.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 6)
                .padding(.bottom, 18)
            SectionDivider()
            ViewThatFits(in: .vertical) {
                settings
                ScrollView { settings }
                    .scrollBounceBehavior(.basedOnSize)
            }
            SectionDivider()
            HStack(spacing: Graphite.Metric.s) {
                Text(question == nil ? "The Develop page keeps these settings." : "These settings apply to this develop.")
                    .font(Graphite.Typeface.small)
                    .foregroundStyle(Graphite.tertiaryText)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button(question == nil ? "Cancel" : "Not Now") {
                    if let question { question.decline() } else { model.cancelQuickDevelop(id: asked.id) }
                }
                    .buttonStyle(.graphite(.secondary))
                    .keyboardShortcut(.cancelAction)
                // A number typed in Quality is written when its field lets go of the keys, which a click on this button
                // does not make it do: the field lets go first, so the develop is made with what the dialog shows.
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
        .padding(24)
        // 440 points, narrower where the workspace is, as beside the Adjust inspector in the smallest window.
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
                    if replacementReview?.changed == true {
                        Text("The list of files to replace has changed. Review the destination and choose Develop again.")
                            .foregroundStyle(Graphite.text)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if let replacementReview, !replacementReview.files.isEmpty {
                        Text("This develop may replace existing files for these frames.")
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

    /// The dialog's choices; once it is on its way out, as it last had them.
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

    /// "Develop DSC06673" for one frame, by its name; "Develop 3 frames" for several.
    static func title(_ frames: [Frame]) -> String {
        frames.count == 1 ? "Develop \(frames[0].name)" : "Develop \(DevelopStatusText.frames(frames.count))"
    }

    static func help(_ frames: [Frame]) -> String {
        "Develop \(frames.count == 1 ? "this frame" : "these \(frames.count) frames") into the folder shown, with these settings. Return."
    }
}

/// The quick develop dialog on the workspace, over the roll and a scrim that closes it: the workspace shows it while
/// the model has one (`RollModel.quickDevelop`). It reads the dialog's choices here and hands them to the card, so a
/// choice made in it redraws the dialog and not the workspace under it.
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
    /// Returns the keys to the photograph or grid when the stock shelf or Quick Develop closes.
    func restoreWorkspaceFocus(_ focus: @escaping () -> Void) -> some View {
        background { WorkspaceFocusWatch(focus: focus) }
    }
}

/// Observe the layers here so changes inside Quick Develop or the mask models' screen do not redraw the workspace beneath them.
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
