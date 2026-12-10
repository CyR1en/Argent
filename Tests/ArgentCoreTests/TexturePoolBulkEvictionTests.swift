import Metal
import Testing
@testable import ArgentCore

@Suite struct TexturePoolBulkEvictionTests {
    /// A texture returned over many small idle ones, of two sizes returned in turn, frees the oldest it needs in the order they
    /// came back, whichever size each is, and keeps the rest of both sizes waiting.
    @Test func aLargeTextureOverManySmallOnesFreesTheOldestInOrder() throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        // 4 by 4 is 128 bytes and 4 by 5 is 160: 200 of them, the sizes in turn, are 28,800 bytes, the cap.
        let pool = TexturePool(device: device, maxIdleBytes: 28_800)
        do {
            var held = try (0..<200).map { try pool.acquire(width: 4, height: $0 % 2 == 0 ? 4 : 5) }
            // Given back one at a time, in the order they were made.
            while !held.isEmpty { held.removeFirst() }
        }
        #expect(pool.idleCount == 200)
        #expect(pool.idleByteCount == 28_800)

        // 4 by 64 is 2,048 bytes: the 15 oldest (8 of 4 by 4 and 7 of 4 by 5, 2,144 bytes) make room, and no more.
        do { _ = try pool.acquire(width: 4, height: 64) }
        #expect(pool.idleCount == 186)
        #expect(pool.idleByteCount == 28_800 - 2_144 + 2_048)

        // What is left is 92 of 4 by 4, 93 of 4 by 5 and the 4 by 64, all reused without a new allocation.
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
