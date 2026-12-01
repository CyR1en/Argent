/// Remove's model's archive this build installs (`RemoveModelPack.current`), as the parts it is uploaded in. Written by
/// `PIN=1 scripts/build-remove-model.zsh`; the files the owner uploads to the release are the ones these name.
enum RemoveModelPackPins {
    static let parts: [(bytes: Int64, sha256: String)] = [
        (bytes: 1900000000, sha256: "98b6eb77e59eb80d91de3d4033f5e012da92ea16a4bfeece1cad4cf807632285"),
        (bytes: 1900000000, sha256: "9303446c297ff033aa7b97c184a268be5aa22da8389adda825e55ef62f59d8a7"),
        (bytes: 1705184626, sha256: "109de91ae35d168642e910dbcce843faa89eecd14f82b7a81311ffddaa030a9c"),
    ]
    static let installedBytes: Int64 = 5939703808
}
