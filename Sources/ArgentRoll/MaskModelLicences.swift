import Foundation

public enum MaskModelLicences {
    public static let removeList = "remove-licences.txt"
    public static let removeFolder = "Remove Model Licences"

    public static func filenames(in list: String) -> [String] {
        list.split(whereSeparator: \.isNewline).map(String.init)
    }

    public static func texts(in resources: URL, list: String = "mask-licences.txt", folder: String = "Model Licences") -> [(name: String, text: String)] {
        guard let list = try? String(contentsOf: resources.appendingPathComponent(list), encoding: .utf8) else { return [] }
        let folder = resources.appendingPathComponent(folder, isDirectory: true)
        return filenames(in: list).compactMap { name in
            (try? String(contentsOf: folder.appendingPathComponent(name), encoding: .utf8)).map { (name, $0) }
        }
    }

    public static func removeTexts(in resources: URL) -> [(name: String, text: String)] {
        texts(in: resources, list: removeList, folder: removeFolder)
    }
}
