import CoreGraphics
import Foundation

public enum CommandTabGesture: Sendable {
    case cycleBackward
    case cycleForward
    case cancel
    case commit
    case quitSelected
}

private final class CommandTabTapState: @unchecked Sendable {
    private let lock = NSLock()
    private var handler: (@Sendable (CommandTabGesture) -> Void)?
    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var runLoop: CFRunLoop?
    private var gestureIsActive = false
    private var menuSessionActive = false
    private var suppressedKeyCodes: Set<Int64> = []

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
        menuSessionActive = active
        if !active && !gestureIsActive {
            suppressedKeyCodes.removeAll()
        }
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
        gestureIsActive = false
        menuSessionActive = false
        suppressedKeyCodes.removeAll()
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

        let keyCode = event.getIntegerValueField(.keyboardEventKeycode)

        lock.lock()
        if type == .keyUp, suppressedKeyCodes.remove(keyCode) != nil {
            lock.unlock()
            return nil
        }

        if type == .flagsChanged {
            var gestureToDeliver: CommandTabGesture?
            if gestureIsActive, !event.flags.contains(.maskCommand) {
                gestureIsActive = false
                gestureToDeliver = .commit
            }
            let callback = handler
            lock.unlock()
            if let gestureToDeliver {
                callback?(gestureToDeliver)
            }
            return Unmanaged.passUnretained(event)
        }

        guard type == .keyDown else {
            lock.unlock()
            return Unmanaged.passUnretained(event)
        }

        if keyCode == 48, event.flags.contains(.maskCommand) {
            gestureIsActive = true
            menuSessionActive = false
            suppressedKeyCodes.insert(keyCode)
            let gesture: CommandTabGesture = event.flags.contains(.maskShift)
                ? .cycleBackward
                : .cycleForward
            let callback = handler
            lock.unlock()
            callback?(gesture)
            return nil
        }

        if gestureIsActive {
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
                lock.unlock()
                return Unmanaged.passUnretained(event)
            }
            suppressedKeyCodes.insert(keyCode)
            let callback = handler
            lock.unlock()
            callback?(gesture)
            return nil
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
                gesture = event.flags.contains(.maskShift)
                    ? .cycleBackward
                    : .cycleForward
            case 123:
                gesture = .cycleBackward
            case 124:
                gesture = .cycleForward
            case 12 where event.flags.contains(.maskCommand):
                gesture = .quitSelected
            default:
                gesture = nil
            }

            guard let gesture else {
                lock.unlock()
                return Unmanaged.passUnretained(event)
            }
            suppressedKeyCodes.insert(keyCode)
            let callback = handler
            lock.unlock()
            callback?(gesture)
            return nil
        }

        lock.unlock()
        return Unmanaged.passUnretained(event)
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
