import Foundation
import Metal

/// The output gamut mapping on the GPU (`OutputGamut`): the last stage before Core Image converts a picture's display-linear
/// light into its output space, shared by a develop's picture (`ImageEncoder.picture`) and every preview's
/// (`FilmPreviews.displayImage`), so the file, the frame view, the sheet's thumbnails and an agent's previews map alike. It reads
/// and writes floats, so it takes a texture in half or in full floats as it comes. `GPU.outputGamutStage()` makes one, shared.
///
/// Every pixel the mapping might move is mapped by the mapping as first written (`output_gamut_map`), so the stage's bits are its
/// bits. It runs in two passes: the first leaves as they are the pixels a cheaper test proves the mapping leaves (most of a print:
/// all but 318,000 of 33 million into sRGB, 821 into Display P3, on the sample), and lists the rest; the second maps the list, 32
/// pixels to a SIMD group, where one pass held each listed pixel's 31 neighbours waiting on it. A 7008 by 4672 print into sRGB
/// maps in 3 ms of GPU time instead of 9 (M5 Pro, measured).
public final class OutputGamutStage: @unchecked Sendable {
    /// `OutputGamutCuspBin` in the shader, field for field.
    struct CuspBin {
        var base: Float
        var rise: Float
        var reach: Float
        var unused: Float = 0
    }

    /// `OutputGamutList` in the shader.
    private struct ListParameters {
        var capacity: UInt32
        var bins: UInt32
    }

    private struct TableKey: Hashable {
        let gamut: OutputGamut
        let space: OutputSpace
    }

    /// The cusp table's bins around the hue circle, and the samples of the search in each.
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
    /// A lock a table, held while that table is made, so callers missing the same table at once wait for one build rather than
    /// each make it, and a miss of another table (a preview into Display P3 while an export maps into sRGB) waits for nothing.
    /// Made under `tableLock` on first use and kept: there are as many as gamuts times spaces.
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

    /// `texture`, display-linear light in the working space, mapped into `space` by `gamut`, run now. With `inPlace` it maps
    /// the texture itself where the texture can be written so, and returns `nil`; otherwise, or where it cannot be, it maps
    /// into a texture of `texture`'s format and size and returns it, for the caller to read and hold until Core Image has
    /// rendered it. The clip runs nothing and returns `nil`: Core Image clips `texture` as it always has.
    public func map(_ texture: MTLTexture, into space: OutputSpace, gamut: OutputGamut, inPlace: Bool) throws -> PooledTexture? {
        guard gamut != .clip else { return nil }
        guard let commandBuffer = queue.makeCommandBuffer() else { throw GPUError.noCommandQueue }
        let output = try encode(texture, into: space, gamut: gamut, inPlace: inPlace, commandBuffer: commandBuffer)
        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()
        if let error = commandBuffer.error { throw error }
        return output
    }

    /// `map`'s work encoded into `commandBuffer`, for the caller to commit, with what `map` returns. The texture returned, and
    /// `texture`, must outlive the command buffer.
    func encode(_ texture: MTLTexture, into space: OutputSpace, gamut: OutputGamut, inPlace: Bool,
                commandBuffer: MTLCommandBuffer) throws -> PooledTexture? {
        guard var parameters = gamut.parameters(for: space) else { return nil }
        let table = try cuspTable(gamut: gamut, space: space, parameters: parameters)
        let writable = inPlace && texture.usage.contains(.shaderWrite) && texture.usage.contains(.shaderRead)
            && device.readWriteTextureSupport == .tier2
        let output: PooledTexture? = writable ? nil : try copyTarget(like: texture)
        // A sixteenth of the pixels: a print lists one in a hundred; past it, pass one maps a pixel itself.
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

    /// The table over hue the first pass reads the cusp's lightness from (`output_gamut_unchanged`), made on first use: in each of
    /// `cuspBins` bins, the line between the search's answers at its ends, and how far from that line the answer can be anywhere
    /// in it. The search (`output_gamut_cusp_samples`, the mapping's own lines) is sampled `cuspSamplesPerBin` times a bin; the
    /// bound is the farthest a sample lies from the line, plus the largest step between neighbouring samples (what can lie
    /// between two of them, a jump where the march finds another crossing among them), plus the line's own rise over a sample,
    /// plus 2e-5 for a pixel's hue as the mapping computes it (a/C and b/C, not a cosine and sine; its angle through atan2) and
    /// the GPU's rounding; then the largest of its own and its neighbours' bounds, for a pixel whose angle rounds across the bin's
    /// edge. Mean bound 5e-5 into each space; a bin with a jump (one into sRGB, 0.047) clears little, as it should.
    /// `OutputStagesParityTests` checks the bound on hues taken as a pixel's are, at 32 times the sampling.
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

    /// The lock held while the table `gamut` maps into `space` by is made; internal for tests, to stand in for a build in flight.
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

    /// The tables this stage has made, for tests.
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
            // A cusp is a lightness in (0, 1]: a reach of 4 (the shaders assume finite numbers) leaves every focal gray possible,
            // where the box is the mapping's own first test's, which the pixel has failed, so the bin clears nothing.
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

    /// A texture to map `texture` into: the pool's where it is in half floats, as the render's are, else one of its own format.
    private func copyTarget(like texture: MTLTexture) throws -> PooledTexture {
        if texture.pixelFormat == .rgba16Float {
            return try pool.acquire(width: texture.width, height: texture.height)
        }
        return PooledTexture(unpooled: try GPU.makeTexture(device: device, width: texture.width, height: texture.height,
                                                            usage: [.shaderRead, .shaderWrite], pixelFormat: texture.pixelFormat))
    }
}

extension GPU {
    /// `OutputGamutStage.map` on this GPU's stage, which the clip neither runs nor compiles: `texture`'s display-linear light
    /// mapped into `space` by `gamut`, in place where `inPlace` allows (then `nil`), else into a texture of its own returned.
    public func mapOutputGamut(_ texture: MTLTexture, into space: OutputSpace, gamut: OutputGamut, inPlace: Bool) throws -> PooledTexture? {
        guard gamut != .clip else { return nil }
        return try outputGamutStage().map(texture, into: space, gamut: gamut, inPlace: inPlace)
    }
}
