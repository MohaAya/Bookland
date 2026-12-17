// BookLand — Copyright (c) 2026 Mohammad Ayati
// Licensed under the MIT License. See ../../LICENSE.

// Reads the internal objects of a PDF and writes them back.
//
// PDFKit can open and save PDFs but cannot replace a single picture inside one. This file does only
// that: every object which is not deliberately replaced is copied byte for byte, so text, fonts,
// links, outlines, form fields, highlights and vector drawings stay exactly as they were.

import Foundation

enum PDFStructureError: Error {
    /// The file does not follow the PDF structure closely enough to be rewritten safely.
    case damaged(String)
    /// The file is encrypted, so its contents cannot be rewritten.
    case protected
}

// MARK: - Values

indirect enum PDFValue {
    case null
    case bool(Bool)
    case number(Double, raw: String)
    case string([UInt8])            // raw bytes, including the surrounding ( ) or < >
    case name(String)               // without the leading slash, escapes left as written
    case array([PDFValue])
    case dictionary(PDFDictionary)
    case reference(Int, Int)

    var int: Int? {
        if case .number(let value, _) = self, value.isFinite, abs(value) < 1e15 { return Int(value) }
        return nil
    }
    var double: Double? { if case .number(let value, _) = self { return value }; return nil }
    var name: String? { if case .name(let value) = self { return value }; return nil }
    var array: [PDFValue]? { if case .array(let value) = self { return value }; return nil }
    var dictionary: PDFDictionary? { if case .dictionary(let value) = self { return value }; return nil }
    var isNull: Bool { if case .null = self { return true }; return false }

    static func integer(_ value: Int) -> PDFValue { .number(Double(value), raw: String(value)) }
}

struct PDFDictionary {
    private(set) var entries: [(key: String, value: PDFValue)] = []

    subscript(key: String) -> PDFValue? {
        get { entries.first { $0.key == key }?.value }
        set {
            if let index = entries.firstIndex(where: { $0.key == key }) {
                if let newValue { entries[index].value = newValue } else { entries.remove(at: index) }
            } else if let newValue {
                entries.append((key, newValue))
            }
        }
    }

    mutating func appendParsed(_ key: String, _ value: PDFValue) { entries.append((key, value)) }
}

struct PDFIndirectObject {
    let number: Int
    let generation: Int
    let value: PDFValue
    /// Where the value (without any stream) was written, in the file or in its object stream.
    let source: [UInt8]
    let valueRange: Range<Int>
    /// Bytes of the stream in the file, still encoded.
    let streamRange: Range<Int>?

    /// True when the object was already stored inside a compressed group.
    var wasPacked = false

    /// The value exactly as the file wrote it.
    var writtenValue: ArraySlice<UInt8> {
        if case .number(_, let raw) = value { return latin1Bytes(raw)[...] }
        return source[valueRange]
    }
}

// MARK: - Parser

struct PDFParser {
    let bytes: [UInt8]
    var position: Int

    init(_ bytes: [UInt8], at position: Int = 0) {
        self.bytes = bytes
        self.position = position
    }

    static func isSpace(_ byte: UInt8) -> Bool {
        byte == 32 || byte == 10 || byte == 13 || byte == 9 || byte == 12 || byte == 0
    }

    static func isDelimiter(_ byte: UInt8) -> Bool {
        switch byte {
        case 0x28, 0x29, 0x3C, 0x3E, 0x5B, 0x5D, 0x7B, 0x7D, 0x2F, 0x25: return true
        default: return false
        }
    }

    static func isRegular(_ byte: UInt8) -> Bool { !isSpace(byte) && !isDelimiter(byte) }

    var atEnd: Bool { position >= bytes.count }

    mutating func skipSpace() {
        while position < bytes.count {
            let byte = bytes[position]
            if Self.isSpace(byte) {
                position += 1
            } else if byte == 0x25 { // %
                while position < bytes.count, bytes[position] != 10, bytes[position] != 13 { position += 1 }
            } else {
                return
            }
        }
    }

    func matches(_ keyword: StaticString, at index: Int) -> Bool {
        let count = keyword.utf8CodeUnitCount
        guard index >= 0, index + count <= bytes.count else { return false }
        let start = keyword.utf8Start
        for offset in 0..<count where bytes[index + offset] != start[offset] { return false }
        return true
    }

    /// Consumes a keyword such as `obj` when it is next.
    mutating func take(_ keyword: StaticString) -> Bool {
        skipSpace()
        guard matches(keyword, at: position) else { return false }
        let end = position + keyword.utf8CodeUnitCount
        if end < bytes.count, Self.isRegular(bytes[end]) { return false }
        position = end
        return true
    }

    mutating func takeInteger() -> Int? {
        skipSpace()
        let start = position
        var value = 0
        while position < bytes.count, bytes[position] >= 48, bytes[position] <= 57, position - start < 18 {
            value = value * 10 + Int(bytes[position] - 48)
            position += 1
        }
        guard position > start else { return nil }
        return value
    }

    mutating func parseValue(depth: Int = 0) throws -> PDFValue {
        guard depth < 200 else { throw PDFStructureError.damaged("nested too deeply") }
        skipSpace()
        guard position < bytes.count else { throw PDFStructureError.damaged("unexpected end") }
        let byte = bytes[position]
        switch byte {
        case 0x2F:
            return .name(takeName())
        case 0x28:
            return .string(try takeLiteralString())
        case 0x5B:
            position += 1
            var items: [PDFValue] = []
            while true {
                skipSpace()
                guard position < bytes.count else { throw PDFStructureError.damaged("open array") }
                if bytes[position] == 0x5D { position += 1; return .array(items) }
                items.append(try parseValue(depth: depth + 1))
            }
        case 0x3C:
            if position + 1 < bytes.count, bytes[position + 1] == 0x3C {
                position += 2
                var dictionary = PDFDictionary()
                while true {
                    skipSpace()
                    guard position + 1 < bytes.count else { throw PDFStructureError.damaged("open dictionary") }
                    if bytes[position] == 0x3E, bytes[position + 1] == 0x3E { position += 2; return .dictionary(dictionary) }
                    guard bytes[position] == 0x2F else { throw PDFStructureError.damaged("dictionary key") }
                    let key = takeName()
                    dictionary.appendParsed(key, try parseValue(depth: depth + 1))
                }
            }
            let start = position
            while position < bytes.count, bytes[position] != 0x3E { position += 1 }
            guard position < bytes.count else { throw PDFStructureError.damaged("open string") }
            position += 1
            return .string(Array(bytes[start..<position]))
        case 0x2B, 0x2D, 0x2E, 0x30...0x39:
            return takeNumberOrReference()
        default:
            if take("true") { return .bool(true) }
            if take("false") { return .bool(false) }
            if take("null") { return .null }
            throw PDFStructureError.damaged("unknown value")
        }
    }

    mutating func takeName() -> String {
        position += 1
        let start = position
        while position < bytes.count, Self.isRegular(bytes[position]) { position += 1 }
        return latin1String(bytes[start..<position])
    }

    private mutating func takeLiteralString() throws -> [UInt8] {
        let start = position
        var depth = 0
        while position < bytes.count {
            let byte = bytes[position]
            if byte == 0x5C {
                position += 2
                continue
            }
            position += 1
            if byte == 0x28 { depth += 1 }
            if byte == 0x29 {
                depth -= 1
                if depth == 0 { return Array(bytes[start..<position]) }
            }
        }
        throw PDFStructureError.damaged("open string")
    }

    mutating func takeNumber() -> (value: Double, isInteger: Bool, end: Int) {
        var negative = false
        var value = 0.0
        var isInteger = true
        while position < bytes.count, bytes[position] == 0x2B || bytes[position] == 0x2D {
            negative = negative || bytes[position] == 0x2D
            isInteger = false
            position += 1
        }
        while position < bytes.count, bytes[position] >= 48, bytes[position] <= 57 {
            value = value * 10 + Double(bytes[position] - 48)
            position += 1
        }
        if position < bytes.count, bytes[position] == 0x2E {
            isInteger = false
            position += 1
            var scale = 1.0
            while position < bytes.count, bytes[position] >= 48, bytes[position] <= 57 {
                scale /= 10
                value += Double(bytes[position] - 48) * scale
                position += 1
            }
        }
        let end = position
        // Skip anything malformed that is glued to the number, such as "0.0-12" or "7559endobj".
        while position < bytes.count, Self.isRegular(bytes[position]) {
            isInteger = false
            position += 1
        }
        return (negative ? -value : value, isInteger, end)
    }

    private mutating func takeNumberOrReference() -> PDFValue {
        let start = position
        let (value, isInteger, end) = takeNumber()
        if isInteger, value < 1e12 {
            // Look ahead for "12 0 R".
            var probe = self
            probe.skipSpace()
            if let generation = probe.takeInteger(), probe.position < bytes.count, Self.isSpace(bytes[probe.position]) {
                probe.skipSpace()
                if probe.take("R") {
                    position = probe.position
                    return .reference(Int(value), generation)
                }
            }
        }
        return .number(value, raw: latin1String(bytes[start..<end]))
    }
}

/// Maps every byte to one character, so names survive unchanged.
func latin1String<Bytes: Sequence>(_ bytes: Bytes) -> String where Bytes.Element == UInt8 {
    var scalars = String.UnicodeScalarView()
    for byte in bytes { scalars.append(Unicode.Scalar(byte)) }
    return String(scalars)
}

func latin1Bytes(_ text: String) -> [UInt8] {
    text.unicodeScalars.map { UInt8(truncatingIfNeeded: $0.value) }
}

// MARK: - Reader

final class PDFFileReader {
    private enum Entry {
        case free
        case offset(Int, generation: Int)
        case packed(stream: Int, index: Int)
    }

    let bytes: [UInt8]
    private(set) var trailer = PDFDictionary()
    /// Version in the header, such as 14 for PDF 1.4.
    private(set) var version = 14

    private var entries: [Int: Entry] = [:]
    private var cache: [Int: PDFIndirectObject] = [:]
    private var packs: [Int: (data: [UInt8], ranges: [Int: Range<Int>])] = [:]
    private var loading: Set<Int> = []

    init(_ fileBytes: [UInt8]) throws {
        // Some files carry a few stray bytes before the header; offsets are counted from the header.
        var start = 0
        let head = PDFParser(fileBytes)
        while start < min(1024, fileBytes.count), !head.matches("%PDF-", at: start) { start += 1 }
        guard head.matches("%PDF-", at: start) else { throw PDFStructureError.damaged("no header") }
        bytes = start == 0 ? fileBytes : Array(fileBytes[start...])
        if bytes.count > 8, bytes[5] >= 48, bytes[5] <= 57, bytes[7] >= 48, bytes[7] <= 57 {
            version = Int(bytes[5] - 48) * 10 + Int(bytes[7] - 48)
        }

        var tail = bytes.count - 9
        let parser = PDFParser(bytes)
        while tail >= 0, !parser.matches("startxref", at: tail) { tail -= 1 }
        guard tail >= 0 else { throw PDFStructureError.damaged("no cross-reference") }
        var tailParser = PDFParser(bytes, at: tail + 9)
        guard let first = tailParser.takeInteger() else { throw PDFStructureError.damaged("no cross-reference") }
        try readSections(from: first)
        if let encryption = trailer["Encrypt"], !encryption.isNull { throw PDFStructureError.protected }
        guard case .reference? = trailer["Root"] else { throw PDFStructureError.damaged("no catalog") }
    }

    private func readSections(from first: Int) throws {
        var next: Int? = first
        var visited: Set<Int> = []
        var isNewest = true
        while let offset = next {
            guard offset >= 0, offset < bytes.count, visited.insert(offset).inserted else {
                if isNewest { throw PDFStructureError.damaged("cross-reference position") }
                return
            }
            var section: [Int: Entry] = [:]
            let dictionary: PDFDictionary
            var parser = PDFParser(bytes, at: offset)
            if parser.take("xref") {
                while !parser.take("trailer") {
                    guard let start = parser.takeInteger(), let count = parser.takeInteger(), count < 20_000_000 else {
                        throw PDFStructureError.damaged("cross-reference table")
                    }
                    for number in start..<(start + count) {
                        guard let position = parser.takeInteger(), let generation = parser.takeInteger() else {
                            throw PDFStructureError.damaged("cross-reference table")
                        }
                        if parser.take("n") {
                            section[number] = .offset(position, generation: generation)
                        } else if parser.take("f") {
                            section[number] = .free
                        } else {
                            throw PDFStructureError.damaged("cross-reference table")
                        }
                    }
                }
                guard let value = try parser.parseValue().dictionary else { throw PDFStructureError.damaged("trailer") }
                dictionary = value
                if let hybrid = value["XRefStm"]?.int {
                    for (number, entry) in try readCrossReferenceStream(at: hybrid).entries {
                        if let known = section[number] {
                            if case .free = known { section[number] = entry }
                        } else {
                            section[number] = entry
                        }
                    }
                }
            } else {
                let stream = try readCrossReferenceStream(at: offset)
                section = stream.entries
                dictionary = stream.dictionary
            }
            for (number, entry) in section where entries[number] == nil { entries[number] = entry }
            for key in ["Root", "Info", "ID", "Encrypt"] where trailer[key] == nil {
                if let value = dictionary[key] { trailer[key] = value }
            }
            next = dictionary["Prev"]?.int
            isNewest = false
        }
    }

    private func readCrossReferenceStream(at offset: Int) throws -> (entries: [Int: Entry], dictionary: PDFDictionary) {
        guard offset >= 0, offset < bytes.count else { throw PDFStructureError.damaged("cross-reference stream") }
        let object = try parseObject(at: offset, expecting: nil)
        guard let dictionary = object.value.dictionary, dictionary["Type"]?.name == "XRef",
              let widths = dictionary["W"]?.array?.compactMap({ $0.int }), widths.count >= 3,
              widths.allSatisfy({ $0 >= 0 && $0 <= 8 }),
              let data = decodedStream(of: object) else {
            throw PDFStructureError.damaged("cross-reference stream")
        }
        let size = dictionary["Size"]?.int ?? 0
        let index = dictionary["Index"]?.array?.compactMap { $0.int } ?? [0, size]
        let rowLength = widths.reduce(0, +)
        guard rowLength > 0 else { throw PDFStructureError.damaged("cross-reference stream") }
        var result: [Int: Entry] = [:]
        var position = 0
        func field(_ width: Int, default fallback: Int) -> Int {
            guard width > 0 else { return fallback }
            var value: UInt64 = 0
            for _ in 0..<width { value = value << 8 | UInt64(data[position]); position += 1 }
            return Int(truncatingIfNeeded: value)
        }
        var pair = 0
        while pair + 1 < index.count {
            var number = index[pair]
            var remaining = index[pair + 1]
            while remaining > 0, position + rowLength <= data.count {
                let rowEnd = position + rowLength
                let kind = field(widths[0], default: 1)
                let second = field(widths[1], default: 0)
                let third = field(widths[2], default: 0)
                position = rowEnd
                switch kind {
                case 0: result[number] = .free
                case 1: result[number] = .offset(second, generation: third)
                case 2: result[number] = .packed(stream: second, index: third)
                default: break
                }
                number += 1
                remaining -= 1
            }
            pair += 2
        }
        return (result, dictionary)
    }

    /// Returns nil for objects that do not exist, which a PDF treats as null.
    func object(_ number: Int) throws -> PDFIndirectObject? {
        if let cached = cache[number] { return cached }
        guard let entry = entries[number] else { return nil }
        guard loading.insert(number).inserted else { throw PDFStructureError.damaged("circular object") }
        defer { loading.remove(number) }
        let object: PDFIndirectObject
        switch entry {
        case .free:
            return nil
        case .offset(let offset, _):
            guard offset > 0, offset < bytes.count else { throw PDFStructureError.damaged("object \(number)") }
            object = try parseObject(at: offset, expecting: number)
        case .packed(let stream, _):
            let pack = try objectPack(stream)
            guard let range = pack.ranges[number] else { throw PDFStructureError.damaged("object \(number)") }
            var parser = PDFParser(pack.data, at: range.lowerBound)
            parser.skipSpace()
            let start = parser.position
            let value = try parser.parseValue()
            object = PDFIndirectObject(number: number, generation: 0, value: value, source: pack.data,
                                       valueRange: start..<parser.position, streamRange: nil, wasPacked: true)
        }
        cache[number] = object
        return object
    }

    private func objectPack(_ number: Int) throws -> (data: [UInt8], ranges: [Int: Range<Int>]) {
        if let known = packs[number] { return known }
        guard case .offset? = entries[number], let container = try object(number),
              let dictionary = container.value.dictionary,
              let count = try resolve(dictionary["N"]).int, let first = try resolve(dictionary["First"]).int,
              let data = decodedStream(of: container), first >= 0, first <= data.count else {
            throw PDFStructureError.damaged("object stream \(number)")
        }
        var parser = PDFParser(data)
        var starts: [(number: Int, offset: Int)] = []
        for _ in 0..<max(0, min(count, data.count)) {
            guard let objectNumber = parser.takeInteger(), let offset = parser.takeInteger(), first + offset <= data.count else {
                throw PDFStructureError.damaged("object stream \(number)")
            }
            starts.append((objectNumber, first + offset))
        }
        var ranges: [Int: Range<Int>] = [:]
        for item in starts { ranges[item.number] = item.offset..<data.count }
        packs[number] = (data, ranges)
        return (data, ranges)
    }

    func resolve(_ value: PDFValue?) throws -> PDFValue {
        var current = value ?? .null
        for _ in 0..<32 {
            guard case .reference(let number, _) = current else { return current }
            current = try object(number)?.value ?? .null
        }
        return .null
    }

    private func parseObject(at offset: Int, expecting expected: Int?) throws -> PDFIndirectObject {
        var parser = PDFParser(bytes, at: offset)
        guard let number = parser.takeInteger(), let generation = parser.takeInteger(), parser.take("obj"),
              expected == nil || expected == number else {
            throw PDFStructureError.damaged("object at \(offset)")
        }
        parser.skipSpace()
        let start = parser.position
        let value = try parser.parseValue()
        let valueRange = start..<parser.position
        var streamRange: Range<Int>?
        if let dictionary = value.dictionary {
            parser.skipSpace()
            if parser.matches("stream", at: parser.position) {
                var begin = parser.position + 6
                if begin < bytes.count, bytes[begin] == 13 { begin += 1 }
                if begin < bytes.count, bytes[begin] == 10 { begin += 1 }
                streamRange = try streamExtent(from: begin, length: try resolve(dictionary["Length"]).int)
            }
        }
        return PDFIndirectObject(number: number, generation: generation, value: value, source: bytes,
                                 valueRange: valueRange, streamRange: streamRange)
    }

    private func streamExtent(from begin: Int, length: Int?) throws -> Range<Int> {
        let parser = PDFParser(bytes)
        if let length, length >= 0, begin + length <= bytes.count {
            var end = begin + length
            while end < bytes.count, end < begin + length + 4, PDFParser.isSpace(bytes[end]) { end += 1 }
            if parser.matches("endstream", at: end) { return begin..<(begin + length) }
        }
        // The declared length is wrong, so look for the end marker instead.
        var end = begin
        while end < bytes.count {
            if bytes[end] == 0x65, parser.matches("endstream", at: end) {
                if end > begin, bytes[end - 1] == 10 { end -= 1 }
                if end > begin, bytes[end - 1] == 13 { end -= 1 }
                return begin..<end
            }
            end += 1
        }
        throw PDFStructureError.damaged("stream without end")
    }

    // MARK: Streams

    /// The filters of a stream with their parameters, in the order they must be undone.
    func filters(of dictionary: PDFDictionary) throws -> [(name: String, parameters: PDFDictionary?)] {
        let filter = try resolve(dictionary["Filter"] ?? dictionary["F"])
        let parameters = try resolve(dictionary["DecodeParms"] ?? dictionary["DP"])
        if let name = filter.name {
            let first = try parameters.array?.first.map { try resolve($0).dictionary } ?? parameters.dictionary
            return [(name, first)]
        }
        let names = filter.array ?? []
        return try names.enumerated().map { index, value in
            guard let name = try resolve(value).name else { throw PDFStructureError.damaged("filter") }
            let item = parameters.array.flatMap { index < $0.count ? $0[index] : nil }
            return (name, try resolve(item).dictionary ?? (names.count == 1 ? parameters.dictionary : nil))
        }
    }

    /// Undoes every lossless filter. Returns nil when a filter is not supported or the data is broken.
    func decodedStream(of object: PDFIndirectObject) -> [UInt8]? {
        guard let dictionary = object.value.dictionary, let range = object.streamRange,
              let filters = try? filters(of: dictionary) else { return nil }
        var data = Array(bytes[range])
        for filter in filters {
            guard let next = PDFStreamFilters.decode(data, filter: filter.name, parameters: filter.parameters) else { return nil }
            data = next
        }
        return data
    }
}

// MARK: - Lossless stream filters

enum PDFStreamFilters {
    static func decode(_ data: [UInt8], filter: String, parameters: PDFDictionary?) -> [UInt8]? {
        switch filter {
        case "FlateDecode", "Fl":
            guard let plain = PDFDeflate.inflate(data) else { return nil }
            return undoPredictor(plain, parameters)
        case "ASCIIHexDecode", "AHx": return decodeHex(data)
        case "ASCII85Decode", "A85": return decodeASCII85(data)
        default: return nil
        }
    }

    private static func decodeHex(_ data: [UInt8]) -> [UInt8]? {
        var result: [UInt8] = []
        var high: UInt8?
        for byte in data {
            let digit: UInt8
            switch byte {
            case 48...57: digit = byte - 48
            case 65...70: digit = byte - 55
            case 97...102: digit = byte - 87
            case 0x3E:
                if let high { result.append(high << 4) }
                return result
            default:
                if PDFParser.isSpace(byte) { continue }
                return nil
            }
            if let first = high { result.append(first << 4 | digit); high = nil } else { high = digit }
        }
        if let high { result.append(high << 4) }
        return result
    }

    private static func decodeASCII85(_ data: [UInt8]) -> [UInt8]? {
        var result: [UInt8] = []
        result.reserveCapacity(data.count * 4 / 5)
        var group: [UInt32] = []
        func flush(_ digits: [UInt32], keeping count: Int) {
            var value: UInt32 = 0
            for digit in digits { value = value &* 85 &+ digit }
            for index in 0..<count { result.append(UInt8(truncatingIfNeeded: value >> UInt32(24 - index * 8))) }
        }
        for byte in data {
            if PDFParser.isSpace(byte) { continue }
            if byte == 0x7E { break }
            if byte == 0x7A, group.isEmpty { result.append(contentsOf: [0, 0, 0, 0]); continue }
            guard byte >= 33, byte <= 117 else { return nil }
            group.append(UInt32(byte - 33))
            if group.count == 5 { flush(group, keeping: 4); group.removeAll(keepingCapacity: true) }
        }
        if group.count > 1 {
            let count = group.count - 1
            while group.count < 5 { group.append(84) }
            flush(group, keeping: count)
        }
        return result
    }

    private static func undoPredictor(_ data: [UInt8], _ parameters: PDFDictionary?) -> [UInt8]? {
        let predictor = parameters?["Predictor"]?.int ?? 1
        if predictor <= 1 { return data }
        let colors = parameters?["Colors"]?.int ?? 1
        let bits = parameters?["BitsPerComponent"]?.int ?? 8
        let columns = parameters?["Columns"]?.int ?? 1
        guard colors > 0, colors <= 32, [1, 2, 4, 8, 16].contains(bits), columns > 0, columns < 1 << 24 else { return nil }
        let pixel = max(1, colors * bits / 8)
        let row = (colors * bits * columns + 7) / 8
        if predictor == 2 {
            guard bits == 8 else { return nil }
            var result = data
            var start = 0
            while start < result.count {
                let end = min(start + row, result.count)
                var index = start + pixel
                while index < end { result[index] = result[index] &+ result[index - pixel]; index += 1 }
                start += row
            }
            return result
        }
        guard predictor >= 10 else { return nil }
        let rows = (data.count + row) / (row + 1)
        var result = [UInt8](repeating: 0, count: rows * row)
        var valid = true
        data.withUnsafeBufferPointer { input in
            result.withUnsafeMutableBufferPointer { output in
                for line in 0..<rows {
                    let source = line * (row + 1)
                    let target = line * row
                    let count = min(row, input.count - source - 1)
                    guard count > 0 else { continue }
                    let kind = input[source]
                    for index in 0..<count {
                        let left = index >= pixel ? output[target + index - pixel] : 0
                        let up = line > 0 ? output[target + index - row] : 0
                        let prediction: UInt8
                        switch kind {
                        case 0: prediction = 0
                        case 1: prediction = left
                        case 2: prediction = up
                        case 3: prediction = UInt8((Int(left) + Int(up)) / 2)
                        case 4:
                            let corner = line > 0 && index >= pixel ? output[target + index - row - pixel] : 0
                            let estimate = Int(left) + Int(up) - Int(corner)
                            let a = abs(estimate - Int(left)), b = abs(estimate - Int(up)), c = abs(estimate - Int(corner))
                            prediction = a <= b && a <= c ? left : (b <= c ? up : corner)
                        default:
                            valid = false
                            return
                        }
                        output[target + index] = input[source + 1 + index] &+ prediction
                    }
                }
            }
        }
        return valid ? result : nil
    }

    /// Prepares rows so that they compress better (the PNG "Up" method, predictor 12).
    static func applyUpPredictor(_ data: [UInt8], rowLength: Int) -> [UInt8] {
        var result: [UInt8] = []
        result.reserveCapacity(data.count + data.count / max(1, rowLength) + 1)
        var start = 0
        while start < data.count {
            let end = min(start + rowLength, data.count)
            result.append(2)
            for index in start..<end { result.append(index >= rowLength ? data[index] &- data[index - rowLength] : data[index]) }
            start = end
        }
        return result
    }
}

// MARK: - Writer

struct PDFReplacementStream {
    var dictionary: PDFDictionary
    var data: [UInt8]
}

enum PDFFileWriter {
    /// Finds every object that the document really uses. Leftovers from earlier edits are not included,
    /// nor are page thumbnails and private data kept by other programs.
    static func usedObjects(in reader: PDFFileReader) throws -> [Int] {
        var seen: Set<Int> = []
        var order: [Int] = []
        var pending: [PDFValue] = [reader.trailer["Root"], reader.trailer["Info"], reader.trailer["ID"]].compactMap { $0 }
        while let value = pending.popLast() {
            switch value {
            case .reference(let number, _):
                guard seen.insert(number).inserted, let object = try reader.object(number) else { continue }
                order.append(number)
                pending.append(object.value)
            case .array(let items):
                for item in items { pending.append(item) }
            case .dictionary(let dictionary):
                let isImage = dictionary["Subtype"]?.name == "Image"
                for (key, item) in dictionary.entries {
                    if key == "PieceInfo" || key == "Thumb" || (isImage && key == "Metadata") { continue }
                    pending.append(item)
                }
            default:
                break
            }
        }
        return order.sorted()
    }

    static func write(_ reader: PDFFileReader, used: [Int], replacing replacements: [Int: PDFReplacementStream]) throws -> [UInt8] {
        var output: [UInt8] = []
        output.reserveCapacity(reader.bytes.count)
        let version = max(reader.version, 15)
        output += latin1Bytes("%PDF-\(version / 10).\(version % 10)\n%")
        output += [0xE2, 0xE3, 0xCF, 0xD3, 10]

        // type, second field, third field
        var table: [Int: (UInt8, Int, Int)] = [0: (0, 0, 65535)]
        var loose: [PDFIndirectObject] = []
        let catalog: Int? = { if case .reference(let number, _)? = reader.trailer["Root"] { return number }; return nil }()

        for number in used {
            guard let object = try reader.object(number) else { continue }
            if let range = object.streamRange {
                let replacement = replacements[number]
                table[number] = (1, output.count, object.generation)
                output += latin1Bytes("\(number) \(object.generation) obj\n")
                var dictionary = replacement?.dictionary ?? object.value.dictionary ?? PDFDictionary()
                dictionary["Length"] = .integer(replacement?.data.count ?? range.count)
                serialize(.dictionary(dictionary), into: &output)
                output += latin1Bytes("\nstream\n")
                if let replacement { output += replacement.data } else { output += reader.bytes[range] }
                output += latin1Bytes("\nendstream\nendobj\n")
            } else if object.generation == 0, number != catalog, object.wasPacked || object.valueRange.count < 65_536 {
                loose.append(object)
            } else {
                table[number] = (1, output.count, object.generation)
                output += latin1Bytes("\(number) \(object.generation) obj\n")
                output += object.writtenValue
                output += latin1Bytes("\nendobj\n")
            }
        }

        // Small objects are packed together and compressed, which is lossless.
        var nextNumber = (used.last ?? 0) + 1
        var start = 0
        while start < loose.count {
            let group = loose[start..<min(start + 200, loose.count)]
            start += 200
            var header: [UInt8] = []
            var body: [UInt8] = []
            for (index, object) in group.enumerated() {
                header += latin1Bytes("\(object.number) \(body.count) ")
                body += object.writtenValue
                body.append(10)
                table[object.number] = (2, nextNumber, index)
            }
            let packed = PDFDeflate.deflate(header + body)
            table[nextNumber] = (1, output.count, 0)
            output += latin1Bytes("\(nextNumber) 0 obj\n<</Type/ObjStm/N \(group.count)/First \(header.count)/Filter/FlateDecode/Length \(packed.count)>>\nstream\n")
            output += packed
            output += latin1Bytes("\nendstream\nendobj\n")
            nextNumber += 1
        }

        let tableOffset = output.count
        table[nextNumber] = (1, tableOffset, 0)
        let numbers = table.keys.sorted()
        var width = 1
        while tableOffset >> (width * 8) > 0 || nextNumber >> (width * 8) > 0 { width += 1 }
        var rows: [UInt8] = []
        var ranges: [(first: Int, count: Int)] = []
        for number in numbers {
            if let last = ranges.last, last.first + last.count == number {
                ranges[ranges.count - 1].count += 1
            } else {
                ranges.append((number, 1))
            }
            let (kind, second, third) = table[number]!
            rows.append(kind)
            for shift in stride(from: (width - 1) * 8, through: 0, by: -8) { rows.append(UInt8(truncatingIfNeeded: second >> shift)) }
            rows.append(UInt8(truncatingIfNeeded: third >> 8))
            rows.append(UInt8(truncatingIfNeeded: third))
        }
        let packed = PDFDeflate.deflate(PDFStreamFilters.applyUpPredictor(rows, rowLength: width + 3))
        output += latin1Bytes("\(nextNumber) 0 obj\n<</Type/XRef/Size \(nextNumber + 1)/W[1 \(width) 2]/Index[")
        output += latin1Bytes(ranges.map { "\($0.first) \($0.count)" }.joined(separator: " "))
        output += latin1Bytes("]/Filter/FlateDecode/DecodeParms<</Predictor 12/Columns \(width + 3)>>")
        for key in ["Root", "Info", "ID"] {
            guard let value = reader.trailer[key] else { continue }
            output += latin1Bytes("/\(key) ")
            serialize(value, into: &output)
        }
        output += latin1Bytes("/Length \(packed.count)>>\nstream\n")
        output += packed
        output += latin1Bytes("\nendstream\nendobj\nstartxref\n\(tableOffset)\n%%EOF\n")
        return output
    }

    static func serialize(_ value: PDFValue, into output: inout [UInt8]) {
        switch value {
        case .null: output += latin1Bytes("null")
        case .bool(let flag): output += latin1Bytes(flag ? "true" : "false")
        case .number(_, let raw): output += latin1Bytes(raw)
        case .string(let raw): output += raw
        case .name(let name): output += latin1Bytes("/" + name)
        case .reference(let number, let generation): output += latin1Bytes("\(number) \(generation) R")
        case .array(let items):
            output.append(0x5B)
            for (index, item) in items.enumerated() {
                if index > 0 { output.append(32) }
                serialize(item, into: &output)
            }
            output.append(0x5D)
        case .dictionary(let dictionary):
            output += latin1Bytes("<<")
            for (key, item) in dictionary.entries {
                output += latin1Bytes("/" + key + " ")
                serialize(item, into: &output)
            }
            output += latin1Bytes(">>")
        }
    }
}
