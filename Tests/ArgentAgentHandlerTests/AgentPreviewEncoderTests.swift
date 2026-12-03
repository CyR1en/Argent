@testable import ArgentApp
import CoreGraphics
import Foundation
import ImageIO
import Testing

struct AgentPreviewEncoderTests {
    private let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!

    @Test func keepsOnlyStructuralHeadersAndKnownProfile() throws {
        let image = try measurementFixture(Array(repeating: 127, count: 32 * 24 * 4), width: 32, height: 24)
        let jpeg = try #require(AgentPreviewEncoder.encode(image))
        let source = try #require(CGImageSourceCreateWithData(jpeg as CFData, nil))
        let properties = try #require(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any])
        for key in [kCGImagePropertyExifDictionary, kCGImagePropertyExifAuxDictionary, kCGImagePropertyGPSDictionary,
                    kCGImagePropertyIPTCDictionary, kCGImagePropertyTIFFDictionary, kCGImageProperty8BIMDictionary] {
            #expect(properties[key as String] == nil)
        }
        let metadata = CGImageSourceCopyMetadataAtIndex(source, 0, nil)
        #expect(metadata.flatMap(CGImageMetadataCopyTags).map { CFArrayGetCount($0) } ?? 0 == 0)

        let profile = try #require(sRGB.copyICCData()) as Data
        let header = Data("ICC_PROFILE\0".utf8) + Data([1, 1])
        #expect(jpeg.starts(with: [0xff, 0xd8]))
        var offset = 2
        var markers: [UInt8] = []
        while offset + 4 <= jpeg.count {
            #expect(jpeg[offset] == 0xff)
            let marker = jpeg[offset + 1]
            let length = Int(jpeg[offset + 2]) * 256 + Int(jpeg[offset + 3])
            let end = offset + 2 + length
            try #require(length >= 2 && end <= jpeg.count)
            markers.append(marker)
            if marker == 0xe0 {
                #expect(jpeg[offset + 4..<end] == Data("JFIF\0".utf8) + Data([1, 1, 0, 0, 1, 0, 1, 0, 0]))
            }
            if marker == 0xe2 {
                #expect(jpeg[offset + 4..<end] == header + profile)
            }
            if marker == 0xda { break }
            offset = end
        }
        #expect(Set(markers).isSubset(of: [0xe0, 0xe2, 0xc0, 0xc4, 0xdb, 0xdd, 0xda]))
        #expect(markers.filter { $0 == 0xe2 }.count == 1)
        #expect(markers.last == 0xda)
        #expect(jpeg.suffix(2).elementsEqual([0xff, 0xd9]))
        let decoded = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        #expect(decoded.width == 32 && decoded.height == 24)
        #expect(decoded.colorSpace?.name == CGColorSpace.sRGB)
    }

    @Test func convertsDisplayP3ToSRGBWithinTwoCodes() throws {
        let p3 = try #require(CGColorSpace(name: CGColorSpace.displayP3))
        let patch: [UInt8] = [179, 77, 77, 0]
        let components = patch.prefix(3).map { CGFloat($0) / 255 } + [1]
        let color = try #require(CGColor(colorSpace: p3, components: components))
        let expected = try #require(color.converted(to: sRGB, intent: .defaultIntent, options: nil)?.components)
        let pixels = Array(repeating: patch, count: 32 * 24).flatMap { $0 }
        let image = try measurementFixture(pixels, width: 32, height: 24, space: p3)
        let jpeg = try #require(AgentPreviewEncoder.encode(image))
        let source = try #require(CGImageSourceCreateWithData(jpeg as CFData, nil))
        let decoded = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        let measured = try #require(FrameMeasurements.measure(decoded))
        let codes = [measured.channelMeans.red, measured.channelMeans.green, measured.channelMeans.blue]
        for channel in 0..<3 {
            #expect(abs(codes[channel] - (expected[channel] * 255).rounded()) <= 2)
        }
    }
}
