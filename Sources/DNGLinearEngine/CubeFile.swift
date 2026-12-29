import Foundation

struct CubeFile {
    struct Invalid: Error, CustomStringConvertible {
        let line: Int
        let reason: String
        var description: String { "Invalid 3D cube at line \(line): \(reason)" }
    }
    let dimension: Int
    let values: [Float]
    let minimum, span: SIMD4<Float>

    init(url: URL, encodedSRGB: Bool) throws {
        let data = try Data(contentsOf:url,options:.mappedIfSafe)
        var lower = SIMD4<Float>.zero, upper = SIMD4<Float>(repeating:1)
        var rows = [Float]()
        var size = 0, count = 0
        var headers = Set<String>()
        var n = 0
        func require(_ ok: Bool,_ reason: String) throws {
            if !ok { throw Invalid(line:n,reason:reason) }
        }
        func number(_ s: Substring) throws -> Float {
            guard let v = Float(s), v.isFinite else { throw Invalid(line:n,reason:"nonfinite or malformed number") }
            return v
        }
        func parse(_ line: Substring) throws {
            let fields = line.split(whereSeparator:{ $0==" " || $0=="\t" })
            guard let key = fields.first else { return }
            switch key {
            case "TITLE","DOMAIN_MIN","DOMAIN_MAX","LUT_3D_SIZE","LUT_3D_INPUT_RANGE":
                try require(rows.isEmpty && headers.insert(String(key)).inserted,"late or duplicate header")
            default:
                try require(headers.contains("LUT_3D_SIZE") && fields.count==3 && rows.count<count,
                            "expected an RGB triple after LUT_3D_SIZE")
                for field in fields { rows.append(try number(field)) }
                return
            }
            switch key {
            case "TITLE":
                let title = line.dropFirst(key.count).drop(while:{ $0.isWhitespace })
                try require(title.count>=2 && title.first=="\"" && title.last=="\"","quoted title required")
            case "LUT_3D_SIZE":
                guard fields.count == 2, let edge = Int(fields[1]), (2...65).contains(edge) else {
                    throw Invalid(line:n, reason:"LUT_3D_SIZE must be an integer from 2 through 65")
                }
                try require(encodedSRGB || edge == 65, "linear Display P3 requires LUT_3D_SIZE 65")
                size = edge
                count = edge * edge * edge * 3
                rows.reserveCapacity(count)
            case "DOMAIN_MIN","DOMAIN_MAX":
                try require(fields.count==4 && !headers.contains("LUT_3D_INPUT_RANGE"),"bad domain")
                for i in 0..<3 {
                    let v = try number(fields[i+1])
                    if key=="DOMAIN_MIN" { lower[i]=v } else { upper[i]=v }
                }
            default:
                try require(fields.count==3 && headers.isDisjoint(with:["DOMAIN_MIN","DOMAIN_MAX"]),"bad range")
                lower = SIMD4(repeating:try number(fields[1]))
                upper = SIMD4(repeating:try number(fields[2]))
            }
        }
        // Stream individual lines from a mapping. Ignore # only outside a quoted title.
        try data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            let bytes = raw.bindMemory(to:UInt8.self)
            var first = bytes.starts(with:[0xef,0xbb,0xbf]) ? 3:0
            while first < bytes.count {
                n += 1
                var end = first, quoted = false
                while end < bytes.count && bytes[end] != 10 && bytes[end] != 13 {
                    if bytes[end]==34 { quoted.toggle() }
                    if bytes[end]==35 && !quoted { break }
                    end += 1
                }
                let s = String(decoding:bytes[first..<end],as:UTF8.self)
                try parse(s.trimmingCharacters(in:.whitespaces)[...])
                while end < bytes.count && bytes[end] != 10 && bytes[end] != 13 { end += 1 }
                if end+1 < bytes.count && bytes[end]==13 && bytes[end+1]==10 { end += 1 }
                first = end+1
            }
        }
        try require(size != 0, "missing LUT_3D_SIZE")
        try require(rows.count==count,"expected exactly \(count/3) RGB triples in red-fastest order")
        dimension = size
        lower.w = 0
        upper.w = 1
        let extent = upper-lower
        for i in 0..<3 { try require(extent[i].isFinite && extent[i]>0,"invalid domain extent") }
        values = rows
        minimum = lower
        span = extent
    }
}

extension Cube {
    static func load(_ url: URL, encodedSRGB: Bool) throws -> Cube {
        let file = try CubeFile(url:url, encodedSRGB:encodedSRGB)
        if encodedSRGB { return .sRGB(file) }
        if file.minimum == .zero && file.span == SIMD4<Float>(repeating:1) {
            return .external(file.values)
        }
        return .ranged(file)
    }
}
