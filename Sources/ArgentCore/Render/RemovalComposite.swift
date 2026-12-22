import Foundation
import Metal

final class RemovalComposite: @unchecked Sendable {
    static let defaultMaximumBytes = 128 << 20

    typealias Shown = (patch: RemovalPatch, includesEffects: Bool)

    struct Level {
        let width: Int, height: Int
        let rgb: [Float16]
        let object: [UInt8]
        let effects: [UInt8]

        init(_ patch: RemovalPatch) {
            width = patch.width; height = patch.height
            rgb = patch.rgb; object = patch.objectAlpha; effects = patch.effectsAlpha
        }

        private init(width: Int, height: Int, rgb: [Float16], object: [UInt8], effects: [UInt8]) {
            self.width = width; self.height = height; self.rgb = rgb; self.object = object; self.effects = effects
        }

        var halved: Level {
            let (wide, high) = (max(1, width / 2), max(1, height / 2))
            func spans(_ from: Int, _ to: Int) -> [(first: Int, shares: [Double])] {
                (0..<to).map { i in
                    let start = i * from, end = (i + 1) * from
                    let first = start / to, last = (end - 1) / to
                    return (first, (first...last).map { Double(min(($0 + 1) * to, end) - max($0 * to, start)) })
                }
            }
            let xs = spans(width, wide), ys = spans(height, high)
            let whole = Double(width) * Double(height)
            var light = [Float16](repeating: 0, count: wide * high * 3)
            var alone = [UInt8](repeating: 0, count: wide * high), both = alone
            rgb.withUnsafeBufferPointer { rgb in object.withUnsafeBufferPointer { object in effects.withUnsafeBufferPointer { effects in
                for j in 0..<high {
                    for i in 0..<wide {
                        var red = 0.0, green = 0.0, blue = 0.0, a = 0.0, b = 0.0
                        for (dy, sy) in ys[j].shares.enumerated() {
                            let row = (ys[j].first + dy) * width + xs[i].first
                            for (dx, sx) in xs[i].shares.enumerated() {
                                let at = row + dx, share = sy * sx
                                red += Double(rgb[at * 3]) * share
                                green += Double(rgb[at * 3 + 1]) * share
                                blue += Double(rgb[at * 3 + 2]) * share
                                a += Double(object[at]) * share
                                b += Double(effects[at]) * share
                            }
                        }
                        let to = j * wide + i
                        light[to * 3] = Float16(red / whole)
                        light[to * 3 + 1] = Float16(green / whole)
                        light[to * 3 + 2] = Float16(blue / whole)
                        alone[to] = UInt8(min(255, (a / whole).rounded()))
                        both[to] = UInt8(min(255, (b / whole).rounded()))
                    }
                }
            } } }
            return Level(width: wide, height: high, rgb: light, object: alone, effects: both)
        }
    }

    static func levelCount(width: Int, height: Int) -> Int { Int.bitWidth - max(width, height, 1).leadingZeroBitCount }

    struct Axis: Equatable {
        let full: Int, frame: Int, start: Int, length: Int, level: Int

        private static func floorDivide(_ a: Int, _ b: Int) -> Int { a / b - (a % b < 0 ? 1 : 0) }
        private static func ceilDivide(_ a: Int, _ b: Int) -> Int { -floorDivide(-a, b) }

        var texels: Range<Int> {
            func first(atOrPast edge: Int) -> Int { Self.ceilDivide(Self.ceilDivide(2 * frame * edge, full) - 1, 2) }
            let lower = min(max(first(atOrPast: start), 0), frame)
            return lower..<max(lower, min(first(atOrPast: start + length), frame))
        }

        func tap(_ q: Int) -> (base: Int, t: Double) {
            let numerator = ((2 * q + 1) * full - 2 * frame * start) * level - frame * length, denominator = 2 * frame * length
            let base = Self.floorDivide(numerator, denominator)
            return (base, Double(numerator - base * denominator) / Double(denominator))
        }
    }

    struct Placement: Equatable {
        let columns: Range<Int>, rows: Range<Int>
        let level: Int
        let x: Axis, y: Axis
    }

    static func placement(box: RemovalPatch.Box, width: Int, height: Int, frame: (width: Int, height: Int),
                          full: (width: Int, height: Int)) -> Placement? {
        let density = max(Double(width * full.width) / Double(frame.width * box.width), Double(height * full.height) / Double(frame.height * box.height))
        let level = density > 1 ? min(levelCount(width: width, height: height) - 1, Int(log2(density).rounded())) : 0
        let x = Axis(full: full.width, frame: frame.width, start: box.x, length: box.width, level: max(1, width >> level))
        let y = Axis(full: full.height, frame: frame.height, start: full.height - box.y - box.height, length: box.height, level: max(1, height >> level))
        let columns = x.texels, rows = y.texels
        guard !columns.isEmpty, !rows.isEmpty else { return nil }
        return Placement(columns: columns, rows: rows, level: level, x: x, y: y)
    }

    static func fullSize(of frame: LinearFrame) -> (width: Int, height: Int) {
        guard frame.scale > 0, frame.scale < 1 else { return (frame.width, frame.height) }
        if let picture = frame.picture { return (picture.width, picture.height) }
        func side(_ pixels: Int) -> Int { max(pixels, Int((Double(pixels) / Double(frame.scale)).rounded())) }
        return (side(frame.width), side(frame.height))
    }

    private struct Raster {
        let light: MTLTexture
        let alphas: MTLTexture
        let levels: Range<Int>
        let bytes: Int
    }

    private struct Parameters {
        var limit: Float
        var originX: UInt32, originY: UInt32, columns: UInt32, firstRow: UInt32, level: UInt32, channel: UInt32
    }

    private struct Tap {
        var base: Int32, t: Float
        init(_ tap: (base: Int, t: Double)) {
            base = Int32(tap.base)
            t = Float(tap.t)
        }
    }

    private let gpu: GPU
    private let pipeline: MTLComputePipelineState
    private let lock = NSLock()
    private var kept: [(id: PatchID, raster: Raster)] = []
    private var limit = RemovalComposite.defaultMaximumBytes
    private var counts = (uploads: 0, composites: 0)

    init(gpu: GPU) throws {
        let library = try gpu.device.makeLibrary(source: ShaderSource.removalComposite, options: nil)
        guard let function = library.makeFunction(name: "removal_composite") else { throw GPUError.shaderFunctionMissing("removal_composite") }
        pipeline = try gpu.device.makeComputePipelineState(function: function)
        self.gpu = gpu
    }

    var statistics: (uploads: Int, composites: Int) { lock.withLock { counts } }

    var residentBytes: Int { lock.withLock { kept.reduce(0) { $0 + $1.raster.bytes } } }

    var maximumBytes: Int {
        get { lock.withLock { limit } }
        set { lock.withLock { limit = max(0, newValue); trim() } }
    }

    func removeAll() { lock.withLock { kept.removeAll() } }

    private func trim() {
        var bytes = kept.reduce(0) { $0 + $1.raster.bytes }
        while bytes > limit, !kept.isEmpty { bytes -= kept.removeFirst().raster.bytes }
    }

    func composited(_ shown: [Shown], onto frame: LinearFrame, inPlace: Bool, bandRows: Int) throws -> PooledTexture {
        let target = inPlace ? frame.image : try gpu.texturePool.acquire(width: frame.width, height: frame.height)
        if !inPlace {
            try run { commandBuffer in
                guard let blit = commandBuffer.makeBlitCommandEncoder() else { throw GPUError.noEncoder }
                blit.copy(from: frame.texture, to: target.texture)
                blit.endEncoding()
            }
        }
        try lay(shown, into: target.texture, columns: 0..<frame.width, rows: 0..<frame.height, frame: (frame.width, frame.height),
                full: Self.fullSize(of: frame), keeping: !inPlace, bandRows: bandRows)
        return target
    }

    /// `texture` holds the frame's full-size pixels from `origin` on, its rows from the bottom as Core Image lays them: the whole
    /// decode's texture and the box's place in it, or the box's own texture and its corner.
    func pixels(of texture: MTLTexture, from origin: (x: Int, y: Int), frame: (width: Int, height: Int), over box: RemovalPatch.Box,
                compositing shown: [Shown], bandRows: Int) throws -> [Float16] {
        let (width, height) = (box.width, box.height), bottom = frame.height - box.y - height
        let crop = try gpu.makeTexture(width: width, height: height)
        try run { commandBuffer in
            guard let blit = commandBuffer.makeBlitCommandEncoder() else { throw GPUError.noEncoder }
            blit.copy(from: texture, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x: origin.x, y: origin.y, z: 0),
                      sourceSize: MTLSize(width: width, height: height, depth: 1), to: crop, destinationSlice: 0, destinationLevel: 0,
                      destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0))
            blit.endEncoding()
        }
        try lay(shown, into: crop, columns: box.x..<(box.x + width), rows: bottom..<(bottom + height), frame: frame, full: frame,
                keeping: true, bandRows: bandRows)
        var rgb = [Float16](repeating: 0, count: width * height * 3)
        let band = max(1, min(height, 256))
        var halves = [Float16](repeating: 0, count: width * band * 4)
        for first in stride(from: 0, to: height, by: band) {
            let count = min(band, height - first)
            halves.withUnsafeMutableBytes {
                crop.getBytes($0.baseAddress!, bytesPerRow: width * 8, from: MTLRegionMake2D(0, first, width, count), mipmapLevel: 0)
            }
            halves.withUnsafeBufferPointer { halves in
                rgb.withUnsafeMutableBufferPointer { rgb in
                    for row in 0..<count {
                        let to = (height - 1 - first - row) * width * 3, from = row * width * 4
                        for x in 0..<width {
                            rgb[to + x * 3] = halves[from + x * 4]
                            rgb[to + x * 3 + 1] = halves[from + x * 4 + 1]
                            rgb[to + x * 3 + 2] = halves[from + x * 4 + 2]
                        }
                    }
                }
            }
        }
        return rgb
    }

    private func lay(_ shown: [Shown], into target: MTLTexture, columns: Range<Int>, rows: Range<Int>, frame: (width: Int, height: Int),
                     full: (width: Int, height: Int), keeping: Bool, bandRows: Int) throws {
        for (patch, includesEffects) in shown {
            guard let placement = Self.placement(box: patch.box, width: patch.width, height: patch.height, frame: frame, full: full) else { continue }
            let across = placement.columns.clamped(to: columns), down = placement.rows.clamped(to: rows)
            guard !across.isEmpty, !down.isEmpty else { continue }
            let raster = try raster(of: patch, level: placement.level, keeping: keeping)
            let taps = across.map { Tap(placement.x.tap($0)) } + down.map { Tap(placement.y.tap($0)) }
            guard let places = taps.withUnsafeBytes({
                gpu.device.makeBuffer(bytes: $0.baseAddress!, length: $0.count, options: .storageModeShared)
            }) else { throw GPUError.textureAllocation }
            var parameters = Parameters(limit: (LensStage.limiterRatio - 1) / (LensStage.limiterRatio + 1),
                                        originX: UInt32(across.lowerBound - columns.lowerBound), originY: UInt32(down.lowerBound - rows.lowerBound),
                                        columns: UInt32(across.count), firstRow: 0,
                                        level: UInt32(placement.level - raster.levels.lowerBound), channel: includesEffects ? 1 : 0)
            try run { commandBuffer in
                guard let encoder = commandBuffer.makeComputeCommandEncoder() else { throw GPUError.noEncoder }
                encoder.setComputePipelineState(pipeline)
                encoder.setTexture(target, index: 0)
                encoder.setTexture(raster.light, index: 1)
                encoder.setTexture(raster.alphas, index: 2)
                encoder.setBuffer(places, offset: 0, index: 1)
                for first in stride(from: 0, to: down.count, by: bandRows) {
                    parameters.firstRow = UInt32(first)
                    encoder.setBytes(&parameters, length: MemoryLayout<Parameters>.stride, index: 0)
                    encoder.dispatchPixels(pipeline, width: across.count, height: min(bandRows, down.count - first))
                }
                encoder.endEncoding()
            }
            lock.withLock { counts.composites += 1 }
        }
    }

    private func run(_ encode: (MTLCommandBuffer) throws -> Void) throws {
        guard let commandBuffer = gpu.queue.makeCommandBuffer() else { throw GPUError.noCommandQueue }
        try encode(commandBuffer)
        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()
        if let error = commandBuffer.error { throw error }
    }

    private func raster(of patch: RemovalPatch, level: Int, keeping: Bool) throws -> Raster {
        let id = patch.identity
        let found = lock.withLock { () -> Raster? in
            guard let index = kept.firstIndex(where: { $0.id == id }) else { return nil }
            let item = kept.remove(at: index)
            kept.append(item)
            return item.raster
        }
        if let found { return found }
        let made = try upload(patch, levels: keeping ? 0..<Self.levelCount(width: patch.width, height: patch.height) : level..<(level + 1))
        lock.withLock {
            counts.uploads += 1
            guard keeping, made.bytes <= limit else { return }
            kept.removeAll { $0.id == id }
            kept.append((id, made))
            trim()
        }
        return made
    }

    private func upload(_ patch: RemovalPatch, levels: Range<Int>) throws -> Raster {
        var level = Level(patch)
        for _ in 0..<levels.lowerBound { level = level.halved }
        func texture(_ format: MTLPixelFormat) throws -> MTLTexture {
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: level.width, height: level.height, mipmapped: false)
            descriptor.mipmapLevelCount = levels.count
            descriptor.usage = .shaderRead
            descriptor.storageMode = .shared
            guard let texture = gpu.device.makeTexture(descriptor: descriptor) else { throw GPUError.textureAllocation }
            return texture
        }
        let light = try texture(.rgba16Float), alphas = try texture(.rg8Unorm)
        var bytes = 0
        for index in 0..<levels.count {
            if index > 0 { level = level.halved }
            Self.fill(light, alphas, level: index, from: level)
            bytes += level.width * level.height * 10
        }
        return Raster(light: light, alphas: alphas, levels: levels, bytes: bytes)
    }

    private static func fill(_ light: MTLTexture, _ alphas: MTLTexture, level index: Int, from level: Level) {
        let width = level.width, height = level.height, band = max(1, min(height, 64))
        var halves = [Float16](repeating: 1, count: width * band * 4), codes = [UInt8](repeating: 0, count: width * band * 2)
        for first in stride(from: 0, to: height, by: band) {
            let count = min(band, height - first)
            level.rgb.withUnsafeBufferPointer { rgb in level.object.withUnsafeBufferPointer { object in level.effects.withUnsafeBufferPointer { effects in
                halves.withUnsafeMutableBufferPointer { halves in codes.withUnsafeMutableBufferPointer { codes in
                    for row in 0..<count {
                        let from = (height - 1 - first - row) * width, to = row * width
                        for x in 0..<width {
                            halves[(to + x) * 4] = rgb[(from + x) * 3]
                            halves[(to + x) * 4 + 1] = rgb[(from + x) * 3 + 1]
                            halves[(to + x) * 4 + 2] = rgb[(from + x) * 3 + 2]
                            codes[(to + x) * 2] = object[from + x]
                            codes[(to + x) * 2 + 1] = effects[from + x]
                        }
                    }
                } }
            } } }
            let region = MTLRegionMake2D(0, first, width, count)
            halves.withUnsafeBytes { light.replace(region: region, mipmapLevel: index, withBytes: $0.baseAddress!, bytesPerRow: width * 8) }
            codes.withUnsafeBytes { alphas.replace(region: region, mipmapLevel: index, withBytes: $0.baseAddress!, bytesPerRow: width * 2) }
        }
    }
}
