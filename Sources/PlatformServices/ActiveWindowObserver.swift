import AppKit
import ApplicationServices
import Foundation

private func activeWindowAXCallback(
    _ observer: AXObserver,
    _ element: AXUIElement,
    _ notification: CFString,
    _ refcon: UnsafeMutableRawPointer?
) {
    guard let refcon else { return }
    let owner = Unmanaged<ActiveWindowObserver>.fromOpaque(refcon).takeUnretainedValue()
    MainActor.assumeIsolated {
        owner.handleAccessibilityNotification()
    }
}

@MainActor
public final class ActiveWindowObserver {
    public var onActiveWindowChanged: (@MainActor () -> Void)?

    private var activationObserver: NSObjectProtocol?
    private var axObserver: AXObserver?
    private var observedElement: AXUIElement?
    private var observedProcessIdentifier: pid_t?

    public init() {}

    public func start() {
        guard activationObserver == nil else { return }

        activationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let pid = (notification.userInfo?[NSWorkspace.applicationUserInfoKey]
                as? NSRunningApplication)?.processIdentifier
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.attach(to: pid ?? NSWorkspace.shared.frontmostApplication?.processIdentifier)
                self.onActiveWindowChanged?()
            }
        }

        attach(to: NSWorkspace.shared.frontmostApplication?.processIdentifier)
        onActiveWindowChanged?()
    }

    public func refreshAttachment() {
        guard activationObserver != nil else { return }
        attach(to: NSWorkspace.shared.frontmostApplication?.processIdentifier, force: true)
    }

    public func stop() {
        if let activationObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(activationObserver)
        }
        activationObserver = nil
        detachAccessibilityObserver()
    }

    fileprivate func handleAccessibilityNotification() {
        onActiveWindowChanged?()
    }

    private func attach(to processIdentifier: pid_t?, force: Bool = false) {
        let currentPID = ProcessInfo.processInfo.processIdentifier
        guard let processIdentifier, processIdentifier != currentPID else {
            detachAccessibilityObserver()
            return
        }
        if !force, observedProcessIdentifier == processIdentifier, axObserver != nil {
            return
        }

        detachAccessibilityObserver()
        guard AXIsProcessTrusted() else { return }

        var observer: AXObserver?
        guard
            AXObserverCreate(processIdentifier, activeWindowAXCallback, &observer) == .success,
            let observer
        else {
            return
        }

        let applicationElement = AXUIElementCreateApplication(processIdentifier)
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        _ = AXObserverAddNotification(
            observer,
            applicationElement,
            kAXFocusedWindowChangedNotification as CFString,
            refcon
        )
        _ = AXObserverAddNotification(
            observer,
            applicationElement,
            kAXMainWindowChangedNotification as CFString,
            refcon
        )

        CFRunLoopAddSource(
            CFRunLoopGetMain(),
            AXObserverGetRunLoopSource(observer),
            .commonModes
        )
        axObserver = observer
        observedElement = applicationElement
        observedProcessIdentifier = processIdentifier
    }

    private func detachAccessibilityObserver() {
        if let axObserver {
            if let observedElement {
                AXObserverRemoveNotification(
                    axObserver,
                    observedElement,
                    kAXFocusedWindowChangedNotification as CFString
                )
                AXObserverRemoveNotification(
                    axObserver,
                    observedElement,
                    kAXMainWindowChangedNotification as CFString
                )
            }
            CFRunLoopRemoveSource(
                CFRunLoopGetMain(),
                AXObserverGetRunLoopSource(axObserver),
                .commonModes
            )
        }
        axObserver = nil
        observedElement = nil
        observedProcessIdentifier = nil
    }
}
