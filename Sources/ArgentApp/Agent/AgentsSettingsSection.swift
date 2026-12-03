import AppKit
import DiskArbitration
import SwiftUI

struct AgentsSettingsSection: View {
    @Environment(AgentState.self) private var state: AgentState?
    @Environment(RollModel.self) private var model
    @State private var switchError: String?

    private static let sharing = "Argent develops your photographs on this Mac. When you allow a connection, Argent gives the host details of the open roll and its edits. If you let it see previews, the host also receives the pictures it asks for. The host or the company that makes its model may keep or send on what it receives."

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            PageSectionHeading(title: "Agents")
                .frame(height: 20)
                .padding(.top, 30)
                .padding(.bottom, 14)
            VStack(spacing: 0) {
                let enabled = state?.isEnabled == true
                SettingsRow(title: "Allow agents", note: Self.sharing) {
                    InspectorSwitch(title: "Allow agents", isOn: enabled, help: Self.sharing) {
                        setEnabled(!enabled)
                    }
                    .disabled(model.isSheetShown)
                }
                if let switchError {
                    Text(verbatim: switchError)
                        .font(Graphite.Typeface.small)
                        .foregroundStyle(Graphite.secondaryText)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding([.horizontal, .bottom], Graphite.Metric.inspectorPadding)
                }
                SectionDivider()
                AgentCommandSettings(command: AgentLaunchCommand.installed)
                SectionDivider()
                connectionSettings
            }
            .graphiteCard(cornerRadius: Graphite.Metric.m)
        }
    }

    private var connectionSettings: some View {
        let connections = state?.orderedConnections ?? []
        return VStack(alignment: .leading, spacing: 0) {
            SettingsRow(title: "Connected agents", note: connections.isEmpty
                        ? "No agents connected"
                        : "Turn off Allow agents to end all connections and prevent new ones.") {
                EmptyView()
            }
            .accessibilityLabel("Connected agents")
            ForEach(connections) { host in
                SectionDivider()
                SettingsRow(title: host.displayName, note: "\(host.attribution) • \(connectionStatus(host))") {
                    if case .ended = host.grant {
                        EmptyView()
                    } else {
                        Button("Disconnect") {
                            AgentService.current(for: model)?.disconnect(host.id)
                            model.announce("Disconnected \(host.displayName)")
                        }
                        .buttonStyle(.graphite(.secondary, size: .small))
                        .help("End the connection to \(host.displayName)")
                        .accessibilityLabel("Disconnect \(host.displayName)")
                        .disabled(model.isSheetShown)
                    }
                }
                .accessibilityElement(children: .contain)
                .accessibilityLabel(host.displayName)
            }
        }
    }

    private func connectionStatus(_ host: AgentConnection) -> String {
        switch host.grant {
        case .unasked: "Connected"
        case .waiting: "Waiting for permission"
        case .allowed: "Allowed"
        case .declined: "Not allowed"
        case .ended: "Disconnected"
        }
    }

    private func setEnabled(_ enabled: Bool) {
        guard let service = AgentService.current(for: model) else { return }
        do {
            try service.setEnabled(enabled)
            switchError = nil
            if enabled { AgentKnock.shared.agentsTurnedOn() }
        } catch {
            let message = enabled ? "Agents could not be turned on. Try again." : "Agents could not be turned off. Try again."
            switchError = message
            model.announce(message)
        }
    }
}

struct AgentLaunchCommand: Equatable, Sendable {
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

    static let installed: Self? = {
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
    }()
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
