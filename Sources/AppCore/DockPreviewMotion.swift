import CoreGraphics
import Foundation

public enum DockPreviewTransitionKind: Equatable, Sendable {
    case enterFromDockEdge
    case slideToTarget
    case immediate
}

public enum DockPreviewMotion {
    public static let entranceOffset: CGFloat = 14
    public static let dismissalOffset: CGFloat = 8
    public static let entranceDuration: TimeInterval = 0.20
    public static let slideDuration: TimeInterval = 0.18
    public static let resizeDuration: TimeInterval = 0.16
    public static let dismissalDuration: TimeInterval = 0.12
    public static let midDismissalReuseAlphaThreshold: CGFloat = 0.25

    public static func transitionKind(
        wasDockPreviewVisible: Bool,
        isDismissing: Bool,
        sameScreen: Bool,
        currentAlpha: CGFloat
    ) -> DockPreviewTransitionKind {
        guard sameScreen else {
            return .enterFromDockEdge
        }
        if wasDockPreviewVisible, !isDismissing {
            return .slideToTarget
        }
        if isDismissing, currentAlpha > midDismissalReuseAlphaThreshold {
            return .slideToTarget
        }
        return .enterFromDockEdge
    }

    public static func entranceStartFrame(
        targetFrame: CGRect,
        edge: DockEdge,
        offset: CGFloat = entranceOffset,
        reduceMotion: Bool = false
    ) -> CGRect {
        guard !reduceMotion, offset != 0 else {
            return targetFrame
        }
        return offsetTowardDockEdge(targetFrame, edge: edge, distance: offset)
    }

    public static func dismissalEndFrame(
        currentFrame: CGRect,
        edge: DockEdge,
        offset: CGFloat = dismissalOffset,
        reduceMotion: Bool = false
    ) -> CGRect {
        guard !reduceMotion, offset != 0 else {
            return currentFrame
        }
        return offsetTowardDockEdge(currentFrame, edge: edge, distance: offset)
    }

    private static func offsetTowardDockEdge(
        _ frame: CGRect,
        edge: DockEdge,
        distance: CGFloat
    ) -> CGRect {
        // AppKit coordinates use a bottom-left origin (+y goes upward).
        switch edge {
        case .bottom:
            return frame.offsetBy(dx: 0, dy: -distance)
        case .left:
            return frame.offsetBy(dx: -distance, dy: 0)
        case .right:
            return frame.offsetBy(dx: distance, dy: 0)
        }
    }
}

public enum WindowPeekTiming {
    public static let initialHoverDelayNanoseconds: UInt64 = 140_000_000
    public static let switchHoverDelayNanoseconds: UInt64 = 25_000_000
    public static let unhoverGraceDelayNanoseconds: UInt64 = 70_000_000
    public static let fadeInDuration: TimeInterval = 0.14
    public static let fadeOutDuration: TimeInterval = 0.12
    public static let clickHandoffFadeDuration: TimeInterval = 0.08
}

public struct WindowPeekOverlayLayout: Equatable, Sendable {
    public let frame: CGRect
    public let targetScreenIndex: Int?

    public init(frame: CGRect, targetScreenIndex: Int?) {
        self.frame = frame
        self.targetScreenIndex = targetScreenIndex
    }
}

public enum WindowPeekPlacement {
    public static func appKitFrame(
        fromCoreGraphicsBounds bounds: CGRect,
        primaryScreenHeight: CGFloat
    ) -> CGRect {
        CGRect(
            x: bounds.origin.x,
            y: primaryScreenHeight - bounds.maxY,
            width: bounds.width,
            height: bounds.height
        )
    }

    /// Resolves the AppKit display frame and owning screen index for a window peek
    /// overlay. When a window's saved bounds no longer intersect any connected
    /// display (for example, a minimized window from a disconnected external
    /// monitor), falls back to centering it proportionally inside
    /// `fallbackVisibleFrameAppKit`.
    public static func resolve(
        windowBoundsCG: CGRect,
        screenFramesAppKit: [CGRect],
        primaryScreenHeight: CGFloat,
        fallbackVisibleFrameAppKit: CGRect?
    ) -> WindowPeekOverlayLayout? {
        guard windowBoundsCG.width > 0, windowBoundsCG.height > 0 else {
            return nil
        }

        let candidateFrame = appKitFrame(
            fromCoreGraphicsBounds: windowBoundsCG,
            primaryScreenHeight: primaryScreenHeight
        )

        var bestScreenIndex: Int?
        var bestIntersectionArea: CGFloat = 0
        for (index, screenFrame) in screenFramesAppKit.enumerated() {
            let intersection = candidateFrame.intersection(screenFrame)
            guard !intersection.isNull, !intersection.isEmpty else { continue }
            let area = intersection.width * intersection.height
            if area > bestIntersectionArea {
                bestIntersectionArea = area
                bestScreenIndex = index
            }
        }

        if let bestScreenIndex {
            return WindowPeekOverlayLayout(
                frame: candidateFrame,
                targetScreenIndex: bestScreenIndex
            )
        }

        guard
            let fallbackVisible = fallbackVisibleFrameAppKit,
            fallbackVisible.width > 0,
            fallbackVisible.height > 0
        else {
            return WindowPeekOverlayLayout(
                frame: candidateFrame,
                targetScreenIndex: nil
            )
        }

        let maxWidth = max(1, fallbackVisible.width - 48)
        let maxHeight = max(1, fallbackVisible.height - 48)
        let scale = min(
            1.0,
            min(maxWidth / candidateFrame.width, maxHeight / candidateFrame.height)
        )
        let fittedWidth = max(1, (candidateFrame.width * scale).rounded())
        let fittedHeight = max(1, (candidateFrame.height * scale).rounded())
        let fittedFrame = CGRect(
            x: (fallbackVisible.midX - fittedWidth / 2).rounded(),
            y: (fallbackVisible.midY - fittedHeight / 2).rounded(),
            width: fittedWidth,
            height: fittedHeight
        )
        let fallbackScreenIndex = screenFramesAppKit.firstIndex {
            $0.intersects(fallbackVisible)
        }
        return WindowPeekOverlayLayout(
            frame: fittedFrame,
            targetScreenIndex: fallbackScreenIndex
        )
    }
}
