import ArgentCore
import ArgentRoll
import Foundation
import SwiftUI

/// The mask models' download: shown from a Sky, Subject or Background tile while its models are not here, it says what they are and under which terms,
/// and downloads them only when the user agrees (`MaskModelPack`). The models are not Argent's and not under its licence: the screen is where their
/// terms are shown, as the licences ask and the owner chose (2026-11-20; Sky's model with them since 2026-11-24). Its state and its screen are every
/// pack's (`ModelPackDownload`, `ModelPackSheet`); its words are below.
typealias MaskModelsDownload = ModelPackDownload<MaskModelPack>

extension ModelPackWords {
    /// What the mask models' screen says.
    static let maskModels = ModelPackWords(
        title: "Mask models",
        intro: """
            Sky, Subject and Background find what they mask with four models made by others. Argent downloads them once, from Argent's releases on GitHub. \
            They are not part of Argent and not under its licence: by downloading them you accept the terms below.
            """,
        models: [
            Model(name: "S3OD-sod", role: "Finds the subject.",
                  terms: "MIT licence, © 2024 S3OD Team. Built with DINOv3: fine-tuned from Meta's DINOv3, and distributed under the DINOv3 License. Trained partly on images made with FLUX.1 Krea-dev, under its non-commercial licence."),
            Model(name: "EoMT (DINOv3-L, ADE20K)", role: "Checks for a scene with no subject, and for sky reflected in water.",
                  terms: "MIT licence, © 2025 Mobile Perception Systems Lab, TU/e. Built with DINOv3, under the DINOv3 License. Trained on ADE20K, whose images are for non-commercial research and education."),
            Model(name: "ViTMatte-S (Composition-1k)", role: "Draws soft edges in low light.",
                  terms: "MIT licence, © 2023 Hust Vision Lab. Trained on Adobe's Deep Image Matting dataset: for non-commercial use only, and never to be sold. Ning Xu, Brian Price, Scott Cohen and Thomas Huang. Deep Image Matting. CVPR 2017."),
            Model(name: "Depth Anything 3 Mono-Large", role: "Finds the sky.",
                  terms: "Apache License 2.0, © 2025 The Depth Anything 3 Team. Converted by Argent to run on this Mac."),
        ],
        // The download's condition as a whole: the first three models' terms ask it, and DA3's Apache-2.0 does not.
        condition: "This download as a whole is offered for non-commercial use only because of the first three models; Depth Anything 3 is under Apache 2.0. The full texts are installed beside the models.",
        installed: "The mask models are installed. Sky, Subject and Background are ready.",
        agreeHelp: "Download the four models and install them for Argent only",
        texts: { MaskModelTexts.all })
}

/// The bundled licence texts, in `scripts/models/mask-licences.txt` order (`scripts/build-app.sh` copies both), read once.
private enum MaskModelTexts {
    static let all: [(name: String, text: String)] = {
        guard let resources = Bundle.main.resourceURL else { return [] }
        return MaskModelLicences.texts(in: resources)
    }()
}

/// The mask models' words by the names the onboarding's step and the suites know them by.
extension ModelPackDownload where Pack == MaskModelPack {
    static var title: String { ModelPackWords.maskModels.title }
    static var intro: String { ModelPackWords.maskModels.intro }
    static var models: [ModelPackWords.Model] { ModelPackWords.maskModels.models }
    static var notCommercial: String { ModelPackWords.maskModels.condition }
    static var texts: [(name: String, text: String)] { ModelPackWords.maskModels.texts() }
}

/// The mask models' screen, asked for by a Sky, Subject or Background tile or by Settings.
struct MaskModelsSheet: View {
    @Environment(RollModel.self) private var model

    var body: some View {
        ModelPackSheet(download: model.maskModels, words: .maskModels)
    }
}
