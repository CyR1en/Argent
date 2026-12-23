import AppKit
import ArgentRoll
import SwiftUI

struct ArgentApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @State private var model: RollModel

    init() {
        let preparation = RAW9Startup.begin()
        _model = State(initialValue: RollModel())
        preparation?.cancel()
        #if DEBUG
        Automation.noteAppMade()
        #endif
        // Run from `swift run` without a bundle, the binary would start as a background tool.
        NSApplication.shared.setActivationPolicy(.regular)
        DisplayFace.register()
        AppearanceSettings.shared.followSystemAppearance()
    }

    var body: some Scene {
        scenes(menus: model.menus)
    }

    @SceneBuilder private func scenes(menus: MenuState) -> some Scene {
        Window("Argent", id: "main") {
            ContentView()
                .environment(model)
                .environment(delegate.agents.state)
                .frame(minWidth: 800, minHeight: 560)
                .onAppear { delegate.attach(model) }
        }
        .defaultSize(width: 1280, height: 860)
        .windowStyle(.hiddenTitleBar)
        .commands {
            ArgentCommands(model: model, state: menus)
            AgentMenuCommands(model: model, state: delegate.agents.state)
        }
    }
}

/// Launch Services passes them with a sandbox extension, as a drop on the window does.
final class AppDelegate: NSObject, NSApplicationDelegate {
    @MainActor private(set) lazy var agents = AgentService()
    private var model: RollModel?
    private var pending: [URL] = []

    @MainActor func attach(_ model: RollModel) {
        guard self.model == nil else { return }
        self.model = model
        model.watchCards()
        agents.start(for: model)
        model.updates.start(for: model)
        model.readiness.start(for: model)
        Task {
            await model.bookmarks.sweepExpiredCovers(in: model.coverStore)
            await model.sweepMaskModelStaging()
            await model.sweepRemoveModelStaging()
            await model.sweepMaskSeeds()
            await model.sweepPatches()
        }
        #if DEBUG
        Automation.start(model: model, agents: agents)
        #endif
        let hadPending = !pending.isEmpty
        if hadPending {
            model.open(pending)
            pending = []
        }
        model.onboarding.presentOnLaunchIfNeeded(hasPendingURLs: hadPending)
    }

    @MainActor func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let model else { return .terminateNow }
        model.isQuitting = true
        Task {
            await model.finishWritesForQuit()
            let quits = await model.saveAdjustmentsForQuit()
            if quits {
                await agents.stop()
                await model.maskModels.cancelForQuit()
                await model.maskModelRemovalTask?.value
                await model.removeModel.cancelForQuit()
                await model.removeModelRemovalTask?.value
                model.readiness.letGo()
                await model.removalRuns.steps?.developWillStart()
            }
            sender.reply(toApplicationShouldTerminate: quits)
        }
        return .terminateLater
    }

    @MainActor func application(_ application: NSApplication, open urls: [URL]) {
        #if DEBUG
        Automation.noteOpen()
        #endif
        if let model { model.open(urls) } else { pending += urls }
    }
}

/// What the menus show that changes while the app runs. SwiftUI does not rebuild the menu
/// bar when an observed model changes under it (seen on macOS 27: the Frame menu kept its
/// closed-frame items after the frame view opened), so the App's body reads this from the
/// model and hands it to the commands, and the menus follow.
struct MenuState: Equatable {
    var hasRoll = false
    var openFrame: Frame?
    var rollUsesOnlyMonochrome = false
    var frameUsesMonochrome = false
    var frameIsOverridden = false
    var canResetManual = false
    var canSetDistortion = false
    var isDistortionOn = false
    var canResetLens = false
    var canResetGeometry = false
    var canResetToOriginal = false
    var canOpenFrame = false
    var canFlag = false
    var isFlagged = false
    var canShow = false
    var flagFilter = FlagFilter.all
    var stockIndex = 0
    var canGrow = false
    var canShrink = false
    var canDevelop = false
    var isDeveloping = false
    var canRebalance = false
    var canReveal = false
    var isStockPanelShown = false
    var isSplitComparing = false
    var page = WorkspacePage.roll
    var showsFrames: Bool { page == .roll || page == .develop }
    var recents: [RecentItem] = []
    var card: String?
    var canImportCard = false
    var canImportRoll = true
    var canMask = false
    var armedMaskTool: MaskEditor.Tool?
    var hasSelectedMask = false
    var hasMasks = false
    var isMasksTabShown = false
    var selectedComponent: Int?
    var selectedSmartActions: [SmartRowStatus.Action] = []
    var showsRemoveTab = false
    var isRemoveTabShown = false
    var isCropTabShown = false
    var canRemoveObject = false
    var canCancelRemoval = false
    var canCopyAdjustments = false
    var canPasteAdjustments = false
    var canMatchSceneColor = false
    var canClearSceneColorMatch = false
    var pasteOnlyParts: AdjustmentParts = []
    var canPasteToShown = false
    var pasteToShownTitle = "Paste to All Frames"
    var canDevelopFrame = false
    var canShowRAW = false
    var canShowDevelopedFile = false
    var isSeveralSelected = false
    var canChangeFrames = false
    var moveTargets: [MoveTarget] = []
    var isAskingToDevelop = false
    var isShowingMaskModels = false
    var isShowingOnboarding = false
    /// A file panel has the keyboard. It navigates with keys the menus use too: Go to Folder is Shift-Command-G, as Gray Surround
    /// is, and the menu bar answers a key before the panel does.
    var isFilePanelKey = false
    var isShowingStockImport = false
    var isShowingStockBuilder = false
    var isShowingPresetSheet = false
    var canShowPresetLibrary = false
    var canImportStock = false
    var canEditStock = false
    var canExportStock = false
    var isInterrupted: Bool { isShowingOnboarding || isFilePanelKey }
    var isSheetShown: Bool {
        isAskingToDevelop || isShowingMaskModels || isInterrupted || isShowingStockImport || isShowingStockBuilder || isShowingPresetSheet
    }
    var canCheckForUpdates = false
    var merge = MergeFacts()
    var rollsLayout = RollsLayout.filmstrips
    var showsFilmEdges = true
    var showsRollSources = true
    var actsOnRoll: Bool { page == .roll && !isSheetShown }
    var canSetRollLabBalance: Bool { actsOnRoll && !rollUsesOnlyMonochrome }
    var canSetFrameLabBalance: Bool { actsOnRoll && openFrame != nil && !frameUsesMonochrome }
    var actsOnFrames: Bool { showsFrames && !isSheetShown }

    struct RecentItem: Equatable {
        var path: String
        var name: String
    }
}

extension FlagFilter {
    var key: KeyEquivalent {
        switch self {
        case .all: "0"
        case .flagged: "1"
        case .unflagged: "2"
        }
    }
}

struct ArgentCommands: Commands {
    let model: RollModel
    let state: MenuState
    @Environment(\.openWindow) private var openWindow

    private func onRoll(_ action: () -> Void) {
        model.showWorkspacePage(.roll)
        action()
    }

    @ViewBuilder private func ratedAtItems(frame: Bool) -> some View {
        let box = (frame ? model.shownStock : model.currentStock)?.boxSpeed ?? 0
        ForEach(RollControls.RatedAt.allCases, id: \.self) { position in
            Text(verbatim: RollControlsView.ratedAtItem(position, boxSpeed: box)).tag(position)
        }
    }

    @ViewBuilder private func labBalanceItems(frame: Bool) -> some View {
        ForEach(RollControls.LabBalance.allCases, id: \.self) { balance in
            Text(balance.title).tag(balance)
        }
    }

    var body: some Commands {
        CommandGroup(replacing: .appInfo) {
            Button("About Argent") {
                openWindow(id: "main")
                model.showSettings(pane: .about)
            }
            .disabled(state.isSheetShown)
            Divider()
            Button("Check for Updates…") { model.updates.checkForUpdates() }
                .disabled(!state.canCheckForUpdates)
        }
        CommandGroup(replacing: .appSettings) {
            Button("Settings…") {
                openWindow(id: "main")
                if model.onboarding.isPresented { model.onboarding.complete() }
                model.showWorkspacePage(.settings)
            }
            .keyboardShortcut(",")
            .disabled(state.isFilePanelKey)
        }
        CommandGroup(replacing: .help) {
            Button("Welcome to Argent…") {
                openWindow(id: "main")
                model.showOnboarding()
            }
            Divider()
            Button("Rolls Keyboard Shortcuts…") {
                openWindow(id: "main")
                model.showRollsShortcuts()
            }
            .disabled(state.isSheetShown || state.page == .importReview)
        }
        CommandGroup(replacing: .newItem) {
            Button("Import Roll…") { model.showImportSource() }
                .keyboardShortcut("i")
                .disabled(!state.canImportRoll || state.isInterrupted)
            Button("Add Existing Folder…") { model.chooseExistingFolder() }
                .keyboardShortcut("o")
                .disabled(state.isInterrupted)
            Menu("Open Recent") {
                ForEach(state.recents, id: \.path) { recent in
                    Button(recent.name) { model.openRecent(path: recent.path) }
                        .help(recent.path)
                }
                Divider()
                Button("Clear Menu") { model.clearRecents() }
                    .disabled(state.recents.isEmpty)
            }
            .disabled(state.isInterrupted)
            // One item whose title names the card: the menu bar does not follow items that
            // come and go.
            Button(state.card.map { "Open Card \u{201C}\($0)\u{201D}" } ?? "Open Card") {
                if let card = model.latestCard { model.openCard(card) }
            }
            .keyboardShortcut("o", modifiers: [.command, .shift])
            .disabled(state.card == nil || state.isInterrupted)
            Button(state.card.map { "Import Card \u{201C}\($0)\u{201D}" } ?? "Import Card") {
                if let card = model.latestCard { model.startImport(card) }
            }
            .keyboardShortcut("i", modifiers: [.command, .shift])
            .disabled(!state.canImportCard || state.isInterrupted)
        }
        CommandGroup(after: .pasteboard) {
            Divider()
            Button("Copy Adjustments") { model.selectedFrame.map(model.copyAdjustments) }
                .keyboardShortcut(ClipboardKeys.copy.shortcut)
                .disabled(!state.canCopyAdjustments || !state.actsOnRoll)
            Button(state.isSeveralSelected ? "Paste Adjustments to Selected Frames" : "Paste Adjustments") {
                model.pasteAdjustments(to: model.selectedFrames)
            }
                .keyboardShortcut(ClipboardKeys.paste.shortcut)
                .disabled(!state.canPasteAdjustments || !state.actsOnRoll)
            Submenu("Paste Only", isEnabled: state.canPasteAdjustments && state.actsOnRoll) {
                ForEach(AdjustmentParts.each, id: \.self) { part in
                    Button(part.title) { model.pasteAdjustments(to: model.selectedFrames, parts: part) }
                        .disabled(!state.pasteOnlyParts.contains(part) || !state.actsOnRoll)
                }
            }
            Button(state.pasteToShownTitle) { model.pasteAdjustmentsToShownFrames() }
                .keyboardShortcut(ClipboardKeys.pasteToShown.shortcut)
                .disabled(!state.canPasteToShown || !state.actsOnRoll)
        }
        CommandMenu("Stock") {
            Button("Manage Custom Stocks & Presets…") {
                openWindow(id: "main")
                model.showPresetLibrary(for: model.presetTargetFrames, managing: true)
            }
            .disabled(!state.canShowPresetLibrary)
            Button("New Custom Stock…") {
                openWindow(id: "main")
                model.showStockBuilder()
            }
            .disabled(!state.canImportStock)
            Button("Edit Current Custom Stock…") {
                if let stock = model.shownStock { model.editCustomStock(stock) }
            }
            .disabled(!state.canEditStock)
            Button("Import LUT or Stock…") {
                openWindow(id: "main")
                model.chooseStockImport()
            }
            .disabled(!state.canImportStock)
            Button("Import Preset…") {
                openWindow(id: "main")
                model.choosePresetImport()
            }
            .disabled(!state.canShowPresetLibrary)
            Button("Export Current Custom Stock…") { model.chooseStockExport() }
                .disabled(!state.canExportStock)
            Divider()
            Toggle("Stock Panel", isOn: Binding(get: { model.isStockPanelShown && model.workspacePage == .roll },
                                                set: { if $0 != (model.isStockPanelShown && model.workspacePage == .roll) { model.toggleStockPanel() } }))
                .keyboardShortcut("k", modifiers: [.command, .shift])
                .disabled(!state.hasRoll || model.stockNames.isEmpty || state.isSheetShown)
            Divider()
            ForEach(model.installedStocks, id: \.id) { stock in
                let digit = model.installedStockIndex(for: stock.id).flatMap { model.stockDigit(for: $0) }
                Toggle(stock.displayName, isOn: Binding(get: { model.shownStock?.id == stock.id }, set: { isOn in
                    guard !model.isSheetShown else { return }
                    if model.maskEditor.tool == .brush {
                        if let digit { model.digitPressed(digit) }
                    } else if isOn, let index = model.installedStockIndex(for: stock.id) {
                        model.selectStock(index)
                    }
                }))
                    .keyboardShortcut(digit.flatMap { StockChooserButton.key(for: $0 - 1) })
                    .disabled(!state.actsOnRoll || state.armedMaskTool == .brush)
                    .help(stock.afterLine ?? "")
            }
        }
        CommandMenu("Roll") {
            Picker("Rated At", selection: Binding(get: { model.controls.ratedAt }, set: { model.setRollRatedAt($0) })) {
                ratedAtItems(frame: false)
            }
            .disabled(!state.actsOnRoll)
            Picker("Lab Balance", selection: Binding(get: { model.controls.labBalance }, set: { model.setRollLabBalance($0) })) {
                labBalanceItems(frame: false)
            }
            .disabled(!state.canSetRollLabBalance)
            Picker("Grain", selection: Binding(get: { model.output.grain }, set: { model.output.grain = $0 })) {
                ForEach(OutputSettings.Grain.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            .disabled(state.isSheetShown)
            // Always there, disabled while the roll is balancing: the menu bar does not follow items
            // that come and go.
            Button("Rebalance Roll") { onRoll { model.rebalanceRoll() } }
                .disabled(!state.canRebalance || state.isSheetShown)
            Button("Merge Brackets…") { onRoll { model.beginMergeBrackets() } }
                .disabled(!state.merge.canMergeBrackets || state.isSheetShown)
                .help(state.merge.mergeBracketsHelp ?? "Merge the brackets found in this roll")
            Divider()
            Button(state.page == .develop ? "Develop" : "Develop…") { model.developCommand() }
                .keyboardShortcut("d")
                .disabled(!state.hasRoll || state.page == .importReview || state.page == .develop && !state.canDevelop
                          || state.isInterrupted || !state.isDeveloping && !model.isDevelopEntryAvailable())
            Button("Stop Developing") { model.stopDevelop() }
                .keyboardShortcut(".")
                .disabled(!state.isDeveloping || state.isFilePanelKey)
            Button("Reveal Developed Files in Finder") { model.revealDeveloped() }
                .keyboardShortcut("r", modifiers: [.command, .shift])
                .disabled(!state.canReveal || state.isInterrupted)
        }
        CommandMenu("Frame") {
            Button("Open Frame") { model.openFrame() }
                .keyboardShortcut(.downArrow, modifiers: .command)
                .disabled(!state.canOpenFrame || !state.actsOnFrames)
            Button("Back to Contact Sheet") { model.closeFrame() }
                .keyboardShortcut(.upArrow, modifiers: .command)
                .disabled(state.openFrame == nil || !state.actsOnRoll)
            Divider()
            Button("Save Look as Preset…") {
                if let frame = model.selectedFrame { model.showSavePreset(from: frame) }
            }
            .disabled(!state.actsOnRoll || state.isSeveralSelected || model.selectedFrame.map(model.canSavePreset) != true)
            Button("Bake Frame as Stock…") {
                if let frame = model.shownFrame ?? model.selectedFrame { model.bakeFrameAsStock(frame) }
            }
            .disabled(!state.actsOnRoll || state.isSeveralSelected || (model.shownFrame ?? model.selectedFrame).map(model.canBakeFrameAsStock) != true)
            Button("Look Presets…") { model.showPresetLibrary(for: model.presetTargetFrames) }
                .disabled(!state.canShowPresetLibrary)
            Button("Match Scene Color") { model.matchSceneColor(model.selectedFrames) }
                .disabled(!state.canMatchSceneColor || !state.actsOnFrames)
            Button("Clear Scene Color Match") { model.clearSceneColorMatch(model.selectedFrames) }
                .disabled(!state.canClearSceneColorMatch || !state.actsOnFrames)
            // Merging (RollModel+Merge): with Match Scene Color, the other row that reads several frames. Always there, each
            // disabled with its reason as help, since the menu bar does not follow items that come and go.
            Button("Merge Selected Frames…") { model.beginMerge(model.selectedFrames) }
                .keyboardShortcut(MergeKeys.merge.shortcut)
                .disabled(!state.merge.canMergeSelection || !state.actsOnFrames)
                .help(state.merge.mergeSelectionHelp ?? "Merge the frames selected into one frame")
            Button("Edit Merge…") { (model.shownFrame ?? model.selectedFrame).map(model.beginEditMerge) }
                .disabled(!state.merge.canEditMerge || !state.actsOnFrames)
                .help(state.merge.canEditMerge ? "Change which frames this merged frame takes in" : state.merge.editMergeHelp ?? "")
            Button("Separate Frames") { (model.shownFrame ?? model.selectedFrame).map(model.separateFrames) }
                .disabled(!state.merge.canSeparate || !state.actsOnFrames)
                .help(state.merge.canSeparate ? "Make this merged frame's frames frames of their own again" : state.merge.separateHelp ?? "")
            Divider()
            // One item whose title follows the frame, on the sheet and in the frame view. Plain F, as the
            // number keys switch stocks: a focused text field takes the key first, and so does the
            // curve graph, which keeps F as it keeps its own keys (CurveGraphView.keyDown). A key held
            // down flags once (`flagSelection`). A key can beat the menu's refresh, so under the quick develop dialog
            // the live model, not this item's state, keeps F from the frames under it.
            Button((state.isFlagged ? "Unflag" : "Flag") + (state.isSeveralSelected ? " Selected Frames" : "")) {
                if !model.isSheetShown { model.flagSelection(NSApp.currentEvent) }
            }
                .keyboardShortcut("f", modifiers: [])
                .disabled(!state.canFlag || !state.actsOnFrames)
            Divider()
            // Always the same items, disabled on the sheet: the menu bar does not follow a
            // branch that swaps items once it is built. The bindings find the frame when used.
            Picker("Rated At", selection: Binding(get: { model.shownFrame.map { model.controls(for: $0).ratedAt } ?? model.controls.ratedAt },
                                                  set: { value in model.shownFrame.map { model.setRatedAt(value, for: $0) } })) {
                ratedAtItems(frame: true)
            }
            .disabled(state.openFrame == nil || !state.actsOnRoll)
            Picker("Lab Balance", selection: Binding(get: { model.shownFrame.map { model.controls(for: $0).labBalance } ?? model.controls.labBalance },
                                                     set: { value in model.shownFrame.map { model.setLabBalance(value, for: $0) } })) {
                labBalanceItems(frame: true)
            }
            .disabled(!state.canSetFrameLabBalance)
            Button("Reset to Current Auto") { model.shownFrame.map { model.resetManualAdjustments(for: $0) } }
                .disabled(!state.canResetManual || !state.actsOnRoll)
            Button("Reset to Original") { model.shownFrame.map { model.startFromOriginal(for: $0, actionName: "Reset to Original") } }
                .disabled(!state.canResetToOriginal || !state.actsOnRoll)
            Toggle("Distortion", isOn: Binding(get: { state.isDistortionOn }, set: { value in
                model.shownFrame.map { model.setDistortion(value, for: $0) }
            }))
            .disabled(!state.canSetDistortion || !state.actsOnRoll)
            Button("Reset Lens") { model.shownFrame.map { InspectorMenus.resetLens($0, model: model).choose() } }
                .disabled(!state.canResetLens || !state.actsOnRoll)
            Button("Rotate Left") { model.shownFrame.map(model.rotateCropCounterClockwise) }
                .keyboardShortcut("[", modifiers: .command)
                .disabled(state.openFrame == nil || !state.actsOnRoll)
            Button("Rotate Right") { model.shownFrame.map(model.rotateCropClockwise) }
                .keyboardShortcut("]", modifiers: .command)
                .disabled(state.openFrame == nil || !state.actsOnRoll)
            Button("Flip Horizontal") { model.shownFrame.map(model.flipCropHorizontal) }
                .disabled(state.openFrame == nil || !state.actsOnRoll)
            Button("Flip Vertical") { model.shownFrame.map(model.flipCropVertical) }
                .disabled(state.openFrame == nil || !state.actsOnRoll)
            Button("Reset Crop & Transform") { model.shownFrame.map { InspectorMenus.resetGeometry($0, model: model).choose() } }
                .disabled(!state.canResetGeometry || !state.actsOnRoll)
            Divider()
            RemoveMenuItems(model: model, state: state)
            Button("Same as Roll") { model.shownFrame.map(model.clearOverrides) }
                .disabled(!state.frameIsOverridden || !state.actsOnRoll)
            Divider()
            Button((state.isSeveralSelected ? "Develop Selected Frames" : "Develop This Frame") + (state.page == .develop ? "" : "…")) {
                model.developSelection()
            }
                .disabled(!state.canDevelopFrame || !state.actsOnFrames)
            Button(state.isSeveralSelected ? "Show RAWs in Finder" : state.merge.isMergedSelected ? "Show RAW Files in Finder" : "Show RAW in Finder") {
                model.showSelectionInFinder()
            }
                .disabled(!state.canShowRAW || !state.showsFrames || state.isInterrupted)
            Button(state.isSeveralSelected ? "Show Developed Files in Finder" : "Show Developed File in Finder") {
                model.showSelectionDevelopedInFinder()
            }
                .disabled(!state.canShowDevelopedFile || !state.showsFrames || state.isInterrupted)
            Divider()
            Menu("Move to Roll") {
                ForEach(state.moveTargets) { target in
                    Button(target.name) { model.moveFrames(model.selectedFrames, toRoll: target.id) }
                }
                Divider()
                Button("New Roll…") { model.moveFramesToNewRoll(model.selectedFrames) }
            }
            .disabled(!state.canChangeFrames || !state.actsOnFrames)
            // Command-Delete is a text field's own key, to delete back to the start of its line, and the menu bar takes
            // a key before the field does: pressed while a field has the keys, it is given to the field (`removeSelection`).
            Button("Remove from Roll…") { model.removeSelection(NSApp.currentEvent) }
                .keyboardShortcut(FrameKeys.remove.shortcut)
                .disabled(!state.canChangeFrames || !state.actsOnFrames)
        }
        CommandMenu("Mask") { MaskMenuItems(model: model, state: state) }
        CommandGroup(after: .toolbar) {
            Picker("Show", selection: Binding(get: { model.flagFilter }, set: { model.showFrames($0) })) {
                ForEach(FlagFilter.allCases) { filter in
                    Text(filter.title).tag(filter)
                        .keyboardShortcut(filter.key, modifiers: [.control, .command])
                }
            }
            .disabled(!state.canShow || !state.actsOnFrames)
            Divider()
            let buildsStock = state.isShowingStockBuilder
            Button(state.openFrame == nil && !buildsStock ? "Larger Thumbnails" : "Zoom In") {
                if model.isFrameOpen || buildsStock { model.zoomFrame(.zoomIn) } else { model.changeSize(by: 1) }
            }
            .keyboardShortcut("+")
            .disabled(state.isFilePanelKey || !buildsStock && (state.openFrame == nil && !state.canGrow || !state.showsFrames || state.isShowingMaskModels || state.isInterrupted))
            Button(state.openFrame == nil && !buildsStock ? "Smaller Thumbnails" : "Zoom Out") {
                if model.isFrameOpen || buildsStock { model.zoomFrame(.zoomOut) } else { model.changeSize(by: -1) }
            }
            .keyboardShortcut("-")
            .disabled(state.isFilePanelKey || !buildsStock && (state.openFrame == nil && !state.canShrink || !state.showsFrames || state.isShowingMaskModels || state.isInterrupted))
            Button("Actual Size") { model.zoomFrame(.actualSize) }
                .keyboardShortcut("0")
                .disabled(state.isFilePanelKey || !buildsStock && (state.openFrame == nil || state.page != .roll || state.isShowingMaskModels || state.isInterrupted))
            Button("Zoom to Fit") { model.zoomFrame(.fit) }
                .keyboardShortcut("9")
                .disabled(state.isFilePanelKey || !buildsStock && (state.openFrame == nil || state.page != .roll || state.isShowingMaskModels || state.isInterrupted))
            Divider()
            Toggle("Split Compare", isOn: Binding(get: { model.stockBuilderSession?.isSplit ?? model.isSplitComparing },
                                                  set: { on in
                if let builder = model.stockBuilderSession { builder.isSplit = on } else { model.isSplitComparing = on }
            }))
                .keyboardShortcut("c", modifiers: [.command, .shift])
                .disabled(state.isFilePanelKey || !buildsStock && (state.openFrame == nil || state.page != .roll || state.isShowingMaskModels || state.isInterrupted))
            Toggle("Adjustments", isOn: Binding(get: { model.isAdjustmentsShown }, set: { model.isAdjustmentsShown = $0 }))
                .keyboardShortcut("a", modifiers: [.command, .shift])
                .disabled(state.openFrame == nil || !state.actsOnRoll)
            Button("Light Adjustments") { model.showInspector(tab: .light) }
                .keyboardShortcut("1", modifiers: [.command, .option])
                .disabled(state.openFrame == nil || !state.actsOnRoll)
            Button("Color Adjustments") { model.showInspector(tab: .color) }
                .keyboardShortcut("7", modifiers: [.command, .option])
                .disabled(state.openFrame == nil || !state.actsOnRoll)
            Button("Detail Adjustments") { model.showInspector(tab: .detail) }
                .keyboardShortcut("8", modifiers: [.command, .option])
                .disabled(state.openFrame == nil || !state.actsOnRoll)
            Button("Curve Adjustments") { model.showInspector(tab: .curve) }
                .keyboardShortcut("2", modifiers: [.command, .option])
                .disabled(state.openFrame == nil || !state.actsOnRoll)
            MaskKeys.masksTabView.menuItem(model: model, state: state)
            if state.showsRemoveTab { RemoveKeys.tabView.menuItem(model: model, state: state) }
            Button("Crop & Transform") { model.showInspector(tab: .crop) }
                .keyboardShortcut("6", modifiers: [.command, .option])
                .disabled(state.openFrame == nil || !state.actsOnRoll)
            Button("Lens Adjustments") { model.showInspector(tab: .lens) }
                .keyboardShortcut("4", modifiers: [.command, .option])
                .disabled(state.openFrame == nil || !state.actsOnRoll)
            Button("Edits") { model.showInspectorEdits() }
                .keyboardShortcut("9", modifiers: [.command, .option])
                .disabled(state.openFrame == nil || !state.actsOnRoll)
            Toggle("Gray Surround", isOn: Binding(get: { model.graySurround }, set: { model.graySurround = $0 }))
                .keyboardShortcut("g", modifiers: [.command, .shift])
                .disabled(state.isInterrupted)
            Divider()
            Menu("Rolls") {
                Picker("Layout", selection: Binding(
                    get: { state.rollsLayout },
                    set: { model.requestRollsLayout($0) }
                )) {
                    ForEach(RollsLayout.allCases, id: \.self) { layout in
                        Text(layout.title).tag(layout)
                    }
                }
                .pickerStyle(.inline)
                Divider()
                Toggle("Show Film Edges", isOn: Binding(
                    get: { state.showsFilmEdges },
                    set: { AppearanceSettings.shared.showsFilmEdges = $0 }
                ))
                .disabled(state.rollsLayout != .filmstrips)
                Toggle("Show Import Sources", isOn: Binding(
                    get: { state.showsRollSources },
                    set: { AppearanceSettings.shared.showsRollSources = $0 }
                ))
                .disabled(state.rollsLayout != .filmstrips)
            }
            .disabled(state.isInterrupted)
            Divider()
        }
    }
}

extension RollModel {
    func installedStockIndex(for id: String) -> Int? {
        installedStocks.firstIndex { $0.id == id }
    }
}
