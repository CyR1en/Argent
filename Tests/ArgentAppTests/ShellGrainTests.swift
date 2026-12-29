import ArgentCore
import SwiftUI
import Testing
@testable import ArgentApp

@MainActor @Suite struct ShellGrainTests {
    private struct Picture {
        let side: Int
        let levels: [Double]

        var mean: Double { levels.reduce(0, +) / Double(levels.count) }
        var deviation: Double {
            let mean = mean
            return (levels.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / Double(levels.count)).squareRoot()
        }

        /// How alike a pixel and the one `x` across and `y` down from it are: 0 for no more than chance, about 1 for the same.
        func likeness(x: Int, y: Int) -> Double {
            let mean = mean
            var sum = 0.0
            for row in 0..<(side - y) {
                for column in 0..<(side - x) {
                    sum += (levels[row * side + column] - mean) * (levels[(row + y) * side + column + x] - mean)
                }
            }
            return sum / Double((side - y) * (side - x)) / (deviation * deviation)
        }

        /// Whether every pixel is the same as the one `x` across and `y` down from it.
        func repeats(x: Int, y: Int) -> Bool {
            (0..<(side - y)).allSatisfy { row in
                (0..<(side - x)).allSatisfy { levels[row * side + $0] == levels[(row + y) * side + $0 + x] }
            }
        }
    }

    private static func draw(_ view: some View, points: CGFloat = 128, scale: CGFloat = 2) throws -> Picture {
        let renderer = ImageRenderer(content: view.frame(width: points, height: points))
        renderer.scale = scale
        let image = try #require(renderer.cgImage), side = image.width
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        var bytes = [UInt8](repeating: 0, count: side * side * 4)
        try bytes.withUnsafeMutableBytes { bytes in
            let context = try #require(CGContext(data: bytes.baseAddress, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
                                                 space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
            context.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
        }
        return Picture(side: side, levels: stride(from: 0, to: bytes.count, by: 4).map { Double(bytes[$0]) })
    }

    private static func ground(isDark: Bool) -> Color { Color(.sRGB, white: isDark ? 0.25 : 0.9) }

    @Test(arguments: [1, 2] as [CGFloat])
    func eachPixelOfTheDisplayHasAGrainOfItsOwn(scale: CGFloat) throws {
        let picture = try Self.draw(Self.ground(isDark: true).overlay { ShellGrain(strength: 1, isDark: true) }, points: 256 / scale, scale: scale)
        #expect(picture.side == 256)
        for (x, y) in [(1, 0), (0, 1), (1, 1), (2, 0), (0, 2)] {
            #expect(abs(picture.likeness(x: x, y: y)) < 0.05, "\(x) across, \(y) down")
        }
    }

    @Test func theTileRepeatsWithoutASeamOrAScale() throws {
        let picture = try Self.draw(Self.ground(isDark: true).overlay { ShellGrain(strength: 1, isDark: true) }, points: 300)
        #expect(picture.repeats(x: 512, y: 0) && picture.repeats(x: 0, y: 512))
        #expect(abs(picture.likeness(x: 256, y: 0)) < 0.05)
    }

    @Test(arguments: [true, false])
    func theSliderSetsTheGrainAndHardlyMovesTheShellsTone(isDark: Bool) throws {
        let ground = Self.ground(isDark: isDark)
        let plain = try Self.draw(ground)
        var deviations: [Double] = []
        for strength in [0.25, 0.5, 1] {
            let picture = try Self.draw(ground.overlay { ShellGrain(strength: strength, isDark: isDark) })
            #expect(abs(picture.mean - plain.mean) < 9 * strength, "\(strength)")
            deviations.append(picture.deviation)
        }
        #expect(plain.deviation == 0)
        #expect(deviations[0] > 2 && deviations[1] > 1.8 * deviations[0] && deviations[2] > 1.8 * deviations[1], "\(deviations)")
    }

    @Test func withNoneOrWithMoreContrastNothingIsDrawn() throws {
        let ground = Self.ground(isDark: true), plain = try Self.draw(ground).levels
        #expect(try Self.draw(ground.overlay { ShellGrain(strength: 0, isDark: true) }).levels == plain)
        #expect(try Self.draw(ground.overlay { ShellGrain(strength: 1, isDark: true) }
            .environment(\._colorSchemeContrast, .increased)).levels == plain)
    }

    @Test func theWindowsShellShowsTheGrainOverItsTint() throws {
        let settings = AppearanceSettings(defaults: ScratchDefaults())
        settings.shellTransparency = 0
        #expect(try Self.draw(WindowShellBackground(space: .sRGB, settings: settings)).deviation == 0)
        settings.shellGrain = 0.5
        #expect(try Self.draw(WindowShellBackground(space: .sRGB, settings: settings)).deviation > 4)
    }
}
