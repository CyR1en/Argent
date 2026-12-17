import Metal
import Testing
@testable import ArgentCore

@Suite struct TexturePoolBulkEvictionTests {
    @Test func aLargeTextureOverManySmallOnesFreesTheOldestInOrder() throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        let pool = TexturePool(device: device, maxIdleBytes: 28_800)
        do {
            var held = try (0..<200).map { try pool.acquire(width: 4, height: $0 % 2 == 0 ? 4 : 5) }
            while !held.isEmpty { held.removeFirst() }
        }
        #expect(pool.idleCount == 200)
        #expect(pool.idleByteCount == 28_800)

        do { _ = try pool.acquire(width: 4, height: 64) }
        #expect(pool.idleCount == 186)
        #expect(pool.idleByteCount == 28_800 - 2_144 + 2_048)

        let allocated = pool.allocationCount
        let small = try (0..<92).map { _ in try pool.acquire(width: 4, height: 4) }
        let tall = try (0..<93).map { _ in try pool.acquire(width: 4, height: 5) }
        let wide = try pool.acquire(width: 4, height: 64)
        #expect(pool.allocationCount == allocated)
        #expect(pool.idleCount == 0)
        #expect(pool.idleByteCount == 0)
        withExtendedLifetime((small, tall, wide)) {}
    }
}
