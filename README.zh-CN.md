# TrueLinearDNG

[![Platform](https://img.shields.io/badge/Platform-macOS%2FiOS%2027%2B%20%7C%20Android%20API%2029%2B-111111)](README.zh-CN.md)
[![Swift & Metal](https://img.shields.io/badge/Apple-Swift%20%2F%20Metal-F05138)](Package.swift)
[![Vulkan 1.1](https://img.shields.io/badge/Android-Vulkan%201.1%20%2F%20CPU-AC162C)](android/README.md)
[![Release v0.1.0](https://img.shields.io/badge/Release-v0.1.0-0969DA)](https://github.com/alfred8huang/TrueLinearDNG/releases/tag/v0.1.0)
[![License: MIT](https://img.shields.io/badge/License-MIT-2ea44f)](LICENSE)

[English](README.md) · [RAW 9 实测说明](Docs/RAW9.zh-CN.md) · [Indigo 真机对照](Docs/Indigo.zh-CN.md) · [Android 模块](android/README.md) · [MIT](LICENSE)

TrueLinearDNG 是一个不依赖机器学习模型的场景线性 DNG 重建与调色引擎，面向 Apple 平台（Swift 与 Metal）和 Android 平台（C++17、Vulkan 1.1 Compute 与 CPU 回退）。输入一张兼容的 1200 万像素 Apple ProRAW 或 Project Indigo DNG，就能读取场景线性 Display P3 画布，也可以直接导出约 2400 万或 4800 万像素的 10 位 Display P3 HEIF。

重建算法为每个输出像素取邻近的 12 个采样点。整个过程在本机完成，无需训练模型或网络服务。两个输出档位都从同一张原片重采样，拍摄时记录的细节取决于输入。

## 样张对比

| ProRAW 原图 | TrueLinearDNG + 3D LUT |
| :---: | :---: |
| ![ProRAW 杯子样张](Docs/assets/sample-cup-proraw.jpg) | ![TrueLinearDNG 调色杯子样张](Docs/assets/sample-cup-graded.jpg) |
| ![ProRAW 窗景样张](Docs/assets/sample-window-proraw.jpg) | ![TrueLinearDNG 调色窗景样张](Docs/assets/sample-window-graded.jpg) |

*左侧为 12 MP Apple ProRAW 原图，右侧经零 AI 场景线性剥壳解码、12-Tap 重建、高光肩部压缩与四面体 3D LUT 调色输出。示例所用的外部 `.cube` 风格表与相框不包含在本仓库内；样张内嵌元数据已全部清空。*

## 管线概览

与直接在色调映射后的 `[0, 1]` sRGB 图像上叠加滤镜不同，TrueLinearDNG 在最终显示编码之前全程工作在扩展线性光下：

1. **全归零 RAW 剥壳解码** — 关闭额外色调曲线、`shadowBias` 暗部抬升与色域映射，保留相机原始标定（`AnalogBalance` 与镜头暗角增益）。
2. **扩展场景线性 Display P3** — 保留广色域负值与大于 `1.0` 的线性高光信息，避免过早截断。
3. **确定性 12-Tap 重建与线性光学** — 基于结构张量的 12 采样点重建（无神经网络），随后在线性光下执行可选低频柔光、辉光与光晕。
4. **高光肩部压缩与四面体 3D LUT** — 最大分量超过 `0.75` 时等比压缩 RGB 高光，并通过四面体插值执行 `65³` 线性 P3 或 `2–65³` 编码 sRGB `.cube` 查表。
5. **有界分块流式输出** — Apple 端经 Swift/Metal 输出 24 MP `RGBA16Float` 编辑画布或已转正 10 位 Display P3 HEIF（24 / 48 MP）；Android 端经 `576 × 320` 分块 Vulkan 1.1 Compute 流式计算并自动回退多线程 CPU（[`android/`](android/README.md)）。

## 平台要求与边界

| 项目 | 要求与输出 |
| --- | --- |
| Apple 平台 | macOS 27.0+ 或 iOS 27.0+，需要 Metal 和兼容的 Core Image RAW 9 解码器（无第三方包依赖） |
| Android 平台 | Android API 29+（`arm64-v8a`、`x86_64`），C++17 / JNI / Kotlin，Vulkan 1.1 Compute 与自动 CPU 回退（[`android/README.md`](android/README.md)） |
| 输入 | 单张本地 `.dng`，最多 1300 万像素，单边不超过 8192 像素 |
| 编辑 | 24 MP RGBA16Float 画布，保留传感器行序，方向单独记录 |
| 导出 | 已转正的 10 位 Display P3 `.heic` 或 `.heif`，质量系数 0.95（Apple） |

**48 MP 指输出档位。** 以 4032 × 3024 输入为例，方向变换前的两档尺寸分别为 5702 × 4276 和 8064 × 6048。原生 4800 万像素 DNG 超出输入上限。

## 添加依赖（Apple / SwiftPM）

在 Xcode 中添加本仓库的 Swift Package，选择 **DNGLinearEngine**，并保留随库提供的资源包。在 `Package.swift` 中使用 Release 标签引入远程依赖：

```swift
// Package dependencies
.package(url: "https://github.com/alfred8huang/TrueLinearDNG.git", from: "0.1.0")

// Target dependencies
.product(name: "DNGLinearEngine", package: "TrueLinearDNG")
```

<details>
<summary>本地检出路径依赖（本地开发示例）</summary>

```swift
// Package dependencies
.package(path: "../TrueLinearDNG")

// Target dependencies
.product(name: "DNGLinearEngine", package: "TrueLinearDNG")
```

</details>

## 导出 HEIF

在后台队列执行同步渲染。输出目录必须存在，请使用新文件名。引擎会拒绝覆盖已有文件。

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

从返回值的 `delivered` 字段读取实际导出档位。示例在内存不足时允许从原始 DNG 重试一次 24 MP，省略回调则默认取消。批量导出时可以复用引擎。每个引擎一次只处理一张图，并发调用会抛出 `EngineError.busy`。

## 读取线性像素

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

画布原点在传感器坐标的左上角。借用的指针只在闭包执行期间有效，跨出闭包前请复制所需数据。导出前释放画布能降低内存峰值。

| 阶段 | 像素含义 |
| --- | --- |
| `.sceneLinear` | 可选光学处理后的扩展线性 Display P3，能保留负值和大于 1 的分量。 |
| `.gradedLinear` | 高光压缩和 LUT 之后、显示编码之前的线性 Display P3。 |
| HEIF | 调色结果经过限幅、显示编码、RGB10 打包、方向变换和有损压缩。 |

默认光学强度为柔光 0.12、辉光 0.25、光晕 0.10，可用 `.off` 关闭。默认 LUT 为恒等表，调色路径仍会压缩高光。

## 选择 LUT 的颜色空间

| 初始化方法 | 输入与输出 | 网格 |
| --- | --- | --- |
| `ColorLUT(contentsOf:)` | 线性 Display P3 | 65³ |
| `ColorLUT(sRGBContentsOf:)` | 已经过传递函数编码的 sRGB | 每轴 2 至 65 个节点 |

请根据制表方的说明选择入口。网格大小和文件名无法确定颜色空间。两条路径都读取红色变化最快的三维 `.cube` 文件，采用四面体插值。sRGB 路径先转换原色、限定 SDR 范围并编码，查表后再解码回线性 P3。部分广色域颜色会失去区分度。解析异常会抛出 `invalidLUT`。

## Android 模块（Vulkan 1.1 Compute 与 CPU）

[`android/`](android/) 子目录提供独立的 Android Gradle / NDK 库模块（`:engine`，`io.truelinear.dng.TrueLinearDNG`，API 29+，`arm64-v8a` & `x86_64`，满足 16 KB 页对齐），实现同源的场景线性重建、低频光学、Day 7 高光肩部与四面体 3D `.cube` LUT 管线：

- **Vulkan 1.1 Compute 加速**：6 个 GLSL 450 着色器均已通过 `spirv-val` 校验并内嵌于 `android/engine/src/main/cpp/vk_shaders_spv.hpp`（下游构建无需 Vulkan SDK 或 `glslc` 插件），运行时通过 `dlopen("libvulkan.so")` 动态加载。
- **无感 CPU 自动回退（`Backend.AUTO`）**：优先使用 Vulkan 1.1 Compute，不兼容设备或模拟器自动回退多线程 CPU，无额外静态链接依赖。
- **`576 × 320` 有界分块流式计算**：覆盖 12 MP → 24 MP / 48 MP 重建、低频光学（柔光 / 辉光 / 光晕）、高光肩部与 3D `.cube` LUT，避免 48 MP 整幅 GPU 纹理分配与移动端看门狗超时。

Gradle 接入步骤、Kotlin / JNI 调用方式与着色器重编译说明请参见 [`android/README.md`](android/README.md)。

## 在本机验证

使用装有 Xcode 和 Metal 工具链的 Apple 芯片 Mac。iOS 检查还需 Python 3。测试会在本机生成所需的 DNG 和 LUT。

```sh
swift test -c release       # 快速运行 macOS 测试
bash Verification/mac.sh    # SwiftPM 和 Xcode Release
bash Verification/ios.sh    # 无签名 arm64 构建及独立客户端链接
```

[实测说明](Docs/RAW9.zh-CN.md)列出了 RAW 控制、对照方法、内存预算和验证边界。iOS 已验证编译与链接，真机性能和暂定的 640 MiB 编码预留仍需实测。Android 端的 Gradle 构建与真机 Vulkan 实测在 [`android/`](android/README.md) 下单独进行。

[MIT 许可证](LICENSE)
