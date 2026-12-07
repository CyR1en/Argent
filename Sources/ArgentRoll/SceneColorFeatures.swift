import Accelerate
import ArgentCore
import Foundation
import simd
import Vision

/// Texture matching works on log luminance so that a change in exposure adds a constant.
/// The original linear pixels are kept separately for the illumination check.
struct SceneColorRaster: Sendable {
    let width: Int
    let height: Int
    let pixels: [Float16]
    let light: [Float]
    let person: PersonMask?

    init(width: Int, height: Int, pixels: [Float16], person: PersonMask? = nil, detectPerson: Bool = false) {
        self.width = width
        self.height = height
        self.pixels = pixels
        light = stride(from: 0, to: pixels.count, by: 4).map { index in
            let rgb = SIMD3(Float(pixels[index]), Float(pixels[index + 1]), Float(pixels[index + 2]))
            return log2(max(0.002, simd_dot(rgb, Rec2020.luma)))
        }
        self.person = detectPerson ? PersonMask.detect(light, width: width, height: height) : person
    }

    struct PersonMask: Sendable {
        let width: Int
        let height: Int
        let values: [UInt8]

        func value(at point: SIMD2<Float>, width sourceWidth: Int, height sourceHeight: Int) -> UInt8 {
            let x = min(width - 1, max(0, Int(point.x * Float(width) / Float(sourceWidth))))
            let y = min(height - 1, max(0, Int(point.y * Float(height) / Float(sourceHeight))))
            return values[y * width + x]
        }

        func clears(_ point: SIMD2<Float>, radius: Float, width sourceWidth: Int, height sourceHeight: Int) -> Bool {
            let scale = SIMD2(Float(width) / Float(sourceWidth), Float(height) / Float(sourceHeight))
            let near = simd_max(.zero, (point - SIMD2(repeating: radius)) * scale)
            let far = simd_min(SIMD2(Float(width - 1), Float(height - 1)), (point + SIMD2(repeating: radius)) * scale)
            for y in Int(near.y)...Int(far.y) {
                for x in Int(near.x)...Int(far.x) where values[y * width + x] > 70 { return false }
            }
            return true
        }

        static func detect(_ light: [Float], width: Int, height: Int) -> Self? {
            let bytes = light.map { UInt8(min(255, max(0, ($0 + 7) * 36))) }
            // Core Image's decoded texture starts at the bottom. Vision expects an upright CGImage.
            let upright = (0..<height).reversed().flatMap { y in bytes[(y * width)..<((y + 1) * width)] }
            guard let provider = CGDataProvider(data: Data(upright) as CFData),
                  let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 8,
                    bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: [],
                    provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent) else { return nil }
            let request = VNGeneratePersonSegmentationRequest()
            request.revision = VNGeneratePersonSegmentationRequestRevision1
            request.qualityLevel = .balanced
            request.preferBackgroundProcessing = true
            request.outputPixelFormat = kCVPixelFormatType_OneComponent8
            do { try VNImageRequestHandler(cgImage: image).perform([request]) }
            catch { return nil }
            guard let buffer = request.results?.first?.pixelBuffer else { return nil }
            CVPixelBufferLockBaseAddress(buffer, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
            guard let address = CVPixelBufferGetBaseAddress(buffer)?.assumingMemoryBound(to: UInt8.self) else { return nil }
            let w = CVPixelBufferGetWidth(buffer), h = CVPixelBufferGetHeight(buffer), stride = CVPixelBufferGetBytesPerRow(buffer)
            let values = (0..<h).reversed().flatMap { y in UnsafeBufferPointer(start: address + y * stride, count: w) }
            return Self(width: w, height: h, values: values)
        }
    }

    func luminance(at point: SIMD2<Float>) -> Float {
        let x = Int(point.x), y = Int(point.y), i = y * width + x
        let u = point.x - Float(x), v = point.y - Float(y)
        return (light[i] * (1 - u) + light[i + 1] * u) * (1 - v)
             + (light[i + width] * (1 - u) + light[i + width + 1] * u) * v
    }

    func rgb(at point: SIMD2<Float>) -> SIMD3<Float> {
        let x = Int(point.x), y = Int(point.y), i = (y * width + x) * 4
        let u = point.x - Float(x), v = point.y - Float(y)
        let a = SIMD3(Float(pixels[i]), Float(pixels[i + 1]), Float(pixels[i + 2]))
        let b = SIMD3(Float(pixels[i + 4]), Float(pixels[i + 5]), Float(pixels[i + 6]))
        let j = i + width * 4
        let c = SIMD3(Float(pixels[j]), Float(pixels[j + 1]), Float(pixels[j + 2]))
        let d = SIMD3(Float(pixels[j + 4]), Float(pixels[j + 5]), Float(pixels[j + 6]))
        return (a * (1 - u) + b * u) * (1 - v) + (c * (1 - u) + d * u) * v
    }

    func contains(_ point: SIMD2<Float>, margin: Float) -> Bool {
        point.min() >= margin
            && point.x < Float(width - 1) - margin && point.y < Float(height - 1) - margin
    }
}

/// Multi-scale Harris corners described by oriented, Hellinger-normalized gradient histograms.
/// Neither a color descriptor nor the person mask participates in the geometric fit.
struct SceneColorFeatures: Sendable {
    struct Point: Sendable {
        let position: SIMD2<Float>
    }

    struct Match {
        let a: Point
        let b: Point
    }

    private static let bins = 128
    private var points: [Point] = []
    private var oriented: [Float] = []
    private var upright: [Float] = []

    init(_ raster: SceneColorRaster, stopped: () -> Bool) {
        self.init(level: Level(width: raster.width, height: raster.height, light: raster.light),
                  minimumSide: 60, limits: [540, 540, 380, 380, 380], stopped: stopped)
    }

    init?(descriptor: SequenceDescriptor, stopped: () -> Bool) {
        let w = descriptor.width, h = descriptor.height
        guard min(w, h) >= 24, descriptor.rgb.count == 3 * w * h else { return nil }
        var light = stride(from: 0, to: descriptor.rgb.count, by: 3).map { i in
            let rgb = SIMD3(descriptor.rgb[i], descriptor.rgb[i + 1], descriptor.rgb[i + 2])
            let y = simd_dot(rgb, Rec2020.luma)
            return log2(y.isFinite ? max(0.002, y) : 0.002)
        }
        // The descriptor already holds area averages. Upsampling lets the same
        // oriented feature window operate at the descriptor's sampling pitch.
        let width = w * 3, height = h * 3
        var enlarged = [Float](repeating: 0, count: width * height)
        light.withUnsafeMutableBufferPointer { source in
            enlarged.withUnsafeMutableBufferPointer { target in
                var src = vImage_Buffer(data: source.baseAddress, height: UInt(h), width: UInt(w), rowBytes: w * 4)
                var dst = vImage_Buffer(data: target.baseAddress, height: UInt(height), width: UInt(width), rowBytes: width * 4)
                vImageScale_PlanarF(&src, &dst, nil, vImage_Flags(kvImageNoFlags))
            }
        }
        self.init(level: Level(width: width, height: height, light: enlarged),
                  minimumSide: 45, limits: [76, 64, 52, 44], stopped: stopped)
    }

    /// Sequence rescue shares the feature extractor with Scene Color. At 240 px the
    /// four octave-spaced levels cover 1…4×; their budgets sum to 256 points.
    init(sequence raster: SequenceRaster) {
        self.init(level: Level(width: raster.width, height: raster.height, light: raster.light),
                  minimumSide: 38, limits: [128, 64, 40, 24], shrink: 0.63, gridLimit: 4, stopped: { false })
    }

    var descriptorBytes: Int { (oriented.capacity + upright.capacity) * MemoryLayout<Float>.stride }

    private init(level base: Level, minimumSide: Int, limits: [Int], shrink: Float = 0.8, gridLimit: Int = 15, stopped: () -> Bool) {
        // A progressive pyramid keeps features attached to comparable image structure at a new zoom.
        var level = base
        for (index, limit) in limits.enumerated() {
            if stopped() { return }
            if index > 0 { level = level.smaller(by: shrink) }
            guard min(level.width, level.height) >= minimumSide else { break }
            let pixelScale = SIMD2(Float(base.width) / Float(level.width), Float(base.height) / Float(level.height))
            let gradients = level.gradients()
            for corner in level.corners(gradients, limit: limit, gridLimit: gridLimit) {
                if stopped() { return }
                guard let angle = level.orientation(corner, gradients: gradients) else { continue }
                let rotated = level.descriptor(corner, gradients: gradients, angle: angle)
                let fixed = level.descriptor(corner, gradients: gradients, angle: 0)
                guard !rotated.isEmpty, !fixed.isEmpty else { continue }
                points.append(Point(position: (SIMD2(Float(corner % level.width), Float(corner / level.width))
                    + SIMD2(repeating: 0.5)) * pixelScale - SIMD2(repeating: 0.5)))
                oriented += rotated
                upright += fixed
            }
        }
    }

    func matches(_ other: Self, ratio: Float = 0.78) -> [Match] {
        guard points.count >= 2, other.points.count >= 2 else { return [] }
        let matchesByAppearance = (mutualMatches(other, descriptors: oriented, against: other.oriented, ratio: ratio)
            + mutualMatches(other, descriptors: upright, against: other.upright, ratio: ratio)).sorted {
                $0.distance == $1.distance ? ($0.a, $0.b) < ($1.a, $1.b) : $0.distance < $1.distance
            }
        var matches: [Match] = []
        for match in matchesByAppearance {
            let a = points[match.a], b = other.points[match.b]
            if matches.contains(where: { simd_distance_squared($0.a.position, a.position) < 16
                                       || simd_distance_squared($0.b.position, b.position) < 16 }) { continue }
            matches.append(Match(a: a, b: b))
            if matches.count == 360 { break }
        }
        return matches
    }

    private func mutualMatches(_ other: Self, descriptors: [Float], against targets: [Float], ratio: Float)
        -> [(a: Int, b: Int, distance: Float)] {
        let m = points.count, n = other.points.count, k = Self.bins
        var scores = [Float](repeating: 0, count: m * n)
        var transposed = [Float](repeating: 0, count: n * k)
        vDSP_mtrans(targets, 1, &transposed, 1, vDSP_Length(k), vDSP_Length(n))
        vDSP_mmul(descriptors, 1, transposed, 1, &scores, 1, vDSP_Length(m), vDSP_Length(n), vDSP_Length(k))
        var forward = [Nearest](repeating: Nearest(), count: m)
        var backward = [Nearest](repeating: Nearest(), count: n)
        for i in 0..<m {
            for j in 0..<n {
                let distance = max(0, 1 - scores[i * n + j])
                forward[i].offer(j, distance, points: other.points)
                backward[j].offer(i, distance, points: points)
            }
        }
        return forward.indices.compactMap { i in
            let best = forward[i]
            guard best.distinct(ratio), backward[best.index].distinct(ratio), backward[best.index].index == i else { return nil }
            return (i, best.index, best.distance)
        }
    }

    private struct Nearest {
        var index = 0
        var distance = Float.infinity
        var second = Float.infinity

        func distinct(_ ratio: Float) -> Bool { distance < ratio * ratio * second && second < .infinity }

        mutating func offer(_ next: Int, _ value: Float, points: [Point]) {
            // Other scales of the same physical corner are not independent alternatives.
            let separate = simd_distance_squared(points[index].position, points[next].position) > 25
            if value < distance {
                if separate { second = distance }
                distance = value
                index = next
            } else if separate, value < second {
                second = value
            }
        }
    }

    private struct Level {
        let width: Int
        let height: Int
        let light: [Float]

        func smaller(by factor: Float) -> Self {
            let w = Int(Float(width) * factor), h = Int(Float(height) * factor)
            var input = light
            var blurred = [Float](repeating: 0, count: light.count)
            var output = [Float](repeating: 0, count: w * h)
            input.withUnsafeMutableBufferPointer { source in
                blurred.withUnsafeMutableBufferPointer { intermediate in
                    output.withUnsafeMutableBufferPointer { target in
                        var src = vImage_Buffer(data: source.baseAddress, height: UInt(height), width: UInt(width), rowBytes: width * 4)
                        var smooth = vImage_Buffer(data: intermediate.baseAddress, height: UInt(height), width: UInt(width), rowBytes: width * 4)
                        var dst = vImage_Buffer(data: target.baseAddress, height: UInt(h), width: UInt(w), rowBytes: w * 4)
                        let kernel: [Float] = [
                            1, 2, 1,
                            2, 4, 2,
                            1, 2, 1,
                        ].map { $0 / 16 }
                        vImageConvolve_PlanarF(&src, &smooth, nil, 0, 0, kernel, 3, 3, 0, vImage_Flags(kvImageEdgeExtend))
                        vImageScale_PlanarF(&smooth, &dst, nil, vImage_Flags(kvImageNoFlags))
                    }
                }
            }
            return Self(width: w, height: h, light: output)
        }

        func gradients() -> [SIMD2<Float>] {
            var values = [SIMD2<Float>](repeating: .zero, count: light.count)
            for y in 1..<(height - 1) {
                for x in 1..<(width - 1) {
                    let i = y * width + x
                    values[i] = SIMD2(light[i + 1] - light[i - 1], light[i + width] - light[i - width])
                }
            }
            return values
        }

        func corners(_ gradients: [SIMD2<Float>], limit: Int, gridLimit: Int) -> [Int] {
            var rows = [SIMD3<Float>](repeating: .zero, count: light.count)
            for y in 1..<(height - 1) {
                for x in 2..<(width - 2) {
                    let i = y * width + x
                    let l = tensor(gradients[i - 1]), m = tensor(gradients[i]), r = tensor(gradients[i + 1])
                    rows[i] = l + 2 * m + r
                }
            }
            var responses = [Float](repeating: 0, count: light.count)
            for y in 17..<(height - 17) {
                for x in 17..<(width - 17) {
                    let i = y * width + x
                    let cov = (rows[i - width] + 2 * rows[i] + rows[i + width]) / 16
                    let trace = cov.x + cov.y
                    responses[i] = cov.x * cov.y - cov.z * cov.z - 0.05 * trace * trace
                }
            }
            var candidates: [Int] = []
            for y in 18..<(height - 18) {
                for x in 18..<(width - 18) {
                    let i = y * width + x, response = responses[i]
                    if response > 0.00002,
                       response > responses[i - 1], response > responses[i + 1],
                       response > responses[i - width], response > responses[i + width],
                       response > responses[i - width - 1], response > responses[i - width + 1],
                       response > responses[i + width - 1], response > responses[i + width + 1] {
                        candidates.append(i)
                    }
                }
            }
            candidates.sort { responses[$0] > responses[$1] }
            var occupied = [Bool](repeating: false, count: light.count)
            var grid = [Int](repeating: 0, count: 48)
            var chosen: [Int] = []
            for i in candidates where !occupied[i] {
                let x = i % width, y = i / width
                let cell = (y * 6 / height) * 8 + x * 8 / width
                guard grid[cell] < gridLimit else { continue }
                grid[cell] += 1
                for row in (y - 5)...(y + 5) {
                    for column in (x - 5)...(x + 5) { occupied[row * width + column] = true }
                }
                chosen.append(i)
                if chosen.count == limit { break }
            }
            return chosen
        }

        private func tensor(_ g: SIMD2<Float>) -> SIMD3<Float> { SIMD3(g.x * g.x, g.y * g.y, g.x * g.y) }

        func orientation(_ index: Int, gradients: [SIMD2<Float>]) -> Float? {
            let binSize = 2 * Float.pi / 36
            var directions = [Float](repeating: 0, count: 36)
            for y in -8...8 {
                for x in -8...8 {
                    let g = gradients[index + y * width + x]
                    let bin = Int((atan2(g.y, g.x) + 2 * Float.pi) / binSize) % 36
                    directions[bin] += simd_length(g) * exp(-Float(x * x + y * y) / 32)
                }
            }
            let smooth = directions.indices.map { i in
                directions[(i + 35) % 36] + 2 * directions[i] + directions[(i + 1) % 36]
            }
            guard let peak = smooth.indices.max(by: { smooth[$0] < smooth[$1] }), smooth[peak] > 0 else { return nil }
            let left = smooth[(peak + 35) % 36], middle = smooth[peak], right = smooth[(peak + 1) % 36]
            let curvature = left - 2 * middle + right
            let fraction = curvature == 0 ? 0 : 0.5 * (left - right) / curvature
            return (Float(peak) + 0.5 + fraction) * binSize
        }

        func descriptor(_ index: Int, gradients: [SIMD2<Float>], angle: Float) -> [Float] {
            let centerX = index % width, centerY = index / width
            let a = cos(angle), b = sin(angle)
            var result = [Float](repeating: 0, count: SceneColorFeatures.bins)
            for y in -10...10 {
                for x in -10...10 {
                    let u = Float(x), v = Float(y)
                    let rx = Float(centerX) + a * u - b * v, ry = Float(centerY) + b * u + a * v
                    let xx = Int(rx.rounded()), yy = Int(ry.rounded())
                    let g = gradients[yy * width + xx]
                    var orientation = (atan2(g.y, g.x) - angle) * (4 / Float.pi)
                    orientation.formTruncatingRemainder(dividingBy: 8)
                    if orientation < 0 { orientation += 8 }
                    let orientationBin = Int(orientation) % 8
                    let t = orientation - floor(orientation)
                    let weight = simd_length(g) * exp(-Float(x * x + y * y) / 128)
                    let cellX = u / 4.5 + 1.5, cellY = v / 4.5 + 1.5
                    let x0 = Int(floor(cellX)), y0 = Int(floor(cellY))
                    for cy in y0...(y0 + 1) where (0..<4).contains(cy) {
                        for cx in x0...(x0 + 1) where (0..<4).contains(cx) {
                            let base = (cy * 4 + cx) * 8
                            let vote = weight * (1 - abs(Float(cx) - cellX)) * (1 - abs(Float(cy) - cellY))
                            result[base + orientationBin] += vote * (1 - t)
                            result[base + (orientationBin + 1) % 8] += vote * t
                        }
                    }
                }
            }
            let total = result.reduce(0, +)
            return total > 0 ? result.map { sqrt($0 / total) } : []
        }
    }
}

/// Geometry only. All illumination and color evidence comes from fixed-neutral linear RAW cells.
struct SequenceRaster {
    let width: Int
    let height: Int
    let light: [Float]
    var size: SIMD2<Double> { SIMD2(Double(width), Double(height)) }

    init?(width: Int, height: Int, light: [Float]) {
        guard min(width, height) >= 38, max(width, height) <= 240,
              light.count == width * height, light.allSatisfy(\.isFinite) else { return nil }
        self.width = width
        self.height = height
        self.light = light
    }

    static func preview(_ frame: Frame) -> Self? {
        guard let range = frame.info.preview, range.length <= 8 * 1024 * 1024,
              let image = try? EmbeddedJPEG.image(at: range, in: frame.baseURL, maxPixelSize: 240, orientation: frame.info.orientation)
        else { return nil }
        let w = image.width, h = image.height
        var gray = [UInt8](repeating: 0, count: w * h)
        let drawn = gray.withUnsafeMutableBytes { bytes -> Bool in
            guard let context = CGContext(data: bytes.baseAddress, width: w, height: h, bitsPerComponent: 8,
                                          bytesPerRow: w, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0) else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard drawn else { return nil }
        // Quartz bitmap rows start at the visual top; RAW descriptor rows start at the bottom.
        let lut = (0...255).map { log2(max(Float($0) / 255, 1.0 / 255)) }
        return Self(width: w, height: h, light: (0..<h).reversed().flatMap { y in gray[(y*w)..<((y+1)*w)].map { lut[Int($0)] } })
    }

    /// Sample the wide view at the tighter one's angular scale before extracting
    /// descriptors. Pixel centers are integral in both feature and registration coordinates.
    func projected(width w: Int, height h: Int, map: (SIMD2<Double>) -> SIMD2<Double>) -> Self? {
        var values = [Float](repeating: 0, count: w * h)
        for y in 0..<h {
            for x in 0..<w {
                let p = map(SIMD2(Double(x), Double(y)))
                guard p.x.isFinite, p.y.isFinite else { return nil }
                let px = min(max(p.x, 0), Double(width - 1)), py = min(max(p.y, 0), Double(height - 1))
                let i = min(Int(px), width - 2), j = min(Int(py), height - 2)
                let u = Float(px - Double(i)), v = Float(py - Double(j)), k = j * width + i
                values[y * w + x] = (1-u)*(1-v)*light[k] + u*(1-v)*light[k+1]
                    + (1-u)*v*light[k+width] + u*v*light[k+width+1]
            }
        }
        return Self(width: w, height: h, light: values)
    }
}
