import CoreGraphics
import Foundation
import ImageIO
import Metal
import XCTest
@testable import DNGLinearEngine

final class RenderTests: XCTestCase {
    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private var output: URL { directory.appendingPathComponent("export.heic") }

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: directory)
    }

    private func source(mosaic: Bool = false, orientation: CGImagePropertyOrientation = .up) throws -> DNGSource {
        let url = directory.appendingPathComponent("chart.dng")
        try SyntheticDNG.write(to: url, mosaic: mosaic, orientation: orientation)
        let source = try DNGSource(contentsOf: url)
        XCTAssertEqual(source.dimensions, PixelSize(width: 512, height: 384))
        XCTAssertEqual(source.orientation, orientation)
        return source
    }

    private func checkHEIF(width: Int, height: Int) throws {
        let src = try XCTUnwrap(CGImageSourceCreateWithURL(output as CFURL, nil))
        XCTAssertEqual(CGImageSourceGetType(src) as String?, "public.heic")
        let props = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any])
        XCTAssertEqual(props[kCGImagePropertyDepth] as? Int, 10)
        XCTAssertEqual(props[kCGImagePropertyOrientation] as? Int ?? 1, 1)
        let options = [kCGImageSourceShouldAllowFloat: true, kCGImageSourceShouldCacheImmediately: true]
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(src, 0, options as CFDictionary))
        XCTAssertEqual(CGImageSourceGetStatusAtIndex(src, 0), .statusComplete)
        XCTAssertEqual(image.bitsPerComponent, 10)
        XCTAssertEqual(image.colorSpace?.name, CGColorSpace.displayP3)
        XCTAssertEqual(image.width, width)
        XCTAssertEqual(image.height, height)
    }

    func testSensorOrderAndRotatedHEIF() throws {
        let source = try source(orientation: .right)
        let engine = try DNGLinearEngine()
        let canvas = try engine.makeCanvas24(from: source, settings: .init(optics: .off))
        XCTAssertEqual(canvas.dimensions, PixelSize(width: 724, height: 542))
        XCTAssertEqual(canvas.orientation, .right)
        try canvas.withUnsafeRGBA16Float { bytes in
            func sample(_ x: Int, _ y: Int) -> SIMD4<Float16> {
                bytes.load(fromByteOffset: y * canvas.bytesPerRow + x * 8, as: SIMD4<Float16>.self)
            }
            let origin = sample(60, 60)
            XCTAssertEqual(origin.w, 1)
            XCTAssertGreaterThan(sample(660, 60).x, origin.x + 0.25)
            XCTAssertGreaterThan(sample(60, 480).y, origin.y + 0.25)
        }
        canvas.discard()
        let result = try engine.exportHEIF(from: source, to: output, size: .mp48)
        XCTAssertEqual(result.delivered, .mp48)
        XCTAssertEqual(result.dimensions, source.outputDimensions(.mp48))
        XCTAssertEqual(result.tiles, 6)
        try checkHEIF(width: 768, height: 1024)
    }

    func testCFACanvasAndSmallerExport() throws {
        let source = try source(mosaic: true)
        let engine = try DNGLinearEngine()
        let canvas = try engine.makeCanvas24(from: source, stage: .gradedLinear)
        XCTAssertEqual(canvas.stage, .gradedLinear)
        try canvas.withUnsafeRGBA16Float { bytes in
            XCTAssertEqual(bytes.count, 724 * 542 * 8)
            let last = bytes.load(fromByteOffset: bytes.count - 8, as: SIMD4<Float16>.self)
            XCTAssertEqual(last.w, 1)
            XCTAssertGreaterThan(last.x, 0.2)
        }
        canvas.discard()
        let result = try engine.exportHEIF(from: source, to: output, size: .mp24)
        XCTAssertEqual(result.dimensions, PixelSize(width: 724, height: 542))
        XCTAssertEqual(result.tiles, 4)
        try checkHEIF(width: 724, height: 542)
    }

    func testNoOverwriteAndEarlyDenial() throws {
        let source = try source()
        var checks = 0
        let engine = try DNGLinearEngine(device: MTLCreateSystemDefaultDevice(), memory: MemoryGate {
            checks += 1
            return 0
        })
        var decisions = 0
        XCTAssertThrowsError(try engine.exportHEIF(from: source, to: output, size: .mp48) { reason in
            decisions += 1
            XCTAssertEqual(reason.phase, .beforeDecode)
            return .retryAt24MP
        }) { error in
            guard case EngineError.insufficientMemory(let info) = error else { return XCTFail("Expected denial") }
            XCTAssertEqual(info.size, .mp24)
        }
        XCTAssertEqual(checks, 2)
        XCTAssertEqual(decisions, 1)
        let sentinel = Data("existing file".utf8)
        try sentinel.write(to: output, options: .withoutOverwriting)
        XCTAssertThrowsError(try engine.exportHEIF(from: source, to: output, size: .mp24)) { error in
            guard case EngineError.destinationExists = error else { return XCTFail("Expected refusal") }
        }
        XCTAssertEqual(checks, 2)
        XCTAssertEqual(try Data(contentsOf: output), sentinel)
    }

    func testLateDenialRetriesFromSourceOnce() throws {
        let source = try source()
        var checks = 0
        let engine = try DNGLinearEngine(device: MTLCreateSystemDefaultDevice(), memory: MemoryGate {
            checks += 1
            return checks == 3 ? 0 : 2_147_483_648
        })
        var decisions = 0
        let result = try engine.exportHEIF(from: source, to: output, size: .mp48) { reason in
            decisions += 1
            XCTAssertEqual(reason.phase, .beforeEncoding)
            XCTAssertFalse(FileManager.default.fileExists(atPath: self.output.path))
            do {
                _ = try engine.makeCanvas24(from: source)
                XCTFail("A second render entered a busy engine")
            } catch EngineError.busy {
                // The callback still holds the render lock.
            } catch {
                XCTFail("Unexpected error \(error)")
            }
            return .retryAt24MP
        }
        XCTAssertEqual(checks, 6)
        XCTAssertEqual(decisions, 1)
        XCTAssertEqual(result.requested, .mp48)
        XCTAssertEqual(result.delivered, .mp24)
        try checkHEIF(width: 724, height: 542)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted(),
                       ["chart.dng", "export.heic"])
    }
}
