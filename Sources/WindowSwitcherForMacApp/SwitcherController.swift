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

    private let windowService: any WindowService
    private let settingsStore: SwitcherSettingsStore
    private let liveStreamManager: LiveWindowStreamManager
    private let viewModel = SwitcherViewModel()
    private let panel: NSPanel
    private var hostingController: NSHostingController<SwitcherView>!
    private var liveRefreshTimer: Timer?
    private var asyncRefreshTask: Task<Void, Never>?
    private var selectedPreviewRefreshTask: Task<Void, Never>?
    private var liveStreamStartTask: Task<Void, Never>?
    private var menuOutsideClickMonitor: Any?
    private var menuLocalKeyMonitor: Any?
    private var lastObservedActiveWindowIdentifier: String?
    private var sessionScreen: NSScreen?
    private var sessionOriginWindowIdentifier: String?
    private var dockProcessIdentifier: pid_t?
    private var dockAnchorPoint: NSPoint?
    private var suppressedDockWindowIdentifiers: Set<String> = []
    private var cachedGlobalWindows: [SwitchableWindow] = []
    private var windowSwitchRecency = WindowSwitchRecency()
    private var sessionToken: UInt64 = 0
    private var isMenuSession = false
    private var isLiveStreamingGlobal = false

    var onMenuSessionChanged: ((Bool) -> Void)?
    var onDockPreviewVisibilityChanged: ((Bool) -> Void)?

    init(
        windowService: any WindowService,
        settingsStore: SwitcherSettingsStore,
        liveStreamManager: LiveWindowStreamManager = LiveWindowStreamManager()
    ) {
        self.windowService = windowService
        self.settingsStore = settingsStore
        self.liveStreamManager = liveStreamManager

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
            onHover: { _ in },
            onClose: { [weak self] index in
                self?.closeDockWindow(at: index)
            }
        )
        hostingController = NSHostingController(rootView: view)
        hostingController.view.wantsLayer = true
        hostingController.view.layer?.backgroundColor = NSColor.clear.cgColor
        hostingController.view.layer?.cornerRadius = 34
        hostingController.view.layer?.cornerCurve = .continuous
        hostingController.view.layer?.masksToBounds = true
        panel.contentViewController = hostingController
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
        guard
            !panel.isVisible,
            let identifier = windowService.activeWindowIdentifier(),
            identifier != lastObservedActiveWindowIdentifier
        else {
            return
        }
        lastObservedActiveWindowIdentifier = identifier
        windowSwitchRecency.recordActivation(identifier)
    }

    func handleApplicationTerminated(processIdentifier: pid_t) {
        windowService.pruneTerminatedProcess(processIdentifier)
        cachedGlobalWindows.removeAll { $0.processIdentifier == processIdentifier }
        if dockProcessIdentifier == processIdentifier {
            cancel()
        }
    }

    func warmCacheInBackground() {
        let settings = settingsStore.load()
        Task { @MainActor [weak self] in
            guard let self, !self.panel.isVisible else { return }
            let discovered = await self.windowService.discoverWindowsAsync(
                includeMinimized: settings.includeMinimizedWindows,
                processIdentifier: nil,
                refreshPreviews: false,
                previewRefreshLimit: nil
            )
            guard !self.panel.isVisible else { return }
            self.cachedGlobalWindows = discovered
            _ = self.windowSwitchRecency.reconcile(
                discoveredWindowIdentifiers: discovered.map(\.id),
                currentWindowIdentifier: self.windowService.focusedWindowIdentifier(in: discovered),
                minimizedWindowIdentifiers: Set(
                    discovered.lazy.filter(\.isMinimized).map(\.id)
                )
            )
        }
    }

    func showForMenu() {
        prepareSession(menuSession: true)
        loadWindowsSync(
            preservingSelection: false,
            refreshCachedPreviews: false
        )
        viewModel.selectedIndex = 0
        showPanel()
        installMenuDismissMonitors()
        scheduleAsyncPreviewRefresh(bestResolution: true)
        isLiveStreamingGlobal = true
        syncLiveStreams()
    }

    func showDockWindows(processIdentifier: pid_t) -> Bool {
        prepareDockSession(processIdentifier: processIdentifier)
        loadWindowsSync(
            preservingSelection: false,
            refreshCachedPreviews: false
        )
        guard !viewModel.windows.isEmpty else {
            cancel()
            return false
        }

        viewModel.selectedIndex = -1
        showPanel()
        syncLiveStreams()
        scheduleAsyncPreviewRefresh(bestResolution: false, onlyMinimized: true)
        return true
    }

    func handleDockClick(processIdentifier: pid_t) -> DockClickResult {
        prepareDockSession(processIdentifier: processIdentifier)
        loadWindowsSync(
            preservingSelection: false,
            refreshCachedPreviews: false
        )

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
            showPanel()
            syncLiveStreams()
            scheduleAsyncPreviewRefresh(bestResolution: false, onlyMinimized: true)
            return .presentedWindows
        }
    }

    func dismissDockPreview() {
        guard dockProcessIdentifier != nil else { return }
        cancel()
    }

    func isShowingDockWindows(processIdentifier: pid_t) -> Bool {
        panel.isVisible && dockProcessIdentifier == processIdentifier
    }

    func isPointerInsideDockPanel() -> Bool {
        guard panel.isVisible, dockProcessIdentifier != nil else { return false }
        return panel.frame.insetBy(dx: -8, dy: -8).contains(NSEvent.mouseLocation)
    }

    func cancel() {
        clearSession()
    }

    private func clearSession() {
        sessionToken &+= 1
        stopLiveUpdates()
        asyncRefreshTask?.cancel()
        asyncRefreshTask = nil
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
        panel.orderOut(nil)
        viewModel.windows = []
        viewModel.hoveredIndex = nil
        viewModel.needsVerticalScroll = false
        sessionScreen = nil
        sessionOriginWindowIdentifier = nil
        let hadDockPreview = dockProcessIdentifier != nil
        dockProcessIdentifier = nil
        dockAnchorPoint = nil
        suppressedDockWindowIdentifiers.removeAll()
        viewModel.isDockPreview = false
        viewModel.showsCloseButtons = false
        hostingController.view.layer?.masksToBounds = true
        panel.hasShadow = true
        if hadDockPreview {
            onDockPreviewVisibilityChanged?(false)
        }
    }

    private func cycle(by offset: Int) {
        if dockProcessIdentifier != nil {
            cancel()
        }

        if !panel.isVisible {
            prepareSession(menuSession: false)
            // Open immediately using cached downscaled previews (capturing only
            // newly discovered windows), then refresh all thumbnails asynchronously
            // off the main thread so Command-Tab appears without stall.
            loadWindowsSync(
                preservingSelection: false,
                refreshCachedPreviews: false
            )
            guard !viewModel.windows.isEmpty else {
                showPanel()
                return
            }

            sessionOriginWindowIdentifier = viewModel.windows.first?.id
            viewModel.selectedIndex = InitialWindowSelection.index(
                windowCount: viewModel.windows.count,
                movingForward: offset > 0
            )
            showPanel()
            if InitialWindowDiscovery.shouldRefreshPreviews(
                hasCachedWindows: !cachedGlobalWindows.isEmpty,
                isOpeningSwitcher: true
            ) {
                scheduleAsyncPreviewRefresh(bestResolution: true)
            }
            scheduleDelayedGlobalLiveStreams()
            return
        }

        guard !viewModel.windows.isEmpty else { return }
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
        let token = sessionToken
        let targetDockPID = dockProcessIdentifier
        let selectedIdentifier = preservingSelection ? viewModel.selectedWindow?.id : nil
        let settings = settingsStore.load()
        viewModel.showWindowTitles = settings.showWindowTitles

        // When live 60fps SCStream video is active for Dock or sustained Command-Tab,
        // avoid redundant static thumbnail recaptures during structural refreshes.
        let shouldRefreshCachedPreviews = targetDockPID == nil && !isLiveStreamingGlobal
        let refreshLimit: Int? = panel.isVisible && targetDockPID == nil ? 4 : nil

        asyncRefreshTask?.cancel()
        asyncRefreshTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let discoveredWindows = await self.windowService.discoverWindowsAsync(
                includeMinimized: settings.includeMinimizedWindows,
                processIdentifier: targetDockPID,
                refreshPreviews: shouldRefreshCachedPreviews,
                previewRefreshLimit: refreshLimit
            )
            guard !Task.isCancelled, self.sessionToken == token, self.panel.isVisible else {
                return
            }
            self.applyDiscoveredWindows(
                discoveredWindows,
                selectedIdentifier: selectedIdentifier
            )
            if self.dockProcessIdentifier != nil || self.isLiveStreamingGlobal {
                self.syncLiveStreams()
            }
        }
    }

    private func scheduleAsyncPreviewRefresh(
        bestResolution: Bool,
        onlyMinimized: Bool = false
    ) {
        let token = sessionToken
        let targets = onlyMinimized
            ? viewModel.windows.filter(\.isMinimized)
            : viewModel.windows
        guard !targets.isEmpty else { return }

        asyncRefreshTask?.cancel()
        asyncRefreshTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let updatedPreviews = await self.windowService.refreshPreviewsAsync(
                for: targets,
                bestResolution: bestResolution
            )
            guard !Task.isCancelled, self.sessionToken == token, self.panel.isVisible else {
                return
            }
            for window in self.viewModel.windows {
                if
                    let windowID = window.windowIdentifier,
                    let image = updatedPreviews[windowID]
                {
                    window.preview = image
                }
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

        let requests: [LiveStreamRequest] = viewModel.windows.compactMap { window in
            guard !window.isMinimized, let windowID = window.windowIdentifier else {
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
        selectedIdentifier: String?
    ) {
        let previousIDs = viewModel.windows.map(\.id)
        let previousBounds = viewModel.windows.map(\.bounds)
        let existingByID = Dictionary(
            uniqueKeysWithValues: viewModel.windows.map { ($0.id, $0) }
        )

        if dockProcessIdentifier != nil {
            let discoveredIdentifiers = Set(discoveredWindows.map(\.id))
            suppressedDockWindowIdentifiers = suppressedDockWindowIdentifiers.filter {
                discoveredIdentifiers.contains($0)
            }
            let availableWindows = discoveredWindows.filter {
                !suppressedDockWindowIdentifiers.contains($0.id)
            }
            let windowsByIdentifier = Dictionary(
                uniqueKeysWithValues: availableWindows.map { ($0.id, $0) }
            )
            let discoveryRanks = Dictionary(
                uniqueKeysWithValues: availableWindows.enumerated().map {
                    ($0.element.id, $0.offset)
                }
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
                previouslyDisplayedIdentifiers: viewModel.windows.map(\.id),
                creationOrderedIdentifiers: creationOrderedIdentifiers
            )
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
            if
                panel.isVisible,
                nextWindows.map(\.id) != previousIDs
                    || nextWindows.map(\.bounds) != previousBounds
            {
                sizeAndPositionPanel()
            }
            return
        }

        cachedGlobalWindows = discoveredWindows
        let windowsByIdentifier = Dictionary(
            uniqueKeysWithValues: discoveredWindows.map { ($0.id, $0) }
        )
        let discoveredIdentifiers = discoveredWindows.map(\.id)
        let currentIdentifier = panel.isVisible
            ? sessionOriginWindowIdentifier
            : windowService.focusedWindowIdentifier(in: discoveredWindows)
        let orderedIdentifiers = windowSwitchRecency.reconcile(
            discoveredWindowIdentifiers: discoveredIdentifiers,
            currentWindowIdentifier: currentIdentifier,
            minimizedWindowIdentifiers: Set(
                discoveredWindows.lazy.filter(\.isMinimized).map(\.id)
            )
        )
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

    private func showPanel() {
        sizeAndPositionPanel()
        panel.orderFrontRegardless()
        if dockProcessIdentifier != nil {
            onDockPreviewVisibilityChanged?(true)
        }
        startLiveUpdates()
    }

    private func sizeAndPositionPanel(animated: Bool = false) {
        let screen = sessionScreen ?? screenContainingPointer()
        guard let visibleFrame = screen?.visibleFrame else { return }

        let panelPadding = dockProcessIdentifier == nil
            ? Self.panelPadding
            : DockWindowPreviewLayout.panelPadding
        let cardSpacing = dockProcessIdentifier == nil
            ? Self.cardSpacing
            : DockWindowPreviewLayout.cardSpacing
        let availableWidth = max(1, visibleFrame.width - 64)
        let availableHeight = max(1, visibleFrame.height - 64)
        let screenAspectRatio = displayAspectRatio(for: screen) ?? (16.0 / 9.0)

        if dockProcessIdentifier != nil {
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
            let width = panelPadding * 2
                + cardWidths.reduce(0, +)
                + spacingWidth
            let panelHeight = panelPadding * 2
                + DockWindowPreviewLayout.captionHeight
                + dockPreviewHeight

            viewModel.columnCount = windowCount
            viewModel.cardWidth = cardWidths.first ?? 200
            viewModel.previewHeight = dockPreviewHeight
            viewModel.needsVerticalScroll = false

            let origin = dockPanelOrigin(
                panelSize: NSSize(width: width, height: panelHeight),
                anchorPoint: dockAnchorPoint ?? NSEvent.mouseLocation,
                screenFrame: screen?.frame ?? visibleFrame,
                visibleFrame: visibleFrame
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
            return
        }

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
        guard panel.isVisible, let selected = viewModel.selectedWindow else {
            cancel()
            return
        }

        windowSwitchRecency.recordSelection(selected.id)
        clearSession()
        windowService.activate(selected)
    }

    private func selectAndCommit(_ index: Int) {
        guard viewModel.windows.indices.contains(index) else { return }
        viewModel.selectedIndex = index
        commit()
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

    private func prepareSession(menuSession: Bool) {
        sessionToken &+= 1
        asyncRefreshTask?.cancel()
        asyncRefreshTask = nil
        selectedPreviewRefreshTask?.cancel()
        selectedPreviewRefreshTask = nil
        liveStreamStartTask?.cancel()
        liveStreamStartTask = nil
        liveStreamManager.stopAll()
        removeMenuDismissMonitors()

        sessionScreen = screenContainingPointer()
        dockProcessIdentifier = nil
        dockAnchorPoint = nil
        isLiveStreamingGlobal = false
        viewModel.isDockPreview = false
        viewModel.showsCloseButtons = false
        viewModel.hoveredIndex = nil
        viewModel.needsVerticalScroll = false
        hostingController.view.layer?.masksToBounds = true
        panel.hasShadow = true
        suppressedDockWindowIdentifiers.removeAll()

        if isMenuSession != menuSession {
            isMenuSession = menuSession
            onMenuSessionChanged?(menuSession)
        }
    }

    private func prepareDockSession(processIdentifier: pid_t) {
        sessionToken &+= 1
        asyncRefreshTask?.cancel()
        asyncRefreshTask = nil
        selectedPreviewRefreshTask?.cancel()
        selectedPreviewRefreshTask = nil
        liveStreamStartTask?.cancel()
        liveStreamStartTask = nil
        removeMenuDismissMonitors()
        if isMenuSession {
            isMenuSession = false
            onMenuSessionChanged?(false)
        }

        if
            let dockProcessIdentifier,
            dockProcessIdentifier != processIdentifier
        {
            suppressedDockWindowIdentifiers.removeAll()
            liveStreamManager.stopAll()
        }
        sessionScreen = screenContainingPointer()
        sessionOriginWindowIdentifier = nil
        dockProcessIdentifier = processIdentifier
        dockAnchorPoint = NSEvent.mouseLocation
        isLiveStreamingGlobal = false
        viewModel.isDockPreview = true
        viewModel.showsCloseButtons = true
        viewModel.hoveredIndex = nil
        viewModel.needsVerticalScroll = false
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

    private func closeDockWindow(at index: Int) {
        guard
            dockProcessIdentifier != nil,
            viewModel.windows.indices.contains(index)
        else {
            return
        }

        let token = sessionToken
        let window = viewModel.windows[index]
        suppressedDockWindowIdentifiers.insert(window.id)
        stopLiveUpdates()
        _ = withAnimation(.easeOut(duration: 0.14)) {
            viewModel.windows.remove(at: index)
        }
        syncLiveStreams()
        if !viewModel.windows.isEmpty {
            sizeAndPositionPanel(animated: true)
        }
        windowService.close(window)
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 180_000_000)
            guard
                let self,
                self.sessionToken == token,
                self.dockProcessIdentifier != nil
            else {
                return
            }
            let settings = self.settingsStore.load()
            let discovered = await self.windowService.discoverWindowsAsync(
                includeMinimized: settings.includeMinimizedWindows,
                processIdentifier: self.dockProcessIdentifier,
                refreshPreviews: false,
                previewRefreshLimit: nil
            )
            guard self.sessionToken == token, self.dockProcessIdentifier != nil else {
                return
            }
            self.applyDiscoveredWindows(discovered, selectedIdentifier: nil)
            if self.viewModel.windows.isEmpty {
                self.cancel()
            } else {
                self.syncLiveStreams()
                self.startLiveUpdates()
            }
        }
    }

    private func dockPanelOrigin(
        panelSize: NSSize,
        anchorPoint: NSPoint,
        screenFrame: NSRect,
        visibleFrame: NSRect
    ) -> NSPoint {
        let margin: CGFloat = 12
        let bottomInset = visibleFrame.minY - screenFrame.minY
        let leftInset = visibleFrame.minX - screenFrame.minX
        let rightInset = screenFrame.maxX - visibleFrame.maxX
        let largestInset = max(bottomInset, leftInset, rightInset)
        let dockIsOnLeft = largestInset > 1
            ? leftInset == largestInset
            : anchorPoint.x - screenFrame.minX < anchorPoint.y - screenFrame.minY
                && anchorPoint.x - screenFrame.minX < screenFrame.maxX - anchorPoint.x
        let dockIsOnRight = largestInset > 1
            ? rightInset == largestInset
            : screenFrame.maxX - anchorPoint.x < anchorPoint.y - screenFrame.minY
                && screenFrame.maxX - anchorPoint.x < anchorPoint.x - screenFrame.minX

        // Auto-hidden Docks do not reserve space in visibleFrame, so fall back
        // to the screen edge nearest the Dock icon under the pointer.
        if dockIsOnLeft {
            return NSPoint(
                x: visibleFrame.minX + margin,
                y: min(
                    max(anchorPoint.y - panelSize.height / 2, visibleFrame.minY),
                    visibleFrame.maxY - panelSize.height
                )
            )
        }

        if dockIsOnRight {
            return NSPoint(
                x: visibleFrame.maxX - panelSize.width - margin,
                y: min(
                    max(anchorPoint.y - panelSize.height / 2, visibleFrame.minY),
                    visibleFrame.maxY - panelSize.height
                )
            )
        }

        return NSPoint(
            x: min(
                max(anchorPoint.x - panelSize.width / 2, visibleFrame.minX),
                visibleFrame.maxX - panelSize.width
            ),
            y: visibleFrame.minY + margin
        )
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
