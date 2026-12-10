import ArgentCore
import Foundation
import Testing
@testable import ArgentRoll

@Suite struct FilmPreviewsLifetimeTests {
    enum Request: CaseIterable {
        case frame, sheet
    }

    /// The previews' idle pool is a sixty-fourth of the Mac's memory, between 64 and 384 MiB.
    @Test func theIdlePoolFollowsTheMacsMemoryBetweenItsBounds() {
        let gibibyte: UInt64 = 1 << 30
        #expect(FilmPreviews.idlePoolBytes(physicalMemory: 2 * gibibyte) == 64 << 20)
        #expect(FilmPreviews.idlePoolBytes(physicalMemory: 8 * gibibyte) == 128 << 20)
        #expect(FilmPreviews.idlePoolBytes(physicalMemory: 16 * gibibyte) == 256 << 20)
        #expect(FilmPreviews.idlePoolBytes(physicalMemory: 24 * gibibyte) == 384 << 20)
        #expect(FilmPreviews.idlePoolBytes(physicalMemory: 128 * gibibyte) == 384 << 20)
        #expect(FilmPreviews.idlePoolBytes(physicalMemory: .max) == 384 << 20)
    }

    @Test(arguments: Request.allCases, [false, true])
    func finishingAQueuedDecodeLetsThePreviewsGo(request: Request, cancelled: Bool) async throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        // A missing raw goes through the queue but never schedules the decoder's idle trim.
        let frame = Frame(id: 0, url: folder.appendingPathComponent("missing.ARW"), info: ARWFrameInfo())
        weak var released: FilmPreviews?
        do {
            let films = try FilmPreviews(stocks: [])
            released = films
            films.decodeQueue.isSuspended = true
            defer { films.decodeQueue.isSuspended = false }
            let decode = Task {
                switch request {
                case .frame:
                    await films.holdFrameDecode(frame, lens: .default, pixels: 640)
                case .sheet:
                    #expect(await films.measure(frame) == (cancelled ? .stopped : .failed(nil)))
                }
            }
            let deadline = ContinuousClock.now + .seconds(5)
            while films.decodeQueue.operationCount == 0, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(5))
            }
            #expect(films.decodeQueue.operationCount == 1)
            if cancelled { decode.cancel() }
            films.decodeQueue.isSuspended = false
            await decode.value
        }
        // The queue can still be releasing its operation when the awaiting task resumes.
        let deadline = ContinuousClock.now + .seconds(2)
        while released != nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(released == nil)
    }
}
