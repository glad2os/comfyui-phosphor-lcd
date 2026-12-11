// The menu bar icon: a tiny phosphor LCD monitor with a fern sprout, drawn as pixel art in the app's colors.
import AppKit

enum StatusIcon {
    // 16 x 15 points, one point per character: F frame, S screen, I ink, . transparent.
    private static let art = [
        "FFFFFFFFFFFFFFFF",
        "FSSSSSSSSSSSSSSF",
        "FSSSSSSSISSSSSSF",
        "FSSSSSSIISSSSSSF",
        "FSSSSISSISSISSSF",
        "FSSSSSIIIIISSSSF",
        "FSSSISSSISSSISSF",
        "FSSSSIIIIIIISSSF",
        "FSSSSSSSISSSSSSF",
        "FSSSIIIIIIIIISSF",
        "FSSSSSSSSSSSSSSF",
        "FFFFFFFFFFFFFFFF",
        "......FFFF......",
        "....FFFFFFFF....",
        "................",
    ]

    static let image: NSImage = {
        let ink = NSColor(srgbRed: 0x5f / 255, green: 0xe3 / 255, blue: 0x7a / 255, alpha: 1)
        let screen = NSColor(srgbRed: 0x0b / 255, green: 0x1a / 255, blue: 0x10 / 255, alpha: 1)
        let h = art.count, w = art[0].count
        let img = NSImage(size: NSSize(width: w, height: h), flipped: true) { _ in
            for (y, row) in art.enumerated() {
                for (x, ch) in row.enumerated() {
                    switch ch {
                    case "F", "I": ink.setFill()
                    case "S": screen.setFill()
                    default: continue
                    }
                    NSRect(x: x, y: y, width: 1, height: 1).fill()
                }
            }
            return true
        }
        img.isTemplate = false  // keep the phosphor colors in light and dark menu bars
        img.accessibilityDescription = "Phosphor Desk"
        return img
    }()
}
