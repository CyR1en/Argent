import CryptoKit
import Foundation

/// The four graphs package H1 converted (`scripts/convert-objectclear.zsh`): built into `build/models/` and cloned into the app's
/// `Contents/Resources/Models/` by `scripts/build-app.sh`, or installed in Application Support's `Models` by Remove's model's
/// download (`RemoveModelPack`). A conversion is not byte-deterministic, so each graph is named by its recipe id and its outputs'
/// hash on the canary input (`scripts/models/objectclear_canary.py`); these are pinned here, and a folder whose manifests say
/// otherwise is refused, as `MaskModels.identity(of:)` refuses a mask model. Every input and output is a 32-bit float.
///
/// Here is what names a graph on disk, which the app, the download and the helper all read; what the helper alone needs to run
/// one (its inputs, its outputs, its canary) is its own extension (`ArgentRemoveHelper`).
public enum ObjectClearGraph: String, CaseIterable, Sendable, Codable {
    /// CLIP ViT-L/14 vision and the fusion module: the object, 224 square, to the row that stands for it in the prompt.
    case objectEncoder = "objectclear-object-encoder"
    case vaeEncoder = "objectclear-vae-encoder"
    /// The UNet, with the cross-attention at the object's token as a second output.
    case unet = "objectclear-unet"
    case vaeDecoder = "objectclear-vae-decoder"

    public var fileName: String { rawValue + ".aimodel" }
    public var manifestName: String { rawValue + ".manifest.json" }

    public var recipeID: String { "objectclear-c052d91-sym64to1344-f16-1-" + recipeSuffix }

    private var recipeSuffix: String {
        switch self {
        case .objectEncoder: "object_encoder"
        case .vaeEncoder: "vae_encoder"
        case .unet: "unet"
        case .vaeDecoder: "vae_decoder"
        }
    }

    /// The SHA-256 of its float32 outputs on the canary input, in output order (measured by H1 in Python, four conversions alike).
    public var canarySHA256: String {
        switch self {
        case .objectEncoder: "c428d36849a4be7e69efb5f3232b29e5490ce7a2cb4fd4272669591df7e82f91"
        case .vaeEncoder: "539a7d750adf0abd113940bfd58db5ee2d1080b71563db429c3ebacfaf2cb890"
        case .unet: "2bb82a3ae1d28130a0de4fa07a624af7804a6cb9359f8d45ee7c4327a766c9b4"
        case .vaeDecoder: "cc781c1c5e6e0129ab0a8f5f761db9c1f490040a060ba75fbe81862853ec0bbe"
        }
    }

    /// The SHA-256 of the canary input itself, the float32 inputs in input order.
    public var canaryInputSHA256: String {
        switch self {
        case .objectEncoder: "b50897a8bdea79c915def9c8c8e8808464cf5085b0af8fe3dc0461fc1ce2348c"
        case .vaeEncoder: "376d63130e3e5118e2a5658b610d56332ad2eb751da1b6d829fca4ec88dce261"
        case .unet: "249e704421cd2f63beaa597856d5e39777e406f1402384bda1eedd5b6eb621e0"
        case .vaeDecoder: "f5b3d43b0790c8b78450438ca8440688e2378047877413e55eba504fac05a9b5"
        }
    }
}

/// The model's folder: the four graphs, their manifests and the fixed text states, checked before anything is loaded.
public struct ObjectClearFolder: Sendable {
    public static let textStatesFile = "objectclear-text-states.f16"
    /// The text states' layout, beside them: what the recipe wrote of the prompt, its tokens and the file's hash.
    public static let textStatesNotes = "objectclear-text-states.json"
    /// The text states' SHA-256: the same on every run of the recipe (H1).
    public static let textStatesSHA256 = "1e180c5ec607d149b4e3b4cb839f5f67e7a8c6df7b95aa5964cb0d94cfef6a80"
    /// The UNet's weights, `unet/diffusion_pytorch_model.fp16.safetensors`: what a removal records as the model that drew it.
    public static let weightsSHA256 = "fb0c35b0be8bba4ecd61dfca4e716a0a9878639c5fc271a05a780b4dc2366c31"
    public static let script = "scripts/convert-objectclear.zsh"

    /// Everything a whole model is, by its name in the folder: each graph and its manifest, then the text states and their notes.
    public static let names: [String] = ObjectClearGraph.allCases.flatMap { [$0.fileName, $0.manifestName] } + [textStatesFile, textStatesNotes]

    /// Why a folder is not the model the pins name.
    public struct Unavailable: Error, Equatable, CustomStringConvertible {
        public let why: String

        public init(_ why: String) { self.why = why }

        public var description: String { why }
    }

    public let directory: URL

    public init(directory: URL) {
        self.directory = directory
    }

    public func url(of graph: ObjectClearGraph) -> URL { directory.appendingPathComponent(graph.fileName, isDirectory: true) }

    /// `main.hash` of each graph, after checking its manifest against the pins: this conversion, and Core AI's key for its
    /// compiled copy. A few small files read: no graph is.
    public func check() throws -> [ObjectClearGraph: String] {
        var hashes: [ObjectClearGraph: String] = [:]
        for graph in ObjectClearGraph.allCases {
            guard let hash = try? Data(contentsOf: url(of: graph).appendingPathComponent("main.hash")), hash.count == 32 else {
                throw Unavailable("\(graph.fileName) is not in \(directory.path); build it with \(Self.script)")
            }
            struct Manifest: Decodable {
                var recipeID: String, canary: String, canaryInput: String
                enum CodingKeys: String, CodingKey {
                    case recipeID = "recipe id", canary = "canary output sha256", canaryInput = "canary input sha256"
                }
            }
            guard let data = try? Data(contentsOf: directory.appendingPathComponent(graph.manifestName)),
                  let manifest = try? JSONDecoder().decode(Manifest.self, from: data) else {
                throw Unavailable("\(graph.manifestName) is missing or unreadable; build the model again with \(Self.script)")
            }
            guard manifest.recipeID == graph.recipeID, manifest.canary == graph.canarySHA256,
                  manifest.canaryInput == graph.canaryInputSHA256 else {
                throw Unavailable("\(graph.fileName) was built by recipe \(manifest.recipeID) with canary "
                                  + "\(manifest.canary.prefix(8)), not \(graph.recipeID) with \(graph.canarySHA256.prefix(8)); "
                                  + "build it again with \(Self.script)")
            }
            if graph == .unet {
                struct Weights: Decodable {
                    var weights: String
                    enum CodingKeys: String, CodingKey { case weights = "weights sha256" }
                }
                guard (try? JSONDecoder().decode(Weights.self, from: data))?.weights == Self.weightsSHA256 else {
                    throw Unavailable("\(graph.manifestName) names other weights than \(Self.weightsSHA256.prefix(8))")
                }
            }
            hashes[graph] = hash.map { String(format: "%02x", $0) }.joined()
        }
        return hashes
    }

    /// Whether the folder holds the model the pins name, as far as can be told without reading a graph: every manifest passes
    /// `check`, and the text states are there. What the app asks before it starts the helper on a folder, and what decides
    /// whether Remove's model is installed.
    public var isWhole: Bool {
        guard (try? check()) != nil else { return false }
        return FileManager.default.fileExists(atPath: directory.appendingPathComponent(Self.textStatesFile).path)
    }

    /// The text states' bytes, checked against their hash.
    public func textStatesData(expecting sha256: String = ObjectClearFolder.textStatesSHA256) throws -> Data {
        let file = directory.appendingPathComponent(Self.textStatesFile)
        guard let data = try? Data(contentsOf: file) else {
            throw Unavailable("\(Self.textStatesFile) is not in \(directory.path); build it with \(Self.script)")
        }
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        guard digest == sha256 else {
            throw Unavailable("\(Self.textStatesFile) is not the recipe's (\(digest.prefix(8))); build it again with \(Self.script)")
        }
        return data
    }

    /// The whole model read and held against itself: every manifest passes `check`, every graph's `main.mlirb` hashes to its
    /// `main.hash`, and the text states are the recipe's. Six gigabytes read, some seconds: for a download before it is put in
    /// place (`RemoveModelPack`), never for a load. `isCancelled` is asked between the chunks of a file.
    public func verify(textStatesSHA256: String = ObjectClearFolder.textStatesSHA256, isCancelled: () -> Bool = { false }) throws {
        let hashes = try check()
        for graph in ObjectClearGraph.allCases {
            let file = url(of: graph).appendingPathComponent("main.mlirb")
            guard let handle = try? FileHandle(forReadingFrom: file) else {
                throw Unavailable("\(graph.fileName)'s main.mlirb could not be read")
            }
            defer { try? handle.close() }
            var hash = SHA256()
            while true {
                if isCancelled() { throw CancellationError() }
                let done: Bool = try autoreleasepool {
                    guard let chunk = try handle.read(upToCount: 8 << 20), !chunk.isEmpty else { return true }
                    hash.update(data: chunk)
                    return false
                }
                if done { break }
            }
            guard hash.finalize().map({ String(format: "%02x", $0) }).joined() == hashes[graph] else {
                throw Unavailable("\(graph.fileName)'s main.mlirb is not its main.hash")
            }
        }
        _ = try textStatesData(expecting: textStatesSHA256)
        guard FileManager.default.fileExists(atPath: directory.appendingPathComponent(Self.textStatesNotes).path) else {
            throw Unavailable("\(Self.textStatesNotes) is not in \(directory.path)")
        }
    }
}
