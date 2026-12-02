import Darwin
import Dispatch
import Foundation
import Synchronization

public enum ChannelSocketError: Error, Equatable {
    case invalidPath
    case pathTooLong(bytes: Int, maximum: Int)
    case pathInUse
    case wrongPeer
    case closed
    case releaseRefused
    case writeQueueFull
    case system(operation: String, code: Int32)
}

public enum ChannelSocket {
    public static let maximumPathBytes = 104

    public static func path(in container: URL = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)) -> String {
        container.appendingPathComponent("m.sock").path
    }

    public static func connect(to path: String = path()) throws -> ChannelConnection {
        let address = try UnixAddress(path)
        let fd = try makeSocket()
        do {
            try address.connect(fd)
            try checkPeer(fd)
            return try ChannelConnection(fd)
        } catch {
            Darwin.close(fd)
            throw error
        }
    }
}

public final class ChannelListener: Sendable {
    public let path: String
    private let descriptor: SocketDescriptor
    private let identity: SocketIdentity
    private let wakeup: ListenerWakeup
    private let acceptQueue = DispatchQueue(label: "argent.channel.accept")
    private let closed = Mutex(false)

    public init(path: String = ChannelSocket.path(), log: (String) -> Void = { _ in }) throws {
        let address = try UnixAddress(path)
        let wakeup = try ListenerWakeup()
        let (fd, identity) = try withDirectoryLock(for: path) {
            try removeStaleSocket(path, address: address)
            let fd = try makeSocket()
            var ownedSocket: SocketIdentity?
            do {
                try setNonblocking(fd, true)
                try address.bind(fd)
                let identity = try SocketIdentity(at: path)
                ownedSocket = identity
                guard chmod(path, 0o600) == 0 else { throw systemError("chmod") }
                guard Darwin.listen(fd, 16) == 0 else { throw systemError("listen") }
                return (fd, identity)
            } catch {
                ownedSocket?.unlinkIfCurrent(path)
                Darwin.close(fd)
                throw error
            }
        }
        self.path = path
        self.identity = identity
        self.wakeup = wakeup
        descriptor = SocketDescriptor(fd)
        log("channel ready path_bytes=\(path.utf8.count)")
    }

    deinit { close() }

    public func close() {
        closed.withLock { closed in
            guard !closed else { return }
            closed = true
            try? withDirectoryLock(for: path) { identity.unlinkIfCurrent(path) }
            wakeup.signal()
            descriptor.close()
        }
    }

    public func accept() async throws -> ChannelConnection {
        try await withTaskCancellationHandler {
            try await perform(on: acceptQueue) {
                try self.descriptor.withDuplicate { listener in
                    while true {
                        try self.wakeup.wait(for: listener)
                        let fd = Darwin.accept(listener, nil, nil)
                        if fd < 0 && (errno == EINTR || errno == EAGAIN) { continue }
                        guard fd >= 0 else {
                            let error = systemError("accept")
                            if self.closed.withLock({ $0 }) { throw ChannelSocketError.closed }
                            throw error
                        }
                        do {
                            guard !self.closed.withLock({ $0 }) else { throw ChannelSocketError.closed }
                            try setCloseOnExec(fd)
                            try setNonblocking(fd, false)
                            try checkPeer(fd)
                            return try ChannelConnection(fd)
                        } catch {
                            Darwin.close(fd)
                            throw error
                        }
                    }
                }
            }
        } onCancel: {
            self.close()
        }
    }
}

private final class ListenerWakeup: Sendable {
    private let readEnd: Int32
    private let writeEnd: Int32

    init() throws {
        var ends: [Int32] = [-1, -1]
        guard pipe(&ends) == 0 else { throw systemError("pipe") }
        do {
            try setCloseOnExec(ends[0])
            try setCloseOnExec(ends[1])
        } catch {
            ends.forEach { Darwin.close($0) }
            throw error
        }
        readEnd = ends[0]
        writeEnd = ends[1]
    }

    deinit {
        Darwin.close(readEnd)
        Darwin.close(writeEnd)
    }

    // Darwin can leave accept blocked after shutdown on a listening Unix socket.
    func signal() {
        var byte: UInt8 = 1
        while Darwin.write(writeEnd, &byte, 1) < 0 && errno == EINTR {}
    }

    func wait(for listener: Int32) throws {
        var events = [pollfd(fd: listener, events: Int16(POLLIN), revents: 0),
                      pollfd(fd: readEnd, events: Int16(POLLIN), revents: 0)]
        let count = nfds_t(events.count)
        var ready: Int32
        repeat { ready = poll(&events, count, -1) } while ready < 0 && errno == EINTR
        guard ready > 0 else { throw systemError("poll") }
        if events[1].revents != 0 { throw ChannelSocketError.closed }
    }
}

public final class ChannelConnection: Sendable {
    private let descriptor: SocketDescriptor
    private let reader = DispatchQueue(label: "argent.channel.read")
    private let writer = DispatchQueue(label: "argent.channel.write")
    private let queuedBytes = Mutex(0)

    var queuedWriteBytes: Int { queuedBytes.withLock { $0 } }

    fileprivate init(_ fd: Int32) throws {
        var enabled: Int32 = 1
        var timeout = timeval(tv_sec: 5, tv_usec: 0)
        guard setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout.size(ofValue: enabled))) == 0,
              setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout))) == 0
        else { throw systemError("setsockopt") }
        descriptor = SocketDescriptor(fd)
    }

    public func close() { descriptor.close() }

    public func send(_ message: ChannelMessage) async throws {
        try await send(ChannelPacket(message))
    }

    /// Checks `shouldRelease` on the writer immediately before publishing the packet.
    /// A refusal throws `ChannelSocketError.releaseRefused` without writing any bytes or closing the stream.
    /// Once released, the writer finishes the frame even if the task is cancelled or the predicate changes.
    /// If I/O fails partway through a frame, the writer closes the stream.
    public func send(_ packet: ChannelPacket, if shouldRelease: @escaping @Sendable () -> Bool = { true }) async throws {
        try Task.checkCancellation()
        let parts = try ChannelFraming.parts(of: packet)
        let byteCount = parts.reduce(0) { $0 + $1.count }
        try queuedBytes.withLock { queued in
            guard queued + byteCount <= 2 * ChannelFraming.maxFrameBytes + 18 else {
                throw ChannelSocketError.writeQueueFull
            }
            queued += byteCount
        }
        defer { queuedBytes.withLock { $0 -= byteCount } }
        try await perform(on: writer) {
            try self.descriptor.withDuplicate(writing: true) { fd in
                guard shouldRelease() else { throw ChannelSocketError.releaseRefused }
                do {
                    for part in parts { try writeAll(part, to: fd) }
                } catch {
                    self.close()
                    throw error
                }
            }
        }
    }

    public func receive() async throws -> ChannelPacket? {
        try await withTaskCancellationHandler {
            try await perform(on: reader) {
                do {
                    let packet = try self.descriptor.withDuplicate { fd in
                        try ChannelFraming.read { try readUpTo($0, from: fd) }
                    }
                    if packet == nil { self.close() }
                    return packet
                } catch ChannelSocketError.closed {
                    return nil
                } catch {
                    self.close()
                    throw error
                }
            }
        } onCancel: {
            self.close()
        }
    }

    public func endAccess(_ code: AgentCode = .notAllowed) async throws {
        let parts = try ChannelFraming.parts(of: ChannelPacket(.accessEnded(code: code)))
        let fd = try descriptor.beginEnding()
        defer {
            close()
            Darwin.close(fd)
        }
        try await perform(on: writer) {
            for part in parts { try writeAll(part, to: fd) }
        }
    }
}

private final class SocketDescriptor: Sendable {
    private struct State {
        var fd: Int32
        var ending = false
    }
    private let state: Mutex<State>

    init(_ fd: Int32) { state = Mutex(State(fd: fd)) }
    deinit { close() }

    func close() {
        state.withLock { state in
            guard state.fd >= 0 else { return }
            shutdown(state.fd, SHUT_RDWR)
            Darwin.close(state.fd)
            state.fd = -1
        }
    }

    func withDuplicate<T>(writing: Bool = false, _ body: (Int32) throws -> T) throws -> T {
        let fd = try state.withLock { state in
            guard state.fd >= 0, !(writing && state.ending) else { throw ChannelSocketError.closed }
            return try duplicate(state.fd)
        }
        // shutdown wakes in-flight I/O, and the duplicate prevents descriptor reuse underneath it.
        defer { Darwin.close(fd) }
        return try body(fd)
    }

    func beginEnding() throws -> Int32 {
        try state.withLock { state in
            guard state.fd >= 0, !state.ending else { throw ChannelSocketError.closed }
            let fd = try duplicate(state.fd)
            state.ending = true
            return fd
        }
    }

    private func duplicate(_ fd: Int32) throws -> Int32 {
        let copy = fcntl(fd, F_DUPFD_CLOEXEC, 0)
        guard copy >= 0 else { throw systemError("dup") }
        return copy
    }
}

private struct UnixAddress {
    let address: sockaddr_un

    init(_ path: String) throws {
        let count = path.utf8.count
        guard path.hasPrefix("/"), !path.utf8.contains(0) else { throw ChannelSocketError.invalidPath }
        guard count <= ChannelSocket.maximumPathBytes else {
            throw ChannelSocketError.pathTooLong(bytes: count, maximum: ChannelSocket.maximumPathBytes)
        }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout.offset(of: \sockaddr_un.sun_path)! + count)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path.utf8) }
        self.address = address
    }

    func bind(_ fd: Int32) throws {
        var address = address
        let length = socklen_t(address.sun_len)
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, length) }
        }
        guard result == 0 else { throw systemError("bind") }
    }

    func connect(_ fd: Int32) throws {
        var address = address
        let length = socklen_t(address.sun_len)
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, length) }
        }
        guard result == 0 else { throw systemError("connect") }
    }
}

private struct SocketIdentity: Equatable, Sendable {
    let device: dev_t
    let inode: ino_t

    init(at path: String) throws {
        var info = stat()
        guard lstat(path, &info) == 0 else { throw systemError("lstat") }
        guard info.st_mode & S_IFMT == S_IFSOCK, info.st_uid == geteuid() else {
            throw ChannelSocketError.pathInUse
        }
        device = info.st_dev
        inode = info.st_ino
    }

    func unlinkIfCurrent(_ path: String) {
        if (try? Self(at: path)) == self { unlink(path) }
    }
}

private func withDirectoryLock<T>(for path: String, _ body: () throws -> T) throws -> T {
    let parent = (path as NSString).deletingLastPathComponent
    let dir = Darwin.open(parent, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
    guard dir >= 0 else { throw systemError("open") }
    defer { Darwin.close(dir) }
    var locked: Int32
    repeat { locked = flock(dir, LOCK_EX) } while locked < 0 && errno == EINTR
    guard locked == 0 else { throw systemError("flock") }
    return try body()
}

private func removeStaleSocket(_ path: String, address: UnixAddress) throws {
    let existing: SocketIdentity
    do {
        existing = try SocketIdentity(at: path)
    } catch ChannelSocketError.system(_, ENOENT) {
        return
    }
    let probe = try makeSocket()
    defer { Darwin.close(probe) }
    try setNonblocking(probe, true)
    do {
        try address.connect(probe)
    } catch ChannelSocketError.system(_, ECONNREFUSED) {
        existing.unlinkIfCurrent(path)
        return
    }
    throw ChannelSocketError.pathInUse
}

private func makeSocket() throws -> Int32 {
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { throw systemError("socket") }
    do {
        try setCloseOnExec(fd)
        return fd
    } catch {
        Darwin.close(fd)
        throw error
    }
}

private func setCloseOnExec(_ fd: Int32) throws {
    guard fcntl(fd, F_SETFD, FD_CLOEXEC) == 0 else { throw systemError("fcntl") }
}

private func setNonblocking(_ fd: Int32, _ enabled: Bool) throws {
    let flags = fcntl(fd, F_GETFL)
    guard flags >= 0, fcntl(fd, F_SETFL, enabled ? flags | O_NONBLOCK : flags & ~O_NONBLOCK) == 0 else {
        throw systemError("fcntl")
    }
}

private func checkPeer(_ fd: Int32) throws {
    var uid: uid_t = 0
    var gid: gid_t = 0
    guard getpeereid(fd, &uid, &gid) == 0 else { throw systemError("getpeereid") }
    guard uid == geteuid() else { throw ChannelSocketError.wrongPeer }
}

private func readUpTo(_ count: Int, from fd: Int32) throws -> Data {
    var data = Data(count: count)
    let read = try data.withUnsafeMutableBytes { buffer in
        var offset = 0
        while offset < count {
            let amount = Darwin.read(fd, buffer.baseAddress! + offset, count - offset)
            if amount == 0 { break }
            if amount < 0 {
                if errno == EINTR { continue }
                throw systemError("read")
            }
            offset += amount
        }
        return offset
    }
    if read < count { data.removeLast(count - read) }
    return data
}

private func writeAll(_ data: Data, to fd: Int32) throws {
    try data.withUnsafeBytes { buffer in
        var offset = 0
        while offset < buffer.count {
            let amount = Darwin.write(fd, buffer.baseAddress! + offset, buffer.count - offset)
            if amount < 0 && errno == EINTR { continue }
            guard amount > 0 else { throw systemError("write") }
            offset += amount
        }
    }
}

private func systemError(_ operation: String) -> ChannelSocketError {
    .system(operation: operation, code: errno)
}

private func perform<T: Sendable>(on queue: DispatchQueue, _ work: @escaping @Sendable () throws -> T) async throws -> T {
    try await withCheckedThrowingContinuation { continuation in
        queue.async { continuation.resume(with: Result(catching: work)) }
    }
}
