import AppKit
import ArgentCore
import ArgentRoll
import SwiftUI

struct ImportStockSheet: View {
    let model: RollModel
    let source: StockImportSource
    let store: UserStockStore
    let frame: Frame?

    @Environment(\.dismiss) private var dismiss
    @Environment(\.displayScale) private var displayScale
    @State private var cube: LUT3D?
    @State private var name: String
    @State private var inputSpace = CubeImporter.InputSpace.displaySRGB
    @State private var grain = CubeImporter.Grain.none
    @State private var halation = HalationChoice.none
    @State private var strength: Float = 0.035
    @State private var greenShare: Float = 0.25
    @State private var radius: Float = 150
    @State private var boxSpeed = 400
    @State private var color = Color(red: 0.29, green: 0.49, blue: 0.55)
    @State private var isWorking = false
    @State private var error: String?
    @State private var previewError: String?
    @State private var preview: CGImage?

    init(model: RollModel, source: StockImportSource, store: UserStockStore, frame: Frame?) {
        self.model = model
        self.source = source
        self.store = store
        self.frame = frame
        _name = State(initialValue: source.url.deletingPathExtension().lastPathComponent)
    }

    private enum HalationChoice: String, CaseIterable {
        case none, subtle, strong, custom
    }

    private struct PreviewRequest: Equatable {
        let cubeLoaded: Bool
        let options: CubeImporter.Options
        let space: OutputSpace
        let pixels: Int?
    }

    private static let pane = CGSize(width: 330, height: 300)

    private var previewLayout: StockPreviewLayout { StockPreviewLayout(pane: Self.pane, displayScale: displayScale) }

    private var options: CubeImporter.Options {
        let profile: CubeImporter.Halation = switch halation {
        case .none: .none
        case .subtle: .subtle
        case .strong: .strong
        case .custom: .custom(.init(strength: strength, greenShare: greenShare, radiusMicrometres: radius))
        }
        return .init(inputSpace: inputSpace, grain: grain, halation: profile, boxSpeed: Float(boxSpeed))
    }

    private var previewRequest: PreviewRequest {
        .init(cubeLoaded: cube != nil, options: options, space: model.output.space,
              pixels: frame.flatMap { previewLayout.pixels($0) })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(source.isCube ? "Import LUT as stock" : "Import custom stock")
                .font(Graphite.Typeface.panelTitle)
                .accessibilityAddTraits(.isHeader)
            Text(verbatim: source.url.lastPathComponent)
                .font(Graphite.Typeface.body)
                .foregroundStyle(Graphite.secondaryText)
                .lineLimit(1)
                .truncationMode(.middle)
                .padding(.top, 6)
            Group {
                if source.isCube {
                    HStack(alignment: .top, spacing: 20) {
                        previewPane
                        controls
                    }
                    .disabled(isWorking)
                } else {
                    Text("Install this stock so it’s available in the stock shelf. Existing stocks won’t be replaced.")
                        .font(Graphite.Typeface.body)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.vertical, 18)
            if model.presetDocumentImportError != nil || error != nil {
                VStack(alignment: .leading, spacing: Graphite.Metric.s) {
                    if let failure = model.presetDocumentImportError { FailureLine(text: failure) }
                    if let error { FailureLine(text: error) }
                }
                .padding(.bottom, 18)
            }
            SectionDivider()
            HStack(spacing: Graphite.Metric.s) {
                if isWorking { ProgressView().controlSize(.small) }
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .buttonStyle(.graphite(.secondary))
                    .keyboardShortcut(.cancelAction)
                    .disabled(isWorking)
                Button("Import stock", action: install)
                    .buttonStyle(.graphite(.primary))
                    .keyboardShortcut(.defaultAction)
                    .disabled(isWorking || (source.isCube && (cube == nil || trimmedName.isEmpty || !(50...3200).contains(boxSpeed))))
            }
            .padding(.top, 18)
        }
        .frame(width: source.isCube ? 700 : 432)
        .environment(\.isOnGlass, true)
        .dialogSheet()
        .interactiveDismissDisabled(isWorking)
        .task { if source.isCube { await loadCube() } }
        .task(id: previewRequest) { await updatePreview(previewRequest) }
    }

    private var previewPane: some View {
        let shape = RoundedRectangle(cornerRadius: Graphite.Metric.actionRadius, style: .continuous)
        return ZStack {
            shape.fill(Graphite.well)
            if let preview, let frame {
                let box = previewLayout.box(frame, showing: preview), corner = previewLayout.corner(of: box)
                StockPreviewPicture(image: preview, displayScale: displayScale)
                    .frame(width: box.width, height: box.height)
                    .padding(.leading, corner.x)
                    .padding(.top, corner.y)
                    .frame(width: Self.pane.width, height: Self.pane.height, alignment: .topLeading)
                    .accessibilityLabel("Imported stock preview")
            } else if let previewError {
                previewNote(previewError)
            } else if frame == nil {
                previewNote("Open or select a frame to see a preview.")
            } else if cube == nil && error != nil {
                previewNote("Preview unavailable")
            } else {
                VStack(spacing: Graphite.Metric.s) {
                    ProgressView().controlSize(.small)
                    previewNote("Preparing preview…")
                }
            }
        }
        .frame(width: Self.pane.width, height: Self.pane.height)
        .clipShape(shape)
    }

    private func previewNote(_ text: String) -> some View {
        Text(verbatim: text)
            .font(Graphite.Typeface.body)
            .foregroundStyle(Graphite.secondaryText)
            .multilineTextAlignment(.center)
            .padding(.horizontal, Graphite.Metric.l)
    }

    private var controls: some View {
        VStack(spacing: 10) {
            row("Name") {
                TextField("Name", text: $name)
                    .textFieldStyle(.plain)
                    .font(Graphite.Typeface.label)
                    .fieldFace()
            }
            row("Canister color") {
                ColorPicker("Canister color", selection: $color, supportsOpacity: false)
                    .labelsHidden()
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            row("Input space") {
                OutputMenu(title: "Input space", selection: $inputSpace, options: [.displaySRGB, .sonySLog3, .rawPrint], name: { space in
                    switch space {
                    case .displaySRGB: "Display sRGB / Rec. 709"
                    case .sonySLog3: "Sony S-Log3 / S-Gamut3.Cine"
                    case .rawPrint: "Argent raw print"
                    }
                }, help: "The colors the LUT expects to be given")
            }
            row("Grain") {
                OutputMenu(title: "Grain", selection: $grain, options: CubeImporter.Grain.allCases,
                           name: { $0 == .highSpeed ? "High speed" : $0.rawValue.capitalized },
                           help: "The film grain drawn over the LUT’s colors")
            }
            row("Halation") {
                OutputMenu(title: "Halation", selection: $halation, options: HalationChoice.allCases, name: \.rawValue.capitalized,
                           help: "The glow around bright parts of the frame")
            }
            if halation == .custom {
                slider("Strength", $strength, in: 0...0.08) { $0.formatted(.number.precision(.fractionLength(3))) }
                slider("Green share", $greenShare, in: 0...1) { $0.formatted(.number.precision(.fractionLength(2))) }
                slider("Radius (µm)", $radius, in: 60...350) { $0.formatted(.number.precision(.fractionLength(0))) }
            }
            row("Box speed") {
                HStack(spacing: 6) {
                    Text(verbatim: "ISO")
                        .foregroundStyle(Graphite.secondaryText)
                        .accessibilityHidden(true)
                    TextField("Box speed", value: $boxSpeed, format: .number.grouping(.never))
                        .textFieldStyle(.plain)
                        .accessibilityHint(StockBuilderSession.boxSpeedLimits)
                    Text(verbatim: "50–3200")
                        .foregroundStyle(Graphite.tertiaryText)
                        .accessibilityHidden(true)
                }
                .font(Graphite.Typeface.number)
                .fieldFace()
            }
        }
        .frame(maxWidth: .infinity)
    }

    private func row(_ title: String, @ViewBuilder control: () -> some View) -> some View {
        ControlRow(title: title, labelWidth: 100, control: control)
    }

    private func slider(_ title: String, _ value: Binding<Float>, in range: ClosedRange<Float>, format: (Float) -> String) -> some View {
        row(title) {
            SliderField(valueWidth: 52) {
                Text(verbatim: format(value.wrappedValue))
                    .font(Graphite.Typeface.number)
                    .accessibilityHidden(true)
            } slider: {
                Slider(value: value, in: range)
                    .controlSize(.small)
                    .tint(Graphite.selection)
                    .accessibilityLabel(title)
            }
        }
    }

    private var trimmedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func loadCube() async {
        let url = source.url
        do {
            let parsed = try await Task.detached(priority: .userInitiated) {
                let accessing = url.startAccessingSecurityScopedResource()
                defer { if accessing { url.stopAccessingSecurityScopedResource() } }
                guard let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= 128 << 20 else {
                    throw UserStockStore.ArchiveError.tooLarge
                }
                return try LUT3D.parseCube(String(contentsOf: url, encoding: .utf8))
            }.value
            guard !Task.isCancelled else { return }
            cube = parsed
        } catch {
            guard !Task.isCancelled else { return }
            self.error = "Could not read the LUT: \(error)"
        }
    }

    private func updatePreview(_ request: PreviewRequest) async {
        guard let frame, let cube, let pixels = request.pixels else { return }
        guard let films = model.films else {
            previewError = "The film renderer is unavailable."
            return
        }
        previewError = nil
        do {
            try await Task.sleep(for: .milliseconds(120))
            let stock = try await Task.detached(priority: .userInitiated) {
                try CubeImporter.bake(cube, id: "user-import-preview", name: "LUT Preview", options: request.options)
            }.value
            try Task.checkCancellation()
            let image = try await films.importPreview(frame, stock: stock, space: request.space,
                                                      gamut: model.outputGamut(for: frame), pixels: pixels)
            guard !Task.isCancelled else { return }
            preview = image
            if image == nil { previewError = "Could not render this frame." }
        } catch {
            guard !Task.isCancelled else { return }
            preview = nil
            previewError = "Could not render this frame: \(error)"
        }
    }

    private func install() {
        guard !isWorking, !source.isCube || (cube != nil && !trimmedName.isEmpty && (50...3200).contains(boxSpeed)) else { return }
        let store = self.store
        let url = source.url
        let cube = self.cube
        let isCube = source.isCube
        let name = trimmedName
        var options = self.options
        if let rgb = NSColor(color).usingColorSpace(.sRGB) {
            func component(_ value: CGFloat) -> Float { Float(min(max(value, 0), 1)) }
            options.canisterColor = .init(red: component(rgb.redComponent), green: component(rgb.greenComponent),
                                          blue: component(rgb.blueComponent))
        }
        let importOptions = options
        let reservedIDs = Set(model.films?.stocks.map(\.id) ?? [])
        isWorking = true
        error = nil
        Task {
            defer { isWorking = false }
            do {
                let stock = try await Task.detached(priority: .userInitiated) {
                    if isCube, let cube {
                        let label = String(name.prefix(100)) + "-" + UUID().uuidString.prefix(8)
                        let id = UserStockStore.makeID(from: label, existingIDs: reservedIDs)
                        let stock = try CubeImporter.bake(cube, id: id, name: name, options: importOptions)
                        try store.install(stock)
                        return stock
                    }
                    let accessing = url.startAccessingSecurityScopedResource()
                    defer { if accessing { url.stopAccessingSecurityScopedResource() } }
                    return try store.importStock(from: url, excluding: reservedIDs)
                }.value
                model.reloadUserStocks()
                model.message = ["Imported \(stock.displayName)", model.presetDocumentImportError]
                    .compactMap { $0 }.joined(separator: "\n")
                dismiss()
            } catch {
                self.error = "Could not import the stock: \(error)"
            }
        }
    }
}
