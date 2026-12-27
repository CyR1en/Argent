import ArgentCore
import ArgentRoll
import Foundation

struct DevelopFolder: Equatable {
    var base: URL { didSet { if base != oldValue { trashedName = nil } } }
    var usesSubfolder: Bool
    var rollName: String
    var customSubfolderName: String?
    /// The folder this one stands in for, when the roll's last folder is in the Trash.
    var trashedName: String?

    var subfolderName: String {
        get { customSubfolderName ?? rollName }
        set { customSubfolderName = newValue }
    }

    var destination: URL? {
        guard usesSubfolder else { return base }
        let name = subfolderName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name != ".", name != "..",
              !name.unicodeScalars.contains("/"), !name.unicodeScalars.contains("\0") else { return nil }
        return base.appendingPathComponent(name, isDirectory: true)
    }
}

extension DevelopReport {
    var isUnfinishedAgentDevelop: Bool { capturedOutput != nil && isUnfinished }
}

enum DevelopPrimary: Equatable {
    case develop(count: Int)
    case stop(DevelopProgress)
    case resume(DevelopReport)
    case developAgain(failed: Int)
    case reveal

    static func resolve(phase: DevelopPhase, report: DevelopReport?, count: Int,
                        issuesDismissed: Bool = false) -> DevelopPrimary {
        if case .developing(let progress) = phase { return .stop(progress) }
        if let report, !issuesDismissed, report.wasStopped || report.isUnfinishedAgentDevelop {
            return .resume(report)
        }
        if let report, !report.failures.isEmpty, !issuesDismissed { return .developAgain(failed: report.failures.count) }
        if phase == .done { return .reveal }
        return .develop(count: count)
    }

    var title: String {
        switch self {
        case .develop(let count): return count > 0 ? "Develop \(count)" : "Develop"
        case .stop(let progress): return "\(progress.processed) of \(progress.total)"
        case .resume: return "Resume"
        case .developAgain: return "Develop again"
        case .reveal: return "Reveal in Finder"
        }
    }

    var template: String {
        if case .stop(let progress) = self { return "\(progress.total) of \(progress.total)" }
        return title
    }

    var accessibilityLabel: String {
        switch self {
        case .develop(let count): return count == 1 ? "Develop 1 frame" : count > 0 ? "Develop \(count) frames" : "Develop"
        case .stop: return "Stop Developing"
        default: return title
        }
    }

    var accessibilityValue: String {
        if case .stop(let progress) = self { return progress.label }
        return ""
    }

    var accessibilityHint: String {
        switch self {
        case .develop: return ""
        case .stop: return "Stops after the frames in progress."
        case .resume(let report):
            let remaining = DevelopStatusText.frames(report.total - report.developed)
            return report.capturedOutput == nil ? "Develops the \(remaining) the stopped develop did not finish."
                : "Develops the \(remaining) the approved job did not finish."
        case .developAgain: return "Develops the frames shown; frames already developed with these settings are skipped."
        case .reveal: return "Shows the developed files in Finder."
        }
    }

    func help(filtered: Bool) -> String {
        switch self {
        case .develop(let count):
            if count == 0 { return "No frames are shown to develop" }
            return filtered ? "Develop the \(DevelopStatusText.frames(count)) shown. Command-D." : "Develop the roll. Command-D."
        case .stop: return "Stop after the frames in progress; Resume goes on with the rest. Command-Period."
        case .resume(let report):
            if let output = report.capturedOutput {
                return "Continue with \(DevelopStatusText.outputSummary(output, stock: nil)) in \(DevelopStatusText.folder(report.destination)). Command-D."
            }
            return "Go on with the stopped develop’s \(DevelopStatusText.frames(report.total - report.developed)); frames already developed with these settings are skipped."
        case .developAgain(let failed):
            return "Develop the frames shown again: those already developed with these settings are skipped, so the \(failed == 1 ? "frame" : "\(failed) frames") that failed develop again. Command-D."
        case .reveal: return "Show the developed files in Finder. Shift-Command-R."
        }
    }
}

enum DevelopStatus: Equatable {
    case developing(DevelopProgress, balancing: Bool)
    case complete(DevelopReport)
    case stopped(DevelopReport)
    case failed(DevelopReport)

    static func resolve(phase: DevelopPhase, report: DevelopReport?, balancing: Bool,
                        issuesDismissed: Bool) -> DevelopStatus? {
        if case .developing(let progress) = phase { return .developing(progress, balancing: balancing) }
        guard let report else { return nil }
        if report.wasStopped { return issuesDismissed ? nil : .stopped(report) }
        if !report.failures.isEmpty { return issuesDismissed ? nil : .failed(report) }
        return phase == .done ? .complete(report) : nil
    }

    var report: DevelopReport? {
        switch self {
        case .developing: return nil
        case .complete(let report), .stopped(let report), .failed(let report): return report
        }
    }

    var isUnfinished: Bool {
        switch self {
        case .stopped, .failed: return true
        default: return false
        }
    }
}

enum DevelopStatusText {
    static func frames(_ count: Int) -> String { count == 1 ? "1 frame" : "\(count) frames" }

    static func title(_ state: DevelopStatus) -> String {
        switch state {
        case .developing(_, let balancing): return balancing ? "Balancing roll…" : "Developing roll"
        case .complete: return "Roll developed"
        case .stopped: return "Develop stopped"
        case .failed(let report):
            return report.developed == 0 ? "Develop failed"
                : report.failures.count == 1 ? "1 frame not developed" : "\(report.failures.count) frames not developed"
        }
    }

    static func counts(_ state: DevelopStatus) -> String {
        switch state {
        case .developing(let progress, _):
            let line = "\(progress.processed) of \(frames(progress.total))"
            return progress.failed > 0 ? "\(line) · \(progress.failed) failed" : line
        case .complete(let report):
            return "\(report.developed) of \(frames(report.total)) saved"
        case .stopped(let report):
            var parts = ["\(frames(report.developed)) saved"]
            if !report.failures.isEmpty { parts.append("\(report.failures.count) failed") }
            parts.append("\(report.stopped) remaining")
            return parts.joined(separator: " · ")
        case .failed(let report):
            return "\(report.developed) of \(frames(report.total)) saved · \(report.failures.count) failed"
        }
    }

    static func detail(_ state: DevelopStatus) -> String? {
        switch state {
        case .stopped(let report):
            guard let output = report.capturedOutput else { return "Resume continues with the remaining frames" }
            return "Resume uses \(outputSummary(output, stock: nil, includeSize: true)) in \(folder(report.destination))."
        case .failed(let report):
            if let shared = report.sharedReason { return shared }
            if report.failures.count == 1, let reason = report.failures.first?.reason { return reason }
            return "Each frame’s reason is in Details"
        default: return nil
        }
    }

    static func stockName(_ stocks: [Stock]) -> String? {
        Set(stocks.map(\.id)).count > 1 ? "Mixed stocks" : stocks.first?.displayName
    }

    static func outputSummary(_ output: OutputSettings, stock: String?, includeSize: Bool = false) -> String {
        var parts = [output.format.title, output.space.title]
        if includeSize || output.size.isCustom { parts.append(output.size.title) }
        if let stock { parts.append(stock) }
        return parts.joined(separator: " · ")
    }

    static func folder(_ url: URL) -> String {
        let parent = url.deletingLastPathComponent().lastPathComponent
        return parent.isEmpty || parent == "/" ? url.lastPathComponent : "\(parent) / \(url.lastPathComponent)"
    }

    @MainActor static func summary(_ model: RollModel, frames: [Frame]) -> String {
        let count = frames.count, total = model.roll?.frames.count ?? 0
        var parts = [count < total ? "\(count) of \(Self.frames(total))" : Self.frames(count)]
        let stock = model.sharedStockIndex(of: frames), shared = Set(frames.map(model.controls(for:)))
        let controls = shared.count == 1 ? shared.first ?? model.controls : model.controls
        if let name = model.stockNames[safe: stock] { parts.append(name) }
        if controls.ratedAt != .boxSpeed, let box = model.films?.stocks[safe: stock]?.boxSpeed {
            parts.append("rated at \(controls.ratedAt.iso(boxSpeed: box))")
        }
        if controls.labBalance != .auto { parts.append("\(controls.labBalance.title.lowercased()) lab balance") }
        let own = frames.filter(model.hasFrameEdits).count
        if own > 0 { parts.append(own == 1 ? "1 frame with its own settings" : "\(own) frames with their own settings") }
        return parts.joined(separator: " · ")
    }

    /// Breaks a line of parts between them, never inside one.
    static func wrapping(_ parts: String) -> String {
        parts.components(separatedBy: " · ").map { $0.replacingOccurrences(of: " ", with: "\u{A0}") }.joined(separator: "\u{A0}· ")
    }

    static func abbreviated(_ url: URL) -> String {
        let home = getpwuid(getuid()).flatMap { String(validatingCString: $0.pointee.pw_dir) } ?? NSHomeDirectory()
        let path = url.path
        return path.hasPrefix(home + "/") ? "~" + path.dropFirst(home.count) : path
    }
}

extension RollModel {
    var developPrimary: DevelopPrimary {
        let report = lastDevelop.flatMap { $0.isUnfinishedAgentDevelop && !hasAgentDevelopContinuation ? nil : $0 }
        return DevelopPrimary.resolve(phase: developPhase, report: report, count: framesToDevelop().count,
                                      issuesDismissed: areIssuesDismissed)
    }

    var hasAgentDevelopContinuation: Bool { stoppedAgentDevelop?.remainingFrames(in: self).isEmpty == false }

    var developStatus: DevelopStatus? {
        DevelopStatus.resolve(phase: developPhase, report: lastDevelop, balancing: isDevelopBalancing,
                              issuesDismissed: areIssuesDismissed)
    }

    var canPerformDevelopPrimary: Bool {
        switch developPrimary {
        case .develop, .developAgain: return canDevelop
        case .resume(let report): return canResumeDevelop(report)
        case .stop, .reveal: return true
        }
    }

    func canResumeDevelop(_ report: DevelopReport) -> Bool {
        guard canStartDevelop else { return false }
        if report.capturedOutput == nil { return developDestination != nil }
        return hasAgentDevelopContinuation
    }

    func performDevelopPrimary() {
        guard canPerformDevelopPrimary else { return }
        switch developPrimary {
        case .develop, .developAgain:
            isIssueDetailsShown = false
            develop()
        case .stop: stopDevelop()
        case .resume(let report):
            isIssueDetailsShown = false
            develop(resuming: report)
        case .reveal: revealDeveloped()
        }
    }
}
