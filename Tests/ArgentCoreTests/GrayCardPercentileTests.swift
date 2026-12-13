import ArgentCore
import Metal
import Testing

@Suite struct GrayCardPercentileTests {
    @Test func selectedLuminancesMatchTheFullSort() throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        func check(_ pixels: [SIMD4<Float16>]) throws {
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .rgba16Float, width: pixels.count, height: 1, mipmapped: false)
            descriptor.storageMode = .shared
            let texture = try #require(device.makeTexture(descriptor: descriptor))
            pixels.withUnsafeBytes {
                texture.replace(region: MTLRegionMake2D(0, 0, pixels.count, 1), mipmapLevel: 0,
                                withBytes: $0.baseAddress!, bytesPerRow: $0.count)
            }
            let sorted = pixels.map { pixel in
                0.2627 * Double(pixel.x) + 0.6780 * Double(pixel.y) + 0.0593 * Double(pixel.z)
            }.sorted()
            func percentile(_ p: Double) -> Double { sorted[Int(p * Double(sorted.count - 1))] }
            let reading = GrayCard.read(texture, fraction: 1)
            let spread = percentile(0.9) / max(percentile(0.1), 1e-9)
            #expect(reading.luminance.bitPattern == percentile(0.5).bitPattern)
            #expect(reading.spread.bitPattern == spread.bitPattern)
        }

        // Unequal channels, odd and even counts, and small boxes where several ranks coincide.
        let colours = (0..<4093).map { (i: Int) -> SIMD4<Float16> in
            let red = Float16(i * 37 % 251) / 512
            let green = Float16(i * 13 % 73) / 128
            let blue = Float16(i * 17 % 113) / 256
            return SIMD4(red, green, blue, 1)
        }
        for count in [1, 2, 3, 4, 9, 10, 11, 12, 20, 21, 22, 4092, 4093] {
            try check(Array(colours.prefix(count)))
        }

        // Many ties, with the low percentile below the denominator floor.
        let bands = (0..<1000).map { SIMD4<Float16>(repeating: Float16($0 % 5 - 1) / 16) }
        try check(bands)
        try check(bands.sorted { $0.x < $1.x })
        try check(bands.sorted { $0.x > $1.x })
        try check([.one, .zero, SIMD4(repeating: -0.0)])
    }
}
