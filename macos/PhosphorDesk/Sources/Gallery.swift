// The wallpapers: line art PNGs in ~/Library/Application Support/PhosphorDesk/Gallery, named by file stem,
// each with an optional <name>.json sidecar saying where it came from (the scene prompt and seed of a generation).
import AppKit
import ImageIO
import UniformTypeIdentifiers

struct GalleryItem: Identifiable, Hashable {
    let name: String
    let url: URL
    var id: String { name }
    var info: [String: String] {
        let sidecar = url.deletingPathExtension().appendingPathExtension("json")
        guard let data = try? Data(contentsOf: sidecar), let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
        return obj.mapValues { "\($0)" }
    }
}

enum Gallery {
    static func items() -> [GalleryItem] {
        let files = (try? FileManager.default.contentsOfDirectory(at: Paths.gallery, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        return files.filter { ["png", "jpg", "jpeg"].contains($0.pathExtension.lowercased()) }
            .map { GalleryItem(name: $0.deletingPathExtension().lastPathComponent, url: $0) }
            .sorted { $0.name < $1.name }
    }

    static func item(named name: String) -> GalleryItem? { items().first { $0.name == name } }

    /// First launch: the line art bundled with the app.
    static func seedIfEmpty() {
        guard items().isEmpty, let bundled = Bundle.main.url(forResource: "lineart", withExtension: "png") else { return }
        try? FileManager.default.copyItem(at: bundled, to: Paths.gallery.appendingPathComponent("mushrooms_fern.png"))
    }

    /// Copies an image in (as PNG if it is not one) and returns its gallery name; a taken name gets a suffix.
    @discardableResult
    static func importImage(_ src: URL, name: String? = nil, info: [String: Any]? = nil) throws -> String {
        let base = sanitize(name ?? src.deletingPathExtension().lastPathComponent)
        var stem = base, n = 2
        while FileManager.default.fileExists(atPath: Paths.gallery.appendingPathComponent(stem + ".png").path) { stem = "\(base)_\(n)"; n += 1 }
        let dst = Paths.gallery.appendingPathComponent(stem + ".png")
        if src.pathExtension.lowercased() == "png" {
            try FileManager.default.copyItem(at: src, to: dst)
        } else {
            guard let img = NSImage(contentsOf: src)?.cgImage(forProposedRect: nil, context: nil, hints: nil),
                  let out = CGImageDestinationCreateWithURL(dst as CFURL, UTType.png.identifier as CFString, 1, nil) else {
                throw CocoaError(.fileReadCorruptFile)
            }
            CGImageDestinationAddImage(out, img, nil)
            CGImageDestinationFinalize(out)
        }
        if let info, let data = try? JSONSerialization.data(withJSONObject: info, options: [.prettyPrinted, .sortedKeys]) {
            try? data.write(to: dst.deletingPathExtension().appendingPathExtension("json"))
        }
        return stem
    }

    static func remove(_ item: GalleryItem) {
        try? FileManager.default.trashItem(at: item.url, resultingItemURL: nil)
        let sidecar = item.url.deletingPathExtension().appendingPathExtension("json")
        if FileManager.default.fileExists(atPath: sidecar.path) { try? FileManager.default.trashItem(at: sidecar, resultingItemURL: nil) }
    }

    static func sanitize(_ s: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "_-"))
        let out = String(s.lowercased().unicodeScalars.map { allowed.contains($0) ? Character($0) : "_" })
        return out.isEmpty ? "wallpaper" : String(out.prefix(60))
    }

    static func load(_ item: GalleryItem) -> CGImage? {
        guard let src = CGImageSourceCreateWithURL(item.url as CFURL, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(src, 0, nil)
    }

    static func thumbnail(_ item: GalleryItem, maxPixels: Int = 360) -> NSImage? {
        guard let src = CGImageSourceCreateWithURL(item.url as CFURL, nil),
              let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                                                    kCGImageSourceThumbnailMaxPixelSize: maxPixels] as CFDictionary) else { return nil }
        return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
    }
}
