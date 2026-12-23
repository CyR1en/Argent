import ArgentCore
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers
import zlib

enum Pictures {
    /// An 8-bit PNG with its pixels stored, not deflated: the app reads the file once and deletes it, and ImageIO takes a hundred
    /// times as long over one a third smaller.
    static func png(_ bytes: [UInt8], width: Int, height: Int, channels: Int) throws -> Data {
        guard channels == 1 || channels == 3, cellCount(width, height, channels) == bytes.count else {
            throw ObjectClearError.failed("a picture could not be made")
        }
        let row = width * channels
        // Each row after a byte that names its filter: 0, none.
        var rows = [UInt8](repeating: 0, count: (row + 1) * height)
        rows.withUnsafeMutableBufferPointer { rows in
            bytes.withUnsafeBufferPointer { bytes in
                for y in 0..<height { memcpy(rows.baseAddress! + y * (row + 1) + 1, bytes.baseAddress! + y * row, row) }
            }
        }
        var size = compressBound(uLong(rows.count)), result = Z_OK
        let stored = [UInt8](unsafeUninitializedCapacity: Int(size)) { out, count in
            result = compress2(out.baseAddress!, &size, rows, uLong(rows.count), Z_NO_COMPRESSION)
            count = result == Z_OK ? Int(size) : 0
        }
        guard result == Z_OK else { throw ObjectClearError.failed("a picture could not be written") }
        func big(_ value: Int) -> [UInt8] { withUnsafeBytes(of: UInt32(value).bigEndian) { Array($0) } }
        var png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        for (name, body) in [("IHDR", big(width) + big(height) + [8, channels == 1 ? 0 : 2, 0, 0, 0]), ("IDAT", stored), ("IEND", [])] {
            let name = Array(name.utf8)
            png += big(body.count) + name
            png += body
            png += big(Int(crc32(crc32(0, name, uInt(name.count)), body, uInt(body.count))))
        }
        return png
    }

    static func pixels(of url: URL, width: Int, height: Int, channels: Int) -> [UInt8]? {
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithURL(url as CFURL, options),
              CGImageSourceGetType(source) as String? == UTType.png.identifier,
              let image = CGImageSourceCreateImageAtIndex(source, 0, options),
              image.width == width, image.height == height, image.bitsPerComponent == 8,
              image.colorSpace?.model == (channels == 1 ? .monochrome : .rgb),
              image.byteOrderInfo == .orderDefault || image.byteOrderInfo == .order32Big else { return nil }
        // Where the first colour sits in a pixel: a decoder may pad it to four bytes, before or after.
        let pixel = image.bitsPerPixel / 8, rowBytes = image.bytesPerRow
        let first: Int
        switch image.alphaInfo {
        case .none where pixel == channels: first = 0
        case .noneSkipLast where pixel == channels + 1: first = 0
        case .noneSkipFirst where pixel == channels + 1: first = 1
        default: return nil
        }
        guard rowBytes >= width * pixel, let data = image.dataProvider?.data,
              CFDataGetLength(data) >= rowBytes * (height - 1) + width * pixel, let base = CFDataGetBytePtr(data) else { return nil }
        var bytes = [UInt8](repeating: 0, count: width * height * channels)
        bytes.withUnsafeMutableBufferPointer { out in
            for y in 0..<height {
                let row = base + y * rowBytes
                if pixel == channels {
                    memcpy(out.baseAddress! + y * width * channels, row, width * channels)
                } else {
                    for x in 0..<width {
                        for channel in 0..<channels { out[(y * width + x) * channels + channel] = row[x * pixel + first + channel] }
                    }
                }
            }
        }
        return bytes
    }

    static func size(of url: URL) -> (width: Int, height: Int)? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int else { return nil }
        return (width, height)
    }
}
