@testable import ArgentAgent
import Darwin
import Dispatch
import Foundation
import Synchronization
import Testing

struct ChannelTests {
    @Test func aRevokedQueuedReplyWritesNoBytes() async throws {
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
            try await server.send(first, if: {
                reachedWriter.continuation.yield(())
                return gate.wait(timeout: .now() + .seconds(5)) == .success
            })
        }
        var writerEvents = reachedWriter.stream.makeAsyncIterator()
        _ = await writerEvents.next()
        let reserved = server.queuedWriteBytes
        let secondSend = Task { try await server.send(revoked, if: { mayRelease.withLock { $0 } }) }
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(2)
        while server.queuedWriteBytes <= reserved && clock.now < deadline { await Task.yield() }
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
}
