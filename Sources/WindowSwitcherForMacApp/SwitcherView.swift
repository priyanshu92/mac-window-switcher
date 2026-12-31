import AppCore
import AppKit
import PlatformServices
import SwiftUI

@MainActor
final class SwitcherViewModel: ObservableObject {
    @Published var windows: [SwitchableWindow] = []
    @Published var selectedIndex = 0
    @Published var hoveredWindowID: String?
    @Published var showWindowTitles = true
    @Published var columnCount = 1
    @Published var cardWidth: CGFloat = 252
    @Published var previewHeight: CGFloat = 142
    @Published var isDockPreview = false
    @Published var showsCloseButtons = false
    @Published var needsVerticalScroll = false
    @Published var needsHorizontalScroll = false

    var selectedWindow: SwitchableWindow? {
        windows.indices.contains(selectedIndex) ? windows[selectedIndex] : nil
    }
}

struct SwitcherView: View {
    @Environment(\.colorScheme) private var colorScheme

    @ObservedObject var model: SwitcherViewModel
    let liveStreamManager: LiveWindowStreamManager?
    let onSelect: (Int) -> Void
    let onHover: (String?) -> Void
    let onClose: (Int) -> Void

    private var dockContainerBackground: Color {
        if colorScheme == .dark {
            return Color(red: 0.17, green: 0.17, blue: 0.19)
        }
        return Color(red: 0.95, green: 0.95, blue: 0.96)
    }

    var body: some View {
        Group {
            if model.windows.isEmpty {
                emptyState
            } else if model.isDockPreview {
                // GeometryReader accepts the animating panel bounds directly so
                // expanding/contracting between icons keeps rounded corners and
                // drop shadow intact without content overflowing the frame.
                GeometryReader { _ in
                    Group {
                        if model.needsHorizontalScroll {
                            ScrollView(.horizontal, showsIndicators: false) {
                                dockRow
                            }
                        } else {
                            dockRow
                                .frame(
                                    maxWidth: .infinity,
                                    maxHeight: .infinity,
                                    alignment: .center
                                )
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(dockContainerBackground)
                    .clipShape(
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                    )
                }
                .shadow(
                    color: .black.opacity(0.18),
                    radius: DockWindowPreviewLayout.shadowRadius,
                    y: 3
                )
                .padding(DockWindowPreviewLayout.panelPadding)
            } else if model.needsVerticalScroll {
                ScrollViewReader { proxy in
                    ScrollView(.vertical, showsIndicators: false) {
                        windowGrid
                    }
                    .onChange(of: model.selectedIndex) { _ in
                        if let selectedID = model.selectedWindow?.id {
                            proxy.scrollTo(selectedID, anchor: .center)
                        }
                    }
                }
            } else {
                windowGrid
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background {
            if !model.isDockPreview {
                backdrop
            }
        }
    }

    private var dockRow: some View {
        HStack(spacing: DockWindowPreviewLayout.cardSpacing) {
            ForEach(Array(model.windows.enumerated()), id: \.element.id) {
                index,
                window in
                windowCard(
                    window: window,
                    index: index,
                    cardWidth: DockWindowPreviewLayout.cardWidth(
                        windowSize: window.bounds.size,
                        previewHeight: model.previewHeight
                    )
                )
                .overlay(alignment: .trailing) {
                    if index < model.windows.count - 1 {
                        Rectangle()
                            .fill(
                                colorScheme == .dark
                                    ? .white.opacity(0.10)
                                    : .black.opacity(0.10)
                            )
                            .frame(width: 1)
                    }
                }
            }
        }
    }

    private var windowGrid: some View {
        LazyVGrid(
            columns: Array(
                repeating: GridItem(
                    .fixed(model.cardWidth),
                    spacing: 12
                ),
                count: model.columnCount
            ),
            spacing: 12
        ) {
            ForEach(Array(model.windows.enumerated()), id: \.element.id) { index, window in
                windowCard(
                    window: window,
                    index: index,
                    cardWidth: model.cardWidth
                )
            }
        }
        .padding(18)
    }

    private func windowCard(
        window: SwitchableWindow,
        index: Int,
        cardWidth: CGFloat
    ) -> some View {
        WindowCard(
            window: window,
            isSelected: index == model.selectedIndex,
            isHovered: window.id == model.hoveredWindowID,
            cardWidth: cardWidth,
            previewHeight: model.previewHeight,
            showWindowTitle: model.showWindowTitles,
            isDockPreview: model.isDockPreview,
            showsCloseButton: model.showsCloseButtons,
            liveStreamManager: liveStreamManager,
            onHover: { hovering in
                let previousHoveredID = model.hoveredWindowID
                if hovering {
                    model.hoveredWindowID = window.id
                } else if model.hoveredWindowID == window.id {
                    model.hoveredWindowID = nil
                }
                if model.hoveredWindowID != previousHoveredID {
                    onHover(model.hoveredWindowID)
                }
            },
            onClose: { onClose(index) }
        )
        .onTapGesture {
            onSelect(index)
        }
    }

    private var emptyState: some View {
        Image(systemName: "rectangle.slash")
            .font(.system(size: 34, weight: .light))
            .foregroundStyle(.white.opacity(0.55))
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder
    private var backdrop: some View {
        if #available(macOS 26.0, *) {
            Color.clear
                .glassEffect(
                    .regular.tint(.white.opacity(0.18)),
                    in: .rect(cornerRadius: 34)
                )
                .overlay {
                    RoundedRectangle(cornerRadius: 34, style: .continuous)
                        .stroke(.white.opacity(0.52), lineWidth: 1)
                }
        } else {
            RoundedRectangle(cornerRadius: 34, style: .continuous)
                .fill(.ultraThinMaterial)
                .overlay {
                    RoundedRectangle(cornerRadius: 34, style: .continuous)
                        .fill(.white.opacity(0.14))
                }
                .overlay {
                    RoundedRectangle(cornerRadius: 34, style: .continuous)
                        .stroke(.white.opacity(0.42), lineWidth: 1)
                }
        }
    }
}

private struct WindowCard: View {
    @Environment(\.colorScheme) private var colorScheme

    @ObservedObject var window: SwitchableWindow
    let isSelected: Bool
    let isHovered: Bool
    let cardWidth: CGFloat
    let previewHeight: CGFloat
    let showWindowTitle: Bool
    let isDockPreview: Bool
    let showsCloseButton: Bool
    let liveStreamManager: LiveWindowStreamManager?
    let onHover: (Bool) -> Void
    let onClose: () -> Void

    private var dockCardBackground: Color {
        if colorScheme == .dark {
            return isHovered
                ? Color(red: 0.23, green: 0.23, blue: 0.25)
                : Color(red: 0.17, green: 0.17, blue: 0.19)
        }
        return isHovered
            ? Color(red: 0.89, green: 0.89, blue: 0.91)
            : Color(red: 0.95, green: 0.95, blue: 0.96)
    }

    private var displayedPreviewWidth: CGFloat {
        isDockPreview ? cardWidth - 16 : cardWidth
    }

    private var displayedPreviewHeight: CGFloat {
        isDockPreview ? previewHeight - 8 : previewHeight
    }

    private var captionHeight: CGFloat {
        isDockPreview ? DockWindowPreviewLayout.captionHeight : 44
    }

    private var shouldFitPreview: Bool {
        let referenceSize = window.preview?.size ?? window.bounds.size
        return WindowPreviewLayout.shouldFit(
            windowBounds: CGRect(origin: .zero, size: referenceSize),
            previewSize: CGSize(
                width: displayedPreviewWidth,
                height: displayedPreviewHeight
            )
        )
    }

    var body: some View {
        let baseCard = VStack(spacing: 0) {
            HStack(spacing: 9) {
                if showsCloseButton {
                    Button(action: onClose) {
                        ZStack {
                            Circle()
                                .fill(Color(nsColor: .systemRed))
                            if isHovered {
                                Image(systemName: "xmark")
                                    .font(.system(size: 7, weight: .bold))
                                    .foregroundStyle(.black.opacity(0.58))
                            }
                        }
                        .frame(width: 14, height: 14)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Close \(window.windowTitle)")
                }

                Image(nsImage: window.appIcon)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 22, height: 22)

                if showWindowTitle {
                    Text(window.windowTitle)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(
                            isDockPreview ? Color.primary : .white.opacity(0.92)
                        )
                        .lineLimit(1)
                }

                Spacer(minLength: 0)
            }
            .padding(.horizontal, 12)
            .frame(height: captionHeight)

            preview
                .frame(
                    width: displayedPreviewWidth,
                    height: displayedPreviewHeight
                )
                .clipped()
                .background(.black.opacity(0.24))
                .overlay(alignment: .topTrailing) {
                    if window.isMinimized {
                        Image(systemName: "minus")
                            .font(.system(size: 11, weight: .bold))
                            .frame(width: 24, height: 24)
                            .background(.black.opacity(0.55), in: Circle())
                            .padding(10)
                    }
                }
        }
        .clipShape(
            RoundedRectangle(
                cornerRadius: isDockPreview ? 4 : 0,
                style: .continuous
            )
        )
        .padding(.horizontal, isDockPreview ? 8 : 0)
        .padding(.bottom, isDockPreview ? 8 : 0)
        .frame(width: cardWidth, height: previewHeight + captionHeight)
        .background(
            isDockPreview
                ? dockCardBackground
                : .black.opacity(0.28)
        )

        Group {
            if isDockPreview {
                baseCard
            } else {
                baseCard
                    .clipShape(
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                    )
                    .overlay {
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .stroke(
                                isSelected
                                    ? Color(nsColor: .controlAccentColor)
                                    : isHovered ? .white.opacity(0.36) : .white.opacity(0.12),
                                lineWidth: isSelected ? 4 : 1
                            )
                    }
                    .shadow(
                        color: .black.opacity(isSelected ? 0.35 : 0.18),
                        radius: 12,
                        y: 7
                    )
            }
        }
        .onHover { onHover($0) }
        .accessibilityLabel("\(window.appName), \(window.windowTitle)")
    }

    @ViewBuilder
    private var preview: some View {
        ZStack {
            staticPreview
                .frame(
                    width: displayedPreviewWidth,
                    height: displayedPreviewHeight
                )

            if !window.isMinimized, window.isOnscreen, window.windowIdentifier != nil, liveStreamManager != nil {
                LivePreviewSurfaceView(
                    windowIdentifier: window.windowIdentifier,
                    shouldFit: shouldFitPreview,
                    streamManager: liveStreamManager
                )
                .frame(
                    width: displayedPreviewWidth,
                    height: displayedPreviewHeight
                )
                .allowsHitTesting(false)
            }
        }
    }

    @ViewBuilder
    private var staticPreview: some View {
        if let image = window.preview {
            if shouldFitPreview {
                ZStack(alignment: .top) {
                    Image(nsImage: image)
                        .resizable()
                        .scaledToFill()
                        .frame(
                            width: displayedPreviewWidth,
                            height: displayedPreviewHeight
                        )
                        .clipped()
                        .blur(radius: 14)
                        .opacity(0.5)

                    Image(nsImage: image)
                        .resizable()
                        .scaledToFit()
                        .frame(
                            width: displayedPreviewWidth,
                            height: displayedPreviewHeight,
                            alignment: .top
                        )
                }
            } else {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFill()
            }
        } else {
            ZStack {
                LinearGradient(
                    colors: [.white.opacity(0.08), .white.opacity(0.02)],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
                Image(nsImage: window.appIcon)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 92, height: 92)
                    .opacity(0.8)
            }
        }
    }
}
