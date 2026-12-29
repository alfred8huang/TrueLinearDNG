import Foundation
import ImageIO

/// A single uncompressed TIFF strip. Everything, including the camera model and
/// color matrix, is generated in memory. No camera files or test assets required.
enum SyntheticDNG {
    static let width = 512, height = 384

    static func write(to url: URL, mosaic: Bool, orientation: CGImagePropertyOrientation) throws {
        let planes = mosaic ? 1 : 3
        let byteCount = width * height * planes * 2
        var tags = [(id: Int, type: Int, count: Int, bytes: Data)]()
        func field(_ id: Int, _ type: Int, _ count: Int, _ bytes: Data) {
            tags.append((id, type, count, bytes))
        }
        func short(_ id: Int, _ values: Int...) {
            field(id, 3, values.count, values.map { UInt16($0).littleEndian }.withUnsafeBytes { Data($0) })
        }
        func long(_ id: Int, _ values: Int...) {
            field(id, 4, values.count, values.map { UInt32($0).littleEndian }.withUnsafeBytes { Data($0) })
        }
        func rationals(_ id: Int, type: Int, _ values: [Int32], denominator: Int32) {
            let pairs = values.flatMap { [$0.littleEndian, denominator.littleEndian] }
            field(id, type, values.count, pairs.withUnsafeBytes { Data($0) })
        }
        long(254, 0)
        long(256, width)
        long(257, height)
        if mosaic { short(258, 16) } else { short(258, 16, 16, 16) }
        short(259, 1) // No compression
        short(262, mosaic ? 32803 : 34892) // CFA or LinearRaw
        long(273, 0) // Strip offset, filled in after laying out the directory
        short(274, Int(orientation.rawValue))
        short(277, planes)
        long(278, height)
        long(279, byteCount)
        short(284, 1)
        if mosaic {
            short(33421, 2, 2)
            field(33422, 1, 4, Data([0, 1, 1, 2])) // RGGB
        }
        field(50706, 1, 4, Data([1, 4, 0, 0]))
        field(50707, 1, 4, Data([1, 3, 0, 0]))
        let model = Data("Synthetic RGB chart\0".utf8)
        field(50708, 2, model.count, model)
        if mosaic { long(50717, 65535) } else { long(50717, 65535, 65535, 65535) }
        long(50719, 0, 0)
        long(50720, width, height)
        // Approximate D65 XYZ to linear sRGB. The chart tests the pipeline, not calibration.
        rationals(50721, type: 10, [32405, -15371, -4985, -9693, 18760, 416, 556, -2040, 10572],
                  denominator: 10000)
        rationals(50728, type: 5, [1, 1, 1], denominator: 1)
        short(50778, 21) // D65
        field(50940, 11, 4, [Float(0), 0, 1, 1].withUnsafeBytes { Data($0) })

        var file = Data([0x49, 0x49, 42, 0, 8, 0, 0, 0])
        let payloadOffset = 8 + 2 + tags.count * 12 + 4
        let stripOffset = payloadOffset + tags.reduce(0) { $0 + ($1.bytes.count > 4 ? $1.bytes.count : 0) }
        var payload = Data()
        func append<T: FixedWidthInteger>(_ value: T) {
            withUnsafeBytes(of: value.littleEndian) { file.append(contentsOf: $0) }
        }
        append(UInt16(tags.count))
        for tag in tags.sorted(by: { $0.id < $1.id }) {
            append(UInt16(tag.id))
            append(UInt16(tag.type))
            append(UInt32(tag.count))
            if tag.id == 273 {
                append(UInt32(stripOffset))
            } else if tag.bytes.count <= 4 {
                file.append(tag.bytes)
                file.append(Data(count: 4 - tag.bytes.count))
            } else {
                append(UInt32(payloadOffset + payload.count))
                payload.append(tag.bytes)
            }
        }
        append(UInt32(0))
        file.append(payload)
        precondition(file.count == stripOffset)

        // Smooth, independent red and green ramps expose swaps and row reversals.
        var strip = [UInt16]()
        strip.reserveCapacity(byteCount / 2)
        for y in 0..<height {
            for x in 0..<width {
                let red = UInt16(8192 + x * 100), green = UInt16(8192 + y * 120)
                let blue: UInt16 = 16384
                if mosaic {
                    let index = (y & 1) + (x & 1)
                    strip.append((index == 0 ? red : index == 1 ? green : blue).littleEndian)
                } else {
                    strip.append(red.littleEndian)
                    strip.append(green.littleEndian)
                    strip.append(blue.littleEndian)
                }
            }
        }
        strip.withUnsafeBytes { file.append(contentsOf: $0) }
        try file.write(to: url, options: .withoutOverwriting)
    }
}
