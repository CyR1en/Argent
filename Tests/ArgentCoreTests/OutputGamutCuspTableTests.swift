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
}
