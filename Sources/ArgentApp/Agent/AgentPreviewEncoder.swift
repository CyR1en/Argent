import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

enum AgentPreviewEncoder {
    private static let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!
    private static let header: Data? = {
        guard let profile = sRGB.copyICCData() else { return nil }
        let label = Data("ICC_PROFILE\0".utf8) + Data([1, 1])
        let length = label.count + CFDataGetLength(profile) + 2
        guard let size = UInt16(exactly: length) else { return nil }
        // JFIF with square pixels and no thumbnail. The only profile is the system's sRGB profile.
        var data = Data([0xff, 0xd8, 0xff, 0xe0, 0, 16, 74, 70, 73, 70, 0, 1, 1, 0, 0, 1, 0, 1, 0, 0])
        data.append(contentsOf: [0xff, 0xe2, UInt8(size >> 8), UInt8(truncatingIfNeeded: size)])
        data.append(label)
        data.append(profile as Data)
        return data
    }()

    static func encode(_ image: CGImage) -> Data? {
        guard let converted = sRGBImage(image) else { return nil }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, converted, [kCGImageDestinationLossyCompressionQuality: 0.95] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return structuralJPEG(data as Data)
    }

    private static func sRGBImage(_ image: CGImage) -> CGImage? {
        if image.colorSpace == sRGB, image.bitsPerComponent == 8 {
            switch image.alphaInfo {
            case .none, .noneSkipFirst, .noneSkipLast: return image
            default: break
            }
        }
        guard let context = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: sRGB,
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)
        else { return nil }
        context.setBlendMode(.copy)
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return context.makeImage()
    }

    /// ImageIO adds EXIF and Photoshop resources to a fresh JPEG. Keep only the tables, frame and
    /// scan of its baseline JPEG, even if a future encoder writes metadata after the scan.
    private static func structuralJPEG(_ bytes: Data) -> Data? {
        guard var result = header, bytes.starts(with: [0xff, 0xd8]) else { return nil }
        result.reserveCapacity(bytes.count + result.count)
        var offset = 2
        while offset + 4 <= bytes.count, bytes[offset] == 0xff {
            let marker = bytes[offset + 1]
            let length = Int(bytes[offset + 2]) * 256 + Int(bytes[offset + 3])
            let end = offset + 2 + length
            guard length >= 2, end <= bytes.count else { return nil }
            switch marker {
            case 0xc0, 0xc4, 0xdb, 0xdd:
                result.append(bytes[offset..<end])
            case 0xda:
                guard hasSingleScan(bytes, start: end) else { return nil }
                result.append(bytes[offset...])
                return result
            case 0xe0...0xef, 0xfe:
                break
            default:
                return nil
            }
            offset = end
        }
        return nil
    }

    private static func hasSingleScan(_ bytes: Data, start: Int) -> Bool {
        bytes.withUnsafeBytes { buffer in
            guard let base = buffer.baseAddress else { return false }
            var offset = start
            while offset < buffer.count, let prefix = memchr(base + offset, 0xff, buffer.count - offset) {
                offset = base.distance(to: prefix) + 1
                while offset < buffer.count, buffer[offset] == 0xff { offset += 1 }
                guard offset < buffer.count else { return false }
                switch buffer[offset] {
                case 0x00, 0xd0...0xd7:
                    offset += 1
                case 0xd9:
                    return offset == buffer.count - 1
                default:
                    return false
                }
            }
            return false
        }
    }
}
