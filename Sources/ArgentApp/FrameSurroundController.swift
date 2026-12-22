import ArgentCore
import CoreGraphics
import Foundation

/// What the surround needs of a photograph to carry it past its own edges: the pixels near the border as they are,
/// and a small copy of the whole picture for the wide blur further out.
struct FrameSurroundSample: Equatable, Sendable {
    /// Rows of RGBX pixels in the output space, top row first.
    struct Raster: Equatable, Sendable {
        let width: Int
        let height: Int
        let pixels: [UInt32]
    }

    static let maxRimSide = 4096
    static let rimDepth = 96
    static let maxFieldSide = 512

    struct Rim: Equatable, Sendable {
        /// The photograph with the middle of its height cut out, so only the top and bottom borders are left.
        let rows: Raster
        /// The same with the middle of its width cut out.
        let columns: Raster
    }

    /// The photograph's own size, up to `maxRimSide`.
    let width: Int
    let height: Int
    /// Only for a surround that blends. A glow is made from the field alone.
    let rim: Rim?
    let field: Raster
    let space: OutputSpace

    var blends: Bool { rim != nil }

    static func extract(from image: CGImage, targetSpace: OutputSpace, blends: Bool = true) -> Self? {
        guard image.width > 0, image.height > 0 else { return nil }
        let longest = CGFloat(max(image.width, image.height))
        func size(within limit: Int) -> (width: Int, height: Int) {
            let scale = min(1, CGFloat(limit) / longest)
            return (max(1, Int((CGFloat(image.width) * scale).rounded())), max(1, Int((CGFloat(image.height) * scale).rounded())))
        }
        let full = size(within: maxRimSide)
        var small = size(within: maxFieldSide)
        if small != full {
            // Halving an odd size drops a row, and by the coarse levels that shifts the picture.
            small.width = max(32, (small.width + 16) / 32 * 32)
            small.height = max(32, (small.height + 16) / 32 * 32)
        }

        func raster(_ width: Int, _ height: Int, of photo: (width: Int, height: Int)) -> Raster? {
            var pixels = [UInt32](repeating: 0, count: width * height)
            let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
                // The film's own format. Core Graphics copies the rows it needs; any other would convert the whole picture.
                guard let context = CGContext(
                    data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                    space: targetSpace.colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                ) else { return false }
                context.interpolationQuality = .low
                let slack = CGSize(width: photo.width - width, height: photo.height - height)
                // The near half of the raster holds the photograph's near border, the far half its far border.
                for far in slack == .zero ? [false] : [false, true] {
                    context.saveGState()
                    if slack.height > 0 {
                        context.clip(to: CGRect(x: 0, y: far ? 0 : height / 2, width: width, height: height / 2))
                    } else if slack.width > 0 {
                        context.clip(to: CGRect(x: far ? width / 2 : 0, y: 0, width: width / 2, height: height))
                    }
                    let bounds = CGRect(x: far ? -slack.width : 0, y: far ? 0 : -slack.height,
                                        width: CGFloat(photo.width), height: CGFloat(photo.height))
                    context.draw(image, in: bounds)
                    context.restoreGState()
                }
                return true
            }
            return drawn ? Raster(width: width, height: height, pixels: pixels) : nil
        }

        guard let field = raster(small.width, small.height, of: small) else { return nil }
        var rim: Rim?
        if blends {
            guard let rows = raster(full.width, min(full.height, 2 * rimDepth), of: full),
                  let columns = raster(min(full.width, 2 * rimDepth), full.height, of: full) else { return nil }
            rim = Rim(rows: rows, columns: columns)
        }
        return Self(width: full.width, height: full.height, rim: rim, field: field, space: targetSpace)
    }
}

struct FrameSurroundMotion: Equatable, Sendable {
    enum Pacing: Equatable, Sendable {
        case instant
        case step
        case live

        var duration: Double {
            switch self {
            case .instant: 0
            case .step: 0.28
            case .live: 0.09
            }
        }
    }

    static let maximumStep = 0.1

    private(set) var progress: Double = 1
    private(set) var duration: Double = 0

    var isAnimating: Bool { progress < 1 }

    var blend: Float {
        let t = min(max(progress, 0), 1)
        let inv = 1 - t
        return Float(1 - inv * inv * inv)
    }

    mutating func begin(_ pacing: Pacing, reduceMotion: Bool) {
        let length = reduceMotion ? 0 : pacing.duration
        if length <= 0 {
            progress = 1
            duration = 0
        } else {
            progress = 0
            duration = length
        }
    }

    mutating func step(dt: Double, reduceMotion: Bool) {
        if reduceMotion || duration <= 0 {
            progress = 1
            duration = 0
            return
        }
        guard progress < 1 else { return }
        let clamped = min(max(dt, 0), Self.maximumStep)
        progress = min(1, progress + clamped / duration)
        if progress >= 1 { duration = 0 }
    }

    mutating func finish() {
        progress = 1
        duration = 0
    }
}

@MainActor final class FrameSurroundController {
    enum ChangeReason: Equatable {
        case sample
        case comparison
        case geometry
        case reset
    }

    /// The picture a comparison shows left of its divider, and the divider's place across the photograph.
    struct Split: Equatable {
        let left: CGImage
        let fraction: CGFloat
    }

    struct Comparison: Equatable {
        let left: FrameSurroundSample
        var fraction: CGFloat
    }

    private struct Job {
        let image: CGImage
        let left: CGImage?
        let frameURL: URL
        let space: OutputSpace
        let blends: Bool
        let pacing: FrameSurroundMotion.Pacing

        func isSameSurround(as other: Job) -> Bool {
            frameURL == other.frameURL && space == other.space && blends == other.blends
        }
    }

    private(set) var frameURL: URL?
    private(set) var currentSample: FrameSurroundSample?
    private(set) var previousSample: FrameSurroundSample?
    private(set) var currentPhotoRect: CGRect?
    private(set) var previousPhotoRect: CGRect?
    private(set) var sampleGeneration: UInt64 = 0
    private(set) var comparison: Comparison?
    /// Counts the pictures left of a divider. Moving the divider keeps the picture.
    private(set) var comparisonGeneration: UInt64 = 0
    private(set) var lastPacing: FrameSurroundMotion.Pacing = .instant
    private(set) var photoRect: CGRect?
    private var photoRectFrame: URL?

    var extractor: @Sendable (CGImage, OutputSpace, Bool) -> FrameSurroundSample? = FrameSurroundSample.extract

    /// The pictures the samples came from.
    private weak var currentImage: CGImage?
    private weak var comparisonImage: CGImage?
    /// Where the divider belongs now, whatever the worker is still busy with.
    private var fraction: CGFloat?
    private var pending: Job?
    /// What the worker is busy with, unless nobody wants the result any more.
    private var running: Job?
    private var worker: Task<Void, Never>?
    private var workerToken: UInt64 = 0

    private var listenerToken: UUID?
    private var listener: (@MainActor (ChangeReason) -> Void)?

    @discardableResult
    func attach(_ onChange: @escaping @MainActor (ChangeReason) -> Void) -> UUID {
        let token = UUID()
        listenerToken = token
        listener = onChange
        return token
    }

    func detach(_ token: UUID, clearSamples: Bool = true) {
        guard listenerToken == token else { return }
        listenerToken = nil
        listener = nil
        if clearSamples { reset(notify: false, clearGeometry: false) }
    }

    func submit(
        image: CGImage,
        split: Split? = nil,
        for frameURL: URL,
        space: OutputSpace,
        blends: Bool = true,
        pacing: FrameSurroundMotion.Pacing,
        seedSynchronously: Bool = false
    ) {
        fraction = split?.fraction
        let job = Job(image: image, left: split?.left, frameURL: frameURL, space: space, blends: blends, pacing: pacing)
        if heldSample(for: job) != nil, job.left == nil || heldLeft(for: job) != nil {
            // Both pictures are here already, so only the divider can have moved or gone. A worker keeps its place until
            // it is done with a picture nobody wants any more, or the next one would run beside it.
            pending = nil
            running = nil
            showComparison(with: heldLeft(for: job), of: job.left)
            return
        }
        if let latest = pending ?? running, latest.image === image, latest.left === job.left, latest.isSameSurround(as: job) {
            return
        }

        if seedSynchronously, currentSample == nil {
            stopWorker()
            if let sample = extractor(image, space, blends) {
                install(sample, left: job.left.flatMap { extractor($0, space, blends) }, from: job, pacing: .instant)
            }
            return
        }

        pending = job
        if worker == nil {
            startWorker()
        }
    }

    /// The current sample, if it is of the picture the job asks for.
    private func heldSample(for job: Job) -> FrameSurroundSample? {
        guard currentImage === job.image, frameURL == job.frameURL else { return nil }
        return currentSample.flatMap { $0.space == job.space && $0.blends == job.blends ? $0 : nil }
    }

    private func heldLeft(for job: Job) -> FrameSurroundSample? {
        guard let left = job.left, comparisonImage === left else { return nil }
        return comparison.flatMap { $0.left.space == job.space && $0.left.blends == job.blends ? $0.left : nil }
    }

    func updateGeometry(photoRect: CGRect, for frameURL: URL? = nil) {
        guard photoRect != self.photoRect || frameURL != self.photoRectFrame else { return }
        self.photoRect = photoRect
        self.photoRectFrame = frameURL
        if currentSample != nil, frameURL == nil || frameURL == self.frameURL {
            currentPhotoRect = photoRect
            listener?(.geometry)
        }
    }

    func isSurroundOccluded(workspaceSize: CGSize) -> Bool {
        guard let photoRect, workspaceSize.width > 0, workspaceSize.height > 0 else { return false }
        let margin: CGFloat = 4
        return photoRect.minX <= -margin
            && photoRect.minY <= -margin
            && photoRect.maxX >= workspaceSize.width + margin
            && photoRect.maxY >= workspaceSize.height + margin
    }

    nonisolated static func clampedShadowRect(
        for photoRect: CGRect,
        visibleWorkspace: CGRect,
        margin: CGFloat = 72
    ) -> CGRect? {
        guard photoRect.width > 4, photoRect.height > 4,
              visibleWorkspace.width > 0, visibleWorkspace.height > 0 else { return nil }
        let limit = visibleWorkspace.insetBy(dx: -margin, dy: -margin)
        if photoRect.minX <= limit.minX
            && photoRect.minY <= limit.minY
            && photoRect.maxX >= limit.maxX
            && photoRect.maxY >= limit.maxY {
            return nil
        }
        let clamped = photoRect.intersection(limit)
        guard !clamped.isNull, clamped.width > 4, clamped.height > 4 else { return nil }
        return clamped
    }

    func reset(notify: Bool = true, clearGeometry: Bool = true) {
        stopWorker()
        frameURL = nil
        currentSample = nil
        previousSample = nil
        comparison = nil
        currentPhotoRect = nil
        previousPhotoRect = nil
        if clearGeometry {
            photoRect = nil
            photoRectFrame = nil
        }
        currentImage = nil
        comparisonImage = nil
        fraction = nil
        lastPacing = .instant
        if notify { listener?(.reset) }
    }

    func waitUntilIdle() async {
        while let task = worker {
            await task.value
        }
    }

    private func stopWorker() {
        workerToken &+= 1
        pending = nil
        running = nil
        worker?.cancel()
        worker = nil
    }

    private func startWorker() {
        let extract = extractor
        workerToken &+= 1
        let token = workerToken
        worker = Task { @MainActor [weak self] in
            while let self, self.workerToken == token, let job = self.pending {
                self.pending = nil
                self.running = job
                let held = self.heldSample(for: job), heldLeft = self.heldLeft(for: job)
                let (sample, left) = await Task.detached(priority: .userInitiated) {
                    (held ?? extract(job.image, job.space, job.blends),
                     heldLeft ?? job.left.flatMap { extract($0, job.space, job.blends) })
                }.value
                guard !Task.isCancelled, self.workerToken == token else { break }
                let isWanted = self.running != nil
                self.running = nil
                if let newer = self.pending, !newer.isSameSurround(as: job) { continue }
                if isWanted, let sample {
                    self.install(sample, left: left, from: job, pacing: job.pacing)
                }
            }
            if let self, self.workerToken == token {
                self.worker = nil
            }
        }
    }

    private func install(
        _ sample: FrameSurroundSample, left: FrameSurroundSample?, from job: Job, pacing: FrameSurroundMotion.Pacing
    ) {
        guard heldSample(for: job) == nil else {
            showComparison(with: left, of: job.left)
            return
        }
        let compares = comparison != nil || (left != nil && fraction != nil)
        if let existing = currentSample, existing.space == sample.space, existing.blends == sample.blends,
           pacing != .instant, !compares {
            previousSample = existing
            previousPhotoRect = currentPhotoRect ?? photoRect
            lastPacing = pacing
        } else {
            previousSample = nil
            previousPhotoRect = nil
            lastPacing = .instant
        }
        frameURL = job.frameURL
        currentSample = sample
        currentImage = job.image
        currentPhotoRect = photoRect
        sampleGeneration &+= 1
        showComparison(with: left, of: job.left, notify: false)
        listener?(.sample)
    }

    /// Puts the divider where it belongs now, which may have changed since the samples were asked for.
    private func showComparison(with left: FrameSurroundSample?, of image: CGImage?, notify: Bool = true) {
        guard let left, let image, let fraction else {
            guard comparison != nil else { return }
            comparison = nil
            comparisonImage = nil
            if notify { listener?(.comparison) }
            return
        }
        let isNew = comparison == nil || comparisonImage !== image || comparison?.left.space != left.space
        guard isNew || comparison?.fraction != fraction else { return }
        comparison = Comparison(left: left, fraction: fraction)
        if isNew {
            comparisonImage = image
            comparisonGeneration &+= 1
            previousSample = nil
            previousPhotoRect = nil
        }
        if notify { listener?(.comparison) }
    }
}
