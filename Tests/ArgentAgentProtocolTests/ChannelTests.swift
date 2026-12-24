@testable import ArgentAgent
import Darwin
import Dispatch
import Foundation
import Synchronization
import Testing

struct ChannelTests {
    @Test func roundTripsPicturesAndExactNumbers() async throws {
        let directory = try socketDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let listener = try ChannelListener(path: ChannelSocket.path(in: directory))
        defer { listener.close() }
        let client = try ChannelSocket.connect(to: listener.path)
        let server = try await listener.accept()
        defer { client.close(); server.close() }

        let stamp = BuildStamp("from the test build")
        async let name = ChannelBootstrap.server(on: server, stamp: stamp)
        try await ChannelBootstrap.client(on: client, stamp: stamp, hostName: "fixture host")
        let receivedName = try await name
        #expect(receivedName == "fixture host")

        let number = 100_000_000_000_000_016.0
        let call = AgentCall(tool: "picture", arguments: ["value": .number(number), "integer": .integer(.max)])
        let picture = Data((0..<300_000).map { UInt8(truncatingIfNeeded: $0) })
        let result = AgentToolResult(pictures: [picture, Data([0xff, 0xd9])])
        let reply = ChannelPacket(replyTo: call.id, result: result)
        try await client.send(.call(call))
        let inbound = try await server.receive()
        let message = try #require(inbound?.message)
        guard case .call(let decoded) = message, case .number(let decodedNumber) = decoded.arguments["value"] else {
            Issue.record("The call changed the value's numeric type")
            return
        }
        #expect(decodedNumber.bitPattern == number.bitPattern)
        #expect(decoded == call)

        async let sent: Void = server.send(reply)
        #expect(try await client.receive() == reply)
        try await sent
    }

    @Test func refusesTruncationOversizeMalformedHeadersAndVersions() throws {
        let reply = ChannelPacket(replyTo: UUID(), result: AgentToolResult(pictures: [Data([0, 1, 2])]))
        let bytes = try ChannelFraming.encode(reply)
        for end in 0..<bytes.count {
            #expect(throws: ChannelFramingError.truncated) {
                _ = try ChannelFraming.decode(Data(bytes.prefix(end)))
            }
        }

        var futureVersion = bytes
        futureVersion[0] = ChannelFraming.version + 1
        #expect(throws: ChannelFramingError.unsupportedVersion(ChannelFraming.version + 1)) {
            _ = try ChannelFraming.decode(futureVersion)
        }
        #expect(throws: ChannelFramingError.tooLarge) {
            _ = try ChannelFraming.decode(frame("{}", bodyBytes: ChannelFraming.maxFrameBytes + 1))
        }
        #expect(throws: ChannelFramingError.tooLarge) {
            _ = try ChannelFraming.decode(frame("{}", headerBytes: ChannelFraming.maxHeaderBytes + 1))
        }
        #expect(throws: ChannelFramingError.invalidHeader) { _ = try ChannelFraming.decode(frame("{")) }
        #expect(throws: ChannelFramingError.invalidHeader) {
            let aliases = """
            {"call":{"id":"00000000-0000-4000-8000-000000000000","tool":"test","arguments":[
            {"name":"é","value":{"null":{}}},{"name":"e\u{0301}","value":{"integer":{"_0":1}}}]}}
            """
            _ = try ChannelFraming.decode(frame(aliases))
        }
        #expect(throws: ChannelFramingError.invalidPictures) {
            _ = try ChannelFraming.encode(ChannelPacket(.cancel(id: UUID()), pictures: [Data([1])]))
        }
        #expect(throws: ChannelFramingError.invalidPictures) {
            _ = try ChannelFraming.encode(ChannelPacket(replyTo: UUID(), result: AgentToolResult(pictures: [Data()])))
        }
        #expect(throws: ChannelFramingError.tooLarge) {
            let picture = Data(count: ChannelFraming.maxPictureBytes + 1)
            _ = try ChannelFraming.encode(ChannelPacket(replyTo: UUID(), result: AgentToolResult(pictures: [picture])))
        }
        #expect(throws: ChannelFramingError.invalidPictures) {
            let header = """
            {"reply":{"id":"00000000-0000-4000-8000-000000000000","fields":[],"pictureLengths":[4]}}
            """
            _ = try ChannelFraming.decode(frame(header))
        }
    }

    @Test func recoversAStaleSocketAndPreservesAWorkingListenerAndARegularFile() throws {
        let directory = try socketDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = ChannelSocket.path(in: directory)
        try leaveStaleSocket(at: path)
        let listener = try ChannelListener(path: path)
        defer { listener.close() }
        var info = stat()
        try #require(lstat(path, &info) == 0)
        #expect(info.st_mode & 0o777 == 0o600)
        #expect(throws: ChannelSocketError.pathInUse) { _ = try ChannelListener(path: path) }
        let client = try ChannelSocket.connect(to: path)
        client.close()

        listener.close()
        #expect(throws: ChannelSocketError.system(operation: "connect", code: ENOENT)) {
            _ = try ChannelSocket.connect(to: path)
        }
        let sentinel = Data("keep me".utf8)
        try sentinel.write(to: URL(fileURLWithPath: path))
        #expect(throws: ChannelSocketError.pathInUse) { _ = try ChannelListener(path: path) }
        #expect(try Data(contentsOf: URL(fileURLWithPath: path)) == sentinel)
    }

    @Test func countsUTF8BytesBeforeBindingOrConnecting() throws {
        let directory = try socketDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let root = directory.path + "/"
        let remaining = ChannelSocket.maximumPathBytes - root.utf8.count
        let exact = root + String(repeating: "é", count: remaining / 2) + String(repeating: "x", count: remaining % 2)
        let listener = try ChannelListener(path: exact)
        defer { listener.close() }
        #expect(exact.utf8.count == 104)
        let client = try ChannelSocket.connect(to: exact)
        client.close()
        let refused = ChannelSocketError.pathTooLong(bytes: 105, maximum: 104)
        #expect(throws: refused) { _ = try ChannelListener(path: exact + "x") }
        #expect(throws: refused) { _ = try ChannelSocket.connect(to: exact + "x") }
    }

    @Test func mismatchFailsDuringBootstrap() async throws {
        let directory = try socketDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let listener = try ChannelListener(path: ChannelSocket.path(in: directory))
        defer { listener.close() }
        let client = try ChannelSocket.connect(to: listener.path)
        let server = try await listener.accept()
        defer { client.close(); server.close() }
        let bootstrap = Task { try await ChannelBootstrap.server(on: server, stamp: BuildStamp("new")) }
        await #expect(throws: AgentCode.bridgeOutdated) {
            try await ChannelBootstrap.client(on: client, stamp: BuildStamp("old"))
        }
        await #expect(throws: AgentCode.bridgeOutdated) { _ = try await bootstrap.value }
        await #expect(throws: ChannelSocketError.closed) { try await client.send(.call(AgentCall(tool: "status"))) }
    }

    @Test func aSilentPeerCannotHoldBootstrapOpen() async throws {
        let directory = try socketDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let listener = try ChannelListener(path: ChannelSocket.path(in: directory))
        defer { listener.close() }
        let client = try ChannelSocket.connect(to: listener.path)
        let server = try await listener.accept()
        defer { client.close(); server.close() }
        await #expect(throws: ChannelBootstrapError.timedOut) {
            _ = try await ChannelBootstrap.server(on: server, timeout: .milliseconds(20))
        }
        #expect(try await client.receive() == nil)
    }

    @Test func listenerCanEndAccessWithACallInFlight() async throws {
        let directory = try socketDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let listener = try ChannelListener(path: ChannelSocket.path(in: directory))
        defer { listener.close() }
        let client = try ChannelSocket.connect(to: listener.path)
        let server = try await listener.accept()
        defer { client.close(); server.close() }
        let call = AgentCall(tool: "hold")
        try await client.send(.call(call))
        #expect(try await server.receive()?.message == .call(call))
        try await server.endAccess()
        #expect(try await client.receive()?.message == .accessEnded(code: .notAllowed))
        #expect(try await client.receive() == nil)
        await #expect(throws: ChannelSocketError.closed) {
            try await server.send(ChannelPacket(replyTo: call.id, result: AgentToolResult()))
        }
    }

    @Test func aCallSentAsAccessEndsLeavesTheReasonToBeRead() async throws {
        let directory = try socketDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let listener = try ChannelListener(path: ChannelSocket.path(in: directory))
        defer { listener.close() }
        let client = try ChannelSocket.connect(to: listener.path)
        let server = try await listener.accept()
        defer { client.close(); server.close() }
        try await server.endAccess(.rollChanged)
        await #expect(throws: ChannelSocketError.peerClosed) {
            try await client.send(.call(AgentCall(tool: "status")))
        }
        #expect(try await client.receive()?.message == .accessEnded(code: .rollChanged))
        #expect(try await client.receive() == nil)
    }

    @Test(.timeLimit(.minutes(1))) func aRevokedQueuedReplyWritesNoBytes() async throws {
        let directory = try socketDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let listener = try ChannelListener(path: ChannelSocket.path(in: directory))
        defer { listener.close() }
        let client = try ChannelSocket.connect(to: listener.path)
        let server = try await listener.accept()
        defer { client.close(); server.close() }

        let first = ChannelPacket(replyTo: UUID(), result: AgentToolResult())
        let revoked = ChannelPacket(replyTo: UUID(), result: AgentToolResult(pictures: [Data([0xff, 0xd8])]))
        let last = ChannelPacket(replyTo: UUID(), result: AgentToolResult(code: .notAllowed))
        let mayRelease = Mutex(true)
        let gate = DispatchSemaphore(value: 0)
        let reachedWriter = AsyncStream<Void>.makeStream()
        let firstSend = Task {
            defer { reachedWriter.continuation.finish() }
            try await server.send(first, if: {
                reachedWriter.continuation.yield(())
                return gate.wait(timeout: .now() + .seconds(20)) == .success
            })
        }
        var writerEvents = reachedWriter.stream.makeAsyncIterator()
        guard await writerEvents.next() != nil else {
            try await firstSend.value
            Issue.record("The first reply never reached the writer")
            return
        }
        let reserved = server.queuedWriteBytes
        let secondSend = Task { try await server.send(revoked, if: { mayRelease.withLock { $0 } }) }
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(10)
        while server.queuedWriteBytes <= reserved && clock.now < deadline {
            try await clock.sleep(for: .milliseconds(1))
        }
        let secondWasQueued = server.queuedWriteBytes > reserved
        mayRelease.withLock { $0 = false }
        gate.signal()

        #expect(secondWasQueued)
        try await firstSend.value
        await #expect(throws: ChannelSocketError.releaseRefused) { try await secondSend.value }
        try await server.send(last)
        #expect(try await client.receive() == first)
        #expect(try await client.receive() == last)
    }

    @Test func switchDefaultsOffAndPublishesAnOwnerOnlyFile() throws {
        let container = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: container, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: container) }
        let setting = AgentSwitchFile(container: container)

        #expect(!setting.isEnabled)
        try setting.setEnabled(true)
        #expect(setting.isEnabled)
        try #require(chmod(setting.url.path, 0) == 0)
        #expect(!setting.isEnabled)
        try setting.setEnabled(false)
        #expect(!setting.isEnabled)
        try setting.setEnabled(true)
        #expect(setting.isEnabled)
        var info = stat()
        try #require(lstat(setting.url.path, &info) == 0)
        #expect(info.st_mode & 0o777 == 0o600)

        try Data("10".utf8).write(to: setting.url)
        #expect(!setting.isEnabled)
        try FileManager.default.removeItem(at: setting.url)
        let substitute = container.appendingPathComponent("substitute")
        try Data("1".utf8).write(to: substitute)
        try FileManager.default.createSymbolicLink(at: setting.url, withDestinationURL: substitute)
        #expect(!setting.isEnabled)
    }

    private func socketDirectory() throws -> URL {
        var name = Array("/tmp/argent-channel.XXXXXX".utf8CString)
        guard mkdtemp(&name) != nil else { throw POSIXError(.EIO) }
        return name.withUnsafeBufferPointer { URL(fileURLWithFileSystemRepresentation: $0.baseAddress!, isDirectory: true, relativeTo: nil) }
    }

    private func frame(_ header: String, bodyBytes: Int? = nil, headerBytes: Int? = nil) -> Data {
        var bytes = Data([ChannelFraming.version])
        for length in [bodyBytes ?? header.utf8.count, headerBytes ?? header.utf8.count] {
            var networkLength = UInt32(length).bigEndian
            withUnsafeBytes(of: &networkLength) { bytes.append(contentsOf: $0) }
        }
        bytes.append(contentsOf: header.utf8)
        return bytes
    }

    private func leaveStaleSocket(at path: String) throws {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        try #require(fd >= 0)
        defer { Darwin.close(fd) }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout.offset(of: \sockaddr_un.sun_path)! + path.utf8.count)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path.utf8) }
        let length = socklen_t(address.sun_len)
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, length) }
        }
        try #require(result == 0)
    }
}
