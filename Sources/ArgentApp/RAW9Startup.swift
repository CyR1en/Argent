import ArgentCore
import CoreImage
import CoreImage.CIFilterBuiltins
import Foundation

enum RAW9Startup {
    static let systemVersionKey = "raw9PreparationSystemVersion"

    @MainActor
    static func begin(route: DecoderRoute = DecoderChoices.requestedRoute,
                      defaults: UserDefaults = .standard) -> Task<Bool, Never>? {
        guard route == .raw9 else { return nil }
        let os = ProcessInfo.processInfo.operatingSystemVersion
        let version = "\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)"
        guard defaults.string(forKey: systemVersionKey) != version else { return nil }
        defaults.set(version, forKey: systemVersionKey)

        return Task.detached(priority: .utility) { prepareOutputs() }
    }

    static func prepareOutputs() -> Bool {
        autoreleasepool {
            guard let url = Bundle.module.url(forResource: "BlankBayer", withExtension: "dng", subdirectory: "Resources"),
                  let filter = CIRAWFilter(imageURL: url),
                  filter.supportedDecoderVersions.contains(.version9DNG) else { return false }
            filter.decoderVersion = .version9DNG
            // On macOS 27.2.1, scaled and full-size RAW 9 output each have a first-use delay before rendering.
            filter.scaleFactor = 0.5
            guard filter.outputImage != nil, !Task.isCancelled else { return false }
            filter.scaleFactor = 1
            return filter.outputImage != nil
        }
    }
}
