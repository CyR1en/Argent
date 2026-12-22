import Darwin
import Foundation
import os

public enum DecoderRoute: String, Sendable, CaseIterable {
    case raw9
    case inHouse = "inhouse"
    case apple
}

public enum DecoderChoice: String, Sendable, Codable {
    case inHouse = "in-house"
    case apple
    case raw9

    public static let inHouseISOLimit = 3200

    public var decoderVersion: String {
        switch self {
        case .inHouse: return InHouseDecoder.version
        case .apple: return AppleRawDecoder.pinnedDecoderVersion
        case .raw9: return AppleRawDecoder.learnedDecoderVersion
        }
    }

    public static func of(_ url: URL, route: DecoderRoute = .raw9) -> DecoderChoice {
        (try? read(url, route: route)) ?? .apple
    }

    static func read(_ url: URL, route: DecoderRoute = .raw9) throws -> DecoderChoice {
        switch route {
        case .apple:
            return .apple
        case .raw9:
            let layout: ARWLayout
            do {
                layout = try ARWLayout.read(from: url)
            } catch let error where error is CocoaError || error is POSIXError {
                throw DecodeError.unreadable(url, "\(error)")
            } catch {
                return .apple
            }
            return BodyProfile.named(layout.model)?.mode(for: layout)?.learned == true ? .raw9 : .apple
        case .inHouse:
            do {
                guard let iso = try InHouseDecoder.check(url).info.iso else { return .apple }
                return inHouse(iso: iso) ? .inHouse : .apple
            } catch InHouseDecodeError.unreadable(let url, let why) {
                throw InHouseDecodeError.unreadable(url, why)
            } catch {
                return .apple
            }
        }
    }

    public static func of(_ frame: LinearFrame) -> DecoderChoice { of(decoderVersion: frame.decoderVersion) }

    public static func of(decoderVersion: String) -> DecoderChoice {
        switch decoderVersion {
        case InHouseDecoder.version: return .inHouse
        case AppleRawDecoder.learnedDecoderVersion: return .raw9
        default: return .apple
        }
    }

    public static func inHouse(iso: Int) -> Bool { iso > 0 && iso <= inHouseISOLimit }
}

public final class DecoderChoices: @unchecked Sendable {
    public let route: DecoderRoute
    private let lock = NSLock()
    private var known: [String: Known] = [:]
    private struct Known {
        var source: Stamp
        var choice: DecoderChoice
        var readback: DecodeReadback?
    }
    private var failed: [String: Stamp] = [:]
    private var inHouseAvailable = true
    private var refused: [String: (error: any Error, times: Int)] = [:]

    public static let environmentKey = "ARGENT_DECODER"
    public static let defaultsKey = "ArgentDecoder"

    public static var requestedRoute: DecoderRoute {
        route(named: ProcessInfo.processInfo.environment[environmentKey] ?? UserDefaults.standard.string(forKey: defaultsKey))
    }

    public static func route(named name: String?) -> DecoderRoute {
        switch name?.lowercased() {
        case "apple", "raw8": return .apple
        case "inhouse", "in-house": return .inHouse
        default: return .raw9
        }
    }

    public init(route: DecoderRoute = DecoderChoices.requestedRoute) {
        self.route = route
    }

    public func choice(for url: URL) -> DecoderChoice {
        (try? readChoice(for: url)) ?? .apple
    }

    private var inHouseLost: Bool { route == .inHouse && lock.withLock { !inHouseAvailable } }

    func readChoice(for url: URL) throws -> DecoderChoice {
        if route == .apple || inHouseLost { return .apple }
        let path = url.path
        guard let stamp = Self.stamp(path) else { return try DecoderChoice.read(url, route: route) }
        if let choice: DecoderChoice = lock.withLock({
            guard failed[path] != stamp else { return .apple }
            guard let entry = known[path], entry.source == stamp else { return nil }
            return entry.choice
        }) { return choice }
        let choice = try DecoderChoice.read(url, route: route)
        guard Self.stamp(path) == stamp, !inHouseLost else { return .apple }
        return lock.withLock {
            guard failed[path] != stamp else { return .apple }
            if let entry = known[path], entry.source == stamp { return entry.choice }
            known[path] = Known(source: stamp, choice: choice)
            return choice
        }
    }

    /// File identity and times: a replacement can have the same size and modification date. Status
    /// time is kept only on local volumes; on SMB Apple's mapping can move it without a write.
    struct Stamp: Equatable {
        struct Time: Equatable {
            var seconds: Int
            var nanoseconds: Int
            init(_ time: timespec) {
                seconds = time.tv_sec
                nanoseconds = time.tv_nsec
            }
        }
        var device: dev_t
        var inode: ino_t
        var size: off_t
        var modified: Time
        var changed: Time?
    }

    static func stamp(_ path: String) -> Stamp? {
        var info = stat(), volume = statfs()
        guard stat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
        let local = statfs(path, &volume) == 0 && volume.f_flags & UInt32(MNT_LOCAL) != 0
        return Stamp(device: info.st_dev, inode: info.st_ino, size: info.st_size,
                     modified: Stamp.Time(info.st_mtimespec), changed: local ? Stamp.Time(info.st_ctimespec) : nil)
    }

    func knownReadback(_ url: URL) -> DecodeReadback? {
        let path = url.path
        guard let stamp = Self.stamp(path) else { return nil }
        return lock.withLock {
            guard let entry = known[path], entry.source == stamp else { return nil }
            return entry.readback
        }
    }

    func keepReadback(_ readback: DecodeReadback, for url: URL, readAt stamp: Stamp?) {
        guard let stamp, Self.stamp(url.path) == stamp else { return }
        lock.withLock {
            guard let entry = known[url.path], entry.source == stamp else { return }
            known[url.path]?.readback = readback
        }
    }

    public func decoderVersion(for url: URL) -> String { choice(for: url).decoderVersion }

    func noteFailure(_ url: URL, readAt stamp: Stamp?) {
        guard let stamp, Self.stamp(url.path) == stamp else { return }
        lock.withLock { failed[url.path] = stamp }
    }

    func noteUnavailable() {
        lock.withLock { inHouseAvailable = false }
    }

    func refuseRAW9(_ url: URL, with error: (any Error)? = nil, times: Int = .max) {
        let error = error ?? DecodeError.versionUnsupported(url, version: AppleRawDecoder.learnedDecoderVersion)
        lock.withLock { refused[url.path] = (error, times) }
    }

    func raw9Refusal(_ url: URL) -> (any Error)? {
        lock.withLock {
            guard let refusal = refused[url.path], refusal.times > 0 else { return nil }
            refused[url.path]?.times -= 1
            return refusal.error
        }
    }
}

public final class ChosenDecoder: RawDecoder, @unchecked Sendable {
    public let choices: DecoderChoices
    private let apple: AppleRawDecoder
    private let inHouse: InHouseDecoder?
    private let inHouseSlots: DispatchSemaphore?
    private let keepLock = NSLock()
    private var keeps = true
    public var keepsInHouseBuffers: Bool {
        get { keepLock.withLock { keeps } }
        set { keepLock.withLock { keeps = newValue } }
    }
    private static let log = Logger(subsystem: "camera.argent.Argent", category: "decode")

    public init(gpu: GPU, choices: DecoderChoices, contextPerDecode: Bool = false, inHouseAtOnce: Int? = nil) {
        self.choices = choices
        inHouseSlots = inHouseAtOnce.map { DispatchSemaphore(value: max(1, $0)) }
        apple = AppleRawDecoder(gpu: gpu, contextPerDecode: contextPerDecode)
        if choices.route != .inHouse {
            inHouse = nil
        } else {
            do {
                inHouse = try InHouseDecoder(gpu: gpu)
            } catch {
                Self.log.error("in-house decoder unavailable, every frame goes to Apple's: \(String(describing: error), privacy: .public)")
                choices.noteUnavailable()
                inHouse = nil
            }
        }
    }

    public func decode(_ url: URL, options: DecodeOptions) throws -> LinearFrame {
        try decode(url, options: options, stopped: { false })
    }

    package func decode(_ url: URL, options: DecodeOptions, stopped: () -> Bool) throws -> LinearFrame {
        try autoreleasepool { try decodeNow(url, options: options, stopped: stopped) }
    }

    private func decodeNow(_ url: URL, options: DecodeOptions, stopped: () -> Bool) throws -> LinearFrame {
        try MergedFrameNeedsMerge.refuse(url)
        let choice = try choices.readChoice(for: url)
        if let inHouse, choice == .inHouse {
            let source = DecoderChoices.stamp(url.path)
            do {
                var readback = choices.knownReadback(url)
                let reading = DispatchGroup(), box = ReadbackBox()
                if readback == nil {
                    let stamp = DecoderChoices.stamp(url.path)
                    DispatchQueue.global(qos: .userInitiated).async(group: reading) { [choices] in
                        guard let read = AppleRawDecoder.readback(of: url) else { return }
                        choices.keepReadback(read, for: url, readAt: stamp)
                        box.value = read
                    }
                }
                inHouseSlots?.wait()
                let decoded = Result {
                    try Self.retried(unless: { $0 is InHouseDecodeError }) { try inHouse.decode(url, options: options) }
                }
                if !keepsInHouseBuffers { inHouse.trim() }
                inHouseSlots?.signal()
                let frame = try decoded.get()
                if readback == nil {
                    reading.wait()
                    readback = box.value
                }
                return LinearFrame(image: frame.image, decoderVersion: frame.decoderVersion, scale: frame.scale,
                                   pins: frame.pins, readback: readback, picture: frame.picture)
            } catch {
                if case InHouseDecodeError.unreadable = error { throw error }
                guard error is InHouseDecodeError else { throw error }
                Self.log.error("in-house decode failed, decoding with Apple's: \(String(describing: error), privacy: .public)")
                choices.noteFailure(url, readAt: source)
            }
        }
        inHouse?.trim()
        var classic = options
        classic.appleDecoder = .classic
        if choice == .raw9 {
            let source = DecoderChoices.stamp(url.path)
            var learned = options
            learned.appleDecoder = .learned
            do {
                return try Self.retried(unless: { $0 is DecodeError }) {
                    if let refusal = choices.raw9Refusal(url) { throw refusal }
                    return try apple.decode(url, options: learned, stopped: stopped)
                }
            } catch {
                if case DecodeError.stopped = error { throw error }
                guard Self.readable(url) else { throw DecodeError.unreadable(url, "\(error)") }
                guard error is DecodeError else { throw error }
                Self.log.error("RAW 9 decode failed, decoding with RAW 8: \(String(describing: error), privacy: .public)")
                choices.noteFailure(url, readAt: source)
            }
        }
        return try apple.decode(url, options: classic, stopped: stopped)
    }

    /// `box` of a frame's full-size decode, made without the rest where RAW 9 decodes the frame. Nil where the box is to be cut from
    /// the whole decode: for the other decoders, and once RAW 9 has failed on the file, which is noted as a whole decode's failure is.
    package func decode(_ url: URL, options: DecodeOptions, box: RemovalPatch.Box, stopped: () -> Bool) throws -> DecodedBox? {
        try MergedFrameNeedsMerge.refuse(url)
        guard try choices.readChoice(for: url) == .raw9 else { return nil }
        let source = DecoderChoices.stamp(url.path)
        var learned = options
        learned.appleDecoder = .learned
        do {
            return try Self.retried(unless: { $0 is DecodeError || $0 is RemovalError }) {
                if let refusal = choices.raw9Refusal(url) { throw refusal }
                return try apple.decode(url, options: learned, box: box, stopped: stopped)
            }
        } catch {
            if case DecodeError.stopped = error { throw error }
            guard Self.readable(url) else { throw DecodeError.unreadable(url, "\(error)") }
            guard error is DecodeError else { throw error }
            Self.log.error("RAW 9 decode of a box failed, decoding the frame with RAW 8: \(String(describing: error), privacy: .public)")
            choices.noteFailure(url, readAt: source)
            return nil
        }
    }

    private static func retried<T>(unless isTheFiles: (any Error) -> Bool, _ decode: () throws -> T) throws -> T {
        do {
            return try decode()
        } catch let error where !isTheFiles(error) {
            log.error("decode failed for the machine, trying again: \(String(describing: error), privacy: .public)")
            return try decode()
        }
    }

    static func readable(_ url: URL) -> Bool {
        let descriptor = open(url.path, O_RDONLY)
        guard descriptor >= 0 else { return false }
        close(descriptor)
        return true
    }

    public func trim() {
        inHouse?.trim()
    }

    public var inHouseKeptBytes: Int { inHouse?.keptBytes ?? 0 }

    private final class ReadbackBox: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: DecodeReadback?
        var value: DecodeReadback? {
            get { lock.withLock { stored } }
            set { lock.withLock { stored = newValue } }
        }
    }
}
