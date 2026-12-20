import ArgentCore
import Foundation
import Testing
@testable import ArgentApp

@MainActor
struct RAW9StartupTests {
    @Test func onlyTheFirstLearnedLaunchPerSystemVersionPreparesBothSizes() async throws {
        let suite = "RAW9StartupTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        #expect(RAW9Startup.begin(route: .apple, defaults: defaults) == nil)
        #expect(RAW9Startup.begin(route: .inHouse, defaults: defaults) == nil)
        let first = try #require(RAW9Startup.begin(route: .raw9, defaults: defaults))
        #expect(RAW9Startup.begin(route: .raw9, defaults: defaults) == nil)
        #expect(await first.value)
        #expect(RAW9Startup.begin(route: .raw9, defaults: defaults) == nil)

        defaults.set("0.0.0", forKey: RAW9Startup.systemVersionKey)
        let updated = try #require(RAW9Startup.begin(route: .raw9, defaults: defaults))
        #expect(await updated.value)
    }

    @Test func finishingLaunchSkipsFullSizePreparation() async {
        let preparation = Task.detached {
            withUnsafeCurrentTask { $0?.cancel() }
            return RAW9Startup.prepareOutputs()
        }
        let preparedBoth = await preparation.value
        #expect(!preparedBoth)
    }
}
