// Experiment: AVAssetImageGenerator vs AVAssetReader (our LiveVideo) for
// Live Photo frame extraction — frame accuracy, output depth/colour, latency.
//
//   build/generator-vs-reader <fixtures-dir> <bench-clip-prefix>   → JSON on stdout

import AVFoundation
import CoreImage
import Foundation

@main
struct GeneratorVsReader {
    /// Reads the fixtures' 6-bit frame-index blocks from an upright, unrotated frame.
    static func blockNumber(_ cg: CGImage) -> Int {
        let w = cg.width, h = cg.height
        var px = [UInt8](repeating: 0, count: w * h * 4)
        px.withUnsafeMutableBytes { raw in
            let ctx = CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        }
        var n = 0
        for b in 0..<6 {
            let x = 76 + 32 * b, y = 120
            let i = (y * w + x) * 4
            if Int(px[i]) + Int(px[i + 1]) + Int(px[i + 2]) > 3 * 128 { n |= 1 << b }
        }
        return n
    }

    static func generator(_ asset: AVAsset, zeroTolerance: Bool, matchSource: Bool) -> AVAssetImageGenerator {
        let g = AVAssetImageGenerator(asset: asset)
        g.appliesPreferredTrackTransform = true
        if zeroTolerance {
            g.requestedTimeToleranceBefore = .zero
            g.requestedTimeToleranceAfter = .zero
        }
        if matchSource, #available(macOS 15.0, *) { g.dynamicRangePolicy = .matchSource }
        return g
    }

    static func main() async throws {
        let fixtures = URL(fileURLWithPath: CommandLine.arguments[1])
        let bench = CommandLine.arguments.count > 2 ? CommandLine.arguments[2] : nil
        var report: [String: Any] = [:]

        // 1. Frame accuracy on the variable-frame-rate fixture.
        let vfrURL = fixtures.appendingPathComponent("vfr.MOV")
        let video = try await LiveVideo.open(vfrURL)
        let renderer = FrameRenderer()
        var acc: [String: Any] = ["frames": video.frameCount]
        for (name, zero) in [("generatorZeroTolerance", true), ("generatorDefaultTolerance", false)] {
            let g = generator(video.asset, zeroTolerance: zero, matchSource: false)
            var correct = 0
            for (i, t) in video.timestamps.enumerated() {
                if let cg = try? g.copyCGImage(at: t, actualTime: nil), blockNumber(cg) == i { correct += 1 }
            }
            acc[name] = correct
        }
        var readerCorrect = 0
        for i in 0..<video.frameCount {
            let pb = try video.decodeFrame(i)
            if let cg = renderer.preview(pb, video: video.format, maxDimension: nil), blockNumber(cg) == i { readerCorrect += 1 }
        }
        acc["readerSeek"] = readerCorrect
        report["frameAccuracyVFR"] = acc

        // 2. Output depth / colour for 10-bit HLG.
        let hdr = try await LiveVideo.open(fixtures.appendingPathComponent("hdr.MOV"))
        var depth: [String: Any] = [:]
        for (name, match) in [("generatorDefault", false), ("generatorMatchSource", true)] {
            let g = generator(hdr.asset, zeroTolerance: true, matchSource: match)
            if let cg = try? g.copyCGImage(at: hdr.timestamps[hdr.keyIndex], actualTime: nil) {
                depth[name] = ["bitsPerComponent": cg.bitsPerComponent, "colorSpace": (cg.colorSpace?.name as String?) ?? "?"]
            }
        }
        let pb = try hdr.decodeFrame(hdr.keyIndex)
        depth["readerNativeBuffer"] = ["pixelFormat": fourCC(CVPixelBufferGetPixelFormatType(pb)),
                                       "bitsPerComponent": hdr.format.bitsPerComponent]
        if #unavailable(macOS 15.0) { depth["note"] = "dynamicRangePolicy requires macOS 15" }
        report["hdrOutput"] = depth

        // 3. Latency on an iPhone-size clip.
        if let bench {
            let v = try await LiveVideo.open(URL(fileURLWithPath: bench + ".MOV"))
            var rng = SystemRandomNumberGenerator()
            let picks = (0..<20).map { _ in Int.random(in: 0..<v.frameCount, using: &rng) }
            let g = generator(v.asset, zeroTolerance: true, matchSource: false)
            var gt: [Double] = [], rt: [Double] = []
            for i in picks {
                var t0 = monotonicSeconds()
                _ = try? g.copyCGImage(at: v.timestamps[i], actualTime: nil)
                gt.append((monotonicSeconds() - t0) * 1000)
                t0 = monotonicSeconds()
                let pb = try v.decodeFrame(i)
                _ = renderer.preview(pb, video: v.format, maxDimension: nil)
                rt.append((monotonicSeconds() - t0) * 1000)
            }
            gt.sort(); rt.sort()
            report["latencyMs"] = ["clip": "\(v.format.displayWidth)x\(v.format.displayHeight) \(v.format.codec)",
                                   "generatorMedian": roundTo(gt[10], 2), "generatorP95": roundTo(gt[18], 2),
                                   "readerMedian": roundTo(rt[10], 2), "readerP95": roundTo(rt[18], 2)]
        }
        FileHandle.standardOutput.write(jsonData(report, pretty: true))
        print()
    }
}
