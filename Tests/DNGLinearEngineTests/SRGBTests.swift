import Foundation
import Metal
import XCTest
@testable import DNGLinearEngine

final class SRGBTests: XCTestCase {
    private func load(_ text: String, encoded: Bool = true) throws -> ColorLUT {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".cube")
        defer { try? FileManager.default.removeItem(at: url) }
        try text.write(to: url, atomically: true, encoding: .utf8)
        return try encoded ? ColorLUT(sRGBContentsOf: url) : ColorLUT(contentsOf: url)
    }

    func testExplicitEncodingAndSizeLimits() throws {
        let data = "LUT_3D_SIZE 33\n" + String(repeating: "0.1 0.7 0.3\n", count: 33*33*33)
        guard case .sRGB(let table) = try load(data).table else { return XCTFail("missing encoded LUT") }
        XCTAssertEqual(table.dimension, 33)
        XCTAssertEqual(table.values.count, 33*33*33*3)
        XCTAssertThrowsError(try load(data, encoded: false))
        for header in ["LUT_3D_SIZE 1", "LUT_3D_SIZE 66", "LUT_3D_SIZE 99999999999999999999",
                       "LUT_3D_SIZE 2.5", "LUT_1D_SIZE 2", "TITLE \"No size\""] {
            XCTAssertThrowsError(try load(header + "\n"))
        }
    }

    func testInvalidCoefficientsAndDomains() {
        let valid = String(repeating:"0 0 0\n", count:8)
        for body in [valid+"0 0 0\n", "1 0 0\n", "inf 0 0\n"+valid,
                     "DOMAIN_MIN 0 1 0\n"+valid, "DOMAIN_MAX 0 0 0\n"+valid,
                     "LUT_3D_INPUT_RANGE 0 1\nDOMAIN_MIN 0 0 0\n"+valid] {
            XCTAssertThrowsError(try load("LUT_3D_SIZE 2\n" + body))
        }
    }

    func testNativeCubesOnMetal() throws {
        for size in [2, 3, 33, 65] { try compare(size, headers:"") }
    }

    func testEncodedDomainAppliedAfterTransfer() throws {
        try compare(17, headers: "DOMAIN_MIN 0.02 0.09 0.01\nDOMAIN_MAX 0.82 0.87 0.96\n")
        try compare(5, headers: "LUT_3D_INPUT_RANGE 0.08 0.9\n")
    }

    // Independent Double reference. Use barycentric weights rather than incremental differences.
    private func expected(_ value: SIMD4<Float16>, _ file: CubeFile, _ orders: inout Set<[Int]>) -> [Double] {
        func clip(_ x: Double) -> Double { min(1, max(0, x)) }
        var v = [Double(value.x), Double(value.y), Double(value.z)]
        let peak = v.max()!
        if peak > 0.75 {
            let t = 4*(peak-0.75)
            let scaled = 1 - (1+2*t)/(4*(1+3*t+3*t*t))
            v = v.map { $0 * scaled/peak }
        }
        let rgb = [1.22494017628*v[0]-0.22494017628*v[1],
                   1.04205695471*v[1]-0.04205695471*v[0],
                   1.09827360014*v[2]-0.01963755459*v[0]-0.07863604555*v[1]]
        let n = file.dimension
        var base = 0, frac = [Double]()
        let strides = [1,n,n*n]
        for c in 0..<3 {
            let x = clip(rgb[c])
            let code = x <= 0.0031308 ? x*12.92 : 1.055*pow(x,1/2.4)-0.055
            let index = clip((code-Double(file.minimum[c]))/Double(file.span[c])) * Double(n-1)
            let cell = min(n-2, Int(index))
            base += cell*strides[c]
            frac.append(index-Double(cell))
        }
        let order = [0,1,2].sorted { frac[$0] > frac[$1] }
        orders.insert(order)
        let f = [1.0] + order.map { frac[$0] } + [0.0]
        var out = [Double](repeating:0,count:3)
        for vertex in 0..<4 {
            let weight = f[vertex]-f[vertex+1]
            for c in 0..<3 { out[c] += weight*Double(file.values[3*base+c]) }
            if vertex < 3 { base += strides[order[vertex]] }
        }
        let lin = out.map { clip($0) <= 0.04045 ? clip($0)/12.92 : pow((clip($0)+0.055)/1.055,2.4) }
        return [0.82246196871*lin[0]+0.17753803129*lin[1],
                0.03319419885*lin[0]+0.96680580115*lin[1],
                0.01708263072*lin[0]+0.07239744066*lin[1]+0.91051992862*lin[2]]
    }

    private func compare(_ n: Int, headers: String) throws {
        var text = "\u{feff}TITLE \"Generated # grid\"\r\nLUT_3D_SIZE \(n)\n" + headers
        for b in 0..<n { for g in 0..<n { for r in 0..<n {
            let x = Double(r)/Double(n-1), y = Double(g)/Double(n-1), z = Double(b)/Double(n-1)
            text += "\(0.09+0.82*x*y) \(0.11+0.74*z*x) \(0.08+0.79*y*z)\n"
        }}}
        let lut = try load(text)
        guard case .sRGB(let file) = lut.table else { return XCTFail("wrong encoding") }
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let pipe = try Pipeline(device:device, library:ShaderLibrary.make(on:device))
        let stream = try pipe.prepare(input:.init(width:16,height:16), size:.mp48,
                                      settings:.init(optics:.off,lut:lut))
        var input = [SIMD4<Float16>]()
        for i in 0..<256 {
            let a = Float16(i%17)/16, b = Float16((i*7)%31)/30, c = Float16((i*23)%43)/42
            input.append(SIMD4(a-0.1,b,c*1.5,1))
        }
        input[0] = SIMD4(-0.15,0.002,0.003,1)
        input[1] = SIMD4(2.25,0.1,0.04,1)
        input[2] = SIMD4(0,0,0,1)
        var orders = Set<[Int]>()
        var maxULP = 0
        let stats = try stream.run(load: { texture, area in
            input.withUnsafeBytes { TileIO.upload($0.baseAddress!,16,texture,area) }
        }) { scene, graded, rect in
            func pixel(_ t: MTLTexture, _ x: Int, _ y: Int) -> SIMD4<Float16> {
                let row = t.buffer!.contents() + t.bufferOffset + y*t.bufferBytesPerRow
                return row.load(fromByteOffset:x*8,as:SIMD4<Float16>.self)
            }
            for y in 0..<rect.size.height { for x in 0..<rect.size.width {
                let want = expected(pixel(scene,x,y),file,&orders)
                let actual = pixel(graded,x,y)
                XCTAssertEqual(actual.w,1)
                for c in 0..<3 {
                    maxULP = max(maxULP, abs(Int(actual[c].bitPattern)-Int(Float16(want[c]).bitPattern)))
                }
            }}
        }
        XCTAssertEqual(stats.tiles,1)
        XCTAssertEqual(orders.count,6)
        XCTAssertLessThanOrEqual(maxULP,1, "encoded \(n)³ vs independent Double")
        print("sRGB \(n)³, 6 tetrahedra, FP16 max ULP vs Double \(maxULP)")
    }
}
