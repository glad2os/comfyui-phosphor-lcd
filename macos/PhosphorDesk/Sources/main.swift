// Phosphor Desk: a live green phosphor LCD on the desktop, under the icons, with real sensor values.
// A borderless window at desktop level holds four layers: the LCD at its own resolution scaled up with
// nearest neighbour, a blurred copy screen-blended on top (glow), scanlines and a refresh band.
import AppKit
import QuartzCore

let fps = 12.0
let loopFrames = 48            // flicker and refresh band repeat every 4 s
let boilEvery = 2              // re-dither every 2 frames
let glowStrength: Float = 0.3
let scanStrength: CGFloat = 0.3

final class Desktop: NSObject, NSApplicationDelegate {
    private var window: NSWindow?
    private var lcd: LCDScreen?
    private var lcdLayer = CALayer(), glowLayer = CALayer(), scanLayer = CALayer(), bandLayer = CAGradientLayer()
    private var scale = 3, marginTop = 4
    private var pixel: CGFloat = 1                 // one physical pixel in points
    private var scanOrigin = CGPoint.zero
    private var timer: Timer?
    private var tick = 0

    private let sensors = Sensors()
    private let sensorQueue = DispatchQueue(label: "sensors", qos: .utility)
    private var readings = Readings()

    private var dither = Dither(rawValue: UserDefaults.standard.string(forKey: "dither") ?? "") ?? .floydSteinberg {
        didSet { UserDefaults.standard.set(dither.rawValue, forKey: "dither"); rebuildMenu() }
    }
    private var boil = UserDefaults.standard.object(forKey: "boil") as? Bool ?? true {
        didSet { UserDefaults.standard.set(boil, forKey: "boil"); rebuildMenu() }
    }
    private var paused = false { didSet { rebuildMenu(); updateRunning() } }
    private var statusItem: NSStatusItem!

    func applicationDidFinishLaunching(_ note: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.button?.image = NSImage(systemSymbolName: "display", accessibilityDescription: "Phosphor Desk")
        rebuildMenu()
        build()
        let center = NotificationCenter.default, ws = NSWorkspace.shared.notificationCenter
        center.addObserver(self, selector: #selector(screensChanged), name: NSApplication.didChangeScreenParametersNotification, object: nil)
        ws.addObserver(self, selector: #selector(stateChanged), name: NSWorkspace.screensDidSleepNotification, object: nil)
        ws.addObserver(self, selector: #selector(stateChanged), name: NSWorkspace.screensDidWakeNotification, object: nil)
        sampleSensors()
    }

    // MARK: building the window for the main screen

    private func sourceImage() -> CGImage? {
        let path = CommandLine.arguments.dropFirst().first { !$0.hasPrefix("-") }
            ?? UserDefaults.standard.string(forKey: "image")
            ?? Bundle.main.path(forResource: "lineart", ofType: "png")
        guard let path, let img = NSImage(contentsOfFile: path) else { return nil }
        return img.cgImage(forProposedRect: nil, context: nil, hints: nil)
    }

    private func build() {
        window?.orderOut(nil)
        guard let screen = NSScreen.main, let source = sourceImage() else { return }
        let backing = screen.backingScaleFactor
        let physW = Int(screen.frame.width * backing), physH = Int(screen.frame.height * backing)
        // About 860 LCD pixels across, an integer number of physical pixels each: x3 at 2560, x4 at 3456.
        scale = max(1, Int((Double(physW) / 864).rounded()))
        let lcdW = (physW + scale - 1) / scale, lcdH = (physH + scale - 1) / scale
        pixel = 1 / backing
        // The panel sits below the menu bar: its height in LCD pixels plus the readout margin.
        let menuBar = screen.frame.maxY - screen.visibleFrame.maxY
        marginTop = Int((menuBar * backing / CGFloat(scale)).rounded(.up)) + 4
        lcd = LCDScreen(source: source, width: lcdW, height: lcdH, colorSpace: screen.colorSpace?.cgColorSpace ?? CGColorSpace(name: CGColorSpace.sRGB)!)

        let w = NSWindow(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false, screen: screen)
        w.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopWindow)))
        w.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenNone]
        w.ignoresMouseEvents = true
        w.isReleasedWhenClosed = false
        w.backgroundColor = NSColor(srgbRed: 0x0b / 255, green: 0x1a / 255, blue: 0x10 / 255, alpha: 1)
        let view = NSView(frame: NSRect(origin: .zero, size: screen.frame.size))
        view.wantsLayer = true
        view.layerUsesCoreImageFilters = true
        w.contentView = view
        let root = view.layer!

        // The LCD covers whole physical pixels; the overhang is split evenly and falls off the screen edges.
        let lcdSize = CGSize(width: CGFloat(lcdW * scale) * pixel, height: CGFloat(lcdH * scale) * pixel)
        let origin = CGPoint(x: -CGFloat((lcdW * scale - physW) / 2) * pixel, y: -CGFloat((lcdH * scale - physH) / 2) * pixel)
        let frame = CGRect(origin: origin, size: lcdSize)
        CATransaction.begin(); CATransaction.setDisableActions(true)
        for layer in [lcdLayer, glowLayer, scanLayer, bandLayer] as [CALayer] { layer.removeFromSuperlayer(); root.addSublayer(layer) }
        lcdLayer.frame = frame
        lcdLayer.magnificationFilter = .nearest
        glowLayer.frame = frame
        glowLayer.magnificationFilter = .nearest
        glowLayer.filters = [CIFilter(name: "CIGaussianBlur", parameters: [kCIInputRadiusKey: Double(scale)])!]
        glowLayer.compositingFilter = CIFilter(name: "CIScreenBlendMode")
        glowLayer.opacity = glowStrength
        // Scanlines: the last physical row of every LCD row darkened; one LCD row taller so it can crawl.
        scanLayer.contents = scanlineImage(width: lcdW * scale, height: (lcdH + 1) * scale)
        scanLayer.contentsScale = backing
        scanOrigin = CGPoint(x: origin.x, y: origin.y - CGFloat(scale) * pixel)
        scanLayer.frame = CGRect(origin: scanOrigin, size: CGSize(width: lcdSize.width, height: lcdSize.height + CGFloat(scale) * pixel))
        // Refresh band: a soft lighter stripe, screen-blended, that sweeps down once per loop.
        let inkBand = NSColor(srgbRed: 0x5f / 255, green: 0xe3 / 255, blue: 0x7a / 255, alpha: 0.07).cgColor
        bandLayer.colors = [NSColor.clear.cgColor, inkBand, NSColor.clear.cgColor]
        bandLayer.compositingFilter = CIFilter(name: "CIScreenBlendMode")
        bandLayer.frame = CGRect(x: 0, y: screen.frame.height, width: screen.frame.width, height: 160 * pixel)
        CATransaction.commit()

        window = w
        NotificationCenter.default.removeObserver(self, name: NSWindow.didChangeOcclusionStateNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(stateChanged), name: NSWindow.didChangeOcclusionStateNotification, object: w)
        tick = 0
        renderLCD()
        w.orderFront(nil)
        updateRunning()
    }

    private func scanlineImage(width: Int, height: Int) -> CGImage {
        let ctx = CGContext(data: nil, width: 1, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.setFillColor(gray: 0, alpha: scanStrength)
        // CG rows count from the bottom; the dark row is the bottom row of each LCD row, as PhosphorScanlines does.
        for y in stride(from: 0, to: height, by: scale) { ctx.fill(CGRect(x: 0, y: y, width: 1, height: 1)) }
        let column = ctx.makeImage()!
        let full = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                             space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        full.interpolationQuality = .none
        full.draw(column, in: CGRect(x: 0, y: 0, width: width, height: height))
        return full.makeImage()!
    }

    // MARK: animation

    private func updateRunning() {
        let visible = window?.occlusionState.contains(.visible) ?? false
        let run = visible && !paused
        if run, timer == nil {
            timer = Timer.scheduledTimer(withTimeInterval: 1 / fps, repeats: true) { [weak self] _ in self?.step() }
            timer?.tolerance = 0.01
        } else if !run {
            timer?.invalidate()
            timer = nil
        }
    }

    private func step() {
        tick += 1
        if tick % Int(fps) == 0 { sampleSensors() }
        if tick % boilEvery == 0 || tick % 6 == 0 { renderLCD() }   // boil step or cursor blink
        let t = CGFloat(tick % loopFrames) / CGFloat(loopFrames)
        CATransaction.begin(); CATransaction.setDisableActions(true)
        let flicker = 1 + 0.06 * sin(6 * .pi * t) + 0.03 * sin(14 * .pi * t)
        glowLayer.opacity = glowStrength * Float(flicker)
        // Scanlines move one physical pixel every 4 frames.
        scanLayer.frame.origin.y = scanOrigin.y + CGFloat((tick / 4) % scale) * pixel
        if let h = window?.frame.height {
            bandLayer.frame.origin.y = h - (t * 1.4 - 0.2) * h - bandLayer.frame.height / 2
        }
        CATransaction.commit()
    }

    private func renderLCD() {
        guard let lcd else { return }
        let img = lcd.render(dither: dither, step: boil ? tick / boilEvery : nil, panel: panelLines(), marginTop: marginTop, marginRight: 4)
        CATransaction.begin(); CATransaction.setDisableActions(true)
        lcdLayer.contents = img
        glowLayer.contents = img
        CATransaction.commit()
    }

    private func sampleSensors() {
        sensorQueue.async { [weak self] in
            guard let self else { return }
            let r = self.sensors.sample()
            DispatchQueue.main.async { self.readings = r }
        }
    }

    private func panelLines() -> [String] {
        func f(_ v: Double?, _ fmt: String) -> String { v.map { String(format: fmt, $0) } ?? " --" }
        let r = readings
        var lines = [
            "TMP  " + f(r.socTemp, "%4.1f") + " \u{b0}C",
            "CPU  " + f(r.cpuLoad, "%4.0f") + " %",
            "GPU  " + f(r.gpuLoad, "%4.0f") + " %",
            "MEM  " + f(r.memUsedGB, "%4.1f") + " GB",
            "PWR  " + f(r.powerW, "%4.1f") + " W",
            "FAN  " + f(r.fanRPM, "%4.0f") + " rpm",
        ]
        if let b = r.battery { lines.append("BAT  " + String(format: "%4d", b) + " %") }
        let cursor = (tick / 6) % 2 == 0 ? "_" : " "
        let width = lines.map(\.count).max()!
        lines[lines.count - 1] = lines[lines.count - 1].padding(toLength: width, withPad: " ", startingAt: 0) + cursor
        return lines
    }

    @objc private func screensChanged() { build() }
    @objc private func stateChanged() { updateRunning() }

    // MARK: menu

    private func rebuildMenu() {
        guard let statusItem else { return }
        let menu = NSMenu()
        for d in Dither.allCases {
            let item = NSMenuItem(title: d.rawValue, action: #selector(pickDither(_:)), keyEquivalent: "")
            item.representedObject = d.rawValue
            item.state = d == dither ? .on : .off
            item.target = self
            menu.addItem(item)
        }
        menu.addItem(.separator())
        let boilItem = NSMenuItem(title: "Boiling dither", action: #selector(toggleBoil), keyEquivalent: "")
        boilItem.state = boil ? .on : .off
        boilItem.target = self
        menu.addItem(boilItem)
        let pauseItem = NSMenuItem(title: paused ? "Resume" : "Pause", action: #selector(togglePause), keyEquivalent: "p")
        pauseItem.target = self
        menu.addItem(pauseItem)
        let open = NSMenuItem(title: "Open Line Art…", action: #selector(openImage), keyEquivalent: "o")
        open.target = self
        menu.addItem(open)
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Quit Phosphor Desk", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        statusItem.menu = menu
    }

    @objc private func pickDither(_ sender: NSMenuItem) {
        dither = Dither(rawValue: sender.representedObject as! String)!
        renderLCD()
    }
    @objc private func toggleBoil() { boil.toggle(); renderLCD() }
    @objc private func togglePause() { paused.toggle() }
    @objc private func openImage() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        NSApp.activate()
        guard panel.runModal() == .OK, let url = panel.url else { return }
        UserDefaults.standard.set(url.path, forKey: "image")
        build()
    }
}

let app = NSApplication.shared
let delegate = Desktop()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
