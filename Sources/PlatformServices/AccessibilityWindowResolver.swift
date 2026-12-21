import ApplicationServices
import CoreGraphics
import Foundation

private typealias AXUIElementIdentifier = UInt64

@_silgen_name("_AXUIElementGetWindow")
private func privateAXWindowIdentifier(
    _ element: AXUIElement,
    _ identifier: UnsafeMutablePointer<CGWindowID>
) -> AXError

@_silgen_name("_AXUIElementCreateWithRemoteToken")
private func privateAXElement(
    _ token: CFData
) -> Unmanaged<AXUIElement>?

enum AccessibilityWindowResolver {
    static func resolve(
        processIdentifier: pid_t,
        windowIdentifier: CGWindowID,
        scanTimeout: Duration = .milliseconds(150)
    ) -> AXUIElement? {
        if let liveWindow = resolveFromApplicationWindows(
            processIdentifier: processIdentifier,
            windowIdentifier: windowIdentifier
        ) {
            return liveWindow
        }

        return resolveByElementIdentifierScan(
            processIdentifier: processIdentifier,
            windowIdentifier: windowIdentifier,
            scanTimeout: scanTimeout
        )
    }

    private static func resolveFromApplicationWindows(
        processIdentifier: pid_t,
        windowIdentifier: CGWindowID
    ) -> AXUIElement? {
        let application = AXUIElementCreateApplication(processIdentifier)
        AXUIElementSetMessagingTimeout(application, 0.15)
        var value: CFTypeRef?
        guard
            AXUIElementCopyAttributeValue(
                application,
                kAXWindowsAttribute as CFString,
                &value
            ) == .success,
            let windows = value as? [AXUIElement]
        else {
            return nil
        }

        return windows.first {
            identifier(of: $0) == windowIdentifier
        }
    }

    private static func resolveByElementIdentifierScan(
        processIdentifier: pid_t,
        windowIdentifier: CGWindowID,
        scanTimeout: Duration
    ) -> AXUIElement? {
        // Other-Space and full-screen windows can be absent from kAXWindowsAttribute.
        // The private remote token is the only direct route from a process and AX element
        // identifier to the hidden window's accessibility object. Reuse a single CFMutableData
        // buffer across iterations to avoid allocating/bridging CFData on every probe.
        guard let token = CFDataCreateMutable(kCFAllocatorDefault, 20) else {
            return nil
        }
        CFDataSetLength(token, 20)
        guard let bytes = CFDataGetMutableBytePtr(token) else {
            return nil
        }
        write(processIdentifier, into: bytes, at: 0)
        write(Int32(0), into: bytes, at: 4)
        write(Int32(0x636f636f), into: bytes, at: 8)

        let deadline = ContinuousClock.now + scanTimeout
        for elementIdentifier in AXUIElementIdentifier(0)..<AXUIElementIdentifier.max {
            write(elementIdentifier, into: bytes, at: 12)
            if
                let element = privateAXElement(token)?.takeRetainedValue(),
                identifier(of: element) == windowIdentifier,
                role(of: element) == (kAXWindowRole as String)
            {
                return element
            }

            if (elementIdentifier & 0x3F) == 0, ContinuousClock.now >= deadline {
                return nil
            }
        }
        return nil
    }

    static func identifier(of element: AXUIElement) -> CGWindowID? {
        var identifier = CGWindowID()
        guard privateAXWindowIdentifier(element, &identifier) == .success else {
            return nil
        }
        return identifier
    }

    private static func role(of element: AXUIElement) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(
            element,
            kAXRoleAttribute as CFString,
            &value
        ) == .success else {
            return nil
        }
        return value as? String
    }

    private static func write<T>(
        _ value: T,
        into pointer: UnsafeMutablePointer<UInt8>,
        at offset: Int
    ) {
        withUnsafeBytes(of: value) { source in
            guard let baseAddress = source.baseAddress else { return }
            memcpy(pointer.advanced(by: offset), baseAddress, source.count)
        }
    }
}
