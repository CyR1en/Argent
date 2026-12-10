import ArgentCore
import Foundation
import Metal
import Testing
@testable import ArgentRoll

/// The disk cache as the app makes it (`LinearDiskCache(folder:)`, its writes on lanes), stored to twice under one key.
@Suite struct LinearDiskCacheOrderTests {
    private static func frame(_ gpu: GPU, width: Int, height: Int, value: UInt16) throws -> LinearFrame {
        let texture = try gpu.texturePool.acquire(width: width, height: height)
        let values = [UInt16](repeating: value, count: width * height * 4)
        values.withUnsafeBytes {
            texture.texture.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0, withBytes: $0.baseAddress!,
                                    bytesPerRow: width * 8)
        }
        return LinearFrame(image: texture, decoderVersion: "9", scale: 1)
    }

    /// One queue wrote every entry, so the picture stored last under a key was the one kept. A large picture and then a small
    /// one: on lanes of their own the small one's write ends first and the large one's lands over it.
    @Test func aKeyStoredTwiceKeepsThePictureStoredLast() throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let gpu = try GPU(maxIdlePoolBytes: 64 << 20)
        let cache = LinearDiskCache(folder: folder)
        for trial in 0..<8 {
            let earlier = try Self.frame(gpu, width: 1200, height: 800, value: UInt16(2 * trial))
            let later = try Self.frame(gpu, width: 64, height: 64, value: UInt16(2 * trial + 1))
            cache.store(earlier, key: "a-key-stored-twice")
            cache.store(later, key: "a-key-stored-twice")
            cache.flush()
            let kept = try #require(cache.load("a-key-stored-twice", pool: gpu.texturePool))
            #expect(kept.width == 64 && kept.height == 64, "trial \(trial): kept \(kept.width) by \(kept.height)")
            // The size alone would pass on an earlier trial's small picture if both of this trial's writes were lost.
            var texel = [UInt16](repeating: 0, count: 4)
            texel.withUnsafeMutableBytes {
                kept.texture.getBytes($0.baseAddress!, bytesPerRow: 8, from: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0)
            }
            #expect(texel == [UInt16](repeating: UInt16(2 * trial + 1), count: 4), "trial \(trial): kept \(texel)")
        }
    }
}
