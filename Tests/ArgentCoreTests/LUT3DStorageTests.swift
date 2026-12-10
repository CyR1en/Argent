import Darwin
import Foundation
import Testing
@testable import ArgentCore

/// A `.lut3d` read from a descriptor that ends early says how far it reached, header, payload and trailer together.
@Suite struct LUT3DFileReadTests {
    /// Writes `data` to a fresh file and parses it from its descriptor, told the file is `fileSize` bytes long.
    private func parse(_ data: Data, fileSize: Int) throws -> LUT3D {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("argent-lut-\(UUID().uuidString).lut3d")
        try data.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let fd = open(url.path, O_RDONLY)
        try #require(fd >= 0)
        defer { close(fd) }
        return try LUT3D.parseBinary(fd: fd, fileSize: fileSize, computeDigest: true).lut
    }

    /// A domain table whose trailer is missing: the header and the payload are read whole, then the file ends.
    @Test func aFileEndingAtItsTrailerReportsTheBytesBeforeIt() throws {
        var data = LUT3D.identity(size: 3).binaryData()
        data.replaceSubrange(8..<12, with: withUnsafeBytes(of: UInt32(2).littleEndian) { Data($0) })
        let expected = data.count + 6 * 4
        let error = #expect(throws: LUTError.self) { try parse(data, fileSize: expected) }
        guard case .wrongBinaryLength(let e, let found) = error else {
            Issue.record("\(String(describing: error))")
            return
        }
        #expect(e == expected)
        #expect(found == data.count)
    }

    /// A file cut inside its payload reports the header's bytes and the payload's it held.
    @Test func aFileEndingInItsPayloadReportsAllItHeld() throws {
        let whole = LUT3D.identity(size: 3).binaryData()
        let cut = whole.prefix(whole.count - 10)
        let error = #expect(throws: LUTError.self) { try parse(Data(cut), fileSize: whole.count) }
        guard case .wrongBinaryLength(_, let found) = error else {
            Issue.record("\(String(describing: error))")
            return
        }
        #expect(found == cut.count)
    }
}

/// The CPU samples read the table unchecked, so a table whose `values` no longer hold every node stops the process
/// rather than read past them.
@Suite struct LUT3DShortValuesTests {
    @Test func aWholeTableSamples() {
        let lut = LUT3D.identity(size: 5)
        #expect(lut.sample(encoded: SIMD3(repeating: 1)) == SIMD3(repeating: 1))
        #expect(lut.storedSample(SIMD3(repeating: 1)) == SIMD3(repeating: 1))
    }

    @Test func aShortenedTableStopsTheSample() async {
        await #expect(processExitsWith: .failure) {
            var lut = LUT3D.identity(size: 5)
            lut.values.removeLast(lut.values.count / 2)
            _ = lut.sample(encoded: SIMD3(repeating: 1))
        }
    }

    @Test func aShortenedTableStopsTheStoredSample() async {
        await #expect(processExitsWith: .failure) {
            var lut = LUT3D.identity(size: 5)
            lut.values.removeLast(lut.values.count / 2)
            _ = lut.storedSample(SIMD3(repeating: 1))
        }
    }
}

/// The texture upload's scratch pool keeps the larger of its idle buffer and the one returned, so tables of two sizes
/// taking turns do not leave the larger to allocate each time.
@Suite struct LUT3DScratchPoolTests {
    @Test func theLargerBufferStaysPooled() {
        let pool = LUT3D.TextureScratchPool()
        let small = 33 * 33 * 33 * 4, large = 65 * 65 * 65 * 4
        let first = pool.borrow(count: small)
        pool.release(first.ptr, capacity: first.capacity, pooled: first.pooled)
        let big = pool.borrow(count: large)
        #expect(big.capacity >= large && big.pooled)
        pool.release(big.ptr, capacity: big.capacity, pooled: big.pooled)
        // The large one is lent again, to a large upload and a small one alike.
        let again = pool.borrow(count: large)
        #expect(again.ptr == big.ptr && again.capacity == big.capacity)
        pool.release(again.ptr, capacity: again.capacity, pooled: again.pooled)
        let smallAgain = pool.borrow(count: small)
        #expect(smallAgain.ptr == big.ptr)
        pool.release(smallAgain.ptr, capacity: smallAgain.capacity, pooled: smallAgain.pooled)
        // A smaller buffer returned while the pool holds the larger is let go.
        let extra = UnsafeMutablePointer<Float16>.allocate(capacity: small)
        pool.release(extra, capacity: small, pooled: true)
        let last = pool.borrow(count: large)
        #expect(last.ptr == big.ptr)
        pool.release(last.ptr, capacity: last.capacity, pooled: last.pooled)
    }
}
