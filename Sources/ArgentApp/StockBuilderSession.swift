import ArgentCore
import ArgentRoll
import Observation
import SwiftUI

@MainActor @Observable final class StockBuilderSession: Identifiable {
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

    enum Magnification: Hashable, Sendable { case fit, actual, other }

    let presentation: StockBuilderPresentation
    private unowned let model: RollModel
    private let store: UserStockStore
    nonisolated var id: UUID { presentation.id }

    var name: String
    var recipe: CustomStockSpec

    var openSection: Section? = .tone
    var isCurveShown = false
    var isSplitToneShown = false
    var isMixerShown = false
    var curveChannel = ToneCurves.Channel.tone
    var curvePoint = -1
    var splitZone = StockBuilderControl.Zone.shadows
    var mixerHue = CustomStockSpec.Hue.red
    var isAskingToDiscard = false

    private(set) var frame: Frame?
    private(set) var before: CGImage?
    private(set) var after: CGImage?
    private(set) var previewMessage: String?
    var isSplit = true
    var split: CGFloat = 0.5
    var isHoldingBefore = false
    var zoom = FrameZoom()
    @ObservationIgnored private(set) var room: FrameZoom.Room?

    private(set) var isSaving = false
    private(set) var saveError: String?
    @ObservationIgnored private var isSaveHeld = false

    @ObservationIgnored private var compiled: (recipe: CustomStockSpec, base: String?, faithful: Bool, stock: Stock)?

    init(model: RollModel, store: UserStockStore, presentation: StockBuilderPresentation) {
        self.model = model
        self.store = store
        self.presentation = presentation
        name = presentation.name
        recipe = presentation.spec
        frame = presentation.frame
    }

    var stocks: [Stock] { model.films?.stocks ?? [] }

    var base: Stock? {
        guard case .derived(let id) = recipe.base else { return nil }
        return stocks.first { $0.id == id }
    }

    var isBaseMissing: Bool {
        if case .derived = recipe.base { return base == nil }
        return false
    }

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

    var isBaked: Bool { recipe.frameLook != nil }

    var foundation: CustomStockSpec { base.map(CustomStockSpec.init(derivedFrom:)) ?? CustomStockSpec(base: recipe.base) }

    var isMonochrome: Bool { recipe.defaultMonochromeMixer(inheriting: base) != nil }

    var sections: [Section] { Section.allCases.filter { $0 != .monochrome || isMonochrome } }

    var isEditing: Bool { presentation.stockID != nil }
    var title: String { isEditing ? "Edit stock" : "New stock" }
    var trimmedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    var shownName: String { trimmedName.isEmpty ? "New stock" : trimmedName }
    var isChanged: Bool { recipe != presentation.spec || name != presentation.name }

    func value(of control: StockBuilderControl) -> Float { control.value(in: recipe, base: base) }

    func set(_ control: StockBuilderControl, to value: Float) {
        var changed = recipe
        control.set(value, in: &changed, base: base)
        if changed != recipe { recipe = changed }
    }

    func slider(for control: StockBuilderControl) -> AdjustmentSliderSpec { control.slider(foundation: foundation, base: base) }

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

    func changes(in section: Section) -> [StockBuilderControl] {
        let rest = foundation, base = base
        return controls(in: section).filter { control in
            if case .splitHue(let zone) = control, recipe.splitTone[zone].strength == 0 { return false }
            return control.value(in: recipe, base: base) != control.value(in: rest, base: base)
        }
    }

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

    func summary(of section: Section) -> String {
        let count = changeCount(in: section)
        switch section {
        case .grain where recipe.grain.preset == .none: return "None"
        case .halation where !recipe.halation.enabled: return "Off"
        default: break
        }
        let moved = changes(in: section)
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

    func resetAll() {
        name = presentation.name
        recipe = presentation.spec
        curvePoint = -1
        isEnteringBoxSpeed = false
    }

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
        isEnteringBoxSpeed = false
        if !sections.contains(where: { $0 == openSection }) { openSection = .tone }
    }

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

    static let boxSpeeds: [Float] = [50, 64, 80, 100, 125, 160, 200, 250, 320, 400, 500, 640, 800, 1000, 1250, 1600, 2000, 2500, 3200]

    var boxSpeeds: [Float] {
        Self.boxSpeeds.contains(recipe.boxSpeed) ? Self.boxSpeeds : (Self.boxSpeeds + [recipe.boxSpeed]).sorted()
    }

    static let boxSpeedRange: ClosedRange<Float> = 50...3200

    static let boxSpeedLimits = "Enter ISO 50 to 3200."

    static func boxSpeed(typed text: String) -> Float? {
        var text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.lowercased().hasPrefix("iso") { text = text.dropFirst(3).trimmingCharacters(in: .whitespaces) }
        guard !text.isEmpty else { return nil }
        var speed = 0
        for character in text {
            guard let digit = character.wholeNumberValue, digit < 10, speed < 100_000 else { return nil }
            speed = speed * 10 + digit
        }
        return boxSpeedRange.contains(Float(speed)) ? Float(speed) : nil
    }

    var isEnteringBoxSpeed = false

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

    var frames: [Frame] { model.shownFrames }

    var position: (index: Int, count: Int)? {
        guard let frame, let index = frames.firstIndex(where: { $0.url == frame.url }) else { return nil }
        return (index + 1, frames.count)
    }

    func canStep(by step: Int) -> Bool {
        guard let position else { return false }
        return (1...position.count).contains(position.index + step)
    }

    func stepFrame(by step: Int) {
        guard canStep(by: step), let position else { return }
        show(frames[position.index - 1 + step])
    }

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

    var beforeName: String {
        guard let frame else { return "Now" }
        return model.stockName(for: frame) ?? "Now"
    }

    private var zoomAnimation: Animation? {
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? nil : Graphite.Motion.settle
    }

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

    func toggleZoom(at anchor: CGPoint) {
        guard let room else { return }
        withAnimation(zoomAnimation) { zoom = zoom.toggled(around: anchor, in: room) }
    }

    @discardableResult
    func pan(by delta: CGSize, ended: Bool) -> Bool {
        guard let room, zoom.isZoomed else { return false }
        zoom = zoom.panned(by: delta, in: room)
        if ended { zoom = zoom.settled(in: room) }
        return true
    }

    static let previewSettle = Duration.milliseconds(75)

    nonisolated static func compilePreview(_ recipe: CustomStockSpec, draftID: UUID, base: Stock?, faithful: Bool = false) throws -> Stock {
        try CustomStockCompiler.compile(recipe, id: "preview-\(draftID.uuidString)", name: "Stock Builder Preview", base: base,
                                        size: isFaithfulDraft(recipe) || faithful ? CustomStockCompiler.saveSize : CustomStockCompiler.previewSize)
    }

    nonisolated static func isFaithfulDraft(_ recipe: CustomStockSpec) -> Bool { recipe.frameLook != nil }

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

    func previewSettings(for frame: Frame, stock: Stock, recipe: CustomStockSpec) throws -> DevelopSettings {
        if recipe.frameLook != nil { return model.draftSettings(for: frame, stock: stock) }
        let geometry = ManualAdjustments.identity.settingLens(model.lensSettings(for: frame))
        let labBalance = RollControls(labBalance: .neutral).settings(for: stock).labBalance
        var settings = DevelopSettings(labBalance: labBalance, grain: stock.grain == nil ? 0 : 1, grainSeed: frame.grainSeed,
                                       halation: stock.halation != nil, sharpen: true,
                                       manual: try .init(adjustments: geometry.withoutRemovals, referenceStops: 0))
        settings.outputGamut = model.outputGamut(for: frame)
        return settings
    }

    func renderAfter(pixels: Int, space: OutputSpace) async {
        guard let frame, let films = model.films else { return }
        let recipe = recipe
        guard !isBaseMissing else {
            after = nil
            previewMessage = "This stock’s base is no longer installed. Choose another base to see it."
            return
        }
        do {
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

    var saveObstacle: String? {
        if isBaseMissing { return "Choose a base that is installed." }
        if trimmedName.isEmpty { return "Name the stock to save it." }
        return nil
    }

    var canSave: Bool { !isSaving && saveObstacle == nil }

    func prepareToSave() { isSaveHeld = false }

    func holdSave() { isSaveHeld = true }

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

    func escape() {
        if isEnteringBoxSpeed { isEnteringBoxSpeed = false } else { close() }
    }

    func close() {
        guard !isSaving else { return }
        if isChanged { isAskingToDiscard = true } else { model.closeStockBuilder() }
    }

    func discard() {
        isAskingToDiscard = false
        model.closeStockBuilder()
    }
}
