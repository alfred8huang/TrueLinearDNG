import Foundation
import Metal
import XCTest
@testable import DNGLinearEngine

final class LinearTests: XCTestCase {
    func testSignedP3AndHighlightShoulderAcrossLinearLUTs() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".cube")
        defer { try? FileManager.default.removeItem(at: url) }

        // Identity at every lattice point, with red varying fastest.
        let levels = (0...64).map { String(Double($0) / 64) }
        var grid = "LUT_3D_SIZE 65\n"
        for b in levels {
            for g in levels {
                for r in levels { grid += "\(r) \(g) \(b)\n" }
            }
        }
        try grid.write(to: url, atomically: true, encoding: .utf8)
        let unit = try ColorLUT(contentsOf: url)
        try ("LUT_3D_INPUT_RANGE -0.5 1.5\n" + grid).write(to: url, atomically: true, encoding: .utf8)
        let ranged = try ColorLUT(contentsOf: url)
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let pipeline = try Pipeline(device: device, library: ShaderLibrary.make(on: device))

        // A uniform field must survive reconstruction. The blue peak of 1.5
        // maps to 1 - 7/148 under the shoulder, scaling all channels together.
        let value = SIMD4<Float16>(-0.125, 0.25, 1.5, 1)
        let pixels = Array(repeating: value, count: 16 * 16)
        let expected = SIMD3<Double>(-0.125, 0.25, 1.5) * ((1 - 7.0 / 148) / 1.5)
        for (lut, target) in [(ColorLUT.identity, expected), (unit, expected), (ranged, (expected + 0.5) / 2)] {
            let stream = try pipeline.prepare(input: .init(width: 16, height: 16), size: .mp48,
                                              settings: .init(optics: .off, lut: lut))
            let stats = try stream.run(load: { texture, region in
                pixels.withUnsafeBytes { TileIO.upload($0.baseAddress!, 16, texture, region) }
            }) { scene, graded, region in
                let raw = try XCTUnwrap(scene.buffer).contents() + scene.bufferOffset
                let color = try XCTUnwrap(graded.buffer).contents() + graded.bufferOffset
                for y in 0..<region.size.height {
                    for x in 0..<region.size.width {
                        let before = raw.load(fromByteOffset: y * scene.bufferBytesPerRow + 8 * x,
                                              as: SIMD4<Float16>.self)
                        let after = color.load(fromByteOffset: y * graded.bufferBytesPerRow + 8 * x,
                                               as: SIMD4<Float16>.self)
                        XCTAssertEqual(before, value)
                        XCTAssertEqual(after.w, 1)
                        for c in 0..<3 {
                            let reference = Float16(target[c])
                            XCTAssertEqual(Float(after[c]), Float(reference), accuracy: Float(reference.ulp))
                        }
                    }
                }
            }
            XCTAssertEqual(stats.tiles, 1)
        }
    }
}
