// The LCD itself: line art -> luminance levels -> 1-bit dither with a little per-step noise ("boiling"),
// plus the sensor panel, painted in two colors at LCD resolution. Same math as the node pack and
// tools/phosphor.py video: PhosphorQuantize's threshold remap and dithers, PhosphorReadout's panel.
import AppKit
import CoreGraphics

final class LCDScreen {
    static let noiseFields = 8

    let width: Int, height: Int
    // Pixels are written in the display's color space, so Core Animation uploads them without a per-frame conversion.
    let colorSpace: CGColorSpace
    private let ink: UInt32, paper: UInt32
    private let dither: String
    private var level: [Float]            // 0...255 after the threshold remap
    private var noise: [[Float]] = []
    private var buffer: [Float]
    private var pixels: [UInt32]
    private let ordered: [Float]          // Bayer thresholds in grey levels, empty for the other dithers
    private let orderedSize: Int

    init(source: CGImage, width: Int, height: Int, render: Config.Render, boil: Double, colorSpace: CGColorSpace) {
        self.width = width
        self.height = height
        self.colorSpace = colorSpace.model == .rgb ? colorSpace : CGColorSpace(name: CGColorSpace.sRGB)!
        ink = LCDScreen.pixel(hex: render.ink, fallback: 0x5fe37a, in: self.colorSpace)
        paper = LCDScreen.pixel(hex: render.screen, fallback: 0x0b1a10, in: self.colorSpace)
        dither = Config.dithers.contains(render.dither) ? render.dither : "floyd-steinberg"
        level = LCDScreen.levels(of: source, width: width, height: height, threshold: min(max(render.threshold, 0.01), 0.99))
        buffer = [Float](repeating: 0, count: width * height)
        pixels = [UInt32](repeating: 0, count: width * height)
        if dither.hasPrefix("bayer-"), let n = Int(dither.dropFirst(6)) {
            // The node's matrix: recursive 2x2 Bayer, thresholds (m + 0.5) / n^2.
            var m: [[Int]] = [[0]]
            while m.count < n {
                m = m.map { r in r.map { 4 * $0 } + r.map { 4 * $0 + 2 } } + m.map { r in r.map { 4 * $0 + 3 } + r.map { 4 * $0 + 1 } }
            }
            ordered = m.flatMap { $0 }.map { (Float($0) + 0.5) / Float(n * n) * 255 }
            orderedSize = n
        } else {
            ordered = []
            orderedSize = 0
        }
        if boil > 0 {
            var rng = SystemRandomNumberGenerator()
            let sigma = Float(boil)
            for _ in 0..<LCDScreen.noiseFields {
                // Sum of three uniforms is close enough to a gaussian for grain.
                noise.append((0..<(width * height)).map { _ in
                    (Float.random(in: -1...1, using: &rng) + Float.random(in: -1...1, using: &rng) + Float.random(in: -1...1, using: &rng)) * sigma
                })
            }
        }
    }

    /// Aspect-fill the source into a grey buffer (center crop) and apply PhosphorQuantize's threshold remap.
    private static func levels(of image: CGImage, width: Int, height: Int, threshold t: Double) -> [Float] {
        var grey = [UInt8](repeating: 255, count: width * height)
        let scale = max(Double(width) / Double(image.width), Double(height) / Double(image.height))
        let w = Double(image.width) * scale, h = Double(image.height) * scale
        grey.withUnsafeMutableBytes { raw in
            let ctx = CGContext(data: raw.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width,
                                space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)!
            ctx.interpolationQuality = .high
            ctx.draw(image, in: CGRect(x: (Double(width) - w) / 2, y: (Double(height) - h) / 2, width: w, height: h))
        }
        return grey.map { v in
            let y = Double(v) / 255
            let l = t <= 0.5 ? y / (2 * t) : 1 - (1 - y) / (2 * (1 - t))
            return Float(min(max(l, 0), 1) * 255)
        }
    }

    /// One frame: dither with noise field `step` (nil: no boiling), then the panel. Returns an RGBX image.
    func render(step: Int?, panel: [String], corner: String, margins: (top: Int, bottom: Int, side: Int)) -> CGImage {
        let n = width, h = height, ink = ink, paper = paper, size = orderedSize
        let field: [Float]? = noise.isEmpty ? nil : step.map { noise[$0 % noise.count] }
        // Unsafe buffers: the checked array accessors cost more than the dither itself at ~500k pixels.
        level.withUnsafeBufferPointer { level in
        buffer.withUnsafeMutableBufferPointer { buf in
        pixels.withUnsafeMutableBufferPointer { px in
            if let field {
                field.withUnsafeBufferPointer { noise in
                    // Near-white paper never boils: noise there sprinkles stray dots over the blank screen.
                    for i in 0..<(n * h) { buf[i] = level[i] >= 240 ? level[i] : level[i] + noise[i] }
                }
            } else {
                for i in 0..<(n * h) { buf[i] = level[i] }
            }
            if dither == "floyd-steinberg" {
                for y in 0..<h {
                    let last = y + 1 == h
                    for x in 0..<n {
                        let i = y * n + x
                        let isPaper = buf[i] >= 127.5
                        px[i] = isPaper ? paper : ink
                        let e = buf[i] - (isPaper ? 255 : 0)
                        if x + 1 < n { buf[i + 1] += e * (7 / 16) }
                        if !last {
                            if x > 0 { buf[i + n - 1] += e * (3 / 16) }
                            buf[i + n] += e * (5 / 16)
                            if x + 1 < n { buf[i + n + 1] += e * (1 / 16) }
                        }
                    }
                }
            } else if size > 0 {
                ordered.withUnsafeBufferPointer { t in
                    for y in 0..<h {
                        let row = (y % size) * size
                        for x in 0..<n {
                            let i = y * n + x
                            px[i] = buf[i] >= t[row + x % size] ? paper : ink
                        }
                    }
                }
            } else {  // "none": a plain threshold at mid-grey
                for i in 0..<(n * h) { px[i] = buf[i] >= 127.5 ? paper : ink }
            }
        }
        }
        }
        drawPanel(panel, corner: corner, margins: margins)
        return image()
    }

    /// PhosphorReadout's layout: 2 px padding, 1 px frame, screen-colored fill, in the given corner.
    private func drawPanel(_ lines: [String], corner: String, margins: (top: Int, bottom: Int, side: Int)) {
        guard !lines.isEmpty else { return }
        let cols = lines.map(\.unicodeScalars.count).max()!
        let pad = 2
        let w = cols * PixelFont.width + 2 * pad
        let h = lines.count * PixelFont.height + (lines.count - 1) * PixelFont.lineGap + 2 * pad
        let x0 = corner.hasSuffix("left") ? margins.side : width - margins.side - w
        let y0 = corner.hasPrefix("top") ? margins.top : height - margins.bottom - h
        for y in max(0, y0)..<max(max(0, y0), min(height, y0 + h)) {
            for x in max(0, x0)..<max(max(0, x0), min(width, x0 + w)) {
                let edge = y == y0 || y == y0 + h - 1 || x == x0 || x == x0 + w - 1
                pixels[y * width + x] = edge ? ink : paper
            }
        }
        for (row, line) in lines.enumerated() {
            for (col, ch) in line.unicodeScalars.enumerated() {
                let glyph = PixelFont.glyphs[ch.value] ?? PixelFont.glyphs[63]!  // '?' for anything else, as the node does
                let gx = x0 + pad + col * PixelFont.width
                let gy = y0 + pad + row * (PixelFont.height + PixelFont.lineGap)
                for (dy, bits) in glyph.enumerated() where bits != 0 {
                    for dx in 0..<PixelFont.width where bits & (1 << (5 - dx)) != 0 {
                        let x = gx + dx, y = gy + dy
                        if x >= 0, x < width, y >= 0, y < height { pixels[y * width + x] = ink }
                    }
                }
            }
        }
    }

    private func image() -> CGImage {
        let data = pixels.withUnsafeBufferPointer { Data(buffer: $0) } as CFData
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                       space: colorSpace,
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue),
                       provider: CGDataProvider(data: data)!, decode: nil, shouldInterpolate: false, intent: .defaultIntent)!
    }

    /// A "#rrggbb" sRGB color as an RGBX pixel in `space` (memory order R, G, B, X).
    private static func pixel(hex: String, fallback: UInt32, in space: CGColorSpace) -> UInt32 {
        let rgb = parseHex(hex) ?? fallback
        let srgb = [CGFloat((rgb >> 16) & 0xff) / 255, CGFloat((rgb >> 8) & 0xff) / 255, CGFloat(rgb & 0xff) / 255, 1]
        let color = CGColor(colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!, components: srgb)!
        let c = color.converted(to: space, intent: .defaultIntent, options: nil)?.components ?? srgb
        let byte = { (v: CGFloat) in UInt32((min(max(v, 0), 1) * 255).rounded()) }
        return (byte(c[0]) << 24 | byte(c[1]) << 16 | byte(c[2]) << 8 | 0xff).bigEndian
    }

    static func parseHex(_ hex: String) -> UInt32? {
        let s = hex.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "#", with: "")
        guard s.count == 6, let v = UInt32(s, radix: 16) else { return nil }
        return v
    }

    static func nsColor(hex: String, fallback: UInt32, alpha: CGFloat = 1) -> NSColor {
        let v = parseHex(hex) ?? fallback
        return NSColor(srgbRed: CGFloat((v >> 16) & 0xff) / 255, green: CGFloat((v >> 8) & 0xff) / 255, blue: CGFloat(v & 0xff) / 255, alpha: alpha)
    }
}
