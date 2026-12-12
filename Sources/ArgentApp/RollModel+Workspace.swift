import ArgentRoll
import Foundation

struct CurveGraphFocusRequest: Equatable {
    let frame: URL
    private let id = UUID()

    init(frame: URL) { self.frame = frame }
}

/// The Settings page's panes, in the order its index lists them.
enum SettingsPane: String, CaseIterable, Hashable, Sendable {
    /// Mode and the theme.
    case appearance
    /// What surrounds the photographs: the window shell, the frame view's surround and the Rolls backdrop.
    case workspace
    /// The mask models and Remove's model.
    case models
    /// A develop's memory.
    case develop
    case agents
    case updates
    /// What Argent is, its version, where to support it and its notices.
    case about
}

/// Places in Settings that navigation can go straight to: each is in a pane, and is scrolled to where its pane is longer
/// than the window.
enum SettingsSection: Hashable, Sendable {
    case appearance
    case maskModels
    case removeModel
    case agents

    var pane: SettingsPane {
        switch self {
        case .appearance: .appearance
        case .maskModels, .removeModel: .models
        case .agents: .agents
        }
    }

    /// The section is the whole of its pane, so asking for it shows the pane's top.
    var isWholePane: Bool { self == .appearance || self == .agents }
}

/// What fills the workspace beside the rail.
enum WorkspacePage: Equatable, Sendable {
    /// The open roll: its contact sheet or one frame.
    case roll
    /// The open roll's frames to develop in a grid, with where and as what they are written in the panel
    /// beside it, and the Develop button at the panel's foot.
    case develop
    /// The library's rolls, Import roll, and an import's copy under way.
    case rolls
    /// Settings, a pane at a time (`SettingsPane`): appearance, the workspace, the models, develop memory, agents, updates
    /// and About.
    case settings
    /// A card or a folder being read, its frames reviewed, or an import that failed.
    case importReview
}

/// A mouse exit must not clear a newer preview made with the arrow keys.
struct StockPreview: Equatable {
    enum Source { case pointer, keyboard }
    let index: Int
    let source: Source
}

/// The rail's navigation (`AppRail`) and workspace actions: which room the workspace shows (`rolls`, `roll`, `develop`,
/// `settings`) and the roll's views and tools (`isFrameOpen`, `isStockPanelShown`, `isAdjustmentsShown`), so the menus,
/// keys, title strip, dock and rail stay one.
extension RollModel {
    /// The page the workspace shows: an import's review over every page but Settings, its copy on the Rolls page, and
    /// without a roll, Rolls in place of the roll and of its Develop page.
    var workspacePage: WorkspacePage {
        if requestedPage != .settings, importSession != .idle {
            guard importSession.isCopying else { return .importReview }
            // The copy goes on behind the Rolls page, or behind the roll open now when it is asked for.
            if requestedPage == .roll || requestedPage == .develop, roll != nil { return requestedPage }
            return .rolls
        }
        return (requestedPage == .roll || requestedPage == .develop) && roll == nil ? .rolls : requestedPage
    }

    var isStockShelfVisible: Bool {
        workspacePage == .roll && isStockPanelShown && !stockNames.isEmpty
    }

    /// Only the workspace pictures use this choice. Recipes, Auto, menus and Develop read the committed stock.
    func workspaceStockIndex(for frame: Frame) -> Int {
        guard let stockPreview, isStockShelfVisible, !isSheetShown else { return stockIndex(for: frame) }
        let inScope = isFrameOpen ? shownFrame?.url == frame.url : !hasOwnStock(frame)
        return inScope ? stockPreview.index : stockIndex(for: frame)
    }

    var shelfStockIndices: [Int] {
        let stocks = installedStocks
        return builtInStockIndices + stocks.indices.filter { stocks[$0].isUserStock }
    }

    func stepStockPreview(by step: Int) {
        guard isStockShelfVisible, !isSheetShown else { return }
        let order = shelfStockIndices
        guard let position = order.firstIndex(of: stockPreview?.index ?? shownStockIndex),
              let index = order[safe: position + step], let name = stockNames[safe: index] else { return }
        stockPreview = StockPreview(index: index, source: .keyboard)
        announce("Previewing \(name). Return to apply, Escape to cancel.")
    }

    func chooseShelfStock(_ index: Int) {
        guard isStockShelfVisible, !isSheetShown, installedStocks.indices.contains(index) else { return }
        selectStock(index)
        isStockPanelShown = false
    }

    /// Return belongs to the shelf while it is up, even if the grid or photograph has keyboard focus.
    func acceptStockPreview() -> Bool {
        guard isStockShelfVisible, !isSheetShown else { return false }
        if let stockPreview { chooseShelfStock(stockPreview.index) }
        else { isStockPanelShown = false }
        return true
    }

    var adjustInspectorFrame: Frame? {
        !onboarding.isPresented && workspacePage == .roll && isAdjustmentsShown ? shownFrame : nil
    }

    func showWorkspacePage(_ page: WorkspacePage) {
        setPage(page)
    }

    /// Opens Settings on the pane that has `section`, scrolled to it.
    func showSettings(section: SettingsSection) {
        settingsPane = section.pane
        pendingSettingsSection = section
        if onboarding.isPresented { onboarding.complete() }
        setPage(.settings)
    }

    /// Opens Settings on `pane`, at its top, even if the pane is shown already and scrolled: Argent > About Argent. Not
    /// under a sheet: changing the page would end a merge being planned or a Quick Develop, and finish onboarding for
    /// someone who only asked which version this is. The command is disabled then, and the answer here is `false`.
    @discardableResult func showSettings(pane: SettingsPane) -> Bool {
        guard !isSheetShown else { return false }
        settingsPane = pane
        pendingSettingsSection = nil
        settingsTopRequests &+= 1
        setPage(.settings)
        return true
    }

    /// Presents the onboarding flow over the workspace (first launch or Help › Welcome to Argent…).
    func showOnboarding(startingAt step: OnboardingStep = .welcome) {
        endInspectorInteraction()
        maskEditor.reset()
        quickDevelop = nil
        endMerge()
        maskEditor.isPickerOpen = false
        isImportSourceShown = false
        maskModels.close()
        removeModel.close()
        onboarding.present(startingAt: step)
    }

    /// Starts the mask models download in the background (when downloadable) and finishes onboarding into the workspace.
    func downloadMaskModelsAndFinishOnboarding() {
        if maskModelsInstallState.canDownload {
            maskModels.start()
        }
        onboarding.complete()
    }

    /// Asks for `page`. Leaving the Rolls page for a roll still open lets go of the line about an
    /// open that failed there: the page has shown it, and over the roll it would only cover frames. The Import roll
    /// sheet goes with its page.
    private func setPage(_ page: WorkspacePage) {
        if requestedPage == .rolls, page != .rolls, roll != nil, !isScanning { message = nil }
        if page != .rolls { isImportSourceShown = false }
        // Another page leaves the frame view and its inspector behind, and a mask tool with them.
        if page != .roll { maskEditor.reset() }
        // The Develop page's Details popover goes with its page, and the quick develop dialog with the roll.
        if page != .develop { isIssueDetailsShown = false }
        if page != .roll {
            quickDevelop = nil
            endMerge()
        }
        // The mask models' screen, and that of Remove's model, is the workspace's; a download under way goes on.
        if page != requestedPage {
            maskModels.close()
            removeModel.close()
        }
        if page == .settings {
            if requestedPage != .settings { settingsReturnPage = requestedPage }
            maskModels.markStatusSeen()
            removeModel.markStatusSeen()
        }
        requestedPage = page
    }

    /// Opens the Adjust inspector on `tab`: View > Light, Curve and Mask Adjustments, for a keyboard
    /// that Tab cannot take to the inspector's own buttons. A gesture under way ends first, so it is one
    /// undo step on the focus it began on.
    func showInspector(tab: AdjustInspectorTab) {
        showInspector { $0.open(tab) }
    }

    /// View > Edits: the inspector on the list of what the frame holds of its own.
    func showInspectorEdits() {
        showInspector { $0.showEdits() }
    }

    /// A click on a line of Edits: the page that has the edit, on the face that has it, with its mask selected or its row
    /// answering once (`RevealedEdit`).
    func revealInspectorEdit(_ item: InspectorDestination) {
        if let face = item.cropFace { cropFace = face }
        showInspector { $0.reveal(item) }
        if case .mask(let id) = item {
            maskEditor.selection = MaskEditor.Selection(mask: id, component: nil)
            maskEditor.face = .adjust
        }
    }

    private func showInspector(_ navigate: (inout AdjustInspectorNavigation) -> Void) {
        if let frame = shownFrame { endLightAdjusting(for: frame) }
        navigate(&inspectorNavigation)
        isAdjustmentsShown = true
        if openAdjustSection == .curve, let frame = adjustInspectorFrame {
            curveGraphFocusRequest = CurveGraphFocusRequest(frame: frame.url)
        } else {
            curveGraphFocusRequest = nil
        }
    }

    /// The graph takes focus after AppKit attaches it. Navigation or a newer command can revoke the request before then.
    func pendingCurveGraphFocus(for frame: Frame) -> (() -> Bool)? {
        guard let request = curveGraphFocusRequest, request.frame == frame.url else { return nil }
        return {
            guard self.curveGraphFocusRequest == request, self.adjustInspectorFrame?.url == frame.url,
                  self.openAdjustSection == .curve, self.canAdjust(frame) else { return false }
            self.curveGraphFocusRequest = nil
            return true
        }
    }

    /// Rail > Roll: returns to the active roll preserving whether a frame was open; when already in the roll
    /// with a frame open, pops back to the contact sheet.
    func selectRailRoll() {
        guard roll != nil, workspacePage != .importReview else { return }
        if workspacePage == .roll {
            if isFrameOpen { closeFrame() }
            return
        }
        let restoreFrame = developPageReturnsToFrame
        setPage(.roll)
        if restoreFrame, !isFrameOpen { openFrame() }
    }

    /// Rail > Settings: opens Settings, or returns to the room it was opened over.
    func toggleSettingsPage() {
        if requestedPage == .settings { closeSettingsPage() } else { showWorkspacePage(.settings) }
    }

    /// Settings close button / Escape / rail toggle: returns to the page Settings was opened over.
    func closeSettingsPage() {
        guard requestedPage == .settings else { return }
        let target: WorkspacePage = settingsReturnPage == .settings ? .roll : settingsReturnPage
        setPage(target)
    }

    /// The contact sheet of the active roll (toolbar switch, library open, explicit reset to sheet).
    func showRoll() {
        developPageReturnsToFrame = false
        setPage(.roll)
        if isFrameOpen { closeFrame() }
    }

    /// The selected frame at the size of the window, or the first shown.
    func showFrame() {
        developPageReturnsToFrame = false
        setPage(.roll)
        if !isFrameOpen { openFrame() }
    }

    /// Rail > Develop: the roll's Develop page, and from it back to the roll as it was left.
    func toggleDevelopPage() {
        if requestedPage == .develop { closeDevelopPage() } else { showDevelopPage() }
    }

    /// The roll's Develop page. Its grid is the roll's frames as the sheet has them, so an open frame is
    /// closed under it, and comes back when returning to the roll (`selectRailRoll`, `closeDevelopPage`).
    func showDevelopPage() {
        guard requestedPage != .develop else { return }
        // Save the return flag whenever Develop closes an open frame (including when entered from Rolls or
        // Settings), while preserving an existing flag when returning to Develop with the frame already closed.
        if isFrameOpen {
            developPageReturnsToFrame = true
            closeFrame()
        } else if requestedPage == .roll {
            developPageReturnsToFrame = false
        }
        setPage(.develop)
    }

    /// The Develop page's close button, Escape and the rail's Develop on it: back to the roll, in the frame
    /// view if the page was opened from it, on the frame selected now.
    func closeDevelopPage() {
        guard requestedPage == .develop else { return }
        let restoreFrame = developPageReturnsToFrame
        setPage(.roll)
        if restoreFrame { openFrame() }
    }

    /// The palette's stock button and Stock > Stock Panel.
    func toggleStockPanel() {
        if requestedPage != .roll || roll == nil {
            setPage(.roll)
            isStockPanelShown = true
        } else {
            isStockPanelShown.toggle()
        }
    }

    /// Title strip / View > Adjust: the frame's inspector beside the workspace; from the sheet it opens the
    /// selected frame with it.
    func toggleAdjust() {
        let wasElsewhere = requestedPage != .roll
        developPageReturnsToFrame = false
        setPage(.roll)
        if !isFrameOpen {
            openFrame()
            isAdjustmentsShown = true
        } else if wasElsewhere {
            isAdjustmentsShown = true
        } else {
            if let frame = shownFrame { endManualGesture(for: frame) }
            isAdjustmentsShown.toggle()
        }
    }
}
