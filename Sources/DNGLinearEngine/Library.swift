import Foundation
import Metal

enum ShaderLibrary {
    static func make(on device: MTLDevice) throws -> MTLLibrary {
        let bundle = Bundle.module
        if let compiled = try? device.makeDefaultLibrary(bundle: bundle),
           compiled.functionNames.contains("reconstruct"),
           compiled.functionNames.contains("packP3"),
           compiled.functionNames.contains("finishSRGB") {
            return compiled
        }
        let sources = try ["Reconstruction","Pack","EncodedSRGB"].map { name in
            guard let url = bundle.url(forResource: name, withExtension: "metal", subdirectory: "Shaders")
            else { throw EngineError.missingShader(name) }
            return try String(contentsOf: url, encoding: .utf8)
        }
        let options = MTLCompileOptions()
        options.languageVersion = .version4_1
        options.mathMode = .safe
        options.mathFloatingPointFunctions = .precise
        return try device.makeLibrary(source: sources.joined(separator: "\n"), options: options)
    }
}
