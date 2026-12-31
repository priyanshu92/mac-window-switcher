import CoreGraphics
import Foundation

public enum ScreenCoordinateOrigin: Equatable, Sendable {
    case bottomLeft
    case topLeft
}

public enum DockEdge: String, Equatable, Sendable {
    case bottom
    case left
    case right
}

public struct DockScreenGeometry: Equatable, Sendable {
    public let frame: CGRect
    public let visibleFrame: CGRect

    public init(frame: CGRect, visibleFrame: CGRect) {
        self.frame = frame
        self.visibleFrame = visibleFrame
    }
}

public enum DockEdgeFilter {
    public static let defaultEdgeDistance: CGFloat = 180
    // A permanently visible Dock reserves at least ~24pt of visibleFrame inset.
    // Smaller insets (e.g., 4-8pt safe-area / hidden-Dock margins) should be
    // treated as auto-hide rather than shrinking the Dock detection strip.
    public static let minimumVisibleDockInset: CGFloat = 24
    // Accommodate macOS Dock magnification up to 128pt icon height on small Docks.
    public static let defaultMagnificationMargin: CGFloat = 96
    public static let defaultAutoHideEdgeDistance: CGFloat = 148
    public static let edgeDeadZoneInset: CGFloat = 8

    public static func detectedDockEdge(
        screenGeometries: [DockScreenGeometry],
        origin: ScreenCoordinateOrigin
    ) -> (edge: DockEdge, inset: CGFloat)? {
        var bestEdge: DockEdge?
        var bestInset: CGFloat = minimumVisibleDockInset

        for screen in screenGeometries {
            let leftInset = screen.visibleFrame.minX - screen.frame.minX
            let rightInset = screen.frame.maxX - screen.visibleFrame.maxX
            let bottomInset: CGFloat
            switch origin {
            case .bottomLeft:
                bottomInset = screen.visibleFrame.minY - screen.frame.minY
            case .topLeft:
                bottomInset = screen.frame.maxY - screen.visibleFrame.maxY
            }

            if bottomInset >= bestInset {
                bestInset = bottomInset
                bestEdge = .bottom
            }
            if leftInset >= bestInset {
                bestInset = leftInset
                bestEdge = .left
            }
            if rightInset >= bestInset {
                bestInset = rightInset
                bestEdge = .right
            }
        }

        guard let bestEdge else { return nil }
        return (bestEdge, bestInset)
    }

    public static func isNearDock(
        point: CGPoint,
        screenGeometries: [DockScreenGeometry],
        origin: ScreenCoordinateOrigin,
        fallbackEdge: DockEdge? = nil,
        magnificationMargin: CGFloat = defaultMagnificationMargin,
        autoHideEdgeDistance: CGFloat = defaultAutoHideEdgeDistance
    ) -> Bool {
        guard let screen = screenGeometries.first(where: { $0.frame.contains(point) }) else {
            return false
        }

        if let detected = detectedDockEdge(screenGeometries: screenGeometries, origin: origin) {
            return isPoint(
                point,
                near: detected.edge,
                of: screen.frame,
                origin: origin,
                distance: max(detected.inset + magnificationMargin, autoHideEdgeDistance)
            )
        }

        if let fallbackEdge {
            return isPoint(
                point,
                near: fallbackEdge,
                of: screen.frame,
                origin: origin,
                distance: autoHideEdgeDistance
            )
        }

        return isNearPossibleDockEdge(
            point: point,
            screenFrames: [screen.frame],
            origin: origin,
            edgeDistance: autoHideEdgeDistance
        )
    }

    /// Moves points pinned against the very outer pixels of the Dock edge slightly
    /// inward so macOS Dock's Accessibility hit-test (which has a ~5pt dead zone
    /// at the extreme display boundary) still resolves the icon under the cursor.
    public static func inwardClampedPoint(
        _ point: CGPoint,
        screenGeometries: [DockScreenGeometry],
        origin: ScreenCoordinateOrigin,
        fallbackEdge: DockEdge? = nil,
        insetPoints: CGFloat = edgeDeadZoneInset
    ) -> CGPoint {
        guard let screen = screenGeometries.first(where: { $0.frame.contains(point) }) else {
            return point
        }

        let frame = screen.frame
        let edge = detectedDockEdge(screenGeometries: screenGeometries, origin: origin)?.edge
            ?? fallbackEdge
        var clamped = point

        switch edge {
        case .bottom:
            switch origin {
            case .bottomLeft:
                clamped.y = max(clamped.y, frame.minY + insetPoints)
            case .topLeft:
                clamped.y = min(clamped.y, frame.maxY - insetPoints)
            }
        case .left:
            clamped.x = max(clamped.x, frame.minX + insetPoints)
        case .right:
            clamped.x = min(clamped.x, frame.maxX - insetPoints)
        case nil:
            switch origin {
            case .bottomLeft:
                if point.y - frame.minY < insetPoints {
                    clamped.y = frame.minY + insetPoints
                }
            case .topLeft:
                if frame.maxY - point.y < insetPoints {
                    clamped.y = frame.maxY - insetPoints
                }
            }
            if point.x - frame.minX < insetPoints {
                clamped.x = frame.minX + insetPoints
            } else if frame.maxX - point.x < insetPoints {
                clamped.x = frame.maxX - insetPoints
            }
        }
        return clamped
    }

    public static func isNearPossibleDockEdge(
        point: CGPoint,
        screenFrames: [CGRect],
        origin: ScreenCoordinateOrigin,
        edgeDistance: CGFloat = defaultEdgeDistance
    ) -> Bool {
        guard let frame = screenFrames.first(where: { $0.contains(point) }) else {
            return false
        }

        return isPoint(point, near: .bottom, of: frame, origin: origin, distance: edgeDistance)
            || isPoint(point, near: .left, of: frame, origin: origin, distance: edgeDistance)
            || isPoint(point, near: .right, of: frame, origin: origin, distance: edgeDistance)
    }

    private static func isPoint(
        _ point: CGPoint,
        near edge: DockEdge,
        of frame: CGRect,
        origin: ScreenCoordinateOrigin,
        distance: CGFloat
    ) -> Bool {
        switch edge {
        case .left:
            return point.x - frame.minX <= distance
        case .right:
            return frame.maxX - point.x <= distance
        case .bottom:
            switch origin {
            case .bottomLeft:
                return point.y - frame.minY <= distance
            case .topLeft:
                return frame.maxY - point.y <= distance
            }
        }
    }
}

public struct DockPanelLayout: Equatable, Sendable {
    public let origin: CGPoint
    public let edge: DockEdge

    public init(origin: CGPoint, edge: DockEdge) {
        self.origin = origin
        self.edge = edge
    }
}

public enum DockPanelPlacement {
    /// Computes the AppKit bottom-left origin and resolved Dock edge for a Dock
    /// preview panel, keeping it clear of both permanently visible and
    /// auto-hidden/magnified Dock icons and clamped within `visibleFrame` even
    /// on negative-origin multi-monitor displays.
    public static func placement(
        panelSize: CGSize,
        iconFrame: CGRect?,
        anchorPoint: CGPoint,
        screenFrame: CGRect,
        visibleFrame: CGRect,
        margin: CGFloat = 12
    ) -> DockPanelLayout {
        let edge = resolvedEdge(
            iconFrame: iconFrame,
            anchorPoint: anchorPoint,
            screenFrame: screenFrame,
            visibleFrame: visibleFrame
        )

        let centerX = iconFrame?.midX ?? anchorPoint.x
        let centerY = iconFrame?.midY ?? anchorPoint.y

        func clamp(_ value: CGFloat, min lower: CGFloat, max upper: CGFloat) -> CGFloat {
            guard upper >= lower else { return lower }
            return Swift.min(Swift.max(value, lower), upper)
        }

        let origin: CGPoint
        switch edge {
        case .left:
            let baseX = Swift.max(visibleFrame.minX, iconFrame?.maxX ?? visibleFrame.minX)
            let x = clamp(
                baseX + margin,
                min: visibleFrame.minX,
                max: visibleFrame.maxX - panelSize.width
            )
            let y = clamp(
                centerY - panelSize.height / 2,
                min: visibleFrame.minY,
                max: visibleFrame.maxY - panelSize.height
            )
            origin = CGPoint(x: x, y: y)

        case .right:
            let baseMaxX = Swift.min(visibleFrame.maxX, iconFrame?.minX ?? visibleFrame.maxX)
            let x = clamp(
                baseMaxX - panelSize.width - margin,
                min: visibleFrame.minX,
                max: visibleFrame.maxX - panelSize.width
            )
            let y = clamp(
                centerY - panelSize.height / 2,
                min: visibleFrame.minY,
                max: visibleFrame.maxY - panelSize.height
            )
            origin = CGPoint(x: x, y: y)

        case .bottom:
            let baseY = Swift.max(visibleFrame.minY, iconFrame?.maxY ?? visibleFrame.minY)
            let x = clamp(
                centerX - panelSize.width / 2,
                min: visibleFrame.minX,
                max: visibleFrame.maxX - panelSize.width
            )
            let y = clamp(
                baseY + margin,
                min: visibleFrame.minY,
                max: visibleFrame.maxY - panelSize.height
            )
            origin = CGPoint(x: x, y: y)
        }
        return DockPanelLayout(origin: origin, edge: edge)
    }

    /// Computes Dock preview panel placement accounting for the panel's
    /// transparent shadow padding and magnified AX tile overhang so the visible
    /// card sits snugly above the Dock edge and covers macOS Dock's redundant
    /// app-name tooltip without overlapping the Dock icons.
    public static func previewPlacement(
        panelSize: CGSize,
        shadowPadding: CGFloat,
        iconFrame: CGRect?,
        anchorPoint: CGPoint,
        screenFrame: CGRect,
        visibleFrame: CGRect,
        visibleEdgeGap: CGFloat = 2
    ) -> DockPanelLayout {
        let edge = resolvedEdge(
            iconFrame: iconFrame,
            anchorPoint: anchorPoint,
            screenFrame: screenFrame,
            visibleFrame: visibleFrame
        )
        let centerX = iconFrame?.midX ?? anchorPoint.x
        let centerY = iconFrame?.midY ?? anchorPoint.y

        func clamp(_ value: CGFloat, min lower: CGFloat, max upper: CGFloat) -> CGFloat {
            guard upper >= lower else { return lower }
            return Swift.min(Swift.max(value, lower), upper)
        }

        // Magnified macOS Dock AX tiles include ~8-15pt of transparent clearance
        // above the visual icon artwork (for example, tilesize=48 magnified to
        // largesize=69 reports ~87pt AX height for a ~72pt visual Dock shelf).
        let baselineTileExtent: CGFloat = 68
        let maximumOverhang: CGFloat = 10

        let origin: CGPoint
        switch edge {
        case .bottom:
            let overhang = iconFrame.map {
                Swift.min(maximumOverhang, Swift.max(0, ($0.height - baselineTileExtent) * 0.5))
            } ?? 0
            let iconVisualTop = iconFrame.map { $0.maxY - overhang } ?? visibleFrame.minY
            let visibleCardBottom = Swift.max(visibleFrame.minY, iconVisualTop) + visibleEdgeGap
            let x = clamp(
                centerX - panelSize.width / 2,
                min: visibleFrame.minX,
                max: visibleFrame.maxX - panelSize.width
            )
            let y = clamp(
                visibleCardBottom - shadowPadding,
                min: screenFrame.minY,
                max: visibleFrame.maxY - panelSize.height
            )
            origin = CGPoint(x: x, y: y)

        case .left:
            let overhang = iconFrame.map {
                Swift.min(maximumOverhang, Swift.max(0, ($0.width - baselineTileExtent) * 0.5))
            } ?? 0
            let iconVisualRight = iconFrame.map { $0.maxX - overhang } ?? visibleFrame.minX
            let visibleCardLeft = Swift.max(visibleFrame.minX, iconVisualRight) + visibleEdgeGap
            let x = clamp(
                visibleCardLeft - shadowPadding,
                min: screenFrame.minX,
                max: visibleFrame.maxX - panelSize.width
            )
            let y = clamp(
                centerY - panelSize.height / 2,
                min: visibleFrame.minY,
                max: visibleFrame.maxY - panelSize.height
            )
            origin = CGPoint(x: x, y: y)

        case .right:
            let overhang = iconFrame.map {
                Swift.min(maximumOverhang, Swift.max(0, ($0.width - baselineTileExtent) * 0.5))
            } ?? 0
            let iconVisualLeft = iconFrame.map { $0.minX + overhang } ?? visibleFrame.maxX
            let visibleCardRight = Swift.min(visibleFrame.maxX, iconVisualLeft) - visibleEdgeGap
            let x = clamp(
                visibleCardRight - panelSize.width + shadowPadding,
                min: visibleFrame.minX,
                max: screenFrame.maxX - panelSize.width
            )
            let y = clamp(
                centerY - panelSize.height / 2,
                min: visibleFrame.minY,
                max: visibleFrame.maxY - panelSize.height
            )
            origin = CGPoint(x: x, y: y)
        }
        return DockPanelLayout(origin: origin, edge: edge)
    }

    private static func resolvedEdge(
        iconFrame: CGRect?,
        anchorPoint: CGPoint,
        screenFrame: CGRect,
        visibleFrame: CGRect
    ) -> DockEdge {
        let bottomInset = visibleFrame.minY - screenFrame.minY
        let leftInset = visibleFrame.minX - screenFrame.minX
        let rightInset = screenFrame.maxX - visibleFrame.maxX
        let largestInset = max(bottomInset, leftInset, rightInset)

        if largestInset >= DockEdgeFilter.minimumVisibleDockInset {
            if leftInset == largestInset {
                return .left
            } else if rightInset == largestInset {
                return .right
            } else {
                return .bottom
            }
        }

        let refPoint = iconFrame.map { CGPoint(x: $0.midX, y: $0.midY) } ?? anchorPoint
        let distBottom = abs(refPoint.y - screenFrame.minY)
        let distLeft = abs(refPoint.x - screenFrame.minX)
        let distRight = abs(screenFrame.maxX - refPoint.x)
        if distLeft < distBottom && distLeft < distRight {
            return .left
        } else if distRight < distBottom && distRight < distLeft {
            return .right
        } else {
            return .bottom
        }
    }

    public static func origin(
        panelSize: CGSize,
        iconFrame: CGRect?,
        anchorPoint: CGPoint,
        screenFrame: CGRect,
        visibleFrame: CGRect,
        margin: CGFloat = 12
    ) -> CGPoint {
        placement(
            panelSize: panelSize,
            iconFrame: iconFrame,
            anchorPoint: anchorPoint,
            screenFrame: screenFrame,
            visibleFrame: visibleFrame,
            margin: margin
        ).origin
    }
}
