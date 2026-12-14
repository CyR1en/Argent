import ArgentRoll

enum CropKeys {
    static let openTabView = KeyChord("6", [.option, .command])
    static let toggleCrop = KeyChord("r")
    static let rotateLeft = KeyChord("[", [.command])
    static let rotateRight = KeyChord("]", [.command])
    static let swapOrientation = KeyChord("x")
    static let cycleGrid = KeyChord("o")

    @MainActor static func handleEscape(for frame: Frame, model: RollModel) -> Bool {
        guard model.isCropTabShown else { return false }
        let editor = model.cropEditor
        if editor.isDragging || editor.levelLine != nil || editor.draftGuide != nil {
            editor.canvas?.cancelDrag()
            model.cancelCropAdjusting(for: frame)
            editor.clearDragState()
        } else if editor.activeTool != .crop {
            editor.activeTool = .crop
            editor.validationMessage = nil
        } else {
            model.exitCropTab(for: frame)
        }
        return true
    }

    @MainActor static func handleReturn(for frame: Frame, model: RollModel) -> Bool {
        guard model.isCropTabShown else { return false }
        model.exitCropTab(for: frame)
        return true
    }
}

@MainActor extension CropEditor {
    func clearDragState() {
        isDragging = false
        heldFit = nil
        activeHandle = nil
        straightenAnglePill = nil
        levelLine = nil
        draftGuide = nil
        loupePoint = nil
    }
}
