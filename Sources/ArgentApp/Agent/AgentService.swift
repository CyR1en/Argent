import ArgentAgent
import Darwin
import Dispatch
import Foundation
import Observation
import os

@MainActor
final class AgentService {
    let state = AgentState()
    private static weak var running: AgentService?
    private static let log = Logger(subsystem: "camera.argent.Argent", category: "agents")
    private(set) weak var model: RollModel?
    private let switchFile: AgentSwitchFile
    private let container: URL
    private var listener: ChannelListener?
    private var acceptTask: Task<Void, Never>?
    private var switchWatch: DispatchSourceFileSystemObject?
    private var observedSwitch: Bool?
    private var peers: [UUID: Peer] = [:]

    var isSwitchEnabled: Bool {
        guard state.isEnabled else { return false }
        if switchFile.isEnabled { return true }
        stopListening(because: .agentsOff)
        return false
    }

    var hasActiveCalls: Bool { peers.values.contains { !$0.calls.isEmpty } }

    init(container: URL = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)) {
        self.container = container
        switchFile = AgentSwitchFile(container: container)
    }

    static func current(for model: RollModel) -> AgentService? {
        guard running?.model === model else { return nil }
        return running
    }

    func start(for model: RollModel) {
        guard self.model == nil else { return }
        self.model = model
        Self.running = self
        state.build = BuildStamp.current.value
        observeRoll(model)
        watchSwitch()
        synchronizeSwitch()
    }

    func stop() async {
        if Self.running === self { Self.running = nil }
        let readers = peers.values.compactMap(\.reader)
        switchWatch?.cancel()
        switchWatch = nil
        observedSwitch = nil
        stopListening(because: .appUnreachable)
        model = nil
        state.openingID = nil
        for reader in readers { await reader.value }
    }

    func setEnabled(_ enabled: Bool) throws {
        if enabled {
            if listener == nil {
                let next = try makeListener()
                do {
                    try switchFile.setEnabled(true)
                } catch {
                    next.close()
                    throw error
                }
                startListening(next)
            } else if !switchFile.isEnabled {
                try switchFile.setEnabled(true)
            }
        } else {
            try switchFile.setEnabled(false)
            stopListening(because: .agentsOff)
        }
    }

    @discardableResult
    func allow(_ connection: UUID, opening: UUID, changeEdits: Bool, seePreviews: Bool) -> Bool {
        refreshOpening()
        guard isSwitchEnabled else { return false }
        return state.allow(connection, opening: opening, changeEdits: changeEdits, seePreviews: seePreviews)
    }

    @discardableResult
    func decline(_ connection: UUID, opening: UUID) -> Bool {
        refreshOpening()
        return state.decline(connection, opening: opening)
    }

    func disconnect(_ connection: UUID, because reason: AgentCode = .notAllowed) {
        state.end(connection, because: reason)
        guard let peer = peers[connection], !peer.ending else { return }
        peer.ending = true
        peer.cancelAll()
        Task {
            do { try await peer.channel.endAccess(reason) }
            catch { peer.channel.close() }
        }
    }

    func refreshOpening() {
        let next = model.flatMap { state.references.synchronize(with: $0) }
        guard next != state.openingID else { return }
        state.openingID = next
        for client in state.connections.values where client.grant.openingID.map({ $0 != next }) == true {
            disconnect(client.id, because: .rollChanged)
        }
    }

    private func observeRoll(_ model: RollModel) {
        refreshOpening()
        withObservationTracking {
            _ = model.roll
        } onChange: { [weak self, weak model] in
            Task { @MainActor in
                guard let self, let model, self.model === model else { return }
                self.observeRoll(model)
            }
        }
    }

    private func watchSwitch() {
        let fd = Darwin.open(container.path, O_EVTONLY | O_CLOEXEC)
        guard fd >= 0 else { return }
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write], queue: .main)
        source.setCancelHandler { Darwin.close(fd) }
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                guard self?.model != nil else { return }
                self?.synchronizeSwitch()
            }
        }
        source.resume()
        switchWatch = source
    }

    private func synchronizeSwitch() {
        let enabled = switchFile.isEnabled
        guard enabled != observedSwitch else { return }
        observedSwitch = enabled
        if enabled {
            guard listener == nil else { return }
            do { startListening(try makeListener()) }
            catch { Self.log.error("channel_listen_failed") }
        } else if state.isEnabled {
            stopListening(because: .agentsOff)
        }
    }

    private func makeListener() throws -> ChannelListener {
        try ChannelListener(path: ChannelSocket.path(in: container)) {
            Self.log.notice("\($0, privacy: .public)")
        }
    }

    private func startListening(_ listener: ChannelListener) {
        self.listener = listener
        state.isEnabled = true
        acceptTask = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    let channel = try await listener.accept()
                    guard let self, self.listener === listener, self.isSwitchEnabled else {
                        channel.close()
                        return
                    }
                    self.accept(channel)
                } catch ChannelSocketError.wrongPeer {
                    continue
                } catch {
                    guard let self, self.listener === listener else { return }
                    self.stopListening(because: .appUnreachable)
                    return
                }
            }
        }
    }

    private func stopListening(because reason: AgentCode) {
        state.isEnabled = false
        listener?.close()
        listener = nil
        acceptTask?.cancel()
        acceptTask = nil
        for connection in Set(peers.keys).union(state.connections.keys) {
            disconnect(connection, because: reason)
        }
    }

    private func accept(_ channel: ChannelConnection) {
        guard peers.count < 16 else { channel.close(); return }
        let id = UUID()
        let peer = Peer(channel)
        peers[id] = peer
        peer.reader = Task { [weak self] in
            defer {
                peer.cancelAll()
                peer.channel.close()
                self?.state.end(id, because: .appUnreachable)
                self?.state.connections[id] = nil
                self?.peers[id] = nil
            }
            do {
                let host = try await ChannelBootstrap.server(on: channel)
                guard !peer.ending, let self, self.isSwitchEnabled else { return }
                self.state.connect(hostName: host, id: id)
                while let packet = try await channel.receive() {
                    guard !peer.ending else { break }
                    switch packet.message {
                    case .call(let call) where peer.calls[call.id] == nil:
                        self.begin(call, from: id, peer: peer)
                    case .cancel(let request):
                        peer.calls.removeValue(forKey: request)?.cancel()
                    default:
                        return
                    }
                }
            } catch {
                return
            }
        }
    }

    private func begin(_ call: AgentCall, from id: UUID, peer: Peer) {
        guard peer.calls.count < 8 else { disconnect(id, because: .busy); return }
        refreshOpening()
        guard !peer.ending else { return }
        let request = Request()
        peer.calls[call.id] = request
        request.task = Task { [weak self] in
            defer {
                if peer.calls[call.id] === request { peer.calls[call.id] = nil }
                request.progress?.cancel()
            }
            guard let self else { return }
            let result = await self.dispatch(call, from: id, authorized: { request.opening = $0 }) { completed, total in
                guard request.progress == nil else { return }
                request.progress = Task {
                    defer { request.progress = nil }
                    let packet = ChannelPacket(.progress(id: call.id, completed: completed, total: total))
                    await self.write(packet, from: id, call: call.id, request: request, on: peer.channel)
                }
            }
            if let result {
                let packet = ChannelPacket(replyTo: call.id, result: result)
                await self.write(packet, from: id, call: call.id, request: request, on: peer.channel)
            }
        }
    }

    private func write(_ packet: ChannelPacket, from id: UUID, call: UUID, request: Request,
                       on channel: ChannelConnection) async {
        let shouldRelease: @Sendable () -> Bool = { [weak self] in
            DispatchQueue.main.sync {
                guard let self, self.peers[id]?.calls[call] === request, self.isSwitchEnabled else { return false }
                if let opening = request.opening {
                    return (try? self.checkAccess(id, opening: opening, access: .details)) != nil
                }
                return true
            }
        }
        do {
            try await channel.send(packet, if: shouldRelease)
        } catch ChannelSocketError.releaseRefused {
            return
        } catch is CancellationError {
            return
        } catch ChannelFramingError.tooLarge {
            let refused = ChannelPacket(replyTo: call, result: AgentResultBuilder.error(.tooLarge))
            try? await channel.send(refused, if: shouldRelease)
        } catch {
            channel.close()
        }
    }

    @MainActor
    private final class Peer {
        let channel: ChannelConnection
        var reader: Task<Void, Never>?
        var ending = false
        var calls: [UUID: Request] = [:]

        init(_ channel: ChannelConnection) { self.channel = channel }

        func cancelAll() {
            for call in calls.values { call.cancel() }
            calls.removeAll()
        }
    }

    @MainActor
    private final class Request {
        var opening: UUID?
        var task: Task<Void, Never>?
        var progress: Task<Void, Never>?

        func cancel() {
            task?.cancel()
            progress?.cancel()
        }
    }
}
