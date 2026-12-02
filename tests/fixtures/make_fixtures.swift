// Generates synthetic iPhone-like test fixtures (no real photos needed):
//
//   live.HEIC + live.MOV       Live Photo pair: aux layers, MakerNote, content id,
//                              still-image-time, 90° rotated video, frame index
//                              encoded as binary blocks (and green = index * 5)
//   renamed.HEIC + clip_0042.MOV   pair only discoverable via content identifier
//   mismatch.HEIC + mismatch.MOV   same base name, different content identifiers
//   compat.JPG + compat.MOV    "Most Compatible" capture mode (JPEG + video)
//   plain.HEIC                 no aux data, no MakerNote, no video
//   burst.HEIC                 3 top-level images
//   meta.json                  values the tests assert against

import AVFoundation
import CoreImage
import Foundation
import ImageIO
import UniformTypeIdentifiers

@main
struct MakeFixtures {
    static let p3 = CGColorSpace(name: CGColorSpace.displayP3)!
    static let ctx = CIContext()

    static let liveCID = "7D2E9C1A-4B3F-4E6A-9D10-1F2A3B4C5D6E"
    static let renamedCID = "0A1B2C3D-0000-4000-8000-000000000042"
    static let fps: Int32 = 30
    static let frameCount = 45
    static let stillFrame = 21

    static func props(cid: String?, date: String = "2025:06:01 12:00:00") -> [String: Any] {
        var maker: [String: Any] = [
            "8": [0.0123, -0.9981, 0.0456], // AccelerationVector
            "10": 3,                        // HDRImageType
            "20": 10,                       // ImageCaptureType = Photo
            "29": 0.0021,                   // LuminanceNoiseAmplitude
            "33": 1.25,                     // HDRHeadroom
            "39": 42.5,                     // SignalToNoiseRatio
            "45": 5150,                     // ColorTemperature
            "46": 0,                        // CameraType
            "48": 0.0123,                   // HDRGain
        ]
        if let cid { maker["17"] = cid }
        return [
            kCGImagePropertyExifDictionary as String: [
                kCGImagePropertyExifDateTimeOriginal as String: date,
                kCGImagePropertyExifSubsecTimeOriginal as String: "500",
                kCGImagePropertyExifOffsetTimeOriginal as String: "+02:00",
                kCGImagePropertyExifExposureTime as String: 0.01,
                kCGImagePropertyExifFNumber as String: 1.78,
                kCGImagePropertyExifISOSpeedRatings as String: [100],
                kCGImagePropertyExifLensModel as String: "iPhone 16 Pro back triple camera 6.765mm f/1.78",
            ],
            kCGImagePropertyTIFFDictionary as String: [
                kCGImagePropertyTIFFMake as String: "Apple",
                kCGImagePropertyTIFFModel as String: "iPhone 16 Pro",
                kCGImagePropertyTIFFSoftware as String: "18.5",
            ],
            kCGImagePropertyGPSDictionary as String: [
                kCGImagePropertyGPSLatitude as String: 37.7749, kCGImagePropertyGPSLatitudeRef as String: "N",
                kCGImagePropertyGPSLongitude as String: 122.4194, kCGImagePropertyGPSLongitudeRef as String: "W",
            ],
            kCGImagePropertyMakerAppleDictionary as String: maker,
        ]
    }

    static func gradient(_ w: Int, _ h: Int, _ a: CIColor, _ b: CIColor) -> CIImage {
        CIFilter(name: "CILinearGradient", parameters: [
            "inputPoint0": CIVector(x: 0, y: 0), "inputPoint1": CIVector(x: CGFloat(w), y: CGFloat(h)),
            "inputColor0": a, "inputColor1": b,
        ])!.outputImage!.cropped(to: CGRect(x: 0, y: 0, width: w, height: h))
    }

    static func cgImage(_ ci: CIImage) -> CGImage {
        ctx.createCGImage(ci, from: ci.extent, format: .RGBA8, colorSpace: p3)!
    }

    static func writeImage(_ url: URL, type: UTType, images: [(CGImage, [String: Any])]) {
        let dest = CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, images.count, nil)!
        for (img, p) in images { CGImageDestinationAddImage(dest, img, p as CFDictionary) }
        precondition(CGImageDestinationFinalize(dest), "failed writing \(url.path)")
    }

    /// HEIC with auxiliary images. Core Image writes the aux layers; the result is
    /// then re-encoded through ImageIO (copying aux data) to attach EXIF + MakerNote.
    static func writeLiveHEIC(_ url: URL, cid: String) {
        let w = 640, h = 480
        let main = gradient(w, h, CIColor(red: 0.9, green: 0.4, blue: 0.1), CIColor(red: 0.1, green: 0.3, blue: 0.9))
        let circle = CIFilter(name: "CIRadialGradient", parameters: [
            "inputCenter": CIVector(x: 160, y: 120), "inputRadius0": 50, "inputRadius1": 60,
            "inputColor0": CIColor.white, "inputColor1": CIColor.black,
        ])!.outputImage!.cropped(to: CGRect(x: 0, y: 0, width: 320, height: 240))
        let sky = CIImage(color: .white).cropped(to: CGRect(x: 0, y: 120, width: 320, height: 120))
            .composited(over: CIImage(color: .black).cropped(to: CGRect(x: 0, y: 0, width: 320, height: 240)))
        let gain = gradient(320, 240, CIColor.black, CIColor.white)

        let tmp = url.deletingLastPathComponent().appendingPathComponent(".ci_tmp.heic")
        try! ctx.writeHEIFRepresentation(of: main, to: tmp, format: .RGBA8, colorSpace: p3, options: [
            .portraitEffectsMatteImage: circle,
            .semanticSegmentationSkinMatteImage: circle,
            .semanticSegmentationSkyMatteImage: sky,
            .hdrGainMapImage: gain,
        ])

        let src = CGImageSourceCreateWithURL(tmp as CFURL, nil)!
        let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.heic.identifier as CFString, 1, nil)!
        CGImageDestinationAddImageFromSource(dest, src, 0, props(cid: cid) as CFDictionary)
        let types: [CFString] = [kCGImageAuxiliaryDataTypeDisparity, kCGImageAuxiliaryDataTypePortraitEffectsMatte,
                                 kCGImageAuxiliaryDataTypeSemanticSegmentationSkinMatte,
                                 kCGImageAuxiliaryDataTypeSemanticSegmentationSkyMatte, kCGImageAuxiliaryDataTypeHDRGainMap]
        for t in types {
            if let info = CGImageSourceCopyAuxiliaryDataInfoAtIndex(src, 0, t) {
                CGImageDestinationAddAuxiliaryDataInfo(dest, t, info)
            }
        }
        CGImageDestinationAddAuxiliaryDataInfo(dest, kCGImageAuxiliaryDataTypeDisparity, disparityInfo())
        precondition(CGImageDestinationFinalize(dest))
        try? FileManager.default.removeItem(at: tmp)
    }

    /// Float16 disparity ramp 0.2 → 1.8 left to right (Core Image refuses to write
    /// disparity without calibration data, so build it through AVDepthData).
    static func disparityInfo() -> CFDictionary {
        let w = 320, h = 240
        var px = [Float16](repeating: 0, count: w * h)
        for y in 0..<h { for x in 0..<w { px[y * w + x] = Float16(0.2 + 1.6 * Double(x) / Double(w - 1)) } }
        let info: [String: Any] = [
            kCGImageAuxiliaryDataInfoData as String: px.withUnsafeBytes { Data($0) },
            kCGImageAuxiliaryDataInfoDataDescription as String: [
                "Width": w, "Height": h, "BytesPerRow": w * 2, "PixelFormat": kCVPixelFormatType_DisparityFloat16,
            ],
            kCGImageAuxiliaryDataInfoMetadata as String: CGImageMetadataCreateMutable(),
        ]
        var type: NSString?
        let depth = try! AVDepthData(fromDictionaryRepresentation: info)
        return depth.dictionaryRepresentation(forAuxiliaryDataType: &type)! as CFDictionary
    }

    static func pixelBuffer(index: Int, width: Int, height: Int) -> CVPixelBuffer {
        var pb: CVPixelBuffer?
        CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, nil, &pb)
        let buf = pb!
        CVPixelBufferLockBaseAddress(buf, [])
        let base = CVPixelBufferGetBaseAddress(buf)!.assumingMemoryBound(to: UInt8.self)
        let rowBytes = CVPixelBufferGetBytesPerRow(buf)
        let green = UInt8(min(255, index * 5))
        for y in 0..<height {
            for x in 0..<width {
                let p = base + y * rowBytes + x * 4
                let marker = x < 48 && y < 48 // stored top-left corner
                // frame index as 6 binary blocks (white = 1) along stored row 100..140,
                // bit b at x = 64 + 32b ..< 88 + 32b — survives colour management
                let bx = x - 64, bit = bx / 32
                if y >= 100 && y < 140 && bx >= 0 && bx % 32 < 24 && bit < 6 {
                    let v: UInt8 = (index >> bit) & 1 == 1 ? 255 : 0
                    p[0] = v; p[1] = v; p[2] = v; p[3] = 255
                    continue
                }
                p[0] = marker ? 0 : 40         // B
                p[1] = marker ? 0 : green      // G
                p[2] = marker ? 255 : 40       // R
                p[3] = 255
            }
        }
        CVPixelBufferUnlockBaseAddress(buf, [])
        return buf
    }

    static func writeMovie(_ url: URL, cid: String?, rotate90: Bool, stillTime: Bool = true) {
        try? FileManager.default.removeItem(at: url)
        let w = 320, h = 240
        let writer = try! AVAssetWriter(outputURL: url, fileType: .mov)
        if let cid {
            let item = AVMutableMetadataItem()
            item.keySpace = .quickTimeMetadata
            item.key = "com.apple.quicktime.content.identifier" as NSString
            item.value = cid as NSString
            item.dataType = "com.apple.metadata.datatype.UTF-8"
            writer.metadata = [item]
        }
        let video = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: w, AVVideoHeightKey: h,
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: 20_000_000],
        ])
        video.expectsMediaDataInRealTime = false
        if rotate90 { video.transform = CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: CGFloat(h), ty: 0) }
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: video, sourcePixelBufferAttributes: nil)
        writer.add(video)

        var metaAdaptor: AVAssetWriterInputMetadataAdaptor?
        if stillTime {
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

        writer.startWriting()
        writer.startSession(atSourceTime: .zero)
        if let metaAdaptor {
            let item = AVMutableMetadataItem()
            item.keySpace = .quickTimeMetadata
            item.key = "com.apple.quicktime.still-image-time" as NSString
            item.value = NSNumber(value: Int8(-1))
            item.dataType = "com.apple.metadata.datatype.int8"
            let range = CMTimeRange(start: CMTime(value: CMTimeValue(stillFrame), timescale: fps),
                                    duration: CMTime(value: 1, timescale: fps))
            precondition(metaAdaptor.append(AVTimedMetadataGroup(items: [item], timeRange: range)))
            metaAdaptor.assetWriterInput.markAsFinished()
        }
        for i in 0..<frameCount {
            while !video.isReadyForMoreMediaData { usleep(1000) }
            precondition(adaptor.append(pixelBuffer(index: i, width: w, height: h),
                                        withPresentationTime: CMTime(value: CMTimeValue(i), timescale: fps)))
        }
        video.markAsFinished()
        let done = DispatchSemaphore(value: 0)
        writer.finishWriting { done.signal() }
        done.wait()
        precondition(writer.status == .completed, "movie write failed: \(String(describing: writer.error))")
    }

    static func main() {
        if CommandLine.arguments.count > 2 && CommandLine.arguments[1] == "--bench" {
            let dir = URL(fileURLWithPath: CommandLine.arguments[2])
            BenchClips.write(dir, still: { url, p, w, h in
                let img = cgImage(gradient(w, h, CIColor(red: 0.5, green: 0.4, blue: 0.3), CIColor(red: 0.2, green: 0.3, blue: 0.6)))
                writeImage(url, type: .heic, images: [(img, p)])
            }, props: { props(cid: $0) })
            print("bench clips written to \(dir.path)")
            return
        }
        let out = URL(fileURLWithPath: CommandLine.arguments[1])
        try! FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let f = { (name: String) in out.appendingPathComponent(name) }
        let simple = cgImage(gradient(400, 300, CIColor(red: 0.2, green: 0.6, blue: 0.3), CIColor(red: 0.9, green: 0.9, blue: 0.2)))

        writeLiveHEIC(f("live.HEIC"), cid: liveCID)
        writeMovie(f("live.MOV"), cid: liveCID, rotate90: true)

        writeImage(f("renamed.HEIC"), type: .heic, images: [(simple, props(cid: renamedCID))])
        writeMovie(f("clip_0042.MOV"), cid: renamedCID, rotate90: false)

        writeImage(f("mismatch.HEIC"), type: .heic, images: [(simple, props(cid: "11111111-1111-4111-8111-111111111111"))])
        writeMovie(f("mismatch.MOV"), cid: "22222222-2222-4222-8222-222222222222", rotate90: false, stillTime: false)

        writeImage(f("compat.JPG"), type: .jpeg, images: [(simple, props(cid: nil))])
        writeMovie(f("compat.MOV"), cid: nil, rotate90: false, stillTime: false)

        writeImage(f("plain.HEIC"), type: .heic, images: [(simple, [:])])

        let burst = (0..<3).map { i -> (CGImage, [String: Any]) in
            let c = CIColor(red: CGFloat(i) / 2, green: 0.5, blue: 0.5)
            return (cgImage(gradient(200, 150, c, c)), props(cid: nil, date: "2025:06:01 12:00:0\(i)"))
        }
        writeImage(f("burst.HEIC"), type: .heic, images: burst)

        Clips.writeAll(out, still: { url, p, w, h in
            let img = cgImage(gradient(w, h, CIColor(red: 0.5, green: 0.4, blue: 0.3), CIColor(red: 0.2, green: 0.3, blue: 0.6)))
            writeImage(url, type: .heic, images: [(img, p)])
        }, props: { props(cid: $0) })

        let meta: [String: Any] = [
            "liveCID": liveCID, "renamedCID": renamedCID, "fps": fps, "frameCount": frameCount,
            "stillFrame": stillFrame, "stillTime": Double(stillFrame) / Double(fps),
            "videoStoredSize": [320, 240], "photoSize": [640, 480],
            "vfrStillFrame": 17, "hdrStillFrame": 5, "analysisStillFrame": 5,
            "analysisPlan": (0..<60).map { i -> [String: Any] in
                let p = Clips.analysisPlan(i)
                return ["index": i, "blur": p.blur, "scene": p.scene, "gain": p.gain]
            },
        ]
        try! JSONSerialization.data(withJSONObject: meta, options: [.prettyPrinted, .sortedKeys]).write(to: f("meta.json"))
        print("fixtures written to \(out.path)")
    }
}
