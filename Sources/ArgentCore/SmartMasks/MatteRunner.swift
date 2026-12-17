import CoreAI
import Foundation

public actor MatteRunner {
    public static let side = 1024
    private var model: AIModel?
    private var function: InferenceFunction?
    private var inputDescriptor: NDArrayDescriptor?

    public init() {}

    public var isLoaded: Bool { function != nil }

    public func load(from url: URL) async throws {
        let model = try await AIModel(contentsOf: url, options: MaskModels.specializationOptions)
        let (function, descriptor) = try MaskModelError.mainFunction(of: model, expecting: [1, 4, Self.side, Self.side])
        self.model = model
        self.function = function
        inputDescriptor = descriptor
    }

    public func run(tile: [Float16]) async throws -> [Float] {
        guard let function, let inputDescriptor else { throw MaskModelError.notLoaded("the matting model") }
        guard tile.count == 4 * Self.side * Self.side else { throw MaskModelError.badInput("a tile of \(tile.count) values") }
        var outputs = try await function.run(inputs: ["image": try MaskModelError.array(tile, descriptor: inputDescriptor)])
        guard let output = outputs.remove("alpha")?.ndArray else { throw MaskModelError.missingOutput("alpha") }
        let alpha = try MaskModelError.flatten(output)
        guard alpha.count == Self.side * Self.side else { throw MaskModelError.missingOutput("alpha of \(Self.side) × \(Self.side)") }
        guard alpha.allSatisfy(\.isFinite) else { throw MaskModelError.nonFinite("the matting model's alpha") }
        return alpha
    }

    public func unload() {
        function = nil
        inputDescriptor = nil
        model = nil
    }
}
