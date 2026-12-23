import Accelerate
import CoreGraphics
import CoreVideo
import Foundation
import ImageIO
import os
import Vision

/// What `GenerateIterativeSegmentationRequest` turned out to be, measured on 2026-11-16 (macOS 27.2, M5 Pro) on drawn shapes and
/// on a 2560-pixel print of a sample frame. Each of these shapes the code below:
///
/// - **Its points are measured from the bottom left,** as all of Vision's are, and a prompt's from the top left. Its mask comes
///   back at the picture's size, half floats from about 0 to 1, top row first; a scribble buffer is read top row first too.
/// - **What a request refines belongs to the process, not to the request.** A request that carries included or excluded points
///   does not look at the picture it is performed on: it refines the last mask any request of this kind made, on the last
///   picture one of them encoded. One that carried a point before its first run answered in 8 ms from another picture (11,060
///   pixels where 53,000 were right), and so did one refined after another request had run between. So every selection is the
///   seed alone first, then all its other points at once, with no other selection between the two (`Turns`).
/// - **A scribble is read as rough paint over the object or a ring around it, not as a line across it.** A thin stroke inside
///   a large object comes back as the stroke: 4 of 4 on objects 130 pixels wide and more (overlap with the object 0.03 to
///   0.11), where paint three times as wide found the same objects (0.98 to 1.00), and paint that ran past the object mostly
///   found the ground. The same strokes read as one click at the middle of their paint found the object in 25 of 25 (0.91 to
///   1.00), those that ran past it at both ends included. Further points along the paint found more of a figure of three
///   parts that touch (whole in 3 of 4 against 1 of 4) but selected the ground wherever paint ran past the object (13 of 19
///   on the sample frame against 19 of 19); a part that is missed costs one more stroke, so a stroke is read at its middle
///   alone (`StrokeReading`).
/// - **The asset's status says whether this process holds the model, not whether the Mac has it.** It is `notReady` in a
///   process that has not asked, on a Mac that has the model; asking returns in 2 to 17 ms, and the status is then `ready` only
///   while the request that asked is alive, or once any request has run. So one request is kept to ask on (`keeper`).
/// - **A click takes 57 to 63 ms and a refinement 10 to 18 ms** at 2560 pixels on a quiet machine, at any of the three
///   quality levels, which is why the level is left at the request's own, `balanced`: `fast` returns a 256-pixel mask, and
///   `accurate` cost the same and chose differently where a click was ambiguous, not visibly better.
/// - **An app's first request takes seconds, once.** macOS compiles the model for each app and keeps it in the app's own cache
///   folder, by the build of macOS: 2.6 s under a name nothing had used, and 0.16 s for the first request of its next process.
///   A process that has made one is not cold again (80 ms after twelve idle minutes), and a picture of 64 pixels pays as much
///   as a large one, so `warm` makes one request a process. The model holds about 160 MB from then on (2026-12-22).
/// - **A click cannot keep the picture's encoding and stay the same click.** One handler kept for the picture encodes it again
///   each time (56 ms against 61), and a request made to refine at once, by giving it its seed as an included point too, took
///   13 ms and selected something else.
///
/// No request here is given a compute device. Forcing one on this request killed the masking research's process with SIGKILL
/// (docs/masking-plan.md, R2), and Vision already runs it on the GPU, the only device it lists for it on this Mac.
public struct ObjectSelector: Sendable {
    public enum Availability: Sendable, Equatable {
        case ready
        case downloading
        case unavailable(String)
    }

    public enum Prompt: Sendable, Equatable {
        case point(x: Float, y: Float)
        case scribble(width: Int, height: Int, coverage: [UInt8])
    }

    public enum StrokeReading: Sendable, Equatable {
        case middle
        /// As the request's own scribble buffer, the paint at the size it was given: Vision stretches a buffer of any size and
        /// shape over the picture (the same answer from 256 by 256, half size and full size), so resampling it here would only
        /// soften it. Right for paint that covers much of the object or rings it, and kept so the two readings can be compared
        /// on real frames (`ObjectSelectorMeasureTests`).
        case scribble
    }

    public enum Failure: Error, Equatable, LocalizedError, CustomStringConvertible {
        case nothingSelected
        case notReady(Availability)
        case request(String)

        public var description: String {
            switch self {
            case .nothingSelected: return "Nothing is selected."
            case .notReady(.unavailable(let why)): return why
            case .notReady: return "Snap to Object is waiting for a model macOS is downloading."
            case .request(let why): return "Snap to Object failed: \(why)"
            }
        }

        public var errorDescription: String? { description }
    }

    public let strokes: StrokeReading

    public init(strokes: StrokeReading = .middle) {
        self.strokes = strokes
    }

    public func availability() async -> Availability {
        let status = await Self.keeper.assetStatus
        if case .ready = status { return .ready }
        if case .downloading = status { return .downloading }
        switch await Self.settled(Self.ask()) {
        case .going: return .downloading
        case .done(let why?): return .unavailable(why)
        case .done(nil): return Self.known(await Self.keeper.assetStatus) ?? .unavailable("Snap to Object needs a model macOS has not made ready.")
        }
    }

    /// How long `availability` waits for macOS to answer an ask. `notReady` is also what a process that has not asked is told
    /// about a model the Mac already has, and asking then returns in milliseconds (measured), so a short wait tells that apart
    /// from a download, which would otherwise read as one on every launch.
    static let grace: Duration = .seconds(1)

    /// The request every ask is made on, kept for the life of the process: the status of every request reads `ready` only
    /// while one that asked is alive (measured), so asking on a request that is then let go would have to be done again each
    /// time. It is never performed.
    private static let keeper = GenerateIterativeSegmentationRequest(seedPoint: .zero)

    private static let asking = OSAllocatedUnfairLock<Task<String?, Never>?>(initialState: nil)

    private static func ask() -> Task<String?, Never> {
        asking.withLock { out in
            if let out { return out }
            let ask = Task.detached { () -> String? in
                defer { asking.withLock { $0 = nil } }
                do {
                    try await keeper.downloadAssets()
                    return nil
                } catch {
                    return reason(error)
                }
            }
            out = ask
            return ask
        }
    }

    private enum Ask: Sendable {
        case done(String?)
        case going
    }

    private static func settled(_ ask: Task<String?, Never>) async -> Ask {
        let (answers, answer) = AsyncStream<Ask>.makeStream()
        // Waiting on a task cannot be given up, so the wait and the clock each answer a stream and the first answer is taken.
        // The waiter ends with the download.
        Task {
            answer.yield(.done(await ask.value))
            answer.finish()
        }
        let clock = Task {
            try? await Task.sleep(for: grace)
            answer.yield(.going)
            answer.finish()
        }
        defer { clock.cancel() }
        for await first in answers { return first }
        return .going
    }

    private static func known(_ status: DownloadableAssetsRequestStatus) -> Availability? {
        switch status {
        case .ready: return .ready
        case .downloading: return .downloading
        case .error(let error): return .unavailable(reason(error))
        case .notReady: return nil
        @unknown default: return nil
        }
    }

    private static func reason(_ error: any Error) -> String {
        "Snap to Object needs a model macOS could not download. \(error.localizedDescription)"
    }

    /// Pays the process's first request, so that the first click answers as later ones do. Any picture does. It never asks for the
    /// model to be downloaded, and says nothing where it fails: the click that wants the model says why it cannot be had. It gives
    /// way to a selection, and one made while it runs waits only for what it would have had to pay for itself. True once a request
    /// of this process has succeeded, whoever made it.
    @discardableResult
    public func warm(in picture: CGImage) async -> Bool {
        guard !Task.isCancelled, Self.mayWarm(await Self.keeper.assetStatus) else { return false }
        return (try? await Turns.shared.takeFirst {
            _ = try await Self.perform(GenerateIterativeSegmentationRequest(seedPoint: NormalizedPoint(x: 0.5, y: 0.5)), on: picture)
        }) ?? false
    }

    /// Not begun for a caller that has given up, and once begun, waited for to its end. A cancelled request returns at once while its
    /// work goes on, and leaves the process refining the wrong picture: of six selections made as one was cancelled, four came
    /// back as 25,860 pixels where 173,068 were right (2026-12-22). So it runs in a task of its own, which no caller cancels.
    private static func perform(_ request: GenerateIterativeSegmentationRequest, on picture: CGImage) async throws -> PixelBufferObservation? {
        try Task.checkCancellation()
        return try await uncancelled { try await request.perform(on: picture, orientation: .up) }
    }

    static func uncancelled<T: Sendable>(_ work: @escaping @Sendable () async throws -> T) async throws -> T {
        try await Task { try await work() }.value
    }

    static func mayWarm(_ status: DownloadableAssetsRequestStatus) -> Bool {
        switch status {
        case .ready, .notReady: return true
        case .downloading, .error: return false
        @unknown default: return false
        }
    }

    public func select(_ prompt: Prompt, excluded: [(x: Float, y: Float)] = [], in picture: CGImage) async throws -> RemovalPipeline.Selection {
        let asked = try Self.asked(prompt, excluded: excluded, reading: strokes)
        let availability = await availability()
        guard availability == .ready else { throw Failure.notReady(availability) }
        let (width, height) = (picture.width, picture.height)
        return try await Turns.shared.take {
            let request: GenerateIterativeSegmentationRequest
            switch asked.seed {
            case .point(let point):
                request = GenerateIterativeSegmentationRequest(seedPoint: point)
            case .scribble(let width, let height, let paint):
                let buffer = try Self.scribbleBuffer(width: width, height: height, paint: paint)
                request = GenerateIterativeSegmentationRequest(seedScribbleBuffer: CVReadOnlyPixelBuffer(unsafeBuffer: buffer))
            }
            let observation: PixelBufferObservation?
            do {
                // The seed alone first: only that run encodes the picture, and the points refine what it finds. Performing a
                // request once more than this refines its own answer again, so there is no third run. The picture is upright,
                // as every picture the masks are given is.
                let seeded = try await Self.perform(request, on: picture)
                if asked.included.isEmpty && asked.excluded.isEmpty {
                    observation = seeded
                } else {
                    for point in asked.included { try request.addIncludedPoint(point) }
                    for point in asked.excluded { try request.addExcludedPoint(point) }
                    observation = try await Self.perform(request, on: picture)
                }
            } catch {
                throw Failure.request(error.localizedDescription)
            }
            guard let observation else { throw Failure.nothingSelected }
            return try observation.pixelBuffer.withUnsafeBuffer { try Self.selection(from: $0, width: width, height: height) }
        }
    }

    /// Each stroke is a selection of its own and the two are combined here, not one request refined stroke after stroke. What a
    /// request refines is the process's (see the type's comment), so a request kept between strokes would answer from whatever
    /// ran since. And a later stroke given to the same request as a point makes the model choose again, so that what nobody
    /// painted comes and goes: legs, then a point on the head, brought a fifth of the body between them, and a point taken
    /// back by an Option-point left two thirds of its shape selected. A selection each is exact: a stroke adds what it finds,
    /// an Option-stroke removes what it finds, and nothing else moves. Each costs one request, about 60 ms.
    public func select(_ prompt: Prompt, subtracting: Bool, from selection: RemovalPipeline.Selection?,
                       in picture: CGImage) async throws -> RemovalPipeline.Selection {
        guard let selection else {
            guard !subtracting else { throw Failure.nothingSelected }
            return try await select(prompt, in: picture)
        }
        return try Self.combined(selection, with: try await select(prompt, in: picture), subtracting: subtracting)
    }

    static func combined(_ selection: RemovalPipeline.Selection, with object: RemovalPipeline.Selection,
                         subtracting: Bool) throws -> RemovalPipeline.Selection {
        let (width, height) = (object.width, object.height)
        var held = selection.coverage
        if selection.width != width || selection.height != height {
            let columns = (0..<width).map { $0 * selection.width / width }
            held = [UInt8](repeating: 0, count: width * height)
            selection.coverage.withUnsafeBufferPointer { source in
                held.withUnsafeMutableBufferPointer { out in
                    for y in 0..<height {
                        let row = (y * selection.height / height) * selection.width
                        for x in 0..<width { out[y * width + x] = source[row + columns[x]] }
                    }
                }
            }
        }
        let count = width * height, words = count / 8
        var coverage = [UInt8](repeating: 0, count: count)
        held.withUnsafeBytes { held in
            object.coverage.withUnsafeBytes { found in
                coverage.withUnsafeMutableBytes { out in
                    let top: UInt64 = 0x8080_8080_8080_8080
                    for word in 0..<words {
                        let had = held.loadUnaligned(fromByteOffset: word * 8, as: UInt64.self) & top
                        let has = found.loadUnaligned(fromByteOffset: word * 8, as: UInt64.self) & top
                        out.storeBytes(of: ((subtracting ? had & ~has : had | has) >> 7) &* 0xFF, toByteOffset: word * 8, as: UInt64.self)
                    }
                    for i in (words * 8)..<count {
                        let had = held[i] >= 128, has = found[i] >= 128
                        out[i] = (subtracting ? had && !has : had || has) ? 255 : 0
                    }
                }
            }
        }
        guard isAnySelected(coverage) else { throw Failure.nothingSelected }
        return try RemovalPipeline.Selection(width: width, height: height, coverage: coverage)
    }

    private static func isAnySelected(_ plane: [UInt8]) -> Bool {
        plane.withUnsafeBytes { memchr($0.baseAddress, 255, $0.count) != nil }
    }

    static func binary(_ plane: [UInt8]) -> [UInt8] {
        guard !plane.isEmpty else { return [] }
        var made = [UInt8](repeating: 0, count: plane.count)
        plane.withUnsafeBytes { source in
            made.withUnsafeMutableBytes { out in
                var from = vImage_Buffer(data: UnsafeMutableRawPointer(mutating: source.baseAddress), height: 1, width: vImagePixelCount(plane.count), rowBytes: plane.count)
                var to = vImage_Buffer(data: out.baseAddress, height: 1, width: vImagePixelCount(plane.count), rowBytes: plane.count)
                _ = vImageTableLookUp_Planar8(&from, &to, halfAndOver, vImage_Flags(kvImageNoFlags))
            }
        }
        return made
    }

    private static let halfAndOver: [Pixel_8] = (0...255).map { $0 >= 128 ? 255 : 0 }

    enum Seed: Sendable, Equatable {
        case point(NormalizedPoint)
        case scribble(width: Int, height: Int, paint: [UInt8])
    }

    struct Asked: Sendable, Equatable {
        var seed: Seed
        var included: [NormalizedPoint] = []
        var excluded: [NormalizedPoint] = []
    }

    static let pieceLimit = 8

    static func asked(_ prompt: Prompt, excluded: [(x: Float, y: Float)], reading: StrokeReading) throws -> Asked {
        let excluded = try excluded.map { try visionPoint(x: $0.x, y: $0.y) }
        switch prompt {
        case .point(let x, let y):
            return Asked(seed: .point(try visionPoint(x: x, y: y)), excluded: excluded)
        case .scribble(let width, let height, let coverage):
            guard width > 0, height > 0, coverage.count == width * height else {
                throw RemovalError.invalid("a stroke's coverage is its width by its height")
            }
            let paint = binary(coverage)
            guard isAnySelected(paint) else { throw Failure.nothingSelected }
            switch reading {
            case .scribble:
                return Asked(seed: .scribble(width: width, height: height, paint: paint), excluded: excluded)
            case .middle:
                let middles = try middles(width: width, height: height, paint: paint).map { try visionPoint(x: $0.x, y: $0.y) }
                return Asked(seed: .point(middles[0]), included: Array(middles.dropFirst()), excluded: excluded)
            }
        }
    }

    /// A place in the picture as Vision counts it: the same fraction across, and up from the bottom where a prompt counts down
    /// from the top. A place just outside the picture is its nearest edge.
    static func visionPoint(x: Float, y: Float) throws -> NormalizedPoint {
        guard x.isFinite, y.isFinite else { throw RemovalError.invalid("a prompt's point is a place in the picture") }
        return NormalizedPoint(x: CGFloat(min(max(x, 0), 1)), y: CGFloat(1 - min(max(y, 0), 1)))
    }

    static func middles(width: Int, height: Int, paint: [UInt8]) -> [(x: Float, y: Float)] {
        let cell = max(1, (max(width, height) + 255) / 256)
        let columns = (width + cell - 1) / cell, rows = (height + cell - 1) / cell
        var painted = [Bool](repeating: false, count: columns * rows)
        paint.withUnsafeBytes { paint in
            for y in 0..<height {
                let row = paint.baseAddress! + y * width
                var x = 0
                while x < width, let found = memchr(row + x, 255, width - x) {
                    let column = (UnsafeRawPointer(found) - row) / cell
                    painted[(y / cell) * columns + column] = true
                    x = (column + 1) * cell
                }
            }
        }

        var depth = [Int32](repeating: 0, count: columns * rows)
        func isEdge(_ x: Int, _ y: Int) -> Bool { x == 0 || y == 0 || x == columns - 1 || y == rows - 1 }
        for y in 0..<rows {
            for x in 0..<columns where painted[y * columns + x] {
                let i = y * columns + x
                depth[i] = isEdge(x, y) ? 1 : min(depth[i - 1], depth[i - columns - 1], depth[i - columns], depth[i - columns + 1]) + 1
            }
        }
        for y in stride(from: rows - 1, through: 0, by: -1) {
            for x in stride(from: columns - 1, through: 0, by: -1) where painted[y * columns + x] && !isEdge(x, y) {
                let i = y * columns + x
                depth[i] = min(depth[i], min(depth[i + 1], depth[i + columns + 1], depth[i + columns], depth[i + columns - 1]) + 1)
            }
        }

        func spread(from start: Int, into parent: inout [Int32]) -> [Int] {
            var reached = [start], next = 0
            parent[start] = Int32(start)
            while next < reached.count {
                let from = reached[next]
                next += 1
                let (fx, fy) = (from % columns, from / columns)
                for y in max(0, fy - 1)...min(rows - 1, fy + 1) {
                    for x in max(0, fx - 1)...min(columns - 1, fx + 1) {
                        let to = y * columns + x
                        guard painted[to], parent[to] < 0 else { continue }
                        parent[to] = Int32(from)
                        reached.append(to)
                    }
                }
            }
            return reached
        }

        var pieces: [(size: Int, end: Int)] = []
        var seen = [Int32](repeating: -1, count: columns * rows)
        for start in 0..<(columns * rows) where painted[start] && seen[start] < 0 {
            let reached = spread(from: start, into: &seen)
            pieces.append((reached.count, reached[reached.count - 1]))
        }
        pieces.sort { $0.size > $1.size }

        return pieces.prefix(pieceLimit).map { piece in
            var parent = [Int32](repeating: -1, count: columns * rows)
            let reached = spread(from: piece.end, into: &parent)
            var path = [reached[reached.count - 1]]
            while Int(parent[path[path.count - 1]]) != path[path.count - 1] { path.append(Int(parent[path[path.count - 1]])) }
            var middle = path[path.count / 2]
            while true {
                let (mx, my) = (middle % columns, middle / columns)
                var deepest = middle
                for y in max(0, my - 1)...min(rows - 1, my + 1) {
                    for x in max(0, mx - 1)...min(columns - 1, mx + 1) where depth[y * columns + x] > depth[deepest] {
                        deepest = y * columns + x
                    }
                }
                guard deepest != middle else { break }
                middle = deepest
            }
            let (x0, y0) = (middle % columns * cell, middle / columns * cell)
            let centre = (x: Float(x0) + Float(cell) / 2, y: Float(y0) + Float(cell) / 2)
            var nearest = (x: centre.x, y: centre.y, distance: Float.infinity)
            for y in y0..<min(height, y0 + cell) {
                for x in x0..<min(width, x0 + cell) where paint[y * width + x] == 255 {
                    let (px, py) = (Float(x) + 0.5, Float(y) + 0.5)
                    let distance = (px - centre.x) * (px - centre.x) + (py - centre.y) * (py - centre.y)
                    if distance < nearest.distance { nearest = (px, py, distance) }
                }
            }
            return (nearest.x / Float(width), nearest.y / Float(height))
        }
    }

    static func scribbleBuffer(width: Int, height: Int, paint: [UInt8]) throws -> CVPixelBuffer {
        var made: CVPixelBuffer?
        guard CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_OneComponent8, nil, &made) == kCVReturnSuccess, let buffer = made else {
            throw Failure.request("a scribble's buffer could not be made")
        }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { throw Failure.request("a scribble's buffer could not be written") }
        let rowBytes = CVPixelBufferGetBytesPerRow(buffer)
        paint.withUnsafeBytes { paint in
            for y in 0..<height { (base + y * rowBytes).copyMemory(from: paint.baseAddress! + y * width, byteCount: width) }
        }
        return buffer
    }

    static func selection(from mask: CVPixelBuffer, width: Int, height: Int) throws -> RemovalPipeline.Selection {
        CVPixelBufferLockBaseAddress(mask, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(mask, .readOnly) }
        let (maskWidth, maskHeight) = (CVPixelBufferGetWidth(mask), CVPixelBufferGetHeight(mask))
        guard width > 0, height > 0, maskWidth > 0, maskHeight > 0, let base = CVPixelBufferGetBaseAddress(mask) else {
            throw Failure.request("Vision returned a mask that cannot be read")
        }
        // The mask in 8 bits first, by vImage, which rounds to the nearest code: one half is 127.5 and becomes 128, and the
        // largest half float under it becomes 127, so 128 and over is one half and over exactly. A value that is not a number
        // becomes 0.
        var codes = [UInt8](repeating: 0, count: maskWidth * maskHeight)
        let format = CVPixelBufferGetPixelFormatType(mask)
        let converted: vImage_Error = codes.withUnsafeMutableBytes { out in
            var from = vImage_Buffer(data: base, height: vImagePixelCount(maskHeight), width: vImagePixelCount(maskWidth),
                                     rowBytes: CVPixelBufferGetBytesPerRow(mask))
            var to = vImage_Buffer(data: out.baseAddress, height: vImagePixelCount(maskHeight), width: vImagePixelCount(maskWidth), rowBytes: maskWidth)
            switch format {
            case kCVPixelFormatType_OneComponent16Half: return vImageConvert_Planar16FtoPlanar8(&from, &to, vImage_Flags(kvImageNoFlags))
            case kCVPixelFormatType_OneComponent32Float: return vImageConvert_PlanarFtoPlanar8(&from, &to, 1, 0, vImage_Flags(kvImageNoFlags))
            case kCVPixelFormatType_OneComponent8: return vImageCopyBuffer(&from, &to, 1, vImage_Flags(kvImageNoFlags))
            default: return kvImageInvalidImageFormat
            }
        }
        guard converted == kvImageNoError else {
            throw Failure.request("Vision returned a mask in a format that is not read (\(format))")
        }
        var coverage = binary(codes)
        if maskWidth != width || maskHeight != height {
            let columns = (0..<width).map { $0 * maskWidth / width }
            let read = coverage
            coverage = [UInt8](repeating: 0, count: width * height)
            read.withUnsafeBufferPointer { read in
                coverage.withUnsafeMutableBufferPointer { out in
                    for y in 0..<height {
                        let row = (y * maskHeight / height) * maskWidth
                        for x in 0..<width { out[y * width + x] = read[row + columns[x]] }
                    }
                }
            }
        }
        guard isAnySelected(coverage) else { throw Failure.nothingSelected }
        return try RemovalPipeline.Selection(width: width, height: height, coverage: coverage)
    }
}

/// One selection at a time in the process, first come first served. What a request refines is shared by every request of its
/// kind in the process (`ObjectSelector`'s comment), so a second selection between a first one's seed and its points would have
/// the first answer from the second's picture; nothing else in Argent makes this request.
private actor Turns {
    static let shared = Turns()

    private var taken = false
    private var waiting: [CheckedContinuation<Void, Never>] = []
    private var hasRun = false

    func take<T: Sendable>(_ work: @Sendable () async throws -> T) async rethrows -> T {
        // An actor lets another caller in at every wait, so the turn is held by hand and handed to the next in line.
        if taken {
            await withCheckedContinuation { waiting.append($0) }
        } else {
            taken = true
        }
        defer { end() }
        let made = try await work()
        hasRun = true
        return made
    }

    /// Only while no request of this process has run and none is running. Says whether one has.
    func takeFirst(_ work: @Sendable () async throws -> Void) async rethrows -> Bool {
        guard !taken, !hasRun else { return hasRun }
        taken = true
        defer { end() }
        try await work()
        hasRun = true
        return true
    }

    private func end() {
        if waiting.isEmpty { taken = false } else { waiting.removeFirst().resume() }
    }
}
