import Foundation
import CoreGraphics
import ImageIO
import CRawNine

/// Dimensions in the unrotated sensor coordinate system unless otherwise noted.
public struct PixelSize: Equatable, Sendable {
    public let width: Int
    public let height: Int
    var pixels: Int { width * height }

    func scaled(to size: OutputSize) -> Self {
        func scale(_ n: Int) -> Int {
            size == .mp48 ? n * 2 : 2 * Int((Float(n) * 0.707).rounded())
        }
        return PixelSize(width: scale(width), height: scale(height))
    }
}

public enum OutputSize: Int, Sendable {
    case mp24 = 24, mp48 = 48
}

/// Metadata only. Loading a source does not retain a RAW filter or decode any pixels.
public struct DNGSource {
    public let url: URL
    public let dimensions: PixelSize
    public let orientation: CGImagePropertyOrientation

    public init(contentsOf url: URL) throws {
        guard url.isFileURL, url.pathExtension.lowercased() == "dng",
              (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
        else { throw EngineError.invalidSource(url) }
        let opts = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let src = CGImageSourceCreateWithURL(url as CFURL, opts),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, opts) as? [CFString:Any],
              let w = props[kCGImagePropertyPixelWidth] as? Int,
              let h = props[kCGImagePropertyPixelHeight] as? Int,
              (4...8192).contains(w), (4...8192).contains(h), w * h <= 13_000_000,
              let orientation = CGImagePropertyOrientation(
                rawValue: (props[kCGImagePropertyOrientation] as? NSNumber)?.uint32Value ?? 1)
        else { throw EngineError.invalidSource(url) }
        self.url = url
        self.dimensions = PixelSize(width: w, height: h)
        self.orientation = orientation
    }

    public func outputDimensions(_ size: OutputSize) -> PixelSize {
        let d = dimensions.scaled(to: size)
        return orientation.rawValue >= 5 ? PixelSize(width: d.height, height: d.width) : d
    }
}

/// Immutable, red-fastest LUT. Choose its encoding explicitly and reuse it between frames.
public struct ColorLUT {
    let table: Cube
    private init(_ table: Cube) { self.table = table }
    public static let identity = ColorLUT(.identity)

    /// Frozen scene-linear Display P3 path. Only 65³ tables are accepted.
    public init(contentsOf url: URL) throws {
        try self.init(url: url, encodedSRGB: false)
    }

    /// For N³ tables with encoded sRGB input AND output, 2...65 points per axis.
    /// The engine handles the D65 primary conversion and the sRGB transfer in both directions.
    public init(sRGBContentsOf url: URL) throws {
        try self.init(url: url, encodedSRGB: true)
    }

    private init(url: URL, encodedSRGB: Bool) throws {
        guard url.isFileURL, url.pathExtension.lowercased() == "cube" else {
            throw EngineError.invalidLUT(url, line: nil, reason: "Expected a local .cube file")
        }
        guard (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
              FileManager.default.isReadableFile(atPath: url.path) else {
            throw EngineError.invalidLUT(url, line: nil, reason: "Missing or unreadable file")
        }
        do {
            self.table = try Cube.load(url, encodedSRGB: encodedSRGB)
        } catch let error as CubeFile.Invalid {
            throw EngineError.invalidLUT(url, line: error.line, reason: error.reason)
        } catch {
            throw EngineError.invalidLUT(url, line: nil, reason: error.localizedDescription)
        }
    }
}

public struct RenderSettings {
    public var optics: Optics
    public var lut: ColorLUT
    public var mild: Bool

    public init(optics: Optics = .medium, lut: ColorLUT = .identity, mild: Bool = false) {
        self.optics = optics
        self.lut = lut
        self.mild = mild
    }

    func validate() throws {
        guard [optics.diffusion,optics.glow,optics.halation].allSatisfy({
            $0.isFinite && (0...1).contains($0)
        }) else { throw EngineError.invalidOptics }
    }
}

public struct ExportReceipt {
    public let file: URL
    public let requested: OutputSize
    public let delivered: OutputSize
    public let dimensions: PixelSize
    public let tiles: Int
    /// Union of reconstruction command-buffer intervals, including optical passes and LUT.
    public let gpuSeconds: Double
    public let surfaceBytes: Int
    public let streamBytes: Int
    public let packStagingBytes: Int
}

public enum EngineError: Error, LocalizedError {
    case invalidSource(URL)
    case decodeFailed(String)
    case invalidLUT(URL, line: Int?, reason: String)
    case invalidOptics
    case invalidDestination(URL)
    case destinationExists(URL)
    case insufficientMemory(MemoryAdmission)
    case missingShader(String)
    case canvasReleased
    case busy
    case invalidInput, allocation, command, unavailable

    public var errorDescription: String? {
        switch self {
        case .invalidSource(let url): return "Expected a readable DNG of up to 13 MP at \(url.path)."
        case .decodeFailed(let detail): return "RAW 9 failed. \(detail)"
        case .invalidLUT(let url, let line, let reason):
            let position = line.map { " at line \($0)" } ?? ""
            return "\(url.path)\(position) — \(reason)"
        case .invalidOptics: return "Diffusion, glow and halation must be finite gains from 0 to 1."
        case .invalidDestination(let url): return "Expected a local HEIC or HEIF destination at \(url.path)."
        case .destinationExists(let url): return "Refusing to replace \(url.path)."
        case .insufficientMemory(let decision):
            return "\(decision.phase) requires \(decision.requiredBytes) bytes plus \(decision.reserveBytes) reserved. \(decision.availableBytes) bytes available."
        case .missingShader(let name): return "The package lacks the \(name) shader."
        case .canvasReleased: return "The canvas has been released."
        case .busy: return "This engine is already rendering."
        case .invalidInput: return "The input is incompatible with this pipeline."
        case .allocation: return "A required buffer or texture could not be allocated."
        case .command: return "The Metal work did not complete."
        case .unavailable: return "Metal or the required pixel format is unavailable."
        }
    }
}
