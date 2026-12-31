import AppCore
import AppKit
import ApplicationServices
import Combine
import CoreGraphics
import Foundation
import ScreenCaptureKit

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
    @Published public var isOnscreen: Bool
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
        isOnscreen: Bool = true,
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
        self.isOnscreen = isOnscreen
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
        if isOnscreen != newer.isOnscreen {
            isOnscreen = newer.isOnscreen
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

public enum PreviewCaptureClock {
    private static let state = PreviewCaptureClockState()

    public static func next() -> UInt64 {
        state.next()
    }
}

private final class PreviewCaptureClockState: @unchecked Sendable {
    private let lock = NSLock()
    private var counter: UInt64 = 0

    func next() -> UInt64 {
        lock.lock()
        counter &+= 1
        let value = counter
        lock.unlock()
        return value
    }
}

public struct CapturedWindowPeek: @unchecked Sendable {
    public let image: CGImage
    public let boundsCG: CGRect
    public let isOnscreen: Bool

    public init(image: CGImage, boundsCG: CGRect, isOnscreen: Bool) {
        self.image = image
        self.boundsCG = boundsCG
        self.isOnscreen = isOnscreen
    }
}

@MainActor
public protocol WindowService: AnyObject {
    func activeWindowIdentifier() -> String?
    func activeWindowIdentifierAsync() async -> String?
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
    func discoverWindowsAsync(
        includeMinimized: Bool,
        processIdentifier: pid_t?,
        refreshPreviews: Bool,
        previewRefreshLimit: Int?,
        priority: TaskPriority,
        maxConcurrentPreviewCaptures: Int
    ) async -> [SwitchableWindow]
    func refreshPreviewsAsync(
        for windows: [SwitchableWindow],
        bestResolution: Bool
    ) async -> [CGWindowID: NSImage]
    func captureFullResolutionPeekAsync(
        for window: SwitchableWindow
    ) async -> CapturedWindowPeek?
    @discardableResult
    func updateCachedPreview(
        _ image: NSImage,
        for windowIdentifier: CGWindowID,
        processIdentifier: pid_t?,
        sequence: UInt64?
    ) -> Bool
    func activate(_ window: SwitchableWindow)
    func quitApplication(owning window: SwitchableWindow)
    func close(_ window: SwitchableWindow)
    func closeAsync(_ window: SwitchableWindow) async -> Bool
    func pruneTerminatedProcess(_ processIdentifier: pid_t)
}

public extension WindowService {
    func activeWindowIdentifierAsync() async -> String? {
        activeWindowIdentifier()
    }

    func discoverWindowsAsync(
        includeMinimized: Bool,
        processIdentifier: pid_t? = nil,
        refreshPreviews: Bool = true,
        previewRefreshLimit: Int? = nil,
        priority: TaskPriority,
        maxConcurrentPreviewCaptures: Int
    ) async -> [SwitchableWindow] {
        await discoverWindowsAsync(
            includeMinimized: includeMinimized,
            processIdentifier: processIdentifier,
            refreshPreviews: refreshPreviews,
            previewRefreshLimit: previewRefreshLimit
        )
    }

    func captureFullResolutionPeekAsync(
        for window: SwitchableWindow
    ) async -> CapturedWindowPeek? {
        nil
    }

    @discardableResult
    func updateCachedPreview(
        _ image: NSImage,
        for windowIdentifier: CGWindowID,
        processIdentifier: pid_t? = nil,
        sequence: UInt64? = nil
    ) -> Bool {
        true
    }

    func closeAsync(_ window: SwitchableWindow) async -> Bool {
        close(window)
        return true
    }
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
    let isOnscreen: Bool
    let bounds: CGRect
    let accessibilityElement: AXElementBox?
    let order: Int
}

private struct PerAppScanResult: Sendable {
    let processIdentifier: pid_t
    let isAccessory: Bool
    let axSucceeded: Bool
    let appRecordIdentifiers: Set<CGWindowID>
    let windows: [DiscoveredWindowDescriptor]
    let seenIdentifiers: Set<CGWindowID>
    let excludedIdentifiers: Set<CGWindowID>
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
        var rawWindowsValue: CFTypeRef?
        let copyError = AXUIElementCopyAttributeValue(
            applicationElement,
            kAXWindowsAttribute as CFString,
            &rawWindowsValue
        )
        var scanReliable = copyError == .success
        let accessibilityWindows = (rawWindowsValue as? [AXUIElement]) ?? []

        struct CandidateWindow {
            let index: Int
            let element: AXUIElement
            let attributes: BatchedWindowAttributes
            let explicitIdentifier: CGWindowID?
        }

        // Pass 1: Read attributes and reserve ALL explicit WindowServer IDs (including
        // intentionally excluded minimized windows) before doing any fuzzy matching.
        // That guarantees fuzzy matching can never claim an ID owned by a later AX window,
        // and duplicate AX windows from macOS never produce duplicate identifiers.
        var explicitCandidates: [CandidateWindow] = []
        var fuzzyCandidates: [CandidateWindow] = []
        var seenIdentifiers: Set<CGWindowID> = []
        var excludedIdentifiers: Set<CGWindowID> = []

        for (index, element) in accessibilityWindows.enumerated() {
            if Task.isCancelled {
                scanReliable = false
                break
            }
            AXUIElementSetMessagingTimeout(element, axMessagingTimeoutSeconds)
            let attributes: BatchedWindowAttributes
            switch copyWindowAttributes(element) {
            case let .standard(parsed):
                attributes = parsed
            case .nonStandard:
                continue
            case .ipcFailure:
                scanReliable = false
                continue
            }

            let explicitIdentifier = windowIdentifier(for: element)
            guard includeMinimized || !attributes.isMinimized else {
                // Do not permanently cache an accessory app as having no windows
                // when it actually has minimized windows that were filtered out.
                scanReliable = false
                if let explicitIdentifier {
                    excludedIdentifiers.insert(explicitIdentifier)
                }
                continue
            }

            guard AccessibilityWindowLiveness.shouldInclude(
                explicitIdentifier: explicitIdentifier,
                currentWindowServerIdentifiers: currentIdentifiers
            ) else {
                continue
            }

            let candidate = CandidateWindow(
                index: index,
                element: element,
                attributes: attributes,
                explicitIdentifier: explicitIdentifier
            )
            if let explicitIdentifier {
                if seenIdentifiers.insert(explicitIdentifier).inserted {
                    explicitCandidates.append(candidate)
                }
            } else {
                fuzzyCandidates.append(candidate)
            }
        }

        var appWindows: [DiscoveredWindowDescriptor] = []
        var emittedDescriptorIDs: Set<String> = []
        let appRecords = records.filter { $0.processIdentifier == app.processIdentifier }

        for candidate in explicitCandidates {
            guard let explicitIdentifier = candidate.explicitIdentifier else { continue }
            let explicitRecord = recordsByIdentifier[explicitIdentifier]
            let position = candidate.attributes.position ?? explicitRecord?.bounds.origin ?? .zero
            let size = candidate.attributes.size ?? explicitRecord?.bounds.size ?? .zero
            guard size.width >= 120, size.height >= 80 else { continue }

            let descriptorID = "\(app.processIdentifier)-\(explicitIdentifier)"
            guard emittedDescriptorIDs.insert(descriptorID).inserted else { continue }

            let accessibilityBounds = CGRect(origin: position, size: size)
            appWindows.append(
                DiscoveredWindowDescriptor(
                    id: descriptorID,
                    processIdentifier: app.processIdentifier,
                    windowIdentifier: explicitIdentifier,
                    appName: app.localizedName,
                    appIcon: app.icon,
                    windowTitle: candidate.attributes.title.isEmpty
                        ? explicitRecord?.title ?? ""
                        : candidate.attributes.title,
                    isMinimized: candidate.attributes.isMinimized,
                    isOnscreen: explicitRecord?.isOnscreen ?? !candidate.attributes.isMinimized,
                    bounds: explicitRecord?.bounds ?? accessibilityBounds,
                    accessibilityElement: AXElementBox(element: candidate.element),
                    order: frontToBackOrder[explicitIdentifier] ?? Int.max
                )
            )
        }

        // Pass 2: Fuzzy-match AX windows without an explicit WindowServer ID against
        // remaining unclaimed records.
        for candidate in fuzzyCandidates {
            guard !Task.isCancelled else { break }
            let position = candidate.attributes.position ?? .zero
            let size = candidate.attributes.size ?? .zero
            guard size.width >= 120, size.height >= 80 else { continue }

            let accessibilityBounds = CGRect(origin: position, size: size)
            let unmatchedRecords = appRecords.filter {
                !seenIdentifiers.contains($0.identifier)
                    && !excludedIdentifiers.contains($0.identifier)
            }
            let descriptor = WindowMatchDescriptor(
                processIdentifier: app.processIdentifier,
                title: candidate.attributes.title,
                bounds: accessibilityBounds
            )
            let matchedRecord = WindowRecordMatcher.bestMatchIndex(
                for: descriptor,
                in: unmatchedRecords.map(\.matchDescriptor)
            ).map { unmatchedRecords[$0] }

            let identifier = matchedRecord?.identifier
            if let identifier {
                guard seenIdentifiers.insert(identifier).inserted else { continue }
            }

            let descriptorID = identifier.map { "\(app.processIdentifier)-\($0)" }
                ?? "\(app.processIdentifier)-ax-\(candidate.index)-\(candidate.attributes.title)"
            guard emittedDescriptorIDs.insert(descriptorID).inserted else { continue }

            appWindows.append(
                DiscoveredWindowDescriptor(
                    id: descriptorID,
                    processIdentifier: app.processIdentifier,
                    windowIdentifier: identifier,
                    appName: app.localizedName,
                    appIcon: app.icon,
                    windowTitle: candidate.attributes.title.isEmpty
                        ? matchedRecord?.title ?? ""
                        : candidate.attributes.title,
                    isMinimized: candidate.attributes.isMinimized,
                    isOnscreen: matchedRecord?.isOnscreen ?? !candidate.attributes.isMinimized,
                    bounds: matchedRecord?.bounds ?? accessibilityBounds,
                    accessibilityElement: AXElementBox(element: candidate.element),
                    order: identifier.flatMap { frontToBackOrder[$0] } ?? Int.max
                )
            )
        }

        return PerAppScanResult(
            processIdentifier: app.processIdentifier,
            isAccessory: app.kind == .accessory,
            axSucceeded: scanReliable,
            appRecordIdentifiers: appRecordIdentifiers,
            windows: appWindows,
            seenIdentifiers: seenIdentifiers,
            excludedIdentifiers: excludedIdentifiers
        )
    }

    static func fallbackDescriptors(
        records: [CGWindowRecord],
        seenIdentifiers: Set<CGWindowID>,
        excludedIdentifiers: Set<CGWindowID>,
        appsByPID: [pid_t: RunningAppSnapshot],
        frontToBackOrder: [CGWindowID: Int]
    ) -> [DiscoveredWindowDescriptor] {
        var result: [DiscoveredWindowDescriptor] = []
        for record in records where
            !seenIdentifiers.contains(record.identifier)
                && !excludedIdentifiers.contains(record.identifier)
        {
            guard !Task.isCancelled else { break }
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
                    isOnscreen: record.isOnscreen,
                    bounds: record.bounds,
                    accessibilityElement: nil,
                    order: frontToBackOrder[record.identifier] ?? Int.max
                )
            )
        }
        return result
    }

    static func deduplicate(_ descriptors: [DiscoveredWindowDescriptor]) -> [DiscoveredWindowDescriptor] {
        var seenIDs: Set<String> = []
        var seenWindowIDs: Set<CGWindowID> = []
        var unique: [DiscoveredWindowDescriptor] = []
        unique.reserveCapacity(descriptors.count)

        for descriptor in descriptors {
            guard seenIDs.insert(descriptor.id).inserted else { continue }
            if let windowID = descriptor.windowIdentifier {
                guard seenWindowIDs.insert(windowID).inserted else { continue }
            }
            unique.append(descriptor)
        }
        return unique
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
        bestResolution: Bool,
        priority: TaskPriority = .userInitiated,
        maxConcurrency: Int = maxConcurrentPreviewCaptures
    ) async -> [CGWindowID: CGImageBox] {
        guard !targets.isEmpty else { return [:] }

        let concurrencyLimit = max(1, maxConcurrency)
        return await withTaskGroup(
            of: (CGWindowID, CGImageBox)?.self,
            returning: [CGWindowID: CGImageBox].self
        ) { group in
            var captured: [CGWindowID: CGImageBox] = [:]
            captured.reserveCapacity(targets.count)
            var nextIndex = 0
            let initialBatch = min(concurrencyLimit, targets.count)

            for _ in 0..<initialBatch {
                let (windowID, bounds) = targets[nextIndex]
                nextIndex += 1
                group.addTask(priority: priority) {
                    guard !Task.isCancelled else { return nil }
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
                if !Task.isCancelled, nextIndex < targets.count {
                    let (windowID, bounds) = targets[nextIndex]
                    nextIndex += 1
                    group.addTask(priority: priority) {
                        guard !Task.isCancelled else { return nil }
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

    private enum WindowAttributeReadResult {
        case standard(BatchedWindowAttributes)
        case nonStandard
        case ipcFailure
    }

    private static func isFatalAXAttributeError(_ value: AnyObject) -> Bool {
        guard CFGetTypeID(value) == AXValueGetTypeID() else { return false }
        let axValue = value as! AXValue
        guard AXValueGetType(axValue) == .axError else { return false }
        var axError = AXError.success
        guard AXValueGetValue(axValue, .axError, &axError) else { return true }
        return axError != .success && axError != .attributeUnsupported && axError != .noValue
    }

    private static func copyWindowAttributes(_ element: AXUIElement) -> WindowAttributeReadResult {
        var rawValues: CFArray?
        let result = AXUIElementCopyMultipleAttributeValues(
            element,
            batchedWindowAttributes as CFArray,
            AXCopyMultipleAttributeOptions(rawValue: 0),
            &rawValues
        )
        guard result == .success, let values = rawValues as? [AnyObject], values.count == 6 else {
            return .ipcFailure
        }

        // AXUIElementCopyMultipleAttributeValues can return .success while embedding
        // per-attribute AXError values (e.g., .cannotComplete on a busy app).
        if isFatalAXAttributeError(values[0]) || isFatalAXAttributeError(values[1]) {
            return .ipcFailure
        }

        guard let role = values[0] as? String, role == (kAXWindowRole as String) else {
            return .nonStandard
        }
        let subrole = values[1] as? String
        let isStandard = subrole == nil
            || subrole == (kAXStandardWindowSubrole as String)
            || subrole == (kAXDialogSubrole as String)
        guard isStandard else {
            return .nonStandard
        }

        let isMinimized = (values[2] as? Bool) ?? false
        let title = (values[3] as? String) ?? ""
        let position = extractPoint(values[4])
        let size = extractSize(values[5])
        return .standard(
            BatchedWindowAttributes(
                isStandardWindow: true,
                isMinimized: isMinimized,
                title: title,
                position: position,
                size: size
            )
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

    private static let maximumPreviewCacheEntries = 64

    private var previewCache: [CGWindowID: NSImage] = [:]
    private var previewProcessByWindow: [CGWindowID: pid_t] = [:]
    private var previewSequenceByWindow: [CGWindowID: UInt64] = [:]
    private var previewOrder: [CGWindowID] = []
    private var terminatedProcesses: Set<pid_t> = []
    private var iconCache: [pid_t: NSImage] = [:]
    private var accessoryWindowScanCache = AccessoryWindowScanCache()
    private var previewRefreshCursor = 0
    private var activationGeneration: UInt64 = 0
    private var activationTask: Task<Void, Never>?

    public init() {}

    public func activeWindowIdentifier() -> String? {
        guard
            let application = NSWorkspace.shared.frontmostApplication,
            application.processIdentifier != ProcessInfo.processInfo.processIdentifier
        else {
            return nil
        }

        return Self.resolveActiveWindowIdentifier(
            processIdentifier: application.processIdentifier
        )
    }

    public func activeWindowIdentifierAsync() async -> String? {
        guard
            let application = NSWorkspace.shared.frontmostApplication,
            application.processIdentifier != ProcessInfo.processInfo.processIdentifier
        else {
            return nil
        }

        let pid = application.processIdentifier
        return await Task.detached(priority: .utility) {
            Self.resolveActiveWindowIdentifier(processIdentifier: pid)
        }.value
    }

    private nonisolated static func resolveActiveWindowIdentifier(
        processIdentifier: pid_t
    ) -> String? {
        let applicationElement = AXUIElementCreateApplication(processIdentifier)
        AXUIElementSetMessagingTimeout(applicationElement, 0.1)
        if
            let focusedWindow = WindowDiscoveryWorker.copyAttribute(
                applicationElement,
                attribute: kAXFocusedWindowAttribute as CFString,
                as: AXUIElement.self
            )
        {
            AXUIElementSetMessagingTimeout(focusedWindow, 0.1)
            if let identifier = WindowDiscoveryWorker.windowIdentifier(for: focusedWindow) {
                return "\(processIdentifier)-\(identifier)"
            }
        }

        return WindowDiscoveryWorker.coreGraphicsWindowRecords().first {
            $0.processIdentifier == processIdentifier
        }.map {
            "\(processIdentifier)-\($0.identifier)"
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
            AXUIElementSetMessagingTimeout(focusedWindow, 0.1)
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
        let (appSnapshots, allRunningPIDs) = snapshotRunningApplications(
            processIdentifier: processIdentifier
        )
        let initialPreviewSnapshot = previewCache
        let cachedPreviewIdentifiers = Set(initialPreviewSnapshot.keys)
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
            runningProcessIdentifiers: allRunningPIDs,
            initialPreviewSnapshot: initialPreviewSnapshot
        )
    }

    public func discoverWindowsAsync(
        includeMinimized: Bool,
        processIdentifier: pid_t? = nil,
        refreshPreviews: Bool = true,
        previewRefreshLimit: Int? = nil
    ) async -> [SwitchableWindow] {
        await discoverWindowsAsync(
            includeMinimized: includeMinimized,
            processIdentifier: processIdentifier,
            refreshPreviews: refreshPreviews,
            previewRefreshLimit: previewRefreshLimit,
            priority: .userInitiated,
            maxConcurrentPreviewCaptures: 6
        )
    }

    public func discoverWindowsAsync(
        includeMinimized: Bool,
        processIdentifier: pid_t? = nil,
        refreshPreviews: Bool = true,
        previewRefreshLimit: Int? = nil,
        priority: TaskPriority,
        maxConcurrentPreviewCaptures: Int
    ) async -> [SwitchableWindow] {
        let (appSnapshots, allRunningPIDs) = snapshotRunningApplications(
            processIdentifier: processIdentifier
        )
        let initialPreviewSnapshot = previewCache
        let cachedPreviewIdentifiers = Set(initialPreviewSnapshot.keys)
        let screenCaptureGranted = CGPreflightScreenCaptureAccess()
        let scanCacheSnapshot = accessoryWindowScanCache
        let cursorSnapshot = previewRefreshCursor
        let captureSequence = PreviewCaptureClock.next()

        let output = await Task.detached(priority: priority) {
            await Self.performDiscoveryAsync(
                appSnapshots: appSnapshots,
                includeMinimized: includeMinimized,
                processIdentifier: processIdentifier,
                refreshPreviews: refreshPreviews,
                previewRefreshLimit: previewRefreshLimit,
                cachedPreviewIdentifiers: cachedPreviewIdentifiers,
                scanCacheSnapshot: scanCacheSnapshot,
                cursorSnapshot: cursorSnapshot,
                screenCaptureGranted: screenCaptureGranted,
                priority: priority,
                maxConcurrentPreviewCaptures: maxConcurrentPreviewCaptures
            )
        }.value

        guard !Task.isCancelled else { return [] }

        return finalizeDiscovery(
            output: output,
            processIdentifier: processIdentifier,
            runningProcessIdentifiers: allRunningPIDs,
            captureSequence: captureSequence,
            initialPreviewSnapshot: initialPreviewSnapshot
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
            windows.compactMap { window -> (CGWindowID, pid_t)? in
                guard let id = window.windowIdentifier else { return nil }
                return (id, window.processIdentifier)
            },
            uniquingKeysWith: { first, _ in first }
        )
        let captureSequence = PreviewCaptureClock.next()

        let captured = await Task.detached(priority: .userInitiated) {
            await WindowDiscoveryWorker.capturePreviewsInParallel(
                targets: targets,
                bestResolution: bestResolution
            )
        }.value

        guard !Task.isCancelled else { return [:] }

        var images: [CGWindowID: NSImage] = [:]
        images.reserveCapacity(captured.count)
        for (windowID, imageBox) in captured {
            let pid = processByWindow[windowID]
            if let pid, terminatedProcesses.contains(pid) {
                continue
            }
            let nsImage = NSImage(
                cgImage: imageBox.image,
                size: NSSize(width: imageBox.image.width, height: imageBox.image.height)
            )
            let accepted = storePreview(
                nsImage,
                for: windowID,
                processIdentifier: pid,
                sequence: captureSequence
            )
            if accepted {
                images[windowID] = nsImage
            } else if let newer = previewCache[windowID] {
                images[windowID] = newer
            }
        }
        return images
    }

    public func captureFullResolutionPeekAsync(
        for window: SwitchableWindow
    ) async -> CapturedWindowPeek? {
        guard
            CGPreflightScreenCaptureAccess(),
            let windowID = window.windowIdentifier
        else {
            return nil
        }

        let fallbackBounds = window.bounds
        let fallbackOnscreen = window.isOnscreen && !window.isMinimized

        return await Task.detached(priority: .userInitiated) {
            guard !Task.isCancelled else { return nil }

            let liveInfo = CGWindowListCopyWindowInfo(.optionIncludingWindow, windowID)
                as? [[String: Any]]
            guard let info = liveInfo?.first else {
                return nil
            }

            let liveBounds: CGRect
            if
                let rawBounds = info[kCGWindowBounds as String],
                let parsed = CGRect(dictionaryRepresentation: rawBounds as! CFDictionary),
                parsed.width >= 1,
                parsed.height >= 1
            {
                liveBounds = parsed
            } else {
                liveBounds = fallbackBounds
            }
            let liveIsOnscreen = (info[kCGWindowIsOnscreen as String] as? Bool) ?? fallbackOnscreen

            if let cgImage = CGWindowListCreateImage(
                .null,
                .optionIncludingWindow,
                windowID,
                [.boundsIgnoreFraming, .bestResolution]
            ) {
                return CapturedWindowPeek(
                    image: cgImage,
                    boundsCG: liveBounds,
                    isOnscreen: liveIsOnscreen
                )
            }

            if #available(macOS 14.0, *) {
                guard !Task.isCancelled else { return nil }
                if let content = try? await SCShareableContent.excludingDesktopWindows(
                    false,
                    onScreenWindowsOnly: false
                ), let scWindow = content.windows.first(where: { $0.windowID == windowID }) {
                    let filter = SCContentFilter(desktopIndependentWindow: scWindow)
                    let config = SCStreamConfiguration()
                    config.scalesToFit = true
                    config.showsCursor = false
                    config.ignoreShadowsSingleWindow = true
                    if let cgImage = try? await SCScreenshotManager.captureImage(
                        contentFilter: filter,
                        configuration: config
                    ) {
                        return CapturedWindowPeek(
                            image: cgImage,
                            boundsCG: scWindow.frame.width > 0 ? scWindow.frame : liveBounds,
                            isOnscreen: liveIsOnscreen
                        )
                    }
                }
            }

            return nil
        }.value
    }

    @discardableResult
    public func updateCachedPreview(
        _ image: NSImage,
        for windowIdentifier: CGWindowID,
        processIdentifier: pid_t? = nil,
        sequence: UInt64? = nil
    ) -> Bool {
        let resolvedPID = processIdentifier ?? previewProcessByWindow[windowIdentifier]
        if let resolvedPID {
            if terminatedProcesses.contains(resolvedPID) {
                return false
            }
            if
                let runningApp = NSRunningApplication(processIdentifier: resolvedPID),
                runningApp.isTerminated
            {
                return false
            }
        }
        let effectiveSequence = sequence ?? PreviewCaptureClock.next()
        return storePreview(
            image,
            for: windowIdentifier,
            processIdentifier: resolvedPID,
            sequence: effectiveSequence
        )
    }

    public func activate(_ window: SwitchableWindow) {
        activationGeneration &+= 1
        let expectedGeneration = activationGeneration
        activationTask?.cancel()
        activationTask = nil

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
                // run off MainActor and verify generation + frontmost app before raising
                // so a slow resolution never steals focus after a subsequent switch.
                let pid = window.processIdentifier
                activationTask = Task { @MainActor [weak self, weak window] in
                    let resolvedBox = await Task.detached(priority: .userInitiated) {
                        AccessibilityWindowResolver.resolve(
                            processIdentifier: pid,
                            windowIdentifier: windowIdentifier
                        ).map(AXElementBox.init(element:))
                    }.value
                    guard
                        let self,
                        !Task.isCancelled,
                        self.activationGeneration == expectedGeneration,
                        let resolved = resolvedBox?.element
                    else {
                        return
                    }
                    window?.accessibilityElement = resolved
                    if NSWorkspace.shared.frontmostApplication?.processIdentifier == pid {
                        AXUIElementSetMessagingTimeout(resolved, 0.1)
                        AXUIElementPerformAction(resolved, kAXRaiseAction as CFString)
                    }
                }
            }
            return
        }

        if window.accessibilityElement != nil {
            focusAndRaise(window)
            application.activate(options: [.activateAllWindows, .activateIgnoringOtherApps])
            return
        }

        application.activate(options: [.activateIgnoringOtherApps])
        if let windowIdentifier = window.windowIdentifier {
            let pid = window.processIdentifier
            activationTask = Task { @MainActor [weak self, weak window] in
                let resolvedBox = await Task.detached(priority: .userInitiated) {
                    AccessibilityWindowResolver.resolve(
                        processIdentifier: pid,
                        windowIdentifier: windowIdentifier
                    ).map(AXElementBox.init(element:))
                }.value
                guard
                    let self,
                    !Task.isCancelled,
                    self.activationGeneration == expectedGeneration,
                    let resolved = resolvedBox?.element
                else {
                    return
                }
                window?.accessibilityElement = resolved
                if let window {
                    self.focusAndRaise(window)
                }
            }
        }
    }

    public func quitApplication(owning window: SwitchableWindow) {
        NSRunningApplication(processIdentifier: window.processIdentifier)?.terminate()
    }

    public func close(_ window: SwitchableWindow) {
        Task { @MainActor [weak self] in
            _ = await self?.closeAsync(window)
        }
    }

    public func closeAsync(_ window: SwitchableWindow) async -> Bool {
        let elementBox = window.accessibilityElement.map(AXElementBox.init(element:))
        let pid = window.processIdentifier
        let windowIdentifier = window.windowIdentifier

        return await Task.detached(priority: .userInitiated) {
            let targetElement: AXUIElement?
            if let existing = elementBox?.element {
                targetElement = existing
            } else if let windowIdentifier {
                targetElement = AccessibilityWindowResolver.resolve(
                    processIdentifier: pid,
                    windowIdentifier: windowIdentifier
                )
            } else {
                targetElement = nil
            }
            guard let targetElement else { return false }
            AXUIElementSetMessagingTimeout(targetElement, 0.1)
            guard let closeButton = WindowDiscoveryWorker.copyAttribute(
                targetElement,
                attribute: kAXCloseButtonAttribute as CFString,
                as: AXUIElement.self
            ) else {
                return false
            }
            AXUIElementSetMessagingTimeout(closeButton, 0.1)
            return AXUIElementPerformAction(closeButton, kAXPressAction as CFString) == .success
        }.value
    }

    public func pruneTerminatedProcess(_ processIdentifier: pid_t) {
        terminatedProcesses.insert(processIdentifier)
        iconCache.removeValue(forKey: processIdentifier)
        let deadWindowIDs = previewProcessByWindow.compactMap {
            $0.value == processIdentifier ? $0.key : nil
        }
        for windowID in deadWindowIDs {
            removeCachedPreview(for: windowID)
        }
    }

    @discardableResult
    private func storePreview(
        _ image: NSImage,
        for windowID: CGWindowID,
        processIdentifier: pid_t?,
        sequence: UInt64
    ) -> Bool {
        if let existingSequence = previewSequenceByWindow[windowID], sequence < existingSequence {
            return false
        }
        previewCache[windowID] = image
        previewSequenceByWindow[windowID] = sequence
        if let processIdentifier {
            previewProcessByWindow[windowID] = processIdentifier
        }
        if let index = previewOrder.firstIndex(of: windowID) {
            previewOrder.remove(at: index)
        }
        previewOrder.append(windowID)
        while previewCache.count > Self.maximumPreviewCacheEntries, !previewOrder.isEmpty {
            let evicted = previewOrder.removeFirst()
            if evicted != windowID {
                previewCache.removeValue(forKey: evicted)
                previewProcessByWindow.removeValue(forKey: evicted)
                previewSequenceByWindow.removeValue(forKey: evicted)
            }
        }
        return true
    }

    private func removeCachedPreview(for windowID: CGWindowID) {
        previewCache.removeValue(forKey: windowID)
        previewProcessByWindow.removeValue(forKey: windowID)
        previewSequenceByWindow.removeValue(forKey: windowID)
        if let index = previewOrder.firstIndex(of: windowID) {
            previewOrder.remove(at: index)
        }
    }

    private func focusAndRaise(_ window: SwitchableWindow) {
        guard let element = window.accessibilityElement else { return }

        AXUIElementSetMessagingTimeout(element, 0.1)
        unminimize(window)
        AXUIElementSetAttributeValue(
            element,
            kAXMainAttribute as CFString,
            kCFBooleanTrue
        )

        let applicationElement = AXUIElementCreateApplication(window.processIdentifier)
        AXUIElementSetMessagingTimeout(applicationElement, 0.1)
        AXUIElementSetAttributeValue(
            applicationElement,
            kAXFocusedWindowAttribute as CFString,
            element
        )
        AXUIElementPerformAction(element, kAXRaiseAction as CFString)
    }

    private func unminimize(_ window: SwitchableWindow) {
        guard let element = window.accessibilityElement else { return }
        AXUIElementSetMessagingTimeout(element, 0.1)
        AXUIElementSetAttributeValue(
            element,
            kAXMinimizedAttribute as CFString,
            kCFBooleanFalse
        )
    }

    private func raise(_ window: SwitchableWindow) {
        guard let element = window.accessibilityElement else { return }
        AXUIElementSetMessagingTimeout(element, 0.1)
        AXUIElementPerformAction(element, kAXRaiseAction as CFString)
    }

    private func snapshotRunningApplications(
        processIdentifier: pid_t?
    ) -> (snapshots: [RunningAppSnapshot], allProcessIdentifiers: Set<pid_t>) {
        let currentPID = ProcessInfo.processInfo.processIdentifier
        let runningApps = NSWorkspace.shared.runningApplications
        var allPIDs: Set<pid_t> = []
        allPIDs.reserveCapacity(runningApps.count)
        var snapshots: [RunningAppSnapshot] = []

        for app in runningApps {
            let pid = app.processIdentifier
            allPIDs.insert(pid)
            if let processIdentifier, pid != processIdentifier {
                continue
            }

            let kind = applicationKind(for: app.activationPolicy)
            let isCurrent = pid == currentPID
            let bundleIdentifier = app.bundleIdentifier
            // Skip ineligible background daemons before touching app.icon so login
            // and Dock hover never load dozens of unused icons on the main thread.
            guard WindowApplicationEligibility.shouldInclude(
                isCurrentApplication: isCurrent,
                isTerminated: app.isTerminated,
                kind: kind,
                ownsWindowServerRecord: true,
                bundleIdentifier: bundleIdentifier
            ) else {
                continue
            }

            let icon: NSImage
            if let cachedIcon = iconCache[pid] {
                icon = cachedIcon
            } else {
                let resolved = app.icon ?? Self.cachedFallbackAppIcon
                iconCache[pid] = resolved
                icon = resolved
            }

            snapshots.append(
                RunningAppSnapshot(
                    processIdentifier: pid,
                    localizedName: app.localizedName ?? "Application",
                    kind: kind,
                    bundleIdentifier: bundleIdentifier,
                    isTerminated: app.isTerminated,
                    isCurrentApplication: isCurrent,
                    icon: NSImageBox(image: icon)
                )
            )
        }

        return (snapshots, allPIDs)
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
        let recordsByIdentifier = Dictionary(
            records.map { ($0.identifier, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        let frontToBackOrder = Dictionary(
            records.map { ($0.identifier, $0.order) },
            uniquingKeysWith: { min($0, $1) }
        )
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
        var excludedIdentifiers: Set<CGWindowID> = []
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
            excludedIdentifiers.formUnion(scan.excludedIdentifiers)
            if scan.isAccessory, scan.axSucceeded {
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
            excludedIdentifiers: excludedIdentifiers,
            appsByPID: appsByPID,
            frontToBackOrder: frontToBackOrder
        ))
        descriptors = WindowDiscoveryWorker.deduplicate(descriptors)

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
            records.map { ($0.identifier, $0.processIdentifier) },
            uniquingKeysWith: { first, _ in first }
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
        screenCaptureGranted: Bool,
        priority: TaskPriority,
        maxConcurrentPreviewCaptures: Int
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
        let recordsByIdentifier = Dictionary(
            records.map { ($0.identifier, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        let frontToBackOrder = Dictionary(
            records.map { ($0.identifier, $0.order) },
            uniquingKeysWith: { min($0, $1) }
        )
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
                group.addTask(priority: priority) {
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
        var excludedIdentifiers: Set<CGWindowID> = []
        var accessoryUpdates: [(pid_t, Set<CGWindowID>, Bool)] = []
        for scan in scanResults {
            descriptors.append(contentsOf: scan.windows)
            seenIdentifiers.formUnion(scan.seenIdentifiers)
            excludedIdentifiers.formUnion(scan.excludedIdentifiers)
            if scan.isAccessory, scan.axSucceeded {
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
            excludedIdentifiers: excludedIdentifiers,
            appsByPID: appsByPID,
            frontToBackOrder: frontToBackOrder
        ))
        descriptors = WindowDiscoveryWorker.deduplicate(descriptors)

        let capturedPreviews: [CGWindowID: CGImageBox]
        if screenCaptureGranted, !Task.isCancelled {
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
                bestResolution: processIdentifier == nil,
                priority: priority,
                maxConcurrency: maxConcurrentPreviewCaptures
            )
        } else {
            capturedPreviews = [:]
        }

        let recordProcessByWindow = Dictionary(
            records.map { ($0.identifier, $0.processIdentifier) },
            uniquingKeysWith: { first, _ in first }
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
        runningProcessIdentifiers: Set<pid_t>,
        captureSequence: UInt64? = nil,
        initialPreviewSnapshot: [CGWindowID: NSImage] = [:]
    ) -> [SwitchableWindow] {
        // Validate against live running applications NOW (not the pre-async snapshot)
        // so processes that terminated while async discovery was in flight are never
        // resurrected into the cache or window list.
        let liveRunningPIDs = Set(
            NSWorkspace.shared.runningApplications
                .filter { !$0.isTerminated }
                .map(\.processIdentifier)
        )
        terminatedProcesses = terminatedProcesses.filter { !liveRunningPIDs.contains($0) }
        previewRefreshCursor = output.nextPreviewRefreshCursor
        accessoryWindowScanCache.retain(processIdentifiers: liveRunningPIDs)
        for (pid, ids, found) in output.accessoryUpdates where liveRunningPIDs.contains(pid) {
            accessoryWindowScanCache.recordResult(
                processIdentifier: pid,
                windowIdentifiers: ids,
                foundAccessibilityWindow: found
            )
        }

        if let processIdentifier {
            // Prune closed windows belonging to the scanned PID so Dock-only usage
            // never leaks obsolete preview bitmaps.
            let staleIDs = previewProcessByWindow.compactMap { windowID, ownerPID in
                ownerPID == processIdentifier && !output.currentIdentifiers.contains(windowID)
                    ? windowID
                    : nil
            }
            for staleID in staleIDs {
                removeCachedPreview(for: staleID)
            }
        } else {
            let staleIDs = previewCache.keys.filter { !output.currentIdentifiers.contains($0) }
            for staleID in staleIDs {
                removeCachedPreview(for: staleID)
            }
            iconCache = iconCache.filter { liveRunningPIDs.contains($0.key) }
        }

        let sequence = captureSequence ?? PreviewCaptureClock.next()

        // Retain images that existed when capture planning started, merged with
        // newer cache entries, so concurrent eviction above 64 windows never drops
        // valid windows from the returned list.
        var discoveryImages = initialPreviewSnapshot
            .filter { output.currentIdentifiers.contains($0.key) }
            .merging(previewCache) { _, current in current }
        for (windowID, imageBox) in output.capturedPreviews {
            let ownerPID = output.recordProcessByWindow[windowID]
            if let ownerPID, !liveRunningPIDs.contains(ownerPID) || terminatedProcesses.contains(ownerPID) {
                continue
            }
            let image = NSImage(
                cgImage: imageBox.image,
                size: NSSize(width: imageBox.image.width, height: imageBox.image.height)
            )
            let accepted = storePreview(
                image,
                for: windowID,
                processIdentifier: ownerPID,
                sequence: sequence
            )
            if accepted {
                discoveryImages[windowID] = image
            } else if let newer = previewCache[windowID] {
                discoveryImages[windowID] = newer
            }
        }

        let windows: [SwitchableWindow] = output.descriptors.compactMap { descriptor in
            guard
                liveRunningPIDs.contains(descriptor.processIdentifier),
                !terminatedProcesses.contains(descriptor.processIdentifier)
            else {
                return nil
            }
            let preview = descriptor.windowIdentifier.flatMap { discoveryImages[$0] }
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
                isOnscreen: descriptor.isOnscreen,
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
