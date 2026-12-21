import CoreGraphics
import Foundation

public enum PreviewDimensions {
    public static func thumbnailPixelSize(
        sourceSize: CGSize,
        maxPixelWidth: CGFloat,
        maxPixelHeight: CGFloat
    ) -> CGSize {
        guard
            sourceSize.width > 0,
            sourceSize.height > 0,
            maxPixelWidth > 0,
            maxPixelHeight > 0
        else {
            return sourceSize
        }

        let scale = min(
            1.0,
            min(maxPixelWidth / sourceSize.width, maxPixelHeight / sourceSize.height)
        )
        return CGSize(
            width: max(1, (sourceSize.width * scale).rounded()),
            height: max(1, (sourceSize.height * scale).rounded())
        )
    }

    public static func streamPixelSize(
        windowSize: CGSize,
        targetHeight: CGFloat,
        maxWidth: CGFloat = 960,
        maxHeight: CGFloat = 540
    ) -> (width: Int, height: Int) {
        let aspectRatio: CGFloat
        if windowSize.width > 0, windowSize.height > 0 {
            aspectRatio = windowSize.width / windowSize.height
        } else {
            aspectRatio = 16.0 / 9.0
        }

        var height = min(max(targetHeight, 64), maxHeight)
        var width = height * aspectRatio
        if width > maxWidth {
            width = maxWidth
            height = width / aspectRatio
        }

        // Video and GPU surfaces align cleanly on even pixel dimensions.
        let evenWidth = max(2, Int(width.rounded()) & ~1)
        let evenHeight = max(2, Int(height.rounded()) & ~1)
        return (evenWidth, evenHeight)
    }
}
