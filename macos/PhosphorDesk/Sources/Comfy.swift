// New wallpapers from a local ComfyUI: the scene prompt goes into the same Qwen-Image-Edit graph that
// `tools/phosphor.py wallpaper` uses (a white canvas plus "draw: <scene>"), exported by `phosphor.py desk graph`
// into the app bundle at build time. Progress comes over ComfyUI's websocket, the image over /view,
// so the app needs only the server's address, not its folder.
import Foundation

@MainActor
final class Generator: ObservableObject {
    enum Phase: Equatable { case idle, running(String), failed(String), done(String) }

    @Published var phase: Phase = .idle
    @Published var progress: Double = 0           // 0...1 over the sampling steps
    @Published var startedAt: Date?
    var onFinished: ((String) -> Void)?           // gallery name of the new wallpaper
    var onStateChange: (() -> Void)?

    private var promptID: String?
    private var server = ""
    private var socket: URLSessionWebSocketTask?
    private var task: Task<Void, Never>?

    var isRunning: Bool { if case .running = phase { return true } else { return false } }

    /// Canvas of about 1.5 MP (what the wallpaper bases use) at the screen's aspect, both sides multiples of 16.
    static func canvas(aspect: Double) -> (Int, Int) {
        let area = 1536.0 * 992.0
        let w = (sqrt(area * aspect) / 16).rounded() * 16
        let h = (area / w / 16).rounded() * 16
        return (Int(w), Int(h))
    }

    func start(scene: String, name: String, seed: Int, aspect: Double, server: String) {
        guard !isRunning else { return }
        self.server = server
        phase = .running("connecting")
        progress = 0
        startedAt = Date()
        onStateChange?()
        task = Task { [weak self] in
            guard let self else { return }
            do {
                let stem = try await self.run(scene: scene, name: name, seed: seed, aspect: aspect)
                self.phase = .done(stem)
                self.onFinished?(stem)
            } catch is CancellationError {
                self.phase = .idle
            } catch {
                self.phase = .failed(error.localizedDescription)
            }
            self.socket?.cancel(with: .goingAway, reason: nil)
            self.socket = nil
            self.promptID = nil
            self.onStateChange?()
        }
    }

    func cancel() {
        guard isRunning else { return }
        let id = promptID, server = server
        task?.cancel()
        Task.detached {
            // Drop it from the queue if it is still waiting, and stop it if it is already sampling.
            if let id { _ = try? await Generator.post(server, "/queue", ["delete": [id]]) }
            _ = try? await Generator.post(server, "/interrupt", [:])
        }
    }

    private func run(scene: String, name: String, seed: Int, aspect: Double) async throws -> String {
        guard let url = Bundle.main.url(forResource: "wallpaper.api", withExtension: "json"),
              var graph = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: [String: Any]] else {
            throw GenError("the app has no graph template; rebuild it with build.sh")
        }
        do { _ = try await Generator.get(server, "/system_stats", timeout: 4) } catch {
            throw GenError("ComfyUI is not reachable at \(server). Start it, or change the server in Settings → General.")
        }
        let (w, h) = Generator.canvas(aspect: aspect)
        var classes: [String: String] = [:]
        for (id, var node) in graph {
            guard var inputs = node["inputs"] as? [String: Any], let cls = node["class_type"] as? String else { continue }
            classes[id] = cls
            for (k, v) in inputs {
                if let s = v as? String, s.contains("{{SCENE}}") { inputs[k] = s.replacingOccurrences(of: "{{SCENE}}", with: scene) }
            }
            if cls == "KSampler" { inputs["seed"] = seed }
            if cls == "EmptyImage" || cls == "EmptySD3LatentImage" { inputs["width"] = w; inputs["height"] = h }
            node["inputs"] = inputs
            graph[id] = node
        }
        guard let saveID = classes.first(where: { $0.value == "SaveImage" })?.key else { throw GenError("the graph template has no SaveImage node") }

        let clientID = UUID().uuidString
        listen(clientID: clientID, classes: classes)
        let queued = try await Generator.post(server, "/prompt", ["prompt": graph, "client_id": clientID])
        guard let id = queued["prompt_id"] as? String else {
            throw GenError("ComfyUI rejected the graph: \(queued["error"] ?? queued)")
        }
        promptID = id
        if case .running("connecting") = phase { phase = .running("queued") }

        // The websocket drives the progress bar; /history is the source of truth for finishing.
        while true {
            try await Task.sleep(nanoseconds: 1_500_000_000)
            let history = try await Generator.get(server, "/history/\(id)")
            guard let entry = history[id] as? [String: Any] else { continue }
            if let status = entry["status"] as? [String: Any], status["status_str"] as? String == "error" {
                throw GenError("ComfyUI failed: \(Generator.errorMessage(status))")
            }
            if let outputs = entry["outputs"] as? [String: Any], let save = outputs[saveID] as? [String: Any],
               let images = save["images"] as? [[String: Any]], let meta = images.first {
                phase = .running("downloading")
                var comps = URLComponents(string: "http://\(server)/view")!
                comps.queryItems = ["filename", "subfolder", "type"].map { URLQueryItem(name: $0, value: "\(meta[$0] ?? "")") }
                let (data, _) = try await URLSession.shared.data(from: comps.url!)
                let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).png")
                try data.write(to: tmp)
                defer { try? FileManager.default.removeItem(at: tmp) }
                let info: [String: Any] = ["scene": scene, "seed": seed, "size": "\(w)x\(h)", "source": "comfyui qwen-image-edit",
                                           "created": ISO8601DateFormatter().string(from: Date())]
                return try Gallery.importImage(tmp, name: name.isEmpty ? Gallery.sanitize(String(scene.prefix(40))) : name, info: info)
            }
        }
    }

    private func listen(clientID: String, classes: [String: String]) {
        guard let url = URL(string: "ws://\(server)/ws?clientId=\(clientID)") else { return }
        let ws = URLSession.shared.webSocketTask(with: url)
        socket = ws
        ws.resume()
        pump(ws, classes: classes)
    }

    /// Reads websocket messages until the socket closes; progress and node changes go to the main actor.
    nonisolated private func pump(_ ws: URLSessionWebSocketTask, classes: [String: String]) {
        ws.receive { [weak self] result in
            guard case .success(let message) = result else { return }
            if case .string(let text) = message, let data = text.data(using: .utf8),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let type = obj["type"] as? String, let d = obj["data"] as? [String: Any] {
                let payload = d as NSDictionary
                Task { @MainActor in self?.handle(type: type, data: payload as? [String: Any] ?? [:], classes: classes) }
            }
            self?.pump(ws, classes: classes)
        }
    }

    private func handle(type: String, data: [String: Any], classes: [String: String]) {
        guard isRunning else { return }
        if let id = data["prompt_id"] as? String, let mine = promptID, id != mine { return }
        switch type {
        case "progress":
            if let v = data["value"] as? Double, let m = data["max"] as? Double, m > 0 {
                progress = v / m
                phase = .running("sampling \(Int(v))/\(Int(m))")
            }
        case "executing":
            guard let node = data["node"] as? String, let cls = classes[node] else { return }
            let label: String
            switch cls {
            case "UNETLoader", "CLIPLoader", "VAELoader", "LoraLoaderModelOnly": label = "loading models"
            case "TextEncodeQwenImageEditPlus": label = "encoding the prompt"
            case "KSampler": label = "sampling"
            case "VAEDecode": label = "decoding"
            case "SaveImage": label = "saving"
            default: return
            }
            phase = .running(label)
        default: break
        }
        onStateChange?()
    }

    var statusText: String {
        switch phase {
        case .idle: return ""
        case .running(let s):
            let secs = Int(Date().timeIntervalSince(startedAt ?? Date()))
            return "\(s.prefix(1).uppercased() + s.dropFirst())… \(secs / 60):\(String(format: "%02d", secs % 60))"
        case .failed(let e): return e
        case .done(let name): return "Added \(name) to the gallery."
        }
    }

    // MARK: HTTP

    nonisolated static func get(_ server: String, _ path: String, timeout: TimeInterval = 30) async throws -> [String: Any] {
        var req = URLRequest(url: URL(string: "http://\(server)\(path)")!)
        req.timeoutInterval = timeout
        let (data, _) = try await URLSession.shared.data(for: req)
        return (try JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
    }

    nonisolated static func post(_ server: String, _ path: String, _ body: [String: Any]) async throws -> [String: Any] {
        var req = URLRequest(url: URL(string: "http://\(server)\(path)")!)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        req.timeoutInterval = 30
        let (data, _) = try await URLSession.shared.data(for: req)
        return (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
    }

    private static func errorMessage(_ status: [String: Any]) -> String {
        for m in (status["messages"] as? [[Any]]) ?? [] where m.first as? String == "execution_error" {
            if let d = m.last as? [String: Any] { return "\(d["node_type"] ?? "?"): \(d["exception_message"] ?? "?")" }
        }
        return "see the ComfyUI log"
    }
}

struct GenError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}
