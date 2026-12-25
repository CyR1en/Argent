import ArgentAgent
import ArgentCore
import ArgentRoll
import CoreGraphics
import Foundation
import ImageIO
import os

extension AgentToolHandler {
    static let reviewFrames = AgentFrameReview.handler(readings: AgentFrameReview.readings)
}

@MainActor
enum AgentFrameReview {
    static let readings = Readings()

    static func handler(readings: Readings, read: @escaping Read = Reading.read) -> AgentToolHandler {
        AgentToolHandler("review_frames") { call, context in
            try check(context)
            let model = context.model
            guard let roll = model.roll else { throw AgentCode.rollChanged }
            guard call.arguments.keys.allSatisfy({ ["page_size", "cursor", "only"].contains($0) }) else { throw AgentCode.invalidArguments }
            var limit: Int
            switch call.arguments["page_size"] {
            case nil: limit = AgentCatalogue.reviewFramesDefaultPageSize
            case .integer(let value): limit = Int(clamping: value)
            case .number(let value): limit = Int(exactly: value) ?? 0
            default: return AgentToolResult(fields: ["field": .string("page_size")], code: .invalidArguments)
            }
            guard (1...AgentCatalogue.reviewFramesMaximumPageSize).contains(limit) else {
                return AgentToolResult(fields: ["field": .string("page_size")], code: .outOfRange)
            }
            let start: Int
            do throws(AgentCode) {
                start = try call.arguments["cursor"].map { value throws(AgentCode) in
                    try AgentRollCursor.start(value, opening: context.openingID, count: roll.frames.count)
                } ?? 0
            } catch {
                return AgentToolResult(fields: ["field": .string("cursor")], code: error)
            }
            let only: AgentFrameFilter?
            do throws(AgentCode) {
                only = try AgentFilteredFrames.filter(call.arguments["only"])
            } catch {
                return AgentToolResult(fields: ["field": .string("only")], code: error)
            }

            // Groups run along the frames kept; ids and cursors count along the whole roll, as in the other tools.
            let kept = AgentFilteredFrames(only, in: model), places = kept.places.filter { $0 >= start }
            let room = kept.room(from: start, limit: AgentCatalogue.reviewFramesMaximumPageSize,
                                 bytesPerFrame: AgentCatalogue.reviewFramesBytesPerFrame)
            let frames = places.map { roll.frames[$0] }
            let brackets = brackets(in: roll)
            let deadline = context.deadline.advanced(by: .seconds(-1))
            limit = min(limit, room)
            var end = min(frames.count, limit + NearDuplicates.lookAhead)
            while true {
                let seen = try frames[..<end].map { try Subject($0, bracket: brackets[$0.url], context: context) }
                let unreadable = try await readings.fill(seen.compactMap(\.job), until: deadline, read: read) { try check(context) }
                try check(context)

                let pending = seen.count { $0.job.map { !unreadable.contains($0.key) && readings[$0.key] == nil } ?? false }
                if pending > 0 {
                    guard pending < seen.count else { throw AgentCode.timedOut }
                    let shown = try seen.prefix(limit).map { try $0.fields(readings, unreadable: unreadable, group: nil, context: context) }
                    return AgentToolResult(fields: [
                        "frames": .array(shown), "groups": .array([]), "next_cursor": .null, "pending": .integer(Int64(pending)),
                        "next": .string("Repeat the same call to measure the rest. The groups and next_cursor come with the last of them."),
                    ])
                }

                let found = NearDuplicates.groups(seen.map { $0.likeness(readings) }, atMost: room)
                let page = found.prefix { group in
                    let isWhole = end == frames.count || group.members.upperBound + NearDuplicates.lookAhead <= seen.count
                    return isWhole && (group.members.lowerBound == 0 || group.members.upperBound <= limit)
                }
                guard let last = page.last?.members.upperBound ?? (frames.isEmpty ? 0 : nil) else {
                    end = min(frames.count, end + max(limit, 8))
                    continue
                }
                try await AgentFrameLook.fillRevisions(of: seen[..<last].map(\.frame), until: deadline, in: context)
                try check(context)
                var shown: [AgentValue] = [], groups: [AgentValue] = []
                for group in page {
                    let members = seen[group.members]
                    let id = members.count > 1 ? AgentValue.string("g\(places[group.members.lowerBound] + 1)") : nil
                    shown += try members.map { try $0.fields(readings, unreadable: unreadable, group: id, context: context) }
                    guard let id else { continue }
                    let sharpest = sharpest(of: members, readings: readings, model: model)
                        .flatMap { context.state.references.reference(for: $0, in: model) }
                    groups.append(.object(["id": id, "sharpest": sharpest?.value ?? .null, "continues": .bool(group.isCut)]))
                }
                return AgentToolResult(fields: [
                    "frames": .array(shown), "groups": .array(groups), "pending": .integer(0),
                    "next_cursor": last < frames.count
                        ? AgentRollCursor.value(opening: context.openingID, start: places[last - 1] + 1) : .null,
                ])
            }
        }
    }

    /// The bracket of each frame in one. It is the roll's, so a selection that leaves out some of its frames does not undo it.
    private static func brackets(in roll: Roll) -> [URL: Int] {
        var brackets: [URL: Int] = [:]
        for (index, bracket) in RollModel.brackets(in: roll.frames).enumerated() {
            for url in bracket.frames { brackets[url] = index }
        }
        return brackets
    }

    private static func check(_ context: AgentToolContext) throws {
        try Task.checkCancellation()
        try context.checkAccess(.details)
        guard context.state.references.synchronize(with: context.model) == context.openingID else { throw AgentCode.rollChanged }
        guard !context.model.isDeveloping else { throw AgentCode.developing }
    }

    private static func sharpest(of members: ArraySlice<Subject>, readings: Readings, model: RollModel) -> Frame? {
        guard members.allSatisfy({ $0.bracket == nil }) else { return nil }
        var measured: [(member: Subject, blur: Double, side: Double)] = []
        for member in members {
            guard let reading = member.reading(readings), let focus = reading.focus else { return nil }
            guard let sharpest = member.shown(reading, in: model).flatMap({ focus.sharpest(in: $0) }) else { continue }
            measured.append((member, sharpest.blur, Double(max(reading.raw.width, reading.raw.height))))
        }
        return FocusMeasure.sharpest(of: measured.map { ($0.blur, $0.side) }).map { measured[$0].member.frame }
    }
}

extension AgentFrameReview {
    /// One frame of the page and the raw its pictures are read from: a merged frame's base.
    @MainActor
    private struct Subject {
        let frame: Frame
        let bracket: Int?
        /// Nil where the raw cannot be found in the roll.
        let job: Readings.Job?

        init(_ frame: Frame, bracket: Int?, context: AgentToolContext) throws {
            let references = context.state.references
            guard let reference = references.reference(for: frame, in: context.model) else { throw AgentCode.internalError }
            self.frame = frame
            self.bracket = bracket
            let isThere = (try? references.resolve(reference, in: context.model)) != nil && SourceStamp.of(frame.url) != nil
            job = (isThere ? SourceStamp.of(frame.baseURL) : nil).map { .init(key: .init(raw: frame.baseURL, source: $0), frame: frame) }
        }

        func reading(_ readings: Readings) -> Reading? { job.flatMap { readings[$0.key] } }

        func likeness(_ readings: Readings) -> NearDuplicates.Frame {
            let reading = reading(readings)
            return .init(captureDate: frame.info.captureDate, print: reading?.print ?? [], blur: reading?.focus?.sharpest()?.blur, bracket: bracket)
        }

        func shown(_ reading: Reading, in model: RollModel) -> ShownPicture? {
            ShownPicture(raw: reading.raw, orientation: reading.orientation,
                         geometry: AgentReferences.committedEdit(for: frame, in: model)?.adjustments.geometry ?? .identity)
        }

        func fields(_ readings: Readings, unreadable: Set<Readings.Key>, group: AgentValue?, context: AgentToolContext) throws -> AgentValue {
            let model = context.model
            guard let reference = context.state.references.reference(for: frame, in: model) else { throw AgentCode.internalError }
            var fields: AgentObject = [
                "reference": reference.value, "name": AgentResultBuilder.label(frame.name), "flagged": .bool(model.isFlagged(frame)),
                "group": group ?? .null, "bracket": .bool(bracket != nil), "focus": .null, "face_quality": .null,
            ]
            if let reading = reading(readings) {
                if reading.print.isEmpty || reading.focus == nil { fields["issue"] = .string(AgentCode.previewUnavailable.rawValue) }
                if let quality = reading.faceQuality { fields["face_quality"] = .number((quality * 1_000).rounded() / 1_000) }
                if let shown = shown(reading, in: model), let sharpest = reading.focus?.sharpest(in: shown) {
                    fields["focus"] = .object(["blur_pixels": .number((sharpest.blur * 100).rounded() / 100),
                                               "region": AgentFrameLook.rectangle(sharpest.region)])
                }
            } else {
                let isPending = job.map { !unreadable.contains($0.key) } ?? false
                fields["issue"] = .string((isPending ? AgentCode.notReady : .sourceUnavailable).rawValue)
            }
            return .object(fields)
        }
    }

    typealias Read = @Sendable (Frame, Stop) async throws -> Reading

    final class Stop: Sendable {
        private let flag = OSAllocatedUnfairLock(initialState: false)
        func now() { flag.withLock { $0 = true } }
        func check() throws { if flag.withLock({ $0 }) { throw CancellationError() } }
    }

    /// What the pictures a camera embeds in its raw tell of the frame, whatever its edit.
    struct Reading: Sendable {
        /// Empty where the raw has no preview that Vision can read.
        var print: [Float] = []
        var faceQuality: Double?
        /// Nil where the raw has no picture near its own size to measure.
        var focus: Focus?
        /// The raw's pixels before it is turned upright.
        var raw: ARWLayout.Size
        var orientation: CGImagePropertyOrientation

        /// The largest embedded picture and where it lies in the raw: in the middle of it, where it is of another shape.
        struct Focus: Sendable {
            let map: FocusMap
            let scale: Double
            let inset: CGRect

            /// The blur of a raw's pixel cannot be told from a much smaller picture.
            static let largestScale = 2.0

            init?(_ map: FocusMap, picture: ARWLayout.Size, raw: ARWLayout.Size) {
                scale = min(Double(raw.width) / Double(picture.width), Double(raw.height) / Double(picture.height))
                guard scale.isFinite, scale > 0, scale <= Self.largestScale else { return nil }
                let width = Double(picture.width) * scale / Double(raw.width), height = Double(picture.height) * scale / Double(raw.height)
                inset = CGRect(x: (1 - width) / 2, y: (1 - height) / 2, width: width, height: height)
                self.map = map
            }

            private func inRaw(_ region: CGRect) -> CGRect {
                CGRect(x: inset.minX + region.minX * inset.width, y: inset.minY + region.minY * inset.height,
                       width: region.width * inset.width, height: region.height * inset.height)
            }

            /// The sharpest part anywhere, with its blur in the raw's pixels.
            func sharpest() -> FocusEstimate? {
                map.sharpest().map { FocusEstimate(blur: $0.blur * scale, region: inRaw($0.region)) }
            }

            /// The sharpest of the parts that the picture shows whole, where the picture shows it.
            func sharpest(in shown: ShownPicture) -> FocusEstimate? {
                guard let found = map.sharpest(where: { shown.place(of: inRaw($0)) != nil }), let place = shown.place(of: inRaw(found.region))
                else { return nil }
                return FocusEstimate(blur: found.blur * scale, region: place)
            }
        }

        /// At a priority under the person's own work.
        static let read: Read = { frame, stop in
            try await withCheckedThrowingContinuation { reply in
                DispatchQueue.global(qos: .utility).async {
                    reply.resume(with: Result { try autoreleasepool { try Reading(of: frame, stop: stop) } })
                }
            }
        }

        init(raw: ARWLayout.Size, orientation: CGImagePropertyOrientation = .up) {
            self.raw = raw
            self.orientation = orientation
        }

        private init(of frame: Frame, stop: Stop) throws {
            try stop.check()
            let url = frame.baseURL
            let info = try ARWFrameInfo.read(from: url)
            raw = try ARWLayout.read(from: url).cropSize
            orientation = info.orientation
            if let preview = info.preview,
               let image = try? EmbeddedJPEG.image(at: preview, in: url, maxPixelSize: .max, orientation: .up),
               let scores = try? PreviewScoring.scores(of: image, orientation: orientation) {
                print = scores.featurePrint
                faceQuality = scores.faceQuality
            }
            try stop.check()
            guard let largest = info.fullSizePreview,
                  let image = try? EmbeddedJPEG.undecodedImage(at: largest, in: url) else { return }
            let picture = ARWLayout.Size(width: image.width, height: image.height)
            focus = FocusMeasure.map(image).flatMap { Focus($0, picture: picture, raw: raw) }
        }
    }

    /// The frame as its edit turns, straightens and crops it.
    struct ShownPicture {
        private let orientation: CGImagePropertyOrientation
        private let geometry: ResolvedGeometry

        init?(raw: ARWLayout.Size, orientation: CGImagePropertyOrientation, geometry: GeometrySettings) {
            let isTurned = [.left, .leftMirrored, .right, .rightMirrored].contains(orientation)
            guard let resolved = try? ResolvedGeometry(geometry, sourceWidth: isTurned ? raw.height : raw.width,
                                                       sourceHeight: isTurned ? raw.width : raw.height) else { return nil }
            self.orientation = orientation
            self.geometry = resolved
        }

        /// The box around a part of the raw, in fractions of the picture from its upper left, or nil where some of the part is cropped
        /// away. It is rounded so that a tool that takes a box within the picture takes it.
        func place(of part: CGRect) -> CGRect? {
            let long = CGFloat(max(geometry.sourceWidth, geometry.sourceHeight))
            let width = CGFloat(geometry.sourceWidth) / long, height = CGFloat(geometry.sourceHeight) / long
            let corners = [CGPoint(x: part.minX, y: part.minY), CGPoint(x: part.maxX, y: part.minY),
                           CGPoint(x: part.maxX, y: part.maxY), CGPoint(x: part.minX, y: part.maxY)].map { corner -> CGPoint in
                let point = upright(corner)
                return geometry.sourceToOutput(MaskPoint(x: Float(point.x * width), y: Float(point.y * height)))
            }
            let shown: ClosedRange<CGFloat> = -0.0005...1.0005
            guard corners.allSatisfy({ shown.contains($0.x) && shown.contains($0.y) }) else { return nil }
            let across = Self.span(corners.map(\.x)), down = Self.span(corners.map(\.y))
            return CGRect(x: across.start, y: down.start, width: across.length, height: down.length)
        }

        private static func span(_ values: [CGFloat]) -> (start: CGFloat, length: CGFloat) {
            let steps: CGFloat = 10_000
            let low = max(0, (values.min()! * steps).rounded()), high = min(steps, (values.max()! * steps).rounded())
            return (low / steps, (high - low) / steps)
        }

        private func upright(_ point: CGPoint) -> CGPoint {
            let x = point.x, y = point.y
            return switch orientation {
            case .up: CGPoint(x: x, y: y)
            case .upMirrored: CGPoint(x: 1 - x, y: y)
            case .down: CGPoint(x: 1 - x, y: 1 - y)
            case .downMirrored: CGPoint(x: x, y: 1 - y)
            case .leftMirrored: CGPoint(x: y, y: x)
            case .right: CGPoint(x: 1 - y, y: x)
            case .rightMirrored: CGPoint(x: 1 - y, y: 1 - x)
            case .left: CGPoint(x: y, y: 1 - x)
            }
        }
    }

    /// The readings made so far, kept for the call that asks again and for the next page.
    @MainActor final class Readings {
        struct Key: Hashable {
            let raw: URL
            let source: SourceStamp
        }

        struct Job {
            let key: Key
            let frame: Frame
        }

        private struct Ended {
            let key: Key
            let hasFailed: Bool
        }

        private let lanes: Int
        private let capacity: Int
        private var kept: [Key: Reading] = [:]
        private var order: [Key] = []
        private var running: [Key: Stop] = [:]
        private var calls: [UUID: AsyncStream<Ended>.Continuation] = [:]

        /// Two lanes leave most of the Mac to the person and take half a gigabyte of memory.
        init(lanes: Int = 2, capacity: Int = 1_024) {
            self.lanes = lanes
            self.capacity = capacity
        }

        subscript(_ key: Key) -> Reading? { kept[key] }

        /// Reads the raws not read yet, as many as it can before the deadline, and tells which cannot be. One under way at the deadline
        /// goes on, and is there for the next call.
        func fill(_ jobs: [Job], until deadline: ContinuousClock.Instant, read: @escaping Read, check: () throws -> Void) async throws -> Set<Key> {
            let id = UUID()
            let (stream, continuation) = AsyncStream<Ended>.makeStream()
            calls[id] = continuation
            let timer = Task {
                try await ContinuousClock().sleep(until: deadline)
                continuation.finish()
            }
            defer {
                timer.cancel()
                calls[id] = nil
            }
            var ended = stream.makeAsyncIterator()
            var started: Set<Key> = [], failed: Set<Key> = []
            do {
                while true {
                    try check()
                    let left = jobs.filter { kept[$0.key] == nil && !failed.contains($0.key) }
                    guard !left.isEmpty, ContinuousClock.now < deadline else { return failed }
                    for job in left where running.count < lanes && running[job.key] == nil {
                        start(job, read: read)
                        started.insert(job.key)
                    }
                    guard let next = await ended.next() else {
                        try check()
                        return failed
                    }
                    if next.hasFailed { failed.insert(next.key) }
                }
            } catch {
                for key in started { running[key]?.now() }
                throw error
            }
        }

        private func start(_ job: Job, read: @escaping Read) {
            let stop = Stop()
            running[job.key] = stop
            Task {
                var hasFailed = false
                do {
                    let reading = try await read(job.frame, stop)
                    guard SourceStamp.of(job.key.raw) == job.key.source else { throw AgentCode.sourceUnavailable }
                    keep(reading, for: job.key)
                } catch {
                    hasFailed = !(error is CancellationError)
                }
                running[job.key] = nil
                for call in calls.values { call.yield(Ended(key: job.key, hasFailed: hasFailed)) }
            }
        }

        private func keep(_ reading: Reading, for key: Key) {
            if kept.updateValue(reading, forKey: key) == nil { order.append(key) }
            if order.count > capacity { kept[order.removeFirst()] = nil }
        }
    }
}
