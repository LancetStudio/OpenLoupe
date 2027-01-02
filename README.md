<div align="center">

# OpenLoupe

**Native whole-slide pathology & multiplex fluorescence viewer for Mac, iPhone, and iPad (Swift 6 & Metal)**  
**原生全景病理与多重免疫荧光切片阅片器（纯 Swift 6 与 Metal）**

[![CI](https://github.com/LancetStudio/OpenLoupe/actions/workflows/ci.yml/badge.svg)](https://github.com/LancetStudio/OpenLoupe/actions/workflows/ci.yml)
[![Release](https://img.shields.io/github/v/release/LancetStudio/OpenLoupe?color=3478F6)](https://github.com/LancetStudio/OpenLoupe/releases/latest)
[![License: Apache-2.0](https://img.shields.io/badge/License-Apache_2.0-blue.svg)](LICENSE)
[![Platforms](https://img.shields.io/badge/Platforms-macOS%2014%2B%20%7C%20iOS%2017%2B%20%7C%20iPadOS%2017%2B-111827)](https://lancet.studio/product/openloupe/)

[Website · 官网](https://lancet.studio/product/openloupe/) · [App Store](https://apps.apple.com/cn/app/openloupe/id6807307810) · [Releases · 下载](https://github.com/LancetStudio/OpenLoupe/releases) · [Support · 支持](mailto:support@lancet.studio)

<br />

<img src="https://lancet.studio/assets/images/openloupe/openloupe-fluorescence-en.webp" alt="OpenLoupe multiplex fluorescence viewer on macOS" width="92%" />

</div>

<details name="lang">
<summary><strong>简体中文（点击原地切换）</strong></summary>

OpenLoupe 是适用于 Mac、iPhone 和 iPad 的全景病理与多重免疫荧光切片阅片器，基于 **Swift 6、SwiftUI 与 Metal** 构建。

**Apache-2.0 开源 · 纯原生 Swift 与 Metal · 切片在设备上处理**

> **科研与教学用途声明：** OpenLoupe 仅用于医学科研、教学与一般显微图像浏览，**并非医疗器械，不可用于临床病理诊断**。

## 支持的切片格式

| 格式 | 扩展名 / 入口 | 支持能力 |
|---|---|---|
| **3DHISTECH MIRAX** | `.mrxs`（配同名数据文件夹）、`Slidedat.ini` 或直接拖入文件夹 | 明场 RGB 与多通道免疫荧光（支持 `FilterLevel_0`、`FilterLevel_1` 等多组通道打包）、金字塔层级、缩略图 / 宏观图 / 标签图 |
| **Aperio SVS** | `.svs` | 分块 JPEG（含 `JPEGTables` 合并与 RGB/YCbCr 色彩校准）及 JPEG 2000（`33003`/`33005`）、金字塔层级、`MPP` / `AppMag`、缩略图 / 标签 / 宏观图 |
| **滨松 Hamamatsu NDPI** | `.ndpi` | 多倍率金字塔层级（`SourceLens`）、宏观图 / 导航图、物理像素分辨率 |
| **OME-TIFF** | `.ome.tif`、`.ome.tiff` | 经典 TIFF 与 64 位 BigTIFF、8-bit / 16-bit 多通道荧光堆叠、OME-XML 通道伪彩与激发/发射波长、SubIFD 金字塔 |
| **金字塔 TIFF / BigTIFF** | `.tif`、`.tiff`、`.btf`、`.tf8` | 分块（Tiled）与分条（Stripped）布局，支持无压缩、LZW、Deflate/Zlib、PackBits、JPEG、JPEG 2000 与水平差分预测（Predictor 2） |

## 核心特性

- **原生 Metal GPU 瓦片渲染：** 按需渲染（静止时不持续循环重绘），支持低分辨率父瓦片平滑过渡，以及不限通道数的硬件叠加荧光混合。
- **多重免疫荧光调色面板：** 单通道显隐开关、**Solo（`S`）单通道显示**、常用荧光伪彩预设（DAPI 蓝、520 绿、570 黄、620 橙/品红、690 红、青、白）、实时黑场/白场（Min/Max）与 Gamma 滑杆、一键**自动对比度**——主画布基于已缓存纹理在 GPU 实时刷新，导航图在短暂防抖后同步更新。
- **iPhone 和 iPad：** 支持从“文件”打开切片或 MRXS 数据文件夹。单指拖动平移，双指捏合或双击缩放，轻点隐藏或显示工具栏。窄屏时在下方调节通道，宽屏时通过侧栏调节。可将当前视野、框选区域或固定尺寸取景保存至“文件”或直接共享为 PNG / TIFF（长边上限 4096 像素）。在“框选截图”中拖动选框内部可移动位置，拖动边或角可调整大小；支持按像素锁定尺寸，已校准切片可按微米锁定。选定截图文件夹后，轻点相机按钮即可按序保存。
- **原生 macOS 手势与快捷键：** 鼠标滚轮光标定点放大/缩小（全面兼容普通滚轮、平滑滚轮与妙控鼠标）、触控板双指捏合缩放、左键拖曳平移、双击放大，以及常用快捷键（`⌘+`、`⌘-`、`⌘0` 适配窗口、`⌘1` 1:1 像素、`M` 导航图、`H` 隐藏浮层、`⌥⌘I` 侧栏）。用 `⌥[` 和 `⌥]` 逐个比较通道。框选后按 `⌥⌘F` 放大选区，再按一次返回原视野。
- **校准比例尺与交互导航图：** 根据切片 `MPP` 元数据自动换算实时 µm/mm 比例尺；右下角微缩导航图支持点击与拖动快速跳转视野。
- **Mac 统一「截图与导出」面板（`⌘E` / `C`）：** 工具栏单一相机按钮呼出非模态悬浮面板，统一集成 **当前视野 / 框选 / 固定尺寸**（`px` 固定像素取景框与 `µm` 真实组织物理尺寸双模式）、`1×`/`2×`/`4×`/原始 `1:1` 分辨率、PNG/TIFF 无损格式、校准比例尺嵌入，以及显眼的 **自定义文件名输入** 与 **保存位置切换**（支持每次弹窗自选路径改名，或一键设固定目录按序自动保存不覆盖），并保留快捷保存（`⌘S`）、另存为（`⇧⌘S`）与无损复制（`⇧⌘C`）。
- **原生中英双语实时切换（跟随系统 / 简体中文 / English）：** 完整覆盖全部界面、菜单栏与提示文案，支持在欢迎页工具栏、阅片工具栏、「显示 → 语言」或「设置（`⌘,`）」中随时无重启即时切换。
- **本地处理：** OpenLoupe 在本机设备上解码和渲染切片。Mac 版启用 App Sandbox 且未申请网络权限；iPhone 和 iPad 上的“文件”会按系统已配置的存储提供程序下载或同步文件。

## 下载与安装

- **GitHub Releases（免费开源版）：** `main` 分支源码遵循 `Apache-2.0`，可前往 [Releases](https://github.com/LancetStudio/OpenLoupe/releases) 下载通用架构 `.dmg`（同时支持 Apple Silicon 与 Intel Mac；各历史版本协议以对应 Release 标注为准）。
  - GitHub 开源版未附带苹果开发者签名。首次打开时若系统提示「无法验证开发者」，请前往 **系统设置 → 隐私与安全性** 点击 **「仍要打开」**，或在终端执行：
    ```bash
    xattr -dr com.apple.quarantine /Applications/OpenLoupe.app
    ```
- **App Store / TestFlight（官方签名通用购买版）：** 已上架 [App Store](https://apps.apple.com/cn/app/openloupe/id6807307810)，支持 Mac、iPhone 与 iPad，提供苹果官方签名与自动更新，支持 3 天全功能免费试用与一次性永久买断（此前付费购买 1.0.x 版本的老用户自动保留永久买断权益）。

## 工程架构

- **`Sources/OpenLoupeCore`** — 纯 Swift 切片解码引擎，仅依赖苹果系统框架（`ImageIO`、`CoreGraphics`、`Foundation`、`zlib`），可通过 SwiftPM 独立测试（`swift test`）。
- **`Sources/OpenLoupeApp`** — SwiftUI + Metal 应用，支持 macOS 14+（Apple 芯片和 Intel）、iOS 17+ 和 iPadOS 17+。

## 从源码编译与测试

### 运行核心解码单元测试（SwiftPM）
```bash
swift test
```

### 使用 Xcode 编译运行
1. 用 Xcode 打开 `OpenLoupe.xcodeproj`，选择 **OpenLoupe** scheme。
2. 选中 Mac、iPhone 或 iPad，按 **⌘R** 运行。移动端可直接选择模拟器，真机运行需配置签名。

### 配置本地签名（用于打包上架 App Store）
```bash
cp Config/LocalSigning.xcconfig.example Config/LocalSigning.xcconfig
```
在 `Config/LocalSigning.xcconfig`（已加入 `.gitignore`，不会提交到公开仓库）中填写自己的 `DEVELOPMENT_TEAM` 与 `PRODUCT_BUNDLE_IDENTIFIER`；如需构建包含 StoreKit 的 App Store 渠道包，请同时设置 `OPENLOUPE_CHANNEL = appstore`（默认渠道为 `github` 免费开源版，不含 StoreKit），再于 Xcode 执行 `Product → Archive`。

### 在 macOS 沙盒下打开 `.mrxs` 切片
每张 `.mrxs` 切片由一个 `.mrxs` 索引文件和同名的配套数据文件夹（含 `Slidedat.ini`、`Index.dat`、`Data*.dat`）组成，二者须放在同一目录下。在沙盒模式下：
- **最简便方式：** 直接把**同名数据文件夹**拖进 OpenLoupe 窗口即可一步打开；
- **或者：** 打开 `.mrxs` 文件后，在系统弹出的文件夹授权框中点一次允许读取同名文件夹。

## 开源协议与商标声明

本项目基于 **Apache License 2.0（`Apache-2.0`）** 开源，详见 [LICENSE](LICENSE)、[NOTICE](NOTICE) 与 [SECURITY.md](SECURITY.md)。

- **商标与品牌边界（Apache-2.0 第 6 条）**：`Apache-2.0` **仅开源源代码**，**不授予**使用 **Lancet Studio** 名称与 Logo、**OpenLoupe** 产品名、官方应用图标、商店截图及官方 Bundle ID 的许可。第三方编译、分叉或再分发须替换上述品牌标识并保留版权声明，详见 [TRADEMARKS.md](TRADEMARKS.md)。
- **参与贡献与商店发行**：Copyright © 2026–2027 Lancet Studio。非常欢迎直接提交 Pull Request 参与共建（依据 Apache-2.0 第 5 条自动授权，**无需签署书面 CLA**），合入的贡献可同时惠及 GitHub 免费开源版与官方 App Store 版，详见 [CONTRIBUTING.md](CONTRIBUTING.md)。

</details>

<details name="lang" open>
<summary><strong>English</strong></summary>

OpenLoupe is a whole-slide pathology and multiplex fluorescence viewer for Mac, iPhone, and iPad, built with **Swift 6, SwiftUI, and Metal**.

**Apache-2.0 Licensed · Pure Native Swift & Metal · On-device slide processing**

> **Research & Educational Use Only:** OpenLoupe is designed exclusively for scientific research, teaching, and general microscopy image inspection. It is **not** a medical device and must **not** be used for clinical diagnosis.

## Supported Formats

| Format | Extensions | Capabilities |
|---|---|---|
| **3DHISTECH MIRAX** | `.mrxs` (+ companion folder), `Slidedat.ini`, or folder drop | Brightfield RGB & multi-channel fluorescence (`FilterLevel_0`, `FilterLevel_1`, …), pyramid levels, thumbnail/macro/label |
| **Aperio SVS** | `.svs` | Tiled JPEG (`JPEGTables` + RGB/YCbCr) & JPEG 2000 (`33003`/`33005`), pyramid levels, `MPP` / `AppMag`, thumbnail/label/macro |
| **Hamamatsu NDPI** | `.ndpi` | Multi-resolution magnification levels (`SourceLens`), macro/map images, physical resolution |
| **OME-TIFF** | `.ome.tif`, `.ome.tiff` | Classic TIFF & BigTIFF (64-bit), 8-bit & 16-bit multi-channel fluorescence stacks, OME-XML channel colors & wavelengths, SubIFD pyramids |
| **Pyramidal TIFF / BigTIFF** | `.tif`, `.tiff`, `.btf`, `.tf8` | Tiled & stripped layouts, Uncompressed, LZW, Deflate/Zlib, PackBits, JPEG, JPEG 2000, Horizontal Predictor (`2`) |

## Key Features

- **Native Metal GPU Tile Rendering:** On-demand rendering (no continuous render loop while idle) with progressive ancestor tile fallback and unlimited-channel hardware-additive fluorescence blending.
- **Multiplex Fluorescence Inspector:** Per-channel visibility toggle, **Solo (`S`)** mode, fluorophore pseudocolor presets (DAPI, 520 Green, 570 Yellow, 620 Orange/Magenta, 690 Red, Cyan, White), real-time Min/Max black & white levels, Gamma slider, and one-click **Auto-Contrast** — the main canvas updates immediately on the GPU from cached tile textures while the minimap refreshes after a short debounce.
- **iPhone and iPad:** Open slides or MRXS data folders in Files. Drag to pan, pinch or double-tap to zoom, and tap to hide or show controls. Channel controls sit below the slide on compact screens and alongside it in wider windows. Export or share the view, a selection, or a fixed frame as PNG or TIFF (up to 4096 pixels on the longest edge). In Region Capture, drag inside the frame to move it or drag an edge or corner to resize. Lock the size in pixels or, on calibrated slides, in microns. Choose a screenshot folder and tap the camera to save consecutively numbered images.
- **Fluid macOS Navigation:** Mouse-wheel & smooth-scroll cursor-anchored zoom (standard, smooth-scroll & Magic Mouse), trackpad pinch-to-zoom, click-and-drag pan, double-click zoom, and keyboard shortcuts (`⌘+`, `⌘-`, `⌘0` Fit, `⌘1` 1:1, `M` Minimap, `H` HUD, `⌥⌘I` Inspector). Use `⌥[` and `⌥]` to compare channels. Press `⌥⌘F` to zoom to a selection and again to return.
- **Calibrated Scale Bar & Minimap:** Live µm/mm scale bar derived from slide `MPP` metadata and interactive click/drag overview minimap.
- **Unified Mac Capture & Export (`⌘E` / `C`):** A single toolbar button opens the non-modal floating capture panel with **Current View**, **Region** marquee, and **Fixed Size** (`px` fixed viewfinder or `µm` tissue-calibrated size) modes, `1×`/`2×`/`4×`/native `1:1` resolution presets, lossless PNG/TIFF format, calibrated scale bar burn-in, live **File Name** input, and visible **Save Location** switcher (ask each time via native Save dialog or one-click auto-save to a fixed folder with sandboxed bookmark & non-overwriting numbering), plus quick save (`⌘S`), Save As (`⇧⌘S`), and lossless clipboard copy (`⇧⌘C`).
- **Bilingual Interface (`System Default` / `简体中文` / `English`):** Full Simplified Chinese & English UI with instant live switching from the Welcome toolbar, `View → Language`, or `Settings (⌘,)`.
- **Local Processing:** OpenLoupe decodes and renders slides on the device. The Mac app runs in App Sandbox without a network entitlement. On iPhone and iPad, Files can download or sync files through the storage provider you choose.

## Download

- **GitHub Releases (Free, Unsigned):** Source on `main` is licensed under `Apache-2.0`. Download the universal macOS `.dmg` (`Apple Silicon + Intel`) from [Releases](https://github.com/LancetStudio/OpenLoupe/releases) (historical releases state their respective license).
  - Because GitHub builds are unsigned, macOS Gatekeeper may display an *"Unidentified Developer"* prompt on first launch. Open **System Settings → Privacy & Security → Open Anyway**, or run:
    ```bash
    xattr -dr com.apple.quarantine /Applications/OpenLoupe.app
    ```
- **App Store / TestFlight (Signed, Universal Purchase):** Available on the [App Store](https://apps.apple.com/cn/app/openloupe/id6807307810) for Mac, iPhone, and iPad with automatic updates, a 3-day full-feature free trial, and a one-time lifetime unlock (existing paid 1.0.x Mac App Store buyers remain permanently unlocked automatically).

## Architecture

- **`Sources/OpenLoupeCore`** — Pure-Swift slide decoding library using only Apple system frameworks (`ImageIO`, `CoreGraphics`, `Foundation`, `zlib`). Independently testable via Swift Package Manager (`swift test`).
- **`Sources/OpenLoupeApp`** — SwiftUI + Metal application for macOS 14+ (Apple silicon and Intel), iOS 17+, and iPadOS 17+.

## Build & Test

### Run Core Decoder Tests (SwiftPM)
```bash
swift test
```

### Build and Run in Xcode
1. Open `OpenLoupe.xcodeproj` in Xcode and select the **OpenLoupe** scheme.
2. Choose My Mac, iPhone, or iPad as the destination and press **⌘R**. For mobile testing, use a simulator or configure signing for your device.

### Configure Local Signing for App Store Distribution
```bash
cp Config/LocalSigning.xcconfig.example Config/LocalSigning.xcconfig
```
Edit `Config/LocalSigning.xcconfig` (gitignored) with your own `DEVELOPMENT_TEAM` and `PRODUCT_BUNDLE_IDENTIFIER`. To build the App Store channel with StoreKit enabled, also set `OPENLOUPE_CHANNEL = appstore` (the default channel is `github`, which unlocks all features without StoreKit), then archive (`Product → Archive`) in Xcode.

### Opening `.mrxs` Slides Under App Sandbox
Every `.mrxs` slide consists of a `.mrxs` index file paired with a same-name companion folder containing `Slidedat.ini`, `Index.dat`, and `Data*.dat`. Under macOS App Sandbox:
- Drag the companion folder directly into OpenLoupe (fastest — grants folder access in one step), **or**
- Open the `.mrxs` file and grant one-time read permission when prompted for its companion folder.

## License & Trademarks

Apache License, Version 2.0 (`Apache-2.0`) — see [LICENSE](LICENSE), [NOTICE](NOTICE), and [SECURITY.md](SECURITY.md).

- **Trademarks & Brand Assets (Apache-2.0 § 6)**: `Apache-2.0` applies **only to the source code**. It does **not** grant permission to use the **Lancet Studio** name/logo, the **OpenLoupe** product name, official app icons, screenshots, or bundle identifiers. Third-party builds, forks, or redistributions must replace these brand assets and retain required notices — see [TRADEMARKS.md](TRADEMARKS.md).
- **App Store Releases & Contributions**: Copyright © 2026–2027 Lancet Studio. Pull requests are warmly welcomed under `Apache-2.0` (no CLA required); accepted contributions may be included in both the GitHub open-source edition and official App Store releases — see [CONTRIBUTING.md](CONTRIBUTING.md).

</details>
