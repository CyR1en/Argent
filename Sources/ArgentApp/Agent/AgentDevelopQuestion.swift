import AppKit
import ArgentAgent
import ArgentCore
import ArgentRoll
import SwiftUI

enum AgentDevelopPreparation: Error { case expired }

@MainActor
struct AgentDevelopSnapshot {
    private struct Inputs: Equatable {
        let source: SourceStamp?
        let edit: ManualEdit?
        let own: FrameControls?
        let controls: RollControls
        let stockID: String?
        let stockDigest: String?

        @MainActor init(_ frame: Frame, in model: RollModel) {
            source = model.sourceStamp(for: frame)
            edit = model.manualEdits[frame.url]
            own = model.overrides[frame.url]
            controls = model.controls(for: frame)
            stockID = model.stock(for: frame)?.id
            stockDigest = model.stockDigests[safe: model.stockIndex(for: frame)]
        }
    }

    let frames: [Frame]
    private let opening: UUID
    private let inputs: [Inputs]

    init(model: RollModel, frames: [Frame]) throws(AgentCode) {
        self.frames = frames
        opening = model.manualGeneration
        inputs = frames.map { Inputs($0, in: model) }
        guard inputs.allSatisfy({ $0.source != nil }) else { throw .sourceUnavailable }
    }

    func isOpen(in model: RollModel) -> Bool {
        model.roll != nil && model.manualGeneration == opening && !model.isScanning && !model.isQuitting && model.frameMove == nil
    }

    func matches(_ model: RollModel) -> Bool {
        isOpen(in: model) && model.framesToDevelop(frames.map(\.url)) == frames
            && zip(frames, inputs).allSatisfy { frame, expected in
                Inputs(frame, in: model) == expected && SourceStamp.of(frame.url) == expected.source
            }
    }
}

@MainActor
struct AgentDevelopResume {
    let opening: UUID
    weak var state: AgentState?
    let draft: QuickDevelop
    let replacementVersions: [URL: SourceStamp]

    func remainingFrames(in model: RollModel) -> [Frame] {
        guard model.manualGeneration == opening, state != nil else { return [] }
        return model.framesToDevelop(draft.frames).filter { model.sourceStamp(for: $0) != nil }
    }

    func start(in model: RollModel) {
        guard let state else { return }
        let frames = remainingFrames(in: model)
        guard !frames.isEmpty, let snapshot = try? AgentDevelopSnapshot(model: model, frames: frames) else { return }
        let question = AgentDevelopQuestion(jobID: UUID(), model: model, state: state, snapshot: snapshot,
                                            requester: "", checkAccess: {}, resuming: draft)
        question.enqueue()
        question.approve(reviewing: replacementVersions)
    }
}

struct ApprovedAgentDevelop {
    let question: AgentDevelopQuestion
    let resume: AgentDevelopResume
}

@MainActor @Observable
final class AgentDevelopQuestion {
    struct ReplacementReview {
        let files: [URL: SourceStamp]
        var changed = false

        var names: [String] { files.keys.map(\.lastPathComponent).sorted() }
    }

    let id: UUID
    let snapshot: AgentDevelopSnapshot
    let requester: String
    let isResume: Bool
    /// What the agent suggested, for the person to compare with what the question now holds.
    let suggestion: String?
    private weak var model: RollModel?
    private weak var state: AgentState?
    private let expiresAt: ContinuousClock.Instant
    private let checkAccess: @MainActor () throws(AgentCode) -> Void
    @ObservationIgnored private var timeout: Task<Void, Never>?
    private(set) var draft: QuickDevelop
    private(set) var presentationAvailable = false
    private(set) var replacementReview: ReplacementReview?

    var job: AgentDevelopJob? { state?.jobs[id] }
    var isAsked: Bool {
        guard model?.agentDevelopQuestion === self else { return false }
        return isResume ? state?.questions.contains(where: { $0.id == id }) == true : job?.phase == .asked
    }
    var isPresented: Bool { presentationAvailable && isAsked && state?.questions.first?.id == id }
    var title: String { isResume ? "Resume develop" : "\(requester) asks to develop" }

    init(jobID: UUID, model: RollModel, state: AgentState, snapshot: AgentDevelopSnapshot,
         requester: String, proposal: AgentDevelopProposal? = nil,
         expiresAt: ContinuousClock.Instant = .now.advanced(by: .seconds(60)),
         checkAccess: @escaping @MainActor () throws(AgentCode) -> Void, resuming: QuickDevelop? = nil) {
        let name = requester.split(whereSeparator: { $0.isNewline || $0.isWhitespace }).joined(separator: " ")
        id = jobID
        self.model = model
        self.state = state
        self.snapshot = snapshot
        self.requester = name.isEmpty ? "Unnamed host" : String(name.prefix(80))
        isResume = resuming != nil
        suggestion = proposal?.summary
        self.expiresAt = expiresAt
        self.checkAccess = checkAccess
        let own = QuickDevelop(frames: snapshot.frames.map(\.url), output: resuming?.output ?? model.output,
                               folder: resuming?.folder ?? model.developFolder)
        draft = proposal?.applied(to: own) ?? own
    }

    func enqueue() {
        guard let model, let state else { return }
        model.agentDevelopQuestion = self
        state.questions.append(.develop(job: id, content: { [weak self] in
            self.map { AnyView(AgentDevelopQuestionView(question: $0)) } ?? AnyView(EmptyView())
        }))
        watch()
    }

    private func watch() {
        expireIfNeeded()
        if !ProcessInfo.isRunningTests, !NSApp.isActive { NSApp.requestUserAttention(.informationalRequest) }
        timeout = Task { [weak self] in
            while !Task.isCancelled {
                guard (try? await Task.sleep(for: .milliseconds(100))) != nil, let self else { return }
                expireIfNeeded()
                if !isAsked { return }
            }
        }
    }

    func expireIfNeeded() {
        guard timeout != nil || isAsked, let model else { return }
        guard isAsked, state?.questions.contains(where: { $0.id == id }) == true,
              .now < expiresAt, snapshot.isOpen(in: model), (try? checkAccess()) != nil else {
            close(.expired)
            return
        }
        let available = model.canPresentAgentDevelop
        if presentationAvailable != available { presentationAvailable = available }
    }

    func updateDraft(_ value: QuickDevelop) {
        expireIfNeeded()
        guard isAsked, draft.id == value.id, draft != value else { return }
        if draft.folder.destination != value.folder.destination || draft.output != value.output {
            replacementReview = nil
        }
        draft = value
    }

    func refreshReplacementWarning() async {
        guard isAsked, replacementReview == nil, let model, let destination = draft.folder.destination else { return }
        let output = draft.output, frames = snapshot.frames, recipes = model.manualRecipes, library = model.recipeLibrary
        let existing = await Task.detached {
            RollDeveloper.existingOutputs(for: frames, recipes: recipes, in: destination, output: output, library: library)
        }.value
        guard !Task.isCancelled, isAsked, draft.folder.destination == destination, draft.output == output,
              replacementReview == nil else { return }
        replacementReview = ReplacementReview(files: existing)
    }

    func chooseFolder(_ folder: URL) {
        var updated = draft
        updated.folder.base = folder
        updateDraft(updated)
    }

    func decline() {
        expireIfNeeded()
        if isAsked { close(.declined) }
    }

    func approve(reviewing shown: [URL: SourceStamp]? = nil) {
        expireIfNeeded()
        guard isAsked, let model, let state, let destination = draft.folder.destination,
              state.questions.first?.id == id, model.canPresentAgentDevelop else { return }
        guard matchesBeforeExport(in: model) else {
            close(.expired)
            return
        }
        let existing = RollDeveloper.existingOutputs(for: snapshot.frames, recipes: model.manualRecipes,
                                                     in: destination, output: draft.output, library: model.recipeLibrary)
        let changed = existing != (shown ?? replacementReview?.files ?? [:])
        replacementReview = ReplacementReview(files: existing, changed: changed)
        guard !changed else { return }
        let resume = AgentDevelopResume(opening: model.manualGeneration, state: state, draft: draft,
                                        replacementVersions: existing)
        state.jobs[id]?.destination = destination
        close(.preparing)
        model.startDevelop(ApprovedAgentDevelop(question: self, resume: resume))
    }

    func matchesBeforeExport(in model: RollModel) -> Bool {
        canPrepare(in: model) && snapshot.matches(model)
    }

    func canPrepare(in model: RollModel) -> Bool {
        model.canPresentAgentDevelop && snapshot.isOpen(in: model)
    }

    private func close(_ phase: AgentDevelopJob.Phase) {
        timeout?.cancel()
        timeout = nil
        state?.questions.removeAll { $0.id == id }
        state?.jobs[id]?.phase = phase
        if phase != .preparing { releaseSlot() }
        if let model, !ProcessInfo.isRunningTests {
            let announcement = switch phase {
            case .preparing: "Develop approved"
            case .expired: "Develop request expired"
            default: "Develop request declined"
            }
            model.announce(announcement)
        }
    }

    func didStart() {
        state?.jobs[id]?.phase = .running
    }

    func record(_ outcome: AgentDevelopJob.Outcome) {
        guard let state, state.jobs[id]?.phase == .running else { return }
        state.jobs[id]?.completed += 1
        state.jobs[id]?.outcomes.append(outcome)
    }

    func finish(_ outcomes: [AgentDevelopJob.Outcome]) {
        state?.jobs[id]?.finish(outcomes)
        releaseSlot()
    }

    func abandon(_ phase: AgentDevelopJob.Phase) {
        let outcomes: [AgentDevelopJob.Outcome] = switch phase {
        case .stopped:
            draft.frames.map { .init(frame: $0, outcome: .stopped) }
        case .failed:
            draft.frames.map { .init(frame: $0, state: .failed, fileName: nil,
                                     reason: AgentDevelopJob.Outcome.Reason.couldNotStart.rawValue) }
        default:
            []
        }
        state?.jobs[id]?.finish(outcomes, phase: phase)
        releaseSlot()
        if phase == .expired, let model, !ProcessInfo.isRunningTests { model.announce("Develop request expired") }
    }

    private func releaseSlot() {
        if model?.agentDevelopQuestion === self { model?.agentDevelopQuestion = nil }
    }
}

extension RollModel {
    var isAgentQuestionShown: Bool {
        if case .consent = AgentService.current(for: self)?.state.questions.first { return canPresentAgentDevelop }
        return agentDevelopQuestion?.isPresented == true
    }

    var hasDevelopGesture: Bool {
        !manualGestures.isEmpty || lightAdjusting != nil || halationAdjusting != nil
            || maskEditor.press != nil || maskEditor.isAdjusting || maskEditor.isShaping
    }

    var canPresentAgentDevelop: Bool {
        guard !isLocalSheetShown, !isImporting, !isImportSourceShown, importTask == nil, frameMove == nil,
              !hasDevelopGesture else { return false }
        if case .reviewing = importSession { return false }
        if ProcessInfo.isRunningTests { return true }
        return NSApp.modalWindow == nil && !NSApp.windows.contains { window in
            window.attachedSheet != nil || (window is NSSavePanel && window.isVisible)
        }
    }
}

struct AgentDevelopQuestionView: View {
    let question: AgentDevelopQuestion
    @Environment(RollModel.self) private var model

    var body: some View {
        if question.isPresented {
            let draft = question.draft
            let check = ReplacementCheck(folder: draft.folder.destination, output: draft.output)
            let review = question.replacementReview
            ZStack {
                Color.black.opacity(0.3)
                    .accessibilityHidden(true)
                QuickDevelopSheet(asked: draft, frames: question.snapshot.frames, canDevelop: review != nil && check.folder != nil,
                                  question: question, replacementReview: review)
            }
            .onAppear { model.announce("\(question.title) \(DevelopStatusText.frames(question.snapshot.frames.count))") }
            .task(id: check) { await question.refreshReplacementWarning() }
        }
    }

    private struct ReplacementCheck: Equatable, Sendable {
        let folder: URL?
        let output: OutputSettings
    }
}
