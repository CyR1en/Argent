import ArgentCore
import ArgentRoll
import Observation
import SwiftUI

/// One making of a stock in the Stock Builder: the recipe as it stands and the name it will be saved under, the frame it is
/// tried on with that frame's two pictures, and how the workspace shows them. The photograph in the workspace
/// (`StockBuilderStage`) and the panel beside it (`StockBuilderPanel`) are two views of this one; it is made when the builder is
/// asked for and let go when it closes, so nothing of it outlives a Cancel.
@MainActor @Observable final class StockBuilderSession: Identifiable {
    /// The panel's folding sections, in its order.
    enum Section: String, CaseIterable, Sendable {
        case tone, color, grain, halation, monochrome

        var title: String {
            switch self {
            case .tone: "Tone"
            case .color: "Color"
            case .grain: "Grain"
            case .halation: "Halation"
            case .monochrome: "Monochrome"
            }
        }

        var symbol: String {
            switch self {
            case .tone: "circle.lefthalf.filled"
            case .color: "swatchpalette"
            case .grain: "circle.dotted"
            case .halation: "sun.max"
            case .monochrome: "square.stack.3d.up"
            }
        }

        var help: String {
            switch self {
            case .tone: "Contrast, the toe and the shoulder, and the tone curves"
            case .color: "Warmth, tint, saturation, split tone and the colour mixer"
            case .grain: "The grain's size, strength and where it sits"
            case .halation: "The glow round highlights: its strength, colour and reach"
            case .monochrome: "How a monochrome stock weighs the scene's colours, and its paper's tone"
            }
        }
    }

    /// How far the photograph is zoomed, for the dock: fitted, the raw's own pixels, or between.
    enum Magnification: Hashable, Sendable { case fit, actual, other }

    let presentation: StockBuilderPresentation
    /// The model keeps the session (`RollModel.stockBuilderSession`), so the session does not keep the model.
    private unowned let model: RollModel
    private let store: UserStockStore
    nonisolated var id: UUID { presentation.id }

    // MARK: The stock

    var name: String
    var recipe: CustomStockSpec

    // MARK: The panel

    var openSection: Section? = .tone
    var isCurveShown = false
    var isSplitToneShown = false
    var isMixerShown = false
    var curveChannel = ToneCurves.Channel.tone
    var curvePoint = -1
    var splitZone = StockBuilderControl.Zone.shadows
    var mixerHue = CustomStockSpec.Hue.red
    var isAskingToDiscard = false

    // MARK: The photograph

    /// The frame the stock is tried on; none without a roll.
    private(set) var frame: Frame?
    /// The frame as it develops now, and through the stock being made.
    private(set) var before: CGImage?
    private(set) var after: CGImage?
    /// Why there is no picture, when there is none to make.
    private(set) var previewMessage: String?
    /// The split comparison: on, and its divider as a fraction of the area's width.
    var isSplit = true
    var split: CGFloat = 0.5
    /// Space is down: the whole frame as it develops now.
    var isHoldingBefore = false
    var zoom = FrameZoom()
    /// What the zoom works within, as the stage last laid it out.
    @ObservationIgnored private(set) var room: FrameZoom.Room?

    // MARK: Saving

    private(set) var isSaving = false
    private(set) var saveError: String?
    /// A row refused the value typed in it since Save was last asked for (`ValueEntryCommit`): that save waits for another press.
    @ObservationIgnored private var isSaveHeld = false

    /// The preview's stock and what it was compiled from, so a zoom or another frame renders the same stock and compiles
    /// nothing. `faithful` once it is the stock as Save compiles it (`compilePreview`).
    @ObservationIgnored private var compiled: (recipe: CustomStockSpec, base: String?, faithful: Bool, stock: Stock)?

    init(model: RollModel, store: UserStockStore, presentation: StockBuilderPresentation) {
        self.model = model
        self.store = store
        self.presentation = presentation
        name = presentation.name
        recipe = presentation.spec
        frame = presentation.frame
    }

    // MARK: The recipe's surroundings

    var stocks: [Stock] { model.films?.stocks ?? [] }

    /// The stock the recipe derives from, when it derives from one that is installed.
    var base: Stock? {
        guard case .derived(let id) = recipe.base else { return nil }
        return stocks.first { $0.id == id }
    }

    /// A recipe that derives from a stock no longer installed cannot be compiled.
    var isBaseMissing: Bool {
        if case .derived = recipe.base { return base == nil }
        return false
    }

    /// The stocks a recipe may derive from: every installed one but the stock being edited, and of the custom ones only its
    /// own base, so two custom stocks never derive from each other.
    var baseChoices: [Stock] {
        stocks.filter { $0.id != presentation.stockID && (!$0.isUserStock || $0.id == base?.id) }
    }

    var baseTitle: String {
        switch recipe.base {
        case .neutral: "Neutral"
        case .monochrome: "Monochrome"
        case .derived(let id): base?.displayName ?? "Missing: \(id)"
        }
    }

    /// A stock baked from a frame's look keeps that frame's base.
    var isBaked: Bool { recipe.frameLook != nil }

    /// The recipe its base gives before anything is moved: where a slider rests, and what a section's reset returns to.
    var foundation: CustomStockSpec { base.map(CustomStockSpec.init(derivedFrom:)) ?? CustomStockSpec(base: recipe.base) }

    /// Whether the recipe prints in monochrome, and so has a channel mix and a paper tone.
    var isMonochrome: Bool { recipe.defaultMonochromeMixer(inheriting: base) != nil }

    var sections: [Section] { Section.allCases.filter { $0 != .monochrome || isMonochrome } }

    var isEditing: Bool { presentation.stockID != nil }
    var title: String { isEditing ? "Edit stock" : "New stock" }
    var trimmedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    /// What the stock is called over the photograph and in the title strip before it has a name.
    var shownName: String { trimmedName.isEmpty ? "New stock" : trimmedName }
    var isChanged: Bool { recipe != presentation.spec || name != presentation.name }

    // MARK: Controls

    func value(of control: StockBuilderControl) -> Float { control.value(in: recipe, base: base) }

    func set(_ control: StockBuilderControl, to value: Float) {
        var changed = recipe
        control.set(value, in: &changed, base: base)
        if changed != recipe { recipe = changed }
    }

    func slider(for control: StockBuilderControl) -> AdjustmentSliderSpec { control.slider(foundation: foundation, base: base) }

    /// The controls of a section, for what it says of itself closed and for its reset.
    func controls(in section: Section) -> [StockBuilderControl] {
        switch section {
        case .tone: [.contrast, .shadowToe, .highlightShoulder]
        case .color:
            [.warmth, .tint, .saturation, .vibrance]
                + StockBuilderControl.Zone.allCases.flatMap { [.splitHue($0), .splitStrength($0)] }
                + CustomStockSpec.Hue.allCases.flatMap { [.mixerHue($0), .mixerSaturation($0)] }
        case .grain: [.grainStrength, .grainShadowBias]
        case .halation: [.halationStrength, .halationGreenShare, .halationRadius]
        case .monochrome: (0..<3).map { .monochromeMix($0) } + (0..<3).map { .paperTone($0) }
        }
    }

    /// The controls of `section` that stand off their rest. A split tone's hue counts only with a strength to show it.
    func changes(in section: Section) -> [StockBuilderControl] {
        let rest = foundation, base = base
        return controls(in: section).filter { control in
            if case .splitHue(let zone) = control, recipe.splitTone[zone].strength == 0 { return false }
            return control.value(in: recipe, base: base) != control.value(in: rest, base: base)
        }
    }

    /// How many things `section` changes: its sliders off their rest, and what it holds beside them.
    func changeCount(in section: Section) -> Int {
        var count = changes(in: section).count
        let rest = foundation
        switch section {
        case .tone: if recipe.toneCurve?.hasEffect == true { count += 1 }
        case .grain: if recipe.grain.preset != rest.grain.preset { count += 1 }
        case .halation: if recipe.halation.enabled != rest.halation.enabled { count += 1 }
        case .color, .monochrome: break
        }
        return count
    }

    /// What a section says beside its name: its one change by name, how many it has, or what it is set to.
    func summary(of section: Section) -> String {
        let count = changeCount(in: section)
        switch section {
        case .grain where recipe.grain.preset == .none: return "None"
        case .halation where !recipe.halation.enabled: return "Off"
        default: break
        }
        let moved = changes(in: section)
        // What a section is set to says more than that it was set: the grain's size, and that halation is on.
        if moved.isEmpty {
            switch section {
            case .grain: return grainTitle(recipe.grain.preset)
            case .halation: return "On"
            case .tone: return count == 0 ? "No changes" : "Curve"
            case .color, .monochrome: return "No changes"
            }
        }
        if count == 1 || (moved.count == 1 && section != .tone), let control = moved.first {
            let value = slider(for: control).formatted(value(of: control))
            return "\(Self.summaryTitle(of: control)) \(value)"
        }
        return "\(count) changes"
    }

    /// A control's name where it stands alone beside its section's: "Hue" and "Strength" say whose.
    private static func summaryTitle(of control: StockBuilderControl) -> String {
        switch control {
        case .splitHue(let zone), .splitStrength(let zone): "\(zone.title) tone"
        case .mixerHue(let hue): "\(hue.rawValue.capitalized) hue"
        case .mixerSaturation(let hue): "\(hue.rawValue.capitalized) saturation"
        case .monochromeMix: "\(control.title) mix"
        case .paperTone: "\(control.title) paper"
        case .halationRadius: "Radius"
        default: control.title
        }
    }

    /// Puts `section` back as the base gives it.
    func reset(_ section: Section) {
        let rest = foundation
        var changed = recipe
        switch section {
        case .tone:
            changed.contrast = rest.contrast
            changed.shadowToe = rest.shadowToe
            changed.highlightShoulder = rest.highlightShoulder
            changed.toneCurve = nil
            curvePoint = -1
        case .color:
            changed.warmth = rest.warmth
            changed.tint = rest.tint
            changed.saturation = rest.saturation
            changed.vibrance = rest.vibrance
            changed.splitTone = rest.splitTone
            changed.colorShift = rest.colorShift
        case .grain: changed.grain = rest.grain
        case .halation: changed.halation = rest.halation
        case .monochrome:
            changed.monochromeMixer = nil
            changed.paperTone = nil
        }
        recipe = changed
    }

    /// Back to the stock as the builder opened on it.
    func resetAll() {
        name = presentation.name
        recipe = presentation.spec
        curvePoint = -1
        // A speed being typed was for the recipe before, whether or not this one's speed is another.
        isEnteringBoxSpeed = false
    }

    /// Gives the recipe another base: its speed, grain and halation become that base's, as a film's are its own, and a
    /// monochrome recipe's channel mix and paper tone go with the base they were made for.
    func changeBase(_ choice: CustomStockSpec.Base) {
        guard choice != recipe.base, !isBaked else { return }
        var changed = recipe
        changed.base = choice
        let stock: Stock? = if case .derived(let id) = choice { stocks.first { $0.id == id } } else { nil }
        let rest = stock.map(CustomStockSpec.init(derivedFrom:)) ?? CustomStockSpec(base: choice)
        changed.boxSpeed = rest.boxSpeed
        changed.grain = rest.grain
        changed.halation = rest.halation
        changed.monochromeMixer = nil
        changed.paperTone = nil
        recipe = changed
        // The base brings its own speed, and what was being typed for the last one goes with it, even where the two are one.
        isEnteringBoxSpeed = false
        if !sections.contains(where: { $0 == openSection }) { openSection = .tone }
    }

    /// The grain presets a recipe may take: the base's own only where the base has grain.
    var grainChoices: [CustomStockSpec.Grain.Preset] {
        CustomStockSpec.Grain.Preset.allCases.filter { $0 != .inherited || base?.grain != nil }
    }

    func grainTitle(_ preset: CustomStockSpec.Grain.Preset) -> String {
        switch preset {
        case .none: "None"
        case .fine: "Fine"
        case .medium: "Medium"
        case .coarse: "Coarse"
        case .monochrome: "Silver"
        case .inherited: base.map { "\($0.displayName)’s" } ?? "The base’s"
        }
    }

    /// The speeds a box carries, in thirds of a stop over the range a recipe may have (50 to 3200, `CustomStockCompiler`).
    static let boxSpeeds: [Float] = [50, 64, 80, 100, 125, 160, 200, 250, 320, 400, 500, 640, 800, 1000, 1250, 1600, 2000, 2500, 3200]

    /// The Box speed menu's choices: every speed a box carries, with the recipe's own where it is none of them, as a recipe
    /// made before the menu or a base's own speed may be.
    var boxSpeeds: [Float] {
        Self.boxSpeeds.contains(recipe.boxSpeed) ? Self.boxSpeeds : (Self.boxSpeeds + [recipe.boxSpeed]).sorted()
    }

    /// The speeds a recipe may have (`CustomStockCompiler`).
    static let boxSpeedRange: ClosedRange<Float> = 50...3200

    /// What the Box speed row says of a text typed in its Custom field that is no speed.
    static let boxSpeedLimits = "Enter ISO 50 to 3200."

    /// The speed typed in the Box speed row's Custom field: a whole number in the range a recipe may have, with or without
    /// "ISO" before it. Nothing for any other text.
    static func boxSpeed(typed text: String) -> Float? {
        var text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.lowercased().hasPrefix("iso") { text = text.dropFirst(3).trimmingCharacters(in: .whitespaces) }
        guard !text.isEmpty else { return nil }
        var speed = 0
        for character in text {
            // A digit of any script; a number above the range is refused before it can overflow.
            guard let digit = character.wholeNumberValue, digit < 10, speed < 100_000 else { return nil }
            speed = speed * 10 + digit
        }
        return boxSpeedRange.contains(Float(speed)) ? Float(speed) : nil
    }

    /// The Box speed row's Custom field is up, with a speed being typed in it, or one it refused left in it. Escape puts the
    /// menu back while it is (`escape`), and closes the builder once it is not.
    var isEnteringBoxSpeed = false

    /// Takes the speed typed in the Custom field as the recipe's; false for a text that is none, which changes nothing.
    @discardableResult func setBoxSpeed(typed text: String) -> Bool {
        guard let speed = Self.boxSpeed(typed: text) else { return false }
        if speed != recipe.boxSpeed { recipe.boxSpeed = speed }
        return true
    }

    var curves: ToneCurves { recipe.toneCurve ?? .identity }

    func setCurve(_ curve: ChannelCurve) {
        guard let changed = try? curves.setting(curveChannel, to: curve) else { return }
        recipe.toneCurve = changed.isIdentity ? nil : changed
    }

    var canisterColor: Stock.CanisterColor {
        let color = recipe.canisterColor
        guard color.count == 3 else { return .init(red: 0.29, green: 0.49, blue: 0.55) }
        return .init(red: color[0], green: color[1], blue: color[2])
    }

    // MARK: The frame

    /// The frames the stock can be tried on: those the roll's sheet shows.
    var frames: [Frame] { model.shownFrames }

    /// Where the frame is among them, from 1, and how many there are.
    var position: (index: Int, count: Int)? {
        guard let frame, let index = frames.firstIndex(where: { $0.url == frame.url }) else { return nil }
        return (index + 1, frames.count)
    }

    func canStep(by step: Int) -> Bool {
        guard let position else { return false }
        return (1...position.count).contains(position.index + step)
    }

    /// Tries the stock on the next frame, or the one before. The roll's own selection stays where it is.
    func stepFrame(by step: Int) {
        guard canStep(by: step), let position else { return }
        show(frames[position.index - 1 + step])
    }

    /// The roll under the builder was closed or another opened: the stock is tried on that roll's frame, or on none.
    func follow(_ frames: [Frame], selected: Frame?) {
        guard let frame else {
            if let selected { show(selected) }
            return
        }
        if !frames.contains(where: { $0.url == frame.url }) {
            if let selected { show(selected) } else { clearFrame() }
        }
    }

    private func clearFrame() {
        frame = nil
        before = nil
        after = nil
        previewMessage = nil
        zoom = FrameZoom()
        room = nil
        isHoldingBefore = false
    }

    private func show(_ next: Frame) {
        guard next.url != frame?.url else { return }
        frame = next
        before = nil
        after = nil
        previewMessage = nil
        zoom = FrameZoom()
        room = nil
        isHoldingBefore = false
    }

    /// The frame's stock as it develops now, for the photograph's left side.
    var beforeName: String {
        guard let frame else { return "Now" }
        return model.stockName(for: frame) ?? "Now"
    }

    // MARK: Zoom

    private var zoomAnimation: Animation? {
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? nil : Graphite.Motion.settle
    }

    /// The stage's room changed: a window resize, another display, the raw's own size arriving.
    func reframe(to next: FrameZoom.Room) {
        guard room != next else { return }
        zoom = room.map { zoom.reframed(from: $0, to: next) } ?? zoom.settled(in: next)
        room = next
    }

    var magnification: Magnification {
        guard let room, !zoom.isFitted else { return .fit }
        return zoom.scale == room.actualScale ? .actual : .other
    }

    func zoom(_ step: FrameZoom.Step) {
        guard let room else { return }
        withAnimation(zoomAnimation) { zoom = zoom.stepped(step, in: room) }
    }

    func pinch(by magnification: CGFloat, at anchor: CGPoint, ended: Bool) {
        guard let room else { return }
        if magnification != 0 {
            zoom = zoom.zoomed(to: zoom.scale * (1 + magnification), around: anchor, in: room, floor: FrameZoom.pinchFloor)
        }
        if ended { withAnimation(zoomAnimation) { zoom = zoom.settled(in: room) } }
    }

    /// A double click or a smart zoom: to the raw's own pixels about the pointer, and back to fitting.
    func toggleZoom(at anchor: CGPoint) {
        guard let room else { return }
        withAnimation(zoomAnimation) { zoom = zoom.toggled(around: anchor, in: room) }
    }

    /// Moves a zoomed photograph; `false`, leaving the event to others, for a fitted one.
    @discardableResult
    func pan(by delta: CGSize, ended: Bool) -> Bool {
        guard let room, zoom.isZoomed else { return false }
        zoom = zoom.panned(by: delta, in: room)
        if ended { zoom = zoom.settled(in: room) }
        return true
    }

    // MARK: The pictures

    /// How long a control or the zoom rests before a picture is rendered for it; the one up stays meanwhile.
    static let previewSettle = Duration.milliseconds(75)

    /// The preview's stock. While a control moves it is a draft with `CustomStockCompiler.previewSize` points a side, compiled in
    /// a few milliseconds; `faithful` is the stock as Save compiles it, fifty times the work, which the preview shows once the
    /// controls rest. On a look imported at `CubeImporter.gridSize` points, whose finer print Save keeps
    /// (`CustomStockCompiler.printSize`), it is nearly four times that again: 30 ms to 8.5 in release (measured, 2026-12-08).
    /// A draft's points are most of a stop apart and its tones run straight between them: over gray and tinted
    /// ramps it prints up to 11 of 255 levels from the saved stock on a neutral base and 6 on Portra 400, and its local
    /// contrast is up to 2.7 times the saved stock's or as little as 1/2.7 of it (measured, 2026-11-28). A baked frame's look
    /// is always the saved size, whose settings are read from its tables.
    nonisolated static func compilePreview(_ recipe: CustomStockSpec, draftID: UUID, base: Stock?, faithful: Bool = false) throws -> Stock {
        try CustomStockCompiler.compile(recipe, id: "preview-\(draftID.uuidString)", name: "Stock Builder Preview", base: base,
                                        size: isFaithfulDraft(recipe) || faithful ? CustomStockCompiler.saveSize : CustomStockCompiler.previewSize)
    }

    /// Whether `recipe`'s draft is already the stock as Save compiles it.
    nonisolated static func isFaithfulDraft(_ recipe: CustomStockSpec) -> Bool { recipe.frameLook != nil }

    /// The frame as it develops now, at the stage's pixels: the frame view's own film of that size (`FilmPreviews.frameFilm`),
    /// which is already made when the builder opens over the frame view.
    func loadBefore(pixels: Int, space: OutputSpace) async {
        guard let frame, let films = model.films else { return }
        if before != nil {
            do { try await Task.sleep(for: Self.previewSettle) } catch { return }
        }
        await takeBefore(of: frame, films: films, pixels: pixels, space: space)
    }

    private func takeBefore(of frame: Frame, films: FilmPreviews, pixels: Int, space: OutputSpace) async {
        let index = model.stockIndex(for: frame)
        guard let image = await films.frameFilm(frame, stock: index, stockOverride: model.previewStock(for: frame, stock: index),
                                                settings: model.settings(for: frame, stock: index),
                                                space: space, pixels: pixels, priority: .high),
              !Task.isCancelled, frame.url == self.frame?.url else { return }
        before = image
    }

    /// The preview's stock for `recipe`, a draft or the `faithful` one, compiled when the one kept is of another recipe or base, or
    /// is a draft where the faithful one is asked for.
    private func previewStock(for recipe: CustomStockSpec, faithful: Bool) async throws -> Stock {
        let base = self.base
        if let compiled, compiled.recipe == recipe, compiled.base == base?.id, compiled.faithful || !faithful { return compiled.stock }
        let draftID = presentation.id
        let compile = Task.detached(priority: .userInitiated) {
            try Self.compilePreview(recipe, draftID: draftID, base: base, faithful: faithful)
        }
        let stock = try await withTaskCancellationHandler { try await compile.value } onCancel: { compile.cancel() }
        try Task.checkCancellation()
        compiled = (recipe, base?.id, faithful || Self.isFaithfulDraft(recipe), stock)
        return stock
    }

    /// What `frame` is rendered with through the preview's `stock`.
    func previewSettings(for frame: Frame, stock: Stock, recipe: CustomStockSpec) throws -> DevelopSettings {
        if recipe.frameLook != nil { return model.draftSettings(for: frame, stock: stock) }
        let geometry = ManualAdjustments.identity.settingLens(model.lensSettings(for: frame))
        let labBalance = RollControls(labBalance: .neutral).settings(for: stock).labBalance
        var settings = DevelopSettings(labBalance: labBalance, grain: stock.grain == nil ? 0 : 1, grainSeed: frame.grainSeed,
                                       halation: stock.halation != nil, sharpen: true,
                                       manual: try .init(adjustments: geometry.withoutRemovals, referenceStops: 0))
        // The frame's own output gamut mapping, so the picture differs from its Before by the stock alone.
        settings.outputGamut = model.outputGamut(for: frame)
        return settings
    }

    /// The frame through the stock being made, at the stage's pixels from the frame view's decode of them: through a draft of
    /// the stock at once, so the picture follows a control as it moves. Once nothing has changed for `FilmPreviews.refineSettle`
    /// it is rendered through the stock as Save compiles it, and that decode is refined as the frame view refines its own, the
    /// frame's film beside it rendered from it again; no refinement during a develop, whose memory gate does not count it.
    func renderAfter(pixels: Int, space: OutputSpace) async {
        guard let frame, let films = model.films else { return }
        let recipe = recipe
        guard !isBaseMissing else {
            after = nil
            previewMessage = "This stock’s base is no longer installed. Choose another base to see it."
            return
        }
        do {
            // The first picture comes as soon as it can; the next waits for the control to rest.
            if after != nil { try await Task.sleep(for: Self.previewSettle) }
            func show(_ stock: Stock) async throws -> DevelopSettings {
                let settings = try previewSettings(for: frame, stock: stock, recipe: recipe)
                let image = try await films.uninstalledStockPreview(frame, stock: stock, settings: settings, space: space, pixels: pixels)
                try Task.checkCancellation()
                guard frame.url == self.frame?.url else { throw CancellationError() }
                after = image
                previewMessage = image == nil ? "This frame’s RAW could not be read." : nil
                return settings
            }
            let draft = try await previewStock(for: recipe, faithful: false)
            let settings = try await show(draft)
            guard after != nil else { return }
            try await Task.sleep(for: FilmPreviews.refineSettle)
            let wasDraft = compiled?.faithful != true
            let stock = try await previewStock(for: recipe, faithful: true)
            var refined = false
            if !model.isDeveloping, !films.isFrameDecodeRefined(frame, lens: settings.lens, pixels: pixels) {
                refined = await films.refineFrame(frame, lens: settings.lens, pixels: pixels)
                try Task.checkCancellation()
            }
            if wasDraft || refined { _ = try await show(stock) }
            if refined { await takeBefore(of: frame, films: films, pixels: pixels, space: space) }
        } catch {
            guard !Task.isCancelled, !(error is CancellationError) else { return }
            previewMessage = "This stock can’t be shown yet: \(error)"
        }
    }

    // MARK: Saving

    /// Why Save is not offered, in the panel's words; nothing when it is.
    var saveObstacle: String? {
        if isBaseMissing { return "Choose a base that is installed." }
        if trimmedName.isEmpty { return "Name the stock to save it." }
        return nil
    }

    var canSave: Bool { !isSaving && saveObstacle == nil }

    /// Save was pressed: the panel asks its rows for what is still being typed in them, and saves once they have answered.
    func prepareToSave() { isSaveHeld = false }

    /// A row could not take what was typed in it: the save it was asked for is not made, and the row says why.
    func holdSave() { isSaveHeld = true }

    /// Compiles the stock as it is saved and installs it with its recipe, so it can be opened here again; then closes the
    /// builder and says so over the roll.
    func save() {
        guard canSave, !isSaveHeld else { return }
        let name = trimmedName, recipe = recipe, base = base, store = store
        let existing = presentation.stockID
        let reserved = Set(stocks.map(\.id))
        isSaving = true
        saveError = nil
        Task {
            defer { isSaving = false }
            do {
                try await Task.detached(priority: .userInitiated) {
                    let label = String(name.prefix(100)) + "-" + UUID().uuidString.prefix(8)
                    let id = existing ?? UserStockStore.makeID(from: label, existingIDs: reserved)
                    var recipe = recipe
                    // The exact stock a derived recipe was made on, read here off the main actor: its digest reads every LUT.
                    if case .derived = recipe.base, let base { recipe.foundationDigest = base.digest }
                    let stock = try CustomStockCompiler.compile(recipe, id: id, name: name, base: base)
                    let encoder = JSONEncoder()
                    encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
                    let data = try encoder.encode(recipe)
                    if existing != nil { try store.save(stock, specData: data) } else { try store.install(stock, specData: data) }
                }.value
                model.reloadUserStocks()
                model.message = "Saved \(name)"
                model.closeStockBuilder()
            } catch {
                saveError = "The stock could not be saved: \(error)"
            }
        }
    }

    /// Escape, wherever the keyboard is in the builder: it puts the Box speed menu back where the Custom field is up, with
    /// the speed as it was, and closes the builder otherwise.
    func escape() {
        if isEnteringBoxSpeed { isEnteringBoxSpeed = false } else { close() }
    }

    /// The close button, and Escape with nothing of its own to leave (`escape`): at once for a stock nothing was done to, and
    /// after asking for one that was.
    func close() {
        guard !isSaving else { return }
        if isChanged { isAskingToDiscard = true } else { model.closeStockBuilder() }
    }

    func discard() {
        isAskingToDiscard = false
        model.closeStockBuilder()
    }
}
