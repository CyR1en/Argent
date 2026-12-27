import ArgentCore
import ArgentRoll
import Foundation
import SwiftUI

enum ModelPackPhase: Equatable {
    case idle
    case running(MaskModelPack.Step)
    case failed(String)
    case done
}

enum ModelPackPresentation: Equatable {
    case download
    case licencesOnly
}

enum ModelPackNoticeKind: Equatable { case none, running, done, failed }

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
    var condition: String
    var installed: String
    var agreeHelp: String
    var texts: @Sendable () -> [(name: String, text: String)]

    /// A model's name and what it does, in one run, so that a long line goes on under the name.
    @MainActor static func heading(_ model: Model) -> Text {
        let name = Text(verbatim: model.name).font(Graphite.Typeface.body.weight(.semibold)).foregroundStyle(Graphite.text)
        let role = Text(verbatim: model.role).font(Graphite.Typeface.small).foregroundStyle(Graphite.secondaryText)
        return Text("\(name)  \(role)")
    }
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
    var showsTexts = false
    var isNoticeDismissed = false
    private(set) var hasUnseenFailure = false
    let pack: Pack
    @ObservationIgnored var folder: () -> URL = { Pack.installedFolder }
    @ObservationIgnored var beforeStart: @MainActor () async -> Void = {}
    @ObservationIgnored var onInstalled: () -> Void = {}
    @ObservationIgnored var installer: @Sendable (Pack, URL, @escaping @Sendable (MaskModelPack.Step) -> Void) async throws -> Void = { pack, folder, step in
        try await pack.install(into: folder, step: step)
    }
    @ObservationIgnored private var task: Task<Void, Never>?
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

    var railFraction: Double? {
        guard case .running(let step) = phase else { return nil }
        switch step {
        case .downloading(let fraction): return min(max(fraction, 0), 1) * 0.92
        case .checking: return 0.95
        case .unpacking: return 0.98
        case .done: return 1
        }
    }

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

    func showLicences() {
        presentation = .licencesOnly
        showsTexts = true
        hasUnseenFailure = false
        isShown = true
    }

    func markStatusSeen() {
        hasUnseenFailure = false
        if !isRunning, phase != .idle { isNoticeDismissed = true }
    }

    func clearOutcome() {
        guard !isRunning else { return }
        phase = .idle
        hasUnseenFailure = false
        isNoticeDismissed = true
    }

    func resetAfterRemoval() {
        guard !isRunning else { return }
        phase = .idle
        hasUnseenFailure = false
        isNoticeDismissed = true
    }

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

    func cancelForQuit(limit: Duration = .seconds(1)) async {
        guard let running = draining else { return }
        cancel()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let once = ResumeOnce(continuation)
            Task { await running.value; once.resume() }
            Task { try? await Task.sleep(for: limit); once.resume() }
        }
    }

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

/// The license texts, one at a time, in a column wide enough for the lines their authors broke.
struct LicenseReader: View {
    let texts: [(name: String, text: String)]
    @Binding var chosen: Int
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        let well = RoundedRectangle(cornerRadius: Graphite.Metric.actionRadius, style: .continuous)
        let shown = min(chosen, texts.count - 1)
        VStack(spacing: Graphite.Metric.s) {
            OutputMenu(title: "License", selection: $chosen, options: Array(texts.indices), name: { texts[$0].name },
                       help: "Choose which license to read")
            ScrollView {
                Text(verbatim: texts[shown].text)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(Graphite.text)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(Graphite.Metric.m)
            }
            .id(shown)
            .frame(minHeight: 120)
            .background(Graphite.ink(SettingsAppearance.tileRestInk), in: well)
            .clipShape(well)
            .overlay { well.strokeBorder(contrast == .increased ? Graphite.strongBorder : Graphite.border, lineWidth: 1) }
        }
    }
}

struct ModelPackSheet<Pack: ModelPack>: View {
    let download: ModelPackDownload<Pack>
    let words: ModelPackWords
    var agreesOnReturn = true
    @State private var chosenText = 0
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
        .frame(maxWidth: download.showsTexts ? 660 : 560)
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
                    ModelPackWords.heading(item)
                        .fixedSize(horizontal: false, vertical: true)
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
                Text("This build of Argent does not carry the license texts. They come with the models.")
                    .font(Graphite.Typeface.body)
                    .foregroundStyle(Graphite.secondaryText)
            } else {
                LicenseReader(texts: all, chosen: $chosenText)
                    .frame(maxHeight: 380)
            }
        }
        .padding(.top, Graphite.Metric.m)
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
        Button(download.showsTexts ? "Summary" : "Read the licenses") { download.showsTexts.toggle() }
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
            Button("Stop download") { download.cancel() }
                .buttonStyle(.graphite(.secondary))
                .fixedSize()
        case .done:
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
                Button(download.phase == .idle ? "Agree and download (\(download.sizeWords))" : "Try Again") { download.start() }
                    .buttonStyle(.graphite(.primary))
                    .keyboardShortcut(agreesOnReturn ? .defaultAction : nil)
                    .fixedSize()
                    .help(words.agreeHelp)
            }
        }
    }
}
