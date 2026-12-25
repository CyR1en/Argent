import Foundation

public protocol AgentBackend: Sendable {
    func call(_ call: AgentCall, clientName: String?,
              progress: @escaping @Sendable (_ completed: Double, _ total: Double?) async -> Void) async -> AgentToolResult
}

public struct MCPServer: Sendable {
    private let backend: any AgentBackend
    private let stage: AgentStage
    private let tools: [ToolDescriptor]
    private let instructions: String?
    private let serverInfo: AgentObject

    public init(backend: any AgentBackend, version: String, name: String = "Argent",
                stage: AgentStage = AgentCatalogue.activeStage) {
        self.init(backend: backend, version: version, name: name, stage: stage,
                  tools: AgentCatalogue.tools(at: stage), instructions: AgentCatalogue.instructions(for: stage))
    }

    init(backend: any AgentBackend, version: String, name: String = "Argent", stage: AgentStage,
         tools: [ToolDescriptor], instructions: String? = nil) {
        self.backend = backend
        self.stage = stage
        self.tools = tools
        self.instructions = instructions
        self.serverInfo = ["name": .string(name), "version": .string(version)]
    }

    public func run(input: FileHandle = .standardInput, output: FileHandle = .standardOutput) async throws {
        let outputFD = output.fileDescriptor
        let flags = fcntl(outputFD, F_GETFL)
        guard flags != -1, fcntl(outputFD, F_SETFL, flags | O_NONBLOCK) != -1 else { throw Self.ioError() }
        defer { _ = fcntl(outputFD, F_SETFL, flags) }
        let noSignal = fcntl(outputFD, F_GETNOSIGPIPE)
        _ = fcntl(outputFD, F_SETNOSIGPIPE, 1)
        defer {
            if noSignal != -1 { _ = fcntl(outputFD, F_SETNOSIGPIPE, noSignal) }
        }

        let session = Session(server: self, outputFD: outputFD)
        let reader = DispatchQueue(label: "camera.argent.mcp.stdin")
        let inputFD = input.fileDescriptor
        do {
            while !Task.isCancelled, await session.isReading {
                let data = try await withCheckedThrowingContinuation { continuation in
                    reader.async {
                        continuation.resume(with: Result { try Self.read(inputFD) })
                    }
                }
                if let data {
                    if data.isEmpty { break }
                    await session.receive(data)
                }
            }
            await session.endInput()
        } catch {
            await session.endInput()
            throw error
        }
    }

    private static func read(_ fd: Int32) throws -> Data? {
        var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        let ready = poll(&descriptor, 1, 100)
        if ready == 0 || (ready < 0 && errno == EINTR) { return nil }
        guard ready > 0 else { throw ioError() }
        var bytes = Data(count: 16 * 1024)
        let count = bytes.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
        if count < 0 && (errno == EINTR || errno == EAGAIN) { return nil }
        guard count >= 0 else { throw ioError() }
        bytes.count = count
        return bytes
    }

    private static func ioError() -> POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
}

private extension MCPServer {
    actor Session {
        private static let maximumLine = 256 * 1024
        /// The calls the app has at once. The rest wait here, where a call's time does not run yet, since the previews are made one
        /// at a time.
        private static let maximumWorkers = 4
        private static let maximumCalls = 64
        private static let maximumPictureBytes = 2 * 1024 * 1024
        private static let maximumStructuredBytes = 256 * 1024
        private static let maximumFrame = 3 * 1024 * 1024
        private static let maximumOutputBytes = maximumWorkers * maximumFrame
        private static let maximumOutputFrames = 64

        private struct ActiveCall {
            let call: AgentCall
            let clientName: String?
            let era: MCPEra
            let token: MCPID?
            var lastProgress: Double?
            var lastProgressTime: ContinuousClock.Instant?

            var callID: UUID { call.id }
        }

        private struct OutputFrame {
            let bytes: Data
            let callID: UUID?
            let finalID: MCPID?
            var offset = 0
        }

        private enum ToolEncodingError: Error {
            case pictures, text, frame

            var fields: AgentObject {
                switch self {
                case .pictures:
                    ["field": .string("picture_bytes"), "limit": .integer(Int64(Session.maximumPictureBytes)),
                     "next": .string("Request fewer or smaller images.")]
                case .text:
                    ["field": .string("text_bytes"), "limit": .integer(Int64(Session.maximumStructuredBytes)),
                     "next": .string("Request fewer items or a smaller result.")]
                case .frame:
                    ["field": .string("text_bytes"), "limit": .integer(Int64(Session.maximumFrame)),
                     "next": .string("Request fewer items or smaller images to fit the encoded reply limit.")]
                }
            }
        }

        private let server: MCPServer
        private let outputFD: Int32
        private let catalogue: AgentValue
        private let schemas: [String: AgentObject]
        private let encoder: JSONEncoder
        private var negotiation = MCPEraNegotiation()
        private var inputLine = Data()
        private var discardingLine = false
        private var calls: [MCPID: ActiveCall] = [:]
        /// The calls not started yet, in the order they came.
        private var waiting: [MCPID] = []
        private var workers: [UUID: Task<Void, Never>] = [:]
        private var output: [OutputFrame] = []
        private var outputBytes = 0
        private var retryWrite: Task<Void, Never>?
        private var drainDeadline: ContinuousClock.Instant?
        private var closed = false

        init(server: MCPServer, outputFD: Int32) {
            self.server = server
            self.outputFD = outputFD
            self.schemas = Dictionary(uniqueKeysWithValues: server.tools.map { ($0.name, $0.inputSchema.json(at: server.stage)) })
            self.catalogue = .array(server.tools.map { tool in
                .object(["name": .string(tool.name), "description": .string(tool.description),
                         "inputSchema": .object(tool.inputSchema.listedJSON(at: server.stage)), "annotations": .object(tool.annotations)])
            })
            self.encoder = JSONEncoder()
            self.encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        }

        var isReading: Bool { !closed && drainDeadline == nil }

        func receive(_ bytes: Data) {
            var start = bytes.startIndex
            while start < bytes.endIndex && isReading {
                let newline = bytes[start...].firstIndex(of: 0x0a)
                let end = newline ?? bytes.endIndex
                if !discardingLine {
                    if inputLine.count + end - start <= Self.maximumLine {
                        inputLine.append(contentsOf: bytes[start..<end])
                    } else {
                        inputLine.removeAll(keepingCapacity: true)
                        discardingLine = true
                        send(MCPError(-32600, "Request exceeds the line size limit").reply(to: nil))
                    }
                }
                guard let newline else { break }
                if !discardingLine { receiveLine(inputLine) }
                inputLine.removeAll(keepingCapacity: true)
                discardingLine = false
                start = newline + 1
            }
        }

        func endInput() async {
            if isReading {
                if !discardingLine && !inputLine.isEmpty { receiveLine(inputLine) }
                beginDrain()
            }
            while !closed && !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(10))
                flush()
            }
            if !closed { close() }
        }

        private func receiveLine(_ line: Data) {
            switch MCPMessage.decode(line) {
            case .ignore: break
            case .error(let id, let error):
                if id.map(isAvailable) ?? true { send(error.reply(to: id), finalID: id) }
            case .message(let message):
                if let id = message.id {
                    if isAvailable(id) { request(message, id: id) }
                } else {
                    notify(message)
                }
            }
        }

        private func isAvailable(_ id: MCPID) -> Bool {
            calls[id] == nil && !output.contains { $0.finalID == id }
        }

        private func request(_ message: MCPMessage, id: MCPID) {
            do throws(MCPError) {
                let (era, clientName) = try negotiation.context(for: message)
                let token = MCPID(message.meta["progressToken"])
                if message.meta["progressToken"] != nil && token == nil {
                    throw .invalidParams("Invalid progress token")
                }
                switch message.method {
                case "server/discover":
                    var fields = MCPEra.cache
                    fields["supportedVersions"] = .array(MCPEra.supportedVersions)
                    fields["capabilities"] = MCPEra.capabilities
                    fields["instructions"] = server.instructions.map(AgentValue.string)
                    reply(fields, to: id, era: era)
                case "initialize" where era != .modern:
                    let chosen = try negotiation.initialize(message.params)
                    var fields: AgentObject = ["protocolVersion": .string(chosen.rawValue),
                                               "capabilities": MCPEra.capabilities,
                                               "serverInfo": .object(server.serverInfo)]
                    fields["instructions"] = server.instructions.map(AgentValue.string)
                    reply(fields, to: id, era: chosen)
                case "ping" where era != .modern:
                    reply([:], to: id, era: era)
                case "tools/list":
                    guard message.params["cursor"] == nil else { throw .invalidParams("Unknown cursor") }
                    var fields = era == .modern ? MCPEra.cache : [:]
                    fields["tools"] = catalogue
                    reply(fields, to: id, era: era)
                case "tools/call":
                    try startCall(message.params, id: id, era: era, clientName: clientName, token: token)
                default:
                    throw .methodNotFound
                }
            } catch {
                send(error.reply(to: id), finalID: id)
            }
        }

        private func notify(_ message: MCPMessage) {
            switch message.method {
            case "notifications/initialized":
                negotiation.initialized()
            case "notifications/cancelled":
                let reason = message.params["reason"]
                guard let id = MCPID(message.params["requestId"]), reason == nil || reason?.string != nil,
                      let call = calls.removeValue(forKey: id) else { return }
                waiting.removeAll { $0 == id }
                workers[call.callID]?.cancel()
                discardOutput(for: call.callID)
                startWaiting()
            default:
                break
            }
        }

        private func startCall(_ params: AgentObject, id: MCPID, era: MCPEra,
                               clientName: String?, token: MCPID?) throws(MCPError) {
            guard let name = params["name"]?.string, let schema = schemas[name] else {
                throw .invalidParams("Unknown tool")
            }
            let arguments = params["arguments"]?.object
            guard params["arguments"] == nil || arguments != nil else {
                throw .invalidParams("Expected object arguments")
            }
            if var violation = MCPValidation.validate(.object(arguments ?? [:]), against: schema) {
                let tool = server.tools.first { $0.name == name }
                // The list shows a field that does not go with the others, so its name alone would say nothing.
                let isListed = tool?.inputSchema.properties?["\(violation.field.dropFirst("arguments.".count))"] != nil
                if violation.field == "arguments" || violation.namesForbiddenProperty && isListed { violation.rule = tool?.rule }
                reply(violation.result, to: id, era: era)
                return
            }
            if let token, calls.values.contains(where: { $0.token == token }) {
                throw .invalidParams("Progress token is already in use")
            }
            guard calls.count < Self.maximumCalls else {
                reply(AgentToolResult(fields: ["next": .string("Wait for an in-flight Argent call to finish, then try again.")],
                                      code: .appBusy), to: id, era: era)
                return
            }

            calls[id] = ActiveCall(call: AgentCall(tool: name, arguments: arguments ?? [:]), clientName: clientName, era: era, token: token)
            waiting.append(id)
            startWaiting()
        }

        /// Starts the calls there is a place for. A call keeps its place until its reply is written, so a host that reads slowly is
        /// not owed more replies than the output holds.
        private func startWaiting() {
            while isReading, let id = waiting.first, workers.count < Self.maximumWorkers,
                  calls.count - waiting.count < Self.maximumWorkers {
                waiting.removeFirst()
                guard let active = calls[id] else { continue }
                let call = active.call
                workers[call.id] = Task {
                    defer { startWaiting() }
                    guard !Task.isCancelled else {
                        workers.removeValue(forKey: call.id)
                        return
                    }
                    let result = await server.backend.call(call, clientName: active.clientName) { completed, total in
                        await self.progress(id: id, callID: call.id, completed: completed, total: total)
                    }
                    workers.removeValue(forKey: call.id)
                    guard calls[id]?.callID == call.id else { return }
                    reply(result, to: id, era: active.era, callID: call.id)
                    if result.code == .bridgeOutdated { beginDrain(keeping: call.id) }
                }
            }
        }

        private func progress(id: MCPID, callID: UUID, completed: Double, total: Double?) {
            guard var call = calls[id], call.callID == callID, let token = call.token,
                  workers[callID] != nil, completed.isFinite, completed >= 0,
                  total.map({ $0.isFinite && $0 >= completed }) ?? true else { return }
            let now = ContinuousClock.now
            if let previous = call.lastProgress, completed <= previous { return }
            if let previous = call.lastProgressTime, now - previous < .milliseconds(50) { return }
            if send(MCPMessage.progress(token, completed: completed, total: total), callID: callID, progress: true) {
                call.lastProgress = completed
                call.lastProgressTime = now
                calls[id] = call
            }
        }

        private func reply(_ fields: AgentObject, to id: MCPID, era: MCPEra, callID: UUID? = nil) {
            let body = era.result(fields, serverInfo: server.serverInfo)
            send(MCPMessage.result(body, to: id), callID: callID, finalID: id)
        }

        private func reply(_ result: AgentToolResult, to id: MCPID, era: MCPEra, callID: UUID? = nil) {
            do {
                let fields = try toolFields(result)
                let body = era.result(fields, serverInfo: server.serverInfo)
                let bytes = try encode(MCPMessage.result(body, to: id))
                guard bytes.count <= Self.maximumFrame else { throw ToolEncodingError.frame }
                queue(bytes, callID: callID, finalID: id)
                return
            } catch let limit as ToolEncodingError {
                let fallback = AgentToolResult(fields: limit.fields, code: .tooLarge)
                if let fields = try? toolFields(fallback) {
                    reply(fields, to: id, era: era, callID: callID)
                    return
                }
            } catch {}
            send(MCPError.internalError.reply(to: id), callID: callID, finalID: id)
        }

        private func toolFields(_ result: AgentToolResult) throws -> AgentObject {
            var fields = result.fields
            if let code = result.code { fields["code"] = .string(code.rawValue) }
            var pictureBytes = 0
            for picture in result.pictures {
                guard picture.count <= Self.maximumPictureBytes - pictureBytes else {
                    throw ToolEncodingError.pictures
                }
                pictureBytes += picture.count
            }
            let text = try encoder.encode(fields)
            guard text.count <= Self.maximumStructuredBytes else { throw ToolEncodingError.text }
            let pictures: [AgentValue] = result.pictures.map {
                .object(["type": .string("image"), "mimeType": .string("image/jpeg"),
                         "data": .string($0.base64EncodedString())])
            }
            var body: AgentObject = ["content": .array(pictures + [
                .object(["type": .string("text"), "text": .string(String(decoding: text, as: UTF8.self))])
            ]), "isError": .bool(result.code != nil)]
            if pictures.isEmpty { body["structuredContent"] = .object(fields) }
            return body
        }

        private func encode(_ message: AgentObject) throws -> Data {
            var bytes = try encoder.encode(message)
            bytes.append(0x0a)
            return bytes
        }

        @discardableResult
        private func send(_ message: AgentObject, callID: UUID? = nil, finalID: MCPID? = nil,
                          progress: Bool = false) -> Bool {
            guard let bytes = try? encode(message), bytes.count <= Self.maximumFrame else {
                if !progress { close() }
                return false
            }
            return queue(bytes, callID: callID, finalID: finalID, progress: progress)
        }

        @discardableResult
        private func queue(_ bytes: Data, callID: UUID?, finalID: MCPID?, progress: Bool = false) -> Bool {
            guard !closed else { return false }
            guard output.count < Self.maximumOutputFrames, outputBytes + bytes.count <= Self.maximumOutputBytes else {
                if !progress { close() }
                return false
            }
            output.append(OutputFrame(bytes: bytes, callID: callID, finalID: finalID))
            outputBytes += bytes.count
            flush()
            return !closed
        }

        private func discardOutput(for callID: UUID) {
            output.removeAll { $0.callID == callID && $0.offset == 0 }
            outputBytes = output.reduce(0) { $0 + $1.bytes.count }
        }

        private func flush() {
            guard !closed else { return }
            if let deadline = drainDeadline, ContinuousClock.now >= deadline { close(); return }
            while let frame = output.first {
                let count = frame.bytes.withUnsafeBytes { bytes in
                    Darwin.write(outputFD, bytes.baseAddress?.advanced(by: frame.offset), bytes.count - frame.offset)
                }
                if count < 0 && errno == EINTR { continue }
                if count < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) {
                    retryWriteSoon()
                    return
                }
                guard count > 0 else { close(); return }
                output[0].offset += count
                if output[0].offset == frame.bytes.count {
                    output.removeFirst()
                    outputBytes -= frame.bytes.count
                    if let id = frame.finalID, calls[id]?.callID == frame.callID {
                        calls.removeValue(forKey: id)
                        startWaiting()
                    }
                }
            }
            if drainDeadline != nil { close() }
        }

        private func retryWriteSoon() {
            guard retryWrite == nil else { return }
            retryWrite = Task {
                try? await Task.sleep(for: .milliseconds(10))
                retryWrite = nil
                flush()
            }
        }

        private func beginDrain(keeping callID: UUID? = nil) {
            guard !closed, drainDeadline == nil else { return }
            drainDeadline = .now + .milliseconds(250)
            for (id, call) in calls where call.callID != callID {
                workers[call.callID]?.cancel()
                discardOutput(for: call.callID)
                calls.removeValue(forKey: id)
            }
            waiting.removeAll()
            flush()
        }

        private func close() {
            closed = true
            retryWrite?.cancel()
            retryWrite = nil
            output.removeAll()
            calls.removeAll()
            waiting.removeAll()
            for worker in workers.values { worker.cancel() }
        }
    }
}
