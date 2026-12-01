import Foundation

/// The licence texts a pack's screen shows before its download, as the app carries them: a list of file names, one a line, in
/// reading order, and a folder of those files, both copied into the bundle's resources by `scripts/build-app.sh`. The mask
/// models' are `mask-licences.txt` and `Model Licences`; Remove's model's are `remove-licences.txt` and `Remove Model Licences`.
public enum MaskModelLicences {
    /// Remove's model's list and folder in the bundle's resources.
    public static let removeList = "remove-licences.txt"
    public static let removeFolder = "Remove Model Licences"

    public static func filenames(in list: String) -> [String] {
        list.split(whereSeparator: \.isNewline).map(String.init)
    }

    /// The texts `list` names, in its order, from `folder`: the mask models' by default.
    public static func texts(in resources: URL, list: String = "mask-licences.txt", folder: String = "Model Licences") -> [(name: String, text: String)] {
        guard let list = try? String(contentsOf: resources.appendingPathComponent(list), encoding: .utf8) else { return [] }
        let folder = resources.appendingPathComponent(folder, isDirectory: true)
        return filenames(in: list).compactMap { name in
            (try? String(contentsOf: folder.appendingPathComponent(name), encoding: .utf8)).map { (name, $0) }
        }
    }

    /// Remove's model's texts.
    public static func removeTexts(in resources: URL) -> [(name: String, text: String)] {
        texts(in: resources, list: removeList, folder: removeFolder)
    }
}
