import ArgentCore
import CoreGraphics
import Foundation
import os
import Testing
@testable import ArgentApp

@MainActor @Suite struct FrameSurroundControllerTests {
    private static func solidImage(width: Int, height: Int, r: UInt8, g: UInt8, b: UInt8) throws -> CGImage {
        var bytes = [UInt8](repeating: 255, count: width * height * 4)
        for i in stride(from: 0, to: bytes.count, by: 4) {
            bytes[i] = r; bytes[i + 1] = g; bytes[i + 2] = b; bytes[i + 3] = 255
        }
        let provider = try #require(CGDataProvider(data: Data(bytes) as CFData))
        return try #require(CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: width * 4,
            space: OutputSpace.sRGB.colorSpace,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        ))
    }

    @Test func samplesStayBoundedAndUseTheRequestedSpace() throws {
        let landscape = try Self.solidImage(width: 6000, height: 1200, r: 200, g: 120, b: 60)
        let wide = try #require(FrameSurroundSample.extract(from: landscape, targetSpace: .displayP3))
        #expect(wide.space == .displayP3)
        #expect(wide.rows.width == FrameSurroundSample.maxRimSide && wide.rows.height == 2 * FrameSurroundSample.rimDepth)
        #expect(wide.columns.width == 2 * FrameSurroundSample.rimDepth && wide.columns.height == 819)
        #expect(wide.field.width == FrameSurroundSample.maxFieldSide && wide.field.height == 96)
        for raster in [wide.rows, wide.columns, wide.field] {
            #expect(raster.pixels.count == raster.width * raster.height)
            #expect(raster.pixels.allSatisfy { $0 == raster.pixels[0] && $0 >> 24 == 0xff })
        }

        let tiny = try Self.solidImage(width: 1, height: 1, r: 255, g: 0, b: 0)
        let single = try #require(FrameSurroundSample.extract(from: tiny, targetSpace: .sRGB))
        #expect(single.rows == single.field && single.columns == single.field)
        #expect(single.field.pixels == [0xff00_00ff])
    }

    @Test func theRimHoldsThePhotographsOwnPixelsOnEverySide() throws {
        let width = 700, height = 500
        // Every pixel names its own position.
        let pixels = (0..<height).flatMap { y in (0..<width).map { x in UInt32(x & 0xff) | UInt32(y & 0xff) << 8 | UInt32((x >> 8) << 4 | y >> 8) << 16 | 0xff00_0000 } }
        let provider = try #require(CGDataProvider(data: pixels.withUnsafeBytes { Data($0) } as CFData))
        let image = try #require(CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
            space: OutputSpace.sRGB.colorSpace, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
        ))
        let sample = try #require(FrameSurroundSample.extract(from: image, targetSpace: .sRGB))
        let depth = FrameSurroundSample.rimDepth
        for row in 0..<2 * depth {
            let y = row < depth ? row : height - 2 * depth + row
            #expect(sample.rows.pixels[row * width..<(row + 1) * width] == pixels[y * width..<(y + 1) * width])
        }
        for y in stride(from: 0, to: height, by: 7) {
            for column in 0..<2 * depth {
                let x = column < depth ? column : width - 2 * depth + column
                #expect(sample.columns.pixels[y * 2 * depth + column] == pixels[y * width + x])
            }
        }
    }

    @Test func motionEasesSmoothlyAndStopsAtSettlement() {
        var motion = FrameSurroundMotion()
        #expect(!motion.isAnimating && motion.blend == 1)

        motion.begin(.step, reduceMotion: false)
        #expect(motion.isAnimating && motion.blend == 0)

        motion.step(dt: 0.07, reduceMotion: false)
        motion.step(dt: 0.07, reduceMotion: false)
        #expect(motion.isAnimating)
        #expect(motion.blend > 0.8 && motion.blend < 0.95)

        motion.step(dt: 5.0, reduceMotion: false)
        #expect(motion.blend > 0.95)
        motion.step(dt: 0.1, reduceMotion: false)
        #expect(!motion.isAnimating && motion.blend == 1)

        motion.begin(.step, reduceMotion: true)
        #expect(!motion.isAnimating && motion.blend == 1)
        motion.begin(.live, reduceMotion: false)
        #expect(motion.isAnimating)
        motion.step(dt: 0.01, reduceMotion: true)
        #expect(!motion.isAnimating && motion.blend == 1)
    }

    @Test func synchronousSeedInstallsImmediatelyAndDeduplicatesRepeatedSubmissions() throws {
        let controller = FrameSurroundController()
        let extractions = OSAllocatedUnfairLock(initialState: 0)
        controller.extractor = { image, space, split in
            extractions.withLock { $0 += 1 }
            return FrameSurroundSample.extract(from: image, targetSpace: space, split: split)
        }
        var reasons: [FrameSurroundController.ChangeReason] = []
        controller.attach { reasons.append($0) }

        let url = URL(fileURLWithPath: "/tmp/frame-1.ARW")
        let image = try Self.solidImage(width: 60, height: 40, r: 180, g: 90, b: 40)
        controller.submit(image: image, for: url, space: .sRGB, pacing: .step, seedSynchronously: true)

        #expect(controller.currentSample != nil)
        #expect(controller.previousSample == nil)
        #expect(controller.lastPacing == .instant)
        #expect(controller.sampleGeneration == 1)
        #expect(reasons == [.sample])

        controller.submit(image: image, for: url, space: .sRGB, pacing: .step, seedSynchronously: false)
        #expect(extractions.withLock { $0 } == 1)
        #expect(controller.sampleGeneration == 1)
    }

    @Test func rapidScrubbingCoalescesAndPromotesPreviousSampleForCrossfade() async throws {
        let controller = FrameSurroundController()
        let firstURL = URL(fileURLWithPath: "/tmp/frame-1.ARW")
        let secondURL = URL(fileURLWithPath: "/tmp/frame-2.ARW")
        let thirdURL = URL(fileURLWithPath: "/tmp/frame-3.ARW")
        let img1 = try Self.solidImage(width: 60, height: 40, r: 20, g: 80, b: 220)
        let img2 = try Self.solidImage(width: 60, height: 40, r: 40, g: 200, b: 80)
        let img3 = try Self.solidImage(width: 60, height: 40, r: 220, g: 120, b: 30)

        controller.submit(image: img1, for: firstURL, space: .sRGB, pacing: .instant, seedSynchronously: true)
        let firstSample = controller.currentSample

        controller.submit(image: img2, for: secondURL, space: .sRGB, pacing: .step)
        controller.submit(image: img3, for: thirdURL, space: .sRGB, pacing: .live)
        await controller.waitUntilIdle()

        #expect(controller.frameURL == thirdURL)
        #expect(controller.previousSample == firstSample)
        #expect(controller.lastPacing == .live)
        #expect(controller.currentSample == FrameSurroundSample.extract(from: img3, targetSpace: .sRGB))
    }

    @Test func movingOrDismissingTheComparisonUpdatesAnUnchangedFilm() async throws {
        let controller = FrameSurroundController()
        let url = URL(fileURLWithPath: "/tmp/compare.ARW")
        let film = try Self.solidImage(width: 120, height: 80, r: 0, g: 0, b: 255)
        let neutral = try Self.solidImage(width: 120, height: 80, r: 255, g: 0, b: 0)
        for fraction in [CGFloat(0.25), 0.75, 0] {
            let split = fraction > 0 ? FrameSurroundSample.Split(left: neutral, fraction: fraction) : nil
            controller.submit(image: film, split: split, for: url, space: .sRGB, pacing: .instant)
            await controller.waitUntilIdle()
            let sample = try #require(controller.currentSample)
            #expect(sample.rows.pixels[10] & 0xff == (fraction > 0 ? 255 : 0))
            #expect(sample.rows.pixels[60] & 0xff == (fraction > 0.5 ? 255 : 0))
            #expect(controller.previousSample == nil)
        }
    }

    @Test func occlusionDetectionAndTokenScopedDetach() throws {
        let controller = FrameSurroundController()
        let url = URL(fileURLWithPath: "/tmp/a.ARW")
        controller.updateGeometry(photoRect: CGRect(x: 0, y: 100, width: 1000, height: 500), for: url)
        #expect(!controller.isSurroundOccluded(workspaceSize: CGSize(width: 1000, height: 780)))

        controller.updateGeometry(photoRect: CGRect(x: -50, y: -40, width: 1200, height: 900), for: url)
        #expect(controller.isSurroundOccluded(workspaceSize: CGSize(width: 1000, height: 780)))

        let image = try Self.solidImage(width: 60, height: 40, r: 200, g: 150, b: 90)
        let oldToken = controller.attach { _ in }
        let newToken = controller.attach { _ in }
        controller.submit(image: image, for: url, space: .sRGB, pacing: .instant, seedSynchronously: true)
        controller.detach(oldToken, clearSamples: true)
        #expect(controller.currentSample != nil)

        controller.detach(newToken, clearSamples: true)
        #expect(controller.currentSample == nil)
        #expect(controller.photoRect != nil)

        controller.reset()
        #expect(controller.photoRect == nil)
        #expect(!controller.isSurroundOccluded(workspaceSize: CGSize(width: 1000, height: 780)))
    }

    @Test func aspectChangeStepPreservesPreviousPhotoRectForCrossfade() async throws {
        let controller = FrameSurroundController()
        let landscapeURL = URL(fileURLWithPath: "/tmp/landscape.ARW")
        let portraitURL = URL(fileURLWithPath: "/tmp/portrait.ARW")
        let landscapeRect = CGRect(x: 0, y: 100, width: 900, height: 600)
        let portraitRect = CGRect(x: 200, y: 0, width: 500, height: 750)
        let landscapeImage = try Self.solidImage(width: 60, height: 40, r: 30, g: 120, b: 230)
        let portraitImage = try Self.solidImage(width: 40, height: 60, r: 230, g: 110, b: 30)

        controller.updateGeometry(photoRect: landscapeRect, for: landscapeURL)
        controller.submit(image: landscapeImage, for: landscapeURL, space: .sRGB, pacing: .instant, seedSynchronously: true)
        #expect(controller.currentPhotoRect == landscapeRect)

        controller.updateGeometry(photoRect: portraitRect, for: portraitURL)
        #expect(controller.currentPhotoRect == landscapeRect)

        controller.submit(image: portraitImage, for: portraitURL, space: .sRGB, pacing: .step)
        await controller.waitUntilIdle()

        #expect(controller.frameURL == portraitURL)
        #expect(controller.previousPhotoRect == landscapeRect)
        #expect(controller.currentPhotoRect == portraitRect)
    }

    @Test func cancelledWorkerDoesNotClobberNewerWorker() async throws {
        let controller = FrameSurroundController()
        let (enteredFirstStream, enteredFirst) = AsyncStream<Void>.makeStream()
        let releaseFirst = DispatchSemaphore(value: 0)
        let (enteredSecondStream, enteredSecond) = AsyncStream<Void>.makeStream()
        let releaseSecond = DispatchSemaphore(value: 0)
        let thirdRanWhileSecondActive = OSAllocatedUnfairLock(initialState: false)
        let secondActive = OSAllocatedUnfairLock(initialState: false)

        controller.extractor = { image, space, split in
            if image.width == 60 {
                enteredFirst.yield()
                releaseFirst.wait()
            } else if image.width == 64 {
                secondActive.withLock { $0 = true }
                enteredSecond.yield()
                releaseSecond.wait()
                secondActive.withLock { $0 = false }
            } else if image.width == 68 {
                if secondActive.withLock({ $0 }) {
                    thirdRanWhileSecondActive.withLock { $0 = true }
                }
            }
            return FrameSurroundSample.extract(from: image, targetSpace: space, split: split)
        }

        let url1 = URL(fileURLWithPath: "/tmp/worker-1.ARW")
        let url2 = URL(fileURLWithPath: "/tmp/worker-2.ARW")
        let url3 = URL(fileURLWithPath: "/tmp/worker-3.ARW")
        let img1 = try Self.solidImage(width: 60, height: 40, r: 20, g: 40, b: 220)
        let img2 = try Self.solidImage(width: 64, height: 40, r: 40, g: 200, b: 60)
        let img3 = try Self.solidImage(width: 68, height: 40, r: 220, g: 90, b: 20)

        var firstIterator = enteredFirstStream.makeAsyncIterator()
        var secondIterator = enteredSecondStream.makeAsyncIterator()

        controller.submit(image: img1, for: url1, space: .sRGB, pacing: .step)
        _ = await firstIterator.next()

        controller.reset()
        controller.submit(image: img2, for: url2, space: .sRGB, pacing: .step)
        _ = await secondIterator.next()

        releaseFirst.signal()
        try await Task.sleep(for: .milliseconds(25))

        controller.submit(image: img3, for: url3, space: .sRGB, pacing: .live)
        try await Task.sleep(for: .milliseconds(25))
        #expect(!thirdRanWhileSecondActive.withLock { $0 })

        releaseSecond.signal()
        await controller.waitUntilIdle()

        #expect(!thirdRanWhileSecondActive.withLock { $0 })
        #expect(controller.frameURL == url3)
        #expect(controller.currentSample == FrameSurroundSample.extract(from: img3, targetSpace: .sRGB))
    }

    @Test func changingColorSpaceNeverBlendsDifferentPrimaries() async throws {
        let controller = FrameSurroundController()
        let url = URL(fileURLWithPath: "/tmp/frame.ARW")
        let image = try Self.solidImage(width: 60, height: 40, r: 220, g: 80, b: 20)
        controller.submit(image: image, for: url, space: .displayP3, pacing: .instant, seedSynchronously: true)
        controller.submit(image: image, for: url, space: .adobeRGB, pacing: .step)
        await controller.waitUntilIdle()
        #expect(controller.currentSample?.space == .adobeRGB)
        #expect(controller.previousSample == nil)
        #expect(controller.lastPacing == .instant)
    }

    @Test func clampedShadowRectBoundsHighZoomAndOmitsFullyOccludedFrames() {
        let workspace = CGRect(x: 0, y: 0, width: 1000, height: 780)
        let fitted = CGRect(x: 50, y: 40, width: 900, height: 600)
        #expect(FrameSurroundController.clampedShadowRect(for: fitted, visibleWorkspace: workspace) == fitted)

        let occluded = CGRect(x: -6500, y: -4300, width: 14000, height: 9300)
        #expect(FrameSurroundController.clampedShadowRect(for: occluded, visibleWorkspace: workspace) == nil)

        let corner = CGRect(x: 0, y: 0, width: 14000, height: 9300)
        let clamped = FrameSurroundController.clampedShadowRect(for: corner, visibleWorkspace: workspace, margin: 72)
        #expect(clamped == CGRect(x: 0, y: 0, width: 1072, height: 852))
    }
}
