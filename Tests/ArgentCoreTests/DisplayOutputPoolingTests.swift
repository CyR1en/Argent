import CoreGraphics
import Foundation
import Metal
import Testing
@testable import ArgentCore

/// The memory the output conversion renders pictures into (`SharedDisplayBufferPool`, `DisplaySurfacePool`): handed to one
/// picture at a time, holding nothing of an earlier picture, and kept idle only within the GPU's budget.
@Suite(.serialized) struct DisplayOutputPoolingTests {
    private static func texture(_ gpu: GPU, width: Int, height: Int) throws -> MTLTexture {
        try GPU.makeTexture(device: gpu.device, width: width, height: height, usage: [.shaderRead, .shaderWrite])
    }

    /// A picture that cannot be made over a buffer gives the buffer back once: twice, the pool would hand it to two pictures.
    @Test func aPictureThatCannotBeMadeGivesItsBufferBackOnce() throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        let pool = SharedDisplayBufferPool(device: device, maxIdleBytes: { 1 << 20 })
        let buffer = try pool.acquire(length: 4096)
        #expect(throws: EncodeError.self) { try pool.image(over: buffer, size: 4096) { _ in nil } }
        #expect(pool.idleCount == 1)
        let again = try pool.acquire(length: 4096), other = try pool.acquire(length: 4096)
        #expect(again === buffer)
        #expect(other !== buffer)
    }

    /// A preview's and a TIFF's rows of a width that leaves padding hold zeros there, not what a buffer of the same length
    /// held for an earlier picture.
    @Test func aReusedBufferKeepsNothingInItsRowPadding() throws {
        let gpu = try GPU(maxIdlePoolBytes: 64 << 20)
        let stage = try gpu.displayConvertStage(), resize = try AreaResize(gpu: gpu)
        // 101 pixels: 404 bytes a preview row, laid out 448 apart; 808 a TIFF row, past a multiple of 16.
        let width = 101, height = 40
        let source = try Self.texture(gpu, width: width, height: height)

        func seed(length: Int) throws {
            let stale = try stage.bufferPool.acquire(length: length)
            memset(stale.contents(), 0xAB, length)
            stage.bufferPool.recycle(stale)
        }
        func padding(_ image: CGImage, used: Int) throws -> [UInt8] {
            let data = try #require(image.dataProvider?.data) as Data
            var bytes: [UInt8] = []
            for row in 0..<image.height {
                bytes += data[(row * image.bytesPerRow + used)..<((row + 1) * image.bytesPerRow)]
            }
            return bytes
        }

        let previewRow = (width * 4 + 63) / 64 * 64
        try seed(length: previewRow * height)
        let preview = try stage.displayImage(source, gpu: gpu, space: .sRGB, gamut: .clip, maxPixelSize: width, resize: resize)
        #expect(stage.bufferPool.idleCount == 0, "the seeded buffer was not the one reused")
        #expect(preview.bytesPerRow == previewRow)
        let previewPadding = try padding(preview, used: width * 4)
        #expect(!previewPadding.isEmpty && previewPadding.allSatisfy { $0 == 0 })

        let align = max(8, gpu.device.minimumLinearTextureAlignment(for: .rgba16Unorm))
        let tiffRow = (width * 8 + align - 1) & ~(align - 1)
        try seed(length: tiffRow * height)
        let tiff = try stage.memoryPicture16(source, colorSpace: gpu.workingColorSpace, gpu: gpu, resize: resize, space: .sRGB,
                                             longEdge: nil, gamut: .clip, consumingTexture: false, linearize: nil)
        #expect(stage.bufferPool.idleCount == 0, "the seeded buffer was not the one reused")
        #expect(tiff.bytesPerRow == tiffRow)
        #expect(try padding(tiff, used: width * 8).allSatisfy { $0 == 0 })
        withExtendedLifetime((preview, tiff)) {}
    }

    /// A JPEG's surface larger than the GPU keeps idle is not pooled, and the pools of several sizes keep no more than it
    /// between them, the oldest size let go first.
    @Test func surfacePoolsKeepWithinTheIdleBudget() throws {
        do {
            let gpu = try GPU(maxIdlePoolBytes: 1 << 20)
            let stage = try gpu.displayConvertStage(), resize = try AreaResize(gpu: gpu)
            // 1024 by 512 is 2 MiB of BGRA.
            let picture = try stage.surfacePicture(try Self.texture(gpu, width: 1024, height: 512), gpu: gpu, resize: resize,
                                                   space: .sRGB, longEdge: nil, gamut: .clip, consumingTexture: false)
            #expect(picture.width == 1024)
            #expect(stage.surfacePool.pooledByteCount == 0)
        }
        do {
            let gpu = try GPU(maxIdlePoolBytes: 3 << 20)
            let stage = try gpu.displayConvertStage(), resize = try AreaResize(gpu: gpu)
            var pooled: [Int] = []
            // 1 MiB, 1.44 MB and 1.96 MB: the third fits only alone.
            for side in [512, 600, 700] {
                let picture = try stage.surfacePicture(try Self.texture(gpu, width: side, height: side), gpu: gpu, resize: resize,
                                                       space: .sRGB, longEdge: nil, gamut: .clip, consumingTexture: false)
                #expect(picture.width == side)
                pooled.append(stage.surfacePool.pooledByteCount)
            }
            #expect(pooled == [512 * 512 * 4, 512 * 512 * 4 + 600 * 600 * 4, 700 * 700 * 4])
        }
    }
}
