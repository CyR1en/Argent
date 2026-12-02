@testable import ArgentAgent
import Foundation
import Testing

struct ProtocolReplayTests {
    @Test func wireIDsRetainTheirTypeAndStringBytes() throws {
        let ids = ["1", "\"1\"", "9223372036854775807", "\"é\"", "\"e\\u0301\""]
        let decoded = try ids.map { id in
            let bytes = Data(#"{"jsonrpc":"2.0","method":"ping","id":\#(id)}"#.utf8)
            guard case .message(let message) = MCPMessage.decode(bytes) else {
                Issue.record("Rejected request ID \(id)")
                return try #require(nil as MCPID?)
            }
            return try #require(message.id)
        }
        #expect(Set(decoded).count == ids.count)
        #expect(decoded[2].json == .integer(Int64.max))
    }
}
