// BookLand — Copyright (c) 2026 Mohammad Ayati
// Licensed under the MIT License. See ../../LICENSE.

import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Runs one size reduction in the background, so the window stays responsive.
@MainActor
final class PDFSizeJob: ObservableObject {
    @Published private(set) var isRunning = false
    @Published private(set) var progress = 0.0
    @Published private(set) var result: PDFReductionResult?
    @Published var message: String?

    private var stopSignal = StopSignal()

    func start(_ url: URL, targetSize: Int, allowSofterPictures: Bool) {
        reset()
        isRunning = true
        let signal = stopSignal
        DispatchQueue.global(qos: .userInitiated).async {
            let outcome = Result {
                try PDFSizeTool.reduce(url, to: targetSize, allowSofterPictures: allowSofterPictures, progress: { value in
                    DispatchQueue.main.async {
                        guard self.stopSignal === signal else { return }
                        self.progress = max(self.progress, value)
                    }
                }, isCancelled: { signal.isStopped })
            }
            DispatchQueue.main.async {
                // A newer job or another PDF may have taken over in the meantime.
                guard self.stopSignal === signal else { return }
                self.isRunning = false
                switch outcome {
                case .success(let result): self.result = result
                case .failure(let error) where error is PDFReductionCancelled: break
                case .failure(let error): self.message = error.localizedDescription
                }
            }
        }
    }

    /// Stops any work and forgets an unsaved result.
    func reset() {
        stopSignal.stop()
        stopSignal = StopSignal()
        isRunning = false
        progress = 0
        result = nil
        message = nil
    }

    private final class StopSignal {
        private let lock = NSLock()
        private var stopped = false
        var isStopped: Bool { lock.lock(); defer { lock.unlock() }; return stopped }
        func stop() { lock.lock(); stopped = true; lock.unlock() }
    }
}

struct ReduceSizeControls: View {
    let sourceURL: URL?

    private enum Unit: String, CaseIterable {
        case megabytes = "MB", kilobytes = "KB"
        var bytes: Double { self == .megabytes ? 1_000_000 : 1_000 }
    }

    @StateObject private var job = PDFSizeJob()
    @State private var targetText = "5"
    @State private var unit = Unit.megabytes
    @State private var allowSofterPictures = false
    @State private var savedName: String?

    private var currentSize: Int? { sourceURL.flatMap(PDFSizeTool.fileSize) }

    private var targetSize: Int? {
        let text = targetText.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: ",", with: ".")
        guard let value = Double(text), value > 0, value * unit.bytes < 1e12 else { return nil }
        return Int(value * unit.bytes)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Target size")
                TextField("5", text: $targetText)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 72)
                Picker("Unit", selection: $unit) {
                    ForEach(Unit.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .labelsHidden()
                .fixedSize()
                if let currentSize {
                    Text("now \(PDFSizeTool.describe(currentSize))")
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Reduce size", action: start)
                    .disabled(sourceURL == nil || targetSize == nil || job.isRunning)
            }
            Toggle("Allow softer pictures if the target cannot be reached otherwise", isOn: $allowSofterPictures)
                .disabled(job.isRunning)

            if job.isRunning {
                HStack {
                    ProgressView(value: job.progress)
                    Button("Cancel") { job.reset() }
                }
            }
            if let result = job.result {
                VStack(alignment: .leading, spacing: 8) {
                    Label(headline(result), systemImage: result.reachedTarget ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                        .foregroundStyle(result.reachedTarget ? .green : .orange)
                    Text(explanation(result))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack {
                        if let savedName {
                            Text("Saved as \(savedName). Your original is unchanged.")
                                .font(.callout)
                        }
                        Spacer()
                        Button("Save \(PDFSizeTool.describe(result.size)) PDF…") { save(result) }
                    }
                }
            }
            if let message = job.message {
                Label(message, systemImage: "info.circle")
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .onChange(of: sourceURL) { _ in clear() }
        .onChange(of: targetText) { _ in clear() }
        .onChange(of: unit) { _ in clear() }
        .onChange(of: allowSofterPictures) { _ in clear() }
        .onDisappear { job.reset() }
    }

    private func clear() {
        savedName = nil
        job.reset()
    }

    private func start() {
        guard let sourceURL, let targetSize else { return }
        savedName = nil
        job.start(sourceURL, targetSize: targetSize, allowSofterPictures: allowSofterPictures)
    }

    private func headline(_ result: PDFReductionResult) -> String {
        let change = "\(PDFSizeTool.describe(result.originalSize)) → \(PDFSizeTool.describe(result.size))"
        return result.reachedTarget ? "Ready to save, \(change)" : "Target not reached, \(change)"
    }

    private func explanation(_ result: PDFReductionResult) -> String {
        var parts: [String] = []
        if let quality = result.quality {
            let pictures = result.changedPictures == 1 ? "1 picture was" : "\(result.changedPictures) pictures were"
            let look: String
            switch quality.resolution {
            case 250...: look = "Print quality is kept."
            case 150...: look = "They stay sharp on screen and in normal printing."
            default: look = "They are visibly softer, so look through the file before you share it."
            }
            parts.append("\(pictures) stored more compactly, at up to \(Int(quality.resolution)) pixels per inch. \(look)")
            parts.append("Text, links, notes and drawings are unchanged.")
        } else {
            parts.append("Only invisible waste was removed, so every page looks exactly the same.")
        }
        if !result.reachedTarget {
            if result.totalPictures == result.untouchedPictures {
                parts.append("The rest is text, drawings or pictures that cannot be reduced safely.")
            } else if allowSofterPictures {
                parts.append("This is the smallest size that stays readable.")
            } else {
                parts.append("This is the smallest size that keeps pictures sharp. Allow softer pictures to go further.")
            }
        }
        return parts.joined(separator: " ")
    }

    private func save(_ result: PDFReductionResult) {
        guard let sourceURL else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.pdf]
        panel.nameFieldStringValue = "\(sourceURL.deletingPathExtension().lastPathComponent)-smaller.pdf"
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let destination = panel.url else { return }
        do {
            try PDFSizeTool.save(result, to: destination, original: sourceURL)
            savedName = destination.lastPathComponent
            job.message = nil
        } catch {
            job.message = error.localizedDescription
        }
    }
}
