import ArgentCore
@testable import ArgentRoll
import CoreGraphics
import simd
import Testing

struct MaterialResidualTests {
    private enum Scenario: String, CaseIterable {
        case darkFace, brightGarment, relight, localRelight, headTurn, samePrint
    }

    @Test(arguments: Scenario.allCases) private func conditionedResidual(_ scenario: Scenario) throws {
        let grid = MaterialGrid(width: 240, height: 160)
        let identity = ResolvedLensCorrection.identity.geometry.digest
        let geometry = MaterialView.Face(bounds: CGRect(x: 72, y: 88, width: 95, height: 60),
                                         contour: [], landmarks: [], yaw: 0, pitch: 0)
        let turned = MaterialView.Face(bounds: geometry.bounds, contour: [], landmarks: [], yaw: 0.65, pitch: 0)
        let layers = (0..<grid.count).map { i -> SIMD4<Float> in
            let p = grid.point(i)
            if p.x > 56, p.x < 185, p.y > 89, p.y < 152 { return SIMD4(0, 1, 0, 0) }
            if p.x > 46, p.x < 192, p.y > 13, p.y < 84 { return SIMD4(0, 0, 1, 0) }
            return SIMD4(1, 0, 0, 0)
        }
        let detail = (0..<grid.count).map { i -> SIMD2<Float> in
            let p = grid.point(i)
            let texture = Float(0.09) * sin(p.x * 0.21 + p.y * 0.29) + 0.1 * cos(p.x * 0.37 - p.y * 0.13)
            return SIMD2(texture, texture)
        }
        let rawA = layers.enumerated().map { index, layer in
            SIMD3(-2.4 + detail[index].x, 0.03 + 0.23 * layer.y - 0.25 * layer.z, 0.02 - 0.10 * layer.y)
        }
        let rawB = rawA.enumerated().map { index, value -> SIMD3<Float> in
            let shift = scenario == .relight || (scenario == .localRelight && layers[index].y > 0) ? Float(0.66) : 0
            return value + SIMD3(shift, 0, 0)
        }
        let a = MaterialView(grid: grid, raw: rawA, detail: detail, layers: layers, face: geometry)
        let b = MaterialView(grid: grid, raw: rawB, detail: detail, layers: layers,
                             face: scenario == .headTurn ? turned : geometry)
        let points: [SceneColorFeatures.Match] = (20..<grid.height - 10).filter { $0.isMultiple(of: 13) }.flatMap { y in
            (15..<grid.width - 10).filter { $0.isMultiple(of: 13) }.map { x in
                let p = SceneColorFeatures.Point(position: SIMD2(Float(x), Float(y)))
                return SceneColorFeatures.Match(a: p, b: p)
            }
        }
        let link = try #require(MaterialRegistration.match(a, b, features: points, surfaces: [], stopped: { false }))
        let printA = layers.enumerated().map { i, layer in
            SIMD3(51 + 0.5 * detail[i].x - 11 * layer.y + 6 * layer.z, 8 + 9 * layer.y, 7 + 27 * layer.z)
        }
        let printB = printA.enumerated().map { i, color in
            let layer = layers[i]
            let face = [.darkFace, .headTurn, .relight, .localRelight].contains(scenario) ? layer.y * -8 : 0
            let cloth = scenario == .brightGarment ? layer.z * 7 : 0
            return color + SIMD3(face + cloth, cloth / 2, 0)
        }
        let (field, audit) = MaterialResidual.fit(a, b, printA: printA, printB: printB, direct: link,
                                                   via: nil, expected: 0, camera: 0,
                                                   lensDigest: identity, stopped: { false })
        print("MATERIAL SYNTHETIC \(scenario.rawValue): \(audit)")
        switch scenario {
        case .darkFace, .brightGarment:
            #expect(field != nil)
            let layer = scenario == .darkFace ? "face" : "clothing"
            let check = try #require(audit.support.first { $0.layer == layer })
            #expect(check.auditPixels > 100)
            #expect(try #require(check.errorAfter) < 0.2 * #require(check.errorBefore))
            let light = try #require(check.medianApplied).x
            #expect(scenario == .darkFace ? light > 6 : light < -5.5)
            #expect(audit.support.filter { $0.layer != layer }.allSatisfy { $0.knots == 0 })
        case .relight:
            #expect(field == nil && audit.status == "illumination-conflict")
        case .localRelight, .headTurn, .samePrint:
            #expect(field == nil)
        }
    }
}
