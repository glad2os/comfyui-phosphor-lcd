// One JSON file is the source of truth for the app, its Settings window and `tools/phosphor.py desk`:
// ~/Library/Application Support/PhosphorDesk/config.json. The app writes it with every key on first launch,
// the CLI edits keys in place, and the app reloads it when the file changes on disk.
import Foundation

struct Config: Codable, Equatable {
    var enabled = true
    var launchAtLogin = false
    var systemWallpaper = true          // keep a still frame of the same art as the system wallpaper
    var image = "mushrooms_fern"        // gallery item name (file stem)
    var render = Render()
    var animation = Animation()
    var readout = Readout()
    var comfy = Comfy()

    struct Render: Codable, Equatable {
        var dither = "floyd-steinberg"  // none, floyd-steinberg, bayer-2, bayer-4, bayer-8 (PhosphorQuantize's options)
        var threshold = 0.42
        var lcdWidth = 864              // LCD pixels across; the integer upscale is the screen width / this, rounded
        var ink = "#5fe37a"
        var screen = "#0b1a10"
        var glow = 1.0                  // blur radius in LCD pixels, 0 disables
        var glowStrength = 0.3
        var scanlines = 0.3
    }

    struct Animation: Codable, Equatable {
        var fps = 12
        var boil = 7.0                  // noise sigma in grey levels before dithering, 0 keeps the dither still
        var boilEvery = 2               // frames between re-dithers
        var flicker = 0.06              // glow flicker amplitude
        var scanlineCrawl = true
        var refreshBandOn = true        // the soft stripe that sweeps down the whole screen
        var refreshBand = 0.07          // its brightness
    }

    struct Readout: Codable, Equatable {
        var enabled = true
        var corner = "top-right"
        var fields = ["TMP", "CPU", "GPU", "MEM", "PWR", "FAN", "BAT"]
    }

    struct Comfy: Codable, Equatable {
        var server = "127.0.0.1:8188"
    }

    static let dithers = ["none", "floyd-steinberg", "bayer-2", "bayer-4", "bayer-8"]
    static let corners = ["top-left", "top-right", "bottom-left", "bottom-right"]
    static let allFields = ["TMP", "CPU", "GPU", "MEM", "PWR", "FAN", "BAT", "CLK"]
}

// Missing keys fall back to the defaults above, so an older or hand-trimmed file still loads.
extension Config {
    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self), z = Config()
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? z.enabled
        launchAtLogin = try c.decodeIfPresent(Bool.self, forKey: .launchAtLogin) ?? z.launchAtLogin
        systemWallpaper = try c.decodeIfPresent(Bool.self, forKey: .systemWallpaper) ?? z.systemWallpaper
        image = try c.decodeIfPresent(String.self, forKey: .image) ?? z.image
        render = try c.decodeIfPresent(Render.self, forKey: .render) ?? z.render
        animation = try c.decodeIfPresent(Animation.self, forKey: .animation) ?? z.animation
        readout = try c.decodeIfPresent(Readout.self, forKey: .readout) ?? z.readout
        comfy = try c.decodeIfPresent(Comfy.self, forKey: .comfy) ?? z.comfy
    }
}

extension Config.Render {
    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self), z = Self()
        dither = try c.decodeIfPresent(String.self, forKey: .dither) ?? z.dither
        threshold = try c.decodeIfPresent(Double.self, forKey: .threshold) ?? z.threshold
        lcdWidth = try c.decodeIfPresent(Int.self, forKey: .lcdWidth) ?? z.lcdWidth
        ink = try c.decodeIfPresent(String.self, forKey: .ink) ?? z.ink
        screen = try c.decodeIfPresent(String.self, forKey: .screen) ?? z.screen
        glow = try c.decodeIfPresent(Double.self, forKey: .glow) ?? z.glow
        glowStrength = try c.decodeIfPresent(Double.self, forKey: .glowStrength) ?? z.glowStrength
        scanlines = try c.decodeIfPresent(Double.self, forKey: .scanlines) ?? z.scanlines
    }
}

extension Config.Animation {
    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self), z = Self()
        fps = try c.decodeIfPresent(Int.self, forKey: .fps) ?? z.fps
        boil = try c.decodeIfPresent(Double.self, forKey: .boil) ?? z.boil
        boilEvery = try c.decodeIfPresent(Int.self, forKey: .boilEvery) ?? z.boilEvery
        flicker = try c.decodeIfPresent(Double.self, forKey: .flicker) ?? z.flicker
        scanlineCrawl = try c.decodeIfPresent(Bool.self, forKey: .scanlineCrawl) ?? z.scanlineCrawl
        refreshBand = try c.decodeIfPresent(Double.self, forKey: .refreshBand) ?? z.refreshBand
        refreshBandOn = try c.decodeIfPresent(Bool.self, forKey: .refreshBandOn) ?? z.refreshBandOn
    }
}

extension Config.Readout {
    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self), z = Self()
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? z.enabled
        corner = try c.decodeIfPresent(String.self, forKey: .corner) ?? z.corner
        fields = try c.decodeIfPresent([String].self, forKey: .fields) ?? z.fields
    }
}

extension Config.Comfy {
    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        server = try c.decodeIfPresent(String.self, forKey: .server) ?? Self().server
    }
}

enum Paths {
    static let support: URL = {
        let url = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("PhosphorDesk")
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }()
    static let config = support.appendingPathComponent("config.json")
    static let state = support.appendingPathComponent("state.json")
    static let gallery: URL = {
        let url = support.appendingPathComponent("Gallery")
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }()
    static let stills: URL = {
        let url = support.appendingPathComponent("Stills")
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }()
}

/// Loads, saves and watches config.json. Saves are atomic (write + rename), so the watcher looks at the
/// folder and compares contents: a save of our own does not trigger a reload.
final class ConfigStore {
    private(set) var config: Config
    var onChange: ((Config) -> Void)?
    private var source: DispatchSourceFileSystemObject?
    private var lastData: Data?

    init() {
        if let data = try? Data(contentsOf: Paths.config), let c = try? JSONDecoder().decode(Config.self, from: data) {
            config = c
        } else {
            config = Config()
        }
        save(config)  // writes every key, including ones added since the file was last written
        watch()
    }

    func update(_ change: (inout Config) -> Void) {
        var c = config
        change(&c)
        guard c != config else { return }
        save(c)
        onChange?(c)
    }

    private func save(_ c: Config) {
        config = c
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? enc.encode(c) else { return }
        lastData = data
        try? data.write(to: Paths.config, options: .atomic)
    }

    private func watch() {
        let fd = open(Paths.support.path, O_EVTONLY)
        guard fd >= 0 else { return }
        let src = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .rename, .delete], queue: .main)
        src.setEventHandler { [weak self] in self?.reload() }
        src.setCancelHandler { close(fd) }
        src.resume()
        source = src
    }

    private func reload() {
        guard let data = try? Data(contentsOf: Paths.config), data != lastData else { return }
        lastData = data
        // A half-written or broken file is ignored; the next good write is picked up.
        guard let c = try? JSONDecoder().decode(Config.self, from: data), c != config else { return }
        config = c
        onChange?(c)
    }
}

/// What the app tells the CLI: running or not, the main screen's size and a generation in progress.
struct AppState: Codable {
    var pid: Int32
    var running: Bool
    var screen: [Int]
    var generating: String?
    var progress: Double?
    var error: String?
    var loginItem: String?          // SMAppService status: enabled, requiresApproval, notRegistered, notFound

    func write() {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        try? enc.encode(self).write(to: Paths.state, options: .atomic)
    }
}
