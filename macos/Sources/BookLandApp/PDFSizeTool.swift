// BookLand — Copyright (c) 2026 Mohammad Ayati
// Licensed under the MIT License. See ../../LICENSE.

// Connects the PDF size reducer to macOS: Apple's compression and image encoders, and a check that
// compares the new PDF with the original before BookLand offers it.

import AppKit
import Compression
import Foundation
import ImageIO
import PDFKit

enum PDFSizeToolError: LocalizedError {
    case cannotRead
    case protected
    case alreadySmaller(size: Int)
    case noImprovement
    case damaged
    case checkFailed
    case wouldReplaceOriginal

    var errorDescription: String? {
        switch self {
        case .cannotRead:
            return "BookLand could not open the selected PDF."
        case .protected:
            return "This PDF is protected, so its size cannot be changed. Nothing was saved."
        case .alreadySmaller(let size):
            return "This PDF is already \(PDFSizeTool.describe(size)), which is within your target."
        case .noImprovement:
            return "This PDF is already as compact as it can be without harming it. Nothing was saved."
        case .damaged:
            return "The internal structure of this PDF is damaged, so BookLand cannot reduce it safely. Nothing was saved."
        case .checkFailed:
            return "The smaller version did not match the original closely enough, so BookLand discarded it. Nothing was saved."
        case .wouldReplaceOriginal:
            return "Choose a different name or folder, so that your original PDF stays safe."
        }
    }
}

enum PDFSizeTool {
    /// Sizes are counted as Finder counts them, where 1 MB is 1,000,000 bytes.
    static func describe(_ size: Int) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file)
    }

    static func fileSize(of url: URL) -> Int? {
        try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize
    }

    /// Creates the smaller PDF in memory. Nothing is written to disk here.
    static func reduce(_ url: URL, to targetSize: Int, allowSofterPictures: Bool,
                       progress: @escaping (Double) -> Void, isCancelled: @escaping () -> Bool) throws -> PDFReductionResult {
        guard let file = try? Data(contentsOf: url), let original = PDFDocument(data: file) else { throw PDFSizeToolError.cannotRead }
        guard !original.isLocked, !original.isEncrypted else { throw PDFSizeToolError.protected }
        guard file.count > targetSize else { throw PDFSizeToolError.alreadySmaller(size: file.count) }

        func run(_ bytes: [UInt8]) throws -> PDFReductionResult {
            try PDFSizeReducer(fileBytes: bytes, progress: progress, isCancelled: isCancelled)
                .reduce(to: targetSize, allowSofterPictures: allowSofterPictures)
        }
        var result: PDFReductionResult
        do {
            result = try run([UInt8](file))
        } catch PDFStructureError.protected {
            throw PDFSizeToolError.protected
        } catch is PDFStructureError {
            // PDFKit can often repair a damaged file. The check below still compares it with the original.
            guard let repaired = original.dataRepresentation() else { throw PDFSizeToolError.damaged }
            do {
                let second = try run([UInt8](repaired))
                result = PDFReductionResult(data: second.data, originalSize: file.count, targetSize: targetSize, quality: second.quality,
                                            changedPictures: second.changedPictures, totalPictures: second.totalPictures,
                                            untouchedPictures: second.untouchedPictures)
            } catch is PDFStructureError {
                throw PDFSizeToolError.damaged
            }
        }
        guard result.size < file.count else { throw PDFSizeToolError.noImprovement }
        guard let reduced = PDFDocument(data: Data(result.data)),
              try matches(original, reduced, isCancelled: isCancelled) else { throw PDFSizeToolError.checkFailed }
        progress(1)
        return result
    }

    static func save(_ result: PDFReductionResult, to destination: URL, original: URL) throws {
        let target = destination.resolvingSymlinksInPath().standardizedFileURL
        guard target != original.resolvingSymlinksInPath().standardizedFileURL else { throw PDFSizeToolError.wouldReplaceOriginal }
        try Data(result.data).write(to: destination, options: .atomic)
    }

    // MARK: - Check against the original

    private static func matches(_ original: PDFDocument, _ reduced: PDFDocument, isCancelled: () -> Bool) throws -> Bool {
        guard original.pageCount == reduced.pageCount else { return false }
        // Text and layout are compared on every page, and the appearance on up to 60 pages spread over the file.
        let step = max(1, original.pageCount / 60)
        for index in 0..<original.pageCount {
            if isCancelled() { throw PDFReductionCancelled() }
            let isSame: Bool = autoreleasepool {
                guard let before = original.page(at: index), let after = reduced.page(at: index),
                      before.bounds(for: .cropBox) == after.bounds(for: .cropBox), before.rotation == after.rotation,
                      before.annotations.count == after.annotations.count, before.string == after.string else { return false }
                return index % step != 0 || looksAlike(before, after)
            }
            if !isSame { return false }
        }
        return true
    }

    /// Compares the average colour of small areas. Fine grain may differ, but a missing, dark or
    /// wrongly coloured picture is noticed.
    private static func looksAlike(_ first: PDFPage, _ second: PDFPage) -> Bool {
        guard let before = smallImage(of: first), let after = smallImage(of: second), before.count == after.count else { return false }
        return zip(before, after).allSatisfy { abs($0 - $1) <= 26 }
    }

    /// The page as a coarse grid, where each value is the mean of 8 by 8 pixels of one colour.
    private static func smallImage(of page: PDFPage) -> [Int]? {
        let side = 320, cell = 8
        guard let context = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        context.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: side, height: side))
        context.interpolationQuality = .high
        let box = page.bounds(for: .cropBox)
        let longest = max(box.width, box.height)
        guard longest > 0 else { return nil }
        context.scaleBy(x: CGFloat(side) / longest, y: CGFloat(side) / longest)
        page.draw(with: .cropBox, to: context)
        guard let pixels = context.data?.assumingMemoryBound(to: UInt8.self) else { return nil }
        let cells = side / cell
        var sums = [Int](repeating: 0, count: cells * cells * 3)
        for y in 0..<side {
            for x in 0..<side {
                let target = ((y / cell) * cells + x / cell) * 3, source = y * context.bytesPerRow + x * 4
                for part in 0..<3 { sums[target + part] += Int(pixels[source + part]) }
            }
        }
        return sums.map { $0 / (cell * cell) }
    }
}

// MARK: - Apple's lossless compression

enum PDFDeflate {
    static func inflate(_ data: [UInt8]) -> [UInt8]? {
        // Two header bytes come before the compressed data, and a checksum after it.
        guard data.count > 2, data[0] & 0x0F == 8, (Int(data[0]) << 8 | Int(data[1])) % 31 == 0 else { return nil }
        return process(data, from: 2, COMPRESSION_STREAM_DECODE)
    }

    static func deflate(_ data: [UInt8]) -> [UInt8] {
        let body: [UInt8] = data.isEmpty ? [3, 0] : process(data, from: 0, COMPRESSION_STREAM_ENCODE) ?? stored(data)
        var first: UInt32 = 1, second: UInt32 = 0
        var index = 0
        while index < data.count {
            let end = min(index + 5552, data.count)
            while index < end {
                first &+= UInt32(data[index])
                second &+= first
                index += 1
            }
            first %= 65521
            second %= 65521
        }
        let checksum = second << 16 | first
        return [0x78, 0x9C] + body + [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: checksum >> UInt32($0)) }
    }

    /// Uncompressed blocks, used only if the encoder is unavailable.
    private static func stored(_ data: [UInt8]) -> [UInt8] {
        var result: [UInt8] = []
        var start = 0
        while start < data.count {
            let end = min(start + 65_535, data.count)
            let count = UInt16(end - start)
            result += [end == data.count ? 1 : 0, UInt8(count & 0xFF), UInt8(count >> 8), UInt8(~count & 0xFF), UInt8(~count >> 8)]
            result += data[start..<end]
            start = end
        }
        return result
    }

    private static func process(_ data: [UInt8], from start: Int, _ operation: compression_stream_operation) -> [UInt8]? {
        let capacity = 1 << 18
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: capacity)
        defer { buffer.deallocate() }
        let stream = UnsafeMutablePointer<compression_stream>.allocate(capacity: 1)
        defer { stream.deallocate() }
        guard compression_stream_init(stream, operation, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK else { return nil }
        defer { compression_stream_destroy(stream) }

        return data.withUnsafeBufferPointer { input -> [UInt8]? in
            guard let base = input.baseAddress else { return nil }
            var result: [UInt8] = []
            stream.pointee.src_ptr = base + start
            stream.pointee.src_size = input.count - start
            while true {
                stream.pointee.dst_ptr = buffer
                stream.pointee.dst_size = capacity
                let status = compression_stream_process(stream, Int32(COMPRESSION_STREAM_FINALIZE.rawValue))
                let produced = capacity - stream.pointee.dst_size
                result.append(contentsOf: UnsafeBufferPointer(start: buffer, count: produced))
                if status == COMPRESSION_STATUS_END { return result }
                if status != COMPRESSION_STATUS_OK || produced == 0 { return nil }
            }
        }
    }
}

// MARK: - Apple's image encoder

enum PDFPictureCoder {
    static func inPool<Result>(_ work: () -> Result) -> Result { autoreleasepool(invoking: work) }

    /// Reads a JPEG or JPEG 2000 picture without converting its colours.
    static func decode(_ data: [UInt8]) -> PDFRaster? {
        guard let source = CGImageSourceCreateWithData(Data(data) as CFData, nil),
              let stored = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCache: false] as CFDictionary) else { return nil }
        switch stored.alphaInfo {
        case .none, .noneSkipFirst, .noneSkipLast: break
        default: return nil
        }
        let components: Int
        switch stored.colorSpace?.model {
        case .monochrome?: components = 1
        case .rgb?: components = 3
        default: return nil
        }
        // The PDF itself says what the colours mean, so the raw numbers must stay as they are.
        let space = components == 1 ? CGColorSpaceCreateDeviceGray() : CGColorSpaceCreateDeviceRGB()
        guard let image = stored.copy(colorSpace: space) else { return nil }
        let width = image.width, height = image.height
        let row = components == 1 ? width : width * 4
        let layout = components == 1 ? CGImageAlphaInfo.none : CGImageAlphaInfo.noneSkipLast
        var drawn = [UInt8](repeating: 0, count: row * height)
        let isDrawn = drawn.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: row, space: space, bitmapInfo: layout.rawValue) else { return false }
            context.interpolationQuality = .none
            context.setBlendMode(.copy)
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard isDrawn else { return nil }
        if components == 1 { return PDFRaster(width: width, height: height, components: 1, pixels: drawn) }
        var pixels = [UInt8](repeating: 0, count: width * height * 3)
        drawn.withUnsafeBufferPointer { input in
            pixels.withUnsafeMutableBufferPointer { output in
                for index in 0..<(width * height) {
                    output[index * 3] = input[index * 4]
                    output[index * 3 + 1] = input[index * 4 + 1]
                    output[index * 3 + 2] = input[index * 4 + 2]
                }
            }
        }
        return PDFRaster(width: width, height: height, components: 3, pixels: pixels)
    }

    static func encodeJPEG(_ raster: PDFRaster, quality: Double) -> [UInt8]? {
        let space = raster.components == 1 ? CGColorSpaceCreateDeviceGray() : CGColorSpaceCreateDeviceRGB()
        guard let provider = CGDataProvider(data: Data(raster.pixels) as CFData),
              let image = CGImage(width: raster.width, height: raster.height, bitsPerComponent: 8, bitsPerPixel: 8 * raster.components,
                                  bytesPerRow: raster.width * raster.components, space: space,
                                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue), provider: provider,
                                  decode: nil, shouldInterpolate: false, intent: .defaultIntent) else { return nil }
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, "public.jpeg" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return [UInt8](output as Data)
    }
}
