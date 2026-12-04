import ArgentCore
import Foundation

/// The calibrated input level and the first capture's resolved Detail print controls.
/// A target keeps its own decode, optics and output finish.
package struct CommonPrint: Codable, Equatable, Hashable, Sendable {
    static let version = "1"

    let anchor: String
    let stockDigest: String
    let rating: RollControls.RatedAt
    let labBalance: SIMD3<Float>
    let tone: PrintTone
    let inputStops: Float
    package var material: MaterialPrint? = nil

    var isValid: Bool {
        !anchor.isEmpty && !stockDigest.isEmpty && Self.validStops(inputStops)
            && labBalance.indices.allSatisfy { labBalance[$0].isFinite }
    }

    static func validStops(_ stops: Float) -> Bool { stops.isFinite && (-16...16).contains(stops) }
}
