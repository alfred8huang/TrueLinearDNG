# What “linear” means here

[English overview](../README.md) · [简体中文](RAW9.zh-CN.md)

The working space is D65 extended linear Display P3. Use `.sceneLinear` with `optics: .off` to inspect the reconstruction before grading. Core Image still interprets the DNG, including camera calibration and some metadata-dependent processing. The canvas contains reconstructed RGB. Use a raw sample reader for individual sensor codes.

## Where the values change

1. [Decode](../Sources/CRawNine/Decode.m) prefers `CIRAWDecoderVersion9DNG`, falls back to `CIRAWDecoderVersion9` when available and rejects older decoders. It requests native dimensions, forces the orientation to up during rendering and keeps the source orientation for later. It disables draft mode, clears the extra linear filter and reads back [17 zeroed controls](../Sources/CRawNine/raw_controls.h), including `shadowBias` and gamut mapping.
2. Core Image renders 64-row FP32 strips. The decoder checks row order, alpha, finite values and FP16 range before storing RGBA16Float. [Reconstruction](../Sources/DNGLinearEngine/Shaders/Reconstruction.metal) uses a signed luminance guide and a structure tensor to weight 12 taps. Optional diffusion, glow and halation operate in linear light.
3. The scene canvas branches off here. For grading, a highlight shoulder scales RGB together when the largest component exceeds 0.75. A linear 65³ LUT can extrapolate below zero on axes with a zero lower bound. The [encoded sRGB path](../Sources/DNGLinearEngine/Shaders/EncodedSRGB.metal) maps into the SDR gamut for lookup. Both paths return linear P3.
4. [Packing](../Sources/DNGLinearEngine/Shaders/Pack.metal) clamps to [0, 1] and applies the display transfer once. The encoder receives an RGB10 surface, applies orientation and writes a lossy HEIF.

## Why the decoder settings matter

These observations come from controlled offline comparisons on macOS 27.2.1 with Metal and the RAW 9 DNG decoder. The private captures and reference files are excluded. The public synthetic tests exercise the library independently. Results can change with the operating system, camera profile and image.

### Shadow bias

Removing `ProfileGainTableMap2` from four CFA test copies changed the default `shadowBias` from 0 to 5. With `shadowBias` explicitly zeroed and read back, the gain-table comparison yielded identical pixels in all five tested pairs. Checking just the visible tone controls would have confounded the experiment.

### Opcode 9 and lens shading

Two Project Indigo samples had a single GainMap (opcode 9) in `OpcodeList3`. The experiment compared each original with a copy missing just that list. Raw image tiles were identical. Each number below is the median of per-pixel linear P3 luminance ratios (original divided by copy) in a 128 × 128 window in sensor order. The denominator had to exceed 0.001 and the numerator had to lie strictly between 0 and 1.

| Sample | Top left | Top right | Bottom left | Bottom right | Center |
| --- | ---: | ---: | ---: | ---: | ---: |
| A | 2.049× | 1.988× | 2.855× | 2.787× | 1.014× |
| B | 2.184× | 2.141× | 2.494× | 2.443× | 1.004× |

The decoded result already carried roughly 2–2.86× gain at those corners. Reapplying the map would duplicate the correction. The package adds no second gain map.

### AnalogBalance and color

A synthetic three-channel LinearRaw chart held sample codes constant while varying `AnalogBalance`. The comparison used an independent DNG SDK reference in the same working space. Median and 95th-percentile CIEDE2000 differences agreed for both 32 × 32 and 64 × 64 central patch windows.

| Metadata on the synthetic chart | Median ΔE00 | P95 ΔE00 |
| --- | ---: | ---: |
| `AnalogBalance` omitted | 6.539 | 20.849 |
| `AnalogBalance` preserved | 0.477 | 1.205 |

The tag can affect both reference and decoder transforms. This result supports preserving calibration metadata. It does not establish camera-wide color accuracy or justify an extra RGB multiplier.

### NoiseProfile and weak detail

On matched synthetic patterns at mean 0.18 and 2.5% modulation, the measured amplitude was divided by the designed amplitude, then summarized by the median over five high-frequency probes.

| Layout | Without `NoiseProfile` | With `NoiseProfile` |
| --- | ---: | ---: |
| CFA mosaic | 0.9177 | 0.0024 |
| Three-channel LinearRaw | 0.9986 | 0.9986 |

In a separate CFA comparison, changing the ISO metadata from 32 to 640 left four of four pairs identical when the noise profile was held fixed. All four pairs without that tag changed. The response to noise metadata can persist with the user-facing noise reduction controls at zero. These comparisons cannot identify the decoder's internal algorithm. The engine leaves source tags intact.

## Memory and output size

[The tile pipeline](../Sources/DNGLinearEngine/Pipeline.swift) uses at most three slots, 576 × 320 output tiles and up to 24 source pixels of padding on each side. Both sizes start from the DNG. Each dimension `n` becomes `2 × round(0.707 × n)` at 24 MP or `2 × n` at 48 MP. A 48 MP export needs a full RGB10 surface and no full-size floating-point output canvas.

`admission(for:size:)` is a snapshot. [Memory checks](../Sources/DNGLinearEngine/Memory.swift) run again before decoding, allocating the reconstruction stream and encoding. The engine reserves the larger of 256 MiB and one quarter of available memory, then checks additional allocations for that phase. The RAW and HEIF allowances are each 640 MiB in separate phases. The stream allowance is 80 MiB. These are estimates. Release the optional canvas early and handle `insufficientMemory` even after a successful preflight.

## Verification scope

| Check | Coverage |
| --- | --- |
| [Public tests](../Tests/DNGLinearEngineTests) | Synthetic CFA and LinearRaw, sensor order, signed values, the shoulder, LUT domains, six tetrahedral orderings, memory rejection, retry, file protection and decoded 10-bit P3 output |
| Separate full-resolution comparison | Two cached DNGs × two sizes × two macOS builds. Per build, all 812 tiles matched the reference before and after grading at 0 FP16 ULP. RGB10 and encoded files were byte-identical. Eight independent HEIF readbacks covered 291,921,040 pixels. |
| [iOS check](../Verification/ios.sh) | Unsigned arm64 Release build, separate Swift client link, resource copies and ten Metal kernels with fast math disabled |

The full-resolution comparison used a fixed linear 65³ LUT on macOS 27.2.1 with Xcode 27.3 and Swift 6.4.4. Byte equality compares two runs of the same pipeline against a fixed reference. HEIF compression remains lossy. No iOS device runtime or peak memory result is claimed.
