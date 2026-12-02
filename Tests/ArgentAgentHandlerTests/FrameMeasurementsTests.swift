@testable import ArgentApp
import ArgentRoll
import CoreGraphics
import Foundation
import Testing

struct FrameMeasurementsTests {
    @Test func gradientUsesNearestRankInLinearLight() throws {
        let gradient = (0...255).map { UInt8($0) }
        let image = try makeMeasurementImage(gradient, width: 256)
        let measured = try #require(FrameMeasurements.measure(image, includeChannelPercentiles: true))
        #expect(measured.sampleCount == 256)
        #expect(measured.channelMeans == .init(red: 127.5, green: 127.5, blue: 127.5))
        let expected = FrameMeasurements.Percentiles(p05: 12, p50: 127, p95: 243)
        #expect(measured.channelPercentiles == .init(red: expected, green: expected, blue: expected))
        #expect(abs(measured.luminance.p05 - 0.0036765) < 0.000123)
        #expect(abs(measured.luminance.p50 - 0.2122308) < 0.000123)
        #expect(abs(measured.luminance.p95 - 0.8962694) < 0.000123)
    }

    @Test func clippingUsesAnyChannelAndFallsBackForInvertedEnds() throws {
        let image = try measurementFixture([
            0, 80, 80, 0,   80, 255, 80, 0,   80, 80, 16, 0,   80, 80, 240, 0,
        ], width: 4, height: 1)
        let display = try #require(FrameMeasurements.measure(image))
        #expect(display.ends == .display)
        #expect(display.shadowsClipped == 0.25)
        #expect(display.highlightsClipped == 0.25)
        #expect(display.channelPercentiles == nil)

        let limits = PrintLimits(white: [250, 248, 240], black: [8, 12, 16])
        let print = try #require(FrameMeasurements.measure(image, printLimits: limits))
        #expect(print.ends == .print)
        #expect(print.shadowsClipped == 0.5)
        #expect(print.highlightsClipped == 0.5)
        #expect(print.luminance == display.luminance)
        for black in [SIMD3<UInt8>(8, 12, 240), SIMD3<UInt8>(8, 12, 241)] {
            #expect(FrameMeasurements.measure(image, printLimits: PrintLimits(white: limits.white, black: black)) == display)
        }
    }

    @Test func regionsUseTheUprightTopLeftAndRejectInvalidBounds() throws {
        let image = try makeMeasurementImage([24, 176, 48, 208], width: 2)
        let whole = try #require(FrameMeasurements.measure(image))
        let left = CGRect(x: 0, y: 0, width: 0.5, height: 1)
        let region = try #require(FrameMeasurements.measure(image, region: left))
        #expect(region.region == left)
        #expect(region.sampleCount == 2)
        #expect(region.channelMeans.red == 36)
        #expect(region.luminance.p50 < whole.luminance.p50)
        let corner = try #require(FrameMeasurements.measure(image, region: CGRect(x: 0, y: 0, width: 0.5, height: 0.5)))
        #expect(corner.channelMeans.red == 24)
        for invalid in [CGRect.zero, CGRect(x: -0.1, y: 0, width: 0.5, height: 0.5),
                        CGRect(x: 0.8, y: 0, width: 0.5, height: 0.5), CGRect(x: 1, y: 0, width: -1, height: 1)] {
            #expect(FrameMeasurements.measure(image, region: invalid) == nil)
        }
    }

    @Test func samplingDoesNotAverageNeighbouringPixels() throws {
        let image = try makeMeasurementImage((0..<1536).map { $0.isMultiple(of: 2) ? 0 : 255 }, width: 1536)
        let measured = try #require(FrameMeasurements.measure(image))
        #expect(measured.sampleCount == 256)
        #expect(measured.shadowsClipped + measured.highlightsClipped == 1)
    }
}

private func makeMeasurementImage(_ codes: [UInt8], width: Int) throws -> CGImage {
    try measurementFixture(codes.flatMap { [$0, $0, $0, 0] }, width: width, height: codes.count / width)
}

func measurementFixture(_ rgbx: [UInt8], width: Int, height: Int,
                        space: CGColorSpace = CGColorSpace(name: CGColorSpace.sRGB)!) throws -> CGImage {
    let provider = try #require(CGDataProvider(data: Data(rgbx) as CFData))
    return try #require(CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                               space: space, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue)
                                   .union(.byteOrder32Big), provider: provider, decode: nil, shouldInterpolate: false,
                               intent: .defaultIntent))
}
