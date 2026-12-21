import AppCore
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

private struct WeakSurfaceSink {
    weak var value: (any LiveWindowSurfaceSink)?
}

private final class LiveStreamOutputAdapter: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    private let windowIdentifier: CGWindowID
    private let lock = NSLock()
    private var pendingFrame: CapturedLiveFrame?
    private var deliveryScheduled = false
    private var isStopped = false
    private let onFrame: @MainActor @Sendable (CGWindowID, CapturedLiveFrame) -> Void
    private let onStop: @MainActor @Sendable (CGWindowID) -> Void

    init(
        windowIdentifier: CGWindowID,
        onFrame: @escaping @MainActor @Sendable (CGWindowID, CapturedLiveFrame) -> Void,
        onStop: @escaping @MainActor @Sendable (CGWindowID) -> Void
    ) {
        self.windowIdentifier = windowIdentifier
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
                        onFrame(windowIdentifier, nextFrame)
                    }
                }
            }
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: any Error) {
        markStopped()
        let windowIdentifier = self.windowIdentifier
        let onStop = self.onStop
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                onStop(windowIdentifier)
            }
        }
    }
}

private struct SCStreamBox: @unchecked Sendable {
    let stream: SCStream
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

@MainActor
public final class LiveWindowStreamManager {
    private static let maximumConcurrentStreams = 8

    private var sinks: [CGWindowID: WeakSurfaceSink] = [:]
    private var activeStreams: [CGWindowID: ActiveWindowStream] = [:]
    private var latestFrames: [CGWindowID: CapturedLiveFrame] = [:]
    private var syncTask: Task<Void, Never>?
    private var generation: UInt64 = 0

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

        let boundedRequests = Array(requests.prefix(Self.maximumConcurrentStreams))
        let desiredIdentifiers = Set(boundedRequests.map(\.windowIdentifier))

        // Stop streams for windows that are no longer displayed while keeping
        // unchanged streams uninterrupted so playing video never stutters.
        for windowIdentifier in Array(activeStreams.keys)
            where !desiredIdentifiers.contains(windowIdentifier)
        {
            stopStream(for: windowIdentifier)
        }

        let missingRequests = boundedRequests.filter {
            activeStreams[$0.windowIdentifier] == nil
        }
        guard !missingRequests.isEmpty else { return }

        generation &+= 1
        let expectedGeneration = generation
        syncTask?.cancel()
        syncTask = Task { @MainActor [weak self] in
            await self?.startMissingStreams(
                missingRequests,
                expectedGeneration: expectedGeneration
            )
        }
    }

    public func stopAll() {
        generation &+= 1
        syncTask?.cancel()
        syncTask = nil

        for (_, session) in activeStreams {
            session.stop()
        }
        activeStreams.removeAll()
        latestFrames.removeAll()

        for (identifier, weakSink) in sinks {
            if let sink = weakSink.value {
                sink.clearLiveFrame()
            } else {
                sinks.removeValue(forKey: identifier)
            }
        }
    }

    private func startMissingStreams(
        _ requests: [LiveStreamRequest],
        expectedGeneration: UInt64
    ) async {
        guard let shareableContent = try? await SCShareableContent.excludingDesktopWindows(
            false,
            onScreenWindowsOnly: false
        ) else {
            return
        }

        guard !Task.isCancelled, generation == expectedGeneration else { return }

        let windowsByIdentifier = Dictionary(
            uniqueKeysWithValues: shareableContent.windows.map { ($0.windowID, $0) }
        )

        struct PreparedStream: @unchecked Sendable {
            let windowIdentifier: CGWindowID
            let stream: SCStream
            let output: LiveStreamOutputAdapter
            let queue: DispatchQueue
        }

        let preparedStreams: [PreparedStream] = requests.compactMap { request in
            guard activeStreams[request.windowIdentifier] == nil else { return nil }
            guard let scWindow = windowsByIdentifier[request.windowIdentifier] else { return nil }

            let pixelSize = PreviewDimensions.streamPixelSize(
                windowSize: scWindow.frame.size,
                targetHeight: request.targetPixelSize.height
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
                label: "com.priyanshu.window-switcher.live-stream.\(request.windowIdentifier)",
                qos: .userInteractive
            )
            let output = LiveStreamOutputAdapter(
                windowIdentifier: request.windowIdentifier,
                onFrame: { [weak self] windowIdentifier, frame in
                    self?.deliverFrame(frame, for: windowIdentifier)
                },
                onStop: { [weak self] windowIdentifier in
                    self?.handleStreamStopped(for: windowIdentifier)
                }
            )
            let stream = SCStream(filter: filter, configuration: configuration, delegate: output)
            do {
                try stream.addStreamOutput(output, type: .screen, sampleHandlerQueue: queue)
            } catch {
                output.markStopped()
                return nil
            }
            return PreparedStream(
                windowIdentifier: request.windowIdentifier,
                stream: stream,
                output: output,
                queue: queue
            )
        }

        guard !preparedStreams.isEmpty else { return }

        // Start all streams concurrently so multi-window Dock hovers reach 60fps immediately.
        let startedStreams = await withTaskGroup(
            of: PreparedStream?.self,
            returning: [PreparedStream].self
        ) { group in
            for prepared in preparedStreams {
                group.addTask(priority: .userInitiated) {
                    do {
                        try await prepared.stream.startCapture()
                        return prepared
                    } catch {
                        prepared.output.markStopped()
                        return nil
                    }
                }
            }
            var started: [PreparedStream] = []
            started.reserveCapacity(preparedStreams.count)
            for await result in group {
                if let result {
                    started.append(result)
                }
            }
            return started
        }

        guard !Task.isCancelled, generation == expectedGeneration else {
            for started in startedStreams {
                started.output.markStopped()
                let box = SCStreamBox(stream: started.stream)
                Task.detached(priority: .utility) {
                    try? await box.stream.stopCapture()
                }
            }
            return
        }

        for started in startedStreams {
            if activeStreams[started.windowIdentifier] != nil {
                started.output.markStopped()
                let box = SCStreamBox(stream: started.stream)
                Task.detached(priority: .utility) {
                    try? await box.stream.stopCapture()
                }
                continue
            }
            activeStreams[started.windowIdentifier] = ActiveWindowStream(
                stream: started.stream,
                output: started.output,
                queue: started.queue
            )
        }
    }

    private func deliverFrame(
        _ frame: CapturedLiveFrame,
        for windowIdentifier: CGWindowID
    ) {
        guard activeStreams[windowIdentifier] != nil else { return }
        latestFrames[windowIdentifier] = frame
        if let sink = sinks[windowIdentifier]?.value {
            sink.displayLiveFrame(pixelBuffer: frame.pixelBuffer, surface: frame.surface)
        }
    }

    private func handleStreamStopped(for windowIdentifier: CGWindowID) {
        activeStreams.removeValue(forKey: windowIdentifier)
    }

    private func stopStream(for windowIdentifier: CGWindowID) {
        if let session = activeStreams.removeValue(forKey: windowIdentifier) {
            session.stop()
        }
        latestFrames.removeValue(forKey: windowIdentifier)
        sinks[windowIdentifier]?.value?.clearLiveFrame()
    }
}
