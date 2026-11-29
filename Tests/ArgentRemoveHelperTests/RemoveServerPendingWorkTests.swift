import ArgentCore
import ArgentRoll
import Foundation
import Testing
@testable import ArgentRemoveHelper

@Suite struct RemoveServerPendingWorkTests {
    @Test func aJobThatArrivesDuringPreparationRunsPastTheOldIdleDeadline() async throws {
        let root = try Helper.folder()
        defer { try? FileManager.default.removeItem(at: root) }
        // The compile takes longer than the idle interval, even if preparation starts as soon as the model loads.
        let helper = Helper(["--fake", "--idle", "3", "--fake-compile-seconds", "8"])
        defer { helper.stopAll() }
        let engine = FolderEngine(root: root, launcher: helper.launcher, unloadLimit: 20)
        let job = try Helper.job(width: 96, height: 64)
        engine.load()
        let compiling = await Self.onItsOwnThread {
            guard Self.wait(60, until: { engine.state == .ready }) else { return false }
            engine.prepare(width: job.width, height: job.height)
            return Self.wait(8, until: { Helper.engineFile(root)?.state == .preparing })
        }
        try #require(compiling, "the helper never began compiling")
        let output = try await engine.run(job) { _, _ in }
        #expect(output == (try await FakeRemovalEngine().run(job) { _, _ in }))
        #expect(helper.processes.count == 1)
    }

    @Test func preparationStartsAFreshIdleIntervalEvenWithoutAJob() async throws {
        let root = try Helper.folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let helper = Helper(["--fake", "--idle", "3", "--fake-compile-seconds", "4"])
        defer { helper.stopAll() }
        let engine = FolderEngine(root: root, launcher: helper.launcher, unloadLimit: 20)
        engine.load()
        let keptServing = await Self.onItsOwnThread { () -> Bool? in
            guard Self.wait(60, until: { engine.state == .ready }), let process = helper.processes.first else { return nil }
            engine.prepare(width: 96, height: 64)
            guard Self.wait(4, until: { Helper.engineFile(root)?.state == .preparing }),
                  Self.wait(10, until: { Helper.engineFile(root)?.state == .ready || !process.isRunning }),
                  let ready = Helper.engineFile(root) else { return nil }
            // The helper may briefly say ready before exiting. A later ready beat shows it kept serving.
            _ = Self.wait(5, until: { (Helper.engineFile(root)?.beat ?? 0) > ready.beat || !process.isRunning })
            return engine.state == .ready
        }
        #expect(keptServing == true)
        let process = try #require(helper.processes.first)
        await Helper.until("the helper unloads after the new idle interval", seconds: 30) { !process.isRunning }
    }

    /// The suites run side by side and can hold every thread of the cooperative pool for seconds, longer than the idle
    /// interval these tests give the helper. What must happen inside that interval runs on a thread of its own.
    private static func onItsOwnThread<Value: Sendable>(_ body: @escaping @Sendable () -> Value) async -> Value {
        await withCheckedContinuation { continuation in
            Thread.detachNewThread { continuation.resume(returning: body()) }
        }
    }

    /// Asks `condition` each hundredth of a second, on the calling thread, for `seconds` at most.
    private static func wait(_ seconds: TimeInterval, until condition: () -> Bool) -> Bool {
        let deadline = Date(timeIntervalSinceNow: seconds)
        while Date() < deadline {
            if condition() { return true }
            Thread.sleep(forTimeInterval: 0.01)
        }
        return condition()
    }

    @Test(arguments: [RemovalFolder.outputFile, RemovalFolder.attentionFile])
    func aBlockedPNGReportsTheWriteFailure(outputFile: String) async throws {
        let root = try Helper.folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let helper = Helper(["--fake"])
        defer { helper.stopAll() }
        let engine = FolderEngine(root: root, launcher: helper.launcher, unloadLimit: 20)
        engine.load()
        await Helper.until("the helper is ready") { engine.state == .ready }

        let folder = root.appendingPathComponent(RemovalFolder.jobsFolder).appendingPathComponent(UUID().uuidString)
        // A directory at the PNG's path blocks its rename while the job folder and status.json stay writable.
        try FileManager.default.createDirectory(at: folder.appendingPathComponent(outputFile), withIntermediateDirectories: true)
        let job = try Helper.job()
        try Pictures.png(job.image, width: job.width, height: job.height, channels: 3)
            .write(to: folder.appendingPathComponent(RemovalFolder.imageFile))
        try Pictures.png(job.mask, width: job.width, height: job.height, channels: 1)
            .write(to: folder.appendingPathComponent(RemovalFolder.maskFile))
        try JSONEncoder().encode(RemovalFolder.Job(job))
            .write(to: folder.appendingPathComponent(RemovalFolder.jobFile), options: .atomic)

        let statusFile = folder.appendingPathComponent(RemovalFolder.statusFile)
        await Helper.until("the helper finishes the job", seconds: 10) {
            let state = (try? Data(contentsOf: statusFile)).flatMap { try? JSONDecoder().decode(RemovalFolder.Status.self, from: $0) }?.state
            return state == .failed || state == .cancelled || state == .done
        }
        let status = try JSONDecoder().decode(RemovalFolder.Status.self, from: Data(contentsOf: statusFile))
        #expect(status.state == .failed)
        #expect(status.error == POSIXError(.EISDIR).localizedDescription)

        let output = try await engine.run(job) { _, _ in }
        #expect(output == (try await FakeRemovalEngine().run(job) { _, _ in }))
        #expect(helper.processes.count == 1)
    }
}
