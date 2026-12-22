import AppKit
import ApplicationServices
import Foundation

private struct AXObserverAttachment: @unchecked Sendable {
    let observer: AXObserver
    let element: AXUIElement
    let processIdentifier: pid_t
}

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
    private nonisolated static let axMessagingTimeoutSeconds: Float = 0.1
    private static let retryDelaysNanoseconds: [UInt64] = [
        200_000_000,
        500_000_000,
        1_000_000_000,
    ]

    public var onActiveWindowChanged: (@MainActor () -> Void)?

    private var activationObserver: NSObjectProtocol?
    private var axObserver: AXObserver?
    private var observedElement: AXUIElement?
    private var observedProcessIdentifier: pid_t?
    private var attachTask: Task<Void, Never>?
    private var attachGeneration: UInt64 = 0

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
        attachGeneration &+= 1
        attachTask?.cancel()
        attachTask = nil
        detachAccessibilityObserver()
    }

    fileprivate func handleAccessibilityNotification() {
        onActiveWindowChanged?()
    }

    private func attach(to processIdentifier: pid_t?, force: Bool = false) {
        let currentPID = ProcessInfo.processInfo.processIdentifier
        guard let processIdentifier, processIdentifier != currentPID else {
            attachGeneration &+= 1
            attachTask?.cancel()
            attachTask = nil
            detachAccessibilityObserver()
            return
        }
        if !force, observedProcessIdentifier == processIdentifier, axObserver != nil {
            return
        }

        attachGeneration &+= 1
        let expectedGeneration = attachGeneration
        attachTask?.cancel()
        detachAccessibilityObserver()

        // AXObserverAddNotification sends synchronous IPC to the target process.
        // Newly launched apps often activate before responding to Accessibility, so
        // register off MainActor with a short timeout and retry with backoff while
        // the app remains frontmost.
        let ownerAddress = UInt(bitPattern: Unmanaged.passUnretained(self).toOpaque())
        attachTask = Task { @MainActor [weak self] in
            let delays: [UInt64] = [0] + Self.retryDelaysNanoseconds
            for delay in delays {
                if delay > 0 {
                    try? await Task.sleep(nanoseconds: delay)
                }
                guard
                    let self,
                    !Task.isCancelled,
                    self.activationObserver != nil,
                    self.attachGeneration == expectedGeneration,
                    NSWorkspace.shared.frontmostApplication?.processIdentifier == processIdentifier
                else {
                    return
                }

                let attachment = await Task.detached(priority: .utility) {
                    Self.createObserverAttachment(
                        processIdentifier: processIdentifier,
                        ownerAddress: ownerAddress
                    )
                }.value

                guard
                    !Task.isCancelled,
                    self.activationObserver != nil,
                    self.attachGeneration == expectedGeneration
                else {
                    if let attachment {
                        Self.removeNotificationsOffMain(attachment)
                    }
                    return
                }

                if let attachment {
                    CFRunLoopAddSource(
                        CFRunLoopGetMain(),
                        AXObserverGetRunLoopSource(attachment.observer),
                        .commonModes
                    )
                    self.axObserver = attachment.observer
                    self.observedElement = attachment.element
                    self.observedProcessIdentifier = attachment.processIdentifier
                    self.attachTask = nil
                    self.onActiveWindowChanged?()
                    return
                }
            }
            self?.attachTask = nil
        }
    }

    private nonisolated static func createObserverAttachment(
        processIdentifier: pid_t,
        ownerAddress: UInt
    ) -> AXObserverAttachment? {
        guard AXIsProcessTrusted() else { return nil }

        var observer: AXObserver?
        guard
            AXObserverCreate(processIdentifier, activeWindowAXCallback, &observer) == .success,
            let observer
        else {
            return nil
        }

        let applicationElement = AXUIElementCreateApplication(processIdentifier)
        AXUIElementSetMessagingTimeout(applicationElement, axMessagingTimeoutSeconds)
        let refcon = UnsafeMutableRawPointer(bitPattern: ownerAddress)
        let focusedResult = AXObserverAddNotification(
            observer,
            applicationElement,
            kAXFocusedWindowChangedNotification as CFString,
            refcon
        )
        let mainResult = AXObserverAddNotification(
            observer,
            applicationElement,
            kAXMainWindowChangedNotification as CFString,
            refcon
        )
        guard focusedResult == .success || mainResult == .success else {
            return nil
        }

        return AXObserverAttachment(
            observer: observer,
            element: applicationElement,
            processIdentifier: processIdentifier
        )
    }

    private nonisolated static func removeNotificationsOffMain(_ attachment: AXObserverAttachment) {
        Task.detached(priority: .utility) {
            AXUIElementSetMessagingTimeout(attachment.element, axMessagingTimeoutSeconds)
            AXObserverRemoveNotification(
                attachment.observer,
                attachment.element,
                kAXFocusedWindowChangedNotification as CFString
            )
            AXObserverRemoveNotification(
                attachment.observer,
                attachment.element,
                kAXMainWindowChangedNotification as CFString
            )
        }
    }

    private func detachAccessibilityObserver() {
        let observerToRemove = axObserver
        let elementToRemove = observedElement
        let pidToRemove = observedProcessIdentifier

        axObserver = nil
        observedElement = nil
        observedProcessIdentifier = nil

        if let observerToRemove {
            CFRunLoopRemoveSource(
                CFRunLoopGetMain(),
                AXObserverGetRunLoopSource(observerToRemove),
                .commonModes
            )
            if let elementToRemove, let pidToRemove {
                Self.removeNotificationsOffMain(
                    AXObserverAttachment(
                        observer: observerToRemove,
                        element: elementToRemove,
                        processIdentifier: pidToRemove
                    )
                )
            }
        }
    }
}
