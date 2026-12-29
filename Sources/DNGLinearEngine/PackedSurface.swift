import CoreImage
import CoreVideo
import ImageIO
import Foundation
import Metal

private let quality = 0.95

final class Surface {
    let pixelBuffer: CVPixelBuffer
    let view: CVMetalTexture
    let texture: MTLTexture
    private let cache: CVMetalTextureCache
    private let pack: MTLComputePipelineState
    private let queue: MTLCommandQueue
    private var ring = [MTLTexture]()
    private var pending = [MTLCommandBuffer?](repeating:nil,count:3)
    private var cursor = 0
    private var rows = 0, column = 0
    var stagingBytes: Int { ring.reduce(0) { $0+($1.buffer?.allocatedSize ?? 0) } }

    init(_ device: MTLDevice,_ lib: MTLLibrary,_ width: Int,_ height: Int) throws {
        queue = try needed(device.makeCommandQueue())
        pack = try device.makeComputePipelineState(function:needed(lib.makeFunction(name:"packP3")))
        var buffer: CVPixelBuffer?
        let attrs: [CFString:Any] = [kCVPixelBufferIOSurfacePropertiesKey:[:] as [String:Any],
                                      kCVPixelBufferMetalCompatibilityKey:true]
        guard CVPixelBufferCreate(nil,width,height,kCVPixelFormatType_ARGB2101010LEPacked,
                                  attrs as CFDictionary,&buffer)==kCVReturnSuccess else { throw Failure.allocation }
        pixelBuffer = try needed(buffer)
        var c: CVMetalTextureCache?
        guard CVMetalTextureCacheCreate(nil,nil,device,nil,&c)==kCVReturnSuccess else { throw Failure.allocation }
        cache = try needed(c)
        var v: CVMetalTexture?
        let usage = [kCVMetalTextureUsage:MTLTextureUsage.shaderWrite.rawValue] as CFDictionary
        let result = CVMetalTextureCacheCreateTextureFromImage(nil,cache,pixelBuffer,usage,
                                                                .bgr10a2Unorm,width,height,0,&v)
        guard result == kCVReturnSuccess else {
            throw Failure.unavailable
        }
        view = try needed(v)
        texture = try needed(CVMetalTextureGetTexture(view))
        guard texture.pixelFormat == .bgr10a2Unorm else { throw Failure.invalidInput }
    }

    private func retire(_ index: Int) throws {
        guard let cmd = pending[index] else { return }
        if cmd.status != .completed { cmd.waitUntilCompleted() }
        pending[index] = nil
        if let error = cmd.error { throw error }
        guard cmd.status == .completed else { throw Failure.command }
    }

    // The renderer lends a tile only during consume(). Use a small owned ring so the
    // pack queue may continue after return without reading a recycled slot.
    func consume(_ color: MTLTexture,_ area: MTLRegion) throws {
        guard area.origin.x==column,area.origin.y==rows,
              let src=color.buffer, color.pixelFormat == .rgba16Float else { throw Failure.invalidInput }
        let pitch = color.bufferBytesPerRow
        if ring.isEmpty {
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat:.rgba16Float,
                                      width:color.width,height:color.height,mipmapped:false)
            d.storageMode = .shared
            d.usage = .shaderRead
            for _ in pending.indices {
                let b = try needed(texture.device.makeBuffer(length:pitch*color.height,options:.storageModeShared))
                ring.append(try needed(b.makeTexture(descriptor:d,offset:0,bytesPerRow:pitch)))
            }
        }
        try retire(cursor)
        let tile = ring[cursor]
        guard tile.bufferBytesPerRow==pitch && tile.height==color.height else { throw Failure.invalidInput }
        memcpy(tile.buffer!.contents(),src.contents()+color.bufferOffset,pitch*area.size.height)
        let cmd = try needed(queue.makeCommandBuffer())
        let e = try needed(cmd.makeComputeCommandEncoder())
        e.setComputePipelineState(pack)
        e.setTexture(tile,index:0)
        e.setTexture(texture,index:1)
        var origin = SIMD2(UInt32(area.origin.x),UInt32(area.origin.y))
        e.setBytes(&origin,length:8,index:0)
        e.dispatchThreads(area.size,threadsPerThreadgroup:MTLSizeMake(16,8,1))
        e.endEncoding()
        cmd.commit()
        pending[cursor] = cmd
        cursor = (cursor+1)%pending.count
        column += area.size.width
        if column == texture.width { column = 0; rows += area.size.height }
    }

    // Do not let an error in a tile consumer leave pack commands in flight.
    deinit {
        for case let cmd? in pending { cmd.waitUntilCompleted() }
    }

    func finish() throws {
        for j in pending.indices { try retire(j) }
        guard rows==texture.height && column==0 else { throw Failure.invalidInput }
        rows=0
    }

    static func export(_ pixelBuffer: CVPixelBuffer,_ url: URL,context: CIContext,profile: CGColorSpace,orientation: CGImagePropertyOrientation) throws {
        guard !FileManager.default.fileExists(atPath:url.path) else { throw Failure.invalidInput }
        let src = CIImage(cvPixelBuffer:pixelBuffer,options:[.colorSpace:profile])
        let image = orientation == .up ? src : src.oriented(orientation)
        let key = CIImageRepresentationOption(rawValue:kCGImageDestinationLossyCompressionQuality as String)
        try context.writeHEIF10Representation(of:image,to:url,colorSpace:profile,options:[key:quality])
    }
}
