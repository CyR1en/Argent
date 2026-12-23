import Foundation

public enum RemovalPipeline {
    public static let contextShare: Float = 0.5
    public static let contextRange = 128...512
    /// A crop's working sides are made multiples of this, with more context, and `RemovalPatch.shortSide` at least where the
    /// frame allows it. The model compiles for each working size at its first use, seven to ten seconds, and holds one size at
    /// a time; on a coarse grid two removals in a row are likely to share a size.
    public static let sizeStep = 128
    public static let medianTarget: Float = 0.25
    public static let maskGrowth = 4
    static let unnotedMaskGrowth = 2
    public static let attentionThreshold: UInt8 = 128
    public static func changedGrowth(shortSide: Int) -> Int { max(2, shortSide / 128) }
    public static func matchBlur(shortSide: Int) -> Int { max(3, shortSide / 96) }
    public static let feather = 3

    public struct Selection: Sendable, Equatable {
        public let width: Int
        public let height: Int
        public let coverage: [UInt8]
        public init(width: Int, height: Int, coverage: [UInt8]) throws {
            guard width > 0, height > 0, coverage.count == width * height else {
                throw RemovalError.invalid("a selection's coverage is its width by its height")
            }
            let selected = coverage.withUnsafeBytes { bytes -> Bool in
                let words = bytes.count / 8
                for word in 0..<words where bytes.loadUnaligned(fromByteOffset: word * 8, as: UInt64.self) & 0x8080_8080_8080_8080 != 0 {
                    return true
                }
                for byte in (words * 8)..<bytes.count where bytes[byte] >= 128 { return true }
                return false
            }
            guard selected else { throw RemovalError.invalid("nothing is selected") }
            self.width = width; self.height = height; self.coverage = coverage
        }
    }

    public struct Plan: Sendable, Equatable {
        public let box: RemovalPatch.Box
        public let object: [UInt8]
        public let frameWidth: Int
        public let frameHeight: Int
        public init(box: RemovalPatch.Box, object: [UInt8], frameWidth: Int, frameHeight: Int) throws {
            guard object.count == box.width * box.height, box.x + box.width <= frameWidth, box.y + box.height <= frameHeight else {
                throw RemovalError.invalid("a plan's mask is its box's size, inside the frame")
            }
            self.box = box; self.object = object; self.frameWidth = frameWidth; self.frameHeight = frameHeight
        }
    }

    public struct Crop: Sendable, Equatable {
        public let box: RemovalPatch.Box
        public let rgb: [Float16]
        public let decoder: String
        public init(box: RemovalPatch.Box, rgb: [Float16], decoder: String) throws {
            guard rgb.count == box.width * box.height * 3 else { throw RemovalError.invalid("a crop's pixels are its box's size") }
            self.box = box; self.rgb = rgb; self.decoder = decoder
        }
    }

    public struct Prepared: Sendable, Equatable {
        public let job: RemovalJob
        public let plan: Plan
        public let crop: Crop
        public let gain: Float
        public let original: [Float]
    }

    public static func workingSize(width: Int, height: Int) -> (width: Int, height: Int) {
        let multiple = RemovalPatch.sideMultiple, limit = RemovalPatch.longSideLimit, least = Double(RemovalPatch.shortSide)
        let long = Double(max(width, height)), short = Double(min(width, height))
        var scale = min(1, Double(limit) / long)
        if short * scale < least { scale = min(Double(limit) / long, least / short) }
        func side(_ pixels: Int) -> Int {
            min(limit, max(RemovalPatch.leastWorkingSide, Int((Double(pixels) * scale / Double(multiple)).rounded()) * multiple))
        }
        return (side(width), side(height))
    }

    public static func plan(_ selection: Selection, geometry: LensGeometry?, frameWidth: Int, frameHeight: Int) throws -> Plan {
        let sides = 1...RemovalPatch.Box.limit
        guard sides.contains(frameWidth), sides.contains(frameHeight) else {
            throw RemovalError.invalid("a frame's sides are 1 to \(RemovalPatch.Box.limit) pixels")
        }
        let carried = carried(selection, geometry: geometry, frameWidth: frameWidth, frameHeight: frameHeight)
        guard let bounds = carried.bounds else { throw RemovalError.invalid("nothing is selected at the frame's size") }
        let box = try cropBox(around: bounds, frameWidth: frameWidth, frameHeight: frameHeight)
        return try Plan(box: box, object: carried.cut(to: box), frameWidth: frameWidth, frameHeight: frameHeight)
    }

    public static func plan(retrying patch: RemovalPatch, frameWidth: Int, frameHeight: Int) throws -> Plan {
        let given = patch.objectAlpha.map { $0 >= 128 ? UInt8(255) : 0 }
        let object = shrunk(given, width: patch.width, height: patch.height, by: patch.notes.growth ?? unnotedMaskGrowth)
        let mask = resampled(object.contains(255) ? object : given, width: patch.width, height: patch.height,
                             to: (patch.box.width, patch.box.height))
        guard mask.contains(255) else { throw RemovalError.invalid("the patch's object alpha selects nothing") }
        return try Plan(box: patch.box, object: mask, frameWidth: frameWidth, frameHeight: frameHeight)
    }

    public static func prepare(_ crop: Crop, plan: Plan, steps: Int = RemovalJob.defaultSteps,
                               guidance: Float = RemovalJob.defaultGuidance, seed: UInt64) throws -> Prepared {
        try prepare(crop, plan: plan, steps: steps, guidance: guidance, seed: seed,
                    size: workingSize(width: plan.box.width, height: plan.box.height), wholePixels: false)
    }

    static func prepare(_ crop: Crop, plan: Plan, steps: Int, guidance: Float, seed: UInt64, size: (width: Int, height: Int),
                        wholePixels: Bool) throws -> Prepared {
        guard crop.box == plan.box else { throw RemovalError.invalid("a crop is cut to its plan's box") }
        let box = plan.box
        let object = resampled(plan.object, width: box.width, height: box.height, to: size)
        guard object.contains(255) else { throw RemovalError.invalid("nothing is selected") }
        let gain = gain(for: crop)
        let original = resized(crop.rgb, width: box.width, height: box.height, to: size, wholePixels: wholePixels)
        let job = try RemovalJob(width: size.width, height: size.height, image: encoded(original, gain: gain),
                                 mask: grown(object, width: size.width, height: size.height, by: maskGrowth),
                                 steps: steps, guidance: guidance, seed: seed)
        return Prepared(job: job, plan: plan, crop: crop, gain: gain, original: original)
    }

    public static func finish(_ output: RemovalOutput, prepared: Prepared, faces: [FaceMeasure], made: Date = Date()) throws -> RemovalPatch {
        let job = prepared.job, plan = prepared.plan, width = job.width, height = job.height
        guard output.width == width, output.height == height else { throw RemovalError.invalid("an output is its job's size") }
        let short = min(width, height)
        let changed = changedArea(object: job.mask, attention: output.attention, width: width, height: height,
                                  growth: changedGrowth(shortSide: short))
        var fill = decoded(output.image, gain: prepared.gain)
        match(&fill, to: prepared.original, hole: changed, width: width, height: height, blur: matchBlur(shortSide: short))

        let objectAlpha = feathered(job.mask, width: width, height: height, by: feather)
        var effectsAlpha = feathered(changed, width: width, height: height, by: feather)
        for i in effectsAlpha.indices where effectsAlpha[i] < objectAlpha[i] { effectsAlpha[i] = objectAlpha[i] }

        let notes = RemovalPatch.Notes(engine: output.engine, weights: output.weights, steps: job.steps, guidance: job.guidance,
                                       seed: job.seed, decoder: prepared.crop.decoder, frameWidth: plan.frameWidth,
                                       frameHeight: plan.frameHeight,
                                       face: redrawnFace(faces, changed: changed, object: job.mask, width: width, height: height, plan: plan),
                                       made: made, growth: maskGrowth)
        return try RemovalPatch(box: plan.box, width: width, height: height, rgb: halves(fill),
                                objectAlpha: objectAlpha, effectsAlpha: effectsAlpha, notes: notes)
    }

    static func halves(_ fill: [Float]) -> [Float16] {
        let limit = Float(Float16.greatestFiniteMagnitude)
        return made(fill.count) { out in
            fill.withUnsafeBufferPointer { fill in
                nonisolated(unsafe) let fill = fill, out = out
                inBands(fill.count) { for i in $0 { out[i] = Float16(min(max(fill[i], -limit), limit)) } }
            }
        }
    }
}
