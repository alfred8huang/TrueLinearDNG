// A separate, unsigned iOS link client. It sees only the public Swift API.
import DNGLinearEngine
import Foundation

public enum PackageClient {
    public static func render(input: URL, cube: URL, destination: URL,
                              encodedSRGB: Bool = false) throws -> ExportReceipt {
        let engine = try DNGLinearEngine()
        let source = try DNGSource(contentsOf: input)
        let look = try encodedSRGB ? ColorLUT(sRGBContentsOf: cube) : ColorLUT(contentsOf: cube)
        let settings = RenderSettings(lut: look)
        let canvas = try engine.makeCanvas24(from: source, stage: .sceneLinear, settings: settings)
        try canvas.withUnsafeRGBA16Float { pixels in
            precondition(pixels.count == canvas.bytesPerRow * canvas.dimensions.height)
        }
        canvas.discard()
        let initial = engine.admission(for: source, size: .mp48)
        let size: OutputSize = initial.admitted ? .mp48 : .mp24
        return try engine.exportHEIF(from: source, to: destination, size: size, settings: settings) { info in
            info.size == .mp48 ? .retryAt24MP : .cancel
        }
    }
}
