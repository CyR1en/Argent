import ArgentRoll
import SwiftUI

struct RollsDialog: View {
    let presentation: RollPresentation
    let onPreview: (UUID) -> Void
    let onRemove: (UUID) -> Void
    @Environment(RollModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        Group {
            if presentation == .shortcuts {
                shortcuts
            } else if let roll = model.library.first(where: { $0.id == presentation.rollID }) {
                switch presentation {
                case .preview(_, let index):
                    RollQuickLook(name: roll.displayName, covers: model.rollCovers[roll.id] ?? [], index: index)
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
        .background(RollsStyle.ground)
        .preferredColorScheme(Graphite.isDark ? .dark : .light)
    }

    private func heading(_ title: String) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(verbatim: title)
                .font(DisplayFace.font(size: 24, face: "SemiBold"))
                .tracking(-0.5)
                .lineLimit(2)
                .truncationMode(.middle)
                .accessibilityAddTraits(.isHeader)
            Spacer()
            CloseButton(help: "Close") { dismiss() }
                .keyboardShortcut(.cancelAction)
        }
    }

    private func information(_ roll: BookmarkStore.LibraryRoll) -> some View {
        let covers = model.rollCovers[roll.id] ?? []
        let offline = model.unavailableRolls.contains(roll.id)
        let date = roll.date.formatted(RollDates.style(roll).month(.wide).day().year())
        let frames = roll.framesShown.map { "  ·  \(RollModel.framesText($0))" } ?? ""
        return VStack(alignment: .leading, spacing: 14) {
            heading(roll.name)
            Text(verbatim: date + frames)
                .foregroundStyle(Graphite.secondaryText)
            if !covers.isEmpty {
                HStack(spacing: 4) {
                    ForEach(RollCoverStore.spread(covers.count, 3), id: \.self) { index in
                        Color.clear.overlay {
                            Image(decorative: covers[index], scale: 1).resizable().scaledToFill()
                        }
                        .clipped()
                    }
                }
                .frame(height: 102)
                .clipShape(.rect(cornerRadius: 7))
            }
            Text(verbatim: roll.sourceDescription + (offline ? " · Offline" : ""))
                .foregroundStyle(Graphite.secondaryText)
            Label {
                Text(verbatim: DevelopStatusText.abbreviated(URL(fileURLWithPath: roll.path)))
                    .lineLimit(3)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
            } icon: {
                Image(systemName: "folder")
            }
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
            .padding(.top, 8)
        }
        .frame(width: 404)
    }

    private func removal(_ roll: BookmarkStore.LibraryRoll) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Remove from Rolls?")
                .font(DisplayFace.font(size: 24, face: "SemiBold"))
            Text("Argent will forget “\(roll.displayName)” and its import history. The folder and its photos will stay where they are.")
                .font(Graphite.Typeface.row)
                .foregroundStyle(Graphite.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
                .lineLimit(5)
                .truncationMode(.middle)
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Remove", role: .destructive) {
                    dismiss()
                    onRemove(roll.id)
                }
            }
            .controlSize(.large)
            .padding(.top, 8)
        }
        .frame(width: 404)
    }

    private var shortcuts: some View {
        let keys = [
            ("Search rolls", "⌘ F  or  /"), ("Import roll", "⌘ I"), ("Add existing folder", "⌘ O"),
            ("Quick Look", "Space"), ("Browse previews", "←  →"), ("Open focused roll", "Return"), ("Close preview", "Esc")
        ]
        return VStack(alignment: .leading, spacing: 13) {
            heading("Keyboard shortcuts")
            ForEach(keys, id: \.0) { title, key in
                HStack {
                    Text(verbatim: title)
                    Spacer()
                    Text(verbatim: key)
                        .font(Graphite.Typeface.number)
                        .padding(.horizontal, 8)
                        .frame(minHeight: 24)
                        .background(Graphite.hoverFill, in: .rect(cornerRadius: 5))
                }
            }
        }
        .frame(width: 356)
    }
}

private struct RollQuickLook: View {
    let name: String
    let covers: [CGImage]
    @State var index: Int
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 14) {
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
            if !covers.isEmpty {
                let current = min(max(0, index), covers.count - 1)
                Image(decorative: covers[current], scale: 1)
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .accessibilityLabel("Preview \(current + 1) of \(covers.count)")
                HStack(spacing: 18) {
                    arrow("chevron.left", title: "Previous preview", step: -1)
                    Text("Preview \(current + 1) of \(covers.count)")
                        .font(Graphite.Typeface.number)
                        .foregroundStyle(Graphite.secondaryText)
                        .frame(minWidth: 114)
                    arrow("chevron.right", title: "Next preview", step: 1)
                }
                .disabled(covers.count == 1)
            } else {
                ContentUnavailableView("No previews available", systemImage: "photo")
            }
        }
        .background {
            Button("Close Quick Look") { dismiss() }
                .keyboardShortcut(.space, modifiers: [])
                .hidden()
        }
        .frame(width: 540, height: 386)
    }

    private func arrow(_ symbol: String, title: String, step: Int) -> some View {
        Button { index = (index + step + covers.count) % covers.count } label: {
            Image(systemName: symbol).frame(width: 30, height: 28)
        }
        .buttonStyle(.plain)
        .keyboardShortcut(step < 0 ? .leftArrow : .rightArrow, modifiers: [])
        .accessibilityLabel(title)
        .help(title)
    }
}
