import ArgentCore
import CryptoKit
import Darwin
import Foundation
import simd

public struct OutputSettings: Sendable, Equatable, Hashable, Codable {
    public enum Format: String, Sendable, Codable, CaseIterable {
        case jpeg
        case heic
        case tiff16

        public var title: String {
            switch self {
            case .jpeg: return "JPEG"
            case .heic: return "HEIC"
            case .tiff16: return "TIFF, 16-bit"
            }
        }

        public var hasQuality: Bool { self != .tiff16 }

        public var dyes: DyeStorage { encoding(quality: OutputSettings.defaultQuality).dyes }

        public var formerQuality: Int { self == .heic ? 90 : OutputSettings.defaultQuality }

        public func encoding(quality: Int) -> OutputFormat {
            let fraction = Double(min(max(quality, 0), 100)) / 100
            switch self {
            case .jpeg: return .jpeg(quality: fraction)
            case .heic: return .heic(quality: fraction)
            case .tiff16: return .tiff16
            }
        }
    }

    public enum Size: Sendable, Hashable, Codable {
        case full, longEdge4096, longEdge2048, instagramPortrait, instagramFeed
        case custom(LongEdge)

        public struct LongEdge: Sendable, Hashable {
            public let pixels: Int
            public static let range = 1...16384

            public init?(_ pixels: Int) {
                guard Self.range.contains(pixels) else { return nil }
                self.pixels = pixels
            }
        }

        /// A custom size, not a stored one of its own: an older Argent refuses a stored size it does not know.
        public static let instagramThreeFour = Size.custom(LongEdge(1440)!)
        public static let instagramPresets: [Size] = [.instagramFeed, .instagramPortrait, .instagramThreeFour]
        public static let pickerOptions: [Size] = [.full] + instagramPresets

        public static func pickerOptions(showing size: Size) -> [Size] {
            size.isCustom && !pickerOptions.contains(size) ? pickerOptions + [size] : pickerOptions
        }

        public var longEdge: Int? {
            switch self {
            case .full: nil
            case .longEdge4096: 4096
            case .longEdge2048: 2048
            case .instagramPortrait: 1350
            case .instagramFeed: 1080
            case .custom(let edge): edge.pixels
            }
        }

        public var isCustom: Bool {
            if case .custom = self { return true }
            return false
        }

        public var fileSuffix: String {
            switch self {
            case .custom(let edge): "-\(edge.pixels)px"
            case .instagramFeed: "-1080px"
            case .instagramPortrait: "-1350px"
            case .full, .longEdge4096, .longEdge2048: ""
            }
        }

        public var title: String {
            switch self {
            case .full: "Full size"
            case .instagramFeed: "Instagram 1:1 (1080 px)"
            case .instagramPortrait: "Instagram 4:5 (1350 px)"
            case .instagramThreeFour: "Instagram 3:4 (1440 px)"
            case .longEdge4096: "4096 px long edge"
            case .longEdge2048: "2048 px long edge"
            case .custom(let edge): "\(edge.pixels) px long edge"
            }
        }

        private enum CodingKeys: CodingKey { case longEdge }

        public init(from decoder: Decoder) throws {
            if let keyed = try? decoder.container(keyedBy: CodingKeys.self) {
                let pixels = try keyed.decode(Int.self, forKey: .longEdge)
                guard let edge = LongEdge(pixels) else {
                    throw DecodingError.dataCorruptedError(forKey: .longEdge, in: keyed, debugDescription: "Invalid long edge.")
                }
                self = .custom(edge)
                return
            }
            let value = try decoder.singleValueContainer()
            switch try value.decode(Int.self) {
            case 0: self = .full
            case 1080: self = .instagramFeed
            case 1350: self = .instagramPortrait
            case 2048: self = .longEdge2048
            case 4096: self = .longEdge4096
            default: throw DecodingError.dataCorruptedError(in: value, debugDescription: "Unrecognized output size.")
            }
        }

        public func encode(to encoder: Encoder) throws {
            if case .custom(let edge) = self {
                var container = encoder.container(keyedBy: CodingKeys.self)
                try container.encode(edge.pixels, forKey: .longEdge)
            } else {
                var container = encoder.singleValueContainer()
                try container.encode(longEdge ?? 0)
            }
        }
    }

    public enum Grain: String, Sendable, Codable, CaseIterable {
        case natural
        case off

        public var title: String { self == .natural ? "Natural" : "Off" }
        public var amount: Float { self == .natural ? 1 : 0 }
    }

    public static let instagramFeed = OutputSettings(format: .jpeg, size: .instagramFeed, space: .sRGB, grain: .off, quality: 90)
    public static let instagramPortrait = OutputSettings(format: .jpeg, size: .instagramPortrait, space: .sRGB, grain: .off, quality: 90)

    public func applyingInstagramPreset(_ size: Size) -> OutputSettings {
        var copy = self
        copy.format = .jpeg
        copy.size = size
        copy.space = .sRGB
        copy.quality = Self.instagramQuality
        return copy
    }

    private static let instagramQuality = 90

    public var isInstagramPreset: Bool {
        format == .jpeg && space == .sRGB && quality == Self.instagramQuality && Size.instagramPresets.contains(size)
    }

    public static let defaultQuality = 92
    public static let qualityRange = 0...100
    public static let defaultHalation = 100
    public static let halationRange = 0...200

    public static func halationAmount(_ value: Int) -> Float {
        Float(min(max(value, halationRange.lowerBound), halationRange.upperBound)) / 100
    }

    public var format: Format
    public var size: Size
    public var space: OutputSpace
    public var grain: Grain
    public var halation: Int {
        didSet { halation = min(max(halation, Self.halationRange.lowerBound), Self.halationRange.upperBound) }
    }
    public var quality: Int {
        didSet { quality = min(max(quality, Self.qualityRange.lowerBound), Self.qualityRange.upperBound) }
    }

    public init(format: Format = .jpeg, size: Size = .full, space: OutputSpace = .sRGB, grain: Grain = .natural,
                quality: Int = OutputSettings.defaultQuality, halation: Int = OutputSettings.defaultHalation) {
        self.format = format
        self.size = size
        self.space = space
        self.grain = grain
        self.halation = min(max(halation, Self.halationRange.lowerBound), Self.halationRange.upperBound)
        self.quality = min(max(quality, Self.qualityRange.lowerBound), Self.qualityRange.upperBound)
    }

    public var encoding: OutputFormat { format.encoding(quality: quality) }

    public func makesTheSameFile(as other: OutputSettings) -> Bool {
        var mine = self, theirs = other
        if !format.hasQuality { mine.quality = Self.defaultQuality }
        if !other.format.hasQuality { theirs.quality = Self.defaultQuality }
        return mine == theirs
    }

    private enum CodingKeys: String, CodingKey { case format, size, space, grain, quality, halation }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        format = try container.decode(Format.self, forKey: .format)
        size = try container.decode(Size.self, forKey: .size)
        space = try container.decode(OutputSpace.self, forKey: .space)
        grain = try container.decodeIfPresent(Grain.self, forKey: .grain) ?? .off
        let quality = try container.decodeIfPresent(Int.self, forKey: .quality) ?? format.formerQuality
        self.quality = min(max(quality, Self.qualityRange.lowerBound), Self.qualityRange.upperBound)
        let halation = try container.decodeIfPresent(Int.self, forKey: .halation) ?? Self.defaultHalation
        self.halation = min(max(halation, Self.halationRange.lowerBound), Self.halationRange.upperBound)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(format, forKey: .format)
        try container.encode(size, forKey: .size)
        try container.encode(space, forKey: .space)
        try container.encode(grain, forKey: .grain)
        try container.encode(quality, forKey: .quality)
        if halation != Self.defaultHalation { try container.encode(halation, forKey: .halation) }
    }
}

public struct Recipe: Sendable, Equatable, Codable {
    public static let fileExtension = "argent"
    public static let formatName = "camera.argent.recipe"
    public static let currentVersion = 28
    public static let keptDevelops = 20

    public struct Raw: Sendable, Equatable, Codable {
        public var fileName: String
        public var byteCount: Int
        public var captureDate: Date?
        public var sha256: String?
    }

    public struct StockReference: Sendable, Equatable, Codable {
        public var id: String
        public var displayName: String
        public var status: String
        public var boxSpeed: Float
        public var digest: String
        public var emulationRevision: String? = nil
    }

    public struct Render: Sendable, Equatable, Codable {
        public var ratedAt: Float?
        public var labBalance: [Float]
        public var printExposure: Float
        public var grain: String
        public var halation: String
        public var halationAmount: Float?
        public var grainSeed: UInt32?
        public var sharpen: String?
        public var manual: ManualRenderSettings?
        public var tone: PrintTone?
        public var autoPresence: AutoPresence?
        public var monochromeFilter: MonochromeFilter?
        public var paperGrade: PaperGrade?
        public var processID: String? = nil
        public var printMediumID: String? = nil
        public var filmFormat: FilmFormat? = nil
        public var optics: String? = nil
        public var captureIlluminantID: String? = nil
        public var outputGamut: String? = nil
        package var retiredPrintCorrections: RetiredPrintCorrections? = nil

        package var hasRetiredPrintCorrections: Bool { retiredPrintCorrections != nil }

        private enum CodingKeys: String, CodingKey {
            case ratedAt, labBalance, printExposure, grain, halation, halationAmount, grainSeed, sharpen
            case manual, tone, autoPresence, monochromeFilter, paperGrade
            case processID, printMediumID, filmFormat, optics, captureIlluminantID, outputGamut
            case localPrintCast, sceneInputStops, commonPrintDetail, materialPrint
        }

        public init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            ratedAt = try c.decodeIfPresent(Float.self, forKey: .ratedAt)
            labBalance = try c.decode([Float].self, forKey: .labBalance)
            printExposure = try c.decode(Float.self, forKey: .printExposure)
            grain = try c.decode(String.self, forKey: .grain)
            halation = try c.decode(String.self, forKey: .halation)
            halationAmount = try c.decodeIfPresent(Float.self, forKey: .halationAmount)
            grainSeed = try c.decodeIfPresent(UInt32.self, forKey: .grainSeed)
            sharpen = try c.decodeIfPresent(String.self, forKey: .sharpen)
            manual = try c.decodeIfPresent(ManualRenderSettings.self, forKey: .manual)
            tone = try c.decodeIfPresent(PrintTone.self, forKey: .tone)
            autoPresence = try c.decodeIfPresent(AutoPresence.self, forKey: .autoPresence)
            monochromeFilter = try c.decodeIfPresent(MonochromeFilter.self, forKey: .monochromeFilter)
            paperGrade = try c.decodeIfPresent(PaperGrade.self, forKey: .paperGrade)
            processID = try c.decodeIfPresent(String.self, forKey: .processID)
            printMediumID = try c.decodeIfPresent(String.self, forKey: .printMediumID)
            filmFormat = try c.decodeIfPresent(FilmFormat.self, forKey: .filmFormat)
            optics = try c.decodeIfPresent(String.self, forKey: .optics)
            captureIlluminantID = try c.decodeIfPresent(String.self, forKey: .captureIlluminantID)
            outputGamut = try c.decodeIfPresent(String.self, forKey: .outputGamut)
            let legacy = RetiredPrintCorrections(
                localPrintCast: try c.decodeIfPresent(RetiredJSON.self, forKey: .localPrintCast),
                sceneInputStops: try c.decodeIfPresent(RetiredJSON.self, forKey: .sceneInputStops),
                commonPrintDetail: try c.decodeIfPresent(RetiredJSON.self, forKey: .commonPrintDetail),
                materialPrint: try c.decodeIfPresent(RetiredJSON.self, forKey: .materialPrint)
            )
            retiredPrintCorrections = legacy.isEmpty ? nil : legacy
        }

        public func encode(to encoder: any Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encodeIfPresent(ratedAt, forKey: .ratedAt)
            try c.encode(labBalance, forKey: .labBalance)
            try c.encode(printExposure, forKey: .printExposure)
            try c.encode(grain, forKey: .grain)
            try c.encode(halation, forKey: .halation)
            try c.encodeIfPresent(halationAmount, forKey: .halationAmount)
            try c.encodeIfPresent(grainSeed, forKey: .grainSeed)
            try c.encodeIfPresent(sharpen, forKey: .sharpen)
            try c.encodeIfPresent(manual, forKey: .manual)
            try c.encodeIfPresent(tone, forKey: .tone)
            try c.encodeIfPresent(autoPresence, forKey: .autoPresence)
            try c.encodeIfPresent(monochromeFilter, forKey: .monochromeFilter)
            try c.encodeIfPresent(paperGrade, forKey: .paperGrade)
            try c.encodeIfPresent(processID, forKey: .processID)
            try c.encodeIfPresent(printMediumID, forKey: .printMediumID)
            try c.encodeIfPresent(filmFormat, forKey: .filmFormat)
            try c.encodeIfPresent(optics, forKey: .optics)
            try c.encodeIfPresent(captureIlluminantID, forKey: .captureIlluminantID)
            try c.encodeIfPresent(outputGamut, forKey: .outputGamut)
            try c.encodeIfPresent(retiredPrintCorrections?.localPrintCast, forKey: .localPrintCast)
            try c.encodeIfPresent(retiredPrintCorrections?.sceneInputStops, forKey: .sceneInputStops)
            try c.encodeIfPresent(retiredPrintCorrections?.commonPrintDetail, forKey: .commonPrintDetail)
            try c.encodeIfPresent(retiredPrintCorrections?.materialPrint, forKey: .materialPrint)
        }

        public init(ratedAt: Float?, labBalance: [Float], printExposure: Float, grain: String,
                    halation: String, halationAmount: Float? = nil, grainSeed: UInt32? = nil, sharpen: String? = nil,
                    manual: ManualRenderSettings? = nil, tone: PrintTone? = nil, autoPresence: AutoPresence? = nil,
                    monochromeFilter: MonochromeFilter? = nil, paperGrade: PaperGrade? = nil) {
            self.ratedAt = ratedAt
            self.labBalance = labBalance
            self.printExposure = printExposure
            self.grain = grain
            self.halation = halation
            self.halationAmount = halationAmount == 1 ? nil : halationAmount
            self.grainSeed = grainSeed
            self.sharpen = sharpen
            self.manual = manual?.adjustments.isIdentity == true ? nil : manual
            self.tone = tone?.isActive == true ? tone : nil
            self.autoPresence = autoPresence?.isActive == true ? autoPresence : nil
            self.monochromeFilter = monochromeFilter == MonochromeFilter.none ? nil : monochromeFilter
            self.paperGrade = paperGrade == .normal ? nil : paperGrade
        }

        public init(settings: DevelopSettings, grain: OutputSettings.Grain) {
            self.init(ratedAt: settings.ratedAt,
                      labBalance: [settings.labBalance.x, settings.labBalance.y, settings.labBalance.z],
                      printExposure: settings.printExposure, grain: grain.rawValue,
                      halation: settings.halation ? "on" : "off", halationAmount: settings.halation ? settings.halationAmount : nil,
                      grainSeed: grain == .off ? nil : settings.grainSeed,
                      sharpen: settings.sharpen ? "on" : nil, manual: settings.manual, tone: settings.tone,
                      autoPresence: settings.autoPresence,
                      monochromeFilter: settings.monochromeFilter, paperGrade: settings.paperGrade)
            processID = settings.processID
            printMediumID = settings.printMediumID
            filmFormat = settings.filmFormat == .mm35 ? nil : settings.filmFormat
            optics = settings.spatialOptics ? "on" : nil
            captureIlluminantID = settings.captureIlluminantID
            outputGamut = settings.outputGamut.version
        }

        public static func == (lhs: Render, rhs: Render) -> Bool {
            lhs.ratedAt == rhs.ratedAt && lhs.labBalance == rhs.labBalance
                && lhs.printExposure == rhs.printExposure && lhs.grain == rhs.grain
                && lhs.halation == rhs.halation && (lhs.halationAmount ?? 1) == (rhs.halationAmount ?? 1)
                && lhs.grainSeed == rhs.grainSeed && lhs.sharpen == rhs.sharpen
                && (lhs.manual ?? .identity) == (rhs.manual ?? .identity) && lhs.tone == rhs.tone
                && (lhs.autoPresence ?? .identity) == (rhs.autoPresence ?? .identity)
                && (lhs.monochromeFilter ?? MonochromeFilter.none) == (rhs.monochromeFilter ?? MonochromeFilter.none)
                && (lhs.paperGrade ?? .normal) == (rhs.paperGrade ?? .normal)
                && lhs.processID == rhs.processID && lhs.printMediumID == rhs.printMediumID
                && (lhs.filmFormat ?? .mm35) == (rhs.filmFormat ?? .mm35)
                && lhs.optics == rhs.optics && lhs.captureIlluminantID == rhs.captureIlluminantID
                && lhs.outputGamut == rhs.outputGamut
                && lhs.retiredPrintCorrections == rhs.retiredPrintCorrections
        }

        var receipt: Render {
            var kept = self
            kept.manual = manual?.digestingMasks()
            return kept
        }

        public var settings: DevelopSettings {
            var settings = DevelopSettings(ratedAt: ratedAt,
                            labBalance: labBalance.count == 3 ? SIMD3(labBalance[0], labBalance[1], labBalance[2]) : .zero,
                            printExposure: printExposure,
                            grain: OutputSettings.Grain(rawValue: grain)?.amount ?? 0, grainSeed: grainSeed ?? 0,
                            halation: halation == "on", halationAmount: halationAmount ?? 1, sharpen: sharpen == "on",
                            manual: manual ?? .identity, tone: tone ?? .identity,
                            autoPresence: autoPresence ?? .identity,
                            monochromeFilter: monochromeFilter ?? .none, paperGrade: paperGrade ?? .normal)
            settings.processID = processID
            settings.printMediumID = printMediumID
            settings.filmFormat = filmFormat ?? .mm35
            settings.spatialOptics = optics == "on"
            settings.captureIlluminantID = captureIlluminantID
            settings.outputGamut = OutputGamut(version: outputGamut) ?? .clip
            return settings
        }
    }

    public struct Develop: Sendable, Equatable, Codable {
        public var date: Date
        public var software: String
        public var output: OutputSettings
        public var file: String
        public var width: Int
        public var height: Int
        public var render: Render
        public var decode: DecodePins?
        public var readback: DecodeReadback?
        public var stockDigest: String
        public var renderVersion: String?
        public var fallbackFrom: String?
        public var outputSource: SourceStamp? = nil
        public var autoRevision: String? = nil
        public var rawFile: String? = nil
        public var rawSource: SourceStamp? = nil
        public var remembersDestination: Bool? = nil
        public var merge: MergeReceipt? = nil

        public func belongs(to frame: Frame) -> Bool {
            guard let rawFile, let rawSource, rawFile.canonicalPath != frame.url.canonicalPath else { return true }
            return SourceStamp.of(URL(fileURLWithPath: rawFile)).map(rawSource.isSameFile(atSamePathAs:)) != true
        }
    }

    public struct MergeReceipt: Sendable, Equatable, Codable {
        public struct Member: Sendable, Equatable, Codable {
            public var fileName: String
            public var sha256: String
            public var byteCount: Int64

            public init(fileName: String, sha256: String, byteCount: Int64) {
                self.fileName = fileName
                self.sha256 = sha256
                self.byteCount = byteCount
            }
        }

        public var document: String
        public var law: Int
        public var base: String
        public var members: [Member]

        public init(document: String, law: Int, base: String, members: [Member]) {
            self.document = document
            self.law = law
            self.base = base
            self.members = members
        }

        public init(_ document: MergeDocument, sha256: String) {
            self.init(document: sha256, law: BracketMerge.lawVersion, base: document.baseMember.fileName,
                      members: document.members.filter(\.isIncluded).map {
                          Member(fileName: $0.fileName, sha256: $0.sha256, byteCount: $0.byteCount)
                      })
        }
    }

    public var format: String
    public var version: Int
    public var raw: Raw
    public var stock: StockReference
    public var roll: RollControls
    public var frame: FrameControls
    public var rollStock: String?
    public var analysis: ExposureAnalysis?
    public var printLevel: Float?
    public var printCast: [Float]?
    public var render: Render
    public var develops: [Develop]
    public var manual: ManualEdit?
    public var heldManual: ManualEdit?
    public var editRevision: UInt64?
    public var editLineage: String?
    public var editDate: Date?
    var rollArrival: String?

    public init(frame: Frame, byteCount: Int, stock: Stock, stockDigest: String, roll: RollControls,
                own: FrameControls, rollStock: String? = nil, analysis: ExposureAnalysis? = nil, aim: PrintAim? = nil,
                grain: OutputSettings.Grain = .off, halation: Int = OutputSettings.defaultHalation, sharpen: Bool = false,
                previous: Recipe? = nil, manual: ManualEdit? = nil, editRevision: UInt64? = nil, editLineage: String? = nil,
                heldManual: ManualEdit? = nil, resolved: DevelopSettings? = nil, outputGamut: OutputGamut = .clip) {
        let grain = own.grain ?? grain
        format = Self.formatName
        version = 2
        let sameSize = previous?.raw.byteCount == byteCount
        raw = Raw(fileName: frame.url.lastPathComponent, byteCount: byteCount, captureDate: frame.info.captureDate,
                  sha256: sameSize ? previous?.raw.sha256 : nil)
        self.stock = StockReference(id: stock.id, displayName: stock.displayName, status: stock.status,
                                    boxSpeed: stock.boxSpeed, digest: stockDigest,
                                    emulationRevision: stock.manifestSchema >= 3 ? stock.emulationRevision : nil)
        self.roll = roll
        self.frame = own
        self.rollStock = own.stock == nil ? nil : rollStock
        self.analysis = analysis
        let aim = manual?.baseline.aim ?? aim ?? AutoPrint.aim(analysis)
        let measured = analysis != nil || aim != PrintAim()
        printLevel = measured ? aim.level : nil
        printCast = measured ? [aim.cast.x, aim.cast.y, aim.cast.z] : nil
        let settings = resolved ?? own.applied(to: roll).settings(for: stock, aim: manual?.baseline.aim ?? aim)
        var recorded = settings
        recorded.grain = grain.amount
        recorded.grainSeed = frame.grainSeed
        recorded.halation = stock.halation != nil
        recorded.halationAmount = recorded.halation ? OutputSettings.halationAmount(own.halation ?? halation) : 1
        recorded.sharpen = sharpen
        recorded.outputGamut = outputGamut
        render = Render(settings: recorded, grain: grain)
        self.manual = manual
        self.heldManual = heldManual
        self.editRevision = editRevision
        self.editLineage = editLineage ?? (sameSize ? previous?.editLineage : nil)
        editDate = sameSize ? previous?.editDate : nil
        rollArrival = FrameFiles.arrival(of: frame.url, sha256: raw.sha256 ?? SourceDigests.shared.known(frame.url)?.sha256)
        develops = sameSize ? previous?.develops ?? [] : []
        version = requiredVersion
    }

    public static func make(frame: Frame, byteCount: Int, stock: Stock, stockDigest: String, roll: RollControls,
                            own: FrameControls, rollStock: String? = nil, analysis: ExposureAnalysis? = nil, aim: PrintAim? = nil,
                            grain: OutputSettings.Grain = .off, halation: Int = OutputSettings.defaultHalation,
                            sharpen: Bool = false, previous: Recipe? = nil,
                            manual: ManualEdit? = nil, editRevision: UInt64? = nil, editLineage: String? = nil,
                            heldManual: ManualEdit? = nil, sourceSHA256: String? = nil,
                            decoderVersion: String? = nil, outputGamut: OutputGamut = .clip) throws -> Recipe {
        var aim = aim ?? AutoPrint.aim(analysis)
        var own = own
        var matchedSHA256: String?
        if let match = own.sceneColorMatch {
            let sha256 = try sourceSHA256 ?? SourceDigests.shared.digest(of: frame.url).sha256
            if match.rawSHA256 == sha256 {
                matchedSHA256 = sha256
                aim = own.matchingSceneColor(aim, stock: stock, digest: stockDigest, roll: roll,
                    decoderVersion: decoderVersion ?? DecoderChoice.of(frame.baseURL).decoderVersion, sha256: sha256)
            } else {
                own.sceneColorMatch = nil
            }
        }
        let settings = try DevelopmentResolver.resolve(stock: stock, stockDigest: stockDigest,
            controls: own.applied(to: roll), aim: aim, manual: manual, grain: (own.grain ?? grain).amount,
            halation: OutputSettings.halationAmount(own.halation ?? halation), grainSeed: frame.grainSeed, sharpen: sharpen)
        var recipe = Recipe(frame: frame, byteCount: byteCount, stock: stock, stockDigest: stockDigest, roll: roll,
                      own: own, rollStock: rollStock, analysis: analysis, aim: aim, grain: grain, halation: halation,
                      sharpen: sharpen, previous: previous, manual: manual, editRevision: editRevision, editLineage: editLineage,
                      heldManual: heldManual, resolved: settings, outputGamut: outputGamut)
        if let matchedSHA256 { recipe.raw.sha256 = matchedSHA256 }
        return recipe
    }

    public static func outputGamut(of recipe: Recipe?) -> OutputGamut {
        guard let recipe else { return .current }
        return OutputGamut(version: recipe.render.outputGamut) ?? .clip
    }

    public func forgettingSource() -> Recipe {
        var recipe = forgettingMeasurement().forgettingDevelops()
        recipe.manual = nil
        recipe.render.manual = nil
        recipe.editRevision = nil
        recipe.editLineage = nil
        recipe.editDate = nil
        recipe.frame.sceneColorMatch = nil
        return recipe
    }

    func forgettingDevelops() -> Recipe {
        var recipe = self
        recipe.develops = []
        recipe.raw.sha256 = nil
        return recipe
    }

    public var isMeasured: Bool { analysis != nil || printLevel != nil || printCast != nil }

    public func forgettingMeasurement() -> Recipe {
        var recipe = self
        recipe.analysis = nil
        recipe.printLevel = nil
        recipe.printCast = nil
        recipe.manual = nil
        recipe.render.manual = nil
        recipe.render.autoPresence = nil
        return recipe
    }

    public func lastDevelopMatches(file: URL, output: OutputSettings,
                                   decoderVersion: String = AppleRawDecoder.pinnedDecoderVersion,
                                   autoRevision: String? = nil, lens: ResolvedLensCorrection? = nil,
                                   merge: MergeReceipt? = nil, stock: Stock? = nil) -> Bool {
        guard let last = develops.last, last.merge == merge else { return false }
        let dyes = output.format.dyes
        let expectedVersion = stock.map { RenderGraph.version(for: render.settings, stock: $0, lens: lens, dyes: dyes) }
            ?? RenderGraph.version(for: render.settings, lens: lens) + dyes.versionSuffix
        let legacyNoLensVersion = stock.map { RenderGraph.version(for: render.settings, stock: $0, dyes: dyes) }
            ?? RenderGraph.version(for: render.settings) + dyes.versionSuffix
        return last.file.canonicalPath == file.canonicalPath && last.output.makesTheSameFile(as: output) && last.render == render
            && last.stockDigest == self.stock.digest && last.decode?.version == DecodePins.currentVersion
            && (last.decode?.decoderVersion == decoderVersion || last.fallbackFrom == decoderVersion)
            && (last.renderVersion == expectedVersion
                || (!RenderGraph.namesLens(last.renderVersion)
                    && last.renderVersion == legacyNoLensVersion
                    && last.decode?.lensCorrection == true))
            && (last.outputSource.map { recorded in SourceStamp.of(file).map(recorded.isSameVersion(atSamePathAs:)) == true } ?? true)
            && (last.autoRevision.map { $0 == autoRevision } ?? true)
    }

    private static let dateStyle = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
    private static let wholeSecondsStyle = Date.ISO8601FormatStyle(includingFractionalSeconds: false)

    private static func milliseconds(_ date: Date) -> Int64? {
        Int64(exactly: (date.timeIntervalSince1970 * 1000).rounded())
    }

    /// Formatting a fractional Date directly can lose a millisecond after ISO parsing. Format
    /// the whole second and append its integer fraction so repeated recipe saves keep the date.
    private static func dateString(_ date: Date) -> String? {
        guard let milliseconds = Self.milliseconds(date) else { return nil }
        var seconds = milliseconds / 1000, fraction = milliseconds % 1000
        if fraction < 0 { seconds -= 1; fraction += 1000 }
        if let fast = FastUTCDate.string(seconds: seconds, milliseconds: fraction) { return fast }
        let whole = Date(timeIntervalSince1970: Double(seconds)).formatted(wholeSecondsStyle)
        return String(whole.dropLast()) + String(format: ".%03lldZ", fraction)
    }

    private static func parsedDate(_ text: String) -> Date? { FastUTCDate.date(text) }

    static func sameDevelopReceipt(_ a: Develop, _ b: Develop) -> Bool {
        guard let aMilliseconds = milliseconds(a.date), let bMilliseconds = milliseconds(b.date) else { return false }
        var compared = a
        compared.date = b.date
        return compared == b && aMilliseconds == bMilliseconds
    }

    private static let threadEncoderKey = "Argent.Recipe.JSONEncoder"
    private static let threadDecoderKey = "Argent.Recipe.JSONDecoder"

    private static func threadEncoder() -> JSONEncoder {
        let dict = Thread.current.threadDictionary
        if let cached = dict[threadEncoderKey] as? JSONEncoder { return cached }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var container = encoder.singleValueContainer()
            guard let timestamp = Self.dateString(date) else {
                throw EncodingError.invalidValue(date, .init(codingPath: encoder.codingPath,
                    debugDescription: "Recipe dates must fit an integer millisecond timestamp."))
            }
            try container.encode(timestamp)
        }
        dict[threadEncoderKey] = encoder
        return encoder
    }

    private static func threadDecoder() -> JSONDecoder {
        let dict = Thread.current.threadDictionary
        if let cached = dict[threadDecoderKey] as? JSONDecoder { return cached }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let text = try decoder.singleValueContainer().decode(String.self)
            if let fast = parsedDate(text) { return fast }
            if let date = try? Date(text, strategy: dateStyle) { return date }
            return try Date(text, strategy: .iso8601)
        }
        dict[threadDecoderKey] = decoder
        return decoder
    }

    public func encoded() throws -> Data {
        let encoder = Self.threadEncoder()
        if develops.isEmpty { return try encoder.encode(self) }
        var written = self
        written.develops = develops.map { develop in
            var receipt = develop
            receipt.render = develop.render.receipt
            return receipt
        }
        return try encoder.encode(written)
    }

    public enum ReadFailure: Error, LocalizedError, Equatable {
        case wrongFormat
        case unsupportedVersion(Int)
        case invalid(String)

        public var errorDescription: String? {
            switch self {
            case .wrongFormat: return "This file is not an Argent recipe."
            case .unsupportedVersion(let version): return "This recipe requires Argent recipe version \(version); it has been preserved."
            case .invalid(let reason): return "This recipe could not be read: \(reason). It has been preserved."
            }
        }
    }

    public static func decodeStrict(_ data: Data) throws -> Recipe { try decodeStrict(data, readerVersion: currentVersion) }

    static func decodeStrict(_ data: Data, readerVersion: Int) throws -> Recipe {
        struct Checked: DecodableWithConfiguration {
            struct Header: Decodable { var format: String; var version: Int }
            let recipe: Recipe

            init(from decoder: any Decoder, configuration readerVersion: Int) throws {
                let header = try Header(from: decoder)
                guard header.format == Recipe.formatName else { throw ReadFailure.wrongFormat }
                guard (1...readerVersion).contains(header.version) else { throw ReadFailure.unsupportedVersion(header.version) }
                recipe = try Recipe(from: decoder)
            }
        }
        do {
            let recipe = try Self.threadDecoder().decode(Checked.self, from: data, configuration: readerVersion).recipe
            try recipe.validate()
            return recipe
        } catch let failure as ReadFailure {
            throw failure
        } catch {
            throw ReadFailure.invalid(error.localizedDescription)
        }
    }

    @inline(__always)
    private func anyVersionedRender(_ predicate: (Render) -> Bool) -> Bool {
        if predicate(render) { return true }
        if let base = manual?.baseline.baseRender, predicate(base) { return true }
        if let base = heldManual?.baseline.baseRender, predicate(base) { return true }
        for dev in develops {
            if predicate(dev.render) { return true }
        }
        return false
    }

    @inline(__always)
    private func allVersionedRenders(_ predicate: (Render) -> Bool) -> Bool {
        !anyVersionedRender { !predicate($0) }
    }

    public func validate() throws {
        guard format == Self.formatName else { throw ReadFailure.wrongFormat }
        guard (1...Self.currentVersion).contains(version) else { throw ReadFailure.unsupportedVersion(version) }
        let needed = requiredVersion
        guard version >= needed || (version == 1 && needed == 2) else {
            let version15Reason = requiresAutoPresenceVersion ? "Automatic Presence requires recipe version 15"
                : "monochrome controls require recipe version 15"
            let version21Reason = hasNonNeutralBalance ? "Balance requires recipe version 21"
                : "indoor balance requires recipe version 21"
            throw ReadFailure.invalid(needed == 28 ? "a custom export size requires recipe version 28"
                                      : needed == 27 ? "an output gamut mapping requires recipe version 27"
                                      : needed == 26 ? "a capture light requires recipe version 26"
                                      : needed == 25 ? "emulsion optics require recipe version 25"
                                      : needed == 24 ? "a schema 3 film look requires recipe version 24"
                                      : needed == 23 ? "Crop and Transform requires recipe version 23"
                                      : needed == 22 ? "a merged frame requires recipe version 22"
                                      : needed == 21 ? version21Reason
                                      : needed == 20 ? "material print requires recipe version 20"
                                      : needed == 19 ? "common print gamut protection requires recipe version 19"
                                      : needed == 18 ? "common print requires recipe version 18"
                                      : needed == 17 ? "a local print cast requires recipe version 17"
                                      : needed == 16 ? "a selected scene-color match requires recipe version 16"
                                      : needed == 15 ? version15Reason
                                      : needed == 14 ? "a Halation amount requires recipe version 14"
                                      : needed == 13 ? "a frame's own stock or grain requires recipe version 13"
                                      : needed == 12 ? "a removal requires recipe version 12"
                                      : needed == 11 ? "Vignetting requires recipe version 11"
                                      : needed == 10 ? "Defringe requires recipe version 10"
                                      : needed == 9 ? "Lens settings require recipe version 9"
                                      : needed == 8 ? "the lens stage requires recipe version 8"
                                      : needed == 7 ? "Presence requires recipe version 7"
                                      : needed == 6 ? "masks require recipe version 6"
                                      : needed == 5 ? "a tone step requires recipe version 5"
                                      : needed == 4 ? "an Original starting point requires recipe version 4"
                                      : "curve refinements require recipe version 3")
        }
        if let match = frame.sceneColorMatch, !match.isValid || match.rawSHA256 != raw.sha256 {
            throw ReadFailure.invalid("invalid selected scene-color match")
        }
        let range = OutputSettings.halationRange
        let most = OutputSettings.halationAmount(range.upperBound)
        guard frame.halation.map(range.contains) ?? true,
              allVersionedRenders({ $0.halationAmount.map { $0 >= 0 && $0 <= most } ?? true }) else {
            throw ReadFailure.invalid("Halation must be from \(range.lowerBound) to \(range.upperBound)")
        }
        func valid(_ render: Render) -> Bool {
            render.labBalance.count == 3 && render.labBalance[0].isFinite && render.labBalance[1].isFinite && render.labBalance[2].isFinite
                && render.printExposure.isFinite && (render.ratedAt.map { $0.isFinite && $0 > 0 } ?? true)
                && (render.autoPresence.map { $0.referenceStops.isFinite && (-32...32).contains($0.referenceStops) } ?? true)
        }
        guard valid(render), develops.allSatisfy({ valid($0.render) }) else { throw ReadFailure.invalid("non-finite render values") }
        guard allVersionedRenders({ render in
            (render.processID.map(Self.isChoiceID) ?? true)
                && (render.printMediumID.map(Self.isChoiceID) ?? true)
                && (render.captureIlluminantID.map(Self.isChoiceID) ?? true)
                && (render.optics.map { $0 == "on" } ?? true)
        }) else { throw ReadFailure.invalid("invalid film look choice") }
        guard allVersionedRenders({ render in render.outputGamut.map { OutputGamut(version: $0) != nil } ?? true }) else {
            throw ReadFailure.invalid("an output gamut mapping this build does not know")
        }
        if manual?.adjustments.masks.isDigestOnly == true
            || heldManual?.adjustments.masks.isDigestOnly == true
            || render.manual?.adjustments.masks.isDigestOnly == true {
            throw ReadFailure.invalid("an edit's masks are missing")
        }
        func validateBaseline(_ manual: ManualEdit) throws {
            let baseline = manual.baseline
            guard baseline.sourceSHA256.count == 64, baseline.sourceSHA256.allSatisfy({ $0.isHexDigit }),
                  baseline.aim.level.isFinite, baseline.aim.cast.x.isFinite, baseline.aim.cast.y.isFinite,
                  baseline.aim.cast.z.isFinite, baseline.aim.indoorBalance.isFinite,
                  (0...1).contains(baseline.aim.indoorBalance), valid(baseline.baseRender) else {
                throw ReadFailure.invalid("invalid automatic baseline")
            }
            guard baseline.isConsistent else { throw ReadFailure.invalid("an Original starting point must be at the neutral aim") }
        }
        if let manual {
            guard manual.adjustments.isIdentity || (render.manual?.adjustments == manual.adjustments
                && render.manual?.version == manual.curveVersion) else {
                throw ReadFailure.invalid("manual values do not match the resolved render")
            }
            try validateBaseline(manual)
        }
        if let heldManual { try validateBaseline(heldManual) }

    }

    private var hasNonNeutralBalance: Bool {
        if let b = manual?.adjustments.balance, !b.isNeutral { return true }
        if let b = heldManual?.adjustments.balance, !b.isNeutral { return true }
        return anyVersionedRender { $0.manual?.adjustments.balance.isNeutral == false }
    }

    private var hasGeometry: Bool {
        if let g = manual?.adjustments.geometry, g != .identity { return true }
        if let g = heldManual?.adjustments.geometry, g != .identity { return true }
        if anyVersionedRender({ ($0.manual?.adjustments.geometry ?? .identity) != .identity }) { return true }
        return develops.contains(where: { $0.renderVersion?.contains("+geometry-") == true })
    }

    private var hasIndoorBalanceIntent: Bool {
        frame.sceneColorMatch?.indoorBalance != nil
            || (manual?.baseline.aim.indoorBalance ?? 0) != 0
            || (heldManual?.baseline.aim.indoorBalance ?? 0) != 0
    }

    private var filmLookVersion: Int {
        if roll.captureIlluminantID != nil || anyVersionedRender({ $0.captureIlluminantID != nil }) { return 26 }
        if roll.spatialOptics || anyVersionedRender({ $0.optics != nil }) { return 25 }
        if stock.emulationRevision != nil
            || roll.processID != nil || roll.printMediumID != nil || roll.filmFormat != .mm35
            || anyVersionedRender({
                $0.processID != nil || $0.printMediumID != nil || ($0.filmFormat ?? .mm35) != .mm35
            }) { return 24 }
        return 0
    }

    private static func isChoiceID(_ id: String) -> Bool {
        let count = id.utf8.count
        guard count > 0, count <= 64 else { return false }
        for b in id.utf8 {
            let ok = (b >= 48 && b <= 57) || (b >= 65 && b <= 90) || (b >= 97 && b <= 122) || b == 45 || b == 95 || b == 46
            if !ok { return false }
        }
        return true
    }

    public var requiredVersion: Int {
        if develops.contains(where: { $0.output.size.isCustom }) { return 28 }
        if outputGamutVersion == 27 { return 27 }
        let fl = filmLookVersion
        if fl >= 24 { return fl }
        return max(fl, featureVersion)
    }

    private var outputGamutVersion: Int { anyVersionedRender({ $0.outputGamut != nil }) ? 27 : 0 }

    private var featureVersion: Int {
        if hasGeometry { return 23 }
        if isMergedFrame { return 22 }
        if hasNonNeutralBalance || hasIndoorBalanceIntent { return 21 }
        if anyVersionedRender({ $0.retiredPrintCorrections?.materialPrint != nil }) { return 20 }
        if anyVersionedRender({ $0.retiredPrintCorrections?.commonPrintDetail != nil }) { return 19 }
        if anyVersionedRender({ $0.retiredPrintCorrections?.sceneInputStops != nil }) { return 18 }
        if anyVersionedRender({ $0.retiredPrintCorrections?.localPrintCast != nil }) { return 17 }
        if frame.sceneColorMatch != nil { return 16 }
        if requiresAutoPresenceVersion { return 15 }
        if frame.monochromeFilter != nil || frame.paperGrade != nil
            || roll.monochromeFilter != nil || roll.paperGrade != nil
            || manual?.baseline.controls.monochromeFilter != nil || manual?.baseline.controls.paperGrade != nil
            || heldManual?.baseline.controls.monochromeFilter != nil || heldManual?.baseline.controls.paperGrade != nil
            || anyVersionedRender({ $0.monochromeFilter != nil || $0.paperGrade != nil }) { return 15 }
        if frame.halation != nil || anyVersionedRender({ ($0.halationAmount ?? 1) != 1 }) { return 14 }
        if frame.stock != nil || frame.grain != nil || rollStock != nil { return 13 }
        func anyLens(_ predicate: (LensSettings) -> Bool) -> Bool {
            if let l = manual?.adjustments.lens, predicate(l) { return true }
            if let l = heldManual?.adjustments.lens, predicate(l) { return true }
            return anyVersionedRender { $0.manual.map { predicate($0.adjustments.lens) } ?? false }
        }
        if anyLens({ !$0.removals.isEmpty }) { return 12 }
        if anyLens({ $0.vignetting.amount != 0 }) { return 11 }
        if anyLens({ !$0.defringe.isDefault }) { return 10 }
        if anyLens({ !$0.isDefault }) { return 9 }
        if develops.contains(where: { RenderGraph.namesLens($0.renderVersion) }) { return 8 }
        if manual?.adjustments.presence.isIdentity == false
            || heldManual?.adjustments.presence.isIdentity == false
            || anyVersionedRender({ $0.manual?.adjustments.presence.isIdentity == false }) { return 7 }
        if manual?.adjustments.masks.isEmpty == false
            || heldManual?.adjustments.masks.isEmpty == false
            || anyVersionedRender({ $0.manual?.adjustments.masks.isEmpty == false }) { return 6 }
        if anyVersionedRender({ $0.tone != nil }) { return 5 }
        if manual?.baseline.origin == .original || heldManual?.baseline.origin == .original { return 4 }
        if manual?.adjustments.curves.isIdentity == false
            || heldManual?.adjustments.curves.isIdentity == false
            || anyVersionedRender({ $0.manual?.adjustments.curves.isIdentity == false }) { return 3 }
        return 2
    }

    var isMergedFrame: Bool { MergeDocument.isDocument(URL(fileURLWithPath: raw.fileName)) }

    private var requiresAutoPresenceVersion: Bool {
        anyVersionedRender { $0.autoPresence != nil }
    }

    public static func decoded(_ data: Data) -> Recipe? { try? decodeStrict(data) }

}

/// A recipe's dates as `Recipe` writes them, `yyyy-MM-ddTHH:mm:ss.SSSZ` in UTC, made and read without Foundation's ISO 8601
/// styles and to the bit what those give (`RollAppPerfTests.fastUTCDateMatchesFoundation`). Only for the years after
/// Foundation's calendar turns from Julian to Gregorian (1582), where the two calendars agree; `nil` for any other year or
/// shape, which the caller gives to Foundation.
enum FastUTCDate {
    static let years: ClosedRange<Int64> = 1600...9999
    private static let referenceSeconds: Int64 = 978_307_200

    static func string(seconds: Int64, milliseconds: Int64) -> String? {
        guard (0..<1000).contains(milliseconds) else { return nil }
        let days = seconds >= 0 ? seconds / 86_400 : (seconds - 86_399) / 86_400
        let secondOfDay = seconds - days * 86_400
        let z = days + 719_468
        let era = (z >= 0 ? z : z - 146_096) / 146_097
        let dayOfEra = z - era * 146_097
        let yearOfEra = (dayOfEra - dayOfEra / 1460 + dayOfEra / 36524 - dayOfEra / 146_096) / 365
        let dayOfYear = dayOfEra - (365 * yearOfEra + yearOfEra / 4 - yearOfEra / 100)
        let mp = (5 * dayOfYear + 2) / 153
        let day = dayOfYear - (153 * mp + 2) / 5 + 1
        let month = mp < 10 ? mp + 3 : mp - 9
        let year = yearOfEra + era * 400 + (month <= 2 ? 1 : 0)
        guard years.contains(year) else { return nil }
        let hour = secondOfDay / 3600, minute = secondOfDay % 3600 / 60, second = secondOfDay % 60
        return String(unsafeUninitializedCapacity: 24) { out in
            func put(_ value: Int64, _ digits: Int, at index: Int) {
                var value = value
                for i in stride(from: index + digits - 1, through: index, by: -1) {
                    out[i] = UInt8(48 + value % 10)
                    value /= 10
                }
            }
            put(year, 4, at: 0); out[4] = 0x2D
            put(month, 2, at: 5); out[7] = 0x2D
            put(day, 2, at: 8); out[10] = 0x54
            put(hour, 2, at: 11); out[13] = 0x3A
            put(minute, 2, at: 14); out[16] = 0x3A
            put(second, 2, at: 17); out[19] = 0x2E
            put(milliseconds, 3, at: 20); out[23] = 0x5A
            return 24
        }
    }

    static func date(_ text: String) -> Date? {
        text.utf8.withContiguousStorageIfAvailable { bytes -> Date? in
            let count = bytes.count
            guard count == 20 || count == 24, bytes[4] == 0x2D, bytes[7] == 0x2D, bytes[10] == 0x54, bytes[13] == 0x3A,
                  bytes[16] == 0x3A, bytes[count - 1] == 0x5A, count == 20 || bytes[19] == 0x2E else { return nil }
            var failed = false
            func number(_ start: Int, _ digits: Int) -> Int64 {
                var value: Int64 = 0
                for i in start..<(start + digits) {
                    let digit = Int64(bytes[i]) - 48
                    if digit < 0 || digit > 9 { failed = true }
                    value = value * 10 + digit
                }
                return value
            }
            let year = number(0, 4), month = number(5, 2), day = number(8, 2)
            let hour = number(11, 2), minute = number(14, 2), second = number(17, 2)
            let milliseconds = count == 24 ? number(20, 3) : 0
            guard !failed, years.contains(year), (1...12).contains(month), hour <= 23, minute <= 59, second <= 59 else { return nil }
            let leap = year % 4 == 0 && (year % 100 != 0 || year % 400 == 0)
            let monthDays: Int64 = month == 2 ? (leap ? 29 : 28) : ([4, 6, 9, 11].contains(month) ? 30 : 31)
            guard (1...monthDays).contains(day) else { return nil }
            let y = month <= 2 ? year - 1 : year
            let era = (y >= 0 ? y : y - 399) / 400
            let yearOfEra = y - era * 400
            let dayOfYear = (153 * (month > 2 ? month - 3 : month + 9) + 2) / 5 + day - 1
            let dayOfEra = yearOfEra * 365 + yearOfEra / 4 - yearOfEra / 100 + dayOfYear
            let days = era * 146_097 + dayOfEra - 719_468 - referenceSeconds / 86_400
            // Foundation's sum, the day's seconds and their fraction first: the same bits near the reference date too.
            let secondOfDay = Double(hour * 3600 + minute * 60 + second) + Double(milliseconds) / 1000
            return Date(timeIntervalSinceReferenceDate: Double(days * 86_400) + secondOfDay)
        } ?? nil
    }
}

extension SHA256.Digest {
    var hexString: String {
        withUnsafeBytes { bytes in
            String(unsafeUninitializedCapacity: bytes.count * 2) { out in
                @inline(__always) func hex(_ nibble: UInt8) -> UInt8 {
                    nibble < 10 ? 48 &+ nibble : 87 &+ nibble
                }
                for i in 0..<bytes.count {
                    let b = bytes[i]
                    out[i * 2] = hex(b >> 4)
                    out[i * 2 + 1] = hex(b & 0x0F)
                }
                return bytes.count * 2
            }
        }
    }
}

extension LUT3D {
    fileprivate func updateBinaryHash(_ hash: inout SHA256) {
        let hasDomain = domainMin != .zero || domainMax != SIMD3(repeating: 1)
        let version: UInt32 = hasDomain ? 2 : 1
        var header: (UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt32, UInt32) = (
            0x41, 0x52, 0x47, 0x4C, 0x55, 0x54, 0x33, 0x44,
            version.littleEndian,
            UInt32(size).littleEndian
        )
        withUnsafeBytes(of: &header) { hash.update(bufferPointer: $0) }
        #if _endian(little)
        values.withUnsafeBytes { hash.update(bufferPointer: $0) }
        #else
        var chunk = [UInt32](repeating: 0, count: min(values.count, 4096))
        var offset = 0
        while offset < values.count {
            let n = min(chunk.count, values.count - offset)
            for i in 0..<n { chunk[i] = values[offset + i].bitPattern.littleEndian }
            chunk.withUnsafeBytes { hash.update(bufferPointer: UnsafeRawBufferPointer(rebasing: $0.prefix(n * 4))) }
            offset += n
        }
        #endif
        if hasDomain {
            var trailer: (UInt32, UInt32, UInt32, UInt32, UInt32, UInt32) = (
                domainMin.x.bitPattern.littleEndian,
                domainMin.y.bitPattern.littleEndian,
                domainMin.z.bitPattern.littleEndian,
                domainMax.x.bitPattern.littleEndian,
                domainMax.y.bitPattern.littleEndian,
                domainMax.z.bitPattern.littleEndian
            )
            withUnsafeBytes(of: &trailer) { hash.update(bufferPointer: $0) }
        }
    }

    func binarySHA256Digest() -> SHA256.Digest {
        var hash = SHA256()
        updateBinaryHash(&hash)
        return hash.finalize()
    }
}

extension Stock {
    public var digest: String {
        manifestSchema >= 3 ? lookDigest(filmFormat: .mm35, captureIlluminantID: nil) : legacyDigest
    }

    public var legacyDigest: String {
        var hash = SHA256()
        negative.updateBinaryHash(&hash)
        print.updateBinaryHash(&hash)
        let numbers = [boxSpeed, densityRange, exposurePerUnit.x, exposurePerUnit.y, exposurePerUnit.z]
        numbers.withUnsafeBufferPointer { hash.update(bufferPointer: UnsafeRawBufferPointer($0)) }
        if let exposureJacobian {
            hash.update(data: Data("exposure-jacobian".utf8))
            let values = Self.rows(exposureJacobian)
            values.withUnsafeBufferPointer { hash.update(bufferPointer: UnsafeRawBufferPointer($0)) }
        }
        if hasSpec {
            let encoding = negative.encoding
            let values = [encoding.stopsBelowMidGray, encoding.stopsAboveMidGray, encoding.midGray]
            hash.update(data: Data("builder-log-encoding-v1".utf8))
            values.withUnsafeBufferPointer { hash.update(bufferPointer: UnsafeRawBufferPointer($0)) }
        }
        if let grain {
            hash.update(data: Data("grain".utf8))
            let rows = zip(grain.amounts, grain.sigma48).flatMap { $0 + $1 }
            rows.withUnsafeBufferPointer { hash.update(bufferPointer: UnsafeRawBufferPointer($0)) }
        }
        if let halation {
            hash.update(data: Data("halation".utf8))
            let values = [halation.strength, halation.greenShare, halation.radiusMicrometres]
            values.withUnsafeBufferPointer { hash.update(bufferPointer: UnsafeRawBufferPointer($0)) }
        }
        if let monochrome {
            hash.update(data: Data("silver-v1:\(monochrome.rawValue)".utf8))
            let weights = MonochromeFilter.allCases.flatMap { filter -> [Float] in
                let w = monochrome.weights(for: filter)
                return [w.x, w.y, w.z]
            }
            weights.withUnsafeBufferPointer { hash.update(bufferPointer: UnsafeRawBufferPointer($0)) }
        }
        if monochromeGrain { hash.update(data: Data("monochrome-grain-v1".utf8)) }
        if let scenePresence {
            hash.update(data: Data("stock-presence:\(scenePresence.version)".utf8))
            let values = [scenePresence.texture, scenePresence.clarity, scenePresence.dehaze, scenePresenceReference ?? 0]
            values.withUnsafeBufferPointer { hash.update(bufferPointer: UnsafeRawBufferPointer($0)) }
        }
        return hash.finalize().hexString
    }

    private static func rows(_ matrix: simd_float3x3) -> [Float] {
        (0..<3).flatMap { row -> [Float] in
            let r = matrix.transpose[row]
            return [r.x, r.y, r.z]
        }
    }

    public func resolvedLookDigest(processID: String? = nil, printMediumID: String? = nil, filmFormat: FilmFormat = .mm35,
                                   captureIlluminantID: String? = nil) throws -> String {
        if let captureIlluminantID, captureResponse?.illuminants[captureIlluminantID] == nil {
            throw StockError.unknownVariant(kind: "capture illuminant", id: captureIlluminantID)
        }
        return try resolved(processID: processID, printMediumID: printMediumID)
            .lookDigest(filmFormat: filmFormat, captureIlluminantID: captureIlluminantID)
    }

    public func lookDigest(for settings: DevelopSettings) throws -> String {
        if manifestSchema < 3, settings.processID == nil, settings.printMediumID == nil, settings.filmFormat == .mm35,
           settings.captureIlluminantID == nil {
            return digest
        }
        return try resolvedLookDigest(processID: settings.processID, printMediumID: settings.printMediumID,
                                      filmFormat: settings.filmFormat, captureIlluminantID: settings.captureIlluminantID)
    }

    func lookDigest(filmFormat: FilmFormat, captureIlluminantID: String?) -> String {
        let captureIlluminantID = captureIlluminant(captureIlluminantID)
        var look = LookHasher()
        look.field("argent-resolved-look-v1")
        look.field("schema", ints: [manifestSchema])
        look.field("emulationRevision", optional: emulationRevision)
        look.field("coordinateSpace", negativeCoordinateSpace.rawValue)
        look.field("boxSpeed", floats: [boxSpeed])
        look.field("densityRange", floats: [densityRange])
        look.field("exposurePerUnit", floats: [exposurePerUnit.x, exposurePerUnit.y, exposurePerUnit.z])
        if let exposureJacobian { look.field("exposureJacobian", floats: Self.rows(exposureJacobian)) }
        let encoding = negative.encoding
        look.field("negativeEncoding", floats: [encoding.stopsBelowMidGray, encoding.stopsAboveMidGray, encoding.midGray])
        let negativeDigest: SHA256.Digest
        let printDigest: SHA256.Digest
        if negative.values.count >= 16_384, print.values.count >= 16_384 {
            let negLUT = negative, prnLUT = print
            let pair = Slots<SHA256.Digest?>(Array(repeating: nil, count: 2))
            DispatchQueue.concurrentPerform(iterations: 2) { idx in
                pair.set(idx, (idx == 0 ? negLUT : prnLUT).binarySHA256Digest())
            }
            let both = pair.all
            negativeDigest = both[0]!
            printDigest = both[1]!
        } else {
            negativeDigest = negative.binarySHA256Digest()
            printDigest = print.binarySHA256Digest()
        }
        look.lut("negative", negative, digest: negativeDigest)
        look.lut("print", print, digest: printDigest)
        look.field("printMedium", printMedium.rawValue)
        look.field("captureIlluminantKelvin", floats: captureIlluminantKelvin.map { [$0] })
        look.field("exposureTransform", floats: exposureTransform.map {
            $0.rows.flatMap { $0 } + [$0.softFloorEpsilon, $0.nativeReferenceGray.x, $0.nativeReferenceGray.y,
                                      $0.nativeReferenceGray.z]
        })
        look.field("grain", floats: grain.map { zip($0.amounts, $0.sigma48).flatMap { $0 + $1 } })
        if let halation {
            look.field("halation", floats: [halation.strength, halation.greenShare, halation.radiusMicrometres,
                                            halation.thresholdStops])
            look.field("halationGreenShareMode", halation.greenShareMode.rawValue)
            look.field("halationRing", floats: halation.ringWeights)
            look.field("halationBase", floats: halation.baseThicknessMicrometres.map { [$0] })
        } else {
            look.field("halation", floats: nil)
        }
        look.field("optics", floats: optics.map { optics in
            let t = optics.turbidity, a = optics.adjacency
            return [t.sigmaUm.x, t.sigmaUm.y, t.sigmaUm.z, t.wideWeight.x, t.wideWeight.y, t.wideWeight.z, t.wideRatio,
                    a.gain.x, a.gain.y, a.gain.z, a.radiusUm.x, a.radiusUm.y, a.radiusUm.z, a.narrowRatio]
        })
        if let structuralGrain {
            look.field("structuralGrain", ints: [structuralGrain.modelVersion])
            look.field("structuralGrainToe", structuralGrain.positiveToeLaw)
            look.field("structuralGrainBands", floats: structuralGrain.bandCloudDiametersUm)
            look.field("structuralGrainFine", floats: structuralGrain.fineVarianceShare48)
            look.field("structuralGrainKnots", floats: structuralGrain.densityKnotsNet)
            let fog = structuralGrain.fogSigma48
            look.field("structuralGrainFog", floats: [fog.x, fog.y, fog.z])
        } else {
            look.field("structuralGrain", floats: nil)
        }
        if let captureResponse {
            look.field("captureNative", captureResponse.nativeIlluminant)
            for key in [captureResponse.nativeIlluminant, captureIlluminantID ?? captureResponse.nativeIlluminant] {
                let transform = captureResponse.illuminants[key]
                look.field("captureTransform", optional: transform == nil ? nil : key)
                look.field("captureMatrix", floats: transform.map { entry in
                    (0..<3).flatMap { row -> [Float] in
                        let r = entry.matrix.transpose[row]
                        return [r.x, r.y, r.z]
                    } + [entry.targetGain.x, entry.targetGain.y, entry.targetGain.z,
                         entry.cameraGray.x, entry.cameraGray.y, entry.cameraGray.z]
                })
            }
        } else {
            look.field("captureNative", optional: nil)
        }
        if let monochrome {
            look.field("silver", monochrome.rawValue)
            look.field("silverWeights", floats: MonochromeFilter.allCases.flatMap { filter -> [Float] in
                let w = monochrome.weights(for: filter)
                return [w.x, w.y, w.z]
            })
        } else {
            look.field("silver", optional: nil)
        }
        look.field("monochromeGrain", ints: [monochromeGrain ? 1 : 0])
        if let scenePresence {
            look.field("scenePresence", "\(scenePresence.version)")
            look.field("scenePresenceValues", floats: [scenePresence.texture, scenePresence.clarity, scenePresence.dehaze,
                                                       scenePresenceReference ?? 0])
        } else {
            look.field("scenePresence", optional: nil)
        }
        look.field("process", optional: resolvedProcessID)
        look.field("printVariant", optional: resolvedPrintMediumID)
        look.field("enlargerGlare", floats: resolvedPrintMediumID.flatMap { printVariant($0)?.enlargerGlare }.map { [$0] })
        look.field("filmFormat", filmFormat.rawValue)
        look.field("captureIlluminant", optional: captureIlluminantID)
        return look.hex
    }
}

private struct LookHasher {
    private var hash = SHA256()

    private mutating func rawBytes(_ buffer: UnsafeRawBufferPointer) {
        var count = UInt64(buffer.count).littleEndian
        withUnsafeBytes(of: &count) { hash.update(bufferPointer: $0) }
        hash.update(bufferPointer: buffer)
    }

    private mutating func stringBytes(_ text: String) {
        let handled = text.utf8.withContiguousStorageIfAvailable { bytes -> Bool in
            rawBytes(UnsafeRawBufferPointer(bytes))
            return true
        } ?? false
        if !handled {
            let utf8 = Array(text.utf8)
            utf8.withUnsafeBytes { rawBytes($0) }
        }
    }

    private mutating func name(_ name: String, present: Bool) {
        stringBytes(name)
        var flag: UInt8 = present ? 1 : 0
        withUnsafeBytes(of: &flag) { hash.update(bufferPointer: $0) }
    }

    mutating func field(_ label: String) { name(label, present: true) }

    mutating func field(_ label: String, _ text: String) { field(label, optional: text) }

    mutating func field(_ label: String, optional text: String?) {
        name(label, present: text != nil)
        if let text { stringBytes(text) }
    }

    mutating func field(_ label: String, ints: [Int]) {
        name(label, present: true)
        var count = UInt64(ints.count * 8).littleEndian
        withUnsafeBytes(of: &count) { hash.update(bufferPointer: $0) }
        for value in ints {
            var le = Int64(value).littleEndian
            withUnsafeBytes(of: &le) { hash.update(bufferPointer: $0) }
        }
    }

    mutating func field(_ label: String, floats: [Float]?) {
        name(label, present: floats != nil)
        guard let floats else { return }
        #if _endian(little)
        floats.withUnsafeBytes { rawBytes($0) }
        #else
        var count = UInt64(floats.count * 4).littleEndian
        withUnsafeBytes(of: &count) { hash.update(bufferPointer: $0) }
        for value in floats {
            var le = value.bitPattern.littleEndian
            withUnsafeBytes(of: &le) { hash.update(bufferPointer: $0) }
        }
        #endif
    }

    mutating func lut(_ label: String, _ lut: LUT3D, digest: SHA256.Digest) {
        name(label, present: true)
        digest.withUnsafeBytes { rawBytes($0) }
        field("\(label)Size", ints: [lut.size])
        field("\(label)Domain", floats: [lut.domainMin.x, lut.domainMin.y, lut.domainMin.z,
                                         lut.domainMax.x, lut.domainMax.y, lut.domainMax.z])
    }

    var hex: String { hash.finalize().hexString }
}

public enum RecipeStore {
    public static func besideRaw(_ raw: URL) -> URL {
        raw.deletingPathExtension().appendingPathExtension(Recipe.fileExtension)
    }

    public static func masksBesideRaw(_ raw: URL) -> URL {
        raw.deletingPathExtension().appendingPathExtension(MaskRasterStore.packExtension)
    }

    public static func patchesBesideRaw(_ raw: URL) -> URL {
        raw.deletingPathExtension().appendingPathExtension(PatchStore.packExtension)
    }

    public static func inLibrary(_ frame: Frame, byteCount: Int, library: URL) -> URL {
        let stamp = frame.info.captureDate.map { String(Int(($0.timeIntervalSince1970 * 1000).rounded())) } ?? "0"
        return library.appendingPathComponent("\(frame.name)-\(byteCount)-\(stamp)").appendingPathExtension(Recipe.fileExtension)
    }

    public static var defaultLibrary: URL {
        ApplicationSupport.folder.appendingPathComponent("Recipes", isDirectory: true)
    }

    /// The file's size as it is now. A URL keeps the resource values it was asked for, so the
    /// frame's own URL would give a raw replaced since it was asked the old raw's size.
    ///
    /// The size `URLResourceValues.fileSize` gives, as recipes have always recorded it and the library names them by
    /// (`inLibrary`): the item's own, not followed, so a link's is the link's and not its target's, and a folder has none.
    public static func byteCount(of url: URL) -> Int {
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT != S_IFDIR else { return 0 }
        return Int(info.st_size)
    }

    public static func read(for frame: Frame, library: URL = defaultLibrary, digests: SourceDigests = .shared) -> Recipe? {
        checked(for: frame, library: library, digests: digests)?.recipe
    }

    public struct Checked: Sendable, Equatable {
        public var recipe: Recipe
        public var source: SourceStamp?

        public init(recipe: Recipe, source: SourceStamp?) {
            self.recipe = recipe
            self.source = source
        }
    }

    public enum Check: Sendable {
        case readingWhole
        case knownOnly
    }

    public static func checked(for frame: Frame, library: URL = defaultLibrary, digests: SourceDigests = .shared,
                               check: Check = .readingWhole) -> Checked? {
        let size = byteCount(of: frame.url)
        guard let recipe = stored(for: frame, byteCount: size, library: library) else { return nil }
        switch match(recipe.raw, to: frame.url, byteCount: size, digests: digests, check: check) {
        case .same(let source): return Checked(recipe: recipe, source: source)
        case .different: return Checked(recipe: recipe.forgettingSource(), source: nil)
        case .unknown: return Checked(recipe: recipe.forgettingMeasurement(), source: nil)
        }
    }

    public static func checked(for frames: [Frame], library: URL = defaultLibrary, digests: SourceDigests = .shared,
                               check: Check = .readingWhole, lanes: Int = RollDeveloper.checkLanes,
                               stopped: @Sendable () -> Bool = { false }) -> [Checked?] {
        let found = Slots<Checked?>(frames.map { _ in nil })
        let next = Ticket()
        DispatchQueue.concurrentPerform(iterations: max(1, min(lanes, frames.count))) { _ in
            while !stopped(), let index = next.take(below: frames.count) {
                found.set(index, checked(for: frames[index], library: library, digests: digests, check: check))
            }
        }
        return found.all
    }

    static func stored(for frame: Frame, byteCount size: Int, library: URL) -> Recipe? {
        if let data = try? Data(contentsOf: besideRaw(frame.url)), let recipe = Recipe.decoded(data),
           recipe.raw.fileName == frame.url.lastPathComponent {
            return recipe
        }
        if let data = try? Data(contentsOf: inLibrary(frame, byteCount: size, library: library)) {
            return Recipe.decoded(data)
        }
        return nil
    }

    public enum SourceMatch: Sendable, Equatable {
        case same(SourceStamp)
        case different
        case unknown
    }

    public static func match(_ raw: Recipe.Raw, to url: URL, byteCount size: Int? = nil,
                             digests: SourceDigests = .shared, check: Check = .readingWhole) -> SourceMatch {
        guard raw.byteCount == size ?? byteCount(of: url) else { return .different }
        guard let recorded = raw.sha256 else { return .unknown }
        let known = check == .knownOnly ? digests.known(url) : try? digests.digest(of: url)
        guard let now = known else { return .unknown }
        return recorded == now.sha256 ? .same(now.source) : .different
    }

    @discardableResult
    public static func write(_ recipe: Recipe, for frame: Frame,
                             library: URL = defaultLibrary) throws -> [URL] {
        let data = try recipe.encoded()
        let beside = besideRaw(frame.url)
        do {
            try data.write(to: beside, options: .atomic)
            return [beside]
        } catch {
            try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
            let kept = inLibrary(frame, byteCount: recipe.raw.byteCount, library: library)
            try data.write(to: kept, options: .atomic)
            return [kept]
        }
    }

    public static func sha256(of url: URL) throws -> String {
        try SourceDigests.read(url).sha256
    }
}

public struct RestoredRoll: Sendable, Equatable {
    public let localChoicesEditRevision: UInt64?
    public var stockID: String?
    public var stockDisplayName: String? = nil
    public var controls: RollControls?
    public var overrides: [URL: FrameControls]
    public var destination: URL?
    public var analyses: [URL: ExposureAnalysis]
    public var sources: [URL: SourceStamp] = [:]
    public var manualEdits: [URL: ManualEdit] = [:]

    public init(frames: [Frame], checked: [RecipeStore.Checked?]) {
        self.init(frames: frames, recipes: checked.map { $0?.recipe })
        let sources = zip(frames, checked).compactMap { frame, checked in checked?.source.map { (frame.url, $0) } }
        self.sources = Dictionary(sources, uniquingKeysWith: { a, _ in a })
        analyses = analyses.filter { self.sources[$0.key] != nil }
        manualEdits = manualEdits.filter { self.sources[$0.key] != nil }
    }

    public init(frames: [Frame], recipes: [Recipe?]) {
        let found = zip(frames, recipes).compactMap { frame, recipe in recipe.map { (frame, $0) } }
        var incoming: [URL: String] = [:]
        for (frame, recipe) in found {
            if let arrival = FrameFiles.arrival(of: frame.url, sha256: recipe.raw.sha256), arrival != recipe.rollArrival {
                incoming[frame.url] = arrival
            }
        }
        let local = found.filter { incoming[$0.0.url] == nil }
        let choices = local.isEmpty
            ? found.filter { incoming[$0.0.url]?.hasPrefix(FrameFiles.firstArrivalPrefix) == true }
            : local
        let newest = choices.max { a, b in
            if a.1.editRevision != nil || b.1.editRevision != nil {
                let ar = a.1.editRevision ?? 0, br = b.1.editRevision ?? 0
                if ar != br { return ar < br }
                return (a.1.editDate ?? .distantPast) < (b.1.editDate ?? .distantPast)
            }
            return (a.1.develops.last?.date ?? .distantPast) < (b.1.develops.last?.date ?? .distantPast)
        }?.1
        localChoicesEditRevision = local.isEmpty ? nil : newest?.editRevision
        stockID = newest.map { $0.frame.stock == nil ? $0.stock.id : $0.rollStock ?? $0.stock.id }
        if let stockID {
            if let newest, newest.stock.id == stockID {
                stockDisplayName = newest.stock.displayName
            } else {
                stockDisplayName = found.first(where: { $0.1.stock.id == stockID })?.1.stock.displayName
            }
        }
        controls = newest?.roll
        overrides = Dictionary(found.compactMap { frame, recipe in
            let own = incoming[frame.url] == nil ? recipe.frame : Self.arrivingControls(of: recipe)
            return own.isEmpty ? nil : (frame.url, own)
        }, uniquingKeysWith: { a, _ in a })
        destination = found.compactMap { frame, recipe in
            recipe.develops.last { $0.remembersDestination != false && $0.belongs(to: frame) }
        }.max { $0.date < $1.date }
            .map { URL(fileURLWithPath: $0.file).deletingLastPathComponent() }
        manualEdits = Dictionary(found.compactMap { frame, recipe in
            recipe.manual.map { (frame.url, $0) }
        }, uniquingKeysWith: { a, _ in a })
        analyses = Dictionary(found.compactMap { frame, recipe in
            recipe.analysis.flatMap { $0.isCurrent ? (frame.url, $0) : nil }
        }, uniquingKeysWith: { a, _ in a })
    }

    private static func arrivingControls(of recipe: Recipe) -> FrameControls {
        var own = recipe.frame
        own.sceneColorMatch = nil
        own.stock = own.stock ?? recipe.stock.id
        own.ratedAt = own.ratedAt ?? recipe.roll.ratedAt
        own.labBalance = own.labBalance ?? recipe.roll.labBalance
        own.monochromeFilter = own.monochromeFilter ?? recipe.roll.monochromeFilter ?? MonochromeFilter.none
        own.paperGrade = own.paperGrade ?? recipe.roll.paperGrade ?? .normal
        return own
    }
}

final class Slots<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [Value]
    init(_ values: [Value]) { self.values = values }
    func set(_ index: Int, _ value: Value) { lock.withLock { values[index] = value } }
    var all: [Value] { lock.withLock { values } }
}

final class Ticket: @unchecked Sendable {
    private let lock = NSLock()
    private var next = 0
    func take(below count: Int) -> Int? {
        lock.withLock {
            guard next < count else { return nil }
            defer { next += 1 }
            return next
        }
    }
}

package struct RetiredPrintCorrections: Sendable, Equatable, Hashable {
    package var localPrintCast: RetiredJSON?
    package var sceneInputStops: RetiredJSON?
    package var commonPrintDetail: RetiredJSON?
    package var materialPrint: RetiredJSON?

    package var isEmpty: Bool {
        localPrintCast == nil && sceneInputStops == nil && commonPrintDetail == nil && materialPrint == nil
    }
}

package indirect enum RetiredJSON: Sendable, Equatable, Hashable, Codable {
    case null
    case bool(Bool)
    case integer(Int64)
    case number(Double)
    case string(String)
    case array([RetiredJSON])
    case object([String: RetiredJSON])

    package init(from decoder: any Decoder) throws {
        if let container = try? decoder.container(keyedBy: DynamicKey.self) {
            var map: [String: RetiredJSON] = [:]
            for key in container.allKeys {
                map[key.stringValue] = try container.decode(RetiredJSON.self, forKey: key)
            }
            self = .object(map)
        } else if var container = try? decoder.unkeyedContainer() {
            var items: [RetiredJSON] = []
            while !container.isAtEnd { items.append(try container.decode(RetiredJSON.self)) }
            self = .array(items)
        } else {
            let container = try decoder.singleValueContainer()
            if container.decodeNil() { self = .null }
            else if let value = try? container.decode(Bool.self) { self = .bool(value) }
            else if let value = try? container.decode(Int64.self) { self = .integer(value) }
            else if let value = try? container.decode(Double.self) { self = .number(value) }
            else if let value = try? container.decode(String.self) { self = .string(value) }
            else {
                throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unsupported retired JSON value.")
            }
        }
    }

    package func encode(to encoder: any Encoder) throws {
        switch self {
        case .null:
            var container = encoder.singleValueContainer()
            try container.encodeNil()
        case .bool(let value):
            var container = encoder.singleValueContainer()
            try container.encode(value)
        case .integer(let value):
            var container = encoder.singleValueContainer()
            try container.encode(value)
        case .number(let value):
            var container = encoder.singleValueContainer()
            try container.encode(value)
        case .string(let value):
            var container = encoder.singleValueContainer()
            try container.encode(value)
        case .array(let values):
            var container = encoder.unkeyedContainer()
            for value in values { try container.encode(value) }
        case .object(let values):
            var container = encoder.container(keyedBy: DynamicKey.self)
            for (key, value) in values { try container.encode(value, forKey: DynamicKey(stringValue: key)) }
        }
    }

    private struct DynamicKey: CodingKey {
        var stringValue: String
        var intValue: Int? { nil }
        init(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { nil }
    }
}
