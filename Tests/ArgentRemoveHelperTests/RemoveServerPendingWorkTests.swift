import ArgentCore
import ArgentRoll
import Foundation
import Testing
@testable import ArgentRemoveHelper

@Suite struct RemoveServerPendingWorkTests {
    @Test func aJobThatArrivesDuringPreparationRunsPastTheOldIdleDeadline() async throws {
        let root = try Helper.folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let helper = Helper(["--fake", "--idle", "3", "--fake-compile-seconds", "4"])
        defer { helper.stopAll() }
        let engine = FolderEngine(root: root, launcher: helper.launcher, unloadLimit: 20)
        let job = try Helper.job(width: 96, height: 64)
        engine.load()
        await Helper.until("the helper is ready") { engine.state == .ready }

        // The compile takes longer than the idle interval, even if preparation starts as soon as the model loads.
        engine.prepare(width: job.width, height: job.height)
        await Helper.until("the helper is compiling", seconds: 10) { Helper.engineFile(root)?.state == .preparing }
        try #require(Helper.engineFile(root)?.state == .preparing)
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
        await Helper.until("the helper is ready") { engine.state == .ready }
        let process = try #require(helper.processes.first)

        engine.prepare(width: 96, height: 64)
        await Helper.until("the helper is compiling", seconds: 10) { Helper.engineFile(root)?.state == .preparing }
        await Helper.until("the helper is ready again or has unloaded", seconds: 10) {
            Helper.engineFile(root)?.state == .ready || !process.isRunning
        }
        let ready = try #require(Helper.engineFile(root))
        // The helper may briefly say ready before exiting. A later ready beat shows it kept serving.
        await Helper.until("the next beat or the helper's exit", seconds: 5) {
            (Helper.engineFile(root)?.beat ?? 0) > ready.beat || !process.isRunning
        }
        #expect(engine.state == .ready)
        await Helper.until("the helper unloads after the new idle interval", seconds: 5) { !process.isRunning }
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
