import CoreGraphics
import Foundation

public enum CommandTabGesture: Equatable, Sendable {
    case cycleBackward
    case cycleForward
    case cancel
    case commit
    case quitSelected
}

public struct CommandTabKeyDecision: Equatable, Sendable {
    public let gesture: CommandTabGesture?
    public let suppressEvent: Bool

    public init(gesture: CommandTabGesture?, suppressEvent: Bool) {
        self.gesture = gesture
        self.suppressEvent = suppressEvent
    }
}

public struct CommandTabGestureStateMachine: Sendable {
    public private(set) var gestureIsActive = false
    public private(set) var menuSessionActive = false
    private var suppressedKeyCodes: Set<Int64> = []

    public init() {}

    public mutating func setMenuSessionActive(_ active: Bool) {
        menuSessionActive = active
        if !active && !gestureIsActive {
            suppressedKeyCodes.removeAll()
        }
    }

    public mutating func reset() {
        gestureIsActive = false
        menuSessionActive = false
        suppressedKeyCodes.removeAll()
    }

    public mutating func handleTapDisabled(commandStillPressed: Bool) -> CommandTabGesture? {
        suppressedKeyCodes.removeAll()
        if gestureIsActive && !commandStillPressed {
            gestureIsActive = false
            return .cancel
        }
        return nil
    }

    public mutating func handleKeyUp(keyCode: Int64) -> Bool {
        suppressedKeyCodes.remove(keyCode) != nil
    }

    public mutating func handleFlagsChanged(commandPressed: Bool) -> CommandTabGesture? {
        if gestureIsActive && !commandPressed {
            gestureIsActive = false
            return .commit
        }
        return nil
    }

    public mutating func handleKeyDown(
        keyCode: Int64,
        commandPressed: Bool,
        shiftPressed: Bool
    ) -> CommandTabKeyDecision {
        if keyCode == 48 && commandPressed {
            gestureIsActive = true
            menuSessionActive = false
            suppressedKeyCodes.insert(keyCode)
            return CommandTabKeyDecision(
                gesture: shiftPressed ? .cycleBackward : .cycleForward,
                suppressEvent: true
            )
        }

        if gestureIsActive {
            // Reconcile lost Command-up events (e.g. if the tap was temporarily disabled):
            // never treat unmodified keys like plain Q as Command-Tab actions.
            if !commandPressed {
                gestureIsActive = false
                suppressedKeyCodes.removeAll()
                return CommandTabKeyDecision(gesture: .cancel, suppressEvent: false)
            }

            let gesture: CommandTabGesture?
            switch keyCode {
            case 53:
                gestureIsActive = false
                gesture = .cancel
            case 12:
                gesture = .quitSelected
            case 36, 76:
                gestureIsActive = false
                gesture = .commit
            case 123:
                gesture = .cycleBackward
            case 124:
                gesture = .cycleForward
            default:
                gesture = nil
            }

            guard let gesture else {
                return CommandTabKeyDecision(gesture: nil, suppressEvent: false)
            }
            suppressedKeyCodes.insert(keyCode)
            return CommandTabKeyDecision(gesture: gesture, suppressEvent: true)
        }

        if menuSessionActive {
            let gesture: CommandTabGesture?
            switch keyCode {
            case 53:
                menuSessionActive = false
                gesture = .cancel
            case 36, 76:
                menuSessionActive = false
                gesture = .commit
            case 48:
                gesture = shiftPressed ? .cycleBackward : .cycleForward
            case 123:
                gesture = .cycleBackward
            case 124:
                gesture = .cycleForward
            case 12 where commandPressed:
                gesture = .quitSelected
            default:
                gesture = nil
            }

            guard let gesture else {
                return CommandTabKeyDecision(gesture: nil, suppressEvent: false)
            }
            suppressedKeyCodes.insert(keyCode)
            return CommandTabKeyDecision(gesture: gesture, suppressEvent: true)
        }

        return CommandTabKeyDecision(gesture: nil, suppressEvent: false)
    }
}

private final class CommandTabTapState: @unchecked Sendable {
    private let lock = NSLock()
    private var handler: (@Sendable (CommandTabGesture) -> Void)?
    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var runLoop: CFRunLoop?
    private var stateMachine = CommandTabGestureStateMachine()

    var isRunning: Bool {
        lock.lock()
        defer { lock.unlock() }
        return eventTap != nil
    }

    func setHandler(_ handler: (@Sendable (CommandTabGesture) -> Void)?) {
        lock.lock()
        self.handler = handler
        lock.unlock()
    }

    func setMenuSessionActive(_ active: Bool) {
        lock.lock()
        stateMachine.setMenuSessionActive(active)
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
        stateMachine.reset()
        lock.unlock()
        return (tap, currentRunLoop)
    }

    func handleEvent(
        type: CGEventType,
        event: CGEvent
    ) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            let commandStillPressed = CGEventSource.flagsState(.combinedSessionState)
                .contains(.maskCommand)
            lock.lock()
            let tap = eventTap
            let gesture = stateMachine.handleTapDisabled(
                commandStillPressed: commandStillPressed
            )
            let callback = handler
            lock.unlock()
            if let tap {
                CGEvent.tapEnable(tap: tap, enable: true)
            }
            if let gesture {
                callback?(gesture)
            }
            return Unmanaged.passUnretained(event)
        }

        let keyCode = event.getIntegerValueField(.keyboardEventKeycode)

        lock.lock()
        if type == .keyUp {
            let shouldSuppress = stateMachine.handleKeyUp(keyCode: keyCode)
            lock.unlock()
            return shouldSuppress ? nil : Unmanaged.passUnretained(event)
        }

        if type == .flagsChanged {
            let gesture = stateMachine.handleFlagsChanged(
                commandPressed: event.flags.contains(.maskCommand)
            )
            let callback = handler
            lock.unlock()
            if let gesture {
                callback?(gesture)
            }
            return Unmanaged.passUnretained(event)
        }

        guard type == .keyDown else {
            lock.unlock()
            return Unmanaged.passUnretained(event)
        }

        let decision = stateMachine.handleKeyDown(
            keyCode: keyCode,
            commandPressed: event.flags.contains(.maskCommand),
            shiftPressed: event.flags.contains(.maskShift)
        )
        let callback = handler
        lock.unlock()

        if let gesture = decision.gesture {
            callback?(gesture)
        }
        return decision.suppressEvent ? nil : Unmanaged.passUnretained(event)
    }
}

private let sharedCommandTabState = CommandTabTapState()

private func commandTabEventCallback(
    proxy: CGEventTapProxy,
    type: CGEventType,
    event: CGEvent,
    refcon: UnsafeMutableRawPointer?
) -> Unmanaged<CGEvent>? {
    sharedCommandTabState.handleEvent(type: type, event: event)
}

@MainActor
public final class CommandTabMonitor {
    public enum MonitorError: LocalizedError {
        case eventTapCreationFailed

        public var errorDescription: String? {
            "Window Switcher could not monitor Command-Tab. Grant Accessibility and Input Monitoring permissions, then restart the app."
        }
    }

    public var handler: (@Sendable (CommandTabGesture) -> Void)? {
        didSet {
            sharedCommandTabState.setHandler(handler)
        }
    }

    private var monitorThread: Thread?

    public init() {}

    public func setMenuSessionActive(_ active: Bool) {
        sharedCommandTabState.setMenuSessionActive(active)
    }

    public func start() throws {
        guard !sharedCommandTabState.isRunning else { return }

        let eventMask =
            (1 << CGEventType.keyDown.rawValue)
            | (1 << CGEventType.keyUp.rawValue)
            | (1 << CGEventType.flagsChanged.rawValue)
            | (1 << CGEventType.tapDisabledByTimeout.rawValue)
            | (1 << CGEventType.tapDisabledByUserInput.rawValue)

        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: CGEventMask(eventMask),
            callback: commandTabEventCallback,
            userInfo: nil
        ) else {
            throw MonitorError.eventTapCreationFailed
        }

        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        sharedCommandTabState.configureStart(tap: tap, source: source)

        // Keeping the keyboard tap on its own run loop prevents any main-thread
        // UI work from delaying interception and letting the native switcher appear.
        let started = DispatchSemaphore(value: 0)
        let thread = Thread {
            let runLoop = CFRunLoopGetCurrent()!
            let (tapReference, sourceReference) = sharedCommandTabState.attachRunLoop(runLoop)
            if let sourceReference {
                CFRunLoopAddSource(runLoop, sourceReference, .commonModes)
            }
            if let tapReference {
                CGEvent.tapEnable(tap: tapReference, enable: true)
            }
            started.signal()
            CFRunLoopRun()
        }
        thread.name = "Window Switcher Command-Tab Monitor"
        monitorThread = thread
        thread.start()
        started.wait()
    }

    public func stop() {
        let (tap, runLoop) = sharedCommandTabState.stopAndClear()
        if let tap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
        }
        if let runLoop {
            CFRunLoopStop(runLoop)
        }
        monitorThread = nil
    }
}
