import AppCore
import AppKit
import CoreGraphics
import CoreVideo
import IOSurface
import PlatformServices
import QuartzCore

@MainActor
private final class WindowPeekPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    // Preserve exact global window coordinates across multi-monitor and full-screen
    // displays instead of letting AppKit clamp the panel below the menu bar.
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        frameRect
    }
}

@MainActor
private final class WindowPeekContentView: NSView, LiveWindowSurfaceSink {
    private let staticLayer = CALayer()
    private let liveLayer = CALayer()
    private var currentPixelBuffer: CVPixelBuffer?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        layer?.masksToBounds = false

        staticLayer.backgroundColor = NSColor.clear.cgColor
        staticLayer.contentsGravity = .resize
        staticLayer.masksToBounds = false

        liveLayer.backgroundColor = NSColor.clear.cgColor
        liveLayer.contentsGravity = .resize
        liveLayer.masksToBounds = false
        liveLayer.isHidden = true

        layer?.addSublayer(staticLayer)
        layer?.addSublayer(liveLayer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        staticLayer.frame = bounds
        liveLayer.frame = bounds
        CATransaction.commit()
    }

    func setStaticImage(_ cgImage: CGImage, backingScale: CGFloat) {
        currentPixelBuffer = nil
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        staticLayer.contentsScale = backingScale
        staticLayer.contents = cgImage
        liveLayer.contentsScale = backingScale
        liveLayer.contents = nil
        liveLayer.isHidden = true
        CATransaction.commit()
    }

    func displayLiveFrame(pixelBuffer: CVPixelBuffer, surface: IOSurfaceRef) {
        // Retain the latest CVPixelBuffer so ScreenCaptureKit never recycles its
        // underlying IOSurface while Core Animation is scanning it out.
        currentPixelBuffer = pixelBuffer
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        liveLayer.contents = surface
        if liveLayer.isHidden {
            liveLayer.isHidden = false
        }
        CATransaction.commit()
    }

    func clearLiveFrame() {
        currentPixelBuffer = nil
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        liveLayer.contents = nil
        liveLayer.isHidden = true
        CATransaction.commit()
    }

    func clearAll() {
        currentPixelBuffer = nil
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        liveLayer.contents = nil
        liveLayer.isHidden = true
        staticLayer.contents = nil
        CATransaction.commit()
    }
}

@MainActor
private final class PeekOverlaySlot {
    let panel: WindowPeekPanel
    let contentView: WindowPeekContentView
    var generation: UInt64 = 0

    init(level: NSWindow.Level) {
        panel = WindowPeekPanel(
            contentRect: NSRect(x: 0, y: 0, width: 200, height: 150),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.level = level
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.ignoresMouseEvents = true
        panel.isMovable = false
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]

        contentView = WindowPeekContentView(frame: NSRect(x: 0, y: 0, width: 200, height: 150))
        contentView.autoresizingMask = [.width, .height]
        panel.contentView = contentView
    }
}

/// Presents a non-activating, click-through full-size preview of a hovered Dock
/// thumbnail on whichever monitor that window currently occupies, strictly above
/// app windows and strictly below the Dock, menu bar, and Dock preview strip.
@MainActor
final class WindowPeekOverlayController {
    private static let scrimOpacity: CGFloat = 0.18

    private let windowService: any WindowService
    private let livePeekStream = LiveWindowPeekStream()
    private let scrimPanel: WindowPeekPanel
    private let primarySlot: PeekOverlaySlot
    private let secondarySlot: PeekOverlaySlot

    private var activeSlot: PeekOverlaySlot
    private var standbySlot: PeekOverlaySlot
    private var scrimGeneration: UInt64 = 0
    private var currentScrimScreenFrame: CGRect?
    private var hoverGeneration: UInt64 = 0
    private var pendingHoverTask: Task<Void, Never>?
    private var pendingUnhoverTask: Task<Void, Never>?
    private var targetHoverWindowID: String?
    private var presentedWindowID: String?

    var isPeeking: Bool {
        presentedWindowID != nil
    }

    init(windowService: any WindowService) {
        self.windowService = windowService

        // Sit strictly below the macOS Dock (20), menu bar (24), and our Dock
        // preview panel (popUpMenu = 101), while sitting above all normal (0),
        // floating (3), and modal (8) application windows.
        let dockLevel = Int(CGWindowLevelForKey(.dockWindow))
        let scrimLevel = NSWindow.Level(rawValue: dockLevel - 2)
        let peekLevel = NSWindow.Level(rawValue: dockLevel - 1)

        scrimPanel = WindowPeekPanel(
            contentRect: NSRect(x: 0, y: 0, width: 200, height: 150),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        scrimPanel.level = scrimLevel
        scrimPanel.isOpaque = false
        scrimPanel.backgroundColor = NSColor.black.withAlphaComponent(Self.scrimOpacity)
        scrimPanel.hasShadow = false
        scrimPanel.ignoresMouseEvents = true
        scrimPanel.isMovable = false
        scrimPanel.isReleasedWhenClosed = false
        scrimPanel.hidesOnDeactivate = false
        scrimPanel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]

        primarySlot = PeekOverlaySlot(level: peekLevel)
        secondarySlot = PeekOverlaySlot(level: peekLevel)
        activeSlot = primarySlot
        standbySlot = secondarySlot
    }

    func updateHover(window: SwitchableWindow?, fallbackScreen: NSScreen?) {
        guard let window else {
            targetHoverWindowID = nil
            pendingHoverTask?.cancel()
            pendingHoverTask = nil
            hoverGeneration &+= 1
            scheduleUnhoverHideIfNeeded()
            return
        }

        pendingUnhoverTask?.cancel()
        pendingUnhoverTask = nil

        if targetHoverWindowID == window.id, presentedWindowID == window.id || pendingHoverTask != nil {
            return
        }

        targetHoverWindowID = window.id
        pendingHoverTask?.cancel()
        hoverGeneration &+= 1
        let expectedGeneration = hoverGeneration
        let delayNanoseconds = isPeeking
            ? WindowPeekTiming.switchHoverDelayNanoseconds
            : WindowPeekTiming.initialHoverDelayNanoseconds

        pendingHoverTask = Task { @MainActor [weak self] in
            guard let self else { return }

            // Start the full-resolution Retina capture immediately in parallel with
            // the hover dwell delay so the image is typically ready the moment the
            // dwell threshold completes.
            let captureTask = Task<CapturedWindowPeek?, Never> { @MainActor [weak self] in
                guard let self else { return nil }
                return await self.windowService.captureFullResolutionPeekAsync(for: window)
            }
            defer { captureTask.cancel() }

            if delayNanoseconds > 0 {
                try? await Task.sleep(nanoseconds: delayNanoseconds)
            }
            guard
                !Task.isCancelled,
                self.hoverGeneration == expectedGeneration,
                self.targetHoverWindowID == window.id
            else {
                return
            }

            let captured = await captureTask.value
            guard
                !Task.isCancelled,
                self.hoverGeneration == expectedGeneration,
                self.targetHoverWindowID == window.id
            else {
                return
            }
            self.pendingHoverTask = nil

            guard let captured else {
                if self.isPeeking {
                    self.hide(animated: true)
                }
                return
            }

            self.present(
                window: window,
                captured: captured,
                fallbackScreen: fallbackScreen
            )
        }
    }

    func hide(animated: Bool, duration: TimeInterval? = nil) {
        hoverGeneration &+= 1
        targetHoverWindowID = nil
        presentedWindowID = nil
        pendingHoverTask?.cancel()
        pendingHoverTask = nil
        pendingUnhoverTask?.cancel()
        pendingUnhoverTask = nil
        livePeekStream.stop()

        let fadeDuration = duration ?? WindowPeekTiming.fadeOutDuration
        hideScrim(animated: animated, duration: fadeDuration)
        hideSlot(activeSlot, animated: animated, duration: fadeDuration)
        hideSlot(standbySlot, animated: false, duration: 0)
    }

    /// Coordinates peek teardown with clicking a preview card: for same-Space
    /// onscreen windows, activates the real window underneath the peek overlay
    /// first and then fades the overlay away quickly for a seamless handoff.
    func finishForWindowActivation(
        selectedWindow: SwitchableWindow,
        activate: () -> Void
    ) {
        let shouldSeamlessHandoff = presentedWindowID == selectedWindow.id
            && !selectedWindow.isMinimized
            && selectedWindow.isOnscreen

        guard shouldSeamlessHandoff else {
            hide(animated: false)
            activate()
            return
        }

        hoverGeneration &+= 1
        targetHoverWindowID = nil
        presentedWindowID = nil
        pendingHoverTask?.cancel()
        pendingHoverTask = nil
        pendingUnhoverTask?.cancel()
        pendingUnhoverTask = nil
        livePeekStream.stop()

        hideScrim(animated: false, duration: 0)
        hideSlot(standbySlot, animated: false, duration: 0)
        activate()
        hideSlot(
            activeSlot,
            animated: true,
            duration: WindowPeekTiming.clickHandoffFadeDuration
        )
    }

    private func scheduleUnhoverHideIfNeeded() {
        guard isPeeking else { return }
        pendingUnhoverTask?.cancel()
        let expectedGeneration = hoverGeneration
        pendingUnhoverTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: WindowPeekTiming.unhoverGraceDelayNanoseconds)
            guard
                !Task.isCancelled,
                let self,
                self.hoverGeneration == expectedGeneration,
                self.targetHoverWindowID == nil
            else {
                return
            }
            self.pendingUnhoverTask = nil
            self.hide(animated: true)
        }
    }

    private func present(
        window: SwitchableWindow,
        captured: CapturedWindowPeek,
        fallbackScreen: NSScreen?
    ) {
        let screens = NSScreen.screens
        guard
            let primaryScreenHeight = (screens.first(where: { $0.frame.origin == .zero }) ?? screens.first)?
                .frame.maxY,
            let layout = WindowPeekPlacement.resolve(
                windowBoundsCG: captured.boundsCG,
                screenFramesAppKit: screens.map(\.frame),
                primaryScreenHeight: primaryScreenHeight,
                fallbackVisibleFrameAppKit: fallbackScreen?.visibleFrame ?? NSScreen.main?.visibleFrame
            )
        else {
            return
        }

        let targetScreen = layout.targetScreenIndex.flatMap {
            screens.indices.contains($0) ? screens[$0] : nil
        } ?? fallbackScreen ?? NSScreen.main
        let backingScale = targetScreen?.backingScaleFactor ?? 2.0

        let wasPeeking = isPeeking
        let previousSlot = activeSlot
        let nextSlot = wasPeeking ? standbySlot : activeSlot

        // Stop live streaming on the outgoing slot while leaving its static image
        // intact so crossfading between cards stays crisp.
        livePeekStream.stop()

        if let scrimFrame = targetScreen?.frame {
            showScrim(on: scrimFrame)
        } else {
            hideScrim(animated: true, duration: WindowPeekTiming.fadeOutDuration)
        }

        nextSlot.generation &+= 1
        nextSlot.contentView.setStaticImage(captured.image, backingScale: backingScale)

        // Cancel any in-flight animation on nextSlot before placing it at alpha 0.
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0
            context.allowsImplicitAnimation = false
            nextSlot.panel.animator().setFrame(layout.frame, display: true)
            nextSlot.panel.animator().alphaValue = 0
        }
        nextSlot.panel.invalidateShadow()
        nextSlot.panel.orderFrontRegardless()

        if wasPeeking {
            activeSlot = nextSlot
            standbySlot = previousSlot
            hideSlot(previousSlot, animated: true, duration: WindowPeekTiming.fadeOutDuration)
        }

        presentedWindowID = window.id

        NSAnimationContext.runAnimationGroup { context in
            context.duration = WindowPeekTiming.fadeInDuration
            context.timingFunction = CAMediaTimingFunction(controlPoints: 0.16, 1.0, 0.3, 1.0)
            nextSlot.panel.animator().alphaValue = 1.0
        }

        if
            !window.isMinimized,
            captured.isOnscreen,
            let windowIdentifier = window.windowIdentifier
        {
            livePeekStream.start(
                windowIdentifier: windowIdentifier,
                targetPixelSize: CGSize(
                    width: layout.frame.width * backingScale,
                    height: layout.frame.height * backingScale
                ),
                sink: nextSlot.contentView
            )
        }
    }

    private func showScrim(on screenFrame: CGRect) {
        scrimGeneration &+= 1
        let alreadyOnSameScreen = scrimPanel.isVisible && currentScrimScreenFrame == screenFrame
        currentScrimScreenFrame = screenFrame

        if alreadyOnSameScreen {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = WindowPeekTiming.fadeInDuration
                context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                scrimPanel.animator().alphaValue = 1.0
            }
            return
        }

        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0
            context.allowsImplicitAnimation = false
            scrimPanel.animator().setFrame(screenFrame, display: true)
            scrimPanel.animator().alphaValue = 0
        }
        scrimPanel.orderFrontRegardless()

        NSAnimationContext.runAnimationGroup { context in
            context.duration = WindowPeekTiming.fadeInDuration
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            scrimPanel.animator().alphaValue = 1.0
        }
    }

    private func hideScrim(animated: Bool, duration: TimeInterval) {
        scrimGeneration &+= 1
        let expectedGeneration = scrimGeneration
        currentScrimScreenFrame = nil

        guard scrimPanel.isVisible else { return }

        if !animated || duration <= 0 {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0
                context.allowsImplicitAnimation = false
                scrimPanel.animator().alphaValue = 0
            }
            scrimPanel.orderOut(nil)
            return
        }

        NSAnimationContext.runAnimationGroup(
            { context in
                context.duration = duration
                context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                scrimPanel.animator().alphaValue = 0
            },
            completionHandler: { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self, self.scrimGeneration == expectedGeneration else { return }
                    self.scrimPanel.orderOut(nil)
                }
            }
        )
    }

    private func hideSlot(_ slot: PeekOverlaySlot, animated: Bool, duration: TimeInterval) {
        slot.generation &+= 1
        let expectedGeneration = slot.generation

        guard slot.panel.isVisible else {
            slot.contentView.clearAll()
            return
        }

        if !animated || duration <= 0 {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0
                context.allowsImplicitAnimation = false
                slot.panel.animator().alphaValue = 0
            }
            slot.panel.orderOut(nil)
            slot.contentView.clearAll()
            return
        }

        NSAnimationContext.runAnimationGroup(
            { context in
                context.duration = duration
                context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                slot.panel.animator().alphaValue = 0
            },
            completionHandler: {
                Task { @MainActor in
                    guard slot.generation == expectedGeneration else { return }
                    slot.panel.orderOut(nil)
                    slot.contentView.clearAll()
                }
            }
        )
    }
}
