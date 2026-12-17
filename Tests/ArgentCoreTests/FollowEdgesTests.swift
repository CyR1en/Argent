import Foundation
import Metal
import Testing
@testable import ArgentCore

enum Edges {
    static let picture = try! MaskSpace(width: 7008, height: 4672)
    static let size = MaskFieldSize(picture: picture)
    static let mframe = try! MaskFrame(orientation: 1, width: 7008, height: 4672, decoder: .raw9, lensCorrection: true)
    static let sky = SIMD3<Float>(0.55, 0.66, 0.88)
    static let hair = SIMD3<Float>(0.030, 0.022, 0.016)
    static let skin = SIMD3<Float>(0.36, 0.22, 0.15)

    static func edge(_ x: Int) -> Float { 600 + 60 * sin(Float(x) / 90) }

    static func isHair(_ x: Int, _ yTop: Int) -> Bool {
        if Float(yTop) > edge(x) { return true }
        let strand = x % 37
        return strand < 1 + (x / 37) % 2 && Float(yTop) > edge(x) - 40
    }

    static let light: [SIMD3<Float>] = {
        let w = size.width, h = size.height
        var out = [SIMD3<Float>](repeating: .zero, count: w * h)
        for yTop in 0..<h {
            let row = (h - 1 - yTop) * w
            for x in 0..<w {
                let grain = 1 + 0.12 * sin(Float(x &* 7 &+ yTop &* 13) * 0.71)
                var value = isHair(x, yTop) ? hair * grain : sky * (0.9 + 0.2 * Float(yTop) / Float(h))
                if x > 1400, yTop > 900 { value = skin * grain }
                out[row + x] = MaskRender.half(value)
            }
        }
        return out
    }()

    static func frame(_ gpu: GPU) throws -> LinearFrame { try MaskRender.frame(gpu, light, width: size.width, picture: picture) }

    static func at(_ x: Float, _ yTop: Float) -> MaskPoint { MaskPoint(x: x * size.texelToPoint.x, y: yTop * size.texelToPoint.y) }

    static let along: [MaskPoint] = stride(from: Float(300), through: 1100, by: 25).map { at($0, edge(Int($0)) + 30) }

    static func session(_ gpu: GPU, cache: MaskFieldCache, frame: LinearFrame, mask: Mask, follow: Bool = true, erase: Bool = false,
                        flow: Float = 1, radius: Float = 0.03, seeds: (any MaskSeedProvider)? = nil) throws -> BrushStrokeSession {
        try BrushStrokeSession(cache: cache, picture: picture, mask: mask, component: 0,
                               settings: BrushSettings(radius: radius, feather: 0.5, flow: flow, erase: erase, followEdges: follow),
                               refinement: gpu.maskRefiner.session(for: frame, picture: picture, seeds: seeds))
    }

    static func paint(_ session: BrushStrokeSession, _ points: [MaskPoint]) throws -> BrushStroke {
        for point in points { try session.add(point) }
        return try #require(try session.end())
    }

    static func values(_ texture: MTLTexture) -> [Float] { Brush.bits(texture).map { Float(Float16(bitPattern: $0)) } }
}

@Suite(.serialized) struct FollowEdgesTests {
    @Test func theColourTestIsTheCPUsAndKeepsOffTheSky() throws {
        let gpu = try GPU()
        let frame = try Edges.frame(gpu)
        let session = try Edges.session(gpu, cache: Brush.cache(gpu), frame: frame, mask: Brush.brushMask([]))
        let stroke = try Edges.paint(session, Edges.along)
        let gpuShape = Edges.values(session.shape)
        let cpuShape = FollowEdges.shape(dabs: BrushDabPath.dabs(of: stroke), profile: BrushDabProfile(radius: 0.03, feather: 0.5),
                                         light: Edges.light, size: Edges.size)
        var worst: Float = 0, sky: (follow: Float, plain: Float, n: Float) = (0, 0, 0)
        let plain = BrushField([BrushStroke(radius: 0.03, feather: 0.5, points: stroke.points)], rounding: true)
        for yTop in 0..<Edges.size.height {
            let row = (Edges.size.height - 1 - yTop) * Edges.size.width
            for x in 0..<Edges.size.width {
                worst = max(worst, abs(gpuShape[row + x] - cpuShape[row + x]))
                if Float(yTop) < Edges.edge(x) - 5, Float(yTop) > Edges.edge(x) - 25, x % 37 >= 3, x > 350, x < 1050 {
                    let q = Edges.size.point(column: x, yTop: yTop)
                    sky.follow += gpuShape[row + x]; sky.plain += plain.value(at: SIMD2(q.x, q.y)); sky.n += 1
                }
            }
        }
        MaskRender.report("colour test: GPU against CPU worst \(worst); sky texels \(Int(sky.n)) mean shape \(sky.follow / sky.n), plain \(sky.plain / sky.n);"
                          + " tick GPU \(session.lastTickGPUSeconds * 1000) ms")
        #expect(worst <= 0.002, "\(worst)")
        #expect(sky.n > 1000 && sky.follow / sky.n < 0.01 && sky.plain / sky.n > 0.5)
        #expect(stroke.followEdges && stroke.measured != nil)
    }

    @Test func theMeasuredShapeIsTheCPUsRefinement() throws {
        let gpu = try GPU()
        let frame = try Edges.frame(gpu)
        let session = try Edges.session(gpu, cache: Brush.cache(gpu), frame: frame, mask: Brush.brushMask([]))
        let stroke = try Edges.paint(session, Edges.along)
        let measurement = try #require(session.measurement)
        let measured = try #require(stroke.measured)
        #expect(measured == measurement.measured && measured.raster == measurement.raster.ref)
        #expect(measured.pictureWidth == 7008 && measured.pictureHeight == 4672)
        let size = Edges.size, shape = Edges.values(session.shape)
        var plane = [UInt8](repeating: 0, count: size.width * size.height)
        for yTop in 0..<size.height { for x in 0..<size.width { plane[yTop * size.width + x] = FollowEdgesMeasurement.quantized(shape[(size.height - 1 - yTop) * size.width + x]) } }
        let seed = try MaskRaster(width: size.width, height: size.height, plane: plane)
        let parameters = FollowEdgesModel.refinement
        #expect(parameters.radius(seedWidth: size.width, seedHeight: size.height) == 2)
        let coefficients = MaskRefiner.reference(seed: seed, guide: Edges.light, guideWidth: size.width, guideHeight: size.height,
                                                 parameters: parameters).map { SIMD4<Float>(Float($0.x), Float($0.y), Float($0.z), Float($0.w)) }
        var worst = 0, outside = 0
        let raster = measurement.raster
        for yTop in 0..<size.height {
            for x in 0..<size.width {
                let row = size.height - 1 - yTop
                let uv = (SIMD2<Float>(Float(x), Float(row)) + 0.5) / SIMD2(Float(size.width), Float(size.height))
                let expected = Int(FollowEdgesMeasurement.quantized(MaskRefiner.refined(coefficients, width: size.width, height: size.height,
                                                                                        uv: uv, rgb: Edges.light[row * size.width + x])))
                let cx = x - measured.x, cy = yTop - measured.y
                let kept = cx >= 0 && cy >= 0 && cx < raster.width && cy < raster.height ? Int(raster.plane[cy * raster.width + cx]) : 0
                if kept == 0, expected != 0, !(cx >= 0 && cy >= 0 && cx < raster.width && cy < raster.height) { outside += 1 }
                worst = max(worst, abs(kept - expected))
            }
        }
        MaskRender.report("refinement: GPU against CPU worst \(worst) of 255, outside the crop \(outside); crop \(raster.width) x \(raster.height)"
                          + " at \(measured.x), \(measured.y); build \(measurement.build); measure \(session.measureSeconds * 1000) ms")
        #expect(worst <= 2, "\(worst)")
        #expect(outside == 0)
        let strand = (x: 37 * 12, yTop: Int(Edges.edge(37 * 12) - 8)), clear = (x: 37 * 12 + 18, yTop: Int(Edges.edge(37 * 12 + 18) - 25))
        func kept(_ p: (x: Int, yTop: Int)) -> Int { Int(raster.plane[(p.yTop - measured.y) * raster.width + p.x - measured.x]) }
        #expect(kept(strand) > 128 && kept(clear) < 8, "strand \(kept(strand)), sky \(kept(clear))")
    }

    @Test func replayEqualsIncremental() throws {
        let gpu = try GPU()
        let frame = try Edges.frame(gpu)
        let cache = Brush.cache(gpu)
        let first = try Brush.stroke(Brush.path(30, seed: 5, start: Edges.at(500, 900)), radius: 0.02, flow: 0.7)
        var held = Refine.Seeds([])
        func remember(_ session: BrushStrokeSession) { if let m = session.measurement { held.rasters[m.raster.identity] = m.raster } }
        let follower = try Edges.session(gpu, cache: cache, frame: frame, mask: Brush.brushMask([first]))
        let followed = try Edges.paint(follower, Edges.along)
        remember(follower)
        let two = try Brush.cache(gpu).canvas(for: BrushCanvasKey(size: Edges.size, version: MaskSet.currentVersion, strokes: [first, followed]),
                                              shapes: held)
        #expect(Brush.bits(two.texture) == Brush.bits(follower.live))
        let eraser = try Edges.session(gpu, cache: cache, frame: frame, mask: Brush.brushMask([first, followed]), erase: true, flow: 0.6)
        let erased = try Edges.paint(eraser, stride(from: Float(600), through: 900, by: 30).map { Edges.at($0, Edges.edge(Int($0)) + 10) })
        remember(eraser)
        let shapes = [try #require(followed.measured).raster, try #require(erased.measured).raster]
        let after = try BrushStrokeSession(cache: cache, picture: Edges.picture, mask: Brush.brushMask([first, followed, erased]), component: 0,
                                           settings: BrushSettings(radius: 0.015, feather: 0.3, flow: 0.8),
                                           refinement: gpu.maskRefiner.session(for: frame, picture: Edges.picture))
        let last = try Edges.paint(after, Brush.path(25, seed: 8, start: Edges.at(800, 700)))
        let again = try Edges.session(gpu, cache: Brush.cache(gpu), frame: frame, mask: Brush.brushMask([first]))
        #expect(try Edges.paint(again, Edges.along) == followed)
        #expect(held.rasters.count == 2 && shapes.allSatisfy { held.rasters[$0.id] != nil })
        for (strokes, live) in [([first, followed, erased], eraser.live), ([first, followed, erased, last], after.live)] {
            let fresh = try Brush.cache(gpu).canvas(for: BrushCanvasKey(size: Edges.size, version: MaskSet.currentVersion, strokes: strokes),
                                                    shapes: held)
            #expect(Brush.bits(fresh.texture) == Brush.bits(live), "\(strokes.count) strokes")
        }
        let field = try BrushField([first, followed, erased, last], shapes: held)
        let canvas = Edges.values(after.live)
        var worst: Float = 0
        for yTop in stride(from: 400, to: 1000, by: 3) {
            for x in stride(from: 250, to: 1200, by: 3) {
                let q = Edges.size.point(column: x, yTop: yTop)
                worst = max(worst, abs(field.value(at: SIMD2(q.x, q.y)) - canvas[(Edges.size.height - 1 - yTop) * Edges.size.width + x]))
            }
        }
        #expect(worst <= 0.002, "\(worst)")
    }

    @Test func aRenderReadsTheStoredShapeAndALostOneRefuses() throws {
        let gpu = try GPU()
        let frame = try Edges.frame(gpu)
        let session = try Edges.session(gpu, cache: Brush.cache(gpu), frame: frame, mask: Brush.brushMask([]))
        let stroke = try Edges.paint(session, Edges.along)
        let raster = try #require(session.measurement).raster
        let mask = Mask(components: [MaskComponent(shape: .brush(BrushPaint(frame: Edges.mframe, strokes: [stroke])))],
                        adjustments: try ManualAdjustments(exposureEV: 1))
        #expect(mask.readsMeasuredStroke && !mask.readsSmartSelection)
        let set = try MaskSet(masks: [mask])
        #expect(set.rasters == [raster.ref])
        let manual = try MaskRender.manual(masks: [mask])
        #expect(MaskSeeds.needs(manual).rasters == [raster.ref])
        var slices: [[Float]] = []
        let baked = try LightCompilerBaselineTests.bakedStocks.prefix(1).map { try Stock.load(from: $0) }
        let stocks = [LightCompilerBaselineTests.toyStock()] + baked
        for (stock, panel) in [(stocks[0], ManualAdjustments.identity), (stocks[stocks.count - 1], try ManualAdjustments(contrast: 40, whites: -20))] {
            let renderer = try FilmRenderer(gpu: gpu, stock: stock)
            let settings = DevelopSettings(manual: try MaskRender.manual(panel, masks: [Mask(id: mask.id, components: mask.components, amount: panel == .identity ? 1 : 0.4, adjustments: mask.adjustments)]))
            _ = try renderer.render(try Edges.frame(gpu), settings: settings, seeds: MaskSeeds([raster]))
            let scene = try Refine.scene(renderer, try Edges.frame(gpu), settings)
            slices.append(try #require(scene.masks).coverage.values(slot: 0))
        }
        #expect(slices[0] == slices[1])
        let other = try GPU()
        other.maskRefiner.seeds = Refine.Seeds([])
        let renderer = try FilmRenderer(gpu: other, stock: LightCompilerBaselineTests.toyStock())
        #expect(throws: MaskRefinerError.seedUnavailable(raster.ref.id)) {
            try renderer.render(try Edges.frame(other), settings: DevelopSettings(manual: manual))
        }
        other.maskRefiner.seeds = Refine.Seeds([raster])
        let scene = try Refine.scene(renderer, try Edges.frame(other), DevelopSettings(manual: manual))
        #expect(try #require(scene.masks).coverage.values(slot: 0) == slices[0])
    }

    @Test func followEdgesNeedsTheDecode() throws {
        let gpu = try GPU()
        #expect(throws: MaskError.self) {
            try BrushStrokeSession(cache: Brush.cache(gpu), picture: Edges.picture, mask: Brush.brushMask([]), component: 0,
                                   settings: BrushSettings(radius: 0.02, followEdges: true))
        }
        _ = try BrushStrokeSession(cache: Brush.cache(gpu), picture: Edges.picture, mask: Brush.brushMask([]), component: 0,
                                   settings: BrushSettings(radius: 0.02))
    }

    @Test func aMaskTurnedOffStillPaintsBesideItsFollowEdgesStrokes() throws {
        let gpu = try GPU()
        let frame = try Edges.frame(gpu)
        let session = try Edges.session(gpu, cache: Brush.cache(gpu), frame: frame, mask: Brush.brushMask([]))
        let stroke = try Edges.paint(session, Edges.along)
        let held = Refine.Seeds([try #require(session.measurement).raster])
        var off = Brush.brushMask([stroke])
        off.isEnabled = false
        let plain = BrushSettings(radius: 0.02)
        #expect(!off.readsMeasuredStroke, "no render reads a mask turned off")
        #expect(BrushStrokeSession.needsRefinement(mask: off, settings: plain))
        #expect(!BrushStrokeSession.needsRefinement(mask: Brush.brushMask([]), settings: plain))
        #expect(BrushStrokeSession.needsRefinement(mask: Brush.brushMask([]), settings: BrushSettings(radius: 0.02, followEdges: true)))
        let smart = Mask(isEnabled: false, components: [MaskComponent(shape: .smart(SmartSelection(kind: .sky))),
                                                        MaskComponent(operation: .subtract, shape: .brush(BrushPaint(frame: Edges.mframe)))])
        #expect(BrushStrokeSession.needsRefinement(mask: smart, settings: plain))
        let next = try BrushStrokeSession(cache: Brush.cache(gpu), picture: Edges.picture, mask: off, component: 0, settings: plain,
                                          refinement: gpu.maskRefiner.session(for: frame, picture: Edges.picture, seeds: held))
        #expect(Brush.bits(next.live) == Brush.bits(session.live))
        #expect(throws: MaskRefinerError.noSeedStore) {
            try BrushStrokeSession(cache: Brush.cache(gpu), picture: Edges.picture, mask: off, component: 0, settings: plain)
        }
    }

    @Test(arguments: [(6000, 3376), (4672, 7008), (7008, 4000)])
    func aKeptShapeReadsOnASliceOfAnotherSize(width: Int, height: Int) throws {
        let gpu = try GPU()
        let frame = try Edges.frame(gpu)
        let session = try Edges.session(gpu, cache: Brush.cache(gpu), frame: frame, mask: Brush.brushMask([]))
        let stroke = try Edges.paint(session, Edges.along)
        let measurement = try #require(session.measurement), measured = try #require(stroke.measured), raster = measurement.raster
        let held = Refine.Seeds([raster])
        let size = MaskFieldSize(picture: try MaskSpace(width: width, height: height))
        #expect(size != Edges.size && measured.field == Edges.size)
        let recorded = Edges.size.texelToPoint, here = size.texelToPoint
        let canvas = try Brush.cache(gpu).canvas(for: BrushCanvasKey(size: size, version: MaskSet.currentVersion, strokes: [stroke]), shapes: held)
        let values = Edges.values(canvas.texture)
        let field = try BrushField([stroke], shapes: held)
        let region = try #require(FollowEdgesReplay.region(of: measured, size: size))
        var worst: Float = 0, worstField: Float = 0, covered = 0, outsideRegion = 0
        var x0 = Int.max, y0 = Int.max, x1 = -1, y1 = -1
        for yTop in 0..<size.height {
            let row = (size.height - 1 - yTop) * size.width
            for x in 0..<size.width {
                let q = (SIMD2<Float>(Float(x), Float(yTop)) + 0.5) * here
                let cx = Int((q.x / recorded.x).rounded(.down)) - measured.x, cy = Int((q.y / recorded.y).rounded(.down)) - measured.y
                let inside = cx >= 0 && cy >= 0 && cx < raster.width && cy < raster.height
                let expected = inside ? BrushCompositing.half(Float(raster.plane[cy * raster.width + cx]) / 255) : 0
                let value = values[row + x]
                worst = max(worst, abs(value - expected))
                worstField = max(worstField, abs(value - field.value(at: q)))
                guard value > 0 else { continue }
                covered += 1
                x0 = min(x0, x); x1 = max(x1, x); y0 = min(y0, yTop); y1 = max(y1, yTop)
                if x < region.x || yTop < region.y || x >= region.x + region.width || yTop >= region.y + region.height { outsideRegion += 1 }
            }
        }
        MaskRender.report("kept shape on \(size.width) x \(size.height): worst \(worst) (BrushField \(worstField)), \(covered) texels; region \(region) against \(x0)...\(x1), \(y0)...\(y1)")
        #expect(worst <= 0.001, "\(worst)")
        #expect(worstField <= 0.002, "\(worstField)")
        #expect(covered > 1000 && outsideRegion == 0, "\(covered), \(outsideRegion) outside")
        let scale = recorded / here
        #expect(region.width <= Int((Float(raster.width) * scale.x).rounded(.up)) + 3 && region.height <= Int((Float(raster.height) * scale.y).rounded(.up)) + 3,
                "\(region)")
    }

    @Test func aKeptShapeOnItsOwnSliceSizeIsLaidTexelForTexel() throws {
        let gpu = try GPU()
        let frame = try Edges.frame(gpu)
        let session = try Edges.session(gpu, cache: Brush.cache(gpu), frame: frame, mask: Brush.brushMask([]))
        let stroke = try Edges.paint(session, Edges.along)
        let measured = try #require(stroke.measured), held = Refine.Seeds([try #require(session.measurement).raster])
        let copy = try Brush.cache(gpu).canvas(for: BrushCanvasKey(size: Edges.size, version: MaskSet.currentVersion, strokes: [stroke]), shapes: held)
        #expect(Brush.bits(copy.texture) == Brush.bits(session.live))
        #expect(FollowEdgesReplay.region(of: measured, size: Edges.size)
                == BrushRegion(x: measured.x, y: measured.y, width: measured.raster.width, height: measured.raster.height))
    }
}

@Suite struct MeasuredStrokeRecordTests {
    static func measured() throws -> (MaskRaster, MeasuredStroke) {
        let raster = try MaskRaster(width: 40, height: 24, plane: (0..<960).map { UInt8($0 % 251) })
        return (raster, try MeasuredStroke(raster: raster.ref, x: 300, y: 200, pictureWidth: 7008, pictureHeight: 4672))
    }

    static func set(_ strokes: [BrushStroke]) throws -> MaskSet {
        try MaskSet(masks: [Mask(id: BrushBeforeFollowEdgesTests.id(7), components: [MaskComponent(shape: .brush(BrushPaint(frame: Edges.mframe, strokes: strokes)))])])
    }

    static func json(_ set: MaskSet) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return String(decoding: try encoder.encode(set), as: UTF8.self)
    }

    @Test func aMeasuredStrokeRoundTripsAtSchemaThree() throws {
        let (raster, measured) = try Self.measured()
        let points = try PackedPoints.pack([MaskPoint(x: 0.2, y: 0.2), MaskPoint(x: 0.25, y: 0.21)])
        let stroke = BrushStroke(followEdges: true, radius: 0.02, points: points, measured: measured)
        let plain = BrushStroke(radius: 0.02, points: points)
        let set = try Self.set([plain, stroke])
        let text = try Self.json(set)
        #expect(text.contains(#""schema":3"#) && text.contains(#""measured":"#))
        let read = try JSONDecoder().decode(MaskSet.self, from: Data(text.utf8))
        #expect(read == set && read.digest == set.digest && read.masks == set.masks)
        #expect(MaskSet.schema >= 3 && MaskSet.schema(of: set.masks) == 3 && set.rasters == [raster.ref])
        let plainText = try Self.json(try Self.set([plain]))
        #expect(plainText.contains(#""schema":1"#) && !plainText.contains("measured"))
        #expect(throws: MaskError.self) { try JSONDecoder().decode(MaskSet.self, from: Data(text.replacingOccurrences(of: #""schema":3"#, with: #""schema":2"#).utf8)) }
        var moved = stroke
        moved.measured = try MeasuredStroke(raster: raster.ref, x: 301, y: 200, pictureWidth: 7008, pictureHeight: 4672)
        let picture = Edges.picture
        #expect(try Self.set([plain, moved]).digest != set.digest)
        #expect(try MaskSlots(masks: Self.set([plain, moved]), picture: picture).identity != MaskSlots(masks: set, picture: picture).identity)
        var unmeasured = stroke
        unmeasured.measured = nil
        #expect(try Self.set([plain, unmeasured]).digest != set.digest)
        #expect(MaskSet.schema(of: try Self.set([plain, unmeasured]).masks) == 1)
    }

    @Test func copyAndReapplyKeepAMeasuredStrokeAndLeaveASmartSeedBehind() throws {
        let (raster, measured) = try Self.measured()
        let points = try PackedPoints.pack([MaskPoint(x: 0.2, y: 0.2), MaskPoint(x: 0.25, y: 0.21)])
        let stroke = BrushStroke(followEdges: true, radius: 0.02, feather: 0.4, flow: 0.7, points: points, measured: measured)
        let seed = try MaskRaster(width: 40, height: 24, plane: (0..<960).map { UInt8($0 % 7) })
        let selection = SmartSelection(kind: .sky, raster: seed.ref, frame: Edges.mframe)
        let mask = Mask(components: [MaskComponent(shape: .smart(selection)),
                                     MaskComponent(operation: .subtract, shape: .brush(BrushPaint(frame: Edges.mframe, strokes: [stroke])))])
        let set = try MaskSet(masks: [mask])
        #expect(set.rasters == [seed.ref, raster.ref])
        for fresh in [false, true] {
            let copy = try set.forAnotherPicture(freshIDs: fresh)
            #expect(copy.rasters == [raster.ref], "only the stroke's shape comes across")
            #expect((copy.masks[0].id == mask.id) == !fresh)
            guard case .brush(let paint) = copy.masks[0].components[1].shape else { Issue.record("not a brush"); return }
            #expect(paint.strokes == [stroke] && paint.frame == Edges.mframe && copy.masks[0].components[1].operation == .subtract)
            #expect(copy.masks[0].pendingSmart == [.sky])
            let read = try JSONDecoder().decode(MaskSet.self, from: Data(try Self.json(copy).utf8))
            #expect(read == copy && read.rasters == [raster.ref] && MaskSet.schema(of: copy.masks) == 3)
        }
    }

    @Test func aMeasuredShapeIsAFollowEdgesStrokesAndLiesInItsSlice() throws {
        let (raster, measured) = try Self.measured()
        let points = try PackedPoints.pack([MaskPoint(x: 0.2, y: 0.2)])
        #expect(throws: MaskError.self) { try Self.set([BrushStroke(radius: 0.02, points: points, measured: measured)]) }
        #expect(throws: MaskError.self) { try MeasuredStroke(raster: raster.ref, x: 2040, y: 0, pictureWidth: 7008, pictureHeight: 4672) }
        #expect(throws: MaskError.self) { try MeasuredStroke(raster: raster.ref, x: 0, y: 1350, pictureWidth: 7008, pictureHeight: 4672) }
        #expect(throws: MaskError.self) { try MeasuredStroke(raster: raster.ref, x: -1, y: 0, pictureWidth: 7008, pictureHeight: 4672) }
        _ = try MeasuredStroke(raster: raster.ref, x: 2008, y: 1341, pictureWidth: 7008, pictureHeight: 4672)
        let text = try Self.json(try Self.set([BrushStroke(followEdges: true, radius: 0.02, points: points, measured: measured)]))
        #expect(throws: (any Error).self) {
            try JSONDecoder().decode(MaskSet.self, from: Data(text.replacingOccurrences(of: #""x":300"#, with: #""x":2030"#).utf8))
        }
        #expect(throws: MaskError.self) { try MeasuredStroke(raster: raster.ref, x: .max, y: 0, pictureWidth: 7008, pictureHeight: 4672) }
        #expect(throws: MaskError.self) { try MeasuredStroke(raster: raster.ref, x: 0, y: .max, pictureWidth: 7008, pictureHeight: 4672) }
        #expect(throws: MaskError.self) { try MeasuredStroke(raster: raster.ref, x: 0, y: 0, pictureWidth: 16, pictureHeight: .max) }
        for field in ["x", "y"] {
            let huge = text.replacingOccurrences(of: "\"\(field)\":\(field == "x" ? 300 : 200)", with: "\"\(field)\":\(Int.max)")
            #expect(huge != text)
            #expect(throws: (any Error).self) { try JSONDecoder().decode(MaskSet.self, from: Data(huge.utf8)) }
        }
    }
}
