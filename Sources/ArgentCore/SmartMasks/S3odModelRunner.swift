import CoreAI
import Foundation

public actor S3odModelRunner {
    public static let side = 1024
    public static let padding: ModelSquare.Padding = .black
    public static let squareRecipe = ModelSquare.recipe(side: side, padding: padding)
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

    public func run(_ square: ModelSquare) async throws -> S3odOutputs {
        guard let function, let inputDescriptor else { throw MaskModelError.notLoaded("the Subject model") }
        guard square.layout.side == Self.side else { throw MaskModelError.badInput("a \(square.layout.side) square for the \(Self.side) Subject model") }
        let started = ContinuousClock.now
        var outputs = try await function.run(inputs: ["image": try MaskModelError.array(square.input, descriptor: inputDescriptor)])
        guard let masksArray = outputs.remove("masks")?.ndArray else { throw MaskModelError.missingOutput("masks") }
        guard let iouArray = outputs.remove("iou")?.ndArray else { throw MaskModelError.missingOutput("iou") }
        let masks = try MaskModelError.flatten(masksArray), iou = try MaskModelError.flatten(iouArray)
        let plane = Self.side * Self.side
        guard masks.count == S3odOutputs.maskCount * plane, iou.count == S3odOutputs.maskCount else {
            throw MaskModelError.missingOutput("masks of \(S3odOutputs.maskCount) × \(Self.side) × \(Self.side) and \(S3odOutputs.maskCount) IoUs")
        }
        guard masks.allSatisfy(\.isFinite), iou.allSatisfy(\.isFinite) else { throw MaskModelError.nonFinite("the Subject model's masks or IoUs") }
        return S3odOutputs(layout: square.layout, masks: masks, iou: iou, seconds: (ContinuousClock.now - started).seconds)
    }

    public func unload() {
        function = nil
        inputDescriptor = nil
        model = nil
    }
}

public struct S3odOutputs: Sendable {
    public static let maskCount = 3

    public let layout: ModelSquareLayout
    public let masks: [Float]
    public let iou: [Float]
    public let seconds: Double

    public init(layout: ModelSquareLayout, masks: [Float], iou: [Float], seconds: Double = 0) {
        self.layout = layout; self.masks = masks; self.iou = iou; self.seconds = seconds
    }

    public var selectedIndex: Int { iou.indices.max { iou[$0] < iou[$1] } ?? 0 }

    public var selectedContent: [Float] {
        let plane = S3odModelRunner.side * S3odModelRunner.side, k = selectedIndex
        return ModelSquare.crop(Array(masks[(k * plane)..<((k + 1) * plane)]), planeSide: S3odModelRunner.side, layout: layout)
    }

    public var digest: String { MaskModelError.digest(ofHalves: [masks], thenFloats: [iou]) }
}
