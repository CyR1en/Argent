import AppKit
import os
import SwiftUI

enum Palette {
    static let gray18 = Color(.sRGB, red: 0.467, green: 0.467, blue: 0.467)
}

enum Metrics {
    static let thumbnailWidths: [CGFloat] = [120, 168, 240, 336]
    static let cornerRadius: CGFloat = 3

    static func pixelSize(forWidth width: CGFloat, scale: CGFloat) -> Int {
        let pixels = Int((width * scale).rounded(.up))
        return max(64, (pixels + 63) / 64 * 64)
    }
}

enum Motion {
    static let stateChange = Animation.easeOut(duration: 0.2)
    static let filmArrives = Animation.easeOut(duration: 0.4)
}

enum DisplayFace {
    static let family = "Hanken Grotesk"
    private static let log = Logger(subsystem: "camera.argent.Argent", category: "type")

    static func register() {
        guard let url = Bundle.module.url(forResource: "HankenGrotesk-Variable", withExtension: "ttf",
                                          subdirectory: "Resources/Fonts")
        else {
            log.error("display face missing from the bundle")
            return
        }
        var error: Unmanaged<CFError>?
        if !CTFontManagerRegisterFontsForURL(url as CFURL, .process, &error) {
            log.error("display face not registered: \(String(describing: error?.takeRetainedValue()), privacy: .public)")
        }
    }

    static func font(size: CGFloat, face: String = "Regular") -> Font {
        let descriptor = NSFontDescriptor(fontAttributes: [.family: family, .face: face])
        if let font = NSFont(descriptor: descriptor, size: size), font.familyName == family {
            return Font(font)
        }
        let weight: Font.Weight = face == "SemiBold" ? .semibold : face == "Medium" ? .medium : .regular
        return .system(size: size, weight: weight)
    }
}
