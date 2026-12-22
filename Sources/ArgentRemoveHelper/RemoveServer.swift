import ArgentCore
import Darwin
import Foundation

protocol RemovalModel: AnyObject, Sendable {
    var engine: String { get }
    var weights: String { get }
    func needsPreparation() -> Bool
    func prepare(progress: @escaping @Sendable (Double) -> Void) async throws
    func load() async throws
    func isWarm(width: Int, height: Int) async -> Bool
    func warm(width: Int, height: Int, progress: @escaping @Sendable (Double) -> Void) async throws
    func run(_ job: RemovalFolder.Job, image: [UInt8], mask: [UInt8], step: @escaping (Int) async throws -> Void) async throws
        -> (picture: [UInt8], attention: [UInt8])
}

struct RefusedJob: Error {
    let why: String
}

struct CancelledJob: Error {}

private final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isSet: Bool { lock.withLock { value } }
    func set() { lock.withLock { value = true } }
}

final class RemoveServer: @unchecked Sendable {
    struct Options {
        var root: URL
        var beat: TimeInterval = RemovalFolder.beatInterval
        /// The longest it goes without a look of its own at what the folder asks. An event of the folder brings one at once.
        var poll: TimeInterval = 0.25
        var stale: TimeInterval = 30
        var idle: TimeInterval = 600
    }

    private let options: Options
    private let model: any RemovalModel
    private let jobs: URL
    private let lock = NSLock()
    private var state: RemovalFolder.Engine.State = .idle
    private var preparing: Double?
    private var current: String?
    private var queue: [String] = []
    private var leaving = false
    private var told = Date.distantPast
    private var known = Set<String>()
    private var refusal: String?
    private var active = RemoveServer.awake
    private var prepared: FileIdentity?
    private var seen: FileIdentity?
    private var cutShort: RemovalFolder.Prepare?
    private var scanned = -Double.infinity
    private var bell: RemovalBell!
    private let parent = getppid()
    private let wishAtStart: (word: String?, identity: FileIdentity?)

    init(options: Options, model: any RemovalModel) {
        self.options = options
        self.model = model
        jobs = options.root.appendingPathComponent(RemovalFolder.jobsFolder, isDirectory: true)
        wishAtStart = Self.want(in: options.root)
        seen = wishAtStart.identity
    }

    /// Time awake, so that a Mac that slept for an hour has not left a model unused for one.
    private static var awake: TimeInterval { ProcessInfo.processInfo.systemUptime }

    func serve() async -> Never {
        try? FileManager.default.createDirectory(at: jobs, withIntermediateDirectories: true)
        for name in (try? FileManager.default.contentsOfDirectory(atPath: options.root.path)) ?? []
        where name.hasPrefix(".\(RemovalFolder.engineFile).tmp-") {
            try? FileManager.default.removeItem(at: options.root.appendingPathComponent(name))
        }
        tell()
        bell = RemovalBell { [self] in look() }
        bell.watch(options.root)
        bell.watch(jobs)
        bell.watch(exitOf: parent)
        bell.ring(every: min(options.poll, options.beat))
        say("\(model.engine) serves \(options.root.path) (pid \(getpid())), idle")
        arrivals(first: true)
        while true {
            arrivals()
            let wish = Self.want(in: options.root)
            if wish.identity != seen {
                seen = wish.identity
                active = Self.awake
            }
            if lock.withLock({ state }) == .idle, refusal == nil, wish.word == RemovalFolder.Want.loaded.rawValue || !lock.withLock({ queue.isEmpty }) {
                await load()
                continue
            }
            if let refusal {
                for name in lock.withLock({ () -> [String] in defer { queue = [] }; return queue }) { status(name, .failed, error: refusal) }
            }
            if lock.withLock({ state }) == .ready {
                if let next = lock.withLock({ queue.isEmpty ? nil : queue.removeFirst() }) {
                    await run(next)
                    continue
                }
                if await prepareAhead() { continue }
            }
            if options.idle > 0, Self.awake - active > options.idle {
                leave("nothing asked for \(Int(options.idle)) s: unloaded")
            }
            await bell.wait(atMost: options.poll)
        }
    }

    private func load() async {
        let began = Date()
        do {
            if model.needsPreparation() {
                become(.preparing, 0)
                let started = Date()
                try await model.prepare { [weak self] fraction in self?.progress(fraction) }
                say("prepared in \(Self.seconds(since: started))\(Self.footprint())")
            }
            become(.loading)
            try await model.load()
        } catch {
            let why = "The model did not load: \(Self.reason(error))"
            say(why)
            refusal = why
            become(.idle)
            return
        }
        active = Self.awake
        become(.ready)
        say("loaded in \(Self.seconds(since: began))\(Self.footprint())")
    }

    private func announced() -> (size: RemovalFolder.Prepare?, identity: FileIdentity)? {
        let file = options.root.appendingPathComponent(RemovalFolder.prepareFile)
        guard let identity = FileIdentity(file) else { return nil }
        let size = (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode(RemovalFolder.Prepare.self, from: $0) }
        return (size, identity)
    }

    /// What a compile ahead would be for if it began now: the first job's size, else the newest one announced.
    private func wanted() -> RemovalFolder.Prepare? {
        if let next = lock.withLock({ queue.first }),
           let data = try? Data(contentsOf: jobs.appendingPathComponent(next).appendingPathComponent(RemovalFolder.jobFile)),
           let job = try? JSONDecoder().decode(RemovalFolder.Job.self, from: data) {
            return RemovalFolder.Prepare(width: job.width, height: job.height)
        }
        return announced()?.size
    }

    /// A model may take a size for its own at the start of a compile that then did not end.
    private func isWarm(_ size: RemovalFolder.Prepare) async -> Bool {
        guard size != cutShort else { return false }
        return await model.isWarm(width: size.width, height: size.height)
    }

    private func prepareAhead() async -> Bool {
        guard let asked = announced(), asked.identity != prepared else { return false }
        prepared = asked.identity
        guard let size = asked.size, Self.isWorkingSize(size.width, size.height) else { return false }
        active = Self.awake
        defer { active = Self.awake }
        guard await !isWarm(size) else { return true }
        let started = Date()
        // With no fraction: the model knows of none between the start and the end.
        become(.preparing)
        let compiled = Flag()
        let compile = Task { [self] in
            defer {
                compiled.set()
                bell.ring()
            }
            try await model.warm(width: size.width, height: size.height) { _ in }
        }
        var stopped: Date?
        while !compiled.isSet {
            await bell.wait(atMost: options.poll)
            arrivals()
            if stopped == nil, let wanted = wanted(), wanted != size {
                stopped = Date()
                compile.cancel()
            }
        }
        do {
            try await compile.value
            cutShort = nil
            say("compiled for \(size.width) x \(size.height) in \(Self.seconds(since: started))\(Self.footprint())")
        } catch is CancellationError where stopped != nil {
            cutShort = size
            say("compiling for \(size.width) x \(size.height) stopped \(Self.seconds(since: stopped!)) after another size was wanted")
        } catch {
            leave("compiling for \(size.width) x \(size.height) failed: \(Self.reason(error)); unloaded, for the model may not be whole")
        }
        become(.ready)
        return true
    }

    private func run(_ name: String) async {
        let folder = jobs.appendingPathComponent(name, isDirectory: true)
        let job: RemovalFolder.Job
        do {
            job = try JSONDecoder().decode(RemovalFolder.Job.self, from: Data(contentsOf: folder.appendingPathComponent(RemovalFolder.jobFile)))
        } catch {
            status(name, .failed, error: "job.json cannot be read: \(Self.reason(error))")
            return
        }
        if FileManager.default.fileExists(atPath: folder.appendingPathComponent(RemovalFolder.cancelFile).path) {
            status(name, .cancelled)
            return
        }
        let began = Date(), steps = job.steps
        let size = "\(job.width) x \(job.height), \(steps) steps at \(job.guidance)"
        lock.withLock { current = name }
        defer {
            lock.withLock { current = nil }
            active = Self.awake
        }
        let warm = await isWarm(RemovalFolder.Prepare(width: job.width, height: job.height))
        become(warm ? .running : .preparing)
        var firstStep: Date?, lastStep: Date?
        let step: (Int) async throws -> Void = { [self] done in
            if done > 0 { become(.running) }
            if done == 1 { firstStep = Date() }
            if done == steps { lastStep = Date() }
            let written = status(name, .running, step: done, steps: steps)
            if lock.withLock({ !queue.isEmpty }) || Self.awake - scanned > options.poll { arrivals() }
            if !written || FileManager.default.fileExists(atPath: folder.appendingPathComponent(RemovalFolder.cancelFile).path) {
                throw CancelledJob()
            }
        }
        do {
            try await step(0)
            guard Self.isWorkingSize(job.width, job.height), (1...100).contains(job.steps), job.guidance.isFinite, job.guidance >= 1 else {
                throw RefusedJob(why: "a job is a working size, multiples of \(RemovalPatch.sideMultiple), 1 to 100 steps at a guidance of 1 or more")
            }
            let isRaw = FileManager.default.fileExists(atPath: folder.appendingPathComponent(RemovalFolder.rawImageFile).path)
            let image: [UInt8], mask: [UInt8]
            if isRaw {
                guard let colours = try? Data(contentsOf: folder.appendingPathComponent(RemovalFolder.rawImageFile)),
                      let greys = try? Data(contentsOf: folder.appendingPathComponent(RemovalFolder.rawMaskFile)),
                      colours.count == job.width * job.height * 3, greys.count == job.width * job.height else {
                    throw RefusedJob(why: "\(RemovalFolder.rawImageFile) and \(RemovalFolder.rawMaskFile) are not of the job's size")
                }
                (image, mask) = ([UInt8](colours), [UInt8](greys))
            } else {
                guard let colours = Pictures.pixels(of: folder.appendingPathComponent(RemovalFolder.imageFile), width: job.width, height: job.height, channels: 3),
                      let greys = Pictures.pixels(of: folder.appendingPathComponent(RemovalFolder.maskFile), width: job.width, height: job.height, channels: 1) else {
                    throw RefusedJob(why: "image.png and mask.png are not 8-bit PNGs of the job's size")
                }
                (image, mask) = (colours, greys)
            }
            let drawn = try await model.run(job, image: image, mask: mask, step: step)
            do {
                if isRaw {
                    try Self.place(Data(drawn.picture), at: folder.appendingPathComponent(RemovalFolder.rawOutputFile))
                    try Self.place(Data(drawn.attention), at: folder.appendingPathComponent(RemovalFolder.rawAttentionFile))
                } else {
                    try Self.place(try Pictures.png(drawn.picture, width: job.width, height: job.height, channels: 3),
                                   at: folder.appendingPathComponent(RemovalFolder.outputFile))
                    try Self.place(try Pictures.png(drawn.attention, width: job.width, height: job.height, channels: 1),
                                   at: folder.appendingPathComponent(RemovalFolder.attentionFile))
                }
            } catch {
                if FileManager.default.fileExists(atPath: folder.appendingPathComponent(RemovalFolder.cancelFile).path)
                    || !FileManager.default.fileExists(atPath: folder.path) {
                    throw CancelledJob()
                }
                let why = Self.reason(error)
                status(name, .failed, error: why)
                say("\(name): \(size), could not write the result: \(why)")
                become(.ready)
                return
            }
            cutShort = nil
            guard status(name, .done) else { throw CancelledJob() }
            let phases = [firstStep.map { "first step at \(String(format: "%.2f", $0.timeIntervalSince(began)))" },
                          lastStep.map { "last at \(String(format: "%.2f", $0.timeIntervalSince(began)))" }].compactMap { $0 }
            say("\(name): \(size)\(warm ? "" : ", a new size"), done in \(Self.seconds(since: began)) (\(phases.joined(separator: ", ")))"
                + Self.footprint())
        } catch is CancelledJob {
            status(name, .cancelled)
            say("\(name): \(size), cancelled after \(Self.seconds(since: began))")
        } catch let refused as RefusedJob {
            status(name, .failed, error: refused.why)
            say("\(name): refused: \(refused.why)")
        } catch {
            status(name, .failed, error: Self.reason(error))
            lock.withLock { current = nil }
            leave("\(name): failed: \(Self.reason(error)); unloaded, for the model may not be whole")
        }
        become(.ready)
    }

    private func say(_ text: String) {
        let stamp = Date().formatted(.dateTime.hour(.twoDigits(amPM: .omitted)).minute(.twoDigits).second(.twoDigits))
        FileHandle.standardError.write(Data("\(stamp) \(text)\n".utf8))
    }

    private func tell(last: Bool = false) {
        lock.withLock {
            if leaving && !last { return }
            let engine = RemovalFolder.Engine(state: last ? .idle : state, preparing: !last && state == .preparing ? preparing : nil,
                                              engine: model.engine, weights: model.weights, pid: getpid(), beat: Date().timeIntervalSince1970)
            if let data = try? JSONEncoder().encode(engine) {
                try? Self.place(data, at: options.root.appendingPathComponent(RemovalFolder.engineFile))
            }
            told = Date()
        }
    }

    private func become(_ state: RemovalFolder.Engine.State, _ preparing: Double? = nil) {
        let changed = lock.withLock { () -> Bool in
            defer { self.state = state; self.preparing = preparing }
            return self.state != state || self.preparing != preparing
        }
        if changed { tell() }
    }

    private func progress(_ fraction: Double) {
        let due = lock.withLock { () -> Bool in
            preparing = min(max(fraction, 0), 1)
            return -told.timeIntervalSinceNow >= 0.1
        }
        if due { tell() }
    }

    @discardableResult
    private func status(_ name: String, _ state: RemovalFolder.Status.State, step: Int? = nil, steps: Int? = nil, error: String? = nil,
                        forced: Bool = false) -> Bool {
        lock.withLock {
            if leaving && !forced { return false }
            guard let data = try? JSONEncoder().encode(RemovalFolder.Status(state: state, step: step, steps: steps, error: error)) else { return false }
            return (try? Self.place(data, at: jobs.appendingPathComponent(name).appendingPathComponent(RemovalFolder.statusFile))) != nil
        }
    }

    private func arrivals(first: Bool = false) {
        scanned = Self.awake
        let names = (try? FileManager.default.contentsOfDirectory(atPath: jobs.path)) ?? []
        var came: [(when: Int, name: String)] = []
        for name in names where !name.hasPrefix(".") && !known.contains(name) {
            var info = stat()
            guard stat(jobs.appendingPathComponent(name).appendingPathComponent(RemovalFolder.jobFile).path, &info) == 0 else { continue }
            came.append((info.st_mtimespec.tv_sec * 1_000_000_000 + info.st_mtimespec.tv_nsec, name))
        }
        for (when, name) in came.sorted(by: { ($0.when, $0.name) < ($1.when, $1.name) }) {
            known.insert(name)
            take(name, when: when, first: first)
        }
        let waiting = lock.withLock { queue }
        for name in waiting {
            let folder = jobs.appendingPathComponent(name, isDirectory: true)
            if FileManager.default.fileExists(atPath: folder.appendingPathComponent(RemovalFolder.cancelFile).path) {
                lock.withLock { queue.removeAll { $0 == name } }
                status(name, .cancelled)
            } else if !FileManager.default.fileExists(atPath: folder.path) {
                lock.withLock { queue.removeAll { $0 == name } }
            }
        }
        known.formIntersection(names)
    }

    private func take(_ name: String, when: Int, first: Bool) {
        let folder = jobs.appendingPathComponent(name, isDirectory: true)
        if let data = try? Data(contentsOf: folder.appendingPathComponent(RemovalFolder.statusFile)) {
            if let left = try? JSONDecoder().decode(RemovalFolder.Status.self, from: data), left.state == .queued || left.state == .running {
                status(name, .failed, error: "the engine stopped during this job")
            }
            return
        }
        if first, Date().timeIntervalSince1970 - Double(when) / 1e9 > options.stale {
            status(name, .failed, error: "left from an earlier session")
            return
        }
        if FileManager.default.fileExists(atPath: folder.appendingPathComponent(RemovalFolder.cancelFile).path) {
            status(name, .cancelled)
            return
        }
        let behind = lock.withLock { current != nil || !queue.isEmpty }
        if behind { status(name, .queued) }
        lock.withLock { queue.append(name) }
    }

    private func look() {
        let wish = Self.want(in: options.root)
        if wish.word == RemovalFolder.Want.unloaded.rawValue, wish.identity != wishAtStart.identity || wishAtStart.word != wish.word {
            leave("unloaded")
        }
        // A parent already gone at the start is launchd in its place.
        if parent == 1 || getppid() != parent { leave("the app has gone: unloaded") }
        if lock.withLock({ -told.timeIntervalSinceNow }) >= options.beat { tell() }
    }

    private func leave(_ why: String) -> Never {
        let names = lock.withLock { () -> [String]? in
            if leaving { return nil }
            leaving = true
            return [current].compactMap { $0 } + queue
        }
        guard let names else { while true { Thread.sleep(forTimeInterval: 60) } }
        for name in names { status(name, .failed, error: "the engine was unloaded", forced: true) }
        tell(last: true)
        say("\(why)\(Self.footprint())")
        _exit(0)
    }

    struct FileIdentity: Equatable {
        let inode: UInt64
        let modified: Int

        init?(_ url: URL) {
            var info = stat()
            guard stat(url.path, &info) == 0 else { return nil }
            inode = info.st_ino
            modified = info.st_mtimespec.tv_sec * 1_000_000_000 + info.st_mtimespec.tv_nsec
        }
    }

    static func want(in root: URL) -> (word: String?, identity: FileIdentity?) {
        let file = root.appendingPathComponent(RemovalFolder.wantFile)
        let identity = FileIdentity(file)
        let word = (try? String(contentsOf: file, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (word, identity)
    }

    static func isWorkingSize(_ width: Int, _ height: Int) -> Bool {
        let multiple = RemovalPatch.sideMultiple
        return PatchRef.sideRange.contains(width) && PatchRef.sideRange.contains(height) && width.isMultiple(of: multiple) && height.isMultiple(of: multiple)
    }

    static func place(_ data: Data, at url: URL) throws {
        let temporary = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).tmp-\(getpid())-\(UUID().uuidString)")
        try data.write(to: temporary)
        guard rename(temporary.path, url.path) == 0 else {
            let code = errno
            try? FileManager.default.removeItem(at: temporary)
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
    }

    static func reason(_ error: any Error) -> String {
        if let error = error as? ObjectClearError { return error.description }
        if let error = error as? RefusedJob { return error.why }
        return error.localizedDescription
    }

    static func seconds(since date: Date) -> String {
        String(format: "%.2f s", -date.timeIntervalSinceNow)
    }

    static func footprint() -> String {
        guard let usage = Self.usage() else { return "" }
        var resources = rusage()
        getrusage(RUSAGE_SELF, &resources)
        return String(format: ", footprint %.2f GB, peak %.2f GB, most resident %.2f GB", Double(usage.now) / 1e9, Double(usage.peak) / 1e9,
                      Double(resources.ru_maxrss) / 1e9)
    }

    static func usage() -> (now: UInt64, peak: UInt64)? {
        var info = rusage_info_v4()
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0) }
        }
        guard result == 0 else { return nil }
        return (info.ri_phys_footprint, info.ri_lifetime_max_phys_footprint)
    }
}
