import Foundation
import Metal

public final class OutputGamutStage: @unchecked Sendable {
    struct CuspBin {
        var base: Float
        var rise: Float
        var reach: Float
        var unused: Float = 0
    }

    private struct ListParameters {
        var capacity: UInt32
        var bins: UInt32
    }

    private struct TableKey: Hashable {
        let gamut: OutputGamut
        let space: OutputSpace
    }

    static let cuspBins = 4096
    static let cuspSamplesPerBin = 32

    private let device: MTLDevice
    private let queue: MTLCommandQueue
    private let pool: TexturePool
    private let copyFirst: MTLComputePipelineState
    private let inPlaceFirst: MTLComputePipelineState
    private let listGroups: MTLComputePipelineState
    private let copyListed: MTLComputePipelineState
    private let inPlaceListed: MTLComputePipelineState
    private let cuspSamples: MTLComputePipelineState
    /// The cusp tables' own queue. A table is made the first time a mapping needs it, while the mapping's caller may hold a
    /// command buffer of `queue` it has not committed (`DisplayConvertStage`, `map`): made on `queue`, enough such callers at once
    /// would hold every command buffer it can give and wait on each other for one more.
    private let tableQueue: MTLCommandQueue
    private let tableLock = NSLock()
    private var tables: [TableKey: MTLBuffer] = [:]
    private var builds = 0
    private var buildLocks: [TableKey: NSLock] = [:]

    init(device: MTLDevice, queue: MTLCommandQueue, pool: TexturePool) throws {
        self.device = device
        self.queue = queue
        self.pool = pool
        guard let tableQueue = device.makeCommandQueue() else { throw GPUError.noCommandQueue }
        self.tableQueue = tableQueue
        let library = try device.makeLibrary(source: ShaderSource.outputGamut, options: nil)
        func pipeline(_ name: String) throws -> MTLComputePipelineState {
            guard let function = library.makeFunction(name: name) else { throw GPUError.shaderFunctionMissing(name) }
            return try device.makeComputePipelineState(function: function)
        }
        copyFirst = try pipeline("output_gamut_copy_first")
        inPlaceFirst = try pipeline("output_gamut_in_place_first")
        listGroups = try pipeline("output_gamut_list_groups")
        copyListed = try pipeline("output_gamut_copy_listed")
        inPlaceListed = try pipeline("output_gamut_in_place_listed")
        cuspSamples = try pipeline("output_gamut_cusp_samples")
    }

    public func map(_ texture: MTLTexture, into space: OutputSpace, gamut: OutputGamut, inPlace: Bool) throws -> PooledTexture? {
        guard gamut != .clip else { return nil }
        guard let commandBuffer = queue.makeCommandBuffer() else { throw GPUError.noCommandQueue }
        let output = try encode(texture, into: space, gamut: gamut, inPlace: inPlace, commandBuffer: commandBuffer)
        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()
        if let error = commandBuffer.error { throw error }
        return output
    }

    func encode(_ texture: MTLTexture, into space: OutputSpace, gamut: OutputGamut, inPlace: Bool,
                commandBuffer: MTLCommandBuffer) throws -> PooledTexture? {
        guard var parameters = gamut.parameters(for: space) else { return nil }
        let table = try cuspTable(gamut: gamut, space: space, parameters: parameters)
        let writable = inPlace && texture.usage.contains(.shaderWrite) && texture.usage.contains(.shaderRead)
            && device.readWriteTextureSupport == .tier2
        let output: PooledTexture? = writable ? nil : try copyTarget(like: texture)
        let pixels = texture.width * texture.height
        var list = ListParameters(capacity: UInt32(min(pixels, max(4096, pixels / 16))), bins: UInt32(Self.cuspBins))
        let zeros = [UInt32](repeating: 0, count: 4)
        guard let count = device.makeBuffer(bytes: zeros, length: 16, options: .storageModeShared),
              let listed = device.makeBuffer(length: Int(list.capacity) * 4, options: .storageModePrivate)
        else { throw GPUError.textureAllocation }
        guard let encoder = commandBuffer.makeComputeCommandEncoder() else { throw GPUError.noEncoder }
        encoder.setComputePipelineState(output == nil ? inPlaceFirst : copyFirst)
        encoder.setTexture(texture, index: 0)
        if let output { encoder.setTexture(output.texture, index: 1) }
        encoder.setBytes(&parameters, length: MemoryLayout<OutputGamut.Parameters>.stride, index: 0)
        encoder.setBuffer(table, offset: 0, index: 1)
        encoder.setBytes(&list, length: MemoryLayout<ListParameters>.stride, index: 2)
        encoder.setBuffer(count, offset: 0, index: 3)
        encoder.setBuffer(listed, offset: 0, index: 4)
        encoder.dispatchThreads(MTLSize(width: texture.width, height: texture.height, depth: 1),
                                threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1))
        encoder.setComputePipelineState(listGroups)
        encoder.dispatchThreads(MTLSize(width: 1, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: 1, height: 1, depth: 1))
        encoder.setComputePipelineState(output == nil ? inPlaceListed : copyListed)
        encoder.dispatchThreadgroups(indirectBuffer: count, indirectBufferOffset: 4,
                                     threadsPerThreadgroup: MTLSize(width: 64, height: 1, depth: 1))
        encoder.endEncoding()
        return output
    }

    func cuspTable(gamut: OutputGamut, space: OutputSpace, parameters: OutputGamut.Parameters) throws -> MTLBuffer {
        let key = TableKey(gamut: gamut, space: space)
        if let made = tableLock.withLock({ tables[key] }) { return made }
        return try buildLock(for: key).withLock {
            if let made = tableLock.withLock({ tables[key] }) { return made }
            let buffer = try makeCuspTable(parameters: parameters)
            tableLock.withLock {
                tables[key] = buffer
                builds += 1
            }
            return buffer
        }
    }

    func buildLock(gamut: OutputGamut, space: OutputSpace) -> NSLock {
        buildLock(for: TableKey(gamut: gamut, space: space))
    }

    private func buildLock(for key: TableKey) -> NSLock {
        tableLock.withLock {
            if let lock = buildLocks[key] { return lock }
            let lock = NSLock()
            buildLocks[key] = lock
            return lock
        }
    }

    var cuspTableBuilds: Int { tableLock.withLock { builds } }

    private func makeCuspTable(parameters: OutputGamut.Parameters) throws -> MTLBuffer {
        let bins = Self.cuspBins, perBin = Self.cuspSamplesPerBin, count = bins * perBin
        guard let samples = device.makeBuffer(length: (count + 1) * 4, options: .storageModeShared) else {
            throw GPUError.textureAllocation
        }
        var parameters = parameters
        var total = UInt32(count)
        guard let commandBuffer = tableQueue.makeCommandBuffer() else { throw GPUError.noCommandQueue }
        guard let encoder = commandBuffer.makeComputeCommandEncoder() else { throw GPUError.noEncoder }
        encoder.setComputePipelineState(cuspSamples)
        encoder.setBytes(&parameters, length: MemoryLayout<OutputGamut.Parameters>.stride, index: 0)
        encoder.setBuffer(samples, offset: 0, index: 1)
        encoder.setBytes(&total, length: 4, index: 2)
        encoder.dispatchThreads(MTLSize(width: count + 1, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: 64, height: 1, depth: 1))
        encoder.endEncoding()
        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()
        if let error = commandBuffer.error { throw error }
        let cusps = UnsafeBufferPointer(start: samples.contents().bindMemory(to: Float.self, capacity: count + 1), count: count + 1)
        var table = [CuspBin](repeating: CuspBin(base: 0, rise: 0, reach: 0), count: bins)
        for bin in 0..<bins {
            let first = bin * perBin
            let base = cusps[first], rise = cusps[first + perBin] - base
            var off: Float = 0, step: Float = 0
            for j in 0...perBin {
                off = max(off, abs(cusps[first + j] - (base + rise * Float(j) / Float(perBin))))
                if j < perBin { step = max(step, abs(cusps[first + j + 1] - cusps[first + j])) }
            }
            let reach = off + step + abs(rise) / Float(perBin) + 2e-5
            table[bin] = base.isFinite && rise.isFinite && reach.isFinite ? CuspBin(base: base, rise: rise, reach: min(reach, 4))
                : CuspBin(base: 0.5, rise: 0, reach: 4)
        }
        let own = table.map(\.reach)
        for bin in 0..<bins {
            table[bin].reach = max(own[(bin + bins - 1) % bins], own[bin], own[(bin + 1) % bins])
        }
        guard let buffer = table.withUnsafeBytes({ device.makeBuffer(bytes: $0.baseAddress!, length: $0.count, options: .storageModeShared) })
        else { throw GPUError.textureAllocation }
        return buffer
    }

    private func copyTarget(like texture: MTLTexture) throws -> PooledTexture {
        if texture.pixelFormat == .rgba16Float {
            return try pool.acquire(width: texture.width, height: texture.height)
        }
        return PooledTexture(unpooled: try GPU.makeTexture(device: device, width: texture.width, height: texture.height,
                                                            usage: [.shaderRead, .shaderWrite], pixelFormat: texture.pixelFormat))
    }
}

extension GPU {
    public func mapOutputGamut(_ texture: MTLTexture, into space: OutputSpace, gamut: OutputGamut, inPlace: Bool) throws -> PooledTexture? {
        guard gamut != .clip else { return nil }
        return try outputGamutStage().map(texture, into: space, gamut: gamut, inPlace: inPlace)
    }
}
