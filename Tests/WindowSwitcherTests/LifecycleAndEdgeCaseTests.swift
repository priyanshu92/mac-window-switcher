import AppCore
import AppKit
import CoreGraphics
import PlatformServices
import XCTest

// Compile-time backwards-compatibility check: a v1.0.22 WindowService conformer
// implementing only the original required methods must continue to compile cleanly.
@MainActor
private final class LegacyWindowServiceConformer: WindowService {
    func activeWindowIdentifier() -> String? { nil }
    func focusedWindowIdentifier(in windows: [SwitchableWindow]) -> String? { nil }
    func discoverWindows(
        includeMinimized: Bool,
        processIdentifier: pid_t?,
        refreshPreviews: Bool,
        previewRefreshLimit: Int?
    ) -> [SwitchableWindow] { [] }
    func discoverWindowsAsync(
        includeMinimized: Bool,
        processIdentifier: pid_t?,
        refreshPreviews: Bool,
        previewRefreshLimit: Int?
    ) async -> [SwitchableWindow] { [] }
    func refreshPreviewsAsync(
        for windows: [SwitchableWindow],
        bestResolution: Bool
    ) async -> [CGWindowID: NSImage] { [:] }
    func activate(_ window: SwitchableWindow) {}
    func quitApplication(owning window: SwitchableWindow) {}
    func close(_ window: SwitchableWindow) {}
    func pruneTerminatedProcess(_ processIdentifier: pid_t) {}
}

@MainActor
private final class TrackingWindowServiceConformer: WindowService {
    var activeAsyncCalls = 0
    var prioritizedDiscoverCalls = 0
    var updatePreviewCalls = 0
    var closeAsyncCalls = 0

    func activeWindowIdentifier() -> String? { "sync" }
    func activeWindowIdentifierAsync() async -> String? {
        activeAsyncCalls += 1
        return "async"
    }
    func focusedWindowIdentifier(in windows: [SwitchableWindow]) -> String? { nil }
    func discoverWindows(
        includeMinimized: Bool,
        processIdentifier: pid_t?,
        refreshPreviews: Bool,
        previewRefreshLimit: Int?
    ) -> [SwitchableWindow] { [] }
    func discoverWindowsAsync(
        includeMinimized: Bool,
        processIdentifier: pid_t?,
        refreshPreviews: Bool,
        previewRefreshLimit: Int?
    ) async -> [SwitchableWindow] { [] }
    func discoverWindowsAsync(
        includeMinimized: Bool,
        processIdentifier: pid_t?,
        refreshPreviews: Bool,
        previewRefreshLimit: Int?,
        priority: TaskPriority,
        maxConcurrentPreviewCaptures: Int
    ) async -> [SwitchableWindow] {
        prioritizedDiscoverCalls += 1
        return []
    }
    func refreshPreviewsAsync(
        for windows: [SwitchableWindow],
        bestResolution: Bool
    ) async -> [CGWindowID: NSImage] { [:] }
    @discardableResult
    func updateCachedPreview(
        _ image: NSImage,
        for windowIdentifier: CGWindowID,
        processIdentifier: pid_t?,
        sequence: UInt64?
    ) -> Bool {
        updatePreviewCalls += 1
        return true
    }
    func activate(_ window: SwitchableWindow) {}
    func quitApplication(owning window: SwitchableWindow) {}
    func close(_ window: SwitchableWindow) {}
    func closeAsync(_ window: SwitchableWindow) async -> Bool {
        closeAsyncCalls += 1
        return false
    }
    func pruneTerminatedProcess(_ processIdentifier: pid_t) {}
}

final class LifecycleAndEdgeCaseTests: XCTestCase {
    @MainActor
    func testWindowServiceExistentialDynamicallyDispatchesOptimizedOverrides() async {
        let concrete = TrackingWindowServiceConformer()
        let existential: any WindowService = concrete
        let image = NSImage(size: NSSize(width: 20, height: 20))
        let dummyWindow = SwitchableWindow(
            id: "1-1",
            processIdentifier: 1,
            windowIdentifier: 1,
            appName: "Test",
            appIcon: image,
            windowTitle: "Doc",
            preview: image,
            isMinimized: false,
            bounds: CGRect(x: 0, y: 0, width: 400, height: 300)
        )

        let active = await existential.activeWindowIdentifierAsync()
        XCTAssertEqual(active, "async")
        XCTAssertEqual(concrete.activeAsyncCalls, 1)

        _ = await existential.discoverWindowsAsync(
            includeMinimized: true,
            processIdentifier: nil,
            refreshPreviews: false,
            previewRefreshLimit: nil,
            priority: .utility,
            maxConcurrentPreviewCaptures: 2
        )
        XCTAssertEqual(concrete.prioritizedDiscoverCalls, 1)

        let accepted = existential.updateCachedPreview(
            image,
            for: 1,
            processIdentifier: 1,
            sequence: PreviewCaptureClock.next()
        )
        XCTAssertTrue(accepted)
        XCTAssertEqual(concrete.updatePreviewCalls, 1)

        let closed = await existential.closeAsync(dummyWindow)
        XCTAssertFalse(closed)
        XCTAssertEqual(concrete.closeAsyncCalls, 1)
    }

    @MainActor
    func testMacWindowServicePreviewCacheEnforcesSharedSequenceAndTerminatedPID() {
        let service = MacWindowService()
        let imageA = NSImage(size: NSSize(width: 100, height: 60))
        let imageB = NSImage(size: NSSize(width: 100, height: 60))
        let seq1 = PreviewCaptureClock.next()
        let seq2 = PreviewCaptureClock.next()
        XCTAssertGreaterThan(seq2, seq1)

        // Newer sequence accepted, older sequence rejected.
        XCTAssertTrue(service.updateCachedPreview(imageB, for: 999_001, processIdentifier: 999_001, sequence: seq2))
        XCTAssertFalse(service.updateCachedPreview(imageA, for: 999_001, processIdentifier: 999_001, sequence: seq1))

        // Terminated process rejects subsequent late snapshot writes.
        service.pruneTerminatedProcess(999_001)
        let seq3 = PreviewCaptureClock.next()
        XCTAssertFalse(service.updateCachedPreview(imageB, for: 999_001, processIdentifier: 999_001, sequence: seq3))
    }

    @MainActor
    func testLegacyWindowServiceConformerRemainsCompatible() async {
        let service: any WindowService = LegacyWindowServiceConformer()
        let asyncActive = await service.activeWindowIdentifierAsync()
        XCTAssertNil(asyncActive)
        let discovered = await service.discoverWindowsAsync(
            includeMinimized: true,
            processIdentifier: nil,
            refreshPreviews: false,
            previewRefreshLimit: nil,
            priority: .utility,
            maxConcurrentPreviewCaptures: 2
        )
        XCTAssertTrue(discovered.isEmpty)

        let dummyWindow = SwitchableWindow(
            id: "1-1",
            processIdentifier: 1,
            windowIdentifier: 1,
            appName: "Test",
            appIcon: NSImage(size: NSSize(width: 16, height: 16)),
            windowTitle: "Doc",
            preview: nil,
            isMinimized: false,
            bounds: CGRect(x: 0, y: 0, width: 400, height: 300)
        )
        let peek = await service.captureFullResolutionPeekAsync(for: dummyWindow)
        XCTAssertNil(peek)
    }

    func testCommandTabStateMachinePreventsPlainQAfterTapTimeout() {
        var machine = CommandTabGestureStateMachine()
        let openDecision = machine.handleKeyDown(
            keyCode: 48,
            commandPressed: true,
            shiftPressed: false
        )
        XCTAssertEqual(openDecision, CommandTabKeyDecision(gesture: .cycleForward, suppressEvent: true))
        XCTAssertTrue(machine.gestureIsActive)

        // Simulate tap timeout after user released Command while tap was disabled.
        let timeoutGesture = machine.handleTapDisabled(commandStillPressed: false)
        XCTAssertEqual(timeoutGesture, .cancel)
        XCTAssertFalse(machine.gestureIsActive)

        let plainQ = machine.handleKeyDown(keyCode: 12, commandPressed: false, shiftPressed: false)
        XCTAssertEqual(plainQ, CommandTabKeyDecision(gesture: nil, suppressEvent: false))

        // Even if gestureIsActive were somehow still true, unmodified Q must cancel & pass through.
        _ = machine.handleKeyDown(keyCode: 48, commandPressed: true, shiftPressed: false)
        let lostCommandQ = machine.handleKeyDown(keyCode: 12, commandPressed: false, shiftPressed: false)
        XCTAssertEqual(lostCommandQ, CommandTabKeyDecision(gesture: .cancel, suppressEvent: false))
        XCTAssertFalse(machine.gestureIsActive)
    }

    func testLiveStreamSyncPlanPreservesStartingStreamsAndStopsRemovedOnes() {
        let requests = (1...8).map {
            LiveStreamRequest(
                windowIdentifier: CGWindowID($0),
                targetPixelSize: CGSize(width: 400, height: 240)
            )
        }

        // First tick starts all 8 windows.
        let firstPlan = LiveStreamSyncPlan.plan(
            requests: requests,
            trackedIdentifiers: [],
            cooledDownIdentifiers: [],
            maximumConcurrentStreams: 8
        )
        XCTAssertTrue(firstPlan.identifiersToStop.isEmpty)
        XCTAssertEqual(firstPlan.requestsToStart.count, 8)

        // Repeated 500ms tick while all 8 are still starting must NOT stop or restart them.
        let secondPlan = LiveStreamSyncPlan.plan(
            requests: requests,
            trackedIdentifiers: Set(1...8),
            cooledDownIdentifiers: [],
            maximumConcurrentStreams: 8
        )
        XCTAssertTrue(secondPlan.identifiersToStop.isEmpty)
        XCTAssertTrue(secondPlan.requestsToStart.isEmpty)

        // Changing to empty requests stops all pending/active sessions.
        let emptyPlan = LiveStreamSyncPlan.plan(
            requests: [],
            trackedIdentifiers: Set(1...8),
            cooledDownIdentifiers: [],
            maximumConcurrentStreams: 8
        )
        XCTAssertEqual(emptyPlan.identifiersToStop, Set(1...8))
        XCTAssertTrue(emptyPlan.requestsToStart.isEmpty)

        // Windows in failure cooldown are skipped.
        let cooledPlan = LiveStreamSyncPlan.plan(
            requests: requests,
            trackedIdentifiers: [1, 2],
            cooledDownIdentifiers: [3, 4],
            maximumConcurrentStreams: 8
        )
        XCTAssertEqual(Set(cooledPlan.requestsToStart.map(\.windowIdentifier)), Set([5, 6, 7, 8]))
    }

    func testAutoHideDockPlacementAvoidsIconOverlapAcrossEdgesAndNegativeOrigins() {
        // Negative-origin secondary display with auto-hidden Dock (visibleFrame == frame).
        let screen = CGRect(x: -1440, y: 0, width: 1440, height: 900)
        let panelSize = CGSize(width: 300, height: 180)

        // Bottom auto-hidden Dock icon (64pt tall).
        let bottomIcon = CGRect(x: -800, y: 0, width: 64, height: 64)
        let bottomOrigin = DockPanelPlacement.origin(
            panelSize: panelSize,
            iconFrame: bottomIcon,
            anchorPoint: CGPoint(x: bottomIcon.midX, y: bottomIcon.midY),
            screenFrame: screen,
            visibleFrame: screen
        )
        XCTAssertGreaterThanOrEqual(bottomOrigin.y, bottomIcon.maxY + 12)
        XCTAssertGreaterThanOrEqual(bottomOrigin.x, screen.minX)
        XCTAssertLessThanOrEqual(bottomOrigin.x + panelSize.width, screen.maxX)

        // Left auto-hidden Dock icon (64pt wide).
        let leftIcon = CGRect(x: -1440, y: 400, width: 64, height: 64)
        let leftOrigin = DockPanelPlacement.origin(
            panelSize: panelSize,
            iconFrame: leftIcon,
            anchorPoint: CGPoint(x: leftIcon.midX, y: leftIcon.midY),
            screenFrame: screen,
            visibleFrame: screen
        )
        XCTAssertGreaterThanOrEqual(leftOrigin.x, leftIcon.maxX + 12)

        // Right auto-hidden Dock icon (64pt wide).
        let rightIcon = CGRect(x: -64, y: 400, width: 64, height: 64)
        let rightOrigin = DockPanelPlacement.origin(
            panelSize: panelSize,
            iconFrame: rightIcon,
            anchorPoint: CGPoint(x: rightIcon.midX, y: rightIcon.midY),
            screenFrame: screen,
            visibleFrame: screen
        )
        XCTAssertLessThanOrEqual(rightOrigin.x + panelSize.width, rightIcon.minX - 12)
    }

    func testSmallInsetTreatedAsAutoHideAndMagnifiedIconMatches() {
        // 4pt inset (hidden Dock safe area) must be treated as auto-hide, not a 4pt visible Dock.
        let hiddenWithSmallInset = [
            DockScreenGeometry(
                frame: CGRect(x: 0, y: 0, width: 1728, height: 1117),
                visibleFrame: CGRect(x: 0, y: 33, width: 1728, height: 1080)
            ),
        ]
        XCTAssertNil(
            DockEdgeFilter.detectedDockEdge(
                screenGeometries: hiddenWithSmallInset,
                origin: .topLeft
            )
        )

        // 128pt magnified icon on a 44pt visible bottom Dock must remain inside the detection strip.
        let smallBottomDock = [
            DockScreenGeometry(
                frame: CGRect(x: 0, y: 0, width: 1728, height: 1117),
                visibleFrame: CGRect(x: 0, y: 33, width: 1728, height: 1040)
            ),
        ]
        XCTAssertTrue(
            DockEdgeFilter.isNearDock(
                point: CGPoint(x: 800, y: 1117 - 120),
                screenGeometries: smallBottomDock,
                origin: .topLeft
            )
        )

        // Extreme bottom-edge cursor (dead zone y=1116) clamps inward by 8pt.
        let clamped = DockEdgeFilter.inwardClampedPoint(
            CGPoint(x: 800, y: 1116.5),
            screenGeometries: smallBottomDock,
            origin: .topLeft
        )
        XCTAssertLessThanOrEqual(clamped.y, 1117 - 8)
    }

    func testDockPointerInteractionPreservesModifiedClicksAndReturnMenuDismissal() {
        XCTAssertEqual(
            DockPointerInteraction.action(
                button: .primary,
                controlPressed: false,
                commandPressed: true
            ),
            .ignore
        )
        XCTAssertEqual(
            DockPointerInteraction.action(
                button: .primary,
                controlPressed: false,
                optionPressed: true
            ),
            .ignore
        )
        XCTAssertEqual(
            DockPointerInteraction.action(
                button: .primary,
                controlPressed: false,
                shiftPressed: true
            ),
            .ignore
        )
        XCTAssertTrue(
            DockPointerInteraction.shouldClearContextMenu(
                keyCode: 36,
                contextMenuActive: true
            )
        )
        XCTAssertTrue(
            DockPointerInteraction.shouldClearContextMenu(
                keyCode: 76,
                contextMenuActive: true
            )
        )
    }

    func testDockPreviewMotionSelectsEntranceVersusLateralSlide() {
        XCTAssertEqual(
            DockPreviewMotion.transitionKind(
                wasDockPreviewVisible: false,
                isDismissing: false,
                sameScreen: false,
                currentAlpha: 0
            ),
            .enterFromDockEdge
        )
        XCTAssertEqual(
            DockPreviewMotion.transitionKind(
                wasDockPreviewVisible: true,
                isDismissing: false,
                sameScreen: true,
                currentAlpha: 1.0
            ),
            .slideToTarget
        )
        XCTAssertEqual(
            DockPreviewMotion.transitionKind(
                wasDockPreviewVisible: true,
                isDismissing: false,
                sameScreen: false,
                currentAlpha: 1.0
            ),
            .enterFromDockEdge
        )
        XCTAssertEqual(
            DockPreviewMotion.transitionKind(
                wasDockPreviewVisible: false,
                isDismissing: true,
                sameScreen: true,
                currentAlpha: 0.7
            ),
            .slideToTarget
        )
        XCTAssertEqual(
            DockPreviewMotion.transitionKind(
                wasDockPreviewVisible: false,
                isDismissing: true,
                sameScreen: true,
                currentAlpha: 0.1
            ),
            .enterFromDockEdge
        )
    }

    func testDockPreviewMotionOffsetsFromActiveDockEdgeAndRespectsReduceMotion() {
        let target = CGRect(x: 400, y: 90, width: 320, height: 180)

        let bottomStart = DockPreviewMotion.entranceStartFrame(
            targetFrame: target,
            edge: .bottom,
            offset: 18
        )
        XCTAssertEqual(bottomStart, CGRect(x: 400, y: 72, width: 320, height: 180))

        let leftStart = DockPreviewMotion.entranceStartFrame(
            targetFrame: target,
            edge: .left,
            offset: 18
        )
        XCTAssertEqual(leftStart, CGRect(x: 382, y: 90, width: 320, height: 180))

        let rightStart = DockPreviewMotion.entranceStartFrame(
            targetFrame: target,
            edge: .right,
            offset: 18
        )
        XCTAssertEqual(rightStart, CGRect(x: 418, y: 90, width: 320, height: 180))

        let reduced = DockPreviewMotion.entranceStartFrame(
            targetFrame: target,
            edge: .bottom,
            offset: 18,
            reduceMotion: true
        )
        XCTAssertEqual(reduced, target)

        let dismissBottom = DockPreviewMotion.dismissalEndFrame(
            currentFrame: target,
            edge: .bottom,
            offset: 10
        )
        XCTAssertEqual(dismissBottom, CGRect(x: 400, y: 80, width: 320, height: 180))
    }

    func testWindowPeekPlacementResolvesMultiMonitorCoordinatesAndDisconnectedFallback() throws {
        // Primary 1440x900 at (0,0), external left 1920x1080 top-aligned with primary,
        // and external above 2560x1440 directly above primary.
        let primary = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let leftDisplay = CGRect(x: -1920, y: -180, width: 1920, height: 1080)
        let upperDisplay = CGRect(x: 0, y: 900, width: 2560, height: 1440)
        let screens = [primary, leftDisplay, upperDisplay]

        // Window on left display in CG coordinates: top 50pt below primary top (y_cg = 50).
        let leftWindowCG = CGRect(x: -1800, y: 50, width: 800, height: 600)
        let leftLayout = try XCTUnwrap(
            WindowPeekPlacement.resolve(
                windowBoundsCG: leftWindowCG,
                screenFramesAppKit: screens,
                primaryScreenHeight: 900,
                fallbackVisibleFrameAppKit: primary
            )
        )
        XCTAssertEqual(leftLayout.frame, CGRect(x: -1800, y: 250, width: 800, height: 600))
        XCTAssertEqual(leftLayout.targetScreenIndex, 1)

        // Window on upper display in CG coordinates: top at y_cg = -1440 (top of upper display).
        let upperWindowCG = CGRect(x: 100, y: -1440, width: 1200, height: 800)
        let upperLayout = try XCTUnwrap(
            WindowPeekPlacement.resolve(
                windowBoundsCG: upperWindowCG,
                screenFramesAppKit: screens,
                primaryScreenHeight: 900,
                fallbackVisibleFrameAppKit: primary
            )
        )
        XCTAssertEqual(upperLayout.frame, CGRect(x: 100, y: 1540, width: 1200, height: 800))
        XCTAssertEqual(upperLayout.targetScreenIndex, 2)

        // Window spanning primary and left displays picks the display containing most of its area.
        let spanningCG = CGRect(x: -200, y: 100, width: 800, height: 500)
        let spanningLayout = try XCTUnwrap(
            WindowPeekPlacement.resolve(
                windowBoundsCG: spanningCG,
                screenFramesAppKit: screens,
                primaryScreenHeight: 900,
                fallbackVisibleFrameAppKit: primary
            )
        )
        XCTAssertEqual(spanningLayout.targetScreenIndex, 0)

        // Disconnected-monitor window falls back to fitted frame centered inside fallback visibleFrame.
        let offscreenCG = CGRect(x: 5000, y: 100, width: 2000, height: 1200)
        let fallbackLayout = try XCTUnwrap(
            WindowPeekPlacement.resolve(
                windowBoundsCG: offscreenCG,
                screenFramesAppKit: screens,
                primaryScreenHeight: 900,
                fallbackVisibleFrameAppKit: primary
            )
        )
        XCTAssertEqual(fallbackLayout.targetScreenIndex, 0)
        XCTAssertLessThanOrEqual(fallbackLayout.frame.width, primary.width)
        XCTAssertLessThanOrEqual(fallbackLayout.frame.height, primary.height)
        XCTAssertTrue(primary.contains(fallbackLayout.frame))
    }

    func testDockPreviewPlacementSitsSnuglyAboveDockToCoverTooltipWithoutOverlappingIcons() {
        let screen = CGRect(x: 0, y: 0, width: 1728, height: 1117)
        let visible = CGRect(x: 0, y: 74, width: 1728, height: 1010)
        let panelSize = CGSize(width: 240, height: 180)
        let shadowPadding: CGFloat = 12

        // Magnified Dock icon (tilesize=48, largesize=69 -> AX height 87, maxY 92, visual Dock shelf ~77pt, tooltip 87..115pt).
        let magnifiedIcon = CGRect(x: 644, y: 5, width: 70, height: 87)
        let magnified = DockPanelPlacement.previewPlacement(
            panelSize: panelSize,
            shadowPadding: shadowPadding,
            iconFrame: magnifiedIcon,
            anchorPoint: CGPoint(x: magnifiedIcon.midX, y: magnifiedIcon.midY),
            screenFrame: screen,
            visibleFrame: visible
        )
        let magnifiedVisibleBottom = magnified.origin.y + shadowPadding
        XCTAssertEqual(magnified.edge, .bottom)
        XCTAssertGreaterThan(magnifiedVisibleBottom, 77)
        XCTAssertLessThan(magnifiedVisibleBottom, 87)

        // Unmagnified Dock icon (height 68, maxY 73, visibleFrame.minY 74, tooltip ~78..106pt).
        let normalIcon = CGRect(x: 644, y: 5, width: 52, height: 68)
        let normal = DockPanelPlacement.previewPlacement(
            panelSize: panelSize,
            shadowPadding: shadowPadding,
            iconFrame: normalIcon,
            anchorPoint: CGPoint(x: normalIcon.midX, y: normalIcon.midY),
            screenFrame: screen,
            visibleFrame: visible
        )
        let normalVisibleBottom = normal.origin.y + shadowPadding
        XCTAssertEqual(normal.edge, .bottom)
        XCTAssertGreaterThanOrEqual(normalVisibleBottom, visible.minY)
        XCTAssertLessThanOrEqual(normalVisibleBottom, 78)
    }
}
