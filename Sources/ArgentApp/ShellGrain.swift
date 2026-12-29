import SwiftUI

struct ShellGrain: View {
    static let strongest = 0.14
    /// In pixels of the display. At 256 the eye finds the repeats along the title strip.
    private static let side = 512
    private static let dark = tile(isDark: true), light = tile(isDark: false)

    let strength: Double
    let isDark: Bool
    @Environment(\.displayScale) private var displayScale
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        if strength > 0, contrast != .increased {
            Image(decorative: isDark ? Self.dark : Self.light, scale: displayScale)
                .resizable(resizingMode: .tile)
                .interpolation(.none)
                .opacity(strength * Self.strongest)
        }
    }

    /// Mostly dark with a few bright specks for a dark shell, and the reverse for a light one. Even noise would wash the shell out.
    static func level(_ random: UInt8, isDark: Bool) -> UInt8 {
        let speck = UInt8(Int(random) * Int(random) / 255)
        return isDark ? speck : 255 - speck
    }

    private static func tile(isDark: Bool) -> CGImage {
        var levels = [UInt8](repeating: 0, count: side * side)
        arc4random_buf(&levels, levels.count)
        for index in levels.indices { levels[index] = level(levels[index], isDark: isDark) }
        return levels.withUnsafeMutableBytes { bytes in
            CGContext(data: bytes.baseAddress, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side,
                      space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)!.makeImage()!
        }
    }
}
