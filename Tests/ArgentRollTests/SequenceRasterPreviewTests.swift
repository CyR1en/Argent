import ArgentCore
import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import ArgentRoll

/// The geometry raster read from a frame's embedded preview (`SequenceRaster.preview`).
@Suite struct SequenceRasterPreviewTests {
    /// A preview `width` by `height` whose left half is clear and right half opaque mid grey, as a PNG.
    private static func halfClearPNG(width: Int, height: Int) throws -> Data {
        let context = try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                             space: CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.clear(CGRect(x: 0, y: 0, width: width, height: height))
        context.setFillColor(red: 0.5, green: 0.5, blue: 0.5, alpha: 1)
        context.fill(CGRect(x: width / 2, y: 0, width: width - width / 2, height: height))
        let image = try #require(context.makeImage())
        let data = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        #expect(CGImageDestinationFinalize(destination))
        return data as Data
    }

    /// The clear part of a preview with alpha reads as black, as drawn over zeroes, every time, whatever the memory held before.
    @Test func aPreviewsClearPixelsReadAsBlack() throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let width = 120, height = 80
        let png = try Self.halfClearPNG(width: width, height: height)
        let url = folder.appendingPathComponent("preview.ARW")
        try png.write(to: url)
        var info = ARWFrameInfo()
        info.preview = .init(offset: 0, length: png.count)
        let frame = Frame(id: 0, url: url, info: info)
        let black = log2(Float(1) / 255)
        for _ in 0..<32 {
            // Memory of the raster's size let go full of white first, which a buffer not cleared may be given again.
            for _ in 0..<8 { _ = [UInt8](repeating: 0xFF, count: width * height).withUnsafeBufferPointer { $0.count } }
            let raster = try #require(SequenceRaster.preview(frame))
            // Required, not expected: a preview of another size would index past `light` below. `preview` gives a `light` of
            // width times height, which the third requirement holds it to.
            try #require(raster.width == width && raster.height == height)
            try #require(raster.light.count == width * height)
            let clear = (0..<height).flatMap { y in (0..<width / 2).map { raster.light[y * width + $0] } }
            #expect(clear.allSatisfy { $0 == black }, "clear pixels read \(Set(clear).sorted().prefix(4))")
            if clear.contains(where: { $0 != black }) { break }
        }
    }
}
