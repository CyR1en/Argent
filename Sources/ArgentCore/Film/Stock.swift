import CryptoKit
import Darwin
import Foundation
import simd

public enum StockError: Error, CustomStringConvertible {
    case unreadableManifest(URL, reason: String)
    case unsupportedSchema(Int)
    case badValue(String)
    case unreadableCube(String, reason: String)
    case unreadableBinary(String, reason: String)
    case sizeMismatch(file: String, manifest: Int, found: Int)
    case assetMismatch(file: String, reason: String)
    case unknownVariant(kind: String, id: String)

    public var description: String {
        switch self {
        case .unreadableManifest(let url, let reason): return "Could not read the stock manifest at \(url.path): \(reason)"
        case .unsupportedSchema(let n):
            return "Stock manifest schema \(n) is not supported; this build reads schemas \(Stock.supportedSchemas.lowerBound) through \(Stock.supportedSchemas.upperBound)."
        case .badValue(let what): return "Stock manifest is invalid: \(what)."
        case .unreadableCube(let file, let reason): return "Could not read \(file): \(reason)"
        case .unreadableBinary(let file, let reason): return "Could not read \(file): \(reason)"
        case .sizeMismatch(let file, let manifest, let found):
            return "\(file) is \(found)^3 but the manifest says \(manifest)^3."
        case .assetMismatch(let file, let reason): return "Stock asset \(file) \(reason)."
        case .unknownVariant(let kind, let id): return "The stock has no \(kind) '\(id)'."
        }
    }
}

public enum NegativeCoordinateSpace: String, Sendable, Equatable, Hashable, Codable {
    case sceneLog
    case layerLog
}

public enum PrintMedium: String, Sendable, Equatable, Hashable, Codable, CaseIterable {
    case reflection
    case projection
    case silver
}

public enum FilmFormat: String, Sendable, Equatable, Hashable, Codable, CaseIterable {
    case mm35 = "35mm"
    case mm120 = "120"

    public var longEdgeMicrometres: Float {
        switch self {
        case .mm35: return 36_000
        case .mm120: return 56_000
        }
    }

    public var displayName: String {
        switch self {
        case .mm35: return "35 mm"
        case .mm120: return "120"
        }
    }
}

public struct ExposureTransform: Sendable, Equatable {
    /// The matrix in simd's column-major storage, so `matrix * v` applies the manifest's rows to `v`.
    public var matrix: simd_float3x3
    public var softFloorEpsilon: Float
    public var nativeReferenceGray: SIMD3<Float>

    public init(matrix: simd_float3x3, softFloorEpsilon: Float = 0.02,
                nativeReferenceGray: SIMD3<Float> = SIMD3<Float>(repeating: 1)) {
        self.matrix = matrix
        self.softFloorEpsilon = softFloorEpsilon
        self.nativeReferenceGray = nativeReferenceGray
    }

    public init(rows: [SIMD3<Float>], softFloorEpsilon: Float = 0.02,
                nativeReferenceGray: SIMD3<Float> = SIMD3<Float>(repeating: 1)) {
        precondition(rows.count == 3, "an exposure transform has three rows")
        self.init(matrix: simd_float3x3(rows: rows), softFloorEpsilon: softFloorEpsilon,
                  nativeReferenceGray: nativeReferenceGray)
    }

    public func row(_ index: Int) -> SIMD3<Float> { matrix.transpose[index] }
    public func column(_ index: Int) -> SIMD3<Float> { matrix[index] }
    public var rows: [[Float]] { (0..<3).map { let r = row($0); return [r.x, r.y, r.z] } }
    public func apply(_ v: SIMD3<Float>) -> SIMD3<Float> { matrix * v }
}

public struct EmulsionOptics: Sendable, Equatable, Codable {
    public struct Turbidity: Sendable, Equatable, Codable {
        public var sigmaUm: SIMD3<Float>
        public var wideWeight: SIMD3<Float>
        public var wideRatio: Float

        public init(sigmaUm: SIMD3<Float>, wideWeight: SIMD3<Float>, wideRatio: Float) {
            self.sigmaUm = sigmaUm
            self.wideWeight = wideWeight
            self.wideRatio = wideRatio
        }
    }

    public struct Adjacency: Sendable, Equatable, Codable {
        public var gain: SIMD3<Float>
        public var radiusUm: SIMD3<Float>
        public var narrowRatio: Float

        public init(gain: SIMD3<Float>, radiusUm: SIMD3<Float>, narrowRatio: Float) {
            self.gain = gain
            self.radiusUm = radiusUm
            self.narrowRatio = narrowRatio
        }
    }

    public var turbidity: Turbidity
    public var adjacency: Adjacency

    public init(turbidity: Turbidity, adjacency: Adjacency) {
        self.turbidity = turbidity
        self.adjacency = adjacency
    }

    public static let maxTurbiditySigmaUm: Float = 100
    public static let maxTurbidityWideRatio: Float = 20
    public static let maxWideRadiusUm: Float = 300
    public static let maxAdjacencyGain: Float = 4

    func validate() throws {
        let t = turbidity, a = adjacency
        guard t.sigmaUm.isPositiveFinite, t.sigmaUm.max() <= Self.maxTurbiditySigmaUm,
              t.wideWeight.isFinite, t.wideWeight.min() >= 0, t.wideWeight.max() <= 1,
              t.wideRatio.isFinite, t.wideRatio >= 1, t.wideRatio <= Self.maxTurbidityWideRatio,
              (t.sigmaUm * t.wideRatio).max() <= Self.maxWideRadiusUm else {
            throw StockError.badValue("optics.turbidity needs bounded positive sigmaUm, wideWeight in 0...1 and wideRatio in 1...\(Int(Self.maxTurbidityWideRatio))")
        }
        guard a.gain.isFinite, a.gain.min() >= 0, a.gain.max() <= Self.maxAdjacencyGain,
              a.radiusUm.isPositiveFinite, a.radiusUm.max() <= Self.maxWideRadiusUm,
              a.narrowRatio.isFinite, a.narrowRatio > 0, a.narrowRatio < 1 else {
            throw StockError.badValue("optics.adjacency needs bounded non-negative gain, positive radiusUm <= \(Int(Self.maxWideRadiusUm)) and narrowRatio in (0, 1)")
        }
    }
}

public struct StructuralGrain: Sendable, Equatable, Codable {
    public var modelVersion: Int
    public var positiveToeLaw: String
    public var bandCloudDiametersUm: [Float]
    public var fineVarianceShare48: [Float]
    public var densityKnotsNet: [Float]
    public var fogSigma48: SIMD3<Float>

    public init(modelVersion: Int, positiveToeLaw: String, bandCloudDiametersUm: [Float], fineVarianceShare48: [Float],
                densityKnotsNet: [Float], fogSigma48: SIMD3<Float>) {
        self.modelVersion = modelVersion
        self.positiveToeLaw = positiveToeLaw
        self.bandCloudDiametersUm = bandCloudDiametersUm
        self.fineVarianceShare48 = fineVarianceShare48
        self.densityKnotsNet = densityKnotsNet
        self.fogSigma48 = fogSigma48
    }

    func validate() throws {
        guard modelVersion >= 1, !positiveToeLaw.trimmingCharacters(in: .whitespaces).isEmpty else {
            throw StockError.badValue("structuralGrain needs a modelVersion >= 1 and a positiveToeLaw")
        }
        guard !bandCloudDiametersUm.isEmpty, bandCloudDiametersUm.allSatisfy({ $0.isFinite && $0 > 0 }) else {
            throw StockError.badValue("structuralGrain.bandCloudDiametersUm must be positive")
        }
        guard densityKnotsNet.count >= 2, densityKnotsNet.allSatisfy(\.isFinite),
              zip(densityKnotsNet, densityKnotsNet.dropFirst()).allSatisfy({ $0 < $1 }) else {
            throw StockError.badValue("structuralGrain.densityKnotsNet must be finite and strictly increasing")
        }
        guard fineVarianceShare48.count == densityKnotsNet.count,
              fineVarianceShare48.allSatisfy({ $0.isFinite && (0...1).contains($0) }) else {
            throw StockError.badValue("structuralGrain.fineVarianceShare48 needs one share in 0...1 per density knot")
        }
        guard fogSigma48.isFinite, fogSigma48.min() >= 0 else {
            throw StockError.badValue("structuralGrain.fogSigma48 must be non-negative")
        }
    }
}

public struct CaptureResponse: Sendable, Equatable {
    public struct IlluminantTransform: Sendable, Equatable {
        public var displayName: String
        /// `K_L` in simd's column-major storage; the manifest writes it row-major, and `K_L * 1 = 1`.
        public var matrix: simd_float3x3
        public var targetGain: SIMD3<Float>
        public var cameraGray: SIMD3<Float>

        public init(displayName: String, matrix: simd_float3x3, targetGain: SIMD3<Float>, cameraGray: SIMD3<Float>) {
            self.displayName = displayName
            self.matrix = matrix
            self.targetGain = targetGain
            self.cameraGray = cameraGray
        }
    }

    public var nativeIlluminant: String
    public var illuminants: [String: IlluminantTransform]

    public init(nativeIlluminant: String, illuminants: [String: IlluminantTransform]) {
        self.nativeIlluminant = nativeIlluminant
        self.illuminants = illuminants
    }
}

extension Stock {
    public func captureIlluminant(_ id: String?) -> String? {
        guard let id, let response = captureResponse, let light = response.illuminants[id] else { return nil }
        if id == response.nativeIlluminant, let native = exposureTransform, light.matrix == native.matrix,
           light.cameraGray == native.nativeReferenceGray, light.targetGain == SIMD3(repeating: 1) {
            return nil
        }
        return id
    }

    public func captureTransform(_ id: String?) -> CaptureResponse.IlluminantTransform? {
        captureIlluminant(id).flatMap { captureResponse?.illuminants[$0] }
    }
}

public struct ProcessVariant: Sendable {
    public let id: String
    public let displayName: String
    public let provenance: String
    public let densityRange: Float
    public let negative: LUT3D
    public let print: LUT3D?
    public let exposurePerUnit: SIMD3<Float>?
    public let exposureJacobian: simd_float3x3?
    public let grain: GrainTable?
    public let negativeFile: String
    public let negativeBinary: String?
    public let printFile: String?
    public let printBinary: String?

    public init(id: String, displayName: String, provenance: String, densityRange: Float, negative: LUT3D,
                print: LUT3D? = nil, exposurePerUnit: SIMD3<Float>? = nil, exposureJacobian: simd_float3x3? = nil,
                grain: GrainTable? = nil, negativeFile: String? = nil, negativeBinary: String? = nil, printFile: String? = nil,
                printBinary: String? = nil) {
        self.id = id
        self.displayName = displayName
        self.provenance = provenance
        self.densityRange = densityRange
        self.negative = negative
        self.print = print
        self.exposurePerUnit = exposurePerUnit
        self.exposureJacobian = exposureJacobian
        self.grain = grain
        self.negativeFile = negativeFile ?? "process-\(id)-negative.cube"
        self.negativeBinary = negativeBinary
        self.printFile = print == nil ? nil : printFile ?? "process-\(id)-print.cube"
        self.printBinary = print == nil ? nil : printBinary
    }
}

public struct PrintMediumVariant: Sendable {
    public let id: String
    public let displayName: String
    public let medium: PrintMedium
    public let modelledPrint: String?
    public let print: LUT3D
    public let exposurePerUnit: SIMD3<Float>
    public let exposureJacobian: simd_float3x3?
    public let enlargerGlare: Float?
    public let splitPrint: SplitOpticalPrint?
    public let file: String
    public let binary: String?

    public init(id: String, displayName: String, medium: PrintMedium, modelledPrint: String? = nil, print: LUT3D,
                exposurePerUnit: SIMD3<Float>, exposureJacobian: simd_float3x3? = nil, enlargerGlare: Float? = nil,
                splitPrint: SplitOpticalPrint? = nil, file: String? = nil, binary: String? = nil) {
        self.id = id
        self.displayName = displayName
        self.medium = medium
        self.modelledPrint = modelledPrint
        self.print = print
        self.exposurePerUnit = exposurePerUnit
        self.exposureJacobian = exposureJacobian
        self.enlargerGlare = enlargerGlare
        self.splitPrint = splitPrint
        self.file = file ?? "print-\(id).cube"
        self.binary = binary
    }
}

public struct Stock: Sendable {
    public static let manifestName = "stock.json"
    public static let specFileName = "spec.json"
    public static let userIDPrefix = "user-"
    public static let supportedSchemas = 1...3

    public enum Origin: String, Sendable, Equatable, Hashable, Codable {
        case bundled
        case userBuilt
        case userImported
    }

    public struct CanisterColor: Sendable, Equatable, Hashable, Codable {
        public var red: Float
        public var green: Float
        public var blue: Float

        public init(red: Float, green: Float, blue: Float) {
            self.red = red
            self.green = green
            self.blue = blue
        }

        public var components: [Float] { [red, green, blue] }
    }

    public let id: String
    public let displayName: String
    public let modelledFilm: String?
    public private(set) var modelledPrint: String?
    public let status: String
    public let origin: Origin
    public let canisterColor: CanisterColor?
    public let characterLine: String?
    public let hasSpec: Bool
    public let boxSpeed: Float
    public private(set) var densityRange: Float
    public private(set) var exposurePerUnit: SIMD3<Float>
    public private(set) var exposureJacobian: simd_float3x3?
    public private(set) var negative: LUT3D
    public private(set) var print: LUT3D
    public private(set) var grain: GrainTable?
    public let halation: Halation?
    public let monochrome: MonochromeFilm?
    public let monochromeGrain: Bool
    public let scenePresence: Presence?
    public let scenePresenceReference: Float?
    public let captureIlluminantKelvin: Float?

    public let manifestSchema: Int
    public let emulationRevision: String?
    public let negativeCoordinateSpace: NegativeCoordinateSpace
    public let exposureTransform: ExposureTransform?
    public private(set) var printMedium: PrintMedium
    public let optics: EmulsionOptics?
    public let structuralGrain: StructuralGrain?
    public let captureResponse: CaptureResponse?
    public let processVariants: [ProcessVariant]
    public let printVariants: [PrintMediumVariant]
    public let assetDigests: [String: String]
    public let sourceDirectory: URL?
    public let declaredAssetFiles: [String]
    public private(set) var resolvedProcessID: String?
    public private(set) var resolvedPrintMediumID: String?
    public private(set) var printExposureMap: PrintExposureMap

    /// Repeated resolutions of one loaded revision share their sampler tables.
    /// Include both variants without hashing the LUTs for every frame.
    package struct CacheID: Hashable, Sendable {
        let load: UUID
        let processID: String?
        let printMediumID: String?
    }

    private let loadID = UUID()
    package var cacheID: CacheID {
        CacheID(load: loadID, processID: resolvedProcessID, printMediumID: resolvedPrintMediumID)
    }

    public var isUserStock: Bool { origin != .bundled }

    public struct Halation: Sendable, Equatable {
        public enum GreenShareMode: String, Sendable, Equatable, Hashable, Codable {
            case returnRatio
            case transportFraction
        }

        public var strength: Float
        public var greenShare: Float
        public var radiusMicrometres: Float
        public var greenShareMode: GreenShareMode
        public var thresholdStops: Float
        public var ringWeights: [Float]?
        public var baseThicknessMicrometres: Float?

        public init(strength: Float, greenShare: Float, radiusMicrometres: Float,
                    greenShareMode: GreenShareMode = .returnRatio, thresholdStops: Float = 2.5,
                    ringWeights: [Float]? = nil, baseThicknessMicrometres: Float? = nil) {
            self.strength = strength
            self.greenShare = greenShare
            self.radiusMicrometres = radiusMicrometres
            self.greenShareMode = greenShareMode
            self.thresholdStops = thresholdStops
            self.ringWeights = ringWeights
            self.baseThicknessMicrometres = baseThicknessMicrometres
        }
    }

    public init(id: String, displayName: String, modelledFilm: String? = nil, status: String, boxSpeed: Float,
                densityRange: Float, exposurePerUnit: SIMD3<Float> = SIMD3<Float>(repeating: 1),
                exposureJacobian: simd_float3x3? = nil, negative: LUT3D,
                print: LUT3D, grain: GrainTable? = nil, halation: Halation? = nil, modelledPrint: String? = nil,
                monochrome: MonochromeFilm? = nil, origin: Origin = .bundled, canisterColor: CanisterColor? = nil,
                characterLine: String? = nil, hasSpec: Bool = false, monochromeGrain: Bool = false,
                scenePresence: Presence? = nil, scenePresenceReference: Float? = nil,
                captureIlluminantKelvin: Float? = nil, manifestSchema: Int = 2, emulationRevision: String? = nil,
                negativeCoordinateSpace: NegativeCoordinateSpace = .sceneLog,
                exposureTransform: ExposureTransform? = nil, printMedium: PrintMedium? = nil,
                optics: EmulsionOptics? = nil, structuralGrain: StructuralGrain? = nil,
                captureResponse: CaptureResponse? = nil, processVariants: [ProcessVariant] = [],
                printVariants: [PrintMediumVariant] = [], assetDigests: [String: String] = [:],
                sourceDirectory: URL? = nil, declaredAssetFiles: [String] = []) {
        self.grain = grain
        self.halation = halation
        self.monochrome = monochrome
        self.monochromeGrain = monochromeGrain
        self.scenePresence = scenePresence
        self.scenePresenceReference = scenePresenceReference
        self.captureIlluminantKelvin = captureIlluminantKelvin
        self.origin = origin
        self.canisterColor = canisterColor
        self.characterLine = characterLine
        self.hasSpec = hasSpec
        self.id = id
        self.displayName = displayName
        self.modelledFilm = modelledFilm
        self.modelledPrint = modelledPrint
        self.status = status
        self.boxSpeed = boxSpeed
        self.densityRange = densityRange
        self.exposurePerUnit = exposurePerUnit
        self.exposureJacobian = exposureJacobian
        self.negative = negative
        self.print = print
        self.manifestSchema = manifestSchema
        self.emulationRevision = emulationRevision
        self.negativeCoordinateSpace = negativeCoordinateSpace
        self.exposureTransform = exposureTransform
        self.printMedium = printMedium ?? Self.inferredPrintMedium(modelledPrint: modelledPrint, monochrome: monochrome)
        self.optics = optics
        self.structuralGrain = structuralGrain
        self.captureResponse = captureResponse
        self.processVariants = processVariants
        self.printVariants = printVariants
        self.assetDigests = assetDigests
        self.sourceDirectory = sourceDirectory
        self.declaredAssetFiles = declaredAssetFiles
        self.printExposureMap = PrintExposureMap(densityRange: densityRange, exposurePerUnit: exposurePerUnit, jacobian: exposureJacobian)
    }

    public static func inferredPrintMedium(modelledPrint: String?, monochrome: MonochromeFilm?) -> PrintMedium {
        if monochrome != nil { return .silver }
        return modelledPrint == nil ? .reflection : .projection
    }

    public func resolved(processID: String?, printMediumID: String?) throws -> Stock {
        if processID == resolvedProcessID && printMediumID == resolvedPrintMediumID { return self }
        guard resolvedProcessID == nil, resolvedPrintMediumID == nil else {
            throw StockError.badValue("stock \(id) is already resolved to another process or print medium")
        }
        var view = self
        var jacobianRange = densityRange
        if let processID {
            guard let process = processVariants.first(where: { $0.id == processID }) else {
                throw StockError.unknownVariant(kind: "process", id: processID)
            }
            view.negative = process.negative
            view.densityRange = process.densityRange
            if let grain = process.grain { view.grain = grain }
            if let print = process.print { view.print = print }
            if let exposure = process.exposurePerUnit {
                view.exposurePerUnit = exposure
                view.exposureJacobian = process.exposureJacobian
                jacobianRange = process.densityRange
            }
            view.resolvedProcessID = processID
        }
        if let printMediumID {
            guard let medium = printVariants.first(where: { $0.id == printMediumID }) else {
                throw StockError.unknownVariant(kind: "print medium", id: printMediumID)
            }
            view.print = medium.print
            view.exposurePerUnit = medium.exposurePerUnit
            view.exposureJacobian = medium.exposureJacobian
            jacobianRange = densityRange
            view.printMedium = medium.medium
            view.modelledPrint = medium.medium == .projection ? medium.modelledPrint ?? medium.displayName : nil
            view.resolvedPrintMediumID = printMediumID
        }
        if let jacobian = view.exposureJacobian, jacobianRange != view.densityRange {
            view.exposureJacobian = jacobian * (view.densityRange / jacobianRange)
        }
        view.printExposureMap = PrintExposureMap(densityRange: view.densityRange, exposurePerUnit: view.exposurePerUnit,
                                                 jacobian: view.exposureJacobian)
        return view
    }

    public func processVariant(_ processID: String) -> ProcessVariant? { processVariants.first { $0.id == processID } }
    public func printVariant(_ printMediumID: String) -> PrintMediumVariant? { printVariants.first { $0.id == printMediumID } }

    public static func load(from directory: URL, origin: Origin = .bundled, sharedAssets: [URL] = []) throws -> Stock {
        let manifestURL = directory.appendingPathComponent(manifestName)
        let data: Data
        do {
            data = try Data(contentsOf: manifestURL)
        } catch {
            throw StockError.unreadableManifest(manifestURL, reason: error.localizedDescription)
        }
        let detectedSchema = Self.quickDetectSchema(data)
        if detectedSchema == 3 {
            return try loadSchema3(data, from: directory, manifestURL: manifestURL, origin: origin, sharedAssets: sharedAssets)
        }
        if detectedSchema == nil {
            struct Header: Decodable { var schema: Int }
            if let header = try? JSONDecoder().decode(Header.self, from: data), header.schema == 3 {
                return try loadSchema3(data, from: directory, manifestURL: manifestURL, origin: origin, sharedAssets: sharedAssets)
            }
        }
        let manifest: Manifest
        do {
            manifest = try JSONDecoder().decode(Manifest.self, from: data)
        } catch {
            throw StockError.unreadableManifest(manifestURL, reason: "\(error)")
        }
        guard supportedSchemas.contains(manifest.schema) else { throw StockError.unsupportedSchema(manifest.schema) }
        guard manifest.boxSpeed > 0 else { throw StockError.badValue("boxSpeed must be positive") }
        guard manifest.densityRange > 0 else { throw StockError.badValue("densityRange must be positive") }

        let encoding = LogEncoding(stopsBelowMidGray: manifest.negative.logEncoding.stopsBelowMidGray,
                                   stopsAboveMidGray: manifest.negative.logEncoding.stopsAboveMidGray,
                                   midGray: manifest.negative.logEncoding.midGray)
        guard encoding.range > 0, encoding.midGray > 0 else { throw StockError.badValue("logEncoding is degenerate") }

        if manifest.schema >= 2, manifest.print.exposurePerUnit == nil {
            throw StockError.badValue("schema \(manifest.schema) needs print.exposurePerUnit")
        }
        var exposurePerUnit = SIMD3<Float>(repeating: 1)
        if let values = manifest.print.exposurePerUnit {
            exposurePerUnit = try positiveTriple(values, "print.exposurePerUnit")
        }

        let grain = try manifest.grain.map { try grainTable($0) }
        let halation = try manifest.halation.flatMap { try legacyHalation($0) }
        let canister = try manifest.canisterColor.map(canisterColor(_:))
        let characterLine = manifest.characterLine
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .flatMap { $0.isEmpty ? nil : $0 }
        let dirFD = open(directory.path, O_RDONLY | O_DIRECTORY)
        defer { if dirFD >= 0 { close(dirFD) } }
        var specStat = stat()
        let hasSpec = dirFD >= 0 && fstatat(dirFD, specFileName, &specStat, 0) == 0
        try validatePresence(manifest.scenePresence, reference: manifest.scenePresenceReference)
        let captureIlluminantKelvin = try validatedKelvin(manifest.bake?.captureIlluminantKelvin)

        let declared = [manifest.negative.file, manifest.negative.binary, manifest.print.file, manifest.print.binary]
        var negResult: Result<LUT3D, Error>!
        var printResult: Result<LUT3D, Error>!
        withUnsafeMutablePointer(to: &negResult) { negPtr in
            withUnsafeMutablePointer(to: &printResult) { printPtr in
                let outNeg = UncheckedBox(negPtr)
                let outPrint = UncheckedBox(printPtr)
                DispatchQueue.concurrentPerform(iterations: 2) { idx in
                    if idx == 0 {
                        outNeg.value.pointee = Result {
                            try loadLUT(cube: manifest.negative.file, binary: manifest.negative.binary,
                                        size: manifest.negative.size, encoding: encoding, in: directory, dirFD: dirFD)
                        }
                    } else {
                        outPrint.value.pointee = Result {
                            try loadLUT(cube: manifest.print.file, binary: manifest.print.binary,
                                        size: manifest.print.size, encoding: LogEncoding(), in: directory, dirFD: dirFD)
                        }
                    }
                }
            }
        }
        let negativeLUT = try negResult.get()
        let printLUT = try printResult.get()
        return Stock(
            id: manifest.id, displayName: manifest.displayName,
            modelledFilm: manifest.modelledFilm.flatMap { $0.isEmpty ? nil : $0 }, status: manifest.status,
            boxSpeed: manifest.boxSpeed, densityRange: manifest.densityRange, exposurePerUnit: exposurePerUnit,
            negative: negativeLUT,
            print: printLUT,
            grain: grain, halation: halation, modelledPrint: manifest.modelledPrint,
            origin: origin, canisterColor: canister, characterLine: characterLine, hasSpec: hasSpec,
            monochromeGrain: manifest.monochromeGrain ?? false,
            scenePresence: manifest.scenePresence, scenePresenceReference: manifest.scenePresenceReference,
            captureIlluminantKelvin: captureIlluminantKelvin, manifestSchema: manifest.schema,
            sourceDirectory: directory, declaredAssetFiles: Array(Set(declared.compactMap { $0 })).sorted())
    }

    public func write(to directory: URL) throws {
        if manifestSchema >= 3 { return try writeSchema3(to: directory) }
        guard exposureJacobian == nil else { throw StockError.badValue("a schema 2 stock cannot carry print.exposureJacobian") }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let negativeBinary = "negative.lut3d"
        let printBinary = "print.lut3d"
        try negative.binaryData().write(to: directory.appendingPathComponent(negativeBinary), options: .atomic)
        try print.binaryData().write(to: directory.appendingPathComponent(printBinary), options: .atomic)

        let manifest = Manifest(
            schema: 2,
            id: id,
            displayName: displayName,
            modelledFilm: modelledFilm,
            modelledPrint: modelledPrint,
            status: status,
            boxSpeed: boxSpeed,
            densityRange: densityRange,
            canisterColor: canisterColor?.components,
            characterLine: characterLine,
            negative: .init(
                file: "negative.cube",
                binary: negativeBinary,
                size: negative.size,
                logEncoding: .init(negative.encoding)
            ),
            print: .init(
                file: "print.cube",
                binary: printBinary,
                size: print.size,
                exposurePerUnit: exposurePerUnit.array
            ),
            grain: grain.map { .init(amounts: $0.amounts, sigma48: $0.sigma48) },
            halation: halation.map { .init(strength: $0.strength, greenShare: $0.greenShare, radiusMicrometres: $0.radiusMicrometres) },
            monochromeGrain: monochromeGrain ? true : nil, scenePresence: scenePresence,
            scenePresenceReference: scenePresenceReference,
            bake: captureIlluminantKelvin.map { .init(captureIlluminantKelvin: $0) }
        )
        try Self.manifestEncoder.encode(manifest).write(to: directory.appendingPathComponent(Self.manifestName), options: .atomic)
    }

    public var afterLine: String? {
        guard let modelledFilm else { return nil }
        if let modelledPrint {
            return "After \(modelledFilm) on \(modelledPrint): Argent's projection model, based on published data."
        }
        let basis: String
        switch status {
        case "datasheet": basis = ", built from its published datasheet"
        case "fitted": basis = ", built from its published datasheet and fitted to lab scans"
        case "approximation": return "After \(modelledFilm): Argent's approximation, using proxy data and not fitted to scans."
        default: basis = ""
        }
        return "After \(modelledFilm): Argent's model of the film\(basis)."
    }

    private struct UncheckedBox<T>: @unchecked Sendable {
        let value: T
        init(_ value: T) { self.value = value }
    }

    private static let hexDigits: [UInt8] = Array("0123456789abcdef".utf8)

    private static func quickDetectSchema(_ data: Data) -> Int? {
        return data.withUnsafeBytes { raw -> Int? in
            let n = raw.count
            guard n >= 12, let ptr = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return nil }
            let quote = UInt8(ascii: "\""), backslash = UInt8(ascii: "\\"), openBrace = UInt8(ascii: "{"), closeBrace = UInt8(ascii: "}")
            let colon = UInt8(ascii: ":"), comma = UInt8(ascii: ","), zero = UInt8(ascii: "0"), nine = UInt8(ascii: "9")
            let space = UInt8(ascii: " "), tab = UInt8(ascii: "\t"), lineFeed = UInt8(ascii: "\n"), carriageReturn = UInt8(ascii: "\r")
            let key = Array("schema".utf8)
            var i = 0
            var depth = 0
            var inString = false
            while i < n {
                let b = ptr[i]
                if inString {
                    if b == backslash { i &+= 2; continue }
                    if b == quote { inString = false }
                    i &+= 1
                    continue
                }
                if b == openBrace { depth &+= 1; i &+= 1; continue }
                if b == closeBrace { depth &-= 1; i &+= 1; continue }
                if b == quote {
                    if depth == 1 && i &+ 9 < n &&
                       ptr[i &+ 1] == key[0] && ptr[i &+ 2] == key[1] && ptr[i &+ 3] == key[2] &&
                       ptr[i &+ 4] == key[3] && ptr[i &+ 5] == key[4] && ptr[i &+ 6] == key[5] &&
                       ptr[i &+ 7] == quote {
                        var j = i &+ 8
                        while j < n && (ptr[j] == space || ptr[j] == tab || ptr[j] == lineFeed || ptr[j] == carriageReturn) { j &+= 1 }
                        if j < n && ptr[j] == colon {
                            j &+= 1
                            while j < n && (ptr[j] == space || ptr[j] == tab || ptr[j] == lineFeed || ptr[j] == carriageReturn) { j &+= 1 }
                            if j < n && ptr[j] >= zero && ptr[j] <= nine {
                                var val = 0
                                while j < n && ptr[j] >= zero && ptr[j] <= nine {
                                    guard val < 100_000_000_000_000_000 else { return nil }
                                    val = val * 10 + Int(ptr[j] - zero)
                                    j &+= 1
                                }
                                if j < n && (ptr[j] == comma || ptr[j] == closeBrace || ptr[j] == space || ptr[j] == tab || ptr[j] == lineFeed || ptr[j] == carriageReturn) {
                                    return val
                                }
                            }
                            return nil
                        }
                    }
                    inString = true
                }
                i &+= 1
            }
            return nil
        }
    }

    public static func sha256Hex(_ data: Data) -> String {
        let digest = SHA256.hash(data: data)
        var out = [UInt8](repeating: 0, count: 64)
        var i = 0
        for byte in digest {
            out[i] = hexDigits[Int(byte >> 4)]
            out[i &+ 1] = hexDigits[Int(byte & 0x0F)]
            i &+= 2
        }
        return String(decoding: out, as: UTF8.self)
    }

    public static func isPlainFileName(_ name: String) -> Bool {
        // Through `URL`, which refuses more than a slash, a backslash and a NUL: a name opening on U+FEFF, for one.
        !name.isEmpty && name == URL(fileURLWithPath: name).lastPathComponent && name != ".." && name != "."
            && !name.contains("/") && !name.contains("\\")
    }

    private static let manifestEncoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return encoder
    }()

    private static func positiveTriple(_ values: [Float], _ name: String) throws -> SIMD3<Float> {
        guard values.count == 3 else { throw StockError.badValue("\(name) must have three values") }
        guard values.allSatisfy({ $0 > 0 && $0.isFinite }) else { throw StockError.badValue("\(name) must be positive") }
        return SIMD3<Float>(values[0], values[1], values[2])
    }

    private static func grainTable(_ table: Manifest.Grain, ordered: Bool = false) throws -> GrainTable {
        guard table.amounts.count == table.sigma48.count, table.amounts.count >= 2,
              table.amounts.allSatisfy({ $0.count == 3 }), table.sigma48.allSatisfy({ $0.count == 3 && $0.allSatisfy { $0 >= 0 } })
        else { throw StockError.badValue("grain needs matching rows of three amounts and three non-negative sigmas") }
        if ordered {
            guard table.amounts.allSatisfy({ $0.allSatisfy(\.isFinite) }), table.sigma48.allSatisfy({ $0.allSatisfy(\.isFinite) }),
                  (0..<3).allSatisfy({ layer in zip(table.amounts, table.amounts.dropFirst()).allSatisfy { $0[layer] <= $1[layer] } })
            else { throw StockError.badValue("grain amounts must be finite and ordered along each layer") }
        }
        return GrainTable(amounts: table.amounts, sigma48: table.sigma48)
    }

    private static func legacyHalation(_ h: Manifest.HalationEntry) throws -> Halation? {
        guard h.strength.isFinite, h.strength >= 0,
              h.greenShare.isFinite, (0...1).contains(h.greenShare),
              h.radiusMicrometres.isFinite, h.radiusMicrometres >= 0,
              h.strength == 0 || h.radiusMicrometres > 0 else {
            throw StockError.badValue("halation needs finite strength >= 0, greenShare in 0...1, and a positive radiusMicrometres when enabled")
        }
        return h.strength > 0
            ? Halation(strength: h.strength, greenShare: h.greenShare, radiusMicrometres: h.radiusMicrometres) : nil
    }

    private static func canisterColor(_ color: [Float]) throws -> CanisterColor {
        guard color.count == 3, color.allSatisfy({ $0.isFinite && (0...1).contains($0) }) else {
            throw StockError.badValue("canisterColor must have three finite values in 0...1")
        }
        return CanisterColor(red: color[0], green: color[1], blue: color[2])
    }

    private static func validatePresence(_ presence: Presence?, reference: Float?) throws {
        guard let presence else { return }
        guard !presence.acts(in: .print), let reference, (-32...32).contains(reference) else {
            throw StockError.badValue("Invalid stock scene Presence")
        }
        try presence.validateSupportedVersion()
    }

    private static func validatedKelvin(_ kelvin: Float?) throws -> Float? {
        if let kelvin {
            guard kelvin.isFinite, (1000...25000).contains(kelvin) else {
                throw StockError.badValue("captureIlluminantKelvin must be between 1000 and 25000")
            }
        }
        return kelvin
    }

    private static func readRegularFileData(named name: String, in directory: URL, dirFD: Int32 = -1) throws -> Data {
        let file = try openRegularFile(named: name, in: directory, dirFD: dirFD)
        defer { close(file.fd) }
        return try readAll(fd: file.fd, size: file.size)
    }

    private static func openRegularFile(named name: String, in directory: URL, dirFD: Int32 = -1) throws -> (fd: Int32, size: Int) {
        try validatePlainFileName(name)
        let ownFD = dirFD < 0
        let activeDirFD = ownFD ? open(directory.path, O_RDONLY | O_DIRECTORY) : dirFD
        guard activeDirFD >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .ENOENT) }
        defer { if ownFD { close(activeDirFD) } }
        // Not blocking, so a FIFO opens at once, with no writer, and is refused below as not a regular file rather than waited on.
        // A regular file reads as it would without it.
        let fd = openat(activeDirFD, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else {
            if errno == ELOOP {
                throw StockError.badValue("\(name) must be a regular file inside the stock folder, not a symbolic link")
            }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .ENOENT)
        }
        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else {
            close(fd)
            throw StockError.badValue("\(name) must be a regular file inside the stock folder")
        }
        return (fd, Int(st.st_size))
    }

    private static func readAll(fd: Int32, size: Int) throws -> Data {
        guard size > 0 else { return Data() }
        guard let raw = malloc(size) else { throw POSIXError(.ENOMEM) }
        var total = 0
        while total < size {
            let n = Darwin.read(fd, raw.advanced(by: total), size - total)
            if n > 0 {
                total += n
            } else if n == 0 {
                break
            } else if errno == EINTR {
                continue
            } else {
                let err = errno
                free(raw)
                throw POSIXError(POSIXErrorCode(rawValue: err) ?? .EIO)
            }
        }
        return Data(bytesNoCopy: raw, count: total, deallocator: .free)
    }

    private static func hasRegularFile(named name: String, in directory: URL, dirFD: Int32 = -1) throws -> Bool {
        try validatePlainFileName(name)
        let ownFD = dirFD < 0
        let activeDirFD = ownFD ? open(directory.path, O_RDONLY | O_DIRECTORY) : dirFD
        guard activeDirFD >= 0 else { return false }
        defer { if ownFD { close(activeDirFD) } }
        var st = stat()
        guard fstatat(activeDirFD, name, &st, AT_SYMLINK_NOFOLLOW) == 0 else { return false }
        if (st.st_mode & S_IFMT) == S_IFLNK {
            throw StockError.badValue("\(name) must be a regular file inside the stock folder, not a symbolic link")
        }
        return (st.st_mode & S_IFMT) == S_IFREG
    }

    private static func loadLUT(cube: String, binary: String?, size: Int, encoding: LogEncoding,
                                in directory: URL, dirFD: Int32 = -1, assets: [String: String] = [:], shared: SharedAssets? = nil) throws -> LUT3D {
        try validatePlainFileName(cube)
        if let binary { try validatePlainFileName(binary) }
        let lut: LUT3D
        let file: String
        if let binary, try hasRegularFile(named: binary, in: directory, dirFD: dirFD) {
            file = binary
            let opened: (fd: Int32, size: Int)
            do {
                opened = try openRegularFile(named: binary, in: directory, dirFD: dirFD)
            } catch let error as StockError {
                throw error
            } catch {
                throw StockError.unreadableBinary(binary, reason: "\(error)")
            }
            defer { close(opened.fd) }
            do {
                let needDigest = !assets.isEmpty
                if needDigest && assets[binary] == nil {
                    throw StockError.assetMismatch(file: binary, reason: "is read but not declared in assets")
                }
                let parsed = try LUT3D.parseBinary(fd: opened.fd, fileSize: opened.size, encoding: encoding, computeDigest: needDigest)
                if let digest = parsed.digest {
                    try verifyDigest(digest, file: binary, assets: assets)
                }
                lut = parsed.lut
            } catch let error as StockError {
                throw error
            } catch {
                if !assets.isEmpty, lseek(opened.fd, 0, SEEK_SET) == 0,
                   let raw = try? readAll(fd: opened.fd, size: opened.size) {
                    try verify(raw, file: binary, assets: assets)
                }
                throw StockError.unreadableBinary(binary, reason: "\(error)")
            }
        } else if let shared, let binary, try !hasRegularFile(named: cube, in: directory, dirFD: dirFD) {
            guard let data = shared.data(named: binary, assets: assets) else {
                throw StockError.assetMismatch(
                    file: binary, reason: "is in neither the stock folder nor, by the SHA-256 assets declares for it, a shared stock folder")
            }
            file = binary
            do {
                lut = try LUT3D.parseBinary(data, encoding: encoding)
            } catch let error as StockError {
                throw error
            } catch {
                throw StockError.unreadableBinary(binary, reason: "\(error)")
            }
        } else {
            file = cube
            do {
                let data = try readRegularFileData(named: cube, in: directory, dirFD: dirFD)
                try verify(data, file: cube, assets: assets)
                guard let text = String(data: data, encoding: .utf8) else {
                    throw StockError.unreadableCube(cube, reason: "not UTF-8 text")
                }
                lut = try LUT3D.parseCube(text, encoding: encoding)
            } catch let error as StockError {
                throw error
            } catch {
                throw StockError.unreadableCube(cube, reason: "\(error)")
            }
        }
        guard lut.size == size else { throw StockError.sizeMismatch(file: file, manifest: size, found: lut.size) }
        return lut
    }

    private static func verify(_ data: Data, file: String, assets: [String: String]) throws {
        guard !assets.isEmpty else { return }
        try verifyDigest(SHA256.hash(data: data), file: file, assets: assets)
    }

    private static func verifyDigest(_ digest: SHA256.Digest, file: String, assets: [String: String]) throws {
        guard !assets.isEmpty else { return }
        guard let expected = assets[file] else {
            throw StockError.assetMismatch(file: file, reason: "is read but not declared in assets")
        }
        var matches = expected.utf8.count == 64
        if matches {
            var iter = expected.utf8.makeIterator()
            for byte in digest {
                let hi = hexDigits[Int(byte >> 4)]
                let lo = hexDigits[Int(byte & 0x0F)]
                if iter.next() != hi || iter.next() != lo {
                    matches = false
                    break
                }
            }
        }
        guard matches else {
            throw StockError.assetMismatch(file: file, reason: "does not match its declared SHA-256")
        }
    }

    private final class SharedAssets: @unchecked Sendable {
        private let folders: [URL]
        private let lock = NSLock()
        private var declared: [Int: [String: String]] = [:]
        private let reading: [NSLock]

        init(_ folders: [URL], preferring id: String) {
            self.folders = folders.filter { $0.lastPathComponent == id } + folders.filter { $0.lastPathComponent != id }
            reading = folders.map { _ in NSLock() }
        }

        func data(named name: String, assets: [String: String]) -> Data? {
            guard let digest = assets[name] else { return nil }
            for (index, folder) in folders.enumerated() {
                let candidates = declaredFiles(index, in: folder).filter { $0.value == digest }.map(\.key)
                    .sorted { ($0 == name) != ($1 == name) ? $0 == name : $0 < $1 }
                for candidate in candidates {
                    guard let data = try? Stock.readRegularFileData(named: candidate, in: folder),
                          (try? Stock.verify(data, file: name, assets: assets)) != nil else { continue }
                    return data
                }
            }
            return nil
        }

        private func declaredFiles(_ index: Int, in folder: URL) -> [String: String] {
            if let known = lock.withLock({ declared[index] }) { return known }
            reading[index].lock()
            defer { reading[index].unlock() }
            if let known = lock.withLock({ declared[index] }) { return known }
            struct Declared: Decodable { var assets: [String: String]? }
            let files = ((try? Stock.readRegularFileData(named: Stock.manifestName, in: folder))
                .flatMap { try? JSONDecoder().decode(Declared.self, from: $0) }?.assets ?? [:])
                .filter { Stock.isPlainFileName($0.key) && $0.key != Stock.manifestName && $0.key != Stock.specFileName }
            lock.withLock { declared[index] = files }
            return files
        }
    }

    private static func validatePlainFileName(_ file: String) throws {
        guard !file.isEmpty, file == URL(fileURLWithPath: file).lastPathComponent, file != "..", file != "." else {
            throw StockError.badValue("\(file) is not a plain file name")
        }
    }

    fileprivate struct Manifest: Codable {
        struct Negative: Codable {
            struct Encoding: Codable {
                var stopsBelowMidGray: Float
                var stopsAboveMidGray: Float
                var midGray: Float
            }
            var file: String
            var binary: String?
            var size: Int
            var logEncoding: Encoding
        }
        struct Print: Codable {
            var file: String
            var binary: String?
            var size: Int
            var exposurePerUnit: [Float]?
        }

        var schema: Int
        var id: String
        var displayName: String
        var modelledFilm: String?
        var modelledPrint: String?
        var status: String
        var boxSpeed: Float
        var densityRange: Float
        var canisterColor: [Float]?
        var characterLine: String?
        struct Grain: Codable {
            var amounts: [[Float]]
            var sigma48: [[Float]]
        }
        struct HalationEntry: Codable {
            var strength: Float
            var greenShare: Float
            var radiusMicrometres: Float
        }
        struct Bake: Codable {
            var captureIlluminantKelvin: Float?
        }

        var negative: Negative
        var print: Print
        var grain: Grain?
        var halation: HalationEntry?
        var monochromeGrain: Bool?
        var scenePresence: Presence?
        var scenePresenceReference: Float?
        var bake: Bake?
    }
}

extension Stock {
    private struct ManifestV3: Codable {
        typealias Encoding = Manifest.Negative.Encoding
        struct Transform: Codable {
            var matrix: [[Float]]
            var softFloorEpsilon: Float?
            var nativeReferenceGray: [Float]?
        }
        struct Negative: Codable {
            var file: String
            var binary: String?
            var size: Int
            var coordinateSpace: NegativeCoordinateSpace?
            var logEncoding: Encoding?
            var exposureEncoding: Encoding?
            var exposureTransform: Transform?
        }
        struct Print: Codable {
            var file: String
            var binary: String?
            var size: Int
            var exposurePerUnit: [Float]
            var exposureJacobian: [[Float]]?
            var medium: PrintMedium?
        }
        struct HalationEntry: Codable {
            var strength: Float
            var greenShare: Float
            var radiusMicrometres: Float
            var greenShareMode: Halation.GreenShareMode?
            var thresholdStops: Float?
            var ringWeights: [Float]?
            var baseThicknessMicrometres: Float?
        }
        struct LUTFile: Codable {
            var file: String
            var binary: String?
            var size: Int
        }
        struct Process: Codable {
            var id: String
            var displayName: String
            var provenance: String
            var densityRange: Float
            var negative: LUTFile
            var print: LUTFile?
            var exposurePerUnit: [Float]?
            var exposureJacobian: [[Float]]?
            var grain: Manifest.Grain?
        }
        struct PrintVariant: Codable {
            var id: String
            var displayName: String
            var medium: PrintMedium
            var modelledPrint: String?
            var file: String
            var binary: String?
            var size: Int
            var exposurePerUnit: [Float]
            var exposureJacobian: [[Float]]?
            var enlargerGlare: Float?
        }
        struct Illuminant: Codable {
            var displayName: String
            var matrix: [[Float]]
            var targetGain: [Float]
            var cameraGray: [Float]
        }
        struct Capture: Codable {
            var nativeIlluminant: String
            var illuminants: [String: Illuminant]
        }

        var schema: Int
        var id: String
        var displayName: String
        var modelledFilm: String?
        var modelledPrint: String?
        var status: String
        var boxSpeed: Float
        var densityRange: Float
        var canisterColor: [Float]?
        var characterLine: String?
        var emulationRevision: String
        var negative: Negative
        var print: Print
        var grain: Manifest.Grain?
        var halation: HalationEntry?
        var monochrome: MonochromeFilm?
        var monochromeGrain: Bool?
        var scenePresence: Presence?
        var scenePresenceReference: Float?
        var bake: Manifest.Bake?
        var optics: EmulsionOptics?
        var structuralGrain: StructuralGrain?
        var captureResponse: Capture?
        var processVariants: [Process]?
        var printVariants: [PrintVariant]?
        var assets: [String: String]?
    }

    private static let unitRowTolerance: Float = 1e-4

    private static func matrix(_ rows: [[Float]], _ name: String, unitRows: Bool) throws -> simd_float3x3 {
        guard rows.count == 3, rows.allSatisfy({ $0.count == 3 && $0.allSatisfy(\.isFinite) }) else {
            throw StockError.badValue("\(name) must be three rows of three finite values")
        }
        let matrix = simd_float3x3(rows: rows.map { SIMD3<Float>($0[0], $0[1], $0[2]) })
        let determinant = simd_determinant(matrix)
        guard determinant.isFinite, abs(determinant) > 1e-6 else { throw StockError.badValue("\(name) must be invertible") }
        if unitRows {
            guard rows.allSatisfy({ abs($0[0] + $0[1] + $0[2] - 1) <= unitRowTolerance }) else {
                throw StockError.badValue("\(name) rows must each sum to 1, so native gray maps to itself")
            }
        }
        return matrix
    }

    private static let jacobianDiagonalTolerance: Float = 1e-4
    static let maximumJacobianCondition: Float = 10

    private static func validatedJacobian(_ rows: [[Float]]?, exposurePerUnit: SIMD3<Float>, densityRange: Float,
                                          _ name: String) throws -> simd_float3x3? {
        guard let rows else { return nil }
        let jacobian = try matrix(rows, name, unitRows: false)
        let diagonal = SIMD3(jacobian[0][0], jacobian[1][1], jacobian[2][2])
        let expected = -exposurePerUnit * densityRange
        guard simd_reduce_max(simd_abs(diagonal - expected) / simd_abs(expected)) <= jacobianDiagonalTolerance else {
            throw StockError.badValue("\(name) must have -exposurePerUnit * densityRange on its diagonal")
        }
        func norm(_ m: simd_float3x3) -> Float {
            (0..<3).map { row in abs(m[0][row]) + abs(m[1][row]) + abs(m[2][row]) }.max() ?? .infinity
        }
        let condition = norm(jacobian) * norm(jacobian.inverse)
        guard condition.isFinite, condition <= maximumJacobianCondition else {
            throw StockError.badValue("\(name) must be well conditioned, not \(condition)")
        }
        return jacobian
    }

    private static func isVariantID(_ id: String) -> Bool {
        !id.isEmpty && id.utf8.count <= 64
            && id.unicodeScalars.allSatisfy { $0.isASCII && (CharacterSet.alphanumerics.contains($0) || $0 == "-" || $0 == "_" || $0 == ".") }
    }

    private static func loadSchema3(_ data: Data, from directory: URL, manifestURL: URL, origin: Origin,
                                    sharedAssets: [URL]) throws -> Stock {
        let manifest: ManifestV3
        do {
            manifest = try JSONDecoder().decode(ManifestV3.self, from: data)
        } catch {
            throw StockError.unreadableManifest(manifestURL, reason: "\(error)")
        }
        let revision = manifest.emulationRevision.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !revision.isEmpty else { throw StockError.badValue("schema 3 needs an emulationRevision") }
        guard manifest.boxSpeed > 0, manifest.boxSpeed.isFinite else { throw StockError.badValue("boxSpeed must be positive") }
        guard manifest.densityRange > 0, manifest.densityRange.isFinite else {
            throw StockError.badValue("densityRange must be positive")
        }

        let assets = manifest.assets ?? [:]
        for (file, digest) in assets {
            guard isPlainFileName(file), file != manifestName, file != specFileName else {
                throw StockError.badValue("asset \(file) is not a plain stock file name")
            }
            guard digest.count == 64, digest.allSatisfy({ $0.isHexDigit && !$0.isUppercase }) else {
                throw StockError.badValue("asset \(file) needs a lowercase hex SHA-256")
            }
        }
        let shared = sharedAssets.isEmpty || assets.isEmpty ? nil : SharedAssets(sharedAssets, preferring: manifest.id)

        let space = manifest.negative.coordinateSpace ?? .sceneLog
        let declaredEncoding = space == .layerLog
            ? manifest.negative.exposureEncoding ?? manifest.negative.logEncoding : manifest.negative.logEncoding
        guard let declaredEncoding else {
            throw StockError.badValue(space == .layerLog ? "a layerLog negative needs exposureEncoding or logEncoding"
                                                         : "negative.logEncoding is required")
        }
        let encoding = LogEncoding(stopsBelowMidGray: declaredEncoding.stopsBelowMidGray,
                                   stopsAboveMidGray: declaredEncoding.stopsAboveMidGray, midGray: declaredEncoding.midGray)
        guard encoding.stopsBelowMidGray.isFinite, encoding.stopsAboveMidGray.isFinite, encoding.midGray.isFinite,
              encoding.range > 0, encoding.midGray > 0 else { throw StockError.badValue("logEncoding is degenerate") }

        let exposureTransform: ExposureTransform?
        if let transform = manifest.negative.exposureTransform {
            guard space == .layerLog else { throw StockError.badValue("exposureTransform applies only to a layerLog negative") }
            let epsilon = transform.softFloorEpsilon ?? 0.02
            guard epsilon.isFinite, epsilon >= 0 else {
                throw StockError.badValue("exposureTransform.softFloorEpsilon must be finite and non-negative")
            }
            let gray = try transform.nativeReferenceGray.map { try positiveTriple($0, "exposureTransform.nativeReferenceGray") }
            exposureTransform = ExposureTransform(
                matrix: try matrix(transform.matrix, "exposureTransform.matrix", unitRows: true), softFloorEpsilon: epsilon,
                nativeReferenceGray: gray ?? SIMD3<Float>(repeating: 1))
        } else {
            guard space == .sceneLog else { throw StockError.badValue("a layerLog negative needs an exposureTransform") }
            exposureTransform = nil
        }

        struct LUTRequest: Sendable {
            let key: String
            let file: String
            let binary: String?
            let size: Int
            let isNegative: Bool
        }
        var lutRequests: [LUTRequest] = []
        var lutIndex: [String: Int] = [:]
        func scheduleLUT(_ file: String, _ binary: String?, size: Int, isNegative: Bool) -> Int {
            let key = "\(isNegative ? "N" : "P")\0\(file)\0\(binary ?? "")\0\(size)"
            if let existing = lutIndex[key] { return existing }
            let idx = lutRequests.count
            lutIndex[key] = idx
            lutRequests.append(LUTRequest(key: key, file: file, binary: binary, size: size, isNegative: isNegative))
            return idx
        }

        let exposurePerUnit = try positiveTriple(manifest.print.exposurePerUnit, "print.exposurePerUnit")
        let exposureJacobian = try validatedJacobian(manifest.print.exposureJacobian, exposurePerUnit: exposurePerUnit,
                                                     densityRange: manifest.densityRange, "print.exposureJacobian")
        let grain = try manifest.grain.map { try grainTable($0, ordered: true) }

        let halation: Halation?
        if let h = manifest.halation {
            let threshold = h.thresholdStops ?? 2.5
            guard threshold.isFinite, (-4...12).contains(threshold) else {
                throw StockError.badValue("halation.thresholdStops must be within -4...12")
            }
            if let ring = h.ringWeights {
                guard ring.count == 6, ring.allSatisfy(\.isFinite) else {
                    throw StockError.badValue("halation.ringWeights must be six finite weights")
                }
            }
            if let thickness = h.baseThicknessMicrometres {
                guard thickness.isFinite, thickness > 0 else {
                    throw StockError.badValue("halation.baseThicknessMicrometres must be positive")
                }
            }
            halation = try legacyHalation(.init(strength: h.strength, greenShare: h.greenShare,
                                                radiusMicrometres: h.radiusMicrometres)).map {
                Halation(strength: $0.strength, greenShare: $0.greenShare, radiusMicrometres: $0.radiusMicrometres,
                         greenShareMode: h.greenShareMode ?? .returnRatio, thresholdStops: threshold,
                         ringWeights: h.ringWeights, baseThicknessMicrometres: h.baseThicknessMicrometres)
            }
        } else {
            halation = nil
        }

        try manifest.optics?.validate()
        try manifest.structuralGrain?.validate()

        let captureResponse: CaptureResponse?
        if let capture = manifest.captureResponse {
            guard space == .layerLog else {
                throw StockError.badValue("captureResponse applies only to a layerLog negative")
            }
            guard !capture.illuminants.isEmpty, capture.illuminants[capture.nativeIlluminant] != nil else {
                throw StockError.badValue("captureResponse.nativeIlluminant must name one of its illuminants")
            }
            var illuminants: [String: CaptureResponse.IlluminantTransform] = [:]
            for (key, entry) in capture.illuminants {
                guard isVariantID(key), !entry.displayName.trimmingCharacters(in: .whitespaces).isEmpty else {
                    throw StockError.badValue("capture illuminant '\(key)' needs a plain id and a display name")
                }
                illuminants[key] = .init(
                    displayName: entry.displayName,
                    matrix: try matrix(entry.matrix, "captureResponse.\(key).matrix", unitRows: true),
                    targetGain: try positiveTriple(entry.targetGain, "captureResponse.\(key).targetGain"),
                    cameraGray: try positiveTriple(entry.cameraGray, "captureResponse.\(key).cameraGray"))
            }
            captureResponse = CaptureResponse(nativeIlluminant: capture.nativeIlluminant, illuminants: illuminants)
        } else {
            captureResponse = nil
        }

        struct ValidatedProcess {
            let entry: ManifestV3.Process
            let exposure: SIMD3<Float>?
            let jacobian: simd_float3x3?
            let grain: GrainTable?
            let negIdx: Int
            let printIdx: Int?
        }
        struct ValidatedPrint {
            let entry: ManifestV3.PrintVariant
            let exposure: SIMD3<Float>
            let jacobian: simd_float3x3?
            let printIdx: Int
        }
        var processIDs = Set<String>()
        var printIDs = Set<String>()
        var validatedProcesses: [ValidatedProcess] = []
        var validatedPrints: [ValidatedPrint] = []
        var baseNegIdx = 0, basePrintIdx = 0
        var canister: CanisterColor?
        var kelvin: Float?
        var declared: Set<String> = Set(assets.keys)
        var failedCheck: Error?
        var lutsBeforeFailedCheck = 0
        do {
            for entry in manifest.processVariants ?? [] {
                guard isVariantID(entry.id), processIDs.insert(entry.id).inserted else {
                    throw StockError.badValue("process variant '\(entry.id)' needs a unique plain id")
                }
                guard !entry.displayName.trimmingCharacters(in: .whitespaces).isEmpty,
                      !entry.provenance.trimmingCharacters(in: .whitespaces).isEmpty else {
                    throw StockError.badValue("process variant '\(entry.id)' needs a display name and its provenance")
                }
                guard entry.densityRange.isFinite, entry.densityRange > 0 else {
                    throw StockError.badValue("process variant '\(entry.id)' densityRange must be positive")
                }
                let exposure = try entry.exposurePerUnit.map { try positiveTriple($0, "process \(entry.id) exposurePerUnit") }
                guard entry.exposureJacobian == nil || exposure != nil else {
                    throw StockError.badValue("process variant '\(entry.id)' exposureJacobian needs its exposurePerUnit")
                }
                let negIdx = scheduleLUT(entry.negative.file, entry.negative.binary, size: entry.negative.size, isNegative: true)
                let printIdx = entry.print.map { scheduleLUT($0.file, $0.binary, size: $0.size, isNegative: false) }
                let jac = try exposure.flatMap {
                    try validatedJacobian(entry.exposureJacobian, exposurePerUnit: $0, densityRange: entry.densityRange,
                                          "process \(entry.id) exposureJacobian")
                }
                let g = try entry.grain.map { try grainTable($0, ordered: true) }
                validatedProcesses.append(ValidatedProcess(entry: entry, exposure: exposure, jacobian: jac, grain: g,
                                                           negIdx: negIdx, printIdx: printIdx))
            }
            for entry in manifest.printVariants ?? [] {
                guard isVariantID(entry.id), printIDs.insert(entry.id).inserted else {
                    throw StockError.badValue("print variant '\(entry.id)' needs a unique plain id")
                }
                guard !entry.displayName.trimmingCharacters(in: .whitespaces).isEmpty else {
                    throw StockError.badValue("print variant '\(entry.id)' needs a display name")
                }
                if let glare = entry.enlargerGlare {
                    guard glare.isFinite, glare >= 0, glare < 1 else {
                        throw StockError.badValue("print variant '\(entry.id)' enlargerGlare must be in [0, 1)")
                    }
                }
                let exposure = try positiveTriple(entry.exposurePerUnit, "print variant \(entry.id) exposurePerUnit")
                let printIdx = scheduleLUT(entry.file, entry.binary, size: entry.size, isNegative: false)
                let jac = try validatedJacobian(entry.exposureJacobian, exposurePerUnit: exposure,
                                                densityRange: manifest.densityRange,
                                                "print variant \(entry.id) exposureJacobian")
                validatedPrints.append(ValidatedPrint(entry: entry, exposure: exposure, jacobian: jac, printIdx: printIdx))
            }

            try validatePresence(manifest.scenePresence, reference: manifest.scenePresenceReference)

            var lutFiles: [String?] = [manifest.negative.file, manifest.negative.binary, manifest.print.file, manifest.print.binary]
            for p in validatedProcesses {
                lutFiles.append(p.entry.negative.file)
                lutFiles.append(p.entry.negative.binary)
                lutFiles.append(p.entry.print?.file)
                lutFiles.append(p.entry.print?.binary)
            }
            for p in validatedPrints {
                lutFiles.append(p.entry.file)
                lutFiles.append(p.entry.binary)
            }
            declared.formUnion(lutFiles.compactMap { $0 })
            for file in declared where !isPlainFileName(file) { throw StockError.badValue("\(file) is not a plain file name") }

            baseNegIdx = scheduleLUT(manifest.negative.file, manifest.negative.binary, size: manifest.negative.size, isNegative: true)
            basePrintIdx = scheduleLUT(manifest.print.file, manifest.print.binary, size: manifest.print.size, isNegative: false)
            canister = try manifest.canisterColor.map(canisterColor(_:))
            kelvin = try validatedKelvin(manifest.bake?.captureIlluminantKelvin)
        } catch {
            failedCheck = error
            lutsBeforeFailedCheck = lutRequests.count
        }

        let characterLine = manifest.characterLine
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .flatMap { $0.isEmpty ? nil : $0 }
        let modelledPrint = manifest.modelledPrint.flatMap { $0.isEmpty ? nil : $0 }

        let dirFD = open(directory.path, O_RDONLY | O_DIRECTORY)
        defer { if dirFD >= 0 { close(dirFD) } }
        var specStat = stat()
        let hasSpec = dirFD >= 0 && fstatat(dirFD, specFileName, &specStat, 0) == 0

        let defaultEncoding = LogEncoding()
        let requests = failedCheck == nil ? lutRequests : Array(lutRequests.prefix(lutsBeforeFailedCheck))
        var loadedLUTs = [Result<LUT3D, Error>?](repeating: nil, count: requests.count)
        loadedLUTs.withUnsafeMutableBufferPointer { buf in
            let out = UncheckedBox(buf)
            DispatchQueue.concurrentPerform(iterations: requests.count) { idx in
                let req = requests[idx]
                out.value[idx] = Result {
                    let lut = try loadLUT(cube: req.file, binary: req.binary, size: req.size,
                                          encoding: req.isNegative ? encoding : defaultEncoding,
                                          in: directory, dirFD: dirFD, assets: assets, shared: shared)
                    if req.isNegative && space == .layerLog {
                        let low = SIMD3<Float>(repeating: -encoding.stopsBelowMidGray)
                        let high = SIMD3<Float>(repeating: encoding.stopsAboveMidGray)
                        guard simd_reduce_max(simd_abs(lut.domainMin - low)) <= 1e-4,
                              simd_reduce_max(simd_abs(lut.domainMax - high)) <= 1e-4 else {
                            throw StockError.badValue("\(req.binary ?? req.file) needs an ARGLUT3D v2 domain of [-\(encoding.stopsBelowMidGray), +\(encoding.stopsAboveMidGray)] stops")
                        }
                    }
                    return lut
                }
            }
        }
        let resolvedLUTs = try loadedLUTs.map { try $0!.get() }
        if let failedCheck { throw failedCheck }

        let processes = validatedProcesses.map { p in
            ProcessVariant(
                id: p.entry.id, displayName: p.entry.displayName, provenance: p.entry.provenance, densityRange: p.entry.densityRange,
                negative: resolvedLUTs[p.negIdx],
                print: p.printIdx.map { resolvedLUTs[$0] },
                exposurePerUnit: p.exposure,
                exposureJacobian: p.jacobian,
                grain: p.grain,
                negativeFile: p.entry.negative.file, negativeBinary: p.entry.negative.binary,
                printFile: p.entry.print?.file, printBinary: p.entry.print?.binary)
        }
        let prints = validatedPrints.map { p in
            PrintMediumVariant(
                id: p.entry.id, displayName: p.entry.displayName, medium: p.entry.medium,
                modelledPrint: p.entry.modelledPrint.flatMap { $0.isEmpty ? nil : $0 },
                print: resolvedLUTs[p.printIdx],
                exposurePerUnit: p.exposure,
                exposureJacobian: p.jacobian,
                enlargerGlare: p.entry.enlargerGlare, file: p.entry.file, binary: p.entry.binary)
        }

        return Stock(
            id: manifest.id, displayName: manifest.displayName,
            modelledFilm: manifest.modelledFilm.flatMap { $0.isEmpty ? nil : $0 }, status: manifest.status,
            boxSpeed: manifest.boxSpeed, densityRange: manifest.densityRange, exposurePerUnit: exposurePerUnit,
            exposureJacobian: exposureJacobian,
            negative: resolvedLUTs[baseNegIdx],
            print: resolvedLUTs[basePrintIdx],
            grain: grain, halation: halation, modelledPrint: modelledPrint, monochrome: manifest.monochrome, origin: origin,
            canisterColor: canister, characterLine: characterLine,
            hasSpec: hasSpec,
            monochromeGrain: manifest.monochromeGrain ?? false,
            scenePresence: manifest.scenePresence, scenePresenceReference: manifest.scenePresenceReference,
            captureIlluminantKelvin: kelvin,
            manifestSchema: 3, emulationRevision: revision, negativeCoordinateSpace: space,
            exposureTransform: exposureTransform, printMedium: manifest.print.medium,
            optics: manifest.optics, structuralGrain: manifest.structuralGrain, captureResponse: captureResponse,
            processVariants: processes, printVariants: prints, assetDigests: assets,
            sourceDirectory: directory, declaredAssetFiles: declared.sorted())
    }

    private func writeSchema3(to directory: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        var assets: [String: String] = [:]
        func store(_ lut: LUT3D, as name: String) throws {
            guard Self.isPlainFileName(name), name != Self.manifestName, name != Self.specFileName else {
                throw StockError.badValue("\(name) is not a plain stock file name")
            }
            guard assets[name] == nil else { throw StockError.badValue("two LUTs would both be written to \(name)") }
            let data = lut.binaryData()
            try data.write(to: directory.appendingPathComponent(name), options: .atomic)
            assets[name] = Self.sha256Hex(data)
        }
        try store(negative, as: "negative.lut3d")
        try store(print, as: "print.lut3d")
        var processes: [ManifestV3.Process] = []
        for process in processVariants {
            let negativeBinary = process.negativeBinary ?? "process-\(process.id)-negative.lut3d"
            try store(process.negative, as: negativeBinary)
            var printFile: ManifestV3.LUTFile?
            if let lut = process.print {
                let binary = process.printBinary ?? "process-\(process.id)-print.lut3d"
                try store(lut, as: binary)
                printFile = .init(file: process.printFile ?? "process-\(process.id)-print.cube", binary: binary, size: lut.size)
            }
            processes.append(.init(
                id: process.id, displayName: process.displayName, provenance: process.provenance,
                densityRange: process.densityRange,
                negative: .init(file: process.negativeFile, binary: negativeBinary, size: process.negative.size),
                print: printFile, exposurePerUnit: process.exposurePerUnit?.array,
                exposureJacobian: process.exposureJacobian?.rowMajor,
                grain: process.grain.map { .init(amounts: $0.amounts, sigma48: $0.sigma48) }))
        }
        var prints: [ManifestV3.PrintVariant] = []
        for medium in printVariants {
            let binary = medium.binary ?? "print-\(medium.id).lut3d"
            try store(medium.print, as: binary)
            prints.append(.init(id: medium.id, displayName: medium.displayName, medium: medium.medium,
                                modelledPrint: medium.modelledPrint, file: medium.file, binary: binary,
                                size: medium.print.size, exposurePerUnit: medium.exposurePerUnit.array,
                                exposureJacobian: medium.exposureJacobian?.rowMajor, enlargerGlare: medium.enlargerGlare))
        }
        let encoding = ManifestV3.Encoding(negative.encoding)
        let manifest = ManifestV3(
            schema: 3, id: id, displayName: displayName, modelledFilm: modelledFilm, modelledPrint: modelledPrint,
            status: status, boxSpeed: boxSpeed, densityRange: densityRange, canisterColor: canisterColor?.components,
            characterLine: characterLine, emulationRevision: emulationRevision ?? "unrevised",
            negative: .init(file: "negative.cube", binary: "negative.lut3d", size: negative.size,
                            coordinateSpace: negativeCoordinateSpace,
                            logEncoding: negativeCoordinateSpace == .sceneLog ? encoding : nil,
                            exposureEncoding: negativeCoordinateSpace == .layerLog ? encoding : nil,
                            exposureTransform: exposureTransform.map {
                                .init(matrix: $0.rows, softFloorEpsilon: $0.softFloorEpsilon,
                                      nativeReferenceGray: $0.nativeReferenceGray.array)
                            }),
            print: .init(file: "print.cube", binary: "print.lut3d", size: print.size,
                         exposurePerUnit: exposurePerUnit.array, exposureJacobian: exposureJacobian?.rowMajor,
                         medium: printMedium),
            grain: grain.map { .init(amounts: $0.amounts, sigma48: $0.sigma48) },
            halation: halation.map {
                .init(strength: $0.strength, greenShare: $0.greenShare, radiusMicrometres: $0.radiusMicrometres,
                      greenShareMode: $0.greenShareMode, thresholdStops: $0.thresholdStops,
                      ringWeights: $0.ringWeights, baseThicknessMicrometres: $0.baseThicknessMicrometres)
            },
            monochrome: monochrome, monochromeGrain: monochromeGrain ? true : nil, scenePresence: scenePresence,
            scenePresenceReference: scenePresenceReference,
            bake: captureIlluminantKelvin.map { .init(captureIlluminantKelvin: $0) },
            optics: optics, structuralGrain: structuralGrain,
            captureResponse: captureResponse.map { capture in
                .init(nativeIlluminant: capture.nativeIlluminant, illuminants: capture.illuminants.mapValues { entry in
                    .init(displayName: entry.displayName, matrix: entry.matrix.rowMajor,
                          targetGain: entry.targetGain.array, cameraGray: entry.cameraGray.array)
                })
            },
            processVariants: processes.isEmpty ? nil : processes, printVariants: prints.isEmpty ? nil : prints,
            assets: assets)
        try Self.manifestEncoder.encode(manifest).write(to: directory.appendingPathComponent(Self.manifestName), options: .atomic)
    }
}

private extension Stock.Manifest.Negative.Encoding {
    init(_ encoding: LogEncoding) {
        self.init(stopsBelowMidGray: encoding.stopsBelowMidGray, stopsAboveMidGray: encoding.stopsAboveMidGray,
                  midGray: encoding.midGray)
    }
}

private extension SIMD3 where Scalar == Float {
    var array: [Float] { [x, y, z] }
    var isFinite: Bool { x.isFinite && y.isFinite && z.isFinite }
    var isPositiveFinite: Bool { isFinite && x > 0 && y > 0 && z > 0 }
}

extension simd_float3x3 {
    var rowMajor: [[Float]] {
        let t = transpose
        return [[t[0].x, t[0].y, t[0].z], [t[1].x, t[1].y, t[1].z], [t[2].x, t[2].y, t[2].z]]
    }
}
