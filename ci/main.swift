import AppKit
import SwiftUI
let folder = URL(fileURLWithPath: CommandLine.arguments[1]), out = URL(fileURLWithPath: CommandLine.arguments[2])
for data in [[], [7], [UInt8](repeating: 9, count: 900_000), (0..<700_000).map { _ in UInt8.random(in: 0...255) }] as [[UInt8]] { precondition(PDFDeflate.inflate(PDFDeflate.deflate(data)) == data) }
for file in try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).sorted(by: { $0.path < $1.path }) where file.pathExtension == "pdf" {
    let size = PDFSizeTool.fileSize(of: file)!
    for (name, share, soft) in [("a", 0.6, false), ("b", 0.2, false), ("c", 0.03, true)] {
        let started = Date()
        do {
            let r = try PDFSizeTool.reduce(file, to: Int(Double(size) * share), allowSofterPictures: soft, progress: { _ in }, isCancelled: { false })
            try PDFSizeTool.save(r, to: out.appendingPathComponent(file.deletingPathExtension().lastPathComponent + "-\(name).pdf"), original: file)
            print(file.lastPathComponent, name, size, "target", r.targetSize, "->", r.size, r.reachedTarget, r.quality.map { "\($0.resolution)/\($0.quality)" } ?? "lossless", "changed \(r.changedPictures)/\(r.totalPictures)", String(format: "%.1fs", Date().timeIntervalSince(started)))
        } catch { print(file.lastPathComponent, name, "REFUSED", error.localizedDescription) }
    }
}
MainActor.assumeIsolated {
    _ = NSApplication.shared
    func shot<V: View>(_ view: V, _ width: CGFloat, _ height: CGFloat, _ name: String) {
        let host = NSHostingView(rootView: view.frame(width: width, height: height).background(Color(nsColor: .windowBackgroundColor)))
        host.frame = NSRect(x: 0, y: 0, width: width, height: height)
        let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = host; window.orderFront(nil)
        RunLoop.main.run(until: Date().addingTimeInterval(1.5)); host.layoutSubtreeIfNeeded()
        guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return }
        host.cacheDisplay(in: host.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: out.appendingPathComponent(name))
    }
    shot(DocumentToolsView(), 800, 760, "tools.png")
    shot(ReduceSizeControls(sourceURL: folder.appendingPathComponent("article.pdf")).padding(), 760, 140, "controls.png")
}
