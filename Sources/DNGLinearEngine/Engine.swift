import CRawNine
import CoreImage
import CoreVideo
import Foundation
import ImageIO
import Metal

/// Synchronous, one render at a time. Use a worker queue for large files.
/// Only the immutable kernel library, queue, and Core Image contexts are shared between exports.
public final class DNGLinearEngine {
    private let device: MTLDevice
    private let library: MTLLibrary
    private let pipeline: Pipeline
    private let linear: CGColorSpace
    private let display: CGColorSpace
    private let decoder: CIContext
    private let encoder: CIContext
    private let memory: MemoryGate
    private let lock = NSLock()

    public convenience init(device: MTLDevice? = MTLCreateSystemDefaultDevice()) throws {
        try self.init(device: device, memory: MemoryGate())
    }

    init(device: MTLDevice?, memory: MemoryGate) throws {
        guard let device,
              let linear = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3),
              let display = CGColorSpace(name: CGColorSpace.displayP3) else { throw EngineError.unavailable }
        self.device = device
        self.memory = memory
        self.linear = linear
        self.display = display
        library = try ShaderLibrary.make(on: device)
        pipeline = try Pipeline(device: device, library: library)
        decoder = CIContext(mtlDevice: device, options: [
            .workingColorSpace: linear, .workingFormat: CIFormat.RGBAf.rawValue, .cacheIntermediates: false
        ])
        encoder = CIContext(mtlDevice: device, options: [.workingColorSpace: display, .cacheIntermediates: false])
    }

    /// Snapshot only. Export takes fresh readings before decode, tile allocation and HEIF encoding.
    public func admission(for source: DNGSource, size: OutputSize) -> MemoryAdmission {
        memory.inspect(source.dimensions, size, .beforeDecode)
    }

    func decode(_ source: DNGSource) throws -> MappedPixels {
        let d = source.dimensions
        let pixels = try MappedPixels(d)
        let status = autoreleasepool {
            DLDecodeRAW9(source.url, decoder, linear, pixels.address, pixels.count, d.width, d.height)
        }
        switch status {
        case .success: return pixels
        case .invalidSource: throw EngineError.invalidSource(source.url)
        case .decoderUnavailable: throw EngineError.decodeFailed("No supported RAW 9 decoder.")
        case .controlsRejected: throw EngineError.decodeFailed("The 17 zero controls or decode settings did not hold.")
        case .dimensionMismatch: throw EngineError.decodeFailed("Native extent differs from DNG metadata.")
        case .badPixels: throw EngineError.decodeFailed("Invalid linear values, alpha or range.")
        case .noMemory: throw EngineError.allocation
        default: throw EngineError.decodeFailed("Core Image could not render validated strips.")
        }
    }

    // Both tile views are borrowed and valid only during consume(). This is
    // also the single comparison boundary used by the byte-level fixture tests.
    func render(_ source: DNGSource, size: OutputSize, settings: RenderSettings,
                canvas: Bool = false, consume: Pipeline.Consume) throws -> FrameStats {
        let d = source.dimensions
        let pixels = try decode(source)
        try memory.require(d, size, canvas ? .beforeCanvas : .beforeReconstruction)
        let stream = try pipeline.prepare(input: d, size: size, settings: settings)
        return try stream.run(load: { texture, area in
            TileIO.upload(pixels.address, d.width, texture, area)
        }, consume: consume)
    }

    /// Materialize one optional 24 MP canvas. 48 MP export never consumes a canvas.
    public func makeCanvas24(from source: DNGSource, stage: Canvas24.Stage = .sceneLinear,
                             settings: RenderSettings = .init()) throws -> Canvas24 {
        guard lock.try() else { throw EngineError.busy }
        defer { lock.unlock() }
        try settings.validate()
        try memory.require(source.dimensions, .mp24, .canvas)
        let d = source.dimensions.scaled(to: .mp24)
        return try autoreleasepool {
            var storage: MappedPixels?
            _ = try render(source, size: .mp24, settings: settings, canvas: true) { scene, look, area in
                if storage == nil { storage = try MappedPixels(d) }
                let pixels = try needed(storage)
                TileIO.read(stage == .sceneLinear ? scene : look, area, d.width, pixels.address)
            }
            return try Canvas24(needed(storage), dimensions: d, orientation: source.orientation, stage: stage)
        }
    }

    struct Packed {
        let rgb10: CVPixelBuffer
        let stats: FrameStats
        let staging: Int
    }

    func pack(_ source: DNGSource, size: OutputSize, settings: RenderSettings) throws -> Packed {
        let out = source.dimensions.scaled(to: size)
        // A single root pool owns the RAW mapping, all optical levels, pack queue
        // and Metal views. Only the RGB10 surface escapes into the encoder.
        return try autoreleasepool {
            var surface: Surface?
            let stats = try render(source, size: size, settings: settings) { _, color, area in
                if surface == nil { surface = try Surface(device, library, out.width, out.height) }
                try needed(surface).consume(color, area)
            }
            let complete = try needed(surface)
            try complete.finish()
            return Packed(rgb10: complete.pixelBuffer, stats: stats, staging: complete.stagingBytes)
        }
    }

    /// Export 10-bit Display P3 HEIF without overwriting an existing destination.
    /// A rejected 48 MP request may retry once at 24 MP, from the original DNG.
    /// The decision callback runs synchronously, after releasing the rejected attempt.
    @discardableResult
    public func exportHEIF(from source: DNGSource, to url: URL, size: OutputSize,
                           settings: RenderSettings = .init(),
                           onInsufficientMemory: (MemoryAdmission) -> DowngradeDecision = { _ in .cancel })
        throws -> ExportReceipt {
        guard lock.try() else { throw EngineError.busy }
        defer { lock.unlock() }
        try settings.validate()
        let fm = FileManager.default
        let directory = url.deletingLastPathComponent()
        guard url.isFileURL, ["heic","heif"].contains(url.pathExtension.lowercased()),
              (try? directory.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
        else { throw EngineError.invalidDestination(url) }
        guard !fm.fileExists(atPath: url.path) else { throw EngineError.destinationExists(url) }

        func attempt(_ current: OutputSize) throws -> ExportReceipt {
            try memory.require(source.dimensions, current, .beforeDecode)
            return try autoreleasepool {
                let frame = try pack(source, size: current, settings: settings)
                try memory.require(source.dimensions, current, .beforeEncoding)
                let temporary = directory.appendingPathComponent(".\(UUID().uuidString).heic")
                defer { try? fm.removeItem(at: temporary) }
                try autoreleasepool {
                    try Surface.export(frame.rgb10, temporary, context: encoder, profile: display,
                                       orientation: source.orientation)
                }
                try fm.moveItem(at: temporary, to: url)
                return ExportReceipt(file: url, requested: size, delivered: current,
                    dimensions: source.outputDimensions(current), tiles: frame.stats.tiles,
                    gpuSeconds: frame.stats.gpuUnion, surfaceBytes: CVPixelBufferGetDataSize(frame.rgb10),
                    streamBytes: frame.stats.bytes, packStagingBytes: frame.staging)
            }
        }

        do {
            return try attempt(size)
        } catch EngineError.insufficientMemory(let reason) {
            let decision = onInsufficientMemory(reason)
            guard size == .mp48, decision == .retryAt24MP else {
                throw EngineError.insufficientMemory(reason)
            }
            return try attempt(.mp24)
        }
    }
}
