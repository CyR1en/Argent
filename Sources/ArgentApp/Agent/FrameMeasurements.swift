import ArgentRoll
import CoreGraphics
import Foundation

struct FrameMeasurements: Encodable, Equatable, Sendable {
    struct Percentiles: Encodable, Equatable, Sendable {
        let p05: Double
        let p50: Double
        let p95: Double
    }

    struct RGB<Value: Encodable & Equatable & Sendable>: Encodable, Equatable, Sendable {
        let red: Value
        let green: Value
        let blue: Value
    }

    enum Ends: String, Encodable, Sendable {
        case print, display
    }

    let luminance: Percentiles
    let shadowsClipped: Double
    let highlightsClipped: Double
    let channelMeans: RGB<Double>
    let channelPercentiles: RGB<Percentiles>?
    let sampleCount: Int
    let ends: Ends
    let region: CGRect?

    private static let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!
    // One bin is finer than one sRGB code, even at its darkest end.
    private static let luminanceMax = 4096
    private static let linearCodes = (0...255).map { code in
        let encoded = Double(code) / 255
        let linear = encoded <= 0.04045 ? encoded / 12.92 : pow((encoded + 0.055) / 1.055, 2.4)
        return linear * Double(luminanceMax)
    }

    /// `region` is in upright fractions from the top left. Sampling without interpolation keeps
    /// the print's grain and clipping in the distribution. Channel statistics use 8-bit sRGB codes.
    static func measure(_ image: CGImage, region: CGRect? = nil, printLimits: PrintLimits? = nil,
                        includeChannelPercentiles: Bool = false) -> Self? {
        let sampled: CGImage
        if let region {
            guard region.origin.x >= 0, region.origin.y >= 0,
                  region.size.width > 0, region.size.height > 0,
                  region.maxX <= 1, region.maxY <= 1 else { return nil }
            let rect = CGRect(x: region.minX * Double(image.width), y: region.minY * Double(image.height),
                              width: region.width * Double(image.width), height: region.height * Double(image.height))
            guard let cropped = image.cropping(to: rect.integral) else { return nil }
            sampled = cropped
        } else {
            sampled = image
        }
        let scale = min(1, 256 / Double(max(sampled.width, sampled.height)))
        let width = max(1, Int((Double(sampled.width) * scale).rounded()))
        let height = max(1, Int((Double(sampled.height) * scale).rounded()))
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: width * 4, space: sRGB,
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue),
              let data = context.data else { return nil }
        context.setBlendMode(.copy)
        context.interpolationQuality = .none
        context.draw(sampled, in: CGRect(x: 0, y: 0, width: width, height: height))

        let limits = printLimits.flatMap { limits in
            (0..<3).allSatisfy { limits.black[$0] < limits.white[$0] } ? limits : nil
        }
        let pixels = data.assumingMemoryBound(to: UInt8.self)
        return withExtendedLifetime(context) {
            measure(pixels, count: width * height, region: region, printLimits: limits,
                    includeChannelPercentiles: includeChannelPercentiles)
        }
    }

    private static func measure(_ pixels: UnsafePointer<UInt8>, count: Int, region: CGRect?, printLimits: PrintLimits?,
                                includeChannelPercentiles: Bool) -> Self {
        let limits = printLimits ?? .display
        let luminanceCount = luminanceMax + 1
        let binCount = luminanceCount + (includeChannelPercentiles ? 3 * 256 : 0)
        return withUnsafeTemporaryAllocation(of: Int.self, capacity: binCount) { bins in
            bins.initialize(repeating: 0)
            var red = 0, green = 0, blue = 0
            var shadows = 0, highlights = 0
            for index in 0..<count {
                let r = Int(pixels[4 * index]), g = Int(pixels[4 * index + 1]), b = Int(pixels[4 * index + 2])
                red += r
                green += g
                blue += b
                if r <= limits.black.x || g <= limits.black.y || b <= limits.black.z { shadows += 1 }
                if r >= limits.white.x || g >= limits.white.y || b >= limits.white.z { highlights += 1 }
                let light = 0.2126 * linearCodes[r] + 0.7152 * linearCodes[g] + 0.0722 * linearCodes[b]
                bins[Int(light + 0.5)] += 1
                if includeChannelPercentiles {
                    bins[luminanceCount + r] += 1
                    bins[luminanceCount + 256 + g] += 1
                    bins[luminanceCount + 512 + b] += 1
                }
            }
            let sampleCount = Double(count)
            let channels = includeChannelPercentiles ? RGB(
                red: percentiles(bins, start: luminanceCount, count: count),
                green: percentiles(bins, start: luminanceCount + 256, count: count),
                blue: percentiles(bins, start: luminanceCount + 512, count: count)
            ) : nil
            return Self(luminance: percentiles(bins, count: count, scale: Double(luminanceMax)),
                        shadowsClipped: Double(shadows) / sampleCount, highlightsClipped: Double(highlights) / sampleCount,
                        channelMeans: RGB(red: Double(red) / sampleCount, green: Double(green) / sampleCount,
                                          blue: Double(blue) / sampleCount),
                        channelPercentiles: channels, sampleCount: count,
                        ends: printLimits == nil ? .display : .print, region: region)
        }
    }

    private static func percentiles(_ bins: UnsafeMutableBufferPointer<Int>, start: Int = 0,
                                    count: Int, scale: Double = 1) -> Percentiles {
        let p05 = (count + 19) / 20, p50 = (count + 1) / 2, p95 = (19 * count + 19) / 20
        var bin = start, total = bins[bin]
        func value(at rank: Int) -> Double {
            while total < rank {
                bin += 1
                total += bins[bin]
            }
            return Double(bin - start) / scale
        }
        return Percentiles(p05: value(at: p05), p50: value(at: p50), p95: value(at: p95))
    }
}
