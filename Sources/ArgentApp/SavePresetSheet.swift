import AppKit
import ArgentRoll
import SwiftUI

struct SavePresetSheet: View {
    let model: RollModel
    let frame: Frame
    let store: PresetStore
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var parts = PresetParts.all
    @State private var hasColor = false
    @State private var color = Graphite.selection
    @State private var bakeToStock = false
    @State private var error: String?

    private var trimmedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var canBake: Bool { model.canMakeBakedStock(from: frame) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Save look as preset")
                .font(Graphite.Typeface.panelTitle)
                .accessibilityAddTraits(.isHeader)
            TextField("Name", text: $name, prompt: Text("Name").foregroundStyle(Graphite.tertiaryText))
                .textFieldStyle(.plain)
                .font(Graphite.Typeface.label)
                .fieldFace()
                .padding(.top, 14)
            VStack(alignment: .leading, spacing: Graphite.Metric.xs) {
                HStack(spacing: Graphite.Metric.s) {
                    Toggle("Tag color", isOn: $hasColor)
                    if hasColor { ColorPicker("Tag color", selection: $color, supportsOpacity: false).labelsHidden() }
                }
                .frame(height: 24)
                Toggle("Bake to custom stock", isOn: $bakeToStock)
                    .disabled(!canBake)
                    .frame(height: 24)
            }
            .padding(.top, Graphite.Metric.m)
            .padding(.bottom, 14)
            SectionDivider()
            VStack(alignment: .leading, spacing: Graphite.Metric.s) {
                if bakeToStock {
                    note("Opens the Stock Builder with this frame’s global look. Local edits and lens corrections are not baked in.")
                } else {
                    Text("Include")
                        .font(Graphite.Typeface.chipTitle)
                        .accessibilityAddTraits(.isHeader)
                    part("Base stock", .stock)
                    part("Film settings", .filmControls)
                    part("Light", .light)
                    part("Presence", .presence)
                    part("Curves", .curves)
                    note("Masks, removals and lens corrections are not saved.")
                        .padding(.top, Graphite.Metric.xs)
                }
                if let error { FailureLine(text: error) }
            }
            .padding(.vertical, 16)
            SectionDivider()
            HStack(spacing: Graphite.Metric.s) {
                Spacer()
                Button("Cancel") { dismiss() }
                    .buttonStyle(.graphite(.secondary))
                    .keyboardShortcut(.cancelAction)
                Button(bakeToStock ? "Continue…" : "Save") { save() }
                    .buttonStyle(.graphite(.primary))
                    .keyboardShortcut(.defaultAction)
                    .disabled(trimmedName.isEmpty || (bakeToStock ? !canBake : parts.isEmpty || !model.canSavePreset(from: frame)))
            }
            .padding(.top, 18)
        }
        .toggleStyle(.checkbox)
        .frame(width: 332)
        .environment(\.isOnGlass, true)
        .dialogSheet()
    }

    private func note(_ text: String) -> some View {
        Text(verbatim: text)
            .font(Graphite.Typeface.small)
            .foregroundStyle(Graphite.secondaryText)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func part(_ title: String, _ part: PresetParts) -> some View {
        Toggle(title, isOn: Binding(get: { parts.contains(part) }, set: { included in
            if included { parts.insert(part) } else { parts.remove(part) }
        }))
    }

    private func save() {
        guard model.canSavePreset(from: frame) else { return }
        let rgb = hasColor ? NSColor(color).usingColorSpace(.sRGB).map {
            [$0.redComponent, $0.greenComponent, $0.blueComponent].map { Float(min(max($0, 0), 1)) }
        } : nil
        do {
            if bakeToStock {
                try model.bakePresetAsStock(from: frame, name: trimmedName, canisterColor: rgb)
            } else {
                try store.save(model.makePreset(from: frame, name: trimmedName, includedParts: parts, canisterColor: rgb))
                model.reloadLookPresets()
                dismiss()
            }
        } catch {
            self.error = error.localizedDescription
        }
    }
}
