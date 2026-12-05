import ArgentCore
import Foundation
import os

/// The one front that gives a frame's scene-linear decode, raw or merged, at any decode size (docs/bracket-merge-plan.md,
/// section 5.5). The develop, the sheet, the frame view, Auto's measurement and the agents' previews ask it and nothing else.
///
/// For a raw it is the call its caller makes today, with the frame's own file, and nothing more: the same decoder, the same
/// options, the same bytes (G7). For a merged frame it maps the document to `BracketMerge`'s members (each included member's
/// measured stops and homography from the document, its ISO from its header, its raw mode's clip from `BodyProfile`, and
/// `isIdentity` where the document stores exact identity), checks each member is the raw the document names, decodes each
/// through the caller's raw decode with the caller's options, and merges them. What a raw decode means to its caller holds for
/// a merged frame as follows:
/// - **Decoder choice.** A merged frame goes to its base's decoder (`DecoderChoices.choice(for:)`), and each member is decoded
///   by the decoder the caller's raw decode gives it, which for a bracket of one raw size class on one body is the base's. The
///   merged frame records its base's decode: decoder version, pins, read-back and picture.
/// - **Options.** Every member is decoded with the caller's options, so all at one size. The decoder's own lens correction is
///   never asked for (`Failure.decoderLensCorrection`): the merge takes decodes before the lens stage, and the caller corrects
///   the merged frame with the lens stage, as every path in the app does with a raw.
/// - **Identity.** Before a member is decoded it is checked against the document: its size and capture time, and its SHA-256
///   where `SourceDigests` knows this version of it (`MergeDocument.Member.isUnchanged`), or read whole (`isSame`) where the
///   caller must be sure, as a develop must. A member that is gone or not the document's fails the decode, naming it.
/// - **A file changed during the decode.** A member's version is taken when it is checked and compared after it is decoded and
///   after the merge: one that changed meanwhile fails the decode, as the caller's own check of the document's version does
///   for the document.
/// - **Stopping.** `stopped` is asked before each member's decode; a stopped merge throws `Failure.stopped`.
/// - **Memory.** The merge holds the base, one member, its sums and three half-float planes at once, 38 bytes a pixel, and up
///   to 46 when it decodes a member again to fill a moved region (`BracketMerge`); the members are decoded one after another,
///   never two at once. A develop weighs it so (`DevelopBudget.mergeCost`) and lets a merged frame in alone (`MemoryGate`).
///
/// Safe to use from several threads at once; the merge's kernels are compiled the first time a merged frame is decoded, so a
/// roll with no merged frame never compiles them.
public final class FrameDecoder: @unchecked Sendable {
    public let gpu: GPU
    public let digests: SourceDigests
    private let lock = NSLock()
    /// Under `lock`: the merge for each body, made on first use.
    private var merges: [String: BracketMerge] = [:]
    private static let log = Logger(subsystem: "camera.argent.Argent", category: "merge")

    public init(gpu: GPU, digests: SourceDigests = .shared) {
        self.gpu = gpu
        self.digests = digests
    }

    /// How a merged frame's members are checked against its document before they are decoded.
    public enum Check: Sendable, Equatable {
        /// By size and capture time, and SHA-256 where it is known for the member's version (`isUnchanged`): what a scan and a
        /// preview take.
        case unchanged
        /// Read whole unless `SourceDigests` knows the member's version (`isSame`): what a develop takes.
        case same
        /// Each included member at the version given, by its file: a caller that checked them with `verify(reading: true)`
        /// before, as a develop does before its frames start.
        case verified([URL: SourceStamp])
    }

    public enum Failure: Error, Equatable, CustomStringConvertible, LocalizedError {
        /// The member is not beside the document, or its header cannot be read.
        case memberMissing(frame: String, member: String)
        /// The member is there but is not the raw the document names, or changed while it was merged.
        case memberChanged(frame: String, member: String)
        /// The member's body or raw mode has no measured clip, which the merge weighs its pixels by.
        case noClip(frame: String, member: String)
        /// A merged frame was asked for with the decoder's own lens correction on.
        case decoderLensCorrection(frame: String)
        case stopped(frame: String)

        public var description: String {
            switch self {
            case .memberMissing(let frame, let member): return "\(frame) needs \(member), which is not in the roll"
            case .memberChanged(let frame, let member): return "\(frame) needs \(member) as it was merged, and it has changed"
            case .noClip(let frame, let member): return "\(frame) cannot be made: \(member)'s RAW format has no measured clip"
            case .decoderLensCorrection(let frame): return "\(frame) is a merged frame, made before its lens is corrected"
            case .stopped(let frame): return "\(frame) was stopped"
            }
        }

        public var errorDescription: String? { description }
    }

    // MARK: Decoding

    /// The frame's decode: for a raw, `raw(frame.url)` and nothing else; for a merged frame, its members each decoded by
    /// `raw` and merged. `check` is how the members are checked first; `stopped` is asked before each member.
    public func decode(_ frame: Frame, check: Check = .unchanged, stopped: () -> Bool = { false },
                       raw: (URL) throws -> LinearFrame) throws -> LinearFrame {
        guard frame.isMerged || MergeDocument.isDocument(frame.url) else { return try raw(frame.url) }
        return try merge(frame, check: check, wantsMoved: false, stopped: stopped, raw: raw).frame
    }

    /// The frame through `decoder` with `options`, as `decoder.decode(frame.url, options:)` gives a raw.
    public func decode(_ frame: Frame, with decoder: some RawDecoder, options: DecodeOptions, check: Check = .unchanged,
                       stopped: () -> Bool = { false }) throws -> LinearFrame {
        guard frame.isMerged || MergeDocument.isDocument(frame.url) else { return try decoder.decode(frame.url, options: options) }
        guard !options.lensCorrection else { throw Failure.decoderLensCorrection(frame: frame.name) }
        return try decode(frame, check: check, stopped: stopped) { try decoder.decode($0, options: options) }
    }

    /// The frame through Apple's decoder at full size in its tiles, area-resized to `size` as it comes, as
    /// `AppleRawDecoder.decode(_:options:areaResizedTo:using:stopped:)` gives a raw. A merged frame's members are each so
    /// decoded and merged at `size`: the develop's own decodes, resized, merged where a preview merges.
    public func decode(_ frame: Frame, with decoder: AppleRawDecoder, options: DecodeOptions,
                       areaResizedTo size: (width: Int, height: Int), using resize: AreaResize,
                       check: Check = .unchanged, stopped: () -> Bool) throws -> LinearFrame {
        guard frame.isMerged || MergeDocument.isDocument(frame.url) else {
            return try decoder.decode(frame.url, options: options, areaResizedTo: size, using: resize, stopped: stopped)
        }
        guard !options.lensCorrection else { throw Failure.decoderLensCorrection(frame: frame.name) }
        return try decode(frame, check: check, stopped: stopped) {
            try decoder.decode($0, options: options, areaResizedTo: size, using: resize, stopped: stopped)
        }
    }

    /// A frame's decode with what its merge found: for a merged frame, `BracketMerge.Result`'s; for a raw, its decode alone,
    /// as a merge of one member is, holding its own clip's light and nothing moved.
    public struct Merged {
        public var frame: LinearFrame
        /// Real light held, in stops over mid-gray (`BracketMerge.Result.ceilingStops`); `nil` for a raw whose clip is not known.
        public var ceilingStops: Double?
        public var movedRegions: Int
        /// `r8Unorm` at the frame's size when asked for and the frame is merged: 1 where something moved.
        public var moved: PooledTexture?
    }

    /// A merged frame's merge whole: the frame, the light it holds, and what moved, with the moved mask when `wantsMoved`.
    /// For a raw, its decode alone, as a merge of one member is.
    public func merge(_ frame: Frame, check: Check = .unchanged, wantsMoved: Bool, stopped: () -> Bool = { false },
                      raw: (URL) throws -> LinearFrame) throws -> Merged {
        guard let merge = try Self.merge(of: frame) else {
            return Merged(frame: try raw(frame.url), ceilingStops: Self.ceilingStops(of: frame), movedRegions: 0, moved: nil)
        }
        let members = try Self.verify(frame, merge: merge, check: check, digests: digests, stopped: stopped)
        let merger = try self.merger(for: merge.base.info.model)
        let name = frame.name
        let result: BracketMerge.Result
        do {
            result = try merger.merge(base: members.base, members: members.parameters, wantsMoved: wantsMoved) { index in
                let member = members.included[index]
                guard !stopped() else { throw Failure.stopped(frame: name) }
                let decoded = try raw(member.url)
                // The raw decoded is the one checked.
                guard SourceStamp.of(member.url) == member.stamp else {
                    throw Failure.memberChanged(frame: name, member: member.fileName)
                }
                return decoded
            }
        } catch let error as BracketMerge.Failure {
            Self.log.error("\(name, privacy: .public): \(error.description, privacy: .public)")
            throw error
        }
        for member in members.included where SourceStamp.of(member.url) != member.stamp {
            throw Failure.memberChanged(frame: name, member: member.fileName)
        }
        return Merged(frame: result.frame, ceilingStops: result.ceilingStops, movedRegions: result.movedRegions, moved: result.moved)
    }

    private func merger(for model: String) throws -> BracketMerge {
        try lock.withLock {
            if let made = merges[model] { return made }
            let made = try BracketMerge(gpu: gpu, body: BodyProfile.named(model) ?? .a7IV)
            merges[model] = made
            return made
        }
    }

    // MARK: Members

    /// One included member as a merge takes it: its raw, its version when checked, and its parameters.
    public struct CheckedMember: Sendable {
        public var url: URL
        public var fileName: String
        public var stamp: SourceStamp
        public var info: ARWFrameInfo
    }

    /// A merged frame's included members, checked, in the document's order, with the merge's parameters for each and the
    /// base's place among them.
    struct Members {
        var included: [CheckedMember]
        var parameters: [BracketMerge.Member]
        var base: Int
    }

    /// Checks each included member of `frame` as `reading` says, `isSame` when true and `isUnchanged` otherwise, and gives
    /// each one's version as checked, by its file: what `Check.verified` takes. For a raw, its own version. Throws `Failure`
    /// naming the first member that is gone or changed.
    public static func verify(_ frame: Frame, reading: Bool, digests: SourceDigests = .shared,
                              stopped: () -> Bool = { false }) throws -> [URL: SourceStamp] {
        guard let merge = try merge(of: frame) else {
            guard let stamp = SourceStamp.of(frame.url) else { throw Failure.memberMissing(frame: frame.name, member: frame.url.lastPathComponent) }
            return [frame.url: stamp]
        }
        let members = try verify(frame, merge: merge, check: reading ? .same : .unchanged, digests: digests, stopped: stopped)
        return Dictionary(members.included.map { ($0.url, $0.stamp) }, uniquingKeysWith: { a, _ in a })
    }

    private static func verify(_ frame: Frame, merge: Frame.Merge, check: Check, digests: SourceDigests,
                               stopped: () -> Bool) throws -> Members {
        let document = merge.document, name = frame.name
        var included: [CheckedMember] = [], parameters: [BracketMerge.Member] = [], base = 0
        for (index, (recorded, member)) in zip(document.members, merge.members).enumerated() where recorded.isIncluded {
            let url = member.url
            guard let stamp = SourceStamp.of(url),
                  let header = FrameHeaders.shared.current(Frame(id: 0, url: url, info: ARWFrameInfo()), matching: stamp)
            else { throw Failure.memberMissing(frame: name, member: recorded.fileName) }
            let info = header.frame.info
            switch check {
            case .unchanged:
                guard recorded.isUnchanged(url, info: info, stamp: stamp, digests: digests) else {
                    throw Failure.memberChanged(frame: name, member: recorded.fileName)
                }
            case .same:
                guard !stopped() else { throw Failure.stopped(frame: name) }
                let same: Bool
                do {
                    same = try recorded.isSame(url, digests: digests, stopped: stopped)
                } catch SourceDigests.Failure.stopped {
                    throw Failure.stopped(frame: name)
                }
                guard same, MergeDocument.sameCapture(recorded.captureDate, info.captureDate), SourceStamp.of(url) == stamp else {
                    throw Failure.memberChanged(frame: name, member: recorded.fileName)
                }
            case .verified(let stamps):
                guard stamps[url] == stamp else { throw Failure.memberChanged(frame: name, member: recorded.fileName) }
            }
            guard let parameter = Self.parameters(for: recorded, url: url, info: info) else {
                throw Failure.noClip(frame: name, member: recorded.fileName)
            }
            if index == document.base { base = included.count }
            included.append(CheckedMember(url: url, fileName: recorded.fileName, stamp: stamp, info: info))
            parameters.append(parameter)
        }
        return Members(included: included, parameters: parameters, base: base)
    }

    /// The merge's parameters for one member: its measured stops and homography from the document, exact identity where the
    /// document stores it, its ISO from its header (100 where the header has none, as the a7 IV's always has one), and its
    /// raw mode's clip at that ISO. `nil` for a raw whose body or mode has no measured clip.
    public static func parameters(for member: MergeDocument.Member, url: URL, info: ARWFrameInfo) -> BracketMerge.Member? {
        let iso = Double(info.iso ?? 100)
        guard let layout = try? ARWLayout.read(from: url),
              let clip = BodyProfile.named(info.model)?.clip(for: layout, iso: iso) else { return nil }
        return BracketMerge.Member(stops: member.exposureStops, toMember: member.homography,
                                   isIdentity: member.homography == MergeDocument.identity, iso: iso, clip: clip)
    }

    /// The frame's merge: its own, or for a merge document asked for as a frame without one, the document read and its members
    /// found beside it; `nil` for a raw.
    static func merge(of frame: Frame) throws -> Frame.Merge? {
        if let merge = frame.merge {
            guard merge.document.law <= BracketMerge.lawVersion else {
                throw MergeDocument.ReadFailure.newerVersion(merge.document.law)
            }
            return merge
        }
        guard MergeDocument.isDocument(frame.url) else { return nil }
        let document = try MergeDocument.read(frame.url)
        let members = try zip(document.members, document.memberURLs(beside: frame.url)).map { member, url in
            guard let info = try? ARWFrameInfo.read(from: url) else {
                throw Failure.memberMissing(frame: frame.name, member: member.fileName)
            }
            return Frame.Merge.Member(url: url, info: info)
        }
        return Frame.Merge(document: document, members: members)
    }

    // MARK: What a merged frame holds

    /// The light a merged frame holds, in stops over mid-gray, read from its document and its members' headers without a
    /// decode: the darkest included member's clip at the base's exposure, as `BracketMerge.Result.ceilingStops` gives it, so a
    /// merged decode read back from disk is measured as one just merged. For a raw, its own clip's; `nil` where the clip is
    /// not known.
    public static func ceilingStops(of frame: Frame) -> Double? {
        guard let merge = try? merge(of: frame) else {
            guard let layout = try? ARWLayout.read(from: frame.url),
                  let clip = BodyProfile.named(frame.info.model)?.clip(for: layout, iso: frame.info.iso.map(Double.init)) else { return nil }
            return Double(log2(clip / ExposureAnchor.filmMidGray))
        }
        let document = merge.document
        var members: [(stops: Double, isBase: Bool, clip: Float)] = []
        for (index, (recorded, member)) in zip(document.members, merge.members).enumerated() where recorded.isIncluded {
            guard let parameter = parameters(for: recorded, url: member.url, info: member.info) else { return nil }
            members.append((parameter.stops, index == document.base, parameter.clip))
        }
        guard let base = members.first(where: \.isBase) else { return nil }
        // As `BracketMerge.merge` picks it: the lowest exposure, the base before another member at the same.
        let darkest = members.min { ($0.stops, $0.isBase ? 0 : 1) < ($1.stops, $1.isBase ? 0 : 1) }!
        return Double(log2(darkest.clip / ExposureAnchor.filmMidGray)) - (darkest.stops - base.stops)
    }

    /// Where Auto's measurement takes a frame's brightest light for a clip (`ExposureAnalyzer.clipFloorStops`): for a raw,
    /// that, untouched; for a merged frame, that raised by the stops its ceiling holds over its base's own, so the margin the
    /// analyzer keeps under a single frame's clip (3.5 stops against lossless L's 3.65 by `ceilingStops`, lossless M's 3.56)
    /// is kept under the merged frame's. A merged frame whose base is its darkest member is measured as its base would be.
    public static func clipFloorStops(of frame: Frame) -> Float {
        guard frame.isMerged || MergeDocument.isDocument(frame.url), let ceiling = ceilingStops(of: frame),
              let merge = try? merge(of: frame) else { return ExposureAnalyzer.clipFloorStops }
        let recorded = merge.document.baseMember, base = merge.base
        guard let parameter = parameters(for: recorded, url: base.url, info: base.info) else { return ExposureAnalyzer.clipFloorStops }
        let own = Double(log2(parameter.clip / ExposureAnchor.filmMidGray))
        return ExposureAnalyzer.clipFloorStops + Float(max(0, ceiling - own))
    }
}

extension DecoderChoices {
    /// The decoder `frame` goes to this session: its raw's, or a merged frame's base's.
    public func choice(for frame: Frame) -> DecoderChoice { choice(for: frame.baseURL) }

    /// The decoder version a decode of `frame` records this session, which keys what is made from it.
    public func decoderVersion(for frame: Frame) -> String { decoderVersion(for: frame.baseURL) }
}
