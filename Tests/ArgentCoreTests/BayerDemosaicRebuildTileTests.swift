import Foundation
import Metal
import Testing
@testable import ArgentCore

@Suite(.serialized) struct BayerDemosaicRebuildTileTests {
    static let referenceTile = (width: 8, height: 12)

    @Test func everyTileGivesTheSameFrame() throws {
        let gpu = try GPU()
        let chosen = try BayerDemosaic(device: gpu.device)
        let narrow = try BayerDemosaic(device: gpu.device, rebuildTile: BayerDemosaic.narrowRebuildTile)
        let reference = try BayerDemosaic(device: gpu.device, rebuildTile: Self.referenceTile)
        let wideTile = BayerDemosaic.wideRebuildTile, narrowTile = BayerDemosaic.narrowRebuildTile
        #expect((chosen.rebuildTile == wideTile || chosen.rebuildTile == narrowTile))
        #expect(narrow.rebuildThreads.width == narrowTile.width && narrow.rebuildThreads.height == narrowTile.height)
        #expect(reference.rebuildThreads.width == Self.referenceTile.width && reference.rebuildThreads.height == Self.referenceTile.height)
        let tiles = [("the decoder's \(chosen.rebuildTile.width) by \(chosen.rebuildTile.height) tile", chosen),
                     ("the narrow tile", narrow)]

        let width = 157, height = 131, margin = 6
        let samples = noisyMosaic(width: width, height: height, noise: SensorNoise(shot: 4, read: 60), seed: 5) { x, y in
            SIMD3(0.2 + 0.1 * sin(Double(x) * 0.4), 0.3 + 0.05 * cos(Double(x + y) * 0.2), 0.15 + 0.1 * cos(Double(y) * 0.3))
        }
        let buffer = try #require(gpu.device.makeBuffer(length: samples.count * 2, options: .storageModeShared))
        samples.withUnsafeBytes { _ = memcpy(buffer.contents(), $0.baseAddress!, samples.count * 2) }
        let layout = BayerMosaicLayout(pitch: width, cropOrigin: .init(x: margin, y: margin),
                                       cropSize: .init(width: width - 2 * margin, height: height - 2 * margin),
                                       validSize: .init(width: width, height: height), cfa: [0, 1, 1, 2],
                                       blackLevels: [512, 512, 512, 512], whiteLevel: 16383)
        let noise = SensorNoise.estimate(buffer.contents().bindMemory(to: UInt16.self, capacity: samples.count), layout: layout)
        let tuning = InHouseNoiseReduction.Tuning(luminanceAmount: 0.4, colourAmount: 0.5, luminance: 1, colour: 2)
        var parameters = InHouseDecoder.parameters(for: layout, orientation: 6, gainStops: 0)
        InHouseNoiseReduction.apply(tuning, noise: noise, to: &parameters)
        let levels = try #require(InHouseNoiseReduction.levels(tuning, noise: noise, parameters: parameters))
        let size = BayerDemosaic.outputSize(width: layout.cropSize.width, height: layout.cropSize.height, orientation: 6)

        func frame(_ demosaic: BayerDemosaic, gain: BayerDemosaic.ColourGain?) throws -> [Float16] {
            let output = try gpu.texturePool.acquire(width: size.width, height: size.height)
            let commandBuffer = try #require(gpu.queue.makeCommandBuffer())
            let held = try demosaic.encode(mosaic: buffer, parameters: parameters, levels: levels, colourGain: gain,
                                           output: output.texture, pool: gpu.texturePool, into: commandBuffer)
            commandBuffer.commit()
            withExtendedLifetime(held) { commandBuffer.waitUntilCompleted() }
            if let error = commandBuffer.error { throw error }
            return Pixels(output.texture).values
        }
        let gain = BayerDemosaic.ColourGain(neutral: 2, width: 0.1)
        let plainFrame = try frame(reference, gain: nil), gainFrame = try frame(reference, gain: gain)
        #expect(plainFrame != gainFrame, "the colour gain changes the frame")
        for (name, demosaic) in tiles {
            #expect(try frame(demosaic, gain: nil) == plainFrame, "\(name) without the colour gain")
            #expect(try frame(demosaic, gain: gain) == gainFrame, "\(name) with the colour gain")
        }

        let lens = SonyLensCorrection(distortionSetting: 1, distortion: LensCorrectionTests.barrel)
        let (warp, m) = try #require(InHouseDecoder.lensWarp(lens, layout: layout))
        var region = layout
        region.cropOrigin = .init(x: margin - m.x, y: margin - m.y)
        region.cropSize = .init(width: layout.cropSize.width + 2 * m.x, height: layout.cropSize.height + 2 * m.y)
        var banded = InHouseDecoder.parameters(for: region, orientation: 1, gainStops: 0)
        InHouseNoiseReduction.apply(tuning, noise: noise, to: &banded)
        let bandLevels = InHouseNoiseReduction.levels(tuning, noise: noise, parameters: banded)
        func corrected(_ demosaic: BayerDemosaic) throws -> [Float16] {
            var bands = warp
            bands.bandRows = 7
            let output = try gpu.texturePool.acquire(width: layout.cropSize.width, height: layout.cropSize.height)
            let commandBuffer = try #require(gpu.queue.makeCommandBuffer())
            let held = try demosaic.encode(mosaic: buffer, parameters: banded, levels: bandLevels, warp: bands, margin: m,
                                           output: output.texture, pool: gpu.texturePool, into: commandBuffer)
            commandBuffer.commit()
            withExtendedLifetime(held) { commandBuffer.waitUntilCompleted() }
            if let error = commandBuffer.error { throw error }
            return Pixels(output.texture).values
        }
        let correctedFrame = try corrected(reference)
        for (name, demosaic) in tiles {
            #expect(try corrected(demosaic) == correctedFrame, "\(name) in bands under a lens correction")
        }
    }
}
