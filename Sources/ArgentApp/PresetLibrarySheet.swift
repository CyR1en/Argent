import AppKit
import ArgentCore
import ArgentRoll
import SwiftUI
import UniformTypeIdentifiers

struct PresetLibrarySheet: View {
    /// The ink under a list's chosen row.
    static let chosenInk = 0.12

    let model: RollModel
    let frames: [Frame]
    let store: PresetStore
    let managing: Bool
    @Environment(\.dismiss) private var dismiss
    @State private var selection: UUID?
    @State private var error: String?
    @State private var issues: [String] = []
    @State private var confirmsDelete = false
    @State private var showsStocks: Bool
    @State private var stockSelection: String?
    @State private var confirmsStockDelete = false

    init(model: RollModel, frames: [Frame], store: PresetStore, selection: UUID?, managing: Bool) {
        self.model = model
        self.frames = frames
        self.store = store
        self.managing = managing
        _selection = State(initialValue: selection)
        _showsStocks = State(initialValue: managing)
    }

    private var presets: [UserPreset] { model.lookPresets }
    private var selected: UserPreset? { presets.first { $0.id == selection } }
    private var unavailableReason: String? { selected.flatMap(model.presetUnavailableReason) }
    private var canApply: Bool {
        selected != nil && unavailableReason == nil && model.canApplyLookPreset
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(managing ? "Custom stocks & presets" : "Look presets")
                .font(Graphite.Typeface.panelTitle)
                .accessibilityAddTraits(.isHeader)
                .padding(.bottom, 14)
            if managing {
                GraphiteSegmented(role: .tabs, selection: $showsStocks, segments: [
                    .init(value: true, title: "Custom stocks", help: "The stocks mixed or imported on this Mac"),
                    .init(value: false, title: "Presets", help: "The looks saved from frames"),
                ], size: .regular)
                .accessibilityLabel("Library")
                .padding(.bottom, Graphite.Metric.m)
            }
            if showsStocks { stockLibrary } else { presetLibrary }
        }
        .frame(width: 452)
        .environment(\.isOnGlass, true)
        .dialogSheet()
        .onAppear { reload() }
        .onChange(of: presets) {
            if selected == nil { selection = presets.first?.id }
        }
    }

    private var presetLibrary: some View {
        VStack(alignment: .leading, spacing: 0) {
            LibraryList(items: presets, id: \.id, selection: $selection, empty: "No look presets") { preset in
                FilmCanister(stockID: nil, canisterColor: preset.tagTint)
                Text(verbatim: preset.name)
            }
            HStack(spacing: Graphite.Metric.s) {
                Button("Import…") { importPreset() }
                Button("Export…") {
                    guard let selected else { return }
                    error = nil
                    model.choosePresetExport(selected) { error = $0.localizedDescription }
                }
                .disabled(selected == nil)
                Button("Delete…") { confirmsDelete = true }.disabled(selected == nil)
            }
            .buttonStyle(.graphite(.secondary, size: .small))
            .padding(.top, Graphite.Metric.m)
            notes {
                if let unavailableReason {
                    Text(verbatim: unavailableReason)
                        .font(Graphite.Typeface.small)
                        .foregroundStyle(Graphite.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if !issues.isEmpty {
                    DisclosureGroup("Could not read \(issues.count) preset \(issues.count == 1 ? "file" : "files")") {
                        Text(verbatim: issues.joined(separator: "\n")).textSelection(.enabled)
                    }
                    .font(Graphite.Typeface.small)
                }
            }
            footer {
                done(.secondary)
                Button("Apply to entire roll") {
                    if let selected, model.applyPresetToRoll(selected) != nil { dismiss() }
                }
                .buttonStyle(.graphite(.secondary))
                .disabled(!canApply || model.roll?.frames.isEmpty != false)
                Button(frames.count > 1 ? "Apply to selected frames" : "Apply to frame") {
                    if let selected, model.applyPreset(selected, to: frames, batch: frames.count > 1) != nil { dismiss() }
                }
                .buttonStyle(.graphite(.primary))
                .keyboardShortcut(.defaultAction)
                .disabled(!canApply || frames.isEmpty)
            }
        }
        .confirmationDialog("Delete this preset?", isPresented: $confirmsDelete, titleVisibility: .visible) {
            Button("Delete Preset", role: .destructive) {
                guard let selected else { return }
                do {
                    try store.delete(id: selected.id)
                    reload()
                } catch { self.error = error.localizedDescription }
            }
        } message: {
            Text("Frames already developed with this preset keep their adjustments.")
        }
    }

    private var stockLibrary: some View {
        let stocks = model.installedStocks.filter(\.isUserStock)
        let stock = stocks.first { $0.id == stockSelection }
        return VStack(alignment: .leading, spacing: 0) {
            LibraryList(items: stocks, id: \.id, selection: $stockSelection, empty: "No custom stocks") { stock in
                FilmCanister(stockID: stock.id, canisterColor: stock.canisterColor)
                Text(verbatim: stock.displayName)
            }
            HStack(spacing: Graphite.Metric.s) {
                Button("Edit…") {
                    guard let stock else { return }
                    do { model.presetPresentation = .builder(try model.stockRecipe(for: stock)) }
                    catch { self.error = error.localizedDescription }
                }
                .disabled(stock?.hasSpec != true)
                Button("Export…") { if let stock { model.chooseStockExport(stock) } }.disabled(stock == nil)
                Button("Delete…") { confirmsStockDelete = true }.disabled(stock == nil)
            }
            .buttonStyle(.graphite(.secondary, size: .small))
            .padding(.top, Graphite.Metric.m)
            notes { EmptyView() }
            footer { done(.primary) }
        }
        .confirmationDialog("Delete this custom stock?", isPresented: $confirmsStockDelete, titleVisibility: .visible,
                            presenting: stock) { stock in
            Button("Delete \(stock.displayName)", role: .destructive) { model.deleteCustomStock(stock) }
        } message: { _ in
            Text("Rolls and presets that use this stock will need it reinstalled or a different stock selected.")
        }
    }

    private func notes(@ViewBuilder _ notes: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: Graphite.Metric.s) {
            notes()
            if let error { FailureLine(text: error) }
            if let failure = model.presetDocumentImportError { FailureLine(text: failure) }
        }
        .padding(.top, Graphite.Metric.m)
    }

    private func footer(@ViewBuilder _ buttons: () -> some View) -> some View {
        VStack(spacing: 18) {
            SectionDivider()
            HStack(spacing: Graphite.Metric.s) {
                Spacer(minLength: 0)
                buttons()
            }
        }
        .padding(.top, Graphite.Metric.xs)
    }

    private func done(_ kind: GraphiteButtonStyle.Kind) -> some View {
        Button("Done") { dismiss() }
            .buttonStyle(.graphite(kind))
            .keyboardShortcut(.cancelAction)
    }

    private func reload(select id: UUID? = nil) {
        do {
            let result = try store.loadAll()
            model.lookPresets = result.presets
            issues = result.issues
            let wanted = id ?? selection
            selection = presets.first { $0.id == wanted }?.id ?? presets.first?.id
            error = nil
        } catch { self.error = error.localizedDescription }
    }

    private func importPreset() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.argentPreset]
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            let accessing = url.startAccessingSecurityScopedResource()
            defer { if accessing { url.stopAccessingSecurityScopedResource() } }
            do {
                let imported = try store.importPreset(from: url)
                reload(select: imported.id)
            } catch { self.error = error.localizedDescription }
        }
    }
}

/// A library's names in a well, as tall on either page, so that the sheet keeps its size between them.
private struct LibraryList<Item, ID: Hashable, Label: View>: View {
    let items: [Item]
    let id: KeyPath<Item, ID>
    @Binding var selection: ID?
    let empty: String
    @ViewBuilder let label: (Item) -> Label
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Graphite.Metric.actionRadius, style: .continuous)
        List(items, id: id, selection: $selection) { item in
            HStack(spacing: Graphite.Metric.s) { label(item) }
                .font(Graphite.Typeface.label)
                .foregroundStyle(Graphite.text)
                .lineLimit(1)
                .tag(item[keyPath: id])
                .background { NoListHighlight() }
                .listRowBackground(
                    RoundedRectangle(cornerRadius: Graphite.Metric.segmentRadius, style: .continuous)
                        .fill(Graphite.ink(selection == item[keyPath: id] ? PresetLibrarySheet.chosenInk : 0))
                        .padding(.horizontal, 10)
                )
        }
        .scrollContentBackground(.hidden)
        .frame(height: 208)
        .background(Graphite.well)
        .clipShape(shape)
        .overlay { shape.strokeBorder(contrast == .increased ? Graphite.strongBorder : Graphite.border, lineWidth: 1) }
        .overlay {
            if items.isEmpty {
                Text(verbatim: empty)
                    .font(Graphite.Typeface.body)
                    .foregroundStyle(Graphite.secondaryText)
                    .allowsHitTesting(false)
            }
        }
    }
}

/// In a list's row, takes away the list's own highlight: it is the Mac's accent color in every theme, and covers the row's background.
private struct NoListHighlight: NSViewRepresentable {
    final class Probe: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            var view = superview
            while let above = view, !(above is NSTableView) { view = above.superview }
            (view as? NSTableView)?.selectionHighlightStyle = .none
        }
    }

    func makeNSView(context: Context) -> Probe { Probe() }
    func updateNSView(_ view: Probe, context: Context) {}
}
