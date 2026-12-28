import AppCore
import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import os

public struct DockApplicationTarget: Equatable, Sendable {
    public let bundleURL: URL
    public internal(set) var iconFrame: CGRect?
    public let processIdentifier: pid_t?

    public init(bundleURL: URL, iconFrame: CGRect? = nil, processIdentifier: pid_t? = nil) {
        self.bundleURL = bundleURL
        self.iconFrame = iconFrame
        self.processIdentifier = processIdentifier
    }

    public static func == (lhs: DockApplicationTarget, rhs: DockApplicationTarget) -> Bool {
        lhs.bundleURL == rhs.bundleURL && lhs.processIdentifier == rhs.processIdentifier
    }
}

public enum DockInteractionEvent: Equatable, Sendable {
    case hover(DockApplicationTarget?)
    case click(DockApplicationTarget)
    case contextMenu
}

private struct DockAXElementBox: @unchecked Sendable {
    let element: AXUIElement
}

private struct PendingDockPrimaryPress {
    let id: UInt64
    let location: CGPoint
    let timestamp: ContinuousClock.Instant
    let target: DockApplicationTarget
    let flags: CGEventFlags
    let clickState: Int64
}

private enum DockHitTestResult {
    case target(DockApplicationTarget, DockAXElementBox)
    case none
    case staleDockProcess
}

private enum DockMenuPresence: Sendable {
    case open
    case closed
    case unknown
}

private final class DockTapState: @unchecked Sendable {
    // Sentinel written to eventSourceUserData so re-posted mouse-down events for
    // native Dock icon dragging / press-and-hold bypass our own event tap.
    private static let syntheticPassthroughTag: Int64 = 0x5753_444F_434B
    private static let dragDistanceThreshold: CGFloat = 6
    private static let holdDurationSeconds: CFTimeInterval = 0.35
    private static let holdDurationThreshold: Duration = .milliseconds(350)

    private let lock = NSLock()
    private var handler: (@Sendable (DockInteractionEvent) -> Void)?
    private var staleDockHandler: (@Sendable () -> Void)?
    private var menuInteractionHandler: (@Sendable (UInt64) -> Void)?
    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var runLoop: CFRunLoop?
    private var holdTimer: CFRunLoopTimer?
    private var contextMenuActive = false
    private var contextMenuGeneration: UInt64 = 0
    private var contextMenuOpenedAt: ContinuousClock.Instant?
    private var contextMenuSeenOpen = false
    private var contextMenuOwnerElement: DockAXElementBox?
    private var cgScreenGeometries: [DockScreenGeometry] = []
    private var primaryScreenHeight: CGFloat?
    private var previewPanelFrameCG: CGRect?
    private var dock: DockAccessibilityResolver?
    private var configuredDockEdge: DockEdge?
    private var nextPrimaryPressID: UInt64 = 0
    private var pendingPrimaryPress: PendingDockPrimaryPress?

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

    func contextMenuSnapshot() -> (
        active: Bool,
        generation: UInt64,
        owner: DockAXElementBox?,
        openedAt: ContinuousClock.Instant?,
        seenOpen: Bool
    ) {
        lock.lock()
        defer { lock.unlock() }
        return (
            contextMenuActive,
            contextMenuGeneration,
            contextMenuOwnerElement,
            contextMenuOpenedAt,
            contextMenuSeenOpen
        )
    }

    var cachedDock: DockAccessibilityResolver? {
        lock.lock()
        defer { lock.unlock() }
        return dock
    }

    func setHandler(_ handler: (@Sendable (DockInteractionEvent) -> Void)?) {
        lock.lock()
        self.handler = handler
        lock.unlock()
    }

    func setStaleDockHandler(_ handler: (@Sendable () -> Void)?) {
        lock.lock()
        staleDockHandler = handler
        lock.unlock()
    }

    func setMenuInteractionHandler(_ handler: (@Sendable (UInt64) -> Void)?) {
        lock.lock()
        menuInteractionHandler = handler
        lock.unlock()
    }

    func setContextMenuActive(_ active: Bool, owner: DockAXElementBox? = nil) {
        lock.lock()
        contextMenuGeneration &+= 1
        contextMenuActive = active
        contextMenuOwnerElement = active ? owner : nil
        contextMenuOpenedAt = active ? ContinuousClock.now : nil
        contextMenuSeenOpen = false
        lock.unlock()
    }

    func ensureContextMenuActive() {
        lock.lock()
        if !contextMenuActive {
            contextMenuGeneration &+= 1
            contextMenuActive = true
            contextMenuOpenedAt = ContinuousClock.now
            contextMenuSeenOpen = false
        }
        lock.unlock()
    }

    func markContextMenuSeenOpen(generation: UInt64) {
        lock.lock()
        if contextMenuActive, contextMenuGeneration == generation {
            contextMenuSeenOpen = true
        }
        lock.unlock()
    }

    func clearContextMenuIfMatching(generation: UInt64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard contextMenuActive, contextMenuGeneration == generation else {
            return false
        }
        contextMenuActive = false
        contextMenuOwnerElement = nil
        contextMenuOpenedAt = nil
        contextMenuSeenOpen = false
        return true
    }

    func clearContextMenuIfKeyMatches(_ keyCode: Int64) {
        lock.lock()
        if DockPointerInteraction.shouldClearContextMenu(
            keyCode: keyCode,
            contextMenuActive: contextMenuActive
        ) {
            contextMenuGeneration &+= 1
            contextMenuActive = false
            contextMenuOwnerElement = nil
            contextMenuOpenedAt = nil
            contextMenuSeenOpen = false
        }
        lock.unlock()
    }

    func updateDisplayConfiguration(
        cgGeometries: [DockScreenGeometry],
        primaryScreenHeight: CGFloat?,
        configuredDockEdge: DockEdge?
    ) {
        lock.lock()
        cgScreenGeometries = cgGeometries
        self.primaryScreenHeight = primaryScreenHeight
        self.configuredDockEdge = configuredDockEdge
        lock.unlock()
    }

    func updatePreviewPanelFrameCG(_ frame: CGRect?) {
        lock.lock()
        previewPanelFrameCG = frame
        lock.unlock()
    }

    func updateDockProcessIdentifier(_ processIdentifier: pid_t?) {
        lock.lock()
        // A launch or exit can change which process owns a tile even if Dock did not
        // restart. An in-flight lookup must not populate the new resolver's cache.
        dock = processIdentifier.map(DockAccessibilityResolver.init)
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
        let timer = holdTimer
        holdTimer = nil
        eventTap = nil
        runLoopSource = nil
        runLoop = nil
        contextMenuGeneration &+= 1
        contextMenuActive = false
        contextMenuOwnerElement = nil
        contextMenuOpenedAt = nil
        contextMenuSeenOpen = false
        previewPanelFrameCG = nil
        pendingPrimaryPress = nil
        dock = nil
        lock.unlock()
        if let timer {
            CFRunLoopTimerInvalidate(timer)
        }
        return (tap, currentRunLoop)
    }

    func handleEvent(
        proxy: CGEventTapProxy,
        type: CGEventType,
        event: CGEvent
    ) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            lock.lock()
            let tap = eventTap
            let timer = holdTimer
            holdTimer = nil
            pendingPrimaryPress = nil
            lock.unlock()
            if let timer {
                CFRunLoopTimerInvalidate(timer)
            }
            if let tap {
                CGEvent.tapEnable(tap: tap, enable: true)
            }
            return Unmanaged.passUnretained(event)
        }

        if event.getIntegerValueField(.eventSourceUserData) == Self.syntheticPassthroughTag {
            return Unmanaged.passUnretained(event)
        }

        if type == .leftMouseDragged {
            lock.lock()
            guard let pending = pendingPrimaryPress else {
                lock.unlock()
                return Unmanaged.passUnretained(event)
            }
            let dx = event.location.x - pending.location.x
            let dy = event.location.y - pending.location.y
            let draggedFarEnough = hypot(dx, dy) >= Self.dragDistanceThreshold
            let heldLongEnough = ContinuousClock.now - pending.timestamp >= Self.holdDurationThreshold
            guard draggedFarEnough || heldLongEnough else {
                // Suppress tiny sub-threshold jitter until we know whether this is
                // a click or a drag so Dock never sees drag events before mouseDown.
                lock.unlock()
                return nil
            }
            pendingPrimaryPress = nil
            let timer = holdTimer
            holdTimer = nil
            let callback = handler
            lock.unlock()
            if let timer {
                CFRunLoopTimerInvalidate(timer)
            }

            // Deliver the original mouseDown strictly before this drag event so
            // native Dock icon rearrangement / drag-out works seamlessly.
            callback?(.hover(nil))
            repostMouseDown(pending, via: proxy)
            return Unmanaged.passUnretained(event)
        }

        if type == .leftMouseUp {
            lock.lock()
            guard let pending = pendingPrimaryPress else {
                lock.unlock()
                return Unmanaged.passUnretained(event)
            }
            pendingPrimaryPress = nil
            let timer = holdTimer
            holdTimer = nil
            let callback = handler
            lock.unlock()
            if let timer {
                CFRunLoopTimerInvalidate(timer)
            }

            let heldLongEnough = ContinuousClock.now - pending.timestamp >= Self.holdDurationThreshold
            if heldLongEnough {
                // Deliver mouseDown strictly before mouseUp via the tap proxy so
                // slow clicks still activate cleanly in chronological order.
                repostMouseDown(pending, via: proxy)
                return Unmanaged.passUnretained(event)
            }

            callback?(.click(pending.target))
            return nil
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
        let previousTimer = holdTimer
        holdTimer = nil
        pendingPrimaryPress = nil
        let menuActive = contextMenuActive
        let menuGen = contextMenuGeneration
        let geometries = cgScreenGeometries
        let primaryHeight = primaryScreenHeight
        let panelFrameCG = previewPanelFrameCG
        let fallbackEdge = configuredDockEdge
        let dock = self.dock
        let callback = handler
        let staleCallback = staleDockHandler
        let menuInteractionCallback = menuInteractionHandler
        lock.unlock()
        if let previousTimer {
            CFRunLoopTimerInvalidate(previousTimer)
        }

        // Never swallow clicks aimed at our own Dock preview panel (for example,
        // if an auto-hidden Dock sits beneath the panel edge).
        if let panelFrameCG, panelFrameCG.contains(event.location) {
            return Unmanaged.passUnretained(event)
        }

        if !DockPointerInteraction.shouldResolveDockTarget(contextMenuActive: menuActive) {
            // Never run multi-level AX menu traversal synchronously inside the global
            // mouse event tap. Pass the click through immediately and reconcile menu
            // closure asynchronously via the single serialized menu probe.
            if type == .leftMouseDown {
                menuInteractionCallback?(menuGen)
            }
            return Unmanaged.passUnretained(event)
        }

        // Never query Accessibility until Dock is running and the click falls inside
        // the Dock's edge strip. Querying Dock directly avoids IPC to foreign apps.
        guard
            let dock,
            geometries.isEmpty
                || DockEdgeFilter.isNearDock(
                    point: event.location,
                    screenGeometries: geometries,
                    origin: .topLeft,
                    fallbackEdge: fallbackEdge
                )
        else {
            return Unmanaged.passUnretained(event)
        }

        let hitPoint = DockEdgeFilter.inwardClampedPoint(
            event.location,
            screenGeometries: geometries,
            origin: .topLeft,
            fallbackEdge: fallbackEdge
        )
        let screenFrame = geometries.first(where: { $0.frame.contains(event.location) })?.frame
        var target: DockApplicationTarget
        let hitElementBox: DockAXElementBox
        switch dock.applicationTarget(
            at: hitPoint,
            screenFrameCG: screenFrame,
            canRefreshTiles: false
        ) {
        case let .target(found, elementBox):
            target = found
            hitElementBox = elementBox
        case .none:
            return Unmanaged.passUnretained(event)
        case .staleDockProcess:
            staleCallback?()
            return Unmanaged.passUnretained(event)
        }

        let flags = event.flags
        switch DockPointerInteraction.action(
            button: button,
            controlPressed: flags.contains(.maskControl),
            contextMenuActive: false,
            commandPressed: flags.contains(.maskCommand),
            optionPressed: flags.contains(.maskAlternate),
            shiftPressed: flags.contains(.maskShift)
        ) {
        case .handlePrimaryClick:
            // Never consume a click we cannot route to a specific running instance.
            guard target.processIdentifier != nil, cachedDock === dock else {
                callback?(.hover(nil))
                return Unmanaged.passUnretained(event)
            }
            if let cgFrame = target.iconFrame, let primaryHeight {
                target.iconFrame?.origin.y = primaryHeight - cgFrame.maxY
            }
            // Defer click commit until leftMouseUp while scheduling a 350ms
            // hold timer on the tap run loop so stationary press-and-hold and
            // icon dragging hand off smoothly to the native Dock.
            let clickState = event.getIntegerValueField(.mouseEventClickState)
            lock.lock()
            nextPrimaryPressID &+= 1
            let pressID = nextPrimaryPressID
            let pending = PendingDockPrimaryPress(
                id: pressID,
                location: event.location,
                timestamp: ContinuousClock.now,
                target: target,
                flags: flags,
                clickState: clickState
            )
            pendingPrimaryPress = pending
            let tapRunLoop = runLoop
            lock.unlock()
            scheduleHoldTimer(pressID: pressID, on: tapRunLoop)
            return nil
        case .dismissForContextMenu:
            setContextMenuActive(true, owner: hitElementBox)
            callback?(.contextMenu)
            return Unmanaged.passUnretained(event)
        case .ignore:
            return Unmanaged.passUnretained(event)
        }
    }

    private func scheduleHoldTimer(pressID: UInt64, on targetRunLoop: CFRunLoop?) {
        guard let targetRunLoop else { return }
        let fireDate = CFAbsoluteTimeGetCurrent() + Self.holdDurationSeconds
        let timer = CFRunLoopTimerCreateWithHandler(
            kCFAllocatorDefault,
            fireDate,
            0,
            0,
            0
        ) { [weak self] _ in
            self?.handleHoldTimeout(pressID: pressID)
        }
        guard let timer else { return }
        lock.lock()
        guard pendingPrimaryPress?.id == pressID else {
            lock.unlock()
            CFRunLoopTimerInvalidate(timer)
            return
        }
        holdTimer = timer
        lock.unlock()
        CFRunLoopAddTimer(targetRunLoop, timer, .commonModes)
    }

    private func handleHoldTimeout(pressID: UInt64) {
        lock.lock()
        guard let pending = pendingPrimaryPress, pending.id == pressID else {
            lock.unlock()
            return
        }
        pendingPrimaryPress = nil
        holdTimer = nil
        let callback = handler
        lock.unlock()

        // Button has been held stationary for 350ms: hand mouseDown back to Dock
        // while still held so native press-and-hold menu opens normally.
        callback?(.hover(nil))
        postMouseDownAsync(pending)
    }

    private func makeSyntheticMouseDown(from pending: PendingDockPrimaryPress) -> CGEvent? {
        guard let synthetic = CGEvent(
            mouseEventSource: nil,
            mouseType: .leftMouseDown,
            mouseCursorPosition: pending.location,
            mouseButton: .left
        ) else {
            return nil
        }
        synthetic.flags = pending.flags
        synthetic.setIntegerValueField(.mouseEventClickState, value: pending.clickState)
        synthetic.setIntegerValueField(.eventSourceUserData, value: Self.syntheticPassthroughTag)
        return synthetic
    }

    private func repostMouseDown(
        _ pending: PendingDockPrimaryPress,
        via proxy: CGEventTapProxy
    ) {
        guard let synthetic = makeSyntheticMouseDown(from: pending) else { return }
        synthetic.tapPostEvent(proxy)
    }

    private func postMouseDownAsync(_ pending: PendingDockPrimaryPress) {
        guard let synthetic = makeSyntheticMouseDown(from: pending) else { return }
        synthetic.post(tap: .cgSessionEventTap)
    }
}

private let sharedDockTapState = DockTapState()

private func dockEventCallback(
    proxy: CGEventTapProxy,
    type: CGEventType,
    event: CGEvent,
    refcon: UnsafeMutableRawPointer?
) -> Unmanaged<CGEvent>? {
    sharedDockTapState.handleEvent(proxy: proxy, type: type, event: event)
}

private final class DockAccessibilityResolver: Sendable {
    let processIdentifier: pid_t

    // Once published, the AX handles are only compared for identity, never queried.
    private struct Tiles: @unchecked Sendable {
        let elements: [AXUIElement]
        let targets: [DockApplicationTarget?]
    }

    private let cachedTiles = OSAllocatedUnfairLock<Tiles?>(initialState: nil)

    init(processIdentifier: pid_t) {
        self.processIdentifier = processIdentifier
    }

    // Dock app icons expose the AXApplicationDockItem subrole and an AXURL
    // pointing to the application bundle:
    // https://developer.apple.com/documentation/applicationservices/1462077-axuielementcopyelementatposition
    private static let applicationDockItemSubrole = "AXApplicationDockItem"
    private static let messagingTimeoutSeconds: Float = 0.05
    private static let batchedItemAttributes: [String] = [
        kAXRoleAttribute,
        kAXSubroleAttribute,
        kAXURLAttribute,
        kAXPositionAttribute,
        kAXSizeAttribute,
        kAXParentAttribute,
    ]

    func applicationTarget(
        at point: CGPoint,
        screenFrameCG: CGRect?,
        canRefreshTiles: Bool
    ) -> DockHitTestResult {
        // Hit-test the Dock process directly instead of the system-wide AX element.
        // That guarantees clicks near screen edges never send AX IPC to launching
        // or hung third-party apps, and returns in microseconds when not over Dock.
        let dockElement = AXUIElementCreateApplication(processIdentifier)
        AXUIElementSetMessagingTimeout(dockElement, Self.messagingTimeoutSeconds)
        var hitElement: AXUIElement?
        let error = AXUIElementCopyElementAtPosition(
            dockElement,
            Float(point.x),
            Float(point.y),
            &hitElement
        )
        if error == .invalidUIElement || error == .cannotComplete {
            return .staleDockProcess
        }
        guard error == .success, let hitElement else {
            return .none
        }

        var candidate: AXUIElement? = hitElement
        for _ in 0..<6 {
            guard let element = candidate else { break }
            AXUIElementSetMessagingTimeout(element, Self.messagingTimeoutSeconds)
            switch Self.inspectDockElement(element, screenFrameCG: screenFrameCG) {
            case let .found(hit, parent):
                let box = DockAXElementBox(element: element)
                guard let parent,
                      var target = target(for: element, in: parent, canRefresh: canRefreshTiles),
                      target.bundleURL.path == hit.bundleURL.path else {
                    // Keep the element for native context menu tracking.
                    return .target(hit, box)
                }
                target.iconFrame = hit.iconFrame
                return .target(target, box)
            case .insideMenu:
                return .none
            case .continueWalking:
                break
            }

            candidate = Self.copyAttribute(
                element,
                attribute: kAXParentAttribute as CFString,
                as: AXUIElement.self
            )
        }
        return .none
    }

    private func target(
        for element: AXUIElement,
        in parent: AXUIElement,
        canRefresh: Bool
    ) -> DockApplicationTarget? {
        AXUIElementSetMessagingTimeout(parent, Self.messagingTimeoutSeconds)
        guard
            let items = Self.copyAttribute(
                parent, attribute: kAXChildrenAttribute as CFString, as: [AXUIElement].self
            ),
            let index = items.firstIndex(of: element)
        else { return nil }

        if let tiles = cachedTiles.withLock({ $0 }), tiles.elements == items {
            return tiles.targets[index]
        }

        // Only the background hover probe may enumerate siblings. A cold or changed
        // Dock must not block the event tap with one AX round trip per item.
        guard canRefresh else { return nil }
        var icons: [URL?] = []
        let attributes = [kAXSubroleAttribute, kAXURLAttribute] as CFArray
        for item in items {
            AXUIElementSetMessagingTimeout(item, Self.messagingTimeoutSeconds)
            var raw: CFArray?
            guard
                AXUIElementCopyMultipleAttributeValues(
                    item, attributes, AXCopyMultipleAttributeOptions(rawValue: 0), &raw
                ) == .success,
                let values = raw as? [AnyObject], values.count == 2
            else { return nil }
            let isApp = values[0] as? String == Self.applicationDockItemSubrole
            icons.append(isApp ? (values[1] as? URL)?.standardizedFileURL : nil)
        }
        let targets = DockApplications.current().targets(for: icons)
        let tiles = Tiles(elements: items, targets: targets)
        cachedTiles.withLock { $0 = tiles }
        return targets[index]
    }

    static func dockMenuPresence(
        dockProcessIdentifier: pid_t,
        ownerElement: AXUIElement?
    ) -> DockMenuPresence {
        // Fast path: Dock context menus sit directly under the right-clicked
        // AXDockItem (level 3: Dock -> AXList -> AXDockItem -> AXMenu).
        // If the cached owner element became stale/invalid, fall through to the
        // full Dock-tree check instead of locking menu state as .unknown forever.
        if let ownerElement {
            if elementHasMenuChild(ownerElement) == .open {
                return .open
            }
        }

        let dockElement = AXUIElementCreateApplication(dockProcessIdentifier)
        AXUIElementSetMessagingTimeout(dockElement, messagingTimeoutSeconds)
        var rawLists: CFTypeRef?
        let listError = AXUIElementCopyAttributeValue(
            dockElement,
            kAXChildrenAttribute as CFString,
            &rawLists
        )
        guard listError == .success else {
            return .unknown
        }
        let lists = (rawLists as? [AXUIElement]) ?? []

        var sawIPCError = false
        for list in lists {
            AXUIElementSetMessagingTimeout(list, messagingTimeoutSeconds)
            if copyAttribute(list, attribute: kAXRoleAttribute as CFString, as: String.self)
                == (kAXMenuRole as String)
            {
                return .open
            }
            var rawItems: CFTypeRef?
            let itemsError = AXUIElementCopyAttributeValue(
                list,
                kAXChildrenAttribute as CFString,
                &rawItems
            )
            guard itemsError == .success else {
                sawIPCError = true
                continue
            }
            for item in (rawItems as? [AXUIElement]) ?? [] {
                switch elementHasMenuChild(item) {
                case .open:
                    return .open
                case .unknown:
                    sawIPCError = true
                case .closed:
                    break
                }
            }
        }
        return sawIPCError ? .unknown : .closed
    }

    private static func elementHasMenuChild(_ element: AXUIElement) -> DockMenuPresence {
        AXUIElementSetMessagingTimeout(element, messagingTimeoutSeconds)
        if copyAttribute(element, attribute: kAXRoleAttribute as CFString, as: String.self)
            == (kAXMenuRole as String)
        {
            return .open
        }
        var rawChildren: CFTypeRef?
        let error = AXUIElementCopyAttributeValue(
            element,
            kAXChildrenAttribute as CFString,
            &rawChildren
        )
        if error == .attributeUnsupported || error == .noValue {
            return .closed
        }
        guard error == .success else {
            return .unknown
        }
        for child in (rawChildren as? [AXUIElement]) ?? [] {
            AXUIElementSetMessagingTimeout(child, messagingTimeoutSeconds)
            if copyAttribute(child, attribute: kAXRoleAttribute as CFString, as: String.self)
                == (kAXMenuRole as String)
            {
                return .open
            }
        }
        return .closed
    }

    private enum ElementInspection {
        case found(DockApplicationTarget, AXUIElement?)
        case insideMenu
        case continueWalking
    }

    private static func inspectDockElement(
        _ element: AXUIElement,
        screenFrameCG: CGRect?
    ) -> ElementInspection {
        var rawValues: CFArray?
        guard
            AXUIElementCopyMultipleAttributeValues(
                element,
                batchedItemAttributes as CFArray,
                AXCopyMultipleAttributeOptions(rawValue: 0),
                &rawValues
            ) == .success,
            let values = rawValues as? [AnyObject],
            values.count == batchedItemAttributes.count
        else {
            return .continueWalking
        }

        if let role = values[0] as? String,
           role == (kAXMenuRole as String)
               || role == (kAXMenuItemRole as String)
               || role == (kAXMenuBarRole as String)
        {
            // Native Dock context menu items sit under the Dock item in the AX tree.
            // Stop walking so clicking a menu item never resolves to the app icon behind it.
            return .insideMenu
        }

        guard
            (values[1] as? String) == applicationDockItemSubrole,
            let bundleURL = values[2] as? URL
        else {
            return .continueWalking
        }

        var iconFrame: CGRect?
        if
            CFGetTypeID(values[3]) == AXValueGetTypeID(),
            CFGetTypeID(values[4]) == AXValueGetTypeID()
        {
            var origin = CGPoint.zero
            var size = CGSize.zero
            if
                AXValueGetValue(values[3] as! AXValue, .cgPoint, &origin),
                AXValueGetValue(values[4] as! AXValue, .cgSize, &size),
                size.width > 0,
                size.height > 0
            {
                iconFrame = CGRect(origin: origin, size: size)
            }
        }

        // Ignore icons whose frame sits completely offscreen (e.g., auto-hidden
        // or full-screen hidden Dock).
        if let screenFrameCG, let iconFrame, !screenFrameCG.intersects(iconFrame) {
            return .insideMenu
        }

        let parent = CFGetTypeID(values[5]) == AXUIElementGetTypeID() ? (values[5] as! AXUIElement) : nil
        return .found(DockApplicationTarget(bundleURL: bundleURL.standardizedFileURL, iconFrame: iconFrame), parent)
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
    private var keyDownMonitor: Any?
    private var screenChangeObserver: NSObjectProtocol?
    private var runningApplicationsObservation: NSKeyValueObservation?
    private var hoverResolutionTask: Task<Void, Never>?
    private var hoverThrottleTask: Task<Void, Never>?
    private var menuProbeTask: Task<Void, Never>?
    private var lastMenuProbeTime: ContinuousClock.Instant?
    private var hoverProbeInFlight = false
    private var activeHoverProbeID: UInt64 = 0
    private var pendingHoverCGPoint: CGPoint?
    private var lastHoverProbeTime: ContinuousClock.Instant?
    private var hoverGeneration: UInt64 = 0
    private var lastEmittedHoverTarget: DockApplicationTarget?
    private var isPreviewVisible = false
    private var cachedAppKitScreenGeometries: [DockScreenGeometry] = []
    private var cachedCGScreenGeometries: [DockScreenGeometry] = []
    private var cachedPrimaryScreenHeight: CGFloat?
    private var cachedConfiguredDockEdge: DockEdge?

    public init() {}

    public func setPreviewVisible(_ visible: Bool) {
        isPreviewVisible = visible
        if !visible {
            sharedDockTapState.updatePreviewPanelFrameCG(nil)
        }
    }

    public func setPreviewPanelFrame(_ appKitFrame: CGRect?) {
        guard let appKitFrame, let primaryHeight = cachedPrimaryScreenHeight else {
            sharedDockTapState.updatePreviewPanelFrameCG(nil)
            return
        }
        sharedDockTapState.updatePreviewPanelFrameCG(
            Self.toCoreGraphicsRect(appKitFrame, primaryScreenHeight: primaryHeight)
        )
    }

    public func start() throws {
        guard !sharedDockTapState.isRunning else { return }

        refreshDockProcessIdentifier()
        refreshScreenConfiguration()
        sharedDockTapState.setStaleDockHandler { [weak self] in
            Task { @MainActor [weak self] in
                self?.refreshDockProcessIdentifier()
            }
        }
        sharedDockTapState.setMenuInteractionHandler { [weak self] generation in
            Task { @MainActor [weak self] in
                self?.scheduleAsyncMenuProbe(
                    expectedGeneration: generation,
                    delayNanoseconds: 120_000_000,
                    bypassOpenGracePeriod: true
                )
            }
        }
        screenChangeObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshScreenConfiguration()
            }
        }
        // NSWorkspace does not post didLaunch/didTerminate notifications for
        // LSUIElement processes like Dock; observe runningApplications via KVO
        // so Dock restarts refresh the cached PID automatically.
        runningApplicationsObservation = NSWorkspace.shared.observe(
            \.runningApplications,
            options: [.new]
        ) { [weak self] _, _ in
            Task { @MainActor [weak self] in
                self?.refreshDockProcessIdentifier()
            }
        }

        // Only tap mouse events here; keyboard events must not pass through the
        // Dock click tap. Escape/Return dismissal for native Dock menus uses a passive monitor.
        let eventMask =
            (1 << CGEventType.leftMouseDown.rawValue)
            | (1 << CGEventType.leftMouseDragged.rawValue)
            | (1 << CGEventType.leftMouseUp.rawValue)
            | (1 << CGEventType.rightMouseDown.rawValue)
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
            removeObservers()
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

        keyDownMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: .keyDown
        ) { event in
            sharedDockTapState.clearContextMenuIfKeyMatches(Int64(event.keyCode))
        }
    }

    public func stop() {
        cancelHoverProbing()
        if let mouseMovedMonitor {
            NSEvent.removeMonitor(mouseMovedMonitor)
        }
        mouseMovedMonitor = nil
        if let keyDownMonitor {
            NSEvent.removeMonitor(keyDownMonitor)
        }
        keyDownMonitor = nil
        removeObservers()
        sharedDockTapState.setStaleDockHandler(nil)
        sharedDockTapState.setMenuInteractionHandler(nil)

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

    private func cancelHoverProbing() {
        hoverGeneration &+= 1
        hoverResolutionTask?.cancel()
        hoverResolutionTask = nil
        hoverThrottleTask?.cancel()
        hoverThrottleTask = nil
        menuProbeTask?.cancel()
        menuProbeTask = nil
        hoverProbeInFlight = false
        pendingHoverCGPoint = nil
    }

    private func removeObservers() {
        if let screenChangeObserver {
            NotificationCenter.default.removeObserver(screenChangeObserver)
        }
        screenChangeObserver = nil
        runningApplicationsObservation?.invalidate()
        runningApplicationsObservation = nil
    }

    private func pointerDidMove() {
        let menuSnapshot = sharedDockTapState.contextMenuSnapshot()
        if menuSnapshot.active {
            // Reconcile if the native Dock context menu closed via an interaction
            // that didn't emit leftMouseDown or Escape (e.g., press-drag-release).
            let throttlePassed = lastMenuProbeTime.map {
                ContinuousClock.now - $0 >= .milliseconds(80)
            } ?? true
            if menuProbeTask == nil, throttlePassed {
                lastMenuProbeTime = ContinuousClock.now
                scheduleAsyncMenuProbe(
                    expectedGeneration: menuSnapshot.generation,
                    delayNanoseconds: 0,
                    bypassOpenGracePeriod: false
                )
            }
            emitHoverIfChanged(nil)
            return
        }

        if cachedAppKitScreenGeometries.isEmpty {
            refreshScreenConfiguration()
        }
        let pointerLocation = NSEvent.mouseLocation
        guard DockEdgeFilter.isNearDock(
            point: pointerLocation,
            screenGeometries: cachedAppKitScreenGeometries,
            origin: .bottomLeft,
            fallbackEdge: cachedConfiguredDockEdge
        ) else {
            cancelHoverProbing()
            emitHoverIfChanged(nil)
            return
        }

        if sharedDockTapState.cachedDock == nil {
            refreshDockProcessIdentifier()
        }
        guard sharedDockTapState.cachedDock != nil else {
            cancelHoverProbing()
            emitHoverIfChanged(nil)
            return
        }

        let cgPoint: CGPoint
        if let primaryHeight = cachedPrimaryScreenHeight {
            cgPoint = CGPoint(x: pointerLocation.x, y: primaryHeight - pointerLocation.y)
        } else if let eventLocation = CGEvent(source: nil)?.location {
            cgPoint = eventLocation
        } else {
            return
        }

        // Use a leading-edge 60Hz throttle instead of a trailing-edge debounce so
        // gliding across Dock icons resolves continuously without waiting for the
        // pointer to come to a dead stop.
        pendingHoverCGPoint = cgPoint
        scheduleNextHoverProbeIfNeeded()
    }

    private func scheduleAsyncMenuProbe(
        expectedGeneration: UInt64,
        delayNanoseconds: UInt64,
        bypassOpenGracePeriod: Bool
    ) {
        guard let dockPID = sharedDockTapState.cachedDock?.processIdentifier else { return }
        if bypassOpenGracePeriod {
            menuProbeTask?.cancel()
            menuProbeTask = nil
        } else if menuProbeTask != nil {
            return
        }

        menuProbeTask = Task { @MainActor [weak self] in
            if delayNanoseconds > 0 {
                try? await Task.sleep(nanoseconds: delayNanoseconds)
            }
            guard !Task.isCancelled, let self else { return }
            let snapshot = sharedDockTapState.contextMenuSnapshot()
            guard snapshot.active, snapshot.generation == expectedGeneration else {
                self.menuProbeTask = nil
                return
            }

            let owner = snapshot.owner
            let presence = await Task.detached(priority: .utility) {
                DockAccessibilityResolver.dockMenuPresence(
                    dockProcessIdentifier: dockPID,
                    ownerElement: owner?.element
                )
            }.value

            guard !Task.isCancelled else { return }
            self.menuProbeTask = nil
            let latest = sharedDockTapState.contextMenuSnapshot()
            guard latest.active, latest.generation == expectedGeneration else { return }

            switch presence {
            case .open:
                sharedDockTapState.markContextMenuSeenOpen(generation: expectedGeneration)
            case .unknown:
                break
            case .closed:
                // Right-click marks contextMenuActive before the Dock finishes
                // showing its menu. On pointer movement, ignore .closed until the
                // menu has been observed open once or a 900ms grace period elapses.
                let graceElapsed = latest.openedAt.map {
                    ContinuousClock.now - $0 >= .milliseconds(900)
                } ?? true
                if bypassOpenGracePeriod || latest.seenOpen || graceElapsed {
                    if sharedDockTapState.clearContextMenuIfMatching(generation: expectedGeneration) {
                        self.pointerDidMove()
                    }
                }
            }
        }
    }

    private func scheduleNextHoverProbeIfNeeded() {
        guard !hoverProbeInFlight, pendingHoverCGPoint != nil else { return }

        let throttleInterval = Duration.seconds(DockPreviewTiming.hoverDetectionDebounce)
        if
            let lastTime = lastHoverProbeTime,
            ContinuousClock.now - lastTime < throttleInterval
        {
            guard hoverThrottleTask == nil else { return }
            let remaining = throttleInterval - (ContinuousClock.now - lastTime)
            let expectedGeneration = hoverGeneration
            hoverThrottleTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: remaining)
                guard
                    !Task.isCancelled,
                    let self,
                    self.hoverGeneration == expectedGeneration
                else {
                    return
                }
                self.hoverThrottleTask = nil
                self.scheduleNextHoverProbeIfNeeded()
            }
            return
        }

        guard
            let cgPoint = pendingHoverCGPoint,
            let dock = sharedDockTapState.cachedDock
        else {
            return
        }
        pendingHoverCGPoint = nil
        hoverThrottleTask?.cancel()
        hoverThrottleTask = nil
        hoverProbeInFlight = true
        activeHoverProbeID &+= 1
        let probeID = activeHoverProbeID
        lastHoverProbeTime = ContinuousClock.now
        let expectedGeneration = hoverGeneration
        let primaryHeight = cachedPrimaryScreenHeight
        let cgGeometries = cachedCGScreenGeometries
        let fallbackEdge = cachedConfiguredDockEdge
        let hitPoint = DockEdgeFilter.inwardClampedPoint(
            cgPoint,
            screenGeometries: cgGeometries,
            origin: .topLeft,
            fallbackEdge: fallbackEdge
        )
        let screenFrameCG = cgGeometries.first(where: { $0.frame.contains(cgPoint) })?.frame

        hoverResolutionTask = Task { @MainActor [weak self] in
            let hitResult = await Task.detached(priority: .userInitiated) {
                dock.applicationTarget(
                    at: hitPoint,
                    screenFrameCG: screenFrameCG,
                    canRefreshTiles: true
                )
            }.value

            guard let self else { return }
            // Only the probe that still owns the in-flight slot may release it,
            // preventing cancelled probes from clobbering newer hover probes.
            guard
                !Task.isCancelled,
                self.hoverGeneration == expectedGeneration,
                self.activeHoverProbeID == probeID
            else {
                return
            }

            self.hoverProbeInFlight = false
            self.hoverResolutionTask = nil

            switch hitResult {
            case .staleDockProcess:
                self.refreshDockProcessIdentifier()
                self.emitHoverIfChanged(nil)
            case .none:
                self.emitHoverIfChanged(nil)
            case .target(var target, _):
                if target.processIdentifier != nil, sharedDockTapState.cachedDock === dock {
                    if let cgFrame = target.iconFrame, let primaryHeight {
                        target.iconFrame = Self.toAppKitRect(cgFrame, primaryScreenHeight: primaryHeight)
                    }
                    self.emitHoverIfChanged(target)
                } else {
                    self.emitHoverIfChanged(nil)
                }
            }

            if self.pendingHoverCGPoint != nil {
                self.scheduleNextHoverProbeIfNeeded()
            }
        }
    }

    public func suppressHoverForContextMenu() {
        cancelHoverProbing()
        sharedDockTapState.ensureContextMenuActive()
        emitHoverIfChanged(nil)
    }

    public func resetHoverState() {
        cancelHoverProbing()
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

    private func refreshDockProcessIdentifier() {
        let dockPID = NSRunningApplication
            .runningApplications(withBundleIdentifier: "com.apple.dock")
            .first { !$0.isTerminated }?
            .processIdentifier
        sharedDockTapState.updateDockProcessIdentifier(dockPID)
    }

    private func refreshScreenConfiguration() {
        let screens = NSScreen.screens
        let appKitGeometries = screens.map {
            DockScreenGeometry(frame: $0.frame, visibleFrame: $0.visibleFrame)
        }
        cachedAppKitScreenGeometries = appKitGeometries

        let configuredEdge = Self.configuredDockEdge()
        cachedConfiguredDockEdge = configuredEdge

        let primaryHeight = (screens.first(where: { $0.frame.origin == .zero }) ?? screens.first)?
            .frame.maxY
        cachedPrimaryScreenHeight = primaryHeight
        let cgGeometries: [DockScreenGeometry]
        if let primaryHeight {
            cgGeometries = appKitGeometries.map { geometry in
                DockScreenGeometry(
                    frame: Self.toCoreGraphicsRect(
                        geometry.frame,
                        primaryScreenHeight: primaryHeight
                    ),
                    visibleFrame: Self.toCoreGraphicsRect(
                        geometry.visibleFrame,
                        primaryScreenHeight: primaryHeight
                    )
                )
            }
        } else {
            cgGeometries = []
        }
        cachedCGScreenGeometries = cgGeometries

        sharedDockTapState.updateDisplayConfiguration(
            cgGeometries: cgGeometries,
            primaryScreenHeight: primaryHeight,
            configuredDockEdge: configuredEdge
        )
    }

    private static func configuredDockEdge() -> DockEdge? {
        guard
            let orientation = UserDefaults(suiteName: "com.apple.dock")?
                .string(forKey: "orientation")?
                .lowercased()
        else {
            return nil
        }
        return DockEdge(rawValue: orientation)
    }

    private static func toCoreGraphicsRect(
        _ rect: CGRect,
        primaryScreenHeight: CGFloat
    ) -> CGRect {
        CGRect(
            x: rect.origin.x,
            y: primaryScreenHeight - rect.maxY,
            width: rect.width,
            height: rect.height
        )
    }

    private static func toAppKitRect(
        _ rect: CGRect,
        primaryScreenHeight: CGFloat
    ) -> CGRect {
        CGRect(
            x: rect.origin.x,
            y: primaryScreenHeight - rect.maxY,
            width: rect.width,
            height: rect.height
        )
    }
}
