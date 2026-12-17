import ArgentRoll
import SwiftUI
import UniformTypeIdentifiers

struct ContentView: View {
    @Environment(RollModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.undoManager) private var undoManager
    @State private var row = CGRect.zero
    @State private var browser = RollsBrowser()

    var body: some View {
        @Bindable var model = model
        let stockBuilder = model.stockBuilderSession
        let navigation = rollsNavigation
        let rollsBlocked = navigation != nil && (model.isSheetShown || model.isImportSourceShown
            || browser.presentation != nil || model.renamingRoll != nil)
        VStack(spacing: 0) {
            TitleStrip(stockBuilder: stockBuilder, browser: browser, rollsNavigation: navigation)
                .disabled(rollsBlocked)
                // First for clicks: a scroll view beside it, the inspector's, runs up under the window's
                // title bar, its clip hiding that part but not stopping it from taking them.
                .zIndex(1)
            HStack(spacing: 0) {
                if navigation != .top {
                    AppRail()
                        .disabled(rollsBlocked)
                        .zIndex(1)
                }
                workspace
                    .padding(.leading, navigation == .top ? Graphite.Metric.workspaceInset : 0)
                    .padding(.bottom, Graphite.Metric.workspaceInset)
                    .padding(.trailing, stockBuilder != nil || showsInspector || showsDevelopPanel || showsImportPanel ? 0 : Graphite.Metric.workspaceInset)
                if let stockBuilder {
                    StockBuilderPanel(session: stockBuilder)
                        .id(stockBuilder.id)
                        .padding(.horizontal, Graphite.Metric.inspectorGutter)
                        .padding(.bottom, Graphite.Metric.workspaceInset)
                        .frame(width: Graphite.Metric.inspectorWidth)
                        .frame(maxHeight: .infinity)
                        .transition(.move(edge: .trailing).combined(with: .opacity))
                } else if showsInspector, let frame = model.adjustInspectorFrame {
                    ManualAdjustmentsView(frame: frame)
                        .id(frame.url)
                        .padding(.horizontal, Graphite.Metric.inspectorGutter)
                        .padding(.bottom, Graphite.Metric.workspaceInset)
                        .frame(width: Graphite.Metric.adjustInspectorWidth)
                        .frame(maxHeight: .infinity)
                        .transition(.move(edge: .trailing).combined(with: .opacity))
                } else if showsDevelopPanel {
                    DevelopPanel()
                        .padding(.horizontal, Graphite.Metric.inspectorGutter)
                        .padding(.bottom, Graphite.Metric.workspaceInset)
                        .frame(width: Graphite.Metric.inspectorWidth)
                        .frame(maxHeight: .infinity)
                        .transition(.move(edge: .trailing).combined(with: .opacity))
                } else if showsImportPanel, case .reviewing(let review) = model.importSession {
                    ImportPanel(review: review)
                        .padding(.horizontal, Graphite.Metric.inspectorGutter)
                        .padding(.bottom, Graphite.Metric.workspaceInset)
                        .frame(width: Graphite.Metric.inspectorWidth)
                        .frame(maxHeight: .infinity)
                        .transition(.move(edge: .trailing).combined(with: .opacity))
                }
            }
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { row = $0 }
        }
        .animation(reduceMotion ? nil : Graphite.Motion.surface, value: showsInspector)
        .animation(reduceMotion ? nil : Graphite.Motion.surface, value: showsDevelopPanel)
        .animation(reduceMotion ? nil : Graphite.Motion.surface, value: showsImportPanel)
        .animation(reduceMotion ? nil : Graphite.Motion.surface, value: stockBuilder?.id)
        .background {
            WindowShellBackground(space: model.output.space)
        }
        .ignoresSafeArea()
        .foregroundStyle(Graphite.text)
        .preferredColorScheme(AppearanceSettings.shared.colorScheme)
        .containerBackground(.clear, for: .window)
        .navigationTitle("Argent")
        .overlay { AgentQuestionLayer() }
        .onAppear { model.manualUndoManager = undoManager }
        .onChange(of: undoManager) { _, manager in model.manualUndoManager = manager }
        .dropDestination(for: URL.self) { urls, _ in
            model.open(urls)
        } isTargeted: { model.isDropTargeted = $0 }
        .fileImporter(isPresented: $model.isImporting, allowedContentTypes: [.folder]) { result in
            model.importDirectory = nil
            switch result {
            case .success(let folder):
                Task { await model.open(folder) }
            case .failure(let error):
                let failure = error as NSError
                if failure.domain != NSCocoaErrorDomain || failure.code != CocoaError.userCancelled.rawValue {
                    model.message = "Could not open the selected folder: \(error.localizedDescription)"
                }
            }
        }
        .fileDialogDefaultDirectory(model.importDirectory)
        .sheet(item: presetSheet) { presentation in
            switch presentation {
            case .save(let frame):
                SavePresetSheet(model: model, frame: frame, store: model.presetStore)
            case .library(let frames, let selection, let managing):
                PresetLibrarySheet(model: model, frames: frames, store: model.presetStore, selection: selection, managing: managing)
            case .builder:
                EmptyView()
            }
        }
        .sheet(item: $model.stockImportSource, onDismiss: model.showPresetsAfterStockImport) { source in
            if let store = model.userStockStore {
                ImportStockSheet(model: model, source: source, store: store, frame: model.shownFrame ?? model.selectedFrame)
            }
        }
    }

    private var presetSheet: Binding<PresetPresentation?> {
        Binding(get: {
            if case .builder = model.presetPresentation { return nil }
            return model.presetPresentation
        }, set: { presentation in
            if presentation == nil, case .builder = model.presetPresentation { return }
            model.presetPresentation = presentation
        })
    }

    private var showsDevelopPanel: Bool {
        !model.onboarding.isPresented && model.workspacePage == .develop && model.roll != nil
    }

    private var showsImportPanel: Bool {
        guard !model.onboarding.isPresented, model.workspacePage == .importReview, case .reviewing = model.importSession else { return false }
        return true
    }

    private var showsInspector: Bool {
        !model.onboarding.isPresented && model.adjustInspectorFrame != nil
    }

    private var sheetRoom: CGRect {
        CGRect(x: row.minX + Graphite.Metric.railWidth, y: row.minY,
               width: max(0, row.width - Graphite.Metric.railWidth - Graphite.Metric.workspaceInset),
               height: max(0, row.height - Graphite.Metric.workspaceInset))
    }

    private var rollsNavigation: RollsNavigation? {
        guard model.workspacePage == .rolls, !model.onboarding.isPresented, model.stockBuilderSession == nil else { return nil }
        return AppearanceSettings.shared.rollsUseSideRail ? .side : .top
    }

    private var workspace: some View {
        let shape = RoundedRectangle(cornerRadius: Graphite.Metric.workspaceRadius, style: .continuous)
        let stockBuilder = model.stockBuilderSession
        return ZStack {
            Graphite.workspace
            Group {
                switch model.workspacePage {
                case .settings:
                    SettingsPage()
                case .rolls:
                    RollsPage(browser: browser)
                case .importReview:
                    ImportReviewPage()
                case .roll:
                    if let roll = model.roll {
                        RollWorkspace(roll: roll, sheetRoom: sheetRoom)
                    }
                case .develop:
                    if let roll = model.roll {
                        DevelopPage(roll: roll)
                    }
                }
                if model.workspacePage == .roll {
                    QuickDevelopLayer()
                    MergeDialogLayer()
                }
            }
            .allowsHitTesting(stockBuilder == nil)
            .accessibilityHidden(stockBuilder != nil)
            if let stockBuilder {
                StockBuilderStage(session: stockBuilder)
                    .id(stockBuilder.id)
                    .transition(.opacity)
            }
            if model.maskModels.isShown {
                Color.black.opacity(0.3)
                    .contentShape(Rectangle())
                    .onTapGesture { model.maskModels.close() }
                    .transition(.opacity)
                    .accessibilityHidden(true)
                MaskModelsSheet()
                    .transition(.opacity.combined(with: .scale(scale: 0.98)))
            }
            if model.removeModel.isShown {
                Color.black.opacity(0.3)
                    .contentShape(Rectangle())
                    .onTapGesture { model.removeModel.close() }
                    .transition(.opacity)
                    .accessibilityHidden(true)
                RemoveModelSheet()
                    .transition(.opacity.combined(with: .scale(scale: 0.98)))
            }
            if model.onboarding.isPresented {
                OnboardingView()
                    .transition(.opacity.combined(with: .scale(scale: 0.99)))
            }
        }
        .animation(reduceMotion ? nil : Graphite.Motion.panel, value: model.maskModels.isShown)
        .animation(reduceMotion ? nil : Graphite.Motion.panel, value: model.removeModel.isShown)
        .animation(reduceMotion ? nil : Graphite.Motion.panel, value: model.onboarding.isPresented)
        .animation(reduceMotion ? nil : Graphite.Motion.panel, value: stockBuilder?.id)
        .clipShape(shape)
        // Clicks too: a clip hides what runs past the workspace (a zoomed photograph, the frame view's
        // drag and taps) but would still let it take clicks over the title strip and the rail.
        .contentShape(shape)
        .background {
            WorkspaceShadow(isDark: Graphite.isDark, fill: Graphite.workspace)
        }
        .overlay {
            if model.isDropTargeted {
                shape
                    .strokeBorder(Graphite.selection.opacity(0.7), lineWidth: 2)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            } else if contrast == .increased {
                shape
                    .strokeBorder(Graphite.strongBorder, lineWidth: 1)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .animation(reduceMotion ? nil : Graphite.Motion.panel, value: model.workspacePage)
    }
}

private struct RollWorkspace: View {
    let roll: Roll
    let sheetRoom: CGRect
    @Environment(RollModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var noticesHeight: CGFloat = 0
    @State private var origin: CGPoint?
    @State private var workspaceSize: CGSize = .zero
    private static let sheetTop = ContactSheet.Spacing.pageTop

    var body: some View {
        ZStack(alignment: .top) {
            // In a stack of their own, so that the sheet's going and the frame's coming are inside what the spring moves:
            // put on the choice between them, it would move neither.
            ZStack { pictures }
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { rect in
                    origin = rect.origin
                    workspaceSize = rect.size
                }
                .animation(reduceMotion ? nil : Graphite.Motion.hero, value: model.isFrameOpen)
            NoticeStack(height: $noticesHeight)
                .padding(.top, model.isFrameOpen ? Graphite.Metric.edge : Self.sheetTop)
            VStack(spacing: 0) {
                Spacer(minLength: 0)
                WorkspaceDock()
            }
        }
        .animation(reduceMotion ? nil : (model.offeredCard != nil ? Graphite.Motion.arrive : Motion.stateChange), value: model.offeredCard)
        .animation(reduceMotion ? nil : (model.message != nil ? Graphite.Motion.arrive : Motion.stateChange), value: model.message)
        .animation(reduceMotion ? nil : Motion.stateChange, value: noticesHeight)
    }

    private var noticesRoom: CGFloat { noticesHeight > 0.5 ? noticesHeight + Graphite.Metric.s : 0 }

    private var hero: FrameHero {
        guard let selection = model.selection, let frame = model.selectedFrame else { return FrameHero(isPortrait: false) }
        let shown = model.shownFrames
        return FrameHero(
            from: FrameHero.Well(inWindow: model.sheetGrid?.wellInWindow(of: selection)),
            to: FrameHero.Well(index: shown.firstIndex { $0.id == selection }, count: shown.count,
                               cell: Metrics.thumbnailWidths[model.sizeStep],
                               sheetTop: Self.sheetTop + SheetFilterBar.height + noticesRoom - ContactSheet.Spacing.topOverlap,
                               sheetBottom: Graphite.Metric.dockTop, room: sheetRoom),
            isPortrait: frame.info.isPortrait,
            aspectRatio: FrameAspect.ratio(for: frame, geometry: model.geometrySettings(for: frame), showingUncropped: model.isCropTabShown))
    }

    @ViewBuilder private var pictures: some View {
        if model.isFrameOpen, let frame = model.selectedFrame {
            Color.clear
                .overlay(alignment: .topLeading) {
                    frameSurroundLayer
                        .padding(.trailing, -Graphite.Metric.adjustInspectorWidth)
                        .allowsHitTesting(false)
                }
                .transition(.opacity)
                .zIndex(1)
            FrameView(roll: roll, frame: frame, origin: origin)
                .padding(.bottom, Graphite.Metric.dockBand)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .transition(hero)
                .zIndex(2)
        } else {
            VStack(spacing: 0) {
                Color.clear.frame(height: Self.sheetTop)
                SheetFilterBar()
                    .zIndex(1)
                Color.clear.frame(height: noticesRoom)
                ContactSheet(roll: roll, isRollSheet: true)
                    .padding(.top, -ContactSheet.Spacing.topOverlap)
            }
            .padding(.bottom, Graphite.Metric.dockTop)
            .background(model.graySurround ? Palette.gray18 : Color.clear)
            .transition(.opacity)
        }
    }

    @ViewBuilder private var frameSurroundLayer: some View {
        let appearance = AppearanceSettings.shared
        if model.graySurround {
            Palette.gray18
        } else if appearance.showsAmbientSurround, contrast != .increased {
            FrameSurroundView(
                controller: model.frameSurround,
                workspaceSize: workspaceSize,
                palette: appearance.palette,
                outputSpace: model.output.space,
                intensity: appearance.ambientSurroundIntensity,
                reduceMotion: reduceMotion,
                fallbackImage: model.framePictureShown
            )
            .accessibilityHidden(true)
        } else {
            Graphite.photoSurround
        }
    }
}

struct FrameHero: Transition {
    struct Well: Equatable, Sendable {
        var inWindow: CGRect?
        var index: Int?
        var count = 0
        var cell: CGFloat = Metrics.thumbnailWidths[0]
        var sheetTop: CGFloat = 0
        var sheetBottom: CGFloat = 0
        var room = CGRect.zero

        var rect: CGRect? {
            if let inWindow { return inWindow }
            guard let index, count > 0, room.width > 0 else { return nil }
            let geometry = SheetGeometry(width: room.width, targetCell: cell)
            let viewport = max(0, room.height - sheetTop - sheetBottom)
            return geometry.wellRevealed(ofItem: index, count: count, viewport: viewport)
                .offsetBy(dx: room.minX, dy: room.minY + sheetTop)
        }
    }

    var from = Well()
    var to = Well()
    let isPortrait: Bool
    var aspectRatio: CGFloat? = nil

    func body(content: Content, phase: TransitionPhase) -> some View {
        let well = phase == .willAppear ? from : to, isOpen = phase.isIdentity
        let aspect = aspectRatio ?? (isPortrait ? 2.0 / 3.0 : 3.0 / 2.0)
        content
            .visualEffect { view, proxy in
                let size = proxy.size, origin = proxy.frame(in: .global).origin
                let move = isOpen ? nil : well.rect.map {
                    Self.move(to: $0.offsetBy(dx: -origin.x, dy: -origin.y), in: size, aspectRatio: aspect)
                }
                return view
                    .scaleEffect(move?.scale ?? 1, anchor: .topLeading)
                    .offset(move?.offset ?? .zero)
                    .opacity(isOpen || move != nil ? 1 : 0)
            }
            .allowsHitTesting(phase != .didDisappear)
            .modifier(LeftByItsCell(isLeaving: phase == .didDisappear))
    }

    private struct LeftByItsCell: ViewModifier {
        @Environment(RollModel.self) private var model
        let isLeaving: Bool

        func body(content: Content) -> some View {
            content.opacity(isLeaving && model.isSheetScrolledSinceClose ? 0 : 1)
        }
    }

    nonisolated static func move(to well: CGRect, in size: CGSize, isPortrait: Bool) -> (scale: CGFloat, offset: CGSize) {
        move(to: well, in: size, aspectRatio: isPortrait ? 2.0 / 3.0 : 3.0 / 2.0)
    }

    nonisolated static func move(to well: CGRect, in size: CGSize, aspectRatio: CGFloat) -> (scale: CGFloat, offset: CGSize) {
        let area = CGSize(width: size.width, height: max(0, size.height - Graphite.Metric.dockBand))
        let long = FrameAspect.fittedLongSide(in: area, aspectRatio: aspectRatio)
        let picture = aspectRatio >= 1 ? CGSize(width: long, height: long / aspectRatio) : CGSize(width: long * aspectRatio, height: long)
        guard picture.width > 0, well.width > 0, well.height > 0 else { return (1, .zero) }
        let from = CGPoint(x: (area.width - picture.width) / 2, y: (area.height - picture.height) / 2)
        let thumbnail = aspectRatio < well.width / well.height ? CGSize(width: well.height * aspectRatio, height: well.height)
            : CGSize(width: well.width, height: well.width / aspectRatio)
        let to = CGPoint(x: well.midX - thumbnail.width / 2, y: well.midY - thumbnail.height / 2)
        let scale = thumbnail.width / picture.width
        return (scale, CGSize(width: to.x - scale * from.x, height: to.y - scale * from.y))
    }
}
