import ArgentRoll
import Foundation

struct CurveGraphFocusRequest: Equatable {
    let frame: URL
    private let id = UUID()

    init(frame: URL) { self.frame = frame }
}

enum SettingsPane: String, CaseIterable, Hashable, Sendable {
    case appearance
    case workspace
    case models
    case develop
    case agents
    case updates
    case about
}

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

    var isWholePane: Bool { self == .appearance || self == .agents }
}

enum WorkspacePage: Equatable, Sendable {
    case roll
    case develop
    case rolls
    case settings
    case importReview
}

struct StockPreview: Equatable {
    enum Source { case pointer, keyboard }
    let index: Int
    let source: Source
}

extension RollModel {
    var workspacePage: WorkspacePage {
        if requestedPage != .settings, importSession != .idle {
            guard importSession.isCopying else { return .importReview }
            if requestedPage == .roll || requestedPage == .develop, roll != nil { return requestedPage }
            return .rolls
        }
        return (requestedPage == .roll || requestedPage == .develop) && roll == nil ? .rolls : requestedPage
    }

    var isStockShelfVisible: Bool {
        workspacePage == .roll && isStockPanelShown && !stockNames.isEmpty
    }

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

    func showSettings(section: SettingsSection) {
        settingsPane = section.pane
        pendingSettingsSection = section
        if onboarding.isPresented { onboarding.complete() }
        setPage(.settings)
    }

    @discardableResult func showSettings(pane: SettingsPane) -> Bool {
        guard !isSheetShown else { return false }
        settingsPane = pane
        pendingSettingsSection = nil
        settingsTopRequests &+= 1
        setPage(.settings)
        return true
    }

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

    func downloadMaskModelsAndFinishOnboarding() {
        if maskModelsInstallState.canDownload {
            maskModels.start()
        }
        onboarding.complete()
    }

    private func setPage(_ page: WorkspacePage) {
        if requestedPage == .rolls, page != .rolls, roll != nil, !isScanning { message = nil }
        if page != .rolls { isImportSourceShown = false }
        if page != .roll { maskEditor.reset() }
        if page != .develop { isIssueDetailsShown = false }
        if page != .roll {
            quickDevelop = nil
            endMerge()
        }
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

    func showInspector(tab: AdjustInspectorTab) {
        showInspector { $0.open(tab) }
    }

    func showInspectorEdits() {
        showInspector { $0.showEdits() }
    }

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

    func pendingCurveGraphFocus(for frame: Frame) -> (() -> Bool)? {
        guard let request = curveGraphFocusRequest, request.frame == frame.url else { return nil }
        return {
            guard self.curveGraphFocusRequest == request, self.adjustInspectorFrame?.url == frame.url,
                  self.openAdjustSection == .curve, self.canAdjust(frame) else { return false }
            self.curveGraphFocusRequest = nil
            return true
        }
    }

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

    func selectRailRolls() {
        if workspacePage == .rolls, !isImportSourceShown {
            rollsTopRequests &+= 1
        } else {
            showWorkspacePage(.rolls)
        }
    }

    func showRollsShortcuts() {
        guard !onboarding.isPresented, !isSheetShown, renamingRoll == nil, workspacePage != .importReview else { return }
        isImportSourceShown = false
        pendingRollsShortcuts = true
        showWorkspacePage(.rolls)
    }

    func requestRollsLayout(_ layout: RollsLayout) {
        guard !onboarding.isPresented else { return }
        if workspacePage == .rolls {
            pendingRollsLayout = layout
        } else {
            AppearanceSettings.shared.rollsLayout = layout
        }
    }

    func toggleSettingsPage() {
        if requestedPage == .settings { closeSettingsPage() } else { showWorkspacePage(.settings) }
    }

    func closeSettingsPage() {
        guard requestedPage == .settings else { return }
        let target: WorkspacePage = settingsReturnPage == .settings ? .roll : settingsReturnPage
        setPage(target)
    }

    func showRoll() {
        developPageReturnsToFrame = false
        setPage(.roll)
        if isFrameOpen { closeFrame() }
    }

    func showFrame() {
        developPageReturnsToFrame = false
        setPage(.roll)
        if !isFrameOpen { openFrame() }
    }

    func toggleDevelopPage() {
        if requestedPage == .develop { closeDevelopPage() } else { showDevelopPage() }
    }

    func showDevelopPage() {
        guard requestedPage != .develop else { return }
        if isFrameOpen {
            developPageReturnsToFrame = true
            closeFrame()
        } else if requestedPage == .roll {
            developPageReturnsToFrame = false
        }
        setPage(.develop)
    }

    func closeDevelopPage() {
        guard requestedPage == .develop else { return }
        let restoreFrame = developPageReturnsToFrame
        setPage(.roll)
        if restoreFrame { openFrame() }
    }

    func toggleStockPanel() {
        if requestedPage != .roll || roll == nil {
            setPage(.roll)
            isStockPanelShown = true
        } else {
            isStockPanelShown.toggle()
        }
    }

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
