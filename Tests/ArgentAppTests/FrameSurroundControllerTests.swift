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
        #expect(wide.width == FrameSurroundSample.maxRimSide && wide.height == 819)
        let rim = try #require(wide.rim)
        #expect(rim.rows.width == FrameSurroundSample.maxRimSide && rim.rows.height == 2 * FrameSurroundSample.rimDepth)
        #expect(rim.columns.width == 2 * FrameSurroundSample.rimDepth && rim.columns.height == 819)
        #expect(wide.field.width == FrameSurroundSample.maxFieldSide && wide.field.height == 96)
        for raster in [rim.rows, rim.columns, wide.field] {
            #expect(raster.pixels.count == raster.width * raster.height)
            #expect(raster.pixels.allSatisfy { $0 == raster.pixels[0] && $0 >> 24 == 0xff })
        }

        let tiny = try Self.solidImage(width: 1, height: 1, r: 255, g: 0, b: 0)
        let single = try #require(FrameSurroundSample.extract(from: tiny, targetSpace: .sRGB))
        #expect(single.rim == .init(rows: single.field, columns: single.field))
        #expect(single.field.pixels == [0xff00_00ff])

        let glow = try #require(FrameSurroundSample.extract(from: landscape, targetSpace: .displayP3, blends: false))
        #expect(glow.rim == nil && !glow.blends && wide.blends)
        #expect(glow.width == wide.width && glow.height == wide.height && glow.field == wide.field)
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
        let rim = try #require(sample.rim)
        let depth = FrameSurroundSample.rimDepth
        for row in 0..<2 * depth {
            let y = row < depth ? row : height - 2 * depth + row
            #expect(rim.rows.pixels[row * width..<(row + 1) * width] == pixels[y * width..<(y + 1) * width])
        }
        for y in stride(from: 0, to: height, by: 7) {
            for column in 0..<2 * depth {
                let x = column < depth ? column : width - 2 * depth + column
                #expect(rim.columns.pixels[y * 2 * depth + column] == pixels[y * width + x])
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
        controller.extractor = { image, space, blends in
            extractions.withLock { $0 += 1 }
            return FrameSurroundSample.extract(from: image, targetSpace: space, blends: blends)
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

    /// A 120-point film and a 121-point neutral, and a controller that counts the times it samples either.
    private static func comparing() throws -> (
        controller: FrameSurroundController, film: CGImage, neutral: CGImage, extracted: OSAllocatedUnfairLock<[Int]>
    ) {
        let controller = FrameSurroundController()
        let extracted = OSAllocatedUnfairLock(initialState: [Int]())
        controller.extractor = { image, space, blends in
            extracted.withLock { $0.append(image.width) }
            return FrameSurroundSample.extract(from: image, targetSpace: space, blends: blends)
        }
        return (controller, try solidImage(width: 120, height: 80, r: 0, g: 0, b: 255),
                try solidImage(width: 121, height: 80, r: 255, g: 0, b: 0), extracted)
    }

    @Test func movingOrDismissingTheDividerSamplesNeitherPictureAgain() async throws {
        let (controller, film, neutral, extracted) = try Self.comparing()
        let url = URL(fileURLWithPath: "/tmp/compare.ARW")
        var reasons: [FrameSurroundController.ChangeReason] = []
        controller.attach { reasons.append($0) }
        func submit(_ image: CGImage, at fraction: CGFloat?) {
            controller.submit(image: image, split: fraction.map { .init(left: neutral, fraction: $0) }, for: url,
                              space: .sRGB, pacing: .instant)
        }
        submit(film, at: nil)
        await controller.waitUntilIdle()
        submit(film, at: 0.25)
        await controller.waitUntilIdle()
        #expect(controller.comparison == .init(left: try #require(.extract(from: neutral, targetSpace: .sRGB)), fraction: 0.25))
        #expect(extracted.withLock { $0 } == [120, 121])
        #expect(controller.sampleGeneration == 1 && controller.comparisonGeneration == 1)

        submit(film, at: 0.75)
        #expect(controller.comparison?.fraction == 0.75, "The divider should not wait for a worker")
        submit(film, at: 0.75)
        #expect(reasons == [.sample, .comparison, .comparison])

        // An edit under the divider samples the new film and nothing else.
        let edited = try Self.solidImage(width: 122, height: 80, r: 0, g: 255, b: 0)
        submit(edited, at: 0.75)
        await controller.waitUntilIdle()
        #expect(controller.currentSample == FrameSurroundSample.extract(from: edited, targetSpace: .sRGB))
        #expect(controller.comparison?.fraction == 0.75 && controller.previousSample == nil)
        #expect(controller.sampleGeneration == 2 && controller.comparisonGeneration == 1)

        submit(edited, at: nil)
        #expect(controller.comparison == nil)
        await controller.waitUntilIdle()
        #expect(extracted.withLock { $0 } == [120, 121, 122])
        #expect(reasons == [.sample, .comparison, .comparison, .sample, .comparison])
    }

    @Test(arguments: [true, false])
    func aComparisonDismissedWhileItIsSampledNeverAppears(_ filmIsShown: Bool) async throws {
        let (controller, film, neutral, _) = try Self.comparing()
        let extract = controller.extractor
        let (enteredStream, entered) = AsyncStream<Void>.makeStream()
        let release = DispatchSemaphore(value: 0)
        controller.extractor = { image, space, blends in
            if image.width == 121 {
                entered.yield()
                release.wait()
            }
            return extract(image, space, blends)
        }
        let url = URL(fileURLWithPath: "/tmp/compare.ARW")
        if filmIsShown {
            controller.submit(image: film, for: url, space: .sRGB, pacing: .instant)
            await controller.waitUntilIdle()
        }
        var comparisons = 0
        controller.attach { _ in comparisons += controller.comparison == nil ? 0 : 1 }
        controller.submit(image: film, split: .init(left: neutral, fraction: 0.5), for: url, space: .sRGB, pacing: .instant)
        var iterator = enteredStream.makeAsyncIterator()
        _ = await iterator.next()
        controller.submit(image: film, for: url, space: .sRGB, pacing: .instant)
        release.signal()
        await controller.waitUntilIdle()
        try await Task.sleep(for: .milliseconds(25))
        #expect(comparisons == 0 && controller.comparison == nil)
        #expect(controller.currentSample == FrameSurroundSample.extract(from: film, targetSpace: .sRGB))
    }

    @Test func aComparisonAskedForAgainWaitsForTheOneDismissed() async throws {
        let (controller, film, neutral, extracted) = try Self.comparing()
        let url = URL(fileURLWithPath: "/tmp/compare.ARW")
        controller.submit(image: film, for: url, space: .sRGB, pacing: .instant)
        await controller.waitUntilIdle()

        let extract = controller.extractor
        let (enteredStream, entered) = AsyncStream<Void>.makeStream()
        let release = DispatchSemaphore(value: 0)
        let active = OSAllocatedUnfairLock(initialState: (now: 0, most: 0))
        controller.extractor = { image, space, blends in
            active.withLock { $0.now += 1; $0.most = max($0.most, $0.now) }
            defer { active.withLock { $0.now -= 1 } }
            entered.yield()
            release.wait()
            return extract(image, space, blends)
        }
        var iterator = enteredStream.makeAsyncIterator()
        for fraction in [CGFloat(0.2), 0.4, 0.6] {
            controller.submit(image: film, split: .init(left: neutral, fraction: fraction), for: url, space: .sRGB, pacing: .instant)
            if fraction == 0.2 { _ = await iterator.next() }
            if fraction < 0.6 { controller.submit(image: film, for: url, space: .sRGB, pacing: .instant) }
        }
        try await Task.sleep(for: .milliseconds(25))
        for _ in 0..<3 { release.signal() }
        await controller.waitUntilIdle()
        #expect(active.withLock { $0.most } == 1, "Only one picture should be sampled at a time")
        #expect(controller.comparison?.fraction == 0.6)
        #expect(extracted.withLock { $0 } == [120, 121, 121])
    }

    @Test func aDividerMovedWhileThePicturesAreSampledLandsWhereItIsNow() async throws {
        let (controller, film, neutral, extracted) = try Self.comparing()
        let url = URL(fileURLWithPath: "/tmp/compare.ARW")
        for fraction in [CGFloat(0.2), 0.4, 0.6] {
            controller.submit(image: film, split: .init(left: neutral, fraction: fraction), for: url, space: .sRGB, pacing: .instant)
        }
        await controller.waitUntilIdle()
        #expect(controller.comparison?.fraction == 0.6)
        #expect(extracted.withLock { $0 } == [120, 121])
    }

    @Test func switchingTheLookSamplesTheSamePhotographWithoutAFade() async throws {
        let (controller, film, _, extracted) = try Self.comparing()
        let url = URL(fileURLWithPath: "/tmp/look.ARW")
        for blends in [true, false, false, true] {
            controller.submit(image: film, for: url, space: .sRGB, blends: blends, pacing: .step)
            await controller.waitUntilIdle()
            #expect(controller.currentSample?.blends == blends)
            #expect(controller.previousSample == nil && controller.lastPacing == .instant)
        }
        #expect(extracted.withLock { $0 } == [120, 120, 120])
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

        controller.extractor = { image, space, blends in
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
            return FrameSurroundSample.extract(from: image, targetSpace: space, blends: blends)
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
