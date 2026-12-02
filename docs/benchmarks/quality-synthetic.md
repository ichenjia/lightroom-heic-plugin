# Live Photo frame quality report

**Synthetic fixtures** — these validate the measurement pipeline and the v1→v2 pipeline differences. They say nothing about Apple's Key Photo rendering (column B needs a real Photos export).

## live.HEIC

8-bit H.264, BT.709 SDR, 90° rotation. Column A is an unrelated synthetic still (not the same scene), so A-vs-frame metrics are not meaningful here.

Video: 240×320 avc1 8-bit SDR, frame 12 (key frame 21).

| | Image | Pixels | Bit depth | Profile | Sharpness | HF energy ≥1/8 cy/px | Clipped hi | Noise σ | Distinct luma levels | Peak linear |
|---|---|---|---|---|---|---|---|---|---|---|
| A | Original still | 640×480 | 8 | Display P3 | 0.068 | 0.26236 | 0 | 0.00035 | 5685 | 0.7303 |
| C | v1 extraction (legacy, 8-bit JPEG) | 240×320 | 8 | Display P3 | 46.713 | 0.18462 | 0.02326 | 0.00014 | 1294 | 1.0342 |
| D | v2 extraction (16-bit TIFF) | 240×320 | 16 | sRGB IEC61966-2.1 | 46.977 | 0.18431 | 0.0249 | 0.00011 | 340 | 1 |
| E | FFmpeg reference | 240×320 | 16 | – | 48.646 | 0.18322 | 0.00438 | 0.00012 | 19 | 0.9991 |

Pair-wise (aligned, at the smaller image's resolution):

| Pair | Alignment | PSNR dB | SSIM | Mean ΔE76 |
|---|---|---|---|---|
| C vs D | homography | 50.457 | 0.9978 | 0.841 |
| D vs E | homography | 29.585 | 0.98806 | 3.81 |
| C vs E | homography | 29.101 | 0.9836 | 4.293 |
| A vs D | none | 12.315 | 0.73764 | 73.642 |

## hdr.HEIC

10-bit HEVC, BT.2020 HLG (iPhone-style HDR video). Column A is an unrelated synthetic still (not the same scene), so A-vs-frame metrics are not meaningful here.

Video: 640×360 hvc1 10-bit HDR HLG, frame 5 (key frame 5).

| | Image | Pixels | Bit depth | Profile | Sharpness | HF energy ≥1/8 cy/px | Clipped hi | Noise σ | Distinct luma levels | Peak linear |
|---|---|---|---|---|---|---|---|---|---|---|
| A | Original still | 640×360 | 8 | Display P3 | 0.035 | 0.22887 | 0 | 0.00017 | 2267 | 0.2978 |
| C | v1 extraction (legacy, 8-bit JPEG) | 640×360 | 8 | Display P3 | 13.561 | 0.22748 | 0.25154 | 0.00016 | 380 | 1 |
| D | v2 extraction (16-bit TIFF) | 640×360 | 16 | Display P3 | 13.343 | 0.22759 | 0.25078 | 0 | 648 | 1 |
| E | FFmpeg reference | 640×360 | 16 | Rec. ITU-R BT.2100 HLG | 13.068 | 0.22764 | 0 | 0 | 649 | 4.8757 |

Pair-wise (aligned, at the smaller image's resolution):

| Pair | Alignment | PSNR dB | SSIM | Mean ΔE76 |
|---|---|---|---|---|
| C vs D | none | 57.924 | 0.99869 | 0.113 |
| D vs E | none | 46.676 | 0.99997 | 0.319 |
| C vs E | none | 46.061 | 0.99867 | 0.359 |
| A vs D | none | 8.58 | 0.76964 | 37.242 |

## analysis.HEIC

8-bit HEVC, textured scene. Column A is an unrelated synthetic still (not the same scene), so A-vs-frame metrics are not meaningful here.

Video: 480×360 hvc1 8-bit SDR, frame 12 (key frame 5).

| | Image | Pixels | Bit depth | Profile | Sharpness | HF energy ≥1/8 cy/px | Clipped hi | Noise σ | Distinct luma levels | Peak linear |
|---|---|---|---|---|---|---|---|---|---|---|
| A | Original still | 1440×1080 | 8 | Display P3 | 0.017 | 0.26706 | 0 | 9e-05 | 2149 | 0.2978 |
| C | v1 extraction (legacy, 8-bit JPEG) | 480×360 | 8 | Display P3 | 19.651 | 0.02458 | 0 | 0.00207 | 3499 | 0.8912 |
| D | v2 extraction (16-bit TIFF) | 480×360 | 16 | sRGB IEC61966-2.1 | 18.592 | 0.0241 | 0 | 0.00175 | 135 | 0.8614 |
| E | FFmpeg reference | 480×360 | 16 | – | 19.152 | 0.0236 | 0 | 0.00184 | 135 | 0.8302 |

Pair-wise (aligned, at the smaller image's resolution):

| Pair | Alignment | PSNR dB | SSIM | Mean ΔE76 |
|---|---|---|---|---|
| C vs D | none | 48.92 | 0.99872 | 0.553 |
| D vs E | none | 26.408 | 0.99352 | 4.926 |
| C vs E | none | 26.253 | 0.99206 | 4.99 |
| A vs D | none | 14.33 | 0.17231 | 36.976 |
