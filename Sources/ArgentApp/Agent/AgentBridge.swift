import ArgentAgent
import Darwin
import Foundation

actor AgentBridge: AgentBackend {
    private struct Pending {
        let call: AgentCall
        let result: CheckedContinuation<AgentToolResult, Never>
        let progress: @Sendable (Double, Double?) async -> Void
        var send: Task<Bool, Never>?
    }

    private let switchFile: AgentSwitchFile
    private let socketPath: String
    private let stamp: BuildStamp
    private let startupTimeout: Duration
    private let launch: @Sendable () async throws -> Bool
    private let knock: @Sendable () -> Void
    private let log: @Sendable (String) -> Void
    private var startup: Task<Void, Never>?
    private var connection: ChannelConnection?
    private var reader: Task<Void, Never>?
    /// Why access ended, when no later call may ask for it again. After a change of roll `status` may, once the host has been told.
    private var ended: AgentCode?
    private var toldRollChanged: ContinuousClock.Instant?
    /// How the last connection ended, or the last try at one, where a later call may start another.
    private var lost: (code: AgentCode, at: ContinuousClock.Instant)?
    private var pending: [UUID: Pending] = [:]

    init(switchFile: AgentSwitchFile, socketPath: String, stamp: BuildStamp = .current,
         startupTimeout: Duration = .seconds(20), launch: @escaping @Sendable () async throws -> Bool,
         knock: @escaping @Sendable () -> Void = {}, log: @escaping @Sendable (String) -> Void = { _ in }) {
        self.switchFile = switchFile
        self.socketPath = socketPath
        self.stamp = stamp
        self.startupTimeout = startupTimeout
        self.launch = launch
        self.knock = knock
        self.log = log
    }

    func call(_ call: AgentCall, clientName: String?,
              progress: @escaping @Sendable (Double, Double?) async -> Void) async -> AgentToolResult {
        guard !Task.isCancelled else { return AgentResultBuilder.error(.notAllowed) }
        // The person may have just quit Argent or turned agents off. A call from before that, which waited for a place, neither starts
        // Argent again nor knocks.
        if let lost, call.came < lost.at { return AgentResultBuilder.error(lost.code) }
        // Nor does one from before the host heard of another roll ask about that roll or reach it.
        if let toldRollChanged, call.came < toldRollChanged { return AgentResultBuilder.error(.rollChanged) }
        guard switchFile.isEnabled else {
            // The app ends an open connection itself, and its reason may be the person's Not Now.
            if connection == nil {
                knock()
                endConnection(because: .agentsOff)
            }
            return AgentResultBuilder.error(.agentsOff)
        }
        if let ended {
            guard toldRollChanged != nil, call.tool == "status" else {
                if ended == .rollChanged, toldRollChanged == nil { toldRollChanged = .now }
                return AgentResultBuilder.error(ended)
            }
            self.ended = nil
        }

        return await withTaskCancellationHandler {
            await withCheckedContinuation { result in
                pending[call.id] = Pending(call: call, result: result, progress: progress)
                if let connection {
                    send(call, on: connection)
                } else if startup == nil {
                    startConnection(clientName: clientName)
                }
            }
        } onCancel: {
            Task { await self.cancel(call.id) }
        }
    }

    func close() {
        endConnection(because: .notAllowed, terminal: true, report: false)
    }

    private func startConnection(clientName: String?) {
        startup = Task {
            do {
                let channel = try await connect(clientName: clientName)
                guard !Task.isCancelled else { channel.close(); return }
                startup = nil
                connection = channel
                reader = Task { await read(from: channel) }
                for request in pending.values { send(request.call, on: channel) }
            } catch {
                guard !Task.isCancelled else { return }
                startup = nil
                let code = error as? AgentCode ?? .appUnreachable
                if code == .agentsOff { knock() }
                endConnection(because: code, terminal: code == .bridgeOutdated)
            }
        }
    }

    private func connect(clientName: String?) async throws -> ChannelConnection {
        let clock = ContinuousClock()
        let deadline = clock.now + startupTimeout
        var askedToLaunch = false
        while clock.now < deadline {
            try Task.checkCancellation()
            guard switchFile.isEnabled else { throw AgentCode.agentsOff }
            let channel: ChannelConnection
            do {
                channel = try ChannelSocket.connect(to: socketPath)
            } catch ChannelSocketError.system("connect", let code) where code == ENOENT || code == ECONNREFUSED {
                if !askedToLaunch {
                    askedToLaunch = try await launch()
                }
                try await clock.sleep(until: min(deadline, clock.now + .milliseconds(50)))
                continue
            }
            do {
                let remaining = deadline - clock.now
                guard remaining > .zero else { throw AgentCode.appUnreachable }
                try await ChannelBootstrap.client(on: channel, stamp: stamp, hostName: clientName, timeout: remaining)
                try Task.checkCancellation()
                guard switchFile.isEnabled else { throw AgentCode.agentsOff }
                return channel
            } catch {
                channel.close()
                throw error
            }
        }
        throw AgentCode.appUnreachable
    }

    private func send(_ call: AgentCall, on channel: ChannelConnection) {
        pending[call.id]?.send = Task {
            do {
                try await channel.send(ChannelPacket(.call(call)), if: { [switchFile] in switchFile.isEnabled })
                return true
            } catch is CancellationError {
                return false
            } catch ChannelSocketError.peerClosed, ChannelSocketError.releaseRefused {
                // The app says why it ended the connection, or is about to.
                return false
            } catch {
                if connection === channel { endConnection(because: .appUnreachable) }
            }
            return false
        }
    }

    private func cancel(_ id: UUID) async {
        guard let request = pending.removeValue(forKey: id) else { return }
        if let send = request.send, let connection {
            send.cancel()
            if await send.value {
                do { try await connection.send(.cancel(id: id)) }
                catch ChannelSocketError.peerClosed {}
                catch { connection.close() }
            }
        } else if pending.isEmpty {
            startup?.cancel()
            startup = nil
        }
        request.result.resume(returning: AgentResultBuilder.error(.notAllowed))
    }

    private func read(from channel: ChannelConnection) async {
        var reason = AgentCode.appUnreachable
        do {
            readPackets: while let packet = try await channel.receive(), connection === channel {
                switch packet.message {
                case .progress(let id, let completed, let total):
                    await pending[id]?.progress(completed, total)
                case .reply(let id, let fields, let code, _):
                    // Withheld once agents are off. The app's ending, just behind it, answers the call.
                    guard switchFile.isEnabled else { continue }
                    let reply = AgentToolResult(fields: fields, code: code, pictures: packet.pictures)
                    pending.removeValue(forKey: id)?.result.resume(returning: reply)
                case .accessEnded(let code):
                    reason = code
                    break readPackets
                default:
                    break readPackets
                }
            }
        } catch {
            reason = .appUnreachable
        }
        if connection === channel { endConnection(because: reason, terminal: reason != .appUnreachable && reason != .agentsOff) }
    }

    private func endConnection(because code: AgentCode, terminal: Bool = false, report: Bool = true) {
        if terminal {
            ended = code
            toldRollChanged = code == .rollChanged && !pending.isEmpty ? .now : nil
        } else {
            lost = (code, .now)
        }
        if report { log(code.rawValue) }
        startup?.cancel()
        startup = nil
        connection?.close()
        connection = nil
        reader?.cancel()
        reader = nil
        for request in pending.values {
            request.send?.cancel()
            let result = if code == .appUnreachable, request.send != nil {
                AgentToolResult(fields: ["next": .string(
                    "The outcome is unknown. Ask the person to open Argent and read the frame again before repeating an edit."
                )], code: code)
            } else {
                AgentResultBuilder.error(code)
            }
            request.result.resume(returning: result)
        }
        pending.removeAll()
    }
}
