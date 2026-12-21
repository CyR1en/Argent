import ArgentRoll
import SwiftUI

struct RollsDialog: View {
    let presentation: RollPresentation
    let onPreview: (UUID) -> Void
    let onRemove: (UUID) -> Void
    @Environment(RollModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        Group {
            if presentation == .shortcuts {
                shortcuts
            } else if let roll = model.library.first(where: { $0.id == presentation.rollID }) {
                switch presentation {
                case .preview(_, let index):
                    RollQuickLook(rollID: roll.id, name: roll.displayName, covers: model.rollCovers[roll.id] ?? [], index: index)
                case .offline: offline(roll)
                case .info: information(roll)
                case .remove: removal(roll)
                case .shortcuts: EmptyView()
                }
            } else {
                heading("This roll is no longer in the library.").frame(width: 410)
            }
        }
        .foregroundStyle(Graphite.text)
        .padding(24)
        .background(Graphite.workspace)
        .preferredColorScheme(Graphite.isDark ? .dark : .light)
        .focusEffectDisabled()
    }

    private func heading(_ title: String, cancelShortcut: Bool = true) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(verbatim: title)
                .font(DisplayFace.font(size: 22, face: "SemiBold"))
                .tracking(-0.4)
                .lineLimit(2)
                .truncationMode(.middle)
                .accessibilityAddTraits(.isHeader)
            Spacer()
            if cancelShortcut {
                CloseButton(help: "Close") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            } else {
                CloseButton(help: "Close") { dismiss() }
            }
        }
    }

    private func information(_ roll: BookmarkStore.LibraryRoll) -> some View {
        let covers = model.rollCovers[roll.id] ?? []
        let offline = model.unavailableRolls.contains(roll.id)
        let date = roll.date.formatted(RollDates.style(roll).month(.wide).day().year())
        let frames = roll.framesShown.map { " · \(RollModel.framesText($0))" } ?? ""
        let previewShape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        let folderShape = RoundedRectangle(cornerRadius: Graphite.Metric.actionRadius, style: .continuous)
        return VStack(alignment: .leading, spacing: 14) {
            heading(roll.name)
            Text(verbatim: date + frames)
                .font(Graphite.Typeface.body.monospacedDigit())
                .foregroundStyle(Graphite.secondaryText)
            if !covers.isEmpty {
                HStack(spacing: 4) {
                    ForEach(RollCoverStore.spread(covers.count, 3), id: \.self) { index in
                        Color.clear.overlay {
                            Image(decorative: covers[index], scale: 1)
                                .resizable()
                                .interpolation(.high)
                                .scaledToFill()
                        }
                        .clipped()
                    }
                }
                .frame(height: 102)
                .clipShape(previewShape)
                .overlay { previewShape.strokeBorder(contrast == .increased ? Graphite.strongBorder : Graphite.ink(0.10), lineWidth: 1) }
            }
            Text(verbatim: roll.sourceDescription + (offline ? " · Offline" : ""))
                .font(Graphite.Typeface.body)
                .foregroundStyle(Graphite.secondaryText)
            HStack(alignment: .firstTextBaseline, spacing: 9) {
                Image(systemName: "folder")
                    .font(.system(size: 15, weight: .light))
                    .foregroundStyle(Graphite.secondaryText)
                    .accessibilityHidden(true)
                Text(verbatim: DevelopStatusText.abbreviated(URL(fileURLWithPath: roll.path)))
                    .font(Graphite.Typeface.label)
                    .lineLimit(3)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
                    .help(roll.path)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(folderShape.fill(Graphite.ink(0.05)))
            .overlay { folderShape.strokeBorder(contrast == .increased ? Graphite.strongBorder : Graphite.border, lineWidth: 1) }
            HStack {
                Button("Show in Finder") { model.showLibraryRollInFinder(id: roll.id) }
                    .buttonStyle(.graphite(.secondary))
                    .disabled(offline)
                Spacer()
                Button("Rename…") {
                    dismiss()
                    model.renamingRoll = roll.id
                }
                .buttonStyle(.graphite(.secondary))
                Button("Done") { dismiss() }
                    .buttonStyle(.graphite(.primary))
                    .keyboardShortcut(.defaultAction)
            }
            .padding(.top, 10)
        }
        .frame(width: 470)
    }

    private func offline(_ roll: BookmarkStore.LibraryRoll) -> some View {
        let hasPreviews = model.rollCovers[roll.id]?.isEmpty == false
        let message = roll.volume.map { "Connect “\($0)” to open “\(roll.displayName)”." }
            ?? "Argent can’t reach the folder for “\(roll.displayName)”."
        return VStack(alignment: .leading, spacing: 14) {
            heading(roll.volume == nil ? "Folder unavailable" : "Drive offline")
            Text(verbatim: message + (hasPreviews ? " You can still browse its saved previews." : ""))
                .font(Graphite.Typeface.body)
                .foregroundStyle(Graphite.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
                .lineLimit(5)
                .truncationMode(.middle)
            SectionDivider()
            HStack {
                Spacer()
                Button("Close") { dismiss() }
                    .buttonStyle(.graphite(.secondary))
                if hasPreviews {
                    Button("View previews") { onPreview(roll.id) }
                        .buttonStyle(.graphite(.primary))
                        .keyboardShortcut(.defaultAction)
                }
            }
        }
        .frame(width: 404)
    }

    private func removal(_ roll: BookmarkStore.LibraryRoll) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            heading("Remove from Rolls?", cancelShortcut: false)
            Text("Argent will forget “\(roll.displayName)” and its import history. The folder and its photos will stay where they are.")
                .font(Graphite.Typeface.row)
                .foregroundStyle(Graphite.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
                .lineLimit(5)
                .truncationMode(.middle)
            SectionDivider()
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .buttonStyle(.graphite(.secondary))
                    .keyboardShortcut(.cancelAction)
                Button("Remove", role: .destructive) {
                    dismiss()
                    onRemove(roll.id)
                }
                .buttonStyle(DestructiveGraphiteButtonStyle())
            }
            .padding(.top, 2)
        }
        .frame(width: 404)
    }

    private var shortcuts: some View {
        let keys = [
            ("Search rolls", "⌘ F  or  /"), ("Import roll", "⌘ I"), ("Add existing folder", "⌘ O"),
            ("Quick Look", "Space"), ("Browse cover previews", "←  →"), ("Open focused roll", "Return"),
            ("Close preview", "Esc"), ("Keyboard shortcuts", "?")
        ]
        return VStack(alignment: .leading, spacing: 14) {
            heading("Keyboard shortcuts")
            VStack(spacing: 0) {
                ForEach(keys.indices, id: \.self) { index in
                    if index > 0 { SectionDivider() }
                    HStack {
                        Text(verbatim: keys[index].0)
                            .font(Graphite.Typeface.label)
                        Spacer()
                        Text(verbatim: keys[index].1)
                            .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                            .foregroundStyle(Graphite.text)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(Graphite.ink(0.09), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                            .overlay {
                                RoundedRectangle(cornerRadius: 5, style: .continuous)
                                    .strokeBorder(contrast == .increased ? Graphite.strongBorder : Graphite.border, lineWidth: 0.75)
                            }
                    }
                    .frame(height: 34)
                }
            }
        }
        .frame(width: 356)
    }
}

private struct RollQuickLook: View {
    let rollID: UUID
    let name: String
    let covers: [CGImage]
    @State var index: Int
    @State private var fullPreview: (index: Int, revision: UInt64, image: CGImage)?
    @Environment(RollModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        let current = covers.isEmpty ? 0 : min(max(0, index), covers.count - 1)
        let revision = model.coverStore.revision(for: rollID)
        let displayed: CGImage? = if covers.isEmpty {
            nil
        } else if let fullPreview, fullPreview.index == current, fullPreview.revision == revision {
            fullPreview.image
        } else {
            model.coverStore.cachedPreview(for: rollID, at: current) ?? covers[current]
        }
        return VStack(spacing: 14) {
            HStack {
                Text(verbatim: name)
                    .font(DisplayFace.font(size: 21, face: "SemiBold"))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                CloseButton(help: "Close Quick Look") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            if let displayed {
                let previewShape = RoundedRectangle(cornerRadius: 8, style: .continuous)
                let stageShape = RoundedRectangle(cornerRadius: 10, style: .continuous)
                ZStack {
                    stageShape.fill(Graphite.well)
                    Image(decorative: displayed, scale: 1)
                        .resizable()
                        .interpolation(.high)
                        .scaledToFit()
                        .clipShape(previewShape)
                        .overlay { previewShape.strokeBorder(contrast == .increased ? Graphite.strongBorder : Graphite.ink(0.12), lineWidth: 1) }
                        .shadow(color: Color.black.opacity(Graphite.isDark ? 0.35 : 0.12), radius: 10, y: 4)
                        .padding(18)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Preview \(current + 1) of \(covers.count)")
                HStack(spacing: 18) {
                    arrow("chevron.left", title: "Previous preview", current: current, step: -1)
                    Text("Preview \(current + 1) of \(covers.count)")
                        .font(Graphite.Typeface.number)
                        .foregroundStyle(Graphite.secondaryText)
                        .frame(minWidth: 114)
                    arrow("chevron.right", title: "Next preview", current: current, step: 1)
                }
                .disabled(covers.count == 1)
            } else {
                ContentUnavailableView("No previews available", systemImage: "photo")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task(id: "\(rollID.uuidString)-\(revision)-\(current)-\(covers.count)") {
            guard !covers.isEmpty else {
                fullPreview = nil
                return
            }
            let store = model.coverStore
            if let cached = store.cachedPreview(for: rollID, at: current) {
                fullPreview = (current, revision, cached)
                return
            }
            let loaded = await Task.detached(priority: .userInitiated) {
                store.preview(for: rollID, at: current)
            }.value
            guard !Task.isCancelled, store.revision(for: rollID) == revision, let loaded else { return }
            fullPreview = (current, revision, loaded)
        }
        .background {
            Button("Close Quick Look") { dismiss() }
                .keyboardShortcut(.space, modifiers: [])
                .hidden()
        }
        .frame(width: 580, height: 420)
    }

    private func arrow(_ symbol: String, title: String, current: Int, step: Int) -> some View {
        Button { index = (current + step + covers.count) % covers.count } label: {
            Image(systemName: symbol).frame(width: 30, height: 28)
        }
        .buttonStyle(.graphite(.icon, size: .small))
        .keyboardShortcut(step < 0 ? .leftArrow : .rightArrow, modifiers: [])
        .accessibilityLabel(title)
        .help(title)
    }
}

private struct DestructiveGraphiteButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        DestructiveGraphiteButton(configuration: configuration)
    }
}

private struct DestructiveGraphiteButton: View {
    let configuration: ButtonStyle.Configuration
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isEnabled) private var isEnabled
    @State private var spot = PointerSpot()

    var body: some View {
        let pressed = configuration.isPressed
        let shape = RoundedRectangle(cornerRadius: Graphite.Metric.actionRadius, style: .continuous)
        let fill: Color = pressed
            ? Color(red: 0.65, green: 0.12, blue: 0.11)
            : spot.isInside ? Color(red: 0.82, green: 0.19, blue: 0.17) : Color(red: 0.75, green: 0.16, blue: 0.14)
        configuration.label
            .font(Graphite.Typeface.action)
            .lineLimit(1)
            .foregroundStyle(.white)
            .padding(.horizontal, 16)
            .frame(minHeight: Graphite.Metric.actionHeight)
            .background(shape.fill(fill))
            .overlay {
                if contrast == .increased {
                    shape.strokeBorder(Color.white.opacity(0.85), lineWidth: 1.5)
                }
            }
            .overlay {
                PointerLight(spot: spot, shape: shape, isPressed: pressed, reach: 70, bloom: 44)
            }
            .contentShape(shape)
            .opacity(isEnabled ? 1 : 0.42)
            .onContinuousHover { spot.follow($0) }
            .animation(reduceMotion ? nil : Graphite.Motion.quick, value: spot.isInside)
            .animation(reduceMotion ? nil : Graphite.Motion.ease(pressed ? 0.07 : 0.35), value: pressed)
            .focusEffectDisabled()
            .pressSpring(pressed)
    }
}
