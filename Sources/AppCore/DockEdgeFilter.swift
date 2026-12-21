import CoreGraphics
import Foundation

public enum ScreenCoordinateOrigin: Equatable, Sendable {
    case bottomLeft
    case topLeft
}

public enum DockEdgeFilter {
    public static let defaultEdgeDistance: CGFloat = 180

    public static func isNearPossibleDockEdge(
        point: CGPoint,
        screenFrames: [CGRect],
        origin: ScreenCoordinateOrigin,
        edgeDistance: CGFloat = defaultEdgeDistance
    ) -> Bool {
        guard let frame = screenFrames.first(where: { $0.contains(point) }) else {
            return false
        }

        let nearLeft = point.x - frame.minX <= edgeDistance
        let nearRight = frame.maxX - point.x <= edgeDistance
        let nearBottom: Bool
        switch origin {
        case .bottomLeft:
            nearBottom = point.y - frame.minY <= edgeDistance
        case .topLeft:
            nearBottom = frame.maxY - point.y <= edgeDistance
        }

        return nearBottom || nearLeft || nearRight
    }
}
