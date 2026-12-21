import AppCore
import AppKit
import ApplicationServices
import Combine
import CoreGraphics
import Foundation

@MainActor
public final class SwitchableWindow: Identifiable, ObservableObject {
    public let id: String
    public let processIdentifier: pid_t
    public let windowIdentifier: CGWindowID?
    public let appName: String
    public let appIcon: NSImage
    @Published public var windowTitle: String
    @Published public var preview: NSImage?
    @Published public var isMinimized: Bool
    @Published public var bounds: CGRect

    var accessibilityElement: AXUIElement?

    public init(
        id: String,
        processIdentifier: pid_t,
        windowIdentifier: CGWindowID?,
        appName: String,
        appIcon: NSImage,
        windowTitle: String,
        preview: NSImage?,
        isMinimized: Bool,
        bounds: CGRect,
        accessibilityElement: AXUIElement? = nil
    ) {
        self.id = id
        self.processIdentifier = processIdentifier
        self.windowIdentifier = windowIdentifier
        self.appName = appName
        self.appIcon = appIcon
        self.windowTitle = WindowDisplayTitle.resolve(windowTitle: windowTitle, appName: appName)
        self.preview = preview
        self.isMinimized = isMinimized
        self.bounds = bounds
        self.accessibilityElement = accessibilityElement
    }

    public func update(from newer: SwitchableWindow) {
        if windowTitle != newer.windowTitle {
            windowTitle = newer.windowTitle
        }
        if isMinimized != newer.isMinimized {
            isMinimized = newer.isMinimized
        }
        if bounds != newer.bounds {
            bounds = newer.bounds
        }
        if let newPreview = newer.preview, newPreview !== preview {
            preview = newPreview
        }
        if let newElement = newer.accessibilityElement {
            accessibilityElement = newElement
        }
    }
}

@MainActor
public protocol WindowService: AnyObject {
    func activeWindowIdentifier() -> String?
    func focusedWindowIdentifier(in windows: [SwitchableWindow]) -> String?
    func discoverWindows(
        includeMinimized: Bool,
        processIdentifier: pid_t?,
        refreshPreviews: Bool,
        previewRefreshLimit: Int?
    ) -> [SwitchableWindow]
    func discoverWindowsAsync(
        includeMinimized: Bool,
        processIdentifier: pid_t?,
        refreshPreviews: Bool,
        previewRefreshLimit: Int?
    ) async -> [SwitchableWindow]
    func refreshPreviewsAsync(
        for windows: [SwitchableWindow],
        bestResolution: Bool
    ) async -> [CGWindowID: NSImage]
    func activate(_ window: SwitchableWindow)
    func quitApplication(owning window: SwitchableWindow)
    func close(_ window: SwitchableWindow)
    func pruneTerminatedProcess(_ processIdentifier: pid_t)
}

private struct AXElementBox: @unchecked Sendable {
    let element: AXUIElement
}

private struct CGImageBox: @unchecked Sendable {
    let image: CGImage
}

private struct NSImageBox: @unchecked Sendable {
    let image: NSImage
}

private struct RunningAppSnapshot: @unchecked Sendable {
    let processIdentifier: pid_t
    let localizedName: String
    let kind: WindowApplicationKind
    let bundleIdentifier: String?
    let isTerminated: Bool
    let isCurrentApplication: Bool
    let icon: NSImageBox
}

private struct CGWindowRecord: Sendable {
    let identifier: CGWindowID
    let processIdentifier: pid_t
    let title: String
    let bounds: CGRect
    let order: Int
    let isOnscreen: Bool

    var matchDescriptor: WindowMatchDescriptor {
        WindowMatchDescriptor(
            processIdentifier: processIdentifier,
            title: title,
            bounds: bounds,
            isOnscreen: isOnscreen
        )
    }
}

private struct DiscoveredWindowDescriptor: Sendable {
    let id: String
    let processIdentifier: pid_t
    let windowIdentifier: CGWindowID?
    let appName: String
    let appIcon: NSImageBox
    let windowTitle: String
    let isMinimized: Bool
    let bounds: CGRect
    let accessibilityElement: AXElementBox?
    let order: Int
}

private struct PerAppScanResult: Sendable {
    let processIdentifier: pid_t
    let isAccessory: Bool
    let appRecordIdentifiers: Set<CGWindowID>
    let windows: [DiscoveredWindowDescriptor]
    let seenIdentifiers: Set<CGWindowID>
}

private struct AsyncDiscoveryOutput: Sendable {
    let descriptors: [DiscoveredWindowDescriptor]
    let currentIdentifiers: Set<CGWindowID>
    let capturedPreviews: [CGWindowID: CGImageBox]
    let recordProcessByWindow: [CGWindowID: pid_t]
    let accessoryUpdates: [(pid_t, Set<CGWindowID>, Bool)]
    let nextPreviewRefreshCursor: Int
    let screenCaptureGranted: Bool
}

private enum WindowDiscoveryWorker {
    static let axMessagingTimeoutSeconds: Float = 0.15
    static let maxThumbnailPixelWidth: CGFloat = 640
    static let maxThumbnailPixelHeight: CGFloat = 440
    static let maxConcurrentPreviewCaptures = 6

    private static let batchedWindowAttributes: [String] = [
        kAXRoleAttribute,
        kAXSubroleAttribute,
        kAXMinimizedAttribute,
        kAXTitleAttribute,
        kAXPositionAttribute,
        kAXSizeAttribute,
    ]

    static func coreGraphicsWindowRecords() -> [CGWindowRecord] {
        guard let windowInfo = CGWindowListCopyWindowInfo(.optionAll, kCGNullWindowID) as? [[String: Any]] else {
            return []
        }

        return windowInfo.enumerated().compactMap { index, info in
            guard
                let identifier = info[kCGWindowNumber as String] as? CGWindowID,
                let ownerPID = info[kCGWindowOwnerPID as String] as? pid_t,
                let layer = info[kCGWindowLayer as String] as? Int,
                layer == 0,
                let rawBounds = info[kCGWindowBounds as String]
            else {
                return nil
            }

            let boundsDictionary = rawBounds as! CFDictionary
            guard
                let bounds = CGRect(dictionaryRepresentation: boundsDictionary),
                bounds.width >= 120,
                bounds.height >= 80
            else {
                return nil
            }

            return CGWindowRecord(
                identifier: identifier,
                processIdentifier: ownerPID,
                title: info[kCGWindowName as String] as? String ?? "",
                bounds: bounds,
                order: index,
                isOnscreen: info[kCGWindowIsOnscreen as String] as? Bool ?? false
            )
        }
    }

    static func scanApp(
        _ app: RunningAppSnapshot,
        includeMinimized: Bool,
        currentIdentifiers: Set<CGWindowID>,
        records: [CGWindowRecord],
        recordsByIdentifier: [CGWindowID: CGWindowRecord],
        frontToBackOrder: [CGWindowID: Int],
        appRecordIdentifiers: Set<CGWindowID>
    ) -> PerAppScanResult {
        let applicationElement = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(applicationElement, axMessagingTimeoutSeconds)
        let accessibilityWindows: [AXUIElement] = copyAttribute(
            applicationElement,
            attribute: kAXWindowsAttribute as CFString,
            as: [AXUIElement].self
        ) ?? []

        var appWindows: [DiscoveredWindowDescriptor] = []
        var seenIdentifiers: Set<CGWindowID> = []
        let appRecords = records.filter { $0.processIdentifier == app.processIdentifier }

        for (index, element) in accessibilityWindows.enumerated() {
            AXUIElementSetMessagingTimeout(element, axMessagingTimeoutSeconds)
            guard let attributes = copyWindowAttributes(element) else { continue }
            guard attributes.isStandardWindow else { continue }
            guard includeMinimized || !attributes.isMinimized else { continue }

            let explicitIdentifier = windowIdentifier(for: element)
            guard AccessibilityWindowLiveness.shouldInclude(
                explicitIdentifier: explicitIdentifier,
                currentWindowServerIdentifiers: currentIdentifiers
            ) else {
                continue
            }

            let explicitRecord = explicitIdentifier.flatMap { recordsByIdentifier[$0] }
            let position = attributes.position ?? explicitRecord?.bounds.origin ?? .zero
            let size = attributes.size ?? explicitRecord?.bounds.size ?? .zero
            guard size.width >= 120, size.height >= 80 else { continue }

            let accessibilityBounds = CGRect(origin: position, size: size)
            let matchedRecord: CGWindowRecord?
            if let explicitRecord {
                matchedRecord = explicitRecord
            } else {
                let unmatchedRecords = appRecords.filter {
                    !seenIdentifiers.contains($0.identifier)
                }
                let descriptor = WindowMatchDescriptor(
                    processIdentifier: app.processIdentifier,
                    title: attributes.title,
                    bounds: accessibilityBounds
                )
                let candidateDescriptors = unmatchedRecords.map(\.matchDescriptor)
                matchedRecord = WindowRecordMatcher.bestMatchIndex(
                    for: descriptor,
                    in: candidateDescriptors
                ).map { unmatchedRecords[$0] }
            }

            let identifier = explicitIdentifier ?? matchedRecord?.identifier
            if let identifier {
                seenIdentifiers.insert(identifier)
            }

            appWindows.append(
                DiscoveredWindowDescriptor(
                    id: identifier.map { "\(app.processIdentifier)-\($0)" }
                        ?? "\(app.processIdentifier)-ax-\(index)-\(attributes.title)",
                    processIdentifier: app.processIdentifier,
                    windowIdentifier: identifier,
                    appName: app.localizedName,
                    appIcon: app.icon,
                    windowTitle: attributes.title.isEmpty
                        ? matchedRecord?.title ?? ""
                        : attributes.title,
                    isMinimized: attributes.isMinimized,
                    bounds: matchedRecord?.bounds ?? accessibilityBounds,
                    accessibilityElement: AXElementBox(element: element),
                    order: identifier.flatMap { frontToBackOrder[$0] } ?? Int.max
                )
            )
        }

        return PerAppScanResult(
            processIdentifier: app.processIdentifier,
            isAccessory: app.kind == .accessory,
            appRecordIdentifiers: appRecordIdentifiers,
            windows: appWindows,
            seenIdentifiers: seenIdentifiers
        )
    }

    static func fallbackDescriptors(
        records: [CGWindowRecord],
        seenIdentifiers: Set<CGWindowID>,
        appsByPID: [pid_t: RunningAppSnapshot],
        frontToBackOrder: [CGWindowID: Int]
    ) -> [DiscoveredWindowDescriptor] {
        var result: [DiscoveredWindowDescriptor] = []
        for record in records where !seenIdentifiers.contains(record.identifier) {
            // Check title before WindowSpaceMembership to avoid WindowServer IPC
            // for untitled auxiliary surfaces.
            let hasTitle = !record.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            guard
                hasTitle,
                let app = appsByPID[record.processIdentifier],
                WindowApplicationEligibility.shouldInclude(
                    isCurrentApplication: app.isCurrentApplication,
                    isTerminated: app.isTerminated,
                    kind: app.kind,
                    ownsWindowServerRecord: true,
                    bundleIdentifier: app.bundleIdentifier
                ),
                WindowServerFallback.shouldInclude(
                    hasSpaceMembership: WindowSpaceMembership.contains(record.identifier),
                    hasTitle: true
                )
            else {
                continue
            }

            result.append(
                DiscoveredWindowDescriptor(
                    id: "\(record.processIdentifier)-\(record.identifier)",
                    processIdentifier: record.processIdentifier,
                    windowIdentifier: record.identifier,
                    appName: app.localizedName,
                    appIcon: app.icon,
                    windowTitle: record.title,
                    isMinimized: false,
                    bounds: record.bounds,
                    accessibilityElement: nil,
                    order: frontToBackOrder[record.identifier] ?? Int.max
                )
            )
        }
        return result
    }

    static func captureDownscaledPreview(
        windowIdentifier: CGWindowID,
        bounds: CGRect,
        bestResolution: Bool
    ) -> CGImage? {
        // Nominal resolution already exceeds card pixel width on Retina displays for
        // regular windows while capturing ~4x fewer pixels. Only use bestResolution
        // for smaller windows that would otherwise be upscaled.
        let useBestResolution = bestResolution
            && (bounds.width < maxThumbnailPixelWidth || bounds.height < maxThumbnailPixelHeight)
        let imageOptions: CGWindowImageOption = useBestResolution
            ? [.boundsIgnoreFraming, .bestResolution]
            : [.boundsIgnoreFraming, .nominalResolution]

        guard let image = CGWindowListCreateImage(
            .null,
            .optionIncludingWindow,
            windowIdentifier,
            imageOptions
        ) else {
            return nil
        }

        return downscale(
            image,
            maxWidth: maxThumbnailPixelWidth,
            maxHeight: maxThumbnailPixelHeight
        )
    }

    static func capturePreviewsInParallel(
        targets: [(CGWindowID, CGRect)],
        bestResolution: Bool
    ) async -> [CGWindowID: CGImageBox] {
        guard !targets.isEmpty else { return [:] }

        return await withTaskGroup(
            of: (CGWindowID, CGImageBox)?.self,
            returning: [CGWindowID: CGImageBox].self
        ) { group in
            var captured: [CGWindowID: CGImageBox] = [:]
            captured.reserveCapacity(targets.count)
            var nextIndex = 0
            let initialBatch = min(maxConcurrentPreviewCaptures, targets.count)

            for _ in 0..<initialBatch {
                let (windowID, bounds) = targets[nextIndex]
                nextIndex += 1
                group.addTask(priority: .userInitiated) {
                    guard let image = captureDownscaledPreview(
                        windowIdentifier: windowID,
                        bounds: bounds,
                        bestResolution: bestResolution
                    ) else {
                        return nil
                    }
                    return (windowID, CGImageBox(image: image))
                }
            }

            while let result = await group.next() {
                if let (windowID, imageBox) = result {
                    captured[windowID] = imageBox
                }
                if nextIndex < targets.count {
                    let (windowID, bounds) = targets[nextIndex]
                    nextIndex += 1
                    group.addTask(priority: .userInitiated) {
                        guard let image = captureDownscaledPreview(
                            windowIdentifier: windowID,
                            bounds: bounds,
                            bestResolution: bestResolution
                        ) else {
                            return nil
                        }
                        return (windowID, CGImageBox(image: image))
                    }
                }
            }

            return captured
        }
    }

    private static func downscale(
        _ image: CGImage,
        maxWidth: CGFloat,
        maxHeight: CGFloat
    ) -> CGImage {
        let sourceSize = CGSize(width: image.width, height: image.height)
        let targetSize = PreviewDimensions.thumbnailPixelSize(
            sourceSize: sourceSize,
            maxPixelWidth: maxWidth,
            maxPixelHeight: maxHeight
        )
        let targetWidth = Int(targetSize.width)
        let targetHeight = Int(targetSize.height)
        guard targetWidth < image.width || targetHeight < image.height else {
            return image
        }

        let colorSpace = image.colorSpace ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedFirst.rawValue
            | CGBitmapInfo.byteOrder32Little.rawValue
        guard let context = CGContext(
            data: nil,
            width: targetWidth,
            height: targetHeight,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            return image
        }

        context.interpolationQuality = .medium
        context.draw(image, in: CGRect(origin: .zero, size: targetSize))
        return context.makeImage() ?? image
    }

    private struct BatchedWindowAttributes {
        let isStandardWindow: Bool
        let isMinimized: Bool
        let title: String
        let position: CGPoint?
        let size: CGSize?
    }

    private static func copyWindowAttributes(_ element: AXUIElement) -> BatchedWindowAttributes? {
        var rawValues: CFArray?
        let result = AXUIElementCopyMultipleAttributeValues(
            element,
            batchedWindowAttributes as CFArray,
            AXCopyMultipleAttributeOptions(rawValue: 0),
            &rawValues
        )
        guard result == .success, let values = rawValues as? [AnyObject], values.count == 6 else {
            return nil
        }

        guard let role = values[0] as? String, role == (kAXWindowRole as String) else {
            return nil
        }
        let subrole = values[1] as? String
        let isStandard = subrole == nil
            || subrole == (kAXStandardWindowSubrole as String)
            || subrole == (kAXDialogSubrole as String)
        guard isStandard else {
            return nil
        }

        let isMinimized = (values[2] as? Bool) ?? false
        let title = (values[3] as? String) ?? ""
        let position = extractPoint(values[4])
        let size = extractSize(values[5])
        return BatchedWindowAttributes(
            isStandardWindow: true,
            isMinimized: isMinimized,
            title: title,
            position: position,
            size: size
        )
    }

    private static func extractPoint(_ value: AnyObject) -> CGPoint? {
        guard CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        var point = CGPoint.zero
        guard AXValueGetValue(value as! AXValue, .cgPoint, &point) else { return nil }
        return point
    }

    private static func extractSize(_ value: AnyObject) -> CGSize? {
        guard CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        var size = CGSize.zero
        guard AXValueGetValue(value as! AXValue, .cgSize, &size) else { return nil }
        return size
    }

    static func windowIdentifier(for element: AXUIElement) -> CGWindowID? {
        // The Window Server ID is the stable bridge needed to pair AX windows with their
        // thumbnails and front-to-back ordering. Chromium browsers such as Brave do not
        // expose AXWindowNumber, and title matching cannot tell apart same-sized windows
        // on the same site, so prefer the private lookup that works for every app.
        if let identifier = AccessibilityWindowResolver.identifier(of: element) {
            return identifier
        }
        let attribute = "AXWindowNumber" as CFString
        if let number = copyAttribute(element, attribute: attribute, as: NSNumber.self) {
            return CGWindowID(number.uint32Value)
        }
        return nil
    }

    static func copyAttribute<T>(
        _ element: AXUIElement,
        attribute: CFString,
        as type: T.Type
    ) -> T? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute, &value) == .success else {
            return nil
        }
        return value as? T
    }

    static func copyPoint(_ element: AXUIElement, attribute: CFString) -> CGPoint? {
        guard let value = copyAttribute(element, attribute: attribute, as: AXValue.self) else {
            return nil
        }
        var point = CGPoint.zero
        guard AXValueGetValue(value, .cgPoint, &point) else { return nil }
        return point
    }

    static func copySize(_ element: AXUIElement, attribute: CFString) -> CGSize? {
        guard let value = copyAttribute(element, attribute: attribute, as: AXValue.self) else {
            return nil
        }
        var size = CGSize.zero
        guard AXValueGetValue(value, .cgSize, &size) else { return nil }
        return size
    }
}

@MainActor
public final class MacWindowService: WindowService {
    private static let cachedFallbackAppIcon: NSImage =
        NSImage(
            systemSymbolName: "app",
            accessibilityDescription: "Application"
        ) ?? NSImage(size: NSSize(width: 32, height: 32))

    private var previewCache: [CGWindowID: NSImage] = [:]
    private var previewProcessByWindow: [CGWindowID: pid_t] = [:]
    private var accessoryWindowScanCache = AccessoryWindowScanCache()
    private var previewRefreshCursor = 0

    public init() {}

    public func activeWindowIdentifier() -> String? {
        guard
            let application = NSWorkspace.shared.frontmostApplication,
            application.processIdentifier != ProcessInfo.processInfo.processIdentifier
        else {
            return nil
        }

        let applicationElement = AXUIElementCreateApplication(application.processIdentifier)
        AXUIElementSetMessagingTimeout(applicationElement, 0.1)
        if
            let focusedWindow = WindowDiscoveryWorker.copyAttribute(
                applicationElement,
                attribute: kAXFocusedWindowAttribute as CFString,
                as: AXUIElement.self
            ),
            let identifier = WindowDiscoveryWorker.windowIdentifier(for: focusedWindow)
        {
            return "\(application.processIdentifier)-\(identifier)"
        }

        return WindowDiscoveryWorker.coreGraphicsWindowRecords().first {
            $0.processIdentifier == application.processIdentifier
        }.map {
            "\(application.processIdentifier)-\($0.identifier)"
        }
    }

    public func focusedWindowIdentifier(in windows: [SwitchableWindow]) -> String? {
        guard let application = NSWorkspace.shared.frontmostApplication else {
            return nil
        }

        let pid = application.processIdentifier
        let applicationElement = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(applicationElement, 0.1)
        let focusedWindow = WindowDiscoveryWorker.copyAttribute(
            applicationElement,
            attribute: kAXFocusedWindowAttribute as CFString,
            as: AXUIElement.self
        )

        if let focusedWindow {
            if let identifier = WindowDiscoveryWorker.windowIdentifier(for: focusedWindow) {
                let stableIdentifier = "\(pid)-\(identifier)"
                if windows.contains(where: { $0.id == stableIdentifier }) {
                    return stableIdentifier
                }
            }

            if
                let matchingWindow = windows.first(where: {
                    guard
                        $0.processIdentifier == pid,
                        let accessibilityElement = $0.accessibilityElement
                    else {
                        return false
                    }
                    return CFEqual(accessibilityElement, focusedWindow)
                })
            {
                return matchingWindow.id
            }

            let title = WindowDiscoveryWorker.copyAttribute(
                focusedWindow,
                attribute: kAXTitleAttribute as CFString,
                as: String.self
            ) ?? ""
            let position = WindowDiscoveryWorker.copyPoint(
                focusedWindow,
                attribute: kAXPositionAttribute as CFString
            ) ?? .zero
            let size = WindowDiscoveryWorker.copySize(
                focusedWindow,
                attribute: kAXSizeAttribute as CFString
            ) ?? .zero
            let focusedDescriptor = WindowMatchDescriptor(
                processIdentifier: pid,
                title: title,
                bounds: CGRect(origin: position, size: size)
            )
            let candidates = windows
                .filter { $0.processIdentifier == pid }
                .map {
                    IdentifiedWindowMatchDescriptor(
                        identifier: $0.id,
                        descriptor: WindowMatchDescriptor(
                            processIdentifier: $0.processIdentifier,
                            title: $0.windowTitle,
                            bounds: $0.bounds
                        )
                    )
                }
            if let matched = FocusedWindowMatcher.identifier(
                explicitIdentifier: nil,
                focusedWindow: focusedDescriptor,
                candidates: candidates
            ) {
                return matched
            }
        }

        return windows.first { $0.processIdentifier == pid }?.id
    }

    public func discoverWindows(
        includeMinimized: Bool,
        processIdentifier: pid_t? = nil,
        refreshPreviews: Bool = true,
        previewRefreshLimit: Int? = nil
    ) -> [SwitchableWindow] {
        let appSnapshots = snapshotRunningApplications()
        let cachedPreviewIdentifiers = Set(previewCache.keys)
        let screenCaptureGranted = CGPreflightScreenCaptureAccess()
        let scanCacheSnapshot = accessoryWindowScanCache
        let cursorSnapshot = previewRefreshCursor

        let output = performDiscovery(
            appSnapshots: appSnapshots,
            includeMinimized: includeMinimized,
            processIdentifier: processIdentifier,
            refreshPreviews: refreshPreviews,
            previewRefreshLimit: previewRefreshLimit,
            cachedPreviewIdentifiers: cachedPreviewIdentifiers,
            scanCacheSnapshot: scanCacheSnapshot,
            cursorSnapshot: cursorSnapshot,
            screenCaptureGranted: screenCaptureGranted
        )

        return finalizeDiscovery(
            output: output,
            processIdentifier: processIdentifier,
            runningProcessIdentifiers: Set(appSnapshots.map(\.processIdentifier))
        )
    }

    public func discoverWindowsAsync(
        includeMinimized: Bool,
        processIdentifier: pid_t? = nil,
        refreshPreviews: Bool = true,
        previewRefreshLimit: Int? = nil
    ) async -> [SwitchableWindow] {
        let appSnapshots = snapshotRunningApplications()
        let cachedPreviewIdentifiers = Set(previewCache.keys)
        let screenCaptureGranted = CGPreflightScreenCaptureAccess()
        let scanCacheSnapshot = accessoryWindowScanCache
        let cursorSnapshot = previewRefreshCursor

        let output = await Task.detached(priority: .userInitiated) {
            await Self.performDiscoveryAsync(
                appSnapshots: appSnapshots,
                includeMinimized: includeMinimized,
                processIdentifier: processIdentifier,
                refreshPreviews: refreshPreviews,
                previewRefreshLimit: previewRefreshLimit,
                cachedPreviewIdentifiers: cachedPreviewIdentifiers,
                scanCacheSnapshot: scanCacheSnapshot,
                cursorSnapshot: cursorSnapshot,
                screenCaptureGranted: screenCaptureGranted
            )
        }.value

        return finalizeDiscovery(
            output: output,
            processIdentifier: processIdentifier,
            runningProcessIdentifiers: Set(appSnapshots.map(\.processIdentifier))
        )
    }

    public func refreshPreviewsAsync(
        for windows: [SwitchableWindow],
        bestResolution: Bool
    ) async -> [CGWindowID: NSImage] {
        guard CGPreflightScreenCaptureAccess() else { return [:] }
        let targets: [(CGWindowID, CGRect)] = windows.compactMap { window in
            guard let id = window.windowIdentifier else { return nil }
            return (id, window.bounds)
        }
        guard !targets.isEmpty else { return [:] }

        let processByWindow = Dictionary(
            uniqueKeysWithValues: windows.compactMap { window -> (CGWindowID, pid_t)? in
                guard let id = window.windowIdentifier else { return nil }
                return (id, window.processIdentifier)
            }
        )

        let captured = await Task.detached(priority: .userInitiated) {
            await WindowDiscoveryWorker.capturePreviewsInParallel(
                targets: targets,
                bestResolution: bestResolution
            )
        }.value

        var images: [CGWindowID: NSImage] = [:]
        images.reserveCapacity(captured.count)
        for (windowID, imageBox) in captured {
            let nsImage = NSImage(
                cgImage: imageBox.image,
                size: NSSize(width: imageBox.image.width, height: imageBox.image.height)
            )
            previewCache[windowID] = nsImage
            if let pid = processByWindow[windowID] {
                previewProcessByWindow[windowID] = pid
            }
            images[windowID] = nsImage
        }
        return images
    }

    public func activate(_ window: SwitchableWindow) {
        guard let application = NSRunningApplication(processIdentifier: window.processIdentifier) else {
            return
        }

        application.unhide()
        unminimize(window)

        if
            let windowIdentifier = window.windowIdentifier,
            WindowServerFocus.focus(
                processIdentifier: window.processIdentifier,
                windowIdentifier: windowIdentifier
            )
        {
            application.activate(options: [.activateIgnoringOtherApps])

            if window.accessibilityElement != nil {
                raise(window)
            } else {
                // Cross-Space fallback windows may need a remote AX token scan to raise;
                // run that off the main thread so switching never blocks UI responsiveness.
                let pid = window.processIdentifier
                Task.detached(priority: .userInitiated) { [weak window] in
                    guard let resolved = AccessibilityWindowResolver.resolve(
                        processIdentifier: pid,
                        windowIdentifier: windowIdentifier
                    ) else {
                        return
                    }
                    AXUIElementPerformAction(resolved, kAXRaiseAction as CFString)
                    let box = AXElementBox(element: resolved)
                    await MainActor.run {
                        window?.accessibilityElement = box.element
                    }
                }
            }
            return
        }

        focusAndRaise(window)
        application.activate(options: [.activateAllWindows, .activateIgnoringOtherApps])
    }

    public func quitApplication(owning window: SwitchableWindow) {
        NSRunningApplication(processIdentifier: window.processIdentifier)?.terminate()
    }

    public func close(_ window: SwitchableWindow) {
        if let element = window.accessibilityElement {
            pressCloseButton(on: element)
            return
        }

        guard let windowIdentifier = window.windowIdentifier else { return }
        let pid = window.processIdentifier
        Task.detached(priority: .userInitiated) {
            guard let resolved = AccessibilityWindowResolver.resolve(
                processIdentifier: pid,
                windowIdentifier: windowIdentifier
            ) else {
                return
            }
            if let closeButton = WindowDiscoveryWorker.copyAttribute(
                resolved,
                attribute: kAXCloseButtonAttribute as CFString,
                as: AXUIElement.self
            ) {
                AXUIElementPerformAction(closeButton, kAXPressAction as CFString)
            }
        }
    }

    public func pruneTerminatedProcess(_ processIdentifier: pid_t) {
        let deadWindowIDs = previewProcessByWindow.compactMap {
            $0.value == processIdentifier ? $0.key : nil
        }
        for windowID in deadWindowIDs {
            previewCache.removeValue(forKey: windowID)
            previewProcessByWindow.removeValue(forKey: windowID)
        }
    }

    private func pressCloseButton(on element: AXUIElement) {
        guard let closeButton = WindowDiscoveryWorker.copyAttribute(
            element,
            attribute: kAXCloseButtonAttribute as CFString,
            as: AXUIElement.self
        ) else {
            return
        }
        AXUIElementPerformAction(closeButton, kAXPressAction as CFString)
    }

    private func focusAndRaise(_ window: SwitchableWindow) {
        guard let element = window.accessibilityElement else { return }

        unminimize(window)
        AXUIElementSetAttributeValue(
            element,
            kAXMainAttribute as CFString,
            kCFBooleanTrue
        )

        let applicationElement = AXUIElementCreateApplication(window.processIdentifier)
        AXUIElementSetAttributeValue(
            applicationElement,
            kAXFocusedWindowAttribute as CFString,
            element
        )
        AXUIElementPerformAction(element, kAXRaiseAction as CFString)
    }

    private func unminimize(_ window: SwitchableWindow) {
        guard let element = window.accessibilityElement else { return }
        AXUIElementSetAttributeValue(
            element,
            kAXMinimizedAttribute as CFString,
            kCFBooleanFalse
        )
    }

    private func raise(_ window: SwitchableWindow) {
        guard let element = window.accessibilityElement else { return }
        AXUIElementPerformAction(element, kAXRaiseAction as CFString)
    }

    private func snapshotRunningApplications() -> [RunningAppSnapshot] {
        let currentPID = ProcessInfo.processInfo.processIdentifier
        return NSWorkspace.shared.runningApplications.map { app in
            RunningAppSnapshot(
                processIdentifier: app.processIdentifier,
                localizedName: app.localizedName ?? "Application",
                kind: applicationKind(for: app.activationPolicy),
                bundleIdentifier: app.bundleIdentifier,
                isTerminated: app.isTerminated,
                isCurrentApplication: app.processIdentifier == currentPID,
                icon: NSImageBox(image: app.icon ?? Self.cachedFallbackAppIcon)
            )
        }
    }

    private func applicationKind(
        for activationPolicy: NSApplication.ActivationPolicy
    ) -> WindowApplicationKind {
        switch activationPolicy {
        case .regular:
            .regular
        case .accessory:
            .accessory
        case .prohibited:
            .prohibited
        @unknown default:
            .prohibited
        }
    }

    private nonisolated func performDiscovery(
        appSnapshots: [RunningAppSnapshot],
        includeMinimized: Bool,
        processIdentifier: pid_t?,
        refreshPreviews: Bool,
        previewRefreshLimit: Int?,
        cachedPreviewIdentifiers: Set<CGWindowID>,
        scanCacheSnapshot: AccessoryWindowScanCache,
        cursorSnapshot: Int,
        screenCaptureGranted: Bool
    ) -> AsyncDiscoveryOutput {
        let records = WindowDiscoveryWorker.coreGraphicsWindowRecords().filter {
            processIdentifier == nil || $0.processIdentifier == processIdentifier
        }
        let plan = WindowPreviewRefresh.plan(
            orderedIdentifiers: records.map(\.identifier),
            cachedIdentifiers: cachedPreviewIdentifiers,
            refreshCachedPreviews: refreshPreviews,
            limit: previewRefreshLimit,
            cursor: cursorSnapshot
        )
        let currentIdentifiers = Set(records.map(\.identifier))
        let recordsByIdentifier = Dictionary(uniqueKeysWithValues: records.map { ($0.identifier, $0) })
        let frontToBackOrder = Dictionary(uniqueKeysWithValues: records.map { ($0.identifier, $0.order) })
        let recordOwnerPIDs = Set(records.map(\.processIdentifier))
        let recordIdentifiersByProcess = Dictionary(grouping: records, by: \.processIdentifier)
            .mapValues { Set($0.map(\.identifier)) }
        let appsByPID = Dictionary(
            appSnapshots.map { ($0.processIdentifier, $0) },
            uniquingKeysWith: { first, _ in first }
        )

        var scanCache = scanCacheSnapshot
        var descriptors: [DiscoveredWindowDescriptor] = []
        var seenIdentifiers: Set<CGWindowID> = []
        var accessoryUpdates: [(pid_t, Set<CGWindowID>, Bool)] = []

        for app in appSnapshots where
            (processIdentifier == nil || app.processIdentifier == processIdentifier)
                && WindowApplicationEligibility.shouldInclude(
                    isCurrentApplication: app.isCurrentApplication,
                    isTerminated: app.isTerminated,
                    kind: app.kind,
                    ownsWindowServerRecord: recordOwnerPIDs.contains(app.processIdentifier),
                    bundleIdentifier: app.bundleIdentifier
                )
        {
            let appRecordIDs = recordIdentifiersByProcess[app.processIdentifier] ?? []
            if
                app.kind == .accessory,
                !scanCache.shouldInspect(
                    processIdentifier: app.processIdentifier,
                    windowIdentifiers: appRecordIDs
                )
            {
                continue
            }

            let scan = WindowDiscoveryWorker.scanApp(
                app,
                includeMinimized: includeMinimized,
                currentIdentifiers: currentIdentifiers,
                records: records,
                recordsByIdentifier: recordsByIdentifier,
                frontToBackOrder: frontToBackOrder,
                appRecordIdentifiers: appRecordIDs
            )
            descriptors.append(contentsOf: scan.windows)
            seenIdentifiers.formUnion(scan.seenIdentifiers)
            if scan.isAccessory {
                accessoryUpdates.append((
                    scan.processIdentifier,
                    scan.appRecordIdentifiers,
                    !scan.windows.isEmpty
                ))
            }
        }

        descriptors.append(contentsOf: WindowDiscoveryWorker.fallbackDescriptors(
            records: records,
            seenIdentifiers: seenIdentifiers,
            appsByPID: appsByPID,
            frontToBackOrder: frontToBackOrder
        ))

        var capturedPreviews: [CGWindowID: CGImageBox] = [:]
        if screenCaptureGranted {
            let bestResolution = processIdentifier == nil
            for descriptor in descriptors {
                guard
                    let windowID = descriptor.windowIdentifier,
                    plan.identifiers.contains(windowID),
                    capturedPreviews[windowID] == nil
                else {
                    continue
                }
                if let image = WindowDiscoveryWorker.captureDownscaledPreview(
                    windowIdentifier: windowID,
                    bounds: descriptor.bounds,
                    bestResolution: bestResolution
                ) {
                    capturedPreviews[windowID] = CGImageBox(image: image)
                }
            }
        }

        let recordProcessByWindow = Dictionary(
            uniqueKeysWithValues: records.map { ($0.identifier, $0.processIdentifier) }
        )

        return AsyncDiscoveryOutput(
            descriptors: descriptors,
            currentIdentifiers: currentIdentifiers,
            capturedPreviews: capturedPreviews,
            recordProcessByWindow: recordProcessByWindow,
            accessoryUpdates: accessoryUpdates,
            nextPreviewRefreshCursor: plan.nextCursor,
            screenCaptureGranted: screenCaptureGranted
        )
    }

    private nonisolated static func performDiscoveryAsync(
        appSnapshots: [RunningAppSnapshot],
        includeMinimized: Bool,
        processIdentifier: pid_t?,
        refreshPreviews: Bool,
        previewRefreshLimit: Int?,
        cachedPreviewIdentifiers: Set<CGWindowID>,
        scanCacheSnapshot: AccessoryWindowScanCache,
        cursorSnapshot: Int,
        screenCaptureGranted: Bool
    ) async -> AsyncDiscoveryOutput {
        let records = WindowDiscoveryWorker.coreGraphicsWindowRecords().filter {
            processIdentifier == nil || $0.processIdentifier == processIdentifier
        }
        let plan = WindowPreviewRefresh.plan(
            orderedIdentifiers: records.map(\.identifier),
            cachedIdentifiers: cachedPreviewIdentifiers,
            refreshCachedPreviews: refreshPreviews,
            limit: previewRefreshLimit,
            cursor: cursorSnapshot
        )
        let currentIdentifiers = Set(records.map(\.identifier))
        let recordsByIdentifier = Dictionary(uniqueKeysWithValues: records.map { ($0.identifier, $0) })
        let frontToBackOrder = Dictionary(uniqueKeysWithValues: records.map { ($0.identifier, $0.order) })
        let recordOwnerPIDs = Set(records.map(\.processIdentifier))
        let recordIdentifiersByProcess = Dictionary(grouping: records, by: \.processIdentifier)
            .mapValues { Set($0.map(\.identifier)) }
        let appsByPID = Dictionary(
            appSnapshots.map { ($0.processIdentifier, $0) },
            uniquingKeysWith: { first, _ in first }
        )

        var scanCache = scanCacheSnapshot
        let eligibleApps = appSnapshots.filter { app in
            guard
                (processIdentifier == nil || app.processIdentifier == processIdentifier),
                WindowApplicationEligibility.shouldInclude(
                    isCurrentApplication: app.isCurrentApplication,
                    isTerminated: app.isTerminated,
                    kind: app.kind,
                    ownsWindowServerRecord: recordOwnerPIDs.contains(app.processIdentifier),
                    bundleIdentifier: app.bundleIdentifier
                )
            else {
                return false
            }

            if app.kind == .accessory {
                let appRecordIDs = recordIdentifiersByProcess[app.processIdentifier] ?? []
                return scanCache.shouldInspect(
                    processIdentifier: app.processIdentifier,
                    windowIdentifiers: appRecordIDs
                )
            }
            return true
        }

        // Scan apps concurrently so one sluggish process cannot block discovery for the rest.
        let scanResults = await withTaskGroup(
            of: PerAppScanResult.self,
            returning: [PerAppScanResult].self
        ) { group in
            for app in eligibleApps {
                let appRecordIDs = recordIdentifiersByProcess[app.processIdentifier] ?? []
                group.addTask(priority: .userInitiated) {
                    WindowDiscoveryWorker.scanApp(
                        app,
                        includeMinimized: includeMinimized,
                        currentIdentifiers: currentIdentifiers,
                        records: records,
                        recordsByIdentifier: recordsByIdentifier,
                        frontToBackOrder: frontToBackOrder,
                        appRecordIdentifiers: appRecordIDs
                    )
                }
            }
            var results: [PerAppScanResult] = []
            results.reserveCapacity(eligibleApps.count)
            for await result in group {
                results.append(result)
            }
            return results
        }

        var descriptors: [DiscoveredWindowDescriptor] = []
        var seenIdentifiers: Set<CGWindowID> = []
        var accessoryUpdates: [(pid_t, Set<CGWindowID>, Bool)] = []
        for scan in scanResults {
            descriptors.append(contentsOf: scan.windows)
            seenIdentifiers.formUnion(scan.seenIdentifiers)
            if scan.isAccessory {
                accessoryUpdates.append((
                    scan.processIdentifier,
                    scan.appRecordIdentifiers,
                    !scan.windows.isEmpty
                ))
            }
        }

        descriptors.append(contentsOf: WindowDiscoveryWorker.fallbackDescriptors(
            records: records,
            seenIdentifiers: seenIdentifiers,
            appsByPID: appsByPID,
            frontToBackOrder: frontToBackOrder
        ))

        let capturedPreviews: [CGWindowID: CGImageBox]
        if screenCaptureGranted {
            var captureTargets: [(CGWindowID, CGRect)] = []
            var plannedIDs: Set<CGWindowID> = []
            for descriptor in descriptors {
                guard
                    let windowID = descriptor.windowIdentifier,
                    plan.identifiers.contains(windowID),
                    plannedIDs.insert(windowID).inserted
                else {
                    continue
                }
                captureTargets.append((windowID, descriptor.bounds))
            }
            capturedPreviews = await WindowDiscoveryWorker.capturePreviewsInParallel(
                targets: captureTargets,
                bestResolution: processIdentifier == nil
            )
        } else {
            capturedPreviews = [:]
        }

        let recordProcessByWindow = Dictionary(
            uniqueKeysWithValues: records.map { ($0.identifier, $0.processIdentifier) }
        )

        return AsyncDiscoveryOutput(
            descriptors: descriptors,
            currentIdentifiers: currentIdentifiers,
            capturedPreviews: capturedPreviews,
            recordProcessByWindow: recordProcessByWindow,
            accessoryUpdates: accessoryUpdates,
            nextPreviewRefreshCursor: plan.nextCursor,
            screenCaptureGranted: screenCaptureGranted
        )
    }

    private func finalizeDiscovery(
        output: AsyncDiscoveryOutput,
        processIdentifier: pid_t?,
        runningProcessIdentifiers: Set<pid_t>
    ) -> [SwitchableWindow] {
        previewRefreshCursor = output.nextPreviewRefreshCursor
        accessoryWindowScanCache.retain(processIdentifiers: runningProcessIdentifiers)
        for (pid, ids, found) in output.accessoryUpdates {
            accessoryWindowScanCache.recordResult(
                processIdentifier: pid,
                windowIdentifiers: ids,
                foundAccessibilityWindow: found
            )
        }

        if processIdentifier == nil {
            previewCache = previewCache.filter { output.currentIdentifiers.contains($0.key) }
            previewProcessByWindow = previewProcessByWindow.filter {
                output.currentIdentifiers.contains($0.key)
            }
        }

        for (windowID, imageBox) in output.capturedPreviews {
            previewCache[windowID] = NSImage(
                cgImage: imageBox.image,
                size: NSSize(width: imageBox.image.width, height: imageBox.image.height)
            )
            if let pid = output.recordProcessByWindow[windowID] {
                previewProcessByWindow[windowID] = pid
            }
        }

        let windows: [SwitchableWindow] = output.descriptors.compactMap { descriptor in
            let preview = descriptor.windowIdentifier.flatMap { previewCache[$0] }
            guard WindowPresentationFilter.shouldInclude(
                hasPreview: preview != nil,
                screenCaptureGranted: output.screenCaptureGranted
            ) else {
                return nil
            }
            return SwitchableWindow(
                id: descriptor.id,
                processIdentifier: descriptor.processIdentifier,
                windowIdentifier: descriptor.windowIdentifier,
                appName: descriptor.appName,
                appIcon: descriptor.appIcon.image,
                windowTitle: descriptor.windowTitle,
                preview: preview,
                isMinimized: descriptor.isMinimized,
                bounds: descriptor.bounds,
                accessibilityElement: descriptor.accessibilityElement?.element
            )
        }

        let orderByID = Dictionary(
            output.descriptors.map { ($0.id, $0.order) },
            uniquingKeysWith: { min($0, $1) }
        )

        return windows.sorted { lhs, rhs in
            let lhsOrder = orderByID[lhs.id] ?? Int.max
            let rhsOrder = orderByID[rhs.id] ?? Int.max
            if lhsOrder != rhsOrder {
                return lhsOrder < rhsOrder
            }
            if lhs.appName != rhs.appName {
                return lhs.appName.localizedCaseInsensitiveCompare(rhs.appName) == .orderedAscending
            }
            return lhs.windowTitle.localizedCaseInsensitiveCompare(rhs.windowTitle) == .orderedAscending
        }
    }
}
