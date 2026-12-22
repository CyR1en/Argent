import AppKit
import ArgentCore
import Metal
import QuartzCore
import SwiftUI

struct FrameSurroundView: NSViewRepresentable {
    var controller: FrameSurroundController
    var workspaceSize: CGSize
    var palette: ThemePalette
    var intensity: Double
    var showsShadow: Bool
    var reduceMotion: Bool

    func makeNSView(context: Context) -> FrameSurroundHostView {
        FrameSurroundHostView(controller: controller)
    }

    func updateNSView(_ view: FrameSurroundHostView, context: Context) {
        view.update(
            controller: controller,
            workspaceSize: workspaceSize,
            palette: palette,
            intensity: intensity,
            showsShadow: showsShadow,
            reduceMotion: reduceMotion
        )
    }

    static func dismantleNSView(_ view: FrameSurroundHostView, coordinator: ()) {
        view.teardown()
    }
}

final class FrameSurroundHostView: NSView {
    private static let sharedRenderer: FrameSurroundRenderer? = {
        guard let device = MTLCreateSystemDefaultDevice() else { return nil }
        return try? FrameSurroundRenderer(device: device)
    }()

    private let renderer: FrameSurroundRenderer?
    private let metalLayer: CAMetalLayer?
    private let textures = FrameSurroundTextureSet()

    private var controller: FrameSurroundController
    private var controllerToken: UUID?
    private var motion = FrameSurroundMotion()
    private var link: CADisplayLink?
    private var lastTimestamp: CFTimeInterval?
    private var drawnSize: CGSize = .zero
    private var uploadedGeneration: UInt64 = 0
    private var uploadedComparison: UInt64 = 0

    private var workspaceSize: CGSize = .zero
    private var palette: ThemePalette = Graphite.palette
    private var outputSpace: OutputSpace = .sRGB
    private var intensity: Double = AppearanceSettings.defaultAmbientSurroundIntensity
    private var showsShadow = false
    private var reduceMotion: Bool = false

    init(controller: FrameSurroundController) {
        self.controller = controller
        renderer = Self.sharedRenderer
        metalLayer = renderer.map { renderer in
            let layer = CAMetalLayer()
            layer.device = renderer.device
            layer.pixelFormat = FrameSurroundRenderer.pixelFormat
            layer.colorspace = OutputSpace.sRGB.colorSpace
            layer.isOpaque = true
            layer.framebufferOnly = true
            layer.magnificationFilter = .linear
            layer.minificationFilter = .linear
            layer.contentsGravity = .resize
            layer.actions = [
                "bounds": NSNull(), "position": NSNull(), "frame": NSNull(),
                "contents": NSNull(), "anchorPoint": NSNull(), "contentsScale": NSNull(),
            ]
            return layer
        }
        super.init(frame: .zero)
        wantsLayer = true
        layer?.masksToBounds = true
        if let metalLayer { layer?.addSublayer(metalLayer) }
        setAccessibilityElement(false)
        attach(to: controller)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override var isFlipped: Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func update(
        controller: FrameSurroundController,
        workspaceSize: CGSize,
        palette: ThemePalette,
        intensity: Double,
        showsShadow: Bool,
        reduceMotion: Bool
    ) {
        if controller !== self.controller {
            if let token = controllerToken { self.controller.detach(token, clearSamples: false) }
            self.controller = controller
            clearTextures()
            attach(to: controller)
        }

        let visualChanged = workspaceSize != self.workspaceSize
            || palette != self.palette
            || intensity != self.intensity
            || showsShadow != self.showsShadow
            || reduceMotion != self.reduceMotion

        self.workspaceSize = workspaceSize
        self.palette = palette
        self.intensity = intensity
        self.showsShadow = showsShadow
        self.reduceMotion = reduceMotion

        updateFallbackBackgroundColor()

        if reduceMotion, motion.isAnimating {
            motion.finish()
        }

        let needsUpload = controller.currentSample != nil && uploadedGeneration != controller.sampleGeneration
        if needsUpload {
            handleControllerChange(.sample, inTransaction: true)
        } else if visualChanged {
            updateLinkState()
            render(inTransaction: true)
        }
    }

    func teardown() {
        stopDisplayLinkAndObservers()
        if let token = controllerToken {
            controller.detach(token, clearSamples: true)
            controllerToken = nil
        }
        clearTextures()
    }

    private func clearTextures() {
        textures.clear()
        uploadedGeneration = 0
        uploadedComparison = 0
    }

    private func attach(to controller: FrameSurroundController) {
        controllerToken = controller.attach { [weak self] reason in
            self?.handleControllerChange(reason, inTransaction: false)
        }
    }

    private func updateFallbackBackgroundColor() {
        let hex = palette.photoSurround
        let r = CGFloat((hex >> 16) & 0xff) / 255
        let g = CGFloat((hex >> 8) & 0xff) / 255
        let b = CGFloat(hex & 0xff) / 255
        if let srgb = CGColorSpace(name: CGColorSpace.sRGB) {
            layer?.backgroundColor = CGColor(colorSpace: srgb, components: [r, g, b, 1])
        }
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        stopDisplayLinkAndObservers()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard let window, renderer != nil else { return }
        let center = NotificationCenter.default
        let windowNames: [Notification.Name] = [
            NSWindow.didChangeOcclusionStateNotification,
            NSWindow.didMiniaturizeNotification,
            NSWindow.didDeminiaturizeNotification,
            NSWindow.didChangeScreenNotification,
        ]
        for name in windowNames {
            center.addObserver(self, selector: #selector(visibilityChanged(_:)), name: name, object: window)
        }
        let appNames: [Notification.Name] = [
            NSApplication.didHideNotification,
            NSApplication.didUnhideNotification,
            NSApplication.didChangeScreenParametersNotification,
        ]
        for name in appNames {
            center.addObserver(self, selector: #selector(visibilityChanged(_:)), name: name, object: NSApp)
        }
        center.addObserver(self, selector: #selector(powerStateChanged(_:)), name: .NSProcessInfoPowerStateDidChange, object: nil)

        let link = displayLink(target: self, selector: #selector(tick(_:)))
        link.isPaused = true
        link.add(to: .main, forMode: .common)
        self.link = link
        metalLayer?.contentsScale = window.backingScaleFactor
        resizeDrawable()
        updateLinkState()
        if isReady {
            render(inTransaction: true)
        }
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        guard let window else { return }
        metalLayer?.contentsScale = window.backingScaleFactor
        resizeDrawable()
    }

    private func stopDisplayLinkAndObservers() {
        link?.invalidate()
        link = nil
        lastTimestamp = nil
        NotificationCenter.default.removeObserver(self)
    }

    @objc private func visibilityChanged(_ notification: Notification) {
        updateLinkState()
        if isShown, isReady, !motion.isAnimating, !isOccludedByPhoto {
            render(inTransaction: false)
        }
    }

    @objc nonisolated private func powerStateChanged(_ notification: Notification) {
        Task { @MainActor [weak self] in self?.updateLinkState() }
    }

    private var isShown: Bool {
        guard let window, window.occlusionState.contains(.visible), !window.isMiniaturized, !NSApp.isHidden else {
            return false
        }
        return true
    }

    private var isReady: Bool {
        renderer != nil && metalLayer != nil && bounds.width > 0 && bounds.height > 0
    }

    private var effectiveWorkspaceSize: CGSize {
        workspaceSize.width > 0 && workspaceSize.height > 0 ? workspaceSize : bounds.size
    }

    private var isOccludedByPhoto: Bool {
        controller.isSurroundOccluded(workspaceSize: effectiveWorkspaceSize)
    }

    private func updateLinkState() {
        guard let link else { return }
        let shouldRun = motion.isAnimating && !reduceMotion && isShown && isReady && !isOccludedByPhoto
        if shouldRun {
            let maxRate: Float = ProcessInfo.processInfo.isLowPowerModeEnabled ? 60 : 120
            link.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: maxRate, preferred: maxRate)
            if link.isPaused {
                lastTimestamp = nil
                link.isPaused = false
            }
        } else if !link.isPaused {
            link.isPaused = true
            lastTimestamp = nil
        }
    }

    override func layout() {
        super.layout()
        guard bounds.size != drawnSize else { return }
        drawnSize = bounds.size
        resizeDrawable()
        updateLinkState()
        render(inTransaction: true)
    }

    private func resizeDrawable() {
        guard let metalLayer else { return }
        let blends = controller.currentSample?.blends ?? true
        let drawable = FrameSurroundRenderer.drawableSize(for: bounds.size, backingScale: blends ? window?.backingScaleFactor ?? 1 : 1)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        metalLayer.frame = convertToLayer(bounds)
        metalLayer.drawableSize = CGSize(width: drawable.width, height: drawable.height)
        CATransaction.commit()
    }

    private func handleControllerChange(_ reason: FrameSurroundController.ChangeReason, inTransaction: Bool) {
        switch reason {
        case .reset:
            clearTextures()
            motion.finish()
            updateLinkState()
            render(inTransaction: inTransaction)
        case .geometry, .comparison:
            if reason == .comparison { motion.finish() }
            updateLinkState()
            if !isOccludedByPhoto {
                render(inTransaction: false)
            }
        case .sample:
            let hadTexture = textures.current != nil
            if hadTexture, controller.previousSample != nil, !isOccludedByPhoto {
                motion.begin(controller.lastPacing, reduceMotion: reduceMotion)
            } else {
                motion.finish()
            }
            updateLinkState()
            if !isOccludedByPhoto {
                render(inTransaction: inTransaction)
            }
        }
    }

    @objc private func tick(_ link: CADisplayLink) {
        guard isReady else { return }
        let dt = lastTimestamp.map { link.timestamp - $0 } ?? 0
        lastTimestamp = link.timestamp
        motion.step(dt: dt, reduceMotion: reduceMotion)
        render(inTransaction: false)
        if !motion.isAnimating {
            updateLinkState()
        }
    }

    private func render(inTransaction: Bool) {
        guard isReady, let renderer, let metalLayer else { return }
        let needsUpload = controller.currentSample != nil && uploadedGeneration != controller.sampleGeneration
        let sampleToUpload = needsUpload ? controller.currentSample : nil
        let keepPrevious = textures.current != nil && controller.previousSample != nil && motion.isAnimating

        if let sampleToUpload, sampleToUpload.blends != textures.current?.blends { resizeDrawable() }
        metalLayer.presentsWithTransaction = inTransaction
        guard let drawable = metalLayer.nextDrawable() else { return }

        var buffer: MTLCommandBuffer?
        if let sampleToUpload {
            buffer = renderer.upload(sampleToUpload, into: textures, keepPrevious: keepPrevious)
            if buffer != nil {
                uploadedGeneration = controller.sampleGeneration
                if outputSpace != sampleToUpload.space {
                    outputSpace = sampleToUpload.space
                    metalLayer.colorspace = outputSpace.colorSpace
                }
            }
        }

        if let comparison = controller.comparison {
            if uploadedComparison != controller.comparisonGeneration,
               let uploaded = renderer.uploadLeft(comparison.left, into: textures, on: buffer) {
                buffer = uploaded
                uploadedComparison = controller.comparisonGeneration
            }
        } else {
            textures.left = nil
        }

        let state = FrameSurroundDrawState(
            viewSize: bounds.size,
            workspaceSize: effectiveWorkspaceSize,
            photoRect: controller.currentPhotoRect ?? controller.photoRect,
            previousPhotoRect: controller.previousPhotoRect,
            palette: palette,
            outputSpace: outputSpace,
            intensity: Float(intensity),
            blend: motion.blend,
            hasCurrent: textures.current != nil,
            hasPrevious: textures.previous != nil && motion.isAnimating,
            showsShadow: showsShadow,
            divider: textures.left == nil ? nil : controller.comparison?.fraction
        )

        guard let finalBuffer = renderer.draw(state, textures: textures, to: drawable.texture, on: buffer) else {
            buffer?.commit()
            return
        }

        if inTransaction {
            finalBuffer.commit()
            finalBuffer.waitUntilScheduled()
            drawable.present()
        } else {
            finalBuffer.present(drawable)
            finalBuffer.commit()
        }
    }
}
