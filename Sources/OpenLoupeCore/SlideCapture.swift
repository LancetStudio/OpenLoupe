import CoreGraphics
import Foundation

public enum SlideCaptureMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case viewport
    case freeRegion
    case fixedSize

    public var id: String { rawValue }
}

public enum FixedCaptureUnit: String, Codable, CaseIterable, Identifiable, Sendable {
    case pixels
    case microns

    public var id: String { rawValue }
}

public enum CaptureFileFormat: String, Codable, CaseIterable, Identifiable, Sendable {
    case png
    case tiff

    public var id: String { rawValue }

    public var fileExtension: String {
        switch self {
        case .png: return "png"
        case .tiff: return "tiff"
        }
    }

    public var isTIFF: Bool { self == .tiff }
}

public enum RegionResolutionPreset: String, Codable, CaseIterable, Identifiable, Sendable {
    case screen1x
    case screen2x
    case screen4x
    case native1to1

    public var id: String { rawValue }
}

public enum MicronsResolutionPreset: String, Codable, CaseIterable, Identifiable, Sendable {
    case native1to1
    case longEdge1024
    case longEdge2048
    case longEdge4096

    public var id: String { rawValue }

    public var targetLongEdge: Int? {
        switch self {
        case .native1to1: return nil
        case .longEdge1024: return 1024
        case .longEdge2048: return 2048
        case .longEdge4096: return 4096
        }
    }
}

public enum CaptureHandle: Equatable, Hashable, Sendable {
    case topLeft
    case top
    case topRight
    case right
    case bottomRight
    case bottom
    case bottomLeft
    case left
    case inside
}

public struct FixedPixelViewfinderLayout: Equatable, Sendable {
    /// Viewfinder rectangle in top-left canvas points.
    public let viewRect: CGRect
    /// Exact Level-0 slide rectangle enclosed by the viewfinder.
    public let level0Rect: CGRect
    /// Exact exported image dimensions in pixels.
    public let outputWidth: Int
    public let outputHeight: Int
    /// Ratio of rendered viewfinder width to `outputWidth / backingScaleFactor` (`1.0` when 1:1 physical screen pixels; `< 1.0` when auto-fitted to window).
    public let displayFitRatio: Double
    /// Clamped offset of viewfinder center relative to canvas center (view points).
    public let clampedCenterOffset: CGSize

    public var supersampleFactor: Double {
        1.0 / max(displayFitRatio, 1e-6)
    }
}

public enum SlideCaptureGeometry {
    public static let maxExportEdge: Int = 8192
    public static let minPixelDimension: Int = 32
    public static let minMicronDimension: Double = 1.0
    public static let maxMicronDimension: Double = 100_000.0

    public static let pixelPresets: [(width: Int, height: Int)] = [
        (512, 512),
        (800, 600),
        (1024, 1024),
        (1200, 900),
        (1600, 1200),
        (1920, 1080),
        (2048, 2048)
    ]

    public static let micronPresets: [(width: Double, height: Double)] = [
        (100, 100),
        (200, 200),
        (250, 250),
        (400, 300),
        (500, 500),
        (1000, 1000)
    ]

    public static func clampedPixelDimension(_ value: Int) -> Int {
        min(max(value, minPixelDimension), maxExportEdge)
    }

    public static func clampedMicronDimension(_ value: Double) -> Double {
        guard value.isFinite else { return 500.0 }
        return min(max(value, minMicronDimension), maxMicronDimension)
    }

    public static func clampOutputDimensions(width: Double, height: Double, maxEdge: Int = maxExportEdge) -> (width: Int, height: Int) {
        let safeMax = Double(max(1, maxEdge))
        var outW = max(1.0, width.isFinite ? width : 1.0)
        var outH = max(1.0, height.isFinite ? height : 1.0)
        let largest = max(outW, outH)
        if largest > safeMax {
            let ratio = safeMax / largest
            outW *= ratio
            outH *= ratio
        }
        return (max(1, Int(outW.rounded())), max(1, Int(outH.rounded())))
    }

    public static func viewportOutputDimensions(
        canvasPointSize: CGSize,
        backingScaleFactor: Double,
        scaleMultiplier: Double,
        maxEdge: Int = maxExportEdge
    ) -> (width: Int, height: Int) {
        let baseSize = (canvasPointSize.width > 10 && canvasPointSize.height > 10)
            ? canvasPointSize
            : CGSize(width: 1200, height: 800)
        let backing = max(1.0, backingScaleFactor.isFinite ? backingScaleFactor : 1.0)
        let factor = max(0.25, scaleMultiplier.isFinite ? scaleMultiplier : 1.0)
        return clampOutputDimensions(
            width: Double(baseSize.width) * backing * factor,
            height: Double(baseSize.height) * backing * factor,
            maxEdge: maxEdge
        )
    }

    // MARK: - Coordinate Conversions (Top-Left Canvas Points <-> Level-0 Slide Pixels)

    public static func viewPointToLevel0(
        _ point: CGPoint,
        visibleLevel0Rect: CGRect,
        viewportScale: Double
    ) -> CGPoint {
        let safeScale = max(viewportScale, 1e-6)
        return CGPoint(
            x: visibleLevel0Rect.minX + Double(point.x) / safeScale,
            y: visibleLevel0Rect.minY + Double(point.y) / safeScale
        )
    }

    public static func level0ToViewPoint(
        _ point: CGPoint,
        visibleLevel0Rect: CGRect,
        viewportScale: Double
    ) -> CGPoint {
        let safeScale = max(viewportScale, 1e-6)
        return CGPoint(
            x: (Double(point.x) - visibleLevel0Rect.minX) * safeScale,
            y: (Double(point.y) - visibleLevel0Rect.minY) * safeScale
        )
    }

    public static func viewRectToLevel0(
        _ rect: CGRect,
        visibleLevel0Rect: CGRect,
        viewportScale: Double
    ) -> CGRect {
        let std = rect.standardized
        let safeScale = max(viewportScale, 1e-6)
        return CGRect(
            x: visibleLevel0Rect.minX + Double(std.minX) / safeScale,
            y: visibleLevel0Rect.minY + Double(std.minY) / safeScale,
            width: Double(std.width) / safeScale,
            height: Double(std.height) / safeScale
        )
    }

    public static func level0RectToView(
        _ rect: CGRect,
        visibleLevel0Rect: CGRect,
        viewportScale: Double
    ) -> CGRect {
        let std = rect.standardized
        let safeScale = max(viewportScale, 1e-6)
        return CGRect(
            x: (Double(std.minX) - visibleLevel0Rect.minX) * safeScale,
            y: (Double(std.minY) - visibleLevel0Rect.minY) * safeScale,
            width: Double(std.width) * safeScale,
            height: Double(std.height) * safeScale
        )
    }

    // MARK: - Fixed-Size Layouts & Output Dimensions

    /// Computes a fixed-pixel viewfinder frame positioned on the canvas.
    /// When `widthPx / backingScaleFactor` and `heightPx / backingScaleFactor` fit inside `92%` of the canvas,
    /// the frame maps 1:1 to physical display pixels (`displayFitRatio == 1.0`). When larger than the window,
    /// the frame scales down proportionally inside `86%` of the canvas while keeping exact aspect ratio and
    /// rendering at exact `widthPx × heightPx` directly from the slide pyramid.
    public static func fixedPixelViewfinderLayout(
        widthPx: Int,
        heightPx: Int,
        centerOffsetPoints: CGSize,
        canvasPointSize: CGSize,
        backingScaleFactor: Double,
        visibleLevel0Rect: CGRect,
        viewportScale: Double
    ) -> FixedPixelViewfinderLayout {
        let wPx = clampedPixelDimension(widthPx)
        let hPx = clampedPixelDimension(heightPx)
        let safeBacking = max(1.0, backingScaleFactor.isFinite ? backingScaleFactor : 1.0)
        let safeCanvasW = canvasPointSize.width > 10 ? Double(canvasPointSize.width) : 1200.0
        let safeCanvasH = canvasPointSize.height > 10 ? Double(canvasPointSize.height) : 800.0

        let rawPtW = Double(wPx) / safeBacking
        let rawPtH = Double(hPx) / safeBacking
        let maxUnscaledW = safeCanvasW * 0.92
        let maxUnscaledH = safeCanvasH * 0.92

        let displayFitRatio: Double
        if rawPtW > maxUnscaledW || rawPtH > maxUnscaledH {
            displayFitRatio = min((safeCanvasW * 0.86) / rawPtW, (safeCanvasH * 0.86) / rawPtH)
        } else {
            displayFitRatio = 1.0
        }

        let boxW = max(1e-3, rawPtW * displayFitRatio)
        let boxH = max(1e-3, rawPtH * displayFitRatio)

        let maxOffsetX = max(0.0, (safeCanvasW - boxW) * 0.5)
        let maxOffsetY = max(0.0, (safeCanvasH - boxH) * 0.5)
        let rawOX = centerOffsetPoints.width.isFinite ? Double(centerOffsetPoints.width) : 0.0
        let rawOY = centerOffsetPoints.height.isFinite ? Double(centerOffsetPoints.height) : 0.0
        let clampedOX = min(max(rawOX, -maxOffsetX), maxOffsetX)
        let clampedOY = min(max(rawOY, -maxOffsetY), maxOffsetY)

        let cx = safeCanvasW * 0.5 + clampedOX
        let cy = safeCanvasH * 0.5 + clampedOY
        let viewRect = CGRect(x: cx - boxW * 0.5, y: cy - boxH * 0.5, width: boxW, height: boxH)
        let level0Rect = viewRectToLevel0(
            viewRect,
            visibleLevel0Rect: visibleLevel0Rect,
            viewportScale: viewportScale
        )

        return FixedPixelViewfinderLayout(
            viewRect: viewRect,
            level0Rect: level0Rect,
            outputWidth: wPx,
            outputHeight: hPx,
            displayFitRatio: displayFitRatio,
            clampedCenterOffset: CGSize(width: clampedOX, height: clampedOY)
        )
    }

    public static func fixedMicronsLevel0Rect(
        widthMicrons: Double,
        heightMicrons: Double,
        centerL0: CGPoint,
        micronsPerPixelX: Double,
        micronsPerPixelY: Double? = nil
    ) -> CGRect {
        let mppX = max(micronsPerPixelX, 1e-6)
        let mppY = max((micronsPerPixelY ?? micronsPerPixelX), 1e-6)
        let wL0 = clampedMicronDimension(widthMicrons) / mppX
        let hL0 = clampedMicronDimension(heightMicrons) / mppY
        return CGRect(
            x: Double(centerL0.x) - wL0 * 0.5,
            y: Double(centerL0.y) - hL0 * 0.5,
            width: wL0,
            height: hL0
        )
    }

    public static func micronsOutputDimensions(
        widthMicrons: Double,
        heightMicrons: Double,
        micronsPerPixelX: Double,
        micronsPerPixelY: Double? = nil,
        preset: MicronsResolutionPreset,
        maxEdge: Int = maxExportEdge
    ) -> (width: Int, height: Int) {
        let safeWUm = clampedMicronDimension(widthMicrons)
        let safeHUm = clampedMicronDimension(heightMicrons)

        if let targetLong = preset.targetLongEdge {
            let cappedLong = Double(min(targetLong, maxEdge))
            if safeWUm >= safeHUm {
                let h = cappedLong * (safeHUm / safeWUm)
                return clampOutputDimensions(width: cappedLong, height: h, maxEdge: maxEdge)
            } else {
                let w = cappedLong * (safeWUm / safeHUm)
                return clampOutputDimensions(width: w, height: cappedLong, maxEdge: maxEdge)
            }
        }

        let mppX = max(micronsPerPixelX, 1e-6)
        let mppY = max((micronsPerPixelY ?? micronsPerPixelX), 1e-6)
        return clampOutputDimensions(
            width: safeWUm / mppX,
            height: safeHUm / mppY,
            maxEdge: maxEdge
        )
    }

    public static func freeRegionOutputDimensions(
        rectInLevel0: CGRect,
        viewportScale: Double,
        backingScaleFactor: Double,
        preset: RegionResolutionPreset,
        maxEdge: Int = maxExportEdge
    ) -> (width: Int, height: Int) {
        let std = rectInLevel0.standardized
        let safeScale = max(viewportScale, 1e-6)
        let safeBacking = max(1.0, backingScaleFactor.isFinite ? backingScaleFactor : 1.0)

        switch preset {
        case .screen1x:
            return clampOutputDimensions(
                width: Double(std.width) * safeScale * safeBacking,
                height: Double(std.height) * safeScale * safeBacking,
                maxEdge: maxEdge
            )
        case .screen2x:
            return clampOutputDimensions(
                width: Double(std.width) * safeScale * safeBacking * 2.0,
                height: Double(std.height) * safeScale * safeBacking * 2.0,
                maxEdge: maxEdge
            )
        case .screen4x:
            return clampOutputDimensions(
                width: Double(std.width) * safeScale * safeBacking * 4.0,
                height: Double(std.height) * safeScale * safeBacking * 4.0,
                maxEdge: maxEdge
            )
        case .native1to1:
            return clampOutputDimensions(
                width: Double(std.width),
                height: Double(std.height),
                maxEdge: maxEdge
            )
        }
    }

    // MARK: - Interactive Hit-Testing & Handle Resizing

    public static func hitTestHandle(
        pointInView point: CGPoint,
        boxInView box: CGRect,
        resizable: Bool,
        handleRadius: Double = 10.0
    ) -> CaptureHandle? {
        let std = box.standardized
        guard std.width > 0.5, std.height > 0.5 else { return nil }

        if resizable {
            let r = CGFloat(max(4.0, handleRadius))
            let corners: [(CaptureHandle, CGPoint)] = [
                (.topLeft, CGPoint(x: std.minX, y: std.minY)),
                (.topRight, CGPoint(x: std.maxX, y: std.minY)),
                (.bottomRight, CGPoint(x: std.maxX, y: std.maxY)),
                (.bottomLeft, CGPoint(x: std.minX, y: std.maxY))
            ]
            for (handle, corner) in corners {
                let dx = point.x - corner.x
                let dy = point.y - corner.y
                if dx * dx + dy * dy <= r * r {
                    return handle
                }
            }

            let edgeBand = CGFloat(max(4.0, handleRadius * 0.7))
            let withinX = point.x >= std.minX - edgeBand && point.x <= std.maxX + edgeBand
            let withinY = point.y >= std.minY - edgeBand && point.y <= std.maxY + edgeBand

            if withinX && abs(point.y - std.minY) <= edgeBand { return .top }
            if withinX && abs(point.y - std.maxY) <= edgeBand { return .bottom }
            if withinY && abs(point.x - std.minX) <= edgeBand { return .left }
            if withinY && abs(point.x - std.maxX) <= edgeBand { return .right }
        }

        if std.insetBy(dx: -4, dy: -4).contains(point) {
            return .inside
        }
        return nil
    }

    public static func resizedRect(
        initialRect: CGRect,
        handle: CaptureHandle,
        currentPoint: CGPoint,
        lockAspect: Bool = false,
        minEdge: Double = 8.0
    ) -> CGRect {
        let std = initialRect.standardized
        let minE = CGFloat(max(1.0, minEdge))
        var minX = std.minX
        var maxX = std.maxX
        var minY = std.minY
        var maxY = std.maxY

        let aspect = std.height > 1e-6 ? (std.width / std.height) : 1.0

        switch handle {
        case .inside:
            return std
        case .left:
            minX = min(currentPoint.x, maxX - minE)
        case .right:
            maxX = max(currentPoint.x, minX + minE)
        case .top:
            minY = min(currentPoint.y, maxY - minE)
        case .bottom:
            maxY = max(currentPoint.y, minY + minE)
        case .topLeft:
            var w = max(minE, maxX - currentPoint.x)
            var h = max(minE, maxY - currentPoint.y)
            if lockAspect {
                if w / max(h, 1e-6) > aspect {
                    h = max(minE, w / aspect)
                } else {
                    w = max(minE, h * aspect)
                }
            }
            minX = maxX - w
            minY = maxY - h
        case .topRight:
            var w = max(minE, currentPoint.x - minX)
            var h = max(minE, maxY - currentPoint.y)
            if lockAspect {
                if w / max(h, 1e-6) > aspect {
                    h = max(minE, w / aspect)
                } else {
                    w = max(minE, h * aspect)
                }
            }
            maxX = minX + w
            minY = maxY - h
        case .bottomRight:
            var w = max(minE, currentPoint.x - minX)
            var h = max(minE, currentPoint.y - minY)
            if lockAspect {
                if w / max(h, 1e-6) > aspect {
                    h = max(minE, w / aspect)
                } else {
                    w = max(minE, h * aspect)
                }
            }
            maxX = minX + w
            maxY = minY + h
        case .bottomLeft:
            var w = max(minE, maxX - currentPoint.x)
            var h = max(minE, currentPoint.y - minY)
            if lockAspect {
                if w / max(h, 1e-6) > aspect {
                    h = max(minE, w / aspect)
                } else {
                    w = max(minE, h * aspect)
                }
            }
            minX = maxX - w
            maxY = minY + h
        }

        return CGRect(x: minX, y: minY, width: max(minE, maxX - minX), height: max(minE, maxY - minY))
    }

    // MARK: - Dimension Parsing, Formatting & Sequential File Naming

    /// Parses user-typed dimensions (supporting Chinese IME full-width numerals, punctuation, and unit suffixes).
    public static func parseDimensionInput(_ rawInput: String, unit: FixedCaptureUnit) -> Double? {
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
            default:
                normalized.unicodeScalars.append(scalar)
            }
        }

        var trimmed = normalized.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let lower = trimmed.lowercased()
        var factor = 1.0
        let suffixes: [(String, Double)] = [
            ("mm", unit == .microns ? 1000.0 : 1.0),
            ("毫米", unit == .microns ? 1000.0 : 1.0),
            ("µm", 1.0),
            ("μm", 1.0),
            ("um", 1.0),
            ("微米", 1.0),
            ("px", 1.0),
            ("像素", 1.0)
        ]
        for (suffix, mult) in suffixes where lower.hasSuffix(suffix) {
            trimmed = String(trimmed.dropLast(suffix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            factor = mult
            break
        }

        guard let parsed = Double(trimmed), parsed.isFinite, parsed > 0 else { return nil }
        let scaled = parsed * factor
        switch unit {
        case .pixels:
            return Double(clampedPixelDimension(Int(scaled.rounded())))
        case .microns:
            return clampedMicronDimension(scaled)
        }
    }

    public static func formatMicrons(_ value: Double) -> String {
        guard value.isFinite, value > 0 else { return "0" }
        if abs(value - value.rounded()) < 0.05 {
            return "\(Int(value.rounded()))"
        }
        return String(format: "%.1f", value)
    }

    public static func sanitizeFilenameStem(_ rawTitle: String) -> String {
        let disallowed = CharacterSet(charactersIn: "/:\\?%*|\"<>\n\r\t")
        let replaced = rawTitle.unicodeScalars.map { disallowed.contains($0) ? "_" : String($0) }.joined()
        let trimmed = replaced.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ".")))
        return trimmed.isEmpty ? "Slide" : trimmed
    }

    /// Generates a guaranteed non-colliding sequential file URL inside `directoryURL`, e.g. `Slide_1024x1024px_001.png`.
    public static func nextSequentialFileURL(
        in directoryURL: URL,
        stem: String,
        descriptor: String,
        fileExtension: String,
        fileManager: FileManager = .default
    ) -> URL {
        let safeStem = sanitizeFilenameStem(stem)
        let safeDescriptor = descriptor.isEmpty ? "" : sanitizeFilenameStem(descriptor)
        let prefix = safeDescriptor.isEmpty ? "\(safeStem)_" : "\(safeStem)_\(safeDescriptor)_"
        let lowerExt = fileExtension.lowercased()

        var maxExistingIndex = 0
        if let entries = try? fileManager.contentsOfDirectory(atPath: directoryURL.path) {
            for entry in entries {
                let url = URL(fileURLWithPath: entry)
                guard url.pathExtension.lowercased() == lowerExt else { continue }
                let baseName = url.deletingPathExtension().lastPathComponent
                guard baseName.hasPrefix(prefix) else { continue }
                let suffix = String(baseName.dropFirst(prefix.count))
                if let idx = Int(suffix), idx > maxExistingIndex {
                    maxExistingIndex = idx
                }
            }
        }

        var nextIndex = maxExistingIndex + 1
        while true {
            let filename = String(format: "%@%03d.%@", prefix, nextIndex, lowerExt)
            let candidate = directoryURL.appendingPathComponent(filename, isDirectory: false)
            if !fileManager.fileExists(atPath: candidate.path) {
                return candidate
            }
            nextIndex += 1
        }
    }
}
