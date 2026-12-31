import AppCore
import AppKit
import PlatformServices
import SwiftUI

enum DockClickResult {
    case noWindows
    case activatedWindow
    case presentedWindows
}

@MainActor
final class SwitcherController {
    private static let cardSpacing: CGFloat = 12
    private static let panelPadding: CGFloat = 18
    private static let captionHeight: CGFloat = 44
    private static let commandTabLiveStreamDelayNanoseconds: UInt64 = 250_000_000
    private static let startupWarmupDelayNanoseconds: UInt64 = 3_000_000_000
    private static let closeSuppressionTTL: Duration = .seconds(2.5)

    private let windowService: any WindowService
    private let settingsStore: SwitcherSettingsStore
    private let liveStreamManager: LiveWindowStreamManager
    private let windowPeekController: WindowPeekOverlayController
    private let viewModel = SwitcherViewModel()
    private let panel: NSPanel
    private var hostingController: NSHostingController<SwitcherView>!
    private var liveRefreshTimer: Timer?
    private var asyncRefreshTask: Task<Void, Never>?
    private var asyncPreviewRefreshTask: Task<Void, Never>?
    private var coldGlobalLoadTask: Task<Void, Never>?
    private var dockHoverLoadTask: Task<Void, Never>?
    private var selectedPreviewRefreshTask: Task<Void, Never>?
    private var liveStreamStartTask: Task<Void, Never>?
    private var activeWindowObservationTask: Task<Void, Never>?
    private var warmUpTask: Task<Void, Never>?
    private var refreshInFlight = false
    private var refreshPending = false
    private var refreshPendingPreserveSelection = true
    private var activeRefreshRequestID: UInt64 = 0
    private var previewRefreshInFlight = false
    private var previewRefreshPending = false
    private var previewRefreshPendingBestResolution = true
    private var previewRefreshPendingOnlyUncovered = true
    private var activePreviewRefreshRequestID: UInt64 = 0
    private var coldInitialMovingForward = true
    private var coldAdditionalSteps = 0
    private var pendingColdCommit = false
    private var isColdGlobalLoading = false
    private var isGlobalWindowListProvisional = false
    private var globalInitialMovingForward = true
    private var userNavigatedManuallyInSession = false
    private var pendingProvisionalCommit = false
    private var isDockWindowListProvisional = false
    private var intendedDockProcessIdentifier: pid_t?
    private var dockHoverGeneration: UInt64 = 0
    private var menuOutsideClickMonitor: Any?
    private var menuLocalKeyMonitor: Any?
    private var lastObservedActiveWindowIdentifier: String?
    private var sessionScreen: NSScreen?
    private var sessionOriginWindowIdentifier: String?
    private var dockProcessIdentifier: pid_t?
    private var dockIconFrame: CGRect?
    private var dockAnchorPoint: NSPoint?
    private var dockTargetPanelFrame: NSRect?
    private var dockLastEdge: DockEdge?
    private var dockLastScreenID: CGDirectDisplayID?
    private var panelAnimationGeneration: UInt64 = 0
    private var isDismissingDockPreview = false
    private var suppressedDockWindowExpirations: [String: ContinuousClock.Instant] = [:]
    private var cachedGlobalWindows: [SwitchableWindow] = []
    private var cachedDockWindowsByProcess: [pid_t: [SwitchableWindow]] = [:]
    private var windowSwitchRecency = WindowSwitchRecency()
    private var sessionToken: UInt64 = 0
    private var isMenuSession = false
    private var isLiveStreamingGlobal = false

    var onMenuSessionChanged: ((Bool) -> Void)?
    var onDockPreviewVisibilityChanged: ((Bool) -> Void)?
    var onDockPanelFrameChanged: ((CGRect?) -> Void)?

    init(
        windowService: any WindowService,
        settingsStore: SwitcherSettingsStore,
        liveStreamManager: LiveWindowStreamManager = LiveWindowStreamManager()
    ) {
        self.windowService = windowService
        self.settingsStore = settingsStore
        self.liveStreamManager = liveStreamManager
        self.windowPeekController = WindowPeekOverlayController(windowService: windowService)

        panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 288, height: 306),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.level = .popUpMenu
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        panel.hidesOnDeactivate = false

        let view = SwitcherView(
            model: viewModel,
            liveStreamManager: liveStreamManager,
            onSelect: { [weak self] index in
                self?.selectAndCommit(index)
            },
            onHover: { [weak self] windowID in
                self?.handleDockPreviewHover(windowID: windowID)
            },
            onClose: { [weak self] index in
                self?.closeDockWindow(at: index)
            }
        )
        hostingController = NSHostingController(rootView: view)
        // We size and animate the panel frame explicitly; prevent SwiftUI from
        // snapping window bounds during entrance and icon-switch animations.
        hostingController.sizingOptions = []
        hostingController.view.wantsLayer = true
        hostingController.view.layer?.backgroundColor = NSColor.clear.cgColor
        hostingController.view.layer?.cornerRadius = 34
        hostingController.view.layer?.cornerCurve = .continuous
        hostingController.view.layer?.masksToBounds = true
        panel.contentViewController = hostingController

        liveStreamManager.onSnapshotCaptured = { [weak self] windowIdentifier, image, sequence in
            self?.applyLivePreviewSnapshot(image, for: windowIdentifier, sequence: sequence)
        }
    }

    func handle(_ gesture: CommandTabGesture) {
        switch gesture {
        case .cycleForward:
            cycle(by: 1)
        case .cycleBackward:
            cycle(by: -1)
        case .commit:
            commit()
        case .cancel:
            cancel()
        case .quitSelected:
            quitSelectedApplication()
        }
    }

    func observeActiveWindow() {
        guard !panel.isVisible else { return }

        activeWindowObservationTask?.cancel()
        activeWindowObservationTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let identifier = await self.windowService.activeWindowIdentifierAsync()
            guard
                !Task.isCancelled,
                !self.panel.isVisible,
                let identifier,
                identifier != self.lastObservedActiveWindowIdentifier
            else {
                return
            }
            self.lastObservedActiveWindowIdentifier = identifier
            self.windowSwitchRecency.recordActivation(identifier)
        }
    }

    func handleApplicationTerminated(processIdentifier: pid_t) {
        windowService.pruneTerminatedProcess(processIdentifier)
        cachedGlobalWindows.removeAll { $0.processIdentifier == processIdentifier }
        cachedDockWindowsByProcess.removeValue(forKey: processIdentifier)
        if dockProcessIdentifier == processIdentifier {
            dismissCurrentDockPanelPreservingOtherHover(for: processIdentifier)
        }
    }

    func warmCacheInBackground() {
        warmUpTask?.cancel()
        warmUpTask = Task { @MainActor [weak self] in
            // Delay initial cache warm-up so login-item launch never competes with
            // macOS session restoration or WindowServer startup.
            try? await Task.sleep(nanoseconds: Self.startupWarmupDelayNanoseconds)
            guard !Task.isCancelled, let self, !self.panel.isVisible else { return }

            let settings = self.settingsStore.load()
            let discovered = await self.windowService.discoverWindowsAsync(
                includeMinimized: settings.includeMinimizedWindows,
                processIdentifier: nil,
                refreshPreviews: false,
                previewRefreshLimit: nil,
                priority: .utility,
                maxConcurrentPreviewCaptures: 2
            )
            guard !Task.isCancelled, !self.panel.isVisible else { return }
            self.cachedGlobalWindows = discovered
            self.rebuildCachedDockWindows(from: discovered)
            let currentIdentifier = await self.windowService.activeWindowIdentifierAsync()
            guard !Task.isCancelled, !self.panel.isVisible else { return }
            _ = self.windowSwitchRecency.reconcile(
                discoveredWindowIdentifiers: discovered.map(\.id),
                currentWindowIdentifier: currentIdentifier,
                minimizedWindowIdentifiers: Set(
                    discovered.lazy.filter(\.isMinimized).map(\.id)
                )
            )
            self.warmUpTask = nil
        }
    }

    func showForMenu() {
        cancelPendingDockLoad()
        prepareSession(menuSession: true)
        if !cachedGlobalWindows.isEmpty {
            let settings = settingsStore.load()
            viewModel.showWindowTitles = settings.showWindowTitles
            applyDiscoveredWindows(cachedGlobalWindows, selectedIdentifier: nil)
            viewModel.selectedIndex = 0
            showPanel()
            installMenuDismissMonitors()
            scheduleAsyncPreviewRefresh(bestResolution: true, onlyUncovered: false)
            isLiveStreamingGlobal = true
            syncLiveStreams()
            loadWindowsAsync(preservingSelection: true)
            return
        }

        let token = sessionToken
        showPanel()
        installMenuDismissMonitors()
        let settings = settingsStore.load()
        viewModel.showWindowTitles = settings.showWindowTitles
        coldGlobalLoadTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let discovered = await self.windowService.discoverWindowsAsync(
                includeMinimized: settings.includeMinimizedWindows,
                processIdentifier: nil,
                refreshPreviews: false,
                previewRefreshLimit: nil
            )
            guard !Task.isCancelled, self.sessionToken == token, self.panel.isVisible else {
                return
            }
            self.coldGlobalLoadTask = nil
            self.applyDiscoveredWindows(discovered, selectedIdentifier: nil)
            self.viewModel.selectedIndex = 0
            self.sizeAndPositionPanel()
            self.isLiveStreamingGlobal = true
            self.syncLiveStreams()
            self.scheduleAsyncPreviewRefresh(bestResolution: true, onlyUncovered: true)
        }
    }

    var isShowingAnyDockPreview: Bool {
        panel.isVisible && dockProcessIdentifier != nil && !isDismissingDockPreview
    }

    var isShowingGlobalSwitcher: Bool {
        (panel.isVisible && dockProcessIdentifier == nil && !isDismissingDockPreview)
            || isColdGlobalLoading
            || pendingProvisionalCommit
    }

    func cancelPendingDockLoad() {
        dockHoverGeneration &+= 1
        intendedDockProcessIdentifier = nil
        dockHoverLoadTask?.cancel()
        dockHoverLoadTask = nil
    }

    func showDockWindows(
        processIdentifier: pid_t,
        iconFrame: CGRect? = nil,
        anchorPoint: NSPoint? = nil
    ) {
        // Never allow passive Dock hovering to hijack an active Command-Tab or menu session.
        guard !isShowingGlobalSwitcher else { return }

        dockHoverGeneration &+= 1
        let expectedGeneration = dockHoverGeneration
        intendedDockProcessIdentifier = processIdentifier
        dockHoverLoadTask?.cancel()
        dockHoverLoadTask = nil

        let resolvedAnchor = anchorPoint
            ?? iconFrame.map { NSPoint(x: $0.midX, y: $0.midY) }
            ?? NSEvent.mouseLocation
        let cachedWindows = cachedDockWindows(for: processIdentifier)

        if !cachedWindows.isEmpty {
            // Fast path: swap immediately to cached windows (with up-to-date live
            // snapshots) on MainActor with zero blocking IPC, then reconcile
            // window list changes asynchronously in the background.
            let targetScreen = screenContainingPointer()
            let transition = resolveDockTransition(for: targetScreen)
            prepareDockSession(
                processIdentifier: processIdentifier,
                iconFrame: iconFrame,
                anchorPoint: resolvedAnchor,
                stopStreamsImmediately: false
            )
            isDockWindowListProvisional = true
            let settings = settingsStore.load()
            viewModel.showWindowTitles = settings.showWindowTitles
            let orderedCached = orderedDockWindows(
                from: cachedWindows,
                previouslyDisplayed: []
            )
            viewModel.windows = orderedCached
            viewModel.selectedIndex = -1
            showPanel(dockTransition: transition)
            syncLiveStreams()
            loadWindowsAsync(preservingSelection: false)
            scheduleAsyncPreviewRefresh(bestResolution: false, onlyUncovered: true)
            return
        }

        // Cold path: keep any existing Dock preview visible while discovering
        // windows off the main thread so switching never flickers or stalls UI.
        let settings = settingsStore.load()
        dockHoverLoadTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let discovered = await self.windowService.discoverWindowsAsync(
                includeMinimized: settings.includeMinimizedWindows,
                processIdentifier: processIdentifier,
                refreshPreviews: false,
                previewRefreshLimit: nil
            )
            guard
                !Task.isCancelled,
                !self.isShowingGlobalSwitcher,
                self.dockHoverGeneration == expectedGeneration,
                self.intendedDockProcessIdentifier == processIdentifier
            else {
                return
            }
            self.dockHoverLoadTask = nil
            self.cachedDockWindowsByProcess[processIdentifier] = discovered
            guard !discovered.isEmpty else {
                // Hovered running app has zero open windows: dismiss whatever
                // Dock preview was previously showing so stale cards don't linger.
                if self.dockProcessIdentifier != nil {
                    self.dismissDockPreview(animated: true)
                }
                return
            }

            let targetScreen = self.screenContainingPointer()
            let transition = self.resolveDockTransition(for: targetScreen)
            self.prepareDockSession(
                processIdentifier: processIdentifier,
                iconFrame: iconFrame,
                anchorPoint: resolvedAnchor,
                stopStreamsImmediately: false
            )
            self.isDockWindowListProvisional = false
            self.viewModel.showWindowTitles = settings.showWindowTitles
            self.applyDiscoveredWindows(discovered, selectedIdentifier: nil)
            self.viewModel.selectedIndex = -1
            self.showPanel(dockTransition: transition)
            self.syncLiveStreams()
            self.scheduleAsyncPreviewRefresh(bestResolution: false, onlyUncovered: true)
        }
    }

    func handleDockClick(
        processIdentifier: pid_t,
        iconFrame: CGRect? = nil,
        anchorPoint: NSPoint? = nil
    ) -> DockClickResult {
        cancelPendingDockLoad()

        // Only trust the displayed Dock list directly once fresh reconciliation
        // has confirmed it (never commit a click from a stale provisional cache).
        if
            isShowingDockWindows(processIdentifier: processIdentifier),
            !isDockWindowListProvisional,
            !viewModel.windows.isEmpty
        {
            switch viewModel.windows.count {
            case 1:
                let window = viewModel.windows[0]
                windowSwitchRecency.recordSelection(window.id)
                clearSession()
                windowService.activate(window)
                return .activatedWindow
            default:
                return .presentedWindows
            }
        }

        let resolvedAnchor = anchorPoint
            ?? iconFrame.map { NSPoint(x: $0.midX, y: $0.midY) }
            ?? NSEvent.mouseLocation
        let transition = resolveDockTransition(for: screenContainingPointer())
        prepareDockSession(
            processIdentifier: processIdentifier,
            iconFrame: iconFrame,
            anchorPoint: resolvedAnchor,
            stopStreamsImmediately: false
        )
        loadWindowsSync(
            preservingSelection: false,
            refreshCachedPreviews: false
        )
        isDockWindowListProvisional = false

        switch viewModel.windows.count {
        case 0:
            cancel()
            return .noWindows
        case 1:
            let window = viewModel.windows[0]
            windowSwitchRecency.recordSelection(window.id)
            clearSession()
            windowService.activate(window)
            return .activatedWindow
        default:
            viewModel.selectedIndex = -1
            showPanel(dockTransition: transition)
            syncLiveStreams()
            scheduleAsyncPreviewRefresh(bestResolution: false, onlyUncovered: true)
            return .presentedWindows
        }
    }

    func dismissDockPreview(animated: Bool = false) {
        cancelPendingDockLoad()
        guard dockProcessIdentifier != nil else { return }
        guard animated, panel.isVisible else {
            cancel()
            return
        }

        sessionToken &+= 1
        panelAnimationGeneration &+= 1
        let expectedAnimGeneration = panelAnimationGeneration
        stopLiveUpdates()
        asyncRefreshTask?.cancel()
        asyncRefreshTask = nil
        asyncPreviewRefreshTask?.cancel()
        asyncPreviewRefreshTask = nil
        refreshInFlight = false
        refreshPending = false
        activeRefreshRequestID &+= 1
        previewRefreshInFlight = false
        previewRefreshPending = false
        activePreviewRefreshRequestID &+= 1
        selectedPreviewRefreshTask?.cancel()
        selectedPreviewRefreshTask = nil
        liveStreamStartTask?.cancel()
        liveStreamStartTask = nil
        liveStreamManager.stopAll()
        windowPeekController.hide(animated: true)

        dockProcessIdentifier = nil
        dockIconFrame = nil
        dockAnchorPoint = nil
        dockTargetPanelFrame = nil
        isDockWindowListProvisional = false
        suppressedDockWindowExpirations.removeAll()
        viewModel.hoveredWindowID = nil
        isDismissingDockPreview = true

        onDockPanelFrameChanged?(nil)
        onDockPreviewVisibilityChanged?(false)

        let endFrame = DockPreviewMotion.dismissalEndFrame(
            currentFrame: panel.frame,
            edge: dockLastEdge ?? .bottom,
            reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        )
        NSAnimationContext.runAnimationGroup(
            { context in
                context.duration = DockPreviewMotion.dismissalDuration
                context.timingFunction = CAMediaTimingFunction(name: .easeIn)
                panel.animator().setFrame(endFrame, display: true)
                panel.animator().alphaValue = 0
            },
            completionHandler: { [weak self] in
                Task { @MainActor [weak self] in
                    guard
                        let self,
                        self.panelAnimationGeneration == expectedAnimGeneration,
                        self.isDismissingDockPreview
                    else {
                        return
                    }
                    self.isDismissingDockPreview = false
                    self.dockLastEdge = nil
                    self.dockLastScreenID = nil
                    self.panel.orderOut(nil)
                    self.resetPanelAlphaImmediately(1.0)
                    self.viewModel.windows = []
                    self.viewModel.needsVerticalScroll = false
                    self.viewModel.needsHorizontalScroll = false
                    self.viewModel.isDockPreview = false
                    self.viewModel.showsCloseButtons = false
                    self.hostingController.view.layer?.masksToBounds = true
                    self.panel.hasShadow = true
                }
            }
        )
    }

    func isShowingDockWindows(processIdentifier: pid_t) -> Bool {
        panel.isVisible && dockProcessIdentifier == processIdentifier && !isDismissingDockPreview
    }

    func isPointerInsideDockPanel() -> Bool {
        guard panel.isVisible, dockProcessIdentifier != nil, !isDismissingDockPreview else {
            return false
        }
        let pointer = NSEvent.mouseLocation
        if panel.frame.insetBy(dx: -8, dy: -8).contains(pointer) {
            return true
        }
        if let targetFrame = dockTargetPanelFrame, targetFrame.insetBy(dx: -8, dy: -8).contains(pointer) {
            return true
        }
        return false
    }

    func cancel() {
        clearSession()
    }

    private func clearSession(
        cancelPendingHover: Bool = true,
        hidePeek: Bool = true
    ) {
        sessionToken &+= 1
        panelAnimationGeneration &+= 1
        isDismissingDockPreview = false
        stopLiveUpdates()
        if cancelPendingHover {
            cancelPendingDockLoad()
        }
        if hidePeek {
            windowPeekController.hide(animated: false)
        }
        coldGlobalLoadTask?.cancel()
        coldGlobalLoadTask = nil
        isColdGlobalLoading = false
        coldInitialMovingForward = true
        coldAdditionalSteps = 0
        pendingColdCommit = false
        isGlobalWindowListProvisional = false
        globalInitialMovingForward = true
        userNavigatedManuallyInSession = false
        pendingProvisionalCommit = false
        asyncRefreshTask?.cancel()
        asyncRefreshTask = nil
        asyncPreviewRefreshTask?.cancel()
        asyncPreviewRefreshTask = nil
        refreshInFlight = false
        refreshPending = false
        activeRefreshRequestID &+= 1
        previewRefreshInFlight = false
        previewRefreshPending = false
        activePreviewRefreshRequestID &+= 1
        selectedPreviewRefreshTask?.cancel()
        selectedPreviewRefreshTask = nil
        liveStreamStartTask?.cancel()
        liveStreamStartTask = nil
        liveStreamManager.stopAll()
        removeMenuDismissMonitors()
        if isMenuSession {
            isMenuSession = false
            onMenuSessionChanged?(false)
        }
        isLiveStreamingGlobal = false
        isDockWindowListProvisional = false
        resetPanelAlphaImmediately(1.0)
        panel.orderOut(nil)
        viewModel.windows = []
        viewModel.hoveredWindowID = nil
        viewModel.needsVerticalScroll = false
        viewModel.needsHorizontalScroll = false
        sessionScreen = nil
        sessionOriginWindowIdentifier = nil
        let hadDockPreview = dockProcessIdentifier != nil
        dockProcessIdentifier = nil
        dockIconFrame = nil
        dockAnchorPoint = nil
        dockTargetPanelFrame = nil
        dockLastEdge = nil
        dockLastScreenID = nil
        suppressedDockWindowExpirations.removeAll()
        viewModel.isDockPreview = false
        viewModel.showsCloseButtons = false
        hostingController.view.layer?.masksToBounds = true
        panel.hasShadow = true
        if hadDockPreview {
            onDockPanelFrameChanged?(nil)
            onDockPreviewVisibilityChanged?(false)
        }
    }

    private func cycle(by offset: Int) {
        cancelPendingDockLoad()
        if dockProcessIdentifier != nil || isDismissingDockPreview {
            cancel()
        }

        // If a previous quick Command-Tab was still awaiting reconciliation to
        // commit on release, supersede it cleanly for this brand-new gesture.
        if pendingProvisionalCommit || (isColdGlobalLoading && pendingColdCommit) {
            clearSession()
        }

        if isColdGlobalLoading {
            coldAdditionalSteps += offset
            return
        }

        if !panel.isVisible {
            prepareSession(menuSession: false)
            if !cachedGlobalWindows.isEmpty {
                let settings = settingsStore.load()
                viewModel.showWindowTitles = settings.showWindowTitles
                isGlobalWindowListProvisional = true
                globalInitialMovingForward = offset > 0
                userNavigatedManuallyInSession = false
                pendingProvisionalCommit = false
                // Compute provisional ordering using a copy of recency so stale
                // cached windows never mutate the authoritative MRU history.
                applyDiscoveredWindows(
                    cachedGlobalWindows,
                    selectedIdentifier: nil,
                    mutateRecency: false
                )
                guard !viewModel.windows.isEmpty else {
                    showPanel()
                    loadWindowsAsync(preservingSelection: false)
                    return
                }

                sessionOriginWindowIdentifier = viewModel.windows.first?.id
                viewModel.selectedIndex = InitialWindowSelection.index(
                    windowCount: viewModel.windows.count,
                    movingForward: offset > 0
                )
                showPanel()
                loadWindowsAsync(preservingSelection: true)
                if InitialWindowDiscovery.shouldRefreshPreviews(
                    hasCachedWindows: true,
                    isOpeningSwitcher: true
                ) {
                    scheduleAsyncPreviewRefresh(bestResolution: true, onlyUncovered: false)
                }
                scheduleDelayedGlobalLiveStreams()
                return
            }

            // Cold start (e.g., Command-Tab pressed right after login before the
            // delayed warm-up ran): discover off MainActor while capturing any
            // subsequent Tab presses or early Command release cleanly.
            let token = sessionToken
            isColdGlobalLoading = true
            coldInitialMovingForward = offset > 0
            coldAdditionalSteps = 0
            pendingColdCommit = false
            let settings = settingsStore.load()
            viewModel.showWindowTitles = settings.showWindowTitles
            coldGlobalLoadTask = Task { @MainActor [weak self] in
                guard let self else { return }
                let discovered = await self.windowService.discoverWindowsAsync(
                    includeMinimized: settings.includeMinimizedWindows,
                    processIdentifier: nil,
                    refreshPreviews: false,
                    previewRefreshLimit: nil
                )
                guard !Task.isCancelled, self.sessionToken == token else { return }
                self.isColdGlobalLoading = false
                self.coldGlobalLoadTask = nil
                self.applyDiscoveredWindows(discovered, selectedIdentifier: nil)
                guard !self.viewModel.windows.isEmpty else {
                    if self.pendingColdCommit {
                        self.cancel()
                    } else {
                        self.showPanel()
                    }
                    return
                }

                self.sessionOriginWindowIdentifier = self.viewModel.windows.first?.id
                let count = self.viewModel.windows.count
                let base = InitialWindowSelection.index(
                    windowCount: count,
                    movingForward: self.coldInitialMovingForward
                )
                let extra = self.coldAdditionalSteps
                self.coldAdditionalSteps = 0
                self.viewModel.selectedIndex = ((base + extra) % count + count) % count

                if self.pendingColdCommit {
                    self.pendingColdCommit = false
                    if let selected = self.viewModel.selectedWindow {
                        self.windowSwitchRecency.recordSelection(selected.id)
                        self.clearSession()
                        self.windowService.activate(selected)
                    } else {
                        self.cancel()
                    }
                    return
                }

                self.showPanel()
                self.scheduleAsyncPreviewRefresh(bestResolution: true, onlyUncovered: true)
                self.scheduleDelayedGlobalLiveStreams()
            }
            return
        }

        guard !viewModel.windows.isEmpty else { return }
        userNavigatedManuallyInSession = true
        viewModel.selectedIndex = (
            viewModel.selectedIndex + offset + viewModel.windows.count
        ) % viewModel.windows.count
        refreshSelectedPreviewAsync()
    }

    private func loadWindowsSync(
        preservingSelection: Bool,
        refreshCachedPreviews: Bool
    ) {
        let selectedIdentifier = preservingSelection ? viewModel.selectedWindow?.id : nil
        let settings = settingsStore.load()
        viewModel.showWindowTitles = settings.showWindowTitles
        let discoveredWindows = windowService.discoverWindows(
            includeMinimized: settings.includeMinimizedWindows,
            processIdentifier: dockProcessIdentifier,
            refreshPreviews: refreshCachedPreviews,
            previewRefreshLimit:
                panel.isVisible && dockProcessIdentifier == nil ? 4 : nil
        )
        applyDiscoveredWindows(
            discoveredWindows,
            selectedIdentifier: selectedIdentifier
        )
    }

    private func loadWindowsAsync(preservingSelection: Bool) {
        // Single-flight coalescing: never cancel an in-flight structural discovery
        // when the 500ms timer ticks again, so slow discoveries still complete
        // and apply rather than starving forever.
        if refreshInFlight {
            refreshPending = true
            refreshPendingPreserveSelection = refreshPendingPreserveSelection && preservingSelection
            return
        }

        let token = sessionToken
        let targetDockPID = dockProcessIdentifier
        let settings = settingsStore.load()
        viewModel.showWindowTitles = settings.showWindowTitles
        let shouldRefreshCachedPreviews = targetDockPID == nil && !isLiveStreamingGlobal
        let refreshLimit: Int? = panel.isVisible && targetDockPID == nil ? 4 : nil

        refreshInFlight = true
        refreshPending = false
        activeRefreshRequestID &+= 1
        let requestID = activeRefreshRequestID
        asyncRefreshTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let discoveredWindows = await self.windowService.discoverWindowsAsync(
                includeMinimized: settings.includeMinimizedWindows,
                processIdentifier: targetDockPID,
                refreshPreviews: shouldRefreshCachedPreviews,
                previewRefreshLimit: refreshLimit
            )
            // Verify session and request ownership BEFORE mutating shared
            // single-flight state so a cancelled task can never corrupt a newer session.
            guard
                !Task.isCancelled,
                self.sessionToken == token,
                self.activeRefreshRequestID == requestID
            else {
                return
            }

            self.refreshInFlight = false
            self.asyncRefreshTask = nil

            guard self.panel.isVisible || self.pendingProvisionalCommit else {
                return
            }

            if targetDockPID != nil {
                self.isDockWindowListProvisional = false
                let latestSelectedIdentifier = preservingSelection
                    ? self.viewModel.selectedWindow?.id
                    : nil
                self.applyDiscoveredWindows(
                    discoveredWindows,
                    selectedIdentifier: latestSelectedIdentifier
                )
            } else if self.isGlobalWindowListProvisional {
                let shouldRecomputeInitial = !self.userNavigatedManuallyInSession
                let latestSelectedIdentifier = shouldRecomputeInitial
                    ? nil
                    : self.viewModel.selectedWindow?.id
                self.applyDiscoveredWindows(
                    discoveredWindows,
                    selectedIdentifier: latestSelectedIdentifier,
                    useFocusedWindowForRecency: true
                )
                self.isGlobalWindowListProvisional = false
                self.sessionOriginWindowIdentifier = self.viewModel.windows.first?.id
                if shouldRecomputeInitial, !self.viewModel.windows.isEmpty {
                    self.viewModel.selectedIndex = InitialWindowSelection.index(
                        windowCount: self.viewModel.windows.count,
                        movingForward: self.globalInitialMovingForward
                    )
                }

                if self.pendingProvisionalCommit {
                    self.pendingProvisionalCommit = false
                    if let selected = self.viewModel.selectedWindow {
                        self.windowSwitchRecency.recordSelection(selected.id)
                        self.clearSession()
                        self.windowService.activate(selected)
                    } else {
                        self.cancel()
                    }
                    return
                }
            } else {
                // Read the LATEST selected window identifier AFTER awaiting discovery
                // so keyboard navigation during discovery is never reverted.
                let latestSelectedIdentifier = preservingSelection
                    ? self.viewModel.selectedWindow?.id
                    : nil
                self.applyDiscoveredWindows(
                    discoveredWindows,
                    selectedIdentifier: latestSelectedIdentifier
                )
            }

            guard self.panel.isVisible, self.sessionToken == token else { return }

            if self.dockProcessIdentifier != nil || self.isLiveStreamingGlobal {
                self.syncLiveStreams()
                self.scheduleAsyncPreviewRefresh(
                    bestResolution: self.dockProcessIdentifier == nil,
                    onlyUncovered: true
                )
            }

            if self.refreshPending {
                let nextPreserve = self.refreshPendingPreserveSelection
                self.refreshPending = false
                self.refreshPendingPreserveSelection = true
                self.loadWindowsAsync(preservingSelection: nextPreserve)
            }
        }
    }

    private func scheduleAsyncPreviewRefresh(
        bestResolution: Bool,
        onlyUncovered: Bool
    ) {
        // Single-flight coalescing prevents 500ms timer ticks from cancelling and
        // starving static preview captures for off-Space/minimized/>8th windows.
        if previewRefreshInFlight {
            previewRefreshPending = true
            previewRefreshPendingBestResolution = previewRefreshPendingBestResolution || bestResolution
            previewRefreshPendingOnlyUncovered = previewRefreshPendingOnlyUncovered && onlyUncovered
            return
        }

        let token = sessionToken
        let liveIDs = liveStreamManager.streamingWindowIdentifiers
        let targets: [SwitchableWindow]
        if onlyUncovered {
            targets = viewModel.windows.filter { window in
                guard let id = window.windowIdentifier else { return false }
                return window.isMinimized || !window.isOnscreen || !liveIDs.contains(id)
            }
        } else {
            targets = viewModel.windows
        }
        guard !targets.isEmpty else { return }

        previewRefreshInFlight = true
        previewRefreshPending = false
        activePreviewRefreshRequestID &+= 1
        let requestID = activePreviewRefreshRequestID
        asyncPreviewRefreshTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let updatedPreviews = await self.windowService.refreshPreviewsAsync(
                for: targets,
                bestResolution: bestResolution
            )
            guard
                !Task.isCancelled,
                self.sessionToken == token,
                self.activePreviewRefreshRequestID == requestID
            else {
                return
            }
            self.previewRefreshInFlight = false
            self.asyncPreviewRefreshTask = nil

            guard self.panel.isVisible else { return }
            for window in self.viewModel.windows {
                if
                    let windowID = window.windowIdentifier,
                    let image = updatedPreviews[windowID]
                {
                    window.preview = image
                }
            }

            if self.previewRefreshPending {
                let nextBest = self.previewRefreshPendingBestResolution
                let nextOnlyUncovered = self.previewRefreshPendingOnlyUncovered
                self.previewRefreshPending = false
                self.previewRefreshPendingBestResolution = false
                self.previewRefreshPendingOnlyUncovered = true
                self.scheduleAsyncPreviewRefresh(
                    bestResolution: nextBest,
                    onlyUncovered: nextOnlyUncovered
                )
            }
        }
    }

    private func refreshSelectedPreviewAsync() {
        guard !isLiveStreamingGlobal, let selected = viewModel.selectedWindow else { return }
        let token = sessionToken

        selectedPreviewRefreshTask?.cancel()
        selectedPreviewRefreshTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let updated = await self.windowService.refreshPreviewsAsync(
                for: [selected],
                bestResolution: true
            )
            guard !Task.isCancelled, self.sessionToken == token, self.panel.isVisible else {
                return
            }
            if
                let windowID = selected.windowIdentifier,
                let image = updated[windowID]
            {
                selected.preview = image
            }
        }
    }

    private func scheduleDelayedGlobalLiveStreams() {
        let token = sessionToken
        liveStreamStartTask?.cancel()
        liveStreamStartTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: Self.commandTabLiveStreamDelayNanoseconds)
            guard
                !Task.isCancelled,
                let self,
                self.sessionToken == token,
                self.panel.isVisible,
                self.dockProcessIdentifier == nil
            else {
                return
            }
            self.isLiveStreamingGlobal = true
            self.syncLiveStreams()
        }
    }

    private func syncLiveStreams() {
        guard panel.isVisible else {
            liveStreamManager.stopAll()
            return
        }

        let backingScale = sessionScreen?.backingScaleFactor
            ?? NSScreen.main?.backingScaleFactor
            ?? 2.0
        let contentHeightPoints = dockProcessIdentifier != nil
            ? max(1, viewModel.previewHeight - DockWindowPreviewLayout.bottomChrome)
            : max(1, viewModel.previewHeight)

        // Prioritize the currently selected window first, and skip minimized or
        // off-Space windows so stream slots are never wasted on surfaces that
        // ScreenCaptureKit cannot deliver frames for.
        var prioritizedWindows = viewModel.windows
        if
            dockProcessIdentifier == nil,
            let selected = viewModel.selectedWindow,
            let selectedIndex = prioritizedWindows.firstIndex(where: { $0.id == selected.id }),
            selectedIndex > 0
        {
            prioritizedWindows.remove(at: selectedIndex)
            prioritizedWindows.insert(selected, at: 0)
        }

        let requests: [LiveStreamRequest] = prioritizedWindows.compactMap { window in
            guard
                !window.isMinimized,
                window.isOnscreen,
                let windowID = window.windowIdentifier
            else {
                return nil
            }
            let widthPoints = dockProcessIdentifier != nil
                ? DockWindowPreviewLayout.cardWidth(
                    windowSize: window.bounds.size,
                    previewHeight: viewModel.previewHeight
                ) - DockWindowPreviewLayout.horizontalChrome
                : viewModel.cardWidth
            return LiveStreamRequest(
                windowIdentifier: windowID,
                targetPixelSize: CGSize(
                    width: max(1, widthPoints) * backingScale,
                    height: contentHeightPoints * backingScale
                )
            )
        }
        liveStreamManager.syncStreams(for: requests)
    }

    private func applyDiscoveredWindows(
        _ discoveredWindows: [SwitchableWindow],
        selectedIdentifier: String?,
        useFocusedWindowForRecency: Bool = false,
        mutateRecency: Bool = true
    ) {
        let previousIDs = viewModel.windows.map(\.id)
        let previousBounds = viewModel.windows.map(\.bounds)
        let existingByID = Dictionary(
            viewModel.windows.map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )

        if let dockPID = dockProcessIdentifier {
            let now = ContinuousClock.now
            let discoveredIdentifiers = Set(discoveredWindows.map(\.id))
            suppressedDockWindowExpirations = suppressedDockWindowExpirations.filter {
                discoveredIdentifiers.contains($0.key) && $0.value > now
            }
            let availableWindows = discoveredWindows.filter {
                suppressedDockWindowExpirations[$0.id] == nil
            }
            cachedDockWindowsByProcess[dockPID] = availableWindows
            let ordered = orderedDockWindows(
                from: availableWindows,
                previouslyDisplayed: viewModel.windows
            )
            let nextWindows: [SwitchableWindow] = ordered.map { discovered in
                if let existing = existingByID[discovered.id] {
                    existing.update(from: discovered)
                    return existing
                }
                return discovered
            }
            if nextWindows.isEmpty {
                dismissCurrentDockPanelPreservingOtherHover(for: dockPID)
                return
            }
            if nextWindows.map(\.id) != previousIDs {
                viewModel.windows = nextWindows
            }
            if
                let hoveredID = viewModel.hoveredWindowID,
                !nextWindows.contains(where: { $0.id == hoveredID })
            {
                viewModel.hoveredWindowID = nil
                windowPeekController.hide(animated: true)
            }
            updateSelection(selectedIdentifier: selectedIdentifier)
            if
                panel.isVisible,
                !isDismissingDockPreview,
                nextWindows.map(\.id) != previousIDs
                    || nextWindows.map(\.bounds) != previousBounds
            {
                sizeAndPositionPanel(animated: true)
            }
            return
        }

        if mutateRecency {
            cachedGlobalWindows = discoveredWindows
            rebuildCachedDockWindows(from: discoveredWindows)
        }
        let windowsByIdentifier = Dictionary(
            discoveredWindows.map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        let discoveredIdentifiers = discoveredWindows.map(\.id)
        let currentIdentifier = (panel.isVisible && !useFocusedWindowForRecency)
            ? sessionOriginWindowIdentifier
            : windowService.focusedWindowIdentifier(in: discoveredWindows)
        let minimizedIdentifiers = Set(
            discoveredWindows.lazy.filter(\.isMinimized).map(\.id)
        )
        let orderedIdentifiers: [String]
        if mutateRecency {
            orderedIdentifiers = windowSwitchRecency.reconcile(
                discoveredWindowIdentifiers: discoveredIdentifiers,
                currentWindowIdentifier: currentIdentifier,
                minimizedWindowIdentifiers: minimizedIdentifiers
            )
        } else {
            var previewRecency = windowSwitchRecency
            orderedIdentifiers = previewRecency.reconcile(
                discoveredWindowIdentifiers: discoveredIdentifiers,
                currentWindowIdentifier: currentIdentifier,
                minimizedWindowIdentifiers: minimizedIdentifiers
            )
        }
        let nextWindows: [SwitchableWindow] = orderedIdentifiers.compactMap { id in
            guard let discovered = windowsByIdentifier[id] else { return nil }
            if let existing = existingByID[id] {
                existing.update(from: discovered)
                return existing
            }
            return discovered
        }
        if nextWindows.map(\.id) != previousIDs {
            viewModel.windows = nextWindows
        }

        updateSelection(selectedIdentifier: selectedIdentifier)

        if panel.isVisible, nextWindows.map(\.id) != previousIDs {
            sizeAndPositionPanel()
        }
    }

    private func updateSelection(selectedIdentifier: String?) {
        if
            let selectedIdentifier,
            let updatedIndex = viewModel.windows.firstIndex(where: { $0.id == selectedIdentifier })
        {
            viewModel.selectedIndex = updatedIndex
        } else if dockProcessIdentifier != nil {
            viewModel.selectedIndex = -1
        } else {
            viewModel.selectedIndex = min(
                viewModel.selectedIndex,
                max(viewModel.windows.count - 1, 0)
            )
        }
    }

    private func showPanel(
        dockTransition: DockPreviewTransitionKind = .immediate
    ) {
        panelAnimationGeneration &+= 1
        isDismissingDockPreview = false

        if dockProcessIdentifier != nil {
            guard let dockGeometry = computeDockPanelGeometry() else { return }
            let targetFrame = dockGeometry.frame
            let edge = dockGeometry.edge
            dockTargetPanelFrame = targetFrame
            dockLastEdge = edge
            dockLastScreenID = dockGeometry.screenID

            let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            switch dockTransition {
            case .enterFromDockEdge:
                let startFrame = DockPreviewMotion.entranceStartFrame(
                    targetFrame: targetFrame,
                    edge: edge,
                    reduceMotion: reduceMotion
                )
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = 0
                    context.allowsImplicitAnimation = false
                    panel.animator().setFrame(startFrame, display: false)
                    panel.animator().alphaValue = 0
                }
                hostingController.view.layoutSubtreeIfNeeded()
                panel.displayIfNeeded()
                CATransaction.commit()

                panel.orderFrontRegardless()
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = DockPreviewMotion.entranceDuration
                    context.timingFunction = CAMediaTimingFunction(
                        controlPoints: 0.16, 1.0, 0.3, 1.0
                    )
                    panel.animator().setFrame(targetFrame, display: true)
                    panel.animator().alphaValue = 1.0
                }

            case .slideToTarget:
                hostingController.view.layoutSubtreeIfNeeded()
                panel.orderFrontRegardless()
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = reduceMotion ? 0 : DockPreviewMotion.slideDuration
                    context.timingFunction = CAMediaTimingFunction(
                        controlPoints: 0.22, 1.0, 0.36, 1.0
                    )
                    panel.animator().setFrame(targetFrame, display: true)
                    panel.animator().alphaValue = 1.0
                }

            case .immediate:
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = 0
                    context.allowsImplicitAnimation = false
                    panel.animator().setFrame(targetFrame, display: false)
                    panel.animator().alphaValue = 1.0
                }
                hostingController.view.layoutSubtreeIfNeeded()
                panel.displayIfNeeded()
                CATransaction.commit()
                panel.orderFrontRegardless()
            }

            onDockPanelFrameChanged?(visibleDockCardFrame(for: targetFrame))
            onDockPreviewVisibilityChanged?(true)
            startLiveUpdates()
            return
        }

        resetPanelAlphaImmediately(1.0)
        sizeAndPositionPanel()
        panel.orderFrontRegardless()
        startLiveUpdates()
    }

    private func resolveDockTransition(
        for targetScreen: NSScreen?
    ) -> DockPreviewTransitionKind {
        let targetScreenID = targetScreen.flatMap(displayID(for:))
        let sameScreen = dockLastScreenID != nil && dockLastScreenID == targetScreenID
        return DockPreviewMotion.transitionKind(
            wasDockPreviewVisible: panel.isVisible && dockProcessIdentifier != nil,
            isDismissing: isDismissingDockPreview,
            sameScreen: sameScreen,
            currentAlpha: panel.alphaValue
        )
    }

    private func resetPanelAlphaImmediately(_ alpha: CGFloat) {
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0
            context.allowsImplicitAnimation = false
            panel.animator().alphaValue = alpha
        }
    }

    private func computeDockPanelGeometry() -> (
        frame: NSRect,
        edge: DockEdge,
        screenID: CGDirectDisplayID?
    )? {
        let screen = sessionScreen ?? screenContainingPointer()
        guard let visibleFrame = screen?.visibleFrame else { return nil }

        let panelPadding = DockWindowPreviewLayout.panelPadding
        let cardSpacing = DockWindowPreviewLayout.cardSpacing
        let availableWidth = max(1, visibleFrame.width - 64)
        let windowCount = max(viewModel.windows.count, 1)
        let spacingWidth = CGFloat(max(windowCount - 1, 0)) * cardSpacing
        let fixedWidth = panelPadding * 2
            + spacingWidth
            + CGFloat(windowCount) * DockWindowPreviewLayout.horizontalChrome
        let aspectRatioSum = viewModel.windows.reduce(CGFloat.zero) {
            $0 + DockWindowPreviewLayout.aspectRatio(windowSize: $1.bounds.size)
        }
        let targetPreviewHeight = min(
            120,
            max(96, visibleFrame.height / 8)
        )
        let maximumContentHeight = aspectRatioSum > 0
            ? (availableWidth - fixedWidth) / aspectRatioSum
            : targetPreviewHeight - DockWindowPreviewLayout.bottomChrome
        let contentHeight = min(
            targetPreviewHeight - DockWindowPreviewLayout.bottomChrome,
            max(64, maximumContentHeight)
        )
        let dockPreviewHeight =
            contentHeight + DockWindowPreviewLayout.bottomChrome
        let cardWidths = viewModel.windows.map {
            DockWindowPreviewLayout.cardWidth(
                windowSize: $0.bounds.size,
                previewHeight: dockPreviewHeight
            )
        }
        let rawWidth = panelPadding * 2
            + cardWidths.reduce(0, +)
            + spacingWidth
        let width = min(rawWidth, availableWidth)
        let panelHeight = panelPadding * 2
            + DockWindowPreviewLayout.captionHeight
            + dockPreviewHeight

        viewModel.columnCount = windowCount
        viewModel.cardWidth = cardWidths.first ?? 200
        viewModel.previewHeight = dockPreviewHeight
        viewModel.needsVerticalScroll = false
        viewModel.needsHorizontalScroll = rawWidth > availableWidth

        let placement = DockPanelPlacement.previewPlacement(
            panelSize: CGSize(width: width, height: panelHeight),
            shadowPadding: panelPadding,
            iconFrame: dockIconFrame,
            anchorPoint: dockAnchorPoint ?? NSEvent.mouseLocation,
            screenFrame: screen?.frame ?? visibleFrame,
            visibleFrame: visibleFrame
        )
        let frame = NSRect(
            origin: placement.origin,
            size: NSSize(width: width, height: panelHeight)
        )
        return (frame, placement.edge, screen.flatMap(displayID(for:)))
    }

    private func visibleDockCardFrame(for panelFrame: NSRect) -> NSRect {
        let inset = DockWindowPreviewLayout.panelPadding
        return panelFrame.insetBy(dx: inset, dy: inset)
    }

    private func sizeAndPositionPanel(animated: Bool = false) {
        if dockProcessIdentifier != nil {
            guard let dockGeometry = computeDockPanelGeometry() else { return }
            let frame = dockGeometry.frame
            dockTargetPanelFrame = frame
            dockLastEdge = dockGeometry.edge
            dockLastScreenID = dockGeometry.screenID

            let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            if animated && !reduceMotion {
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = DockPreviewMotion.resizeDuration
                    context.timingFunction = CAMediaTimingFunction(
                        controlPoints: 0.22, 1.0, 0.36, 1.0
                    )
                    panel.animator().setFrame(frame, display: true)
                }
            } else {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = 0
                    context.allowsImplicitAnimation = false
                    panel.animator().setFrame(frame, display: false)
                }
                hostingController.view.layoutSubtreeIfNeeded()
                panel.displayIfNeeded()
                CATransaction.commit()
            }
            onDockPanelFrameChanged?(visibleDockCardFrame(for: frame))
            return
        }

        let screen = sessionScreen ?? screenContainingPointer()
        guard let visibleFrame = screen?.visibleFrame else { return }

        let panelPadding = Self.panelPadding
        let cardSpacing = Self.cardSpacing
        let availableWidth = max(1, visibleFrame.width - 64)
        let availableHeight = max(1, visibleFrame.height - 64)
        let screenAspectRatio = displayAspectRatio(for: screen) ?? (16.0 / 9.0)

        var cardWidth = min(300, max(210, visibleFrame.width / 5.5))
        var previewHeight = cardWidth / screenAspectRatio
        var columnCount = 1
        var rowCount = 1
        var panelHeight = CGFloat.greatestFiniteMagnitude

        repeat {
            let maximumColumns = max(
                1,
                Int(
                    (availableWidth - panelPadding * 2 + cardSpacing)
                        / (cardWidth + cardSpacing)
                )
            )
            columnCount = min(maximumColumns, max(viewModel.windows.count, 1))
            rowCount = Int(
                ceil(Double(max(viewModel.windows.count, 1)) / Double(columnCount))
            )
            previewHeight = cardWidth / screenAspectRatio
            let cardHeight = Self.captionHeight + previewHeight
            panelHeight = panelPadding * 2
                + CGFloat(rowCount) * cardHeight
                + CGFloat(max(rowCount - 1, 0)) * cardSpacing
            if panelHeight <= availableHeight || cardWidth <= 150 {
                break
            }
            cardWidth -= 8
        } while true

        let needsScroll = panelHeight > availableHeight
        if needsScroll {
            panelHeight = availableHeight
        }

        viewModel.columnCount = columnCount
        viewModel.cardWidth = cardWidth
        viewModel.previewHeight = previewHeight
        viewModel.needsVerticalScroll = needsScroll

        let width = panelPadding * 2
            + CGFloat(columnCount) * cardWidth
            + CGFloat(max(columnCount - 1, 0)) * cardSpacing
        let origin = NSPoint(
            x: visibleFrame.midX - width / 2,
            y: visibleFrame.midY - panelHeight / 2
        )
        let frame = NSRect(
            origin: origin,
            size: NSSize(width: width, height: panelHeight)
        )
        if animated {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.16
                context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                panel.animator().setFrame(frame, display: true)
            }
        } else {
            panel.setFrame(frame, display: true)
        }
    }

    private func commit() {
        if isColdGlobalLoading {
            pendingColdCommit = true
            return
        }

        if pendingProvisionalCommit {
            return
        }

        // If Command was released while showing a provisional cached global list
        // and the user didn't explicitly navigate further, hide the overlay right
        // away and activate once the in-flight reconciliation resolves the true
        // previous window (preventing stale/closed window activation).
        if
            panel.isVisible,
            dockProcessIdentifier == nil,
            isGlobalWindowListProvisional,
            !userNavigatedManuallyInSession,
            refreshInFlight
        {
            pendingProvisionalCommit = true
            stopLiveUpdates()
            liveStreamStartTask?.cancel()
            liveStreamStartTask = nil
            liveStreamManager.stopAll()
            panel.orderOut(nil)
            return
        }

        guard panel.isVisible, let selected = viewModel.selectedWindow else {
            cancel()
            return
        }

        windowSwitchRecency.recordSelection(selected.id)
        clearSession(hidePeek: false)
        windowPeekController.finishForWindowActivation(selectedWindow: selected) {
            self.windowService.activate(selected)
        }
    }

    private func selectAndCommit(_ index: Int) {
        guard viewModel.windows.indices.contains(index) else { return }
        userNavigatedManuallyInSession = true
        viewModel.selectedIndex = index
        commit()
    }

    private func dismissCurrentDockPanelPreservingOtherHover(for dismissedPID: pid_t) {
        let keepOtherHoverLoad =
            intendedDockProcessIdentifier != nil
            && intendedDockProcessIdentifier != dismissedPID
        clearSession(cancelPendingHover: !keepOtherHoverLoad)
    }

    private func quitSelectedApplication() {
        guard let selected = viewModel.selectedWindow else { return }
        windowService.quitApplication(owning: selected)
    }

    private func startLiveUpdates() {
        guard liveRefreshTimer == nil else { return }

        let timer = Timer(timeInterval: WindowLiveRefresh.interval, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.panel.isVisible else { return }
                self.loadWindowsAsync(preservingSelection: true)
            }
        }
        timer.tolerance = WindowLiveRefresh.interval * 0.2
        RunLoop.main.add(timer, forMode: .common)
        liveRefreshTimer = timer
    }

    private func stopLiveUpdates() {
        liveRefreshTimer?.invalidate()
        liveRefreshTimer = nil
    }

    private func rebuildCachedDockWindows(from discoveredWindows: [SwitchableWindow]) {
        cachedDockWindowsByProcess = Dictionary(
            grouping: discoveredWindows,
            by: \.processIdentifier
        )
    }

    private func cachedDockWindows(for processIdentifier: pid_t) -> [SwitchableWindow] {
        let now = ContinuousClock.now
        let candidates = cachedDockWindowsByProcess[processIdentifier]
            ?? cachedGlobalWindows.filter { $0.processIdentifier == processIdentifier }
        let settings = settingsStore.load()
        return candidates.filter { window in
            let suppressed = suppressedDockWindowExpirations[window.id].map { $0 > now } ?? false
            return (settings.includeMinimizedWindows || !window.isMinimized) && !suppressed
        }
    }

    private func orderedDockWindows(
        from availableWindows: [SwitchableWindow],
        previouslyDisplayed: [SwitchableWindow]
    ) -> [SwitchableWindow] {
        let windowsByIdentifier = Dictionary(
            availableWindows.map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        let discoveryRanks = Dictionary(
            availableWindows.enumerated().map { ($0.element.id, $0.offset) },
            uniquingKeysWith: { min($0, $1) }
        )
        let creationOrderedIdentifiers = availableWindows.sorted { lhs, rhs in
            switch (lhs.windowIdentifier, rhs.windowIdentifier) {
            case let (lhsIdentifier?, rhsIdentifier?)
                where lhsIdentifier != rhsIdentifier:
                return lhsIdentifier < rhsIdentifier
            default:
                return discoveryRanks[lhs.id, default: Int.max]
                    < discoveryRanks[rhs.id, default: Int.max]
            }
        }.map(\.id)
        let orderedIdentifiers = DockPreviewOrdering.identifiers(
            discoveredIdentifiers: availableWindows.map(\.id),
            previouslyDisplayedIdentifiers: previouslyDisplayed.map(\.id),
            creationOrderedIdentifiers: creationOrderedIdentifiers
        )
        return orderedIdentifiers.compactMap { windowsByIdentifier[$0] }
    }

    private func applyLivePreviewSnapshot(
        _ image: NSImage,
        for windowIdentifier: CGWindowID,
        sequence: UInt64
    ) {
        let ownerPID = viewModel.windows.first { $0.windowIdentifier == windowIdentifier }?.processIdentifier
            ?? cachedGlobalWindows.first { $0.windowIdentifier == windowIdentifier }?.processIdentifier
        guard windowService.updateCachedPreview(
            image,
            for: windowIdentifier,
            processIdentifier: ownerPID,
            sequence: sequence
        ) else {
            return
        }
        for window in viewModel.windows where window.windowIdentifier == windowIdentifier {
            window.preview = image
        }
        for window in cachedGlobalWindows where window.windowIdentifier == windowIdentifier {
            window.preview = image
        }
        for windows in cachedDockWindowsByProcess.values {
            for window in windows where window.windowIdentifier == windowIdentifier {
                window.preview = image
            }
        }
    }

    private func prepareSession(menuSession: Bool) {
        sessionToken &+= 1
        panelAnimationGeneration &+= 1
        isDismissingDockPreview = false
        windowPeekController.hide(animated: false)
        warmUpTask?.cancel()
        warmUpTask = nil
        cancelPendingDockLoad()
        coldGlobalLoadTask?.cancel()
        coldGlobalLoadTask = nil
        isColdGlobalLoading = false
        coldInitialMovingForward = true
        coldAdditionalSteps = 0
        pendingColdCommit = false
        isGlobalWindowListProvisional = false
        globalInitialMovingForward = true
        userNavigatedManuallyInSession = false
        pendingProvisionalCommit = false
        activeWindowObservationTask?.cancel()
        activeWindowObservationTask = nil
        asyncRefreshTask?.cancel()
        asyncRefreshTask = nil
        asyncPreviewRefreshTask?.cancel()
        asyncPreviewRefreshTask = nil
        refreshInFlight = false
        refreshPending = false
        activeRefreshRequestID &+= 1
        previewRefreshInFlight = false
        previewRefreshPending = false
        activePreviewRefreshRequestID &+= 1
        selectedPreviewRefreshTask?.cancel()
        selectedPreviewRefreshTask = nil
        liveStreamStartTask?.cancel()
        liveStreamStartTask = nil
        liveStreamManager.stopAll()
        removeMenuDismissMonitors()

        sessionScreen = screenContainingPointer()
        let hadDockPreview = dockProcessIdentifier != nil
        dockProcessIdentifier = nil
        dockIconFrame = nil
        dockAnchorPoint = nil
        dockTargetPanelFrame = nil
        dockLastEdge = nil
        dockLastScreenID = nil
        isLiveStreamingGlobal = false
        isDockWindowListProvisional = false
        viewModel.isDockPreview = false
        viewModel.showsCloseButtons = false
        viewModel.hoveredWindowID = nil
        viewModel.needsVerticalScroll = false
        viewModel.needsHorizontalScroll = false
        hostingController.view.layer?.masksToBounds = true
        panel.hasShadow = true
        resetPanelAlphaImmediately(1.0)
        suppressedDockWindowExpirations.removeAll()
        if hadDockPreview {
            onDockPanelFrameChanged?(nil)
            onDockPreviewVisibilityChanged?(false)
        }

        if isMenuSession != menuSession {
            isMenuSession = menuSession
            onMenuSessionChanged?(menuSession)
        }
    }

    private func prepareDockSession(
        processIdentifier: pid_t,
        iconFrame: CGRect?,
        anchorPoint: NSPoint,
        stopStreamsImmediately: Bool = true
    ) {
        sessionToken &+= 1
        isDismissingDockPreview = false
        warmUpTask?.cancel()
        warmUpTask = nil
        coldGlobalLoadTask?.cancel()
        coldGlobalLoadTask = nil
        isColdGlobalLoading = false
        coldInitialMovingForward = true
        coldAdditionalSteps = 0
        pendingColdCommit = false
        isGlobalWindowListProvisional = false
        globalInitialMovingForward = true
        userNavigatedManuallyInSession = false
        pendingProvisionalCommit = false
        activeWindowObservationTask?.cancel()
        activeWindowObservationTask = nil
        asyncRefreshTask?.cancel()
        asyncRefreshTask = nil
        asyncPreviewRefreshTask?.cancel()
        asyncPreviewRefreshTask = nil
        refreshInFlight = false
        refreshPending = false
        activeRefreshRequestID &+= 1
        previewRefreshInFlight = false
        previewRefreshPending = false
        activePreviewRefreshRequestID &+= 1
        selectedPreviewRefreshTask?.cancel()
        selectedPreviewRefreshTask = nil
        liveStreamStartTask?.cancel()
        liveStreamStartTask = nil
        removeMenuDismissMonitors()
        if isMenuSession {
            isMenuSession = false
            onMenuSessionChanged?(false)
        }

        if dockProcessIdentifier != processIdentifier {
            windowPeekController.hide(animated: true)
        }
        if
            let dockProcessIdentifier,
            dockProcessIdentifier != processIdentifier
        {
            suppressedDockWindowExpirations.removeAll()
            if stopStreamsImmediately {
                liveStreamManager.stopAll()
            }
        }
        sessionScreen = screenContainingPointer()
        sessionOriginWindowIdentifier = nil
        dockProcessIdentifier = processIdentifier
        dockIconFrame = iconFrame
        dockAnchorPoint = anchorPoint
        isLiveStreamingGlobal = false
        viewModel.isDockPreview = true
        viewModel.showsCloseButtons = true
        viewModel.hoveredWindowID = nil
        viewModel.needsVerticalScroll = false
        viewModel.needsHorizontalScroll = false
        hostingController.view.layer?.masksToBounds = false
        panel.hasShadow = false
    }

    private func installMenuDismissMonitors() {
        removeMenuDismissMonitors()

        menuOutsideClickMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown]
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.panel.isVisible, self.isMenuSession else { return }
                if !self.panel.frame.contains(NSEvent.mouseLocation) {
                    self.cancel()
                }
            }
        }

        menuLocalKeyMonitor = NSEvent.addLocalMonitorForEvents(
            matching: .keyDown
        ) { [weak self] event in
            guard let self, self.panel.isVisible, self.isMenuSession else {
                return event
            }
            switch event.keyCode {
            case 53:
                self.cancel()
                return nil
            case 36, 76:
                self.commit()
                return nil
            case 123:
                self.cycle(by: -1)
                return nil
            case 124:
                self.cycle(by: 1)
                return nil
            case 48:
                let backward = event.modifierFlags.contains(.shift)
                self.cycle(by: backward ? -1 : 1)
                return nil
            default:
                return event
            }
        }
    }

    private func removeMenuDismissMonitors() {
        if let menuOutsideClickMonitor {
            NSEvent.removeMonitor(menuOutsideClickMonitor)
        }
        menuOutsideClickMonitor = nil
        if let menuLocalKeyMonitor {
            NSEvent.removeMonitor(menuLocalKeyMonitor)
        }
        menuLocalKeyMonitor = nil
    }

    private func handleDockPreviewHover(windowID: String?) {
        guard dockProcessIdentifier != nil, panel.isVisible, !isDismissingDockPreview else {
            windowPeekController.hide(animated: false)
            return
        }
        let hoveredWindow = windowID.flatMap { targetID in
            viewModel.windows.first { $0.id == targetID }
        }
        windowPeekController.updateHover(
            window: hoveredWindow,
            fallbackScreen: sessionScreen ?? screenContainingPointer()
        )
    }

    private func closeDockWindow(at index: Int) {
        guard
            let dockPID = dockProcessIdentifier,
            viewModel.windows.indices.contains(index)
        else {
            return
        }

        let token = sessionToken
        let window = viewModel.windows[index]
        viewModel.hoveredWindowID = nil
        windowPeekController.hide(animated: false)
        suppressedDockWindowExpirations[window.id] = ContinuousClock.now + Self.closeSuppressionTTL
        stopLiveUpdates()
        _ = withAnimation(.easeOut(duration: 0.14)) {
            viewModel.windows.remove(at: index)
        }
        cachedDockWindowsByProcess[dockPID]?.removeAll { $0.id == window.id }
        syncLiveStreams()
        if !viewModel.windows.isEmpty {
            sizeAndPositionPanel(animated: true)
        }
        Task { @MainActor [weak self] in
            guard let self else { return }
            let closed = await self.windowService.closeAsync(window)
            if !closed {
                self.suppressedDockWindowExpirations.removeValue(forKey: window.id)
            } else {
                try? await Task.sleep(nanoseconds: 180_000_000)
            }
            guard
                self.sessionToken == token,
                self.dockProcessIdentifier == dockPID
            else {
                return
            }
            let settings = self.settingsStore.load()
            let discovered = await self.windowService.discoverWindowsAsync(
                includeMinimized: settings.includeMinimizedWindows,
                processIdentifier: dockPID,
                refreshPreviews: false,
                previewRefreshLimit: nil
            )
            guard self.sessionToken == token, self.dockProcessIdentifier == dockPID else {
                return
            }
            self.applyDiscoveredWindows(discovered, selectedIdentifier: nil)
            if self.viewModel.windows.isEmpty {
                self.dismissCurrentDockPanelPreservingOtherHover(for: dockPID)
            } else {
                self.syncLiveStreams()
                self.startLiveUpdates()
            }
        }
    }

    private func screenContainingPointer() -> NSScreen? {
        let pointerLocation = NSEvent.mouseLocation
        let screens = NSScreen.screens
        guard
            let index = PointerDisplaySelection.index(
                at: pointerLocation,
                displayFrames: screens.map(\.frame)
            )
        else {
            return NSScreen.main
        }
        return screens[index]
    }

    private func displayAspectRatio(for screen: NSScreen?) -> CGFloat? {
        guard
            let screen,
            let displayID = displayID(for: screen)
        else {
            return nil
        }
        let bounds = CGDisplayBounds(displayID)
        guard bounds.height > 0 else { return nil }
        return bounds.width / bounds.height
    }

    private func displayID(for screen: NSScreen) -> CGDirectDisplayID? {
        (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)
            .map { CGDirectDisplayID($0.uint32Value) }
    }
}
