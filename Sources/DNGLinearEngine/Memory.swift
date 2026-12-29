import CRawNine
import Darwin
import Foundation
import ImageIO

/// Only a fresh snapshot is useful. A pass is not a guarantee against concurrent pressure.
public struct MemoryAdmission: Equatable, Sendable {
    public enum Phase: Sendable { case beforeDecode, beforeReconstruction, beforeEncoding, canvas, beforeCanvas }
    public let phase: Phase
    public let size: OutputSize
    public let availableBytes: Int
    public let requiredBytes: Int
    public var reserveBytes: Int { max(256 * 1_048_576, availableBytes / 4) }
    public var admitted: Bool { availableBytes - reserveBytes >= requiredBytes }

    /// Provisional allowance pending on-device iOS memory measurements.
    public static let provisionalEncoderBytes = 640 * 1_048_576
}

public enum DowngradeDecision: Sendable { case cancel, retryAt24MP }

struct MemoryGate {
    private static let mib = 1_048_576
    // Includes aligned backing, the three-slot input/output and packing rings,
    // 36.375 MiB of optics, LUT and dispatch metadata.
    private static let streamAllowance = 80 * mib
    private static let rawAllowance = 640 * mib
    let available: () -> Int

    init(available: @escaping () -> Int = { Int(clamping: DLAvailableBytes()) }) {
        self.available = available
    }

    func inspect(_ input: PixelSize, _ size: OutputSize, _ phase: MemoryAdmission.Phase) -> MemoryAdmission {
        let output = input.scaled(to: size)
        let source = input.pixels * 8
        let surface = output.pixels * 4 + 8 * Self.mib
        let required: Int
        switch phase {
        case .beforeDecode:
            required = max(source + Self.rawAllowance,
                           source + Self.streamAllowance + surface,
                           surface + MemoryAdmission.provisionalEncoderBytes)
        case .beforeReconstruction:
            // The RAW source is already charged against available memory.
            required = surface + Self.streamAllowance
        case .beforeEncoding:
            // Only the completed RGB10 surface is still held, already charged.
            required = MemoryAdmission.provisionalEncoderBytes
        case .beforeCanvas:
            required = output.pixels * 8 + Self.streamAllowance
        case .canvas:
            required = source + max(Self.rawAllowance, output.pixels * 8 + Self.streamAllowance)
        }
        return MemoryAdmission(phase: phase, size: size, availableBytes: max(0,available()), requiredBytes: required)
    }

    func require(_ input: PixelSize, _ size: OutputSize, _ phase: MemoryAdmission.Phase) throws {
        let result = inspect(input,size,phase)
        guard result.admitted else { throw EngineError.insufficientMemory(result) }
    }
}

/// Anonymous mapping, so the final release returns pages directly to the OS.
final class MappedPixels {
    let address: UnsafeMutableRawPointer
    let count: Int

    init(_ dimensions: PixelSize) throws {
        count = dimensions.pixels * 8
        guard count > 0,
              let base = mmap(nil, count, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0),
              base != MAP_FAILED else { throw EngineError.allocation }
        address = base
    }
    deinit {
        let result = munmap(address, count)
        assert(result == 0)
    }
}

/// One tightly packed RGBA16Float image in sensor order. No engine cache owns this object.
/// Its mapping is returned on destruction or discard, after any active synchronous borrow.
public final class Canvas24 {
    public enum Stage: Sendable {
        /// After optional optics and before the shoulder. May contain negatives and values above one.
        case sceneLinear
        /// After the shoulder and tetrahedral look, before display transfer and packing.
        case gradedLinear
    }
    public let dimensions: PixelSize
    public let orientation: CGImagePropertyOrientation
    public let stage: Stage
    public var bytesPerRow: Int { dimensions.width * 8 }
    public var isDiscarded: Bool { lock.withLock { storage == nil } }

    private let lock = NSLock()
    private var storage: MappedPixels?

    init(_ pixels: MappedPixels, dimensions: PixelSize,
         orientation: CGImagePropertyOrientation, stage: Stage) {
        self.storage = pixels
        self.dimensions = dimensions
        self.orientation = orientation
        self.stage = stage
    }

    /// The pointer must not escape the closure. A concurrent discard cannot invalidate an active borrow.
    public func withUnsafeRGBA16Float<T>(_ body: (UnsafeRawBufferPointer) throws -> T) throws -> T {
        guard let pixels = lock.withLock({ storage }) else { throw EngineError.canvasReleased }
        return try withExtendedLifetime(pixels) {
            try body(UnsafeRawBufferPointer(start: pixels.address, count: pixels.count))
        }
    }

    /// Idempotent. Optional when the last strong reference is about to go out of scope.
    public func discard() { lock.withLock { storage = nil } }
}
