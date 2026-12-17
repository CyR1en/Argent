import Darwin
import Foundation

public enum ApplicationSupport {
    public static var folder: URL {
        if ProcessInfo.isRunningTests {
            fatalError("A test asked for Application Support's Argent folder: give it a temporary library of its own")
        }
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return support.appendingPathComponent("Argent", isDirectory: true)
    }
}

extension ProcessInfo {
    /// Whether this process runs tests: XCTest or Swift Testing is loaded, as each test bundle links
    /// both. The app links neither, so there this is false and what reads it does as it always did.
    public static let isRunningTests = NSClassFromString("XCTestCase") != nil
        // RTLD_DEFAULT, which Swift does not import.
        || dlsym(UnsafeMutableRawPointer(bitPattern: -2), "swt_abiv0_getEntryPoint") != nil
}
