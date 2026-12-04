import ArgentCore
import Foundation

public struct AgentFixtureRoll: Sendable {
    public let root: URL
    public var roll: URL { root.appendingPathComponent("Roll", isDirectory: true) }
    public var duplicateNamesRoll: URL { root.appendingPathComponent("Duplicate Names", isDirectory: true) }
    public var stocks: URL { root.appendingPathComponent("Stocks", isDirectory: true) }
    public var library: URL { root.appendingPathComponent("Library", isDirectory: true) }
    public var previews: URL { root.appendingPathComponent("Linear Previews", isDirectory: true) }
    public var bookmarks: URL { root.appendingPathComponent("bookmarks.json") }
    public var presets: URL { root.appendingPathComponent("Presets", isDirectory: true) }
    public var userStocks: URL { root.appendingPathComponent("User Stocks", isDirectory: true) }

    public static func make() throws -> Self {
        let files = FileManager.default
        let fixture = Self(root: files.temporaryDirectory.appendingPathComponent("argent-agent-\(UUID().uuidString)"))
        try files.createDirectory(at: fixture.root, withIntermediateDirectories: false)
        do {
            try files.createDirectory(at: fixture.roll, withIntermediateDirectories: false)
            for index in 0..<8 {
                let name = String(format: "DSC%05d.ARW", 8 - index)
                let captured = String(format: "2026:10:21 10:00:%02d", 5 * index)
                try rawHeader(captured: captured).write(to: fixture.roll.appendingPathComponent(name))
            }
            let duplicate = rawHeader(captured: "2026:10:21 10:00:00")
            for name in ["100MSDCF", "101MSDCF"] {
                let folder = fixture.duplicateNamesRoll.appendingPathComponent(name, isDirectory: true)
                try files.createDirectory(at: folder, withIntermediateDirectories: true)
                try duplicate.write(to: folder.appendingPathComponent("DSC00001.ARW"))
            }
            try writeToyStock(in: fixture.stocks)
            return fixture
        } catch {
            try? files.removeItem(at: fixture.root)
            throw error
        }
    }

    public func remove() throws {
        try FileManager.default.removeItem(at: root)
    }

    private static func rawHeader(captured: String) -> Data {
        func u16(_ value: Int) -> [UInt8] { [UInt8(value & 255), UInt8(value >> 8 & 255)] }
        func u32(_ value: Int) -> [UInt8] { (0..<4).map { UInt8(value >> (8 * $0) & 255) } }
        func entry(_ tag: Int, _ type: Int, _ count: Int, _ value: [UInt8]) -> [UInt8] {
            u16(tag) + u16(type) + u32(count) + value + [UInt8](repeating: 0, count: 4 - value.count)
        }
        let exif = 8 + 2 + 12 + 4, data = exif + 2 + 5 * 12 + 4
        let shutter = data, aperture = data + 8, date = data + 16
        let text = Array((captured + "\0").utf8)
        var bytes: [UInt8] = [0x49, 0x49] + u16(42) + u32(8)
        bytes += u16(1) + entry(0x8769, 4, 1, u32(exif)) + u32(0)
        bytes += u16(5) + entry(0x829A, 5, 1, u32(shutter)) + entry(0x829D, 5, 1, u32(aperture))
        bytes += entry(0x8827, 3, 1, u16(400)) + entry(0x9003, 2, text.count, u32(date))
        bytes += entry(0x9209, 3, 1, u16(0)) + u32(0)
        bytes += u32(1) + u32(250) + u32(28) + u32(10) + text
        return Data(bytes)
    }

    private static func writeToyStock(in stocks: URL) throws {
        let folder = stocks.appendingPathComponent("toy", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let lut = LUT3D.identity(size: 2).binaryData()
        try lut.write(to: folder.appendingPathComponent("negative.lut3d"))
        try lut.write(to: folder.appendingPathComponent("print.lut3d"))
        let manifest: [String: Any] = [
            "schema": 2, "id": "toy", "displayName": "Toy", "status": "synthetic", "boxSpeed": 400, "densityRange": 2.5,
            "negative": ["file": "negative.cube", "binary": "negative.lut3d", "size": 2,
                         "logEncoding": ["stopsBelowMidGray": 8, "stopsAboveMidGray": 5, "midGray": 0.18]],
            "print": ["file": "print.cube", "binary": "print.lut3d", "size": 2, "exposurePerUnit": [0.8, 0.8, 0.8]],
        ]
        try JSONSerialization.data(withJSONObject: manifest).write(to: folder.appendingPathComponent(Stock.manifestName))
    }
}
