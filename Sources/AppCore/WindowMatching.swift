import CoreGraphics
import Foundation

public struct WindowMatchDescriptor: Equatable, Sendable {
    public let processIdentifier: Int32
    public let title: String
    public let bounds: CGRect
    public let isOnscreen: Bool

    public init(
        processIdentifier: Int32,
        title: String,
        bounds: CGRect,
        isOnscreen: Bool = true
    ) {
        self.processIdentifier = processIdentifier
        self.title = title
        self.bounds = bounds
        self.isOnscreen = isOnscreen
    }
}

public enum WindowRecordMatcher {
    public static func bestMatchIndex(
        for accessibilityWindow: WindowMatchDescriptor,
        in windowServerRecords: [WindowMatchDescriptor]
    ) -> Int? {
        let normalizedTitle = normalize(accessibilityWindow.title)

        return windowServerRecords.enumerated()
            .filter { _, candidate in
                guard candidate.processIdentifier == accessibilityWindow.processIdentifier else {
                    return false
                }

                let candidateTitle = normalize(candidate.title)
                return normalizedTitle.isEmpty
                    || candidateTitle.isEmpty
                    || candidateTitle == normalizedTitle
                    || normalizedTitle.contains(candidateTitle)
                    || candidateTitle.contains(normalizedTitle)
            }
            .min { lhs, rhs in
                score(
                    accessibilityWindow: accessibilityWindow,
                    candidate: lhs.element,
                    normalizedTitle: normalizedTitle
                ) < score(
                    accessibilityWindow: accessibilityWindow,
                    candidate: rhs.element,
                    normalizedTitle: normalizedTitle
                )
            }?
            .offset
    }

    private static func score(
        accessibilityWindow: WindowMatchDescriptor,
        candidate: WindowMatchDescriptor,
        normalizedTitle: String
    ) -> CGFloat {
        let candidateTitle = normalize(candidate.title)
        let titlePenalty: CGFloat
        if normalizedTitle == candidateTitle {
            titlePenalty = 0
        } else if
            normalizedTitle.contains(candidateTitle)
                || candidateTitle.contains(normalizedTitle)
        {
            titlePenalty = 1_000
        } else {
            titlePenalty = 10_000
        }
        let onscreenPenalty: CGFloat = candidate.isOnscreen ? 0 : 100_000
        let sizeDifference =
            abs(accessibilityWindow.bounds.width - candidate.bounds.width)
            + abs(accessibilityWindow.bounds.height - candidate.bounds.height)
        let positionDifference =
            abs(accessibilityWindow.bounds.minX - candidate.bounds.minX)
            + abs(accessibilityWindow.bounds.minY - candidate.bounds.minY)
        return onscreenPenalty + titlePenalty + sizeDifference + positionDifference * 0.25
    }

    private static func normalize(_ title: String) -> String {
        title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }
}

public struct IdentifiedWindowMatchDescriptor: Equatable, Sendable {
    public let identifier: String
    public let descriptor: WindowMatchDescriptor

    public init(identifier: String, descriptor: WindowMatchDescriptor) {
        self.identifier = identifier
        self.descriptor = descriptor
    }
}

public enum FocusedWindowMatcher {
    public static func identifier(
        explicitIdentifier: String?,
        focusedWindow: WindowMatchDescriptor,
        candidates: [IdentifiedWindowMatchDescriptor]
    ) -> String? {
        if
            let explicitIdentifier,
            candidates.contains(where: { $0.identifier == explicitIdentifier })
        {
            return explicitIdentifier
        }

        return WindowRecordMatcher.bestMatchIndex(
            for: focusedWindow,
            in: candidates.map(\.descriptor)
        ).map { candidates[$0].identifier }
    }
}

public enum PointerDisplaySelection {
    public static func index(
        at pointerLocation: CGPoint,
        displayFrames: [CGRect]
    ) -> Int? {
        displayFrames.firstIndex {
            $0.contains(pointerLocation)
        }
    }
}

public enum InitialWindowSelection {
    public static func index(windowCount: Int, movingForward: Bool) -> Int {
        guard windowCount > 1 else { return 0 }
        return movingForward ? 1 : windowCount - 1
    }
}

public struct WindowSwitchRecency: Equatable, Sendable {
    private static let missingWindowGraceScans = 4

    public private(set) var orderedWindowIdentifiers: [String] = []
    private var missingScanCounts: [String: Int] = [:]

    public init() {}

    public mutating func reconcile(
        discoveredWindowIdentifiers: [String],
        currentWindowIdentifier: String?,
        minimizedWindowIdentifiers: Set<String> = []
    ) -> [String] {
        let discoveredIdentifiers = Set(discoveredWindowIdentifiers)

        orderedWindowIdentifiers = orderedWindowIdentifiers.filter { identifier in
            guard !discoveredIdentifiers.contains(identifier) else {
                missingScanCounts.removeValue(forKey: identifier)
                return true
            }

            let missingScanCount = missingScanCounts[identifier, default: 0] + 1
            missingScanCounts[identifier] = missingScanCount
            if missingScanCount >= Self.missingWindowGraceScans {
                missingScanCounts.removeValue(forKey: identifier)
                return false
            }
            return true
        }

        let knownIdentifiers = Set(orderedWindowIdentifiers)
        orderedWindowIdentifiers.append(
            contentsOf: discoveredWindowIdentifiers.filter {
                !knownIdentifiers.contains($0)
            }
        )

        if
            let currentWindowIdentifier,
            discoveredIdentifiers.contains(currentWindowIdentifier)
        {
            promote(currentWindowIdentifier)
        }

        let activeWindowIdentifiers = orderedWindowIdentifiers.filter {
            !minimizedWindowIdentifiers.contains($0)
        }
        let minimizedIdentifiers = orderedWindowIdentifiers.filter {
            minimizedWindowIdentifiers.contains($0)
        }
        orderedWindowIdentifiers = activeWindowIdentifiers + minimizedIdentifiers

        return orderedWindowIdentifiers.filter(discoveredIdentifiers.contains)
    }

    public mutating func recordSelection(_ selectedWindowIdentifier: String) {
        promote(selectedWindowIdentifier)
    }

    public mutating func recordActivation(_ activatedWindowIdentifier: String) {
        promote(activatedWindowIdentifier)
    }

    private mutating func promote(_ identifier: String) {
        if let index = orderedWindowIdentifiers.firstIndex(of: identifier) {
            orderedWindowIdentifiers.remove(at: index)
        }
        orderedWindowIdentifiers.insert(identifier, at: 0)
    }
}

public enum WindowPresentationFilter {
    public static func shouldInclude(
        hasPreview: Bool,
        screenCaptureGranted: Bool
    ) -> Bool {
        !screenCaptureGranted || hasPreview
    }
}

public enum AccessibilityWindowLiveness {
    public static func shouldInclude(
        explicitIdentifier: UInt32?,
        currentWindowServerIdentifiers: Set<UInt32>
    ) -> Bool {
        guard let explicitIdentifier else { return true }
        return currentWindowServerIdentifiers.contains(explicitIdentifier)
    }
}

public enum WindowServerFallback {
    public static func shouldInclude(
        hasSpaceMembership: Bool,
        hasTitle: Bool
    ) -> Bool {
        hasSpaceMembership && hasTitle
    }
}

public enum InitialWindowDiscovery {
    public static func shouldRefreshPreviews(
        hasCachedWindows: Bool,
        isOpeningSwitcher: Bool = false
    ) -> Bool {
        isOpeningSwitcher || !hasCachedWindows
    }
}

public struct WindowPreviewRefreshPlan: Equatable, Sendable {
    public let identifiers: Set<UInt32>
    public let nextCursor: Int

    public init(identifiers: Set<UInt32>, nextCursor: Int) {
        self.identifiers = identifiers
        self.nextCursor = nextCursor
    }
}

public enum WindowPreviewRefresh {
    public static func plan(
        orderedIdentifiers: [UInt32],
        cachedIdentifiers: Set<UInt32>,
        refreshCachedPreviews: Bool,
        limit: Int?,
        cursor: Int
    ) -> WindowPreviewRefreshPlan {
        var identifiers = orderedIdentifiers.filter {
            !cachedIdentifiers.contains($0)
        }
        guard refreshCachedPreviews else {
            return WindowPreviewRefreshPlan(
                identifiers: Set(identifiers),
                nextCursor: cursor
            )
        }
        guard let limit, orderedIdentifiers.count > limit else {
            return WindowPreviewRefreshPlan(
                identifiers: Set(orderedIdentifiers),
                nextCursor: cursor
            )
        }

        var inspectedCount = 0
        while
            identifiers.count < limit,
            inspectedCount < orderedIdentifiers.count
        {
            let index = (cursor + inspectedCount) % orderedIdentifiers.count
            let identifier = orderedIdentifiers[index]
            if !identifiers.contains(identifier) {
                identifiers.append(identifier)
            }
            inspectedCount += 1
        }
        return WindowPreviewRefreshPlan(
            identifiers: Set(identifiers),
            nextCursor: (cursor + inspectedCount) % orderedIdentifiers.count
        )
    }
}

public enum WindowPreviewLayout {
    public static func shouldFit(
        windowBounds: CGRect,
        previewSize: CGSize
    ) -> Bool {
        guard
            windowBounds.width > 0,
            windowBounds.height > 0,
            previewSize.width > 0,
            previewSize.height > 0
        else {
            return false
        }

        let windowAspectRatio = windowBounds.width / windowBounds.height
        let previewAspectRatio = previewSize.width / previewSize.height
        let aspectRatioDifference = max(windowAspectRatio, previewAspectRatio)
            / min(windowAspectRatio, previewAspectRatio)
        return aspectRatioDifference > 1.12
    }
}

public enum DockWindowPreviewLayout {
    public static let horizontalChrome: CGFloat = 16
    public static let bottomChrome: CGFloat = 8
    public static let panelPadding: CGFloat = 12
    public static let shadowRadius: CGFloat = 7
    public static let cardSpacing: CGFloat = 0
    public static let captionHeight: CGFloat = 36

    public static func aspectRatio(windowSize: CGSize) -> CGFloat {
        guard windowSize.width > 0, windowSize.height > 0 else {
            return 16.0 / 9.0
        }
        return windowSize.width / windowSize.height
    }

    public static func cardWidth(
        windowSize: CGSize,
        previewHeight: CGFloat
    ) -> CGFloat {
        let contentHeight = max(1, previewHeight - bottomChrome)
        return contentHeight * aspectRatio(windowSize: windowSize)
            + horizontalChrome
    }
}

public enum DockPointerButton: Equatable, Sendable {
    case primary
    case secondary
    case other
}

public enum DockPointerAction: Equatable, Sendable {
    case handlePrimaryClick
    case dismissForContextMenu
    case ignore
}

public enum DockPointerInteraction {
    public static func action(
        button: DockPointerButton,
        controlPressed: Bool,
        contextMenuActive: Bool = false,
        commandPressed: Bool = false,
        optionPressed: Bool = false,
        shiftPressed: Bool = false
    ) -> DockPointerAction {
        if contextMenuActive {
            return .ignore
        }
        switch button {
        case .primary:
            if controlPressed {
                return .dismissForContextMenu
            }
            // Preserve native Dock modified clicks (Cmd-click Show in Finder,
            // Option-click hide others, Shift-click).
            if commandPressed || optionPressed || shiftPressed {
                return .ignore
            }
            return .handlePrimaryClick
        case .secondary:
            return .dismissForContextMenu
        case .other:
            return .ignore
        }
    }

    public static func shouldResolveDockTarget(
        contextMenuActive: Bool
    ) -> Bool {
        !contextMenuActive
    }

    public static func shouldClearContextMenu(
        keyCode: Int64,
        contextMenuActive: Bool
    ) -> Bool {
        // Escape (53) cancels and Return (36) / Enter (76) commits a native Dock
        // context menu without producing a mouse-down event.
        contextMenuActive && (keyCode == 53 || keyCode == 36 || keyCode == 76)
    }
}

public enum LaunchAtStartupAvailability {
    public static func isAvailable(bundleURL: URL) -> Bool {
        bundleURL.pathExtension.caseInsensitiveCompare("app") == .orderedSame
    }
}

public enum WindowApplicationKind: Equatable, Sendable {
    case regular
    case accessory
    case prohibited
}

public enum WindowApplicationEligibility {
    public static func shouldInclude(
        isCurrentApplication: Bool,
        isTerminated: Bool,
        kind: WindowApplicationKind,
        ownsWindowServerRecord: Bool,
        bundleIdentifier: String? = nil
    ) -> Bool {
        guard !isCurrentApplication, !isTerminated else {
            return false
        }

        // WindowManager owns macOS gesture-blocking overlays, which are not app windows
        // users can switch to even though Window Server reports them as accessory windows.
        guard bundleIdentifier != "com.apple.WindowManager" else {
            return false
        }

        switch kind {
        case .regular:
            return true
        case .accessory:
            return ownsWindowServerRecord
        case .prohibited:
            return false
        }
    }
}

public struct AccessoryWindowScanCache: Sendable {
    private var emptyWindowSignatures: [Int32: Set<UInt32>] = [:]

    public init() {}

    public mutating func shouldInspect(
        processIdentifier: Int32,
        windowIdentifiers: Set<UInt32>
    ) -> Bool {
        emptyWindowSignatures[processIdentifier] != windowIdentifiers
    }

    public mutating func recordResult(
        processIdentifier: Int32,
        windowIdentifiers: Set<UInt32>,
        foundAccessibilityWindow: Bool
    ) {
        if foundAccessibilityWindow {
            emptyWindowSignatures.removeValue(forKey: processIdentifier)
        } else {
            emptyWindowSignatures[processIdentifier] = windowIdentifiers
        }
    }

    public mutating func retain(processIdentifiers: Set<Int32>) {
        emptyWindowSignatures = emptyWindowSignatures.filter {
            processIdentifiers.contains($0.key)
        }
    }
}

public enum WindowLiveRefresh {
    public static let interval: TimeInterval = 0.5
}

public enum WindowActivityTracking {
    public static let interval: TimeInterval = 0.5
}

public enum WindowActivationStep: Equatable, Sendable {
    case unminimize
    case frontProcessWithWindowIdentifier
    case makeWindowKey
    case activateApplication
    case resolveCrossSpaceAccessibility
    case raiseWindow
    case publicActivationFallback
}

public enum WindowActivationPlan {
    public static let fullScreenSafe: [WindowActivationStep] = [
        .unminimize,
        .frontProcessWithWindowIdentifier,
        .makeWindowKey,
        .activateApplication,
        .resolveCrossSpaceAccessibility,
        .raiseWindow,
    ]
}
