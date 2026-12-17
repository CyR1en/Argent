import CoreGraphics
import Foundation

struct OpenRollBackdropMotion: Equatable, Sendable {
    struct Input: Equatable, Sendable {
        var pointer: CGPoint?
        var hero: RollModel.OpenRollHero
        var reduceMotion: Bool
    }

    struct TrailSample: Equatable, Sendable {
        var position: CGPoint
        var age: Double
    }

    static let maximumStep = 0.1
    static let presenceTau = 0.22
    static let dwellRiseTau = 1.3
    static let dwellFallTau = 0.25
    static let dropTau = 0.12
    static let readTau = 0.2
    static let introDuration = 1.5
    static let stillSpeed = 14.0
    static let trailSpacing = 9.0
    static let trailCapacity = 20
    static let trailLifetime = 6.0
    static let stillTime = 100.0
    static let settledTolerance = 0.01

    static let livelyRate = 120
    static let restingRate = 30
    static let backgroundRate = 15

    private(set) var time: Double = 0
    private(set) var pointer: CGPoint = .zero
    private(set) var presence: Double = 0
    private(set) var dwell: Double = 0
    private(set) var drop: Double = 0
    private(set) var read: Double = 0
    private(set) var trail: [TrailSample] = []

    private var introProgress: Double = 0
    private var lastSamplePosition: CGPoint?
    private var isPointerPresent = false
    private var isStill = false
    private var didMove = false
    private var isDropTargeted = false
    private var isReading = false
    private var isReduced = false

    init() {}

    var intro: Double {
        let q = introProgress
        return q * q * (3 - 2 * q)
    }

    var isLively: Bool {
        guard !isReduced else { return false }
        let tolerance = Self.settledTolerance
        return introProgress < 1
            || didMove
            || abs((isPointerPresent ? 1 : 0) - presence) > tolerance
            || abs((isStill ? 1 : 0) - dwell) > tolerance
            || !trail.isEmpty
            || isDropTargeted || drop > tolerance
            || isReading || read > tolerance
    }

    mutating func step(dt: Double, input: Input) {
        let dt = dt.isNaN ? 0 : min(max(dt, 0), Self.maximumStep)
        isDropTargeted = input.hero == .dropTargeted
        isReading = input.hero == .reading
        isReduced = input.reduceMotion
        if input.reduceMotion {
            holdStill(pointer: input.pointer)
            return
        }

        time += dt
        introProgress = min(1, introProgress + dt / Self.introDuration)

        let wasPresent = isPointerPresent
        isPointerPresent = input.pointer != nil
        var moved = 0.0
        if let position = input.pointer {
            if wasPresent { moved = Self.distance(position, pointer) }
            pointer = position
        }
        didMove = moved > 0
        isStill = isPointerPresent && moved / max(dt, 0.001) < Self.stillSpeed

        presence = Self.ease(presence, toward: isPointerPresent ? 1 : 0, dt: dt, tau: Self.presenceTau)
        dwell = Self.ease(dwell, toward: isStill ? 1 : 0, dt: dt, tau: isStill ? Self.dwellRiseTau : Self.dwellFallTau)
        drop = Self.ease(drop, toward: isDropTargeted ? 1 : 0, dt: dt, tau: Self.dropTau)
        read = Self.ease(read, toward: isReading ? 1 : 0, dt: dt, tau: Self.readTau)

        for index in trail.indices { trail[index].age += dt }
        trail.removeAll { $0.age > Self.trailLifetime }
        if let position = input.pointer, lastSamplePosition.map({ Self.distance(position, $0) > Self.trailSpacing }) ?? true {
            lastSamplePosition = position
            trail.insert(TrailSample(position: position, age: 0), at: 0)
            if trail.count > Self.trailCapacity { trail.removeLast(trail.count - Self.trailCapacity) }
        }
    }

    private mutating func holdStill(pointer position: CGPoint?) {
        time = Self.stillTime
        introProgress = 1
        presence = 0
        dwell = 0
        drop = 0
        read = 0
        trail = []
        didMove = false
        isStill = false
        isPointerPresent = position != nil
        if let position { pointer = position }
    }

    private static func ease(_ value: Double, toward target: Double, dt: Double, tau: Double) -> Double {
        value + (target - value) * (1 - exp(-dt / tau))
    }

    private static func distance(_ a: CGPoint, _ b: CGPoint) -> Double {
        hypot(Double(a.x - b.x), Double(a.y - b.y))
    }

    static func framesPerSecond(isShown: Bool, isActive: Bool, isLowPower: Bool, reduceMotion: Bool, isLively: Bool) -> Int {
        guard isShown, !reduceMotion else { return 0 }
        if !isActive || isLowPower { return backgroundRate }
        return isLively ? livelyRate : restingRate
    }
}
