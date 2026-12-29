import Foundation
import SwiftUI
import Testing
@testable import ArgentApp

@MainActor @Suite struct ThemeTests {
    private static func contrast(_ a: UInt32, _ b: UInt32) -> Double { ThemePalette.contrast(a, b) }

    /// CIE L*, on which an equal step looks equal.
    private static func lightness(_ color: UInt32) -> Double {
        let y = ThemePalette.luminance(color)
        return y > 0.008856 ? 116 * cbrt(y) - 16 : 903.3 * y
    }

    private static func channels(_ color: UInt32) -> [Double] { [16, 8, 0].map { Double(color >> $0 & 0xff) } }

    private static func over(_ color: UInt32, _ opacity: Double, _ ground: UInt32) -> UInt32 {
        ThemePalette.mix(ground, color, opacity)
    }

    private static var allVersions: [(String, ThemeVersion)] {
        ThemeCatalog.themes.flatMap { theme in
            (theme.light.map { [$0] } ?? []).map { ("\(theme.name) \($0.title)", $0) }
                + theme.dark.map { ("\(theme.name) \($0.title)", $0) }
        }
    }

    private static func defaults() -> UserDefaults { ScratchDefaults() }

    @Test func cropTilesStayReadableInEveryPalette() {
        for (name, version) in Self.allVersions {
            let palette = version.palette
            let ink: UInt32 = palette.isDark ? 0xffffff : 0x000000
            let panel = palette.workspace
            let chosen = palette.isDark ? Self.over(ink, CropTileStyle.chosenInk, panel) : Self.over(0xffffff, 0.92, panel)
            let hovered = Self.over(ink, CropTileStyle.hoverInk, panel)
            #expect(Self.contrast(Self.over(palette.text, palette.secondaryOpacity, panel), panel) >= 4.5, "\(name) tile")
            #expect(Self.contrast(palette.text, hovered) >= 4.5, "\(name) hovered tile")
            #expect(Self.contrast(palette.text, chosen) >= 4.5, "\(name) chosen tile")
            #expect(Self.contrast(palette.selection, chosen) >= 3, "\(name) chosen shape")
        }
    }

    @Test func everyPaletteKeepsAMaskTilesWordsReadable() {
        #expect(MaskTileStyle.disabledInk < MaskTileStyle.restInk)
        for (name, version) in Self.allVersions {
            let palette = version.palette
            let ink: UInt32 = palette.isDark ? 0xffffff : 0x000000
            for ground in [palette.workspace, palette.chrome] {
                for fill in [MaskTileStyle.restInk, MaskTileStyle.hoverInk, MaskTileStyle.pressedInk] {
                    let tile = Self.over(ink, fill, ground)
                    #expect(Self.contrast(palette.text, tile) >= 4.5, "\(name) tile text at \(fill)")
                }
                let live = Self.over(ink, MaskTileStyle.restInk, ground), dimmed = Self.over(ink, MaskTileStyle.disabledInk, ground)
                let words = Self.over(palette.text, palette.tertiaryOpacity, dimmed)
                #expect(Self.contrast(words, dimmed) >= 4.5, "\(name) disabled tile")
                #expect(Self.contrast(words, dimmed) < Self.contrast(palette.text, live), "\(name) disabled tile is dimmer")
            }
        }
    }

    @Test func everyPaletteKeepsAMaskRowsWordsReadable() {
        for (name, version) in Self.allVersions {
            let palette = version.palette
            let ink: UInt32 = palette.isDark ? 0xffffff : 0x000000
            for ground in [palette.workspace, palette.chrome] {
                for fill in [0, MaskRow.restInk, MaskRow.hoverInk, MaskRow.selectedInk] {
                    let row = Self.over(ink, fill, ground)
                    #expect(Self.contrast(palette.text, row) >= 4.5, "\(name) row name at \(fill)")
                    #expect(Self.contrast(Self.over(palette.text, palette.secondaryOpacity, row), row) >= 4.5, "\(name) row summary at \(fill)")
                }
                let panel = Self.over(ink, MaskTileStyle.restInk, ground)
                #expect(Self.contrast(palette.text, panel) >= 4.5, "\(name) panel")
            }
        }
    }

    /// As text too: an open roll's mark, what a Stock Builder section changes.
    @Test func everyPalettesAccentReadsOnEverySurface() {
        for (name, version) in Self.allVersions {
            let palette = version.palette
            for ground in [palette.workspace, palette.chrome, palette.floatingOpaque] {
                #expect(Self.contrast(palette.selection, ground) >= 4.5, "\(name) accent")
            }
        }
    }

    @Test func everyPaletteKeepsWhatIsChosenOrOpenReadable() {
        for (name, version) in Self.allVersions {
            let palette = version.palette
            let ink: UInt32 = palette.isDark ? 0xffffff : 0x000000
            let tile = Self.over(palette.selection, StockShelfLayout.currentTint, palette.floatingOpaque)
            #expect(Self.contrast(palette.text, tile) >= 4.5, "\(name) stock in use")
            let row = Self.over(ink, PresetLibrarySheet.chosenInk, palette.well)
            #expect(Self.contrast(palette.text, row) >= 4.5, "\(name) chosen preset")
            for ground in [palette.workspace, palette.floatingOpaque] {
                let button = Self.over(ink, GraphiteButtonStyle.openInk, ground)
                #expect(Self.contrast(palette.text, button) >= 4.5, "\(name) open button")
            }
        }
    }

    @Test func surfacesKeepOneOrderInEveryTheme() {
        for (name, version) in Self.allVersions {
            let palette = version.palette, page = Self.lightness(palette.workspace)
            #expect(Self.lightness(palette.well) < page - 1.5, "\(name) well")
            #expect((2...4.5).contains(abs(Self.lightness(palette.floatingOpaque) - page)), "\(name) floating surface")
        }
    }

    /// AppKit labels a control's fill white below half of white's luminance and black from there up (macOS 27).
    @Test func everyPalettesNativeControlsTakeAColorTheirLabelReadsOn() {
        for (name, version) in Self.allVersions {
            let tint = version.palette.controlTint
            #expect(Self.contrast(ThemePalette.luminance(tint) < 0.5 ? 0xffffff : 0x000000, tint) >= 4.5, "\(name) native control")
        }
    }

    /// The split's divider, a chosen guide, a frame's mark in the filmstrip: they are looked for on the photograph, in either Mode.
    @Test func theAccentOnAPhotographIsTheDarkVersionsInEitherMode() {
        for theme in ThemeCatalog.themes {
            for version in theme.dark {
                #expect(ThemePalette.luminance(version.palette.selection) >= 0.2, "\(theme.name) \(version.title)")
                let settings = AppearanceSettings(defaults: Self.defaults())
                settings.selectDarkVersion(version.id, of: theme.id)
                let dark = settings.pictureAccent
                #expect(dark == settings.colors.selection)
                settings.setMode(.light)
                #expect(settings.pictureAccent == dark, "\(theme.name) \(version.title) in light")
            }
        }
    }

    @Test func everyPaletteKeepsADisabledMaskControlsWordsReadable() {
        for (name, version) in Self.allVersions {
            let palette = version.palette
            for ground in [palette.workspace, palette.chrome] {
                #expect(Self.contrast(Self.over(palette.text, palette.tertiaryOpacity, ground), ground) >= 4.5, "\(name) disabled mask control")
            }
        }
    }

    @Test func everyPaletteKeepsSettingsTilesAndPillsReadable() {
        for (name, version) in Self.allVersions {
            let palette = version.palette
            let ink: UInt32 = palette.isDark ? 0xffffff : 0x000000
            let pill = Self.over(ink, Pill.fillInk, palette.workspace)
            #expect(Self.contrast(palette.text, pill) >= 4.5, "\(name) pill")
            for fill in [SettingsAppearance.tileRestInk, SettingsAppearance.tileHoverInk] {
                let tile = Self.over(ink, fill, palette.workspace)
                #expect(Self.contrast(palette.text, tile) >= 4.5, "\(name) theme tile text at \(fill)")
                #expect(Self.contrast(Self.over(palette.text, palette.secondaryOpacity, tile), tile) >= 4.5,
                        "\(name) theme tile secondary at \(fill)")
                let badge = Self.over(ink, SettingsAppearance.tileBadgeInk, tile)
                #expect(Self.contrast(palette.text, badge) >= 4.5, "\(name) theme tile badge at \(fill)")
            }
        }
    }

    @Test func everyPaletteKeepsTheSettingsIndexReadable() {
        for (name, version) in Self.allVersions {
            let palette = version.palette
            let ink: UInt32 = palette.isDark ? 0xffffff : 0x000000
            let ground = Self.over(0x000000, SettingsIndex.groundShade(isDark: palette.isDark), palette.workspace)
            let lens = Self.over(0xffffff, SettingsIndex.lensLight(isDark: palette.isDark), ground)
            let hover = Self.over(ink, SettingsIndex.hoverInk, ground)
            for (surface, fill) in [("ground", ground), ("lens", lens), ("hover", hover)] {
                #expect(Self.contrast(palette.text, fill) >= 4.5, "\(name) index name on its \(surface)")
                #expect(Self.contrast(Self.over(palette.text, palette.secondaryOpacity, fill), fill) >= 4.5,
                        "\(name) index summary on its \(surface)")
            }
            #expect(ThemePalette.luminance(lens) > ThemePalette.luminance(ground), "\(name) lens")
        }
    }

    @Test func everyPaletteKeepsItsTextReadable() {
        #expect(Self.allVersions.count == 22)
        for (name, version) in Self.allVersions {
            let palette = version.palette
            let ink: UInt32 = palette.isDark ? 0xffffff : 0x000000
            let card = Self.over(ink, 0.05, palette.workspace)
            for ground in [palette.workspace, palette.chrome, palette.floatingOpaque] {
                #expect(Self.contrast(palette.text, ground) >= 4.5, "\(name) text")
                #expect(Self.contrast(Self.over(palette.text, palette.secondaryOpacity, ground), ground) >= 4.5, "\(name) secondary")
                #expect(Self.contrast(Self.over(palette.text, palette.tertiaryOpacity, ground), ground) >= 4.5, "\(name) tertiary")
            }
            #expect(Self.contrast(Self.over(palette.text, palette.secondaryOpacity, card), card) >= 4.5, "\(name) secondary on a card")
            #expect(Self.contrast(palette.onPrimary, palette.primaryTop) >= 4.5, "\(name) on the primary's top")
            #expect(Self.contrast(palette.onPrimary, palette.primaryBottom) >= 4.5, "\(name) on the primary's foot")
        }
    }

    /// A floating surface (the dock, a notice, a tag) can sit over a photograph as bright or as dark as one gets, as the dock does over a
    /// zoomed frame. Through `.ultraThinMaterial`, measured on screen over white and black (dark #21201E to #B6B4B3, light #6F6C6B to
    /// #F5F5F3) and bounded here with headroom for display differences, its tint keeps text and secondary text at 4.5 to 1 in every
    /// theme, as does the solid fill Reduce Transparency gives it. The 0.38 it had came to 3.4 and 2.4 to 1 in Graphite Dark over white.
    @Test func floatingSurfaceTextReadsOverBrightAndDarkPhotographs() {
        for (name, version) in Self.allVersions {
            let palette = version.palette
            let backdrops: [UInt32] = palette.isDark ? [0x1a1a1a, 0xc0c0c0] : [0x606060, 0xfafafa]
            let tint = FloatingSurface.tintOpacity(isCard: false, isDark: palette.isDark)
            for ground in backdrops.map({ Self.over(palette.floatingOpaque, tint, $0) }) + [palette.floatingOpaque] {
                #expect(Self.contrast(palette.text, ground) >= 4.5, "\(name) floating text")
                #expect(Self.contrast(Self.over(palette.text, palette.secondaryOpacity, ground), ground) >= 4.5,
                        "\(name) floating secondary")
            }
        }
    }

    @Test func aPhotographsSurroundIsNeutralInEveryTheme() {
        for (name, version) in Self.allVersions {
            #expect(Set(Self.channels(version.palette.photoSurround)).count == 1, "\(name)")
        }
    }

    @Test func idsAreUniqueWithinTheCatalogAndATheme() {
        #expect(Set(ThemeCatalog.themes.map(\.id)).count == ThemeCatalog.themes.count)
        for theme in ThemeCatalog.themes {
            #expect(Set(theme.dark.map(\.id)).count == theme.dark.count, "\(theme.name)")
        }
    }

    @Test func aFirstLaunchIsGraphiteAndDarkAsTheAppHasAlwaysBeen() {
        let settings = AppearanceSettings(defaults: Self.defaults(), systemIsDark: false)
        #expect(settings.mode == .dark)
        #expect(settings.themeID == "graphite")
        let palette = settings.palette
        #expect(palette.isDark)
        #expect(palette.chrome == 0x1d1e20 && palette.workspace == 0x222325 && palette.photoSurround == 0x232323)
        #expect(palette.well == 0x17181a && palette.placeholder == 0x2d2e30 && palette.control == 0x363739)
        #expect(palette.text == 0xf2f2f0 && palette.selection == 0xffce98 && palette.floatingOpaque == 0x2a2b2d)
        #expect(palette.primaryTop == 0xffd7aa && palette.primaryBottom == 0xf0b679 && palette.onPrimary == 0x1d1f21)
    }

    @Test func modeChoosesTheVersionAndSystemFollowsTheMac() {
        let settings = AppearanceSettings(defaults: Self.defaults(), systemIsDark: true)
        settings.selectTheme("catppuccin")
        #expect(settings.palette.workspace == 0x1e1e2e)
        settings.setMode(.light)
        #expect(settings.palette.workspace == 0xeff1f5)
        #expect(settings.colorScheme == .light)
        settings.setMode(.system)
        #expect(settings.palette.workspace == 0x1e1e2e)
        settings.setSystemIsDark(false)
        #expect(settings.palette.workspace == 0xeff1f5)
        settings.setSystemIsDark(true)
        #expect(settings.colorScheme == .dark)
    }

    @Test func aThemeWithoutALightVersionStaysDarkAndSaysSo() {
        let settings = AppearanceSettings(defaults: Self.defaults(), systemIsDark: false)
        settings.selectTheme("nord")
        #expect(!settings.staysDarkForWantOfLight)
        settings.setMode(.light)
        #expect(settings.palette.isDark)
        #expect(settings.colorScheme == .dark)
        #expect(settings.staysDarkForWantOfLight)
        settings.setMode(.system)
        #expect(settings.staysDarkForWantOfLight)
        settings.setSystemIsDark(true)
        #expect(!settings.staysDarkForWantOfLight)
        settings.setSystemIsDark(false)
        settings.selectTheme("graphite")
        #expect(!settings.staysDarkForWantOfLight)
        #expect(!settings.palette.isDark)
    }

    @Test func aDarkVersionSelectsItsThemeAndLeavesTheLightVersionAlone() {
        let settings = AppearanceSettings(defaults: Self.defaults(), systemIsDark: true)
        settings.selectDarkVersion("frappe", of: "catppuccin")
        #expect(settings.themeID == "catppuccin")
        #expect(settings.palette.workspace == 0x303446)
        settings.setMode(.light)
        #expect(settings.palette.workspace == 0xeff1f5)
        settings.selectDarkVersion("storm", of: "tokyo-night")
        settings.setMode(.dark)
        #expect(settings.palette.workspace == 0x24283b)
        settings.selectTheme("catppuccin")
        #expect(settings.palette.workspace == 0x303446)
    }

    @Test func theChoiceIsKeptAcrossLaunches() {
        let defaults = Self.defaults()
        let first = AppearanceSettings(defaults: defaults, systemIsDark: true)
        first.setMode(.dark)
        first.selectDarkVersion("moon", of: "tokyo-night")
        let second = AppearanceSettings(defaults: defaults, systemIsDark: true)
        #expect(second.mode == .dark)
        #expect(second.themeID == "tokyo-night")
        #expect(second.palette.workspace == 0x222436)
        second.setMode(.light)
        let third = AppearanceSettings(defaults: defaults, systemIsDark: true)
        #expect(third.mode == .light)
        #expect(third.palette.workspace == 0xe1e2e7)
    }

    @Test func shellPreferencesSurviveThemeChangesAndRelaunch() {
        let defaults = Self.defaults()
        let settings = AppearanceSettings(defaults: defaults)
        #expect(settings.shellIsAtDefaults)
        #expect(settings.shellTransparency == 0.82)
        #expect(settings.shellTintSaturation == 1)
        #expect(settings.shellGrain == 0)
        #expect(settings.keepsTransparencyWhenInactive)
        settings.shellTransparency = 0
        #expect(!settings.shellIsAtDefaults)
        settings.shellTintSaturation = 1.75
        settings.shellGrain = 0.4
        settings.keepsTransparencyWhenInactive = false
        settings.selectTheme("tokyo-night")

        let next = AppearanceSettings(defaults: defaults)
        #expect(next.shellTransparency == 0)
        #expect(next.shellTintSaturation == 1.75)
        #expect(next.shellGrain == 0.4)
        #expect(!next.keepsTransparencyWhenInactive)
        #expect(next.themeID == "tokyo-night")
        next.shellTransparency = 0.82
        #expect(!next.shellIsAtDefaults)

        next.shellTransparency = 0.5
        next.ambientSurroundIntensity = 0.42
        next.resetShell()
        #expect(next.shellIsAtDefaults)
        let reset = AppearanceSettings(defaults: defaults)
        #expect(reset.shellIsAtDefaults)
        #expect(reset.shellTransparency == 0.82)
        #expect(reset.shellTintSaturation == 1)
        #expect(reset.shellGrain == 0)
        #expect(reset.keepsTransparencyWhenInactive)
        #expect(reset.ambientSurroundIntensity == 0.42)
        #expect(reset.themeID == "tokyo-night")
    }

    @Test func eachShellSettingAloneTakesTheShellOffItsDefaults() {
        let settings = AppearanceSettings(defaults: Self.defaults())
        let changes: [(String, (AppearanceSettings) -> Void)] = [
            ("transparency", { $0.shellTransparency = 0 }),
            ("tint saturation", { $0.shellTintSaturation = 1.75 }),
            ("grain", { $0.shellGrain = 0.4 }),
            ("transparency when inactive", { $0.keepsTransparencyWhenInactive = false }),
        ]
        for (name, change) in changes {
            #expect(settings.shellIsAtDefaults, "\(name)")
            change(settings)
            #expect(!settings.shellIsAtDefaults, "\(name)")
            settings.resetShell()
        }
        #expect(settings.shellIsAtDefaults)
    }

    /// The light a ground gives off with the strongest grain on it, on average: the specks are too small to be seen apart.
    /// With an `ink`, the light of text there. Ink that is not opaque lets some of the grain through.
    private static func grainedLuminance(_ ground: UInt32, isDark: Bool, ink: UInt32 = 0, opacity: Double = 0) -> Double {
        (0...255).reduce(0) { sum, random in
            let speck = UInt32(ShellGrain.level(UInt8(random), isDark: isDark)) * 0x010101
            let grained = over(speck, ShellGrain.strongest, ground)
            return sum + ThemePalette.luminance(over(ink, opacity, grained)) / 256
        }
    }

    @Test func shellTextReadsOverTheFrostAcrossThemesAndSliderRanges() {
        // Bound the sidebar material measured over black and white, with headroom for display differences.
        for (name, version) in Self.allVersions {
            let palette = version.palette, colors = GraphiteColors(palette)
            let backdrops: [UInt32] = palette.isDark ? [0x202022, 0x707073] : [0xa8a8a9, 0xeeeeef]
            let inks = [colors.ink, colors.shellSecondaryText].map { $0.resolve(in: EnvironmentValues()) }
            for saturation in [0.0, 1, 2] {
                for transparency in [0.0, 0.5, 0.82, 1] {
                    let shell = WindowShellStyle(palette: palette, transparency: transparency,
                                                 saturation: saturation, reduceTransparency: false)
                    for backdrop in backdrops {
                        let ground = Self.over(shell.tint, shell.opacity, backdrop)
                        let grained = Self.grainedLuminance(ground, isDark: palette.isDark)
                        for ink in inks {
                            let rgb = UInt32((ink.red * 255).rounded()) << 16 | UInt32((ink.green * 255).rounded()) << 8
                                | UInt32((ink.blue * 255).rounded())
                            let text = Self.over(rgb, Double(ink.opacity), ground)
                            #expect(Self.contrast(text, ground) >= 4.5, "\(name) shell")
                            let light = Self.grainedLuminance(ground, isDark: palette.isDark, ink: rgb, opacity: Double(ink.opacity))
                            #expect((max(light, grained) + 0.05) / (min(light, grained) + 0.05) >= 4.5, "\(name) shell with grain")
                        }
                    }
                }
            }
        }
    }

    @Test func theShellShowsTheThemesColorHoweverMuchFrostShows() {
        func spread(_ color: UInt32) -> Double { Self.channels(color).max()! - Self.channels(color).min()! }
        for (name, version) in Self.allVersions {
            let palette = version.palette
            for transparency in [0.0, 0.3, 0.6, 0.82] {
                let shell = WindowShellStyle(palette: palette, transparency: transparency, saturation: 1, reduceTransparency: false)
                guard shell.saturationControl == .available else { continue }
                let ground = Self.over(shell.tint, shell.opacity, palette.isDark ? 0x404040 : 0xe4e4e4)
                // A light version's tint can reach white before it is as strong as the frost asks.
                let least = palette.isDark ? spread(palette.chrome) - 2 : 0.6 * spread(palette.chrome)
                #expect((least...spread(palette.chrome) + 2).contains(spread(ground)), "\(name) at \(transparency)")
            }
        }
    }

    @Test func saturationIsAvailableOnlyForVisibleChromaticTint() {
        let settings = AppearanceSettings(defaults: Self.defaults())
        for theme in ["graphite", "middle-gray"] {
            settings.selectTheme(theme)
            settings.shellTintSaturation = 2
            let neutral = settings.shellStyle(reduceTransparency: false)
            #expect(neutral.saturationControl == .neutral)
            #expect(neutral.tint == settings.palette.chrome)
        }
        settings.selectTheme("tokyo-night")
        settings.shellTransparency = 1
        let frost = settings.shellStyle(reduceTransparency: false)
        #expect(frost.opacity == 0 && frost.saturationControl == .transparent)
        let solid = settings.shellStyle(reduceTransparency: true)
        #expect(solid.opacity == 1 && solid.saturationControl == .available)
        #expect(solid.tint != settings.palette.chrome)
        #expect(settings.shellTransparency == 1)
        settings.shellTransparency = 0
        settings.shellTintSaturation = 1
        #expect(settings.shellStyle(reduceTransparency: false).tint == settings.palette.chrome)
        settings.shellTintSaturation = 0
        #expect(settings.shellStyle(reduceTransparency: false).tint == ThemePalette.neutralGray(matching: settings.palette.chrome))
    }

    @Test func shellPreferencesRejectInvalidOrBooleanValues() {
        let defaults = Self.defaults()
        for value: Any in [true, false, "0.5", -0.1, 3.0, Double.nan] as [Any] {
            defaults.set(value, forKey: "appearanceShellTransparency")
            defaults.set(value, forKey: "appearanceShellTintSaturation")
            defaults.set(value, forKey: "appearanceShellGrain")
            let settings = AppearanceSettings(defaults: defaults)
            #expect(settings.shellTransparency == 0.82 && settings.shellTintSaturation == 1 && settings.shellGrain == 0)
        }
        defaults.set(0.998, forKey: "appearanceShellTransparency")
        defaults.set(0, forKey: "appearanceShellTintSaturation")
        defaults.set(0.402, forKey: "appearanceShellGrain")
        let settings = AppearanceSettings(defaults: defaults)
        #expect(settings.shellTransparency == 1 && settings.shellTintSaturation == 0 && settings.shellGrain == 0.4)
    }

    @Test func whatIsNoLongerKnownFallsBackRatherThanFailing() {
        let defaults = Self.defaults()
        defaults.set("sepia", forKey: "appearanceMode")
        defaults.set("gone", forKey: "appearanceTheme")
        defaults.set(["catppuccin": "gone"], forKey: "appearanceDarkVersions")
        let settings = AppearanceSettings(defaults: defaults, systemIsDark: true)
        #expect(settings.mode == .dark)
        #expect(settings.themeID == "graphite")
        settings.selectTheme("catppuccin")
        #expect(settings.palette.workspace == 0x1e1e2e)
    }

    @Test func rollsLayoutAndPresentationPreferencesSurviveRelaunch() {
        let defaults = Self.defaults()
        let first = AppearanceSettings(defaults: defaults, systemIsDark: true)
        #expect(first.rollsLayout == .filmstrips)
        #expect(first.showsFilmEdges && first.showsRollSources)
        first.rollsLayout = .covers
        first.showsFilmEdges = false
        first.showsRollSources = false
        let second = AppearanceSettings(defaults: defaults, systemIsDark: false)
        #expect(second.rollsLayout == .covers)
        #expect(!second.showsFilmEdges && !second.showsRollSources)
        defaults.set("unknown", forKey: "rollsLayout")
        defaults.set("wrong", forKey: "rollsShowFilmEdges")
        let recovered = AppearanceSettings(defaults: defaults, systemIsDark: true)
        #expect(recovered.rollsLayout == .filmstrips)
        #expect(recovered.showsFilmEdges)
    }

    @Test func theOpenRollBackdropIsOnUntilTurnedOffAndStaysAsChosen() {
        let defaults = Self.defaults()
        let first = AppearanceSettings(defaults: defaults, systemIsDark: true)
        #expect(first.showsOpenRollBackdrop)
        first.setShowsOpenRollBackdrop(false)
        let second = AppearanceSettings(defaults: defaults, systemIsDark: true)
        #expect(!second.showsOpenRollBackdrop)
        second.setShowsOpenRollBackdrop(true)
        let third = AppearanceSettings(defaults: defaults, systemIsDark: true)
        #expect(third.showsOpenRollBackdrop)
    }

    @Test func aBackdropValueOfTheWrongTypeFallsBackToOn() {
        let defaults = Self.defaults()
        defaults.set("off", forKey: "appearanceOpenRollBackdrop")
        #expect(AppearanceSettings(defaults: defaults, systemIsDark: true).showsOpenRollBackdrop)
    }

    @Test func ambientSurroundPreferencesSurviveThemeChangesAndRelaunch() {
        let defaults = Self.defaults()
        let first = AppearanceSettings(defaults: defaults, systemIsDark: true)
        #expect(first.frameSurroundIsAtDefaults)
        #expect(first.showsAmbientSurround)
        #expect(first.ambientSurroundIntensity == AppearanceSettings.defaultAmbientSurroundIntensity)
        #expect(first.showsAmbientSurroundShadow)
        #expect(first.blendsAmbientSurround)

        first.setBlendsAmbientSurround(false)
        #expect(!first.frameSurroundIsAtDefaults)
        first.setShowsAmbientSurround(false)
        #expect(!first.frameSurroundIsAtDefaults)
        first.ambientSurroundIntensity = 0.42
        first.setShowsAmbientSurroundShadow(false)
        first.selectTheme("tokyo-night")

        let second = AppearanceSettings(defaults: defaults, systemIsDark: true)
        #expect(!second.showsAmbientSurround)
        #expect(second.ambientSurroundIntensity == 0.42)
        #expect(!second.showsAmbientSurroundShadow)
        #expect(!second.blendsAmbientSurround)
        #expect(second.themeID == "tokyo-night")

        second.setShowsAmbientSurround(true)
        second.setShowsAmbientSurroundShadow(true)
        #expect(!second.frameSurroundIsAtDefaults)
        second.ambientSurroundIntensity = AppearanceSettings.defaultAmbientSurroundIntensity
        second.setShowsAmbientSurroundShadow(false)
        #expect(!second.frameSurroundIsAtDefaults)

        second.setShowsAmbientSurround(false)
        second.ambientSurroundIntensity = 0.42
        second.shellTransparency = 0.5
        second.resetFrameSurround()
        #expect(second.frameSurroundIsAtDefaults)
        let reset = AppearanceSettings(defaults: defaults, systemIsDark: true)
        #expect(reset.frameSurroundIsAtDefaults)
        #expect(reset.showsAmbientSurround)
        #expect(reset.ambientSurroundIntensity == 0.68)
        #expect(reset.showsAmbientSurroundShadow)
        #expect(reset.blendsAmbientSurround)
        #expect(reset.shellTransparency == 0.5)
        #expect(reset.themeID == "tokyo-night")
    }

    @Test func ambientSurroundPreferencesRejectInvalidOrWrongTypeValues() {
        let defaults = Self.defaults()
        for value: Any in [true, false, "0.5", -0.2, 1.5, Double.nan] as [Any] {
            defaults.set(value, forKey: "appearanceAmbientSurroundIntensity")
            let settings = AppearanceSettings(defaults: defaults)
            #expect(settings.ambientSurroundIntensity == AppearanceSettings.defaultAmbientSurroundIntensity)
        }
        for value: Any in ["off", 0.5, 2] as [Any] {
            defaults.set(value, forKey: "appearanceAmbientSurround")
            defaults.set(value, forKey: "appearanceAmbientSurroundShadow")
            defaults.set(value, forKey: "appearanceAmbientSurroundBlend")
            let settings = AppearanceSettings(defaults: defaults)
            #expect(settings.showsAmbientSurround && settings.showsAmbientSurroundShadow && settings.blendsAmbientSurround)
        }
        defaults.set(0.996, forKey: "appearanceAmbientSurroundIntensity")
        #expect(AppearanceSettings(defaults: defaults).ambientSurroundIntensity == 1)

        let settings = AppearanceSettings(defaults: defaults)
        settings.ambientSurroundIntensity = 0.55
        settings.ambientSurroundIntensity = .nan
        settings.ambientSurroundIntensity = .infinity
        settings.ambientSurroundIntensity = -.infinity
        #expect(settings.ambientSurroundIntensity == 0.55)
    }

    @Test func developProofLoadsNineBundledSamplePhotographs() throws {
        let photographs = DevelopProof.samplePhotographs
        #expect(photographs.count == 9)
        for (index, sample) in photographs.enumerated() {
            let photograph = try #require(sample, "Missing sample photograph at index \(index)")
            #expect(photograph.width == 360)
            #expect(photograph.height == 240)
        }
    }

    @Test func frameSurroundSpecimenLoadsBundledReferencePhotograph() throws {
        let image = try #require(FrameSurroundSpecimen.standIn)
        #expect(image.width == 512)
        #expect(image.height == 768)
    }
}
