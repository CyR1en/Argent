import ArgentCore
import ArgentRoll
import CoreGraphics
import Foundation

extension RemoveCoverage {
    static let paintedLongSide = 2048

    static func paintedSize(for frame: Frame) -> (width: Int, height: Int) {
        let short = (2 * paintedLongSide + 2) / 3
        return frame.info.isPortrait ? (short, paintedLongSide) : (paintedLongSide, short)
    }

    static func painted(_ points: [CGPoint], brushSize: Double, width: Int, height: Int) -> RemoveCoverage? {
        guard width > 0, height > 0, let first = points.first, points.allSatisfy({ $0.x.isFinite && $0.y.isFinite }) else { return nil }
        let radius = max(0.75, brushSize / 200 * Double(max(width, height)))
        // The raster's first row is the picture's top; the context counts up from the bottom.
        func place(_ point: CGPoint) -> CGPoint { CGPoint(x: Double(point.x) * Double(width), y: Double(height) - Double(point.y) * Double(height)) }
        var values = [UInt8](repeating: 0, count: width * height)
        let drawn = values.withUnsafeMutableBytes { bytes -> Bool in
            guard let context = CGContext(data: bytes.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width,
                                          space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            context.setShouldAntialias(false)
            context.setAllowsAntialiasing(false)
            context.setFillColor(gray: 1, alpha: 1)
            context.setStrokeColor(gray: 1, alpha: 1)
            let start = place(first)
            context.fillEllipse(in: CGRect(x: start.x - radius, y: start.y - radius, width: 2 * radius, height: 2 * radius))
            if points.count > 1 {
                context.setLineWidth(2 * radius)
                context.setLineCap(.round)
                context.setLineJoin(.round)
                context.move(to: start)
                for point in points.dropFirst() { context.addLine(to: place(point)) }
                context.strokePath()
            }
            return true
        }
        guard drawn else { return nil }
        let painted = RemoveCoverage(width: width, height: height, values: values)
        return painted.isEmpty ? nil : painted
    }

    init(_ selection: RemovalPipeline.Selection) {
        self.init(width: selection.width, height: selection.height, values: selection.coverage)
    }

    var selection: RemovalPipeline.Selection? {
        try? RemovalPipeline.Selection(width: width, height: height, coverage: values)
    }

    var isEmpty: Bool {
        values.withUnsafeBytes { bytes in
            let words = bytes.count / 8
            for word in 0..<words where bytes.loadUnaligned(fromByteOffset: word * 8, as: UInt64.self) & 0x8080_8080_8080_8080 != 0 {
                return false
            }
            for byte in (words * 8)..<bytes.count where bytes[byte] >= 128 { return false }
            return true
        }
    }

    private func sized(_ other: RemoveCoverage) -> [UInt8] {
        guard other.width != width || other.height != height else { return other.values }
        var values = [UInt8](repeating: 0, count: width * height)
        let width = width, height = height
        let columns = (0..<width).map { min(other.width - 1, (2 * $0 + 1) * other.width / (2 * width)) }
        values.withUnsafeMutableBufferPointer { out in
            other.values.withUnsafeBufferPointer { source in
                for y in 0..<height {
                    let row = min(other.height - 1, (2 * y + 1) * other.height / (2 * height)) * other.width
                    for x in 0..<width { out[y * width + x] = source[row + columns[x]] }
                }
            }
        }
        return values
    }

    func adding(_ other: RemoveCoverage) -> RemoveCoverage {
        let added = sized(other)
        var result = self
        result.values.withUnsafeMutableBytes { out in
            added.withUnsafeBytes { more in
                let count = min(out.count, more.count), words = count / 8
                for word in 0..<words {
                    let at = word * 8
                    let mine = out.loadUnaligned(fromByteOffset: at, as: UInt64.self)
                    let both = mine | more.loadUnaligned(fromByteOffset: at, as: UInt64.self)
                    if both != mine { out.storeBytes(of: both, toByteOffset: at, as: UInt64.self) }
                }
                for index in (words * 8)..<count { out[index] |= more[index] }
            }
        }
        return result
    }

    func subtracting(_ other: RemoveCoverage) -> RemoveCoverage? {
        let taken = sized(other)
        var result = self, left = false
        result.values.withUnsafeMutableBytes { out in
            taken.withUnsafeBytes { less in
                let count = min(out.count, less.count), words = count / 8, tops: UInt64 = 0x8080_8080_8080_8080
                for word in 0..<words {
                    let at = word * 8
                    let mine = out.loadUnaligned(fromByteOffset: at, as: UInt64.self)
                    let selected = ((less.loadUnaligned(fromByteOffset: at, as: UInt64.self) & tops) >> 7) &* 0xFF
                    let kept = mine & ~selected
                    if kept != mine { out.storeBytes(of: kept, toByteOffset: at, as: UInt64.self) }
                    if kept & tops != 0 { left = true }
                }
                for index in (words * 8)..<count {
                    if less[index] >= 128 { out[index] = 0 } else if out[index] >= 128 { left = true }
                }
            }
        }
        return left ? result : nil
    }
}
