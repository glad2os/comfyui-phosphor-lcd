// Phosphor Desk: a live green phosphor LCD on the desktop, under the icons, with real sensor values.
// The menu bar item turns it on and off and picks the wallpaper; Settings holds the rest. Everything
// is in config.json, which `tools/phosphor.py desk` edits too; the app follows the file live.
import AppKit
import ServiceManagement
import SwiftUI

@MainActor
final class Desktop: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let store = ConfigStore()
    private lazy var model = AppModel(store: store)
    private let live = LiveWallpaper()
    nonisolated private let sensors = Sensors()
    private let sensorQueue = DispatchQueue(label: "sensors", qos: .utility)
    private var statusItem: NSStatusItem!
    private let menu = NSMenu()
    private var settingsWindow: NSWindow?
    private var applied: Config?
    private var applyWork: DispatchWorkItem?
    private var stillWork: DispatchWorkItem?
    private var imageCache: (key: String, image: CGImage)?
    private var termSource: DispatchSourceSignal?

    func applicationDidFinishLaunching(_ note: Notification) {
        Gallery.seedIfEmpty()
        if Gallery.item(named: store.config.image) == nil, let first = Gallery.items().first {
            store.update { $0.image = first.name }
        }
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.button?.image = StatusIcon.image
        statusItem.button?.toolTip = "Phosphor Desk: click to open, right-click for the menu"
        // Click opens the app's window; right-click (or Control-click) shows the menu.
        statusItem.button?.target = self
        statusItem.button?.action = #selector(statusClicked)
        statusItem.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
        menu.delegate = self

        store.onChange = { [weak self] c in
            self?.model.config = c
            self?.scheduleApply()
        }
        live.onSecond = { [weak self] in self?.sampleSensors() }
        model.generator.onStateChange = { [weak self] in self?.writeState() }
        model.geometryText = { lcdWidth in
            guard let screen = NSScreen.main else { return "" }
            let g = Geometry(screen: screen, lcdWidth: lcdWidth)
            return "\(g.lcdW)×\(g.lcdH) LCD pixels, ×\(g.scale) on this screen (\(g.physW)×\(g.physH))."
        }
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.applied = nil; self?.scheduleApply() }
        }
        // `phosphor.py desk quit` sends SIGTERM (an AppleScript quit would need Automation permission): exit cleanly.
        signal(SIGTERM, SIG_IGN)
        let term = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        term.setEventHandler { NSApp.terminate(nil) }
        term.resume()
        termSource = term
        sampleSensors()
        apply()
        // `--settings [tab]` opens Settings at launch, e.g. `open -b local.phosphor-desk --args --settings render`.
        let args = CommandLine.arguments
        if let i = args.firstIndex(of: "--settings") {
            if i + 1 < args.count { model.tab = args[i + 1] }
            showSettings()
        }
        // `--generate "<scene>"` fills the New wallpaper form and presses Generate, as a click would.
        if let i = args.firstIndex(of: "--generate"), i + 1 < args.count {
            model.tab = "wallpapers"
            model.form.scene = args[i + 1]
            showSettings()
            model.startGeneration()
        }
    }

    func applicationWillTerminate(_ note: Notification) {
        AppState(pid: getpid(), running: false, screen: screenSize(), generating: nil, progress: nil, error: nil, loginItem: nil).write()
    }

    // MARK: applying the config

    private func scheduleApply() {
        applyWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.apply() }
        applyWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: work)
    }

    private func apply() {
        let c = store.config
        let previous = applied
        applied = c
        model.config = c
        model.refreshGallery()
        if let screen = NSScreen.main { model.screenAspect = screen.frame.width / screen.frame.height }
        // Rebuild the live layers only when something they use changed (not for login item or server edits).
        if previous == nil || previous!.enabled != c.enabled || previous!.image != c.image || previous!.render != c.render
            || previous!.animation != c.animation || previous!.readout != c.readout {
            live.apply(c, image: c.enabled ? image(named: c.image) : nil)
        }
        reconcileLoginItem(c.launchAtLogin)
        if c.systemWallpaper {
            if previous == nil || previous!.image != c.image || previous!.render != c.render || previous!.readout != c.readout || previous!.systemWallpaper != c.systemWallpaper {
                scheduleStill()
            }
        } else if previous?.systemWallpaper == true {
            stillWork?.cancel()
            Still.restoreSystemWallpaper()
        }
        writeState()
    }

    private func image(named name: String) -> CGImage? {
        guard let item = Gallery.item(named: name) else { return nil }
        let mtime = (try? item.url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)?.timeIntervalSince1970 ?? 0
        let key = "\(name)@\(mtime)"
        if let cached = imageCache, cached.key == key { return cached.image }
        guard let img = Gallery.load(item) else { return nil }
        imageCache = (key, img)
        return img
    }

    /// The system wallpaper still, a couple of seconds after the last change so slider drags do not write files.
    private func scheduleStill() {
        stillWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.makeStill() }
        stillWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2, execute: work)
    }

    private func makeStill() {
        let c = store.config
        guard c.systemWallpaper, let screen = NSScreen.main, let source = image(named: c.image) else { return }
        let g = Geometry(screen: screen, lcdWidth: c.render.lcdWidth)
        let frame: CGImage?
        if c.enabled, let lcd = live.stillLCD() {
            frame = lcd
        } else {
            let space = screen.colorSpace?.cgColorSpace ?? CGColorSpace(name: CGColorSpace.sRGB)!
            let lcd = LCDScreen(source: source, width: g.lcdW, height: g.lcdH, render: c.render, boil: 0, colorSpace: space)
            frame = lcd.render(step: nil, panel: c.readout.enabled ? live.panelLines(cursor: false) : [], corner: c.readout.corner, margins: g.margins)
        }
        guard let frame, let still = Still.compose(lcd: frame, g: g, render: c.render) else { return }
        Still.setSystemWallpaper(still)
    }

    private func reconcileLoginItem(_ wanted: Bool) {
        let service = SMAppService.mainApp
        do {
            if wanted, service.status != .enabled { try service.register() }
            if !wanted, service.status == .enabled { try service.unregister() }
            switch service.status {
            case .requiresApproval: model.loginStatus = "Approve Phosphor Desk in System Settings → General → Login Items."
            case .enabled: model.loginStatus = "Starts at login from \(Bundle.main.bundlePath)."
            default: model.loginStatus = ""
            }
        } catch {
            model.loginStatus = "Login item: \(error.localizedDescription)"
        }
    }

    // MARK: sensors and state

    private func sampleSensors() {
        guard store.config.readout.enabled else { return }
        sensorQueue.async { [weak self] in
            guard let self else { return }
            let r = self.sensors.sample()
            DispatchQueue.main.async { self.live.readings = r }
        }
    }

    private func screenSize() -> [Int] {
        guard let s = NSScreen.main else { return [] }
        return [Int(s.frame.width * s.backingScaleFactor), Int(s.frame.height * s.backingScaleFactor)]
    }

    private func writeState() {
        let gen = model.generator
        var generating: String?, error: String?
        switch gen.phase {
        case .running(let s): generating = s
        case .failed(let e): error = e
        default: break
        }
        let login: String
        switch SMAppService.mainApp.status {
        case .enabled: login = "enabled"
        case .requiresApproval: login = "requiresApproval"
        case .notFound: login = "notFound"
        default: login = "notRegistered"
        }
        AppState(pid: getpid(), running: true, screen: screenSize(), generating: generating,
                 progress: gen.isRunning ? gen.progress : nil, error: error, loginItem: login).write()
        statusItem.button?.appearsDisabled = !store.config.enabled
    }

    // MARK: menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let c = store.config
        let toggle = NSMenuItem(title: "Live Wallpaper", action: #selector(toggleEnabled), keyEquivalent: "")
        toggle.state = c.enabled ? .on : .off
        toggle.target = self
        menu.addItem(toggle)
        let band = NSMenuItem(title: "Refresh Band", action: #selector(toggleBand), keyEquivalent: "")
        band.state = c.animation.refreshBandOn ? .on : .off
        band.target = self
        band.isEnabled = c.enabled
        menu.addItem(band)
        menu.addItem(.separator())
        let header = NSMenuItem(title: "Wallpaper", action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)
        for item in Gallery.items() {
            let mi = NSMenuItem(title: item.name, action: #selector(pickImage(_:)), keyEquivalent: "")
            mi.representedObject = item.name
            mi.state = item.name == c.image ? .on : .off
            mi.target = self
            if let thumb = Gallery.thumbnail(item, maxPixels: 64) {
                thumb.size = NSSize(width: 32, height: 20)
                mi.image = thumb
            }
            menu.addItem(mi)
        }
        if model.generator.isRunning {
            menu.addItem(.separator())
            let gen = NSMenuItem(title: model.generator.statusText, action: #selector(showSettings), keyEquivalent: "")
            gen.target = self
            menu.addItem(gen)
        }
        menu.addItem(.separator())
        let settings = NSMenuItem(title: "Settings…", action: #selector(showSettings), keyEquivalent: ",")
        settings.target = self
        menu.addItem(settings)
        menu.addItem(NSMenuItem(title: "Quit Phosphor Desk", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
    }

    @objc private func toggleEnabled() { store.update { $0.enabled.toggle() }; scheduleApply() }
    @objc private func toggleBand() { store.update { $0.animation.refreshBandOn.toggle() }; scheduleApply() }

    @objc private func pickImage(_ sender: NSMenuItem) {
        guard let name = sender.representedObject as? String else { return }
        store.update { $0.image = name }
        scheduleApply()
    }

    @objc private func statusClicked() {
        let event = NSApp.currentEvent
        if event?.type == .rightMouseUp || event?.modifierFlags.contains(.control) == true {
            statusItem.menu = menu
            statusItem.button?.performClick(nil)
            statusItem.menu = nil  // back to click-to-open
        } else {
            showSettings()
        }
    }

    @objc private func showSettings() {
        if settingsWindow == nil {
            let w = NSWindow(contentViewController: NSHostingController(rootView: SettingsView(model: model)))
            w.title = "Phosphor Desk"
            w.styleMask = [.titled, .closable, .miniaturizable]
            w.isReleasedWhenClosed = false
            w.center()
            settingsWindow = w
        }
        model.refreshGallery()
        NSApp.activate()
        settingsWindow?.makeKeyAndOrderFront(nil)
    }
}

let app = NSApplication.shared
let delegate = MainActor.assumeIsolated { Desktop() }
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
