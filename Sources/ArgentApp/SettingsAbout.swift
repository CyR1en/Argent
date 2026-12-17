import AppKit
import SwiftUI

enum About {
    struct Link: Identifiable, Sendable {
        let title: String
        let note: String
        let url: URL

        var id: String { title }
    }

    static let tagline = "A digital roll. A film finish."

    static let summary = """
        Argent turns a folder of RAW files into a roll of finished film-look images. Choose a stock, let Auto find the \
        print exposure and lab balance, and refine only the frames that need it. Every frame passes through a modelled \
        colour negative and print, and all of it is developed on your Mac.
        """

    static let statusNote = """
        Most stocks are based on Kodak and Fujifilm datasheets. ColorPlus 200 uses Gold 200 as a proxy; \
        Tungsten 800 uses CineStill's published C-41 curves with proxy spectra. \
        Portra Natural reduces Portra 160's coupling for gentler skin colour. None is fitted to lab scans.
        """

    static let modelsNote = """
        Built with DINOv3. Subject, Background and Sky use models made by others, under their own licences; Argent shows the mask models' licences before they download.
        """

    static let supportNote = "Argent is free and open source. If it has earned a place in your work, a donation helps keep it developed."

    static let repository = URL(string: "https://github.com/CyR1en/Argent")!

    static let donation: URL? = URL(string: "https://buy.stripe.com/00w6oGfBA77b0qU6JkeQM02")

    static let links = [
        Link(title: "Source code", note: "github.com/CyR1en/Argent", url: repository),
        Link(title: "Release notes", note: "What changed in each version", url: repository.appending(path: "releases")),
        Link(title: "Report a problem", note: "Open an issue on GitHub", url: repository.appending(path: "issues")),
        Link(title: "Acknowledgements", note: "Licences and third-party notices", url: repository.appending(path: "blob/main/NOTICE")),
    ]

    static func versionText(info: [String: Any]? = Bundle.main.infoDictionary) -> String {
        var text = shortVersionText(info: info)
        let build = info?["CFBundleVersion"] as? String
        let channel = info?["ArgentChannel"] as? String
        let commit = info?["ArgentCommit"] as? String
        var detail = [build].compactMap(\.self)
        if channel != "release", let commit { detail.append(commit) }
        if !detail.isEmpty { text += " (\(detail.joined(separator: " · ")))" }
        return text
    }

    static func shortVersionText(info: [String: Any]? = Bundle.main.infoDictionary) -> String {
        let short = info?["ArgentVersion"] as? String
            ?? info?["CFBundleShortVersionString"] as? String ?? "development"
        let channel = info?["ArgentChannel"] as? String
        var text = "Version \(short)"
        if let channel, channel != "release" { text += " \(channel)" }
        return text
    }
}

/// Settings' About pane, in place of the About window: the icon and the name in the display face over the version, a
/// photograph, what Argent is, where to support it, the project's pages, and the stocks' and the models' notices. The DINOv3
/// License asks for "Built with DINOv3" where a product built with it is described (Subject's S3OD and EoMT, Sky's EoMT).
struct SettingsAbout: View {
    static let photograph = bundledProofPhotograph("AboutBand", subdirectory: "Resources")
    private static let measure: CGFloat = 540

    @Environment(RollModel.self) private var model
    @Environment(\.openURL) private var openURL
    @State private var isVersionHovered = false
    @State private var hasCopiedVersion = false
    @State private var copyReset: Task<Void, Never>?

    private var version: String { About.versionText() }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            identity
            photograph
                .padding(.top, 18)
            Text(verbatim: About.tagline)
                .font(Graphite.Typeface.sectionTitle)
                .foregroundStyle(Graphite.text)
                .padding(.top, 20)
            Text(verbatim: About.summary)
                .font(Graphite.Typeface.body)
                .lineSpacing(4)
                .foregroundStyle(Graphite.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: Self.measure, alignment: .leading)
                .padding(.top, 6)
            if let donation = About.donation {
                support(donation)
                    .padding(.top, 18)
            }
            links
                .padding(.top, About.donation == nil ? 18 : Graphite.Metric.m)
            VStack(alignment: .leading, spacing: Graphite.Metric.s) {
                notice("Film stocks", About.statusNote)
                notice("Models", About.modelsNote)
            }
            .padding(.top, Graphite.Metric.l)
        }
    }

    private var identity: some View {
        HStack(spacing: Graphite.Metric.m) {
            // The icon's picture stops short of its image's edges, as every app icon's does: drawn a little out, it lines up
            // with the column.
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .interpolation(.high)
                .frame(width: 62, height: 62)
                .padding(-5)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: "Argent")
                    .font(DisplayFace.font(size: 32, face: "Medium"))
                    .foregroundStyle(Graphite.text)
                    .accessibilityAddTraits(.isHeader)
                Button(action: copyVersion) {
                    HStack(spacing: 5) {
                        Text(verbatim: hasCopiedVersion ? "Copied" : version)
                            .font(Graphite.Typeface.small.monospacedDigit())
                        Image(systemName: hasCopiedVersion ? "checkmark" : "doc.on.doc")
                            .font(.system(size: 10))
                            .opacity(isVersionHovered || hasCopiedVersion ? 1 : 0)
                    }
                    .foregroundStyle(isVersionHovered || hasCopiedVersion ? Graphite.text : Graphite.secondaryText)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .onHover { isVersionHovered = $0 }
                .help("Copy the version")
                .accessibilityLabel(version)
                .accessibilityHint("Copies the version")
            }
        }
        .padding(.trailing, 40)
    }

    private func copyVersion() {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        guard pasteboard.setString(version, forType: .string) else { return }
        hasCopiedVersion = true
        model.announce("Copied \(version)")
        copyReset?.cancel()
        copyReset = Task {
            try? await Task.sleep(for: .seconds(1.4))
            if !Task.isCancelled { hasCopiedVersion = false }
        }
    }

    @ViewBuilder private var photograph: some View {
        if let image = Self.photograph {
            let shape = RoundedRectangle(cornerRadius: Graphite.Metric.m, style: .continuous)
            Image(decorative: image, scale: 2)
                .resizable()
                .aspectRatio(CGFloat(image.width) / CGFloat(image.height), contentMode: .fit)
                .clipShape(shape)
                .overlay { shape.strokeBorder(Graphite.border, lineWidth: 1) }
                .shadow(color: Graphite.shadow.opacity(0.4), radius: 8, y: 4)
                .accessibilityElement()
                .accessibilityLabel("A black-and-white print of snowy mountains, with a strip of orange colour negative across it")
                .accessibilityAddTraits(.isImage)
        }
    }

    private func support(_ donation: URL) -> some View {
        let tile = RoundedRectangle(cornerRadius: 9, style: .continuous)
        let negative = LinearGradient(colors: [Color(red: 0.949, green: 0.698, blue: 0.478), Color(red: 0.769, green: 0.404, blue: 0.180)],
                                      startPoint: .top, endPoint: .bottom)
        return HStack(spacing: 14) {
            Image(systemName: "heart.fill")
                .font(.system(size: 15))
                .foregroundStyle(negative)
                .frame(width: 34, height: 34)
                .background(Graphite.ink(0.06), in: tile)
                .overlay { tile.strokeBorder(Graphite.border, lineWidth: 1) }
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text("Support Argent")
                    .font(Graphite.Typeface.row)
                    .foregroundStyle(Graphite.text)
                Text(verbatim: About.supportNote)
                    .font(Graphite.Typeface.small)
                    .foregroundStyle(Graphite.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Button { openURL(donation) } label: {
                HStack(spacing: 5) {
                    Text("Donate")
                    Image(systemName: "arrow.up.right")
                        .font(.system(size: 10, weight: .medium))
                        .accessibilityHidden(true)
                }
            }
            .buttonStyle(.graphite(.secondary))
            .fixedSize()
            .help("Opens \(donation.host() ?? "the donation page") in your browser")
            .accessibilityHint("Opens the donation page in your browser")
        }
        .padding(.horizontal, Graphite.Metric.inspectorPadding)
        .padding(.vertical, Graphite.Metric.m)
        .frame(minHeight: 62)
        .graphiteCard(cornerRadius: Graphite.Metric.m)
    }

    private var links: some View {
        let rows = stride(from: 0, to: About.links.count, by: 2).map { Array(About.links[$0..<min($0 + 2, About.links.count)]) }
        return VStack(spacing: 0) {
            ForEach(Array(rows.enumerated()), id: \.offset) { index, row in
                if index > 0 { SectionDivider() }
                HStack(spacing: 0) {
                    ForEach(Array(row.enumerated()), id: \.element.id) { column, link in
                        if column > 0 { Graphite.hairline.frame(width: 1).accessibilityHidden(true) }
                        AboutLinkCell(link: link)
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
            }
        }
        .graphiteCard(cornerRadius: Graphite.Metric.m)
    }

    private func notice(_ title: String, _ words: String) -> some View {
        Text("\(Text(verbatim: title).fontWeight(.semibold).foregroundStyle(Graphite.secondaryText))  \(Text(verbatim: words))")
            .font(Graphite.Typeface.caption)
            .lineSpacing(3)
            .foregroundStyle(Graphite.tertiaryText)
            .fixedSize(horizontal: false, vertical: true)
    }
}

private struct AboutLinkCell: View {
    let link: About.Link
    @Environment(\.openURL) private var openURL
    @State private var isHovered = false

    var body: some View {
        Button { openURL(link.url) } label: {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: link.title)
                        .font(Graphite.Typeface.label)
                        .foregroundStyle(Graphite.text)
                    Text(verbatim: link.note)
                        .font(Graphite.Typeface.caption)
                        .foregroundStyle(Graphite.secondaryText)
                }
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: "arrow.up.right")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(Graphite.secondaryText)
                    .accessibilityHidden(true)
            }
            .padding(.leading, Graphite.Metric.inspectorPadding)
            .padding(.trailing, Graphite.Metric.l)
            .frame(minHeight: 56)
            .background(isHovered ? Graphite.hoverFill : .clear)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help(link.url.absoluteString)
        .accessibilityLabel(link.title)
        .accessibilityHint("\(link.note). Opens in your browser")
    }
}
