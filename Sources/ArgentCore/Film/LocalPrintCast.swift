/// A second paper filtration for the same stock, relative to the Detail print in `labBalance`.
package struct LocalPrintCast: Codable, Equatable, Hashable, Sendable {
    package static let version = "1"
    static let guideLongSide = 1024

    package let paperStops: SIMD3<Float>

    package init(paperStops: SIMD3<Float>) { self.paperStops = paperStops }

    package var isValid: Bool {
        paperStops != .zero && paperStops.indices.allSatisfy {
            paperStops[$0].isFinite && abs(paperStops[$0]) <= 2
        }
    }

    package static func workingBytes(width: Int, height: Int) -> Int {
        let scale = min(1, Double(guideLongSide) / Double(max(width, height)))
        let guide = AreaResize.size(width: width, height: height, scale: scale)
        return 8 * (width * height + guide.width * guide.height)
    }
}
