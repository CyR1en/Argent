import Foundation

public struct DevelopProgress: Sendable, Equatable {
    public private(set) var processed = 0
    public private(set) var developed = 0
    public private(set) var failed = 0
    public let total: Int

    public init(total: Int) {
        self.total = total
    }

    public mutating func record(_ outcome: RollDeveloper.Outcome) {
        guard outcome != .stopped, processed < total else { return }
        processed += 1
        if outcome.file != nil { developed += 1 }
        if case .failed = outcome { failed += 1 }
    }

    public var label: String { Self.label(developed: developed, failed: failed, total: total) }

    public var template: String { Self.label(developed: total, failed: failed > 0 ? total : 0, total: total) }

    public var fraction: Double { total > 0 ? Double(processed) / Double(total) : 0 }

    private static func label(developed: Int, failed: Int, total: Int) -> String {
        let line = "\(developed) of \(total) developed"
        return failed > 0 ? "\(line), \(failed) failed" : line
    }
}

extension DevelopProgress {
    public init(_ report: DevelopReport) {
        total = report.total
        processed = report.processed
        developed = report.developed
        failed = report.failures.count
    }
}

public struct DevelopReport: Sendable, Equatable {
    public struct Failure: Sendable, Equatable {
        public let frame: Frame
        public let reason: String

        public var fileName: String { frame.url.lastPathComponent }
    }

    public let destination: URL
    public let capturedOutput: OutputSettings?
    public let raws: [URL]
    public let total: Int
    public let files: [URL]
    public let written: Int
    public let failures: [Failure]
    public let stopped: Int

    public init(frames: [Frame], outcomes: [RollDeveloper.Outcome], destination: URL, capturedOutput: OutputSettings? = nil) {
        var files: [URL] = [], failures: [Failure] = []
        var written = 0, stopped = 0
        for (frame, outcome) in zip(frames, outcomes) {
            switch outcome {
            case .developed(let url):
                files.append(url)
                written += 1
            case .alreadyDeveloped(let url): files.append(url)
            case .failed(let reason): failures.append(Failure(frame: frame, reason: Self.reason(reason, of: frame)))
            case .stopped: stopped += 1
            }
        }
        self.destination = destination
        self.capturedOutput = capturedOutput
        raws = frames.map(\.url)
        total = min(frames.count, outcomes.count)
        self.files = files
        self.written = written
        self.failures = failures
        self.stopped = stopped
    }

    public var developed: Int { files.count }
    public var alreadyDeveloped: Int { files.count - written }
    public var processed: Int { total - stopped }
    public var wasStopped: Bool { stopped > 0 }
    public var isUnfinished: Bool { !failures.isEmpty || wasStopped }

    public var sharedReason: String? {
        guard failures.count > 1, let first = failures.first?.reason,
              failures.allSatisfy({ $0.reason == first }) else { return nil }
        return first
    }

    public func failure(for url: URL) -> Failure? { failures.first { $0.frame.url == url } }

    public var countsLine: String {
        var line = "\(developed) of \(total) developed"
        if developed > 0, alreadyDeveloped > 0 {
            line += written > 0 ? " (\(written) written, \(alreadyDeveloped) from before)" : " (all from before)"
        }
        if !failures.isEmpty { line += ", \(failures.count) failed" }
        if stopped > 0 { line += ", \(stopped) not started" }
        return line
    }

    static func reason(_ reason: String, of frame: Frame) -> String {
        let prefix = "\(frame.name): "
        return reason.hasPrefix(prefix) ? String(reason.dropFirst(prefix.count)) : reason
    }
}

public enum RollIssues {
    public static func line(unreadable: Int, report: DevelopReport?) -> String? {
        var parts: [String] = []
        if let report, !report.failures.isEmpty {
            let count = report.failures.count
            parts.append(count == 1 ? "1 frame not developed" : "\(count) frames not developed")
        }
        if let report, report.wasStopped {
            parts.append(report.stopped == 1 ? "1 frame not started" : "\(report.stopped) frames not started")
        }
        if unreadable > 0 {
            parts.append(unreadable == 1 ? "1 raw file could not be read" : "\(unreadable) raw files could not be read")
        }
        return parts.isEmpty ? nil : parts.joined(separator: ", ")
    }

    public static func noFramesLine(folderName: String, unreadable: [URL]) -> String {
        guard !unreadable.isEmpty else { return "No ARW files in \(folderName)" }
        let count = unreadable.count
        let head = count == 1 ? "The ARW file in \(folderName) could not be read"
            : "None of the \(count) ARW files in \(folderName) could be read"
        return "\(head): \(names(unreadable))"
    }

    public static func names(_ urls: [URL], limit: Int = 3) -> String {
        let shown = urls.prefix(limit).map(\.lastPathComponent).joined(separator: ", ")
        return urls.count > limit ? "\(shown) and \(urls.count - limit) more" : shown
    }
}
