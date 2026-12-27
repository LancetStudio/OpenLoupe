# OpenLoupe

English | [简体中文](README.zh-CN.md)

OpenLoupe is a whole-slide pathology and multiplex fluorescence viewer for Mac, iPhone, and iPad, built with **Swift 6, SwiftUI, and Metal**.

**MIT Licensed · Pure Native Swift & Metal · On-device slide processing**

> **Research & Educational Use Only:** OpenLoupe is designed exclusively for scientific research, teaching, and general microscopy image inspection. It is **not** a medical device and must **not** be used for clinical diagnosis.

---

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
- **Mac Screenshot & Consistent Capture (`⌘S` / `⇧⌘E` / `C`):** Capture the current viewport in one click, draw and adjust a freehand marquee region, or lock exact width × height (`px` fixed viewfinder or `µm` tissue-calibrated size) for consistent multi-panel figure captures. Supports one-click sequential auto-save to a chosen folder (sandboxed bookmark), Save As (`⇧⌘S`), lossless clipboard copy (`⇧⌘C`), PNG/TIFF format, and calibrated scale bar burn-in.
- **High-Resolution Snapshot Export (`⌘E`):** Export current viewport or active capture region at `1×`, `2×`, or `4×` resolution as lossless PNG or TIFF with optional calibrated scale bar.
- **Bilingual Interface (`System Default` / `简体中文` / `English`):** Full Simplified Chinese & English UI with instant live switching from the Welcome toolbar, `View → Language`, or `Settings (⌘,)`.
- **Local processing** — OpenLoupe decodes and renders slides on the device. The Mac app runs in App Sandbox without a network entitlement. On iPhone and iPad, Files can download or sync files through the storage provider you choose.

## Download

- **GitHub Releases (Free, Unsigned):** Download the universal macOS `.dmg` (`Apple Silicon + Intel`) from [Releases](https://github.com/LancetStudio/OpenLoupe/releases).
  - Because GitHub builds are unsigned, macOS Gatekeeper may display an *"Unidentified Developer"* prompt on first launch. Open **System Settings → Privacy & Security → Open Anyway**, or run:
    ```bash
    xattr -dr com.apple.quarantine /Applications/OpenLoupe.app
    ```
- **App Store / TestFlight (Signed, Universal Purchase):** Official Apple-signed edition for Mac, iPhone, and iPad with automatic updates, a 3-day full-feature free trial, and a one-time lifetime unlock (existing paid 1.0.x Mac App Store buyers remain permanently unlocked automatically).

## Architecture

- **`Sources/OpenLoupeCore`** — Pure-Swift slide decoding library using only Apple system frameworks (`ImageIO`, `CoreGraphics`, `Foundation`, `zlib`). Independently testable via Swift Package Manager (`swift test`).
- **`Sources/OpenLoupeApp`** — SwiftUI + Metal application for macOS 14+ (Apple silicon and Intel), iOS 17+, and iPadOS 17+.

## Build & Test

### Run Core Decoder Tests (SwiftPM)
```bash
swift test
```

### Build and run in Xcode
1. Open `OpenLoupe.xcodeproj` in Xcode and select the **OpenLoupe** scheme.
2. Choose My Mac, iPhone, or iPad as the destination and press **⌘R**. For mobile testing, use a simulator or configure signing for your device.

### Configure Local Signing for Mac App Store Distribution
```bash
cp Config/LocalSigning.xcconfig.example Config/LocalSigning.xcconfig
```
Edit `Config/LocalSigning.xcconfig` (gitignored) with your own `DEVELOPMENT_TEAM` and `PRODUCT_BUNDLE_IDENTIFIER`, then archive (`Product → Archive`) in Xcode.

### Opening `.mrxs` Slides Under App Sandbox
Every `.mrxs` slide consists of a `.mrxs` index file paired with a same-name companion folder containing `Slidedat.ini`, `Index.dat`, and `Data*.dat`. Under macOS App Sandbox:
- Drag the companion folder directly into OpenLoupe (fastest — grants folder access in one step), **or**
- Open the `.mrxs` file and grant one-time read permission when prompted for its companion folder.

## License

MIT License — see [LICENSE](LICENSE).
