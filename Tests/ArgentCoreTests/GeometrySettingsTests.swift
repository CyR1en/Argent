import Foundation
import Testing
@testable import ArgentCore

@Suite struct GeometrySettingsTests {
    private typealias G = GeometrySettings

    private func json<T: Encodable>(_ value: T) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return String(decoding: try encoder.encode(value), as: UTF8.self)
    }

    private func roundTrip<T: Codable & Equatable>(_ value: T) throws -> T {
        try JSONDecoder().decode(T.self, from: JSONEncoder().encode(value))
    }

    // MARK: Values

    @Test func cropRectValidatesAndCanonicalizes() throws {
        #expect(throws: ManualDevelopmentError.self) { try G.CropRect(x: .nan) }
        #expect(throws: ManualDevelopmentError.self) { try G.CropRect(width: .infinity) }
        #expect(throws: ManualDevelopmentError.self) { try G.CropRect(width: 0.049) }
        #expect(throws: ManualDevelopmentError.self) { try G.CropRect(height: 0.01) }
        #expect(throws: ManualDevelopmentError.self) { try G.CropRect(x: -0.01, width: 0.5) }
        #expect(throws: ManualDevelopmentError.self) { try G.CropRect(x: 0.6, width: 0.5) }
        #expect(throws: ManualDevelopmentError.self) { try G.CropRect(y: 0.6, height: 0.5) }
        // Rounding within the tolerance lands on the edge.
        let rounded = try G.CropRect(x: 0.5, y: -0.000_001, width: 0.500_004, height: 1)
        #expect(rounded.x + rounded.width <= 1)
        #expect(rounded.y == 0)
        let negativeZero = try G.CropRect(x: -0.0, y: -0.0, width: 1, height: 1)
        #expect(negativeZero == .full)
        #expect(negativeZero.x.sign == .plus && negativeZero.y.sign == .plus)
        #expect(G.CropRect.full.isFull)
        #expect(try G.CropRect(x: 0.1, y: 0.2, width: 0.5, height: 0.6).midX == 0.35)
        // Tolerance clamping at the upper edge must never shrink extent below minimumExtent or fail JSON round-trip.
        let rightEdge = try G.CropRect(x: 0.950_005, y: 0, width: 0.05, height: 1)
        #expect(rightEdge.width >= G.CropRect.minimumExtent)
        #expect(rightEdge.x + rightEdge.width <= 1)
        #expect(try roundTrip(rightEdge) == rightEdge)
    }

    @Test func aspectRatioPresetsAndSwap() throws {
        #expect(G.AspectRatio.square == .custom(width: 1, height: 1))
        #expect(G.AspectRatio.fourByFive.swapped == .custom(width: 5, height: 4))
        #expect(G.AspectRatio.xpan == .custom(width: 65, height: 24))
        #expect(G.AspectRatio.original.swapped == .original)
        #expect(G.AspectRatio.free.swapped == .free)
        #expect(G.AspectRatio.presets.count == 7)
        #expect(G.AspectRatio.original.ratio(canvasWidth: 600, canvasHeight: 400) == 1.5)
        #expect(G.AspectRatio.free.ratio(canvasWidth: 600, canvasHeight: 400) == nil)
        #expect(G.AspectRatio.sixteenByNine.ratio(canvasWidth: 1, canvasHeight: 1) == 16.0 / 9)
        #expect(throws: ManualDevelopmentError.self) { try G(aspectLock: .custom(width: 0, height: 3)) }
        #expect(throws: ManualDevelopmentError.self) { try G.identity.settingAspectLock(.custom(width: 4, height: -5)) }
        for ratio: G.AspectRatio in [.original, .free, .xpan] { #expect(try roundTrip(ratio) == ratio) }
        #expect(try json(G.AspectRatio.fourByFive) == #"{"custom":{"height":5,"width":4}}"#)
        #expect(throws: (any Error).self) {
            try JSONDecoder().decode(G.AspectRatio.self, from: Data(#"{"custom":{"width":0,"height":5}}"#.utf8))
        }
    }

    @Test func orientationIsTheDihedralGroup() {
        let o = G.Orientation.identity
        #expect(!o.swapsAxes)
        #expect(o.rotatedClockwise().swapsAxes)
        #expect(o.rotatedClockwise().rotatedClockwise().rotatedClockwise().rotatedClockwise() == o)
        #expect(o.rotatedClockwise().rotatedCounterClockwise() == o)
        #expect(o.flippedHorizontally().flippedHorizontally() == o)
        #expect(o.flippedHorizontally().flippedVertically() == G.Orientation(quarterTurns: 2))
        #expect(G.Orientation(quarterTurns: 2, flipHorizontal: true, flipVertical: true) == .identity)
        #expect(G.Orientation(quarterTurns: -1) == G.Orientation(quarterTurns: 3))
        // A mirror turned a quarter is a mirror the other way.
        #expect(o.flippedHorizontally().rotatedClockwise() == G.Orientation(quarterTurns: 1, flipVertical: true))
        // Every orientation's map is the composite of its parts, and rotation four times returns to it.
        for turns in 0..<4 {
            for flip in [false, true] {
                let start = G.Orientation(quarterTurns: turns, flipHorizontal: flip)
                var turned = start
                for _ in 0..<4 { turned = turned.rotatedClockwise() }
                #expect(turned == start)
                #expect(start.isMirrored == flip)
            }
        }
    }

    @Test func perspectiveValidatesRanges() throws {
        #expect(throws: ManualDevelopmentError.self) { try G.Perspective(vertical: 101) }
        #expect(throws: ManualDevelopmentError.self) { try G.Perspective(horizontal: -.infinity) }
        #expect(throws: ManualDevelopmentError.self) { try G.Perspective(scale: 49) }
        #expect(throws: ManualDevelopmentError.self) { try G.Perspective(scale: .nan) }
        #expect(throws: ManualDevelopmentError.self) { try G.Perspective(offsetY: 100.5) }
        let p = try G.Perspective(vertical: -0.0, horizontal: -100, aspect: 100, scale: 200, offsetX: -100, offsetY: 100)
        #expect(p.vertical.sign == .plus)
        #expect(try G.Perspective(vertical: -0.0) == .identity)
        #expect(try roundTrip(p) == p)
        #expect(try json(G.Perspective(vertical: -18)) == #"{"vertical":-18}"#)
    }

    @Test func guidesAndQuadsValidate() throws {
        #expect(throws: ManualDevelopmentError.self) {
            try G.GuideLine(axis: .vertical, start: MaskPoint(x: 0.2, y: 0.2), end: MaskPoint(x: 0.2, y: 0.2005))
        }
        #expect(throws: ManualDevelopmentError.self) {
            try G.GuideLine(axis: .vertical, start: MaskPoint(x: .nan, y: 0.2), end: MaskPoint(x: 0.2, y: 0.8))
        }
        #expect(throws: ManualDevelopmentError.self) {
            try G.GuideLine(axis: .vertical, start: MaskPoint(x: 17, y: 0.2), end: MaskPoint(x: 0.2, y: 0.8))
        }
        let guide = try G.GuideLine(axis: .horizontal, start: MaskPoint(x: 0.1, y: 0.5), end: MaskPoint(x: 0.9, y: 0.55))
        #expect(try roundTrip(guide) == guide)

        let square = try G.CornerQuad(topLeft: MaskPoint(x: 0, y: 0), topRight: MaskPoint(x: 1, y: 0),
                                      bottomRight: MaskPoint(x: 1, y: 1), bottomLeft: MaskPoint(x: 0, y: 1))
        #expect(try roundTrip(square) == square)
        // Labels that mirror the picture, a bow tie, a sliver and a non-convex shape are refused.
        #expect(throws: ManualDevelopmentError.self) {
            try G.CornerQuad(topLeft: MaskPoint(x: 1, y: 0), topRight: MaskPoint(x: 0, y: 0),
                             bottomRight: MaskPoint(x: 0, y: 1), bottomLeft: MaskPoint(x: 1, y: 1))
        }
        #expect(throws: ManualDevelopmentError.self) {
            try G.CornerQuad(topLeft: MaskPoint(x: 0, y: 0), topRight: MaskPoint(x: 1, y: 1),
                             bottomRight: MaskPoint(x: 1, y: 0), bottomLeft: MaskPoint(x: 0, y: 1))
        }
        #expect(throws: ManualDevelopmentError.self) {
            try G.CornerQuad(topLeft: MaskPoint(x: 0, y: 0), topRight: MaskPoint(x: 0.09, y: 0),
                             bottomRight: MaskPoint(x: 0.09, y: 0.09), bottomLeft: MaskPoint(x: 0, y: 0.09))
        }
        #expect(throws: ManualDevelopmentError.self) {
            try G.CornerQuad(topLeft: MaskPoint(x: 0, y: 0), topRight: MaskPoint(x: 1, y: 0),
                             bottomRight: MaskPoint(x: 0.3, y: 0.3), bottomLeft: MaskPoint(x: 0, y: 1))
        }
        // Two to four guides.
        #expect(throws: ManualDevelopmentError.self) { try G(warpMode: .guided([guide])) }
        #expect(throws: ManualDevelopmentError.self) { try G.identity.settingWarpMode(.guided(Array(repeating: guide, count: 5))) }
        let guided = try G(warpMode: .guided([guide, guide]))
        #expect(try roundTrip(guided) == guided)
        #expect(throws: (any Error).self) {
            try JSONDecoder().decode(G.self, from: Data(#"{"warpMode":{"guided":[]}}"#.utf8))
        }
    }

    @Test func controlsSetAndRead() throws {
        #expect(G.Control.allCases.map(\.rawValue) == ["straighten", "vertical", "horizontal", "aspect", "scale", "offset-x", "offset-y"])
        #expect(G.Control.straighten.range == -45...45 && G.Control.straighten.step == 0.01)
        #expect(G.Control.scale.range == 50...200 && G.Control.scale.defaultValue == 100)
        #expect(G.Control.offsetY.range == -100...100 && G.Control.offsetY.defaultValue == 0)
        var g = G.identity
        for control in G.Control.allCases {
            let value: Float = control == .scale ? 150 : 12.5
            g = try g.setting(control, to: value)
            #expect(g.value(for: control) == value)
            #expect(throws: ManualDevelopmentError.self) { try g.setting(control, to: control.range.upperBound + 1) }
            #expect(throws: ManualDevelopmentError.self) { try g.setting(control, to: .nan) }
        }
        #expect(g.perspective == (try G.Perspective(vertical: 12.5, horizontal: 12.5, aspect: 12.5, scale: 150, offsetX: 12.5, offsetY: 12.5)))
        #expect(try G.identity.setting(.straighten, to: -0.0).straighten.sign == .plus)
    }

    @Test func identityIgnoresIntentAndExactMapsAreCropsAndTurns() throws {
        #expect(G.identity.isIdentity && G.identity.isExactPixelMap)
        let intentOnly = try G(aspectLock: .square, constrainToImage: false)
        #expect(intentOnly.isIdentity)
        #expect(intentOnly != .identity)
        #expect(intentOnly.ignoringInactiveState == .identity)
        let cropped = G.identity.settingCrop(try G.CropRect(x: 0.1, y: 0.1, width: 0.5, height: 0.5))
        #expect(!cropped.isIdentity && cropped.isExactPixelMap)
        let turned = try G(orientation: G.Orientation(quarterTurns: 1, flipHorizontal: true))
        #expect(!turned.isIdentity && turned.isExactPixelMap)
        let straightened = try G(straighten: 0.5)
        #expect(!straightened.isIdentity && !straightened.isExactPixelMap)
        let keystoned = G.identity.settingPerspective(try G.Perspective(scale: 101))
        #expect(!keystoned.isIdentity && !keystoned.isExactPixelMap)
    }

    @Test func codingOmitsDefaults() throws {
        #expect(try json(G.identity) == "{}")
        #expect(try JSONDecoder().decode(G.self, from: Data("{}".utf8)) == .identity)
        let g = try G(crop: G.CropRect(x: 0.148, y: 0.06, width: 0.704, height: 0.88), aspectLock: .fourByFive,
                      orientation: G.Orientation(quarterTurns: 1), straighten: 1.45,
                      perspective: G.Perspective(vertical: -18), constrainToImage: false)
        #expect(try json(g) == #"{"aspectLock":{"custom":{"height":5,"width":4}},"constrainToImage":false,"#
                + #""crop":{"height":0.88,"width":0.704,"x":0.148,"y":0.06},"orientation":{"quarterTurns":1},"#
                + #""perspective":{"vertical":-18},"straighten":1.45}"#)
        #expect(try roundTrip(g) == g)
        let quad = try G(warpMode: .quad(G.CornerQuad(topLeft: MaskPoint(x: 0.05, y: 0.02), topRight: MaskPoint(x: 0.95, y: 0.04),
                                                      bottomRight: MaskPoint(x: 0.98, y: 0.98), bottomLeft: MaskPoint(x: 0.02, y: 0.96))))
        #expect(try roundTrip(quad) == quad)
        #expect(throws: (any Error).self) { try JSONDecoder().decode(G.self, from: Data(#"{"straighten":46}"#.utf8)) }
        #expect(throws: (any Error).self) { try JSONDecoder().decode(G.self, from: Data(#"{"orientation":{"quarterTurns":4}}"#.utf8)) }
        #expect(throws: (any Error).self) { try JSONDecoder().decode(G.self, from: Data(#"{"crop":{"width":0.01}}"#.utf8)) }
    }

    @Test func turningCarriesTheCropAndWarp() throws {
        let crop = try G.CropRect(x: 0.1, y: 0.2, width: 0.3, height: 0.4)
        let quad = try G.CornerQuad(topLeft: MaskPoint(x: 0.1, y: 0.1), topRight: MaskPoint(x: 0.9, y: 0.05),
                                    bottomRight: MaskPoint(x: 0.95, y: 0.9), bottomLeft: MaskPoint(x: 0.05, y: 0.95))
        let g = try G(crop: crop, straighten: 3, warpMode: .quad(quad))
        let turned = g.settingOrientation(g.orientation.rotatedClockwise())
        // A clockwise quarter turn takes (x, y) to (1 - y, x).
        #expect(abs(turned.crop.x - 0.4) < 1e-6 && abs(turned.crop.y - 0.1) < 1e-6)
        #expect(abs(turned.crop.width - 0.4) < 1e-6 && abs(turned.crop.height - 0.3) < 1e-6)
        #expect(turned.straighten == 3)
        guard case .quad(let moved) = turned.warpMode else { Issue.record("the quad is kept"); return }
        // The old bottom left, turned, is the new top left.
        #expect(abs(moved.topLeft.x - 0.05) < 1e-6 && abs(moved.topLeft.y - 0.05) < 1e-6)
        let back = turned.settingOrientation(turned.orientation.rotatedCounterClockwise())
        #expect(back.orientation == .identity)
        #expect(abs(back.crop.x - crop.x) < 1e-6 && abs(back.crop.height - crop.height) < 1e-6)
        let mirrored = g.settingOrientation(g.orientation.flippedHorizontally())
        #expect(mirrored.straighten == -3)
        #expect(abs(mirrored.crop.x - 0.6) < 1e-6)
        // Quarter turns swap aspectLock and preserve minimum-width crops without silent fallback across float rounding.
        let locked = try G(crop: G.CropRect(x: 0.1, y: 0.2, width: 0.3, height: 0.4), aspectLock: .fourByFive)
        let turnedLock = locked.settingOrientation(locked.orientation.rotatedClockwise())
        #expect(turnedLock.aspectLock == .custom(width: 5, height: 4))
        #expect(locked.settingOrientation(locked.orientation.flippedHorizontally()).aspectLock == .fourByFive)
        for step in 0...19 {
            let x = Float(step) * 0.05
            let sliver = try G(crop: G.CropRect(x: x, y: 0.25, width: G.CropRect.minimumExtent, height: 0.5))
            let rotated = sliver.settingOrientation(sliver.orientation.rotatedClockwise())
            #expect(abs(rotated.crop.width - 0.5) < 1e-6 && abs(rotated.crop.height - G.CropRect.minimumExtent) < 1e-6)
            #expect(abs(rotated.crop.y - x) < 1e-5)
        }
    }

    @Test func orientedCanvasCoordinatesRoundTripThroughEveryWarpMode() throws {
        let guides = [
            try G.GuideLine(axis: .vertical, start: MaskPoint(x: 0.3, y: 0.2), end: MaskPoint(x: 0.17, y: 0.8)),
            try G.GuideLine(axis: .vertical, start: MaskPoint(x: 0.7, y: 0.2), end: MaskPoint(x: 0.83, y: 0.8)),
            try G.GuideLine(axis: .horizontal, start: MaskPoint(x: 0.3, y: 0.2), end: MaskPoint(x: 0.7, y: 0.2)),
            try G.GuideLine(axis: .horizontal, start: MaskPoint(x: 0.17, y: 0.8), end: MaskPoint(x: 0.83, y: 0.8)),
        ]
        let quad = try G.CornerQuad(topLeft: MaskPoint(x: 0.12, y: 0.15), topRight: MaskPoint(x: 0.88, y: 0.09),
                                    bottomRight: MaskPoint(x: 0.91, y: 0.87), bottomLeft: MaskPoint(x: 0.08, y: 0.91))
        let keystone = try G.Perspective(vertical: -20, horizontal: 25)
        let refinement = try G.Perspective(aspect: 17, scale: 110, offsetX: 6, offsetY: -7)
        let warps: [(G.WarpMode, Float, G.Perspective)] = [
            (.sliders, 0, .identity), (.sliders, -11, keystone),
            (.guided(guides), 0, .identity), (.guided(guides), 6, refinement), (.quad(quad), -5, refinement),
        ]
        let crop = try G.CropRect(x: 0.2, y: 0.1, width: 0.6, height: 0.7)
        let points = [MaskPoint(x: 0, y: 0), MaskPoint(x: 0.31, y: 0.64), MaskPoint(x: 0.5, y: 0.5), MaskPoint(x: 1, y: 1)]
        for turns in 0..<4 {
            for mirrored in [false, true] {
                let orientation = G.Orientation(quarterTurns: turns, flipHorizontal: mirrored)
                let o = orientation.linear
                for (mode, straighten, perspective) in warps {
                    let settings = try G(crop: crop, orientation: orientation, straighten: straighten, perspective: perspective, warpMode: mode)
                    let resolved = try ResolvedGeometry(settings, sourceWidth: 1500, sourceHeight: 1000, applyCrop: false)
                    for point in points {
                        let x = point.x - 0.5, y = point.y - 0.5
                        let oriented = MaskPoint(x: Float(o.xx) * x + Float(o.xy) * y + 0.5,
                                                 y: Float(o.yx) * x + Float(o.yy) * y + 0.5)
                        let mapped = try #require(resolved.orientedToCanvas(oriented))
                        let displayed = CGPoint(x: CGFloat(mapped.x), y: CGFloat(mapped.y))
                        let unmapped = try #require(resolved.canvasToOriented(displayed))
                        #expect(abs(oriented.x - unmapped.x) < 1e-5 && abs(oriented.y - unmapped.y) < 1e-5)

                        let source = MaskPoint(x: point.x, y: point.y * 2 / 3)
                        let output = resolved.sourceToOutput(source)
                        let back = resolved.outputToSource(displayed)
                        #expect(abs(output.x - displayed.x) < 1e-5 && abs(output.y - displayed.y) < 1e-5)
                        #expect(abs(source.x - back.x) < 1e-5 && abs(source.y - back.y) < 1e-5)
                        if case .sliders = mode, straighten == 0 {
                            #expect(abs(oriented.x - mapped.x) < 1e-5 && abs(oriented.y - mapped.y) < 1e-5)
                        }
                    }
                    if case .guided = mode, straighten == 0 {
                        for guide in guides {
                            let a = try #require(resolved.orientedToCanvas(guide.start))
                            let b = try #require(resolved.orientedToCanvas(guide.end))
                            let drift = guide.axis == .vertical ? a.x - b.x : a.y - b.y
                            #expect(abs(drift) < 1e-5)
                        }
                    }
                }
            }
        }
    }

    @Test func containsCropChecksWarpedEdgesWithEitherWinding() throws {
        let inside = try G.CropRect(x: 0.4, y: 0.4, width: 0.2, height: 0.2)
        let beyondCorner = try G.CropRect(width: 0.15, height: 0.15)
        let identity = try ResolvedGeometry(.identity, sourceWidth: 1500, sourceHeight: 1000)
        #expect(identity.containsCrop(.full))

        let perspective = try G.Perspective(vertical: -30, horizontal: 20)
        for flipped in [false, true] {
            let orientation = G.Orientation(quarterTurns: 1, flipHorizontal: flipped)
            let warped = try ResolvedGeometry(try G(orientation: orientation, straighten: 20, perspective: perspective),
                                              sourceWidth: 1500, sourceHeight: 1000, applyCrop: false)
            #expect(warped.containsCrop(inside))
            #expect(!warped.containsCrop(beyondCorner))
        }

        let offset = try G(orientation: .init(flipHorizontal: true), perspective: .init(scale: 80, offsetX: 50))
        let shifted = try ResolvedGeometry(offset, sourceWidth: 1500, sourceHeight: 1000, applyCrop: false)
        let overLeftEdge = try G.CropRect(x: 0.3, y: 0.4, width: 0.3, height: 0.2)
        #expect(shifted.containsCrop(inside))
        #expect(!shifted.containsCrop(overLeftEdge))

        // A resampled crop sitting flush on the geometric warped boundary (where supersampled taps lose coverage)
        // is rejected, while the solver's constrained crop and a fully covered full-height horizontal shift are accepted.
        let scaled = try G(orientation: .init(flipHorizontal: true), perspective: .init(scale: 62.5, offsetX: 25))
        let resolvedScaled = try ResolvedGeometry(scaled, sourceWidth: 6000, sourceHeight: 4000, applyCrop: false)
        let flushAtEdge = try G.CropRect(x: 0.3125, y: 0.375, width: 0.1875, height: 0.25)
        #expect(!resolvedScaled.containsCrop(flushAtEdge))
        let constrained = scaled.settingCrop(flushAtEdge).constrained(sourceWidth: 6000, sourceHeight: 4000)
        #expect(resolvedScaled.containsCrop(constrained.crop))

        let horizontalShift = try G(perspective: .init(offsetX: 25))
        let resolvedShift = try ResolvedGeometry(horizontalShift, sourceWidth: 6000, sourceHeight: 4000, applyCrop: false)
        let fullHeight = try G.CropRect(x: 0.2, y: 0, width: 0.6, height: 1)
        #expect(resolvedShift.containsCrop(fullHeight))

        // A perspective warp that crosses the supersampling threshold partway along an edge must validate the expanded tap
        // footprint so intermediate supersampled edge pixels cannot lose coverage, even when all four corners are inside [0, 1].
        let switchingQuad = try G.CornerQuad(
            topLeft: MaskPoint(x: -0.00003, y: 0.3125), topRight: MaskPoint(x: 0.845, y: 0.375),
            bottomRight: MaskPoint(x: 0.947, y: 0.5525), bottomLeft: MaskPoint(x: 0.00016, y: 0.638)
        )
        let resolvedSwitch = try ResolvedGeometry(try G(warpMode: .quad(switchingQuad)),
                                                  sourceWidth: 6000, sourceHeight: 4000, applyCrop: false)
        #expect(!resolvedSwitch.containsCrop(.full))

        let insideCornersSwitchingQuad = try G.CornerQuad(
            topLeft: MaskPoint(x: 0.0, y: 0.3125), topRight: MaskPoint(x: 0.845, y: 0.375),
            bottomRight: MaskPoint(x: 0.947, y: 0.5525), bottomLeft: MaskPoint(x: 0.00012, y: 0.638)
        )
        let resolvedInsideSwitch = try ResolvedGeometry(try G(warpMode: .quad(insideCornersSwitchingQuad)),
                                                        sourceWidth: 6000, sourceHeight: 4000, applyCrop: false)
        let insideSwitchCoverage = resolvedInsideSwitch.cropCoverage(.full)
        #expect(insideSwitchCoverage.geometric.isCovered)
        #expect(!insideSwitchCoverage.sampling.isCovered)
        #expect(!resolvedInsideSwitch.containsCrop(.full))

        // Devin R6: a tapered quad whose crop-wide Jacobian bound exceeds 1.5 but whose local scale stays below 1.5 everywhere
        // never triggers supersampling in geometry_warp and must be accepted.
        let taperedQuad = try G.CornerQuad(
            topLeft: MaskPoint(x: 0.2, y: 0), topRight: MaskPoint(x: 0.8, y: 0.2),
            bottomRight: MaskPoint(x: 0.8, y: 0.8), bottomLeft: MaskPoint(x: 0.2, y: 1)
        )
        let resolvedTapered = try ResolvedGeometry(try G(warpMode: .quad(taperedQuad)),
                                                   sourceWidth: 6000, sourceHeight: 4000, applyCrop: false)
        #expect(resolvedTapered.containsCrop(.full))

        // Devin R7: Float origin + extent rounding slightly above 1.0 (e.g., 0.15 + 0.85) must not fail geometric bounds.
        let nativeIdentity = try ResolvedGeometry(.identity, sourceWidth: 6000, sourceHeight: 4000, applyCrop: false)
        #expect(nativeIdentity.containsCrop(try G.CropRect(x: 0.15, y: 0, width: 0.85, height: 1)))
        #expect(nativeIdentity.containsCrop(try G.CropRect(x: 0, y: 0.15, width: 1, height: 0.85)))

        // Devin R5/R7: a crop outside the geometric warped edge must be rejected even if native rounding pulls it inward;
        // reduced preview renders use clampConstrainedEdges to keep full coverage without shifting crop origin or tool geometry.
        let shiftedHalf = try G(perspective: .init(scale: 50, offsetX: -1.8), constrainToImage: true)
        let native7008 = try ResolvedGeometry(shiftedHalf, sourceWidth: 7008, sourceHeight: 4672, applyCrop: false)
        let pastGeometric = try G.CropRect(x: 0.240939, y: 0.4, width: 0.2, height: 0.2)
        let atGeometric = try G.CropRect(x: 0.241, y: 0.4, width: 0.2, height: 0.2)
        #expect(!native7008.containsCrop(pastGeometric))
        #expect(native7008.containsCrop(atGeometric))
        for (w, h) in [(7008, 4672), (4912, 3275), (4840, 3227), (2560, 1707), (1400, 933)] {
            let unsnapped = try ResolvedGeometry(shiftedHalf.settingCrop(atGeometric), sourceWidth: w, sourceHeight: h, applyCrop: true)
            let preview = try ResolvedGeometry(shiftedHalf.settingCrop(atGeometric), sourceWidth: w, sourceHeight: h,
                                               applyCrop: true, clampConstrainedEdges: true)
            #expect(preview.cropOriginX == unsnapped.cropOriginX && preview.cropOriginY == unsnapped.cropOriginY)
            #expect(preview.outputWidth == unsnapped.outputWidth && preview.outputHeight == unsnapped.outputHeight)
            #expect(preview.inverseHomography == unsnapped.inverseHomography && preview.clampEdgeCoverage)
        }
        // Uncropped previews, unconstrained crops, and genuinely overhanging crops never clamp edge coverage.
        #expect(!(try ResolvedGeometry(shiftedHalf.settingCrop(atGeometric), sourceWidth: 1400, sourceHeight: 933,
                                       applyCrop: false, clampConstrainedEdges: true)).clampEdgeCoverage)
        let unconstrained = try G(crop: atGeometric, perspective: .init(scale: 50, offsetX: -1.8), constrainToImage: false)
        #expect(!(try ResolvedGeometry(unconstrained, sourceWidth: 1400, sourceHeight: 933,
                                       applyCrop: true, clampConstrainedEdges: true)).clampEdgeCoverage)
        let overhanging = shiftedHalf.settingCrop(try G.CropRect(x: 0.2, y: 0.4, width: 0.2, height: 0.2))
        #expect(!(try ResolvedGeometry(overhanging, sourceWidth: 1400, sourceHeight: 933,
                                       applyCrop: true, clampConstrainedEdges: true)).clampEdgeCoverage)

        // Minimum-extent clamping in constrainedCrop re-centers inside the warped polygon when feasible.
        let skinny = try G(crop: .init(x: 0.24, y: 0.1, width: 0.05, height: 0.8), aspectLock: .free,
                           perspective: .init(scale: 50), constrainToImage: true)
        let constrainedSkinny = skinny.constrained(sourceWidth: 6000, sourceHeight: 4000)
        let halfScale = try ResolvedGeometry(skinny, sourceWidth: 6000, sourceHeight: 4000, applyCrop: false)
        #expect(halfScale.containsCrop(constrainedSkinny.crop))
    }

    // MARK: In the edit

    @Test func manualAdjustmentsWriteNoGeometryWhenThereIsNone() throws {
        let before = #"{"blacks":0,"contrast":12,"exposureEV":0.5,"highlights":0,"shadows":0,"whites":0}"#
        let decoded = try JSONDecoder().decode(ManualAdjustments.self, from: Data(before.utf8))
        #expect(decoded.geometry == .identity)
        #expect(try json(decoded) == before)
        #expect(try json(ManualAdjustments.identity).contains("geometry") == false)

        let geometry = try G(orientation: G.Orientation(quarterTurns: 3), straighten: -2)
        let edited = decoded.settingGeometry(geometry)
        #expect(try json(edited).contains(#""geometry":{"orientation":{"quarterTurns":3},"straighten":-2}"#))
        #expect(try roundTrip(edited) == edited)
        #expect(try ManualAdjustments(contrast: 12, geometry: geometry).geometry == geometry)
        // The aspect lock alone is kept intent.
        let lockOnly = ManualAdjustments.identity.settingGeometry(try G(aspectLock: .square))
        #expect(!lockOnly.isIdentity)
        #expect(try roundTrip(lockOnly) == lockOnly)
    }

    @Test func geometryIsAPartAndASlider() throws {
        let geometry = try G(straighten: 4)
        let edited = ManualAdjustments.identity.settingGeometry(geometry)
        #expect(edited.heldParts == .geometry)
        #expect(ManualAdjustments.identity.heldParts.isEmpty)
        #expect(ManualAdjustments.Parts.sliders.contains(.geometry))
        #expect(ManualAdjustments.identity.setting(.geometry, from: edited).geometry == geometry)
        #expect(ManualAdjustments.identity.setting(.light, from: edited).geometry == .identity)
        #expect(edited.clearing(.geometry) == .identity)
        #expect(edited.clearing(.light).geometry == geometry)

        let slider = ManualAdjustments.Slider.geometry(.straighten)
        #expect(ManualAdjustments.Slider(name: "straighten") == slider)
        #expect(ManualAdjustments.Slider(name: "offset-x") == .geometry(.offsetX))
        #expect(ManualAdjustments.Slider.allCases.contains(.geometry(.scale)))
        #expect(Set(ManualAdjustments.Slider.allCases.map(\.name)).count == ManualAdjustments.Slider.allCases.count)
        #expect(slider.title == "Straighten" && slider.range == -45...45)
        let moved = try ManualAdjustments.identity.setting(slider, to: -7.5)
        #expect(moved.value(for: slider) == -7.5)
        #expect(moved.geometry.straighten == -7.5)
        #expect(throws: ManualDevelopmentError.self) { try ManualAdjustments.identity.setting(.geometry(.scale), to: 10) }
    }

    @Test func renderIdentityAndVersion() throws {
        let cropped = ManualAdjustments.identity.settingGeometry(G.identity.settingCrop(try G.CropRect(width: 0.5)))
        let manual = try ManualRenderSettings(adjustments: cropped, referenceStops: 0.3)
        #expect(!manual.isIdentity)
        #expect(manual.isFilmIdentity)
        var settings = DevelopSettings(manual: manual)
        #expect(settings.geometry == cropped.geometry)
        // A frame that is only cropped keeps Auto's film version and adds the stage's.
        #expect(RenderGraph.version(for: settings) == RenderGraph.version + "+geometry-" + GeometryStage.version)
        settings.manual = .identity
        #expect(!RenderGraph.version(for: settings).contains("+geometry-"))

        let lockOnly = try ManualRenderSettings(adjustments: ManualAdjustments.identity.settingGeometry(try G(aspectLock: .xpan)),
                                                referenceStops: 0.3)
        #expect(lockOnly.isIdentity)
        #expect(lockOnly.ignoringInactiveLensHue().adjustments.geometry == .identity)
        #expect(!RenderGraph.version(for: DevelopSettings(manual: lockOnly)).contains("+geometry-"))

        let both = try ManualRenderSettings(adjustments: cropped.setting(.contrast, to: 10), referenceStops: 0.3)
        #expect(!both.isFilmIdentity)
        #expect(RenderGraph.version(for: DevelopSettings(manual: both)).contains("+manual-"))
        #expect(RenderGraph.version(for: DevelopSettings(manual: both)).hasSuffix("+geometry-" + GeometryStage.version))
    }

    @Test func aMaskHoldingGeometryIsRefused() throws {
        let gradient = MaskComponent(shape: .linear(.init(full: MaskPoint(x: 0.5, y: 0.2), zero: MaskPoint(x: 0.5, y: 0.6))))
        let adjustments = try ManualAdjustments(exposureEV: 0.5, geometry: G(straighten: 2))
        let mask = Mask(components: [gradient], adjustments: adjustments)
        #expect(throws: MaskError.invalid("a mask's own adjustments hold no masks, no curves, no Presence, no Lens and no Geometry settings")) {
            try MaskSet(masks: [mask])
        }
        // JSON decode refuses a mask with geometry as well.
        let clean = try MaskSet(masks: [Mask(components: [gradient], adjustments: try ManualAdjustments(exposureEV: 0.5))])
        let text = try json(clean)
        let geomJSON = try json(G(straighten: 2))
        let injected = text.replacingOccurrences(of: "\"exposureEV\":0.5", with: "\"exposureEV\":0.5,\"geometry\":\(geomJSON)")
        #expect(injected != text)
        #expect(throws: MaskError.invalid("a mask's own adjustments hold no masks, no curves, no Presence, no Lens and no Geometry settings")) {
            try JSONDecoder().decode(MaskSet.self, from: Data(injected.utf8))
        }
    }
}
