import Testing
import ArgentCore

@Suite struct ReapplyRemovalsTests {
    @Test func anotherPictureDropsRemovalsAndKeepsTransferableAdjustments() throws {
        let enabled = try Self.removal("aa")
        let disabled = try Self.removal("bb", isOn: false)
        let lens = try LensSettings.default.setting(.vignette, to: 30)
        let held = try ManualAdjustments(exposureEV: 0.5, lens: lens).settingRemovals([enabled, disabled])

        let reapplied = try held.forAnotherPicture(freshIDs: false)
        #expect(reapplied.removals.isEmpty)
        #expect(reapplied.exposureEV == 0.5)
        #expect(reapplied.lens.vignetting == lens.vignetting)
        #expect(held.removals == [enabled, disabled])
    }

    @Test func updatingVersionsKeepsTheOriginalPicturesRemovals() throws {
        let removal = try Self.removal("aa")
        let original = try ManualAdjustments.identity.settingRemovals([removal])

        #expect(try original.updatingVersions().removals == [removal])
    }

    private static func removal(_ byte: String, isOn: Bool = true) throws -> Removal {
        let id = try #require(PatchID(hex: String(repeating: byte, count: 32)))
        return Removal(patch: try PatchRef(id: id, width: 512, height: 512), isOn: isOn)
    }
}
