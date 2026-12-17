import CoreGraphics
import CoreImage
import CoreVideo
import Foundation
import Metal

final class SharedDisplayBufferPool: @unchecked Sendable {
    private final class ReleaseBox {
        let buffer: MTLBuffer
        weak var pool: SharedDisplayBufferPool?
        init(buffer: MTLBuffer, pool: SharedDisplayBufferPool) {
            self.buffer = buffer
            self.pool = pool
        }
    }

    private let device: MTLDevice
    private let maxIdleBytes: () -> Int
    private let lock = NSLock()
    private var idle: [MTLBuffer] = []
    private var idleBytes = 0

    init(device: MTLDevice, maxIdleBytes: @escaping () -> Int) {
        self.device = device
        self.maxIdleBytes = maxIdleBytes
    }

    func acquire(length: Int) throws -> MTLBuffer {
        if let reused = lock.withLock({ () -> MTLBuffer? in
            if let idx = idle.lastIndex(where: { $0.length == length }) {
                let buf = idle.remove(at: idx)
                idleBytes -= buf.length
                return buf
            }
            return nil
        }) {
            return reused
        }
        guard let buffer = device.makeBuffer(length: length, options: .storageModeShared) else {
            throw GPUError.textureAllocation
        }
        return buffer
    }

    func recycle(_ buffer: MTLBuffer) {
        let limit = min(maxIdleBytes(), 320 << 20)
        guard limit > 0, buffer.length <= limit else { return }
        lock.withLock {
            while idleBytes + buffer.length > limit, !idle.isEmpty {
                let evicted = idle.removeFirst()
                idleBytes -= evicted.length
            }
            if idleBytes + buffer.length <= limit {
                idle.append(buffer)
                idleBytes += buffer.length
            }
        }
    }

    func removeAll() {
        lock.withLock {
            idle.removeAll()
            idleBytes = 0
        }
    }

    var idleCount: Int { lock.withLock { idle.count } }

    func image(over buffer: MTLBuffer, size: Int, _ make: (CGDataProvider) -> CGImage?) throws -> CGImage {
        guard let provider = makeDataProvider(for: buffer, size: size) else {
            recycle(buffer)
            throw EncodeError.imageCreation
        }
        guard let image = make(provider) else { throw EncodeError.imageCreation }
        return image
    }

    static func clearPadding(of buffer: MTLBuffer, rows: Int, bytesPerRow: Int, used: Int) {
        let padding = bytesPerRow - used
        guard padding > 0 else { return }
        let base = buffer.contents()
        for row in 0..<rows { memset(base + row * bytesPerRow + used, 0, padding) }
    }

    func makeDataProvider(for buffer: MTLBuffer, size: Int) -> CGDataProvider? {
        let box = ReleaseBox(buffer: buffer, pool: self)
        let info = Unmanaged.passRetained(box).toOpaque()
        return CGDataProvider(dataInfo: info, data: buffer.contents(), size: size) { info, _, _ in
            guard let info else { return }
            let box = Unmanaged<ReleaseBox>.fromOpaque(info).takeRetainedValue()
            box.pool?.recycle(box.buffer)
        }
    }
}

struct DisplaySurface {
    let pixelBuffer: CVPixelBuffer
    let texture: MTLTexture
    let mapping: CVMetalTexture?
}

/// Bounded cache of `CVPixelBufferPool`s for BGRA8 IOSurface outputs (JPEG, HEIC), and a Metal texture cache over their buffers:
/// a texture made afresh over an IOSurface of a full frame costs its first command buffer 1.4 to 4 ms of mapping (measured on an
/// M5 Pro at 7008 by 4672), which the cache's texture for a pooled buffer it has seen does not.
final class DisplaySurfacePool: @unchecked Sendable {
    private struct Key: Hashable {
        let width: Int
        let height: Int

        var byteCount: Int { width * height * 4 }
    }

    private let device: MTLDevice
    private let maxIdleBytes: () -> Int
    private let lock = NSLock()
    private var pools: [Key: CVPixelBufferPool] = [:]
    private var order: [Key] = []
    private var textureCache: CVMetalTextureCache?

    init(device: MTLDevice, maxIdleBytes: @escaping () -> Int) {
        self.device = device
        self.maxIdleBytes = maxIdleBytes
    }

    var pooledByteCount: Int { lock.withLock { order.reduce(0) { $0 + $1.byteCount } } }

    func acquire(width: Int, height: Int) throws -> DisplaySurface {
        let key = Key(width: width, height: height), limit = maxIdleBytes()
        guard limit > 0, key.byteCount <= limit else {
            var buffer: CVPixelBuffer?
            let attributes: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary]
            guard CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA,
                                      attributes as CFDictionary, &buffer) == kCVReturnSuccess, let buffer,
                  let surface = CVPixelBufferGetIOSurface(buffer)?.takeUnretainedValue()
            else { throw EncodeError.imageCreation }
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: width, height: height,
                                                                      mipmapped: false)
            descriptor.usage = [.shaderWrite]
            guard let texture = device.makeTexture(descriptor: descriptor, iosurface: surface, plane: 0) else {
                throw EncodeError.imageCreation
            }
            return DisplaySurface(pixelBuffer: buffer, texture: texture, mapping: nil)
        }
        let (pool, cache): (CVPixelBufferPool, CVMetalTextureCache) = try lock.withLock {
            if textureCache == nil {
                var made: CVMetalTextureCache?
                guard CVMetalTextureCacheCreate(nil, nil, device, nil, &made) == kCVReturnSuccess, let made else {
                    throw EncodeError.imageCreation
                }
                textureCache = made
            }
            let cache = textureCache!
            CVMetalTextureCacheFlush(cache, 0)
            if let existing = pools[key] {
                if let idx = order.firstIndex(of: key) { order.remove(at: idx) }
                order.append(key)
                return (existing, cache)
            }
            var created: CVPixelBufferPool?
            let poolAttrs: [CFString: Any] = [
                kCVPixelBufferPoolMinimumBufferCountKey: 0,
                kCVPixelBufferPoolMaximumBufferAgeKey: 10.0,
            ]
            let pixelAttrs: [CFString: Any] = [
                kCVPixelBufferWidthKey: width,
                kCVPixelBufferHeightKey: height,
                kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
                kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
            ]
            guard CVPixelBufferPoolCreate(nil, poolAttrs as CFDictionary, pixelAttrs as CFDictionary, &created) == kCVReturnSuccess,
                  let created
            else { throw EncodeError.imageCreation }
            while !order.isEmpty, order.count >= 3 || order.reduce(key.byteCount, { $0 + $1.byteCount }) > limit {
                let oldest = order.removeFirst()
                if let removed = pools.removeValue(forKey: oldest) {
                    CVPixelBufferPoolFlush(removed, .excessBuffers)
                }
            }
            pools[key] = created
            order.append(key)
            return (created, cache)
        }
        var buffer: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer) == kCVReturnSuccess, let buffer else {
            throw EncodeError.imageCreation
        }
        var mapping: CVMetalTexture?
        guard CVMetalTextureCacheCreateTextureFromImage(nil, cache, buffer, nil, .bgra8Unorm, width, height, 0, &mapping) == kCVReturnSuccess,
              let mapping, let texture = CVMetalTextureGetTexture(mapping)
        else { throw EncodeError.imageCreation }
        return DisplaySurface(pixelBuffer: buffer, texture: texture, mapping: mapping)
    }

    func removeAll() {
        lock.withLock {
            for pool in pools.values { CVPixelBufferPoolFlush(pool, .excessBuffers) }
            pools.removeAll()
            order.removeAll()
            if let textureCache { CVMetalTextureCacheFlush(textureCache, 0) }
            textureCache = nil
        }
    }
}

/// The conversion is Core Image's own, the same render of the same mapped light main made in `ImageEncoder.surfacePicture`, its
/// preview's `createCGImage` and `memoryPicture`, so the bytes are those (`OutputStagesParityTests`, on a real frame): only where it
/// renders to and when it waits changed. A shader of our own was 3 times faster at the conversion but not Core Image's to the bit
/// (its `linear_to_srgb` and colour matrix are precompiled into its own library, and a sample in 300,000 came out a code apart).
final class DisplayConvertStage: @unchecked Sendable {
    private let device: MTLDevice
    private let queue: MTLCommandQueue
    let bufferPool: SharedDisplayBufferPool
    let surfacePool: DisplaySurfacePool

    init(gpu: GPU) throws {
        device = gpu.device
        queue = gpu.queue
        let pool = gpu.texturePool, maxIdle = gpu.maxIdlePoolBytes
        let idleLimit = { pool.keepsIdleTextures ? maxIdle : 0 }
        bufferPool = SharedDisplayBufferPool(device: device, maxIdleBytes: idleLimit)
        surfacePool = DisplaySurfacePool(device: device, maxIdleBytes: idleLimit)
    }

    private func resizeTarget(_ texture: MTLTexture, longEdge: Int?, gpu: GPU) throws -> (width: Int, height: Int, resized: PooledTexture?) {
        guard let longEdge else { return (texture.width, texture.height, nil) }
        let scale = Double(longEdge) / Double(max(texture.width, texture.height))
        guard scale < 1 else { return (texture.width, texture.height, nil) }
        let size = AreaResize.size(width: texture.width, height: texture.height, scale: scale)
        return (size.width, size.height, try gpu.texturePool.acquire(width: size.width, height: size.height))
    }

    private func encodeMapped(_ texture: MTLTexture, resized: PooledTexture?, space: OutputSpace, gamut: OutputGamut, givenUp: Bool,
                              gpu: GPU, resize: AreaResize, commandBuffer: MTLCommandBuffer) throws -> (MTLTexture, PooledTexture?) {
        var source = texture
        if let resized {
            try resize.encode(texture, to: resized.texture, into: commandBuffer)
            source = resized.texture
        }
        guard gamut != .clip else { return (source, nil) }
        let mapped = try gpu.outputGamutStage().encode(source, into: space, gamut: gamut, inPlace: resized != nil || givenUp,
                                                       commandBuffer: commandBuffer)
        return (mapped?.texture ?? source, mapped)
    }

    private func encodeConversion(_ source: MTLTexture, into destination: MTLTexture, space: OutputSpace, gpu: GPU,
                                  context: CIContext? = nil, commandBuffer: MTLCommandBuffer) throws {
        guard let image = CIImage(mtlTexture: source, options: [.colorSpace: gpu.workingColorSpace]) else {
            throw EncodeError.imageCreation
        }
        let upright = image.transformed(by: CGAffineTransform(scaleX: 1, y: -1).translatedBy(x: 0, y: -image.extent.height))
        (context ?? gpu.ciContext).render(upright, to: destination, commandBuffer: commandBuffer, bounds: upright.extent,
                                          colorSpace: space.colorSpace)
    }

    func surfacePicture(_ texture: MTLTexture, gpu: GPU, resize: AreaResize, space: OutputSpace, longEdge: Int?, gamut: OutputGamut,
                        consumingTexture: Bool) throws -> CGImage {
        let (width, height, resized) = try resizeTarget(texture, longEdge: longEdge, gpu: gpu)
        let surface = try surfacePool.acquire(width: width, height: height)
        guard let commandBuffer = queue.makeCommandBuffer() else { throw GPUError.noCommandQueue }
        let (source, mapped) = try encodeMapped(texture, resized: resized, space: space, gamut: gamut, givenUp: consumingTexture,
                                                gpu: gpu, resize: resize, commandBuffer: commandBuffer)
        try encodeConversion(source, into: surface.texture, space: space, gpu: gpu, commandBuffer: commandBuffer)
        commandBuffer.commit()
        withExtendedLifetime((texture, resized, mapped, surface)) { commandBuffer.waitUntilCompleted() }
        if let error = commandBuffer.error { throw error }

        let image = CIImage(cvPixelBuffer: surface.pixelBuffer, options: [.colorSpace: space.colorSpace])
        guard let picture = gpu.ciContext.createCGImage(image, from: image.extent, format: .RGBA8, colorSpace: space.colorSpace,
                                                        deferred: true)
        else { throw EncodeError.imageCreation }
        return picture
    }

    /// A preview's picture of `texture`: resized, mapped (in place where the caller gives `texture` up, as `ownsTexture` says) and
    /// converted into a pooled shared buffer in one command buffer, read where it lies by a `CGImage` laid out as the preview's
    /// `createCGImage` lays out its own (RGBA, premultiplied last, rows of a multiple of 64 bytes), which gives the buffer back
    /// when it goes. Its bytes are that `createCGImage`'s. `context` converts where given, as the preview's caller chose main's:
    /// one of its own while a develop runs, whose working memory goes with it.
    func displayImage(_ texture: MTLTexture, gpu: GPU, space: OutputSpace, gamut: OutputGamut, maxPixelSize: Int,
                      resize: AreaResize, ownsTexture: Bool = false, context: CIContext? = nil) throws -> CGImage {
        let (width, height, resized) = try resizeTarget(texture, longEdge: maxPixelSize, gpu: gpu)
        let bytesPerRow = (width * 4 + 63) / 64 * 64
        let length = bytesPerRow * height
        let buffer = try bufferPool.acquire(length: length)
        var handedOver = false
        defer { if !handedOver { bufferPool.recycle(buffer) } }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: width, height: height, mipmapped: false)
        descriptor.usage = [.shaderWrite, .renderTarget]
        descriptor.storageMode = .shared
        guard let destination = buffer.makeTexture(descriptor: descriptor, offset: 0, bytesPerRow: bytesPerRow) else {
            throw EncodeError.imageCreation
        }
        guard let commandBuffer = queue.makeCommandBuffer() else { throw GPUError.noCommandQueue }
        let (source, mapped) = try encodeMapped(texture, resized: resized, space: space, gamut: gamut, givenUp: ownsTexture,
                                                gpu: gpu, resize: resize, commandBuffer: commandBuffer)
        try encodeConversion(source, into: destination, space: space, gpu: gpu, context: context, commandBuffer: commandBuffer)
        commandBuffer.commit()
        withExtendedLifetime((texture, resized, mapped, destination, context)) { commandBuffer.waitUntilCompleted() }
        if let error = commandBuffer.error { throw error }

        SharedDisplayBufferPool.clearPadding(of: buffer, rows: height, bytesPerRow: bytesPerRow, used: width * 4)
        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue)
        handedOver = true
        return try bufferPool.image(over: buffer, size: length) { provider in
            CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: bytesPerRow,
                    space: space.colorSpace, bitmapInfo: bitmapInfo, provider: provider, decode: nil,
                    shouldInterpolate: false, intent: .defaultIntent)
        }
    }

    func removeAllCached() {
        bufferPool.removeAll()
        surfacePool.removeAll()
    }

    func memoryPicture16(_ texture: MTLTexture, colorSpace: CGColorSpace, gpu: GPU, resize: AreaResize,
                         space: OutputSpace, longEdge: Int?, gamut: OutputGamut,
                         consumingTexture: Bool, linearize: ((MTLTexture, CGColorSpace) throws -> PooledTexture)?) throws -> CGImage {
        var source = texture, sourceSpace = colorSpace
        var resized: PooledTexture?
        var linearized: PooledTexture?
        var needsResizeEncode = false
        if let longEdge {
            let scale = Double(longEdge) / Double(max(texture.width, texture.height))
            if scale < 1 {
                let sz = AreaResize.size(width: texture.width, height: texture.height, scale: scale)
                if colorSpace.name == gpu.workingColorSpace.name {
                    resized = try gpu.texturePool.acquire(width: sz.width, height: sz.height)
                    needsResizeEncode = true
                } else if let linearize {
                    let lin = try linearize(texture, colorSpace)
                    linearized = lin
                    sourceSpace = gpu.workingColorSpace
                    resized = try gpu.texturePool.acquire(width: sz.width, height: sz.height)
                    needsResizeEncode = true
                }
            }
        }

        let width = resized?.width ?? source.width
        let height = resized?.height ?? source.height
        let align = max(8, device.minimumLinearTextureAlignment(for: .rgba16Unorm))
        let bytesPerRow = ((width * 8) + align - 1) & ~(align - 1)
        let totalBytes = bytesPerRow * height
        let buffer = try bufferPool.acquire(length: totalBytes)
        var handedOver = false
        defer { if !handedOver { bufferPool.recycle(buffer) } }
        let outDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Unorm, width: width, height: height, mipmapped: false)
        outDesc.usage = [.shaderWrite, .renderTarget]
        outDesc.storageMode = .shared
        guard let outTex = buffer.makeTexture(descriptor: outDesc, offset: 0, bytesPerRow: bytesPerRow) else {
            throw EncodeError.imageCreation
        }
        guard let commandBuffer = queue.makeCommandBuffer() else { throw GPUError.noCommandQueue }

        if needsResizeEncode, let resized {
            let resizeSrc = linearized?.texture ?? texture
            try resize.encode(resizeSrc, to: resized.texture, into: commandBuffer)
            source = resized.texture
        }

        var mapped: PooledTexture?
        if sourceSpace.name == gpu.workingColorSpace.name, gamut != .clip {
            let gamutStage = try gpu.outputGamutStage()
            mapped = try gamutStage.encode(source, into: space, gamut: gamut,
                                           inPlace: resized != nil || consumingTexture,
                                           commandBuffer: commandBuffer)
            if let mapped { source = mapped.texture }
        }

        guard let ciImage = CIImage(mtlTexture: source, options: [.colorSpace: sourceSpace]) else {
            throw EncodeError.imageCreation
        }
        let flipped = ciImage.transformed(by: CGAffineTransform(scaleX: 1, y: -1).translatedBy(x: 0, y: -ciImage.extent.height))
        gpu.ciContext.render(flipped, to: outTex, commandBuffer: commandBuffer, bounds: flipped.extent, colorSpace: space.colorSpace)
        commandBuffer.commit()
        withExtendedLifetime((texture, linearized, resized, mapped, outTex)) {
            commandBuffer.waitUntilCompleted()
        }
        if let error = commandBuffer.error { throw error }

        SharedDisplayBufferPool.clearPadding(of: buffer, rows: height, bytesPerRow: bytesPerRow, used: width * 8)
        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder16Little.rawValue)
        handedOver = true
        return try bufferPool.image(over: buffer, size: totalBytes) { provider in
            CGImage(width: width, height: height, bitsPerComponent: 16, bitsPerPixel: 64,
                    bytesPerRow: bytesPerRow, space: space.colorSpace, bitmapInfo: bitmapInfo,
                    provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
        }
    }
}
