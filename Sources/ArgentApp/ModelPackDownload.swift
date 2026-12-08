import ArgentCore
import ArgentRoll
import Foundation
import SwiftUI

/// Where a pack's download is.
enum ModelPackPhase: Equatable {
    case idle
    case running(MaskModelPack.Step)
    case failed(String)
    case done
}

/// What a pack's screen was opened for.
enum ModelPackPresentation: Equatable {
    /// Opened to review licences and download the pack (from what needs it, or Settings › Download…).
    case download
    /// Opened read-only to read the licences (from Settings › Licences… when already installed or unavailable).
    case licencesOnly
}

/// Stable notice kind for animating the Rolls page foot notice without re-animating on download progress ticks.
enum ModelPackNoticeKind: Equatable { case none, running, done, failed }

/// What a pack's licence and download screen says: whose models they are, what each is for and under which terms.
struct ModelPackWords: Sendable {
    struct Model: Identifiable, Sendable {
        var id: String { name }
        var name: String
        var role: String
        var terms: String
    }

    var title: String
    var intro: String
    var models: [Model]
    /// The download's condition as a whole, said under the models.
    var condition: String
    /// Said once the pack is installed.
    var installed: String
    /// Agree and Download's help tag.
    var agreeHelp: String
    /// The licence texts the app carries, in reading order (`scripts/build-app.sh` copies them and the list that orders them).
    var texts: @Sendable () -> [(name: String, text: String)]
}

/// A pack's download: shown from what needs its models while they are not here, it says what they are and under which terms, and
/// downloads them only when the user agrees. The models are not Argent's and not under its licence: the screen is where their
/// terms are shown, as the licences ask and the owner chose. One for the mask models (`MaskModelsDownload`, with `MaskModelPack`)
/// and one for Remove's model (`RemoveModelDownload`, with `RemoveModelPack`); the screen itself is `ModelPackSheet`.
@MainActor @Observable
final class ModelPackDownload<Pack: ModelPack> {
    typealias Phase = ModelPackPhase
    typealias Presentation = ModelPackPresentation
    typealias NoticeKind = ModelPackNoticeKind

    private(set) var isShown = false
    private(set) var phase: Phase = .idle
    private(set) var presentation: Presentation = .download
    /// Whether the licence texts are open in place of the summary.
    var showsTexts = false
    /// Whether the user dismissed the quiet background download notice on the Rolls page for this run.
    var isNoticeDismissed = false
    /// Whether an unseen failure or completion should draw attention on Settings' rail item until seen.
    private(set) var hasUnseenFailure = false
    let pack: Pack
    /// Where it installs; a test gives its own.
    @ObservationIgnored var folder: () -> URL = { Pack.installedFolder }
    /// Awaited before a download creates its staging folder, so the launch sweep never deletes it.
    @ObservationIgnored var beforeStart: @MainActor () async -> Void = {}
    /// Refreshes model availability after successful placement, including placement that finishes after Stop.
    @ObservationIgnored var onInstalled: () -> Void = {}
    /// Performs the install; tests replace this to drive state without network or disk I/O.
    @ObservationIgnored var installer: @Sendable (Pack, URL, @escaping @Sendable (MaskModelPack.Step) -> Void) async throws -> Void = { pack, folder, step in
        try await pack.install(into: folder, step: step)
    }
    @ObservationIgnored private var task: Task<Void, Never>?
    /// The newest install's task, kept after Stop until it has returned: a new install waits for it, so two never share the
    /// Models folder (each sweeps the other's staging folder), and Quit waits for it to clean up.
    @ObservationIgnored private var draining: Task<Void, Never>?
    @ObservationIgnored private(set) var generation: UInt64 = 0

    init(pack: Pack = .current) {
        self.pack = pack
    }

    var isRunning: Bool { if case .running = phase { true } else { false } }

    var noticeKind: NoticeKind {
        guard !isNoticeDismissed else { return .none }
        switch phase {
        case .idle: return .none
        case .running: return .running
        case .done: return .done
        case .failed: return .failed
        }
    }

    /// Fraction 0...1 while running, for the Settings rail progress ring; `nil` when idle, done or failed.
    var railFraction: Double? {
        guard case .running(let step) = phase else { return nil }
        switch step {
        case .downloading(let fraction): return min(max(fraction, 0), 1) * 0.92
        case .checking: return 0.95
        case .unpacking: return 0.98
        case .done: return 1
        }
    }

    /// Live status line for the Settings rail hover pill while running, using the phase label and
    /// actual download percentage rather than the scaled overall ring fraction.
    var railStatus: String? {
        guard case .running(let step) = phase else { return nil }
        switch step {
        case .downloading(let fraction):
            let clamped = min(max(fraction, 0), 1)
            return "Downloading · \(Int((clamped * 100).rounded()))%"
        case .checking:
            return "Checking the download…"
        case .unpacking, .done:
            return "Installing…"
        }
    }

    func show() {
        presentation = .download
        showsTexts = false
        hasUnseenFailure = false
        isShown = true
    }

    /// Opens the sheet directly on the full licence texts in read-only mode (e.g. from Settings › Licences…).
    func showLicences() {
        presentation = .licencesOnly
        showsTexts = true
        hasUnseenFailure = false
        isShown = true
    }

    /// Marks any background failure or completion notice as seen once the user opens Settings.
    func markStatusSeen() {
        hasUnseenFailure = false
        if !isRunning, phase != .idle { isNoticeDismissed = true }
    }

    /// Clears a finished or failed state from Settings without needing the modal sheet open.
    func clearOutcome() {
        guard !isRunning else { return }
        phase = .idle
        hasUnseenFailure = false
        isNoticeDismissed = true
    }

    /// Resets transient phase after installed models were removed in Settings.
    func resetAfterRemoval() {
        guard !isRunning else { return }
        phase = .idle
        hasUnseenFailure = false
        isNoticeDismissed = true
    }

    /// Closes the screen; a download under way goes on, and an already-seen finished or failed state resets to idle.
    func close() {
        let wasShown = isShown
        isShown = false
        if wasShown, !isRunning {
            phase = .idle
            hasUnseenFailure = false
        }
    }

    func start() {
        guard !isRunning else { return }
        generation &+= 1
        let run = generation
        isNoticeDismissed = false
        hasUnseenFailure = false
        phase = .running(.downloading(0))
        let pack = pack, folder = folder(), installer = installer, beforeStart = beforeStart, previous = draining
        // The download holds the object while it runs: it is the app model's, which outlives it.
        let started = Task {
            await previous?.value
            await beforeStart()
            guard !Task.isCancelled, run == generation else { return }
            do {
                try await installer(pack, folder) { step in
                    Task { @MainActor in self.advance(to: step, run: run) }
                }
                finish(.done, run: run)
                onInstalled()
            } catch is CancellationError {
                finish(.idle, run: run)
            } catch {
                finish(.failed(String(describing: error)), run: run)
            }
        }
        task = started
        draining = started
    }

    func cancel() {
        guard isRunning else { return }
        generation &+= 1
        let running = task
        task = nil
        phase = .idle
        hasUnseenFailure = false
        isNoticeDismissed = true
        running?.cancel()
    }

    /// Cancels the download on quit, a running one or one already stopped and still cleaning up, and waits at most `limit`
    /// for its staging folder to go; what is left then the next launch sweeps.
    func cancelForQuit(limit: Duration = .seconds(1)) async {
        guard let running = draining else { return }
        cancel()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let once = ResumeOnce(continuation)
            Task { await running.value; once.resume() }
            Task { try? await Task.sleep(for: limit); once.resume() }
        }
    }

    /// A step for `run`, kept only when it belongs to the active run, moves forward monotonically, and changes what the screen shows.
    func advance(to step: MaskModelPack.Step, run: UInt64) {
        guard run == generation, case .running(let now) = phase else { return }
        let next: MaskModelPack.Step
        switch step {
        case .downloading(let fraction):
            guard fraction.isFinite else { return }
            next = .downloading(min(max(fraction, 0), 1))
        case .checking, .unpacking, .done:
            next = step
        }
        let nowRank = Self.rank(of: now), nextRank = Self.rank(of: next)
        guard nextRank >= nowRank else { return }
        if nextRank == nowRank {
            guard case .downloading(let old) = now, case .downloading(let new) = next,
                  new > old, new - old >= 0.005 || new >= 1 else { return }
        }
        phase = .running(next)
    }

    private static func rank(of step: MaskModelPack.Step) -> Int {
        switch step {
        case .downloading: 0
        case .checking: 1
        case .unpacking: 2
        case .done: 3
        }
    }

    private func finish(_ next: Phase, run: UInt64) {
        guard run == generation else { return }
        task = nil
        phase = next
        if case .failed = next, !isShown {
            hasUnseenFailure = true
            isNoticeDismissed = false
        }
        if next == .done { hasUnseenFailure = false }
    }

    // MARK: Words

    var sizeWords: String {
        Self.formatBytes(pack.bytes)
    }

    var installedSizeWords: String {
        Self.formatBytes(pack.installedBytes)
    }

    static func formatBytes(_ bytes: Int64) -> String {
        let f = ByteCountFormatter()
        f.countStyle = .file
        return f.string(fromByteCount: bytes)
    }
}

/// Resumes a continuation once, whichever of its callers comes first.
final class ResumeOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Never>?

    init(_ continuation: CheckedContinuation<Void, Never>) { self.continuation = continuation }

    func resume() {
        let waiting: CheckedContinuation<Void, Never>? = lock.withLock {
            defer { continuation = nil }
            return continuation
        }
        waiting?.resume()
    }
}

/// A pack's licence and download screen, over the workspace as Quick Develop is over the roll: the mask models' (`MaskModelsSheet`)
/// and Remove's model's (`RemoveModelSheet`).
struct ModelPackSheet<Pack: ModelPack>: View {
    let download: ModelPackDownload<Pack>
    let words: ModelPackWords
    /// Whether Return agrees and downloads. Not where Return is what opened the screen (Remove's): a key pressed twice, or
    /// held, must not be an agreement to a licence.
    var agreesOnReturn = true
    @State private var chosenText = 0
    /// The sheet has the keys while it is up, so none reaches the contact sheet or frame under it.
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(verbatim: words.title)
                .font(Graphite.Typeface.panelTitle)
                .foregroundStyle(Graphite.text)
                .accessibilityAddTraits(.isHeader)
            if download.showsTexts {
                texts
            } else {
                ViewThatFits(in: .vertical) {
                    summary
                    ScrollView { summary }
                        .scrollBounceBehavior(.basedOnSize)
                }
            }
            footer
                .padding(.top, 20)
        }
        .padding(24)
        .frame(maxWidth: 560)
        .graphiteCard(cornerRadius: 18)
        .padding(Graphite.Metric.l)
        .focusable()
        .focused($focused)
        .focusEffectDisabled()
        .onAppear { focused = true }
        .onKeyPress(.escape) {
            download.close()
            return .handled
        }
        .accessibilityAction(.escape) { download.close() }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(words.title)
        .accessibilityAddTraits(.isModal)
    }

    private var summary: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(verbatim: words.intro)
                .font(Graphite.Typeface.body)
                .foregroundStyle(Graphite.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
            ForEach(words.models) { item in
                VStack(alignment: .leading, spacing: 3) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(verbatim: item.name)
                            .font(Graphite.Typeface.body.weight(.semibold))
                            .foregroundStyle(Graphite.text)
                            .fixedSize(horizontal: false, vertical: true)
                        Text(verbatim: item.role)
                            .font(Graphite.Typeface.small)
                            .foregroundStyle(Graphite.secondaryText)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Text(verbatim: item.terms)
                        .font(Graphite.Typeface.small)
                        .foregroundStyle(Graphite.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }
            }
            Text(verbatim: words.condition)
                .font(Graphite.Typeface.small.weight(.semibold))
                .foregroundStyle(Graphite.text)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.top, 8)
    }

    private var texts: some View {
        let all = words.texts()
        return VStack(alignment: .leading, spacing: 10) {
            if all.isEmpty {
                Text("This build of Argent does not carry the licence texts. They come with the models.")
                    .font(Graphite.Typeface.body)
                    .foregroundStyle(Graphite.secondaryText)
            } else {
                Picker("Licence", selection: $chosenText) {
                    ForEach(all.indices, id: \.self) { index in Text(verbatim: all[index].name).tag(index) }
                }
                .labelsHidden()
                ScrollView {
                    Text(verbatim: all[min(chosenText, all.count - 1)].text)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(Graphite.text)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                // Another licence starts at its top.
                .id(chosenText)
                .frame(minHeight: 120, maxHeight: 320)
            }
        }
        .padding(.top, 10)
    }

    @ViewBuilder private var footer: some View {
        VStack(alignment: .leading, spacing: 10) {
            switch download.phase {
            case .running(let step):
                switch step {
                case .downloading(let fraction):
                    ProgressView(value: fraction) { Text("Downloading \(download.sizeWords)…").font(Graphite.Typeface.small) }
                case .checking:
                    ProgressView { Text("Checking the download…").font(Graphite.Typeface.small) }
                case .unpacking, .done:
                    ProgressView { Text("Installing…").font(Graphite.Typeface.small) }
                }
            case .failed(let why):
                Text(verbatim: why)
                    .font(Graphite.Typeface.small)
                    .foregroundStyle(Graphite.text)
                    .fixedSize(horizontal: false, vertical: true)
            case .done:
                Text(verbatim: words.installed)
                    .font(Graphite.Typeface.small)
                    .foregroundStyle(Graphite.text)
                    .fixedSize(horizontal: false, vertical: true)
            case .idle:
                EmptyView()
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) {
                    licencesButton
                    Spacer(minLength: 10)
                    actionButtons
                }
                VStack(alignment: .trailing, spacing: 8) {
                    HStack {
                        licencesButton
                        Spacer(minLength: 0)
                    }
                    HStack(spacing: 10) {
                        actionButtons
                    }
                }
            }
        }
    }

    private var licencesButton: some View {
        Button(download.showsTexts ? "Summary" : "Read the licences") { download.showsTexts.toggle() }
            .buttonStyle(.graphite(.secondary))
            .fixedSize()
    }

    @ViewBuilder private var actionButtons: some View {
        switch download.phase {
        case .running:
            Button("Close") { download.close() }
                .buttonStyle(.graphite(.secondary))
                .keyboardShortcut(.cancelAction)
                .fixedSize()
                .help("The download goes on")
            Button("Stop Download") { download.cancel() }
                .buttonStyle(.graphite(.secondary))
                .fixedSize()
        case .done:
            Button("Done") { download.close() }
                .buttonStyle(.graphite(.primary))
                .keyboardShortcut(.defaultAction)
                .fixedSize()
                .background {
                    // Escape also closes the completed screen even when focus is outside the card.
                    Button("Close") { download.close() }
                        .keyboardShortcut(.cancelAction)
                        .opacity(0)
                        .frame(width: 0, height: 0)
                        .focusable(false)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
        case .idle, .failed:
            if download.phase == .idle && download.presentation == .licencesOnly {
                Button("Done") { download.close() }
                    .buttonStyle(.graphite(.primary))
                    .keyboardShortcut(.defaultAction)
                    .fixedSize()
                    .background {
                        Button("Close") { download.close() }
                            .keyboardShortcut(.cancelAction)
                            .opacity(0)
                            .frame(width: 0, height: 0)
                            .focusable(false)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
            } else {
                Button("Cancel") { download.close() }
                    .buttonStyle(.graphite(.secondary))
                    .keyboardShortcut(.cancelAction)
                    .fixedSize()
                Button(download.phase == .idle ? "Agree and Download (\(download.sizeWords))" : "Try Again") { download.start() }
                    .buttonStyle(.graphite(.primary))
                    .keyboardShortcut(agreesOnReturn ? .defaultAction : nil)
                    .fixedSize()
                    .help(words.agreeHelp)
            }
        }
    }
}
