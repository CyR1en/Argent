import ArgentCore
import ArgentRoll
import SwiftUI

enum RemoveCopy {
    static let hint = "Paint over an object, or click it."
    static let removeHelp = "Remove what is selected, with its shadow and reflections (Return)"
    static let snapNote = "A stroke or a click selects the whole object."

    static func count(_ rows: Int) -> String { rows == 1 ? "1 removal" : "\(rows) removals" }
    static let sizeHelp = "The brush’s width, as a share of the picture’s longer side. ] and [ change it."

    static let modelTitle = "Remove needs its model"
    static func modelNote(size: String) -> String { "A \(size) download, free for non\u{2011}commercial use." }
    static let modelDownloadHelp = "Read the model’s terms, then download it in the background"
    static let modelFailed = "The model’s download failed"
    static let modelInstalled = "Remove’s model is installed"
    static let modelDetailsHelp = "Show the download, or stop it"

    static func modelStep(_ step: MaskModelPack.Step, size: String) -> String {
        switch step {
        case .downloading(let fraction): "Downloading the model (\(size)) · \(fraction.formatted(.percent.precision(.fractionLength(0))))"
        case .checking: "Checking the download…"
        case .unpacking, .done: "Installing the model…"
        }
    }

    static func snapHelp(_ availability: ObjectSelector.Availability) -> String {
        switch availability {
        case .ready:
            return "A stroke or a click selects the whole object under it. Off, the selection is what you paint."
        case .downloading:
            return "macOS is downloading what Snap to Object needs. Until then the selection is what you paint."
        case .unavailable(let why):
            let reason = why.hasSuffix(".") ? String(why.dropLast()) : why
            return "\(reason). The selection is what you paint."
        }
    }
}

enum RemoveList {
    static func opened(_ open: UUID?, from old: [RemovalRowState], to new: [RemovalRowState]) -> UUID? {
        let made = new.filter { !$0.isPending }
        let before = Set(old.filter { !$0.isPending }.map(\.id))
        if let arrived = made.last(where: { !before.contains($0.id) }) { return arrived.id }
        return made.contains { $0.id == open } ? open : nil
    }
}

struct RemoveInspector: View {
    let frame: Frame
    var initialRemoval: UUID? = nil
    @Environment(RollModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var open: UUID?
    @State private var known: (frame: URL, rows: [RemovalRowState])?

    var body: some View {
        let selection = model.remove.selection, rows = model.removalRows(for: frame)
        let canAdjust = model.canAdjust(frame)
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 0) {
                brush
                snap(selection)
                    .padding(.top, AdjustRowMetric.pairSpacing)
                removeButton
                    .padding(.top, AdjustRowMetric.pairSpacing)
                hint(selection)
                    .padding(.top, Graphite.Metric.s)
            }
            .disabled(!canAdjust)
            if model.remove.needsModel {
                RemoveModelOffer()
                    .padding(.top, Graphite.Metric.m)
            }
            if !rows.isEmpty {
                SectionDivider()
                    .padding(.top, Graphite.Metric.m)
                InspectorSectionHeader(title: RemoveCopy.count(rows.count))
                    .padding(.top, Graphite.Metric.m)
                    .padding(.bottom, AdjustRowMetric.rowSpacing)
                VStack(spacing: Graphite.Metric.xs) {
                    ForEach(rows) { row in
                        RemoveRow(frame: frame, row: row, isOpen: open == row.id, canAdjust: canAdjust) { toggle(row.id) }
                            .id(row.id)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Removals for this frame")
        .onAppear { model.removeTabShown(for: frame) }
        .onChange(of: frame.url) { model.removeTabShown(for: frame) }
        .onDisappear { model.removeTabHidden() }
        .onChange(of: rows, initial: true) { _, rows in follow(rows) }
        .onChange(of: initialRemoval) { _, requested in
            if let requested, rows.contains(where: { $0.id == requested && !$0.isPending }) { open = requested }
        }
    }

    private func follow(_ rows: [RemovalRowState]) {
        let old = known?.frame == frame.url ? known?.rows ?? [] : []
        let requested = initialRemoval.flatMap { id in
            old.contains { $0.id == id && !$0.isPending } ? nil : rows.first { $0.id == id && !$0.isPending }?.id
        }
        let next = requested ?? RemoveList.opened(known?.frame == frame.url ? open : nil, from: old, to: rows)
        known = (frame.url, rows)
        guard next != open else { return }
        withAnimation(reduceMotion || old.isEmpty ? nil : Graphite.Motion.quick) { open = next }
    }

    private func toggle(_ id: UUID) {
        withAnimation(reduceMotion ? nil : Graphite.Motion.quick) { open = open == id ? nil : id }
    }

    private var brush: some View {
        let session = model.remove, spec = AdjustmentSliderSpec.removeBrushSize
        return VStack(alignment: .leading, spacing: AdjustRowMetric.rowSpacing) {
            InspectorSectionHeader(title: "Brush")
            HStack(alignment: .bottom, spacing: Graphite.Metric.m) {
                ManualAdjustmentRow(spec: spec, help: RemoveCopy.sizeHelp,
                                    value: Binding(get: { spec.snapped(Float(session.brushSize)) },
                                                   set: { session.brushSize = RemovePhotograph.size(spec.snapped($0)) }),
                                    snapshot: session.brushSize, beginGesture: {}, endGesture: {})
                BrushSizePreview(fraction: spec.fraction(of: spec.snapped(Float(session.brushSize))))
            }
        }
    }

    private func snap(_ selection: RemoveSelectionState) -> some View {
        let isReady = selection.snap == .ready
        return HStack(alignment: .center, spacing: Graphite.Metric.m) {
            VStack(alignment: .leading, spacing: 1) {
                Text("Snap to Object")
                    .font(Graphite.Typeface.label)
                    .foregroundStyle(isReady ? Graphite.text : Graphite.tertiaryText)
                Text(verbatim: isReady ? RemoveCopy.snapNote : RemoveCopy.snapHelp(selection.snap))
                    .font(Graphite.Typeface.caption)
                    .foregroundStyle(isReady ? Graphite.secondaryText : Graphite.tertiaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .accessibilityHidden(true)
            Spacer(minLength: 0)
            InspectorSwitch(title: "Snap to Object", isOn: isReady && selection.snapsToObject, help: RemoveCopy.snapHelp(selection.snap)) {
                model.setRemoveSnapsToObject(!selection.snapsToObject)
            }
            .disabled(!isReady)
        }
    }

    private var removeButton: some View {
        Button { model.commitRemoval(on: frame) } label: {
            HStack(spacing: 6) {
                Text("Remove")
                Image(systemName: "return")
                    .font(.system(size: 10, weight: .semibold))
                    .opacity(0.7)
                    .accessibilityHidden(true)
            }
            .frame(maxWidth: .infinity)
        }
        // Drawn on the panel, not in glass: on the panel's solid surface the glass drew a disabled Remove as nothing.
        .buttonStyle(InspectorButtonStyle(kind: .primary))
        .disabled(!RemovePhotograph.canRemove(on: frame, model: model))
        .help(RemoveCopy.removeHelp)
        .accessibilityLabel("Remove")
    }

    private func hint(_ selection: RemoveSelectionState) -> some View {
        let isShown = selection.coverage == nil && selection.stroke.isEmpty && !selection.isSnapping
        return Text(verbatim: RemoveCopy.hint)
            .font(Graphite.Typeface.small)
            .foregroundStyle(Graphite.secondaryText)
            .lineLimit(1)
            .frame(maxWidth: .infinity)
            .opacity(isShown ? 1 : 0)
            .accessibilityHidden(!isShown)
            .animation(reduceMotion ? nil : Graphite.Motion.quick, value: isShown)
    }
}

struct RemoveModelOffer: View {
    @Environment(RollModel.self) private var model

    var body: some View {
        let download = model.removeModel
        VStack(alignment: .leading, spacing: Graphite.Metric.s) {
            switch download.phase {
            case .running(let step):
                Text(verbatim: RemoveCopy.modelStep(step, size: download.sizeWords))
                    .font(Graphite.Typeface.small.monospacedDigit())
                    .foregroundStyle(Graphite.text)
                    .fixedSize(horizontal: false, vertical: true)
                Group {
                    if case .downloading(let fraction) = step { ProgressView(value: fraction) } else { ProgressView() }
                }
                .progressViewStyle(.linear)
                .tint(Graphite.text)
                .accessibilityHidden(true)
                button("Details…", help: RemoveCopy.modelDetailsHelp)
            case .failed:
                title(RemoveCopy.modelFailed)
                button("Try Again…", help: RemoveCopy.modelDownloadHelp)
            case .done:
                title(RemoveCopy.modelInstalled)
            case .idle:
                title(RemoveCopy.modelTitle)
                Text(verbatim: RemoveCopy.modelNote(size: download.sizeWords))
                    .font(Graphite.Typeface.small)
                    .foregroundStyle(Graphite.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
                button("Download…", help: RemoveCopy.modelDownloadHelp)
            }
        }
        .padding(Graphite.Metric.m)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            RoundedRectangle(cornerRadius: Graphite.Metric.controlRadius, style: .continuous).fill(Graphite.ink(0.05))
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Remove’s model")
    }

    private func title(_ text: String) -> some View {
        Text(verbatim: text)
            .font(Graphite.Typeface.label)
            .foregroundStyle(Graphite.text)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func button(_ title: String, help: String) -> some View {
        Button(title) { model.showRemoveModel() }
            .buttonStyle(.graphite(.secondary, size: .small))
            .fixedSize()
            .help(help)
            .padding(.top, 2)
    }
}

private struct BrushSizePreview: View {
    let fraction: CGFloat
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    static let side: CGFloat = 30

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Graphite.Metric.actionRadius, style: .continuous)
        let diameter = 4 + min(1, max(0, fraction)) * (Self.side - 10)
        shape
            .fill(Graphite.ink(0.04))
            .overlay { shape.strokeBorder(Graphite.ink(0.1), lineWidth: 1) }
            .frame(width: Self.side, height: Self.side)
            .overlay {
                Circle()
                    .strokeBorder(Graphite.text, lineWidth: 1)
                    .frame(width: diameter, height: diameter)
                    .animation(reduceMotion ? nil : Graphite.Motion.follow, value: diameter)
            }
            .opacity(isEnabled ? 1 : 0.42)
            .accessibilityHidden(true)
    }
}
