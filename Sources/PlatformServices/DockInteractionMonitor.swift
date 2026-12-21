import AppCore
import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

public struct DockApplicationTarget: Equatable, Sendable {
    public let bundleURL: URL

    public init(bundleURL: URL) {
        self.bundleURL = bundleURL
    }
}

public enum DockInteractionEvent: Equatable, Sendable {
    case hover(DockApplicationTarget?)
    case click(DockApplicationTarget)
    case contextMenu
}

private final class DockTapState: @unchecked Sendable {
    private let lock = NSLock()
    private var handler: (@Sendable (DockInteractionEvent) -> Void)?
    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var runLoop: CFRunLoop?
    private var contextMenuActive = false
    private var cgScreenFrames: [CGRect] = []

    var isRunning: Bool {
        lock.lock()
        defer { lock.unlock() }
        return eventTap != nil
    }

    var isContextMenuActive: Bool {
        lock.lock()
        defer { lock.unlock() }
        return contextMenuActive
    }

    func setHandler(_ handler: (@Sendable (DockInteractionEvent) -> Void)?) {
        lock.lock()
        self.handler = handler
        lock.unlock()
    }

    func setContextMenuActive(_ active: Bool) {
        lock.lock()
        contextMenuActive = active
        lock.unlock()
    }

    func updateScreenFrames(_ frames: [CGRect]) {
        lock.lock()
        cgScreenFrames = frames
        lock.unlock()
    }

    func configureStart(tap: CFMachPort, source: CFRunLoopSource?) {
        lock.lock()
        eventTap = tap
        runLoopSource = source
        lock.unlock()
    }

    func attachRunLoop(_ runLoop: CFRunLoop) -> (CFMachPort?, CFRunLoopSource?) {
        lock.lock()
        self.runLoop = runLoop
        let result = (eventTap, runLoopSource)
        lock.unlock()
        return result
    }

    func stopAndClear() -> (CFMachPort?, CFRunLoop?) {
        lock.lock()
        let tap = eventTap
        let currentRunLoop = runLoop
        eventTap = nil
        runLoopSource = nil
        runLoop = nil
        contextMenuActive = false
        lock.unlock()
        return (tap, currentRunLoop)
    }

    func handleEvent(
        type: CGEventType,
        event: CGEvent
    ) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            lock.lock()
            let tap = eventTap
            lock.unlock()
            if let tap {
                CGEvent.tapEnable(tap: tap, enable: true)
            }
            return Unmanaged.passUnretained(event)
        }

        if type == .keyDown {
            let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
            lock.lock()
            if DockPointerInteraction.shouldClearContextMenu(
                keyCode: keyCode,
                contextMenuActive: contextMenuActive
            ) {
                contextMenuActive = false
            }
            lock.unlock()
            return Unmanaged.passUnretained(event)
        }

        let button: DockPointerButton
        switch type {
        case .leftMouseDown:
            button = .primary
        case .rightMouseDown:
            button = .secondary
        default:
            return Unmanaged.passUnretained(event)
        }

        lock.lock()
        let menuActive = contextMenuActive
        if !DockPointerInteraction.shouldResolveDockTarget(contextMenuActive: menuActive) {
            if type == .leftMouseDown {
                contextMenuActive = false
            }
            lock.unlock()
            return Unmanaged.passUnretained(event)
        }
        let screenFrames = cgScreenFrames
        let callback = handler
        lock.unlock()

        // Fast-reject clicks outside possible Dock edges before doing any
        // Accessibility IPC so non-Dock clicks never wait on foreign apps.
        guard
            screenFrames.isEmpty
                || DockEdgeFilter.isNearPossibleDockEdge(
                    point: event.location,
                    screenFrames: screenFrames,
                    origin: .topLeft
                ),
            let target = DockAccessibilityResolver.applicationTarget(at: event.location)
        else {
            return Unmanaged.passUnretained(event)
        }

        switch DockPointerInteraction.action(
            button: button,
            controlPressed: event.flags.contains(.maskControl),
            contextMenuActive: false
        ) {
        case .handlePrimaryClick:
            // Suppressing the mouse-down is sufficient to prevent the Dock from
            // activating an arbitrary app window. Mouse-up remains unmonitored so
            // native context-menu commands receive their complete tracking sequence.
            callback?(.click(target))
            return nil
        case .dismissForContextMenu:
            lock.lock()
            contextMenuActive = true
            lock.unlock()
            callback?(.contextMenu)
            return Unmanaged.passUnretained(event)
        case .ignore:
            return Unmanaged.passUnretained(event)
        }
    }
}

private let sharedDockTapState = DockTapState()

private func dockEventCallback(
    proxy: CGEventTapProxy,
    type: CGEventType,
    event: CGEvent,
    refcon: UnsafeMutableRawPointer?
) -> Unmanaged<CGEvent>? {
    sharedDockTapState.handleEvent(type: type, event: event)
}

private enum DockAccessibilityResolver {
    // Dock app icons expose the AXApplicationDockItem subrole and an AXURL
    // pointing to the application bundle:
    // https://developer.apple.com/documentation/applicationservices/1462077-axuielementcopyelementatposition
    private static let applicationDockItemSubrole = "AXApplicationDockItem"

    static func applicationTarget(at point: CGPoint) -> DockApplicationTarget? {
        let systemWideElement = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(systemWideElement, 0.1)
        var hitElement: AXUIElement?
        guard
            AXUIElementCopyElementAtPosition(
                systemWideElement,
                Float(point.x),
                Float(point.y),
                &hitElement
            ) == .success,
            let hitElement
        else {
            return nil
        }

        var candidate: AXUIElement? = hitElement
        for _ in 0..<6 {
            guard let element = candidate else { break }
            let subrole = copyAttribute(
                element,
                attribute: kAXSubroleAttribute as CFString,
                as: String.self
            )
            if
                subrole == applicationDockItemSubrole,
                let bundleURL = copyAttribute(
                    element,
                    attribute: kAXURLAttribute as CFString,
                    as: URL.self
                )
            {
                return DockApplicationTarget(bundleURL: bundleURL.standardizedFileURL)
            }

            candidate = copyAttribute(
                element,
                attribute: kAXParentAttribute as CFString,
                as: AXUIElement.self
            )
        }
        return nil
    }

    private static func copyAttribute<T>(
        _ element: AXUIElement,
        attribute: CFString,
        as type: T.Type
    ) -> T? {
        var value: CFTypeRef?
        guard
            AXUIElementCopyAttributeValue(element, attribute, &value) == .success,
            let value
        else {
            return nil
        }
        return value as? T
    }
}

@MainActor
public final class DockInteractionMonitor {
    public enum MonitorError: LocalizedError {
        case eventTapCreationFailed

        public var errorDescription: String? {
            "Window Switcher could not monitor Dock clicks. Grant Accessibility and Input Monitoring permissions, then restart the app."
        }
    }

    public var handler: (@Sendable (DockInteractionEvent) -> Void)? {
        didSet {
            sharedDockTapState.setHandler(handler)
        }
    }

    private var monitorThread: Thread?
    private var mouseMovedMonitor: Any?
    private var screenChangeObserver: NSObjectProtocol?
    private var hoverResolutionTask: Task<Void, Never>?
    private var lastEmittedHoverTarget: DockApplicationTarget?
    private var isPreviewVisible = false

    public init() {}

    public func setPreviewVisible(_ visible: Bool) {
        isPreviewVisible = visible
    }

    public func start() throws {
        guard !sharedDockTapState.isRunning else { return }

        refreshScreenFrames()
        screenChangeObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshScreenFrames()
            }
        }

        let eventMask =
            (1 << CGEventType.leftMouseDown.rawValue)
            | (1 << CGEventType.rightMouseDown.rawValue)
            | (1 << CGEventType.keyDown.rawValue)
            | (1 << CGEventType.tapDisabledByTimeout.rawValue)
            | (1 << CGEventType.tapDisabledByUserInput.rawValue)

        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: CGEventMask(eventMask),
            callback: dockEventCallback,
            userInfo: nil
        ) else {
            if let screenChangeObserver {
                NotificationCenter.default.removeObserver(screenChangeObserver)
                self.screenChangeObserver = nil
            }
            throw MonitorError.eventTapCreationFailed
        }

        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        sharedDockTapState.configureStart(tap: tap, source: source)

        // Keeping the mouse tap on its own run loop prevents main-thread UI work
        // from delaying clicks or causing macOS to time out the event tap.
        let started = DispatchSemaphore(value: 0)
        let thread = Thread {
            let runLoop = CFRunLoopGetCurrent()!
            let (tapReference, sourceReference) = sharedDockTapState.attachRunLoop(runLoop)
            if let sourceReference {
                CFRunLoopAddSource(runLoop, sourceReference, .commonModes)
            }
            if let tapReference {
                CGEvent.tapEnable(tap: tapReference, enable: true)
            }
            started.signal()
            CFRunLoopRun()
        }
        thread.name = "Window Switcher Dock Monitor"
        monitorThread = thread
        thread.start()
        started.wait()

        mouseMovedMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: .mouseMoved
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.pointerDidMove()
            }
        }
    }

    public func stop() {
        hoverResolutionTask?.cancel()
        hoverResolutionTask = nil
        if let mouseMovedMonitor {
            NSEvent.removeMonitor(mouseMovedMonitor)
        }
        mouseMovedMonitor = nil
        if let screenChangeObserver {
            NotificationCenter.default.removeObserver(screenChangeObserver)
        }
        screenChangeObserver = nil

        let (tap, runLoop) = sharedDockTapState.stopAndClear()
        if let tap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
        }
        if let runLoop {
            CFRunLoopStop(runLoop)
        }
        monitorThread = nil
        emitHoverIfChanged(nil)
    }

    private func pointerDidMove() {
        hoverResolutionTask?.cancel()
        hoverResolutionTask = nil

        if sharedDockTapState.isContextMenuActive {
            emitHoverIfChanged(nil)
            return
        }

        let pointerLocation = NSEvent.mouseLocation
        let screenFrames = NSScreen.screens.map(\.frame)
        guard DockEdgeFilter.isNearPossibleDockEdge(
            point: pointerLocation,
            screenFrames: screenFrames,
            origin: .bottomLeft
        ) else {
            emitHoverIfChanged(nil)
            return
        }

        hoverResolutionTask = Task { @MainActor [weak self] in
            try? await Task.sleep(
                nanoseconds: UInt64(
                    DockPreviewTiming.hoverDetectionDebounce * 1_000_000_000
                )
            )
            guard !Task.isCancelled, let self else { return }
            let cgLocation = CGEvent(source: nil)?.location
            let target: DockApplicationTarget?
            if let cgLocation {
                target = await Task.detached(priority: .userInitiated) {
                    DockAccessibilityResolver.applicationTarget(at: cgLocation)
                }.value
            } else {
                target = nil
            }
            guard !Task.isCancelled else { return }
            self.emitHoverIfChanged(target)
            self.hoverResolutionTask = nil
        }
    }

    public func suppressHoverForContextMenu() {
        hoverResolutionTask?.cancel()
        hoverResolutionTask = nil
        sharedDockTapState.setContextMenuActive(true)
        emitHoverIfChanged(nil)
    }

    public func resetHoverState() {
        hoverResolutionTask?.cancel()
        hoverResolutionTask = nil
        lastEmittedHoverTarget = nil
    }

    private func emitHoverIfChanged(_ target: DockApplicationTarget?) {
        // When no Dock preview is visible, skip duplicate nil events so normal desktop
        // mouse movement does no extra main-thread work. While a preview panel is open,
        // still notify nil so moving from inside the panel back onto the desktop dismisses it.
        guard target != lastEmittedHoverTarget || (target == nil && isPreviewVisible) else {
            return
        }
        lastEmittedHoverTarget = target
        handler?(.hover(target))
    }

    private func refreshScreenFrames() {
        var displayCount: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &displayCount) == .success, displayCount > 0 else {
            sharedDockTapState.updateScreenFrames([])
            return
        }
        var displays = [CGDirectDisplayID](repeating: 0, count: Int(displayCount))
        guard CGGetActiveDisplayList(displayCount, &displays, &displayCount) == .success else {
            sharedDockTapState.updateScreenFrames([])
            return
        }
        let frames = displays.prefix(Int(displayCount)).map { CGDisplayBounds($0) }
        sharedDockTapState.updateScreenFrames(frames)
    }
}
