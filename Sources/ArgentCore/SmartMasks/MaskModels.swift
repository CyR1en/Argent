import CoreAI
import CryptoKit
import Darwin
import Foundation

/// The two models the app bundles for smart masks (docs/masking-plan.md sections 3 and 7), each built once by a pinned recipe in
/// `scripts/` into `build/models/` and cloned into `Contents/Resources/Models/` by `scripts/build-app.sh`. A conversion is not
/// byte-deterministic, so a model is named by its recipe id, its weights' SHA-256 and its outputs' hash on the canary picture
/// (`scripts/models/canary-DSC06673.png`); these are pinned here and in the scripts, and `MaskModels` refuses a file whose manifest
/// says otherwise. The file's own SHA-256 (`main.hash`) names one conversion, and the compiled copy Core AI keys by it.
public enum BundledMaskModel: String, CaseIterable, Sendable, Codable {
    case sky = "da3-sky-sq756-f16"
    case water = "eomt-sq768-f16"
    case subject = "s3od-sod-sq1024-f16"
    case matte = "vitmatte-s-c1k-sq1024-f16"

    public var fileName: String { rawValue + ".aimodel" }
    public var manifestName: String { rawValue + ".manifest.json" }

    public var recipeID: String {
        switch self {
        case .sky: return "da3-mono-large-sq756-f16-sky-depth-1"
        case .water: return "eomt-dinov3-l-ade150-sq768-f16-maps3-1"
        case .subject: return "s3od-sod-dinov3b-sq1024-f16-masks3-iou-1"
        case .matte: return "vitmatte-s-c1k-sq1024-f16-alpha-1"
        }
    }

    public var script: String {
        switch self {
        case .sky: return "scripts/convert-da3-sky.zsh"
        case .water: return "scripts/convert-eomt.zsh"
        case .subject: return "scripts/convert-s3od.zsh"
        case .matte: return "scripts/convert-vitmatte.zsh"
        }
    }

    public var weightsSHA256: String {
        switch self {
        case .sky: return "7a799a7f95eb8d4c404c2ca8be3dc3276b350a417ddc4420db72ba850cc0e960"
        case .water: return "319c72ee001fad0f81876fab96ae7148d13c259cd433a7326746e85e6b89d482"
        case .subject: return "28eed1614e4831ac1fda96e2b97ce79c321b8f97ca6db42c0dcc3b3d617df434"
        case .matte: return "bda9289db1bb6762d978b42d1c62ae3f34daf7497171a347a1d09657efd788cb"
        }
    }

    public var canarySHA256: String {
        switch self {
        case .sky: return "4873a5f8b6c37fce6806ae33f77ef1ba067503011fe63d590ab5b394a597be26"
        case .water: return "63bdb66c474ed611e32d5ddcc274da3acae07a00b6270fbbcb136dcfd77e7a46"
        case .subject: return "03338301a77595a7cc5a5e7f4bd4ed230d9c958432adfb0da696c1a4cc59614a"
        case .matte: return "a5d9b7870abc021a26617e03470e158956030a1473072a43632d7ac59564e23e"
        }
    }

    public var canaryInputSHA256: String {
        switch self {
        case .sky: return "746a0694c301cc1355533f06a83c29b4e0430b4b5d6bb992d73ce35c77c2e21b"
        case .water: return "3af48f152d7e420b07d568b36cc18d4f6e20639ac664521011d843f7ea59f032"
        case .subject: return "90987b7fd86b98640b4ee05149ee70fb04a519f341fb925a499aa1173a7535b6"
        case .matte: return "514b0cd2cf0f4458657f0f860647a3a6ba9dffe229af1895c3087e1d3926dd5d"
        }
    }

    public var side: Int {
        switch self {
        case .sky: return SkyModelRunner.side
        case .water: return EomtModelRunner.side
        case .subject: return S3odModelRunner.side
        case .matte: return MatteRunner.side
        }
    }

    var preparationSeconds: (specialise: Double, warm: Double) {
        switch self {
        case .sky: return (0.63, 5.0)
        case .water: return (0.68, 1.8)
        case .subject: return (0.27, 3.4)
        case .matte: return (0.27, 2.2)
        }
    }
}

public struct MaskModelIdentity: Sendable, Equatable, Codable {
    public var recipeID: String
    public var weightsSHA256: String
    public var canarySHA256: String
    /// `main.mlirb`'s SHA-256 (the file's `main.hash`): this conversion, and Core AI's key for its compiled copy.
    public var fileSHA256: String
    public var options: String
}

public enum MaskModelError: Error, CustomStringConvertible, Equatable {
    case unavailable(BundledMaskModel, String)
    case notLoaded(String)
    case noFunction(String)
    case badInput(String)
    case missingOutput(String)
    case unsupportedScalarType(String)
    case nonFinite(String)

    public var description: String {
        switch self {
        case .unavailable(let model, let why): return "\(model.rawValue) is unavailable: \(why)"
        case .notLoaded(let what): return "\(what) is not loaded"
        case .noFunction(let what): return "the model has no usable function: \(what)"
        case .badInput(let what): return "bad input: \(what)"
        case .missingOutput(let what): return "missing output: \(what)"
        case .unsupportedScalarType(let what): return "unsupported output type: \(what)"
        case .nonFinite(let what): return "not a number: \(what)"
        }
    }

    static func mainFunction(of model: AIModel, expecting shape: [Int]) throws -> (InferenceFunction, NDArrayDescriptor) {
        guard let descriptor = model.functionDescriptor(for: "main") else { throw noFunction("main; functions are \(model.functionNames)") }
        guard case .ndArray(let image) = descriptor.inputDescriptor(of: "image") else { throw noFunction("main has no array input named image") }
        let found = Array(NDArray(descriptor: image).shape)
        guard found == shape else { throw badInput("the model takes \(found), not \(shape)") }
        guard let function = try model.loadFunction(named: "main") else { throw noFunction("main could not be loaded") }
        return (function, image)
    }

    static func array(_ values: [Float16], descriptor: NDArrayDescriptor) throws -> NDArray {
        var array = NDArray(descriptor: descriptor)
        guard array.scalarType == .float16 else { throw badInput("the model wants \(array.scalarType), not half floats") }
        var view = array.mutableView(as: Float16.self)
        view.copyElements(fromContentsOf: values)
        return array
    }

    /// An output array as floats, row-major; honours strides, because Core AI may pad rows.
    static func flatten(_ array: NDArray) throws -> [Float] {
        switch array.scalarType {
        case .float16: return flat(array, as: Float16.self)
        case .float32: return flat(array, as: Float.self)
        default: throw unsupportedScalarType("\(array.scalarType)")
        }
    }

    private static func flat<T: BinaryFloatingPoint & BitwiseCopyable>(_ array: NDArray, as type: T.Type) -> [Float] {
        let total = array.shape.reduce(1, *)
        var result = [Float](repeating: 0, count: total)
        array.view(as: type).withUnsafePointer { pointer, shape, strides in
            var contiguous = true, expected = 1
            for d in (0..<shape.count).reversed() {
                if strides[d] != expected { contiguous = false }
                expected *= shape[d]
            }
            if contiguous {
                for i in 0..<total { result[i] = Float(pointer[i]) }
                return
            }
            var index = [Int](repeating: 0, count: shape.count)
            for i in 0..<total {
                var offset = 0
                for d in 0..<shape.count { offset += index[d] * strides[d] }
                result[i] = Float(pointer[offset])
                var d = shape.count - 1
                while d >= 0 {
                    index[d] += 1
                    if index[d] < shape[d] { break }
                    index[d] = 0
                    d -= 1
                }
            }
        }
        return result
    }

    static func digest(of planes: [[Float]]) -> String {
        var hash = SHA256()
        for plane in planes { plane.map { Float16($0) }.withUnsafeBytes { hash.update(bufferPointer: $0) } }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    static func digest(ofHalves halves: [[Float]], thenFloats floats: [[Float]]) -> String {
        var hash = SHA256()
        for plane in halves { plane.map { Float16($0) }.withUnsafeBytes { hash.update(bufferPointer: $0) } }
        for plane in floats { plane.withUnsafeBytes { hash.update(bufferPointer: $0) } }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

public struct MaskPreparationProgress: Sendable, Equatable {
    public enum Step: Sendable, Equatable {
        case removingStale(BundledMaskModel)
        case compiling(BundledMaskModel)
        /// One inference on a blank square, which compiles Metal's shaders (DA3 5.0 s, EoMT 1.8 s, S3OD 3.4 s, ViTMatte 2.2 s).
        case warming(BundledMaskModel)
        case done
    }
    public var step: Step
    public var fraction: Double
}

protocol MaskModelRunner: Actor {
    var isLoaded: Bool { get }
    func load(from url: URL) async throws
    func unload()
}

extension SkyModelRunner: MaskModelRunner {}
extension EomtModelRunner: MaskModelRunner {}
extension S3odModelRunner: MaskModelRunner {}
extension MatteRunner: MaskModelRunner {}

public final class MaskModels: @unchecked Sendable {
    private final class Preparation: @unchecked Sendable {
        var task: Task<MaskPreparationReport, any Error>?
        var askers: [(progress: @Sendable (MaskPreparationProgress) -> Void, stopped: @Sendable () -> Bool)] = []
        var last: MaskPreparationProgress?
    }

    public static let specializationOptions = SpecializationOptions.default
    public static let optionsName = "default"
    public static let subjectModels: [BundledMaskModel] = [.subject, .water, .matte]
    public static let skyModels: [BundledMaskModel] = [.sky, .water]
    /// The models left loaded between clicks while the panel or its tab holds them.
    public static let keptModels: [BundledMaskModel] = [.sky]
    public static var bundledDirectory: URL? { Bundle.main.resourceURL?.appendingPathComponent("Models", isDirectory: true) }

    public let directories: [URL]
    public let downloadableDirectory: URL?
    public let ledgerFile: URL
    public let skyRunner = SkyModelRunner()
    public let waterRunner = EomtModelRunner()
    public let subjectRunner = S3odModelRunner()
    public let matteRunner = MatteRunner()
    private let lock = NSLock()
    private var preparing: Preparation?
    private var loads: [BundledMaskModel: Task<Void, any Error>] = [:]

    public init(directories: [URL], downloadableDirectory: URL? = nil, ledgerFile: URL) {
        self.directories = directories
        self.downloadableDirectory = downloadableDirectory
        self.ledgerFile = ledgerFile
    }

    public convenience init(directory: URL? = MaskModels.bundledDirectory, ledgerFile: URL) {
        self.init(directories: directory.map { [$0] } ?? [], ledgerFile: ledgerFile)
    }

    public func folder(of model: BundledMaskModel) -> URL? {
        directories.first { FileManager.default.fileExists(atPath: $0.appendingPathComponent(model.fileName, isDirectory: true).appendingPathComponent("main.hash").path) }
    }

    public func url(of model: BundledMaskModel) throws -> URL {
        try locate(model).directory.appendingPathComponent(model.fileName, isDirectory: true)
    }

    public func identity(of model: BundledMaskModel) throws -> MaskModelIdentity {
        try locate(model).identity
    }

    private func locate(_ model: BundledMaskModel) throws -> (directory: URL, identity: MaskModelIdentity) {
        let script = model.script
        guard !directories.isEmpty else { throw MaskModelError.unavailable(model, "the app has no Models folder; build the models with \(script), then the app") }
        guard let directory = folder(of: model) else {
            throw MaskModelError.unavailable(model, "\(model.fileName) is neither in the app nor downloaded; build it with \(script), then the app")
        }
        guard let hash = try? Data(contentsOf: directory.appendingPathComponent(model.fileName, isDirectory: true).appendingPathComponent("main.hash")), hash.count == 32 else {
            throw MaskModelError.unavailable(model, "\(model.fileName)'s main.hash is unreadable or invalid; build the model again with \(script)")
        }
        struct Manifest: Decodable {
            var recipeID: String, weights: String, canary: String
            enum CodingKeys: String, CodingKey { case recipeID = "recipe id", weights = "weights sha256", canary = "canary output sha256" }
        }
        guard let data = try? Data(contentsOf: directory.appendingPathComponent(model.manifestName)),
              let manifest = try? JSONDecoder().decode(Manifest.self, from: data) else {
            throw MaskModelError.unavailable(model, "\(model.manifestName) is missing or unreadable; build the model again with \(script)")
        }
        guard manifest.recipeID == model.recipeID, manifest.weights == model.weightsSHA256, manifest.canary == model.canarySHA256 else {
            throw MaskModelError.unavailable(model, "it was built by recipe \(manifest.recipeID) with canary \(manifest.canary.prefix(8)), not \(model.recipeID) "
                                             + "with \(model.canarySHA256.prefix(8)); build it again with \(script)")
        }
        let identity = MaskModelIdentity(recipeID: model.recipeID, weightsSHA256: model.weightsSHA256, canarySHA256: model.canarySHA256,
                                         fileSHA256: hash.map { String(format: "%02x", $0) }.joined(), options: Self.optionsName)
        return (directory, identity)
    }

    public var unavailable: [MaskModelError] {
        BundledMaskModel.allCases.compactMap { model in
            do { _ = try identity(of: model); return nil } catch let error as MaskModelError { return error } catch { return nil }
        }
    }

    private func missing(_ models: [BundledMaskModel]) -> MaskModelError? {
        for model in models {
            do { _ = try identity(of: model) } catch let error as MaskModelError { return error } catch { return .unavailable(model, String(describing: error)) }
        }
        return nil
    }

    public enum ModelsStatus: Equatable, Sendable {
        case ready
        case needsDownload(MaskModelError)
        case invalid(MaskModelError)
    }

    public func status(of models: [BundledMaskModel]) -> ModelsStatus {
        guard !directories.isEmpty else {
            let first = models.first ?? .sky
            return .invalid(.unavailable(first, "the app has no Models folder; build the models with \(first.script), then the app"))
        }
        let downloadable = downloadableDirectory?.resolvingSymlinksInPath().standardizedFileURL
        var firstDownloadable: MaskModelError?
        for model in models {
            do {
                _ = try identity(of: model)
            } catch let error as MaskModelError {
                if let directory = folder(of: model),
                   directory.resolvingSymlinksInPath().standardizedFileURL != downloadable {
                    return .invalid(error)
                }
                if firstDownloadable == nil { firstDownloadable = error }
            } catch {
                return .invalid(.unavailable(model, String(describing: error)))
            }
        }
        return firstDownloadable.map(ModelsStatus.needsDownload) ?? .ready
    }

    public var isSkyAvailable: Bool { missing(Self.skyModels) == nil }

    public var skyMissing: MaskModelError? { missing(Self.skyModels) }

    public var isSubjectAvailable: Bool { missing(Self.subjectModels) == nil }

    public var subjectMissing: MaskModelError? { missing(Self.subjectModels) }

    struct Ledger: Codable {
        struct Entry: Codable {
            var fileSHA256: String
            var osBuild: String
            var options: String
            var bookmark: Data
            var prepared: Date
        }
        var models: [String: Entry] = [:]
    }

    /// The macOS build, which keys Core AI's compiled copies (`26B123`).
    public static var osBuild: String {
        var size = 0
        guard sysctlbyname("kern.osversion", nil, &size, nil, 0) == 0, size > 0 else { return "unknown" }
        var bytes = [CChar](repeating: 0, count: size)
        guard sysctlbyname("kern.osversion", &bytes, &size, nil, 0) == 0 else { return "unknown" }
        return String(decoding: bytes.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    private func readLedger() -> Ledger {
        (try? Data(contentsOf: ledgerFile)).flatMap { try? JSONDecoder().decode(Ledger.self, from: $0) } ?? Ledger()
    }

    private func writeLedger(_ ledger: Ledger) throws {
        try FileManager.default.createDirectory(at: ledgerFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(ledger).write(to: ledgerFile, options: .atomic)
    }

    /// True until the preparation in flight has ended, since it unloads the models it called.
    public var needsPreparation: Bool { lock.withLock { preparing != nil } || !unprepared().isEmpty }

    private func unprepared() -> [BundledMaskModel] {
        let ledger = readLedger(), build = Self.osBuild
        return BundledMaskModel.allCases.filter { model in
            guard let identity = try? identity(of: model) else { return false }
            guard let entry = ledger.models[model.rawValue] else { return true }
            return entry.fileSHA256 != identity.fileSHA256 || entry.osBuild != build || entry.options != Self.optionsName
        }
    }

    /// "Preparing masks" (plan section 7): for each model here, the compiled copy an earlier file or macOS left is deleted by the
    /// bookmark stored when it was made (`deleteEntries(for:)` needs the old file, which an update has replaced, S5)
    ///
    /// Askers share one preparation and each hears its progress. It ends early, between two models, once every asker has stopped;
    /// what it did is in the ledger, and the next one goes on from there.
    @discardableResult
    public func prepare(progress: @escaping @Sendable (MaskPreparationProgress) -> Void = { _ in },
                        stopped: @escaping @Sendable () -> Bool = { false }) async throws -> MaskPreparationReport {
        let (task, last) = lock.withLock { () -> (Task<MaskPreparationReport, any Error>, MaskPreparationProgress?) in
            if let preparing, let task = preparing.task {
                preparing.askers.append((progress, stopped))
                return (task, preparing.last)
            }
            let made = Preparation()
            made.askers = [(progress, stopped)]
            let task = Task {
                defer { lock.withLock { if preparing === made { preparing = nil } } }
                return try await runPreparation(made)
            }
            made.task = task
            preparing = made
            return (task, nil)
        }
        if let last { progress(last) }
        return try await task.value
    }

    /// Someone who asks while the others are being asked is not left with a preparation that has just ended.
    private func isAbandoned(_ preparation: Preparation) -> Bool {
        let askers = lock.withLock { preparation.askers }
        guard askers.allSatisfy({ $0.stopped() }) else { return false }
        return lock.withLock {
            guard preparation.askers.count == askers.count else { return false }
            if preparing === preparation { preparing = nil }
            return true
        }
    }

    private func runPreparation(_ preparation: Preparation) async throws -> MaskPreparationReport {
        let models = unprepared()
        let total = models.reduce(0) { $0 + $1.preparationSeconds.specialise + $1.preparationSeconds.warm }
        var done = 0.0
        func tell(_ step: MaskPreparationProgress.Step) {
            let progress = MaskPreparationProgress(step: step, fraction: total > 0 ? min(done / total, 1) : 1)
            let askers = lock.withLock {
                preparation.last = progress
                return preparation.askers
            }
            for asker in askers { asker.progress(progress) }
        }
        var ledger = readLedger()
        var report = MaskPreparationReport(osBuild: Self.osBuild)
        for model in models {
            // A model the ledger names has had its first call too, so a stop falls between models and never within one.
            if isAbandoned(preparation) { throw CancellationError() }
            let identity = try identity(of: model), url = try url(of: model)
            if let old = ledger.models[model.rawValue],
               old.fileSHA256 != identity.fileSHA256 || old.osBuild != report.osBuild || old.options != Self.optionsName {
                tell(.removingStale(model))
                do {
                    try AIModelCache.deleteEntry(referencedBy: old.bookmark)
                    report.staleDeleted.append(model)
                } catch {
                    report.staleNotFound.append(model)
                }
            }
            tell(.compiling(model))
            let started = ContinuousClock.now
            let specialised = try await AIModel.specialize(contentsOf: url, options: Self.specializationOptions)
            report.specialiseSeconds[model] = (ContinuousClock.now - started).seconds
            ledger.models[model.rawValue] = Ledger.Entry(fileSHA256: identity.fileSHA256, osBuild: report.osBuild, options: Self.optionsName,
                                                         bookmark: specialised.bookmarkData, prepared: Date())
            try writeLedger(ledger)
            done += model.preparationSeconds.specialise
            tell(.warming(model))
            let warmed = ContinuousClock.now
            let wasLoaded = await isLoaded(model)
            if !wasLoaded { try await load(model) }
            try await callBlank(model)
            if !wasLoaded { await unload(model) }
            report.warmSeconds[model] = (ContinuousClock.now - warmed).seconds
            done += model.preparationSeconds.warm
        }
        tell(.done)
        return report
    }

    private func runner(of model: BundledMaskModel) -> any MaskModelRunner {
        switch model {
        case .sky: return skyRunner
        case .water: return waterRunner
        case .subject: return subjectRunner
        case .matte: return matteRunner
        }
    }

    public func isLoaded(_ model: BundledMaskModel) async -> Bool { await runner(of: model).isLoaded }

    /// Loads a model that is not loaded, once however many ask: a click that comes as `warm` loads its model waits for the rest of
    /// that load and no more.
    public func load(_ model: BundledMaskModel) async throws {
        let task = lock.withLock { () -> Task<Void, any Error> in
            if let loading = loads[model] { return loading }
            let made = Task {
                defer { lock.withLock { loads[model] = nil } }
                let runner = runner(of: model)
                if await !runner.isLoaded { try await runner.load(from: try url(of: model)) }
            }
            loads[model] = made
            return made
        }
        try await task.value
    }

    public func unload(_ model: BundledMaskModel) async { await runner(of: model).unload() }

    private func callBlank(_ model: BundledMaskModel) async throws {
        switch model {
        case .sky: _ = try await skyRunner.run(Self.blankSquare(side: model.side))
        case .water: _ = try await waterRunner.run(Self.blankSquare(side: model.side))
        case .subject: _ = try await subjectRunner.run(Self.blankSquare(side: model.side))
        case .matte: _ = try await matteRunner.run(tile: [Float16](repeating: 0, count: 4 * model.side * model.side))
        }
    }

    /// A square of zeros: the inputs' values do not matter to the shaders compiled.
    static func blankSquare(side: Int) -> ModelSquare {
        ModelSquare(layout: ModelSquareLayout(side: side, width: side, height: side), input: [Float16](repeating: 0, count: 3 * side * side))
    }

    public func deleteCompiledCopies() throws {
        var ledger = readLedger()
        for (name, entry) in ledger.models {
            try? AIModelCache.deleteEntry(referencedBy: entry.bookmark)
            ledger.models[name] = nil
        }
        for model in BundledMaskModel.allCases {
            if let url = try? url(of: model) { try? AIModelCache.default.deleteEntries(for: url) }
        }
        try writeLedger(ledger)
    }

    public func sky(for picture: MaskInputPicture) async throws -> SkyOutputs {
        try await load(.sky)
        return try await skyRunner.run(ModelSquare(picture, side: SkyModelRunner.side, padding: SkyModelRunner.padding))
    }

    public func water(for picture: MaskInputPicture, keepLoaded: Bool = false) async throws -> EomtMaps {
        try await using(.water, keepLoaded: keepLoaded) {
            try await waterRunner.run(ModelSquare(picture, side: EomtModelRunner.side, padding: EomtModelRunner.padding))
        }
    }

    public func subject(for picture: MaskInputPicture, keepLoaded: Bool = false) async throws -> S3odOutputs {
        async let _ = load(.subject)
        let square = ModelSquare(picture, side: S3odModelRunner.side, padding: S3odModelRunner.padding)
        return try await using(.subject, keepLoaded: keepLoaded) { try await subjectRunner.run(square) }
    }

    public func matte(seed: MaskRaster, on picture: MaskInputPicture, keepLoaded: Bool = false) async throws -> SubjectMatte.Result {
        try await using(.matte, keepLoaded: keepLoaded) {
            let runner = matteRunner
            return try await picture.withPixelsAsync { bytes, rowBytes in
                try await SubjectMatte.alpha(seed: seed, picturePixels: bytes, width: picture.width, height: picture.height, rowBytes: rowBytes,
                                             bytesPerPixel: MaskInputPicture.bytesPerPixel, run: { try await runner.run(tile: $0) })
            }
        }
    }

    private func using<T>(_ model: BundledMaskModel, keepLoaded: Bool, _ run: () async throws -> T) async throws -> T {
        do {
            try await load(model)
            let made = try await run()
            if !keepLoaded { await unload(model) }
            return made
        } catch {
            if !keepLoaded { await unload(model) }
            throw error
        }
    }

    public func unloadSky() async { await skyRunner.unload() }

    public func unloadAll() async {
        for model in BundledMaskModel.allCases { await unload(model) }
    }
}

public struct MaskPreparationReport: Sendable {
    public var osBuild: String
    public var staleDeleted: [BundledMaskModel] = []
    public var staleNotFound: [BundledMaskModel] = []
    public var specialiseSeconds: [BundledMaskModel: Double] = [:]
    public var warmSeconds: [BundledMaskModel: Double] = [:]
}
