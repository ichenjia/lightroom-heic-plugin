// Reproducible image-quality comparison between two renderings of the same moment
// (e.g. an Apple Photos key photo vs our extracted frame).
//
// Both images are oriented, scaled to a common working size (never upscaled past
// the smaller one), optionally aligned (identity / translation / homography —
// whichever maximises SSIM), cropped to the overlap, then measured.

import Accelerate
import CoreImage
import Foundation
import ImageIO
import Vision

public enum QualityCompare {
    public struct Loaded {
        public let image: CIImage
        public let info: [String: Any]
    }

    public static func load(_ url: URL) throws -> Loaded {
        let (_, _, props) = try openImage(url)
        guard let img = CIImage(contentsOf: url, options: [.applyOrientationProperty: true, .toneMapHDRtoSDR: true]) else {
            throw ToolError("cannot decode \(url.path)")
        }
        let (w, h) = stillDisplaySize(props)
        var info: [String: Any] = ["path": url.path, "width": w, "height": h]
        info["bitDepth"] = props[kCGImagePropertyDepth as String]
        info["colorProfile"] = props[kCGImagePropertyProfileName as String]
        return Loaded(image: atOrigin(img), info: info)
    }

    static let workSpace = CGColorSpace(name: CGColorSpace.displayP3)!

    static func render(_ img: CIImage, _ ctx: CIContext) -> CGImage {
        ctx.createCGImage(img, from: img.extent, format: .RGBA16, colorSpace: workSpace)!
    }

    static func scaled(_ img: CIImage, longEdge: CGFloat) -> CIImage {
        let s = longEdge / max(img.extent.width, img.extent.height)
        if abs(s - 1) < 1e-3 { return img }
        let out = atOrigin(img.applyingFilter("CILanczosScaleTransform", parameters: ["inputScale": s, "inputAspectRatio": 1]))
        return out.cropped(to: CGRect(x: 0, y: 0, width: floor(out.extent.width), height: floor(out.extent.height)))
    }

    // MARK: Metrics

    public static func psnr(_ a: Plane, _ b: Plane) -> Double {
        var d = [Float](repeating: 0, count: a.data.count)
        vDSP_vsub(b.data, 1, a.data, 1, &d, 1, vDSP_Length(d.count))
        var mse: Float = 0
        vDSP_measqv(d, 1, &mse, vDSP_Length(d.count))
        return mse <= 1e-12 ? 99 : 10 * log10(1 / Double(mse))
    }

    /// Mean SSIM over 8×8 windows (stride 4) on luma.
    public static func ssim(_ a: Plane, _ b: Plane) -> Double {
        let c1 = 0.0001, c2 = 0.0009, n = 64.0
        var total = 0.0, count = 0
        var y = 0
        while y + 8 <= a.height {
            var x = 0
            while x + 8 <= a.width {
                var sa = 0.0, sb = 0.0, saa = 0.0, sbb = 0.0, sab = 0.0
                for yy in y..<(y + 8) {
                    let row = yy * a.width
                    for xx in x..<(x + 8) {
                        let va = Double(a.data[row + xx]), vb = Double(b.data[row + xx])
                        sa += va; sb += vb; saa += va * va; sbb += vb * vb; sab += va * vb
                    }
                }
                let ma = sa / n, mb = sb / n
                let va = saa / n - ma * ma, vb = sbb / n - mb * mb, cov = sab / n - ma * mb
                total += ((2 * ma * mb + c1) * (2 * cov + c2)) / ((ma * ma + mb * mb + c1) * (va + vb + c2))
                count += 1
                x += 4
            }
            y += 4
        }
        return count > 0 ? total / Double(count) : 0
    }

    /// Mean CIE76 ΔE between two Display-P3-encoded RGB images (subsampled).
    public static func deltaE(_ a: (r: Plane, g: Plane, b: Plane), _ b: (r: Plane, g: Plane, b: Plane)) -> Double {
        func lin(_ v: Float) -> Double { let d = Double(v); return d <= 0.04045 ? d / 12.92 : pow((d + 0.055) / 1.055, 2.4) }
        func lab(_ r: Float, _ g: Float, _ bl: Float) -> (Double, Double, Double) {
            let R = lin(r), G = lin(g), B = lin(bl)
            // Display P3 (D65) → XYZ
            let X = 0.4866 * R + 0.2657 * G + 0.1982 * B
            let Y = 0.2290 * R + 0.6917 * G + 0.0793 * B
            let Z = 0.0000 * R + 0.0451 * G + 1.0439 * B
            func f(_ t: Double) -> Double { t > 0.008856 ? cbrt(t) : 7.787 * t + 16 / 116 }
            let fx = f(X / 0.95047), fy = f(Y), fz = f(Z / 1.08883)
            return (116 * fy - 16, 500 * (fx - fy), 200 * (fy - fz))
        }
        var sum = 0.0, n = 0
        var i = 0
        while i < a.r.data.count {
            let p = lab(a.r.data[i], a.g.data[i], a.b.data[i]), q = lab(b.r.data[i], b.g.data[i], b.b.data[i])
            sum += sqrt(pow(p.0 - q.0, 2) + pow(p.1 - q.1, 2) + pow(p.2 - q.2, 2))
            n += 1
            i += 7
        }
        return n > 0 ? sum / Double(n) : 0
    }

    /// Radially averaged power spectrum of the central square crop (Hann window).
    /// Returns band power fractions (cycles/pixel) and a 16-bin profile.
    /// Interpolated (upscaled) images lack energy above their source Nyquist;
    /// sharpened images show boosted mid-high bands; noise inflates the top band.
    public static func spectrum(_ p: Plane) -> [String: Any] {
        var n = 1
        while n * 2 <= min(p.width, p.height, 1024) { n *= 2 }
        guard n >= 32 else { return [:] }
        let log2n = vDSP_Length(log2(Double(n)))
        let crop = p.crop(CGRect(x: (p.width - n) / 2, y: (p.height - n) / 2, width: n, height: n))
        var re = [Float](repeating: 0, count: n * n), im = [Float](repeating: 0, count: n * n)
        var mean: Float = 0
        vDSP_meanv(crop.data, 1, &mean, vDSP_Length(n * n))
        for y in 0..<n {
            let wy = 0.5 - 0.5 * cos(2 * Float.pi * Float(y) / Float(n - 1))
            for x in 0..<n {
                let wx = 0.5 - 0.5 * cos(2 * Float.pi * Float(x) / Float(n - 1))
                re[y * n + x] = (crop.data[y * n + x] - mean) * wx * wy
            }
        }
        guard let setup = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2)) else { return [:] }
        defer { vDSP_destroy_fftsetup(setup) }
        re.withUnsafeMutableBufferPointer { rp in
            im.withUnsafeMutableBufferPointer { ip in
                var split = DSPSplitComplex(realp: rp.baseAddress!, imagp: ip.baseAddress!)
                vDSP_fft2d_zip(setup, &split, 1, 0, log2n, log2n, FFTDirection(kFFTDirection_Forward))
            }
        }
        let bins = 16
        var profile = [Double](repeating: 0, count: bins), counts = [Int](repeating: 0, count: bins)
        var bands = [0.0, 0.0, 0.0, 0.0] // [1/32,1/16) [1/16,1/8) [1/8,1/4) [1/4,1/2]
        for v in 0..<n {
            let fv = Double(v <= n / 2 ? v : v - n) / Double(n)
            for u in 0..<n {
                let fu = Double(u <= n / 2 ? u : u - n) / Double(n)
                let f = sqrt(fu * fu + fv * fv)
                guard f <= 0.5 else { continue }
                let pw = Double(re[v * n + u] * re[v * n + u] + im[v * n + u] * im[v * n + u])
                let b = min(bins - 1, Int(f / 0.5 * Double(bins)))
                profile[b] += pw; counts[b] += 1
                if f >= 1.0 / 32 {
                    let k = f < 1.0 / 16 ? 0 : f < 1.0 / 8 ? 1 : f < 1.0 / 4 ? 2 : 3
                    bands[k] += pw
                }
            }
        }
        let total = max(1e-20, bands.reduce(0, +))
        let prof = zip(profile, counts).map { $1 > 0 ? $0 / Double($1) : 0 }
        let peak = max(1e-20, prof.dropFirst().max() ?? 1)
        return [
            "cropSize": n,
            "bandFractions": ["0.031-0.0625": roundTo(bands[0] / total, 4), "0.0625-0.125": roundTo(bands[1] / total, 4),
                              "0.125-0.25": roundTo(bands[2] / total, 4), "0.25-0.5": roundTo(bands[3] / total, 4)],
            // Share of (non-DC) energy above 1/8 cycle/pixel: fine detail + noise.
            "highFrequencyFraction": roundTo((bands[2] + bands[3]) / total, 5),
            // Top band vs mid band: rises with noise / over-sharpening; unstable when
            // the mid band is nearly empty (heavy blur), so read with the fraction above.
            "highToMidRatio": roundTo(bands[3] / max(1e-20, bands[1]), 5),
            "profileDb": prof.map { roundTo(10 * log10(max($0, 1e-20) / peak), 2) },
        ]
    }

    static func planeMetrics(_ luma: Plane) -> [String: Any] {
        let clip = ImageMetrics.clipping(luma, high: 0.995, low: 0.005)
        return [
            "sharpness": roundTo(ImageMetrics.laplacianVariance(luma) * 1e4, 3),
            "noiseSigma": roundTo(ImageMetrics.noiseSigma(luma), 5),
            "clippedHighlights": roundTo(clip.high, 5), "crushedShadows": roundTo(clip.low, 5),
            "meanLuma": roundTo(ImageMetrics.mean(luma), 4),
            "distinctLumaLevels16": ImageMetrics.distinctLevels(luma),
            "spectrum": spectrum(luma),
        ]
    }

    static func lumaOf(_ rgb: (r: Plane, g: Plane, b: Plane)) -> Plane {
        var out = [Float](repeating: 0, count: rgb.r.data.count)
        for i in out.indices { out[i] = 0.2126 * rgb.r.data[i] + 0.7152 * rgb.g.data[i] + 0.0722 * rgb.b.data[i] }
        return Plane(width: rgb.r.width, height: rgb.r.height, data: out)
    }

    // MARK: Alignment

    static func align(ref: CIImage, test: CIImage, ctx: CIContext) -> (CIImage, String) {
        let refCG = render(ref, ctx), testCG = render(test, ctx)
        var candidates: [(CIImage, String)] = [(test, "none")]
        let handler = VNImageRequestHandler(cgImage: refCG, options: [:])
        let tr = VNTranslationalImageRegistrationRequest(targetedCGImage: testCG, options: [:])
        let hr = VNHomographicImageRegistrationRequest(targetedCGImage: testCG, options: [:])
        try? handler.perform([tr, hr])
        if let t = (tr.results?.first as? VNImageTranslationAlignmentObservation)?.alignmentTransform {
            candidates.append((test.transformed(by: t), "translation"))
            candidates.append((test.transformed(by: t.inverted()), "translation-inverse"))
        }
        if let h = (hr.results?.first as? VNImageHomographicAlignmentObservation)?.warpTransform {
            for (m, name) in [(h, "homography"), (h.inverse, "homography-inverse")] {
                func map(_ x: Double, _ y: Double) -> CIVector {
                    let v = m * SIMD3<Float>(Float(x), Float(y), 1)
                    return CIVector(x: CGFloat(v.x / v.z), y: CGFloat(v.y / v.z))
                }
                let w = test.extent.width, hh = test.extent.height
                let warped = test.applyingFilter("CIPerspectiveTransform", parameters: [
                    "inputTopLeft": map(0, hh), "inputTopRight": map(w, hh),
                    "inputBottomLeft": map(0, 0), "inputBottomRight": map(w, 0),
                ])
                candidates.append((warped, name))
            }
        }
        let refLuma = ImageMetrics.luma(refCG).resized(width: 256, height: max(8, 256 * refCG.height / refCG.width))
        var best = candidates[0], bestS = -2.0
        for c in candidates {
            let img = c.0.cropped(to: ref.extent)
            guard img.extent.width > 16, img.extent.height > 16 else { continue }
            let full = CIImage(color: .black).cropped(to: ref.extent)
            let cg = render(img.composited(over: full), ctx)
            let l = ImageMetrics.luma(cg).resized(width: refLuma.width, height: refLuma.height)
            let s = ssim(refLuma, l)
            if ProcessInfo.processInfo.environment["HEICTOOL_DEBUG"] != nil { FileHandle.standardError.write(Data("align \(c.1) ssim=\(s) extent=\(c.0.extent)\n".utf8)) }
            if s > bestS { bestS = s; best = c }
        }
        return best
    }

    // MARK: Entry point

    public static func compare(ref refURL: URL, test testURL: URL, align doAlign: Bool, maxWorkDimension: CGFloat = 2048) throws -> [String: Any] {
        let ctx = CIContext(options: [.workingFormat: CIFormat.RGBAh, .cacheIntermediates: false])
        let a = try load(refURL), b = try load(testURL)
        let longA = max(a.image.extent.width, a.image.extent.height)
        let longB = max(b.image.extent.width, b.image.extent.height)
        let work = min(longA, longB, maxWorkDimension)
        let ref = scaled(a.image, longEdge: work)
        var test = scaled(b.image, longEdge: work * max(b.image.extent.width, b.image.extent.height)
            / max(b.image.extent.width, b.image.extent.height))
        var alignment = "none"
        if doAlign { (test, alignment) = align(ref: ref, test: test, ctx: ctx) }

        // Overlap, minus a 4 % border to drop warp edges.
        var overlap = ref.extent.intersection(test.extent)
        overlap = overlap.insetBy(dx: overlap.width * 0.04, dy: overlap.height * 0.04).integral
        guard overlap.width >= 32, overlap.height >= 32 else { throw ToolError("images do not overlap after alignment") }
        let refCG = render(ref.cropped(to: overlap), ctx)
        let testCG = render(test.cropped(to: overlap), ctx)
        let ra = ImageMetrics.rgb16(refCG, colorSpace: workSpace), tb = ImageMetrics.rgb16(testCG, colorSpace: workSpace)
        let la = lumaOf(ra), lb = lumaOf(tb)

        return [
            "reference": a.info, "test": b.info,
            "workingSize": [Int(overlap.width), Int(overlap.height)],
            "alignment": alignment,
            "psnr": roundTo(psnr(la, lb), 3),
            "ssim": roundTo(ssim(la, lb), 5),
            "meanDeltaE76": roundTo(deltaE(ra, tb), 3),
            "referenceMetrics": planeMetrics(la),
            "testMetrics": planeMetrics(lb),
            "note": "Metrics are computed at the common working size after alignment; "
                + "spectrum bands are in cycles/pixel of that working size.",
        ]
    }

    /// Native-resolution measurements of a single image (no reference).
    public static func measure(_ url: URL) throws -> [String: Any] {
        let ctx = CIContext(options: [.workingFormat: CIFormat.RGBAh, .cacheIntermediates: false])
        let a = try load(url)
        let cg = render(a.image, ctx)
        var out = a.info
        out["metrics"] = planeMetrics(lumaOf(ImageMetrics.rgb16(cg, colorSpace: workSpace)))
        out["headroom"] = headroom(url)
        return out
    }

    /// Highlight headroom: renders the image (no tone mapping) into extended linear
    /// Display P3 and reports how much of it exceeds SDR white (1.0).
    public static func headroom(_ url: URL) -> [String: Any] {
        guard let img = CIImage(contentsOf: url, options: [.applyOrientationProperty: true]) else { return [:] }
        let ctx = CIContext(options: [.workingFormat: CIFormat.RGBAf, .cacheIntermediates: false])
        let w = Int(img.extent.width), h = Int(img.extent.height)
        var buf = [Float](repeating: 0, count: w * h * 4)
        ctx.render(img, toBitmap: &buf, rowBytes: w * 16, bounds: img.extent, format: .RGBAf,
                   colorSpace: CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3))
        var maxV: Float = 0, above = 0
        for i in stride(from: 0, to: buf.count, by: 4) {
            let m = max(buf[i], buf[i + 1], buf[i + 2])
            if m.isFinite { maxV = max(maxV, m); if m > 1.001 { above += 1 } }
        }
        return ["maxLinear": roundTo(Double(maxV), 4), "fractionAboveSDRWhite": roundTo(Double(above) / Double(max(1, w * h)), 5)]
    }
}
