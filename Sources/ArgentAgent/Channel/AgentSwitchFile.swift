import Darwin
import Foundation

public struct AgentSwitchFile: Sendable {
    public let url: URL

    public init(container: URL = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)) {
        url = container.appendingPathComponent("agents-enabled")
    }

    public var isEnabled: Bool {
        let fd = Darwin.open(url.path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return false }
        defer { Darwin.close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == geteuid(), info.st_mode & S_IRUSR != 0, info.st_size == 1
        else { return false }
        var byte: UInt8 = 0
        return Darwin.read(fd, &byte, 1) == 1 && byte == UInt8(ascii: "1")
    }

    public func setEnabled(_ enabled: Bool) throws {
        var temporary = (url.path + ".XXXXXX").utf8CString
        let fd = temporary.withUnsafeMutableBufferPointer { mkstemp($0.baseAddress!) }
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let temporaryPath = temporary.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
        defer {
            Darwin.close(fd)
            unlink(temporaryPath)
        }
        var byte = enabled ? UInt8(ascii: "1") : UInt8(ascii: "0")
        guard fchmod(fd, 0o600) == 0, Darwin.write(fd, &byte, 1) == 1,
              rename(temporaryPath, url.path) == 0
        else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }
}
