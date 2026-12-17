// BookLand — Copyright (c) 2026 Mohammad Ayati
// Licensed under the MIT License. See ../../LICENSE.

// Makes a PDF smaller until it fits a size chosen by the reader, with the least possible loss.
//
// 1. Invisible waste is removed first. This changes nothing on the page.
// 2. Only if that is not enough, photographs and scans are stored more compactly. Each picture is
//    judged by its real printed size on the page, and the gentlest setting that fits is used.
// Text, fonts, vector drawings, links, notes and black-and-white scans are never altered.

import Foundation

struct PDFRaster {
    var width: Int
    var height: Int
    /// 1 for grey, 3 for colour.
    var components: Int
    var pixels: [UInt8]
}

/// One step between "almost identical" and "smallest".
struct PDFPictureQuality: Equatable {
    /// Pixels per printed inch. Pictures are never enlarged to reach it.
    let resolution: Double
    let quality: Double

    /// Ordered from best to smallest.
    static let steps: [PDFPictureQuality] = [
        .init(resolution: 600, quality: 0.92), .init(resolution: 450, quality: 0.90),
        .init(resolution: 400, quality: 0.88), .init(resolution: 350, quality: 0.86),
        .init(resolution: 300, quality: 0.86), .init(resolution: 300, quality: 0.82),
        .init(resolution: 300, quality: 0.78), .init(resolution: 275, quality: 0.78),
        .init(resolution: 250, quality: 0.78), .init(resolution: 250, quality: 0.74),
        .init(resolution: 225, quality: 0.74), .init(resolution: 225, quality: 0.70),
        .init(resolution: 200, quality: 0.70), .init(resolution: 200, quality: 0.65),
        .init(resolution: 185, quality: 0.65), .init(resolution: 170, quality: 0.65),
        .init(resolution: 170, quality: 0.60), .init(resolution: 160, quality: 0.60),
        .init(resolution: 150, quality: 0.60), .init(resolution: 150, quality: 0.55),
        // Below this line pictures become visibly softer.
        .init(resolution: 140, quality: 0.52), .init(resolution: 130, quality: 0.50),
        .init(resolution: 120, quality: 0.48), .init(resolution: 110, quality: 0.45),
        .init(resolution: 100, quality: 0.42), .init(resolution: 96, quality: 0.38),
        .init(resolution: 84, quality: 0.35), .init(resolution: 72, quality: 0.32)
    ]

    static let lastSharpStep = 19
}

struct PDFReductionResult {
    let data: [UInt8]
    let originalSize: Int
    let targetSize: Int
    /// Nil when removing invisible waste was enough and no picture was touched.
    let quality: PDFPictureQuality?
    let changedPictures: Int
    let totalPictures: Int
    /// Pictures in print colours (CMYK) or rare formats, which are left alone.
    let untouchedPictures: Int

    var size: Int { data.count }
    var reachedTarget: Bool { data.count <= targetSize }
}

struct PDFReductionCancelled: Error {}

final class PDFSizeReducer {
    private enum Source {
        case encoded                                            // JPEG or JPEG 2000
        case plain(bits: Int, components: Int, palette: [UInt8]?)
    }

    private struct Picture {
        let number: Int
        let range: Range<Int>
        let dictionary: PDFDictionary
        let filters: [(name: String, parameters: PDFDictionary?)]
        let source: Source
        let width: Int
        let height: Int
        let components: Int
        let colorSpace: PDFValue
        let isSoftMask: Bool
        /// Drawings with flat colours suffer most from JPEG, so they are changed only when really needed.
        let isLineArt: Bool
        var resolution: Double
        /// Number of the picture that holds the transparency of this one.
        var softMask: Int?
    }

    private let reader: PDFFileReader
    private var softMasks: [Int: Picture] = [:]
    private let originalSize: Int
    private let progress: (Double) -> Void
    private let isCancelled: () -> Bool

    init(fileBytes: [UInt8], progress: @escaping (Double) -> Void = { _ in }, isCancelled: @escaping () -> Bool = { false }) throws {
        reader = try PDFFileReader(fileBytes)
        originalSize = fileBytes.count
        self.progress = progress
        self.isCancelled = isCancelled
    }

    func reduce(to targetSize: Int, allowSofterPictures: Bool) throws -> PDFReductionResult {
        let used = try PDFFileWriter.usedObjects(in: reader)
        try checkCancelled()
        let lossless = try losslessReplacements(used)
        let (pictures, total) = try findPictures(used, lossless: lossless)
        let compact = try PDFFileWriter.write(reader, used: used, replacing: lossless)
        progress(0.1)

        func result(_ data: [UInt8], _ quality: PDFPictureQuality?, changed: Int) -> PDFReductionResult {
            PDFReductionResult(data: data, originalSize: originalSize, targetSize: targetSize, quality: quality,
                               changedPictures: changed, totalPictures: total,
                               untouchedPictures: total - pictures.filter { !$0.isSoftMask }.count)
        }
        if compact.count <= targetSize || pictures.isEmpty { return result(compact, nil, changed: 0) }

        // Everything in the file apart from the pictures that may change.
        let storedSizes = pictures.map { lossless[$0.number]?.data.count ?? $0.range.count }
        let fixedSize = compact.count - storedSizes.reduce(0, +)

        let lastStep = allowSofterPictures ? PDFPictureQuality.steps.count - 1 : PDFPictureQuality.lastSharpStep
        var best: (step: Int, replacements: [Int: PDFReplacementStream])?
        var low = 0
        var high = lastStep
        let passes = Double(Int(log2(Double(lastStep + 1)).rounded(.up)) + 1)
        var pass = 0.0

        func attempt(_ step: Int, stopAbove budget: Int?) throws -> (size: Int, replacements: [Int: PDFReplacementStream])? {
            let start = 0.1 + 0.85 * min(pass / passes, 0.95)
            let found = try encode(pictures, storedSizes, at: PDFPictureQuality.steps[step], budget: budget) { fraction in
                self.progress(start + fraction * 0.85 / passes)
            }
            pass += 1
            return found
        }

        // Halve the range each time: the first step that fits is the gentlest one.
        while low <= high {
            let middle = (low + high) / 2
            if let found = try attempt(middle, stopAbove: targetSize - fixedSize), fixedSize + found.size <= targetSize {
                let data = try PDFFileWriter.write(reader, used: used, replacing: lossless.merging(found.replacements) { $1 })
                if data.count <= targetSize {
                    best = (middle, found.replacements)
                    high = middle - 1
                    continue
                }
            }
            low = middle + 1
        }
        let chosen: (step: Int, replacements: [Int: PDFReplacementStream])
        if let best {
            chosen = best
        } else if let smallest = try attempt(lastStep, stopAbove: nil) {
            chosen = (lastStep, smallest.replacements)
        } else {
            return result(compact, nil, changed: 0)
        }
        let data = try PDFFileWriter.write(reader, used: used, replacing: lossless.merging(chosen.replacements) { $1 })
        let visible = Set(pictures.filter { !$0.isSoftMask }.map { $0.number })
        let changed = chosen.replacements.keys.filter { visible.contains($0) }.count
        progress(0.95)
        return result(data, changed == 0 ? nil : PDFPictureQuality.steps[chosen.step], changed: changed)
    }

    private func checkCancelled() throws { if isCancelled() { throw PDFReductionCancelled() } }

    // MARK: - Lossless part

    private func losslessReplacements(_ used: [Int]) throws -> [Int: PDFReplacementStream] {
        var result: [Int: PDFReplacementStream] = [:]
        for number in used {
            guard let object = try reader.object(number), let range = object.streamRange,
                  var dictionary = object.value.dictionary, range.count > 64 else { continue }
            let filters = try reader.filters(of: dictionary)
            if filters.isEmpty {
                guard dictionary["F"] == nil, dictionary["Type"]?.name != "Metadata" else { continue }
                let packed = PDFDeflate.deflate(Array(reader.bytes[range]))
                guard packed.count + 24 < range.count else { continue }
                dictionary["DecodeParms"] = nil
                dictionary["Filter"] = .name("FlateDecode")
                result[number] = PDFReplacementStream(dictionary: dictionary, data: packed)
            } else if filters.count == 1, filters[0].name == "DCTDecode" {
                // Camera details and editor data inside a JPEG are never shown by a PDF.
                let data = reader.bytes[range]
                guard let clean = PDFJPEG.removingMarkers([0xE1, 0xED, 0xFE], from: Array(data)), clean.count < data.count else { continue }
                result[number] = PDFReplacementStream(dictionary: dictionary, data: clean)
            }
        }
        return result
    }

    // MARK: - Finding pictures

    private func findPictures(_ used: [Int], lossless: [Int: PDFReplacementStream]) throws -> (pictures: [Picture], total: Int) {
        let usage = try PDFPictureUsage(reader: reader)
        var pictures: [Int: Picture] = [:]
        var owners: [Int: Int] = [:]   // soft mask -> picture that uses it
        var frozen: Set<Int> = []
        var total = 0

        for number in used {
            guard let dictionary = try reader.object(number)?.value.dictionary, dictionary["Subtype"]?.name == "Image",
                  case .reference(let mask, _)? = dictionary["SMask"] else { continue }
            owners[mask] = number
            // A matte ties the mask to the exact pixels of its picture.
            if try reader.object(mask)?.value.dictionary?["Matte"] != nil { frozen.formUnion([mask, number]) }
        }

        for number in used {
            guard let object = try reader.object(number), let range = object.streamRange,
                  let dictionary = object.value.dictionary, dictionary["Subtype"]?.name == "Image" else { continue }
            let isSoftMask = owners[number] != nil
            if !isSoftMask { total += 1 }
            guard !frozen.contains(number),
                  var picture = try describePicture(number, range, dictionary, storedSize: lossless[number]?.data.count ?? range.count,
                                                    isSoftMask: isSoftMask, usage) else { continue }
            if let owner = owners[number] {
                picture.resolution = usage.resolution(of: owner, width: picture.width, height: picture.height)
                softMasks[number] = picture
            } else if case .reference(let mask, _)? = dictionary["SMask"] {
                picture.softMask = mask
            }
            if range.count > 4096 { pictures[number] = picture }
        }
        return (pictures.values.sorted { $0.number < $1.number }, total)
    }

    private func describePicture(_ number: Int, _ range: Range<Int>, _ dictionary: PDFDictionary, storedSize: Int, isSoftMask: Bool, _ usage: PDFPictureUsage) throws -> Picture? {
        if case .bool(true) = try reader.resolve(dictionary["ImageMask"]) { return nil }
        if try reader.resolve(dictionary["Mask"]).array != nil { return nil }   // transparency by exact colour
        if let data = try reader.resolve(dictionary["SMaskInData"]).int, data != 0 { return nil }
        guard let width = try reader.resolve(dictionary["Width"]).int, let height = try reader.resolve(dictionary["Height"]).int,
              width > 0, height > 0, width < 60_000, height < 60_000, width * height < 160_000_000 else { return nil }
        let filters = try reader.filters(of: dictionary)
        let last = filters.last?.name ?? ""
        let bits = try reader.resolve(dictionary["BitsPerComponent"]).int ?? 8

        guard let color = try describeColor(dictionary["ColorSpace"]) else { return nil }
        if let decode = try reader.resolve(dictionary["Decode"]).array {
            let values = decode.compactMap { $0.double }
            let top = color.palette == nil ? 1.0 : Double((1 << min(bits, 16)) - 1)
            guard values.count == decode.count, values.enumerated().allSatisfy({ $1 == ($0 % 2 == 0 ? 0 : top) }) else { return nil }
        }

        let source: Source
        var isLineArt = false
        switch last {
        case "DCTDecode", "JPXDecode":
            guard color.palette == nil, filters.last?.parameters?["ColorTransform"] == nil, last == "JPXDecode" || bits == 8 else { return nil }
            source = .encoded
        case "", "FlateDecode", "ASCII85Decode", "ASCIIHexDecode":
            guard color.palette == nil ? (bits == 8 || bits == 16) : (bits == 2 || bits == 4 || bits == 8) else { return nil }
            source = .plain(bits: bits, components: color.palette == nil ? color.components : 1, palette: color.palette)
            isLineArt = Double(storedSize) < Double(width * height) * 0.15
        default:
            return nil   // black-and-white scans are already compact, and loss would damage their text
        }
        return Picture(number: number, range: range, dictionary: dictionary, filters: filters, source: source, width: width, height: height,
                       components: color.components, colorSpace: color.base, isSoftMask: isSoftMask, isLineArt: isLineArt,
                       resolution: usage.resolution(of: number, width: width, height: height))
    }

    /// Accepts grey and RGB pictures, including those with a palette.
    private func describeColor(_ value: PDFValue?) throws -> (base: PDFValue, components: Int, palette: [UInt8]?)? {
        guard let value else { return nil }
        let space = try reader.resolve(value)
        if let name = space.name {
            switch name {
            case "DeviceGray", "G", "CalGray": return (value, 1, nil)
            case "DeviceRGB", "RGB", "CalRGB": return (value, 3, nil)
            default: return nil
            }
        }
        guard let items = space.array, let kind = try reader.resolve(items.first).name else { return nil }
        switch kind {
        case "DeviceGray", "CalGray": return (value, 1, nil)
        case "DeviceRGB", "CalRGB": return (value, 3, nil)
        case "ICCBased":
            guard items.count > 1, let profile = try reader.resolve(items[1]).dictionary,
                  let count = try reader.resolve(profile["N"]).int, count == 1 || count == 3 else { return nil }
            return (value, count, nil)
        case "Indexed", "I":
            guard items.count == 4, let base = try describeColor(items[1]), base.palette == nil else { return nil }
            let palette: [UInt8]
            switch try reader.resolve(items[3]) {
            case .string(let raw): palette = PDFText.bytes(of: raw)
            default:
                guard case .reference(let number, _) = items[3], let object = try reader.object(number),
                      let data = reader.decodedStream(of: object) else { return nil }
                palette = data
            }
            return (base.base, base.components, palette)
        default:
            return nil
        }
    }

    // MARK: - Storing pictures more compactly

    private func encode(_ pictures: [Picture], _ storedSizes: [Int], at step: PDFPictureQuality, budget: Int?,
                        progress: @escaping (Double) -> Void) throws -> (size: Int, replacements: [Int: PDFReplacementStream])? {
        let lock = NSLock()
        var replacements: [Int: PDFReplacementStream] = [:]
        var size = 0
        var finished = 0
        var stopped = false

        DispatchQueue.concurrentPerform(iterations: pictures.count) { index in
            lock.lock()
            let skip = stopped || isCancelled()
            lock.unlock()
            if skip { return }
            let replacement = PDFPictureCoder.inPool { self.encode(pictures[index], at: step) }
            // Saving twice is only worth it when it really saves space.
            let isUseful = replacement.map { Double($0.data.count) < Double(storedSizes[index]) * 0.92 } ?? false
            lock.lock()
            if isUseful, let replacement { replacements[pictures[index].number] = replacement }
            size += isUseful ? replacement!.data.count : storedSizes[index]
            finished += 1
            if let budget, size > budget { stopped = true }
            let fraction = Double(finished) / Double(pictures.count)
            lock.unlock()
            progress(fraction)
        }
        try checkCancelled()
        return stopped ? nil : (size, replacements)
    }

    private func encode(_ picture: Picture, at step: PDFPictureQuality) -> PDFReplacementStream? {
        let scale = min(1, step.resolution / picture.resolution)
        let shrinks = scale < 0.9
        if picture.isSoftMask, !shrinks { return nil }
        if picture.isLineArt, !picture.isSoftMask, step.resolution > 200 { return nil }
        guard var raster = decode(picture) else { return nil }
        if let mask = picture.softMask.flatMap({ softMasks[$0] }), mask.width == raster.width, mask.height == raster.height,
           mask.components == 1, let transparency = decode(mask) {
            PDFResampler.fillHiddenAreas(of: &raster, transparency: transparency.pixels)
        }
        if shrinks {
            let width = max(1, Int((Double(picture.width) * scale).rounded())), height = max(1, Int((Double(picture.height) * scale).rounded()))
            raster = PDFResampler.shrink(raster, width: width, height: height)
        }

        var dictionary = picture.dictionary
        for key in ["DecodeParms", "DP", "F", "Decode", "Metadata"] { dictionary[key] = nil }
        dictionary["Width"] = .integer(raster.width)
        dictionary["Height"] = .integer(raster.height)
        dictionary["BitsPerComponent"] = .integer(8)
        dictionary["ColorSpace"] = picture.colorSpace

        if picture.isSoftMask {
            // Transparency keeps exact values, so edges stay clean.
            let row = raster.width * raster.components
            let data = PDFDeflate.deflate(PDFStreamFilters.applyUpPredictor(raster.pixels, rowLength: row))
            var parameters = PDFDictionary()
            parameters["Predictor"] = .integer(12)
            parameters["Colors"] = .integer(raster.components)
            parameters["Columns"] = .integer(raster.width)
            dictionary["Filter"] = .name("FlateDecode")
            dictionary["DecodeParms"] = .dictionary(parameters)
            return PDFReplacementStream(dictionary: dictionary, data: data)
        }
        guard let encoded = PDFPictureCoder.encodeJPEG(raster, quality: step.quality),
              let info = PDFJPEG.info(encoded), info.width == raster.width, info.height == raster.height, info.components == raster.components,
              let data = PDFJPEG.removingMarkers([0xE1, 0xE2, 0xED, 0xFE], from: encoded) else { return nil }
        dictionary["Filter"] = .name("DCTDecode")
        return PDFReplacementStream(dictionary: dictionary, data: data)
    }

    private func decode(_ picture: Picture) -> PDFRaster? {
        var data = Array(reader.bytes[picture.range])
        let lossless: ArraySlice<(name: String, parameters: PDFDictionary?)>
        if case .encoded = picture.source { lossless = picture.filters.dropLast() } else { lossless = picture.filters[...] }
        for filter in lossless {
            guard let next = PDFStreamFilters.decode(data, filter: filter.name, parameters: filter.parameters) else { return nil }
            data = next
        }
        switch picture.source {
        case .encoded:
            guard let raster = PDFPictureCoder.decode(data), raster.width == picture.width, raster.height == picture.height,
                  raster.components == picture.components else { return nil }
            return raster
        case .plain(let bits, let components, let palette):
            let samples = picture.width * components
            let row = (samples * bits + 7) / 8
            guard data.count >= row * picture.height else { return nil }
            var pixels = [UInt8](repeating: 0, count: picture.width * picture.height * picture.components)
            if let palette {
                let parts = picture.components
                let colors = palette.count / parts
                guard colors > 0 else { return nil }
                let mask = (1 << bits) - 1
                var target = 0
                for line in 0..<picture.height {
                    for column in 0..<picture.width {
                        let bit = column * bits
                        let code = (Int(data[line * row + bit / 8]) >> (8 - bits - bit % 8)) & mask
                        let entry = min(code, colors - 1) * parts
                        for part in 0..<parts { pixels[target] = palette[entry + part]; target += 1 }
                    }
                }
            } else if bits == 16 {
                for index in pixels.indices { pixels[index] = data[index * 2] }
            } else {
                pixels = data.count == pixels.count ? data : Array(data[0..<pixels.count])
            }
            return PDFRaster(width: picture.width, height: picture.height, components: picture.components, pixels: pixels)
        }
    }
}

// MARK: - Where pictures appear

/// Follows the drawing instructions of every page to learn how large each picture is printed.
final class PDFPictureUsage {
    private struct Matrix {
        var a = 1.0, b = 0.0, c = 0.0, d = 1.0
        /// Position is irrelevant here, so only scale and rotation are tracked.
        func concatenated(to outer: Matrix) -> Matrix {
            Matrix(a: a * outer.a + b * outer.c, b: a * outer.b + b * outer.d,
                   c: c * outer.a + d * outer.c, d: c * outer.b + d * outer.d)
        }
        var width: Double { (a * a + b * b).squareRoot() }
        var height: Double { (c * c + d * d).squareRoot() }
    }

    private let reader: PDFFileReader
    private var printed: [Int: (width: Double, height: Double)] = [:]
    private var largestPage = 0.0
    private var forms: [Int: [UInt8]] = [:]
    private var budget = 0

    init(reader: PDFFileReader) throws {
        self.reader = reader
        let catalog = try reader.resolve(reader.trailer["Root"]).dictionary
        var visited: Set<Int> = []
        if let pages = catalog?["Pages"] { try visit(pages, resources: nil, box: nil, &visited, depth: 0) }
        if largestPage <= 0 { largestPage = 842 }
    }

    /// Pixels per printed inch at the largest size the picture is shown.
    func resolution(of number: Int, width: Int, height: Int) -> Double {
        let longest = Double(max(width, height))
        guard let size = printed[number], size.width > 0.5, size.height > 0.5 else {
            // Used somewhere we cannot see, so assume it fills the page and is therefore reduced less.
            return max(1, longest * 72 / largestPage)
        }
        return max(1, min(Double(width) * 72 / size.width, Double(height) * 72 / size.height))
    }

    private func visit(_ node: PDFValue, resources: PDFValue?, box: PDFValue?, _ visited: inout Set<Int>, depth: Int) throws {
        guard depth < 64 else { return }
        if case .reference(let number, _) = node, !visited.insert(number).inserted { return }
        guard let dictionary = try reader.resolve(node).dictionary else { return }
        let resources = dictionary["Resources"] ?? resources
        let box = dictionary["MediaBox"] ?? box
        if let kids = try reader.resolve(dictionary["Kids"]).array {
            for kid in kids { try visit(kid, resources: resources, box: box, &visited, depth: depth + 1) }
            return
        }
        let unit = try reader.resolve(dictionary["UserUnit"]).double ?? 1
        let corners = try (reader.resolve(box).array ?? []).compactMap { try reader.resolve($0).double }
        if corners.count == 4 {
            largestPage = max(largestPage, abs(corners[2] - corners[0]) * unit, abs(corners[3] - corners[1]) * unit)
        }
        var content: [UInt8] = []
        let contents = try reader.resolve(dictionary["Contents"])
        let parts = contents.array ?? [dictionary["Contents"] ?? .null]
        for part in parts {
            guard case .reference(let number, _) = part, let object = try reader.object(number),
                  let data = reader.decodedStream(of: object) else { continue }
            content += data
            content.append(10)
        }
        budget = 4000
        try follow(content, try reader.resolve(resources).dictionary, Matrix(a: unit, d: unit), depth: 0)
    }

    private func follow(_ content: [UInt8], _ resources: PDFDictionary?, _ start: Matrix, depth: Int) throws {
        let objects = try reader.resolve(resources?["XObject"]).dictionary
        guard let objects, !objects.entries.isEmpty else { return }
        var matrix = start
        var saved: [Matrix] = []
        var numbers: [Double] = []
        var name: String?
        var parser = PDFParser(content)
        while true {
            parser.skipSpace()
            guard !parser.atEnd else { return }
            let byte = content[parser.position]
            switch byte {
            case 0x2B, 0x2D, 0x2E, 0x30...0x39:
                numbers.append(parser.takeNumber().value)
            case 0x2F:
                name = parser.takeName()
            case 0x28, 0x3C, 0x5B:
                guard (try? parser.parseValue()) != nil else { return }
            case 0x29, 0x3E, 0x5D, 0x7B, 0x7D:
                parser.position += 1
            default:
                let begin = parser.position
                while parser.position < content.count, PDFParser.isRegular(content[parser.position]) { parser.position += 1 }
                let length = parser.position - begin
                if length == 1, byte == 0x71 {          // q
                    saved.append(matrix)
                } else if length == 1, byte == 0x51 {   // Q
                    matrix = saved.popLast() ?? matrix
                } else if length == 2, byte == 0x63, content[begin + 1] == 0x6D, numbers.count >= 6 { // cm
                    let values = numbers.suffix(6).map { $0 }
                    matrix = Matrix(a: values[0], b: values[1], c: values[2], d: values[3]).concatenated(to: matrix)
                } else if length == 2, byte == 0x44, content[begin + 1] == 0x6F, let name { // Do
                    try draw(name, objects, resources, matrix, depth)
                } else if length == 2, byte == 0x42, content[begin + 1] == 0x49 { // BI
                    skipInlinePicture(&parser)
                }
                numbers.removeAll(keepingCapacity: true)
                name = nil
            }
        }
    }

    private func draw(_ name: String, _ objects: PDFDictionary, _ resources: PDFDictionary?, _ matrix: Matrix, _ depth: Int) throws {
        guard case .reference(let number, _)? = objects[name] ?? objects.entries.first(where: { PDFText.unescapedName($0.key) == PDFText.unescapedName(name) })?.value,
              let object = try reader.object(number), let dictionary = object.value.dictionary else { return }
        if dictionary["Subtype"]?.name == "Image" {
            let known = printed[number] ?? (0, 0)
            printed[number] = (max(known.width, matrix.width), max(known.height, matrix.height))
        } else if dictionary["Subtype"]?.name == "Form", depth < 12, budget > 0 {
            budget -= 1
            let content: [UInt8]
            if let known = forms[number] { content = known } else {
                content = reader.decodedStream(of: object) ?? []
                forms[number] = content
            }
            var inner = matrix
            let values = try (reader.resolve(dictionary["Matrix"]).array ?? []).compactMap { try reader.resolve($0).double }
            if values.count == 6 { inner = Matrix(a: values[0], b: values[1], c: values[2], d: values[3]).concatenated(to: matrix) }
            let own = try reader.resolve(dictionary["Resources"]).dictionary
            try follow(content, own ?? resources, inner, depth: depth + 1)
        }
    }

    /// Small pictures written directly between the drawing instructions.
    private func skipInlinePicture(_ parser: inout PDFParser) {
        let content = parser.bytes
        while parser.position + 2 < content.count {
            if content[parser.position] == 0x49, content[parser.position + 1] == 0x44, PDFParser.isSpace(content[parser.position + 2]),
               PDFParser.isSpace(content[parser.position - 1]) || PDFParser.isDelimiter(content[parser.position - 1]) { break }
            parser.position += 1
        }
        parser.position += 3
        while parser.position + 1 < content.count {
            let index = parser.position
            if content[index] == 0x45, content[index + 1] == 0x49, PDFParser.isSpace(content[index - 1]),
               index + 2 >= content.count || PDFParser.isSpace(content[index + 2]),
               content[min(index + 2, content.count)..<min(index + 12, content.count)].allSatisfy({ $0 < 127 && ($0 >= 32 || PDFParser.isSpace($0)) }) {
                parser.position += 2
                return
            }
            parser.position += 1
        }
        parser.position = content.count
    }
}

// MARK: - Helpers

enum PDFText {
    /// The bytes of a PDF string, written as ( ) or < >.
    static func bytes(of raw: [UInt8]) -> [UInt8] {
        guard raw.count >= 2 else { return [] }
        if raw[0] == 0x3C {
            return PDFStreamFilters.decode(Array(raw[1...]), filter: "ASCIIHexDecode", parameters: nil) ?? []
        }
        var result: [UInt8] = []
        var index = 1
        let end = raw.count - 1
        while index < end {
            let byte = raw[index]
            index += 1
            if byte == 13 { // line endings count as one
                if index < end, raw[index] == 10 { index += 1 }
                result.append(10)
                continue
            }
            guard byte == 0x5C, index < end else { result.append(byte); continue }
            let escaped = raw[index]
            index += 1
            switch escaped {
            case 0x6E: result.append(10)
            case 0x72: result.append(13)
            case 0x74: result.append(9)
            case 0x62: result.append(8)
            case 0x66: result.append(12)
            case 10: break
            case 13: if index < end, raw[index] == 10 { index += 1 }
            case 48...55:
                var value = Int(escaped - 48)
                var digits = 1
                while digits < 3, index < end, raw[index] >= 48, raw[index] <= 55 {
                    value = value * 8 + Int(raw[index] - 48)
                    index += 1
                    digits += 1
                }
                result.append(UInt8(truncatingIfNeeded: value))
            default: result.append(escaped)
            }
        }
        return result
    }

    static func unescapedName(_ name: String) -> String {
        guard name.contains("#") else { return name }
        let bytes = latin1Bytes(name)
        var result: [UInt8] = []
        var index = 0
        while index < bytes.count {
            if bytes[index] == 0x23, index + 2 < bytes.count, let value = UInt8(latin1String(bytes[(index + 1)...(index + 2)]), radix: 16) {
                result.append(value)
                index += 3
            } else {
                result.append(bytes[index])
                index += 1
            }
        }
        return latin1String(result)
    }
}

enum PDFJPEG {
    private static func segments(_ data: [UInt8]) -> [(marker: UInt8, range: Range<Int>)]? {
        guard data.count > 4, data[0] == 0xFF, data[1] == 0xD8 else { return nil }
        var result: [(UInt8, Range<Int>)] = []
        var position = 2
        while position + 4 <= data.count {
            guard data[position] == 0xFF else { return nil }
            let marker = data[position + 1]
            if marker == 0xFF { position += 1; continue }
            let length = Int(data[position + 2]) << 8 | Int(data[position + 3])
            guard length >= 2, position + 2 + length <= data.count else { return nil }
            if marker == 0xDA {
                result.append((marker, position..<data.count))
                return result
            }
            result.append((marker, position..<(position + 2 + length)))
            position += 2 + length
        }
        return nil
    }

    static func removingMarkers(_ unwanted: Set<UInt8>, from data: [UInt8]) -> [UInt8]? {
        guard let segments = segments(data) else { return nil }
        var result: [UInt8] = [0xFF, 0xD8]
        result.reserveCapacity(data.count)
        for segment in segments where !unwanted.contains(segment.marker) { result += data[segment.range] }
        return result
    }

    static func info(_ data: [UInt8]) -> (width: Int, height: Int, components: Int)? {
        for segment in segments(data) ?? [] where (0xC0...0xCF).contains(segment.marker) && ![0xC4, 0xC8, 0xCC].contains(segment.marker) {
            let start = segment.range.lowerBound
            guard segment.range.count >= 10 else { return nil }
            return (Int(data[start + 7]) << 8 | Int(data[start + 8]), Int(data[start + 5]) << 8 | Int(data[start + 6]), Int(data[start + 9]))
        }
        return nil
    }
}

/// Reduces the number of pixels while keeping edges and small lettering crisp (Lanczos filter).
enum PDFResampler {
    private struct Weights {
        var starts: [Int] = []
        var values: [Int32] = []
        var count = 0
    }

    private static func weights(from source: Int, to target: Int) -> Weights {
        let ratio = Double(source) / Double(target)
        let radius = 3 * ratio
        var result = Weights()
        result.count = min(source, Int(radius.rounded(.up)) * 2 + 1)
        result.starts.reserveCapacity(target)
        result.values.reserveCapacity(target * result.count)
        for index in 0..<target {
            let center = (Double(index) + 0.5) * ratio - 0.5
            let start = max(0, min(source - result.count, Int((center - radius).rounded(.up))))
            var row = [Double](repeating: 0, count: result.count)
            for offset in 0..<result.count {
                let x = (Double(start + offset) - center) / ratio
                if abs(x) < 1e-9 { row[offset] = 1 } else if abs(x) < 3 {
                    let angle = Double.pi * x
                    row[offset] = 3 * sin(angle) * sin(angle / 3) / (angle * angle)
                }
            }
            let total = row.reduce(0, +)
            var fixed = row.map { Int32(($0 / total * 16384).rounded()) }
            // Flat areas must keep their exact value, so the weights always add up to one.
            let largest = fixed.indices.max { fixed[$0] < fixed[$1] }!
            fixed[largest] += 16384 - fixed.reduce(0, +)
            result.starts.append(start)
            result.values += fixed
        }
        return result
    }

    /// Fully transparent areas often hold black. Giving them the colour of the nearest visible part
    /// prevents dark outlines when the picture is made smaller. Visible pixels are not changed.
    static func fillHiddenAreas(of raster: inout PDFRaster, transparency: [UInt8]) {
        guard transparency.contains(0) else { return }
        fill(&raster.pixels, transparency, raster.width, raster.height, raster.components)
    }

    private static func fill(_ pixels: inout [UInt8], _ visible: [UInt8], _ width: Int, _ height: Int, _ parts: Int) {
        guard width > 1 || height > 1 else { return }
        let halfWidth = (width + 1) / 2, halfHeight = (height + 1) / 2
        var half = [UInt8](repeating: 0, count: halfWidth * halfHeight * parts)
        var halfVisible = [UInt8](repeating: 0, count: halfWidth * halfHeight)
        var anyHidden = false, anyVisible = false
        for y in 0..<halfHeight {
            for x in 0..<halfWidth {
                var weight = 0
                var sums = (0, 0, 0)
                for line in (y * 2)..<min(y * 2 + 2, height) {
                    for column in (x * 2)..<min(x * 2 + 2, width) {
                        let amount = Int(visible[line * width + column])
                        if amount == 0 { continue }
                        weight += amount
                        let index = (line * width + column) * parts
                        sums.0 += Int(pixels[index]) * amount
                        if parts == 3 {
                            sums.1 += Int(pixels[index + 1]) * amount
                            sums.2 += Int(pixels[index + 2]) * amount
                        }
                    }
                }
                let target = y * halfWidth + x
                if weight == 0 { anyHidden = true; continue }
                anyVisible = true
                halfVisible[target] = 255
                half[target * parts] = UInt8(sums.0 / weight)
                if parts == 3 {
                    half[target * 3 + 1] = UInt8(sums.1 / weight)
                    half[target * 3 + 2] = UInt8(sums.2 / weight)
                }
            }
        }
        guard anyVisible else { return }
        if anyHidden { fill(&half, halfVisible, halfWidth, halfHeight, parts) }
        for y in 0..<height {
            for x in 0..<width where visible[y * width + x] == 0 {
                let source = ((y / 2) * halfWidth + x / 2) * parts, target = (y * width + x) * parts
                for part in 0..<parts { pixels[target + part] = half[source + part] }
            }
        }
    }

    static func shrink(_ raster: PDFRaster, width: Int, height: Int) -> PDFRaster {
        let parts = raster.components
        let across = weights(from: raster.width, to: width)
        let down = weights(from: raster.height, to: height)
        var middle = [UInt8](repeating: 0, count: width * raster.height * parts)
        var result = [UInt8](repeating: 0, count: width * height * parts)

        raster.pixels.withUnsafeBufferPointer { input in
            middle.withUnsafeMutableBufferPointer { output in
                across.values.withUnsafeBufferPointer { values in
                    for line in 0..<raster.height {
                        let source = line * raster.width * parts
                        var target = line * width * parts
                        for column in 0..<width {
                            let first = source + across.starts[column] * parts
                            let weight = column * across.count
                            for part in 0..<parts {
                                var sum: Int32 = 8192
                                var index = first + part
                                for offset in 0..<across.count {
                                    sum &+= values[weight + offset] &* Int32(input[index])
                                    index += parts
                                }
                                output[target] = UInt8(clamping: sum >> 14)
                                target += 1
                            }
                        }
                    }
                }
            }
        }
        let row = width * parts
        middle.withUnsafeBufferPointer { input in
            result.withUnsafeMutableBufferPointer { output in
                down.values.withUnsafeBufferPointer { values in
                    var sums = [Int32](repeating: 0, count: row)
                    sums.withUnsafeMutableBufferPointer { sums in
                        for line in 0..<height {
                            for index in 0..<row { sums[index] = 8192 }
                            for offset in 0..<down.count {
                                let weight = values[line * down.count + offset]
                                if weight == 0 { continue }
                                let source = (down.starts[line] + offset) * row
                                for index in 0..<row { sums[index] &+= weight &* Int32(input[source + index]) }
                            }
                            for index in 0..<row { output[line * row + index] = UInt8(clamping: sums[index] >> 14) }
                        }
                    }
                }
            }
        }
        return PDFRaster(width: width, height: height, components: parts, pixels: result)
    }
}
