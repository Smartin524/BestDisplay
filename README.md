# Best Display

为任意显示器带来 HiDPI 清晰缩放的 macOS 菜单栏应用。

*A macOS menu bar app that brings sharp HiDPI scaling to any display.*

很多 2K / 1080p 外接显示器在 macOS 上没有 Retina（HiDPI）模式，调大字体只能用模糊的非整数缩放。Best Display 会创建一块 2 倍分辨率的虚拟显示器，把桌面按 2x 渲染后再镜像到你的实体面板上，在任何"看起来像"的尺寸下文字都保持清晰。

## 功能

- **HiDPI 清晰缩放**：一键开启，用滑块在"文字更大 ↔ 空间更大"之间切换尺寸。
- **自动开启**：对没有自带 Retina 模式的外接显示器默认开启 HiDPI，并记住每块显示器的设置；插拔后自动恢复。
- **刷新率**：开不开 HiDPI 都能切换。
- **远控模式**：把显示比例调成你远控它的那台 Mac（如 MacBook Air 13″/15″、16:10、3:2）的形状，远控画面铺满、没有黑边。
- **软件调光**：通过伽马调节亮度（暂不支持硬件 DDC）。
- **开机自启**，退出时自动恢复原来的显示状态。

## 系统要求

- macOS 26 或更高（界面使用 Liquid Glass）
- Swift 5.9+ / Xcode 26 命令行工具

## 编译与运行

```bash
./build.sh
open BestDisplay.app
```

`build.sh` 会编译 release 版本，打包成只在菜单栏显示（无 Dock 图标）的 `BestDisplay.app`，并做 ad-hoc 签名。

开发时也可以直接运行：

```bash
swift run
```

### 调试参数

| 参数 | 作用 |
|---|---|
| `--probe` | 创建一块虚拟显示器并打印 macOS 提供的模式，不镜像、不影响屏幕 |
| `--selftest` | 在第一块显示器上开启 HiDPI、切换尺寸、再关闭（会实际改动屏幕） |
| `--selftest-refresh` | 切换刷新率后恢复（会实际改动屏幕） |
| `--selftest-external` | 在应用外部切换分辨率，检查界面能否跟上（会实际改动屏幕） |

设置环境变量 `BD_DEBUG=1` 可输出开启 HiDPI 过程中的调试信息。

## 原理

1. 用 CoreGraphics 的私有类 `CGVirtualDisplay` 创建一块约 220 ppi 的虚拟显示器，提供一组 2x 的"看起来像"尺寸（与 Sidecar、DeskPad 等使用的是同一套接口）。
2. 把实体面板保持在原生分辨率，并设为镜像这块虚拟显示器。
3. macOS 以 2x 渲染虚拟显示器，再缩放到面板上，因此文字和界面始终是 Retina 级别的清晰度。

## 注意事项

- 依赖**私有 API**，无法上架 Mac App Store，未来的 macOS 更新可能使其失效。
- 应用只做了 ad-hoc 签名，从网上下载的副本首次打开会被 Gatekeeper 拦截，需要在"系统设置 → 隐私与安全性"中允许，或自行编译。
- 软件调光会覆盖伽马表，可能与夜览、原彩显示等功能相互影响。

## 许可证

[MIT](LICENSE)
