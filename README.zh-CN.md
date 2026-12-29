# TrueLinearDNG

[English](README.md) · [Android 适配（Vulkan 1.1 / CPU）](android/README.md) · [RAW 9 实测说明](Docs/RAW9.zh-CN.md) · [MIT](LICENSE)

TrueLinearDNG 是一个面向 Apple 平台的 Swift 与 Metal 图像处理包。输入一张兼容的 1200 万像素 Apple ProRAW 或 Project Indigo DNG，就能读取场景线性 Display P3 画布，也可以直接导出约 2400 万或 4800 万像素的 10 位 Display P3 HEIF。

重建算法为每个输出像素取邻近的 12 个采样点。整个过程在本机完成，无需训练模型、网络服务或第三方依赖。两个输出档位都从同一张原片重采样，拍摄时记录的细节取决于输入。

| 项目 | 要求与输出 |
| --- | --- |
| 系统 | macOS 27.0+ 或 iOS 27.0+，需要 Metal 和兼容的 Core Image RAW 9 解码器 |
| 输入 | 单张本地 `.dng`，最多 1300 万像素，单边不超过 8192 像素 |
| 编辑 | 24 MP RGBA16Float 画布，保留传感器行序，方向单独记录 |
| 导出 | 已转正的 10 位 Display P3 `.heic` 或 `.heif`，质量系数 0.95 |

**48 MP 指输出档位。** 以 4032 × 3024 输入为例，方向变换前的两档尺寸分别为 5702 × 4276 和 8064 × 6048。原生 4800 万像素 DNG 超出输入上限。

## 添加依赖

在 Xcode 中添加本仓库的 Swift Package，选择 **DNGLinearEngine**，并保留随库提供的资源包。如果本地仓库与调用方项目位于同一目录，在 `Package.swift` 的两处依赖列表中分别添加以下条目。

```swift
// Package dependencies
.package(path: "../TrueLinearDNG")

// Target dependencies
.product(name: "DNGLinearEngine", package: "TrueLinearDNG")
```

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

## 在本机验证

使用装有 Xcode 和 Metal 工具链的 Apple 芯片 Mac。iOS 检查还需 Python 3。测试会在本机生成所需的 DNG 和 LUT。

```sh
swift test -c release       # 快速运行 macOS 测试
bash Verification/mac.sh    # SwiftPM 和 Xcode Release
bash Verification/ios.sh    # 无签名 arm64 构建及独立客户端链接
```

[实测说明](Docs/RAW9.zh-CN.md)列出了 RAW 控制、对照方法、内存预算和验证边界。iOS 已验证编译与链接，真机性能和暂定的 640 MiB 编码预留仍需实测。

## Android（Vulkan 1.1 Compute + CPU）

[`android/`](android/) 子目录提供完整的 Android Gradle / NDK 库模块（`:engine`，`io.truelinear.dng.TrueLinearDNG`，API 29+，`arm64-v8a` & `x86_64`，满足 16 KB 页对齐）：

- **Vulkan 1.1 Compute 加速**：内嵌已通过 `spirv-val` 校验的 SPIR-V 字节码（下游构建无需 Vulkan SDK 或 `glslc`），运行时 `dlopen("libvulkan.so")` 动态加载；
- **无感 CPU 自动回退**：默认 `Backend.AUTO` 优先 Vulkan 1.1，不兼容或无 GPU 环境自动回退多线程 CPU；
- **`576×320` 分块流式管线**：覆盖 12 MP -> 24 MP / 48 MP 12-tap EASU 重建、低频光学（柔光/辉光/光晕）、Day 7 高光肩部与四面体 3D `.cube` LUT。

Kotlin / JNI 调用方式与离线验证详情见 [`android/README.md`](android/README.md)。

[MIT 许可证](LICENSE)
