# TrueLinearDNG

[![Platform](https://img.shields.io/badge/Platform-macOS%2FiOS%2027%2B%20%7C%20Android%20API%2029%2B-111111)](README.md)
[![Swift & Metal](https://img.shields.io/badge/Apple-Swift%20%2F%20Metal-F05138)](Package.swift)
[![Vulkan 1.1](https://img.shields.io/badge/Android-Vulkan%201.1%20%2F%20CPU-AC162C)](android/README.md)
[![Release v0.1.0](https://img.shields.io/badge/Release-v0.1.0-0969DA)](https://github.com/alfred8huang/TrueLinearDNG/releases/tag/v0.1.0)
[![License: MIT](https://img.shields.io/badge/License-MIT-2ea44f)](LICENSE)

[简体中文](README.zh-CN.md) · [RAW 9 measurements](Docs/RAW9.md) · [Indigo iPhone benchmark](Docs/Indigo.md) · [Android module](android/README.md) · [MIT](LICENSE)

TrueLinearDNG is a model-free, scene-linear DNG reconstruction and grading engine for Apple platforms (Swift and Metal) and Android (C++17, Vulkan 1.1 Compute, and CPU fallback). Start with a supported 12 MP Apple ProRAW or Project Indigo DNG to read a scene-linear Display P3 canvas for editing, or export a 10-bit Display P3 HEIF at roughly 24 or 48 MP.

The renderer reconstructs each pixel from 12 nearby samples. It runs locally, with no trained model or network service. Both output sizes are resampled from the same exposure. Captured detail depends on the input.

## Sample comparisons

| ProRAW original | TrueLinearDNG + 3D LUT |
| :---: | :---: |
| ![ProRAW cup sample](Docs/assets/sample-cup-proraw.jpg) | ![Graded cup sample](Docs/assets/sample-cup-graded.jpg) |
| ![ProRAW window sample](Docs/assets/sample-window-proraw.jpg) | ![Graded window sample](Docs/assets/sample-window-graded.jpg) |

*12 MP Apple ProRAW originals (left) compared with model-free scene-linear decode, 12-tap reconstruction, highlight shoulder compression, and tetrahedral 3D LUT grading (right). External `.cube` looks and photo borders shown above are not bundled in this repository; all embedded image metadata has been stripped.*

## Pipeline overview

Unlike filters that operate on tone-mapped `[0, 1]` sRGB previews, TrueLinearDNG keeps the image in extended linear light until final display encoding:

1. **Zeroed RAW decode** — disables tone curves, `shadowBias` lift, and gamut mapping while preserving camera calibration (`AnalogBalance` and lens shading).
2. **Extended scene-linear Display P3** — retains negative wide-gamut values and `> 1.0` linear highlights instead of clipping early.
3. **Deterministic 12-tap reconstruction & linear optics** — structure-tensor guided resampling with optional low-frequency diffusion, glow, and halation in linear light.
4. **Highlight shoulder & tetrahedral 3D LUT** — uniform RGB rolloff above `0.75`, followed by tetrahedral interpolation for `65³` linear P3 or `2–65³` encoded sRGB `.cube` tables.
5. **Bounded tile-streaming output** — 24 MP `RGBA16Float` editing canvas or upright 10-bit Display P3 HEIF (24 / 48 MP) on Apple Swift/Metal, and `576 × 320` tile-streamed Vulkan 1.1 Compute with automatic CPU fallback on Android ([`android/`](android/README.md)).

## Requirements & limits

| Requirement | Details |
| --- | --- |
| Apple platform | macOS 27.0+ or iOS 27.0+, Metal and a compatible Core Image RAW 9 decoder (no third-party packages) |
| Android platform | Android API 29+ (`arm64-v8a`, `x86_64`), C++17 / JNI / Kotlin, Vulkan 1.1 Compute with automatic CPU fallback ([`android/README.md`](android/README.md)) |
| Input | One local `.dng`, up to 13,000,000 pixels and 8,192 pixels per side |
| Editing | 24 MP RGBA16Float canvas in sensor order, with orientation stored separately |
| Export | Upright 10-bit Display P3 `.heic` or `.heif`, quality 0.95 (Apple) |

**48 MP refers to output.** A 4032 × 3024 input produces 5702 × 4276 or 8064 × 6048 pixels before orientation. A native 48 MP DNG exceeds the input limit.

## Add the package (Apple / SwiftPM)

In Xcode, add this repository as a package dependency and select **DNGLinearEngine**. Keep the resource bundle with the library. In `Package.swift`, reference the release tag:

```swift
// Package dependencies
.package(url: "https://github.com/alfred8huang/TrueLinearDNG.git", from: "0.1.0")

// Target dependencies
.product(name: "DNGLinearEngine", package: "TrueLinearDNG")
```

<details>
<summary>Local checkout dependency (for local development)</summary>

```swift
// Package dependencies
.package(path: "../TrueLinearDNG")

// Target dependencies
.product(name: "DNGLinearEngine", package: "TrueLinearDNG")
```

</details>

## Export a HEIF

Run synchronous work on a background queue. Choose a new filename in an existing directory. The engine refuses to overwrite a file.

```swift
import Foundation
import DNGLinearEngine

func export(input: URL, destination: URL) throws -> ExportReceipt {
    let source = try DNGSource(contentsOf: input)
    let engine = try DNGLinearEngine()
    return try engine.exportHEIF(from: source, to: destination, size: .mp48) { shortage in
        shortage.size == .mp48 ? .retryAt24MP : .cancel
    }
}
```

Check `receipt.delivered` for the size actually written. The callback opts into one retry from the DNG if memory runs low. Omitting the callback cancels on a shortfall. Reuse the engine for a series of exports, one at a time. Concurrent renders on the same engine throw `EngineError.busy`.

## Read linear pixels

```swift
func centerPixel(engine: DNGLinearEngine, source: DNGSource) throws -> SIMD4<Float16> {
    let canvas = try engine.makeCanvas24(
        from: source, stage: .sceneLinear, settings: .init(optics: .off)
    )
    defer { canvas.discard() }
    return try canvas.withUnsafeRGBA16Float { bytes in
        let offset = (canvas.dimensions.height / 2) * canvas.bytesPerRow
                   + (canvas.dimensions.width / 2) * 8
        return bytes.load(fromByteOffset: offset, as: SIMD4<Float16>.self)
    }
}
```

The origin is the top left in sensor order. Copy anything you need before the closure returns. The pointer is borrowed. Release the canvas before exporting to reduce peak memory.

| Stage | What you get |
| --- | --- |
| `.sceneLinear` | Extended linear Display P3 after optional optics. Negative values and values above 1 can survive. |
| `.gradedLinear` | Linear Display P3 after highlight compression and the LUT, before display encoding. |
| HEIF | The graded result is clamped, display-encoded, packed to RGB10, oriented and compressed. |

Default optics apply diffusion (0.12), glow (0.25) and halation (0.10). Select `.off` to bypass them. The LUT defaults to identity. Highlight compression still runs on the graded path.

## Choose the LUT encoding

| Initializer | Input and output | Grid |
| --- | --- | --- |
| `ColorLUT(contentsOf:)` | Linear Display P3 | 65³ |
| `ColorLUT(sRGBContentsOf:)` | Transfer-encoded sRGB | 2–65 nodes per axis |

Use the LUT author's color specification. Grid size and filename cannot identify the color space. Both loaders accept red-fastest 3D `.cube` files and use tetrahedral interpolation. The sRGB path converts primaries, limits the SDR range, applies the transfer function and returns to linear P3 after lookup. Some wide-gamut colors will converge. A malformed table throws `invalidLUT`.

## Android module (Vulkan 1.1 Compute & CPU)

The [`android/`](android/) subdirectory provides the standalone Android NDK / Gradle library module (`:engine`, `io.truelinear.dng.TrueLinearDNG`, API 29+, `arm64-v8a` & `x86_64`, 16 KB page-aligned) implementing the same scene-linear reconstruction, low-frequency optics, Day 7 highlight shoulder, and tetrahedral 3D `.cube` LUT pipeline:

- **Vulkan 1.1 Compute backend**: embedded, `spirv-val`-verified SPIR-V shaders in `android/engine/src/main/cpp/vk_shaders_spv.hpp` (no Vulkan SDK or `glslc` required at build time) and runtime `dlopen("libvulkan.so")` loading.
- **Automatic CPU fallback (`Backend.AUTO`)**: uses Vulkan 1.1 Compute when available and falls back transparently to multi-threaded CPU on emulators or older drivers.
- **Bounded `576 × 320` tile streaming**: handles 12 MP → 24 MP / 48 MP reconstruction, linear optics, highlight shoulder, and 3D `.cube` LUT grading without allocating full-frame 48 MP GPU textures.

See [`android/README.md`](android/README.md) for Gradle integration, Kotlin/JNI usage, shader regeneration, and verification details.

## Verify a checkout

Use an Apple silicon Mac with Xcode, its Metal toolchain and Python 3 for the iOS check. The tests generate DNGs and LUTs locally.

```sh
swift test -c release       # Quick macOS check
bash Verification/mac.sh    # SwiftPM and Xcode Release
bash Verification/ios.sh    # Unsigned arm64 build and separate client link
```

The [measurement notes](Docs/RAW9.md) explain the RAW controls, comparisons, memory budget and test limits. iOS validation covers compilation and linking. On-device performance and the provisional 640 MiB encoder allowance still need measurement. Android Gradle builds and on-device Vulkan benchmarks are verified separately under [`android/`](android/README.md).

[MIT license](LICENSE)
