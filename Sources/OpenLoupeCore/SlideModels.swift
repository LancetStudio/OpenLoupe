import CoreGraphics
import Foundation
import simd

public struct SlideViewportState: Equatable, Sendable {
    /// Center of viewport in Level-0 slide pixel coordinates.
    public var centerX: Double = 0
    public var centerY: Double = 0
    /// Screen points per Level-0 pixel. Multiply by display scale for physical pixels.
    public var scale: Double = 1.0

    public init(centerX: Double = 0, centerY: Double = 0, scale: Double = 1.0) {
        self.centerX = centerX
        self.centerY = centerY
        self.scale = scale
    }

    /// Keeps the same source pixel under a moving two-finger centroid or a stationary pointer.
    public func zoomed(scale next: Double, from previous: CGPoint, to current: CGPoint, viewSize: CGSize) -> Self {
        guard scale.isFinite, scale > 0, next.isFinite, next > 0,
              viewSize.width > 0, viewSize.height > 0 else { return self }
        let midX = viewSize.width * 0.5
        let midY = viewSize.height * 0.5
        let x = centerX + (previous.x - midX) / scale - (current.x - midX) / next
        let y = centerY + (previous.y - midY) / scale - (current.y - midY) / next
        guard x.isFinite, y.isFinite else { return self }
        return Self(centerX: x, centerY: y, scale: next)
    }

    public func visibleLevel0Rect(viewSize: CGSize) -> CGRect {
        let safeScale = max(scale, 1e-6)
        let w = Double(viewSize.width) / safeScale
        let h = Double(viewSize.height) / safeScale
        return CGRect(x: centerX - w * 0.5, y: centerY - h * 0.5, width: w, height: h)
    }
}

public enum SlideFormat: String, Sendable, CaseIterable {
    case mrxs = "3DHISTECH MRXS"
    case svs = "Aperio SVS"
    case ndpi = "Hamamatsu NDPI"
    case omeTiff = "OME-TIFF"
    case tiff = "Pyramidal TIFF"

    public var shortLabel: String {
        switch self {
        case .mrxs: return "MRXS"
        case .svs: return "SVS"
        case .ndpi: return "NDPI"
        case .omeTiff: return "OME-TIFF"
        case .tiff: return "TIFF"
        }
    }

    public var localizedName: String {
        switch self {
        case .tiff:
            return OpenLoupeLocalization.string("Pyramidal TIFF")
        case .mrxs, .svs, .ndpi, .omeTiff:
            return rawValue
        }
    }
}

public enum SlideColorMode: String, Sendable {
    case brightfieldRGB
    case fluorescenceMultiChannel
}

public struct SlideChannel: Identifiable, Hashable, Sendable {
    public let id: Int
    public let name: String
    public let defaultColor: SIMD3<Float>
    public let bitDepth: Int
    public let excitationWavelengthNm: Double?
    public let emissionWavelengthNm: Double?
    /// Logical storage group index (e.g. MRXS FilterLevel_0 -> 0, FilterLevel_1 -> 1; OME-TIFF per-channel plane -> channelIndex).
    public let planeGroup: Int
    /// Sub-plane index within `planeGroup` (e.g. R=0, G=1, B=2 for RGB-packed MRXS tiles; 0 for single-plane tiles).
    public let componentIndex: Int

    public init(
        id: Int,
        name: String,
        defaultColor: SIMD3<Float>,
        bitDepth: Int = 8,
        excitationWavelengthNm: Double? = nil,
        emissionWavelengthNm: Double? = nil,
        planeGroup: Int = 0,
        componentIndex: Int = 0
    ) {
        self.id = id
        self.name = name
        self.defaultColor = defaultColor
        self.bitDepth = bitDepth
        self.excitationWavelengthNm = excitationWavelengthNm
        self.emissionWavelengthNm = emissionWavelengthNm
        self.planeGroup = planeGroup
        self.componentIndex = componentIndex
    }
}

public struct ChannelDisplaySetting: Identifiable, Hashable, Sendable {
    public static let gammaRange: ClosedRange<Float> = 0.3...2.5

    public let id: Int
    public var name: String
    public var color: SIMD3<Float>
    public var isVisible: Bool
    /// Normalized black point in `[0, 1]`.
    public var minLevel: Float
    /// Normalized white point in `[0, 1]`, strictly greater than `minLevel`.
    public var maxLevel: Float
    /// Display gamma (`1.0` = linear, `> 1.0` brightens midtones/dim signal, `< 1.0` darkens midtones).
    public var gamma: Float

    public init(
        id: Int,
        name: String,
        color: SIMD3<Float>,
        isVisible: Bool = true,
        minLevel: Float = 0.0,
        maxLevel: Float = 1.0,
        gamma: Float = 1.0
    ) {
        self.id = id
        self.name = name
        self.color = color
        self.isVisible = isVisible
        self.minLevel = minLevel
        self.maxLevel = maxLevel
        self.gamma = gamma
    }

    public static func defaultSettings(for channels: [SlideChannel]) -> [ChannelDisplaySetting] {
        channels.map { ch in
            ChannelDisplaySetting(
                id: ch.id,
                name: ch.name,
                color: ch.defaultColor,
                isVisible: true,
                minLevel: 0.0,
                maxLevel: 1.0,
                gamma: 1.0
            )
        }
    }

    /// Maps display gamma in `[0.3, 2.5]` to a normalized `[0, 1]` slider coordinate with neutral `1.0`
    /// centered at `0.5` via piecewise logarithmic scaling for balanced fine adjustment on both sides.
    public static func normalizedGammaPosition(for gamma: Float) -> Double {
        let clamped = Double(min(max(gamma.isFinite ? gamma : 1.0, gammaRange.lowerBound), gammaRange.upperBound))
        if clamped <= 1.0 {
            let minG = Double(gammaRange.lowerBound)
            let t = log(clamped / minG) / log(1.0 / minG)
            return min(max(t * 0.5, 0.0), 0.5)
        } else {
            let maxG = Double(gammaRange.upperBound)
            let t = log(clamped) / log(maxG)
            return min(max(0.5 + t * 0.5, 0.5), 1.0)
        }
    }

    /// Inverse of `normalizedGammaPosition(for:)`: maps `[0, 1]` back to gamma in `[0.3, 2.5]` with `0.5 -> 1.0`.
    public static func gammaValue(forNormalizedPosition position: Double, snapToNeutralTolerance: Double = 0.0) -> Float {
        let p = min(max(position.isFinite ? position : 0.5, 0.0), 1.0)
        if snapToNeutralTolerance > 0 && abs(p - 0.5) <= snapToNeutralTolerance {
            return 1.0
        }
        if p <= 0.5 {
            let minG = Double(gammaRange.lowerBound)
            return Float(minG * pow(1.0 / minG, p / 0.5))
        } else {
            let maxG = Double(gammaRange.upperBound)
            return Float(pow(maxG, (p - 0.5) / 0.5))
        }
    }
}

/// Real-time display adjustments for brightfield RGB slides (e.g., H&E or chromogenic IHC).
/// Shared between Metal GPU shaders and CPU `SlideCompositor` exports for exact visual parity.
public struct BrightfieldDisplaySetting: Equatable, Hashable, Sendable {
    public static let brightnessRange: ClosedRange<Float> = -0.5...0.5
    public static let contrastRange: ClosedRange<Float> = 0.5...2.0
    public static let gammaRange: ClosedRange<Float> = 0.4...2.5
    public static let saturationRange: ClosedRange<Float> = 0.0...2.0

    public static let `default` = BrightfieldDisplaySetting()

    /// Additive brightness offset in `[-0.5, 0.5]` (`0.0` = neutral).
    public var brightness: Float
    /// Contrast multiplier around mid-gray (`0.5`) in `[0.5, 2.0]` (`1.0` = neutral).
    public var contrast: Float
    /// Display gamma in `[0.4, 2.5]` (`1.0` = neutral; `> 1.0` brightens midtones, `< 1.0` darkens midtones while preserving pure white/black).
    public var gamma: Float
    /// Rec. 709 saturation multiplier in `[0.0, 2.0]` (`1.0` = neutral; `0.0` = grayscale).
    public var saturation: Float
    /// Whether to apply an embedded brightfield ICC color profile (TIFF Tag `34675` or container ICC) when present.
    public var applyEmbeddedICCProfile: Bool

    public init(
        brightness: Float = 0.0,
        contrast: Float = 1.0,
        gamma: Float = 1.0,
        saturation: Float = 1.0,
        applyEmbeddedICCProfile: Bool = true
    ) {
        self.brightness = Self.clamp(brightness, to: Self.brightnessRange, fallback: 0.0)
        self.contrast = Self.clamp(contrast, to: Self.contrastRange, fallback: 1.0)
        self.gamma = Self.clamp(gamma, to: Self.gammaRange, fallback: 1.0)
        self.saturation = Self.clamp(saturation, to: Self.saturationRange, fallback: 1.0)
        self.applyEmbeddedICCProfile = applyEmbeddedICCProfile
    }

    private static func clamp(_ value: Float, to range: ClosedRange<Float>, fallback: Float) -> Float {
        guard value.isFinite else { return fallback }
        return min(max(value, range.lowerBound), range.upperBound)
    }

    public func clamped() -> BrightfieldDisplaySetting {
        BrightfieldDisplaySetting(
            brightness: brightness,
            contrast: contrast,
            gamma: gamma,
            saturation: saturation,
            applyEmbeddedICCProfile: applyEmbeddedICCProfile
        )
    }

    public var isIdentityColorAdjustment: Bool {
        abs(brightness) < 1e-4
            && abs(contrast - 1.0) < 1e-4
            && abs(gamma - 1.0) < 1e-4
            && abs(saturation - 1.0) < 1e-4
    }

    public var isDefault: Bool {
        isIdentityColorAdjustment && applyEmbeddedICCProfile
    }

    /// Transforms an sRGB-encoded normalized `[0, 1]` color matching `brightfieldTileFragment` in `SlideShaders.metal`.
    @inlinable
    public func apply(to rgb: SIMD3<Float>) -> SIMD3<Float> {
        let s = clamped()
        let clampedInput = simd_clamp(rgb, SIMD3<Float>(repeating: 0), SIMD3<Float>(repeating: 1))
        if s.isIdentityColorAdjustment {
            return clampedInput
        }
        var c = clampedInput
        if abs(s.brightness) >= 1e-4 || abs(s.contrast - 1.0) >= 1e-4 {
            c = (c - SIMD3<Float>(repeating: 0.5)) * s.contrast + SIMD3<Float>(repeating: 0.5 + s.brightness)
            c = simd_clamp(c, SIMD3<Float>(repeating: 0), SIMD3<Float>(repeating: 1))
        }
        let invGamma = 1.0 / max(s.gamma, 0.05)
        if abs(invGamma - 1.0) >= 0.001 {
            c = SIMD3<Float>(powf(c.x, invGamma), powf(c.y, invGamma), powf(c.z, invGamma))
        }
        if abs(s.saturation - 1.0) >= 0.001 {
            let luma = c.x * 0.2126 + c.y * 0.7152 + c.z * 0.0722
            let gray = SIMD3<Float>(repeating: luma)
            c = gray + (c - gray) * s.saturation
            c = simd_clamp(c, SIMD3<Float>(repeating: 0), SIMD3<Float>(repeating: 1))
        }
        return c
    }

    /// Applies the brightfield color adjustment in place across an interleaved RGBA8 pixel buffer
    /// using a precomputed 256-entry tone curve LUT for high-throughput 8K export parity.
    public func applyInPlace(rgba: inout Data) {
        let s = clamped()
        guard !s.isIdentityColorAdjustment else { return }
        let pixelCount = rgba.count / 4
        guard pixelCount > 0 else { return }

        let applyBC = abs(s.brightness) >= 1e-4 || abs(s.contrast - 1.0) >= 1e-4
        let invGamma = 1.0 / max(s.gamma, 0.05)
        let applyGamma = abs(invGamma - 1.0) >= 0.001
        let applySat = abs(s.saturation - 1.0) >= 0.001

        var toneLUT = [Float](repeating: 0, count: 256)
        for i in 0..<256 {
            var v = Float(i) / 255.0
            if applyBC {
                v = min(max((v - 0.5) * s.contrast + 0.5 + s.brightness, 0), 1)
            }
            if applyGamma {
                v = powf(v, invGamma)
            }
            toneLUT[i] = v
        }

        if !applySat {
            var byteLUT = [UInt8](repeating: 0, count: 256)
            for i in 0..<256 {
                byteLUT[i] = UInt8(clamping: Int((toneLUT[i] * 255.0).rounded()))
            }
            rgba.withUnsafeMutableBytes { raw in
                guard let p = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                for i in 0..<pixelCount {
                    let idx = i * 4
                    p[idx] = byteLUT[Int(p[idx])]
                    p[idx + 1] = byteLUT[Int(p[idx + 1])]
                    p[idx + 2] = byteLUT[Int(p[idx + 2])]
                }
            }
            return
        }

        let sat = s.saturation
        rgba.withUnsafeMutableBytes { raw in
            guard let p = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            for i in 0..<pixelCount {
                let idx = i * 4
                let r0 = toneLUT[Int(p[idx])]
                let g0 = toneLUT[Int(p[idx + 1])]
                let b0 = toneLUT[Int(p[idx + 2])]
                let luma = r0 * 0.2126 + g0 * 0.7152 + b0 * 0.0722
                let r = min(max(luma + (r0 - luma) * sat, 0), 1)
                let g = min(max(luma + (g0 - luma) * sat, 0), 1)
                let b = min(max(luma + (b0 - luma) * sat, 0), 1)
                p[idx] = UInt8(clamping: Int((r * 255.0).rounded()))
                p[idx + 1] = UInt8(clamping: Int((g * 255.0).rounded()))
                p[idx + 2] = UInt8(clamping: Int((b * 255.0).rounded()))
            }
        }
    }
}

public struct PyramidLevel: Identifiable, Hashable, Sendable {
    public var id: Int { index }
    public let index: Int
    public let width: Int
    public let height: Int
    public let downsample: Double
    /// TIFF levels can round the two axes independently.
    public let downsampleY: Double
    public let tileWidth: Int
    public let tileHeight: Int
    public let tilesX: Int
    public let tilesY: Int
    public let micronsPerPixelX: Double?
    public let micronsPerPixelY: Double?

    public init(
        index: Int,
        width: Int,
        height: Int,
        downsample: Double,
        downsampleY: Double? = nil,
        tileWidth: Int,
        tileHeight: Int,
        micronsPerPixelX: Double? = nil,
        micronsPerPixelY: Double? = nil
    ) {
        self.index = index
        self.width = max(1, width)
        self.height = max(1, height)
        self.downsample = max(1e-6, downsample)
        self.downsampleY = max(1e-6, downsampleY ?? downsample)
        self.tileWidth = max(1, tileWidth)
        self.tileHeight = max(1, tileHeight)
        self.tilesX = (max(1, width) + max(1, tileWidth) - 1) / max(1, tileWidth)
        self.tilesY = (max(1, height) + max(1, tileHeight) - 1) / max(1, tileHeight)
        self.micronsPerPixelX = micronsPerPixelX
        self.micronsPerPixelY = micronsPerPixelY
    }
}

public enum AssociatedImageKind: String, CaseIterable, Identifiable, Sendable {
    case thumbnail
    case macro
    case label

    public var id: String { rawValue }
}

public struct SlideMetadata: Sendable {
    public let title: String
    public let sourceURL: URL
    public let format: SlideFormat
    public let colorMode: SlideColorMode
    public let levels: [PyramidLevel]
    public let channels: [SlideChannel]
    public let objectiveMagnification: Double?
    public let micronsPerPixelX: Double?
    public let micronsPerPixelY: Double?
    /// Background color normalized `[0, 1]` (white for brightfield, near-black for fluorescence).
    public let backgroundColor: SIMD3<Float>
    public let availableAssociatedImages: [AssociatedImageKind]
    /// True when a brightfield slide carries an embedded ICC color profile (e.g. TIFF Tag `34675`) that can be toggled.
    public let hasEmbeddedICCProfile: Bool
    public let properties: [String: String]

    public var baseWidth: Int { levels.first?.width ?? 1 }
    public var baseHeight: Int { levels.first?.height ?? 1 }
    public var bitDepth: Int { channels.map(\.bitDepth).max() ?? 8 }

    public var physicalWidthMillimeters: Double? {
        guard let mpp = micronsPerPixelX, mpp > 0 else { return nil }
        return Double(baseWidth) * mpp / 1000.0
    }

    public var physicalHeightMillimeters: Double? {
        guard let mpp = micronsPerPixelY ?? micronsPerPixelX, mpp > 0 else { return nil }
        return Double(baseHeight) * mpp / 1000.0
    }

    public init(
        title: String,
        sourceURL: URL,
        format: SlideFormat,
        colorMode: SlideColorMode,
        levels: [PyramidLevel],
        channels: [SlideChannel],
        objectiveMagnification: Double? = nil,
        micronsPerPixelX: Double? = nil,
        micronsPerPixelY: Double? = nil,
        backgroundColor: SIMD3<Float>? = nil,
        availableAssociatedImages: [AssociatedImageKind] = [],
        hasEmbeddedICCProfile: Bool = false,
        properties: [String: String] = [:]
    ) {
        self.title = title
        self.sourceURL = sourceURL
        self.format = format
        self.colorMode = colorMode
        self.levels = levels
        self.channels = channels
        self.objectiveMagnification = objectiveMagnification
        self.micronsPerPixelX = micronsPerPixelX
        self.micronsPerPixelY = micronsPerPixelY
        self.backgroundColor = backgroundColor ?? (colorMode == .fluorescenceMultiChannel ? SIMD3<Float>(0, 0, 0) : SIMD3<Float>(1, 1, 1))
        self.availableAssociatedImages = availableAssociatedImages
        self.hasEmbeddedICCProfile = hasEmbeddedICCProfile
        self.properties = properties
    }
}

public struct TileKey: Hashable, Sendable {
    public let level: Int
    public let col: Int
    public let row: Int
    public let planeGroup: Int

    public init(level: Int, col: Int, row: Int, planeGroup: Int = 0) {
        self.level = level
        self.col = col
        self.row = row
        self.planeGroup = planeGroup
    }
}

public enum DecodedTile: Sendable {
    /// Interleaved 8-bit RGBA (`width * height * 4` bytes).
    case rgba8(width: Int, height: Int, data: Data)
    /// Single-channel 8-bit grayscale (`width * height` bytes).
    case gray8(width: Int, height: Int, data: Data)
    /// Single-channel 16-bit unsigned little-endian grayscale (`width * height * 2` bytes).
    case gray16(width: Int, height: Int, data: Data)
    /// Multiple 8-bit planar channels decoded together from one packed RGB tile (e.g. MRXS FilterLevel).
    case planar8(width: Int, height: Int, planes: [Data])
    /// Multiple 16-bit planar channels decoded together from one multi-sample tile.
    case planar16(width: Int, height: Int, planes: [Data])

    public var width: Int {
        switch self {
        case .rgba8(let w, _, _), .gray8(let w, _, _), .gray16(let w, _, _),
             .planar8(let w, _, _), .planar16(let w, _, _):
            return w
        }
    }

    public var height: Int {
        switch self {
        case .rgba8(_, let h, _), .gray8(_, let h, _), .gray16(_, let h, _),
             .planar8(_, let h, _), .planar16(_, let h, _):
            return h
        }
    }

    public var estimatedByteCost: Int {
        switch self {
        case .rgba8(_, _, let d), .gray8(_, _, let d), .gray16(_, _, let d):
            return d.count
        case .planar8(_, _, let planes), .planar16(_, _, let planes):
            return planes.reduce(0) { $0 + $1.count }
        }
    }

    /// Extract a single channel's raw 8-bit or 16-bit plane for fluorescence GPU upload or compositing.
    public func channelPlane(componentIndex: Int) -> (bitDepth: Int, data: Data)? {
        switch self {
        case .gray8(_, _, let d):
            return (8, d)
        case .gray16(_, _, let d):
            return (16, d)
        case .planar8(_, _, let planes):
            guard componentIndex >= 0, componentIndex < planes.count else { return nil }
            return (8, planes[componentIndex])
        case .planar16(_, _, let planes):
            guard componentIndex >= 0, componentIndex < planes.count else { return nil }
            return (16, planes[componentIndex])
        case .rgba8(let w, let h, let rgba):
            guard componentIndex >= 0, componentIndex < 4 else { return nil }
            var plane = Data(count: w * h)
            rgba.withUnsafeBytes { src in
                plane.withUnsafeMutableBytes { dst in
                    guard let s = src.baseAddress?.assumingMemoryBound(to: UInt8.self),
                          let d = dst.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                    let count = w * h
                    for i in 0..<count {
                        d[i] = s[i * 4 + componentIndex]
                    }
                }
            }
            return (8, plane)
        }
    }
}

public enum SlideError: LocalizedError, Sendable {
    case unsupportedFormat(String)
    case fileNotFound(URL)
    case companionDirectoryMissing(expectedDirectoryURL: URL)
    case companionDirectoryAccessRequired(expectedDirectoryURL: URL)
    case companionDirectoryMismatch(expectedDirectoryURL: URL, selectedDirectoryURL: URL)
    case invalidHeader(String)
    case corruptMetadata(String)
    case corruptIndex(String)
    case unsupportedCompression(String)
    case ioFailure(String)
    case decodingFailure(String)

    public var errorDescription: String? {
        switch self {
        case .unsupportedFormat(let detail):
            return OpenLoupeLocalization.format("Unsupported slide format: %@", detail)
        case .fileNotFound(let url):
            return OpenLoupeLocalization.format("File not found: %@", url.lastPathComponent)
        case .companionDirectoryMissing(let dirURL):
            return OpenLoupeLocalization.format("Missing companion MRXS data folder '%@'. Keep the .mrxs file and its same-name folder in the same directory.", dirURL.lastPathComponent)
        case .companionDirectoryAccessRequired(let dirURL):
            return OpenLoupeLocalization.format("OpenLoupe needs permission to read the companion MRXS folder '%@'.", dirURL.lastPathComponent)
        case .companionDirectoryMismatch(let expectedDir, let selectedDir):
            return OpenLoupeLocalization.format("Selected folder '%@' does not match the expected MRXS data folder '%@'. Please choose '%@' or its parent folder.", selectedDir.lastPathComponent, expectedDir.lastPathComponent, expectedDir.lastPathComponent)
        case .invalidHeader(let detail):
            return OpenLoupeLocalization.format("Invalid slide header: %@", detail)
        case .corruptMetadata(let detail):
            return OpenLoupeLocalization.format("Invalid or incomplete slide metadata: %@", detail)
        case .corruptIndex(let detail):
            return OpenLoupeLocalization.format("Invalid slide index structure: %@", detail)
        case .unsupportedCompression(let detail):
            return OpenLoupeLocalization.format("Unsupported image compression codec: %@", detail)
        case .ioFailure(let detail):
            return OpenLoupeLocalization.format("Slide I/O error: %@", detail)
        case .decodingFailure(let detail):
            return OpenLoupeLocalization.format("Tile decoding failed: %@", detail)
        }
    }
}

public protocol SlideReader: AnyObject, Sendable {
    var metadata: SlideMetadata { get }
    func readTile(level: Int, col: Int, row: Int, planeGroup: Int) async throws -> DecodedTile?
    func readTile(level: Int, col: Int, row: Int, planeGroup: Int, applyEmbeddedICCProfile: Bool) async throws -> DecodedTile?
    func readAssociatedImage(_ kind: AssociatedImageKind) async throws -> CGImage?
    func purgeDecodedImages() async
}

public extension SlideReader {
    func readTile(level: Int, col: Int, row: Int, planeGroup: Int, applyEmbeddedICCProfile: Bool) async throws -> DecodedTile? {
        try await readTile(level: level, col: col, row: row, planeGroup: planeGroup)
    }

    func purgeDecodedImages() async {}

    /// Picks the best pyramid level whose downsample is <= requested downsample (or coarsest available).
    func bestLevel(forDownsample requestedDownsample: Double) -> PyramidLevel {
        guard let first = metadata.levels.first else {
            return PyramidLevel(index: 0, width: 1, height: 1, downsample: 1, tileWidth: 256, tileHeight: 256)
        }
        var chosen = first
        for level in metadata.levels {
            if level.downsample <= requestedDownsample * 1.005 {
                chosen = level
            }
        }
        return chosen
    }
}

/// Default fluorophore color lookup for well-known microscopy markers/wavelengths.
public enum FluorophorePalette {
    public static func colorForChannel(name: String, emissionNm: Double? = nil, index: Int) -> SIMD3<Float> {
        let lower = name.lowercased()
        if lower.contains("dapi") || lower.contains("hoechst") || lower.contains("405") {
            return SIMD3<Float>(0.15, 0.45, 1.00)
        }
        if lower.contains("fitc") || lower.contains("gfp") || lower.contains("alexa 488") || lower.contains("af488") || lower.contains("520") || lower.contains("spgreen") || lower.contains("green") {
            return SIMD3<Float>(0.10, 0.95, 0.25)
        }
        if lower.contains("570") || lower.contains("tritc") || lower.contains("cy3") || lower.contains("555") || lower.contains("yellow") || lower.contains("gold") {
            return SIMD3<Float>(1.00, 0.85, 0.10)
        }
        if lower.contains("620") || lower.contains("sporange") || lower.contains("orange") || lower.contains("texas") || lower.contains("594") || lower.contains("magenta") {
            if lower.contains("magenta") {
                return SIMD3<Float>(1.00, 0.15, 0.90)
            }
            return SIMD3<Float>(1.00, 0.45, 0.10)
        }
        if lower.contains("690") || lower.contains("cy5") || lower.contains("647") || lower.contains("red") || lower.contains("apc") {
            return SIMD3<Float>(1.00, 0.15, 0.18)
        }
        if lower.contains("780") || lower.contains("cy7") || lower.contains("aqua") || lower.contains("cyan") || lower.contains("480") {
            return SIMD3<Float>(0.05, 0.92, 0.98)
        }
        if let em = emissionNm {
            switch em {
            case ..<475: return SIMD3<Float>(0.15, 0.45, 1.00)
            case 475..<505: return SIMD3<Float>(0.05, 0.92, 0.98)
            case 505..<555: return SIMD3<Float>(0.10, 0.95, 0.25)
            case 555..<595: return SIMD3<Float>(1.00, 0.85, 0.10)
            case 595..<640: return SIMD3<Float>(1.00, 0.35, 0.80)
            default: return SIMD3<Float>(1.00, 0.15, 0.18)
            }
        }
        let fallback: [SIMD3<Float>] = [
            SIMD3<Float>(0.15, 0.45, 1.00),
            SIMD3<Float>(0.10, 0.95, 0.25),
            SIMD3<Float>(1.00, 0.15, 0.18),
            SIMD3<Float>(1.00, 0.15, 0.90),
            SIMD3<Float>(0.05, 0.92, 0.98),
            SIMD3<Float>(1.00, 0.85, 0.10),
            SIMD3<Float>(1.00, 0.48, 0.12),
            SIMD3<Float>(0.95, 0.95, 0.95)
        ]
        return fallback[abs(index) % fallback.count]
    }
}

/// Magnification presets, display formatting, and custom text input parsing for whole-slide viewing.
public enum SlideMagnification {
    public static let defaultPresets: [Double] = [5, 10, 15, 20]

    public static func effectiveBaseMagnification(
        objectiveMagnification: Double?,
        micronsPerPixelX: Double?
    ) -> Double {
        if let obj = objectiveMagnification, obj.isFinite, obj > 0 {
            return obj
        }
        if let mpp = micronsPerPixelX, mpp.isFinite, mpp > 0, mpp <= 20.0, (10.0 / mpp).isFinite {
            return 10.0 / mpp
        }
        return 20.0
    }

    public static func formatMagnification(_ magnification: Double) -> String {
        guard magnification.isFinite, magnification > 0 else { return "0.00×" }
        if magnification < 1.0 {
            return String(format: "%.2f×", magnification)
        } else if magnification < 100.0 {
            return String(format: "%.1f×", magnification)
        } else {
            return String(format: "%.0f×", magnification)
        }
    }

    public static func formatEditableDraft(_ magnification: Double) -> String {
        guard magnification.isFinite, magnification > 0 else { return "" }
        if magnification < 1.0 {
            var formatted = String(format: "%.2f", magnification)
            while formatted.contains(".") && (formatted.hasSuffix("0") || formatted.hasSuffix(".")) {
                formatted.removeLast()
            }
            return formatted
        }
        if abs(magnification - magnification.rounded()) < 0.05 {
            return String(format: "%.0f", magnification.rounded())
        }
        return String(format: "%.1f", magnification)
    }

    /// Parses user-typed magnification (`"5"`, `"12.5"`, `"20x"`, `"15×"`, `"10倍"`, Chinese IME `"１２。５×"`)
    /// or explicit percentage (`"50%"`, `"５０％"`) into a viewport `scale` relative to `baseMagnification`.
    public static func parseInputToScale(_ rawInput: String, baseMagnification: Double) -> Double? {
        guard baseMagnification.isFinite, baseMagnification > 0 else { return nil }

        var normalized = String()
        normalized.reserveCapacity(rawInput.count)
        for scalar in rawInput.unicodeScalars {
            switch scalar.value {
            case 0xFF10...0xFF19: // Full-width ０..９
                if let ascii = UnicodeScalar(scalar.value - 0xFF10 + 0x30) {
                    normalized.unicodeScalars.append(ascii)
                }
            case 0x3002, 0xFF0E, 0x002C, 0xFF0C: // 。 ． , ，
                normalized.append(".")
            case 0xFF05: // ％
                normalized.append("%")
            case 0xFF58, 0xFF38: // ｘ Ｘ
                normalized.append("x")
            case 0xFF0A: // ＊
                normalized.append("*")
            default:
                normalized.unicodeScalars.append(scalar)
            }
        }

        let trimmed = normalized.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        if trimmed.hasSuffix("%") {
            let numberPart = trimmed.dropLast().trimmingCharacters(in: .whitespacesAndNewlines)
            guard let pct = Double(numberPart), pct.isFinite, pct > 0 else { return nil }
            return pct / 100.0
        }

        var magString = trimmed
        let suffixes = ["x", "X", "×", "*", "倍"]
        for suffix in suffixes where magString.hasSuffix(suffix) {
            magString = String(magString.dropLast(suffix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            break
        }

        guard let targetMag = Double(magString), targetMag.isFinite, targetMag > 0 else { return nil }
        return targetMag / baseMagnification
    }

    /// Converts a vertical scroll-wheel delta into a multiplicative zoom factor anchored at the cursor.
    ///
    /// - Works uniformly across discrete notched mice (`hasPreciseDeltas == false`),
    ///   smooth-scroll mice (Logitech Options+, Mos, LinearMouse), Apple Magic Mouse, and trackpads.
    /// - Ignores post-lift inertial momentum events (`isMomentum == true`) so zoom stops cleanly
    ///   without overshooting the target tissue region.
    /// - Positive `deltaY` zooms in (`> 1.0`); negative `deltaY` zooms out (`< 1.0`).
    public static func scrollWheelZoomFactor(
        deltaY: Double,
        hasPreciseDeltas: Bool,
        isMomentum: Bool = false
    ) -> Double? {
        guard !isMomentum, deltaY.isFinite, abs(deltaY) > 1e-6 else { return nil }

        let maxLogStep = 0.45 // clamp single-event zoom to [~0.64x, ~1.57x]
        let logStep: Double
        if hasPreciseDeltas {
            logStep = deltaY * 0.008
        } else {
            let scaled = deltaY * 0.12
            let minNotchLogStep = 0.09 // crisp ~9.4% minimum step on macOS slow-accelerated notches (~0.1)
            if abs(scaled) < minNotchLogStep {
                logStep = deltaY > 0 ? minNotchLogStep : -minNotchLogStep
            } else {
                logStep = scaled
            }
        }

        let clamped = min(max(logStep, -maxLogStep), maxLogStep)
        return exp(clamped)
    }
}

/// Spatial tile cell `(level, col, row)` admitted atomically across all needed plane groups.
public struct GPUTileCell: Hashable, Sendable {
    public let level: Int
    public let col: Int
    public let row: Int

    public init(level: Int, col: Int, row: Int) {
        self.level = level
        self.col = col
        self.row = row
    }
}

/// Deterministic GPU tile-budget admission result preventing single-level giant slides
/// from thrashing cache eviction or drawing partial fluorescence channels.
public struct GPUTileAdmissionPlan: Equatable, Sendable {
    public let admittedKeys: Set<TileKey>
    public let admittedCells: Set<GPUTileCell>
    public let admittedBytes: Int
    public let isPrimaryViewportConstrained: Bool

    public init(
        admittedKeys: Set<TileKey>,
        admittedCells: Set<GPUTileCell>,
        admittedBytes: Int,
        isPrimaryViewportConstrained: Bool
    ) {
        self.admittedKeys = admittedKeys
        self.admittedCells = admittedCells
        self.admittedBytes = admittedBytes
        self.isPrimaryViewportConstrained = isPrimaryViewportConstrained
    }
}

public enum SlideGPUTileBudget {
    /// Estimates actual resident GPU texture memory (including mipmaps and all packed RGBA slots
    /// belonging to `planeGroup`, regardless of how many channels inside that group are currently visible).
    public static func estimatedTileBytes(
        level: PyramidLevel,
        planeGroup: Int,
        metadata: SlideMetadata
    ) -> Int {
        let pixels = Int64(max(1, level.tileWidth)) * Int64(max(1, level.tileHeight))
        let bytesPerPixel: Int64
        if metadata.colorMode == .brightfieldRGB {
            bytesPerPixel = 4
        } else {
            let groupChannels = metadata.channels.filter { $0.planeGroup == planeGroup }
            let maxComp = groupChannels.map(\.componentIndex).max() ?? 0
            let channelCount = max(groupChannels.count, maxComp + 1)
            let bytesPerComponent: Int64 = metadata.bitDepth > 8 ? 2 : 1
            if channelCount <= 1 && maxComp == 0 {
                // Single-channel plane group uploads as r8Unorm or r16Unorm.
                bytesPerPixel = bytesPerComponent
            } else {
                // Packed multi-channel plane group uploads ceil(channelCount / 4) RGBA8/RGBA16 textures.
                let packCount = Int64(max(1, (maxComp / 4) + 1))
                bytesPerPixel = packCount * 4 * bytesPerComponent
            }
        }

        let (rawBytes, overflow) = pixels.multipliedReportingOverflow(by: bytesPerPixel)
        if overflow { return Int.max / 4 }
        let withMips: Double = max(level.tileWidth, level.tileHeight) > 1
            ? (Double(rawBytes) * 1.34).rounded(.up)
            : Double(rawBytes)
        if withMips >= Double(Int.max / 4) { return Int.max / 4 }
        return max(1, Int(withMips))
    }

    /// Estimates the full visible viewport working set in bytes at `level` for level selection.
    public static func estimatedViewportBytes(
        level: PyramidLevel,
        tileCount: Int,
        neededGroups: Set<Int>,
        metadata: SlideMetadata
    ) -> Int {
        guard tileCount > 0, !neededGroups.isEmpty else { return 0 }
        let perCell = neededGroups.reduce(0) { acc, group in
            let add = estimatedTileBytes(level: level, planeGroup: group, metadata: metadata)
            let (sum, overflow) = acc.addingReportingOverflow(add)
            return overflow ? Int.max / 4 : sum
        }
        let (total, overflow) = perCell.multipliedReportingOverflow(by: tileCount)
        return overflow ? Int.max / 4 : total
    }

    /// Deterministically admits spatial cells (fallback level first, then primary viewport from center outward)
    /// atomically across all `neededGroups` within `frameBudgetBytes`.
    public static func planAdmission(
        primaryLevel: PyramidLevel,
        primaryColRange: ClosedRange<Int>,
        primaryRowRange: ClosedRange<Int>,
        fallbackLevel: PyramidLevel?,
        neededGroups: Set<Int>,
        metadata: SlideMetadata,
        frameBudgetBytes: Int
    ) -> GPUTileAdmissionPlan {
        let sortedGroups = neededGroups.sorted()
        guard !sortedGroups.isEmpty else {
            return GPUTileAdmissionPlan(
                admittedKeys: [],
                admittedCells: [],
                admittedBytes: 0,
                isPrimaryViewportConstrained: false
            )
        }
        guard frameBudgetBytes > 0 else {
            return GPUTileAdmissionPlan(
                admittedKeys: [],
                admittedCells: [],
                admittedBytes: 0,
                isPrimaryViewportConstrained: true
            )
        }

        func cellByteCost(at level: PyramidLevel) -> Int {
            sortedGroups.reduce(0) { acc, group in
                let add = estimatedTileBytes(level: level, planeGroup: group, metadata: metadata)
                let (sum, overflow) = acc.addingReportingOverflow(add)
                return overflow ? Int.max / 4 : sum
            }
        }

        var remaining = frameBudgetBytes
        var admittedKeys = Set<TileKey>()
        var admittedCells = Set<GPUTileCell>()
        var admittedBytes = 0
        var constrained = false

        // 1. Admit coarse fallback overview tiles first (row-major deterministic order) so panning stays crisp.
        if let fb = fallbackLevel, fb.index != primaryLevel.index, fb.tilesX > 0, fb.tilesY > 0 {
            let fbCost = cellByteCost(at: fb)
            for row in 0..<fb.tilesY {
                for col in 0..<fb.tilesX {
                    guard fbCost <= remaining else { break }
                    remaining -= fbCost
                    admittedBytes += fbCost
                    admittedCells.insert(GPUTileCell(level: fb.index, col: col, row: row))
                    for group in sortedGroups {
                        admittedKeys.insert(TileKey(level: fb.index, col: col, row: row, planeGroup: group))
                    }
                }
            }
        }

        // 2. Admit primary viewport cells atomically from viewport center outward with deterministic tie-breaking.
        // Bound candidate enumeration to O(admitted budget) around viewport center so zoomed-out
        // single-level gigapixel grids never allocate or sort hundreds of thousands of unreachable tiles.
        let primaryCost = cellByteCost(at: primaryLevel)
        let totalCols = primaryColRange.upperBound - primaryColRange.lowerBound + 1
        let totalRows = primaryRowRange.upperBound - primaryRowRange.lowerBound + 1
        let (totalCellsRaw, totalOverflow) = totalCols.multipliedReportingOverflow(by: totalRows)
        let maxPrimaryCells = primaryCost > 0 ? (remaining / primaryCost) : 0

        if totalCols > 0 && totalRows > 0 {
            if maxPrimaryCells <= 0 {
                constrained = true
            } else {
                let centerCol = (Double(primaryColRange.lowerBound) + Double(primaryColRange.upperBound)) * 0.5
                let centerRow = (Double(primaryRowRange.lowerBound) + Double(primaryRowRange.upperBound)) * 0.5

                let candColRange: ClosedRange<Int>
                let candRowRange: ClosedRange<Int>
                if !totalOverflow && maxPrimaryCells >= totalCellsRaw {
                    candColRange = primaryColRange
                    candRowRange = primaryRowRange
                } else {
                    constrained = true
                    // Find minimal half-side `s` whose clamped inner rectangle contains >= maxPrimaryCells.
                    // Because every cell inside that rectangle has distSq <= maxDistSq of its corners,
                    // the top `maxPrimaryCells` cells (including any ties within 1e-9) MUST lie within
                    // Chebyshev radius R = sqrt(maxDistSq + 1e-6) of (centerCol, centerRow).
                    var lo = 0
                    var hi = max(totalCols, totalRows)
                    while lo < hi {
                        let mid = lo + (hi - lo) / 2
                        let cL = max(primaryColRange.lowerBound, Int(floor(centerCol - Double(mid))))
                        let cH = min(primaryColRange.upperBound, Int(ceil(centerCol + Double(mid))))
                        let rL = max(primaryRowRange.lowerBound, Int(floor(centerRow - Double(mid))))
                        let rH = min(primaryRowRange.upperBound, Int(ceil(centerRow + Double(mid))))
                        let (cnt, ov) = (cH - cL + 1).multipliedReportingOverflow(by: rH - rL + 1)
                        if ov || cnt >= maxPrimaryCells {
                            hi = mid
                        } else {
                            lo = mid + 1
                        }
                    }
                    let innerCLow = max(primaryColRange.lowerBound, Int(floor(centerCol - Double(lo))))
                    let innerCHigh = min(primaryColRange.upperBound, Int(ceil(centerCol + Double(lo))))
                    let innerRLow = max(primaryRowRange.lowerBound, Int(floor(centerRow - Double(lo))))
                    let innerRHigh = min(primaryRowRange.upperBound, Int(ceil(centerRow + Double(lo))))
                    let maxDC = max(abs(Double(innerCLow) - centerCol), abs(Double(innerCHigh) - centerCol))
                    let maxDR = max(abs(Double(innerRLow) - centerRow), abs(Double(innerRHigh) - centerRow))
                    let searchRadius = sqrt(maxDC * maxDC + maxDR * maxDR + 1e-6)
                    candColRange = max(primaryColRange.lowerBound, Int(floor(centerCol - searchRadius)))...min(primaryColRange.upperBound, Int(ceil(centerCol + searchRadius)))
                    candRowRange = max(primaryRowRange.lowerBound, Int(floor(centerRow - searchRadius)))...min(primaryRowRange.upperBound, Int(ceil(centerRow + searchRadius)))
                }

                let candCount = (candRowRange.upperBound - candRowRange.lowerBound + 1) * (candColRange.upperBound - candColRange.lowerBound + 1)
                var primaryCells: [(row: Int, col: Int, distSq: Double)] = []
                primaryCells.reserveCapacity(candCount)
                for row in candRowRange {
                    for col in candColRange {
                        let dc = Double(col) - centerCol
                        let dr = Double(row) - centerRow
                        primaryCells.append((row: row, col: col, distSq: dc * dc + dr * dr))
                    }
                }
                primaryCells.sort { lhs, rhs in
                    if abs(lhs.distSq - rhs.distSq) > 1e-9 { return lhs.distSq < rhs.distSq }
                    if lhs.row != rhs.row { return lhs.row < rhs.row }
                    return lhs.col < rhs.col
                }

                for cell in primaryCells {
                    if primaryCost <= remaining {
                        remaining -= primaryCost
                        admittedBytes += primaryCost
                        admittedCells.insert(GPUTileCell(level: primaryLevel.index, col: cell.col, row: cell.row))
                        for group in sortedGroups {
                            admittedKeys.insert(TileKey(level: primaryLevel.index, col: cell.col, row: cell.row, planeGroup: group))
                        }
                    } else {
                        constrained = true
                        break
                    }
                }
            }
        }

        return GPUTileAdmissionPlan(
            admittedKeys: admittedKeys,
            admittedCells: admittedCells,
            admittedBytes: admittedBytes,
            isPrimaryViewportConstrained: constrained
        )
    }
}
