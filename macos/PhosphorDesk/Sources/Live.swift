// The live wallpaper: a borderless window at desktop level on the main screen, under the icons, that lets
// clicks through. Four layers: the LCD at its own resolution scaled up with nearest neighbour, a blurred copy
// screen-blended on top (glow), scanlines and a refresh band. Pauses while the desktop is covered.
import AppKit
import QuartzCore

/// Where the LCD sits on a screen: an integer upscale of whole physical pixels, overhang split evenly.
struct Geometry: Equatable {
    let physW: Int, physH: Int, backing: CGFloat
    let scale: Int, lcdW: Int, lcdH: Int
    let offX: Int, offY: Int                  // physical pixels of LCD that fall off the left and bottom edges
    let margins: (top: Int, bottom: Int, side: Int)

    init(screen: NSScreen, lcdWidth: Int) {
        backing = screen.backingScaleFactor
        physW = Int(screen.frame.width * backing)
        physH = Int(screen.frame.height * backing)
        let s = max(1, Int((Double(physW) / Double(max(lcdWidth, 64))).rounded()))
        scale = s
        lcdW = (physW + s - 1) / s
        lcdH = (physH + s - 1) / s
        offX = (lcdW * s - physW) / 2
        offY = (lcdH * s - physH) / 2
        // Keep the panel clear of the menu bar and the Dock: their size in LCD pixels plus PhosphorReadout's margin of 4.
        let menuBar = screen.frame.maxY - screen.visibleFrame.maxY
        let dock = screen.visibleFrame.minY - screen.frame.minY
        let b = backing
        let toLCD = { (pt: CGFloat) in Int((pt * b / CGFloat(s)).rounded(.up)) }
        margins = (toLCD(menuBar) + 4, toLCD(dock) + 4, 4)
    }

    static func == (a: Geometry, b: Geometry) -> Bool {
        a.physW == b.physW && a.physH == b.physH && a.backing == b.backing && a.scale == b.scale && a.margins == b.margins
    }
}

final class LiveWallpaper {
    private(set) var lcd: LCDScreen?
    private(set) var geometry: Geometry?
    private var config = Config()
    private var window: NSWindow?
    private let lcdLayer = CALayer(), glowLayer = CALayer(), scanLayer = CALayer(), bandLayer = CAGradientLayer()
    private var scanOrigin = CGPoint.zero
    private var timer: Timer?
    private var tick = 0
    private var visible = false
    var readings = Readings()
    /// Called once a second while running, so the owner can sample sensors only when someone sees them.
    var onSecond: (() -> Void)?

    init() {
        NotificationCenter.default.addObserver(forName: NSWindow.didChangeOcclusionStateNotification, object: nil, queue: .main) { [weak self] note in
            if note.object as? NSWindow === self?.window { self?.updateRunning() }
        }
        let ws = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.screensDidSleepNotification, NSWorkspace.screensDidWakeNotification, NSWorkspace.activeSpaceDidChangeNotification] {
            ws.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in self?.updateRunning() }
        }
    }

    /// Rebuilds the LCD and layers for this config and image. `enabled` false hides the window and stops the timer.
    func apply(_ config: Config, image: CGImage?) {
        self.config = config
        guard config.enabled, let image, let screen = NSScreen.main else {
            hide()
            return
        }
        let g = Geometry(screen: screen, lcdWidth: config.render.lcdWidth)
        geometry = g
        let space = screen.colorSpace?.cgColorSpace ?? CGColorSpace(name: CGColorSpace.sRGB)!
        lcd = LCDScreen(source: image, width: g.lcdW, height: g.lcdH, render: config.render, boil: config.animation.boil, colorSpace: space)
        let w = window ?? makeWindow()
        w.setFrame(screen.frame, display: false)
        w.backgroundColor = LCDScreen.nsColor(hex: config.render.screen, fallback: 0x0b1a10)
        layout(in: w, screen: screen, g: g)
        window = w
        tick = 0
        renderLCD()
        w.orderFront(nil)
        updateRunning()
    }

    func hide() {
        window?.orderOut(nil)
        timer?.invalidate()
        timer = nil
    }

    /// The current LCD frame without boiling, for the system wallpaper still.
    func stillLCD() -> CGImage? {
        lcd?.render(step: nil, panel: config.readout.enabled ? panelLines(cursor: false) : [], corner: config.readout.corner, margins: geometry!.margins)
    }

    private func makeWindow() -> NSWindow {
        let w = NSWindow(contentRect: .zero, styleMask: .borderless, backing: .buffered, defer: false)
        w.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopWindow)))
        w.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenNone]
        w.ignoresMouseEvents = true
        w.isReleasedWhenClosed = false
        let view = NSView()
        view.wantsLayer = true
        view.layerUsesCoreImageFilters = true
        w.contentView = view
        for layer in [lcdLayer, glowLayer, scanLayer, bandLayer] as [CALayer] { view.layer!.addSublayer(layer) }
        return w
    }

    private func layout(in w: NSWindow, screen: NSScreen, g: Geometry) {
        let px = 1 / g.backing
        let size = CGSize(width: CGFloat(g.lcdW * g.scale) * px, height: CGFloat(g.lcdH * g.scale) * px)
        let frame = CGRect(origin: CGPoint(x: -CGFloat(g.offX) * px, y: -CGFloat(g.offY) * px), size: size)
        let r = config.render, a = config.animation
        CATransaction.begin(); CATransaction.setDisableActions(true)
        lcdLayer.frame = frame
        lcdLayer.magnificationFilter = .nearest
        glowLayer.frame = frame
        glowLayer.magnificationFilter = .nearest
        glowLayer.isHidden = r.glow <= 0 || r.glowStrength <= 0
        glowLayer.filters = [CIFilter(name: "CIGaussianBlur", parameters: [kCIInputRadiusKey: r.glow * Double(g.scale)])!]
        glowLayer.compositingFilter = CIFilter(name: "CIScreenBlendMode")
        glowLayer.opacity = Float(r.glowStrength)
        // Scanlines: the last physical row of every LCD row darkened; one LCD row taller so it can crawl.
        scanLayer.isHidden = r.scanlines <= 0
        scanLayer.contents = r.scanlines > 0 ? Still.scanlines(width: 1, height: (g.lcdH + 1) * g.scale, scale: g.scale, strength: r.scanlines) : nil
        scanLayer.contentsScale = g.backing
        scanLayer.magnificationFilter = .nearest
        scanOrigin = CGPoint(x: frame.minX, y: frame.minY - CGFloat(g.scale) * px)
        scanLayer.frame = CGRect(origin: scanOrigin, size: CGSize(width: size.width, height: size.height + CGFloat(g.scale) * px))
        // Refresh band: a soft lighter stripe, screen-blended, that sweeps down once per 4 s loop.
        bandLayer.isHidden = !a.refreshBandOn || a.refreshBand <= 0
        let band = LCDScreen.nsColor(hex: r.ink, fallback: 0x5fe37a, alpha: CGFloat(a.refreshBand)).cgColor
        bandLayer.colors = [NSColor.clear.cgColor, band, NSColor.clear.cgColor]
        bandLayer.compositingFilter = CIFilter(name: "CIScreenBlendMode")
        bandLayer.frame = CGRect(x: 0, y: screen.frame.height, width: screen.frame.width, height: 160 * px)
        CATransaction.commit()
    }

    private func updateRunning() {
        let run = config.enabled && (window?.isVisible ?? false) && (window?.occlusionState.contains(.visible) ?? false)
        visible = run
        if run, timer == nil {
            let fps = Double(min(max(config.animation.fps, 1), 60))
            timer = Timer.scheduledTimer(withTimeInterval: 1 / fps, repeats: true) { [weak self] _ in self?.step() }
            timer?.tolerance = 0.2 / fps
        } else if !run {
            timer?.invalidate()
            timer = nil
        }
    }

    private func step() {
        guard let g = geometry, let w = window else { return }
        tick += 1
        let a = config.animation, fps = max(config.animation.fps, 1)
        let loop = 4 * fps
        if tick % fps == 0 { onSecond?() }
        let boilStep = a.boil > 0 && tick % max(a.boilEvery, 1) == 0
        let cursorStep = tick % max(fps / 2, 1) == 0
        if boilStep || cursorStep { renderLCD() }
        let t = CGFloat(tick % loop) / CGFloat(loop)
        CATransaction.begin(); CATransaction.setDisableActions(true)
        let flicker = 1 + a.flicker * sin(6 * .pi * t) + a.flicker / 2 * sin(14 * .pi * t)
        glowLayer.opacity = Float(config.render.glowStrength * flicker)
        if a.scanlineCrawl {  // one physical pixel every third of a second
            scanLayer.frame.origin.y = scanOrigin.y + CGFloat((tick / max(fps / 3, 1)) % g.scale) / g.backing
        }
        let h = w.frame.height
        bandLayer.frame.origin.y = h - (t * 1.4 - 0.2) * h - bandLayer.frame.height / 2
        CATransaction.commit()
    }

    private func renderLCD() {
        guard let lcd, let g = geometry else { return }
        let a = config.animation
        let lines = config.readout.enabled ? panelLines(cursor: (tick / max(a.fps / 2, 1)) % 2 == 0) : []
        let img = lcd.render(step: a.boil > 0 ? tick / max(a.boilEvery, 1) : nil, panel: lines, corner: config.readout.corner, margins: g.margins)
        CATransaction.begin(); CATransaction.setDisableActions(true)
        lcdLayer.contents = img
        glowLayer.contents = img
        CATransaction.commit()
    }

    func panelLines(cursor: Bool) -> [String] {
        func f(_ v: Double?, _ fmt: String) -> String { v.map { String(format: fmt, $0) } ?? "  --" }
        let r = readings
        var lines: [String] = []
        for field in config.readout.fields {
            switch field {
            case "TMP": lines.append("TMP  " + f(r.socTemp, "%4.1f") + " \u{b0}C")
            case "CPU": lines.append("CPU  " + f(r.cpuLoad, "%4.0f") + " %")
            case "GPU": lines.append("GPU  " + f(r.gpuLoad, "%4.0f") + " %")
            case "MEM": lines.append("MEM  " + f(r.memUsedGB, "%4.1f") + " GB")
            case "PWR": lines.append("PWR  " + f(r.powerW, "%4.1f") + " W")
            case "FAN": lines.append("FAN  " + f(r.fanRPM, "%4.0f") + " rpm")
            case "BAT": if let b = r.battery { lines.append("BAT  " + String(format: "%4d", b) + " %") }
            case "CLK":
                let df = DateFormatter()
                df.dateFormat = "HH:mm"
                lines.append("CLK " + df.string(from: Date()))
            default: break
            }
        }
        guard !lines.isEmpty else { return [] }
        let width = lines.map(\.count).max()!
        // The cursor slot is always there, so the panel keeps its width while it blinks.
        lines[lines.count - 1] = lines[lines.count - 1].padding(toLength: width, withPad: " ", startingAt: 0) + (cursor ? "_" : " ")
        return lines
    }
}
