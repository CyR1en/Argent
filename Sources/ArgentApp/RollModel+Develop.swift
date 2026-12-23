import AppKit
import ArgentCore
import ArgentRoll
import Foundation
import os
import UserNotifications

enum DevelopPhase: Equatable {
    case idle
    case developing(DevelopProgress)
    case done
}

@MainActor private final class DevelopProgressDelivery {
    var isOpen = true
}

struct DevelopInputs: Equatable {
    let stockIndex: Int
    let controls: RollControls
    let overrides: [URL: FrameControls]
    let output: OutputSettings
    let manualEdits: [URL: ManualEdit]
    let sources: [URL: SourceStamp]
    var autoRevision: String?
    var autoAims: [URL: PrintAim]?

    @MainActor init(_ model: RollModel, frames: [URL]? = nil, output: OutputSettings? = nil) {
        let developed = Set(frames ?? model.shownFrames.map(\.url))
        stockIndex = model.stockIndex
        controls = model.controls
        overrides = model.overrides.filter { developed.contains($0.key) }
        self.output = output ?? model.output
        manualEdits = model.manualEdits.filter { developed.contains($0.key) }
        sources = model.sourceVersions.filter { developed.contains($0.key) }
        if AutoDecisions.method(for: controls).usesDetailPrior {
            autoRevision = nil
            autoAims = model.isBalanced ? model.autoDecision?.aims.filter { developed.contains($0.key) } : nil
        } else {
            autoRevision = model.isBalanced ? model.autoDecision?.revision : nil
            autoAims = nil
        }
    }

    mutating func setSettled(_ decision: AutoDecisions.Decision, frames: [URL]) {
        if decision.record.method.usesDetailPrior {
            let developed = Set(frames)
            autoRevision = nil
            autoAims = decision.aims.filter { developed.contains($0.key) }
        } else {
            autoRevision = decision.revision
            autoAims = nil
        }
    }
}

enum DevelopMark: Equatable, Sendable {
    case developed
    case failed
}

struct DevelopedFrame: Equatable {
    var destination: URL
    var stockIndex: Int
    var controls: RollControls
    var output: OutputSettings
    var autoRevision: String?
    var autoAim: PrintAim?
    var own: FrameControls?
    var edit: ManualEdit?
    var source: SourceStamp?

    init(_ inputs: DevelopInputs, frame raw: URL, destination: URL, hasHalation: Bool) {
        self.destination = destination
        stockIndex = inputs.stockIndex
        controls = inputs.controls
        output = inputs.output.with(inputs.overrides[raw], hasHalation: hasHalation)
        autoRevision = inputs.autoRevision
        autoAim = inputs.autoAims?[raw]
        own = inputs.overrides[raw]
        edit = inputs.manualEdits[raw]
        source = inputs.sources[raw]
    }
}

extension OutputSettings {
    func grain(_ own: Grain?) -> OutputSettings {
        var settings = self
        settings.grain = own ?? grain
        return settings
    }

    func with(_ own: FrameControls?, hasHalation: Bool) -> OutputSettings {
        var settings = grain(own?.grain)
        settings.halation = hasHalation ? (own?.halation ?? halation) : Self.defaultHalation
        return settings
    }
}

extension DevelopReport {
    func file(for raw: URL) -> URL? {
        guard stopped == 0, raws.count == total else { return nil }
        let failed = Set(failures.map(\.frame.url))
        let written = raws.filter { !failed.contains($0) }
        guard written.count == files.count, let index = written.firstIndex(of: raw) else { return nil }
        return files[index]
    }
}

extension RollModel {
    private static let developLog = Logger(subsystem: "camera.argent.Argent", category: "develop")
    private static let outputKey = "outputSettings"
    static let developActivityReason = "Developing a roll"

    static var software: String {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "development"
        return "Argent \(version)"
    }

    static func savedOutput() -> OutputSettings {
        var output = UserDefaults.standard.data(forKey: outputKey).flatMap { try? JSONDecoder().decode(OutputSettings.self, from: $0) }
            ?? OutputSettings()
        if !output.size.isCustom && !OutputSettings.Size.pickerOptions.contains(output.size) {
            output.size = .full
        }
        return output
    }

    func saveOutput() {
        if let data = try? JSONEncoder().encode(output) { UserDefaults.standard.set(data, forKey: Self.outputKey) }
    }

    func settingsChanged() {
        if developPhase == .done { developPhase = .idle }
        if manualRestoreTask != nil, !isApplyingRestoredChoices { manualChoicesChangedDuringRestore = true }
        saveManualChoices()
        autoControlsChanged()
    }

    var developRollName: String {
        let folderName = roll?.name ?? ""
        guard let name = openLibraryRoll?.name, name != folderName else { return folderName }
        let suggested = ImportReview.folderName(name)
        return suggested.isEmpty ? folderName : suggested
    }

    var developFolder: DevelopFolder {
        get {
            chosenDevelopFolder ?? DevelopFolder(base: Self.argentDeveloped, usesSubfolder: true, rollName: developRollName,
                                                 trashedName: trashedDevelopFolder)
        }
        set {
            if developPhase == .done, newValue.destination != developDestination { developPhase = .idle }
            chosenDevelopFolder = newValue
        }
    }

    /// The user's own home folder: the sandbox's is the container.
    static var userHome: URL {
        URL(fileURLWithPath: getpwuid(getuid()).flatMap { String(validatingCString: $0.pointee.pw_dir) } ?? NSHomeDirectory())
    }

    /// ~/Pictures/Argent, where Import makes a roll's folder: the Pictures entitlement grants it.
    static var argentPictures: URL {
        userHome.appendingPathComponent("Pictures/Argent", isDirectory: true)
    }

    /// ~/Argent/Developed, where a roll's developed files go, in a folder of its name, until another is chosen for it
    /// (`developFolder`): apart from the rolls' raws, and reached through the entitlements' exception for ~/Argent.
    static let argentDeveloped = userHome.appendingPathComponent("Argent/Developed", isDirectory: true)

    var canStartDevelop: Bool { isDevelopEntryAvailable() && canPrepareDevelop }

    var canPrepareDevelop: Bool {
        roll != nil && films != nil && !isScanning && !isQuitting && !isRestoringManual && frameMove == nil
    }

    func isDevelopEntryAvailable(confirming id: UUID? = nil) -> Bool {
        !isDeveloping && (!isAskingToDevelop || (id != nil && quickDevelop?.id == id))
            && (agentDevelopQuestion.map { $0.id == id } ?? true)
    }

    var canDevelop: Bool { canStartDevelop && developDestination != nil && !shownFrames.isEmpty }

    func framesToDevelop(_ raws: [URL]? = nil) -> [Frame] {
        guard let raws else { return shownFrames }
        let wanted = Set(raws)
        return roll?.frames.filter { wanted.contains($0.url) } ?? []
    }

    var developDestination: URL? { developFolder.destination }

    func chooseDestination(_ folder: URL) {
        developFolder.base = folder
    }

    func developCommand() {
        guard !onboarding.isPresented, isDeveloping || isDevelopEntryAvailable() else { return }
        guard workspacePage == .develop else {
            showDevelopPage()
            return
        }
        guard canPerformDevelopPrimary else { return }
        switch developPrimary {
        case .develop, .developAgain, .resume: performDevelopPrimary()
        case .stop, .reveal: break
        }
    }

    func develop() {
        develop(frames: nil)
    }

    func develop(resuming report: DevelopReport?) {
        let report = report ?? (lastDevelop?.isUnfinishedAgentDevelop == true ? lastDevelop : nil)
        if let report, report.capturedOutput != nil {
            guard report.isUnfinished, report == lastDevelop, canResumeDevelop(report) else { return }
            stoppedAgentDevelop?.start(in: self)
        } else {
            develop(frames: report?.raws)
        }
    }

    func develop(frames raws: [URL]?) {
        startDevelop(in: developFolder, frames: raws)
    }

    func startDevelop(to destination: URL) {
        startDevelop(in: DevelopFolder(base: destination, usesSubfolder: false, rollName: developRollName), frames: nil)
    }

    func startDevelop(_ approved: ApprovedAgentDevelop) {
        guard approved.resume.opening == manualGeneration, agentDevelopQuestion === approved.question else { return }
        let draft = approved.resume.draft
        startDevelop(in: draft.folder, frames: draft.frames, approved: approved)
    }

    private func startDevelop(in folder: DevelopFolder, frames raws: [URL]?, approved: ApprovedAgentDevelop? = nil) {
        let agent = approved?.question
        guard isDevelopEntryAvailable(confirming: agent?.id), let destination = folder.destination, roll != nil, let films,
              currentStock != nil, !isScanning, !isQuitting, frameMove == nil else {
            agent?.abandon(.failed)
            return
        }
        let developing = framesToDevelop(raws).map(\.url)
        guard !developing.isEmpty else {
            agent?.abandon(.failed)
            return
        }
        if ProcessInfo.isRunningTests, folder.base == Self.argentDeveloped {
            fatalError("A test developed into ~/Argent/Developed: choose the roll a destination of its own first")
        }
        message = nil
        let jobOutput = approved?.resume.draft.output
        if jobOutput == nil {
            chosenDevelopFolder = folder
            chosenDevelopFolder?.trashedName = nil
        }
        let memoryTarget = developMemory.resolvedTarget()
        if developer == nil {
            do {
                developer = try RollDeveloper(stocks: films.stocks, software: Self.software, library: recipeLibrary,
                                              decoderChoices: films.decoderChoices,
                                              decodeTurns: films.decodeTurns,
                                              archive: stockArchive)
            } catch {
                Self.developLog.error("develop unavailable: \(String(describing: error), privacy: .public)")
                message = "Develop could not start: \(String(describing: error))"
                agent?.abandon(.failed)
                return
            }
        }
        guard let developer else {
            agent?.abandon(.failed)
            return
        }
        runningDevelopSummary = DevelopStatusText.outputSummary(jobOutput ?? output, stock: nil)
        developPhase = .developing(DevelopProgress(total: developing.count))
        let chosenBefore = chosenDevelop
        if agent != nil { chosenDevelop = Set(developing) }
        isIssueDetailsShown = false
        let outcomesBefore = developOutcomes, developedBefore = developedFrames
        developOutcomes = [:]
        for raw in developing { developedFrames[raw] = nil }
        func abandon(_ phase: AgentDevelopJob.Phase = .failed) {
            developOutcomes = outcomesBefore
            developedFrames = developedBefore
            developPhase = .idle
            developTask = nil
            if agent != nil { chosenDevelop = chosenBefore }
            agent?.abandon(phase)
        }
        // Work the user waits on: without an activity, App Nap throttles a develop once the app is
        // hidden; the mixed roll took 2.5 times as long (docs/manual-development-validation.md,
        // "App Nap and a develop in the background"). Held, and the Mac kept from idle sleep,
        // until the develop ends, however it ends.
        let activity = ProcessInfo.processInfo.beginActivity(options: .userInitiated, reason: Self.developActivityReason)
        developTask = Task {
            defer { ProcessInfo.processInfo.endActivity(activity) }
            await waitForSelections(on: developing)
            do {
                if let agent {
                    try await flushManualSaves {
                        try Task.checkCancellation()
                        guard agent.canPrepare(in: self) else { throw AgentDevelopPreparation.expired }
                    }
                } else {
                    try await flushManualSaves()
                }
            } catch AgentDevelopPreparation.expired {
                abandon(.expired)
                return
            } catch {
                if !Task.isCancelled {
                    message = "Develop could not start because adjustments have not saved: \(error.localizedDescription)"
                }
                abandon(Task.isCancelled ? .stopped : .failed)
                return
            }
            let wanted = Set(developing)
            await retryUnreadManualRecipes(self.roll?.frames.filter { wanted.contains($0.url) } ?? [])
            guard !Task.isCancelled, let roll = self.roll, let rollStock = currentStock else {
                abandon(Task.isCancelled ? .stopped : .failed)
                return
            }
            forgetChangedSources()
            guard agent?.matchesBeforeExport(in: self) != false else {
                abandon(.expired)
                return
            }
            let rollFrames = self.roll?.frames ?? roll.frames
            let autoFilm = autoFilmSettings(for: rollFrames, stock: rollStock)
            let frames = rollFrames.filter { wanted.contains($0.url) }
            let unavailable = Dictionary(frames.compactMap { frame in
                unavailableStockReason(for: frame).map { (frame.url, $0) }
            }, uniquingKeysWith: { first, _ in first })
            let developable = frames.filter { unavailable[$0.url] == nil }
            let stocks = Dictionary(developable.compactMap { frame -> (URL, (Stock, String))? in
                guard let stock = stock(for: frame), let digest = developer.digest(ofStock: stock.id) else { return nil }
                let (resolvedStock, resolvedDigest) = archivedBaselineStock(for: manualEdits[frame.url],
                                                                            installed: stock, digest: digest)
                return (frame.url, (resolvedStock, resolvedDigest))
            }, uniquingKeysWith: { first, _ in first })
            guard stocks.count == Set(developable.map(\.url)).count else {
                abandon()
                return
            }
            let frameSources = Dictionary(frames.compactMap { frame in
                sourceStamp(for: frame).map { (frame.url, $0) }
            }, uniquingKeysWith: { first, _ in first })
            var inputs = DevelopInputs(self, frames: frames.map(\.url), output: jobOutput)
            let controls = inputs.controls, overrides = inputs.overrides, output = inputs.output
            let stockName = DevelopStatusText.stockName(stocks.values.map { $0.0 })
            runningDevelopSummary = DevelopStatusText.outputSummary(output, stock: stockName)
            let edits = inputs.manualEdits, recipes = manualRecipes, revision = editRevision, lineage = editLineage
            let library = recipeLibrary, lineages = manualLineages
            if let blocked = frames.first(where: { adjustmentIssue(for: $0) != nil }), let issue = adjustmentIssue(for: blocked) {
                message = "Resolve \(blocked.name)’s adjustment issue before developing: \(issue)"
                abandon()
                return
            }
            isDevelopBalancing = !isBalanced
            await withTaskGroup(of: Void.self) { group in
                for frame in rollFrames where !self.isMeasured(frame) {
                    group.addTask { await self.analyze(frame, priority: .high) }
                }
            }
            let settled = Task.isCancelled ? nil : await settledDecision(for: autoFilm)
            isDevelopBalancing = false
            guard !Task.isCancelled else {
                self.finishDevelop(frames, frames.map { _ in .stopped }, folder: folder, destination: destination,
                                   inputs: inputs, before: developedBefore, approved: approved)
                return
            }
            guard let settled else {
                message = "Develop could not start because the roll could not be balanced"
                abandon()
                return
            }
            inputs.setSettled(settled, frames: frames.map(\.url))
            await self.removalsYieldToDevelop()
            defer {
                self.removalsResumeAfterDevelop()
                self.developTrimGeneration &+= 1
            }
            self.trimForDevelop()
            let analyses = self.analyses, aims = settled.aims, autoRevision = settled.revision, sources = self.measuredFrom
            let savedRollStockID = self.missingRollStockID ?? rollStock.id
            let jobs: [RollDeveloper.Job]
            do {
                jobs = try await Task.detached(priority: .userInitiated) {
                    try developable.map { frame in
                        guard let (stock, digest) = stocks[frame.url] else { throw CancellationError() }
                        let previous = recipes[frame.url] ?? RecipeStore.checked(for: frame, library: library, check: .knownOnly)?.recipe
                        let recipe = try Recipe.make(
                            frame: frame, byteCount: RecipeStore.byteCount(of: frame.url), stock: stock, stockDigest: digest,
                            roll: controls, own: overrides[frame.url] ?? FrameControls(), rollStock: savedRollStockID, analysis: analyses[frame.url],
                            aim: aims[frame.url], grain: output.grain, halation: output.halation, sharpen: true,
                            previous: previous,
                            manual: edits[frame.url], editRevision: revision, editLineage: recipes[frame.url]?.editLineage ?? lineages[frame.url] ?? lineage,
                            decoderVersion: films.decoderChoices.decoderVersion(for: frame), outputGamut: Recipe.outputGamut(of: previous))
                        return RollDeveloper.Job(frame: frame, recipe: recipe, measuredFrom: sources[frame.url],
                                                 frameSource: frameSources[frame.url], autoRevision: autoRevision)
                    }
                }.value
            } catch {
                message = "Develop could not resolve adjustments: \(error.localizedDescription)"
                abandon(Task.isCancelled ? .stopped : .failed)
                return
            }
            if let agent {
                guard !Task.isCancelled else { abandon(.stopped); return }
                guard agent.matchesBeforeExport(in: self) else { abandon(.expired); return }
                agent.didStart()
            }
            observeDevelopJobs?(jobs)
            let developed = jobs.map(\.frame.url)
            for frame in frames {
                if let reason = unavailable[frame.url] {
                    frameDeveloped(frame.url, .failed(reason))
                    agent?.record(.init(frame: frame.url, outcome: .failed(reason)))
                }
            }
            let failedReceipts = agent.map { _ in OSAllocatedUnfairLock(initialState: [Int: URL]()) }
            let receiptFailed: (@Sendable (Int, URL) -> Void)? = failedReceipts.map { receipts in
                { @Sendable index, file in receipts.withLock { $0[index] = file } }
            }
            let delivery = DevelopProgressDelivery()
            let made = await developer.develop(jobs, to: destination, output: output, memoryTarget: memoryTarget,
                                               progress: { index, outcome in
                let failedReceipt = failedReceipts?.withLock { $0[index] }
                Task { @MainActor in
                    guard delivery.isOpen, let raw = developed[safe: index] else { return }
                    self.frameDeveloped(raw, outcome)
                    agent?.record(.init(frame: raw, outcome: outcome, fileWithFailedReceipt: failedReceipt))
                }
            }, receiptFailed: receiptFailed, remembersDestination: jobOutput == nil,
               approvedReplacements: approved?.resume.replacementVersions)
            delivery.isOpen = false
            let byFrame = Dictionary(zip(developed, made), uniquingKeysWith: { first, _ in first })
            let outcomes = frames.map { frame in unavailable[frame.url].map(RollDeveloper.Outcome.failed) ?? byFrame[frame.url] ?? .stopped }
            let failedByFrame = failedReceipts?.withLock { receipts in
                Dictionary(uniqueKeysWithValues: receipts.map { (developed[$0.key], $0.value) })
            } ?? [:]
            developer.trim()
            Task.detached(priority: .utility) { try? films.prepareStocks() }
            await self.adoptDevelopedRecipes(frames, outcomes)
            self.finishDevelop(frames, outcomes, folder: folder, destination: destination, inputs: inputs,
                               before: developedBefore, approved: approved, failedReceipts: failedByFrame)
        }
    }

    func adoptDevelopedRecipes(_ frames: [Frame], _ outcomes: [RollDeveloper.Outcome]) async {
        let generation = manualGeneration
        for (frame, outcome) in zip(frames, outcomes) {
            guard case .developed = outcome, manualLoaded.contains(frame.url) else { continue }
            guard let recipe = try? await RecipeWriter.shared.load(for: frame, library: recipeLibrary), generation == manualGeneration else { continue }
            if manualRecipes[frame.url]?.editRevision ?? 0 <= recipe.editRevision ?? 0 { manualRecipes[frame.url] = recipe }
        }
    }

    func trimForDevelop() {
        smartMasks.inference?.developWillStart()
        films?.trimForDevelop()
        thumbnails.removeFullSize()
    }

    private func frameDeveloped(_ raw: URL?, _ outcome: RollDeveloper.Outcome) {
        if case .developing(var progress) = developPhase {
            progress.record(outcome)
            developPhase = .developing(progress)
            if let raw { developOutcomes[raw] = outcome }
        }
    }

    private func finishDevelop(_ frames: [Frame], _ outcomes: [RollDeveloper.Outcome], folder: DevelopFolder, destination: URL, inputs: DevelopInputs,
                               before: [URL: DevelopedFrame], approved: ApprovedAgentDevelop?,
                               failedReceipts: [URL: URL] = [:]) {
        let report = DevelopReport(frames: frames, outcomes: outcomes, destination: destination,
                                   capturedOutput: approved?.resume.draft.output)
        for failure in report.failures {
            Self.developLog.error("\(failure.fileName, privacy: .public): \(failure.reason, privacy: .public)")
        }
        noteDeveloped(frames, outcomes, destination: destination, inputs: inputs, before: before)
        recordDevelop(report, inputs: inputs, approval: approved?.resume)
        if let approved {
            approved.question.finish(zip(frames, outcomes).map { frame, outcome in
                .init(frame: frame.url, outcome: outcome, fileWithFailedReceipt: failedReceipts[frame.url])
            })
        } else {
            // A folder the sandbox reaches only through the panel's grant stays the roll's after a relaunch.
            if folder.usesSubfolder { rememberDestination(folder.base) }
            rememberDestination(destination, forRoll: roll?.folder, usesSubfolder: folder.usesSubfolder)
        }
        if !report.wasStopped, !ProcessInfo.isRunningTests, !NSApp.isActive { notifyDeveloped(report) }
    }

    func noteDeveloped(_ frames: [Frame], _ outcomes: [RollDeveloper.Outcome], destination: URL, inputs: DevelopInputs,
                       before: [URL: DevelopedFrame] = [:]) {
        developOutcomes = Dictionary(zip(frames.map(\.url), outcomes), uniquingKeysWith: { first, _ in first })
        for (frame, outcome) in zip(frames, outcomes) {
            switch outcome {
            case .developed, .alreadyDeveloped:
                developedFrames[frame.url] = DevelopedFrame(inputs, frame: frame.url, destination: destination,
                                                            hasHalation: hasHalation(stockIndex: inputs.stockIndex, own: inputs.overrides[frame.url]))
            case .failed: developedFrames[frame.url] = nil
            case .stopped: developedFrames[frame.url] = before[frame.url]
            }
        }
    }

    func recordDevelop(_ report: DevelopReport, inputs: DevelopInputs, approval: AgentDevelopResume? = nil) {
        forgetChangedSources()
        stoppedAgentDevelop = report.isUnfinished ? approval : nil
        lastDevelop = report
        areIssuesDismissed = false
        let current = DevelopInputs(self, frames: report.raws)
        developPhase = report.capturedOutput != nil || report.wasStopped || report.files.isEmpty
            || current != inputs || isOneFrameOfSeveralShown(report) || isChosenOfSeveralShown(report) ? .idle : .done
        if !report.wasStopped { chosenDevelop = nil }
        developTask = nil
        if roll?.frames.contains(where: { !isMeasured($0) }) == true { analyzeRoll() }
    }

    private func isOneFrameOfSeveralShown(_ report: DevelopReport) -> Bool {
        guard report.raws.count == 1, let raw = report.raws.first else { return false }
        return shownFrames.contains { $0.url != raw }
    }

    private func isChosenOfSeveralShown(_ report: DevelopReport) -> Bool {
        guard let chosen = chosenDevelop, chosen == Set(report.raws) else { return false }
        return shownFrames.contains { !chosen.contains($0.url) }
    }

    func hasHalation(stockIndex: Int, own: FrameControls?) -> Bool {
        let stocks = films?.stocks ?? []
        let stock = own?.stock.flatMap { id in stocks.first { $0.id == id } } ?? stocks[safe: stockIndex]
        return stock?.halation != nil
    }

    var developMarks: [URL: DevelopMark] {
        var marks: [URL: DevelopMark] = [:]
        if !developedFrames.isEmpty, let folder = developDestination {
            let byAim = AutoDecisions.method(for: controls).usesDetailPrior
            let revision = !byAim && isBalanced ? autoDecision?.revision : nil
            let aims = byAim && isBalanced ? autoDecision?.aims : nil
            for (raw, made) in developedFrames
            where made.destination == folder && made.stockIndex == stockIndex && made.controls == controls
                && made.output == output.with(overrides[raw], hasHalation: hasHalation(stockIndex: stockIndex, own: overrides[raw]))
                && made.autoRevision == revision && made.autoAim == aims?[raw] && made.own == overrides[raw]
                && made.edit == manualEdits[raw] && made.source == sourceVersions[raw] {
                marks[raw] = .developed
            }
        }
        if isDeveloping {
            for (raw, outcome) in developOutcomes {
                if outcome.file != nil { marks[raw] = .developed } else if case .failed = outcome { marks[raw] = .failed }
            }
        } else if let report = lastDevelop {
            for failure in report.failures { marks[failure.frame.url] = .failed }
        }
        return marks
    }

    var developFraction: Double? {
        if case .developing(let progress) = developPhase { return progress.fraction }
        return nil
    }

    var developWantsAttention: Bool {
        !isDeveloping && !areIssuesDismissed && lastDevelop?.isUnfinished == true
    }

    func stopDevelop() {
        developTask?.cancel()
    }

    func revealDeveloped() {
        guard let summary = lastDevelop else { return }
        if summary.files.isEmpty {
            NSWorkspace.shared.activateFileViewerSelecting([summary.destination])
        } else {
            NSWorkspace.shared.activateFileViewerSelecting(summary.files)
        }
    }

    private func notifyDeveloped(_ report: DevelopReport) {
        let center = UNUserNotificationCenter.current()
        let rollName = roll?.name ?? "The roll"
        let body = DevelopProgress(report).label
        Task {
            guard (try? await center.requestAuthorization(options: [.alert, .provisional])) == true else { return }
            let content = UNMutableNotificationContent()
            content.title = rollName
            content.body = body
            try? await center.add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
        }
    }
}
