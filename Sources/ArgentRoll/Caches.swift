import Foundation

public enum Caches {
    public static var folder: URL {
        if ProcessInfo.isRunningTests {
            fatalError("A test asked for Caches' Argent folder: give it temporary caches of its own")
        }
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        return caches.appendingPathComponent("Argent", isDirectory: true)
    }
}
