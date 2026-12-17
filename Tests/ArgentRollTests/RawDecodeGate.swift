import Testing

struct RawDecodeGate: SuiteTrait, TestScoping {
    func provideScope(for test: Test, testCase: Test.Case?, performing function: @Sendable () async throws -> Void) async throws {
        await RawDecodeTurns.shared.take()
        do {
            try await function()
        } catch {
            await RawDecodeTurns.shared.give()
            throw error
        }
        await RawDecodeTurns.shared.give()
    }
}

extension Trait where Self == RawDecodeGate {
    static var rawDecodes: Self { Self() }
}

private actor RawDecodeTurns {
    static let shared = RawDecodeTurns()
    private var busy = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    func take() async {
        if !busy {
            busy = true
            return
        }
        await withCheckedContinuation { waiting.append($0) }
    }

    func give() {
        if waiting.isEmpty {
            busy = false
        } else {
            waiting.removeFirst().resume()
        }
    }
}
