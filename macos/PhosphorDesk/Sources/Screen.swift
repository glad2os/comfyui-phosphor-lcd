// The LCD itself: line art -> luminance levels -> 1-bit dither with a little per-step noise ("boiling"),
// plus the sensor panel, painted in two colors at LCD resolution. Same math as the node pack and
// tools/phosphor.py video: PhosphorQuantize's threshold remap, Floyd-Steinberg or Bayer, PhosphorReadout's panel.
import CoreGraphics
import Foundation

enum Dither: String, CaseIterable {
    case floydSteinberg = "floyd-steinberg", bayer4 = "bayer-4"
}

final class LCDScreen {
    static let inkSRGB: [CGFloat] = [0x5f / 255, 0xe3 / 255, 0x7a / 255, 1]
    static let screenSRGB: [CGFloat] = [0x0b / 255, 0x1a / 255, 0x10 / 255, 1]
    static let threshold = 0.42
    static let noiseSigma: Float = 7      // grey levels, as video --boil
    static let noiseFields = 8

    let width: Int, height: Int
    // Pixels are written in the display's color space, so Core Animation uploads them without a per-frame conversion.
    private let colorSpace: CGColorSpace
    private let ink: UInt32, paper: UInt32
    private var level: [Float]            // 0...255 after the threshold remap
    private var noise: [[Float]] = []
    private var buffer: [Float]
    private var pixels: [UInt32]
    private let bayer: [Float]

    init(source: CGImage, width: Int, height: Int, colorSpace: CGColorSpace) {
        self.width = width
        self.height = height
        self.colorSpace = colorSpace.model == .rgb ? colorSpace : CGColorSpace(name: CGColorSpace.sRGB)!
        ink = LCDScreen.pixel(LCDScreen.inkSRGB, in: self.colorSpace)
        paper = LCDScreen.pixel(LCDScreen.screenSRGB, in: self.colorSpace)
        level = LCDScreen.levels(of: source, width: width, height: height)
        buffer = [Float](repeating: 0, count: width * height)
        pixels = [UInt32](repeating: 0, count: width * height)
        // Bayer 4x4 thresholds (m + 0.5) / 16, the node's matrix, scaled to grey levels.
        bayer = [0, 8, 2, 10, 12, 4, 14, 6, 3, 11, 1, 9, 15, 7, 13, 5].map { ($0 + 0.5) / 16 * 255 }
        var rng = SystemRandomNumberGenerator()
        for _ in 0..<LCDScreen.noiseFields {
            // Sum of three uniforms is close enough to a gaussian for grain.
            noise.append((0..<(width * height)).map { _ in
                (Float.random(in: -1...1, using: &rng) + Float.random(in: -1...1, using: &rng) + Float.random(in: -1...1, using: &rng)) * LCDScreen.noiseSigma
            })
        }
    }

    /// Aspect-fill the source into a grey buffer (center crop) and remap like PhosphorQuantize with threshold 0.42.
    private static func levels(of image: CGImage, width: Int, height: Int) -> [Float] {
        var grey = [UInt8](repeating: 255, count: width * height)
        let scale = max(Double(width) / Double(image.width), Double(height) / Double(image.height))
        let w = Double(image.width) * scale, h = Double(image.height) * scale
        grey.withUnsafeMutableBytes { raw in
            let ctx = CGContext(data: raw.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width,
                                space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)!
            ctx.interpolationQuality = .high
            ctx.draw(image, in: CGRect(x: (Double(width) - w) / 2, y: (Double(height) - h) / 2, width: w, height: h))
        }
        let t = threshold
        return grey.map { v in
            let y = Double(v) / 255
            let l = t <= 0.5 ? y / (2 * t) : 1 - (1 - y) / (2 * (1 - t))
            return Float(min(max(l, 0), 1) * 255)
        }
    }

    /// One frame: dither with noise field `step` (nil: no boiling), then the panel. Returns an RGBA image.
    func render(dither: Dither, step: Int?, panel: [String], marginTop: Int, marginRight: Int) -> CGImage {
        let n = width, h = height, ink = ink, paper = paper
        let field: [Float]? = step.map { noise[$0 % noise.count] }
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
            switch dither {
            case .floydSteinberg:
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
            case .bayer4:
                bayer.withUnsafeBufferPointer { t in
                    for y in 0..<h {
                        for x in 0..<n {
                            let i = y * n + x
                            px[i] = buf[i] >= t[(y & 3) * 4 + (x & 3)] ? paper : ink
                        }
                    }
                }
            }
        }
        }
        }
        drawPanel(panel, marginTop: marginTop, marginRight: marginRight)
        return image()
    }

    /// PhosphorReadout's layout: 2 px padding, 1 px frame, screen-colored fill, top-right corner.
    private func drawPanel(_ lines: [String], marginTop: Int, marginRight: Int) {
        guard !lines.isEmpty else { return }
        let cols = lines.map(\.unicodeScalars.count).max()!
        let pad = 2
        let w = cols * PixelFont.width + 2 * pad
        let h = lines.count * PixelFont.height + (lines.count - 1) * PixelFont.lineGap + 2 * pad
        let x0 = width - marginRight - w, y0 = marginTop
        for y in max(0, y0)..<min(height, y0 + h) {
            for x in max(0, x0)..<min(width, x0 + w) {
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

    /// An sRGB color as an RGBX pixel in `space` (memory order R, G, B, X).
    private static func pixel(_ srgb: [CGFloat], in space: CGColorSpace) -> UInt32 {
        let color = CGColor(colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!, components: srgb)!
        let c = color.converted(to: space, intent: .defaultIntent, options: nil)?.components ?? srgb
        let byte = { (v: CGFloat) in UInt32((min(max(v, 0), 1) * 255).rounded()) }
        return (byte(c[0]) << 24 | byte(c[1]) << 16 | byte(c[2]) << 8 | 0xff).bigEndian
    }
}
