import ArgentCore
import ArgentRoll
import AppKit
import Foundation
import Observation
import os

@MainActor @Observable
final class RollModel {
    private(set) var roll: Roll? { didSet { noteSelectionFlag(); noteRollFrames(from: oldValue) } }
    private(set) var isScanning = false
    var message: String?
    private(set) var picked = MultiSelection<Frame.ID>() {
        didSet {
            if picked.lead != oldValue.lead {
                stockPreview = nil
                if case .frame = halationAdjusting { suspendHalationAdjusting(writing: true) }
                curveGraphFocusRequest = nil
                if inspectorNavigation.destination != nil { inspectorNavigation.clearDestination() }
                if frameZoom != FrameZoom() { frameZoom = FrameZoom() }
                maskEditor.reset()
                clearCropSession()
                if remove.frame != nil { removeTabHidden() }
            }
            noteSelectionFlag()
        }
    }
    var selection: Frame.ID? {
        get { picked.lead }
        set { changeSelection { $0.selectAlone(newValue) } }
    }
    var selected: Set<Frame.ID> { picked.items }

    func changeSelection(_ change: (inout MultiSelection<Frame.ID>) -> Void) {
        var next = picked
        change(&next)
        if next != picked { picked = next } else { noteSelectionFlag() }
    }
    @ObservationIgnored var selectionAnchor: Frame.ID?
    var flagFilter = FlagFilter.all { didSet { if flagFilter != oldValue { shownFramesChanged() } } }
    var flagged: [URL: FlagRecord.Entry] = [:] { didSet { noteSelectionFlag() } }
    var selectionFlag = SelectionFlag()
    @ObservationIgnored var otherFlags: [FlagRecord.Entry] = []
    @ObservationIgnored var areFlagsUnsaved = false
    @ObservationIgnored let flagStore: FlagStore
    @ObservationIgnored var flagSave: Task<Void, Never>?
    private(set) var sizeStep = 1 { didSet { if sizeStep != oldValue { sizeStepChanged = CACurrentMediaTime() } } }
    @ObservationIgnored private(set) var sizeStepChanged: CFTimeInterval = 0
    var graySurround = false
    var isImporting = false
    var importDirectory: URL?
    var isDropTargeted = false
    var stockIndex = 0 { didSet { if !isReindexingStocks { settingsChanged() } } }
    @ObservationIgnored private var isReindexingStocks = false
    var controls: RollControls {
        get { rollControls }
        set {
            guard opening == nil || roll == nil || isApplyingRestoredChoices else { return }
            if let folder = roll?.folder, !isApplyingRestoredChoices {
                setRollControlsFromUI(newValue, for: folder)
                return
            }
            guard !isApplyingRestoredChoices || (pendingRollLook ?? savedRollLook) == nil else { return }
            rollControls = newValue
            settingsChanged()
        }
    }
    private(set) var analyses: [URL: ExposureAnalysis] = [:]
    var measurementFailures: [URL: MeasurementFailure] = [:]
    @ObservationIgnored var descriptors: [URL: SequenceDescriptor] = [:]
    var printAims: [URL: PrintAim] = [:]
    var autoDecision: AutoDecisions.Decision?
    var isBalanced = false
    @ObservationIgnored var decidedAims: [URL: PrintAim] = [:]
    @ObservationIgnored var decidedLinks: (fingerprint: String, links: [SequenceAims.Link])?
    @ObservationIgnored var balanceTask: Task<Void, Never>?
    @ObservationIgnored var balanceGeneration: UInt64 = 0
    @ObservationIgnored let decisions: AutoDecisionStore
    @ObservationIgnored var decisionSave: Task<Void, Never>?
    var isDevelopBalancing = false
    var runningDevelopSummary = ""
    @ObservationIgnored var measureFrame: ((Frame) async -> FilmPreviews.MeasurementOutcome)?
    @ObservationIgnored var observeAutoDecision: ((AutoDecisions.Decision) -> Void)?
    @ObservationIgnored var observeDevelopJobs: (([RollDeveloper.Job]) -> Void)?
    @ObservationIgnored var askAboutUnsavedAdjustments: @MainActor (UnsavedAdjustments) -> UnsavedAdjustments.Answer = UnsavedAdjustments.alert
    @ObservationIgnored var askAboutUnsavableAdjustments: @MainActor (UnsavableAdjustments) -> UnsavableAdjustments.Answer = UnsavableAdjustments.alert
    @ObservationIgnored private(set) var measuredFrom: [URL: SourceStamp] = [:]
    private(set) var sourceVersions: [URL: SourceStamp] = [:] { didSet { noteSelectionFlag() } }
    private var seenSources: [URL: SourceStamp] = [:]
    @ObservationIgnored private var sourceRefreshTask: Task<Void, Never>?
    @ObservationIgnored var analysisTask: Task<Void, Never>?
    var overrides: [URL: FrameControls] = [:] { didSet { settingsChanged() } }

    var manualEdits: [URL: ManualEdit] = [:]
    var heldManualEdits: [URL: ManualEdit] = [:]
    @ObservationIgnored var releasedHeldEdits: [URL: (sha256: String, edit: ManualEdit, revision: UInt64)] = [:]
    var manualErrors: [URL: String] = [:]
    var manualPreparationErrors: [URL: String] = [:]
    var maskSeedDamage: [URL: Set<RasterID>] = [:]
    @ObservationIgnored var undoSeeds: Set<RasterID> = []
    @ObservationIgnored var undoPatches: Set<PatchID> = []
    var maskSeedUnsaved: Set<URL> = []
    var manualReadySources: [URL: SourceDigests.Verified] = [:]
    var visibleAutomatic: [URL: VisibleAutomatic] = [:]
    var manualRecipes: [URL: Recipe] = [:]
    var manualLineages: [URL: String] = [:]
    var manualLoaded: Set<URL> = []
    var editRevision: UInt64 = UInt64(Date().timeIntervalSince1970 * 1_000_000)
    var isRestoringManual = false {
        didSet {
            if oldValue && !isRestoringManual { finishRollLookRestore() }
        }
    }
    var isQuitting = false
    var presetPresentation: PresetPresentation? {
        didSet { syncStockBuilderSession() }
    }
    let presetStore: PresetStore
    var lookPresets: [UserPreset] = []
    @ObservationIgnored var shelfPresetLoad: (previous: [UserPreset], task: Task<[UserPreset]?, Never>)?
    var presetDocumentImportError: String?
    var presetSelectionAfterStockImport: UUID?
    var stockImportSource: StockImportSource?
    var stockBuilder: StockBuilderPresentation? {
        didSet { syncStockBuilderSession() }
    }
    var stockBuilderSession: StockBuilderSession?
    let updates = UpdateController()
    var editLineage = UUID().uuidString
    var manualSaveMessage: String?
    var manualSaveFailed = false
    var manualSaveFailures: [URL: ManualSaveFailure] = [:]
    private var rollControls = RollControls()
    @ObservationIgnored private var rollLookFile: URL?
    @ObservationIgnored private var savedRollLook: SavedRollLook?
    @ObservationIgnored private var pendingRollLook: SavedRollLook?
    private struct OpeningRollLook {
        let saved: SavedRollLook?
        let sources: [URL: SourceStamp]
        let generation: UUID
        var edited: RollLook.Fields = []
        var frames: [URL: RestoringFrameLook] = [:]
    }
    @ObservationIgnored private var openingRollLook: OpeningRollLook?
    @ObservationIgnored private(set) var rollLookUndoBase: RollLook?
    @ObservationIgnored private(set) var rollLookChangeCount: UInt64 = 0
    var isComparingAuto = false
    var isAutoComparisonReady = false
    var lightClipping: LightClipping?
    var histogramZone: ManualAdjustments.Control?
    var curveHistogram: CurveHistogram?
    var curveHistogramFrame: URL?
    var frameHistogram: FrameHistogram?
    var frameHistogramFrame: URL?
    var isAdjustmentsShown = UserDefaults.standard.bool(forKey: "manualInspectorShown") {
        didSet {
            UserDefaults.standard.set(isAdjustmentsShown, forKey: "manualInspectorShown")
            if !isAdjustmentsShown {
                if inspectorNavigation.destination != nil { inspectorNavigation.clearDestination() }
                endInspectorInteraction()
                maskEditor.reset()
                if remove.frame != nil { removeTabHidden() }
            }
        }
    }
    var inspectorNavigation = AdjustInspectorNavigation(preferredSection: .stored()) {
        didSet {
            if inspectorNavigation.preferredSection != oldValue.preferredSection {
                UserDefaults.standard.set(inspectorNavigation.preferredSection.rawValue, forKey: AdjustInspectorTab.storageKey)
            }
            guard openAdjustSection != oldValue.openSection else { return }
            histogramZone = nil
            lightClipping = nil
            curveGraphFocusRequest = nil
            maskEditor.reset()
            if oldValue.openSection == .crop { clearCropSession() }
            if oldValue.openSection == .remove, remove.frame != nil { removeTabHidden() }
        }
    }
    var openAdjustSection: AdjustInspectorTab? { inspectorNavigation.openSection }
    var adjustTab: AdjustInspectorTab {
        get { inspectorNavigation.preferredSection }
        set { inspectorNavigation.open(newValue) }
    }
    var cropFace = CropFace.crop {
        didSet {
            if cropFace != oldValue, let face = cropEditor.activeTool.face, face != cropFace { cropEditor.activeTool = .crop }
        }
    }
    let maskEditor = MaskEditor()
    let cropEditor = CropEditor()
    let smartMasks = SmartMasks()
    let maskModels = MaskModelsDownload()
    let onboarding: OnboardingController
    var isRemovingMaskModels = false
    var maskModelsRemovalError: String?
    var settingsPane: SettingsPane = .appearance
    var settingsTopRequests = 0
    var rollsTopRequests = 0
    var pendingRollsShortcuts = false
    var pendingRollsLayout: RollsLayout?
    @ObservationIgnored var coverUpgradesNeeded: Set<UUID> = []
    var pendingSettingsSection: SettingsSection?
    @ObservationIgnored var cachedMaskModelsInstallState: (version: Int, state: MaskModelsInstallState)?
    @ObservationIgnored var maskModelsInstallStateOverride: (() -> MaskModelsInstallState)?
    @ObservationIgnored var maskModelsRemover: @Sendable (MaskModels, URL) throws -> Void = { models, folder in
        try? models.deleteCompiledCopies()
        try MaskModelPack.remove(from: folder)
    }
    let removeModel = RemoveModelDownload()
    var isRemovingRemoveModel = false
    var removeModelRemovalError: String?
    @ObservationIgnored var cachedRemoveModelInstallState: (version: Int, state: RemoveModelInstallState)?
    @ObservationIgnored var removeModelInstallStateOverride: (() -> RemoveModelInstallState)?
    @ObservationIgnored var removeModelRemover: @Sendable (RemoveModelFolders, URL) async throws -> Void = { folders, support in
        await LiveRemovalSteps.deleteCompiledCopies(of: folders, support: support)
        try RemoveModelPack.remove(from: folders.downloaded)
    }
    let remove = RemoveSession()
    let removalRuns = RemovalRuns()
    @ObservationIgnored let readiness = EditReadiness()
    var curveGraphFocusRequest: CurveGraphFocusRequest?
    var requestedPage = WorkspacePage.roll {
        didSet {
            if requestedPage != oldValue { stockPreview = nil }
            if requestedPage == .roll { developPageReturnsToFrame = false }
            if requestedPage != oldValue, workspacePage != .roll { endInspectorInteraction() }
        }
    }
    @ObservationIgnored var developPageReturnsToFrame = false
    @ObservationIgnored var settingsReturnPage: WorkspacePage = .roll
    var isStockPanelShown = false {
        didSet { if !isStockPanelShown { stockPreview = nil } }
    }
    var stockPreview: StockPreview?
    var isSplitComparing = false
    var splitPosition: CGFloat = 0.5
    var adjustmentsClipboard: AdjustmentsClipboard?
    var clipboardNotice: ClipboardNotice?
    @ObservationIgnored var clipboardNoticeTask: Task<Void, Never>?
    @ObservationIgnored var isClipboardNoticeHeld = false
    @ObservationIgnored var pasteTask: Task<PasteReport?, Never>?
    @ObservationIgnored var pasteUndoWatch: (any NSObjectProtocol)?
    @ObservationIgnored var manualUndoManager: UndoManager?
    @ObservationIgnored var manualGestures: [URL: ManualUndoState] = [:]
    @ObservationIgnored var manualSaveTasks: [URL: Task<Void, Never>] = [:]
    @ObservationIgnored let agentEdits = AgentEditState()
    @ObservationIgnored var manualRestoreTask: Task<Void, Never>?
    var manualGeneration = UUID()
    @ObservationIgnored private(set) var frameArrivals = 0
    @ObservationIgnored var queuedLightSliderWrite: (frame: URL, generation: Int, write: () -> Void)?
    @ObservationIgnored var baselineReplacementTasks: [URL: Task<Void, Never>] = [:]
    @ObservationIgnored var manualChoicesChangedDuringRestore = false
    @ObservationIgnored var isApplyingRestoredChoices = false

    var developPhase: DevelopPhase = .idle {
        didSet { films?.isDevelopRunning = isDeveloping }
    }
    var lastDevelop: DevelopReport?
    var stoppedAgentDevelop: AgentDevelopResume?
    var developedFrames: [URL: DevelopedFrame] = [:]
    var developOutcomes: [URL: RollDeveloper.Outcome] = [:]
    var areIssuesDismissed = false
    var dismissedUnreadable: [URL]?
    var isIssueDetailsShown = false
    var chosenDevelopFolder: DevelopFolder?
    var trashedDevelopFolder: String?
    var quickDevelop: QuickDevelop? {
        didSet {
            let isUp = quickDevelop != nil
            if isUp != isAskingToDevelop { isAskingToDevelop = isUp }
        }
    }
    var agentDevelopQuestion: AgentDevelopQuestion?
    private(set) var isAskingToDevelop = false
    var isSheetShown: Bool { isLocalSheetShown || isAgentQuestionShown }
    var isLocalSheetShown: Bool {
        isAskingToDevelop || isShowingModelPack || onboarding.isPresented || stockImportSource != nil || stockBuilder != nil
            || presetPresentation != nil || merging.session != nil
    }
    var isShowingModelPack: Bool { maskModels.isShown || removeModel.isShown }
    @ObservationIgnored var maskModelStagingSweep: Task<Void, Never>?
    @ObservationIgnored var maskModelRemovalTask: Task<Void, Never>?
    @ObservationIgnored var removeModelStagingSweep: Task<Void, Never>?
    @ObservationIgnored var removeModelRemovalTask: Task<Void, Never>?
    var importSettings = ImportSettings(defaults: .standard) {
        didSet {
            importSettings.save(to: .standard)
            importSettingsChanged(from: oldValue)
        }
    }
    var importSession = ImportSession.idle {
        didSet {
            if workspacePage != .roll {
                endInspectorInteraction()
                if quickDevelop != nil { quickDevelop = nil }
                endMerge()
            }
        }
    }
    var importsFolder = false
    var importLookupFrameCount: Int?
    var isRecordingImport = false
    @ObservationIgnored var importTask: Task<Void, Never>?
    @ObservationIgnored var importRun = 0
    @ObservationIgnored var resolveImportRoll: @Sendable (BookmarkStore.LibraryRoll) -> URL?
    @ObservationIgnored var rollsForgottenDuringImportLookup: [UUID: ImportHistoryStore.RollRemoval] = [:]
    @ObservationIgnored var importEjectTarget: ImportEjectTarget?
    @ObservationIgnored var importSourceVolume: (URL) -> URL? = { RollModel.ejectableVolume(of: $0) }
    @ObservationIgnored var importVolumeID: @Sendable (URL) -> String? = {
        ImportEjectTarget.volumeID(at: $0)
    }
    @ObservationIgnored var ejectVolume: @Sendable (URL) throws -> Void = {
        try NSWorkspace.shared.unmountAndEjectDevice(at: $0)
    }
    @ObservationIgnored let importThumbnails = ThumbnailLoader(costLimit: 128 << 20, largeCostLimit: 0)
    @ObservationIgnored var keeperCopy: CopyKeepers = { try await KeeperCopy.run($0, to: $1, progress: $2) }
    @ObservationIgnored var folderKeeperCopy: CopyKeepers = { try await KeeperCopy.run($0, to: $1, allowsRawsVolume: true, progress: $2) }
    var output = RollModel.savedOutput() {
        didSet {
            saveOutput()
            var others = output
            others.quality = oldValue.quality
            if others == oldValue {
                if developPhase == .done { developPhase = .idle }
            } else {
                settingsChanged()
            }
        }
    }
    var frameMove: String?
    @ObservationIgnored var frameMoveTask: Task<Void, Never>?
    @ObservationIgnored var movingFrames: Set<URL> = []
    @ObservationIgnored var changeableRoll: (folder: URL, allows: Bool, path: String)?
    @ObservationIgnored var askAboutRemovingFrames: @MainActor (FrameRemoval) -> Bool = FrameRemoval.alert
    @ObservationIgnored var askForNewRollName: @MainActor (String) -> String? = RollModel.askNewRollName
    @ObservationIgnored var trashFrames: @Sendable ([URL]) -> [FrameFiles.Outcome] = { FrameFiles.trash($0) }
    @ObservationIgnored var moveFrameFiles: @Sendable ([URL], URL) -> [FrameFiles.Outcome] = { FrameFiles.move($0, into: $1) }
    let merging = MergeState()
    @ObservationIgnored var chosenDevelop: Set<URL>?
    @ObservationIgnored let developMemory: DevelopMemorySettings
    @ObservationIgnored var developer: RollDeveloper?
    @ObservationIgnored var stockArchive: StockArchive?
    @ObservationIgnored private var archivedBaselineStocks: [String: Stock?] = [:]
    @ObservationIgnored var developTask: Task<Void, Never>?
    var developTrimGeneration = 0
    private(set) var isFrameOpen = false {
        didSet {
            if isFrameOpen != oldValue { stockPreview = nil }
            if !isFrameOpen {
                endInspectorInteraction()
                if inspectorNavigation.destination != nil { inspectorNavigation.clearDestination() }
                maskEditor.reset()
                if remove.frame != nil { removeTabHidden() }
                if isSheetScrolledSinceClose { isSheetScrolledSinceClose = false }
            }
        }
    }
    @ObservationIgnored weak var sheetGrid: SheetGridController?
    private(set) var isSheetScrolledSinceClose = false
    @ObservationIgnored var lastFrameStep: CFTimeInterval = 0
    @ObservationIgnored var framePictureShown: (frame: URL, image: CGImage)?
    @ObservationIgnored let frameSurround = FrameSurroundController()
    var isComparing = false
    var isNeutralShown = false
    @ObservationIgnored var frameLayout: FrameLayout?
    var frameNativeSize: FrameNativeSize?
    var frameZoom = FrameZoom()
    @ObservationIgnored var frameZoomRoom: FrameZoom.Room?
    private(set) var travel = 1
    @ObservationIgnored var stockDigests: [String]
    var stockNames: [String]
    var stockAfterLines: [String?]
    var stockVersion = 0
    var missingRollStockID: String?
    var missingRollStockName: String?
    var isMissingStockNoticeDismissed = false
    @ObservationIgnored private let bundledStocksDirectory: URL?
    @ObservationIgnored private let includeMonochromeStocks: Bool
    @ObservationIgnored let userStocksDirectory: URL?

    @ObservationIgnored let thumbnails = ThumbnailLoader()
    @ObservationIgnored var cellPixelSizes: Set<Int> = []
    @ObservationIgnored let films: FilmPreviews?
    @ObservationIgnored private var accessedFolder: URL?
    @ObservationIgnored private var opening: OpenRequest?
    var isOpeningRoll: Bool { opening != nil }

    var cards: [Card] = []
    var importedCards: Set<String> = []
    @ObservationIgnored var dismissedCards: Set<String> = []
    @ObservationIgnored var volumeObservers: [NSObjectProtocol] = []
    var recents: [BookmarkStore.Recent] = []
    @ObservationIgnored let bookmarks: BookmarkStore
    @ObservationIgnored let importHistory: ImportHistoryStore
    @ObservationIgnored var librarySearch = RollSearchIndex()
    @ObservationIgnored var rollRestorations: [UUID: Task<Void, Never>] = [:]
    var library: [BookmarkStore.LibraryRoll] = []
    var rollCovers: [UUID: [RollCoverStore.Cover]] = [:]
    var unavailableRolls: Set<UUID> = []
    @ObservationIgnored var libraryAvailabilityTask: Task<Void, Never>?
    @ObservationIgnored var coverReads: Set<UUID> = []
    @ObservationIgnored var pendingCoverScans: [() -> Void] = []
    @ObservationIgnored var activeCoverScans = 0
    @ObservationIgnored var libraryCoverPreparation: Task<[Task<Void, Never>], Never>?
    @ObservationIgnored var libraryCoverReader: @Sendable (URL) -> RollCoverStore.Read? = { RollCoverStore.read($0) }
    @ObservationIgnored let coverStore: RollCoverStore
    var isImportSourceShown = false
    var drives: [ImportDrive] = []
    var importNotice: ImportNotice?
    var importCovers: [CGImage] = []
    var importPendingRolls: [PendingImportRoll] = []
    var renamingRoll: UUID?
    @ObservationIgnored let recipeLibrary: URL
    @ObservationIgnored var accessedDestination: URL?

    private static let log = Logger(subsystem: "camera.argent.Argent", category: "stocks")

    init(bookmarks: BookmarkStore = BookmarkStore(), importHistory: ImportHistoryStore? = nil,
         stocksDirectory: URL? = nil,
         userStocksDirectory: URL? = nil, decisions: AutoDecisionStore = AutoDecisionStore(),
         flagStore: FlagStore = FlagStore(), recipeLibrary: URL = RecipeStore.defaultLibrary,
         previewCache: URL = LinearDiskCache.defaultFolder, digestsFile: URL? = SourceDigests.defaultFile,
         developMemory: DevelopMemorySettings = .shared,
         presetStore: PresetStore = PresetStore(folder: PresetStore.defaultFolder),
         onboarding: OnboardingController = OnboardingController()) {
        self.bookmarks = bookmarks
        resolveImportRoll = bookmarks.folderResolver
        self.importHistory = importHistory ?? ImportHistoryStore(
            file: ProcessInfo.isRunningTests
                ? bookmarks.file.deletingLastPathComponent().appendingPathComponent("ImportHistory.json")
                : ImportHistoryStore.defaultFile
        )
        self.onboarding = onboarding
        coverStore = RollCoverStore(folder: previewCache.deletingLastPathComponent().appendingPathComponent("Roll Covers", isDirectory: true))
        self.decisions = decisions
        self.flagStore = flagStore
        self.recipeLibrary = recipeLibrary
        self.developMemory = developMemory
        self.presetStore = presetStore
        let directory = stocksDirectory ?? Self.stocksDirectory()
        let resolvedUserStocks = userStocksDirectory
            ?? (stocksDirectory == nil && !ProcessInfo.isRunningTests ? UserStockStore.defaultFolder : nil)
        self.bundledStocksDirectory = directory
        self.includeMonochromeStocks = stocksDirectory == nil
        self.userStocksDirectory = resolvedUserStocks
        let library = directory.map {
            StockLibrary.load(from: $0, userDirectory: resolvedUserStocks, includeMonochrome: stocksDirectory == nil)
        }
        for failure in library?.failures ?? [] {
            Self.log.error("stock \(failure.folder, privacy: .public) not loaded: \(failure.reason, privacy: .public)")
        }
        let stocks = library?.stocks ?? []
        var films: FilmPreviews?
        do {
            films = stocks.isEmpty ? nil : try FilmPreviews(stocks: stocks, diskCache: LinearDiskCache(folder: previewCache),
                                                             patches: PatchStore(library: recipeLibrary).source(),
                                                             learnedDecodeTile: developMemory.resolvedLearnedDecodeTile())
            if let digestsFile { SourceDigests.shared.persist(to: digestsFile) }
        } catch {
            Self.log.error("film previews unavailable: \(String(describing: error), privacy: .public)")
        }
        if stocks.isEmpty { Self.log.error("no stocks found; the sheet shows embedded previews only") }
        let maskSeeds = StoredMaskSeeds(store: MaskRasterStore(library: recipeLibrary))
        films?.maskSeeds = maskSeeds
        self.films = films
        self.stockDigests = films?.stockDigests ?? stocks.map(\.digest)
        self.stockNames = films?.stocks.map(\.displayName) ?? []
        self.stockIndex = films?.stocks.firstIndex(where: { $0.id == "kodak-portra-400" }) ?? 0
        self.stockAfterLines = films?.stocks.map(\.afterLine) ?? []
        recents = bookmarks.recents
        self.library = bookmarks.rolls
        maskEditor.model = self
        smartMasks.makeInference = { [weak self] in self?.makeMaskInference() }
        let modelsFolder = downloadedModelsFolder
        maskModels.folder = { modelsFolder }
        maskModels.beforeStart = { [weak self] in
            await self?.maskModelStagingSweep?.value
            await self?.maskModelRemovalTask?.value
        }
        maskModels.installer = { [weak self] pack, folder, step in
            try await pack.install(into: folder, step: step) { place in
                let inference = await MainActor.run { self?.smartMasks.queue }
                if let inference {
                    try await inference.serialized(place)
                } else {
                    try place()
                }
            }
        }
        maskModels.onInstalled = { [weak self] in self?.smartMasks.modelsChanged() }
        removeModel.folder = { modelsFolder }
        removeModel.beforeStart = { [weak self] in
            await self?.removeModelStagingSweep?.value
            await self?.removeModelRemovalTask?.value
        }
        removeModel.onInstalled = { [weak self] in self?.removeModelChanged() }
        removalRuns.makeSteps = { [weak self] in self?.makeRemovalSteps() }
        (maskEditor.overlay.field as? MaskSeedCoverage)?.seeds = maskSeeds
        (maskEditor.overlay.field as? MaskSeedCoverage)?.refined = films
        maskEditor.pinSeeds.load = { try? maskSeeds.seed(for: $0) }
        if let films {
            developMemory.onChoiceChange { [weak self, weak films] in
                guard let self, let films else { return false }
                films.learnedDecodeTile = self.developMemory.resolvedLearnedDecodeTile()
                return true
            }
        }
        followSelectionFlag()
        followMergeFacts()
        followMenuState()
    }

    private static func stocksDirectory() -> URL? {
        if let bundled = Bundle.main.resourceURL?.appendingPathComponent("Stocks"),
           FileManager.default.fileExists(atPath: bundled.path) { return bundled }
        return ProcessInfo.processInfo.environment["ARGENT_STOCKS"].map { URL(fileURLWithPath: $0) }
    }

    var stockName: String? { stockNames[safe: stockIndex] }

    func selectStock(_ index: Int) {
        guard let stock = installedStocks[safe: index] else { return }
        stockPreview = nil
        if let frame = shownFrame {
            setFrameLook(for: frame, stockID: stock.id)
        } else if let folder = roll?.folder {
            _ = try? setRollLook(for: folder, stockID: stock.id, actionName: "Stock")
        } else {
            stockIndex = index
        }
    }

    var userStockStore: UserStockStore? {
        userStocksDirectory.map { UserStockStore(folder: $0) }
    }

    var installedStocks: [Stock] {
        _ = stockVersion
        return films?.stocks ?? []
    }

    @discardableResult
    func reloadUserStocks() -> StockLibrary.LoadResult? {
        guard let directory = bundledStocksDirectory else { return nil }
        let previousActiveID = currentStock?.id
        let previousRollID = missingRollStockID ?? previousActiveID
        let previousRollName = missingRollStockName ?? currentStock?.displayName
        let previousDigests = Dictionary(uniqueKeysWithValues: zip(films?.stocks.map(\.id) ?? [], stockDigests))
        let library = StockLibrary.load(from: directory, userDirectory: userStocksDirectory,
                                        includeMonochrome: includeMonochromeStocks)
        for failure in library.failures {
            Self.log.error("stock \(failure.folder, privacy: .public) not loaded: \(failure.reason, privacy: .public)")
        }
        let stocks = library.stocks
        films?.reloadStocks(stocks)
        stockDigests = films?.stockDigests ?? stocks.map(\.digest)
        stockNames = films?.stocks.map(\.displayName) ?? []
        stockAfterLines = films?.stocks.map(\.afterLine) ?? []
        let nextIndex: Int
        if let previousRollID {
            if let index = films?.stocks.firstIndex(where: { $0.id == previousRollID }) {
                nextIndex = index
                missingRollStockID = nil
                missingRollStockName = nil
            } else {
                missingRollStockID = previousRollID
                missingRollStockName = previousRollName
                isMissingStockNoticeDismissed = false
                nextIndex = films?.stocks.firstIndex(where: { $0.id == "argent-neutral" })
                    ?? films?.stocks.firstIndex(where: { $0.id == "kodak-portra-400" })
                    ?? 0
            }
        } else {
            nextIndex = min(stockIndex, max(0, stockNames.count - 1))
        }
        if nextIndex != stockIndex {
            isReindexingStocks = true
            stockIndex = nextIndex
            isReindexingStocks = false
        }
        let activeID = currentStock?.id
        let nextDigests = Dictionary(uniqueKeysWithValues: zip(stocks.map(\.id), stockDigests))
        let referencedIDs = Set(overrides.values.compactMap(\.stock)).union([previousRollID, activeID].compactMap { $0 })
        if previousActiveID != activeID || referencedIDs.contains(where: { previousDigests[$0] != nextDigests[$0] }) {
            settingsChanged()
        }
        stockPreview = nil
        stockVersion &+= 1
        return library
    }

    func applyRestoredRollStock(_ restored: RestoredRoll) {
        let kept = pendingRollLook ?? savedRollLook
        guard kept == nil, let id = restored.stockID else { return }
        applyRollStock(id, displayName: restored.stockDisplayName)
    }

    func recordRollLookEdit(_ fields: RollLook.Fields, undoing: Bool = false) -> RollLook.Fields {
        guard isRestoringManual, let edited = openingRollLook?.edited else { return [] }
        openingRollLook?.edited = undoing ? edited.subtracting(fields) : edited.union(fields)
        return fields.subtracting(edited)
    }

    func frameLookBeingRestored(_ url: URL) -> RestoringFrameLook? {
        guard isRestoringManual, openingRollLook != nil else { return nil }
        if let look = openingRollLook?.frames[url] { return look }
        let look = RestoringFrameLook()
        openingRollLook?.frames[url] = look
        return look
    }

    func restoreFrameLooks(for frames: [Frame], checked: [RecipeStore.Checked?]) {
        let sources = openingRollLook?.sources ?? [:]
        let recipes = zip(frames, checked).map { frame, checked in
            checked?.recipe ?? verifiedOpeningRecipe(for: frame, sources: sources)
        }
        let verified = RestoredRoll(frames: frames, recipes: recipes)
        var merged = overrides
        for (frame, recipe) in zip(frames, recipes) where recipe != nil {
            var own = verified.overrides[frame.url] ?? FrameControls()
            if let edit = openingRollLook?.frames[frame.url] {
                edit.verified = own
                own.take(edit.edited, from: frameControls(frame))
            }
            merged[frame.url] = own.isEmpty ? nil : own
        }
        if merged != overrides { overrides = merged }
    }

    private func finishRollLookRestore() {
        guard let opening = openingRollLook else { return }
        openingRollLook = nil
        guard opening.generation == manualGeneration else {
            pendingRollLook = nil
            return
        }
        if let winner = restoredRollLook(during: opening) {
            var look = winner.look
            rollLookUndoBase = look
            look.take(opening.edited, from: rollLook)
            _ = writeRollLook(look, adopting: opening.edited.isEmpty ? winner.editRevision : max(editRevision, winner.editRevision))
        } else if opening.edited.isEmpty {
            pendingRollLook = nil
        } else {
            _ = retryPendingRollLook()
        }
    }

    private func restoredRollLook(during opening: OpeningRollLook) -> SavedRollLook? {
        guard let roll, !manualRecipes.isEmpty else { return nil }
        let recipes = roll.frames.map { verifiedOpeningRecipe(for: $0, sources: opening.sources) }
        let restored = RestoredRoll(frames: roll.frames, recipes: recipes)
        guard let revision = restored.localChoicesEditRevision, opening.saved.map({ revision > $0.editRevision }) ?? true,
              let stockID = restored.stockID, let controls = restored.controls else { return nil }
        let look = RollLook(stockID: stockID, stockDisplayName: restored.stockDisplayName, controls: controls)
        return SavedRollLook(look: look, editRevision: revision)
    }

    private func verifiedOpeningRecipe(for frame: Frame, sources: [URL: SourceStamp]) -> Recipe? {
        guard let recipe = manualRecipes[frame.url], recipe.raw.sha256 != nil,
              let stamp = sources[frame.url], SourceStamp.of(frame.url) == stamp else { return nil }
        return recipe
    }

    private func applyRollStock(_ id: String, displayName: String?) {
        if let index = films?.stocks.firstIndex(where: { $0.id == id }) {
            missingRollStockID = nil
            missingRollStockName = nil
            stockIndex = index
        } else {
            missingRollStockID = id
            missingRollStockName = displayName
            isMissingStockNoticeDismissed = false
            stockIndex = fallbackRollStockIndex
        }
    }

    var fallbackRollStockIndex: Int {
        films?.stocks.firstIndex(where: { $0.id == "argent-neutral" })
            ?? films?.stocks.firstIndex(where: { $0.id == "kodak-portra-400" })
            ?? 0
    }

    func canChangeRollLook(for folder: URL) -> Bool {
        roll?.folder == folder && opening == nil && frameMove == nil
    }

    func writeRollLook(_ look: RollLook, adopting recipeRevision: UInt64? = nil) -> RollLookResult {
        let revision = recipeRevision ?? (editRevision &+ 1)
        editRevision = max(editRevision, revision)
        rollLookChangeCount &+= 1
        pendingRollLook = SavedRollLook(look: look, editRevision: revision)
        let result = retryPendingRollLook()
        applyRollLook(look)
        if recipeRevision == nil { settingsChanged() } else { autoControlsChanged() }
        return result
    }

    func retryPendingRollLook() -> RollLookResult {
        guard pendingRollLook != nil else { return .unchanged }
        guard !isRestoringManual else { return .pendingRestore }
        do {
            try flushPendingRollLook()
            return .saved
        } catch {
            message = error.localizedDescription
            return .saveFailed(error.localizedDescription)
        }
    }

    private func flushPendingRollLook() throws {
        guard !isRestoringManual, let look = pendingRollLook else { return }
        do {
            guard let rollLookFile else { throw CocoaError(.fileWriteUnknown) }
            try look.save(to: rollLookFile)
        } catch {
            throw RollLookSaveError(reason: error.localizedDescription)
        }
        savedRollLook = look
        pendingRollLook = nil
        if message?.hasPrefix("Could not save the roll's look: ") == true { message = nil }
    }

    private func applyRollLook(_ look: RollLook) {
        isReindexingStocks = true
        if let id = look.stockID { applyRollStock(id, displayName: look.stockDisplayName) }
        isReindexingStocks = false
        rollControls = look.controls
    }

    var missingRollStockReason: String? {
        guard let id = missingRollStockID else { return nil }
        let name = missingRollStockName ?? id
        let fallback = currentStock?.displayName ?? "Neutral"
        return "This roll's stock, \(name), is not installed; previewing with \(fallback). Choose another stock or reinstall \(name)."
    }

    var missingStockReasons: [String] {
        var reasons: [String] = []
        if let rollReason = missingRollStockReason { reasons.append(rollReason) }
        if let roll {
            for frame in roll.frames where overrides[frame.url]?.stock != nil {
                if let frameReason = unavailableStockReason(for: frame) {
                    reasons.append(frameReason)
                }
            }
        }
        return reasons
    }

    var missingStockNotice: String? {
        guard !isMissingStockNoticeDismissed else { return nil }
        if let id = missingRollStockID {
            let name = missingRollStockName ?? id
            return "Stock \"\(name)\" is not installed — previewing with \(currentStock?.displayName ?? "Neutral")"
        }
        if let roll {
            let count = roll.frames.count(where: { unavailableStockReason(for: $0) != nil })
            if count > 0 {
                return count == 1 ? "1 frame uses a stock that is not installed" : "\(count) frames use stocks that are not installed"
            }
        }
        return nil
    }

    var currentStock: Stock? { films?.stocks[safe: stockIndex] }

    var rollUsesOnlyMonochrome: Bool {
        Self.usesOnlyMonochrome(roll, defaultStock: currentStock, stockForFrame: stock(for:))
    }

    static func usesOnlyMonochrome(_ roll: Roll?, defaultStock: Stock?, stockForFrame: (Frame) -> Stock?) -> Bool {
        guard let roll, !roll.frames.isEmpty else { return defaultStock?.monochrome != nil }
        return roll.frames.allSatisfy { stockForFrame($0)?.monochrome != nil }
    }

    var shownStockIndex: Int { shownFrame.map(stockIndex(for:)) ?? stockIndex }
    var shownStock: Stock? { installedStocks[safe: shownStockIndex] }
    var shownStockName: String? { stockNames[safe: shownStockIndex] }

    func stockIndex(for frame: Frame) -> Int { stockIndex(own: overrides[frame.url]) }

    func stockIndex(own: FrameControls?) -> Int {
        guard let id = own?.stock, let index = films?.stocks.firstIndex(where: { $0.id == id }) else { return stockIndex }
        return index
    }

    func stock(for frame: Frame) -> Stock? { films?.stocks[safe: stockIndex(for: frame)] }

    func unavailableStockReason(for frame: Frame) -> String? {
        if let id = overrides[frame.url]?.stock {
            guard let films, !films.stocks.contains(where: { $0.id == id }) else { return nil }
            let recorded = manualRecipes[frame.url]?.stock
            let name = recorded?.id == id ? recorded?.displayName ?? id : id
            return "\(frame.name): its own stock, \(name), is not installed; choose another stock for it, or make it follow the roll"
        }
        if let id = missingRollStockID {
            let name = missingRollStockName ?? id
            return "\(frame.name): the roll's stock, \(name), is not installed; choose another stock for the roll or reinstall \(name)"
        }
        return nil
    }

    func stockName(for frame: Frame) -> String? { stockNames[safe: stockIndex(for: frame)] }

    func sharedStockIndex(of frames: [Frame]) -> Int {
        let stocks = Set(frames.map(stockIndex(for:)))
        return stocks.count == 1 ? stocks.first ?? stockIndex : stockIndex
    }

    func grain(for frame: Frame) -> OutputSettings.Grain { overrides[frame.url]?.grain ?? output.grain }

    func hasOwnStock(_ frame: Frame) -> Bool { overrides[frame.url]?.stock != nil }

    func setStock(_ index: Int?, for frame: Frame) {
        setFrameLook(for: frame, stockID: index.flatMap { films?.stocks[safe: $0]?.id })
    }

    func setGrain(_ grain: OutputSettings.Grain?, for frame: Frame) {
        var own = frameControls(frame)
        own.setGrain(grain, roll: output.grain)
        setFrameLook(own.grain, for: frame, at: \.grain, actionName: "Grain")
    }

    func halation(for frame: Frame) -> Int { overrides[frame.url]?.halation ?? output.halation }

    func setHalation(_ halation: Int?, for frame: Frame) {
        var own = frameControls(frame)
        own.setHalation(halation, roll: output.halation)
        setFrameLook(own.halation, for: frame, at: \.halation, actionName: "Halation")
    }

    enum HalationTarget: Equatable {
        case roll
        case frame(URL)
    }

    struct PrintedHalation: Equatable {
        let target: HalationTarget
        var value: Int
    }

    private(set) var printedHalation: PrintedHalation?
    @ObservationIgnored private(set) var halationAdjusting: HalationTarget?

    func beginHalationAdjusting(for frame: Frame?) {
        suspendHalationAdjusting(writing: true)
        halationAdjusting = frame.map { .frame($0.url) } ?? .roll
    }

    func moveHalation(_ value: Int, for frame: Frame?) {
        let range = OutputSettings.halationRange, target = frame.map { HalationTarget.frame($0.url) } ?? .roll
        let value = min(max(value, range.lowerBound), range.upperBound)
        guard halationAdjusting == target else {
            writeHalation(value, to: target)
            return
        }
        let moved = PrintedHalation(target: target, value: value)
        if printedHalation != moved { printedHalation = moved }
    }

    func endHalationAdjusting() { suspendHalationAdjusting(writing: true) }

    func suspendHalationAdjusting(writing: Bool) {
        let moved = printedHalation
        halationAdjusting = nil
        if moved != nil { printedHalation = nil }
        if writing, let moved { writeHalation(moved.value, to: moved.target) }
    }

    private func writeHalation(_ value: Int, to target: HalationTarget) {
        switch target {
        case .roll:
            setRollHalation(value)
        case .frame(let url):
            guard let frame = roll?.frames.first(where: { $0.url == url }) else { return }
            setHalation(value, for: frame)
        }
    }

    func controls(for frame: Frame) -> RollControls { overrides[frame.url]?.applied(to: controls) ?? controls }

    func frameControls(_ frame: Frame) -> FrameControls { overrides[frame.url] ?? FrameControls() }

    func isOverridden(_ frame: Frame) -> Bool { overrides[frame.url] != nil }

    func hasFrameEdits(_ frame: Frame) -> Bool { isOverridden(frame) || hasManualAdjustments(frame) }

    func setRatedAt(_ ratedAt: RollControls.RatedAt?, for frame: Frame) {
        var own = frameControls(frame)
        own.setRatedAt(ratedAt, roll: controls)
        setFrameLook(own.ratedAt, for: frame, at: \.ratedAt, actionName: "Rated at", clearsSceneColorMatch: true)
    }

    func setLabBalance(_ labBalance: RollControls.LabBalance?, for frame: Frame) {
        var own = frameControls(frame)
        own.setLabBalance(labBalance, roll: controls)
        setFrameLook(own.labBalance, for: frame, at: \.labBalance, actionName: "Lab balance", clearsSceneColorMatch: true)
    }

    func setRestoredFrameControls(_ own: FrameControls, url: URL) { overrides[url] = own.isEmpty ? nil : own }

    func clearOverrides(for frame: Frame) {
        if halationAdjusting == .frame(frame.url) { suspendHalationAdjusting(writing: false) }
        setFrameLook(FrameControls(), for: frame, at: \.self, actionName: "Same as Roll")
    }

    func settings(for frame: Frame, stock: Int) -> DevelopSettings {
        settings(for: frame, stock: stock, manual: manualEdits[frame.url])
    }

    func automaticSettings(for frame: Frame, stock: Int) -> DevelopSettings {
        settings(for: frame, stock: stock, manual: manualEdits[frame.url]?.startingPointForComparison)
    }

    func printSettings(for frame: Frame, stock: Int) -> DevelopSettings {
        var settings = settings(for: frame, stock: stock, manual: printedEdit(for: frame))
        if let moved = printedHalation, moved.target == .frame(frame.url), settings.halation {
            settings.halationAmount = OutputSettings.halationAmount(moved.value)
        }
        return settings
    }

    func printedEdit(for frame: Frame) -> ManualEdit? {
        let light = printedLight.flatMap { $0.frame == frame.url ? $0.values : nil }
        let shape = maskEditor.printed.flatMap { $0.frame == frame.url ? $0 : nil }
        let values = maskEditor.printedValues.flatMap { $0.frame == frame.url ? $0 : nil }
        guard light != nil || shape != nil || values != nil, var edit = manualEdits[frame.url] else { return manualEdits[frame.url] }
        if let light { edit.adjustments = edit.adjustments.setting(.sliders, from: light) }
        var set = edit.adjustments.masks
        if let shape, var mask = set.masks.first(where: { $0.id == shape.mask }), mask.components.indices.contains(shape.component) {
            mask.components[shape.component].shape = shape.shape
            if let replaced = try? set.replacing(mask) { set = replaced }
        }
        if let values, var mask = set.masks.first(where: { $0.id == values.mask }) {
            mask.amount = values.amount
            mask.adjustments = values.adjustments
            mask.balance = values.balance
            if let replaced = try? set.replacing(mask) { set = replaced }
        }
        if set != edit.adjustments.masks { edit.adjustments = edit.adjustments.settingMasks(set) }
        return edit == manualEdits[frame.url] ? manualEdits[frame.url] : edit
    }

    struct PrintedLight: Equatable {
        let frame: URL
        let source: SourceStamp
        let session: UUID
        var values: ManualAdjustments
    }

    struct RestingCropMemo {
        let turn: GeometrySettings
        let width: Int
        let height: Int
        let crop: GeometrySettings.CropRect
    }
    @ObservationIgnored var restingCropMemo: RestingCropMemo?

    var printedLight: PrintedLight? {
        guard let bufferedLight, bufferedLight.session == manualGeneration,
              bufferedLight.source == manualReadySources[bufferedLight.frame]?.source else { return nil }
        return bufferedLight
    }
    private var bufferedLight: PrintedLight?
    @ObservationIgnored private(set) var lightAdjusting: URL?
    private(set) var lightGestureGeneration = 0

    func endInspectorInteraction() {
        clearCropSession()
        if let url = lightAdjusting, let frame = selectedFrame, frame.url == url { endLightAdjusting(for: frame) }
        histogramZone = nil
        curveGraphFocusRequest = nil
    }

    private func clearCropSession() {
        cropEditor.canvas?.cancelDrag()
        cropEditor.reset()
        films?.clearCropSession()
    }

    func beginLightAdjusting(for frame: Frame) {
        guard !isScanning, !isQuitting else { return }
        beginManualGesture(for: frame)
        lightAdjusting = frame.url
    }

    func moveLight(_ slider: ManualAdjustments.Slider, to value: Float, for frame: Frame) {
        guard lightAdjusting == frame.url, manualGestures[frame.url] != nil, let edit = manualEdits[frame.url] else {
            if let values = try? manualAdjustments(for: frame).setting(slider, to: value) { setManualAdjustments(values, for: frame) }
            return
        }
        let current = printedLight.flatMap { $0.frame == frame.url ? $0.values : nil } ?? edit.adjustments
        guard canAdjust(frame), let source = manualReadySources[frame.url]?.source,
              let values = try? current.setting(slider, to: value) else { return }
        let moved = PrintedLight(frame: frame.url, source: source, session: manualGeneration, values: values)
        if bufferedLight != moved { bufferedLight = moved }
    }

    func moveGeometry(_ geometry: GeometrySettings, for frame: Frame) {
        guard lightAdjusting == frame.url, manualGestures[frame.url] != nil, let edit = manualEdits[frame.url] else {
            setManualAdjustments(manualAdjustments(for: frame).settingGeometry(geometry), for: frame)
            return
        }
        let current = printedLight.flatMap { $0.frame == frame.url ? $0.values : nil } ?? edit.adjustments
        guard canAdjust(frame), let source = manualReadySources[frame.url]?.source else { return }
        let moved = PrintedLight(frame: frame.url, source: source, session: manualGeneration, values: current.settingGeometry(geometry))
        if bufferedLight != moved { bufferedLight = moved }
    }

    func endLightAdjusting(for frame: Frame, actionName: String = "Adjust Frame") {
        if lightAdjusting == frame.url { lightAdjusting = nil }
        endManualGesture(for: frame, actionName: actionName)
    }

    func suspendLightAdjusting(on frames: Set<URL>, writing: Bool = true) -> URL? {
        guard let url = lightAdjusting, frames.contains(url), let frame = roll?.frames.first(where: { $0.url == url }) else { return nil }
        lightAdjusting = nil
        if writing { endManualGesture(for: frame) } else { cancelManualGesture(for: frame) }
        lightGestureGeneration += 1
        return url
    }

    func resumeLightAdjusting(on url: URL?) {
        guard let url, let frame = roll?.frames.first(where: { $0.url == url }), canAdjust(frame) else { return }
        beginLightAdjusting(for: frame)
    }

    func takePrintedLight(for frame: Frame, writing: Bool) {
        if lightAdjusting == frame.url { lightAdjusting = nil }
        guard bufferedLight?.frame == frame.url else { return }
        if writing {
            guard let printed = printedLight, let edit = manualEdits[frame.url],
                  setManualAdjustments(edit.adjustments.setting(.sliders, from: printed.values), for: frame,
                                       finishingLightGesture: true) else { return }
        }
        bufferedLight = nil
    }

    private func settings(for frame: Frame, stock: Int, manual: ManualEdit?) -> DevelopSettings {
        guard let films, films.stocks.indices.contains(stock) else { return DevelopSettings() }
        return settings(for: frame, stock: films.stocks[stock], digest: stockDigests[stock], manual: manual,
                        recordedRender: manualRecipes[frame.url]?.render)
    }

    func draftSettings(for frame: Frame, stock: Stock) -> DevelopSettings {
        settings(for: frame, stock: stock, digest: stock.digest, manual: manualEdits[frame.url], recordedRender: nil)
    }

    func archivedBaselineStock(for edit: ManualEdit?, installed stock: Stock, digest: String) -> (Stock, String) {
        guard let baseline = edit?.baseline,
              baseline.stockID == stock.id, baseline.stockDigest != digest else { return (stock, digest) }
        let key = "\(baseline.stockID):\(baseline.stockDigest)"
        if let cached = archivedBaselineStocks[key] {
            return cached.map { ($0, baseline.stockDigest) } ?? (stock, digest)
        }
        let archive = stockArchive ?? StockArchive.inferred(from: films?.stocks ?? [])
        let found = archive.revision(id: baseline.stockID, digest: baseline.stockDigest)
        archivedBaselineStocks[key] = found
        return found.map { ($0, baseline.stockDigest) } ?? (stock, digest)
    }

    func previewStock(for frame: Frame, stock index: Int) -> (stock: Stock, digest: String)? {
        guard let installed = films?.stocks[safe: index], stockDigests.indices.contains(index) else { return nil }
        let installedDigest = stockDigests[index]
        let (resolved, digest) = archivedBaselineStock(for: manualEdits[frame.url], installed: installed, digest: installedDigest)
        return digest == installedDigest ? nil : (resolved, digest)
    }

    func settings(for frame: Frame, stock: Stock, digest: String, manual: ManualEdit?,
                  recordedRender: Recipe.Render?) -> DevelopSettings {
        var settings = resolvedSettings(for: frame, stock: stock, digest: digest, manual: manual, recordedRender: recordedRender)
        settings.outputGamut = outputGamut(for: frame)
        return settings
    }

    func outputGamut(for frame: Frame) -> OutputGamut {
        Recipe.outputGamut(of: manualRecipes[frame.url])
    }

    private func resolvedSettings(for frame: Frame, stock: Stock, digest: String, manual: ManualEdit?,
                                  recordedRender: Recipe.Render?) -> DevelopSettings {
        let (resolvedStock, resolvedDigest) = archivedBaselineStock(for: manual, installed: stock, digest: digest)
        let aim = printAim(for: frame, stock: resolvedStock, digest: resolvedDigest)
        do {
            return try DevelopmentResolver.resolve(stock: resolvedStock, stockDigest: resolvedDigest,
                controls: controls(for: frame), aim: aim, manual: Self.printable(manual),
                grain: grain(for: frame).amount, halation: OutputSettings.halationAmount(halation(for: frame)),
                grainSeed: frame.grainSeed, sharpen: true)
        } catch {
            if let recordedRender { return recordedRender.settings }
        }
        var settings = controls(for: frame).settings(for: stock, aim: aim)
        settings.grain = grain(for: frame).amount
        settings.grainSeed = frame.grainSeed
        settings.halation = stock.halation != nil
        settings.halationAmount = settings.halation ? OutputSettings.halationAmount(halation(for: frame)) : 1
        settings.sharpen = true
        return settings
    }

    func printAim(for frame: Frame) -> PrintAim {
        guard let stock = stock(for: frame) else { return printAims[frame.url] ?? PrintAim() }
        return printAim(for: frame, stock: stock, digest: stockDigests[stockIndex(for: frame)])
    }

    private func printAim(for frame: Frame, stock: Stock, digest: String) -> PrintAim {
        applyingSceneColorMatch(printAims[frame.url] ?? PrintAim(), for: frame, own: frameControls(frame),
                                stock: stock, digest: digest)
    }

    func applyingSceneColorMatch(_ aim: PrintAim, for frame: Frame, own: FrameControls,
                                 stock: Stock? = nil, digest: String? = nil) -> PrintAim {
        let index = stockIndex(own: own)
        guard own.sceneColorMatch != nil, let films,
              let resolvedStock = stock ?? films.stocks[safe: index],
              let resolvedDigest = digest ?? stockDigests[safe: index],
              let verified = manualReadySources[frame.url] ?? SourceDigests.shared.known(frame.url),
              verified.source == SourceStamp.of(frame.url) else { return aim }
        return own.matchingSceneColor(aim, stock: resolvedStock, digest: resolvedDigest, roll: controls,
            decoderVersion: films.decoderChoices.decoderVersion(for: frame), sha256: verified.sha256)
    }

    func analyzeRoll() {
        let previous = analysisTask
        previous?.cancel()
        guard let roll, films != nil else { return }
        let frames = roll.frames.filter { !isMeasured($0) }
        analysisTask = Task {
            if let previous { await previous.value }
            guard !Task.isCancelled else { return }
            await withTaskGroup(of: Void.self) { group in
                for frame in frames { group.addTask { await self.analyze(frame, priority: .low) } }
            }
        }
    }

    func analysis(for frame: Frame) -> ExposureAnalysis? { analyses[frame.url] }

    private func replaceAnalyses(_ analyses: [URL: ExposureAnalysis]) {
        self.analyses = analyses
        refreshAims()
    }

    func analyze(_ frame: Frame, priority: Operation.QueuePriority = .normal) async {
        guard !isMeasured(frame), let films else { return }
        let outcome = if let measureFrame { await measureFrame(frame) } else { await films.measure(frame, priority: priority) }
        guard !Task.isCancelled else { return }
        switch outcome {
        case .measured(let measured, let descriptor): record(measured, descriptor: descriptor, for: frame)
        case .failed(let source): recordFailure(at: source, for: frame)
        case .stopped: break
        }
    }

    func record(_ measured: FrameMeasurement, descriptor: SequenceDescriptor? = nil, for frame: Frame) {
        guard let roll, let index = roll.frames.firstIndex(where: { $0.url == frame.url }),
              SourceStamp.of(frame.url) == measured.source else { return }
        let sourceChanged = sourceVersions[frame.url] != measured.source
        if sourceChanged {
            guard let header = FrameHeaders.shared.current(frame, matching: measured.source) else { return }
            holdManualForChangedSource(frame.url)
            var frames = roll.frames
            frames[index] = header.frame.renumbered(frames[index].id)
            self.roll = roll.replacing(frames: frames)
            sourceVersions[frame.url] = header.source
            header.recordSources(in: &seenSources)
            refreshFlags([frame.url])
            forgetDecision(for: frame.url)
            analyses[frame.url] = nil
        }
        guard analyses[frame.url] == nil else { return }
        measuredFrom[frame.url] = measured.source
        if let descriptor { descriptors[frame.url] = descriptor }
        if measurementFailures[frame.url] != nil { measurementFailures[frame.url] = nil }
        analyses[frame.url] = measured.analysis
        measurementArrived(for: frame.url)
        if sourceChanged { settingsChanged() }
    }

    func recordRestored(_ restored: FrameMeasurement, for frame: Frame) {
        guard let current = analyses[frame.url] else {
            record(restored, for: frame)
            return
        }
        guard current != restored.analysis, measuredFrom[frame.url] == restored.source,
              SourceStamp.of(frame.url) == restored.source else { return }
        analyses[frame.url] = restored.analysis
        measurementArrived(for: frame.url)
    }

    @discardableResult
    func forgetChangedSources() -> Bool {
        guard let roll else { return false }
        var frames = roll.frames, versions = sourceVersions, seen = seenSources
        var changed = Set<URL>()
        for (index, frame) in frames.enumerated() {
            let sources = frame.sourceURLs.map { ($0, SourceStamp.of($0)) }
            guard sources.contains(where: { $0.1 != seen[$0.0] }) else { continue }
            let source = sources[0].1
            changed.insert(frame.url)
            for (url, stamp) in sources { seen[url] = stamp }
            if let header = FrameHeaders.shared.current(frame, matching: source) {
                frames[index] = header.frame
                versions[frame.url] = header.source
                header.recordSources(in: &seen)
            } else {
                versions[frame.url] = nil
            }
        }
        for url in analyses.keys where measuredFrom[url] == nil || measuredFrom[url] != seen[url] {
            changed.insert(url)
        }
        for (url, failure) in measurementFailures where failure.source != seen[url] { changed.insert(url) }
        guard !changed.isEmpty else { return false }
        var kept = analyses
        for url in changed {
            holdManualForChangedSource(url)
            kept[url] = nil
            measuredFrom[url] = nil
            forgetDecision(for: url)
        }
        self.roll = roll.replacing(frames: frames)
        sourceVersions = versions
        seenSources = seen
        clearMissingSourceSaveFailures()
        refreshFlags(changed)
        replaceAnalyses(kept)
        let onlyRemoved = changed.allSatisfy { seen[$0] == nil }
        if !onlyRemoved || !preserveDecisionAfterRemoving(changed) { unsettle() }
        settingsChanged()
        return true
    }

    func dropFrames(_ urls: Set<URL>) {
        guard let roll, roll.frames.contains(where: { urls.contains($0.url) }) else { return }
        quickDevelop = nil
        endMerge()
        if isFrameOpen { closeFrame() }
        let lead = selectedFrame, shown = shownFrames.filter { !urls.contains($0.url) }
        let next = lead.flatMap { lead in
            urls.contains(lead.url) ? shown.first { $0.id > lead.id } ?? shown.last { $0.id < lead.id } : lead
        }
        let frames = roll.frames.filter { !urls.contains($0.url) }.enumerated().map { $0.element.renumbered($0.offset) }
        let numbers = Dictionary(uniqueKeysWithValues: frames.map { ($0.url, $0.id) })
        let kept = preserveDecisionAfterRemoving(urls, dropping: true)
        var analyses = analyses, versions = sourceVersions, flags = flagged
        for url in urls {
            analyses[url] = nil
            versions[url] = nil
            flags[url] = nil
            measuredFrom[url] = nil
            seenSources[url] = nil
            forgetDecision(for: url)
            forgetManual(url)
            developedFrames[url] = nil
            developOutcomes[url] = nil
        }
        for frame in roll.frames where urls.contains(frame.url) {
            for member in frame.sourceURLs.dropFirst() { seenSources[member] = nil }
        }
        selectionAnchor = selectionAnchor.flatMap { anchor in roll.frames.indices.contains(anchor) ? numbers[roll.frames[anchor].url] : nil }
        self.roll = roll.replacing(frames: frames)
        sourceVersions = versions
        if flags != flagged {
            flagged = flags
            saveFlags()
        }
        replaceAnalyses(analyses)
        selection = next.flatMap { numbers[$0.url] }
        let own = overrides.filter { !urls.contains($0.key) }
        if own.count != overrides.count { overrides = own }
        if !kept { unsettle() }
        if developPhase == .done { developPhase = .idle }
    }

    @discardableResult
    func replaceFrames(_ leaving: Set<URL>, with arrivals: FrameArrivals, selecting chosen: URL? = nil) -> [Frame] {
        guard let roll else { return [] }
        let present = Set(roll.frames.map(\.url))
        let leaving = leaving.intersection(present)
        let arriving = arrivals.frames.filter { !present.contains($0.url) || leaving.contains($0.url) }
        guard !leaving.isEmpty || !arriving.isEmpty else { return [] }
        frameArrivals &+= 1
        quickDevelop = nil
        endMerge()
        if isFrameOpen { closeFrame() }
        let lead = selectedFrame, picked = selectedFrames.filter { !leaving.contains($0.url) }
        let shown = shownFrames.filter { !leaving.contains($0.url) }
        let next = lead.flatMap { lead in
            leaving.contains(lead.url) ? shown.first { $0.id > lead.id } ?? shown.last { $0.id < lead.id } : lead
        }
        let frames = RollScanner.inRollOrder(roll.frames.filter { !leaving.contains($0.url) } + arriving)
        let numbers = Dictionary(uniqueKeysWithValues: frames.map { ($0.url, $0.id) })
        let kept = leaving.isEmpty ? isBalanced : preserveDecisionAfterRemoving(leaving, dropping: true)
        var analyses = analyses, versions = sourceVersions, flags = flagged
        for url in leaving {
            analyses[url] = nil
            versions[url] = nil
            if let entry = flags.removeValue(forKey: url) { otherFlags.append(entry) }
            measuredFrom[url] = nil
            seenSources[url] = nil
            forgetDecision(for: url)
            forgetManual(url)
            developedFrames[url] = nil
            developOutcomes[url] = nil
        }
        for frame in roll.frames where leaving.contains(frame.url) {
            for member in frame.sourceURLs.dropFirst() { seenSources[member] = nil }
        }
        for frame in arriving { versions[frame.url] = arrivals.sources[frame.url] }
        for (url, stamp) in arrivals.seen { seenSources[url] = stamp }
        for frame in arriving {
            guard let analysis = arrivals.restored.analyses[frame.url], let source = arrivals.restored.sources[frame.url] else { continue }
            films?.seedAnalysis(analysis, for: frame, source: source)
            analyses[frame.url] = analysis
            measuredFrom[frame.url] = source
        }
        selectionAnchor = selectionAnchor.flatMap { anchor in roll.frames.indices.contains(anchor) ? numbers[roll.frames[anchor].url] : nil }
        self.roll = roll.replacing(frames: frames)
        sourceVersions = versions
        if flags != flagged { flagged = flags }
        refreshFlags(arriving.map(\.url))
        replaceAnalyses(analyses)
        if let chosen, let id = numbers[chosen] {
            selection = id
        } else if let next, let id = numbers[next.url] {
            let others = lead.map { leaving.contains($0.url) ? [] : picked.filter { $0.url != next.url } } ?? []
            changeSelection { selection in
                selection.selectAlone(id)
                guard !others.isEmpty else { return }
                selection.selectAlone(numbers[others[0].url])
                for frame in others.dropFirst() { if let other = numbers[frame.url] { selection.toggle(other, in: []) } }
                selection.toggle(id, in: [])
            }
        } else {
            selection = nil
        }
        let arrived = Set(arriving.map(\.url))
        let own = overrides.filter { !leaving.contains($0.key) }
            .merging(arrivals.restored.overrides.filter { arrived.contains($0.key) }) { _, arriving in arriving }
        if own != overrides { overrides = own }
        if kept, !arriving.isEmpty {
            merging.admissions.formUnion(arriving.map(\.url))
            unsettle()
        } else if !kept || !arriving.isEmpty {
            merging.admissions = []
            unsettle()
        }
        if developPhase == .done { developPhase = .idle }
        return frames.filter { arrived.contains($0.url) }
    }

    func replaceBrokenMerges(_ broken: [BrokenMerge]) {
        guard let roll, roll.brokenMerges != broken else { return }
        self.roll = Roll(folder: roll.folder, frames: roll.frames, unreadable: roll.unreadable, brokenMerges: broken)
    }

    func sourceStamp(for frame: Frame) -> SourceStamp? { sourceVersions[frame.url] }

    func pictureSource(for frame: Frame) -> FrameSourceRequest {
        var request = FrameSourceRequest(frame: frame.url, source: sourceStamp(for: frame))
        if let merge = frame.merge {
            for member in merge.members {
                guard let stamp = seenSources[member.url] else {
                    request.source = nil
                    break
                }
                request.members[member.url] = stamp
            }
        }
        return request
    }

    private func watchSources() {
        sourceRefreshTask?.cancel()
        sourceRefreshTask = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
                guard let self, let roll = self.roll else { return }
                let urls = roll.frames.flatMap(\.sourceURLs), seen = self.seenSources
                let changed = await Task.detached(priority: .utility) {
                    urls.contains { SourceStamp.of($0) != seen[$0] }
                }.value
                guard !Task.isCancelled else { return }
                guard self.frameMove == nil else { continue }
                if changed, self.forgetChangedSources(), !self.isDeveloping { self.analyzeRoll() }
            }
        }
    }

    var selectedFrame: Frame? {
        guard let roll, let selection else { return nil }
        return roll.frames.indices.contains(selection) ? roll.frames[selection] : nil
    }

    /// Reads `folder` as a roll. A folder the sandbox reached through a drop or the open panel
    /// is security scoped; access is held until the next roll replaces it.
    func open(_ folder: URL, stock: StockImportSource? = nil, presets: [URL] = []) async {
        closeImport()
        let request = OpenRequest()
        opening?.supersede()
        opening = request
        defer {
            if stock != nil || !presets.isEmpty, !request.isSuperseded {
                openDocuments(stock: stock, presets: presets)
            }
        }
        message = nil
        let accessing = folder.startAccessingSecurityScopedResource()
        func isCurrent() -> Bool {
            guard opening === request else {
                if accessing { folder.stopAccessingSecurityScopedResource() }
                return false
            }
            return true
        }
        while let moving = frameMoveTask {
            await moving.value
            guard isCurrent() else { return }
        }
        isScanning = true
        let opened = await Task.detached(priority: .userInitiated) {
            let scanned = await RollScanner.scan(folder)
            var sources: [URL: SourceStamp] = [:]
            var seen: [URL: SourceStamp] = [:]
            let frames = scanned.frames.map { frame in
                for url in frame.sourceURLs { seen[url] = SourceStamp.of(url) }
                guard let header = FrameHeaders.shared.current(frame) else { return frame }
                sources[frame.url] = header.source
                header.recordSources(in: &seen)
                return header.frame
            }
            return (roll: scanned.replacing(frames: frames), sources: sources, seen: seen)
        }.value
        let roll = opened.roll
        guard isCurrent() else { return }
        guard !roll.frames.isEmpty else {
            // A folder that cannot be listed is not empty: macOS may have refused to let the app
            // read a card (docs/research/camera.md, section 4).
            let listable = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) != nil
            if accessing { folder.stopAccessingSecurityScopedResource() }
            opening = nil
            isScanning = false
            message = listable ? RollIssues.noFramesLine(folderName: folder.lastPathComponent, unreadable: roll.unreadable)
                : Self.mayNotReadText(folder.lastPathComponent)
            return
        }
        while let running = developTask {
            running.cancel()
            await running.value
            guard isCurrent() else { return }
            if developTask == running { developTask = nil }
        }
        let interrupted = manualRestoreTask == nil ? nil : analysisTask
        interrupted?.cancel()
        defer {
            if let interrupted, analysisTask == interrupted { analyzeRoll() }
        }
        var discarded = false
        saving: while true {
            do {
                try await flushManualSaves()
                try flushPendingRollLook()
                break saving
            } catch {
                guard isCurrent() else { return }
                message = "Could not save adjustments before opening another roll: \(error.localizedDescription)"
                switch askAboutUnsavedAdjustments(UnsavedAdjustments(error: error, keep: "Keep Current Roll Open",
                                                                     discard: "Open Without Saving")) {
                case .retry: retryManualSave()
                case .discard:
                    if let currentRoll = self.roll { await RecipeWriter.shared.discardPending(for: currentRoll.frames, library: recipeLibrary) }
                    discarded = true
                    break saving
                case .keep:
                    if accessing { folder.stopAccessingSecurityScopedResource() }
                    opening = nil
                    isScanning = false
                    return
                }
            }
        }
        guard isCurrent() else { return }
        if !discarded, !maskSeedUnsaved.isEmpty,
           askAboutUnsavableAdjustments(UnsavableAdjustments(frames: maskSeedUnsaved.count, proceed: "Open Anyway",
                                                             removals: isUnsavedForMissingPatches)) == .cancel {
            if accessing { folder.stopAccessingSecurityScopedResource() }
            opening = nil
            isScanning = false
            return
        }
        let frames = roll.frames, rollFolder = roll.folder, decisions = self.decisions, library = recipeLibrary
        let flagStore = self.flagStore, sources = opened.sources
        await decisionSave?.value
        await flagSave?.value
        let (restored, lookFile, savedLook, kept, flags) = await Task.detached(priority: .userInitiated) {
            let restored = RestoredRoll(frames: frames, checked: RecipeStore.checked(for: frames, library: library, check: .knownOnly,
                                                                                     stopped: { request.isSuperseded }))
            let lookFile = SavedRollLook.file(for: rollFolder, library: library)
            let savedLook = SavedRollLook.read(from: lookFile)
            let kept = decisions.record(for: rollFolder).map { record in
                (record, Dictionary(uniqueKeysWithValues: frames.map { ($0.url, AutoDecisions.Identity($0, stamp: SourceStamp.of($0.url))) }))
            }
            return (restored, lookFile, savedLook, kept, flagStore.stored(for: rollFolder))
        }.value
        guard isCurrent() else { return }
        let identities = Dictionary(uniqueKeysWithValues: frames.compactMap { frame in
            sources[frame.url].map { (frame.url, FlagRecord.Entry(frame, byteCount: Int($0.size))) }
        })
        install(roll, restored: restored, lookFile: lookFile, savedLook: savedLook, kept: kept,
                flags: (flags, identities), sources: opened.sources, seen: opened.seen,
                accessed: accessing ? folder : nil)
    }

    private func install(_ roll: Roll, restored: RestoredRoll, lookFile: URL, savedLook: SavedRollLook?,
                         kept: (AutoDecisions.Record, [URL: AutoDecisions.Identity])?,
                         flags: (FlagStore.Stored, [URL: FlagRecord.Entry]), sources: [URL: SourceStamp], seen: [URL: SourceStamp],
                         accessed: URL?) {
        opening = nil
        openingRollLook = nil
        rollLookUndoBase = nil
        stockPreview = nil
        clearManualSession()
        // Each start is matched by one stop, also when the same folder opens again.
        accessedFolder?.stopAccessingSecurityScopedResource()
        accessedFolder = accessed
        analysisTask?.cancel()
        analysisTask = nil
        resetAuto()
        thumbnails.removeAll()
        cellPixelSizes = []
        films?.removeAll()
        missingRollStockID = nil
        missingRollStockName = nil
        isMissingStockNoticeDismissed = false
        rollLookFile = lookFile
        savedRollLook = savedLook
        openingRollLook = OpeningRollLook(saved: savedLook, sources: seen, generation: manualGeneration)
        pendingRollLook = nil
        rollLookChangeCount = 0
        if let savedLook {
            editRevision = max(editRevision, savedLook.editRevision)
            applyRollLook(savedLook.look)
        } else {
            if let id = restored.stockID { applyRollStock(id, displayName: restored.stockDisplayName) }
            rollControls = restored.controls ?? RollControls()
        }
        overrides = restored.overrides
        for frame in roll.frames {
            if let analysis = restored.analyses[frame.url], let source = restored.sources[frame.url] {
                films?.seedAnalysis(analysis, for: frame, source: source)
            }
        }
        developPhase = .idle
        lastDevelop = nil
        stoppedAgentDevelop = nil
        developedFrames = [:]
        developOutcomes = [:]
        quickDevelop = nil
        endMerge()
        merging.arriving = [:]
        merging.offer = nil
        switch presetPresentation {
        case .save, .library: presetPresentation = nil
        case .builder, nil: break
        }
        areIssuesDismissed = false
        isIssueDetailsShown = false
        isFrameOpen = false
        frameSurround.reset()
        isComparing = false
        isSplitComparing = false
        developPageReturnsToFrame = false
        requestedPage = .roll
        isImportSourceShown = false
        if onboarding.isPresented { onboarding.complete() }
        frameZoom = FrameZoom()
        frameZoomRoom = nil
        message = nil
        flagFilter = .all
        selectionAnchor = nil
        self.roll = roll
        sourceVersions = sources
        seenSources = seen
        restoreFlags(flags.0, identities: flags.1)
        measuredFrom = restored.sources
        replaceAnalyses(restored.analyses)
        if let (record, identities) = kept {
            restoreDecision(record, identities: identities)
        }
        selection = roll.frames.first?.id
        isScanning = false
        noteRecent(roll)
        chosenDevelopFolder = restoredDevelopFolder(restored.destination, for: roll)
        analyzeRoll()
        watchSources()
        restoreManualSession(roll)
        for url in autoDecision?.failed ?? [] where analyses[url] != nil { measurementArrived(for: url) }
    }

    /// A roll is a folder or a card; loose files are refused rather than guessed at, because
    /// the sandbox grants the files and not the folder around them. Look and stock documents
    /// can be imported in the same batch. Returns whether an input was taken.
    @discardableResult
    func open(_ urls: [URL], requiresDocument: Bool = false) -> Bool {
        var folder: URL?
        var stock: StockImportSource?
        var presets: [URL] = []
        for url in urls {
            if isPresetFile(url) {
                presets.append(url)
            } else if let source = StockImportSource(url: url) {
                if stock == nil { stock = source }
            } else if folder == nil, (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
                folder = url
            }
        }
        let hasDocuments = stock != nil || !presets.isEmpty
        if requiresDocument, !hasDocuments { return false }
        if let folder {
            Task { await open(folder, stock: stock, presets: presets) }
            return true
        }
        if hasDocuments { return openDocuments(stock: stock, presets: presets) }
        closeImport()
        message = "Drop a folder or a card, not single files"
        return false
    }

    @discardableResult
    private func openDocuments(stock: StockImportSource?, presets: [URL]) -> Bool {
        let openedStock = stock.map { presentStockImport($0) } ?? false
        let importedPresets = openPresets(presets)
        return importedPresets || openedStock
    }

    func canChangeSize(by delta: Int) -> Bool {
        Metrics.thumbnailWidths.indices.contains(sizeStep + delta)
    }

    func changeSize(by delta: Int) {
        guard canChangeSize(by: delta) else { return }
        sizeStep += delta
    }

    func moveSelection(by offset: Int) {
        guard let target = shownFrame(from: selection, by: offset) else { return }
        selection = target
        if offset != 0 { travel = offset > 0 ? 1 : -1 }
    }

    func moveSelection(toLast last: Bool) {
        let shown = shownFrames
        guard let target = last ? shown.last : shown.first else { return }
        selection = target.id
        travel = last ? 1 : -1
    }

    var issuesLine: String? {
        guard let roll, !isDeveloping else { return nil }
        return RollIssues.line(unreadable: roll.unreadable.count, report: lastDevelop)
    }

    var isDeveloping: Bool {
        if case .developing = developPhase { return true }
        return false
    }

    var shownFrame: Frame? { isFrameOpen ? selectedFrame : nil }

    var isCropTabShown: Bool { workspacePage == .roll && shownFrame != nil && isAdjustmentsShown && openAdjustSection == .crop }

    /// `menuState` as the App's body reads it: a stored copy, set only when the menus would change
    /// (`followMenuState`). Reading `menuState` there observed the edit itself, so each write of a slider's
    /// or a handle's drag re-evaluated the App's body, and SwiftUI then rebuilt the window's root view and
    /// sized the whole window again: most of the main thread during a handle drag (measured, T9).
    private(set) var menus = MenuState()

    /// A file panel has the keyboard (`MenuState.isFilePanelKey`).
    private(set) var isFilePanelKey = false

    func followKeyWindow(_ window: NSWindow?) {
        // A panel's own sheet, such as New Folder, is still the panel's.
        var panel = window
        while let current = panel, !(current is NSSavePanel) { panel = current.sheetParent }
        if (panel != nil) != isFilePanelKey { isFilePanelKey = panel != nil }
    }

    /// Keeps `menus` equal to `menuState`: read once with observation, and again a turn after anything
    /// it read changes, since observation tells of a change before it is made.
    func followMenuState() {
        let state = withObservationTracking { menuState } onChange: { [weak self] in
            Task { @MainActor [weak self] in self?.followMenuState() }
        }
        if state != menus { menus = state }
    }

    var menuState: MenuState {
        let open = shownFrame, selected = selectionFlag
        let developing = isDeveloping
        let canManageStocks = canShowStockBuilder
        let appearance = AppearanceSettings.shared
        return MenuState(hasRoll: roll != nil, openFrame: open, rollUsesOnlyMonochrome: rollUsesOnlyMonochrome,
                         frameUsesMonochrome: shownStock?.monochrome != nil, frameIsOverridden: open.map(isOverridden) ?? false,
                         canResetManual: open.map(canResetManual) == true,
                         canSetDistortion: open.map(canSetDistortion) == true,
                         isDistortionOn: open.map { manualAdjustments(for: $0).lens.distortion.isOn } ?? false,
                         canResetLens: open.map { InspectorMenus.canReset(.lens, $0, model: self) } == true,
                         canResetGeometry: open.map { InspectorMenus.canReset(.geometry, $0, model: self) } == true,
                         canResetToOriginal: open.map(canStartFromOriginal) == true,
                         canOpenFrame: canOpenFrame,
                         canFlag: selected.isKnown && canChangeFlags, isFlagged: selected.isFlagged,
                         canShow: canChangeFilter, flagFilter: flagFilter,
                         stockIndex: shownStockIndex, canGrow: canChangeSize(by: 1), canShrink: canChangeSize(by: -1),
                         canDevelop: canDevelop, isDeveloping: developing,
                         canRebalance: canRebalance,
                         canReveal: !(lastDevelop?.files.isEmpty ?? true),
                         isStockPanelShown: isStockPanelShown, isSplitComparing: isSplitComparing, page: workspacePage,
                         recents: recents.map { MenuState.RecentItem(path: $0.path, name: $0.name) },
                         card: developing ? nil : latestCard.map(\.name), canImportCard: latestCard.map(canImport) == true,
                         canImportRoll: canShowImportSource,
                         canMask: open != nil, armedMaskTool: maskEditor.tool, hasSelectedMask: maskEditor.selection != nil,
                         hasMasks: open.map { !masks(for: $0).isEmpty } == true,
                         isMasksTabShown: open != nil && openAdjustSection == .masks && isAdjustmentsShown,
                         selectedComponent: maskEditor.selection?.component,
                         selectedSmartActions: open.flatMap { frame in selectedMask(for: frame).flatMap { smartStatus(of: $0, for: frame)?.actions } } ?? [],
                         showsRemoveTab: removalRuns.showsTab, isRemoveTabShown: isRemoveTabShown,
                         isCropTabShown: isCropTabShown,
                         canRemoveObject: open != nil && remove.frame == open?.url && removalRuns.canRemove,
                         canCancelRemoval: open.map { removalRuns.busyFrames.contains($0.url) } == true,
                         canCopyAdjustments: selected.canCopy, canPasteAdjustments: selected.canPaste,
                         canMatchSceneColor: selected.canMatchSceneColor, canClearSceneColorMatch: selected.canClearSceneColorMatch,
                         pasteOnlyParts: selected.pasteOnly,
                         canPasteToShown: canPasteToShownFrames, pasteToShownTitle: pasteToShownTitle,
                         canDevelopFrame: selected.canDevelopFrame, canShowRAW: selected.isSelected,
                         canShowDevelopedFile: selected.hasDevelopedFile,
                         isSeveralSelected: selected.isSeveral, canChangeFrames: selected.canChangeFrames,
                         moveTargets: moveTargets, isAskingToDevelop: isAskingToDevelop || isAgentQuestionShown || merging.session != nil,
                         isShowingMaskModels: isShowingModelPack,
                         isShowingOnboarding: onboarding.isPresented,
                         isFilePanelKey: isFilePanelKey,
                         isShowingStockImport: stockImportSource != nil,
                         isShowingStockBuilder: activeStockBuilder != nil,
                         isShowingPresetSheet: presetPresentation != nil,
                         canShowPresetLibrary: canShowPresetLibrary,
                         canImportStock: canManageStocks,
                         canEditStock: canManageStocks && shownStock?.isUserStock == true && shownStock?.hasSpec == true,
                         canExportStock: canManageStocks && shownStock?.isUserStock == true,
                         canCheckForUpdates: updates.canCheckForUpdates,
                         merge: merging.facts,
                         rollsLayout: appearance.rollsLayout,
                         showsFilmEdges: appearance.showsFilmEdges,
                         showsRollSources: appearance.showsRollSources)
    }

    var canOpenFrame: Bool { roll != nil && !isFrameOpen && frameMove == nil && (selectionFlag.isSelected || !shownFrames.isEmpty) }

    func finishWritesForQuit() async {
        endMerge()
        stopDevelop()
        let importing = importTask
        importing?.cancel()
        if let task = developTask { await task.value }
        await importing?.value
        if let task = frameMoveTask { await task.value }
        await decisionSave?.value
        await flagSave?.value
        await merging.declinedRead?.value
        await finishRollRestorations()
        let history = importHistory
        await Task.detached(priority: .utility) { history.flush() }.value
    }

    func saveAdjustmentsForQuit() async -> Bool {
        while true {
            let error: any Error
            do {
                try await flushManualSaves()
                let revision = editRevision
                let hasUnsaved = await RecipeWriter.shared.hasUnsavedAdjustments(library: recipeLibrary)
                guard revision == editRevision, manualGestures.isEmpty else { continue }
                try flushPendingRollLook()
                if hasUnsaved {
                    error = ManualSaveError.missingSource
                } else {
                    guard !maskSeedUnsaved.isEmpty else { return true }
                    switch askAboutUnsavableAdjustments(UnsavableAdjustments(frames: maskSeedUnsaved.count, proceed: "Quit Anyway",
                                                                             removals: isUnsavedForMissingPatches)) {
                    case .proceed: return true
                    case .cancel:
                        isQuitting = false
                        return false
                    }
                }
            } catch let failure {
                error = failure
                if !(failure is RollLookSaveError) {
                    manualSaveMessage = "Could not save adjustments: \(failure.localizedDescription)"
                    manualSaveFailed = true
                }
            }
            switch askAboutUnsavedAdjustments(UnsavedAdjustments(error: error, keep: "Keep Open",
                                                                 discard: "Quit Without Saving")) {
            case .retry: retryManualSave()
            case .discard: return true
            case .keep:
                isQuitting = false
                return false
            }
        }
    }

    func openFrame() {
        guard let roll, !roll.frames.isEmpty, frameMove == nil else { return }
        if selection == nil { selection = shownFrames.first?.id }
        guard selection != nil else { return }
        if quickDevelop != nil { quickDevelop = nil }
        endMerge()
        travel = 1
        if selected.count > 1 { collapseSelection() }
        isFrameOpen = true
        if requestedPage == .develop {
            developPageReturnsToFrame = false
            requestedPage = .roll
        }
    }

    func sheetScrolled() {
        if !isFrameOpen, !isSheetScrolledSinceClose { isSheetScrolledSinceClose = true }
    }

    func closeFrame() {
        if quickDevelop != nil { quickDevelop = nil }
        endMerge()
        isFrameOpen = false
        keepSelectionShown(nearest: true)
        isComparing = false
        isSplitComparing = false
        isComparingAuto = false
        isNeutralShown = false
        lightClipping = nil
        frameLayout = nil
        frameZoom = FrameZoom()
        frameZoomRoom = nil
    }
}

final class OpenRequest: @unchecked Sendable {
    private let lock = NSLock()
    private var superseded = false

    func supersede() { lock.withLock { superseded = true } }
    var isSuperseded: Bool { lock.withLock { superseded } }
}

#if DEBUG
extension RollModel {
    func holdReadingForDebug() { isScanning = true }
}
#endif
