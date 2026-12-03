import Foundation
import MachO

public extension BuildStamp {
    static let current: Self = {
        guard let header = _dyld_get_image_header(0) else { return Self(UUID().uuidString) }
        return header.withMemoryRebound(to: mach_header_64.self, capacity: 1) { header in
            var size: UInt = 0
            if let bytes = getsectiondata(header, "__TEXT", "__argent_stamp", &size), size == 36 {
                let stamp = String(decoding: UnsafeBufferPointer(start: bytes, count: Int(size)), as: UTF8.self)
                if UUID(uuidString: stamp) != nil { return Self(stamp) }
            }
            // SwiftPM builds outside the bundling scripts still carry their linker's UUID.
            var command = UnsafeRawPointer(header.advanced(by: 1))
            for _ in 0..<header.pointee.ncmds {
                let load = command.load(as: load_command.self)
                if load.cmd == LC_UUID {
                    return Self(UUID(uuid: command.load(as: uuid_command.self).uuid).uuidString)
                }
                command += Int(load.cmdsize)
            }
            return Self(UUID().uuidString)
        }
    }()
}

public enum ChannelBootstrapError: Error, Equatable {
    case unexpectedMessage
    case timedOut
}

public enum ChannelBootstrap {
    public static func client(
        on connection: ChannelConnection, stamp: BuildStamp = .current, hostName: String? = nil,
        timeout: Duration = .seconds(5)
    ) async throws {
        try await exchange(on: connection, timeout: timeout) {
            try await connection.send(.hello(stamp: stamp, hostName: hostName))
            switch try await connection.receive()?.message {
            case .ready(let peer):
                guard peer == stamp else { throw AgentCode.bridgeOutdated }
            case .accessEnded(let code):
                throw code
            case nil:
                throw AgentCode.appUnreachable
            default:
                throw ChannelBootstrapError.unexpectedMessage
            }
        }
    }

    public static func server(
        on connection: ChannelConnection, stamp: BuildStamp = .current, timeout: Duration = .seconds(5)
    ) async throws -> String? {
        try await exchange(on: connection, timeout: timeout) {
            guard let message = try await connection.receive()?.message else { throw AgentCode.appUnreachable }
            guard case .hello(let peer, let hostName) = message else { throw ChannelBootstrapError.unexpectedMessage }
            guard peer == stamp else {
                try await connection.endAccess(.bridgeOutdated)
                throw AgentCode.bridgeOutdated
            }
            try await connection.send(.ready(stamp: stamp))
            return hostName
        }
    }

    private static func exchange<T: Sendable>(
        on connection: ChannelConnection, timeout: Duration, _ body: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        try await withTaskCancellationHandler {
            try await withThrowingTaskGroup(of: T.self) { group in
                group.addTask(operation: body)
                group.addTask {
                    try await Task.sleep(for: timeout)
                    throw ChannelBootstrapError.timedOut
                }
                defer { group.cancelAll() }
                do {
                    return try await group.next()!
                } catch {
                    connection.close()
                    throw error
                }
            }
        } onCancel: {
            connection.close()
        }
    }
}
