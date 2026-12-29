# TrueLinearDNG-Android (Vulkan 1.1 Compute + CPU Fallback)

Android / cross-platform C++17 & Kotlin library for 12MP DNG → 24MP/48MP scene-linear Display P3 reconstruction, low-frequency linear optics, Day 7 highlight shoulder, and tetrahedral 3D `.cube` LUT grading (both 65³ linear Display P3 and N³ encoded sRGB).

## Why Low Migration Cost

- **Drop-in Backend Selection (`Backend.AUTO`)**: Identical C++ (`tl::Pipeline`) and Kotlin (`TrueLinearDNG`) APIs. Automatically uses **Vulkan 1.1 Compute** on capable GPUs and falls back transparently to multi-threaded CPU on emulators or older drivers.
- **Zero Shader Build Plugins**: All 6 GLSL 450 compute shaders are precompiled and validated (`spirv-val --target-env vulkan1.1`) into `engine/src/main/cpp/vk_shaders_spv.hpp`. Integrators do **not** need `glslc` or Vulkan SDK Gradle plugins (run `python3 tools/compile_shaders.py` only if modifying `.comp` sources).
- **Zero Static `libvulkan.so` / VMA / Vulkan-HPP Dependencies**: Loads `libvulkan.so` at runtime via `dlopen` (`libdl`), keeping `libtruelinear.so` dynamic dependencies limited to `libc`, `libm`, and `libdl`.
- **Android GPU Compatibility**: Uses Vulkan 1.1 core only (`std430` storage buffers + `packHalf2x16`/`unpackHalf2x16`, FP32 internal math with `precise` non-contracted operations) and bounded **576×320 tile streaming** so 48MP never allocates a full-frame GPU texture or triggers mobile GPU TDR watchdogs.

## Repository Map

```text
TrueLinearDNG-Android/
├── settings.gradle.kts / build.gradle.kts     # Standard Android Library Gradle root
├── engine/
│   ├── build.gradle.kts                       # Android Library AAR (minSdk 29, arm64-v8a + x86_64)
│   └── src/main/
│       ├── AndroidManifest.xml                # Optional Vulkan 1.1 feature declaration
│       ├── java/io/truelinear/dng/
│       │   └── TrueLinearDNG.kt               # Public Kotlin API (Auto/Vulkan/CPU)
│       └── cpp/
│           ├── CMakeLists.txt                 # Host + Android NDK + TL_PORTABLE build
│           ├── decode.cpp / image.hpp / p3.hpp
│           ├── reconstruct.hpp / optics.cpp / look.hpp / look.cpp
│           ├── pipeline.hpp / pipeline.cpp    # Unified Pipeline (Vulkan or CPU)
│           ├── vk_min.h                       # Self-contained Vulkan 1.1 C ABI subset
│           ├── vk_backend.hpp / vk_backend.cpp# Dynamic Vulkan 1.1 tile-streaming backend
│           ├── vk_shaders_spv.hpp             # Embedded validated SPIR-V bytecode
│           ├── shaders/*.comp                 # GLSL 450 compute shader sources
│           └── jni.cpp                        # JNI bridge for TrueLinearDNG.kt
├── tests/
│   ├── vk_verify.cpp                          # Vulkan vs CPU full-frame pixel-accuracy verifier
│   ├── compare.cpp / probe.cpp                # Reference tile comparison & DNG probe
└── tools/
    ├── compile_shaders.py                     # Recompile & spirv-val shaders -> vk_shaders_spv.hpp
    └── portable/                              # Standalone Clang Android cross-compile toolchain
```

## Quick Integration (Android Gradle)

Include `:engine` in your app's `settings.gradle.kts` and depend on `project(":engine")`:

```kotlin
TrueLinearDNG.open(dngFile.absolutePath).use { src ->
    val options = TrueLinearDNG.RenderOptions(
        cubePath = lutFile.absolutePath,
        encodedSrgbLut = true,
        optics = TrueLinearDNG.Optics.MEDIUM,
        backend = TrueLinearDNG.Backend.AUTO,
    )
    val previewBitmap = src.renderPreview(options = options, longestEdge = 1800)
    val canvas24 = src.renderCanvas24(stage = TrueLinearDNG.Stage.GRADED_LINEAR, options = options)
}
```
