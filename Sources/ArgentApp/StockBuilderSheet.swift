import AppKit
import ArgentCore
import ArgentRoll
import SwiftUI

struct StockBuilderSheet: View {
    let model: RollModel
    let store: UserStockStore
    let presentation: StockBuilderPresentation

    @Environment(\.dismiss) private var dismiss
    @Environment(\.displayScale) private var displayScale
    @State private var name: String
    @State private var spec: CustomStockSpec
    @State private var before: CGImage?
    @State private var after: CGImage?
    /// The preview's pane, in points, once it is laid out.
    @State private var pane = CGSize.zero
    /// The preview's stock and what it was compiled from, so a zoom renders the same stock at another size and compiles nothing.
    /// `faithful` once it is the stock as Save compiles it (`compilePreview`).
    @State private var compiled: (recipe: CustomStockSpec, base: String?, faithful: Bool, stock: Stock)?
    @State private var previewMessage: String?
    @State private var saveError: String?
    @State private var saving = false
    @State private var split = 0.5
    @State private var zoom = 1.0
    @State private var channel = ToneCurves.Channel.tone
    @State private var point = 0

    init(model: RollModel, store: UserStockStore, presentation: StockBuilderPresentation) {
        self.model = model
        self.store = store
        self.presentation = presentation
        _name = State(initialValue: presentation.name)
        _spec = State(initialValue: presentation.spec)
    }

    private var stocks: [Stock] { model.films?.stocks ?? [] }
    private var base: Stock? {
        guard case .derived(let id) = spec.base else { return nil }
        return stocks.first { $0.id == id }
    }
    private var missingBase: Bool {
        if case .derived = spec.base { return base == nil }
        return false
    }
    private var trimmedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(presentation.stockID == nil ? "Custom Stock Builder" : "Edit Custom Stock").font(.title2)
            HStack(alignment: .top, spacing: 20) {
                preview
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                Form {
                    foundation
                    tone
                    color
                    physical
                    identity
                }
                .formStyle(.grouped)
                .frame(width: 335)
            }
            .disabled(saving)
            if let saveError { Text(saveError).foregroundStyle(.red).textSelection(.enabled) }
            HStack {
                Button("Reset") {
                    name = presentation.name
                    spec = presentation.spec
                    point = 0
                }
                .disabled(saving)
                Spacer()
                if saving { ProgressView().controlSize(.small) }
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction).disabled(saving)
                Button(presentation.stockID == nil ? "Save Stock" : "Save Changes", action: save)
                    .keyboardShortcut(.defaultAction)
                    .disabled(saving || trimmedName.isEmpty || missingBase)
            }
        }
        .padding(22)
        .frame(width: 872, height: 660)
        .interactiveDismissDisabled(saving)
        .task(id: BeforeKey(space: model.output.space, pixels: previewPixels)) { await renderBefore() }
        .task(id: previewKey) { await renderAfter(spec, in: model.output.space) }
    }

    private var previewLayout: StockPreviewLayout {
        StockPreviewLayout(pane: pane, zoom: zoom, displayScale: displayScale)
    }

    /// The longer side the preview's two pictures are rendered at, the pane's own pixels at this zoom, so each is shown one to
    /// one; `nil` with no frame, and until the pane is laid out.
    private var previewPixels: Int? {
        presentation.frame.flatMap { previewLayout.renderPixels($0, isDeveloping: model.isDeveloping) }
    }

    /// How long the zoom stays the same before the pictures are rendered for it; the ones up are scaled meanwhile.
    private static let previewSettle = Duration.milliseconds(75)

    private struct BeforeKey: Equatable {
        let space: OutputSpace
        let pixels: Int?
    }

    private struct PreviewKey: Equatable {
        let spec: CustomStockSpec
        let space: OutputSpace
        let pixels: Int?
        /// A develop holds the decode's refinement back (`renderAfter`). Unzoomed, the preview's pixels are the same during
        /// one and after it, so this is what renders the preview again, refined, once the develop ends, as the frame view's
        /// own refinement waits on it (`RefineRequest`).
        let isDeveloping: Bool
        let aim: PrintAim?
        let controls: RollControls?
        let manual: ManualEdit?
    }

    private var previewKey: PreviewKey {
        let frame = spec.frameLook == nil ? nil : presentation.frame
        return PreviewKey(spec: spec, space: model.output.space, pixels: previewPixels, isDeveloping: model.isDeveloping,
                          aim: frame.map { model.printAim(for: $0) },
                          controls: frame.map { model.controls(for: $0) }, manual: frame.flatMap { model.manualEdits[$0.url] })
    }

    /// The preview's stock. While a control moves it is a draft with `CustomStockCompiler.previewSize` points a side, compiled in
    /// a few milliseconds; `faithful` is the stock as Save compiles it, fifty times the work, which the preview shows once the
    /// controls rest. A draft's points are most of a stop apart and its tones run straight between them: over gray and tinted
    /// ramps it prints up to 11 of 255 levels from the saved stock on a neutral base and 6 on Portra 400, and its local
    /// contrast is up to 2.7 times the saved stock's or as little as 1/2.7 of it (measured, 2026-11-28). A baked frame's look
    /// is always the saved size, whose settings are read from its tables.
    nonisolated static func compilePreview(_ recipe: CustomStockSpec, draftID: UUID, base: Stock?, faithful: Bool = false) throws -> Stock {
        try CustomStockCompiler.compile(recipe, id: "preview-\(draftID.uuidString)", name: "Stock Builder Preview", base: base,
                                        size: isFaithfulDraft(recipe) || faithful ? CustomStockCompiler.saveSize : CustomStockCompiler.previewSize)
    }

    /// Whether `recipe`'s draft is already the stock as Save compiles it.
    nonisolated static func isFaithfulDraft(_ recipe: CustomStockSpec) -> Bool { recipe.frameLook != nil }

    private var preview: some View {
        VStack {
            ScrollView([.horizontal, .vertical]) { previewContent }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .onGeometryChange(for: CGSize.self) { $0.size } action: { pane = $0 }
                .background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
                .clipShape(RoundedRectangle(cornerRadius: 8))
            HStack {
                Text("Before")
                Slider(value: $split, in: 0...1) { Text("Compare divider") }.labelsHidden()
                Text("After")
            }
            .disabled(before == nil || after == nil)
            Slider(value: $zoom, in: 1...3) { Text("Zoom") }
                .disabled(after == nil)
            if let previewMessage, after != nil { Text(previewMessage).font(.caption).foregroundStyle(.secondary) }
        }
    }

    /// What the pane scrolls: the two pictures in the box the layout gives them, the frame's film under the divider's left and
    /// the stock being made on its right.
    @ViewBuilder private var previewContent: some View {
        if let frame = presentation.frame, let after {
            let layout = previewLayout
            let box = layout.box(frame, showing: after), corner = layout.corner(of: box), content = layout.content(for: box)
            ZStack {
                StockPreviewPicture(image: after, displayScale: displayScale).accessibilityLabel("After")
                if let before {
                    StockPreviewPicture(image: before, displayScale: displayScale)
                        .mask(alignment: .leading) { Rectangle().frame(width: box.width * split) }
                        .accessibilityLabel("Before")
                    Rectangle().fill(.white).frame(width: 1, height: box.height)
                        .position(x: box.width * split, y: box.height / 2)
                        .accessibilityHidden(true)
                }
            }
            .frame(width: box.width, height: box.height)
            .padding(.leading, corner.x)
            .padding(.top, corner.y)
            .frame(width: content.width, height: content.height, alignment: .topLeading)
        } else {
            Group {
                if let previewMessage {
                    Text(previewMessage).foregroundStyle(.secondary).padding()
                } else if presentation.frame == nil {
                    Text("Open or select a frame to see a live preview.").foregroundStyle(.secondary).padding()
                } else {
                    ProgressView("Preparing preview")
                }
            }
            .frame(width: pane.width, height: pane.height)
        }
    }

    private var foundation: some View {
        Section("Foundation") {
            Picker("Base", selection: Binding(get: { spec.base }, set: changeBase)) {
                Text("Neutral").tag(CustomStockSpec.Base.neutral)
                Text("Monochrome").tag(CustomStockSpec.Base.monochrome)
                ForEach(stocks.filter { $0.id != presentation.stockID && (!$0.isUserStock || $0.id == base?.id) }, id: \.id) { stock in
                    Text(stock.displayName).tag(CustomStockSpec.Base.derived(stockID: stock.id))
                }
                if case .derived(let id) = spec.base, missingBase { Text("Missing: \(id)").tag(spec.base) }
            }
            .disabled(spec.frameLook != nil)
            if spec.frameLook != nil {
                Text("Baked from the frame’s global look. Masks, lens corrections and local Auto tone aren’t included. Highlights and Shadows use a per-pixel approximation.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            TextField("Box Speed (ISO 50–3200)", value: $spec.boxSpeed, format: .number.grouping(.never))
        }
    }

    private func changeBase(_ choice: CustomStockSpec.Base) {
        guard choice != spec.base else { return }
        spec.base = choice
        let foundation = base.map(CustomStockSpec.init(derivedFrom:)) ?? .init(base: choice)
        spec.boxSpeed = foundation.boxSpeed
        spec.grain = foundation.grain
        spec.halation = foundation.halation
        spec.monochromeMixer = nil
        spec.paperTone = nil
    }

    private var tone: some View {
        Section("Tone") {
            slider("Contrast", $spec.contrast, 0.25...4)
            slider("Shadow Toe", $spec.shadowToe, 0...1)
            slider("Highlight Shoulder", $spec.highlightShoulder, 0...1)
            DisclosureGroup("Tone Curves") {
                Picker("Channel", selection: $channel) {
                    ForEach(ToneCurves.Channel.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                let curves = spec.toneCurve ?? .identity
                CurveGraph(curve: Binding(get: { (spec.toneCurve ?? .identity).curve(for: channel) },
                                         set: { spec.toneCurve = try? (spec.toneCurve ?? .identity).setting(channel, to: $0) }),
                           selectedPoint: $point, channel: $channel, version: curves.version,
                           pointMode: true, histogram: [], onEditingChanged: { _ in })
                    .frame(height: 200)
                Button("Clear Curves") { spec.toneCurve = nil; point = 0 }
            }
        }
    }

    private var color: some View {
        Section("Color") {
            slider("Warmth", $spec.warmth, -1...1)
            slider("Tint", $spec.tint, -1...1)
            slider("Saturation", $spec.saturation, 0...2)
            slider("Vibrance", $spec.vibrance, -1...1)
            DisclosureGroup("Split Tone") {
                tint("Shadows", $spec.splitTone.shadows)
                tint("Midtones", $spec.splitTone.midtones)
                tint("Highlights", $spec.splitTone.highlights)
            }
            DisclosureGroup("Six-Hue Color") {
                ForEach(CustomStockSpec.Hue.allCases, id: \.self) { hue in
                    let shift = Binding(get: { spec.colorShift[hue] ?? .init() }, set: { spec.colorShift[hue] = $0 })
                    slider("\(hue.rawValue.capitalized) Hue", shift.hue, -60...60)
                    slider("\(hue.rawValue.capitalized) Saturation", shift.saturation, -1...1)
                }
            }
            if let mixer = spec.defaultMonochromeMixer(inheriting: base) {
                DisclosureGroup("Monochrome Mixer & Paper") {
                    ForEach(0..<3) { i in
                        let label = ["Red", "Green", "Blue"][i]
                        slider("\(label) Mix", component($spec.monochromeMixer, i, default: mixer), 0...1)
                        slider("\(label) Paper", component($spec.paperTone, i, default: SIMD3(repeating: 1)), 0...2)
                    }
                }
            }
        }
    }

    private var physical: some View {
        Section("Grain & Halation") {
            Picker("Grain", selection: $spec.grain.preset) {
                ForEach(CustomStockSpec.Grain.Preset.allCases.filter { $0 != .inherited || base?.grain != nil }, id: \.self) {
                    Text($0.rawValue.capitalized).tag($0)
                }
            }
            if spec.grain.preset != .none {
                slider("Strength", $spec.grain.strength, 0...2)
                slider("Shadow Bias", $spec.grain.shadowBias, -1...1)
            }
            Toggle("Halation", isOn: $spec.halation.enabled)
            if spec.halation.enabled {
                slider("Strength", $spec.halation.strength, spec.halationStrengthRange)
                slider("Green Share", $spec.halation.greenShare, 0...1)
                slider("Radius (µm)", $spec.halation.radiusMicrometres, 60...350)
            }
        }
    }

    private var identity: some View {
        Section("Identity") {
            TextField("Name", text: $name)
            TextField("Description", text: $spec.characterLine)
            ColorPicker("Canister Color", selection: Binding(get: {
                let c = spec.canisterColor
                guard c.count == 3 else { return .accentColor }
                return Color(red: Double(c[0]), green: Double(c[1]), blue: Double(c[2]))
            }, set: {
                if let c = NSColor($0).usingColorSpace(.sRGB) {
                    spec.canisterColor = [c.redComponent, c.greenComponent, c.blueComponent].map { Float(min(max($0, 0), 1)) }
                }
            }), supportsOpacity: false)
        }
    }

    private func tint(_ label: String, _ value: Binding<CustomStockSpec.Tint>) -> some View {
        Group {
            slider("\(label) Hue", value.hue, 0...360)
            slider("\(label) Strength", value.strength, 0...1)
        }
    }

    private func slider(_ label: String, _ value: Binding<Float>, _ range: ClosedRange<Float>) -> some View {
        Slider(value: value, in: range) { Text(label) }
    }

    private func component(_ color: Binding<SIMD3<Float>?>, _ index: Int, default fallback: SIMD3<Float>) -> Binding<Float> {
        Binding(get: { (color.wrappedValue ?? fallback)[index] }, set: { value in
            var changed = color.wrappedValue ?? fallback
            changed[index] = value
            color.wrappedValue = changed
        })
    }

    /// The frame as it develops now, at the preview's pixels: the frame view's own film of that size (`FilmPreviews.frameFilm`).
    private func renderBefore() async {
        guard let frame = presentation.frame, let films = model.films, let pixels = previewPixels else { return }
        let space = model.output.space
        if before != nil {
            do { try await Task.sleep(for: Self.previewSettle) } catch { return }
        }
        await loadBefore(frame, films: films, space: space, pixels: pixels)
    }

    private func loadBefore(_ frame: Frame, films: FilmPreviews, space: OutputSpace, pixels: Int) async {
        let index = model.stockIndex(for: frame)
        guard let image = await films.frameFilm(frame, stock: index, settings: model.settings(for: frame, stock: index),
                                                space: space, pixels: pixels, priority: .high),
              !Task.isCancelled else { return }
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
    private func previewSettings(for frame: Frame, stock: Stock, recipe: CustomStockSpec) throws -> DevelopSettings {
        if recipe.frameLook != nil { return model.draftSettings(for: frame, stock: stock) }
        let geometry = ManualAdjustments.identity.settingLens(model.lensSettings(for: frame))
        return DevelopSettings(grain: stock.grain == nil ? 0 : 1, grainSeed: frame.grainSeed,
                               halation: stock.halation != nil, sharpen: true,
                               manual: try .init(adjustments: geometry.withoutRemovals, referenceStops: 0))
    }

    /// The frame through the stock being made, at the preview's pixels from the frame view's decode of them: through a draft of
    /// the stock at once, so the picture follows a control as it moves. Once nothing has changed for `FilmPreviews.refineSettle`
    /// it is rendered through the stock as Save compiles it, and that decode is refined as the frame view refines its own, the
    /// frame's film beside it rendered from it again; no refinement during a develop, whose memory gate does not count it.
    private func renderAfter(_ recipe: CustomStockSpec, in space: OutputSpace) async {
        guard let frame = presentation.frame, let films = model.films, let pixels = previewPixels else { return }
        do {
            try await Task.sleep(for: Self.previewSettle)
            func show(_ stock: Stock) async throws -> DevelopSettings {
                let settings = try previewSettings(for: frame, stock: stock, recipe: recipe)
                let image = try await films.uninstalledStockPreview(frame, stock: stock, settings: settings, space: space, pixels: pixels)
                try Task.checkCancellation()
                after = image
                previewMessage = image == nil ? "Could not render this frame." : nil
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
            if refined { await loadBefore(frame, films: films, space: space, pixels: pixels) }
        } catch {
            guard !Task.isCancelled else { return }
            previewMessage = "Preview unavailable: \(error)"
        }
    }

    private func save() {
        guard !saving else { return }
        let name = trimmedName
        let recipe = spec
        let base = self.base
        let store = self.store
        let existing = presentation.stockID
        let reserved = Set(stocks.map(\.id))
        saving = true
        saveError = nil
        Task {
            defer { saving = false }
            do {
                try await Task.detached(priority: .userInitiated) {
                    let label = String(name.prefix(100)) + "-" + UUID().uuidString.prefix(8)
                    let id = existing ?? UserStockStore.makeID(from: label, existingIDs: reserved)
                    let stock = try CustomStockCompiler.compile(recipe, id: id, name: name, base: base)
                    let encoder = JSONEncoder()
                    encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
                    let data = try encoder.encode(recipe)
                    if existing != nil { try store.save(stock, specData: data) }
                    else { try store.install(stock, specData: data) }
                }.value
                model.reloadUserStocks()
                model.message = "Saved \(name)"
                dismiss()
            } catch {
                saveError = "Could not save the stock: \(error)"
            }
        }
    }
}
