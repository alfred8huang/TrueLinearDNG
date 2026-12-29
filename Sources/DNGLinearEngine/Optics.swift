import Foundation
import Metal

/// Linear-light gains in the closed interval 0...1. All zeros bypass optics.
public struct Optics: Equatable, Sendable {
    public let diffusion, glow, halation: Float
    public init(diffusion: Float, glow: Float, halation: Float) {
        self.diffusion = diffusion
        self.glow = glow
        self.halation = halation
    }
    public static let off = Optics(diffusion: 0, glow: 0, halation: 0)
    public static let medium = Optics(diffusion: 0.12, glow: 0.25, halation: 0.10)
}

// Reuse the frame's input ring for an independent source pass. No full-sized
// source texture and no output-sized optical scratch are required.
final class OpticalStage {
    private let seed, diffuse, reduce, scatter, compose: MTLComputePipelineState
    private let fine, soft, glow, halo: MTLTexture
    private let w,h: Int
    private let scale: SIMD2<Float>
    private let amount: SIMD4<Float>
    private let gaussian: [Float]
    let bytes: Int

    init(device: MTLDevice,library: MTLLibrary,settings: Optics,w: Int,h: Int,W: Int,H: Int) throws {
        let gains = [settings.diffusion,settings.glow,settings.halation]
        guard gains.allSatisfy({ $0.isFinite && (0...1).contains($0) }) else { throw Failure.invalidInput }
        self.w = w
        self.h = h
        scale = SIMD2(Float(w)/Float(W),Float(h)/Float(H))
        amount = SIMD4(settings.diffusion,settings.glow,settings.halation,0)
        let weights = (0...8).map { exp(-Float($0*$0)/18) }
        let mass = 2*weights.reduce(0,+)-weights[0]
        gaussian = weights.map { $0/mass }
        func state(_ name: String) throws -> MTLComputePipelineState {
            try device.makeComputePipelineState(function:needed(library.makeFunction(name:name)))
        }
        seed = try state("seedOptics")
        diffuse = try state("diffuse")
        reduce = try state("reduceHalo")
        scatter = try state("scatter")
        compose = try state("composeOptics")
        func surface(_ factor: Int,_ format: MTLPixelFormat = .rgba16Float) throws -> MTLTexture {
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat:format,width:(w+factor-1)/factor,
                                                              height:(h+factor-1)/factor,mipmapped:false)
            d.storageMode = .private
            d.usage = [.shaderRead,.shaderWrite]
            return try needed(device.makeTexture(descriptor:d))
        }
        fine = try surface(2)
        soft = try surface(4)
        glow = try surface(4)
        halo = try surface(8,.r16Float)
        bytes = [fine,soft,glow,halo].reduce(0) { $0+$1.allocatedSize }
    }

    private func encode(_ cmd: MTLCommandBuffer,_ state: MTLComputePipelineState,_ textures: [MTLTexture],
                        _ width: Int,_ height: Int,_ bind: (MTLComputeCommandEncoder)->Void = { _ in }) throws {
        let e = try needed(cmd.makeComputeCommandEncoder())
        e.setComputePipelineState(state)
        for (i,t) in textures.enumerated() { e.setTexture(t,index:i) }
        bind(e)
        e.dispatchThreads(MTLSizeMake(width,height,1),threadsPerThreadgroup:MTLSizeMake(8,8,1))
        e.endEncoding()
    }

    func prepare(queue: MTLCommandQueue, inputs: [MTLTexture], load: Pipeline.Load,
                 stats: inout FrameStats) throws {
        let tw = inputs[0].width/4*4, th = inputs[0].height/4*4
        var pending = [MTLCommandBuffer?](repeating:nil,count:inputs.count)
        defer { for case let cmd? in pending { cmd.waitUntilCompleted() } }
        var i = 0
        for y in stride(from:0,to:h,by:th) {
            for x in stride(from:0,to:w,by:tw) {
                try autoreleasepool {
                    let j = i%inputs.count
                    if let cmd = pending[j] {
                        try stats.retire(cmd,optical:true)
                        pending[j] = nil
                    }
                    let dx = min(tw,w-x), dy = min(th,h-y)
                    try load(inputs[j],MTLRegionMake2D(x,y,dx,dy))
                    let cmd = try needed(queue.makeCommandBuffer())
                    try encode(cmd,seed,[inputs[j],fine,glow],(dx+3)/4,(dy+3)/4) { e in
                        var rect = SIMD4(UInt32(x),UInt32(y),UInt32(dx),UInt32(dy))
                        e.setBytes(&rect,length:16,index:0)
                    }
                    cmd.commit()
                    pending[j] = cmd
                    i += 1
                }
            }
        }
        for j in pending.indices {
            if let cmd = pending[j] { try stats.retire(cmd,optical:true); pending[j] = nil }
        }
        let cmd = try needed(queue.makeCommandBuffer())
        try encode(cmd,diffuse,[fine,soft],soft.width,soft.height)
        try encode(cmd,reduce,[glow,halo],halo.width,halo.height)
        for image in [glow,halo] {
            for pass in 0...1 {
                let textures = pass==0 ? [image,fine] : [fine,image]
                try encode(cmd,scatter,textures,image.width,image.height) { e in
                    var args = SIMD4(Int32(image.width),Int32(image.height),Int32(1-pass),Int32(pass))
                    e.setBytes(&args,length:16,index:0)
                    e.setBytes(gaussian,length:gaussian.count*4,index:1)
                }
            }
        }
        cmd.commit()
        try stats.retire(cmd,optical:true)
    }

    func apply(_ cmd: MTLCommandBuffer,_ linear: MTLTexture,_ area: MTLRegion) throws {
        try encode(cmd,compose,[linear,soft,glow,halo],area.size.width,area.size.height) { e in
            var origin = SIMD2(UInt32(area.origin.x),UInt32(area.origin.y))
            var ratio = scale, intensity = amount
            e.setBytes(&origin,length:8,index:0)
            e.setBytes(&ratio,length:8,index:1)
            e.setBytes(&intensity,length:16,index:2)
        }
    }
}
