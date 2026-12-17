import Foundation
import Metal

public enum GrayCard {
    public struct Reading: Sendable, Equatable {
        public var luminance: Double
        public var spread: Double
        public var anchorErrorStops: Double { log2(luminance / Double(ExposureAnchor.filmMidGray)) }
        public var impliedDecodedMidTone: Double { Double(ExposureAnchor.decodedMidTone) * luminance / Double(ExposureAnchor.filmMidGray) }
    }

    public static let maximumSpread = 1.15

    public static func read(_ texture: MTLTexture, fraction: Double = 0.2) -> Reading {
        let width = texture.width, height = texture.height
        let boxWidth = max(1, Int(Double(width) * fraction)), boxHeight = max(1, Int(Double(height) * fraction))
        let x0 = (width - boxWidth) / 2, y0 = (height - boxHeight) / 2
        var halves = [Float16](repeating: 0, count: boxWidth * boxHeight * 4)
        halves.withUnsafeMutableBytes { buffer in
            texture.getBytes(buffer.baseAddress!, bytesPerRow: boxWidth * 8,
                             from: MTLRegionMake2D(x0, y0, boxWidth, boxHeight), mipmapLevel: 0)
        }
        var luminances = [Double](repeating: 0, count: boxWidth * boxHeight)
        for i in 0..<luminances.count {
            let red = Double(halves[i * 4]), green = Double(halves[i * 4 + 1]), blue = Double(halves[i * 4 + 2])
            luminances[i] = 0.2627 * red + 0.6780 * green + 0.0593 * blue
        }

        let last = luminances.count - 1
        let low = last / 10, middle = last / 2, high = 9 * last / 10
        func select(_ range: Range<Int>, depth: Int) {
            guard range.count > 1, range.contains(low) || range.contains(middle) || range.contains(high) else { return }
            guard depth > 0 else {
                luminances[range].sort()
                return
            }
            let mid = range.lowerBound + range.count / 2, quarter = range.count / 4
            let a = luminances[mid - quarter], b = luminances[mid], c = luminances[mid + quarter]
            let pivot = min(max(a, c), max(min(a, c), b))
            let equal = luminances[range].partition { $0 >= pivot }
            let above = luminances[equal..<range.upperBound].partition { $0 > pivot }
            select(range.lowerBound..<equal, depth: depth - 1)
            select(above..<range.upperBound, depth: depth - 1)
        }
        if luminances.contains(where: { !$0.isFinite || ($0.isZero && $0.sign == .minus) }) {
            luminances.sort()
        } else if luminances.indices.dropFirst().contains(where: { luminances[$0] < luminances[$0 - 1] }) {
            select(luminances.indices, depth: Int.bitWidth - last.leadingZeroBitCount)
        }
        return Reading(luminance: luminances[middle], spread: luminances[high] / max(luminances[low], 1e-9))
    }
}
