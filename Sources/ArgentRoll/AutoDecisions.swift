import ArgentCore
import CryptoKit
import Foundation

public enum AutoDecisions {
    public static let version = "2026-12-12-1"
    public static let sequenceVersion = "2026-12-13-1"

    private static func version(for method: SequenceAims.Method) -> String {
        method == .hybrid || method == .sequenceConsistent || method == .render || method == .smoothing ? sequenceVersion : version
    }
    public static let method: SequenceAims.Method = .hybrid

    public static func method(for controls: RollControls) -> SequenceAims.Method { method }
    public static var parameters: SequenceAims.Parameters { parameters(for: method) }

    public static func parameters(for method: SequenceAims.Method) -> SequenceAims.Parameters {
        switch method {
        case .control, .detail: SequenceAims.Parameters()
        case .smoothing: SequenceAims.Parameters.frozenSmoothing
        case .render, .sequenceConsistent, .hybrid: SequenceAims.Parameters.frozenRender
        }
    }

    public static func readsStock(_ method: SequenceAims.Method) -> Bool { method.readsFrameStocks }

    public static func readsDescriptors(_ method: SequenceAims.Method) -> Bool { method != .control }

    public static func readsParameters(_ method: SequenceAims.Method) -> Bool {
        method == .smoothing || method == .render || method == .sequenceConsistent || method == .hybrid
    }

    public static func ownAim(_ analysis: ExposureAnalysis) -> PrintAim {
        AutoPrint.aim(analysis)
    }

    public struct Identity: Sendable, Equatable {
        public var fileName: String
        public var byteCount: Int
        public var captureDate: Date?
        public var sha256: String?
        public var stamp: SourceStamp?

        public init(fileName: String, byteCount: Int, captureDate: Date?, sha256: String?, stamp: SourceStamp?) {
            self.fileName = fileName
            self.byteCount = byteCount
            self.captureDate = captureDate
            self.sha256 = sha256
            self.stamp = stamp
        }

        public init(_ frame: Frame, stamp: SourceStamp?, digests: SourceDigests = .shared) {
            let known = stamp == nil ? nil : digests.known(frame.url)
            self.init(fileName: frame.url.lastPathComponent, byteCount: stamp.map { Int($0.size) } ?? 0,
                      captureDate: frame.info.captureDate, sha256: known?.source == stamp ? known?.sha256 : nil, stamp: stamp)
        }

        var fingerprint: String {
            let content = sha256.map { "sha256 \($0)" }
                ?? stamp.map { "stamp \($0.inode) \($0.size) \($0.modified) \($0.changed)" } ?? "missing"
            return "\(fileName) \(byteCount) \(content)"
        }

        public func matches(_ current: Identity) -> Bool {
            guard fileName == current.fileName, byteCount == current.byteCount else { return false }
            if let kept = sha256, let now = current.sha256 { return kept == now }
            switch (stamp, current.stamp) {
            case (nil, nil): return true
            case let (kept?, now?): return kept.isSameVersion(atSamePathAs: now)
            default: return false
            }
        }
    }

    public struct Snapshot: Sendable {
        public var input: SequenceAims.Input
        public var stockDigest: String
        public var frameStockDigests: [URL: String]
        public var identities: [URL: Identity]
        public var failed: Set<URL>

        public init(input: SequenceAims.Input, stockDigest: String, identities: [URL: Identity], failed: Set<URL> = [],
                    frameStockDigests: [URL: String]? = nil) {
            self.input = input
            self.stockDigest = stockDigest
            self.frameStockDigests = frameStockDigests ?? input.frameStocks.mapValues(\.digest)
            self.identities = identities
            self.failed = failed
        }

        fileprivate var measuredInput: SequenceAims.Input {
            var measured = input
            for url in failed { measured.analyses[url] = nil }
            return measured
        }
    }

    public struct Decision: Sendable, Equatable {
        public var aims: [URL: PrintAim]
        public var failed: Set<URL>
        public var record: Record

        public init(aims: [URL: PrintAim], failed: Set<URL> = [], record: Record) {
            self.aims = aims
            self.failed = failed
            self.record = record
        }

        public var revision: String { record.revision }
    }

    public static func decide(_ snapshot: Snapshot, method selection: SequenceAims.Method? = nil,
                              parameters: SequenceAims.Parameters? = nil) -> Decision {
        let method = selection ?? Self.method(for: snapshot.input.controls)
        let parameters = parameters ?? Self.parameters(for: method)
        let resolved = SequenceAims.resolve(snapshot.measuredInput, method: method, parameters: parameters)
        return decide(snapshot, aims: resolved.aims, method: method, parameters: parameters)
    }

    package static func resolveLinks(of snapshot: Snapshot, method selection: SequenceAims.Method? = nil,
                                     parameters: SequenceAims.Parameters? = nil) -> [SequenceAims.Link] {
        let method = selection ?? Self.method(for: snapshot.input.controls)
        let parameters = parameters ?? Self.parameters(for: method)
        if method == .control || method == .detail { return [] }
        let input = snapshot.measuredInput
        if method == .sequenceConsistent || method == .hybrid {
            return SequenceEvidence.consistentLinks(input, parameters: parameters)
        }
        return SequenceEvidence.links(input, parameters: parameters)
    }

    package static func decide(_ snapshot: Snapshot, links: [SequenceAims.Link],
                               method selection: SequenceAims.Method? = nil,
                               parameters: SequenceAims.Parameters? = nil) -> Decision {
        let method = selection ?? Self.method(for: snapshot.input.controls)
        let parameters = parameters ?? Self.parameters(for: method)
        let resolved = SequenceAims.resolve(snapshot.measuredInput, links: links, method: method, parameters: parameters)
        return decide(snapshot, aims: resolved.aims, method: method, parameters: parameters)
    }

    private struct HashWrite: @unchecked Sendable {
        let ptr: UnsafeMutablePointer<String>
        @inline(__always) func store(_ value: String, at index: Int) { ptr[index] = value }
    }

    private static func hashLines(_ header: [String], _ frameLines: [String]) -> String {
        var hash = SHA256()
        var first = true
        let newline: UInt8 = 0x0A
        @inline(__always)
        func feed(_ line: String) {
            if !first {
                withUnsafeBytes(of: newline) { hash.update(bufferPointer: $0) }
            }
            first = false
            var copy = line
            copy.withUTF8 { hash.update(bufferPointer: UnsafeRawBufferPointer($0)) }
        }
        for line in header { feed(line) }
        for line in frameLines { feed(line) }
        return hexString(hash.finalize())
    }

    package static func linksFingerprint(of snapshot: Snapshot, method selection: SequenceAims.Method? = nil,
                                         parameters: SequenceAims.Parameters? = nil) -> String {
        let method = selection ?? Self.method(for: snapshot.input.controls)
        let parameters = parameters ?? Self.parameters(for: method)
        let input = snapshot.input
        var header = ["links \(method.rawValue) \(digest(of: parameters)) \(SequenceDescriptor.version)"]
        if let brackets = bracketNames(input.frames, input.confirmedBracketMembers, method) {
            header.append("brackets \(jsonText(brackets))")
        }
        let frames = input.frames
        let count = frames.count
        var frameLines = [String](repeating: "", count: count)
        @Sendable @inline(__always)
        func buildLine(_ index: Int) -> String {
            let frame = frames[index]
            let identity = snapshot.identities[frame.url] ?? Identity(frame, stamp: nil)
            let content = identity.stamp.map { "stamp \($0.inode) \($0.size) \($0.modified) \($0.changed)" }
                ?? identity.sha256.map { "sha \($0)" } ?? "missing"
            let key = "\(identity.fileName) \(identity.byteCount) \(content)"
            if !snapshot.failed.contains(frame.url), input.analyses[frame.url] != nil {
                let d = input.descriptors[frame.url].map { digest(of: $0, readsNoise: false) } ?? "none"
                return "frame \(key) \(d)"
            } else {
                return "frame \(key) failed"
            }
        }
        if count >= 8 {
            frameLines.withUnsafeMutableBufferPointer { buf in
                let out = HashWrite(ptr: buf.baseAddress!)
                DispatchQueue.concurrentPerform(iterations: count) { index in
                    out.store(buildLine(index), at: index)
                }
            }
        } else {
            for index in 0..<count { frameLines[index] = buildLine(index) }
        }
        return hashLines(header, frameLines)
    }

    package static func decide(_ snapshot: Snapshot, aims resolved: [URL: PrintAim],
                               method: SequenceAims.Method, parameters: SequenceAims.Parameters) -> Decision {
        let input = snapshot.input
        var aims: [URL: PrintAim] = [:], failed: Set<URL> = []
        var members: [Record.Member] = []
        for frame in input.frames {
            let analysis = snapshot.failed.contains(frame.url) ? nil : input.analyses[frame.url]
            let aim = analysis.map { resolved[frame.url] ?? ownAim($0) } ?? PrintAim()
            aims[frame.url] = aim
            if analysis == nil { failed.insert(frame.url) }
            let identity = snapshot.identities[frame.url] ?? Identity(frame, stamp: nil)
            members.append(Record.Member(identity, analysisVersion: analysis?.version,
                                         initial: analysis.map(AutoPrint.levelStops), aim: aim,
                                         status: analysis == nil ? .failed : .measured))
        }
        let controls = readsStock(method) ? Record.Controls(stockID: input.stock.id, stockDigest: snapshot.stockDigest,
                                                            roll: input.controls,
                                                            frames: ownControls(input.frames, input.frameControls, method: method),
                                                            frameStockDigests: method.usesDetailPrior || (method.readsFrameStocks && !snapshot.frameStockDigests.isEmpty)
                                                                ? names(input.frames, snapshot.frameStockDigests) : nil,
                                                            confirmedBracketMembers: bracketNames(input.frames, input.confirmedBracketMembers, method)) : nil
        var record = Record(method: method, parameters: digest(of: parameters),
                            revision: revision(of: snapshot, method: method, parameters: parameters),
                            controls: controls, frames: members)
        record.decisionVersion = version(for: method)
        return Decision(aims: aims, failed: failed, record: record)
    }

    public static func restored(_ record: Record, frames: [Frame], identities: [URL: Identity],
                                stockDigest: String?, controls: RollControls, frameControls: [URL: FrameControls],
                                frameStockDigests: [URL: String] = [:],
                                confirmedBracketMembers: Set<URL> = [],
                                method selection: SequenceAims.Method? = nil, parameters: SequenceAims.Parameters? = nil) -> Decision? {
        let method = selection ?? Self.method(for: controls)
        let parameters = parameters ?? Self.parameters(for: method)
        guard record.decisionVersion == version(for: method), record.method == method,
              !readsParameters(method) || record.parameters == digest(of: parameters),
              record.frames.count >= frames.count,
              Set(record.frames.map(\.fileName)).count == record.frames.count else { return nil }
        var keptRecord = record
        if readsStock(method) {
            let names = Set(frames.map { $0.url.lastPathComponent })
            guard let kept = record.controls, kept.stockDigest == stockDigest, kept.roll == controls,
                  kept.frames.filter({ names.contains($0.key) }) == ownControls(frames, frameControls, method: method),
                  (kept.confirmedBracketMembers ?? []).filter(names.contains) == (bracketNames(frames, confirmedBracketMembers, method) ?? []),
                  !method.readsFrameStocks || (kept.frameStockDigests ?? [:]).filter({ names.contains($0.key) })
                    == Self.names(frames, frameStockDigests) else { return nil }
            keptRecord.controls?.frames = kept.frames.filter { names.contains($0.key) }
            keptRecord.controls?.frameStockDigests = kept.frameStockDigests?.filter { names.contains($0.key) }
            keptRecord.controls?.confirmedBracketMembers = bracketNames(frames, confirmedBracketMembers, method)
        }
        var aims: [URL: PrintAim] = [:], failed: Set<URL> = []
        var members = record.frames.makeIterator(), retained: [Record.Member] = []
        for frame in frames {
            var member = members.next()
            while let next = member, next.fileName != frame.url.lastPathComponent { member = members.next() }
            guard let member, let now = identities[frame.url], member.identity.matches(now),
                  member.status == .failed || member.analysisVersion == ExposureAnalysis.currentVersion else { return nil }
            retained.append(member)
            aims[frame.url] = member.aim
            if member.status == .failed { failed.insert(frame.url) }
        }
        keptRecord.frames = retained
        return Decision(aims: aims, failed: failed, record: keptRecord)
    }

    public struct Arrival: Sendable {
        public var identity: Identity
        public var analysis: ExposureAnalysis?

        public init(identity: Identity, analysis: ExposureAnalysis?) {
            self.identity = identity
            self.analysis = analysis
        }
    }

    public static func admitting(_ arrivals: [URL: Arrival], into decision: Decision, frames: [Frame],
                                 frameControls: [URL: FrameControls] = [:], frameStockDigests: [URL: String] = [:],
                                 confirmedBracketMembers: Set<URL> = []) -> Decision? {
        let kept = Dictionary(decision.record.frames.map { ($0.fileName, $0) }, uniquingKeysWith: { first, _ in first })
        var aims: [URL: PrintAim] = [:], failed: Set<URL> = [], members: [Record.Member] = []
        for frame in frames {
            if let arrival = arrivals[frame.url] {
                let aim = arrival.analysis.map(ownAim) ?? PrintAim()
                aims[frame.url] = aim
                if arrival.analysis == nil { failed.insert(frame.url) }
                members.append(Record.Member(arrival.identity, analysisVersion: arrival.analysis?.version,
                                             initial: arrival.analysis.map(AutoPrint.levelStops), aim: aim,
                                             status: arrival.analysis == nil ? .failed : .measured))
            } else if let aim = decision.aims[frame.url], let member = kept[frame.url.lastPathComponent] {
                aims[frame.url] = aim
                if decision.failed.contains(frame.url) { failed.insert(frame.url) }
                members.append(member)
            } else {
                return nil
            }
        }
        var record = decision.record
        record.frames = members
        if var controls = record.controls {
            let arrived = frames.filter { arrivals[$0.url] != nil }
            for (name, own) in ownControls(arrived, frameControls, method: record.method) { controls.frames[name] = own }
            if record.method.readsFrameStocks {
                var digests = controls.frameStockDigests ?? [:]
                for (name, digest) in names(arrived, frameStockDigests) { digests[name] = digest }
                controls.frameStockDigests = digests.isEmpty && !record.method.usesDetailPrior ? nil : digests
            }
            let brackets = Set(controls.confirmedBracketMembers ?? []).union(bracketNames(arrived, confirmedBracketMembers, record.method) ?? [])
            controls.confirmedBracketMembers = brackets.isEmpty ? nil : frames.map(\.url.lastPathComponent).filter(brackets.contains)
            record.controls = controls
        }
        return Decision(aims: aims, failed: failed, record: record)
    }

    public static func revision(of snapshot: Snapshot, method: SequenceAims.Method,
                                parameters: SequenceAims.Parameters) -> String {
        let input = snapshot.input
        var header = ["camera.argent.auto-decision \(version(for: method))", "method \(method.rawValue)"]
        if readsParameters(method) { header[1] += " parameters \(digest(of: parameters))" }
        let stock = readsStock(method), descriptors = readsDescriptors(method)
        let readsNoise = method.usesDetailPrior
        let readsFrameStocks = method.readsFrameStocks
        if stock { header.append("stock \(snapshot.stockDigest) roll \(jsonText(input.controls))") }
        if readsFrameStocks { header.append("descriptor-version \(SequenceDescriptor.version)") }
        if let brackets = bracketNames(input.frames, input.confirmedBracketMembers, method) { header.append("confirmed brackets \(jsonText(brackets))") }
        let own = ownControls(input.frames, input.frameControls, method: method)
        let frames = input.frames
        let count = frames.count
        var frameLines = [String](repeating: "", count: count)
        @Sendable @inline(__always)
        func buildLine(_ index: Int) -> String {
            let frame = frames[index]
            let identity = snapshot.identities[frame.url] ?? Identity(frame, stamp: nil)
            var line = "frame \(identity.fingerprint)"
            if !snapshot.failed.contains(frame.url), let analysis = input.analyses[frame.url] {
                line += " analysis \(sha256(jsonData(analysis)))"
                if descriptors { line += " descriptor \(input.descriptors[frame.url].map { digest(of: $0, readsNoise: readsNoise) } ?? "none")" }
            } else {
                line += " failed"
            }
            if stock, let controls = own[identity.fileName] { line += " own \(jsonText(controls))" }
            if readsFrameStocks, let digest = snapshot.frameStockDigests[frame.url] { line += " stock \(digest)" }
            return line
        }
        if count >= 8 {
            frameLines.withUnsafeMutableBufferPointer { buf in
                let out = HashWrite(ptr: buf.baseAddress!)
                DispatchQueue.concurrentPerform(iterations: count) { index in
                    out.store(buildLine(index), at: index)
                }
            }
        } else {
            for index in 0..<count { frameLines[index] = buildLine(index) }
        }
        return hashLines(header, frameLines)
    }

    public static func digest(of parameters: SequenceAims.Parameters) -> String { sha256(jsonData(parameters)) }

    private static let hexDigits: [UInt8] = Array("0123456789abcdef".utf8)

    private static func hexString(_ digest: SHA256.Digest) -> String {
        var out = [UInt8](repeating: 0, count: 64)
        var i = 0
        for byte in digest {
            out[i] = hexDigits[Int(byte >> 4)]
            out[i &+ 1] = hexDigits[Int(byte & 0x0F)]
            i &+= 2
        }
        return String(decoding: out, as: UTF8.self)
    }

    private static func digest(of descriptor: SequenceDescriptor, readsNoise: Bool) -> String {
        var hash = SHA256()
        let dims = (descriptor.width, descriptor.height)
        withUnsafeBytes(of: dims) { hash.update(bufferPointer: $0) }
        descriptor.rgb.withUnsafeBufferPointer { hash.update(bufferPointer: UnsafeRawBufferPointer($0)) }
        descriptor.unclipped.withUnsafeBufferPointer { hash.update(bufferPointer: UnsafeRawBufferPointer($0)) }
        descriptor.detail.withUnsafeBufferPointer { hash.update(bufferPointer: UnsafeRawBufferPointer($0)) }
        if readsNoise, let noise = descriptor.noise {
            let values = (noise.read.x, noise.read.y, noise.read.z, noise.shot.x, noise.shot.y, noise.shot.z)
            withUnsafeBytes(of: values) { hash.update(bufferPointer: $0) }
        }
        return hexString(hash.finalize())
    }

    public static func ownControls(_ frames: [Frame], _ own: [URL: FrameControls],
                                   method: SequenceAims.Method = method) -> [String: FrameControls] {
        names(frames, own.compactMapValues { controls in
            let used = method.usesDetailPrior ? FrameControls(ratedAt: controls.ratedAt, labBalance: controls.labBalance,
                                                         monochromeFilter: controls.monochromeFilter, paperGrade: controls.paperGrade) : controls
            return used.isEmpty ? nil : used
        })
    }

    public static func names<Value>(_ frames: [Frame], _ values: [URL: Value]) -> [String: Value] {
        Dictionary(frames.compactMap { frame in values[frame.url].map { (frame.url.lastPathComponent, $0) } },
                   uniquingKeysWith: { first, _ in first })
    }

    private static func bracketNames(_ frames: [Frame], _ members: Set<URL>, _ method: SequenceAims.Method) -> [String]? {
        guard (method == .sequenceConsistent || method == .hybrid), !members.isEmpty else { return nil }
        let names = frames.filter { members.contains($0.url) }.map(\.url.lastPathComponent)
        return names.isEmpty ? nil : names
    }

    private static func jsonData<T: Encodable>(_ value: T) -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return (try? encoder.encode(value)) ?? Data("unencodable".utf8)
    }

    private static func jsonText<T: Encodable>(_ value: T) -> String { String(decoding: jsonData(value), as: UTF8.self) }

    private static func sha256(_ data: Data) -> String {
        hexString(SHA256.hash(data: data))
    }

    public struct Record: Sendable, Equatable, Codable {
        public static let formatName = "camera.argent.auto-decisions"
        public static let currentVersion = 1

        public var format = Record.formatName
        public var version = Record.currentVersion
        public var decisionVersion = AutoDecisions.version
        public var method: SequenceAims.Method
        public var parameters: String
        public var revision: String
        public var controls: Controls?
        public var frames: [Member]

        public init(method: SequenceAims.Method, parameters: String, revision: String, controls: Controls? = nil,
                    frames: [Member]) {
            self.method = method
            self.parameters = parameters
            self.revision = revision
            self.controls = controls
            self.frames = frames
        }

        public struct Member: Sendable, Equatable, Codable {
            public enum Status: String, Sendable, Codable {
                case measured
                case failed
            }

            public var fileName: String
            public var byteCount: Int
            public var captureDate: Date?
            public var sha256: String?
            public var stamp: SourceStamp?
            public var analysisVersion: String?
            public var initial: Float?
            public var aim: PrintAim
            public var status: Status

            public init(_ identity: Identity, analysisVersion: String?, initial: Float?, aim: PrintAim, status: Status) {
                fileName = identity.fileName
                byteCount = identity.byteCount
                captureDate = identity.captureDate
                sha256 = identity.sha256
                stamp = identity.stamp
                self.analysisVersion = analysisVersion
                self.initial = initial
                self.aim = aim
                self.status = status
            }

            public var identity: Identity {
                Identity(fileName: fileName, byteCount: byteCount, captureDate: captureDate, sha256: sha256, stamp: stamp)
            }
        }

        public struct Controls: Sendable, Equatable, Codable {
            public var stockID: String
            public var stockDigest: String
            public var roll: RollControls
            public var frames: [String: FrameControls]
            public var frameStockDigests: [String: String]?
            public var confirmedBracketMembers: [String]?

            public init(stockID: String, stockDigest: String, roll: RollControls, frames: [String: FrameControls],
                        frameStockDigests: [String: String]? = nil, confirmedBracketMembers: [String]? = nil) {
                self.stockID = stockID
                self.stockDigest = stockDigest
                self.roll = roll
                self.frames = frames
                self.frameStockDigests = frameStockDigests
                self.confirmedBracketMembers = confirmedBracketMembers
            }
        }
    }
}

public struct AutoDecisionStore: Sendable {
    public enum Stored: Sendable, Equatable {
        case none
        case record(AutoDecisions.Record)
        case retired
        case unreadable
        case future(Int)
    }

    private static let retiredMethods: Set<String> = ["sceneColor", "commonPrint", "materialPrint"]

    public let library: URL

    public init(library: URL = RecipeStore.defaultLibrary) {
        self.library = library
    }

    public var folder: URL { library.appendingPathComponent("AutoDecisions/v1", isDirectory: true) }

    public func file(for roll: URL) -> URL {
        let name = SHA256.hash(data: Data(roll.canonicalPath.utf8)).map { String(format: "%02x", $0) }.joined()
        return folder.appendingPathComponent(name).appendingPathExtension("json")
    }

    public func stored(for roll: URL) -> Stored {
        let data: Data
        do {
            data = try Data(contentsOf: file(for: roll))
        } catch CocoaError.fileReadNoSuchFile {
            return .none
        } catch {
            return .unreadable
        }
        struct Header: Decodable { var format: String; var version: Int }
        guard let header = try? JSONDecoder().decode(Header.self, from: data), header.format == AutoDecisions.Record.formatName
        else { return .unreadable }
        guard header.version <= AutoDecisions.Record.currentVersion else { return .future(header.version) }
        if let record = try? JSONDecoder().decode(AutoDecisions.Record.self, from: data), record.version >= 1,
           record.revision.count == 64, record.revision.allSatisfy(\.isHexDigit) {
            return .record(record)
        }
        struct RetiredRecord: Decodable {
            var format: String
            var version: Int
            var decisionVersion: String
            var method: String
            var parameters: String
            var controls: AutoDecisions.Record.Controls?
            var frames: [AutoDecisions.Record.Member]
            var revision: String
        }
        if let retired = try? JSONDecoder().decode(RetiredRecord.self, from: data),
           retired.format == AutoDecisions.Record.formatName, retired.version >= 1,
           Self.retiredMethods.contains(retired.method),
           retired.revision.count == 64, retired.revision.allSatisfy(\.isHexDigit) {
            return .retired
        }
        return .unreadable
    }

    public func record(for roll: URL) -> AutoDecisions.Record? {
        if case .record(let record) = stored(for: roll) { return record }
        return nil
    }

    @discardableResult
    public func save(_ record: AutoDecisions.Record, for roll: URL) throws -> Bool {
        switch stored(for: roll) {
        case .unreadable, .future: return false
        case .none, .record, .retired: break
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(record)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try data.write(to: file(for: roll), options: .atomic)
        return true
    }
}
