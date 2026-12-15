import ArgentRoll
import SwiftUI

struct RollsPage: View {
    @Environment(RollModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var contrast
    /// The title's frame (the first-roll choices in an empty library) and the drop card's, for the backdrop.
    @State private var headerFrame: CGRect?
    @State private var dropFrame: CGRect?
    @Bindable var browser: RollsBrowser
    @State private var pinned = false
    @State private var renameText = ""
    @State private var removed: RollModel.RemovedLibraryRoll?
    enum Focus { case library, search }
    @FocusState private var focus: Focus?

    /// The page's own coordinate space, the backdrop's.
    nonisolated private static let space = "RollsPage"

    private var showsFirstRoll: Bool { model.library.isEmpty && !model.importSession.isCopying }

    var body: some View {
        ZStack {
            GeometryReader { room in
                ScrollViewReader { proxy in
                    library(in: room.size)
                        .task(id: AppearanceSettings.shared.rollsLayout) {
                            guard let target = browser.layoutPosition else { return }
                            await Task.yield()
                            guard !Task.isCancelled, target == browser.layoutPosition else { return }
                            switch target {
                            case .roll(let id, _):
                                proxy.scrollTo(id, anchor: .top)
                            case .offset(let y):
                                browser.position.scrollTo(y: y)
                                browser.layoutPosition = nil
                            }
                        }
                }
            }
            if model.isImportSourceShown {
                Color.black.opacity(0.3)
                    .contentShape(Rectangle())
                    .onTapGesture { model.isImportSourceShown = false }
                    .transition(.opacity)
                    .accessibilityHidden(true)
                ImportSourceSheet()
                    .transition(.opacity.combined(with: .scale(scale: 0.98)))
            }
            if model.openRollHero == .dropTargeted {
                DropCard()
                    .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(Self.space)) } action: { dropFrame = $0 }
                    .transition(.opacity)
            }
        }
        .overlay(alignment: .bottom) {
            VStack(spacing: 8) {
                RollsFootNotice()
                if let removed {
                    HStack(spacing: Graphite.Metric.m) {
                        Text("Removed from Rolls").font(Graphite.Typeface.label)
                        Button("Undo") {
                            if model.restoreLibraryRoll(removed) != nil { self.removed = nil }
                        }
                        .disabled(model.isQuitting)
                        .buttonStyle(.graphite(.secondary, size: .small))
                        CloseButton(help: "Dismiss") { self.removed = nil }
                    }
                    .footNotice()
                    .task(id: removed.entry.id) {
                        try? await Task.sleep(for: .seconds(9))
                        if !Task.isCancelled { self.removed = nil }
                    }
                }
            }
            .padding(.bottom, Graphite.Metric.edge)
            .padding(.horizontal, Graphite.Metric.xl)
            .allowsHitTesting(!model.isImportSourceShown)
            .accessibilityHidden(model.isImportSourceShown)
        }
        .coordinateSpace(.named(Self.space))
        .background {
            ZStack {
                if AppearanceSettings.shared.showsOpenRollBackdrop, contrast != .increased {
                    OpenRollBackdrop(column: headerFrame, heroZone: model.openRollHero == .dropTargeted ? dropFrame : nil,
                                     hero: model.openRollHero, reduceMotion: reduceMotion)
                        // The header has a clear zone, but roll names and folder paths scroll over the pattern.
                        .opacity(showsFirstRoll ? 1 : 0.12)
                        .accessibilityHidden(true)
                }
                // The page's empty room moves the window, as the rail's does: the window has no title bar.
                Color.clear
                    .contentShape(Rectangle())
                    .gesture(WindowDragGesture())
            }
        }
        .animation(reduceMotion ? nil : Graphite.Motion.panel, value: model.isImportSourceShown)
        .animation(reduceMotion ? nil : Graphite.Motion.quick, value: model.openRollHero)
        .animation(reduceMotion ? nil : Graphite.Motion.quick, value: model.message)
        .animation(reduceMotion ? nil : Graphite.Motion.quick, value: model.offeredCard)
        .animation(reduceMotion ? nil : Graphite.Motion.panel, value: model.importNotice)
        .animation(reduceMotion ? nil : Graphite.Motion.panel, value: model.maskModels.noticeKind)
        .animation(reduceMotion ? nil : Graphite.Motion.panel, value: model.removeModel.noticeKind)
        .onAppear {
            model.refreshLibraryAvailability()
            model.loadLibraryCovers(oldestFirst: browser.oldestFirst)
            #if DEBUG
            model.applyOpenRollDebugStates()
            #endif
        }
        .onChange(of: model.library) { model.loadLibraryCovers(oldestFirst: browser.oldestFirst) }
        .task(id: model.library.isEmpty, priority: .utility) {
            guard !model.library.isEmpty, model.librarySearch.isEmpty else { return }
            let index = await RollSearchIndex.prepared(for: model.library)
            guard !Task.isCancelled, model.librarySearch.isEmpty else { return }
            model.librarySearch = index
        }
        .sheet(item: $browser.presentation) { panel in
            RollsDialog(presentation: panel) { id in
                browser.presentation = .preview(id, index: 0)
            } onRemove: { id in
                removed = model.removeLibraryRollWithUndo(id: id)
            }
            .environment(model)
        }
        .onDisappear { browser.presentation = nil }
        .alert("Rename Roll", isPresented: Binding(get: { model.renamingRoll != nil }, set: { if !$0 { model.renamingRoll = nil } })) {
            TextField("Name", text: $renameText)
            Button("Rename") { if let id = model.renamingRoll { model.renameLibraryRoll(id: id, to: renameText) } }
                .disabled(renameText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            Button("Cancel", role: .cancel) { model.renamingRoll = nil }
        } message: {
            Text("Only the name in Argent changes. The folder keeps its name.")
        }
        .onChange(of: model.renamingRoll) { _, id in
            renameText = id.flatMap { id in model.library.first { $0.id == id }?.name } ?? ""
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Rolls")
    }

    private func library(in size: CGSize) -> some View {
        let metrics = RollsMetrics(width: size.width)
        let results = browser.results(in: model)
        return VStack(spacing: 0) {
            if !showsFirstRoll {
                RollsToolbar(browser: browser, metrics: metrics,
                             summary: model.library.isEmpty ? "Importing your first roll" : results.summary, pinned: pinned,
                             focus: $focus)
                    .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(Self.space)) } action: { headerFrame = $0 }
                    .padding(.top, pinned ? 0 : metrics.top)
            }
            ScrollView {
                if showsFirstRoll {
                    VStack(spacing: 0) {
                        notices
                        EmptyLibrary()
                            .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(Self.space)) } action: { headerFrame = $0 }
                            .padding(.top, model.message != nil || model.offeredCard != nil ? 24 : 0)
                            .opacity(model.openRollHero == .dropTargeted ? 0 : 1)
                    }
                    .padding(20)
                    .frame(maxWidth: metrics.column, minHeight: size.height)
                    .frame(maxWidth: .infinity)
                } else {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        notices
                        pendingRolls(metrics)
                        if results.count == 0, !model.library.isEmpty { noMatches }
                        ForEach(results.months) { month in
                            monthHeader(month, metrics: metrics)
                                .padding(.top, month.id == results.months.first?.id ? 0 : metrics.compact ? 12 : 23)
                            if !browser.isCollapsed(month) {
                                rolls(in: month, metrics: metrics)
                            }
                        }
                    }
                    .frame(width: metrics.column, alignment: .leading)
                    .padding(.bottom, 104)
                    .frame(maxWidth: .infinity)
                }
            }
            .focusable()
            .focusEffectDisabled()
            .focused($focus, equals: .library)
            .scrollPosition($browser.position)
            .scrollBounceBehavior(.basedOnSize)
            .onScrollGeometryChange(for: CGFloat.self) { $0.contentOffset.y + $0.contentInsets.top } action: { _, y in
                browser.offset = max(0, y)
                let nowPinned = y >= metrics.top
                if pinned != nowPinned {
                    withAnimation(reduceMotion ? nil : Graphite.Motion.quick) { pinned = nowPinned }
                }
            }
            .onScrollPhaseChange { _, phase in
                if phase == .interacting || phase == .tracking { browser.layoutPosition = nil }
            }
            .onChange(of: size.width) { browser.layoutPosition = nil }
            .onChange(of: model.message) { if model.message != nil { browser.scrollToTop() } }
            .onChange(of: model.importSession.isCopying) { if model.importSession.isCopying { browser.scrollToTop() } }
            .onDisappear {
                browser.layoutPosition = nil
                browser.visible.removeAll()
                browser.position.scrollTo(y: browser.offset)
            }
        }
        .task { if !showsFirstRoll { focus = .library } }
        .allowsHitTesting(!model.isImportSourceShown)
        .accessibilityHidden(model.isImportSourceShown)
    }

    private func rolls(in month: RollMonth, metrics: RollsMetrics) -> some View {
        let layout = AppearanceSettings.shared.rollsLayout
        let columns = layout == .filmstrips ? 1 : metrics.coverColumns
        let spacing = layout == .filmstrips ? metrics.rowSpacing : metrics.compact ? 24 : 32
        let current = model.openLibraryRoll?.id
        return LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: metrics.coverGap), count: columns),
                         alignment: .leading, spacing: spacing) {
            ForEach(month.rolls) { roll in
                LibraryRollCell(roll: roll, layout: layout, metrics: metrics, isOpen: current == roll.id,
                                searchFocused: focus == .search) {
                    browser.presentation = $0
                }
                .onScrollVisibilityChange(threshold: 0.25) { visible in
                    if visible { browser.visible.insert(roll.id) } else { browser.visible.remove(roll.id) }
                }
                .id(roll.id)
            }
        }
        .padding(.top, metrics.compact ? 12 : 17)
    }

    private func monthHeader(_ month: RollMonth, metrics: RollsMetrics) -> some View {
        let closed = browser.isCollapsed(month)
        return HStack(spacing: 15) {
            Button {
                withAnimation(reduceMotion ? nil : Graphite.Motion.quick) { browser.toggle(month) }
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: "chevron.down")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(Graphite.secondaryText)
                        .frame(width: 14)
                        .rotationEffect(.degrees(closed ? -90 : 0))
                    Text(verbatim: month.title)
                        .font(DisplayFace.font(size: metrics.compact ? 16 : 18, face: "SemiBold"))
                        .tracking(-0.42)
                        .foregroundStyle(Graphite.text)
                    Text(verbatim: RollsResults.rollCount(month.rolls.count))
                        .font(DisplayFace.font(size: metrics.compact ? 12 : 13))
                        .foregroundStyle(Graphite.tertiaryText)
                }
                .frame(minHeight: 25)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(.isHeader)
            .accessibilityValue(closed ? "Collapsed" : "Expanded")
            .help(closed ? "Show \(month.title)" : "Hide \(month.title)")
            (contrast == .increased ? Graphite.strongBorder : Graphite.hairline).frame(height: 1)
        }
        .padding(.top, metrics.compact ? 12 : 19)
    }

    @ViewBuilder private var notices: some View {
        if let message = model.message {
            RollsMessage(message: message, hint: model.openRollMessageHint) { model.message = nil }
                .padding(.top, Graphite.Metric.xl)
                .transition(.opacity)
        }
        if let card = model.offeredCard, !model.isImportSourceShown {
            CardBanner(card: card)
                .padding(.top, Graphite.Metric.xl)
                .transition(.opacity)
        }
    }

    @ViewBuilder private func pendingRolls(_ metrics: RollsMetrics) -> some View {
        if case .copying(let review, let folder, let done, let total) = model.importSession {
            let pending = model.importPendingRolls
            let detail = pending.count > 1 ? "\(pending.count) rolls · \(review.card.name)" : review.card.name
            PageSectionHeading(title: "Importing", detail: detail)
                .padding(.top, 20)
                .padding(.bottom, 14)
            if pending.count > 1 {
                ForEach(browser.oldestFirst ? pending : Array(pending.reversed())) { roll in
                    PendingRollRow(name: roll.name, covers: roll.covers, done: roll.done, total: roll.total, metrics: metrics)
                }
            } else {
                PendingRollRow(name: folder.lastPathComponent, covers: model.importCovers, done: done, total: total, metrics: metrics)
            }
        }
    }

    private var noMatches: some View {
        VStack(spacing: 12) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 28, weight: .light))
                .foregroundStyle(Graphite.tertiaryText)
                .accessibilityHidden(true)
            Text("No matching rolls")
                .font(DisplayFace.font(size: 24, face: "SemiBold"))
            Text("Try a roll name, a date or an import source.")
                .font(Graphite.Typeface.body)
                .foregroundStyle(Graphite.secondaryText)
            Button("Clear search") { browser.query = "" }
                .buttonStyle(.graphite(.secondary))
                .padding(.top, 6)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 64)
    }
}

private struct PendingRollRow: View {
    let name: String
    let covers: [CGImage]
    let done: Int
    let total: Int
    let metrics: RollsMetrics

    var body: some View {
        let progress = total > 0 ? min(1, Double(done) / Double(total)) : 0
        let visible = Int((progress * Double(covers.count)).rounded(.up))
        HStack(spacing: metrics.gutter) {
            VStack(alignment: .leading, spacing: 8) {
                Text(verbatim: name)
                    .font(DisplayFace.font(size: 20, face: "SemiBold"))
                    .lineLimit(2)
                    .truncationMode(.middle)
                Text("\(min(done, total)) of \(total) copied")
                    .font(Graphite.Typeface.body.monospacedDigit())
                    .foregroundStyle(Graphite.secondaryText)
                ProgressView(value: progress)
                    .progressViewStyle(.linear)
                    .tint(RollsStyle.accent)
            }
            .frame(width: metrics.meta, alignment: .leading)
            LibraryArtwork(layout: .filmstrips, covers: visible == 0 ? nil : Array(covers.prefix(visible)),
                           frames: total, slots: metrics.slots, hovered: .constant(nil), peek: { _ in })
                .frame(height: metrics.stripHeight(edges: AppearanceSettings.shared.showsFilmEdges))
                .allowsHitTesting(false)
        }
        .padding(.bottom, metrics.rowSpacing)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(name), copying \(min(done, total)) of \(total)")
    }
}

// MARK: - Around the rows

/// The card just inserted, offered for import: Not now until it is inserted again, or Import, which reads it and
/// shows its frames to review.
private struct CardBanner: View {
    let card: Card
    @Environment(RollModel.self) private var model

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        HStack(spacing: 14) {
            Image(systemName: "sdcard")
                .font(.system(size: 17, weight: .light))
                .foregroundStyle(Graphite.text)
                .frame(width: 34, height: 34)
                .background(Graphite.ink(0.08), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                .overlay(alignment: .topTrailing) {
                    Circle().fill(RollsStyle.accent).frame(width: 8, height: 8).offset(x: 2, y: -2)
                }
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: "Card \u{201C}\(card.name)\u{201D} inserted")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(Graphite.text)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(verbatim: card.rawCount.map(RollModel.framesText) ?? "Its folders could not be read")
                    .font(Graphite.Typeface.small.monospacedDigit())
                    .foregroundStyle(Graphite.secondaryText)
            }
            Spacer(minLength: Graphite.Metric.m)
            Button("Not now") { model.dismissCard(card) }
                .buttonStyle(.graphite(.quiet, size: .small))
                .help("Hide this until the card is inserted again")
            Button("Import…") { model.startImport(card) }
                .buttonStyle(.graphite(.secondary, size: .small))
                .disabled(!model.canImport(card))
                .help(model.importHelp(card))
        }
        .padding(.leading, 14)
        .padding(.trailing, 12)
        .frame(minHeight: 58)
        .background { shape.fill(Graphite.chrome.opacity(0.6)) }
        .overlay { shape.strokeBorder(Graphite.ink(0.3), style: StrokeStyle(lineWidth: 1, dash: [5, 4])) }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(RollModel.offerText(card))
    }
}

/// Why the last open gave no roll, as the model says it, with the way on under it and a close.
private struct RollsMessage: View {
    let message: String
    let hint: String?
    let dismiss: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: Graphite.Metric.m) {
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 15, weight: .light))
                .foregroundStyle(Graphite.secondaryText)
                .padding(.top, 1)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: message)
                    .font(Graphite.Typeface.body)
                    .foregroundStyle(Graphite.text)
                    .fixedSize(horizontal: false, vertical: true)
                    .lineLimit(4)
                if let hint {
                    Text(verbatim: hint)
                        .font(Graphite.Typeface.small)
                        .foregroundStyle(Graphite.secondaryText)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .combine)
            CloseButton(help: "Hide this message", action: dismiss)
                .padding(.top, -4)
                .padding(.trailing, -4)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .graphiteCard(cornerRadius: 10)
        .frame(maxWidth: 640, alignment: .leading)
    }
}

/// No rolls yet: Import roll, or a folder added where it is.
private struct EmptyLibrary: View {
    @Environment(RollModel.self) private var model

    private static let samples = ["TrainWindow", "CliffCoast", "Portrait", "DesertRoad", "NightDiner"]
        .compactMap { bundledProofPhotograph($0, subdirectory: "Resources/AppearanceSamples") }

    var body: some View {
        VStack(spacing: 0) {
            LibraryArtwork(layout: .filmstrips, covers: Self.samples, frames: Self.samples.count, slots: 5,
                           hovered: .constant(nil), peek: { _ in })
                .frame(height: 106)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
                .padding(.bottom, 26)
            Text("Start your first roll")
                .font(DisplayFace.font(size: 32, face: "SemiBold"))
                .foregroundStyle(Graphite.text)
                .accessibilityAddTraits(.isHeader)
            Text("A roll is a folder of Sony RAW files (.ARW).")
                .font(Graphite.Typeface.row)
                .foregroundStyle(Graphite.secondaryText)
                .padding(.top, 6)
            VStack(spacing: 2) {
                ImportSourceRow(symbol: "sdcard", title: "Import roll…",
                                detail: "Copy photos from a card or folder into a new roll.", trailing: .key("⌘I")) {
                    model.showImportSource()
                }
                .disabled(!model.canShowImportSource)
                .help(model.importSourceHelp)
                ImportSourceRow(symbol: "folder", title: "Add existing folder…",
                                detail: "Work with photos where they are, without copying.", trailing: .key("⌘O")) {
                    model.chooseExistingFolder()
                }
                .help("Open a folder of ARW files in place. Command-O.")
            }
            .frame(maxWidth: 440)
            .padding(.top, 24)
            Label("You can also drop a folder or card anywhere in this window.", systemImage: "arrow.down.to.line")
                .font(Graphite.Typeface.small)
                .foregroundStyle(Graphite.tertiaryText)
                .padding(.top, 12)
        }
        .frame(maxWidth: 608)
    }
}

/// A folder or a card held over the window.
private struct DropCard: View {
    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: "folder.badge.plus")
                .font(.system(size: 40, weight: .ultraLight))
                .accessibilityHidden(true)
            Text("Release to open")
                .font(Graphite.Typeface.panelTitle)
            Text("The folder opens as a roll and joins your rolls")
                .font(Graphite.Typeface.body)
                .foregroundStyle(Graphite.secondaryText)
        }
        .foregroundStyle(Graphite.text)
        .padding(.horizontal, 40)
        .padding(.vertical, 28)
        .graphiteCard(cornerRadius: Graphite.Metric.panelRadius)
        .accessibilityElement(children: .combine)
    }
}

/// The notice at the page's foot: a roll being read, an import's copy, or what the last import came to.
private struct RollsFootNotice: View {
    @Environment(RollModel.self) private var model

    var body: some View {
        Group {
            if case .copying(_, let folder, let done, let total) = model.importSession {
                HStack(spacing: Graphite.Metric.m) {
                    ProgressView(value: total > 0 ? Double(done) / Double(total) : 0)
                        .progressViewStyle(.circular)
                        .controlSize(.small)
                        .accessibilityHidden(true)
                    Text("\(Text(verbatim: ImportTopBar.copyingText(done, of: total)).fontWeight(.semibold))\(Text(verbatim: " to \(DevelopStatusText.abbreviated(folder))").foregroundStyle(Graphite.secondaryText))")
                        .font(Graphite.Typeface.label.monospacedDigit())
                        .lineLimit(1)
                        .truncationMode(.middle)
                    let keepPlace = model.importPendingRolls.count > 1 ? folder.deletingLastPathComponent() : folder
                    Button("Cancel") { model.cancelCopy() }
                        .buttonStyle(.graphite(.secondary, size: .small))
                        .help("Stop copying and go back to the review. The frames copied stay in \(DevelopStatusText.abbreviated(keepPlace)).")
                }
                .footNotice()
            } else if let notice = model.importNotice {
                HStack(spacing: Graphite.Metric.m) {
                    Image(systemName: "checkmark.circle")
                        .font(.system(size: 16, weight: .light))
                        .accessibilityHidden(true)
                    Text(verbatim: notice.text)
                        .font(Graphite.Typeface.label.monospacedDigit())
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if notice.ejectable != nil {
                        Button { model.ejectImportSource() } label: {
                            Label("Eject \u{201C}\(notice.ejectName ?? notice.source)\u{201D}", systemImage: "eject")
                        }
                        .buttonStyle(.graphite(.secondary, size: .small))
                        .help("Eject \(notice.ejectName ?? notice.source). Nothing on it is changed.")
                    }
                    if notice.roll != nil, notice.rollCount == 1 || model.importNoticeIsOpenRoll {
                        Button(model.importNoticeIsOpenRoll ? "Reload roll" : "Open roll") { model.openImportedRoll() }
                            .buttonStyle(.graphite(.primary, size: .small))
                            .disabled(model.importNoticeIsOpenRoll && model.isDeveloping)
                            .help(model.importNoticeIsOpenRoll ? (model.isDeveloping ? "Read the roll again when the develop is done"
                                                                                     : "Read the roll again with the frames just imported")
                                                               : "Open the roll")
                    }
                    CloseButton(help: "Hide this notice") { model.importNotice = nil }
                }
                .footNotice()
            } else if model.openRollHero == .reading {
                HStack(spacing: Graphite.Metric.m) {
                    ProgressView().controlSize(.small).accessibilityHidden(true)
                    Text("Reading the roll…")
                        .font(Graphite.Typeface.label)
                }
                .footNotice()
            } else if !model.onboarding.isPresented, !model.maskModels.isShown, !model.maskModels.isNoticeDismissed,
                      model.maskModels.phase != .idle {
                modelPackNotice(model.maskModels, words: .maskModels, section: .maskModels)
            } else if !model.onboarding.isPresented, !model.removeModel.isShown, !model.removeModel.isNoticeDismissed {
                modelPackNotice(model.removeModel, words: .removeModel, section: .removeModel)
            }
        }
        .transition(.move(edge: .bottom).combined(with: .opacity))
    }

    /// A pack's download as the page's foot says it while its screen is closed: how far it is, that it is installed, or that it
    /// failed. The mask models' comes first; Remove's model's shows when theirs has nothing to say.
    @ViewBuilder private func modelPackNotice<Pack: ModelPack>(_ download: ModelPackDownload<Pack>, words: ModelPackNoticeWords,
                                                              section: SettingsSection) -> some View {
        switch download.phase {
        case .running(let step):
            HStack(spacing: Graphite.Metric.m) {
                switch step {
                case .downloading(let fraction):
                    ProgressView(value: fraction)
                        .progressViewStyle(.circular)
                        .controlSize(.small)
                        .accessibilityHidden(true)
                case .checking, .unpacking, .done:
                    ProgressView()
                        .controlSize(.small)
                        .accessibilityHidden(true)
                }
                Text(verbatim: words.line(step, sizeWords: download.sizeWords))
                    .font(Graphite.Typeface.label.monospacedDigit())
                    .lineLimit(1)
                Button("Settings") { model.showSettings(section: section) }
                    .buttonStyle(.graphite(.secondary, size: .small))
                    .help(words.progressHelp)
                CloseButton(help: "Hide this notice. The download continues in Settings.") {
                    download.isNoticeDismissed = true
                }
            }
            .footNotice()
        case .done:
            HStack(spacing: Graphite.Metric.m) {
                Image(systemName: "checkmark.circle")
                    .font(.system(size: 16, weight: .light))
                    .accessibilityHidden(true)
                Text(verbatim: words.installed)
                    .font(Graphite.Typeface.label)
                    .lineLimit(1)
                Button("Settings") { model.showSettings(section: section) }
                    .buttonStyle(.graphite(.secondary, size: .small))
                CloseButton(help: "Hide this notice") {
                    download.isNoticeDismissed = true
                }
            }
            .footNotice()
        case .failed:
            HStack(spacing: Graphite.Metric.m) {
                Image(systemName: "exclamationmark.triangle")
                    .font(.system(size: 16, weight: .light))
                    .accessibilityHidden(true)
                Text(verbatim: words.failed)
                    .font(Graphite.Typeface.label)
                    .lineLimit(1)
                Button("Try Again") { download.start() }
                    .buttonStyle(.graphite(.secondary, size: .small))
                Button("Settings") { model.showSettings(section: section) }
                    .buttonStyle(.graphite(.secondary, size: .small))
                CloseButton(help: "Hide this notice") {
                    download.isNoticeDismissed = true
                }
            }
            .footNotice()
        case .idle:
            EmptyView()
        }
    }
}

/// What the Rolls page's foot says of a pack's download while its screen is closed.
struct ModelPackNoticeWords {
    /// The pack by name, as "Downloading … (1.46 GB)" takes it.
    var name: String
    var installed: String
    var failed: String
    var progressHelp: String

    func line(_ step: MaskModelPack.Step, sizeWords: String) -> String {
        switch step {
        case .downloading(let fraction):
            let pct = fraction.formatted(.percent.precision(.fractionLength(0)))
            return "Downloading \(name) (\(sizeWords)) · \(pct)"
        case .checking:
            return "Checking \(name)…"
        case .unpacking, .done:
            return "Installing \(name)…"
        }
    }

    static let maskModels = ModelPackNoticeWords(name: "mask models", installed: "Mask models installed · Sky, Subject and Background are ready",
                                                 failed: "Mask models download failed", progressHelp: "View mask model download progress in Settings")
    static let removeModel = ModelPackNoticeWords(name: "Remove’s model", installed: "Remove’s model installed · Remove is ready",
                                                  failed: "The download of Remove’s model failed",
                                                  progressHelp: "View the download of Remove’s model in Settings")
}

private extension View {
    func footNotice() -> some View {
        foregroundStyle(Graphite.text)
            .padding(.leading, 16)
            .padding(.trailing, 10)
            .frame(minHeight: 44)
            .graphiteFloating(cornerRadius: 14)
            .accessibilityElement(children: .contain)
    }
}
