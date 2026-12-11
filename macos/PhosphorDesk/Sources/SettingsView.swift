// The Settings window: every control edits config.json through the model, so the CLI and this window
// always agree. Tabs: Wallpapers (gallery and new ones from ComfyUI), Render, Animation, Readout, General.
import AppKit
import SwiftUI

@MainActor
final class AppModel: ObservableObject {
    @Published var config: Config
    @Published var items: [GalleryItem] = []
    @Published var loginStatus = ""
    @Published var tab = "wallpapers"
    let generator = Generator()
    let store: ConfigStore
    var screenAspect: Double = 16.0 / 10.0
    var geometryText: (Int) -> String = { _ in "" }

    let form = GenerateForm()

    init(store: ConfigStore) {
        self.store = store
        config = store.config
        refreshGallery()
    }

    func update(_ change: (inout Config) -> Void) {
        store.update(change)
        config = store.config
    }

    func binding<T>(_ path: WritableKeyPath<Config, T>) -> Binding<T> {
        Binding(get: { self.config[keyPath: path] }, set: { v in self.update { $0[keyPath: path] = v } })
    }

    func refreshGallery() { items = Gallery.items() }

    /// Starts the New wallpaper form's generation: the Generate button and `--generate` both call this.
    func startGeneration() {
        let scene = form.scene.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !scene.isEmpty else { return }
        let use = form.useWhenDone
        generator.onFinished = { [weak self] stem in
            self?.refreshGallery()
            if use { self?.update { $0.image = stem } }
        }
        let name = form.name.trimmingCharacters(in: .whitespaces)
        generator.start(scene: scene, name: name.isEmpty ? "" : Gallery.sanitize(name), seed: form.seed, aspect: screenAspect, server: config.comfy.server)
    }
}

/// The New wallpaper form. A plain ObservableObject instead of @State: the Command Line Tools ship no SwiftUI macro plugin.
final class GenerateForm: ObservableObject {
    @Published var scene = ""
    @Published var name = ""
    @Published var seed = Int.random(in: 1...999_999_999)
    @Published var useWhenDone = true
    @Published var tick = Date()
}

struct SettingsView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        TabView(selection: $model.tab) {
            WallpapersTab(model: model, generator: model.generator, form: model.form).tabItem { Label("Wallpapers", systemImage: "photo.on.rectangle") }.tag("wallpapers")
            RenderTab(model: model).tabItem { Label("Render", systemImage: "square.grid.3x3") }.tag("render")
            AnimationTab(model: model).tabItem { Label("Animation", systemImage: "waveform") }.tag("animation")
            ReadoutTab(model: model).tabItem { Label("Readout", systemImage: "gauge.with.dots.needle.33percent") }.tag("readout")
            GeneralTab(model: model).tabItem { Label("General", systemImage: "gearshape") }.tag("general")
        }
        .padding(16)
        .frame(width: 640, height: 560)
    }
}

// MARK: - Wallpapers

private struct WallpapersTab: View {
    @ObservedObject var model: AppModel
    @ObservedObject var generator: Generator
    @ObservedObject var form: GenerateForm
    private let columns = [GridItem(.adaptive(minimum: 136), spacing: 10)]

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ScrollView {
                LazyVGrid(columns: columns, spacing: 10) {
                    ForEach(model.items) { item in cell(item) }
                }
                .padding(2)
            }
            .frame(minHeight: 200)
            HStack {
                Button("Add Image…") { addImage() }
                Button("Open Gallery Folder") { NSWorkspace.shared.open(Paths.gallery) }
                Spacer()
                Text("\(model.items.count) wallpapers").foregroundStyle(.secondary)
            }
            GroupBox("New wallpaper from ComfyUI") {
                VStack(alignment: .leading, spacing: 8) {
                    TextField("Scene, e.g. a wide botanical engraving of reeds and dragonflies over a pond, empty paper above", text: $form.scene, axis: .vertical)
                        .lineLimit(2...4)
                    HStack {
                        TextField("Name (optional)", text: $form.name).frame(width: 180)
                        TextField("Seed", value: $form.seed, format: .number.grouping(.never)).frame(width: 110)
                        Button { form.seed = Int.random(in: 1...999_999_999) } label: { Image(systemName: "dice") }.help("New seed")
                        Toggle("Use when done", isOn: $form.useWhenDone)
                        Spacer()
                        if generator.isRunning {
                            Button("Cancel") { generator.cancel() }
                        } else {
                            Button("Generate") { generate() }
                                .keyboardShortcut(.defaultAction)
                                .disabled(form.scene.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        }
                    }
                    if generator.isRunning {
                        ProgressView(value: generator.progress)
                    }
                    Text(statusLine)
                        .font(.callout)
                        .foregroundStyle(isFailure ? .red : .secondary)
                        .textSelection(.enabled)
                }
                .padding(4)
            }
        }
        .onReceive(Timer.publish(every: 1, on: .main, in: .common).autoconnect()) { form.tick = $0 }
    }

    private func cell(_ item: GalleryItem) -> some View {
        let current = item.name == model.config.image
        return Thumb(item: item, selected: current)
            .onTapGesture { model.update { $0.image = item.name } }
            .contextMenu { menu(item, current: current) }
    }

    @ViewBuilder
    private func menu(_ item: GalleryItem, current: Bool) -> some View {
        Button("Use") { model.update { $0.image = item.name } }
        Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([item.url]) }
        if let scene = item.info["scene"] {
            Button("Generate Again with This Scene") { form.scene = scene; form.seed = Int.random(in: 1...999_999_999) }
        }
        Divider()
        Button("Move to Trash", role: .destructive) { Gallery.remove(item); model.refreshGallery() }.disabled(current)
    }

    private var statusLine: String {
        _ = form.tick  // refreshes the elapsed time
        if generator.phase == .idle {
            let (w, h) = Generator.canvas(aspect: model.screenAspect)
            return "Qwen-Image-Edit on \(model.config.comfy.server), \(w)×\(h) canvas, 8 steps: several minutes per wallpaper."
        }
        return generator.statusText
    }

    private var isFailure: Bool { if case .failed = generator.phase { return true } else { return false } }

    private func generate() { model.startGeneration() }

    private func addImage() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.png, .jpeg]
        panel.allowsMultipleSelection = true
        panel.message = "Line art (the image before the LCD stage): black ink on white paper."
        NSApp.activate()
        guard panel.runModal() == .OK else { return }
        var last: String?
        for url in panel.urls { last = try? Gallery.importImage(url) }
        model.refreshGallery()
        if let last { model.update { $0.image = last } }
    }
}

private struct Thumb: View {
    let item: GalleryItem
    let selected: Bool
    var body: some View {
        VStack(spacing: 4) {
            Group {
                if let img = Gallery.thumbnail(item) {
                    Image(nsImage: img).resizable().aspectRatio(contentMode: .fill)
                } else {
                    Color.gray.opacity(0.2)
                }
            }
            .frame(width: 136, height: 88)
            .clipped()
            .overlay(RoundedRectangle(cornerRadius: 4).stroke(selected ? Color.accentColor : Color.secondary.opacity(0.3), lineWidth: selected ? 3 : 1))
            .clipShape(RoundedRectangle(cornerRadius: 4))
            Text(item.name).font(.caption).lineLimit(1).truncationMode(.middle)
        }
        .help(item.info["scene"] ?? item.name)
    }
}

// MARK: - Render, Animation, Readout

private struct RenderTab: View {
    @ObservedObject var model: AppModel
    var body: some View {
        Form {
            Picker("Dither", selection: model.binding(\.render.dither)) {
                ForEach(Config.dithers, id: \.self) { Text($0) }
            }
            LabeledSlider("Threshold", value: model.binding(\.render.threshold), range: 0.2...0.8, format: "%.2f",
                          help: "Luminance that maps to 50% ink. Higher gives more ink.")
            LabeledSlider("LCD width", value: Binding(get: { Double(model.config.render.lcdWidth) }, set: { v in model.update { $0.render.lcdWidth = Int(v) } }),
                          range: 320...1600, step: 16, format: "%.0f px", help: model.geometryText(model.config.render.lcdWidth))
            HexColorPicker(title: "Ink", hex: model.binding(\.render.ink), fallback: 0x5fe37a)
            HexColorPicker(title: "Screen", hex: model.binding(\.render.screen), fallback: 0x0b1a10)
            LabeledSlider("Glow radius", value: model.binding(\.render.glow), range: 0...3, format: "%.1f LCD px")
            LabeledSlider("Glow strength", value: model.binding(\.render.glowStrength), range: 0...1, format: "%.2f")
            LabeledSlider("Scanlines", value: model.binding(\.render.scanlines), range: 0...0.8, format: "%.2f")
            Button("Reset Render Settings") { model.update { $0.render = Config.Render() } }
        }
        .formStyle(.grouped)
    }
}

private struct AnimationTab: View {
    @ObservedObject var model: AppModel
    var body: some View {
        Form {
            Stepper("Frame rate: \(model.config.animation.fps) fps", value: model.binding(\.animation.fps), in: 1...30)
            LabeledSlider("Boiling dither", value: model.binding(\.animation.boil), range: 0...20, format: "%.1f",
                          help: "Noise in grey levels added before dithering; 0 keeps the dither still.")
            Stepper("Re-dither every \(model.config.animation.boilEvery) frames", value: model.binding(\.animation.boilEvery), in: 1...24)
            LabeledSlider("Glow flicker", value: model.binding(\.animation.flicker), range: 0...0.2, format: "%.2f")
            Toggle("Refresh band (the stripe that sweeps down the screen)", isOn: model.binding(\.animation.refreshBandOn))
            LabeledSlider("Refresh band brightness", value: model.binding(\.animation.refreshBand), range: 0.01...0.3, format: "%.2f")
                .disabled(!model.config.animation.refreshBandOn)
            Toggle("Scanlines crawl", isOn: model.binding(\.animation.scanlineCrawl))
            Button("Reset Animation Settings") { model.update { $0.animation = Config.Animation() } }
        }
        .formStyle(.grouped)
    }
}

private struct ReadoutTab: View {
    @ObservedObject var model: AppModel
    private let names = ["TMP": "SoC temperature", "CPU": "CPU load", "GPU": "GPU load", "MEM": "Memory used",
                         "PWR": "System power", "FAN": "Fan speed", "BAT": "Battery", "CLK": "Clock"]
    var body: some View {
        Form {
            Toggle("Show the sensor panel", isOn: model.binding(\.readout.enabled))
            Picker("Corner", selection: model.binding(\.readout.corner)) {
                ForEach(Config.corners, id: \.self) { Text($0) }
            }
            Section("Fields, in this order") {
                ForEach(Config.allFields, id: \.self) { f in
                    Toggle("\(f)  \(names[f] ?? "")", isOn: Binding(
                        get: { model.config.readout.fields.contains(f) },
                        set: { on in model.update { c in
                            let chosen = Set(c.readout.fields + (on ? [f] : [])).subtracting(on ? [] : [f])
                            c.readout.fields = Config.allFields.filter(chosen.contains)
                        } }))
                }
            }
            Text("Temperature, fans and power come from undocumented macOS interfaces; a value that cannot be read shows as --.")
                .font(.callout).foregroundStyle(.secondary)
        }
        .formStyle(.grouped)
    }
}

// MARK: - General

private struct GeneralTab: View {
    @ObservedObject var model: AppModel
    var body: some View {
        Form {
            Toggle("Live wallpaper on", isOn: model.binding(\.enabled))
            Toggle("Launch at login", isOn: model.binding(\.launchAtLogin))
            if !model.loginStatus.isEmpty {
                Text(model.loginStatus).font(.callout).foregroundStyle(.secondary)
            }
            Toggle("Use a still of the same art as the system wallpaper", isOn: model.binding(\.systemWallpaper))
            Text("It shows on the lock screen, in Mission Control and while the live wallpaper is off. Turning this off restores your previous wallpaper.")
                .font(.callout).foregroundStyle(.secondary)
            TextField("ComfyUI server", text: model.binding(\.comfy.server))
            HStack {
                Button("Show config.json") { NSWorkspace.shared.activateFileViewerSelecting([Paths.config]) }
                Button("Reset All Settings") { model.update { c in let keep = c.image; c = Config(); c.image = keep } }
            }
            Text("The same settings from Terminal: python tools/phosphor.py desk --help")
                .font(.callout.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
        }
        .formStyle(.grouped)
    }
}

// MARK: - Controls

private struct LabeledSlider: View {
    let title: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    var step: Double? = nil
    let format: String
    var help: String = ""

    init(_ title: String, value: Binding<Double>, range: ClosedRange<Double>, step: Double? = nil, format: String, help: String = "") {
        self.title = title
        _value = value
        self.range = range
        self.step = step
        self.format = format
        self.help = help
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(title)
                Spacer()
                Text(String(format: format, value)).monospacedDigit().foregroundStyle(.secondary)
            }
            if let step { Slider(value: $value, in: range, step: step) } else { Slider(value: $value, in: range) }
            if !help.isEmpty { Text(help).font(.caption).foregroundStyle(.secondary) }
        }
    }
}

private struct HexColorPicker: View {
    let title: String
    @Binding var hex: String
    let fallback: UInt32
    var body: some View {
        ColorPicker(selection: Binding(
            get: { Color(nsColor: LCDScreen.nsColor(hex: hex, fallback: fallback)) },
            set: { c in
                guard let s = NSColor(c).usingColorSpace(.sRGB) else { return }
                hex = String(format: "#%02x%02x%02x", Int((s.redComponent * 255).rounded()), Int((s.greenComponent * 255).rounded()), Int((s.blueComponent * 255).rounded()))
            }), supportsOpacity: false) {
            HStack { Text(title); Spacer(); Text(hex).monospaced().foregroundStyle(.secondary) }
        }
    }
}
