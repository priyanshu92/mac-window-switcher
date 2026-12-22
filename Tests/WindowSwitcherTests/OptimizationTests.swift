import AppCore
import AppKit
import CoreGraphics
import PlatformServices
import XCTest

final class OptimizationTests: XCTestCase {
    func testThumbnailPixelSizeDownscalesLargeRetinaFramesWithoutUpscalingSmallOnes() {
        let downscaled = PreviewDimensions.thumbnailPixelSize(
            sourceSize: CGSize(width: 3024, height: 1964),
            maxPixelWidth: 640,
            maxPixelHeight: 440
        )
        XCTAssertLessThanOrEqual(downscaled.width, 640)
        XCTAssertLessThanOrEqual(downscaled.height, 440)
        XCTAssertEqual(downscaled.width / downscaled.height, 3024.0 / 1964.0, accuracy: 0.02)

        let small = PreviewDimensions.thumbnailPixelSize(
            sourceSize: CGSize(width: 320, height: 240),
            maxPixelWidth: 640,
            maxPixelHeight: 440
        )
        XCTAssertEqual(small, CGSize(width: 320, height: 240))
    }

    func testStreamPixelSizeReturnsEvenAspectMatchedDimensions() {
        let standard = PreviewDimensions.streamPixelSize(
            windowSize: CGSize(width: 1920, height: 1080),
            targetHeight: 240
        )
        XCTAssertEqual(standard.width % 2, 0)
        XCTAssertEqual(standard.height % 2, 0)
        XCTAssertEqual(standard.height, 240)
        XCTAssertEqual(Double(standard.width) / Double(standard.height), 16.0 / 9.0, accuracy: 0.03)

        let ultrawide = PreviewDimensions.streamPixelSize(
            windowSize: CGSize(width: 5120, height: 1080),
            targetHeight: 400,
            maxWidth: 960
        )
        XCTAssertLessThanOrEqual(ultrawide.width, 960)
        XCTAssertEqual(ultrawide.width % 2, 0)
        XCTAssertEqual(ultrawide.height % 2, 0)
    }

    func testDockEdgeFilterRejectsCenterAndMenuBarAcrossCoordinateOrigins() {
        let displays = [
            CGRect(x: 0, y: 0, width: 1512, height: 982),
            CGRect(x: 1512, y: 0, width: 2560, height: 1440),
        ]

        // CoreGraphics top-left origin: bottom edge is near maxY, menu bar is near minY.
        XCTAssertTrue(
            DockEdgeFilter.isNearPossibleDockEdge(
                point: CGPoint(x: 750, y: 940),
                screenFrames: displays,
                origin: .topLeft
            )
        )
        XCTAssertFalse(
            DockEdgeFilter.isNearPossibleDockEdge(
                point: CGPoint(x: 750, y: 12),
                screenFrames: displays,
                origin: .topLeft
            )
        )
        XCTAssertFalse(
            DockEdgeFilter.isNearPossibleDockEdge(
                point: CGPoint(x: 750, y: 500),
                screenFrames: displays,
                origin: .topLeft
            )
        )
        XCTAssertTrue(
            DockEdgeFilter.isNearPossibleDockEdge(
                point: CGPoint(x: 4020, y: 700),
                screenFrames: displays,
                origin: .topLeft
            )
        )

        // AppKit bottom-left origin: bottom edge is near minY, menu bar is near maxY.
        XCTAssertTrue(
            DockEdgeFilter.isNearPossibleDockEdge(
                point: CGPoint(x: 750, y: 40),
                screenFrames: displays,
                origin: .bottomLeft
            )
        )
        XCTAssertFalse(
            DockEdgeFilter.isNearPossibleDockEdge(
                point: CGPoint(x: 750, y: 970),
                screenFrames: displays,
                origin: .bottomLeft
            )
        )
        XCTAssertFalse(
            DockEdgeFilter.isNearPossibleDockEdge(
                point: CGPoint(x: 750, y: 500),
                screenFrames: displays,
                origin: .bottomLeft
            )
        )
    }

    func testDockEdgeFilterUsesVisibleFrameInsetToRejectNonDockEdges() {
        // Bottom Dock (74pt tall) on a 1728x1117 display in CoreGraphics top-left coords:
        // menu bar occupies y=0..33, visibleFrame is y=33..1043, Dock is y=1043..1117.
        let cgGeometries = [
            DockScreenGeometry(
                frame: CGRect(x: 0, y: 0, width: 1728, height: 1117),
                visibleFrame: CGRect(x: 0, y: 33, width: 1728, height: 1010)
            ),
        ]

        let detected = DockEdgeFilter.detectedDockEdge(
            screenGeometries: cgGeometries,
            origin: .topLeft
        )
        XCTAssertEqual(detected?.edge, .bottom)
        XCTAssertEqual(detected?.inset ?? 0, 74, accuracy: 0.1)

        // Click on the bottom Dock strip passes.
        XCTAssertTrue(
            DockEdgeFilter.isNearDock(
                point: CGPoint(x: 800, y: 1075),
                screenGeometries: cgGeometries,
                origin: .topLeft
            )
        )
        // Left-edge and right-edge clicks must be rejected when Dock is on the bottom.
        XCTAssertFalse(
            DockEdgeFilter.isNearDock(
                point: CGPoint(x: 20, y: 500),
                screenGeometries: cgGeometries,
                origin: .topLeft
            )
        )
        XCTAssertFalse(
            DockEdgeFilter.isNearDock(
                point: CGPoint(x: 1710, y: 500),
                screenGeometries: cgGeometries,
                origin: .topLeft
            )
        )
        // Click well above the Dock inset + max magnification margin must be rejected.
        XCTAssertFalse(
            DockEdgeFilter.isNearDock(
                point: CGPoint(x: 800, y: 900),
                screenGeometries: cgGeometries,
                origin: .topLeft
            )
        )

        // Auto-hidden Dock (no inset) with configured fallback edge only matches that edge.
        let autoHideGeometries = [
            DockScreenGeometry(
                frame: CGRect(x: 0, y: 0, width: 1728, height: 1117),
                visibleFrame: CGRect(x: 0, y: 33, width: 1728, height: 1084)
            ),
        ]
        XCTAssertNil(
            DockEdgeFilter.detectedDockEdge(
                screenGeometries: autoHideGeometries,
                origin: .topLeft
            )
        )
        XCTAssertTrue(
            DockEdgeFilter.isNearDock(
                point: CGPoint(x: 20, y: 500),
                screenGeometries: autoHideGeometries,
                origin: .topLeft,
                fallbackEdge: .left
            )
        )
        XCTAssertFalse(
            DockEdgeFilter.isNearDock(
                point: CGPoint(x: 800, y: 1100),
                screenGeometries: autoHideGeometries,
                origin: .topLeft,
                fallbackEdge: .left
            )
        )
    }

    func testEscapeClearsActiveDockContextMenuOnly() {
        XCTAssertTrue(
            DockPointerInteraction.shouldClearContextMenu(
                keyCode: 53,
                contextMenuActive: true
            )
        )
        XCTAssertFalse(
            DockPointerInteraction.shouldClearContextMenu(
                keyCode: 53,
                contextMenuActive: false
            )
        )
        XCTAssertFalse(
            DockPointerInteraction.shouldClearContextMenu(
                keyCode: 48,
                contextMenuActive: true
            )
        )
    }

    func testCachedSettingsStoreReflectsSavesAndExternalDefaultsWrites() throws {
        let suiteName = "WindowSwitcherCacheTest-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = UserDefaultsSwitcherSettingsStore(defaults: defaults)
        XCTAssertEqual(store.load(), .default)

        let updated = SwitcherSettings(
            isEnabled: false,
            includeMinimizedWindows: false,
            showWindowTitles: true,
            dockWindowPreviewsEnabled: true
        )
        try store.save(updated)
        XCTAssertEqual(store.load(), updated)

        // Simulate external UserDefaults mutation (for example, `defaults write`).
        let external = SwitcherSettings(
            isEnabled: true,
            includeMinimizedWindows: true,
            showWindowTitles: false,
            dockWindowPreviewsEnabled: false
        )
        let raw = try JSONEncoder().encode(external)
        defaults.set(raw, forKey: "switcherSettings")
        XCTAssertEqual(store.load(), external)
    }

    @MainActor
    func testSwitchableWindowUpdatesInPlaceWithoutReplacingInstance() {
        let icon = NSImage(size: NSSize(width: 16, height: 16))
        let previewA = NSImage(size: NSSize(width: 200, height: 120))
        let previewB = NSImage(size: NSSize(width: 200, height: 120))

        let existing = SwitchableWindow(
            id: "100-1",
            processIdentifier: 100,
            windowIdentifier: 1,
            appName: "Browser",
            appIcon: icon,
            windowTitle: "Tab A",
            preview: previewA,
            isMinimized: false,
            bounds: CGRect(x: 0, y: 0, width: 1200, height: 800)
        )
        let newer = SwitchableWindow(
            id: "100-1",
            processIdentifier: 100,
            windowIdentifier: 1,
            appName: "Browser",
            appIcon: icon,
            windowTitle: "YouTube",
            preview: previewB,
            isMinimized: true,
            bounds: CGRect(x: 10, y: 20, width: 1400, height: 900)
        )

        var titleNotifications = 0
        let cancellable = existing.$windowTitle.dropFirst().sink { _ in
            titleNotifications += 1
        }
        defer { cancellable.cancel() }

        existing.update(from: newer)
        XCTAssertEqual(existing.windowTitle, "YouTube")
        XCTAssertTrue(existing.isMinimized)
        XCTAssertEqual(existing.bounds, newer.bounds)
        XCTAssertTrue(existing.preview === previewB)
        XCTAssertEqual(titleNotifications, 1)

        // Updating with identical metadata should not trigger redundant @Published writes.
        existing.update(from: newer)
        XCTAssertEqual(titleNotifications, 1)
    }
}
