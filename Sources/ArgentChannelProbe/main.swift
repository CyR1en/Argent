import ArgentAgent
import Darwin
import Dispatch
import Foundation

private let fixturePicture = Data((0..<300_000).map { UInt8(truncatingIfNeeded: $0) })

private enum ProbeError: Error {
    case usage
    case unexpectedReply
}

private struct Options {
    let command: String
    var argument: String?
    var path = ChannelSocket.path()
    var stamp = BuildStamp.current
    var hostName: String?
    var arguments: AgentObject = [:]
    var count = 1

    init(_ arguments: [String]) throws {
        var arguments = ArraySlice(arguments)
        guard let command = arguments.popFirst() else { throw ProbeError.usage }
        self.command = command
        if let value = arguments.first, !value.hasPrefix("--") { argument = arguments.popFirst() }
        while let option = arguments.popFirst() {
            guard let value = arguments.popFirst() else { throw ProbeError.usage }
            switch option {
            case "--socket": path = value
            case "--stamp": stamp = BuildStamp(value)
            case "--host-name": hostName = value
            case "--arguments": self.arguments = try JSONDecoder().decode(AgentObject.self, from: Data(value.utf8))
            case "--count":
                guard let count = Int(value), count > 0 else { throw ProbeError.usage }
                self.count = count
            default: throw ProbeError.usage
            }
        }
    }
}

private actor ProbeSession {
    let connection: ChannelConnection
    var calls: [UUID: Task<Void, Never>] = [:]

    init(_ connection: ChannelConnection) { self.connection = connection }

    func run(stamp: BuildStamp) async {
        defer {
            calls.values.forEach { $0.cancel() }
            connection.close()
        }
        do {
            _ = try await ChannelBootstrap.server(on: connection, stamp: stamp)
            while let packet = try await connection.receive() {
                switch packet.message {
                case .call(let call) where call.tool == "revoke":
                    calls.values.forEach { $0.cancel() }
                    try await connection.endAccess()
                    return
                case .call(let call):
                    guard calls[call.id] == nil else { throw ChannelBootstrapError.unexpectedMessage }
                    calls[call.id] = Task { await reply(to: call) }
                case .cancel(let id):
                    calls[id]?.cancel()
                default:
                    throw ChannelBootstrapError.unexpectedMessage
                }
            }
        } catch {
            log("channel refused \(describe(error))")
        }
    }

    private func reply(to call: AgentCall) async {
        defer { calls[call.id] = nil }
        do {
            if call.tool == "hold" {
                try await connection.send(.progress(id: call.id, completed: 0, total: nil))
                try await Task.sleep(for: .seconds(3))
            }
            try Task.checkCancellation()
            let pictures = call.tool == "picture" ? [fixturePicture] : []
            let result = AgentToolResult(fields: ["tool": .string(call.tool), "arguments": .object(call.arguments)],
                                         pictures: pictures)
            try await connection.send(ChannelPacket(replyTo: call.id, result: result))
        } catch is CancellationError {
            log("handler cancelled")
        } catch {
            connection.close()
        }
    }
}

private struct ProbeReply: Encodable {
    let fields: AgentObject
    let code: AgentCode?
    let pictureBytes: [Int]
    let elapsedMS: Double
}

private func serve(_ options: Options) async throws {
    let listener = try ChannelListener(path: options.path, log: log)
    defer { listener.close() }
    signal(SIGTERM, SIG_IGN)
    signal(SIGINT, SIG_IGN)
    let signals = [SIGTERM, SIGINT].map { number in
        let source = DispatchSource.makeSignalSource(signal: number, queue: .global())
        source.setEventHandler { listener.close() }
        source.resume()
        return source
    }
    defer { signals.forEach { $0.cancel() } }
    do {
        while true {
            let peer = try await listener.accept()
            Task { await ProbeSession(peer).run(stamp: options.stamp) }
        }
    } catch ChannelSocketError.closed {
        return
    }
}

private func call(_ tool: String, options: Options) async throws {
    let closesConnection = tool == "revoke"
    for _ in 0..<(closesConnection ? options.count : 1) {
        let connection = try ChannelSocket.connect(to: options.path)
        defer { connection.close() }
        try await ChannelBootstrap.client(on: connection, stamp: options.stamp, hostName: options.hostName)
        try await call(tool, arguments: options.arguments, count: closesConnection ? 1 : options.count, on: connection)
    }
}

private func call(_ tool: String, arguments: AgentObject, count: Int, on connection: ChannelConnection) async throws {
    let clock = ContinuousClock()
    requests: for _ in 0..<count {
        let control = tool == "cancel" || tool == "revoke"
        let request = AgentCall(tool: control ? "hold" : tool, arguments: arguments)
        let start = clock.now
        try await connection.send(.call(request))
        if control {
            guard case .progress(let id, _, _) = try await connection.receive()?.message, id == request.id else {
                throw ProbeError.unexpectedReply
            }
            if tool == "revoke" {
                try await connection.send(.call(AgentCall(tool: "revoke")))
                guard case .accessEnded(let code) = try await connection.receive()?.message,
                      try await connection.receive() == nil else { throw ProbeError.unexpectedReply }
                output("access ended \(code.rawValue)")
                continue
            }
            try await connection.send(.cancel(id: request.id))
            let barrier = AgentCall(tool: "barrier")
            try await connection.send(.call(barrier))
            guard case .reply(let id, _, _, _) = try await connection.receive()?.message, id == barrier.id else {
                throw ProbeError.unexpectedReply
            }
            try await Task.sleep(for: .seconds(4))
            let check = AgentCall(tool: "barrier")
            try await connection.send(.call(check))
            guard case .reply(let id, _, _, _) = try await connection.receive()?.message, id == check.id else {
                throw ProbeError.unexpectedReply
            }
            output("call cancelled")
            continue
        }
        while let packet = try await connection.receive() {
            switch packet.message {
            case .accessEnded(let code):
                throw code
            case .progress(let id, _, _) where id == request.id:
                continue
            case .reply(let id, let fields, let code, let lengths) where id == request.id:
                if tool == "picture", packet.pictures != [fixturePicture] { throw ProbeError.unexpectedReply }
                let elapsed = (clock.now - start).components
                let ms = Double(elapsed.seconds) * 1_000 + Double(elapsed.attoseconds) / 1e15
                let reply = ProbeReply(fields: fields, code: code, pictureBytes: lengths, elapsedMS: ms)
                output(String(decoding: try JSONEncoder().encode(reply), as: UTF8.self))
                continue requests
            default:
                throw ProbeError.unexpectedReply
            }
        }
        throw AgentCode.appUnreachable
    }
}

// The SPI is used only by the fixture binary to confirm how macOS launched each mode.
private func sandboxStatus() -> Int32 {
    typealias Check = @convention(c) (pid_t, UnsafePointer<CChar>?, Int32) -> Int32
    guard let handle = dlopen(nil, RTLD_LAZY) else { return -1 }
    defer { dlclose(handle) }
    guard let symbol = dlsym(handle, "sandbox_check") else { return -1 }
    return unsafeBitCast(symbol, to: Check.self)(getpid(), nil, 0)
}

private func describe(_ error: any Error) -> String {
    if let code = error as? AgentCode { return code.rawValue }
    return String(describing: error)
}

private func log(_ line: String) { FileHandle.standardError.write(Data((line + "\n").utf8)) }
private func output(_ line: String) { FileHandle.standardOutput.write(Data((line + "\n").utf8)) }

do {
    let options = try Options(Array(CommandLine.arguments.dropFirst()))
    switch options.command {
    case "serve", "call":
        log("mode=\(options.command) sandbox=\(sandboxStatus()) home=\(NSHomeDirectory()) stamp=\(options.stamp.value)")
        if options.command == "serve" {
            try await serve(options)
        } else if let tool = options.argument {
            try await call(tool, options: options)
        } else {
            throw ProbeError.usage
        }
    case "path":
        output("\(options.path) path_bytes=\(options.path.utf8.count)")
    case "switch":
        let setting = AgentSwitchFile()
        switch options.argument {
        case "on": try setting.setEnabled(true)
        case "off": try setting.setEnabled(false)
        case nil: break
        default: throw ProbeError.usage
        }
        output(setting.isEnabled ? "on" : "off")
    default:
        throw ProbeError.usage
    }
} catch ProbeError.usage {
    log("usage: argent-channel-probe serve | call TOOL | path | switch [on|off]")
    log("options: --socket PATH --stamp STAMP --host-name NAME --arguments JSON --count N")
    exit(EX_USAGE)
} catch {
    log(describe(error))
    exit(EX_UNAVAILABLE)
}
