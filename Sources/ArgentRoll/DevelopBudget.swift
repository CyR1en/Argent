import ArgentCore
import Foundation

public enum DevelopBudget {
    public static let overrideEnvironmentKey = "ARGENT_DEVELOP_MEMORY_MB"
    public static let overrideDefaultsKey = "ArgentDevelopMemoryMB"

    public enum Choice: String, CaseIterable, Sendable, Equatable, Hashable {
        case `default`
        case gb3 = "3gb"
        case gb4 = "4gb"
        case gb6 = "6gb"

        public var bytes: Int? {
            switch self {
            case .default: nil
            case .gb3: 3000 << 20
            case .gb4: 4000 << 20
            case .gb6: 6000 << 20
            }
        }

        public var title: String {
            switch self {
            case .default: "Default"
            case .gb3: "3 GB"
            case .gb4: "4 GB"
            case .gb6: "6 GB"
            }
        }
    }

    public static func choices(physicalMemory: UInt64 = ProcessInfo.processInfo.physicalMemory) -> [Choice] {
        let quarter = physicalMemory / 4
        return Choice.allCases.filter { choice in
            guard let bytes = choice.bytes else { return true }
            return UInt64(bytes) <= quarter
        }
    }

    public static func effectiveChoice(_ choice: Choice,
                                       physicalMemory: UInt64 = ProcessInfo.processInfo.physicalMemory) -> Choice {
        choices(physicalMemory: physicalMemory).contains(choice) ? choice : .default
    }

    public static func resolve(choice: Choice = .default,
                               environmentOverride: String? = nil,
                               defaultsOverride: Any? = nil,
                               physicalMemory: UInt64 = ProcessInfo.processInfo.physicalMemory) -> Int {
        if let mb = environmentOverride.flatMap(Int.init), mb > 0, mb <= Int.max >> 20 { return mb << 20 }
        if let mb = positiveOverrideMB(defaultsOverride) { return mb << 20 }
        if let bytes = effectiveChoice(choice, physicalMemory: physicalMemory).bytes { return bytes }
        return min(specTarget, Int(min(UInt64(Int.max), physicalMemory / 8)))
    }

    public static func target(choice: Choice = .default,
                              physicalMemory: UInt64 = ProcessInfo.processInfo.physicalMemory,
                              environment: [String: String] = ProcessInfo.processInfo.environment,
                              defaults: UserDefaults = .standard) -> Int {
        resolve(choice: choice,
                environmentOverride: environment[overrideEnvironmentKey],
                defaultsOverride: defaults.object(forKey: overrideDefaultsKey),
                physicalMemory: physicalMemory)
    }

    private static func positiveOverrideMB(_ value: Any?) -> Int? {
        if value is Bool { return nil }
        if let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() { return nil }
        guard let mb = value as? Int, mb > 0, mb <= Int.max >> 20 else { return nil }
        return mb
    }

    public static let specTarget = 2000 << 20
    public static let largeLearnedTileTarget = 3000 << 20
    public static let largeLearnedDecodeTile = 2048

    public static func learnedDecodeTile(forMemoryTarget bytes: Int) -> Int {
        bytes >= largeLearnedTileTarget ? largeLearnedDecodeTile : (RollDeveloper.learnedDecodeTile ?? 1024)
    }
    public static let margin = 150 << 20
    public static let floorReference = 250 << 20
    /// How long the previews stay quiet, no decode or render under way or ended and nothing trimmed,
    /// before the gate reads the floor: Metal gives back what the GPU used 0.1 to 0.25 s after its
    /// release, and a replaced Core Image context its surfaces 0.1 to 0.25 s after, 0.5 s once (measured).
    public static let floorQuiet: TimeInterval = 0.3
    public static let floorWaitLimit: TimeInterval = 2
    public static let pendingWindow: TimeInterval = 0.5
    public static let learnedShowsOver: TimeInterval = 1.5
    /// The longest a frame with none in flight waits for the footprint with its decode to fit: the frame
    /// before it gives its memory back 0.1 to 0.25 s after letting it go (measured).
    public static let loneWait: TimeInterval = 0.3

    public struct Plan: Sendable, Equatable {
        public var framesInFlight: Int
        public var keepsInHouseBuffers: Bool
    }

    public static func plan(for format: OutputSettings.Format, lanes: Int, pictures: Int, allInHouse: Bool) -> Plan {
        let keeps = allInHouse && format != .tiff16
        switch format {
        case .jpeg: return Plan(framesInFlight: lanes + pictures, keepsInHouseBuffers: keeps)
        case .heic, .tiff16: return Plan(framesInFlight: 2, keepsInHouseBuffers: keeps)
        }
    }

    static func appleWorking(tile: Int?) -> Int {
        guard let tile else { return 1400 << 20 }
        let measured = [(512, 158), (768, 212), (832, 275), (896, 317), (960, 341), (1024, 387)]
        return (measured.first { tile <= $0.0 }?.1 ?? 1400) << 20
    }

    static func inHouseWorking(pixels: Int) -> Int { pixels * 87 / 10 }

    static func learnedWorking(tile: Int?) -> Int {
        guard let tile else { return 1080 << 20 }
        let measured = [(768, 530), (1024, 630), (1536, 760), (2048, 850)]
        return (measured.first { tile <= $0.0 }?.1 ?? 1080) << 20
    }

    public static func decodeCost(width: Int, height: Int, decoder: DecoderChoice, tile: Int?, inHouseKept: Int = 0) -> Int {
        let pixels = width * height
        let working: Int
        switch decoder {
        case .apple: working = appleWorking(tile: tile)
        case .raw9: working = learnedWorking(tile: tile)
        case .inHouse: working = max(0, inHouseWorking(pixels: pixels) - inHouseKept)
        }
        return pixels * 8 + working
    }

    public static let mergeBytesPerPixel = 46

    public static func mergeCost(width: Int, height: Int, decoder: DecoderChoice, tile: Int?, inHouseKept: Int = 0) -> Int {
        let pixels = width * height
        return pixels * mergeBytesPerPixel + decodeCost(width: width, height: height, decoder: decoder, tile: tile,
                                                                    inHouseKept: inHouseKept) - pixels * 8
    }

    public static func filmPassesCost(width: Int, height: Int, format: OutputSettings.Format) -> Int {
        let pixels = width * height
        return pixels * 8 + pixels * (format == .tiff16 ? 8 : 4)
    }

    public static let legacyHalationFieldBytes = 46_399_488
    public static let layerHalationFieldBytes = 19_398_656
    public static let legacyGrainTileBytes = (1024 * 1024 + 1021 * 1021) * 8
    public static let structuralGrainBrickBytes = 2 * 288 * 288 * 8

    public static func structuralGrainBytes(stock: Stock, settings: DevelopSettings, width: Int, height: Int,
                                            rendered: (width: Int, height: Int)? = nil) -> Int {
        let frame = rendered ?? (width, height)
        let ways = [((frame.width, frame.height), (width, height)), ((frame.height, frame.width), (height, width))].map { frame, picture in
            FilmRenderer.grainStripBytes(stock: stock, settings: settings, width: frame.0, height: frame.1, picture: picture)
        }
        let strips = ways.compactMap { $0 }
        return strips.count == ways.count ? strips.max()! : max(structuralGrainBrickBytes, strips.max() ?? 0)
    }
    public static let opticsStripRows = 128

    public struct FilmLookWorking: Sendable, Equatable {
        public var halationField: Int
        public var grainBricks: Int
        public var opticsStrips: Int

        public init(halationField: Int = 0, grainBricks: Int = 0, opticsStrips: Int = 0) {
            self.halationField = halationField
            self.grainBricks = grainBricks
            self.opticsStrips = opticsStrips
        }

        public var total: Int { halationField + grainBricks + opticsStrips }
    }

    public static func stripHaloRows(sigmasUm: [SIMD3<Float>], filmFormat: FilmFormat, longSide: Int) -> Int {
        guard longSide > 0 else { return 0 }
        let pitch = filmFormat.longEdgeMicrometres / Float(longSide)
        return sigmasUm.flatMap { [$0.x, $0.y, $0.z] }.map { sigma -> Int in
            let pixels = sigma / pitch
            guard pixels.isFinite, pixels > 0 else { return 0 }
            return Int((4 * pixels).rounded(.up))
        }.max() ?? 0
    }

    public static func stripBytes(haloRows: Int, width: Int, height: Int) -> Int {
        2 * width * min(height, opticsStripRows + 2 * haloRows) * 8
    }

    public static func opticsPassStripBytes(_ optics: EmulsionOptics, adjacency: Bool, filmFormat: FilmFormat,
                                            width: Int, height: Int) -> Int {
        let t = optics.turbidity, a = optics.adjacency
        let sigmas = adjacency ? [a.radiusUm * a.narrowRatio, a.radiusUm] : [t.sigmaUm, t.sigmaUm * t.wideRatio]
        return stripBytes(haloRows: stripHaloRows(sigmasUm: sigmas, filmFormat: filmFormat, longSide: max(width, height)),
                          width: width, height: height)
    }

    public static let enlargerGlareSigmaUm: Float = 250

    public static func opticsStripBytes(_ optics: EmulsionOptics, enlargerGlare: Bool = false, filmFormat: FilmFormat,
                                        width: Int, height: Int) -> Int {
        var bytes = opticsPassStripBytes(optics, adjacency: false, filmFormat: filmFormat, width: width, height: height)
            + opticsPassStripBytes(optics, adjacency: true, filmFormat: filmFormat, width: width, height: height)
        if enlargerGlare {
            let halo = stripHaloRows(sigmasUm: [SIMD3(repeating: enlargerGlareSigmaUm)], filmFormat: filmFormat,
                                     longSide: max(width, height))
            bytes += stripBytes(haloRows: halo, width: width, height: height)
        }
        return bytes
    }

    public static func filmLookWorking(stock: Stock, settings: DevelopSettings, width: Int, height: Int,
                                       rendered: (width: Int, height: Int)? = nil) -> FilmLookWorking {
        let stock = (try? stock.resolved(processID: settings.processID, printMediumID: settings.printMediumID)) ?? stock
        var working = FilmLookWorking()
        if settings.halation, settings.halationAmount > 0, stock.halation != nil {
            working.halationField = stock.negativeCoordinateSpace == .layerLog ? layerHalationFieldBytes : legacyHalationFieldBytes
        }
        if settings.grain > 0, stock.grain != nil {
            working.grainBricks = stock.structuralGrain != nil
                ? structuralGrainBytes(stock: stock, settings: settings, width: width, height: height, rendered: rendered)
                : legacyGrainTileBytes
        }
        if settings.spatialOptics, stock.negativeCoordinateSpace == .layerLog, let optics = stock.optics {
            let glare = stock.resolvedPrintMediumID.flatMap { stock.printVariant($0)?.enlargerGlare } ?? 0
            working.opticsStrips = opticsStripBytes(optics, enlargerGlare: glare > 0, filmFormat: settings.filmFormat,
                                                    width: width, height: height)
        }
        return working
    }

    public static func legacyFilmLookWorking(stock: Stock, settings: DevelopSettings) -> FilmLookWorking {
        FilmLookWorking(
            halationField: settings.halation && settings.halationAmount > 0 && stock.halation != nil ? legacyHalationFieldBytes : 0,
            grainBricks: settings.grain > 0 && stock.grain != nil ? legacyGrainTileBytes : 0)
    }

    public static func filmLookCost(stock: Stock, settings: DevelopSettings, width: Int, height: Int) -> Int {
        max(0, filmLookWorking(stock: stock, settings: settings, width: width, height: height).total
            - legacyFilmLookWorking(stock: stock, settings: settings).total)
    }

    public struct FilmPassAdmission: Sendable, Equatable {
        public var filmPasses: Int
        public var everyFormat: Int
        public var floatDyes: Int = 0
    }

    public static func filmPassAdmission(format: OutputSettings.Format, width: Int, height: Int, stock: Stock,
                                         settings: DevelopSettings) -> FilmPassAdmission {
        FilmPassAdmission(filmPasses: format == .heic ? filmPassesCost(width: width, height: height, format: format) : 0,
                          everyFormat: filmLookCost(stock: stock, settings: settings, width: width, height: height),
                          floatDyes: floatDyesCost(format: format, stock: stock, settings: settings, width: width, height: height))
    }

    public static func floatDyesCost(format: OutputSettings.Format, stock: Stock, settings: DevelopSettings,
                                     width: Int, height: Int) -> Int {
        guard format.dyes == .float32 else { return 0 }
        let extra = width * height * (DyeStorage.float32.bytesPerPixel - DyeStorage.half.bytesPerPixel)
        let stock = (try? stock.resolved(processID: settings.processID, printMediumID: settings.printMediumID)) ?? stock
        guard settings.spatialOptics, stock.negativeCoordinateSpace == .layerLog, let optics = stock.optics else { return extra }
        return extra
            + opticsPassStripBytes(optics, adjacency: false, filmFormat: settings.filmFormat, width: width, height: height)
            + opticsPassStripBytes(optics, adjacency: true, filmFormat: settings.filmFormat, width: width, height: height)
    }

    public static func maskCost(settings: DevelopSettings, width: Int, height: Int) -> Int {
        let manual = settings.manual
        guard manual.hasEffectiveMasks else { return 0 }
        let seeds = MaskSeeds.byteCount(of: MaskSeeds.needs(manual).rasters)
        guard let picture = try? MaskSpace(width: width, height: height),
              let slots = try? MaskSlots(masks: manual.adjustments.masks, picture: picture) else { return seeds }
        var cost = seeds + slots.sliceCount * slots.size.bytesPerSlice + LocalScene.Layout.count * MemoryLayout<Float>.stride
            + slots.brushCanvasBytes + slots.measuredShapeBytes + MaskRefiner.developBytes(masks: manual.adjustments.masks, picture: picture)
        let panel = manual.adjustments.highlights != 0 || manual.adjustments.shadows != 0
        if manual.needsToneBase, !panel, !settings.tone.isActive {
            let field = ToneBaseParameters.compiler2026_10_29_1.fieldSize(width: width, height: height)
            cost += 3 * field.width * field.height * 8
        }
        return cost
    }

    public static func presenceCost(settings: DevelopSettings, width: Int, height: Int, stockPresence: Presence? = nil) -> Int {
        PresenceAnalyses.developBytes(stockPresence?.combined(with: settings.effectivePresence) ?? settings.effectivePresence,
                                      width: width, height: height)
    }

    public static func geometryCost(settings: DevelopSettings, width: Int, height: Int) -> Int {
        _ = (settings, width, height)
        return 0
    }

    /// The process's footprint now, as Activity Monitor and `footprint` report it.
    public static func footprint() -> Int {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return result == KERN_SUCCESS ? Int(info.phys_footprint) : 0
    }
}

final class MemoryGate: @unchecked Sendable {
    let ceiling: Int
    let maxInFlight: Int
    private let footprint: @Sendable () -> Int
    private let turns: DecodeTurns
    private let floorReference: Int
    private let floorQuiet: TimeInterval
    private let floorWaitLimit: TimeInterval
    private let created = ProcessInfo.processInfo.systemUptime
    private let lock = NSLock()
    private let floorLock = NSLock()
    private var admissions = 0
    private var waits = 0
    private var floor: Int?
    private var floorRead: (after: TimeInterval, quiet: Bool)?
    private var largestExcess = 0
    private var recent: [(at: TimeInterval, decode: Int, alone: Bool, window: TimeInterval, gradual: Bool)] = []
    private var lone = 0
    private var filmPassesToCome: [Int: Int] = [:]
    private var masksToCome: [Int: Int] = [:]
    private var renderToCome: [Int: Int] = [:]
    private let pendingWindow: TimeInterval
    private let loneWait: TimeInterval
    private var aloneFrame: Int?

    init(ceiling: Int, maxInFlight: Int, turns: DecodeTurns = DecodeTurns(),
         floorReference: Int = DevelopBudget.floorReference, floorQuiet: TimeInterval = DevelopBudget.floorQuiet,
         floorWaitLimit: TimeInterval = DevelopBudget.floorWaitLimit, pendingWindow: TimeInterval = DevelopBudget.pendingWindow,
         loneWait: TimeInterval = DevelopBudget.loneWait, footprint: @escaping @Sendable () -> Int = DevelopBudget.footprint) {
        self.ceiling = ceiling
        self.maxInFlight = max(1, maxInFlight)
        self.turns = turns
        self.floorReference = floorReference
        self.floorQuiet = floorQuiet
        self.floorWaitLimit = floorWaitLimit
        self.pendingWindow = pendingWindow
        self.loneWait = loneWait
        self.footprint = footprint
    }

    /// The footprint is read again every 20 ms, since
    /// memory let go comes back without a signal.
    func admit(decode: Int, filmPasses: Int = 0, masks: Int = 0, render: Int = 0, frame: Int? = nil, showsOver: TimeInterval? = nil,
               runsAlone: Bool = false, stopped: () -> Bool) -> Bool {
        guard let initialFloor = readFloor(stopped: stopped) else { return false }
        let (ceiling, maxInFlight, footprint, turns, reference) = (ceiling, maxInFlight, footprint, turns, floorReference)
        var aloneSince: TimeInterval?
        guard let waited = turns.admitFrame(fits: { inFlight in
            let now = ProcessInfo.processInfo.systemUptime
            let held = turns.previewsHeldNow()
            let (excess, besideAlone) = lock.withLock {
                let excess = max(0, (floor ?? initialFloor) + held - reference)
                largestExcess = max(largestExcess, excess)
                return (excess, aloneFrame != nil)
            }
            let alone = inFlight == 0
            var releasedFloor: Int?
            let fits: Bool
            if besideAlone || (runsAlone && !alone) {
                aloneSince = nil
                fits = false
            } else if alone {
                let since = aloneSince ?? now
                aloneSince = since
                // Metal can return the last roll's textures up to and including the final retry.
                let live = footprint()
                fits = now - since >= loneWait || live + decode + masks + render <= ceiling - excess
                if now > since, held == 0, live > reference, live < initialFloor { releasedFloor = live }
            } else {
                aloneSince = nil
                let (toCome, rendering) = lock.withLock {
                    ((excess > 0 ? filmPassesToCome.values.reduce(0, +) : 0) + masksToCome.values.reduce(0, +),
                     max(render, renderToCome.values.max() ?? 0))
                }
                fits = inFlight < maxInFlight
                    && footprint() + pending(at: now, everyFrame: excess > 0) + toCome + rendering + decode + masks <= ceiling - excess
            }
            if fits {
                lock.withLock {
                    if admissions == 0, let releasedFloor, floorRead?.quiet == true {
                        floor = releasedFloor
                        floorRead = (now - created, true)
                    }
                    admissions += 1
                    if alone { lone += 1 }
                    recent.append((now, decode, alone, showsOver ?? pendingWindow, showsOver != nil))
                    if let frame, filmPasses > 0 { filmPassesToCome[frame] = filmPasses }
                    if let frame, masks > 0 { masksToCome[frame] = masks }
                    if let frame, render > 0 { renderToCome[frame] = render }
                    if runsAlone { aloneFrame = frame ?? -1 }
                }
            }
            return fits
        }, stopped: stopped) else { return false }
        if waited { lock.withLock { waits += 1 } }
        return true
    }

    private func pending(at now: TimeInterval, everyFrame: Bool) -> Int {
        lock.withLock {
            recent.removeAll { now - $0.at >= $0.window }
            return recent.reduce(0) { total, entry in
                if entry.gradual { return total + Int(Double(entry.decode) * (1 - (now - entry.at) / entry.window)) }
                return entry.alone || everyFrame ? total + entry.decode : total
            }
        }
    }

    private func readFloor(stopped: () -> Bool) -> Int? {
        floorLock.lock()
        defer { floorLock.unlock() }
        if let floor = lock.withLock({ floor }) { return floor }
        guard let quiet = turns.waitForQuiet(quiet: floorQuiet, atMost: floorWaitLimit, stopped: stopped) else { return nil }
        let read = max(0, footprint() - turns.previewsHeldNow())
        lock.withLock {
            floor = read
            floorRead = (ProcessInfo.processInfo.systemUptime - created, quiet)
        }
        return read
    }

    func filmPassesDone(frame: Int) {
        lock.withLock {
            _ = filmPassesToCome.removeValue(forKey: frame)
            _ = masksToCome.removeValue(forKey: frame)
            _ = renderToCome.removeValue(forKey: frame)
        }
    }

    var masksStillToCome: Int { lock.withLock { masksToCome.values.reduce(0, +) } }

    var renderStillToCome: Int { lock.withLock { renderToCome.values.max() ?? 0 } }

    func leave(frame: Int? = nil) {
        if let frame { filmPassesDone(frame: frame) }
        lock.withLock { if aloneFrame != nil && (aloneFrame == frame || aloneFrame == -1) { aloneFrame = nil } }
        turns.frameLeft()
    }

    var counts: (admitted: Int, waited: Int) { lock.withLock { (admissions, waits) } }

    var loneCount: Int { lock.withLock { lone } }

    var floorReport: (floor: Int?, readAfter: TimeInterval?, quiet: Bool, largestExcess: Int) {
        lock.withLock { (floor, floorRead?.after, floorRead?.quiet ?? false, largestExcess) }
    }
}

public final class DecodeTurns: @unchecked Sendable {
    private let condition = NSCondition()
    private var developing = false
    private var frames = 0
    private var previewsWaiting = 0
    private var previewsRunning = 0
    private var rendersRunning = 0
    private var lastBreak = -TimeInterval.infinity
    private var held: (@Sendable () -> Int)?
    private let heldLock = NSLock()

    public init() {}

    public var previewsHeld: (@Sendable () -> Int)? {
        get { heldLock.withLock { held } }
        set { heldLock.withLock { held = newValue } }
    }

    func previewsHeldNow() -> Int { (heldLock.withLock { held })?() ?? 0 }

    public var isDevelopRunning: Bool {
        get { condition.withLock { developing } }
        set {
            condition.withLock { developing = newValue }
            condition.broadcast()
        }
    }

    public func beginPreview(stopped: () -> Bool) -> Bool {
        condition.lock()
        defer { condition.unlock() }
        previewsWaiting += 1
        defer { previewsWaiting -= 1 }
        while developing, frames > 0 || previewsRunning > 0 {
            if stopped() { return false }
            condition.wait(until: Date(timeIntervalSinceNow: 0.02))
        }
        previewsRunning += 1
        return true
    }

    public func endPreview() {
        condition.withLock {
            previewsRunning -= 1
            lastBreak = ProcessInfo.processInfo.systemUptime
        }
        condition.broadcast()
    }

    public func beginRender() {
        condition.withLock { rendersRunning += 1 }
    }

    public func endRender() {
        condition.withLock {
            rendersRunning -= 1
            lastBreak = ProcessInfo.processInfo.systemUptime
        }
        condition.broadcast()
    }

    public func trimmed() {
        condition.withLock { lastBreak = ProcessInfo.processInfo.systemUptime }
        condition.broadcast()
    }

    func waitForQuiet(quiet: TimeInterval, atMost: TimeInterval, stopped: () -> Bool) -> Bool? {
        let deadline = ProcessInfo.processInfo.systemUptime + atMost
        condition.lock()
        defer { condition.unlock() }
        while true {
            let now = ProcessInfo.processInfo.systemUptime
            if previewsWaiting == 0, previewsRunning == 0, rendersRunning == 0, now - lastBreak >= quiet { return true }
            if now >= deadline { return false }
            if stopped() { return nil }
            condition.wait(until: Date(timeIntervalSinceNow: 0.02))
        }
    }

    func admitFrame(fits: (Int) -> Bool, stopped: () -> Bool) -> Bool? {
        condition.lock()
        defer { condition.unlock() }
        var waited = false
        while previewsWaiting > 0 || previewsRunning > 0 || !fits(frames) {
            if stopped() { return nil }
            waited = true
            condition.wait(until: Date(timeIntervalSinceNow: 0.02))
        }
        frames += 1
        return waited
    }

    func frameLeft() {
        condition.withLock { frames -= 1 }
        condition.broadcast()
    }

    var counts: (frames: Int, previewsWaiting: Int, previewsRunning: Int) {
        condition.withLock { (frames, previewsWaiting, previewsRunning) }
    }
}
