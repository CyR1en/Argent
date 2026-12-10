import Foundation
import Metal
import Testing
@testable import ArgentCore

/// The table of cusps the output gamut mapping's first pass reads (`OutputGamutStage.cuspTable`), made on first use.
@Suite(.serialized) struct OutputGamutCuspTableTests {
    /// A mapping that misses the table while its caller holds the last command buffer its queue gives still finishes: the
    /// table is made on a queue of its own.
    @Test func aTableMissWithEveryCommandBufferHeldStillMaps() throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        let queue = try #require(device.makeCommandQueue(maxCommandBufferCount: 1))
        let stage = try OutputGamutStage(device: device, queue: queue, pool: TexturePool(device: device))
        nonisolated(unsafe) let texture = try GPU.makeTexture(device: device, width: 64, height: 64, usage: [.shaderRead, .shaderWrite])
        let done = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var failure: Error?
        Thread.detachNewThread {
            do { _ = try stage.map(texture, into: .sRGB, gamut: .current, inPlace: false) } catch { failure = error }
            done.signal()
        }
        let finished = done.wait(timeout: .now() + 60) == .success
        #expect(finished, "the mapping waited on its own queue for the table")
        if finished { #expect(failure == nil) }
    }

    /// Previews missing the same table at once share one build of it.
    @Test func concurrentMissesBuildATableOnce() throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        let queue = try #require(device.makeCommandQueue())
        let stage = try OutputGamutStage(device: device, queue: queue, pool: TexturePool(device: device))
        let parameters = try #require(OutputGamut.current.parameters(for: .displayP3))
        let lock = NSLock()
        nonisolated(unsafe) var tables: [ObjectIdentifier?] = []
        DispatchQueue.concurrentPerform(iterations: 8) { _ in
            let table = try? stage.cuspTable(gamut: .current, space: .displayP3, parameters: parameters)
            lock.withLock { tables.append(table.map { ObjectIdentifier($0 as AnyObject) }) }
        }
        #expect(stage.cuspTableBuilds == 1)
        #expect(tables.count == 8 && Set(tables).count == 1 && tables[0] != nil)
    }

    /// A miss of one table does not wait for another's build: with the sRGB table's build in flight (its lock held, as a build
    /// holds it), a mapping into Display P3 still makes its own table and finishes.
    @Test func aMissOfAnotherTableDoesNotWaitForABuildInFlight() throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        let queue = try #require(device.makeCommandQueue())
        let stage = try OutputGamutStage(device: device, queue: queue, pool: TexturePool(device: device))
        let parameters = try #require(OutputGamut.current.parameters(for: .displayP3))
        let inFlight = stage.buildLock(gamut: .current, space: .sRGB)
        inFlight.lock()
        defer { inFlight.unlock() }
        let done = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var table: MTLBuffer?
        Thread.detachNewThread {
            table = try? stage.cuspTable(gamut: .current, space: .displayP3, parameters: parameters)
            done.signal()
        }
        let finished = done.wait(timeout: .now() + 60) == .success
        #expect(finished, "the Display P3 table waited for the sRGB table's build")
        if finished {
            #expect(table != nil)
            #expect(stage.cuspTableBuilds == 1)
        }
    }

    /// How long one table's build takes, which is what a request missing the same table waits for. Opt-in:
    /// `ARGENT_MEASURE=1 swift test --filter OutputGamutCuspTableTests`.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["ARGENT_MEASURE"] == "1"))
    func measureOneTableBuild() throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        let queue = try #require(device.makeCommandQueue())
        var times: [Double] = []
        for space in OutputSpace.allCases {
            let stage = try OutputGamutStage(device: device, queue: queue, pool: TexturePool(device: device))
            let parameters = try #require(OutputGamut.current.parameters(for: space))
            let start = DispatchTime.now().uptimeNanoseconds
            _ = try stage.cuspTable(gamut: .current, space: space, parameters: parameters)
            times.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6)
        }
        print("cusp table build ms:", times.map { String(format: "%.1f", $0) }.joined(separator: " "))
    }
}
