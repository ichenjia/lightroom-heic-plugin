// Image measurements on single-channel float planes (Accelerate / vImage).

import Accelerate
import CoreGraphics
import CoreImage
import Foundation

/// A single-channel float image, row-major, top row first.
public struct Plane {
    public var width: Int
    public var height: Int
    public var data: [Float]

    public init(width: Int, height: Int, data: [Float]) {
        precondition(data.count == width * height)
        self.width = width
        self.height = height
        self.data = data
    }

    public init(width: Int, height: Int, fill: Float = 0) {
        self.init(width: width, height: height, data: [Float](repeating: fill, count: width * height))
    }

    public subscript(x: Int, y: Int) -> Float { data[y * width + x] }

    func withBuffer<R>(_ body: (inout vImage_Buffer) -> R) -> R {
        var copy = data
        return copy.withUnsafeMutableBytes { raw in
            var buf = vImage_Buffer(data: raw.baseAddress, height: vImagePixelCount(height),
                                    width: vImagePixelCount(width), rowBytes: width * 4)
            return body(&buf)
        }
    }

    public func crop(_ r: CGRect) -> Plane {
        let x0 = max(0, min(width - 1, Int(r.minX))), y0 = max(0, min(height - 1, Int(r.minY)))
        let x1 = max(x0 + 1, min(width, Int(r.maxX.rounded(.up)))), y1 = max(y0 + 1, min(height, Int(r.maxY.rounded(.up))))
        var out = [Float](); out.reserveCapacity((x1 - x0) * (y1 - y0))
        for y in y0..<y1 { out.append(contentsOf: data[(y * width + x0)..<(y * width + x1)]) }
        return Plane(width: x1 - x0, height: y1 - y0, data: out)
    }

    /// Area-averaging resize (vImage, high quality).
    public func resized(width w: Int, height h: Int) -> Plane {
        if w == width && h == height { return self }
        var out = [Float](repeating: 0, count: w * h)
        withBuffer { src in
            out.withUnsafeMutableBytes { raw in
                var dst = vImage_Buffer(data: raw.baseAddress, height: vImagePixelCount(h), width: vImagePixelCount(w), rowBytes: w * 4)
                _ = vImageScale_PlanarF(&src, &dst, nil, vImage_Flags(kvImageHighQualityResampling))
            }
        }
        return Plane(width: w, height: h, data: out)
    }

    public func convolved(_ kernel: [Float], size: Int) -> Plane {
        var out = [Float](repeating: 0, count: data.count)
        withBuffer { src in
            out.withUnsafeMutableBytes { raw in
                var dst = vImage_Buffer(data: raw.baseAddress, height: vImagePixelCount(height), width: vImagePixelCount(width), rowBytes: width * 4)
                _ = vImageConvolve_PlanarF(&src, &dst, nil, 0, 0, kernel, UInt32(size), UInt32(size), 0, vImage_Flags(kvImageEdgeExtend))
            }
        }
        return Plane(width: width, height: height, data: out)
    }
}

public enum ImageMetrics {
    /// Renders a CGImage to Rec.709-weighted luma (0…1, on the image's encoded values).
    public static func luma(_ cg: CGImage) -> Plane {
        let w = cg.width, h = cg.height
        var rgba = [UInt8](repeating: 0, count: w * h * 4)
        let cs = CGColorSpace(name: CGColorSpace.displayP3)!
        rgba.withUnsafeMutableBytes { raw in
            let ctx = CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                space: cs, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
            ctx.interpolationQuality = .none
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        }
        var out = [Float](repeating: 0, count: w * h)
        rgba.withUnsafeBufferPointer { p in
            for i in 0..<(w * h) {
                let r = Float(p[i * 4]), g = Float(p[i * 4 + 1]), b = Float(p[i * 4 + 2])
                out[i] = (0.2126 * r + 0.7152 * g + 0.0722 * b) / 255
            }
        }
        return Plane(width: w, height: h, data: out)
    }

    /// Float RGB planes + luma from a CGImage rendered in a given colour space at
    /// 16-bit precision (used for comparisons, keeps >8-bit sources intact).
    public static func rgb16(_ cg: CGImage, colorSpace: CGColorSpace) -> (r: Plane, g: Plane, b: Plane) {
        let w = cg.width, h = cg.height
        var px = [UInt16](repeating: 0, count: w * h * 4)
        px.withUnsafeMutableBytes { raw in
            let info = CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder16Little.rawValue
            let ctx = CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 16, bytesPerRow: w * 8,
                                space: colorSpace, bitmapInfo: info)!
            ctx.interpolationQuality = .none
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        }
        var r = [Float](repeating: 0, count: w * h), g = r, b = r
        for i in 0..<(w * h) {
            r[i] = Float(px[i * 4]) / 65535
            g[i] = Float(px[i * 4 + 1]) / 65535
            b[i] = Float(px[i * 4 + 2]) / 65535
        }
        return (Plane(width: w, height: h, data: r), Plane(width: w, height: h, data: g), Plane(width: w, height: h, data: b))
    }

    static let laplacianKernel: [Float] = [0, 1, 0, 1, -4, 1, 0, 1, 0]

    /// Variance of the Laplacian: the standard focus / blur measure. Comparable
    /// between frames of the same clip (same size, same processing), not across
    /// unrelated images.
    public static func laplacianVariance(_ p: Plane) -> Double {
        guard p.width >= 3 && p.height >= 3 else { return 0 }
        let lap = p.convolved(laplacianKernel, size: 3)
        // Ignore the 1-pixel border (edge-extend artefacts).
        var inner = [Float](); inner.reserveCapacity((p.width - 2) * (p.height - 2))
        for y in 1..<(p.height - 1) { inner.append(contentsOf: lap.data[(y * p.width + 1)..<(y * p.width + p.width - 1)]) }
        var mean: Float = 0, sd: Float = 0
        vDSP_normalize(inner, 1, nil, 1, &mean, &sd, vDSP_Length(inner.count))
        return Double(sd * sd)
    }

    public static func mean(_ p: Plane) -> Double {
        var m: Float = 0
        vDSP_meanv(p.data, 1, &m, vDSP_Length(p.data.count))
        return Double(m)
    }

    /// Fractions of pixels at/near white and black.
    public static func clipping(_ p: Plane, high: Float = 0.98, low: Float = 0.02) -> (high: Double, low: Double) {
        var hi = 0, lo = 0
        for v in p.data {
            if v >= high { hi += 1 } else if v <= low { lo += 1 }
        }
        let n = Double(max(1, p.data.count))
        return (Double(hi) / n, Double(lo) / n)
    }

    /// Immerkær's fast noise estimate (σ, in 0…1 units). Rough but monotonic.
    public static func noiseSigma(_ p: Plane) -> Double {
        guard p.width >= 3 && p.height >= 3 else { return 0 }
        let k: [Float] = [1, -2, 1, -2, 4, -2, 1, -2, 1]
        let c = p.convolved(k, size: 3)
        var sum = 0.0
        for y in 1..<(p.height - 1) { for x in 1..<(p.width - 1) { sum += Double(abs(c.data[y * p.width + x])) } }
        return sum * sqrt(.pi / 2) / (6 * Double(p.width - 2) * Double(p.height - 2))
    }

    /// Noise floor: Immerkær σ measured only in the flattest 15 % of 16×16 blocks,
    /// so texture and detail (which blur removes) are not mistaken for noise.
    public static func flatNoiseSigma(_ p: Plane, block: Int = 16) -> Double {
        guard p.width >= block * 2 && p.height >= block * 2 else { return noiseSigma(p) }
        var blocks: [(grad: Double, sigma: Double)] = []
        var y = 0
        while y + block <= p.height {
            var x = 0
            while x + block <= p.width {
                let b = p.crop(CGRect(x: x, y: y, width: block, height: block))
                var g = 0.0
                for yy in 0..<block { for xx in 1..<block { g += Double(abs(b.data[yy * block + xx] - b.data[yy * block + xx - 1])) } }
                blocks.append((g, noiseSigma(b)))
                x += block
            }
            y += block
        }
        blocks.sort { $0.grad < $1.grad }
        let flat = blocks.prefix(max(1, blocks.count * 15 / 100))
        return flat.map(\.sigma).reduce(0, +) / Double(flat.count)
    }

    /// Zero-mean, unit-norm low-resolution thumbnail for perceptual similarity.
    public static func signature(_ p: Plane, width: Int = 16, height: Int = 12) -> [Float] {
        var s = p.resized(width: width, height: height).data
        var mean: Float = 0
        vDSP_meanv(s, 1, &mean, vDSP_Length(s.count))
        var neg = -mean
        vDSP_vsadd(s, 1, &neg, &s, 1, vDSP_Length(s.count))
        var norm: Float = 0
        vDSP_svesq(s, 1, &norm, vDSP_Length(s.count))
        norm = sqrt(norm)
        if norm > 1e-6 { var inv = 1 / norm; vDSP_vsmul(s, 1, &inv, &s, 1, vDSP_Length(s.count)) }
        return s.map { ($0 * 1000).rounded() / 1000 }
    }

    /// Cosine similarity of two signatures (−1…1; 1 = identical structure).
    public static func similarity(_ a: [Float], _ b: [Float]) -> Double {
        guard a.count == b.count, !a.isEmpty else { return 0 }
        var dot: Float = 0
        vDSP_dotpr(a, 1, b, 1, &dot, vDSP_Length(a.count))
        return Double(dot)
    }

    /// Mean absolute difference between two same-size planes.
    public static func meanAbsDiff(_ a: Plane, _ b: Plane) -> Double {
        guard a.data.count == b.data.count, !a.data.isEmpty else { return 0 }
        var d = [Float](repeating: 0, count: a.data.count)
        vDSP_vsub(b.data, 1, a.data, 1, &d, 1, vDSP_Length(d.count))
        var m: Float = 0
        vDSP_meamgv(d, 1, &m, vDSP_Length(d.count))
        return Double(m)
    }

    /// Global translation (pixels at `a`'s scale) that best aligns b to a, by
    /// exhaustive SAD search within ±radius. Used as a camera-shake / pan proxy.
    public static func globalShift(_ a: Plane, _ b: Plane, radius: Int = 4) -> (dx: Int, dy: Int, magnitude: Double) {
        guard a.width == b.width, a.height == b.height, a.width > 2 * radius + 4, a.height > 2 * radius + 4 else {
            return (0, 0, 0)
        }
        var best = (0, 0), bestCost = Float.infinity
        let w = a.width, h = a.height
        for dy in -radius...radius {
            for dx in -radius...radius {
                var cost: Float = 0
                for y in radius..<(h - radius) {
                    let ra = y * w, rb = (y + dy) * w + dx
                    for x in radius..<(w - radius) { cost += abs(a.data[ra + x] - b.data[rb + x]) }
                }
                if cost < bestCost { bestCost = cost; best = (dx, dy) }
            }
        }
        return (best.0, best.1, sqrt(Double(best.0 * best.0 + best.1 * best.1)))
    }

    /// Number of distinct 16-bit levels used by a plane (banding / bit-depth indicator).
    public static func distinctLevels(_ p: Plane) -> Int {
        var seen = Set<UInt16>()
        for v in p.data { seen.insert(UInt16(max(0, min(65535, (v * 65535).rounded())))) }
        return seen.count
    }
}
