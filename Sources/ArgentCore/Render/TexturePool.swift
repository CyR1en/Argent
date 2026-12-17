import Foundation
import Metal

public final class TexturePool: @unchecked Sendable {
    struct Key: Hashable {
        let width: Int
        let height: Int
        let usage: UInt
        let pixelFormat: UInt

        var byteCount: Int { width * height * (pixelFormat == MTLPixelFormat.rgba32Float.rawValue ? 16 : 8) }
    }

    private let device: MTLDevice
    private let maxIdleBytes: Int
    private var keepsIdle = true
    private let lock = NSLock()
    private var idle: [Key: [MTLTexture]] = [:]
    private var lruKeys: [Key] = []
    private var idleBytes = 0
    private var allocations = 0
    private var readback: Readback?

    private final class Readback {
        let bytes: Int
        let pointer: UnsafeMutableRawPointer

        init(bytes: Int) {
            self.bytes = bytes
            pointer = .allocate(byteCount: bytes, alignment: 64)
        }

        deinit { pointer.deallocate() }
    }

    public init(device: MTLDevice, maxIdleBytes: Int = 800_000_000) {
        self.device = device
        self.maxIdleBytes = maxIdleBytes
    }

    public var allocationCount: Int { lock.withLock { allocations } }

    public var idleCount: Int { lock.withLock { idle.values.reduce(0) { $0 + $1.count } } }

    public var idleByteCount: Int { lock.withLock { idleBytes + (readback?.bytes ?? 0) } }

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

    public func trim() {
        lock.withLock {
            readback = nil
            idle.removeAll()
            lruKeys.removeAll()
            idleBytes = 0
        }
    }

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

public final class PooledTexture {
    public let texture: MTLTexture
    private let home: (pool: TexturePool, key: TexturePool.Key)?
    var pool: TexturePool? { home?.pool }
    public let serial: UInt64 = PooledTexture.serials.next()

    fileprivate init(texture: MTLTexture, pool: TexturePool, key: TexturePool.Key) {
        self.texture = texture
        self.home = (pool, key)
    }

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
