// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Jiyong Youn (hletrd), Xylolabs Inc.
import CZlib
import Foundation

enum ImagePNG {
    private static let signature: [UInt8] = [137, 80, 78, 71, 13, 10, 26, 10]

    static func isValid(_ data: Data, width: Int, height: Int) -> Bool {
        data.withUnsafeBytes { bytes in
            guard bytes.prefix(signature.count).elementsEqual(signature) else { return false }
            var offset = signature.count
            var layout: Layout?
            var paletteEntries = 0
            var compressed = Data()
            var sawImageData = false
            var pastImageData = false
            while bytes.count - offset >= 12 {
                let length = Int(readUInt32(bytes, offset))
                guard length <= bytes.count - offset - 12 else { return false }
                let typeOffset = offset + 4
                let start = offset + 8
                let end = start + length
                let typeBytes = bytes[typeOffset..<start]
                guard typeBytes.allSatisfy({ (65...90).contains($0) || (97...122).contains($0) }),
                      (65...90).contains(bytes[typeOffset + 2]),
                      withChecksum(bytes, from: typeOffset, length: length + 4) == readUInt32(bytes, end) else {
                    return false
                }
                let type = readUInt32(bytes, typeOffset)
                if sawImageData, type != 0x4944_4154 { pastImageData = true }
                switch type {
                case 0x4948_4452: // IHDR
                    guard offset == signature.count, length == 13,
                          readUInt32(bytes, start) == width, readUInt32(bytes, start + 4) == height,
                          bytes[start + 10] == 0, bytes[start + 11] == 0, bytes[start + 12] <= 1,
                          let header = Layout(depth: bytes[start + 8], color: bytes[start + 9],
                                              interlaced: bytes[start + 12] == 1) else { return false }
                    layout = header
                case 0x504c_5445: // PLTE
                    guard let layout, paletteEntries == 0, !sawImageData, layout.allowsPalette,
                          length.isMultiple(of: 3), (1...layout.maxPaletteEntries).contains(length / 3) else {
                        return false
                    }
                    paletteEntries = length / 3
                case 0x4944_4154: // IDAT
                    guard let layout, !pastImageData, !layout.requiresPalette || paletteEntries > 0 else { return false }
                    sawImageData = true
                    compressed.append(contentsOf: bytes[start..<end])
                case 0x4945_4e44: // IEND
                    guard let layout, length == 0, end + 4 == bytes.count, !compressed.isEmpty else { return false }
                    return layout.validScanlines(compressed, width: width, height: height, paletteEntries: paletteEntries)
                default:
                    // Ancillary chunks can carry metadata. Unknown critical chunks cannot be decoded.
                    guard layout != nil, (97...122).contains(bytes[typeOffset]) else { return false }
                }
                offset = end + 4
            }
            return false
        }
    }

    private static func readUInt32(_ bytes: UnsafeRawBufferPointer, _ offset: Int) -> UInt32 {
        UInt32(bigEndian: bytes.loadUnaligned(fromByteOffset: offset, as: UInt32.self))
    }

    private static func withChecksum(_ bytes: UnsafeRawBufferPointer, from offset: Int, length: Int) -> UInt32 {
        let start = bytes.baseAddress?.advanced(by: offset).assumingMemoryBound(to: UInt8.self)
        return UInt32(crc32(0, start, uInt(length)))
    }

    private struct Layout {
        let depth: Int
        let color: UInt8
        let channels: Int
        let interlaced: Bool

        var requiresPalette: Bool { color == 3 }
        var allowsPalette: Bool { color != 0 && color != 4 }
        var maxPaletteEntries: Int { requiresPalette ? 1 << depth : 256 }

        init?(depth: UInt8, color: UInt8, interlaced: Bool) {
            switch (color, depth) {
            case (0, 1), (0, 2), (0, 4), (0, 8), (0, 16), (3, 1), (3, 2), (3, 4), (3, 8): channels = 1
            case (2, 8), (2, 16): channels = 3
            case (4, 8), (4, 16): channels = 2
            case (6, 8), (6, 16): channels = 4
            default: return nil
            }
            self.depth = Int(depth)
            self.color = color
            self.interlaced = interlaced
        }

        func validScanlines(_ compressed: Data, width: Int, height: Int, paletteEntries: Int) -> Bool {
            let passes: [(x: Int, y: Int, dx: Int, dy: Int)] = interlaced
                ? [(0, 0, 8, 8), (4, 0, 8, 8), (0, 4, 4, 8), (2, 0, 4, 4),
                   (0, 2, 2, 4), (1, 0, 2, 2), (0, 1, 1, 2)]
                : [(0, 0, 1, 1)]
            let scanlines = passes.compactMap { pass -> (stride: Int, rows: Int, columns: Int)? in
                guard width > pass.x, height > pass.y else { return nil }
                let columns = (width - pass.x + pass.dx - 1) / pass.dx
                let rows = (height - pass.y + pass.dy - 1) / pass.dy
                // Each scanline starts with its filter byte.
                return ((columns * channels * depth + 7) / 8 + 1, rows, columns)
            }
            let byteCount = scanlines.reduce(0) { $0 + $1.stride * $1.rows }
            var decoded = Data(count: byteCount)
            var decodedLength = uLongf(byteCount)
            var inputLength = uLong(compressed.count)
            let status = decoded.withUnsafeMutableBytes { destination in
                compressed.withUnsafeBytes { source in
                    uncompress2(destination.bindMemory(to: UInt8.self).baseAddress, &decodedLength,
                                source.bindMemory(to: UInt8.self).baseAddress, &inputLength)
                }
            }
            guard status == Z_OK, decodedLength == byteCount, inputLength == compressed.count else { return false }
            return decoded.withUnsafeMutableBytes { bytes in
                let pixels = bytes.bindMemory(to: UInt8.self)
                var offset = 0
                for pass in scanlines {
                    for row in 0..<pass.rows {
                        guard pixels[offset] <= 4 else { return false }
                        if requiresPalette, !validPaletteRow(
                            pixels, offset: offset, stride: pass.stride, columns: pass.columns,
                            hasPreviousRow: row > 0, paletteEntries: paletteEntries
                        ) { return false }
                        offset += pass.stride
                    }
                }
                return true
            }
        }

        private func validPaletteRow(
            _ pixels: UnsafeMutableBufferPointer<UInt8>, offset: Int, stride: Int, columns: Int,
            hasPreviousRow: Bool, paletteEntries: Int
        ) -> Bool {
            let filter = pixels[offset]
            if filter != 0 {
                // Every indexed color depth uses one byte per filter step, even for packed pixels.
                var left: UInt8 = 0
                var upperLeft: UInt8 = 0
                for index in (offset + 1)..<(offset + stride) {
                    let above = hasPreviousRow ? pixels[index - stride] : 0
                    let prediction: UInt8 = switch filter {
                    case 1: left
                    case 2: above
                    case 3: UInt8((Int(left) + Int(above)) / 2)
                    default: paeth(left, above, upperLeft)
                    }
                    pixels[index] &+= prediction
                    left = pixels[index]
                    upperLeft = above
                }
            }
            let mask = (1 << depth) - 1
            for column in 0..<columns {
                let bit = column * depth
                let byte = Int(pixels[offset + 1 + bit / 8])
                let index = (byte >> (8 - depth - bit % 8)) & mask
                guard index < paletteEntries else { return false }
            }
            return true
        }

        private func paeth(_ left: UInt8, _ above: UInt8, _ upperLeft: UInt8) -> UInt8 {
            let prediction = Int(left) + Int(above) - Int(upperLeft)
            let a = abs(prediction - Int(left))
            let b = abs(prediction - Int(above))
            let c = abs(prediction - Int(upperLeft))
            if a <= b && a <= c { return left }
            return b <= c ? above : upperLeft
        }
    }
}
