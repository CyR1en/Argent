import Metal
import Testing
@testable import ArgentCore

@Suite struct TexturePoolTests {
    private func identity(_ texture: MTLTexture) -> ObjectIdentifier { ObjectIdentifier(texture as AnyObject) }

    @Test func previewReadbackLendsOneBufferExclusivelyAndTrimsIt() throws {
        let pool = TexturePool(device: try #require(MTLCreateSystemDefaultDevice()))
        let original = TexturePool.withReadback(pool: pool, bytes: 8192) { Int(bitPattern: $0) }
        #expect(pool.idleByteCount == 8192)
        TexturePool.withReadback(pool: pool, bytes: 2048) { first in
            #expect(Int(bitPattern: first) == original)
            #expect(pool.idleByteCount == 0)
            first.storeBytes(of: UInt64(137), as: UInt64.self)
            TexturePool.withReadback(pool: pool, bytes: 4096) { second in
                #expect(first != second)
                second.storeBytes(of: UInt64(918), as: UInt64.self)
            }
            #expect(first.load(as: UInt64.self) == 137)
        }
        #expect(pool.idleByteCount == 8192)
        pool.trim()
        #expect(pool.idleByteCount == 0)
        TexturePool.withReadback(pool: pool, bytes: (12 << 20) + 8) { _ in }
        #expect(pool.idleByteCount == 0)
    }

    @Test func previewReadbackYieldsToTexturesAndDevelopMemoryPolicy() throws {
        let pool = TexturePool(device: try #require(MTLCreateSystemDefaultDevice()), maxIdleBytes: 2048)
        TexturePool.withReadback(pool: pool, bytes: 1024) { _ in }
        #expect(pool.idleByteCount == 1024)
        _ = try pool.acquire(width: 16, height: 16)
        #expect(pool.idleCount == 1 && pool.idleByteCount == 2048)
        TexturePool.withReadback(pool: pool, bytes: 1024) { _ in }
        #expect(pool.idleCount == 1 && pool.idleByteCount == 2048)
        pool.trim()
        TexturePool.withReadback(pool: pool, bytes: 1024) { _ in pool.keepsIdleTextures = false }
        #expect(pool.idleByteCount == 0)
        pool.keepsIdleTextures = true
        TexturePool.withReadback(pool: pool, bytes: 1024) { _ in }
        #expect(pool.idleByteCount == 1024)
        pool.keepsIdleTextures = false
        #expect(pool.idleByteCount == 0)
    }

    @Test func reusesATextureOnceItsLeaseEnds() throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        let pool = TexturePool(device: device)
        var first: ObjectIdentifier
        do {
            let lease = try pool.acquire(width: 64, height: 32)
            first = identity(lease.texture)
            withExtendedLifetime(lease) { #expect(pool.idleCount == 0) }
        }
        #expect(pool.idleCount == 1)

        let again = try pool.acquire(width: 64, height: 32)
        #expect(identity(again.texture) == first)
        #expect(pool.allocationCount == 1)
        #expect(pool.idleCount == 0)
    }

    @Test func keepsATextureCheckedOutWhileItIsHeld() throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        let pool = TexturePool(device: device)
        let held = try pool.acquire(width: 16, height: 16)
        let other = try pool.acquire(width: 16, height: 16)
        withExtendedLifetime((held, other)) {
            #expect(identity(held.texture) != identity(other.texture))
            #expect(pool.allocationCount == 2)
        }
    }

    @Test func doesNotMixSizesOrUsages() throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        let pool = TexturePool(device: device)
        do {
            _ = try pool.acquire(width: 16, height: 16)
        }
        let differentSize = try pool.acquire(width: 16, height: 17)
        let differentUsage = try pool.acquire(width: 16, height: 16, usage: .shaderRead)
        withExtendedLifetime((differentSize, differentUsage)) {
            #expect(differentSize.height == 17)
            #expect(differentUsage.texture.usage == .shaderRead)
            #expect(pool.allocationCount == 3)
            #expect(pool.idleCount == 1)
        }
    }

    /// A field in `rg32Float` and a frame in `rgba16Float` of one size are kept apart, at the
    /// same eight bytes a pixel.
    @Test func doesNotMixFormats() throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        let pool = TexturePool(device: device)
        do {
            _ = try pool.acquire(width: 16, height: 16, pixelFormat: .rg32Float)
        }
        #expect(pool.idleByteCount == 16 * 16 * 8)
        let frame = try pool.acquire(width: 16, height: 16)
        let field = try pool.acquire(width: 16, height: 16, pixelFormat: .rg32Float)
        withExtendedLifetime((frame, field)) {
            #expect(frame.texture.pixelFormat == .rgba16Float && field.texture.pixelFormat == .rg32Float)
            #expect(pool.allocationCount == 2)
            #expect(pool.idleCount == 0)
        }
    }

    @Test func freesTexturesReturnedPastTheIdleCap() throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        // Room for exactly one 4 by 4 rgba16Float texture, which is 128 bytes.
        let pool = TexturePool(device: device, maxIdleBytes: 128)
        do {
            let first = try pool.acquire(width: 4, height: 4)
            let second = try pool.acquire(width: 4, height: 4)
            withExtendedLifetime((first, second)) {}
        }
        #expect(pool.allocationCount == 2)
        #expect(pool.idleCount == 1)
    }

    /// A texture returned to a full pool takes the place of the one that has waited longest, and a texture taken
    /// and returned has waited the least: the pool follows the sizes in use.
    @Test func aFullPoolFreesTheTextureThatHasWaitedLongest() throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        // 4 by 4 is 128 bytes, 4 by 5 is 160 and 4 by 6 is 192: one byte short of room for all three.
        let pool = TexturePool(device: device, maxIdleBytes: 479)
        do { _ = try pool.acquire(width: 4, height: 4) }
        do { _ = try pool.acquire(width: 4, height: 5) }
        // The 4 by 4 goes out and comes back, so the 4 by 5 is now the one that has waited longest.
        do { _ = try pool.acquire(width: 4, height: 4) }
        #expect(pool.allocationCount == 2)
        #expect(pool.idleByteCount == 288)

        do { _ = try pool.acquire(width: 4, height: 6) }
        #expect(pool.allocationCount == 3)
        #expect(pool.idleCount == 2)
        #expect(pool.idleByteCount == 320)

        // The 4 by 4 and the 4 by 6 are still there; the 4 by 5 was freed and has to be made again.
        let small = try pool.acquire(width: 4, height: 4)
        let tall = try pool.acquire(width: 4, height: 6)
        #expect(pool.allocationCount == 3)
        #expect(pool.idleCount == 0)
        let middle = try pool.acquire(width: 4, height: 5)
        #expect(pool.allocationCount == 4)
        withExtendedLifetime((small, tall, middle)) {}
    }

    /// As many of the oldest are freed as the newcomer needs, and no more.
    @Test func aLargeTextureFreesAsManyOfTheOldestAsItNeeds() throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        // Room for three 4 by 4 textures of 128 bytes.
        let pool = TexturePool(device: device, maxIdleBytes: 384)
        do {
            let three = try (0..<3).map { _ in try pool.acquire(width: 4, height: 4) }
            withExtendedLifetime(three) {}
        }
        #expect(pool.idleCount == 3)
        // 4 by 8 is 256 bytes: two of the three have to go.
        do { _ = try pool.acquire(width: 4, height: 8) }
        #expect(pool.idleCount == 2)
        #expect(pool.idleByteCount == 384)
        let wide = try pool.acquire(width: 4, height: 8)
        let small = try pool.acquire(width: 4, height: 4)
        #expect(pool.allocationCount == 4)
        #expect(pool.idleCount == 0)
        withExtendedLifetime((wide, small)) {}
    }

    /// A texture the pool could never hold is freed without costing the pool what it holds.
    @Test func aTextureLargerThanTheCapIsFreedAndFreesNothing() throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        let pool = TexturePool(device: device, maxIdleBytes: 128)
        do { _ = try pool.acquire(width: 4, height: 4) }
        do { _ = try pool.acquire(width: 8, height: 8) }
        #expect(pool.idleCount == 1)
        #expect(pool.idleByteCount == 128)
        let small = try pool.acquire(width: 4, height: 4)
        #expect(pool.allocationCount == 2)
        withExtendedLifetime(small) {}
    }

    @Test func trimDropsIdleTextures() throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        let pool = TexturePool(device: device)
        do {
            _ = try pool.acquire(width: 8, height: 8)
        }
        #expect(pool.idleCount == 1)
        pool.trim()
        #expect(pool.idleCount == 0)
    }

    @Test func unpooledTexturesNeverEnterThePool() throws {
        let gpu = try GPU()
        let before = gpu.texturePool.idleCount
        do {
            let lease = PooledTexture(unpooled: try gpu.makeTexture(width: 8, height: 8))
            #expect(lease.width == 8)
        }
        #expect(gpu.texturePool.idleCount == before)
    }
}
