import Darwin
import Foundation
import Testing
@testable import ArgentCore

@Suite struct StockLoadFailureTests {
    private func remove(_ directory: URL) {
        for name in (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? [] {
            chmod(directory.appendingPathComponent(name).path, 0o644)
        }
        try? FileManager.default.removeItem(at: directory)
    }

    @Test(arguments: ["99999999999999999999", "9223372036854775808", "18446744073709551616"])
    func aSchemaPastAnIntIsAnUnreadableManifest(schema: String) throws {
        let directory = try ToyStock.write()
        defer { remove(directory) }
        try Data(#"{"schema": \#(schema), "id": "toy", "displayName": "Toy"}"#.utf8)
            .write(to: directory.appendingPathComponent(Stock.manifestName))
        let error = #expect(throws: StockError.self) { try Stock.load(from: directory) }
        guard case .unreadableManifest = error else {
            Issue.record("\(String(describing: error))")
            return
        }
    }

    @Test(.enabled(if: getuid() != 0))
    func aBinaryThatCannotBeOpenedFailsTheLoad() throws {
        let directory = try ToyStock.write(size: 9, binary: true)
        defer { remove(directory) }
        chmod(directory.appendingPathComponent("print.lut3d").path, 0)
        let error = #expect(throws: StockError.self) { try Stock.load(from: directory) }
        guard case .unreadableBinary(let file, let reason) = error else {
            Issue.record("\(String(describing: error))")
            return
        }
        #expect(file == "print.lut3d")
        #expect(reason.hasPrefix("Error Domain=NSPOSIXErrorDomain Code=13 "), "\(reason)")
    }

    /// A FIFO where the binary would be is not a regular file, so the cube is read and the FIFO never opened:
    /// opening it would wait for a writer.
    @Test func aBinaryThatIsAFIFOIsPassedOverForTheCube() throws {
        let directory = try ToyStock.write(size: 9, binary: true)
        defer { remove(directory) }
        let fifo = directory.appendingPathComponent("print.lut3d")
        try FileManager.default.removeItem(at: fifo)
        try #require(mkfifo(fifo.path, 0o644) == 0)

        final class Outcome: @unchecked Sendable {
            let lock = NSLock()
            var result: Result<Stock, Error>?
        }
        let outcome = Outcome()
        let done = DispatchSemaphore(value: 0)
        // A thread of its own: with the whole suite running, a block on a shared queue can wait longer than the
        // timeout to start, and read as a load that waited.
        Thread {
            let result = Result { try Stock.load(from: directory) }
            outcome.lock.withLock { outcome.result = result }
            done.signal()
        }.start()
        if done.wait(timeout: .now() + 30) == .timedOut {
            let writer = open(fifo.path, O_WRONLY | O_NONBLOCK)
            if writer >= 0 { close(writer) }
            _ = done.wait(timeout: .now() + 30)
            Issue.record("the load opened the FIFO and waited for a writer")
            return
        }
        let stock = try #require(outcome.lock.withLock { outcome.result }).get()
        let cubeOnly = try ToyStock.write(size: 9)
        defer { remove(cubeOnly) }
        let fromCube = try Stock.load(from: cubeOnly)
        #expect(stock.print.values == fromCube.print.values)
    }

    private func loadWithoutWaiting(_ directory: URL, fifo: URL) -> Result<Stock, Error>? {
        final class Outcome: @unchecked Sendable {
            let lock = NSLock()
            var result: Result<Stock, Error>?
        }
        let outcome = Outcome()
        let done = DispatchSemaphore(value: 0)
        Thread {
            let result = Result { try Stock.load(from: directory) }
            outcome.lock.withLock { outcome.result = result }
            done.signal()
        }.start()
        guard done.wait(timeout: .now() + 30) == .timedOut else { return outcome.lock.withLock { outcome.result } }
        let writer = open(fifo.path, O_WRONLY | O_NONBLOCK)
        if writer >= 0 { close(writer) }
        _ = done.wait(timeout: .now() + 30)
        return nil
    }

    @Test func aCubeThatIsAFIFOIsRefusedWithoutWaiting() throws {
        let directory = try ToyStock.write(size: 9)
        defer { remove(directory) }
        let fifo = directory.appendingPathComponent("print.cube")
        try FileManager.default.removeItem(at: fifo)
        try #require(mkfifo(fifo.path, 0o644) == 0)

        guard let alone = loadWithoutWaiting(directory, fifo: fifo) else {
            Issue.record("the load opened the print's FIFO and waited for a writer")
            return
        }
        let error = #expect(throws: StockError.self) { try alone.get() }
        guard case .badValue(let what) = error else {
            Issue.record("\(String(describing: error))")
            return
        }
        #expect(what == "print.cube must be a regular file inside the stock folder")

        try Data("not a cube".utf8).write(to: directory.appendingPathComponent("negative.cube"))
        guard let both = loadWithoutWaiting(directory, fifo: fifo) else {
            Issue.record("the load waited on the print's FIFO before giving the negative's error")
            return
        }
        let negative = #expect(throws: StockError.self) { try both.get() }
        guard case .unreadableCube(let file, _) = negative else {
            Issue.record("\(String(describing: negative))")
            return
        }
        #expect(file == "negative.cube")
    }

    /// A plain file name is one `URL` keeps as its last component: one opening on U+FEFF, or one of the doubled
    /// Tibetan vowel signs `URL` normalizes, is not, so a manifest naming one is refused.
    @Test func aNameURLChangesIsNotPlain() throws {
        for name in ["\u{FEFF}print.lut3d", "\u{FEFF}", "\u{F73}\u{F73}", "\u{F75}\u{F75}", "\u{F81}\u{F81}"] {
            #expect(!Stock.isPlainFileName(name), "\(name.unicodeScalars.map { String($0.value, radix: 16) })")
        }
        for name in ["print.lut3d", "a b", "~", "é", "e\u{301}", "\u{F73}"] { #expect(Stock.isPlainFileName(name), "\(name)") }

        var manifest = ToyStock.manifest()
        var print = manifest["print"] as! [String: Any]
        print["binary"] = "\u{FEFF}print.lut3d"
        manifest["print"] = print
        let directory = try ToyStock.write(manifest: manifest, binary: true)
        defer { remove(directory) }
        let error = #expect(throws: StockError.self) { try Stock.load(from: directory) }
        guard case .badValue(let what) = error else {
            Issue.record("\(String(describing: error))")
            return
        }
        #expect(what == "\u{FEFF}print.lut3d is not a plain file name")
    }

    private static let portra800 = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appendingPathComponent("build/stocks/kodak-portra-800")
    private static var hasPortra800: Bool {
        FileManager.default.fileExists(atPath: portra800.appendingPathComponent(Stock.manifestName).path)
    }

    private func loadPortra800(cut: [String], edit: (inout [String: Any]) -> Void) throws -> Error? {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("argent-stock-faults-\(UUID().uuidString)")
        try FileManager.default.copyItem(at: Self.portra800, to: directory)
        defer { remove(directory) }
        let manifestURL = directory.appendingPathComponent(Stock.manifestName)
        var manifest = try JSONSerialization.jsonObject(with: Data(contentsOf: manifestURL)) as! [String: Any]
        edit(&manifest)
        try FileManager.default.removeItem(at: manifestURL)
        try JSONSerialization.data(withJSONObject: manifest).write(to: manifestURL)
        for name in cut {
            let url = directory.appendingPathComponent(name)
            let data = try Data(contentsOf: url)
            try FileManager.default.removeItem(at: url)
            try data.prefix(data.count / 2).write(to: url)
        }
        do {
            _ = try Stock.load(from: directory)
            return nil
        } catch {
            return error
        }
    }

    private func setVariant(_ manifest: inout [String: Any], _ list: String, _ index: Int, _ key: String, _ value: Any) {
        var variants = manifest[list] as! [[String: Any]]
        variants[index][key] = value
        manifest[list] = variants
    }

    private func assetMismatch(_ error: Error?) -> String? {
        if case .assetMismatch(let file, _)? = error as? StockError { return file }
        return nil
    }

    @Test(.enabled(if: StockLoadFailureTests.hasPortra800))
    func reportsTheFirstOfSeveralFaultsInTheOrderTheyWereAlwaysMet() throws {
        let badJacobian = [[65.0, 0, 0], [0, -2.48, 0], [0, 0, -2.47]]
        #expect(assetMismatch(try loadPortra800(cut: ["print-push-1.lut3d"]) {
            setVariant(&$0, "printVariants", 1, "exposureJacobian", badJacobian)
        }) == "print-push-1.lut3d")
        #expect(assetMismatch(try loadPortra800(cut: ["negative-push-2.lut3d"]) {
            setVariant(&$0, "processVariants", 1, "exposureJacobian", badJacobian)
        }) == "negative-push-2.lut3d")
        #expect(assetMismatch(try loadPortra800(cut: ["negative-push-2.lut3d"]) {
            var variants = $0["processVariants"] as! [[String: Any]]
            var grain = variants[1]["grain"] as! [String: Any]
            var amounts = grain["amounts"] as! [[Double]]
            amounts[30][0] = 10
            grain["amounts"] = amounts
            variants[1]["grain"] = grain
            $0["processVariants"] = variants
        }) == "negative-push-2.lut3d")
        #expect(assetMismatch(try loadPortra800(cut: ["print.lut3d"]) { $0["canisterColor"] = [2.0, 0, 0] }) == "print.lut3d")
        let densityRange = try loadPortra800(cut: ["negative-push-1.lut3d"]) {
            setVariant(&$0, "processVariants", 0, "densityRange", -1.0)
        }
        guard case .badValue(let what)? = densityRange as? StockError else {
            Issue.record("\(String(describing: densityRange))")
            return
        }
        #expect(what == "process variant 'push-1' densityRange must be positive")
        #expect(assetMismatch(try loadPortra800(cut: ["print-kodak-endura-premier.lut3d", "print.lut3d", "negative-push-2.lut3d"]) { _ in })
                == "negative-push-2.lut3d")
    }
}
