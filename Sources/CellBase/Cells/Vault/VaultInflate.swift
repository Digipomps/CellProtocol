// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation

/// Raw DEFLATE decoder (RFC 1951) in plain Swift, so a vault can import the zip files
/// Finder, Windows and Obsidian make on every platform CellBase runs on, Linux included,
/// without zlib. Small and slow-but-fine for note archives (tens of megabytes at most).
enum VaultInflate {
    enum Failure: Error { case truncated, invalidBlockType, invalidCode, invalidDistance, invalidStoredLength }

    private struct BitReader {
        let bytes: [UInt8]
        var position = 0
        var bitBuffer: UInt32 = 0
        var bitCount = 0

        mutating func bit() throws -> Int {
            if bitCount == 0 {
                guard position < bytes.count else { throw Failure.truncated }
                bitBuffer = UInt32(bytes[position]); position += 1; bitCount = 8
            }
            let value = Int(bitBuffer & 1)
            bitBuffer >>= 1; bitCount -= 1
            return value
        }

        mutating func bits(_ count: Int) throws -> Int {
            var value = 0
            for index in 0..<count { value |= try bit() << index }
            return value
        }

        mutating func alignToByte() { bitBuffer = 0; bitCount = 0 }
    }

    /// Canonical Huffman table: counts per length and symbols in code order.
    private struct Huffman {
        var counts = [Int](repeating: 0, count: 16)
        var symbols: [Int] = []

        init(lengths: [Int]) throws {
            for length in lengths { counts[length] += 1 }
            counts[0] = 0
            var offsets = [Int](repeating: 0, count: 16)
            for length in 1..<16 { offsets[length] = offsets[length - 1] + counts[length - 1] }
            symbols = [Int](repeating: 0, count: lengths.count)
            for (symbol, length) in lengths.enumerated() where length != 0 {
                symbols[offsets[length]] = symbol
                offsets[length] += 1
            }
        }

        func decode(_ reader: inout BitReader) throws -> Int {
            var code = 0, first = 0, index = 0
            for length in 1..<16 {
                code |= try reader.bit()
                let count = counts[length]
                if code - count < first { return symbols[index + (code - first)] }
                index += count
                first = (first + count) << 1
                code <<= 1
            }
            throw Failure.invalidCode
        }
    }

    private static let lengthBase = [3, 4, 5, 6, 7, 8, 9, 10, 11, 13, 15, 17, 19, 23, 27, 31, 35, 43, 51, 59, 67, 83, 99, 115, 131, 163, 195, 227, 258]
    private static let lengthExtra = [0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2, 3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 0]
    private static let distanceBase = [1, 2, 3, 4, 5, 7, 9, 13, 17, 25, 33, 49, 65, 97, 129, 193, 257, 385, 513, 769, 1025, 1537, 2049, 3073, 4097, 6145, 8193, 12289, 16385, 24577]
    private static let distanceExtra = [0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 6, 7, 7, 8, 8, 9, 9, 10, 10, 11, 11, 12, 12, 13, 13]
    private static let codeLengthOrder = [16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15]

    static func inflate(_ data: Data) throws -> Data {
        var reader = BitReader(bytes: [UInt8](data))
        var output: [UInt8] = []
        output.reserveCapacity(data.count * 3)
        var last = 0
        repeat {
            last = try reader.bit()
            switch try reader.bits(2) {
            case 0:
                reader.alignToByte()
                guard reader.position + 4 <= reader.bytes.count else { throw Failure.truncated }
                let length = Int(reader.bytes[reader.position]) | Int(reader.bytes[reader.position + 1]) << 8
                let complement = Int(reader.bytes[reader.position + 2]) | Int(reader.bytes[reader.position + 3]) << 8
                guard length == (~complement & 0xFFFF) else { throw Failure.invalidStoredLength }
                reader.position += 4
                guard reader.position + length <= reader.bytes.count else { throw Failure.truncated }
                output.append(contentsOf: reader.bytes[reader.position..<(reader.position + length)])
                reader.position += length
            case 1:
                let literal = try Huffman(lengths: (0..<288).map { $0 < 144 ? 8 : $0 < 256 ? 9 : $0 < 280 ? 7 : 8 })
                let distance = try Huffman(lengths: [Int](repeating: 5, count: 30))
                try inflateBlock(&reader, &output, literal, distance)
            case 2:
                let literalCount = try reader.bits(5) + 257
                let distanceCount = try reader.bits(5) + 1
                let codeLengthCount = try reader.bits(4) + 4
                var codeLengths = [Int](repeating: 0, count: 19)
                for index in 0..<codeLengthCount { codeLengths[codeLengthOrder[index]] = try reader.bits(3) }
                let codeLengthTable = try Huffman(lengths: codeLengths)
                var lengths: [Int] = []
                while lengths.count < literalCount + distanceCount {
                    let symbol = try codeLengthTable.decode(&reader)
                    switch symbol {
                    case 0...15: lengths.append(symbol)
                    case 16:
                        guard let previous = lengths.last else { throw Failure.invalidCode }
                        lengths.append(contentsOf: repeatElement(previous, count: 3 + (try reader.bits(2))))
                    case 17: lengths.append(contentsOf: repeatElement(0, count: 3 + (try reader.bits(3))))
                    default: lengths.append(contentsOf: repeatElement(0, count: 11 + (try reader.bits(7))))
                    }
                }
                guard lengths.count == literalCount + distanceCount else { throw Failure.invalidCode }
                let literal = try Huffman(lengths: Array(lengths[0..<literalCount]))
                let distance = try Huffman(lengths: Array(lengths[literalCount...]))
                try inflateBlock(&reader, &output, literal, distance)
            default:
                throw Failure.invalidBlockType
            }
        } while last == 0
        return Data(output)
    }

    private static func inflateBlock(_ reader: inout BitReader, _ output: inout [UInt8], _ literal: Huffman, _ distance: Huffman) throws {
        while true {
            let symbol = try literal.decode(&reader)
            if symbol < 256 { output.append(UInt8(symbol)); continue }
            if symbol == 256 { return }
            let index = symbol - 257
            guard index < lengthBase.count else { throw Failure.invalidCode }
            let length = lengthBase[index] + (try reader.bits(lengthExtra[index]))
            let distanceSymbol = try distance.decode(&reader)
            guard distanceSymbol < distanceBase.count else { throw Failure.invalidDistance }
            let back = distanceBase[distanceSymbol] + (try reader.bits(distanceExtra[distanceSymbol]))
            guard back <= output.count else { throw Failure.invalidDistance }
            let start = output.count - back
            for offset in 0..<length { output.append(output[start + offset]) }
        }
    }
}
