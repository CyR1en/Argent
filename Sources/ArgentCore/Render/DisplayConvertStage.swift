import CoreGraphics
import CoreImage
import CoreVideo
import Foundation
import Metal

/// Bounded pool of shared `MTLBuffer`s backing zero-copy `CGDataProvider` images (`rgba8` previews and `rgba16` TIFFs).
/// Respects `TexturePool.maxIdleBytes`: when idle bytes are 0 (memory-gate tests), returned buffers are released immediately.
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

    /// Buffers waiting for reuse, for tests.
    var idleCount: Int { lock.withLock { idle.count } }

    /// A `CGImage` `make` lays over a zero-copy provider of `buffer`'s first `size` bytes, which gives `buffer` back to the
    /// pool when the image goes. Where the image cannot be made the provider gives it back as it goes, and only it: `buffer`
    /// is the pool's again exactly once, never twice, which would hand it to two pictures at the same time.
    func image(over buffer: MTLBuffer, size: Int, _ make: (CGDataProvider) -> CGImage?) throws -> CGImage {
        guard let provider = makeDataProvider(for: buffer, size: size) else {
            recycle(buffer)
            throw EncodeError.imageCreation
        }
        guard let image = make(provider) else { throw EncodeError.imageCreation }
        return image
    }

    /// Zeroes the bytes past each of `rows` rows' first `used` in `buffer`, laid out `bytesPerRow` apart: the GPU writes only a
    /// row's pixels, and a pooled buffer's padding would otherwise keep what an earlier picture of another width left there,
    /// in the bytes `CGImage.dataProvider` gives.
    static func clearPadding(of buffer: MTLBuffer, rows: Int, bytesPerRow: Int, used: Int) {
        let padding = bytesPerRow - used
        guard padding > 0 else { return }
        let base = buffer.contents()
        for row in 0..<rows { memset(base + row * bytesPerRow + used, 0, padding) }
    }

    /// Wraps `buffer` in a zero-copy `CGDataProvider` that recycles `buffer` back into this pool when the `CGImage` drops.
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

/// A BGRA8 IOSurface picture's pixel buffer and the texture the GPU writes it through. `mapping` keeps the texture cache's entry
/// alive until the GPU is done with it.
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

        /// A buffer's pixels, four bytes each.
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

    /// Bytes of a buffer of each size pooled, for tests: what the pools keep idle once their buffers are given back, the most
    /// `maxIdleBytes` lets them. The count is a buffer a size: two pictures of one size made at once leave that size's pool
    /// two, the second until it has idled for the pool's buffer age, ten seconds.
    var pooledByteCount: Int { lock.withLock { order.reduce(0) { $0 + $1.byteCount } } }

    /// A surface of `width` by `height`: from a pool of its size, made where none is and the pools' sizes, a buffer of each,
    /// fit in `maxIdleBytes` with it (the oldest sizes' pools let go to make room); a surface of its own where they do not
    /// keep idle surfaces, or one of this size is larger than they may keep.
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
            // Lets go of the mappings of buffers no longer handed out.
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

/// The output conversion behind `ImageEncoder.picture` (JPEG, HEIC, 16-bit TIFF) and `GPU.displayImage` (previews): an optional
/// area resize, the output gamut mapping and Core Image's conversion of display-linear working light into the output space, encoded
/// into one command buffer, into reused memory a `CGImage` reads where it lies.
///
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
        // Kept between uses only as the texture pool keeps its own, so a develop's or a memory gate's policy holds for these too.
        let idleLimit = { pool.keepsIdleTextures ? maxIdle : 0 }
        bufferPool = SharedDisplayBufferPool(device: device, maxIdleBytes: idleLimit)
        surfacePool = DisplaySurfacePool(device: device, maxIdleBytes: idleLimit)
    }

    /// The size `texture` comes to with its longer side at most `longEdge`, as `ImageEncoder.picture` and the previews size it
    /// (`AreaResize.size` at `longEdge` over the longer side, where that is below 1), and a pooled texture of it to resize into, or
    /// `texture`'s own size and `nil` where it is no larger.
    private func resizeTarget(_ texture: MTLTexture, longEdge: Int?, gpu: GPU) throws -> (width: Int, height: Int, resized: PooledTexture?) {
        guard let longEdge else { return (texture.width, texture.height, nil) }
        let scale = Double(longEdge) / Double(max(texture.width, texture.height))
        guard scale < 1 else { return (texture.width, texture.height, nil) }
        let size = AreaResize.size(width: texture.width, height: texture.height, scale: scale)
        return (size.width, size.height, try gpu.texturePool.acquire(width: size.width, height: size.height))
    }

    /// Encodes the resize of `texture` into `resized` (where there is one) and the gamut mapping of the result, as main's
    /// `ImageEncoder.picture` ran them: the resized picture, or a texture the caller gives up, mapped in place, another into a
    /// copy. Returns the texture holding the mapped light and the copy to hold until the command buffer is done.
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

    /// Encodes Core Image's conversion of `source` (display-linear light in the working space) into `destination`, an 8-bit
    /// texture of its size, top row first, in `space`, by `context` where the caller has one of its own and the GPU's otherwise.
    private func encodeConversion(_ source: MTLTexture, into destination: MTLTexture, space: OutputSpace, gpu: GPU,
                                  context: CIContext? = nil, commandBuffer: MTLCommandBuffer) throws {
        guard let image = CIImage(mtlTexture: source, options: [.colorSpace: gpu.workingColorSpace]) else {
            throw EncodeError.imageCreation
        }
        let upright = image.transformed(by: CGAffineTransform(scaleX: 1, y: -1).translatedBy(x: 0, y: -image.extent.height))
        (context ?? gpu.ciContext).render(upright, to: destination, commandBuffer: commandBuffer, bounds: upright.extent,
                                          colorSpace: space.colorSpace)
    }

    /// A JPEG's or HEIC's picture of `texture` (display-linear light in the working space): resized, mapped and converted into a
    /// pooled BGRA8 IOSurface in one command buffer, then handed to ImageIO through Core Image as `ImageEncoder.surfacePicture`
    /// hands its surface, the same bytes.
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

    /// A 16-bit TIFF's picture (RGBX, 16 bits a sample, little-endian), as `ImageEncoder.memoryPicture` makes it from main's
    /// mapped light: resized (through `linearize` first for a source in another space), mapped and converted by Core Image into
    /// a pooled shared buffer through an `rgba16Unorm` texture, in one command buffer, read where it lies. The same samples as
    /// `createCGImage(..., format: .RGBA16)`.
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
