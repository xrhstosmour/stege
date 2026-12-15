import CoreGraphics

/// Where to cut an application icon so its tile fills the box it is drawn in.
///
/// macOS 26 icons leave a transparent margin around the tile. Measured on
/// every application running on one machine, the opaque area of a 128 pixel
/// icon spans about x 10 to 117 and y 11 to 119, roughly 85% of the square, so
/// an 18 point box showed a tile of about 15 points, smaller than the system
/// glyphs beside it. The margin is measured per icon rather than assumed,
/// because icons from older SDKs and Electron applications can already fill
/// their square, and a fixed factor would cut into them.
enum IconCrop {
    /// Alpha, out of 255, a pixel needs to count as part of the icon.
    ///
    /// About a tenth. Measured on the five applications with a Dock icon
    /// running on one macOS 26 machine, the longer side of the opaque area at
    /// 128 pixels was 116 for any alpha above 0, 110 above 8, 108 above 16, 106
    /// above 26 and 104 above 64 or 128. The difference between 0 and 104 is
    /// the faint shadow around the tile, which would put the margin back, and
    /// the tile's own antialiased edge is gone by 64. A tenth keeps that edge
    /// to within a pixel or two without counting the shadow.
    static let alphaThreshold: UInt8 = 26

    /// An opaque area shorter than this share of the canvas is a stray mark,
    /// not an icon, and cropping to it would blow a speck up into a smear.
    private static let smallestContentShare: CGFloat = 0.1

    /// The square to keep, in whole pixels when its inputs are.
    ///
    /// It holds the whole of `opaque` and is centred on it, slid back inside
    /// `canvas` where centring would push it off an edge. A wide or tall shape
    /// gets a square around its longer side, so the crop never cuts into the
    /// content. A missing, empty or nearly empty `opaque` keeps the full
    /// canvas.
    static func square(canvas: CGSize, opaque: CGRect?) -> CGRect {
        let whole = CGRect(origin: .zero, size: canvas)
        let shortest = min(canvas.width, canvas.height)
        guard let opaque, !opaque.isEmpty else { return whole }

        let side = max(opaque.width, opaque.height)
        guard side >= shortest * smallestContentShare else { return whole }
        guard side < shortest else { return whole }

        // Rounding the centred origin down can leave the far edge one pixel
        // short of the content, so it is pinned between the two edges.
        let centred = ((opaque.midX - side / 2).rounded(.down),
                       (opaque.midY - side / 2).rounded(.down))
        let x = clamp(centred.0, lowest: opaque.maxX - side, highest: opaque.minX)
        let y = clamp(centred.1, lowest: opaque.maxY - side, highest: opaque.minY)
        return CGRect(
            x: clamp(x, lowest: 0, highest: canvas.width - side),
            y: clamp(y, lowest: 0, highest: canvas.height - side),
            width: side, height: side)
    }

    private static func clamp(
        _ value: CGFloat, lowest: CGFloat, highest: CGFloat
    ) -> CGFloat {
        min(max(value, lowest), highest)
    }
}
