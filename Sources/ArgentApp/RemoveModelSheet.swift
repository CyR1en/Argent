import ArgentCore
import ArgentRoll
import Foundation
import SwiftUI

typealias RemoveModelDownload = ModelPackDownload<RemoveModelPack>

extension ModelPackWords {
    static let removeModel = ModelPackWords(
        title: "Remove’s model",
        intro: """
            Remove draws what was behind an object with ObjectClear, a model made by others and built on two more. Argent downloads it once, from Argent's releases on GitHub. \
            It is not part of Argent and not under its licence: by downloading it you accept the terms below.
            """,
        models: [
            Model(name: "ObjectClear", role: "Removes the object, with its shadow and reflections.",
                  terms: "NTU S-Lab License 1.0, © 2025 S-Lab: for non-commercial use only. Jixin Zhao, Zhouxia Wang, Peiqing Yang and Shangchen Zhou. Precise Object and Effect Removal with Adaptive Target-Aware Attention. CVPR 2026."),
            Model(name: "Stable Diffusion XL", role: "What ObjectClear is made from.",
                  terms: "CreativeML Open RAIL++-M License, © 2023 Stability AI. Its use restrictions come with the model: it may not be used to break the law, to harm, deceive, defame or discriminate against people, or for the other uses that licence’s Attachment A lists."),
            Model(name: "CLIP ViT-L/14", role: "Describes the object to ObjectClear.",
                  terms: "MIT License, © 2021 OpenAI."),
        ],
        // The download's condition as a whole: S-Lab's licence asks the first, and the Open RAIL++-M licence that the second is agreed to.
        condition: "This download is offered for non-commercial use only, and by downloading it you agree to the use restrictions above, which the notice under Read the licences gives in full. The full texts are installed beside the model. Converted by Argent to run on this Mac.",
        installed: "Remove’s model is installed. Remove is ready.",
        agreeHelp: "Download the model and install it for Argent only",
        texts: { RemoveModelTexts.all })
}

private enum RemoveModelTexts {
    static let all: [(name: String, text: String)] = {
        guard let resources = Bundle.main.resourceURL else { return [] }
        return MaskModelLicences.removeTexts(in: resources)
    }()
}

struct RemoveModelSheet: View {
    @Environment(RollModel.self) private var model

    var body: some View {
        ModelPackSheet(download: model.removeModel, words: .removeModel, agreesOnReturn: false)
    }
}
