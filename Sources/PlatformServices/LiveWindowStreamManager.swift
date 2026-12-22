import AppCore
import AppKit
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import IOSurface
import ScreenCaptureKit

public struct LiveStreamRequest: Equatable, Sendable {
    public let windowIdentifier: CGWindowID
    public let targetPixelSize: CGSize

    public init(windowIdentifier: CGWindowID, targetPixelSize: CGSize) {
        self.windowIdentifier = windowIdentifier
        self.targetPixelSize = targetPixelSize
    }
}

@MainActor
public protocol LiveWindowSurfaceSink: AnyObject {
    func displayLiveFrame(pixelBuffer: CVPixelBuffer, surface: IOSurfaceRef)
    func clearLiveFrame()
}

private struct CapturedLiveFrame: @unchecked Sendable {
    let pixelBuffer: CVPixelBuffer
    let surface: IOSurfaceRef
}

private struct CapturedCGImageBox: @unchecked Sendable {
    let image: CGImage
}

private struct WeakSurfaceSink {
    weak var value: (any LiveWindowSurfaceSink)?
}

public struct LiveStreamSyncPlan: Equatable, Sendable {
    public let identifiersToStop: Set<CGWindowID>
    public let requestsToStart: [LiveStreamRequest]

    public init(
        identifiersToStop: Set<CGWindowID>,
        requestsToStart: [LiveStreamRequest]
    ) {
        self.identifiersToStop = identifiersToStop
        self.requestsToStart = requestsToStart
    }

    public static func plan(
        requests: [LiveStreamRequest],
        trackedIdentifiers: Set<CGWindowID>,
        cooledDownIdentifiers: Set<CGWindowID>,
        maximumConcurrentStreams: Int
    ) -> LiveStreamSyncPlan {
        let boundedRequests = Array(requests.prefix(maximumConcurrentStreams))
        let desiredIdentifiers = Set(boundedRequests.map(\.windowIdentifier))
        let identifiersToStop = trackedIdentifiers.subtracting(desiredIdentifiers)
        // Never treat already-starting or running sessions as missing, and skip
        // windows currently in failure cooldown.
        let requestsToStart = boundedRequests.filter {
            !trackedIdentifiers.contains($0.windowIdentifier)
                && !cooledDownIdentifiers.contains($0.windowIdentifier)
        }
        return LiveStreamSyncPlan(
            identifiersToStop: identifiersToStop,
            requestsToStart: requestsToStart
        )
    }
}

private final class LiveStreamOutputAdapter: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    private let windowIdentifier: CGWindowID
    private let sessionID: UUID
    private let lock = NSLock()
    private var pendingFrame: CapturedLiveFrame?
    private var deliveryScheduled = false
    private var isStopped = false
    private let onFrame: @MainActor @Sendable (CGWindowID, UUID, CapturedLiveFrame) -> Void
    private let onStop: @MainActor @Sendable (CGWindowID, UUID) -> Void

    init(
        windowIdentifier: CGWindowID,
        sessionID: UUID,
        onFrame: @escaping @MainActor @Sendable (CGWindowID, UUID, CapturedLiveFrame) -> Void,
        onStop: @escaping @MainActor @Sendable (CGWindowID, UUID) -> Void
    ) {
        self.windowIdentifier = windowIdentifier
        self.sessionID = sessionID
        self.onFrame = onFrame
        self.onStop = onStop
        super.init()
    }

    func markStopped() {
        lock.lock()
        isStopped = true
        pendingFrame = nil
        lock.unlock()
    }

    func stream(
        _ stream: SCStream,
        didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
        of type: SCStreamOutputType
    ) {
        guard type == .screen, CMSampleBufferIsValid(sampleBuffer) else { return }

        guard
            let attachments = CMSampleBufferGetSampleAttachmentsArray(
                sampleBuffer,
                createIfNecessary: false
            ) as? [[SCStreamFrameInfo: Any]],
            let statusRaw = attachments.first?[.status] as? Int,
            let status = SCFrameStatus(rawValue: statusRaw),
            status == .complete
        else {
            return
        }

        guard
            let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer),
            let surface = CVPixelBufferGetIOSurface(pixelBuffer)?.takeUnretainedValue()
        else {
            return
        }

        let frame = CapturedLiveFrame(pixelBuffer: pixelBuffer, surface: surface)
        let shouldSchedule: Bool
        lock.lock()
        if isStopped {
            lock.unlock()
            return
        }
        // Always keep only the latest unconsumed frame so bursts never queue up.
        pendingFrame = frame
        shouldSchedule = !deliveryScheduled
        if shouldSchedule {
            deliveryScheduled = true
        }
        lock.unlock()

        if shouldSchedule {
            let windowIdentifier = self.windowIdentifier
            let sessionID = self.sessionID
            let onFrame = self.onFrame
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                let nextFrame: CapturedLiveFrame?
                self.lock.lock()
                self.deliveryScheduled = false
                if self.isStopped {
                    self.pendingFrame = nil
                    nextFrame = nil
                } else {
                    nextFrame = self.pendingFrame
                    self.pendingFrame = nil
                }
                self.lock.unlock()

                if let nextFrame {
                    MainActor.assumeIsolated {
                        onFrame(windowIdentifier, sessionID, nextFrame)
                    }
                }
            }
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: any Error) {
        markStopped()
        let windowIdentifier = self.windowIdentifier
        let sessionID = self.sessionID
        let onStop = self.onStop
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                onStop(windowIdentifier, sessionID)
            }
        }
    }
}

private struct SCStreamBox: @unchecked Sendable {
    let stream: SCStream
}

private struct SCWindowMapBox: @unchecked Sendable {
    let windows: [CGWindowID: SCWindow]
}

private final class ActiveWindowStream {
    let stream: SCStream
    let output: LiveStreamOutputAdapter
    let queue: DispatchQueue

    init(stream: SCStream, output: LiveStreamOutputAdapter, queue: DispatchQueue) {
        self.stream = stream
        self.output = output
        self.queue = queue
    }

    func stop() {
        output.markStopped()
        let box = SCStreamBox(stream: stream)
        Task.detached(priority: .utility) {
            try? await box.stream.stopCapture()
        }
    }
}

private final class ManagedStreamSession {
    let sessionID: UUID
    var startTask: Task<Void, Never>?
    var activeStream: ActiveWindowStream?
    var pendingOutput: LiveStreamOutputAdapter?

    init(sessionID: UUID) {
        self.sessionID = sessionID
    }

    func cancelAndStop() {
        startTask?.cancel()
        startTask = nil
        pendingOutput?.markStopped()
        pendingOutput = nil
        activeStream?.stop()
        activeStream = nil
    }
}

@MainActor
public final class LiveWindowStreamManager {
    private static let maximumConcurrentStreams = 8
    private static let shareableContentCacheTTL: Duration = .seconds(3)
    private static let failureCooldown: Duration = .seconds(2)
    private static let minimumLiveStreamPixelHeight: CGFloat = 320

    public var onSnapshotCaptured: (@MainActor (CGWindowID, NSImage, UInt64) -> Void)?

    public var streamingWindowIdentifiers: Set<CGWindowID> {
        liveFrameWindowIdentifiers
    }

    private var sinks: [CGWindowID: WeakSurfaceSink] = [:]
    private var sessions: [CGWindowID: ManagedStreamSession] = [:]
    private var latestFrames: [CGWindowID: CapturedLiveFrame] = [:]
    private var liveFrameWindowIdentifiers: Set<CGWindowID> = []
    private var capturedInitialSnapshots: Set<CGWindowID> = []
    private var failedUntil: [CGWindowID: ContinuousClock.Instant] = [:]
    private var cachedWindowsByIdentifier: [CGWindowID: SCWindow] = [:]
    private var cachedShareableContentTimestamp: ContinuousClock.Instant?
    private var shareableContentFetchTask: Task<SCWindowMapBox?, Never>?

    public init() {}

    public func registerSink(
        _ sink: any LiveWindowSurfaceSink,
        for windowIdentifier: CGWindowID
    ) {
        sinks[windowIdentifier] = WeakSurfaceSink(value: sink)
        if let frame = latestFrames[windowIdentifier] {
            sink.displayLiveFrame(pixelBuffer: frame.pixelBuffer, surface: frame.surface)
        }
    }

    public func unregisterSink(
        _ sink: any LiveWindowSurfaceSink,
        for windowIdentifier: CGWindowID
    ) {
        if sinks[windowIdentifier]?.value === sink {
            sinks.removeValue(forKey: windowIdentifier)
        }
    }

    public func syncStreams(for requests: [LiveStreamRequest]) {
        guard CGPreflightScreenCaptureAccess() else {
            stopAll()
            return
        }

        let now = ContinuousClock.now
        failedUntil = failedUntil.filter { $0.value > now }

        let plan = LiveStreamSyncPlan.plan(
            requests: requests,
            trackedIdentifiers: Set(sessions.keys),
            cooledDownIdentifiers: Set(failedUntil.keys),
            maximumConcurrentStreams: Self.maximumConcurrentStreams
        )

        // Stop only streams whose windows are no longer displayed; keep both
        // starting and running streams for desired windows uninterrupted so
        // 500ms structural refreshes never starve slow SCStream startup.
        for windowIdentifier in plan.identifiersToStop {
            stopStream(for: windowIdentifier)
        }

        for request in plan.requestsToStart {
            startStream(for: request)
        }
    }

    public func stopAll() {
        shareableContentFetchTask?.cancel()
        shareableContentFetchTask = nil

        for (windowIdentifier, frame) in latestFrames {
            exportSnapshotAsync(frame: frame, for: windowIdentifier)
        }
        for (_, session) in sessions {
            session.cancelAndStop()
        }
        sessions.removeAll()
        latestFrames.removeAll()
        liveFrameWindowIdentifiers.removeAll()
        capturedInitialSnapshots.removeAll()

        for (identifier, weakSink) in sinks {
            if let sink = weakSink.value {
                sink.clearLiveFrame()
            } else {
                sinks.removeValue(forKey: identifier)
            }
        }
    }

    private func startStream(for request: LiveStreamRequest) {
        let windowID = request.windowIdentifier
        let sessionID = UUID()
        let session = ManagedStreamSession(sessionID: sessionID)
        sessions[windowID] = session

        session.startTask = Task { @MainActor [weak self] in
            guard let self else { return }
            guard let scWindow = await self.resolveShareableWindow(for: windowID) else {
                self.handleStartFailure(windowIdentifier: windowID, sessionID: sessionID)
                return
            }

            guard !Task.isCancelled, self.sessions[windowID]?.sessionID == sessionID else {
                return
            }

            // Capture at least 320px tall so live snapshots remain crisp when reused
            // in Command-Tab cards as well as Dock previews.
            let targetHeight = max(
                request.targetPixelSize.height,
                Self.minimumLiveStreamPixelHeight
            )
            let pixelSize = PreviewDimensions.streamPixelSize(
                windowSize: scWindow.frame.size,
                targetHeight: targetHeight
            )
            let configuration = SCStreamConfiguration()
            configuration.width = pixelSize.width
            configuration.height = pixelSize.height
            configuration.minimumFrameInterval = CMTime(value: 1, timescale: 60)
            configuration.scalesToFit = true
            configuration.showsCursor = false
            configuration.queueDepth = 4
            configuration.pixelFormat = kCVPixelFormatType_32BGRA
            if #available(macOS 14.0, *) {
                configuration.ignoreShadowsSingleWindow = true
            }

            let filter = SCContentFilter(desktopIndependentWindow: scWindow)
            let queue = DispatchQueue(
                label: "com.priyanshu.window-switcher.live-stream.\(windowID)",
                qos: .userInteractive
            )
            let output = LiveStreamOutputAdapter(
                windowIdentifier: windowID,
                sessionID: sessionID,
                onFrame: { [weak self] deliveredWindowID, deliveredSessionID, frame in
                    self?.deliverFrame(
                        frame,
                        for: deliveredWindowID,
                        sessionID: deliveredSessionID
                    )
                },
                onStop: { [weak self] stoppedWindowID, stoppedSessionID in
                    self?.handleStreamStopped(
                        for: stoppedWindowID,
                        sessionID: stoppedSessionID
                    )
                }
            )
            let stream = SCStream(filter: filter, configuration: configuration, delegate: output)
            do {
                try stream.addStreamOutput(output, type: .screen, sampleHandlerQueue: queue)
            } catch {
                output.markStopped()
                self.handleStartFailure(windowIdentifier: windowID, sessionID: sessionID)
                return
            }

            // Attach the pending output BEFORE startCapture so frames arriving
            // immediately for stationary windows are accepted instead of dropped.
            session.pendingOutput = output
            let streamBox = SCStreamBox(stream: stream)
            let started = await Task.detached(priority: .userInitiated) {
                do {
                    try await streamBox.stream.startCapture()
                    return true
                } catch {
                    return false
                }
            }.value

            guard
                started,
                !Task.isCancelled,
                self.sessions[windowID]?.sessionID == sessionID
            else {
                output.markStopped()
                if started {
                    Task.detached(priority: .utility) {
                        try? await streamBox.stream.stopCapture()
                    }
                }
                if !started {
                    self.handleStartFailure(windowIdentifier: windowID, sessionID: sessionID)
                }
                return
            }

            session.startTask = nil
            session.pendingOutput = nil
            session.activeStream = ActiveWindowStream(
                stream: stream,
                output: output,
                queue: queue
            )
        }
    }

    private func resolveShareableWindow(for windowIdentifier: CGWindowID) async -> SCWindow? {
        guard !Task.isCancelled else { return nil }
        if
            let cachedAt = cachedShareableContentTimestamp,
            ContinuousClock.now - cachedAt < Self.shareableContentCacheTTL,
            let cachedWindow = cachedWindowsByIdentifier[windowIdentifier]
        {
            return cachedWindow
        }

        // Coalesce concurrent per-window startup calls into a single SCShareableContent
        // query and return its result directly (including misses or cancellation) so
        // cancelling stopAll() never triggers a storm of replacement fetches.
        if let inFlight = shareableContentFetchTask {
            let box = await inFlight.value
            guard !Task.isCancelled else { return nil }
            return box?.windows[windowIdentifier]
        }

        guard !Task.isCancelled else { return nil }
        let fetchTask = Task<SCWindowMapBox?, Never> {
            guard !Task.isCancelled else { return nil }
            guard let content = try? await SCShareableContent.excludingDesktopWindows(
                false,
                onScreenWindowsOnly: false
            ) else {
                return nil
            }
            guard !Task.isCancelled else { return nil }
            return SCWindowMapBox(
                windows: Dictionary(
                    content.windows.map { ($0.windowID, $0) },
                    uniquingKeysWith: { first, _ in first }
                )
            )
        }
        shareableContentFetchTask = fetchTask
        let fetchedBox = await fetchTask.value
        let isStillOwner = shareableContentFetchTask == fetchTask
        if isStillOwner {
            shareableContentFetchTask = nil
        }
        guard isStillOwner, !Task.isCancelled, let fetched = fetchedBox?.windows else {
            return nil
        }
        cachedWindowsByIdentifier = fetched
        cachedShareableContentTimestamp = ContinuousClock.now
        return fetched[windowIdentifier]
    }

    private func handleStartFailure(windowIdentifier: CGWindowID, sessionID: UUID) {
        guard sessions[windowIdentifier]?.sessionID == sessionID else { return }
        sessions.removeValue(forKey: windowIdentifier)
        latestFrames.removeValue(forKey: windowIdentifier)
        liveFrameWindowIdentifiers.remove(windowIdentifier)
        capturedInitialSnapshots.remove(windowIdentifier)
        failedUntil[windowIdentifier] = ContinuousClock.now + Self.failureCooldown
        sinks[windowIdentifier]?.value?.clearLiveFrame()
    }

    private func deliverFrame(
        _ frame: CapturedLiveFrame,
        for windowIdentifier: CGWindowID,
        sessionID: UUID
    ) {
        guard sessions[windowIdentifier]?.sessionID == sessionID else { return }
        latestFrames[windowIdentifier] = frame
        liveFrameWindowIdentifiers.insert(windowIdentifier)
        if let sink = sinks[windowIdentifier]?.value {
            sink.displayLiveFrame(pixelBuffer: frame.pixelBuffer, surface: frame.surface)
        }
        if capturedInitialSnapshots.insert(windowIdentifier).inserted {
            exportSnapshotAsync(frame: frame, for: windowIdentifier)
        }
    }

    private func handleStreamStopped(for windowIdentifier: CGWindowID, sessionID: UUID) {
        guard sessions[windowIdentifier]?.sessionID == sessionID else { return }
        if let frame = latestFrames.removeValue(forKey: windowIdentifier) {
            exportSnapshotAsync(frame: frame, for: windowIdentifier)
        }
        sessions.removeValue(forKey: windowIdentifier)
        liveFrameWindowIdentifiers.remove(windowIdentifier)
        capturedInitialSnapshots.remove(windowIdentifier)
        failedUntil[windowIdentifier] = ContinuousClock.now + Self.failureCooldown
        sinks[windowIdentifier]?.value?.clearLiveFrame()
    }

    private func stopStream(for windowIdentifier: CGWindowID) {
        if let frame = latestFrames.removeValue(forKey: windowIdentifier) {
            exportSnapshotAsync(frame: frame, for: windowIdentifier)
        }
        liveFrameWindowIdentifiers.remove(windowIdentifier)
        capturedInitialSnapshots.remove(windowIdentifier)
        if let session = sessions.removeValue(forKey: windowIdentifier) {
            session.cancelAndStop()
        }
        sinks[windowIdentifier]?.value?.clearLiveFrame()
    }

    private func exportSnapshotAsync(
        frame: CapturedLiveFrame,
        for windowIdentifier: CGWindowID
    ) {
        guard onSnapshotCaptured != nil else { return }
        let sequence = PreviewCaptureClock.next()
        Task.detached(priority: .utility) { [weak self] in
            guard let cgImage = Self.copyOwnedCGImage(from: frame.pixelBuffer) else {
                return
            }
            let box = CapturedCGImageBox(image: cgImage)
            await MainActor.run {
                guard let self else { return }
                let nsImage = NSImage(
                    cgImage: box.image,
                    size: NSSize(width: box.image.width, height: box.image.height)
                )
                self.onSnapshotCaptured?(windowIdentifier, nsImage, sequence)
            }
        }
    }

    private nonisolated static func copyOwnedCGImage(
        from pixelBuffer: CVPixelBuffer
    ) -> CGImage? {
        guard !CVPixelBufferIsPlanar(pixelBuffer) else { return nil }
        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        guard let baseAddress = CVPixelBufferGetBaseAddress(pixelBuffer) else {
            return nil
        }
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
        let byteCount = bytesPerRow * height
        guard width > 0, height > 0, byteCount > 0 else { return nil }

        // Copy raw BGRA bytes into an owned Data buffer so the cached CGImage
        // never retains ScreenCaptureKit's IOSurface / CVPixelBuffer pool slot.
        let copiedData = Data(bytes: baseAddress, count: byteCount)
        guard let provider = CGDataProvider(data: copiedData as CFData) else {
            return nil
        }
        let bitmapInfo = CGBitmapInfo(
            rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue
                | CGBitmapInfo.byteOrder32Little.rawValue
        )
        return CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: bytesPerRow,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: bitmapInfo,
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        )
    }
}
