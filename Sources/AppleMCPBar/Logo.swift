import AppKit

/// The apple-mcp mark: a two-row reminders list whose first bullet is an AI sparkle and whose second is a check mark.
/// Drawn in the same system as Chatty's `>_` mark: 24-unit box, round strokes, warm near-black tile with an off-white glyph.
/// assets/logo.svg is generated from `tileSVG`; keep them in sync.
enum Logo {
    /// 4-point sparkle centred at (cx, cy) with radius r (slightly softened tips via the 1-unit stroke).
    private static func sparkle(_ cx: Double, _ cy: Double, _ r: Double, color: String) -> String {
        let c = r * 0.08
        return """
        <path fill="\(color)" stroke="\(color)" stroke-width="1" d="M\(cx) \(cy - r)Q\(cx + c) \(cy - c) \(cx + r) \(cy)\
        Q\(cx + c) \(cy + c) \(cx) \(cy + r)Q\(cx - c) \(cy + c) \(cx - r) \(cy)Q\(cx - c) \(cy - c) \(cx) \(cy - r)Z"/>
        """
    }

    /// The glyph in a 24-unit box. Stopped: the sparkle becomes an empty reminder circle.
    private static func glyph(color: String, running: Bool = true) -> String {
        let bullet = running ? sparkle(6.6, 7.5, 3.4, color: color) : #"<circle cx="6.6" cy="7.5" r="2.5"/>"#
        return bullet + #"<path d="M12.5 7.5h8"/><path d="M4.9 16.4l1.6 1.6 3-3.2"/><path d="M12.5 16.5h8"/>"#
    }

    /// Monochrome template glyph for the menu bar; macOS tints it for light/dark menu bars.
    static func menuBar(running: Bool) -> NSImage {
        let svg = """
        <svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" width="18" height="18" fill="none" \
        stroke="black" stroke-width="2.2" stroke-linecap="round" stroke-linejoin="round" \
        opacity="\(running ? "1" : "0.5")">\(glyph(color: "black", running: running))</svg>
        """
        let image = NSImage(data: Data(svg.utf8)) ?? NSImage(systemSymbolName: "checklist", accessibilityDescription: nil)!
        image.isTemplate = true
        image.accessibilityDescription = running ? "apple-mcp running" : "apple-mcp stopped"
        return image
    }

    /// The app tile as SVG (512-unit canvas), following Chatty's icon recipe.
    static func tileSVG() -> String {
        let tile = "#252422", ink = "#f9f8f7"
        let S = 512.0, inset = S * 0.04, T = S - 2 * inset, r = T * 5.5 / 24
        let scale = T * 0.62 / 24
        let tx = S / 2 - 12.7 * scale, ty = S / 2 - 12.75 * scale  // centre the glyph's ink, not its box
        return """
        <svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 512 512" width="512" height="512">
          <defs>
            <radialGradient id="lift" cx="50%" cy="0%" r="85%">
              <stop offset="0" stop-color="\(ink)" stop-opacity="0.15"/>
              <stop offset="1" stop-color="\(ink)" stop-opacity="0"/>
            </radialGradient>
          </defs>
          <rect x="\(inset)" y="\(inset)" width="\(T)" height="\(T)" rx="\(r)" fill="\(tile)"/>
          <rect x="\(inset)" y="\(inset)" width="\(T)" height="\(T)" rx="\(r)" fill="url(#lift)"/>
          <rect x="\(inset + 1.5)" y="\(inset + 1.5)" width="\(T - 3)" height="\(T - 3)" rx="\(r - 1.5)" fill="none" stroke="#ffffff" stroke-opacity="0.08" stroke-width="3"/>
          <g transform="translate(\(tx) \(ty)) scale(\(scale))" fill="none" stroke="\(ink)" stroke-width="2.4" stroke-linecap="round" stroke-linejoin="round">\(glyph(color: ink))</g>
        </svg>
        """
    }

    /// Full-color app logo (used in the panel header).
    static let color: NSImage = NSImage(data: Data(tileSVG().utf8)) ?? NSImage()
}
