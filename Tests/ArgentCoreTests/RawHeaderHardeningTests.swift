import Foundation
import Testing
@testable import ArgentCore

@Suite struct RawHeaderHardeningTests {
    private func read<T>(_ ifds: [[(UInt16, TIFFBuilder.Value)]], with readFile: (URL) throws -> T) throws -> T {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("argent-raw-header-\(UUID().uuidString).arw")
        defer { try? FileManager.default.removeItem(at: url) }
        try TIFFBuilder(ifds: ifds, chain: [0]).build().write(to: url)
        return try readFile(url)
    }

    private func layout(width: UInt32 = 64, crop: [UInt32], extraTags: [(UInt16, TIFFBuilder.Value)] = []) throws -> ARWLayout {
        try read([
            [(0x014A, .ifdOffset(1))],
            [(0x0100, .long([width])), (0x0101, .long([64])), (0x0103, .short([1])),
             (0x0106, .short([32803])), (0xC620, .long(crop))] + extraTags,
        ], with: ARWLayout.read(from:))
    }

    @Test(arguments: ["5e-1", String(repeating: "9", count: 20)])
    func ignoresInvalidSubseconds(_ subseconds: String) throws {
        let frame = try read([
            [(0x8769, .ifdOffset(1))],
            [(0x9003, .ascii("2023:10:19 16:13:48")), (0x9291, .ascii(subseconds))],
        ], with: ARWFrameInfo.read(from:))
        #expect(frame.captureDate == Date(timeIntervalSince1970: 1_697_732_028))
    }

    @Test func acceptsTheLargestStoredSide() throws {
        let raw = try layout(width: 16_384, crop: [16_384, 64])
        #expect(raw.cropSize == .init(width: 16_384, height: 64))
    }

    @Test func rejectsAStoredSideOverTheLimitEvenWithASmallCrop() {
        #expect(throws: ARWLayout.ReadError.self) { try layout(width: 16_385, crop: [64, 64]) }
    }

    @Test func rejectsACropLargerThanTheStoredImage() {
        #expect(throws: ARWLayout.ReadError.self) { try layout(crop: [65, 64]) }
    }

    @Test func rejectsACropOutsideTheValidArea() {
        #expect(throws: ARWLayout.ReadError.self) {
            try layout(crop: [60, 60], extraTags: [(0xC61F, .long([4, 4])), (0x7038, .long([62, 62]))])
        }
    }

    @Test(arguments: [65_536, 65_537])
    func boundsTheDeclaredASCIIByteCount(_ count: Int) throws {
        let prefix = "ILCE-7M4\0"
        let model = prefix + String(repeating: " ", count: count - prefix.utf8.count - 1)
        let frame = try read([[(0x0110, .ascii(model))]], with: ARWFrameInfo.read(from:))
        #expect(frame.model == (count == 65_536 ? "ILCE-7M4" : ""))
    }
}
