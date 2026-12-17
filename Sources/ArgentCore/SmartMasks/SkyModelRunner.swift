import CoreAI
import CryptoKit
import Foundation

public actor SkyModelRunner {
    public static let side = 756
    /// DA3's patch, in the square's pixels: its ViT-L/14 sees the 756 square as 54 × 54 patches.
    public static let patch = 14
    public static let padding = ModelSquare.Padding(mirrored: patch)
    public static let squareRecipe = ModelSquare.recipe(side: side, padding: padding)
    private var model: AIModel?
    private var function: InferenceFunction?
    private var inputDescriptor: NDArrayDescriptor?

    public init() {}

    public var isLoaded: Bool { function != nil }

    public func load(from url: URL) async throws {
        let model = try await AIModel(contentsOf: url, options: MaskModels.specializationOptions)
        let (function, descriptor) = try MaskModelError.mainFunction(of: model, expecting: [1, 1, 3, Self.side, Self.side])
        self.model = model
        self.function = function
        inputDescriptor = descriptor
    }

    public func run(_ square: ModelSquare) async throws -> SkyOutputs {
        guard let function, let inputDescriptor else { throw MaskModelError.notLoaded("the Sky model") }
        guard square.layout.side == Self.side else { throw MaskModelError.badInput("a \(square.layout.side) square for the \(Self.side) Sky model") }
        let started = ContinuousClock.now
        var outputs = try await function.run(inputs: ["image": try MaskModelError.array(square.input, descriptor: inputDescriptor)])
        guard let sky = outputs.remove("sky")?.ndArray else { throw MaskModelError.missingOutput("sky") }
        guard let depth = outputs.remove("depth")?.ndArray else { throw MaskModelError.missingOutput("depth") }
        let skyPlane = try MaskModelError.flatten(sky), depthPlane = try MaskModelError.flatten(depth)
        let plane = Self.side * Self.side
        guard skyPlane.count == plane, depthPlane.count == plane else { throw MaskModelError.missingOutput("sky and depth of \(Self.side) × \(Self.side)") }
        return SkyOutputs(layout: square.layout, padding: square.padding, sky: skyPlane, depth: depthPlane,
                          seconds: (ContinuousClock.now - started).seconds)
    }

    public func unload() {
        function = nil
        inputDescriptor = nil
        model = nil
    }
}

public struct SkyOutputs: Sendable {
    public static let seedCap: Float = 0.6

    public let layout: ModelSquareLayout
    public let padding: ModelSquare.Padding
    public let sky: [Float]
    public let depth: [Float]
    public let seconds: Double

    public init(layout: ModelSquareLayout, padding: ModelSquare.Padding, sky: [Float], depth: [Float],
                seconds: Double = 0) {
        self.layout = layout; self.padding = padding; self.sky = sky; self.depth = depth; self.seconds = seconds
    }

    public var squareRecipe: String { ModelSquare.recipe(side: layout.side, padding: padding) }

    public var seed: (values: [Float], width: Int, height: Int) {
        let crop = ModelSquare.crop(sky, planeSide: SkyModelRunner.side, layout: layout)
        return (crop.map { min(max($0, 0), Self.seedCap) / Self.seedCap }, layout.contentWidth, layout.contentHeight)
    }

    public var digest: String { MaskModelError.digest(of: [sky, depth]) }
}
