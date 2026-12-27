# OpenLoupe

[English](README.md) | 简体中文

OpenLoupe 是适用于 Mac、iPhone 和 iPad 的全景病理与多重免疫荧光切片阅片器，基于 **Swift 6、SwiftUI 与 Metal** 构建。

**MIT 开源 · 纯原生 Swift 与 Metal · 切片在设备上处理**

> **科研与教学用途声明：** OpenLoupe 仅用于医学科研、教学与一般显微图像浏览，**并非医疗器械，不可用于临床病理诊断**。

---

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
- **Mac 截图与固定尺寸取景（`⌘S` / `⇧⌘E` / `C`）：** 支持一键直接截取当前显示视野、在切片上自由框选并缩放微调范围，以及设定长宽进行连续一致截图（支持 `px` 固定像素取景框与 `µm` 真实组织物理尺寸双模式切换）。选定一次保存文件夹即可自动按序保存不弹窗（原生沙盒书签授权），同时支持单次另存（`⇧⌘S`）、无损复制到剪贴板（`⇧⌘C`）、PNG/TIFF 切换及校准比例尺嵌入。
- **高清视野快照导出（`⌘E`）：** 支持按 `1×`、`2×`、`4×` 分辨率无损导出当前视野或当前选区为 PNG 或 TIFF，可选嵌入校准比例尺。
- **原生中英双语实时切换（跟随系统 / 简体中文 / English）：** 完整覆盖全部界面、菜单栏与提示文案，支持在欢迎页工具栏、阅片工具栏、「显示 → 语言」或「设置（`⌘,`）」中随时无重启即时切换。
- **本地处理：** OpenLoupe 在本机设备上解码和渲染切片。Mac 版启用 App Sandbox 且未申请网络权限；iPhone 和 iPad 上的“文件”会按系统已配置的存储提供程序下载或同步文件。

## 下载与安装

- **GitHub Releases（免费开源版）：** 前往 [Releases](https://github.com/LancetStudio/OpenLoupe/releases) 下载通用架构 `.dmg`（同时支持 Apple Silicon 与 Intel Mac）。
  - GitHub 开源版未附带苹果开发者签名。首次打开时若系统提示「无法验证开发者」，请前往 **系统设置 → 隐私与安全性** 点击 **「仍要打开」**，或在终端执行：
    ```bash
    xattr -dr com.apple.quarantine /Applications/OpenLoupe.app
    ```
- **App Store / TestFlight（官方签名通用购买版）：** 支持 Mac、iPhone 与 iPad，提供苹果官方签名与自动更新，支持 3 天全功能免费试用与一次性永久买断（此前付费购买 1.0.x 版本的老用户自动保留永久买断权益）。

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

### 配置本地签名（用于打包上架 Mac App Store）
```bash
cp Config/LocalSigning.xcconfig.example Config/LocalSigning.xcconfig
```
在 `Config/LocalSigning.xcconfig`（已加入 `.gitignore`，不会提交到公开仓库）中填写自己的 `DEVELOPMENT_TEAM` 与 `PRODUCT_BUNDLE_IDENTIFIER`，再于 Xcode 执行 `Product → Archive`。

### 在 macOS 沙盒下打开 `.mrxs` 切片
每张 `.mrxs` 切片由一个 `.mrxs` 索引文件和同名的配套数据文件夹（含 `Slidedat.ini`、`Index.dat`、`Data*.dat`）组成，二者须放在同一目录下。在沙盒模式下：
- **最简便方式：** 直接把**同名数据文件夹**拖进 OpenLoupe 窗口即可一步打开；
- **或者：** 打开 `.mrxs` 文件后，在系统弹出的文件夹授权框中点一次允许读取同名文件夹。

## 开源协议

本项目基于 **MIT License** 开源，详见 [LICENSE](LICENSE)。
