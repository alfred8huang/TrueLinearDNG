import XCTest
import Foundation
import Metal
import Darwin
import ImageIO
@testable import DNGLinearEngine

final class ContractTests: XCTestCase {
    let standard = PixelSize(width: 4032, height: 3024)
    let cropped = PixelSize(width: 4024, height: 3016)
    let mib = 1_048_576

    func testDefaultsAndRanges() throws {
        XCTAssertEqual(RenderSettings().optics, Optics(diffusion: 0.12, glow: 0.25, halation: 0.10))
        XCTAssertFalse(RenderSettings().mild)
        try RenderSettings(optics: .off).validate()
        for value: Float in [-1,1.01,.nan,.infinity] {
            XCTAssertThrowsError(try RenderSettings(optics: .init(diffusion: 0, glow: value, halation: 0)).validate())
        }
        XCTAssertThrowsError(try DNGLinearEngine(device: nil))
    }

    func testScalesAlwaysFromSensor() {
        XCTAssertEqual(standard.scaled(to: .mp24), PixelSize(width:5702,height:4276))
        XCTAssertEqual(standard.scaled(to: .mp48), PixelSize(width:8064,height:6048))
        XCTAssertEqual(cropped.scaled(to: .mp24), PixelSize(width:5690,height:4264))
        XCTAssertEqual(cropped.scaled(to: .mp48), PixelSize(width:8048,height:6032))
    }

    func testProvisionalBudgetExactBoundary() throws {
        XCTAssertEqual(MemoryAdmission.provisionalEncoderBytes, 640 * mib)
        var available = 896 * mib
        let gate = MemoryGate { available }
        try gate.require(standard, .mp48, .beforeEncoding)
        available -= 1
        XCTAssertThrowsError(try gate.require(standard,.mp48,.beforeEncoding))
        available = 2048 * mib
        XCTAssertEqual(gate.inspect(standard,.mp48,.beforeEncoding).reserveBytes, 512 * mib)
        available = 0
        XCTAssertFalse(gate.inspect(standard,.mp24,.beforeDecode).admitted)
    }

    func testPreflightSeparatesSizesAndRereadsPressure() {
        var available = 1024 * mib
        let gate = MemoryGate { available }
        XCTAssertFalse(gate.inspect(standard,.mp48,.beforeDecode).admitted)
        XCTAssertTrue(gate.inspect(standard,.mp24,.beforeDecode).admitted)
        available = 2048 * mib
        XCTAssertTrue(gate.inspect(standard,.mp48,.beforeDecode).admitted)
        available = 290 * mib
        for phase: MemoryAdmission.Phase in [.beforeReconstruction,.beforeEncoding,.canvas,.beforeCanvas] {
            XCTAssertFalse(gate.inspect(standard,.mp24,phase).admitted)
        }
    }

    func testCanvasDiscardDuringBorrowAndFinalRelease() throws {
        let dims = PixelSize(width: 192, height: 128)
        var pages: MappedPixels? = try MappedPixels(dims)
        weak var owner: MappedPixels?
        owner = pages
        let canvas = Canvas24(try XCTUnwrap(pages),dimensions:dims,orientation:.up,stage:.sceneLinear)
        pages = nil
        XCTAssertFalse(canvas.isDiscarded)
        try canvas.withUnsafeRGBA16Float { bytes in
            XCTAssertEqual(bytes.count,canvas.bytesPerRow * dims.height)
            canvas.discard()
            XCTAssertNotNil(owner)
            XCTAssertEqual(bytes[bytes.count-1],0)
        }
        XCTAssertNil(owner)
        canvas.discard()
        XCTAssertTrue(canvas.isDiscarded)
        XCTAssertThrowsError(try canvas.withUnsafeRGBA16Float { _ in })
    }

    func testCanvasDeinitReleasesMappingWithoutDiscard() throws {
        let dims = PixelSize(width: 1024, height: 512)
        weak var owner: MappedPixels?
        weak var borrowed: Canvas24?
        try autoreleasepool {
            let pages = try MappedPixels(dims)
            owner = pages
            let canvas = Canvas24(pages,dimensions:dims,orientation:.right,stage:.sceneLinear)
            borrowed = canvas
            try canvas.withUnsafeRGBA16Float { bytes in
                XCTAssertEqual(bytes.count,4*mib)
                XCTAssertNotNil(owner)
                XCTAssertNotNil(borrowed)
            }
        }
        XCTAssertNil(owner)
        XCTAssertNil(borrowed)
    }

    func testMissingAndNonFileInputs() {
        let invalid = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(UUID().uuidString)
        XCTAssertThrowsError(try DNGSource(contentsOf:invalid.appendingPathExtension("dng")))
        for url in [invalid.appendingPathExtension("cube"), invalid.appendingPathExtension("txt"),
                    URL(string:"https://invalid.example/look.cube")!] {
            XCTAssertThrowsError(try ColorLUT(contentsOf:url)) { error in
                guard case EngineError.invalidLUT(let bad, nil, let why) = error
                else { return XCTFail("missing actionable LUT error") }
                XCTAssertEqual(bad,url)
                XCTAssertFalse(why.isEmpty)
            }
        }
    }

    func testCubeErrorsIncludeFileAndLine() throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
        let path = root.appendingPathComponent(UUID().uuidString+".cube")
        defer { try? FileManager.default.removeItem(at:path) }
        let cases = [("LUT_3D_SIZE 33\n",1), ("LUT_3D_SIZE 65\nnan 0 0\n",2),
                     ("LUT_3D_SIZE 65\n0 0 0\n",2), ("TITLE \"test\"\nLUT_1D_SIZE 65\n",2),
                     ("LUT_3D_SIZE 65\nLUT_3D_SIZE 65\n",2)]
        for (text, line) in cases {
            try text.write(to:path,atomically:true,encoding:.utf8)
            XCTAssertThrowsError(try ColorLUT(contentsOf:path)) { error in
                guard case EngineError.invalidLUT(let url, let position, _) = error
                else { return XCTFail("expected a syntax error") }
                XCTAssertEqual(url,path)
                XCTAssertEqual(position,line)
                XCTAssertTrue(error.localizedDescription.contains(path.lastPathComponent))
            }
        }
    }

    func testPackageShaderFunctions() throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let lib = try ShaderLibrary.make(on:device)
        let names: Set<String> = ["reconstruct","finish","finishDomain","finishSRGB","seedOptics","diffuse",
                                  "reduceHalo","scatter","composeOptics","packP3"]
        XCTAssertEqual(Set(lib.functionNames),names)
        for name in names {
            let fn = try XCTUnwrap(lib.makeFunction(name:name))
            XCTAssertNoThrow(try device.makeComputePipelineState(function:fn))
        }
    }
}
