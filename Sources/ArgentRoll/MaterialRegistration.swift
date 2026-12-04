import ArgentCore
import Foundation
import simd
import Vision



struct MaterialGrid: Sendable {
    let width: Int
    let height: Int
    var count: Int { width * height }
    var size: SIMD2<Float> { SIMD2(Float(width), Float(height)) }
    func point(_ i: Int) -> SIMD2<Float> { SIMD2(Float(i % width), Float(i / width)) }
    func index(_ x: Int, _ y: Int) -> Int { y * width + x }
    func contains(_ p: SIMD2<Float>, margin: Float = 0) -> Bool {
        p.min() >= margin && p.x < Float(width - 1) - margin && p.y < Float(height - 1) - margin
    }

    func sample<T: SIMD>(_ data: [T], _ p: SIMD2<Float>) -> T where T.Scalar == Float {
        let q = simd_clamp(p, .zero, size - 1.001)
        let x = Int(q.x), y = Int(q.y), i = index(x, y)
        let u = q.x - Float(x), v = q.y - Float(y)
        let a = data[i] + u * (data[i + 1] - data[i])
        let b = data[i + width] + u * (data[i + width + 1] - data[i + width])
        return a + v * (b - a)
    }

    func blur<T: SIMD>(_ data: [T], radius: Int) -> [T] where T.Scalar == Float {
        let stride = 2 * radius + 1, divisor = Float(stride)
        var horizontal = data, result = data
        for y in 0..<height {
            let row = y * width
            var sum = data[row] * Float(radius)
            for i in 0...radius { sum += data[row + min(i, width - 1)] }
            for x in 0..<width {
                horizontal[row + x] = sum / divisor
                sum += data[row + min(x + radius + 1, width - 1)] - data[row + max(x - radius, 0)]
            }
        }
        for x in 0..<width {
            var sum = horizontal[x] * Float(radius)
            for i in 0...radius { sum += horizontal[x + min(i, height - 1) * width] }
            for y in 0..<height {
                result[index(x, y)] = sum / divisor
                sum += horizontal[index(x, min(y + radius + 1, height - 1))] - horizontal[index(x, max(y - radius, 0))]
            }
        }
        return result
    }

    static func smooth(_ lo: Float, _ hi: Float, _ value: Float) -> Float {
        let t = min(1, max(0, (value - lo) / (hi - lo)))
        return t * t * (3 - 2 * t)
    }
}

struct MaterialView: Sendable {
    enum Layer: Int, CaseIterable, Sendable { case background, face, clothing, otherPerson }

    struct Face: Sendable {
        let bounds: CGRect
        let contour: [SIMD2<Float>]
        let landmarks: [SIMD2<Float>]
        let yaw: Float
        let pitch: Float

        func compatible(with b: Self) -> Bool {
            abs(yaw) < 0.42 && abs(b.yaw) < 0.42 && abs(yaw - b.yaw) < 0.24 && abs(pitch - b.pitch) < 0.25
        }
    }

    let grid: MaterialGrid
    let raw: [SIMD3<Float>]
    let detail: [SIMD2<Float>]
    let layers: [SIMD4<Float>]
    let face: Face?
    private let sensorSize: SIMD2<Float>
    private let fromSensor: LensRemap?

    init(grid: MaterialGrid, raw: [SIMD3<Float>], detail: [SIMD2<Float>], layers: [SIMD4<Float>], face: Face?) {
        self.grid = grid
        self.raw = raw
        self.detail = detail
        self.layers = layers
        self.face = face
        sensorSize = grid.size
        fromSensor = nil
    }

    init?(sensor: SceneColorRaster, lens: LensGeometry, grid: MaterialGrid) {
        guard let mask = sensor.person else { return nil }
        self.grid = grid
        let extent = MaskPoint(x: Float(grid.width), y: Float(grid.height))
        let identity = ResolvedLensCorrection.identity.geometry
        let toSensor = LensRemap(from: lens, to: identity, extent: extent)
        fromSensor = LensRemap(from: identity, to: lens, extent: extent)
        sensorSize = SIMD2(Float(sensor.width), Float(sensor.height))
        let sensorScale = sensorSize / grid.size
        var data: [SIMD3<Float>] = [], matte: [Float] = [], light: [SIMD2<Float>] = []
        data.reserveCapacity(grid.count)
        matte.reserveCapacity(grid.count)
        light.reserveCapacity(grid.count)
        for index in 0..<grid.count {
            let p = grid.point(index) + 0.5
            let warped = toSensor?.point(MaskPoint(x: p.x, y: p.y))
            let q = simd_clamp((warped.map { SIMD2($0.x, $0.y) } ?? p) * sensorScale - 0.5,
                               .zero, sensorSize - 1.01)
            let rgb = sensor.rgb(at: q)
            data.append(rgb)
            matte.append(Float(mask.value(at: q, width: sensor.width, height: sensor.height)) / 255)
            light.append(SIMD2(log2(max(0.002, rgb.y)), 0))
        }
        let illumination = grid.blur(data, radius: 1)
        raw = illumination.map { rgb in
            let log = SIMD3(log2(max(0.002, rgb.x)), log2(max(0.002, rgb.y)), log2(max(0.002, rgb.z)))
            return SIMD3(log.y, log.x - log.y, log.z - log.y)
        }
        let broad = grid.blur(light, radius: 5)
        let local = grid.blur(light, radius: 2)
        detail = light.indices.map { SIMD2(light[$0].x - broad[$0].x, light[$0].x - local[$0].x) }

        let views = data.map { rgb in
            let c = simd_clamp(rgb * 1.4, .zero, SIMD3<Float>(repeating: 1))
            return SIMD4(UInt8(sqrt(c.x) * 255), UInt8(sqrt(c.y) * 255), UInt8(sqrt(c.z) * 255), UInt8(255))
        }
        let face = Self.detectFace(views, grid: grid)
        self.face = face
        let head = face.map { detected -> [SIMD2<Float>] in
            let box = detected.bounds
            return Self.hull(detected.contour + [
                SIMD2(Float(box.minX + box.width * 0.12), Float(box.minY + box.height * 0.91)),
                SIMD2(Float(box.maxX - box.width * 0.12), Float(box.minY + box.height * 0.91)),
            ])
        } ?? []
        let span = Float(face?.bounds.height ?? 0)
        let chin = face.map { Float($0.bounds.minY) } ?? 0
        var weights = (0..<grid.count).map { i -> SIMD4<Float> in
            let person = MaterialGrid.smooth(0.15, 0.92, matte[i])
            let p = grid.point(i)
            let skin = !head.isEmpty && Self.inside(p, polygon: head) ? person : 0
            let clothing = span > 0 ? MaterialGrid.smooth(chin - span * 0.20, chin + span * 0.02, p.y) : 1
            return SIMD4(1 - person, skin, (person - skin) * (1 - clothing), (person - skin) * clothing)
        }
        if face == nil { weights = weights.map { SIMD4($0.x, 0, $0.z + $0.w, 0) } }
        layers = grid.blur(weights, radius: 2)
    }

    func point(fromSensor p: SIMD2<Float>) -> SIMD2<Float> {
        let q = (p + 0.5) / sensorSize * grid.size
        let mapped = fromSensor?.point(MaskPoint(x: q.x, y: q.y))
        return (mapped.map { SIMD2($0.x, $0.y) } ?? q) - 0.5
    }

    private static func hull(_ points: [SIMD2<Float>]) -> [SIMD2<Float>] {
        let sorted = points.sorted { $0.x == $1.x ? $0.y < $1.y : $0.x < $1.x }
        func chain(_ order: [SIMD2<Float>]) -> [SIMD2<Float>] {
            var out: [SIMD2<Float>] = []
            for p in order {
                while out.count >= 2 {
                    let u = out[out.count - 1] - out[out.count - 2], v = p - out[out.count - 1]
                    if u.x * v.y - u.y * v.x > 0 { break }
                    out.removeLast()
                }
                out.append(p)
            }
            return out
        }
        return Array(chain(sorted).dropLast()) + Array(chain(sorted.reversed()).dropLast())
    }

    private static func inside(_ p: SIMD2<Float>, polygon: [SIMD2<Float>]) -> Bool {
        for i in polygon.indices {
            let v = polygon[(i + 1) % polygon.count] - polygon[i], u = p - polygon[i]
            if v.x * u.y - v.y * u.x < 0 { return false }
        }
        return true
    }

    private static func detectFace(_ rgba: [SIMD4<UInt8>], grid: MaterialGrid) -> Face? {
        let upright = (0..<grid.height).reversed().flatMap { y in rgba[(y * grid.width)..<((y + 1) * grid.width)] }
        let data = upright.withUnsafeBytes { Data($0) }
        guard let provider = CGDataProvider(data: data as CFData),
              let image = CGImage(width: grid.width, height: grid.height, bitsPerComponent: 8, bitsPerPixel: 32,
                                  bytesPerRow: grid.width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                                  provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent) else { return nil }
        let request = VNDetectFaceLandmarksRequest()
        request.revision = VNDetectFaceLandmarksRequestRevision3
        guard (try? VNImageRequestHandler(cgImage: image).perform([request])) != nil else { return nil }
        let faces = request.results?.filter { $0.confidence >= 0.65 } ?? []
        guard faces.count == 1, let face = faces.first, let landmarks = face.landmarks else { return nil }
        let b = face.boundingBox
        let w = CGFloat(grid.width), h = CGFloat(grid.height)
        func points(_ region: VNFaceLandmarkRegion2D?) -> [SIMD2<Float>] {
            (region?.normalizedPoints ?? []).map {
                SIMD2(Float((b.minX + $0.x * b.width) * w) - 0.5,
                      Float((b.minY + $0.y * b.height) * h) - 0.5)
            }
        }
        let contour = points(landmarks.faceContour)
        guard contour.count >= 8 else { return nil }
        let outline = CGRect(x: b.minX * w, y: b.minY * h, width: b.width * w, height: b.height * h)
        let fitting = [landmarks.leftEye, landmarks.rightEye, landmarks.nose, landmarks.outerLips, landmarks.faceContour]
            .flatMap { points($0) }
        return Face(bounds: outline, contour: contour, landmarks: fitting,
                    yaw: face.yaw?.floatValue ?? 0, pitch: face.pitch?.floatValue ?? 0)
    }
}

enum MaterialRegistration {
    struct Pair {
        let a: SIMD2<Float>
        let b: SIMD2<Float>
        var weight: Float = 1
    }

    struct Transform: Sendable {
        let origin: SIMD2<Float>
        let basisX: SIMD2<Float>
        let basisY: SIMD2<Float>

        func point(_ b: SIMD2<Float>) -> SIMD2<Float> { origin + b.x * basisX + b.y * basisY }
        func direction(_ b: SIMD2<Float>) -> SIMD2<Float> { b.x * basisX + b.y * basisY }
    }

    struct Link: Sendable {
        let grid: MaterialGrid
        let coords: [SIMD2<Float>]
        let coarse: [SIMD2<Float>]
        let detail: [SIMD2<Float>]
        let inliers: [Int]
        let refinedFraction: Float
    }

    static func match(_ a: MaterialView, _ b: MaterialView, features: [SceneColorFeatures.Match],
                      surfaces: [SceneColorRegistration.Surface], stopped: () -> Bool) -> Link? {
        var background: [Pair] = [], subject: [Pair] = [], face: [Pair] = []
        let compatibleFaces = a.face.flatMap { first in b.face.map { first.compatible(with: $0) } } ?? false
        for (p, q, weight) in features.map({ ($0.a.position, $0.b.position, Float(1)) })
            + surfaces.map({ ($0.a, $0.b, Float(2.6)) }) {
            let u = a.point(fromSensor: p), v = b.point(fromSensor: q)
            guard a.grid.contains(u, margin: 2), b.grid.contains(v, margin: 2) else { continue }
            let x = a.grid.sample(a.layers, u), y = b.grid.sample(b.layers, v)
            let overlap = simd_min(x, y)
            let pair = Pair(a: u, b: v, weight: weight)
            if overlap.x > 0.80 { background.append(pair) }
            if max(x.x, y.x) < 0.22 { subject.append(pair) }
            if compatibleFaces && overlap.y > 0.70 { face.append(pair) }
        }
        if compatibleFaces, let fa = a.face, let fb = b.face, fa.landmarks.count == fb.landmarks.count {
            let anchors = zip(fa.landmarks, fb.landmarks).enumerated().compactMap { index, value in
                index.isMultiple(of: 2) ? Pair(a: value.0, b: value.1, weight: 1) : nil
            }
            face += anchors
            subject += anchors
        }
        let pitch = b.grid.size.max() / 720
        guard let rear = robust(background, tolerance: 5 * pitch, minimum: 9, grid: b.grid) else { return nil }
        let person = robust(subject, tolerance: 5 * pitch, minimum: 7, grid: b.grid)
        let head = robust(face, tolerance: 3.5 * pitch, minimum: 7, grid: b.grid)
        var coords = [SIMD2<Float>](repeating: .zero, count: b.grid.count)
        var coarse = coords, detail = coords
        var refined = 0
        for (layer, model) in [(0, rear.0), (1, person?.0), (2, head?.0)] {
            if stopped() { return nil }
            guard let model else { continue }
            let projected = (0..<b.grid.count).map { model.point(b.grid.point($0)) }
            let warped = projected.map { a.grid.contains($0, margin: 3) ? a.grid.sample(a.detail, $0) : .zero }
            let forward = flow(b.detail, to: warped, grid: b.grid)
            let reverse = flow(warped, to: b.detail, grid: b.grid)
            for i in coords.indices {
                let weights = b.layers[i]
                let belongs = layer == 0 ? weights.x >= 0.5
                    : layer == 1 ? weights.x < 0.5 && weights.y < 0.5
                    : weights.y >= 0.5
                guard belongs else { continue }
                coarse[i] = projected[i]
                let p = b.grid.point(i)
                var q = projected[i], cycle: Float = 0, movement: Float = 0
                if let forward, let reverse {
                    let step = forward[i], moved = p + step
                    if b.grid.contains(moved) {
                        movement = simd_length(step)
                        cycle = simd_length(step + b.grid.sample(reverse, moved))
                        if movement <= 0.06 * b.grid.size.max(), cycle < 5 * pitch {
                            q = model.point(moved)
                            refined += 1
                        }
                    }
                }
                coords[i] = q
                let valid = a.grid.contains(q, margin: 8)
                if !valid { continue }
                let structure = textureAgreement(a, b, at: p, to: q, by: model)
                let certainty = 1 - MaterialGrid.smooth(0.8 * pitch, 3.7 * pitch, cycle)
                detail[i] = SIMD2(structure * certainty, movement)
            }
        }
        return Link(grid: b.grid, coords: coords, coarse: coarse, detail: detail,
                    inliers: [rear.1, person?.1 ?? 0, head?.1 ?? 0],
                    refinedFraction: Float(refined) / Float(b.grid.count))
    }

    private static func similarity(_ pairs: [Pair]) -> Transform? {
        let n = pairs.reduce(Float.zero) { $0 + $1.weight }
        let a = pairs.reduce(SIMD2<Float>.zero) { $0 + $1.a * $1.weight } / n
        let b = pairs.reduce(SIMD2<Float>.zero) { $0 + $1.b * $1.weight } / n
        var energy: Float = 0, dot: Float = 0, cross: Float = 0
        for pair in pairs {
            let p = pair.b - b, q = pair.a - a
            energy += pair.weight * simd_length_squared(p)
            dot += pair.weight * simd_dot(p, q)
            cross += pair.weight * (p.x * q.y - p.y * q.x)
        }
        guard energy > 16 else { return nil }
        let x = SIMD2(dot, cross) / energy, y = SIMD2(-x.y, x.x)
        guard (0.48...2.15).contains(simd_length(x)) else { return nil }
        return Transform(origin: a - b.x * x - b.y * y, basisX: x, basisY: y)
    }

    static func robust(_ pairs: [Pair], tolerance: Float, minimum: Int, grid: MaterialGrid) -> (Transform, Int)? {
        guard pairs.count >= minimum else { return nil }
        let stride = max(1, pairs.count / 95)
        let seeds = pairs.indices.filter { $0.isMultiple(of: stride) || pairs[$0].weight > 1 }.prefix(145)
        let threshold = tolerance * tolerance
        var bestScore: Float = 0, best: [Pair] = []
        for i in seeds {
            for j in seeds where j > i {
                guard simd_distance_squared(pairs[i].b, pairs[j].b) > 100,
                      let model = similarity([pairs[i], pairs[j]]) else { continue }
                let support = pairs.filter { simd_distance_squared(model.point($0.b), $0.a) <= threshold }
                if support.count < minimum { continue }
                let cells = Set(support.map { p in
                    let v = p.b / grid.size
                    return Int(v.x * 12) + 12 * Int(v.y * 8)
                }).count
                let score = support.reduce(Float(cells) * 2.5) { $0 + $1.weight }
                if score > bestScore { bestScore = score; best = support }
            }
        }
        guard best.count >= minimum, let preliminary = similarity(best) else { return nil }
        let kept = pairs.filter { simd_distance_squared(preliminary.point($0.b), $0.a) <= threshold }
        guard kept.count >= minimum, let result = similarity(kept) else { return nil }
        return (result, kept.count)
    }

    private static func gray(_ values: [SIMD2<Float>], grid: MaterialGrid) -> CGImage? {
        let bytes = (0..<grid.height).reversed().flatMap { y in
            values[(y * grid.width)..<((y + 1) * grid.width)].map { UInt8(min(255, max(0, 126 + 95 * $0.x))) }
        }
        guard let provider = CGDataProvider(data: Data(bytes) as CFData) else { return nil }
        return CGImage(width: grid.width, height: grid.height, bitsPerComponent: 8, bitsPerPixel: 8,
                       bytesPerRow: grid.width, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: [],
                       provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }

    private static func flow(_ a: [SIMD2<Float>], to b: [SIMD2<Float>], grid: MaterialGrid) -> [SIMD2<Float>]? {
        guard let from = gray(a, grid: grid), let to = gray(b, grid: grid) else { return nil }
        let request = VNGenerateOpticalFlowRequest(targetedCGImage: from, options: [:])
        request.revision = VNGenerateOpticalFlowRequestRevision1
        request.computationAccuracy = .medium
        request.outputPixelFormat = kCVPixelFormatType_TwoComponent32Float
        guard (try? VNImageRequestHandler(cgImage: to).perform([request])) != nil,
              let buffer = request.results?.first?.pixelBuffer,
              CVPixelBufferGetWidth(buffer) == grid.width, CVPixelBufferGetHeight(buffer) == grid.height else { return nil }
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return nil }
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        return (0..<grid.height).reversed().flatMap { row in
            let line = base.advanced(by: row * stride).assumingMemoryBound(to: SIMD2<Float>.self)
            return (0..<grid.width).map { x in
                let p = line[x]
                return p.x.isFinite && p.y.isFinite ? SIMD2(p.x, -p.y) : .zero
            }
        }
    }

    private static func textureAgreement(_ a: MaterialView, _ b: MaterialView, at p: SIMD2<Float>,
                                         to q: SIMD2<Float>, by transform: Transform) -> Float {
        guard b.grid.contains(p, margin: 3), a.grid.contains(q, margin: 6) else { return 0 }
        var aa: Float = 0, bb: Float = 0, ab: Float = 0
        for y in -1...1 {
            for x in -1...1 {
                let offset = SIMD2(Float(x * 2), Float(y * 2))
                let v = b.grid.sample(b.detail, p + offset).y
                let u = a.grid.sample(a.detail, q + transform.direction(offset)).y
                aa += u * u; bb += v * v; ab += u * v
            }
        }
        let strength = sqrt(max(aa, bb) / 9)
        let correlation = ab / max(0.00001, sqrt(aa * bb))
        return max(0.62 * (1 - MaterialGrid.smooth(0.024, 0.12, strength)),
                   MaterialGrid.smooth(0.16, 0.82, correlation))
    }
}
