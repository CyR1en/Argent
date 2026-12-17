import Foundation

public struct Card: Sendable, Equatable, Identifiable {
    public let volume: URL
    public let name: String
    public let rawCount: Int?

    public var id: URL { volume }

    public init(volume: URL, name: String, rawCount: Int?) {
        self.volume = volume
        self.name = name
        self.rawCount = rawCount
    }
}

public enum CardScanner {
    /// Whether `name` is a DCF folder under DCIM: three digits from 100 to 999 and five more
    /// characters. Sony's standard form is `100MSDCF`; its date form is `10021006`.
    public static func isDCFFolder(_ name: String) -> Bool {
        let characters = Array(name)
        guard characters.count == 8, let number = Int(String(characters[0..<3])) else { return false }
        return (100...999).contains(number)
    }

    public static func card(on volume: URL, name: String? = nil) -> Card? {
        let fileManager = FileManager.default
        let dcim = volume.appendingPathComponent("DCIM", isDirectory: true)
        let shown = name ?? (try? volume.resourceValues(forKeys: [.volumeLocalizedNameKey]).volumeLocalizedName)
            ?? volume.lastPathComponent
        guard let folders = try? fileManager.contentsOfDirectory(at: dcim, includingPropertiesForKeys: [.isDirectoryKey],
                                                                 options: [.skipsHiddenFiles])
        else {
            // Seeing the folder needs no consent; listing it does (measured, the research's section 4).
            var isDirectory: ObjCBool = false
            guard fileManager.fileExists(atPath: dcim.path, isDirectory: &isDirectory), isDirectory.boolValue else { return nil }
            return Card(volume: volume, name: shown, rawCount: nil)
        }
        var count = 0
        for folder in folders where isDCFFolder(folder.lastPathComponent) {
            guard (try? folder.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { continue }
            guard let files = try? fileManager.contentsOfDirectory(atPath: folder.path) else {
                return Card(volume: volume, name: shown, rawCount: nil)
            }
            count += files.filter { !$0.hasPrefix(".") && ($0 as NSString).pathExtension.lowercased() == "arw" }.count
        }
        guard count > 0 else { return nil }
        return Card(volume: volume, name: shown, rawCount: count)
    }

    public static func isCardLike(_ volume: URL) -> Bool {
        let keys: Set<URLResourceKey> = [.volumeIsRemovableKey, .volumeIsEjectableKey, .volumeIsRootFileSystemKey,
                                         .volumeIsLocalKey]
        guard let values = try? volume.resourceValues(forKeys: keys) else { return false }
        if values.volumeIsRootFileSystem == true || values.volumeIsLocal == false { return false }
        return values.volumeIsRemovable == true || values.volumeIsEjectable == true
    }

    public static func mountedCards() -> [Card] {
        let volumes = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: nil,
                                                            options: [.skipHiddenVolumes]) ?? []
        return volumes.filter(isCardLike).compactMap { card(on: $0) }
    }
}
