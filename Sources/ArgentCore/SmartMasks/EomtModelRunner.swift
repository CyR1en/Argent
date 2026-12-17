import CoreAI
import Foundation

public actor EomtModelRunner {
    public static let side = 768
    public static let mapSide = side / 4
    public static let padding: ModelSquare.Padding = .edge
    private var model: AIModel?
    private var function: InferenceFunction?
    private var inputDescriptor: NDArrayDescriptor?

    public init() {}

    public var isLoaded: Bool { function != nil }

    public func load(from url: URL) async throws {
        let model = try await AIModel(contentsOf: url, options: MaskModels.specializationOptions)
        let (function, descriptor) = try MaskModelError.mainFunction(of: model, expecting: [1, 3, Self.side, Self.side])
        self.model = model
        self.function = function
        inputDescriptor = descriptor
    }

    public func run(_ square: ModelSquare) async throws -> EomtMaps {
        guard let function, let inputDescriptor else { throw MaskModelError.notLoaded("the water model") }
        guard square.layout.side == Self.side else { throw MaskModelError.badInput("a \(square.layout.side) square for the \(Self.side) water model") }
        let started = ContinuousClock.now
        var outputs = try await function.run(inputs: ["image": try MaskModelError.array(square.input, descriptor: inputDescriptor)])
        guard let maps = outputs.remove("maps")?.ndArray else { throw MaskModelError.missingOutput("maps") }
        let flat = try MaskModelError.flatten(maps)
        let plane = Self.mapSide * Self.mapSide
        guard flat.count == 3 * plane else { throw MaskModelError.missingOutput("maps of 3 × \(Self.mapSide) × \(Self.mapSide)") }
        return EomtMaps(layout: square.layout, water: Array(flat[0..<plane]), sky: Array(flat[plane..<(2 * plane)]),
                        classIndex: Array(flat[(2 * plane)...]), seconds: (ContinuousClock.now - started).seconds)
    }

    public func unload() {
        function = nil
        inputDescriptor = nil
        model = nil
    }
}

public struct EomtMaps: Sendable {
    public let layout: ModelSquareLayout
    public let water: [Float]
    public let sky: [Float]
    public let classIndex: [Float]
    public let seconds: Double

    public init(layout: ModelSquareLayout, water: [Float], sky: [Float], classIndex: [Float], seconds: Double = 0) {
        self.layout = layout; self.water = water; self.sky = sky; self.classIndex = classIndex; self.seconds = seconds
    }

    public func resampled(_ plane: [Float], toWidth width: Int, height: Int) -> [Float] {
        ModelSquare.resample(plane, planeSide: EomtModelRunner.mapSide, layout: layout, toWidth: width, height: height)
    }

    public var digest: String { MaskModelError.digest(of: [water, sky, classIndex]) }
}
