import ArgentCore
import CoreAI
import CryptoKit
import Darwin
import Foundation

extension ObjectClearGraph {
    var inputNames: [String] {
        switch self {
        case .objectEncoder: ["object"]
        case .vaeEncoder: ["picture"]
        case .unet: ["sample", "timestep", "states", "pooled", "time_ids"]
        case .vaeDecoder: ["latents"]
        }
    }

    var outputNames: [String] {
        switch self {
        case .objectEncoder: ["fused", "embeds"]
        case .vaeEncoder: ["moments"]
        case .unet: ["noise", "attention"]
        case .vaeDecoder: ["picture"]
        }
    }

    var isSized: Bool { self != .objectEncoder }

    var preparationWeight: Double { self == .unet ? 8 : 1 }

    var canaryInputs: [(name: String, values: [Float], shape: [Int])] {
        let height = 512, width = 768, h = height / 8, w = width / 8
        func pattern(_ shape: [Int], _ salt: UInt64) -> [Float] {
            (0..<UInt64(shape.reduce(1, *))).map { i in
                let v = (((i + salt) &* 2_654_435_761) & 0xFFFF_FFFF) >> 8
                return Float(v) / Float(1 << 24) * 2 - 1
            }
        }
        switch self {
        case .vaeDecoder: return [("latents", pattern([1, 4, h, w], 1), [1, 4, h, w])]
        case .vaeEncoder: return [("picture", pattern([1, 3, height, width], 2), [1, 3, height, width])]
        case .objectEncoder: return [("object", pattern([1, 3, 224, 224], 3), [1, 3, 224, 224])]
        case .unet:
            let ids = [Float(height), Float(width), 0, 0, Float(height), Float(width)]
            return [("sample", pattern([1, 9, h, w], 4), [1, 9, h, w]), ("timestep", [501], [1]),
                    ("states", pattern([1, 77, 2048], 5), [1, 77, 2048]), ("pooled", pattern([1, 1280], 6), [1, 1280]),
                    ("time_ids", ids, [1, 6])]
        }
    }
}

enum ObjectClearError: Error, CustomStringConvertible, Equatable {
    case unavailable(String)
    case failed(String)

    var description: String {
        switch self {
        case .unavailable(let why): "The model is unavailable: \(why)"
        case .failed(let why): why
        }
    }
}

extension ObjectClearFolder {
    func checked() throws -> [ObjectClearGraph: String] {
        do { return try check() } catch let refused as Unavailable { throw ObjectClearError.unavailable(refused.why) }
    }

    func textStates() throws -> (states: [Float], pooled: [Float]) {
        let data: Data
        do { data = try textStatesData() } catch let refused as Unavailable { throw ObjectClearError.unavailable(refused.why) }
        let count = ObjectClear.tokens * ObjectClear.stateWidth + ObjectClear.pooledWidth
        guard data.count == 2 * count else {
            throw ObjectClearError.unavailable("\(Self.textStatesFile) holds \(data.count / 2) values, not \(count); build it again with \(Self.script)")
        }
        let values = data.withUnsafeBytes { raw in
            (0..<count).map { Float(Float16(bitPattern: UInt16(littleEndian: raw.loadUnaligned(fromByteOffset: 2 * $0, as: UInt16.self)))) }
        }
        let split = ObjectClear.tokens * ObjectClear.stateWidth
        return (Array(values[..<split]), Array(values[split...]))
    }
}

protocol ObjectClearNetworks: Sendable {
    func encodeObject(_ object: [Float]) async throws -> [Float]
    func encodePicture(_ picture: [Float], width: Int, height: Int) async throws -> [Float]
    func unet(sample: [Float], timestep: Float, states: [Float], pooled: [Float], timeIDs: [Float], width: Int, height: Int)
        async throws -> (noise: [Float], attention: [Float])
    func decode(_ latents: [Float], width: Int, height: Int) async throws -> [Float]
}

/// A loaded graph keeps on the GPU what it compiled for each size it has seen. H1 found the UNet's fourth size fail with the GPU
/// out of memory, and every call after it, with no error but outputs of zeros; dropping the model and loading it again for a new
/// size works. So a new size drops and reloads the sized graphs, and every output is checked: a value that is not a number, or a
/// noise or picture of zeros, is a failed call with its reason, never a picture.
actor ObjectClearRuntime: ObjectClearNetworks {
    /// One options value, so Core AI keeps one compiled copy of each graph (as `MaskModels.specializationOptions`).
    static let options = SpecializationOptions.default

    let folder: ObjectClearFolder
    private var functions: [ObjectClearGraph: InferenceFunction] = [:]
    private(set) var size: (width: Int, height: Int)?
    private(set) var timings: [String: Double] = [:]

    init(folder: ObjectClearFolder) {
        self.folder = folder
    }

    var loaded: Set<ObjectClearGraph> { Set(functions.keys) }

    func load(_ graphs: [ObjectClearGraph] = ObjectClearGraph.allCases) async throws {
        for graph in graphs where functions[graph] == nil {
            let started = ContinuousClock.now
            let model: AIModel
            do {
                model = try await AIModel(contentsOf: folder.url(of: graph), options: Self.options)
            } catch {
                throw ObjectClearError.unavailable("\(graph.fileName) did not load: \(error.localizedDescription)")
            }
            guard let function = try model.loadFunction(named: "main") else {
                throw ObjectClearError.unavailable("\(graph.fileName) has no function main; its functions are \(model.functionNames)")
            }
            let names = function.descriptor.inputNames, outputs = function.descriptor.outputNames
            guard Set(names) == Set(graph.inputNames), Set(outputs) == Set(graph.outputNames) else {
                throw ObjectClearError.unavailable("\(graph.fileName) takes \(names) and gives \(outputs), not \(graph.inputNames) and \(graph.outputNames)")
            }
            functions[graph] = function
            timings["load \(graph.rawValue)"] = (ContinuousClock.now - started).seconds
        }
    }

    func unload(_ graphs: [ObjectClearGraph] = ObjectClearGraph.allCases) {
        for graph in graphs { functions[graph] = nil }
        if graphs.contains(where: \.isSized) { size = nil }
    }

    func isWarm(width: Int, height: Int) -> Bool {
        size.map { $0.width == width && $0.height == height } ?? false
    }

    @discardableResult func use(width: Int, height: Int) async throws -> Bool {
        if let size, size.width == width && size.height == height { return false }
        let dropped = size != nil
        if dropped {
            let sized = ObjectClearGraph.allCases.filter(\.isSized)
            unload(sized)
            try await load(sized)
        }
        size = (width, height)
        return dropped
    }

    /// Compiles the sized graphs for a size by calling each once on zeros: the first call with a size is what compiles it
    /// (Core AI has no call that compiles for a shape ahead).
    func warm(width: Int, height: Int) async throws {
        try await use(width: width, height: height)
        let h = height / ObjectClear.latentScale, w = width / ObjectClear.latentScale
        let started = ContinuousClock.now
        _ = try await call(.unet, [
            ("sample", [Float](repeating: 0, count: 9 * h * w), [1, 9, h, w]), ("timestep", [501], [1]),
            ("states", [Float](repeating: 0, count: ObjectClear.tokens * ObjectClear.stateWidth), [1, ObjectClear.tokens, ObjectClear.stateWidth]),
            ("pooled", [Float](repeating: 0, count: ObjectClear.pooledWidth), [1, ObjectClear.pooledWidth]),
            ("time_ids", [Float(height), Float(width), 0, 0, Float(height), Float(width)], [1, 6]),
        ], checked: false)
        _ = try await call(.vaeEncoder, [("picture", [Float](repeating: 0, count: 3 * width * height), [1, 3, height, width])], checked: false)
        _ = try await call(.vaeDecoder, [("latents", [Float](repeating: 0, count: 4 * h * w), [1, 4, h, w])], checked: false)
        timings["warm"] = (ContinuousClock.now - started).seconds
    }

    func encodeObject(_ object: [Float]) async throws -> [Float] {
        let side = ObjectClear.objectSide
        return try await call(.objectEncoder, [("object", object, [1, 3, side, side])])["fused"]!
    }

    func encodePicture(_ picture: [Float], width: Int, height: Int) async throws -> [Float] {
        try await use(width: width, height: height)
        return try await call(.vaeEncoder, [("picture", picture, [1, 3, height, width])])["moments"]!
    }

    func unet(sample: [Float], timestep: Float, states: [Float], pooled: [Float], timeIDs: [Float], width: Int, height: Int)
        async throws -> (noise: [Float], attention: [Float]) {
        try await use(width: width, height: height)
        let h = height / ObjectClear.latentScale, w = width / ObjectClear.latentScale
        let out = try await call(.unet, [
            ("sample", sample, [1, 9, h, w]), ("timestep", [timestep], [1]),
            ("states", states, [1, ObjectClear.tokens, ObjectClear.stateWidth]), ("pooled", pooled, [1, ObjectClear.pooledWidth]),
            ("time_ids", timeIDs, [1, 6]),
        ])
        return (out["noise"]!, out["attention"]!)
    }

    func decode(_ latents: [Float], width: Int, height: Int) async throws -> [Float] {
        try await use(width: width, height: height)
        let h = height / ObjectClear.latentScale, w = width / ObjectClear.latentScale
        return try await call(.vaeDecoder, [("latents", latents, [1, 4, h, w])])["picture"]!
    }

    /// One call of `graph`, its outputs as floats in their names' order. `checked` refuses an output that is not a number, and a
    /// noise or a picture that is all zeros: H1's out-of-memory GPU answered that way, with nothing thrown.
    func call(_ graph: ObjectClearGraph, _ inputs: [(name: String, values: [Float], shape: [Int])], checked: Bool = true)
        async throws -> [String: [Float]] {
        guard let function = functions[graph] else { throw ObjectClearError.failed("\(graph.rawValue) is not loaded") }
        var arrays: [String: NDArray] = [:]
        for input in inputs {
            guard input.values.count == input.shape.reduce(1, *) else {
                throw ObjectClearError.failed("\(graph.rawValue)'s \(input.name) has \(input.values.count) values, not \(input.shape)")
            }
            arrays[input.name] = NDArray(scalars: input.values, shape: input.shape)
        }
        let started = ContinuousClock.now
        var outputs: InferenceFunction.Outputs
        do {
            outputs = try await function.run(inputs: arrays)
        } catch {
            throw ObjectClearError.failed("\(graph.rawValue) failed: \(error.localizedDescription)")
        }
        var result: [String: [Float]] = [:]
        for name in graph.outputNames {
            guard let array = outputs.remove(name)?.ndArray else { throw ObjectClearError.failed("\(graph.rawValue) gave no \(name)") }
            let values = try Self.floats(array)
            if checked {
                guard values.allSatisfy(\.isFinite) else { throw ObjectClearError.failed("\(graph.rawValue)'s \(name) is not a number") }
                if name == "noise" || name == "picture", !values.contains(where: { $0 != 0 }) {
                    throw ObjectClearError.failed("\(graph.rawValue)'s \(name) came back all zeros: the call failed, likely the GPU out of memory")
                }
            }
            result[name] = values
        }
        timings["call \(graph.rawValue)"] = (ContinuousClock.now - started).seconds
        return result
    }

    static func floats(_ array: NDArray) throws -> [Float] {
        guard array.scalarType == .float32 else { throw ObjectClearError.failed("an output is \(array.scalarType), not 32-bit floats") }
        let total = array.shape.reduce(1, *)
        var result = [Float](repeating: 0, count: total)
        array.view(as: Float.self).withUnsafePointer { pointer, shape, strides in
            var contiguous = true, expected = 1
            for d in (0..<shape.count).reversed() {
                if shape[d] != 1 && strides[d] != expected { contiguous = false }
                expected *= shape[d]
            }
            if contiguous {
                result.withUnsafeMutableBufferPointer { out in
                    _ = memcpy(out.baseAddress!, pointer, total * MemoryLayout<Float>.size)
                }
                return
            }
            var index = [Int](repeating: 0, count: shape.count)
            for i in 0..<total {
                var offset = 0
                for d in 0..<shape.count { offset += index[d] * strides[d] }
                result[i] = pointer[offset]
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

    func canary(_ graph: ObjectClearGraph) async throws -> String {
        try await load([graph])
        if graph.isSized { try await use(width: 768, height: 512) }
        let outputs = try await call(graph, graph.canaryInputs, checked: false)
        var hash = SHA256()
        for name in graph.outputNames { outputs[name]!.withUnsafeBytes { hash.update(bufferPointer: $0) } }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
