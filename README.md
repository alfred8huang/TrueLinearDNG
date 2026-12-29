# TrueLinearDNG

[简体中文](README.zh-CN.md) · [Android (Vulkan 1.1 / CPU)](android/README.md) · [RAW 9 measurements](Docs/RAW9.md) · [MIT](LICENSE)

TrueLinearDNG is a Swift and Metal package for processing a single local DNG on Apple platforms. Start with a supported 12 MP Apple ProRAW or Project Indigo DNG. Read a scene-linear Display P3 canvas for editing, or export a 10-bit Display P3 HEIF at roughly 24 or 48 MP.

The renderer reconstructs each pixel from 12 nearby samples. It runs locally, with no trained model, network service or third-party package. Both sizes are resampled from the same exposure. Captured detail depends on the input.

| Requirement | Details |
| --- | --- |
| Platform | macOS 27.0+ or iOS 27.0+, Metal and a compatible Core Image RAW 9 decoder |
| Input | One local `.dng`, up to 13,000,000 pixels and 8,192 pixels per side |
| Editing | 24 MP RGBA16Float canvas in sensor order, with orientation stored separately |
| Export | Upright 10-bit Display P3 `.heic` or `.heif`, quality 0.95 |

**48 MP refers to output.** A 4032 × 3024 input produces 5702 × 4276 or 8064 × 6048 pixels before orientation. A native 48 MP DNG exceeds the input limit.

## Add the package

In Xcode, add this repository as a package dependency and select **DNGLinearEngine**. Keep the resource bundle with the library. For a SwiftPM project next to a local checkout, use these entries in `Package.swift`.

```swift
// Package dependencies
.package(path: "../TrueLinearDNG")

// Target dependencies
.product(name: "DNGLinearEngine", package: "TrueLinearDNG")
```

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

## Verify a checkout

Use an Apple silicon Mac with Xcode, its Metal toolchain and Python 3 for the iOS check. The tests generate DNGs and LUTs locally.

```sh
swift test -c release       # Quick macOS check
bash Verification/mac.sh    # SwiftPM and Xcode Release
bash Verification/ios.sh    # Unsigned arm64 build and separate client link
```

The [measurement notes](Docs/RAW9.md) explain the RAW controls, comparisons, memory budget and test limits. iOS validation covers compilation and linking. On-device performance and the provisional 640 MiB encoder allowance still need measurement.

## Android (Vulkan 1.1 Compute + CPU)

The [`android/`](android/) subdirectory provides the Android NDK / Gradle library module (`:engine`, `io.truelinear.dng.TrueLinearDNG`, API 29+, `arm64-v8a` & `x86_64`, 16 KB page-aligned) with:

- **Vulkan 1.1 Compute backend** with embedded, `spirv-val`-verified SPIR-V shaders (no Vulkan SDK or `glslc` required at build time) and runtime `dlopen("libvulkan.so")` loading;
- **Automatic CPU fallback** (`Backend.AUTO` -> Vulkan 1.1 when available, otherwise multi-threaded CPU);
- **Bounded `576×320` tile streaming** for 12 MP -> 24 MP / 48 MP reconstruction, optical diffusion/glow/halation, Day 7 highlight shoulder, and tetrahedral 3D `.cube` LUTs.

See [`android/README.md`](android/README.md) for Kotlin/JNI usage, shader regeneration, and build verification details.

[MIT license](LICENSE)
