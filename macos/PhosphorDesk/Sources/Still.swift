// The system wallpaper under the live one: a still frame of the same art at the screen's native size, with the
// glow and scanlines baked in. It shows on the lock screen, in Mission Control and whenever the app is off,
// so switching between them is seamless. The wallpaper that was there before is remembered and restored.
import AppKit
import CoreImage
import ImageIO
import UniformTypeIdentifiers

enum Still {
    private static let originalKey = "originalWallpaper"

    /// Scanline mask, `width` x `height` physical pixels: the last row of every LCD row at 1 - strength.
    static func scanlines(width: Int, height: Int, scale: Int, strength: Double) -> CGImage {
        let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.setFillColor(gray: 0, alpha: CGFloat(strength))
        // CG rows count from the bottom; with a height that is a multiple of `scale` these are the bottom rows of each LCD row.
        for y in stride(from: 0, to: height, by: scale) { ctx.fill(CGRect(x: 0, y: y, width: width, height: 1)) }
        return ctx.makeImage()!
    }

    /// Composes the still for one screen: nearest upscale, screen-blended glow, scanlines, cropped like the live layers.
    static func compose(lcd: CGImage, g: Geometry, render: Config.Render) -> CGImage? {
        let ctx = CIContext(options: [.workingColorSpace: lcd.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB)!])
        let s = CGFloat(g.scale)
        var img = CIImage(cgImage: lcd).samplingNearest().transformed(by: CGAffineTransform(scaleX: s, y: s))
        if render.glow > 0, render.glowStrength > 0 {
            let blur = img.clampedToExtent().applyingGaussianBlur(sigma: render.glow * Double(g.scale)).cropped(to: img.extent)
            let screened = blur.applyingFilter("CIScreenBlendMode", parameters: [kCIInputBackgroundImageKey: img])
            img = img.applyingFilter("CIDissolveTransition", parameters: [kCIInputTargetImageKey: screened, kCIInputTimeKey: render.glowStrength])
        }
        if render.scanlines > 0 {
            // A black layer whose alpha is the scanline mask, composited over the picture.
            let mask = CIImage(cgImage: scanlines(width: g.lcdW * g.scale, height: g.lcdH * g.scale, scale: g.scale, strength: render.scanlines))
            img = mask.composited(over: img)
        }
        let crop = CGRect(x: g.offX, y: g.offY, width: g.physW, height: g.physH)
        return ctx.createCGImage(img.cropped(to: crop).transformed(by: CGAffineTransform(translationX: -CGFloat(g.offX), y: -CGFloat(g.offY))),
                                 from: CGRect(x: 0, y: 0, width: g.physW, height: g.physH))
    }

    /// Writes the still under a new name (the system caches wallpapers by URL) and sets it on every screen.
    static func setSystemWallpaper(_ image: CGImage) {
        let ws = NSWorkspace.shared
        let defaults = UserDefaults.standard
        if defaults.dictionary(forKey: originalKey) == nil {
            var original: [String: String] = [:]
            for screen in NSScreen.screens {
                if let url = ws.desktopImageURL(for: screen), !url.path.hasPrefix(Paths.stills.path) { original[screen.localizedName] = url.path }
            }
            defaults.set(original, forKey: originalKey)
        }
        let url = Paths.stills.appendingPathComponent("still-\(Int(Date().timeIntervalSince1970)).png")
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else { return }
        CGImageDestinationAddImage(dest, image, nil)
        guard CGImageDestinationFinalize(dest) else { return }
        for screen in NSScreen.screens {
            try? ws.setDesktopImageURL(url, for: screen, options: [.imageScaling: NSImageScaling.scaleProportionallyUpOrDown.rawValue, .allowClipping: true])
        }
        // Keep only the newest few stills.
        let old = ((try? FileManager.default.contentsOfDirectory(at: Paths.stills, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.lastPathComponent.hasPrefix("still-") && $0 != url }.sorted { $0.path > $1.path }.dropFirst(2)
        old.forEach { try? FileManager.default.removeItem(at: $0) }
    }

    /// Puts back the wallpaper each screen had before Phosphor Desk set one.
    static func restoreSystemWallpaper() {
        guard let original = UserDefaults.standard.dictionary(forKey: originalKey) as? [String: String] else { return }
        for screen in NSScreen.screens {
            if let path = original[screen.localizedName] ?? original.values.first, FileManager.default.fileExists(atPath: path) {
                try? NSWorkspace.shared.setDesktopImageURL(URL(fileURLWithPath: path), for: screen, options: [:])
            }
        }
        UserDefaults.standard.removeObject(forKey: originalKey)
    }
}
