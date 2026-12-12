import AppKit
import ArgentCore
import ArgentRoll
import SwiftUI

/// The dock's sample shelf; the parent owns the shell, settings and dismissal.
struct StockShelf: View {
    let isExpanded: Bool
    @Environment(RollModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var position = ScrollPosition(idType: Int.self)
    @State private var visible = CGRect.zero
    @State private var stockToDelete: Stock?
    @State private var presetToDelete: UserPreset?
    @State private var hover = StockShelfHover()
    @State private var hasLoadedPresets = false

    private var showsSections: Bool {
        !model.lookPresets.isEmpty || model.installedStocks.contains(where: \.isUserStock)
    }

    var body: some View {
        GeometryReader { room in
            let stocks = Array(model.installedStocks.enumerated())
            let builtIn = stocks.filter { !$0.element.isUserStock }
            let custom = stocks.filter { $0.element.isUserStock }
            let presets = model.lookPresets
            let layout = StockShelfLayout(width: room.size.width, count: stocks.count + presets.count)
            HStack(spacing: StockShelfLayout.pagingGap) {
                if layout.showsPaging { pageButton(forward: false, layout: layout) }
                ScrollView(.horizontal) {
                    HStack(alignment: .top, spacing: StockShelfLayout.gap) {
                        if !builtIn.isEmpty {
                            section("Built-In") {
                                ForEach(builtIn, id: \.element.id) { index, stock in
                                    stockSample(index, stock: stock, width: layout.sampleWidth)
                                }
                            }
                        }
                        if !custom.isEmpty {
                            section("Custom") {
                                ForEach(custom, id: \.element.id) { index, stock in
                                    stockSample(index, stock: stock, width: layout.sampleWidth)
                                }
                            }
                        }
                        if !presets.isEmpty {
                            section("Presets") {
                                ForEach(presets) { preset in
                                    presetSample(preset, width: layout.sampleWidth)
                                }
                            }
                        }
                    }
                }
                .scrollIndicators(.hidden)
                .scrollBounceBehavior(.basedOnSize)
                .scrollPosition($position)
                .onScrollGeometryChange(for: CGRect.self) { $0.visibleRect } action: { old, new in
                    visible = new
                    if old.width != new.width {
                        revealSelection(layout: layout, from: new.minX)
                    }
                }
                .onChange(of: isExpanded ? model.shownStockIndex : nil, initial: true) { old, new in
                    if new != nil { revealSelection(layout: layout, animated: old != nil) }
                }
                .onChange(of: model.stockPreview) { _, preview in
                    if preview?.source == .keyboard {
                        hover.reset(at: NSEvent.mouseLocation)
                        revealSelection(layout: layout, animated: true)
                    }
                }
                .onChange(of: layout) {
                    // A resize can change the samples' widths even when the scroll offset is unchanged.
                    revealSelection(layout: layout)
                }
                if layout.showsPaging { pageButton(forward: true, layout: layout) }
            }
        }
        .frame(height: showsSections ? StockShelfLayout.shelfHeight : StockShelfLayout.sampleHeight)
        .padding(.horizontal, 8)
        .padding(.vertical, 8)
        .onHover { inside in
            if !inside {
                hover.reset(at: NSEvent.mouseLocation)
                if model.stockPreview?.source == .pointer { model.stockPreview = nil }
            }
        }
        .task(id: hover.stockID) { await hover.previewWhenSettled(in: model) }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Film stocks and look presets")
        .task(id: isExpanded) {
            guard isExpanded || !hasLoadedPresets else { return }
            await model.refreshShelfPresets()
            if !Task.isCancelled { hasLoadedPresets = true }
        }
        .onChange(of: isExpanded, initial: true) { hover.reset(at: NSEvent.mouseLocation) }
        .onChange(of: model.selection) { hover.reset(at: NSEvent.mouseLocation) }
        .onChange(of: model.isFrameOpen) { hover.reset(at: NSEvent.mouseLocation) }
        .onChange(of: model.isSheetShown) { hover.reset(at: NSEvent.mouseLocation) }
        .confirmationDialog("Delete this custom stock?", isPresented: Binding(
            get: { stockToDelete != nil }, set: { if !$0 { stockToDelete = nil } }
        ), titleVisibility: .visible, presenting: stockToDelete) { stock in
            Button("Delete \(stock.displayName)", role: .destructive) { model.deleteCustomStock(stock) }
        } message: { _ in
            Text("Rolls and presets that use this stock will need it reinstalled or a different stock selected.")
        }
        .confirmationDialog("Delete this preset?", isPresented: Binding(
            get: { presetToDelete != nil }, set: { if !$0 { presetToDelete = nil } }
        ), titleVisibility: .visible, presenting: presetToDelete) { preset in
            Button("Delete \(preset.name)", role: .destructive) {
                do {
                    try model.presetStore.delete(id: preset.id)
                    model.reloadLookPresets()
                } catch {
                    model.message = "Could not delete the preset: \(error.localizedDescription)"
                }
            }
        } message: { _ in
            Text("Frames already updated with this preset keep their adjustments.")
        }
        .dropDestination(for: URL.self) { urls, _ in
            model.open(urls, requiresDocument: true)
        }
    }

    private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            if showsSections {
                Text(title)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Graphite.secondaryText)
                    .padding(.leading, 4)
                    .frame(height: StockShelfLayout.headerHeight - 2)
                    .accessibilityAddTraits(.isHeader)
            }
            LazyHStack(spacing: StockShelfLayout.gap, content: content)
        }
    }

    private func stockSample(_ index: Int, stock: Stock, width: CGFloat) -> some View {
        StockSample(frame: model.paletteFrame, stock: stock, index: index, width: width, isExpanded: isExpanded, hover: hover)
            .id(stock.id)
            .contextMenu {
                if stock.isUserStock {
                    if stock.hasSpec {
                        Button("Edit Custom Stock…") { model.editCustomStock(stock) }
                            .disabled(!model.canShowStockBuilder)
                    }
                    Button("Export Custom Stock…") { model.chooseStockExport(stock) }
                    Divider()
                    Button("Delete Custom Stock…", role: .destructive) { stockToDelete = stock }
                } else {
                    Button("Create Custom Stock from \(stock.displayName)…") { model.showStockBuilder(from: stock) }
                        .disabled(!model.canShowStockBuilder)
                }
            }
    }

    private func presetSample(_ preset: UserPreset, width: CGFloat) -> some View {
        let frame = model.shownFrame
        let unavailable = model.presetUnavailableReason(preset)
        let canApply = model.canApplyLookPreset && unavailable == nil
        return Button {
            if let frame { model.applyPreset(preset, to: frame) }
            else { model.applyPresetToRoll(preset) }
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                FilmCanister(stockID: nil, canisterColor: preset.tagTint)
                    .frame(maxWidth: .infinity)
                    .frame(height: StockShelfLayout.pictureHeight)
                    .background(Graphite.well, in: RoundedRectangle(cornerRadius: 3))
                Text(verbatim: preset.name)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(Graphite.text)
                    .lineLimit(1)
                    .frame(height: 15)
            }
            .padding(4)
            .frame(width: width, height: StockShelfLayout.sampleHeight, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(StockSampleStyle())
        .disabled(!canApply || (frame == nil && model.roll?.frames.isEmpty != false))
        .help(unavailable ?? (frame == nil ? "Apply to the entire roll" : "Apply to this frame"))
        .contextMenu {
            if let frame {
                Button("Apply to This Frame") { model.applyPreset(preset, to: frame) }
                    .disabled(!canApply)
            }
            Button("Apply to Entire Roll") { model.applyPresetToRoll(preset) }
                .disabled(!canApply || model.roll?.frames.isEmpty != false)
            Divider()
            Button("Manage Preset…") {
                model.showPresetLibrary(for: frame.map { [$0] } ?? model.selectedFrames, selecting: preset.id)
            }
            Button("Export Preset…") { model.choosePresetExport(preset) }
            Button("Delete Preset…", role: .destructive) { presetToDelete = preset }
        }
    }

    private func revealSelection(layout: StockShelfLayout, from offset: CGFloat? = nil, animated: Bool = false) {
        let index = model.stockPreview?.index ?? model.shownStockIndex
        let target = layout.offset(revealing: model.shelfStockIndices.firstIndex(of: index) ?? -1, from: offset ?? visible.minX)
        withAnimation(animated && !reduceMotion ? Graphite.Motion.glide : nil) {
            position.scrollTo(x: target)
        }
    }

    private func pageButton(forward: Bool, layout: StockShelfLayout) -> some View {
        Button {
            withAnimation(reduceMotion ? nil : Graphite.Motion.glide) {
                position.scrollTo(x: layout.pageOffset(forward: forward, from: visible.minX))
            }
        } label: {
            Image(systemName: forward ? "chevron.right" : "chevron.left")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(Graphite.secondaryText)
                .frame(width: StockShelfLayout.pagingWidth)
                .frame(maxHeight: .infinity)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(forward ? visible.minX >= layout.maximumOffset - 1 : visible.minX <= 1)
        .accessibilityLabel(forward ? "Show next stocks" : "Show previous stocks")
        .help(forward ? "Show next stocks" : "Show previous stocks")
    }
}

/// Horizontal layout shared by sizing, paging and selection reveal, including room for the arrows.
struct StockShelfLayout: Equatable {
    static let gap: CGFloat = 4
    static let pagingGap: CGFloat = 3
    static let pagingWidth: CGFloat = 20
    static let minimumSampleWidth: CGFloat = 97
    static let pictureHeight: CGFloat = 48
    static let sampleHeight: CGFloat = pictureHeight + 4 + 15 + 8
    static let headerHeight: CGFloat = 16
    static let shelfHeight: CGFloat = sampleHeight + headerHeight

    let count: Int
    let sampleWidth: CGFloat
    let viewportWidth: CGFloat
    let showsPaging: Bool

    init(width: CGFloat, count: Int) {
        self.count = max(0, count)
        let gaps = CGFloat(max(0, count - 1)) * Self.gap
        showsPaging = count > 0 && CGFloat(count) * Self.minimumSampleWidth + gaps > max(0, width)
        viewportWidth = max(0, width - (showsPaging ? 2 * (Self.pagingWidth + Self.pagingGap) : 0))
        // Divide the viewport into whole samples, including after paging with the keyboard.
        let slots = max(1, min(count, Int((viewportWidth + Self.gap) / (Self.minimumSampleWidth + Self.gap))))
        sampleWidth = max(Self.minimumSampleWidth, floor((viewportWidth + Self.gap) / CGFloat(slots)) - Self.gap)
    }

    var contentWidth: CGFloat { CGFloat(count) * sampleWidth + CGFloat(max(0, count - 1)) * Self.gap }
    var maximumOffset: CGFloat { max(0, contentWidth - viewportWidth) }

    func offset(revealing index: Int, from offset: CGFloat) -> CGFloat {
        guard (0..<count).contains(index) else { return clamped(offset) }
        let leading = CGFloat(index) * (sampleWidth + Self.gap)
        let current = clamped(offset)
        if leading < current || sampleWidth > viewportWidth { return clamped(leading) }
        if leading + sampleWidth > current + viewportWidth { return clamped(leading + sampleWidth - viewportWidth) }
        return current
    }

    func pageOffset(forward: Bool, from offset: CGFloat) -> CGFloat {
        let pitch = sampleWidth + Self.gap
        let page = max(1, floor((viewportWidth + Self.gap) / pitch)) * pitch
        return clamped(offset + (forward ? page : -page))
    }

    private func clamped(_ offset: CGFloat) -> CGFloat { min(max(0, offset), maximumOffset) }
}

/// Moving a shelf under the pointer (opening, scrolling to a keyboard choice) isn't a request to try a film.
@MainActor @Observable
final class StockShelfHover {
    private(set) var stockID: String?
    @ObservationIgnored private var stationaryPoint: CGPoint?

    func reset(at point: CGPoint) {
        stationaryPoint = point
        if stockID != nil { stockID = nil }
    }

    func point(at id: String, location: CGPoint) {
        guard location != stationaryPoint else { return }
        stationaryPoint = location
        if stockID != id { stockID = id }
    }

    func leave(_ id: String) {
        if stockID == id { stockID = nil }
    }

    /// One dwell for the shelf, including its gaps. A pass between samples never restores the saved film in between.
    func previewWhenSettled(in model: RollModel) async {
        let target = stockID
        guard target != nil || model.stockPreview?.source == .pointer else { return }
        do { try await Task.sleep(for: .milliseconds(85)) } catch { return }
        guard !Task.isCancelled, model.isStockShelfVisible, !model.isSheetShown, stockID == target else { return }
        if let target, let index = model.installedStockIndex(for: target) {
            model.stockPreview = StockPreview(index: index, source: .pointer)
        } else if model.stockPreview?.source == .pointer {
            model.stockPreview = nil
        }
    }
}

private struct StockSample: View {
    let frame: Frame?
    let stock: Stock
    let index: Int
    let width: CGFloat
    let isExpanded: Bool
    let hover: StockShelfHover
    @Environment(RollModel.self) private var model
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let current = model.shownStockIndex == index
        let hovered = hover.stockID == stock.id
        let previewed = model.stockPreview?.index == index
        let scope = model.shownFrame == nil ? "the whole roll" : "this frame"
        // In the frame view, the roll's own stock is marked, so a frame given another can find its way back.
        let isRollsOwn = model.shownFrame != nil && model.stockIndex == index
        let name = stock.displayName
        let key = model.stockDigit(for: index).map { String($0) }
        let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)
        Button {
            if let index = model.installedStockIndex(for: stock.id) { model.chooseShelfStock(index) }
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                picture
                    .overlay(alignment: .topLeading) {
                        if isRollsOwn { StockKeycap(text: "Roll").padding(3) }
                    }
                    .overlay(alignment: .topTrailing) {
                        if let key { StockKeycap(text: key).padding(3) }
                        else if stock.isUserStock {
                            FilmCanister(stockID: stock.id, canisterColor: stock.canisterColor).padding(3)
                        }
                    }
                Text(verbatim: name)
                    .font(.system(size: 12, weight: current ? .semibold : .medium))
                    .foregroundStyle(current ? Graphite.dockAccent : Graphite.text)
                    .lineLimit(1)
                    .frame(height: 15, alignment: .leading)
                    .padding(.horizontal, 1)
            }
            .padding(4)
            .frame(width: width, height: StockShelfLayout.sampleHeight, alignment: .leading)
            .background(shape.fill(current ? Graphite.dockAccent.opacity(0.08) : Graphite.ink(hovered || previewed ? 0.07 : 0)))
            .overlay {
                shape.strokeBorder(current ? Graphite.dockAccent.opacity(contrast == .increased ? 1 : 0.7)
                                   : previewed ? Graphite.text : contrast == .increased ? Graphite.strongBorder : Color.clear,
                                   lineWidth: contrast == .increased ? 2 : 1)
            }
            .contentShape(shape)
        }
        .buttonStyle(StockSampleStyle())
        .onContinuousHover { phase in
            guard isExpanded else { return }
            switch phase {
            case .active: hover.point(at: stock.id, location: NSEvent.mouseLocation)
            case .ended: hover.leave(stock.id)
            }
        }
        .animation(reduceMotion ? nil : Graphite.Motion.quick, value: hovered)
        .animation(reduceMotion ? nil : Graphite.Motion.quick, value: current)
        .help([StockCharacter.sentence(forStock: stock), stock.afterLine ?? name].compactMap { $0 }.joined(separator: " · "))
        .accessibilityLabel(name)
        .accessibilityValue([current ? "In use for \(scope)" : nil, previewed ? "Previewing" : nil, isRollsOwn ? "the roll's stock" : nil]
            .compactMap { $0 }.joined(separator: ", "))
        .accessibilityHint([
            isRollsOwn && !current ? "Makes this frame follow the roll's stock again." : "Develops \(scope) through \(name).",
            key.map { "Key \($0)." },
            current ? StockCharacter.sentence(forStock: model.shownStock) : nil,
            stock.afterLine
        ].compactMap { $0 }.joined(separator: " "))
        .accessibilityAddTraits(current ? .isSelected : [])
    }

    private var picture: some View {
        let pictureWidth = width - 8
        return Group {
            if let frame {
                // FrameCell fits portraits inside a 3:2 bed. Enlarge that bed to fill the swatch before cropping.
                let renderWidth = frame.info.isPortrait ? pictureWidth * 9 / 4 : pictureWidth
                FrameCell(frame: frame, width: renderWidth, stock: index, priority: .high, isStockSample: true, isActive: isExpanded)
            } else {
                Graphite.well
            }
        }
        .frame(width: pictureWidth, height: StockShelfLayout.pictureHeight)
        .clipped()
        .clipShape(RoundedRectangle(cornerRadius: 3, style: .continuous))
        .accessibilityHidden(true)
    }
}

private struct StockSampleStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.pressSpring(configuration.isPressed, depth: 0.98)
    }
}

/// Keycaps remain legible over both light and dark photographs.
private struct StockKeycap: View {
    let text: String
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 3, style: .continuous)
        Text(verbatim: text)
            .font(.system(size: 9, weight: .medium, design: .monospaced))
            .foregroundStyle(.white)
            .padding(.horizontal, 3)
            .frame(minWidth: 15, minHeight: 15)
            .background(shape.fill(.black.opacity(contrast == .increased ? 0.9 : 0.7)))
            .overlay { shape.strokeBorder(.white.opacity(contrast == .increased ? 0.85 : 0.3), lineWidth: 1) }
            .accessibilityHidden(true)
    }
}

/// What each stock is like, in the words of the spec's film library: the character its model
/// is built to reproduce, without the film's name, which only the stock's descriptive line
/// gives (spec, Naming policy). Keyed by stock id; a stock without a line shows its name alone.
enum StockCharacter {
    static func line(for stock: Stock?) -> String? {
        if let custom = stock?.characterLine, !custom.isEmpty { return custom }
        return line(for: stock?.id)
    }

    static func line(for id: String?) -> String? {
        guard let id else { return nil }
        return lines[id]
    }

    /// The current stock's description in the command bar, starting with a capital: "Warm
    /// neutral skin, soft highlight roll-off".
    static func sentence(forStock stock: Stock?) -> String? {
        guard let line = line(for: stock), let first = line.first else { return nil }
        return first.uppercased() + line.dropFirst()
    }

    static func sentence(for id: String?) -> String? {
        guard let line = line(for: id), let first = line.first else { return nil }
        return first.uppercased() + line.dropFirst()
    }

    private static let lines: [String: String] = [
        "argent-neutral": "camera colour, moderate contrast, soft highlights, open shadows",
        "kodak-portra-400": "warm neutral skin, soft highlight roll-off",
        "kodak-portra-160": "lowest contrast, pastel skin, very fine grain",
        "kodak-portra-800": "more contrast, visible grain, warmer shadows",
        "kodak-gold-200": "warm yellows and reds, cyan skies",
        "kodak-ultramax-400": "warm and punchy, coarser grain",
        "kodak-ektar-100": "highest saturation, cool clean shadows",
        "fujifilm-superia-400": "daylight-balanced consumer film, ISO 400",
        "fujifilm-pro-400h": "professional daylight film with gentle gradation",
        "fujifilm-c200": "daylight-balanced consumer film, ISO 200",
        "kodak-portra-160-natural": "Portra 160 with gentler colour, for natural skin",
        "kodak-colorplus-200": "a softer approximation based on Gold 200",
        "kodak-vision3-500t": "3200 K cinema negative, restrained halation",
        "kodak-vision3-500t-cinema": "same negative as Tungsten 500, with a projected cinema print",
        "cinestill-800t": "3200 K C-41 approximation with broad red halation",
    ]
}
