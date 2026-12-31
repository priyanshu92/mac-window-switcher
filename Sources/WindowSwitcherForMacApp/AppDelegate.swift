import AppCore
import AppKit
import PlatformServices

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let settingsStore = UserDefaultsSwitcherSettingsStore()
    private let permissionsService = MacPermissionsService()
    private let windowService = MacWindowService()
    private let liveStreamManager = LiveWindowStreamManager()
    private let commandTabMonitor = CommandTabMonitor()
    private let dockInteractionMonitor = DockInteractionMonitor()
    private let activeWindowObserver = ActiveWindowObserver()

    private var currentSettings: SwitcherSettings = .default
    private var switcherController: SwitcherController!
    private var statusItemController: StatusItemController!
    private var preferencesController: PreferencesWindowController?
    private var dockHoverTask: Task<Void, Never>?
    private var dockDismissTask: Task<Void, Never>?
    private var hoveredDockProcessIdentifier: pid_t?
    private var pendingDockHoverProcessIdentifier: pid_t?
    private var suppressDockHoverUntil = Date.distantPast

    func applicationDidFinishLaunching(_ notification: Notification) {
        applyDevelopmentIcon()
        currentSettings = settingsStore.load()
        let permissions = permissionsService.snapshot()

        switcherController = SwitcherController(
            windowService: windowService,
            settingsStore: settingsStore,
            liveStreamManager: liveStreamManager
        )
        switcherController.onMenuSessionChanged = { [weak self] active in
            self?.commandTabMonitor.setMenuSessionActive(active)
        }
        switcherController.onDockPreviewVisibilityChanged = { [weak self] visible in
            self?.dockInteractionMonitor.setPreviewVisible(visible)
        }
        switcherController.onDockPanelFrameChanged = { [weak self] frame in
            self?.dockInteractionMonitor.setPreviewPanelFrame(frame)
        }

        activeWindowObserver.onActiveWindowChanged = { [weak self] in
            self?.switcherController.observeActiveWindow()
        }
        activeWindowObserver.start()

        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(workspaceApplicationDidTerminate),
            name: NSWorkspace.didTerminateApplicationNotification,
            object: nil
        )
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(workspaceActiveSpaceDidChange),
            name: NSWorkspace.activeSpaceDidChangeNotification,
            object: nil
        )
        statusItemController = StatusItemController(
            settingsStore: settingsStore,
            permissionsService: permissionsService,
            initialPermissions: permissions,
            delegate: self
        )

        commandTabMonitor.handler = { [weak self] gesture in
            DispatchQueue.main.async {
                guard let self, self.currentSettings.isEnabled else { return }
                self.switcherController.handle(gesture)
            }
        }
        dockInteractionMonitor.handler = { [weak self] event in
            DispatchQueue.main.async {
                self?.handleDockInteraction(event)
            }
        }

        if permissions.canRunSwitcher {
            startMonitorIfEnabled(presentFailureAlert: false)
            startDockMonitorIfEnabled(presentFailureAlert: false)
            switcherController.warmCacheInBackground()
        }
        if ProcessInfo.processInfo.arguments.contains("--preview") {
            DispatchQueue.main.async { [weak self] in
                self?.switcherController.showForMenu()
            }
        } else if
            ProcessInfo.processInfo.arguments.contains("--preferences")
                || !permissions.canRunSwitcher
                || permissions.screenRecording != .granted
        {
            presentPreferencesWindow()
        }
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        activeWindowObserver.refreshAttachment()
        let permissions = permissionsService.snapshot()
        if permissions.canRunSwitcher {
            startMonitorIfEnabled(presentFailureAlert: false)
            startDockMonitorIfEnabled(presentFailureAlert: false)
        }
        preferencesController?.refresh()
        statusItemController?.refresh(permissions: permissions)
    }

    func applicationWillTerminate(_ notification: Notification) {
        activeWindowObserver.stop()
        commandTabMonitor.stop()
        dockInteractionMonitor.stop()
        switcherController?.cancel()
        liveStreamManager.stopAll()
    }

    @objc
    private func workspaceApplicationDidTerminate(_ notification: Notification) {
        guard
            let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey]
                as? NSRunningApplication
        else {
            return
        }
        switcherController.handleApplicationTerminated(
            processIdentifier: app.processIdentifier
        )
    }

    @objc
    private func workspaceActiveSpaceDidChange(_ notification: Notification) {
        cancelDockHover()
        switcherController.dismissDockPreview()
    }

    private func startMonitorIfEnabled(presentFailureAlert: Bool = true) {
        guard currentSettings.isEnabled else {
            commandTabMonitor.stop()
            return
        }

        do {
            try commandTabMonitor.start()
        } catch {
            switcherLog(error.localizedDescription)
            if presentFailureAlert {
                presentError(error)
            }
        }
    }

    private func startDockMonitorIfEnabled(presentFailureAlert: Bool = true) {
        guard currentSettings.dockWindowPreviewsEnabled else {
            dockInteractionMonitor.stop()
            cancelDockHover()
            switcherController.dismissDockPreview()
            return
        }

        do {
            try dockInteractionMonitor.start()
        } catch {
            switcherLog(error.localizedDescription)
            if presentFailureAlert {
                presentError(error)
            }
        }
    }

    private func handleDockInteraction(_ event: DockInteractionEvent) {
        guard currentSettings.dockWindowPreviewsEnabled else { return }

        switch event {
        case let .hover(target):
            handleDockHover(target)
        case let .click(target):
            handleDockClick(target)
        case .contextMenu:
            cancelDockHover()
            dockInteractionMonitor.suppressHoverForContextMenu()
            switcherController.dismissDockPreview()
        }
    }

    private func handleDockHover(_ target: DockApplicationTarget?) {
        // Never allow passive Dock hovering to hijack an active Command-Tab session.
        if switcherController.isShowingGlobalSwitcher {
            cancelDockHover()
            return
        }

        guard let target else {
            // Always honor pointer exit even during post-click suppression so a
            // multi-window picker opened by click still dismisses when leaving it.
            hoveredDockProcessIdentifier = nil
            cancelPendingDockHover()
            switcherController.cancelPendingDockLoad()
            scheduleDockDismissal()
            return
        }

        guard let application = runningApplication(for: target) else {
            hoveredDockProcessIdentifier = nil
            cancelPendingDockHover()
            switcherController.cancelPendingDockLoad()
            scheduleDockDismissal()
            return
        }

        let processIdentifier = application.processIdentifier
        let anchorPoint = target.iconFrame.map {
            NSPoint(x: $0.midX, y: $0.midY)
        } ?? NSEvent.mouseLocation
        hoveredDockProcessIdentifier = processIdentifier
        dockDismissTask?.cancel()
        dockDismissTask = nil

        if switcherController.isShowingDockWindows(processIdentifier: processIdentifier) {
            cancelPendingDockHover()
            switcherController.cancelPendingDockLoad()
            return
        }

        let remainingSuppression = suppressDockHoverUntil.timeIntervalSinceNow
        // When a Dock preview is already visible (and not suppressed after click),
        // switch icons immediately with zero artificial delay.
        if remainingSuppression <= 0, switcherController.isShowingAnyDockPreview {
            cancelPendingDockHover()
            switcherController.showDockWindows(
                processIdentifier: processIdentifier,
                iconFrame: target.iconFrame,
                anchorPoint: anchorPoint
            )
            return
        }

        guard pendingDockHoverProcessIdentifier != processIdentifier else { return }

        let delaySeconds = max(DockPreviewTiming.hoverIntentDelay, remainingSuppression)
        cancelPendingDockHover()
        pendingDockHoverProcessIdentifier = processIdentifier
        dockHoverTask = Task { @MainActor [weak self] in
            try? await Task.sleep(
                nanoseconds: UInt64(max(0, delaySeconds) * 1_000_000_000)
            )
            guard
                !Task.isCancelled,
                let self,
                !self.switcherController.isShowingGlobalSwitcher,
                self.hoveredDockProcessIdentifier == processIdentifier
            else {
                return
            }
            self.pendingDockHoverProcessIdentifier = nil
            self.dockHoverTask = nil
            self.switcherController.showDockWindows(
                processIdentifier: processIdentifier,
                iconFrame: target.iconFrame,
                anchorPoint: anchorPoint
            )
        }
    }

    private func handleDockClick(_ target: DockApplicationTarget) {
        suppressDockHoverUntil = Date().addingTimeInterval(0.7)
        hoveredDockProcessIdentifier = nil
        cancelDockHover()
        dockInteractionMonitor.resetHoverState()

        guard let application = runningApplication(for: target) else {
            switcherController.dismissDockPreview()
            return
        }

        let anchorPoint = target.iconFrame.map {
            NSPoint(x: $0.midX, y: $0.midY)
        } ?? NSEvent.mouseLocation
        switch switcherController.handleDockClick(
            processIdentifier: application.processIdentifier,
            iconFrame: target.iconFrame,
            anchorPoint: anchorPoint
        ) {
        case .noWindows:
            // Reopening a shared bundle URL can activate a different instance.
            if let bundleID = application.bundleIdentifier,
               NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).count > 1 {
                application.activate(options: [])
            } else {
                reopenApplication(at: target.bundleURL)
            }
        case .activatedWindow, .presentedWindows:
            break
        }
    }

    private func scheduleDockDismissal() {
        guard dockDismissTask == nil else { return }

        dockDismissTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 180_000_000)
            guard !Task.isCancelled, let self else { return }
            self.dockDismissTask = nil
            if !self.switcherController.isPointerInsideDockPanel() {
                self.switcherController.dismissDockPreview(animated: true)
            }
        }
    }

    private func cancelPendingDockHover() {
        dockHoverTask?.cancel()
        dockHoverTask = nil
        pendingDockHoverProcessIdentifier = nil
    }

    private func cancelDockHover() {
        cancelPendingDockHover()
        dockDismissTask?.cancel()
        dockDismissTask = nil
        hoveredDockProcessIdentifier = nil
    }

    private func runningApplication(
        for target: DockApplicationTarget
    ) -> NSRunningApplication? {
        guard
            let pid = target.processIdentifier,
            let application = NSRunningApplication(processIdentifier: pid),
            !application.isTerminated,
            let url = application.bundleURL?.standardizedFileURL,
            url.path == target.bundleURL.path
                || url.resolvingSymlinksInPath().path == target.bundleURL.resolvingSymlinksInPath().path
        else { return nil }
        return application
    }

    private func reopenApplication(at bundleURL: URL) {
        let configuration = NSWorkspace.OpenConfiguration()
        NSWorkspace.shared.openApplication(
            at: bundleURL,
            configuration: configuration
        ) { _, error in
            if let error {
                switcherLog("Opening Dock application failed: \(error.localizedDescription)")
            }
        }
    }

    private func presentError(_ error: Error) {
        let alert = NSAlert(error: error)
        alert.alertStyle = .warning
        alert.runModal()
    }

    private func refreshPermissionUI() {
        activeWindowObserver.refreshAttachment()
        let permissions = permissionsService.snapshot()
        if permissions.canRunSwitcher {
            startMonitorIfEnabled(presentFailureAlert: false)
            startDockMonitorIfEnabled(presentFailureAlert: false)
        }
        preferencesController?.refresh()
        statusItemController.refresh(permissions: permissions)
    }

    private func presentPreferencesWindow() {
        let controller = preferencesController ?? {
            let created = PreferencesWindowController(
                settingsStore: settingsStore,
                permissionsService: permissionsService,
                delegate: self
            )
            preferencesController = created
            return created
        }()
        controller.refresh()
        controller.showWindow(nil)
        controller.window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func applyDevelopmentIcon() {
        guard !LaunchAtStartupAvailability.isAvailable(bundleURL: Bundle.main.bundleURL) else {
            return
        }
        let iconURL = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("Resources/AppIcon.png")
        if FileManager.default.fileExists(atPath: iconURL.path),
           let icon = NSImage(contentsOf: iconURL)
        {
            NSApp.applicationIconImage = icon
        }
    }
}

extension AppDelegate: StatusItemControllerDelegate {
    func showSwitcher() {
        switcherController.showForMenu()
    }

    func showPreferences() {
        presentPreferencesWindow()
    }

    func setSwitcherEnabled(_ enabled: Bool) {
        var settings = currentSettings
        settings.isEnabled = enabled
        do {
            try settingsStore.save(settings)
            currentSettings = settings
            startMonitorIfEnabled()
            preferencesController?.refresh()
            statusItemController.refresh()
        } catch {
            presentError(error)
        }
    }

    func requestAccessibility() {
        _ = permissionsService.requestAccessibility()
        refreshPermissionUI()
    }

    func requestScreenRecording() {
        _ = permissionsService.requestScreenRecording()
        refreshPermissionUI()
    }

    func openInputMonitoringSettings() {
        _ = permissionsService.openInputMonitoringSettings()
        refreshPermissionUI()
    }

    func quitApplication() {
        NSApp.terminate(nil)
    }
}

extension AppDelegate: PreferencesWindowControllerDelegate {
    func preferencesDidChange(_ settings: SwitcherSettings) {
        currentSettings = settings
        startMonitorIfEnabled()
        startDockMonitorIfEnabled()
        statusItemController.refresh()
    }

    func preferencesDidRequestPreview() {
        switcherController.showForMenu()
    }

    func preferencesDidRequestAccessibility() {
        requestAccessibility()
    }

    func preferencesDidRequestScreenRecording() {
        requestScreenRecording()
    }

    func preferencesDidRequestInputMonitoring() {
        openInputMonitoringSettings()
    }
}
