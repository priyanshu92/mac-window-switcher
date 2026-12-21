import AppKit
import CoreGraphics
import CoreVideo
import IOSurface
import PlatformServices
import QuartzCore
import SwiftUI

@MainActor
final class LiveSurfaceNSView: NSView, LiveWindowSurfaceSink {
    private let surfaceLayer = CALayer()
    private var currentPixelBuffer: CVPixelBuffer?
    private weak var streamManager: LiveWindowStreamManager?
    private var boundWindowIdentifier: CGWindowID?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        layer?.masksToBounds = true

        surfaceLayer.backgroundColor = NSColor.clear.cgColor
        surfaceLayer.masksToBounds = true
        surfaceLayer.isHidden = true
        layer?.addSublayer(surfaceLayer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        surfaceLayer.frame = bounds
        CATransaction.commit()
    }

    func bind(
        windowIdentifier: CGWindowID?,
        shouldFit: Bool,
        streamManager: LiveWindowStreamManager?
    ) {
        let desiredGravity: CALayerContentsGravity = shouldFit
            ? .resizeAspect
            : .resizeAspectFill
        if surfaceLayer.contentsGravity != desiredGravity {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            surfaceLayer.contentsGravity = desiredGravity
            CATransaction.commit()
        }

        guard
            boundWindowIdentifier != windowIdentifier
                || self.streamManager !== streamManager
        else {
            return
        }

        unbind()
        self.streamManager = streamManager
        self.boundWindowIdentifier = windowIdentifier
        if let windowIdentifier, let streamManager {
            streamManager.registerSink(self, for: windowIdentifier)
        }
    }

    func unbind() {
        if let boundWindowIdentifier, let streamManager {
            streamManager.unregisterSink(self, for: boundWindowIdentifier)
        }
        boundWindowIdentifier = nil
        streamManager = nil
        clearLiveFrame()
    }

    func displayLiveFrame(pixelBuffer: CVPixelBuffer, surface: IOSurfaceRef) {
        // Retain the latest CVPixelBuffer so ScreenCaptureKit never recycles its
        // underlying IOSurface while Core Animation is scanning it out.
        currentPixelBuffer = pixelBuffer
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        surfaceLayer.contents = surface
        if surfaceLayer.isHidden {
            surfaceLayer.isHidden = false
        }
        CATransaction.commit()
    }

    func clearLiveFrame() {
        currentPixelBuffer = nil
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        surfaceLayer.contents = nil
        surfaceLayer.isHidden = true
        CATransaction.commit()
    }
}

struct LivePreviewSurfaceView: NSViewRepresentable {
    let windowIdentifier: CGWindowID?
    let shouldFit: Bool
    let streamManager: LiveWindowStreamManager?

    func makeNSView(context: Context) -> LiveSurfaceNSView {
        let view = LiveSurfaceNSView(frame: .zero)
        view.bind(
            windowIdentifier: windowIdentifier,
            shouldFit: shouldFit,
            streamManager: streamManager
        )
        return view
    }

    func updateNSView(_ nsView: LiveSurfaceNSView, context: Context) {
        nsView.bind(
            windowIdentifier: windowIdentifier,
            shouldFit: shouldFit,
            streamManager: streamManager
        )
    }

    static func dismantleNSView(_ nsView: LiveSurfaceNSView, coordinator: ()) {
        nsView.unbind()
    }
}
