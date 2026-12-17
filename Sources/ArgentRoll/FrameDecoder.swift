import ArgentCore
import Foundation
import os

public final class FrameDecoder: @unchecked Sendable {
    public let gpu: GPU
    public let digests: SourceDigests
    private let lock = NSLock()
    private var merges: [String: BracketMerge] = [:]
    private static let log = Logger(subsystem: "camera.argent.Argent", category: "merge")

    public init(gpu: GPU, digests: SourceDigests = .shared) {
        self.gpu = gpu
        self.digests = digests
    }

    public enum Check: Sendable, Equatable {
        case unchanged
        case same
        case verified([URL: SourceStamp])
    }

    public enum Failure: Error, Equatable, CustomStringConvertible, LocalizedError {
        case memberMissing(frame: String, member: String)
        case memberChanged(frame: String, member: String)
        case noClip(frame: String, member: String)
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

    public func decode(_ frame: Frame, check: Check = .unchanged, stopped: () -> Bool = { false },
                       raw: (URL) throws -> LinearFrame) throws -> LinearFrame {
        guard frame.isMerged || MergeDocument.isDocument(frame.url) else { return try raw(frame.url) }
        return try merge(frame, check: check, wantsMoved: false, stopped: stopped, raw: raw).frame
    }

    public func decode(_ frame: Frame, with decoder: some RawDecoder, options: DecodeOptions, check: Check = .unchanged,
                       stopped: () -> Bool = { false }) throws -> LinearFrame {
        guard frame.isMerged || MergeDocument.isDocument(frame.url) else { return try decoder.decode(frame.url, options: options) }
        guard !options.lensCorrection else { throw Failure.decoderLensCorrection(frame: frame.name) }
        return try decode(frame, check: check, stopped: stopped) { try decoder.decode($0, options: options) }
    }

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

    public struct Merged {
        public var frame: LinearFrame
        public var ceilingStops: Double?
        public var movedRegions: Int
        public var moved: PooledTexture?
    }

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

    public struct CheckedMember: Sendable {
        public var url: URL
        public var fileName: String
        public var stamp: SourceStamp
        public var info: ARWFrameInfo
    }

    struct Members {
        var included: [CheckedMember]
        var parameters: [BracketMerge.Member]
        var base: Int
    }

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

    public static func parameters(for member: MergeDocument.Member, url: URL, info: ARWFrameInfo) -> BracketMerge.Member? {
        let iso = Double(info.iso ?? 100)
        guard let layout = try? ARWLayout.read(from: url),
              let clip = BodyProfile.named(info.model)?.clip(for: layout, iso: iso) else { return nil }
        return BracketMerge.Member(stops: member.exposureStops, toMember: member.homography,
                                   isIdentity: member.homography == MergeDocument.identity, iso: iso, clip: clip)
    }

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
        let darkest = members.min { ($0.stops, $0.isBase ? 0 : 1) < ($1.stops, $1.isBase ? 0 : 1) }!
        return Double(log2(darkest.clip / ExposureAnchor.filmMidGray)) - (darkest.stops - base.stops)
    }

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
    public func choice(for frame: Frame) -> DecoderChoice { choice(for: frame.baseURL) }

    public func decoderVersion(for frame: Frame) -> String { decoderVersion(for: frame.baseURL) }
}
