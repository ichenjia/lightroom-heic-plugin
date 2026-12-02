// Realistic-size benchmark clips (iPhone-like): 4032×3024 still, 1920×1440 HEVC,
// 90 frames at 30 fps, panning texture + moving subject. SDR 8-bit and HLG 10-bit.
// Generated on demand by `make bench` (too large for the unit-test fixtures).

import AVFoundation
import CoreImage
import Foundation
import ImageIO
import UniformTypeIdentifiers

enum BenchClips {
    static func write(_ out: URL, still: (URL, [String: Any], Int, Int) -> Void, props: (String?) -> [String: Any]) {
        try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let w = 1920, h = 1440, n = 90
        let big = Clips.texture(3, w + 200, h + 120)
        let bw = w + 200
        func frame(_ i: Int) -> CVPixelBuffer {
            let ox = i * 2, oy = (i * 3) % 100
            return Clips.bgra(w, h) { x, y in
                let v = big[(y + oy) * bw + x + ox]
                let dx = x - (300 + i * 14), dy = y - 720
                if dx * dx + dy * dy < 160 * 160 { return (210, 60, 50) } // moving subject
                return (v, v, UInt8(max(0, Int(v) - 15)))
            }
        }
        let cid = "8C3D4E5F-6A7B-4C8D-9E0F-1A2B3C4D5E84"
        Clips.write(out.appendingPathComponent("IMG_B001.MOV"), ClipSpec(
            width: w, height: h, codec: .hevc, times: (0..<n).map { CMTime(value: CMTimeValue($0), timescale: 30) },
            transform: CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: CGFloat(h), ty: 0),
            stillTime: CMTime(value: 45, timescale: 30), cid: cid, frame: frame))
        still(out.appendingPathComponent("IMG_B001.HEIC"), props(cid), 3024, 4032)

        let hcid = "9D4E5F6A-7B8C-4D9E-8F0A-2B3C4D5E6F95"
        Clips.write(out.appendingPathComponent("IMG_B002.MOV"), ClipSpec(
            width: w, height: h, codec: .hevc, times: (0..<n).map { CMTime(value: CMTimeValue($0), timescale: 30) },
            stillTime: CMTime(value: 45, timescale: 30), cid: hcid, tenBitHLG: true, primaries: AVVideoColorPrimaries_ITU_R_2020,
            transfer: AVVideoTransferFunction_ITU_R_2100_HLG, matrix: AVVideoYCbCrMatrix_ITU_R_2020,
            frame: { _ in Clips.hlgFrame(w, h) }))
        still(out.appendingPathComponent("IMG_B002.HEIC"), props(hcid), 4032, 3024)
    }
}
