import ArgentRoll
import Foundation
import Observation

@MainActor @Observable final class DevelopMemorySettings {
    static let shared = DevelopMemorySettings(defaults: .standard)
    static let key = "developMemory"

    let offeredChoices: [DevelopBudget.Choice]
    let physicalMemory: UInt64
    private(set) var choice: DevelopBudget.Choice

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let environmentOverride: () -> String?
    @ObservationIgnored private var choiceListeners: [@MainActor () -> Bool] = []

    var hasExtraChoices: Bool { offeredChoices.count > 1 }
    var defaultTarget: Int { DevelopBudget.resolve(choice: .default, physicalMemory: physicalMemory) }

    init(defaults: UserDefaults,
         physicalMemory: UInt64 = ProcessInfo.processInfo.physicalMemory,
         environment: [String: String]? = nil) {
        self.defaults = defaults
        self.physicalMemory = physicalMemory
        self.offeredChoices = DevelopBudget.choices(physicalMemory: physicalMemory)
        self.environmentOverride = environment.map { env in { env[DevelopBudget.overrideEnvironmentKey] } }
            ?? { ProcessInfo.processInfo.environment[DevelopBudget.overrideEnvironmentKey] }
        let saved = (defaults.object(forKey: Self.key) as? String).flatMap(DevelopBudget.Choice.init(rawValue:)) ?? .default
        self.choice = DevelopBudget.effectiveChoice(saved, physicalMemory: physicalMemory)
    }

    func setChoice(_ choice: DevelopBudget.Choice) {
        let effective = DevelopBudget.effectiveChoice(choice, physicalMemory: physicalMemory)
        let changed = self.choice != effective
        self.choice = effective
        defaults.set(effective.rawValue, forKey: Self.key)
        if changed { choiceListeners = choiceListeners.filter { $0() } }
    }

    func onChoiceChange(_ listener: @escaping @MainActor () -> Bool) {
        choiceListeners.append(listener)
    }

    func resolvedTarget() -> Int {
        DevelopBudget.resolve(choice: choice,
                              environmentOverride: environmentOverride(),
                              defaultsOverride: defaults.object(forKey: DevelopBudget.overrideDefaultsKey),
                              physicalMemory: physicalMemory)
    }

    func resolvedLearnedDecodeTile() -> Int {
        DevelopBudget.learnedDecodeTile(forMemoryTarget: resolvedTarget())
    }
}
