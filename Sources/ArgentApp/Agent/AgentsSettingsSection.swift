import AppKit
import DiskArbitration
import SwiftUI

struct AgentsSettingsSection: View {
    @State private var command = AgentLaunchCommand.installed

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            PageSectionHeading(title: "Agents")
                .frame(height: 20)
                .padding(.top, 30)
                .padding(.bottom, 14)
            AgentCommandSettings(command: command)
                .graphiteCard(cornerRadius: Graphite.Metric.m)
        }
    }
}

struct AgentLaunchCommand: Equatable {
    let executable: String
    let argument = "--mcp"

    var shellCommand: String {
        let quotedPath = executable.replacingOccurrences(of: "'", with: "'\\''")
        return "'\(quotedPath)' \(argument)"
    }

    init?(executable: URL, isDiskImage: Bool) {
        let location = executable.resolvingSymlinksInPath()
        guard !isDiskImage, !location.pathComponents.contains("AppTranslocation") else { return nil }
        self.executable = location.path
    }

    static var installed: Self? {
        let bundle = Bundle.main
        guard bundle.bundleURL.pathExtension == "app", let executable = bundle.executableURL,
              !bundle.bundleURL.pathComponents.contains("AppTranslocation") else { return nil }

        let keys: Set<URLResourceKey> = [.volumeURLKey, .volumeIsReadOnlyKey]
        guard let values = try? bundle.bundleURL.resourceValues(forKeys: keys),
              values.volumeIsReadOnly == false, let volume = values.volume else { return nil }
        let diskModel: String? = {
            guard let session = DASessionCreate(kCFAllocatorDefault),
                  let disk = DADiskCreateFromVolumePath(kCFAllocatorDefault, session, volume as CFURL),
                  let description = DADiskCopyDescription(disk) as? [String: Any] else { return nil }
            return description[kDADiskDescriptionDeviceModelKey as String] as? String
        }()
        return Self(executable: executable, isDiskImage: diskModel == "Disk Image")
    }
}

private struct AgentCommandSettings: View {
    let command: AgentLaunchCommand?
    @Environment(RollModel.self) private var model
    @State private var copyFeedback: String?

    var body: some View {
        VStack(alignment: .leading, spacing: Graphite.Metric.s) {
            SettingsRow(title: "Connect an app", note: command == nil
                        ? "Install Argent in Applications, then open it there to copy the command."
                        : "Add Argent as an MCP server in the app you use to run agents.") {
                if let command {
                    Button("Copy") { copy(command) }
                        .buttonStyle(.graphite(.secondary, size: .small))
                        .help("Copy launch command")
                        .accessibilityLabel("Copy launch command")
                }
            }
            if let command {
                VStack(alignment: .leading, spacing: Graphite.Metric.xs) {
                    value("Command", command.executable)
                    value("Arguments", command.argument)
                    if let copyFeedback {
                        Text(verbatim: copyFeedback)
                            .font(Graphite.Typeface.small)
                            .foregroundStyle(Graphite.secondaryText)
                    }
                }
                .padding(.horizontal, Graphite.Metric.inspectorPadding)
                .padding(.bottom, Graphite.Metric.m)
            }
        }
    }

    private func value(_ label: String, _ text: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(verbatim: label)
                .font(Graphite.Typeface.small)
                .foregroundStyle(Graphite.secondaryText)
                .accessibilityHidden(true)
            Text(verbatim: text)
                .font(.system(.caption, design: .monospaced))
                .foregroundStyle(Graphite.text)
                .textSelection(.enabled)
                .accessibilityLabel(label)
                .accessibilityValue(text)
        }
    }

    private func copy(_ command: AgentLaunchCommand) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        let feedback = pasteboard.setString(command.shellCommand, forType: .string)
            ? "Copied"
            : "Could not copy the command. Select it and copy it."
        copyFeedback = feedback
        model.announce(feedback)
    }
}
