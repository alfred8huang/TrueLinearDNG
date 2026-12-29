import Foundation
import Metal

typealias Failure = EngineError
func needed<T>(_ value: T?) throws -> T {
    guard let value else { throw Failure.allocation }
    return value
}

// Immutable spans follow the 60-byte MSL layout. Center assignment uses integer
// division to keep tile borders independent of floating-point rounding.
private struct Axis {
    let cell: [Int]
    let buffer: MTLBuffer
    init(_ device: MTLDevice, _ n: Int, _ out: Int) throws {
        var words = [UInt32](repeating: 0, count: (n+1)*15)
        var nodes = [Float](repeating: 0, count: n)
        var cells = [Int]()
        for d in 0..<out {
            let num = (2*d+1)*n-out, den = 2*out
            let c = num < 0 ? -1 : num/den
            cells.append(c)
            let i = (c+1)*15, j = Int(words[i+1])
            guard j < 2 else { throw Failure.invalidInput }
            if j == 0 { words[i] = UInt32(d) }
            words[i+1] += 1
            let f = Float(num-c*den)/Float(den), width = Float(n)/Float(out)
            words[i+2+j] = f.bitPattern
            let radius = max(0,width*0.5-min(f,1-f))
            let delta = radius*radius*(0.5/width)
            let area = Float(min(n,max(0,(d+1)*n-(c+1)*out)))/Float(n)
            let basis: [Float] = [1-f,f,f<0.5 ? delta:0,f>0.5 ? delta:0,area]
            for k in 0..<5 { words[i+5+j*5+k] = basis[k].bitPattern }
            if delta > 0 { nodes[c+(f>0.5 ? 1:0)] += delta }
        }
        for i in 0..<(n-1) { words[(i+1)*15+4] = (nodes[i]-nodes[i+1]).bitPattern }
        cell = cells
        buffer = try needed(device.makeBuffer(bytes: words,length: words.count*4,options: .storageModeShared))
    }
}

enum Cube {
    case identity, external([Float]), ranged(CubeFile), sRGB(CubeFile)
    func entries() throws -> [Float] {
        if case .ranged(let file) = self { return file.values }
        if case .sRGB(let file) = self { return file.values }
        if case .external(let data) = self {
            guard data.count == 65*65*65*3, data.allSatisfy({$0.isFinite}) else { throw Failure.invalidInput }
            return data
        }
        var data = [Float]()
        data.reserveCapacity(65*65*65*3)
        for b in 0...64 { for g in 0...64 { for r in 0...64 {
            let v = SIMD3<Float>(Float(r),Float(g),Float(b))/64
            data.append(contentsOf: [v.x,v.y,v.z])
        }}}
        return data
    }
}

struct FrameStats {
    var tiles = 0
    let bytes: Int
    var gpuUnion = 0.0
    private var intervals = [(Double,Double)]()

    init(bytes: Int) { self.bytes = bytes }

    mutating func retire(_ cmd: MTLCommandBuffer,optical: Bool = false) throws {
        if cmd.status != .completed { cmd.waitUntilCompleted() }
        if let error = cmd.error { throw error }
        guard cmd.status == .completed else { throw Failure.command }
        let a = cmd.gpuStartTime, b = cmd.gpuEndTime
        intervals.append((a,b))
        if !optical { tiles += 1 }
    }

    // Different command buffers may overlap even on a single queue.
    fileprivate mutating func summarize() {
        intervals.sort { $0.0 < $1.0 }
        guard let first = intervals.first else { return }
        var end = first.0
        for (a,b) in intervals {
            gpuUnion += max(0,b-max(a,end))
            end = max(end,b)
        }
        intervals.removeAll()
    }
}

final class Pipeline {
    let device: MTLDevice
    private let library: MTLLibrary
    private let queue: MTLCommandQueue
    private let reconstruct, finish: MTLComputePipelineState
    init(device: MTLDevice, library: MTLLibrary) throws {
        self.device = device
        self.library = library
        queue = try needed(device.makeCommandQueue())
        func state(_ name: String) throws -> MTLComputePipelineState {
            try device.makeComputePipelineState(function: needed(library.makeFunction(name: name)))
        }
        reconstruct = try state("reconstruct")
        finish = try state("finish")
    }

    typealias Load = (MTLTexture, MTLRegion) throws -> Void
    typealias Consume = (MTLTexture, MTLTexture, MTLRegion) throws -> Void

    func prepare(input: PixelSize, size: OutputSize, settings: RenderSettings) throws -> Stream {
        try Stream(self, input, size, settings)
    }

    final class Stream {
        private struct Tile {
            let source, target: MTLRegion
            let grid: MTLSize
            let parameters: [Int32]
        }
        private struct Slot {
            let input, linear, color: MTLTexture
            // Keep the frozen kernel's unused diagnostic binding at one texel.
            let placeholder: MTLTexture
        }
        private let pipe: Pipeline
        private let xs, ys: MTLBuffer
        private let lut: MTLBuffer
        private let domain: [SIMD4<Float>]
        private let finish: MTLComputePipelineState
        private let optical: OpticalStage?
        private let plan: [Tile]
        private let slots: [Slot]
        private let bytes: Int
        private let lock = NSLock()

        fileprivate init(_ pipe: Pipeline, _ input: PixelSize, _ size: OutputSize,
                         _ settings: RenderSettings) throws {
            self.pipe = pipe
            let w = input.width, h = input.height
            let output = input.scaled(to: size)
            let W = output.width, H = output.height
            let cube = settings.lut.table, optics = settings.optics
            let device = pipe.device
            let ax = try Axis(device,w,W), ay = try Axis(device,h,H)
            xs = ax.buffer
            ys = ay.buffer
            let tw = min(W,576), th = min(H,320)
            var tiles = [Tile]()
            for y in stride(from: 0,to: H,by: th) {
                for x in stride(from: 0,to: W,by: tw) {
                    let x1 = min(x+tw,W), y1 = min(y+th,H)
                    let left = max(0,x*w/W-24), top = max(0,y*h/H-24)
                    let right = min(w,(x1*w+W-1)/W+24), bottom = min(h,(y1*h+H-1)/H+24)
                    let cx = ax.cell[x], cy = ay.cell[y]
                    tiles.append(Tile(source:MTLRegionMake2D(left,top,right-left,bottom-top),
                        target:MTLRegionMake2D(x,y,x1-x,y1-y),
                        grid:MTLSizeMake(ax.cell[x1-1]-cx+1,ay.cell[y1-1]-cy+1,1),
                        parameters:[w,h,left,top,cx,cy,x,y,x1-x,y1-y,settings.mild ? 1:0,0].map(Int32.init)))
                }
            }
            plan = tiles
            let entries = try cube.entries()
            lut = try needed(device.makeBuffer(bytes:entries,length:entries.count*4,options:.storageModeShared))
            switch cube {
            case .sRGB(let file):
                // float4[2] shared with finishSRGB. The fourth minimum component is the edge.
                var lower = file.minimum
                lower.w = Float(file.dimension)
                domain = [lower, file.span]
                let f = try needed(pipe.library.makeFunction(name:"finishSRGB"))
                finish = try device.makeComputePipelineState(function:f)
            case .ranged(let file):
                domain = [file.minimum,file.span]
                let f = try needed(pipe.library.makeFunction(name:"finishDomain"))
                finish = try device.makeComputePipelineState(function:f)
            default:
                domain = []
                finish = pipe.finish
            }
            optical = try optics == .off ? nil : OpticalStage(device:device,library:pipe.library,
                                                              settings:optics,w:w,h:h,W:W,H:H)
            var total = xs.allocatedSize + ys.allocatedSize + lut.allocatedSize
            func texture(_ width: Int,_ height: Int) throws -> MTLTexture {
                let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat:.rgba16Float,
                            width:width,height:height,mipmapped:false)
                d.usage = [.shaderRead,.shaderWrite]
                d.storageMode = .shared
                if width*height == 1 {
                    let t = try needed(device.makeTexture(descriptor:d))
                    total += t.allocatedSize
                    return t
                }
                let alignment = device.minimumLinearTextureAlignment(for:.rgba16Float)
                let pitch = (width*8+alignment-1)/alignment*alignment
                let b = try needed(device.makeBuffer(length:pitch*height,options:.storageModeShared))
                total += b.allocatedSize // the texture is a view, not a second allocation
                return try needed(b.makeTexture(descriptor:d,offset:0,bytesPerRow:pitch))
            }
            let iw = tiles.map { $0.source.size.width }.max()!
            let ih = tiles.map { $0.source.size.height }.max()!
            var ring = [Slot]()
            for _ in 0..<min(3,tiles.count) {
                ring.append(Slot(input:try texture(iw,ih),linear:try texture(tw,th),
                                 color:try texture(tw,th),placeholder:try texture(1,1)))
            }
            slots = ring
            bytes = total + (optical?.bytes ?? 0)
        }

        private func submit(_ tile: Tile,_ slot: Slot) throws -> MTLCommandBuffer {
            let cmd = try needed(pipe.queue.makeCommandBuffer())
            func dispatch(_ state: MTLComputePipelineState,_ grid: MTLSize,
                          _ bind: (MTLComputeCommandEncoder)->Void) throws {
                let e = try needed(cmd.makeComputeCommandEncoder())
                e.setComputePipelineState(state)
                bind(e)
                e.dispatchThreads(grid,threadsPerThreadgroup:MTLSizeMake(8,8,1))
                e.endEncoding()
            }
            try dispatch(pipe.reconstruct,tile.grid) { e in
                e.setTexture(slot.input,index:0)
                e.setTexture(slot.linear,index:1)
                e.setTexture(slot.placeholder,index:2)
                e.setBytes(tile.parameters,length:tile.parameters.count*4,index:0)
                e.setBuffer(xs,offset:0,index:1)
                e.setBuffer(ys,offset:0,index:2)
            }
            try optical?.apply(cmd,slot.linear,tile.target)
            try dispatch(finish,tile.target.size) { e in
                e.setTexture(slot.linear,index:0)
                e.setTexture(slot.color,index:1)
                e.setBuffer(lut,offset:0,index:0)
                if !domain.isEmpty { e.setBytes(domain,length:32,index:1) }
            }
            cmd.commit()
            return cmd
        }

        // Both callbacks stay on the caller thread and borrow their textures only
        // until return. Next upload may precede previous consume; do not alias I/O.
        func run(load: Load, consume: Consume) throws -> FrameStats {
            guard lock.try() else { throw Failure.invalidInput }
            defer { lock.unlock() }
            var stats = FrameStats(bytes:bytes)
            if let optical {
                try optical.prepare(queue:pipe.queue,inputs:slots.map { $0.input },load:load,stats:&stats)
            }
            var pending = [MTLCommandBuffer?](repeating:nil,count:slots.count)
            // Even a throwing callback must leave the stream safe for immediate reuse.
            defer { for case let cmd? in pending { cmd.waitUntilCompleted() } }
            for i in 0..<(plan.count+slots.count) {
                try autoreleasepool {
                    let j = i % slots.count, slot = slots[j]
                    if let cmd = pending[j] {
                        try stats.retire(cmd)
                        pending[j] = nil
                        try consume(slot.linear,slot.color,plan[i-slots.count].target)
                    }
                    if i < plan.count {
                        try load(slot.input,plan[i].source)
                        pending[j] = try submit(plan[i],slot)
                    }
                }
            }
            stats.summarize()
            return stats
        }
    }
}

// Shared, row-linear views eliminate texture swizzling and staging allocations.
enum TileIO {
    // The caller owns both non-overlapping ranges until concurrentPerform
    // returns. Each iteration writes a disjoint band and neither pointer escapes.
    private struct Copy: @unchecked Sendable {
        let dst: UnsafeMutableRawPointer
        let src: UnsafeRawPointer
        let dstPitch, srcPitch, rowBytes, height: Int

        func run() {
            @Sendable func band(_ first: Int,_ end: Int) {
                for y in first..<end {
                    memcpy(dst+y*dstPitch,src+y*srcPitch,rowBytes)
                }
            }
            if rowBytes*height < 384*1024 {
                band(0,height)
            } else {
                DispatchQueue.concurrentPerform(iterations:2) { i in
                    band(i*height/2,(i+1)*height/2)
                }
            }
        }
    }

    static func upload(_ src: UnsafeRawPointer,_ width: Int,_ tex: MTLTexture,_ r: MTLRegion) {
        let start = src + 8*(r.origin.y*width+r.origin.x)
        if let b = tex.buffer {
            let dst = b.contents()+tex.bufferOffset, pitch = tex.bufferBytesPerRow
            Copy(dst:dst,src:start,dstPitch:pitch,srcPitch:width*8,
                 rowBytes:r.size.width*8,height:r.size.height).run()
        } else {
            tex.replace(region:MTLRegion(origin:MTLOriginMake(0,0,0),size:r.size),mipmapLevel:0,
                        withBytes:start,bytesPerRow:width*8)
        }
    }

    static func read(_ tex: MTLTexture,_ r: MTLRegion,_ width: Int,_ dst: UnsafeMutableRawPointer) {
        let start = dst + 8*(r.origin.y*width+r.origin.x)
        if let b = tex.buffer {
            let src = b.contents()+tex.bufferOffset, pitch = tex.bufferBytesPerRow
            Copy(dst:start,src:src,dstPitch:width*8,srcPitch:pitch,
                 rowBytes:r.size.width*8,height:r.size.height).run()
        } else {
            tex.getBytes(start,bytesPerRow:width*8,
                         from:MTLRegion(origin:MTLOriginMake(0,0,0),size:r.size),mipmapLevel:0)
        }
    }
}
