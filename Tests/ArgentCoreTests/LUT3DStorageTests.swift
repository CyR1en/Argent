import Darwin
import Foundation
import Testing
@testable import ArgentCore

@Suite struct LUT3DFileReadTests {
    private func parse(_ data: Data, fileSize: Int) throws -> LUT3D {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("argent-lut-\(UUID().uuidString).lut3d")
        try data.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let fd = open(url.path, O_RDONLY)
        try #require(fd >= 0)
        defer { close(fd) }
        return try LUT3D.parseBinary(fd: fd, fileSize: fileSize, computeDigest: true).lut
    }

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

@Suite struct LUT3DScratchPoolTests {
    @Test func theLargerBufferStaysPooled() {
        let pool = LUT3D.TextureScratchPool()
        let small = 33 * 33 * 33 * 4, large = 65 * 65 * 65 * 4
        let first = pool.borrow(count: small)
        pool.release(first.ptr, capacity: first.capacity, pooled: first.pooled)
        let big = pool.borrow(count: large)
        #expect(big.capacity >= large && big.pooled)
        pool.release(big.ptr, capacity: big.capacity, pooled: big.pooled)
        let again = pool.borrow(count: large)
        #expect(again.ptr == big.ptr && again.capacity == big.capacity)
        pool.release(again.ptr, capacity: again.capacity, pooled: again.pooled)
        let smallAgain = pool.borrow(count: small)
        #expect(smallAgain.ptr == big.ptr)
        pool.release(smallAgain.ptr, capacity: smallAgain.capacity, pooled: smallAgain.pooled)
        let extra = UnsafeMutablePointer<Float16>.allocate(capacity: small)
        pool.release(extra, capacity: small, pooled: true)
        let last = pool.borrow(count: large)
        #expect(last.ptr == big.ptr)
        pool.release(last.ptr, capacity: last.capacity, pooled: last.pooled)
    }
}
