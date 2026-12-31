import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import IOSurface
import ScreenCaptureKit

private struct PeekCapturedFrame: @unchecked Sendable {
    let pixelBuffer: CVPixelBuffer
    let surface: IOSurfaceRef
}

private struct PeekSCStreamBox: @unchecked Sendable {
    let stream: SCStream
}

private struct PeekSCWindowMapBox: @unchecked Sendable {
    let windows: [CGWindowID: SCWindow]
}

private final class PeekStreamOutputAdapter: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    private let sessionID: UUID
    private let lock = NSLock()
    private var pendingFrame: PeekCapturedFrame?
    private var deliveryScheduled = false
    private var isStopped = false
    private let onFrame: @MainActor @Sendable (UUID, PeekCapturedFrame) -> Void
    private let onStop: @MainActor @Sendable (UUID) -> Void

    init(
        sessionID: UUID,
        onFrame: @escaping @MainActor @Sendable (UUID, PeekCapturedFrame) -> Void,
        onStop: @escaping @MainActor @Sendable (UUID) -> Void
    ) {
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

        let frame = PeekCapturedFrame(pixelBuffer: pixelBuffer, surface: surface)
        let shouldSchedule: Bool
        lock.lock()
        if isStopped {
            lock.unlock()
            return
        }
        pendingFrame = frame
        shouldSchedule = !deliveryScheduled
        if shouldSchedule {
            deliveryScheduled = true
        }
        lock.unlock()

        if shouldSchedule {
            let sessionID = self.sessionID
            let onFrame = self.onFrame
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                let nextFrame: PeekCapturedFrame?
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
                        onFrame(sessionID, nextFrame)
                    }
                }
            }
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: any Error) {
        markStopped()
        let sessionID = self.sessionID
        let onStop = self.onStop
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                onStop(sessionID)
            }
        }
    }
}

/// Manages a single native-resolution ScreenCaptureKit live stream for the
/// currently peeked window so videos, animations, and terminals continue to
/// update live while hovering a Dock preview thumbnail.
@MainActor
public final class LiveWindowPeekStream {
    private static let shareableContentCacheTTL: Duration = .seconds(3)
    private static let maxPixelDimension: CGFloat = 3840

    private var activeSessionID: UUID?
    private var startTask: Task<Void, Never>?
    private var activeStream: SCStream?
    private var activeOutput: PeekStreamOutputAdapter?
    private weak var sink: (any LiveWindowSurfaceSink)?
    private var cachedWindowsByIdentifier: [CGWindowID: SCWindow] = [:]
    private var cachedShareableContentTimestamp: ContinuousClock.Instant?

    public init() {}

    public func start(
        windowIdentifier: CGWindowID,
        targetPixelSize: CGSize,
        sink: any LiveWindowSurfaceSink
    ) {
        stop()

        // macOS 14+ ignoreShadowsSingleWindow guarantees exact 1:1 alignment with
        // the borderless window bounds without shadow padding offset.
        guard #available(macOS 14.0, *), CGPreflightScreenCaptureAccess() else {
            return
        }

        let sessionID = UUID()
        activeSessionID = sessionID
        self.sink = sink

        startTask = Task { @MainActor [weak self] in
            guard let self else { return }
            guard let scWindow = await self.resolveShareableWindow(for: windowIdentifier) else {
                return
            }
            guard !Task.isCancelled, self.activeSessionID == sessionID else {
                return
            }

            let clamped = Self.clampedEvenPixelSize(for: targetPixelSize)
            let configuration = SCStreamConfiguration()
            configuration.width = clamped.width
            configuration.height = clamped.height
            configuration.minimumFrameInterval = CMTime(value: 1, timescale: 60)
            configuration.scalesToFit = true
            configuration.showsCursor = false
            configuration.queueDepth = 3
            configuration.pixelFormat = kCVPixelFormatType_32BGRA
            configuration.ignoreShadowsSingleWindow = true

            let filter = SCContentFilter(desktopIndependentWindow: scWindow)
            let queue = DispatchQueue(
                label: "com.priyanshu.window-switcher.peek-stream.\(windowIdentifier)",
                qos: .userInteractive
            )
            let output = PeekStreamOutputAdapter(
                sessionID: sessionID,
                onFrame: { [weak self] deliveredSessionID, frame in
                    guard let self, self.activeSessionID == deliveredSessionID else { return }
                    self.sink?.displayLiveFrame(
                        pixelBuffer: frame.pixelBuffer,
                        surface: frame.surface
                    )
                },
                onStop: { [weak self] stoppedSessionID in
                    guard let self, self.activeSessionID == stoppedSessionID else { return }
                    self.stop()
                }
            )
            let stream = SCStream(filter: filter, configuration: configuration, delegate: output)
            do {
                try stream.addStreamOutput(output, type: .screen, sampleHandlerQueue: queue)
            } catch {
                output.markStopped()
                return
            }

            self.activeOutput = output
            let streamBox = PeekSCStreamBox(stream: stream)
            let started = await Task.detached(priority: .userInitiated) {
                do {
                    try await streamBox.stream.startCapture()
                    return true
                } catch {
                    return false
                }
            }.value

            guard started, !Task.isCancelled, self.activeSessionID == sessionID else {
                output.markStopped()
                if started {
                    Task.detached(priority: .utility) {
                        try? await streamBox.stream.stopCapture()
                    }
                }
                return
            }

            self.startTask = nil
            self.activeStream = stream
        }
    }

    public func stop() {
        activeSessionID = nil
        startTask?.cancel()
        startTask = nil
        activeOutput?.markStopped()
        activeOutput = nil
        if let stream = activeStream {
            activeStream = nil
            let box = PeekSCStreamBox(stream: stream)
            Task.detached(priority: .utility) {
                try? await box.stream.stopCapture()
            }
        }
        sink?.clearLiveFrame()
        sink = nil
    }

    private func resolveShareableWindow(for windowIdentifier: CGWindowID) async -> SCWindow? {
        if
            let cachedAt = cachedShareableContentTimestamp,
            ContinuousClock.now - cachedAt < Self.shareableContentCacheTTL,
            let cached = cachedWindowsByIdentifier[windowIdentifier]
        {
            return cached
        }

        let fetchedBox: PeekSCWindowMapBox? = await Task.detached(priority: .userInitiated) {
            guard !Task.isCancelled else { return nil }
            guard let content = try? await SCShareableContent.excludingDesktopWindows(
                false,
                onScreenWindowsOnly: false
            ) else {
                return nil
            }
            return PeekSCWindowMapBox(
                windows: Dictionary(
                    content.windows.map { ($0.windowID, $0) },
                    uniquingKeysWith: { first, _ in first }
                )
            )
        }.value

        guard !Task.isCancelled, let fetched = fetchedBox?.windows else { return nil }
        cachedWindowsByIdentifier = fetched
        cachedShareableContentTimestamp = ContinuousClock.now
        return fetched[windowIdentifier]
    }

    private static func clampedEvenPixelSize(for size: CGSize) -> (width: Int, height: Int) {
        let width = max(2, size.width)
        let height = max(2, size.height)
        let scale = min(1.0, min(maxPixelDimension / width, maxPixelDimension / height))
        let evenWidth = max(2, Int((width * scale).rounded()) & ~1)
        let evenHeight = max(2, Int((height * scale).rounded()) & ~1)
        return (evenWidth, evenHeight)
    }
}
