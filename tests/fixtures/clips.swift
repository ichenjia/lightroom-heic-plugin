// v2 fixtures: HDR, variable frame rate, orientations, ranges, colour primaries,
// analysis scenes, corrupted files and a Live Photo package.

import AVFoundation
import CoreImage
import Foundation
import ImageIO
import UniformTypeIdentifiers
import VideoToolbox

struct ClipSpec {
    var width = 320
    var height = 240
    var codec: AVVideoCodecType = .h264
    var times: [CMTime] = (0..<30).map { CMTime(value: CMTimeValue($0), timescale: 30) }
    var transform: CGAffineTransform = .identity
    var stillTime: CMTime?
    var cid: String?
    var tenBitHLG = false
    var primaries: String?
    var transfer: String?
    var matrix: String?
    var frame: (Int) -> CVPixelBuffer
}

enum Clips {
    static func makeBuffer(_ w: Int, _ h: Int, _ format: OSType) -> CVPixelBuffer {
        var pb: CVPixelBuffer?
        let attrs: [String: Any] = [kCVPixelBufferIOSurfacePropertiesKey as String: [:]]
        CVPixelBufferCreate(nil, w, h, format, attrs as CFDictionary, &pb)
        return pb!
    }

    /// BGRA frame from a per-pixel painter returning (r, g, b) in 0…255.
    static func bgra(_ w: Int, _ h: Int, _ paint: (Int, Int) -> (UInt8, UInt8, UInt8)) -> CVPixelBuffer {
        let pb = makeBuffer(w, h, kCVPixelFormatType_32BGRA)
        CVPixelBufferLockBaseAddress(pb, [])
        let base = CVPixelBufferGetBaseAddress(pb)!.assumingMemoryBound(to: UInt8.self)
        let rb = CVPixelBufferGetBytesPerRow(pb)
        for y in 0..<h {
            for x in 0..<w {
                let (r, g, b) = paint(x, y)
                let p = base + y * rb + x * 4
                p[0] = b; p[1] = g; p[2] = r; p[3] = 255
            }
        }
        CVPixelBufferUnlockBaseAddress(pb, [])
        return pb
    }

    /// Frame-index blocks (6 bits, white = 1) at stored y 100..<140, x = 64 + 32b ..< 88 + 32b,
    /// plus a red marker in the stored top-left 48×48 corner.
    static func indexed(_ index: Int, _ w: Int, _ h: Int, background: (Int, Int) -> (UInt8, UInt8, UInt8) = { _, _ in (40, 90, 40) }) -> CVPixelBuffer {
        bgra(w, h) { x, y in
            if x < 48 && y < 48 { return (255, 0, 0) }
            let bx = x - 64, bit = bx / 32
            if y >= 100 && y < 140 && bx >= 0 && bx % 32 < 24 && bit < 6 {
                let v: UInt8 = (index >> bit) & 1 == 1 ? 255 : 0
                return (v, v, v)
            }
            return background(x, y)
        }
    }

    static func write(_ url: URL, _ s: ClipSpec) {
        try? FileManager.default.removeItem(at: url)
        let writer = try! AVAssetWriter(outputURL: url, fileType: .mov)
        if let cid = s.cid {
            let item = AVMutableMetadataItem()
            item.keySpace = .quickTimeMetadata
            item.key = "com.apple.quicktime.content.identifier" as NSString
            item.value = cid as NSString
            item.dataType = "com.apple.metadata.datatype.UTF-8"
            writer.metadata = [item]
        }
        var compression: [String: Any] = [AVVideoAverageBitRateKey: 30_000_000]
        if s.tenBitHLG { compression[AVVideoProfileLevelKey] = kVTProfileLevel_HEVC_Main10_AutoLevel }
        var settings: [String: Any] = [AVVideoCodecKey: s.codec, AVVideoWidthKey: s.width, AVVideoHeightKey: s.height,
                                       AVVideoCompressionPropertiesKey: compression]
        if let p = s.primaries, let t = s.transfer, let m = s.matrix {
            settings[AVVideoColorPropertiesKey] = [AVVideoColorPrimariesKey: p, AVVideoTransferFunctionKey: t,
                                                   AVVideoYCbCrMatrixKey: m]
        }
        let video = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        video.expectsMediaDataInRealTime = false
        video.transform = s.transform
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: video, sourcePixelBufferAttributes: nil)
        writer.add(video)

        var metaAdaptor: AVAssetWriterInputMetadataAdaptor?
        if s.stillTime != nil {
            let spec: [String: Any] = [
                kCMMetadataFormatDescriptionMetadataSpecificationKey_Identifier as String: "mdta/com.apple.quicktime.still-image-time",
                kCMMetadataFormatDescriptionMetadataSpecificationKey_DataType as String: "com.apple.metadata.datatype.int8",
            ]
            var desc: CMFormatDescription?
            CMMetadataFormatDescriptionCreateWithMetadataSpecifications(
                allocator: kCFAllocatorDefault, metadataType: kCMMetadataFormatType_Boxed,
                metadataSpecifications: [spec] as CFArray, formatDescriptionOut: &desc)
            let input = AVAssetWriterInput(mediaType: .metadata, outputSettings: nil, sourceFormatHint: desc)
            writer.add(input)
            metaAdaptor = AVAssetWriterInputMetadataAdaptor(assetWriterInput: input)
        }
        precondition(writer.startWriting(), "startWriting failed: \(String(describing: writer.error))")
        writer.startSession(atSourceTime: .zero)
        if let metaAdaptor, let t = s.stillTime {
            let item = AVMutableMetadataItem()
            item.keySpace = .quickTimeMetadata
            item.key = "com.apple.quicktime.still-image-time" as NSString
            item.value = NSNumber(value: Int8(-1))
            item.dataType = "com.apple.metadata.datatype.int8"
            precondition(metaAdaptor.append(AVTimedMetadataGroup(items: [item], timeRange: CMTimeRange(start: t, duration: CMTime(value: 1, timescale: 600)))))
            metaAdaptor.assetWriterInput.markAsFinished()
        }
        for (i, t) in s.times.enumerated() {
            while !video.isReadyForMoreMediaData { usleep(1000) }
            precondition(adaptor.append(s.frame(i), withPresentationTime: t), "append failed: \(String(describing: writer.error))")
        }
        video.markAsFinished()
        let done = DispatchSemaphore(value: 0)
        writer.finishWriting { done.signal() }
        done.wait()
        precondition(writer.status == .completed, "movie write failed: \(String(describing: writer.error))")
    }

    /// 10-bit HLG frame: top half a horizontal luma ramp (code 64 → 940), bottom
    /// half mid grey (left) and peak white (right).
    static func hlgFrame(_ w: Int, _ h: Int) -> CVPixelBuffer {
        let pb = makeBuffer(w, h, kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange)
        CVBufferSetAttachment(pb, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_2020, .shouldPropagate)
        CVBufferSetAttachment(pb, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_2100_HLG, .shouldPropagate)
        CVBufferSetAttachment(pb, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_2020, .shouldPropagate)
        CVPixelBufferLockBaseAddress(pb, [])
        let y = CVPixelBufferGetBaseAddressOfPlane(pb, 0)!.assumingMemoryBound(to: UInt16.self)
        let yStride = CVPixelBufferGetBytesPerRowOfPlane(pb, 0) / 2
        for row in 0..<h {
            for col in 0..<w {
                let v: Int
                if row < h / 2 { v = 64 + (940 - 64) * col / (w - 1) } else { v = col < w / 2 ? 500 : 940 }
                y[row * yStride + col] = UInt16(v << 6)
            }
        }
        let uv = CVPixelBufferGetBaseAddressOfPlane(pb, 1)!.assumingMemoryBound(to: UInt16.self)
        let uvStride = CVPixelBufferGetBytesPerRowOfPlane(pb, 1) / 2
        for row in 0..<(h / 2) { for col in 0..<(w / 2) { uv[row * uvStride + col * 2] = 512 << 6; uv[row * uvStride + col * 2 + 1] = 512 << 6 } }
        CVPixelBufferUnlockBaseAddress(pb, [])
        return pb
    }

    // Deterministic value-noise texture for analysis scenes.
    static func texture(_ seed: UInt32, _ w: Int, _ h: Int) -> [UInt8] {
        var state = seed &* 2654435761 &+ 1
        func rnd() -> UInt8 { state ^= state << 13; state ^= state >> 17; state ^= state << 5; return UInt8(truncatingIfNeeded: state) }
        let cell = 6
        let gw = w / cell + 2, gh = h / cell + 2
        let grid = (0..<(gw * gh)).map { _ in rnd() }
        var out = [UInt8](repeating: 0, count: w * h)
        for y in 0..<h {
            for x in 0..<w {
                let gx = x / cell, gy = y / cell
                let fx = Double(x % cell) / Double(cell), fy = Double(y % cell) / Double(cell)
                let a = Double(grid[gy * gw + gx]), b = Double(grid[gy * gw + gx + 1])
                let c = Double(grid[(gy + 1) * gw + gx]), d = Double(grid[(gy + 1) * gw + gx + 1])
                let v = (a * (1 - fx) + b * fx) * (1 - fy) + (c * (1 - fx) + d * fx) * fy
                out[y * w + x] = UInt8(40 + v * 0.6)
            }
        }
        return out
    }

    static func boxBlur(_ img: [UInt8], _ w: Int, _ h: Int, radius r: Int) -> [UInt8] {
        guard r > 0 else { return img }
        var cur = img.map(Double.init)
        for _ in 0..<2 {
            var tmp = cur
            for y in 0..<h { for x in 0..<w {
                var s = 0.0
                for k in -r...r { s += cur[y * w + min(w - 1, max(0, x + k))] }
                tmp[y * w + x] = s / Double(2 * r + 1)
            } }
            for y in 0..<h { for x in 0..<w {
                var s = 0.0
                for k in -r...r { s += tmp[min(h - 1, max(0, y + k)) * w + x] }
                cur[y * w + x] = s / Double(2 * r + 1)
            } }
        }
        return cur.map { UInt8(max(0, min(255, $0.rounded()))) }
    }

    /// Blur radius / scene / exposure for each analysis frame (documented in meta.json).
    static func analysisPlan(_ i: Int) -> (blur: Int, scene: Int, gain: Double) {
        switch i {
        case 0...9: return (4, 0, 1)
        case 10...14: return (0, 0, 1)
        case 15...29: return (2, 0, 1)
        case 30...39: return (0, 1, 1)
        case 40...44: return (3, 1, 1)
        default: return (0, 1, 2.2) // 45…59: sharp but heavily over-exposed
        }
    }

    static func analysisFrame(_ i: Int, _ w: Int, _ h: Int, textures: [[UInt8]]) -> CVPixelBuffer {
        let plan = analysisPlan(i)
        var img = textures[plan.scene]
        // A moving bright square / dark disc so consecutive frames differ.
        let sx = 40 + i * 3
        for y in 0..<h {
            for x in 0..<w {
                if plan.scene == 0 {
                    if x >= sx && x < sx + 60 && y >= 140 && y < 200 { img[y * w + x] = 235 }
                } else {
                    let dx = x - (w - sx), dy = y - 180
                    if dx * dx + dy * dy < 45 * 45 { img[y * w + x] = 20 }
                }
            }
        }
        img = boxBlur(img, w, h, radius: plan.blur)
        return bgra(w, h) { x, y in
            let v = UInt8(max(0, min(255, (Double(img[y * w + x]) * plan.gain).rounded())))
            return (v, v, UInt8(max(0, Int(v) - 20)))
        }
    }

    static func writeAll(_ out: URL, still: (URL, [String: Any], Int, Int) -> Void, props: (String?) -> [String: Any]) {
        let f = { (name: String) in out.appendingPathComponent(name) }
        let f30 = { (n: Int) in (0..<n).map { CMTime(value: CMTimeValue($0), timescale: 30) } }

        // Orientation variants (stored 320×240 unless noted).
        let w = 320, h = 240
        write(f("rot180.MOV"), ClipSpec(times: f30(6), transform: CGAffineTransform(a: -1, b: 0, c: 0, d: -1, tx: CGFloat(w), ty: CGFloat(h)),
                                        stillTime: CMTime(value: 2, timescale: 30), frame: { indexed($0, w, h) }))
        write(f("rot270.MOV"), ClipSpec(times: f30(6), transform: CGAffineTransform(a: 0, b: -1, c: 1, d: 0, tx: 0, ty: CGFloat(w)),
                                        stillTime: CMTime(value: 2, timescale: 30), frame: { indexed($0, w, h) }))
        write(f("portrait.MOV"), ClipSpec(width: 240, height: 320, times: f30(6), stillTime: CMTime(value: 2, timescale: 30),
                                          frame: { indexed($0, 240, 320) }))

        // Variable frame rate: intervals cycle 1/30, 1/30, 1/15, 1/60 s.
        var vt: [CMTime] = [], t = CMTime.zero
        let cycle = [CMTime(value: 2, timescale: 60), CMTime(value: 2, timescale: 60), CMTime(value: 4, timescale: 60), CMTime(value: 1, timescale: 60)]
        for i in 0..<40 { vt.append(t); t = t + cycle[i % 4] }
        write(f("vfr.MOV"), ClipSpec(times: vt, stillTime: vt[17], cid: "5F0A1E2B-3C4D-4E5F-8A9B-0C1D2E3F4A51", frame: { indexed($0, w, h) }))
        still(f("vfr.HEIC"), props("5F0A1E2B-3C4D-4E5F-8A9B-0C1D2E3F4A51"), 640, 480)

        // Levels: black | mid grey | white columns (video range, the iPhone default).
        write(f("levels.MOV"), ClipSpec(times: f30(4), stillTime: CMTime(value: 1, timescale: 30),
                                        frame: { _ in bgra(w, h) { x, _ in x < w / 3 ? (0, 0, 0) : x < 2 * w / 3 ? (128, 128, 128) : (255, 255, 255) } }))

        // Colour primaries: the same saturated red tagged BT.709 vs Display P3.
        let red: (Int) -> CVPixelBuffer = { _ in bgra(w, h) { _, _ in (230, 20, 20) } }
        write(f("red709.MOV"), ClipSpec(times: f30(4), stillTime: CMTime(value: 1, timescale: 30), primaries: AVVideoColorPrimaries_ITU_R_709_2,
                                        transfer: AVVideoTransferFunction_ITU_R_709_2, matrix: AVVideoYCbCrMatrix_ITU_R_709_2, frame: red))
        write(f("redP3.MOV"), ClipSpec(times: f30(4), stillTime: CMTime(value: 1, timescale: 30), primaries: AVVideoColorPrimaries_P3_D65,
                                       transfer: AVVideoTransferFunction_ITU_R_709_2, matrix: AVVideoYCbCrMatrix_ITU_R_709_2, frame: red))

        // 10-bit HEVC HLG (BT.2020), like iPhone HDR video.
        write(f("hdr.MOV"), ClipSpec(width: 640, height: 360, codec: .hevc, times: f30(12), stillTime: CMTime(value: 5, timescale: 30),
                                     cid: "6A1B2C3D-4E5F-4A6B-9C7D-8E9F0A1B2C62", tenBitHLG: true, primaries: AVVideoColorPrimaries_ITU_R_2020,
                                     transfer: AVVideoTransferFunction_ITU_R_2100_HLG, matrix: AVVideoYCbCrMatrix_ITU_R_2020,
                                     frame: { _ in hlgFrame(640, 360) }))
        still(f("hdr.HEIC"), props("6A1B2C3D-4E5F-4A6B-9C7D-8E9F0A1B2C62"), 640, 360)

        // Analysis scene: blur / moments / clipping plan (see analysisPlan).
        let aw = 480, ah = 360
        let tex = [texture(1, aw, ah), texture(7, aw, ah)]
        write(f("analysis.MOV"), ClipSpec(width: aw, height: ah, codec: .hevc, times: f30(60), stillTime: CMTime(value: 5, timescale: 30),
                                          cid: "7B2C3D4E-5F6A-4B7C-8D9E-0F1A2B3C4D73", frame: { analysisFrame($0, aw, ah, textures: tex) }))
        still(f("analysis.HEIC"), props("7B2C3D4E-5F6A-4B7C-8D9E-0F1A2B3C4D73"), 1440, 1080)

        // Corrupted video: truncated copy (moov atom lost).
        let live = try! Data(contentsOf: f("live.MOV"))
        try! live.prefix(live.count / 2).write(to: f("corrupt.MOV"))
        still(f("corrupt.HEIC"), props(nil), 400, 300)

        // AirDrop-style Live Photo package (.pvt): still + video + metadata.plist.
        let pkg = f("IMG_9001.pvt")
        try? FileManager.default.removeItem(at: pkg)
        try! FileManager.default.createDirectory(at: pkg, withIntermediateDirectories: true)
        try! FileManager.default.copyItem(at: f("live.HEIC"), to: pkg.appendingPathComponent("IMG_9001.HEIC"))
        try! FileManager.default.copyItem(at: f("live.MOV"), to: pkg.appendingPathComponent("IMG_9001.MOV"))
        let plist: [String: Any] = ["contentIdentifier": "7D2E9C1A-4B3F-4E6A-9D10-1F2A3B4C5D6E", "stillImageTime": 0.7]
        try! PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0).write(to: pkg.appendingPathComponent("metadata.plist"))
    }
}
