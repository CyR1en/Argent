import Foundation
import Metal
import Testing
@testable import ArgentCore

@Suite(.serialized) struct OutputGamutCuspTableTests {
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
