import ArgentCore
import Foundation

public final class MergePlanner: @unchecked Sendable {
    public static let fitLongSide = 2048
    public static let minimumSpan = BracketFinder.Settings().minSpan

    public let gpu: GPU
    public let digests: SourceDigests
    private let decoder: ChosenDecoder
    private let frames: FrameDecoder

    public init(decoderChoices: DecoderChoices = DecoderChoices(), digests: SourceDigests = .shared) throws {
        let gpu = try GPU(maxIdlePoolBytes: 0)
        self.gpu = gpu
        self.digests = digests
        decoder = ChosenDecoder(gpu: gpu, choices: decoderChoices, contextPerDecode: true)
        decoder.keepsInHouseBuffers = false
        frames = FrameDecoder(gpu: gpu, digests: digests)
        _ = try gpu.shaderLibrary()
    }

    public enum Refusal: Error, Equatable, CustomStringConvertible, LocalizedError {
        case count(Int)
        case alreadyMerged(String)
        case inAnotherMerge(frame: String, merge: String)
        case differentFolders
        case differentBodies
        case differentSizes
        case differentLenses
        case tooClose
        case noExposure(String)
        case noClip(String)
        case unreadable(String)
        case notOneScene
        case exposuresDisagree(String?)
        case baseNotMember(String)
        case memberChanged(frame: String, member: String)
        case stopped

        public var description: String {
            switch self {
            case .count: return "Select 2 to 9 frames of one scene at different exposures to merge them"
            case .alreadyMerged(let name): return "\(name) is already a merged frame"
            case .inAnotherMerge(let frame, let merge): return "\(frame) is already in \(merge)"
            case .differentFolders: return "These frames are in different folders"
            case .differentBodies: return "These frames were taken with different cameras"
            case .differentSizes: return "These frames are RAW files of different sizes"
            case .differentLenses: return "These frames were taken through different lenses or at different focal lengths"
            case .tooClose: return "These frames are less than a stop apart"
            case .noExposure(let name): return "\(name) has no exposure time, aperture or ISO in its header"
            case .noClip(let name): return "\(name)'s RAW format cannot be merged"
            case .unreadable(let name): return "\(name) cannot be read"
            case .notOneScene: return "These frames do not show one scene"
            case .exposuresDisagree(let name?): return "\(name)'s exposure is not the one its header gives"
            case .exposuresDisagree(nil): return "These frames' exposures are not the ones their headers give"
            case .baseNotMember(let name): return "\(name) is not one of the frames to merge"
            case .memberChanged(let frame, let member): return "\(frame) needs \(member) as it was merged, and it has changed"
            case .stopped: return "Merging was stopped"
            }
        }

        public var errorDescription: String? { description }
    }

    public enum Status: Sendable, Equatable {
        case linedUp
        case handHeld
        case moved(regions: Int)

        public var line: String {
            switch self {
            case .linedUp: return "Frames line up"
            case .handHeld: return "Lined up from a hand-held bracket"
            case .moved(let regions): return regions == 1 ? "Movement in 1 place follows the base"
                : "Movement in \(regions) places follows the base"
            }
        }
    }

    public struct LeftOut: Sendable, Equatable {
        public enum Reason: Sendable, Equatable {
            case doesNotLineUp
            case exposureDisagrees(header: Double, measured: Double)
        }

        public var url: URL
        public var reason: Reason

        public var name: String { url.deletingPathExtension().lastPathComponent }

        public var line: String {
            switch reason {
            case .doesNotLineUp: return "\(name) does not line up with the others, and was left out"
            case .exposureDisagrees: return "\(name)'s exposure is not the one its header gives, and was left out"
            }
        }
    }

    public struct Progress: Sendable, Equatable {
        public var done: Int
        public var total: Int
    }

    public struct Plan: @unchecked Sendable {
        public var document: MergeDocument
        public var documentURL: URL
        public var members: [Frame]
        public var frame: Frame
        public var status: Status
        public var leftOut: [LeftOut]
        public var preview: LinearFrame
        public var moved: PooledTexture?
        public var movedRegions: Int
        public var ceilingStops: Double
        public var editing: Frame?
        let session: Session
    }

    final class Session: @unchecked Sendable {
        let members: [Frame]
        let verified: [URL: SourceDigests.Verified]
        let decodes: [URL: LinearFrame]
        let exposures: [URL: Double]
        let fitBase: URL
        let fits: [URL: (toMember: [Double], stops: Double)]
        let failures: [URL: LeftOut.Reason]
        let id: UUID
        let editing: Frame?

        init(members: [Frame], verified: [URL: SourceDigests.Verified], decodes: [URL: LinearFrame], exposures: [URL: Double],
             fitBase: URL, fits: [URL: (toMember: [Double], stops: Double)], failures: [URL: LeftOut.Reason], id: UUID,
             editing: Frame?) {
            self.members = members
            self.verified = verified
            self.decodes = decodes
            self.exposures = exposures
            self.fitBase = fitBase
            self.fits = fits
            self.failures = failures
            self.id = id
            self.editing = editing
        }
    }

    public func plan(_ frames: [Frame], base: URL? = nil, progress: (Progress) -> Void = { _ in },
                     stopped: () -> Bool = { false }) throws -> Plan {
        guard MergeDocument.memberCounts.contains(frames.count) else { throw Refusal.count(frames.count) }
        if let merged = frames.first(where: { $0.isMerged || MergeDocument.isDocument($0.url) }) {
            throw Refusal.alreadyMerged(merged.name)
        }
        let members = Self.captureOrder(frames)
        try Self.checkSetup(members)
        try Self.checkNotInAnotherMerge(members, editing: nil)
        let exposures = try Self.exposures(of: members)
        let span = exposures.values.max()! - exposures.values.min()!
        guard span >= Self.minimumSpan else { throw Refusal.tooClose }
        let baseURL: URL
        if let base {
            guard let member = Self.member(base, in: members) else { throw Refusal.baseNotMember(base.deletingPathExtension().lastPathComponent) }
            baseURL = member.url
        } else {
            baseURL = Self.defaultBase(members, exposures: exposures)
        }
        let read = try read(members, progress: progress, stopped: stopped)
        var fits: [URL: (toMember: [Double], stops: Double)] = [:], failures: [URL: LeftOut.Reason] = [:]
        try fit(members.map(\.url).filter { $0 != baseURL }, to: baseURL, members: members, decodes: read.decodes,
                exposures: exposures, fits: &fits, failures: &failures, stopped: stopped)
        guard !fits.isEmpty else { throw Self.noFit(failures) }
        let session = Session(members: members, verified: read.verified, decodes: read.decodes, exposures: exposures,
                              fitBase: baseURL, fits: fits, failures: failures, id: UUID(), editing: nil)
        return try compose(session, base: baseURL, included: Set(members.map(\.url)), stopped: stopped)
    }

    public func plan(editing merged: Frame, progress: (Progress) -> Void = { _ in },
                     stopped: () -> Bool = { false }) throws -> Plan {
        guard let merge = merged.merge else { throw Refusal.count(1) }
        let document = merge.document
        let members = merge.members.enumerated().map { Frame(id: $0.offset, url: $0.element.url, info: $0.element.info) }
        let exposures = try Self.exposures(of: members)
        let read = try read(members, progress: progress, stopped: stopped)
        for (recorded, member) in zip(document.members, members) {
            guard let verified = read.verified[member.url], verified.sha256 == recorded.sha256,
                  Int64(verified.source.size) == recorded.byteCount else {
                throw Refusal.memberChanged(frame: merged.name, member: recorded.fileName)
            }
        }
        let baseURL = members[document.base].url
        var fits: [URL: (toMember: [Double], stops: Double)] = [:], failures: [URL: LeftOut.Reason] = [:]
        for (recorded, member) in zip(document.members, members) where recorded.isIncluded && member.url != baseURL {
            fits[member.url] = (recorded.homography, recorded.exposureStops)
        }
        let excluded = zip(document.members, members).filter { !$0.0.isIncluded }.map(\.1.url)
        try fit(excluded, to: baseURL, members: members, decodes: read.decodes, exposures: exposures, fits: &fits,
                failures: &failures, stopped: stopped)
        let included = Set(zip(document.members, members).filter { $0.0.isIncluded }.map(\.1.url))
        let session = Session(members: members, verified: read.verified, decodes: read.decodes, exposures: exposures,
                              fitBase: baseURL, fits: fits, failures: failures, id: document.id, editing: merged)
        return try compose(session, base: baseURL, included: included, stopped: stopped)
    }

    public func replan(_ plan: Plan, base: URL? = nil, included: Set<URL>? = nil,
                       stopped: () -> Bool = { false }) throws -> Plan {
        let session = plan.session
        let asked = base ?? plan.frame.baseURL
        guard let baseURL = Self.member(asked, in: session.members)?.url else {
            throw Refusal.baseNotMember(asked.deletingPathExtension().lastPathComponent)
        }
        let chosen = included.map { Set($0.compactMap { Self.member($0, in: session.members)?.url }) }
            ?? Set(zip(plan.document.members, session.members).filter { $0.0.isIncluded }.map(\.1.url))
        return try compose(session, base: baseURL, included: chosen.union([baseURL]), stopped: stopped)
    }

    private func read(_ members: [Frame], progress: (Progress) -> Void,
                      stopped: () -> Bool) throws -> (verified: [URL: SourceDigests.Verified], decodes: [URL: LinearFrame]) {
        var verified: [URL: SourceDigests.Verified] = [:], decodes: [URL: LinearFrame] = [:]
        var options = DecodeOptions()
        options.maxLongSide = Self.fitLongSide
        options.lensCorrection = false
        progress(Progress(done: 0, total: members.count))
        for (index, member) in members.enumerated() {
            guard !stopped() else { throw Refusal.stopped }
            do {
                verified[member.url] = try digests.digest(of: member.url, stopped: stopped)
            } catch SourceDigests.Failure.stopped {
                throw Refusal.stopped
            } catch {
                throw Refusal.unreadable(member.name)
            }
            guard !stopped() else { throw Refusal.stopped }
            do {
                decodes[member.url] = try frames.decode(member, with: decoder, options: options)
            } catch {
                throw Refusal.unreadable(member.name)
            }
            guard SourceStamp.of(member.url) == verified[member.url]?.source else { throw Refusal.unreadable(member.name) }
            progress(Progress(done: index + 1, total: members.count))
        }
        decoder.trim()
        return (verified, decodes)
    }

    static func noFit(_ failures: [URL: LeftOut.Reason]) -> Refusal {
        let disagree = failures.values.allSatisfy { if case .exposureDisagrees = $0 { true } else { false } }
        guard !failures.isEmpty, disagree else { return .notOneScene }
        return .exposuresDisagree(failures.count == 1 ? failures.keys.first?.deletingPathExtension().lastPathComponent : nil)
    }

    private func fit(_ urls: [URL], to base: URL, members: [Frame], decodes: [URL: LinearFrame], exposures: [URL: Double],
                     fits: inout [URL: (toMember: [Double], stops: Double)], failures: inout [URL: LeftOut.Reason],
                     stopped: () -> Bool) throws {
        guard let baseDecode = decodes[base], let baseExposure = exposures[base] else { throw Refusal.notOneScene }
        let infoByURL = Dictionary(members.map { ($0.url, $0.info) }, uniquingKeysWith: { a, _ in a })
        let baseInfo = infoByURL[base]
        let baseISO = baseInfo?.iso.map(Double.init)
        let model = baseInfo?.model
        for url in urls {
            guard !stopped() else { throw Refusal.stopped }
            guard let decode = decodes[url], let exposure = exposures[url] else { continue }
            do {
                let fit = try BracketRegistration.fit(member: decode, to: baseDecode, headerStops: exposure - baseExposure,
                                                      baseISO: baseISO, memberISO: infoByURL[url]?.iso.map(Double.init),
                                                      model: model)
                fits[url] = (fit.isIdentity ? MergeDocument.identity : fit.toMember, fit.measuredStops)
            } catch BracketRegistration.Failure.exposureDisagrees(let header, let measured) {
                failures[url] = .exposureDisagrees(header: header, measured: measured)
            } catch {
                failures[url] = .doesNotLineUp
            }
        }
    }

    private func compose(_ session: Session, base: URL, included: Set<URL>, stopped: () -> Bool) throws -> Plan {
        var toBase: [URL: (toMember: [Double], stops: Double)] = [session.fitBase: (MergeDocument.identity, 0)]
        for (url, fit) in session.fits { toBase[url] = fit }
        guard let newBase = toBase[base] else { throw Refusal.notOneScene }
        let inverse = newBase.toMember == MergeDocument.identity ? MergeDocument.identity : Self.inverse(newBase.toMember)
        var documentMembers: [MergeDocument.Member] = []
        var leftOut: [LeftOut] = []
        for member in session.members {
            let url = member.url
            guard let verified = session.verified[url] else { throw Refusal.unreadable(member.name) }
            let fit = toBase[url]
            if fit == nil, let reason = session.failures[url] { leftOut.append(LeftOut(url: url, reason: reason)) }
            let homography: [Double]
            let stops: Double
            if let fit {
                homography = url == base ? MergeDocument.identity
                    : fit.toMember == MergeDocument.identity && inverse == MergeDocument.identity ? MergeDocument.identity
                    : Self.normalised(Self.product(fit.toMember, inverse))
                stops = url == base ? 0 : fit.stops - newBase.stops
            } else {
                homography = MergeDocument.identity
                stops = (session.exposures[url] ?? 0) - (session.exposures[base] ?? 0)
            }
            documentMembers.append(MergeDocument.Member(fileName: url.lastPathComponent, byteCount: Int64(verified.source.size),
                                                        captureDate: member.info.captureDate, sha256: verified.sha256,
                                                        exposureStops: stops, homography: homography,
                                                        isIncluded: fit != nil && included.contains(url)))
        }
        let baseIndex = session.members.firstIndex { $0.url == base }!
        let includedStops = documentMembers.filter(\.isIncluded).map(\.exposureStops)
        guard includedStops.count >= 2 else { throw Refusal.count(includedStops.count) }
        guard includedStops.max()! - includedStops.min()! >= Self.minimumSpan else { throw Refusal.tooClose }
        let document = MergeDocument(id: session.id, law: BracketMerge.lawVersion, registration: BracketRegistration.version,
                                     base: baseIndex, members: documentMembers)
        try document.validate()
        let documentURL = session.editing?.url ?? MergeDocument.url(firstMember: session.members[0].url)
        let frame = Frame(id: session.editing?.id ?? session.members[baseIndex].id, url: documentURL,
                          info: session.members[baseIndex].info,
                          merge: Frame.Merge(document: document, members: session.members.map { .init(url: $0.url, info: $0.info) }))
        let stamps = Dictionary(session.verified.map { ($0.key, $0.value.source) }, uniquingKeysWith: { a, _ in a })
        let merged: FrameDecoder.Merged
        do {
            merged = try frames.merge(frame, check: .verified(stamps), wantsMoved: true, stopped: stopped) { url in
                guard let decode = session.decodes[url] else { throw Refusal.unreadable(url.deletingPathExtension().lastPathComponent) }
                return decode
            }
        } catch FrameDecoder.Failure.stopped {
            throw Refusal.stopped
        } catch FrameDecoder.Failure.memberMissing(_, let member), FrameDecoder.Failure.memberChanged(_, let member) {
            throw Refusal.memberChanged(frame: frame.name, member: member)
        } catch FrameDecoder.Failure.noClip(_, let member) {
            throw Refusal.noClip((member as NSString).deletingPathExtension)
        }
        let handHeld = documentMembers.enumerated().contains { $0.offset != baseIndex && $0.element.isIncluded
            && $0.element.homography != MergeDocument.identity }
        let status: Status = merged.movedRegions > 0 ? .moved(regions: merged.movedRegions) : handHeld ? .handHeld : .linedUp
        return Plan(document: document, documentURL: documentURL, members: session.members, frame: frame, status: status,
                    leftOut: leftOut, preview: merged.frame, moved: merged.moved, movedRegions: merged.movedRegions,
                    ceilingStops: merged.ceilingStops ?? 0, editing: session.editing, session: session)
    }

    static func member(_ url: URL, in members: [Frame]) -> Frame? {
        members.first { $0.url == url } ?? members.first { $0.url.lastPathComponent == url.lastPathComponent }
    }

    static func captureOrder(_ frames: [Frame]) -> [Frame] {
        frames.sorted { RollScanner.capturedBefore($0.url, at: $0.info.captureDate, $1.url, at: $1.info.captureDate) }
    }

    static func checkSetup(_ members: [Frame]) throws {
        let first = members[0]
        guard members.allSatisfy({ $0.url.deletingLastPathComponent().standardizedFileURL
            == first.url.deletingLastPathComponent().standardizedFileURL }) else { throw Refusal.differentFolders }
        guard members.allSatisfy({ $0.info.model == first.info.model }) else { throw Refusal.differentBodies }
        guard members.allSatisfy({ $0.info.lensMetadata.lensModel == first.info.lensMetadata.lensModel
            && $0.info.lensMetadata.lensID == first.info.lensMetadata.lensID
            && $0.info.lensMetadata.lensSpecification == first.info.lensMetadata.lensSpecification
            && $0.info.lensMetadata.focalLength == first.info.lensMetadata.focalLength }) else { throw Refusal.differentLenses }
        var size: ARWLayout.Size?
        for member in members {
            guard let layout = try? ARWLayout.read(from: member.url) else { throw Refusal.unreadable(member.name) }
            if let size, size != layout.cropSize { throw Refusal.differentSizes }
            size = layout.cropSize
            guard BodyProfile.named(member.info.model)?.clip(for: layout, iso: member.info.iso.map(Double.init)) != nil else {
                throw Refusal.noClip(member.name)
            }
        }
    }

    static func checkNotInAnotherMerge(_ members: [Frame], editing: URL?) throws {
        let folder = members[0].url.deletingLastPathComponent()
        let names = Set(members.map { $0.url.lastPathComponent.lowercased() })
        let documents = ((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [])
            .filter { MergeDocument.isDocument($0) && $0.standardizedFileURL != editing?.standardizedFileURL }
        for url in documents {
            guard let document = try? MergeDocument.read(url) else { continue }
            if let named = document.members.first(where: { names.contains($0.fileName.lowercased()) }) {
                throw Refusal.inAnotherMerge(frame: (named.fileName as NSString).deletingPathExtension,
                                             merge: url.deletingPathExtension().lastPathComponent)
            }
        }
    }

    static func exposures(of members: [Frame]) throws -> [URL: Double] {
        var exposures: [URL: Double] = [:]
        for member in members {
            guard let exposure = BracketFinder.exposure(member.info) else { throw Refusal.noExposure(member.name) }
            exposures[member.url] = exposure
        }
        return exposures
    }

    static func defaultBase(_ members: [Frame], exposures: [URL: Double]) -> URL {
        var candidates = members
        let biases = members.compactMap(\.info.exposureBias)
        if biases.count == members.count, let closest = biases.map(abs).min() {
            candidates = members.filter { abs($0.info.exposureBias!) == closest }
        }
        let order = Dictionary(uniqueKeysWithValues: members.enumerated().map { ($0.element.url, $0.offset) })
        let ordered = candidates.sorted { (exposures[$0.url]!, order[$0.url]!) < (exposures[$1.url]!, order[$1.url]!) }
        return ordered[(ordered.count - 1) / 2].url
    }

    static func product(_ a: [Double], _ b: [Double]) -> [Double] {
        (0..<3).flatMap { row in (0..<3).map { column in (0..<3).reduce(0) { $0 + a[row * 3 + $1] * b[$1 * 3 + column] } } }
    }

    static func inverse(_ m: [Double]) -> [Double] {
        let a = m[0], b = m[1], c = m[2], d = m[3], e = m[4], f = m[5], g = m[6], h = m[7], i = m[8]
        let cofactors = [e * i - f * h, c * h - b * i, b * f - c * e,
                         f * g - d * i, a * i - c * g, c * d - a * f,
                         d * h - e * g, b * g - a * h, a * e - b * d]
        let determinant = a * cofactors[0] + b * cofactors[3] + c * cofactors[6]
        return cofactors.map { $0 / determinant }
    }

    static func normalised(_ m: [Double]) -> [Double] {
        guard m[8] != 0, m[8].isFinite else { return m }
        return m.map { $0 / m[8] }
    }
}
