import Foundation
import Metal

/// Hands out full-frame `rgba16Float` textures, fields in `rg32Float` and a 16-bit render's dye amounts in
/// `rgba32Float` (`DyeStorage.float32`), and takes them back when the lease ends.
///
/// A 33 MP frame is 262 MB. Allocating one per pass cost 20 to 110 ms of wall time
/// against 7 ms of GPU time in the M0 spike, so a roll allocates its working set once
/// and reuses it. Safe to call from any thread.
public final class TexturePool: @unchecked Sendable {
    struct Key: Hashable {
        let width: Int
        let height: Int
        let usage: UInt
        let pixelFormat: UInt

        /// `rgba16Float` and `rg32Float` are both eight bytes a pixel, `rgba32Float` sixteen.
        var byteCount: Int { width * height * (pixelFormat == MTLPixelFormat.rgba32Float.rawValue ? 16 : 8) }
    }

    private let device: MTLDevice
    private let maxIdleBytes: Int
    private var keepsIdle = true
    private let lock = NSLock()
    private var idle: [Key: [MTLTexture]] = [:]
    /// One key per idle texture, in the order they came back: the first is the one that has waited longest. Each key's
    /// textures in `idle` are in the same order, so the first key's first texture is the one to free.
    private var lruKeys: [Key] = []
    private var idleBytes = 0
    private var allocations = 0
    private var readback: Readback?

    /// The CPU reads a preview's half floats for exposure analysis. One idle
    /// buffer can use spare pool space. A returned texture always has priority.
    private final class Readback {
        let bytes: Int
        let pointer: UnsafeMutableRawPointer

        init(bytes: Int) {
            self.bytes = bytes
            pointer = .allocate(byteCount: bytes, alignment: 64)
        }

        deinit { pointer.deallocate() }
    }

    /// `maxIdleBytes` caps what the pool keeps while nothing is using it. A texture returned past the cap takes the
    /// place of the idle ones that have waited longest, which are freed, so a roll that mixes frame sizes can neither
    /// pin memory nor fill the pool with sizes it no longer renders. A texture larger than the cap is freed itself.
    /// The default holds three full-size frames.
    public init(device: MTLDevice, maxIdleBytes: Int = 800_000_000) {
        self.device = device
        self.maxIdleBytes = maxIdleBytes
    }

    /// Textures the pool has had to create, as opposed to reuse. Steady state is zero growth.
    public var allocationCount: Int { lock.withLock { allocations } }

    /// Textures waiting for reuse.
    public var idleCount: Int { lock.withLock { idle.values.reduce(0) { $0 + $1.count } } }

    /// The bytes held for reuse, including the preview readback.
    public var idleByteCount: Int { lock.withLock { idleBytes + (readback?.bytes ?? 0) } }

    /// Hand out the buffer exclusively until the synchronous read and measurement
    /// finish. A large frame can need hundreds of MB, so only cache up to 12 MiB.
    static func withReadback<R>(pool: TexturePool?, bytes: Int, _ body: (UnsafeMutableRawPointer) -> R) -> R {
        guard let pool, bytes <= min(12 << 20, pool.maxIdleBytes) else {
            let fresh = UnsafeMutableRawPointer.allocate(byteCount: bytes, alignment: 64)
            defer { fresh.deallocate() }
            return body(fresh)
        }
        let buffer = pool.lock.withLock { () -> Readback? in
            guard let buffer = pool.readback, buffer.bytes >= bytes else { return nil }
            pool.readback = nil
            return buffer
        } ?? Readback(bytes: bytes)
        let result = body(buffer.pointer)
        pool.lock.withLock {
            if pool.keepsIdle, buffer.bytes <= pool.maxIdleBytes - pool.idleBytes,
               buffer.bytes > (pool.readback?.bytes ?? 0) {
                pool.readback = buffer
            }
        }
        return result
    }

    /// `pixelFormat` is `rgba16Float`, `rg32Float` for two channels at full precision, or `rgba32Float` for four.
    public func acquire(width: Int, height: Int, usage: MTLTextureUsage = [.shaderRead, .shaderWrite],
                        pixelFormat: MTLPixelFormat = .rgba16Float) throws -> PooledTexture {
        precondition(pixelFormat == .rgba16Float || pixelFormat == .rg32Float || pixelFormat == .rgba32Float, "unsupported pool format")
        let key = Key(width: width, height: height, usage: usage.rawValue, pixelFormat: pixelFormat.rawValue)
        let reused: MTLTexture? = lock.withLock {
            guard let texture = idle[key]?.popLast() else { return nil }
            if let idx = lruKeys.lastIndex(of: key) { lruKeys.remove(at: idx) }
            idleBytes -= key.byteCount
            return texture
        }
        if let reused { return PooledTexture(texture: reused, pool: self, key: key) }

        let texture = try GPU.makeTexture(device: device, width: width, height: height, usage: usage,
                                          pixelFormat: pixelFormat)
        lock.withLock { allocations += 1 }
        return PooledTexture(texture: texture, pool: self, key: key)
    }

    /// Frees every idle texture, for example under memory pressure.
    public func trim() {
        lock.withLock {
            readback = nil
            idle.removeAll()
            lruKeys.removeAll()
            idleBytes = 0
        }
    }

    /// Whether a texture given back is kept for reuse, up to `maxIdleBytes`; turning it off frees the
    /// idle ones, and until it is on again each texture given back is freed.
    public var keepsIdleTextures: Bool {
        get { lock.withLock { keepsIdle } }
        set {
            lock.withLock {
                keepsIdle = newValue
                if !newValue {
                    readback = nil
                    idle.removeAll()
                    lruKeys.removeAll()
                    idleBytes = 0
                }
            }
        }
    }

    fileprivate func recycle(_ texture: MTLTexture, key: Key) {
        lock.withLock {
            guard keepsIdle, key.byteCount <= maxIdleBytes else { return }
            // The oldest counted off first and taken from the front of each queue once, so a large texture returned over many
            // small idle ones holds the lock for a pass over them, not one shift of every queue per texture freed.
            var freed = 0
            var freedOf: [Key: Int] = [:]
            while idleBytes + key.byteCount > maxIdleBytes, freed < lruKeys.count {
                let oldest = lruKeys[freed]
                freed += 1
                freedOf[oldest, default: 0] += 1
                idleBytes -= oldest.byteCount
            }
            if freed > 0 {
                lruKeys.removeFirst(freed)
                for (oldest, count) in freedOf {
                    if let waiting = idle[oldest]?.count { idle[oldest]?.removeFirst(min(count, waiting)) }
                }
            }
            guard idleBytes + key.byteCount <= maxIdleBytes else { return }
            if let buffer = readback, buffer.bytes > maxIdleBytes - idleBytes - key.byteCount { readback = nil }
            idle[key, default: []].append(texture)
            lruKeys.append(key)
            idleBytes += key.byteCount
        }
    }
}

/// A texture on loan from a `TexturePool`. It goes back to the pool when the last
/// reference is released, so keep it alive until the GPU has finished with it.
public final class PooledTexture {
    public let texture: MTLTexture
    private let home: (pool: TexturePool, key: TexturePool.Key)?
    var pool: TexturePool? { home?.pool }
    /// A number no other `PooledTexture` of this process has had, for caches keyed by what a texture held when it was made, such as a
    /// smart mask's refinement of one decode (`MaskGuideID`). A texture the pool hands out again is a new loan with a new serial, so an
    /// entry keyed by it can never be mistaken for another decode's, as an object's address could once the object is gone.
    public let serial: UInt64 = PooledTexture.serials.next()

    fileprivate init(texture: MTLTexture, pool: TexturePool, key: TexturePool.Key) {
        self.texture = texture
        self.home = (pool, key)
    }

    /// Wraps a texture that no pool owns, so code that allocates its own can still hand
    /// one to the render graph.
    public init(unpooled texture: MTLTexture) {
        self.texture = texture
        self.home = nil
    }

    public var width: Int { texture.width }
    public var height: Int { texture.height }

    private final class Serials: @unchecked Sendable {
        private let lock = NSLock()
        private var last: UInt64 = 0
        func next() -> UInt64 { lock.withLock { last += 1; return last } }
    }
    private static let serials = Serials()

    deinit {
        if let home { home.pool.recycle(texture, key: home.key) }
    }
}
