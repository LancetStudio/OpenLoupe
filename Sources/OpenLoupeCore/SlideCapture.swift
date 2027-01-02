import CoreGraphics
import Darwin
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

/// Pure-geometry pre-validated plan for locking a freehand region into fixed pixel viewfinder mode
/// without cropping the original tissue selection or silently exceeding expansion tolerances.
public struct FixedPixelLockPlan: Equatable, Sendable {
    public let widthPx: Int
    public let heightPx: Int
    public let centerOffsetPoints: CGSize
    public let targetViewportCenterL0: CGPoint?
    public let targetViewportScale: Double?
    public let finalLevel0Rect: CGRect

    public var requiresViewportUpdate: Bool {
        targetViewportCenterL0 != nil || targetViewportScale != nil
    }
}

/// Pure-geometry pre-validated plan for locking a freehand region into physical micron capture mode
/// without cropping or silently expanding beyond tolerance.
public struct FixedMicronLockPlan: Equatable, Sendable {
    public let widthMicrons: Double
    public let heightMicrons: Double
    public let centerL0: CGPoint
    public let finalLevel0Rect: CGRect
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

    /// Single source of truth for whether a freehand Level-0 capture rectangle is valid and capturable.
    public static func isValidFreeRegion(_ rectL0: CGRect?) -> Bool {
        guard let rectL0 else { return false }
        let std = rectL0.standardized
        return std.minX.isFinite
            && std.minY.isFinite
            && std.width.isFinite
            && std.height.isFinite
            && std.width > 0.5
            && std.height > 0.5
    }

    /// Center and fit a selected region, leaving room for its handles on each edge.
    public static func focusViewport(for rect: CGRect, canvas: CGSize,
                                     bounds: (min: Double, max: Double)) -> SlideViewportState? {
        guard isValidFreeRegion(rect), rect.midX.isFinite, rect.midY.isFinite,
              canvas.width.isFinite, canvas.height.isFinite, min(canvas.width, canvas.height) > 10,
              bounds.min > 0, bounds.max.isFinite, bounds.max >= bounds.min else { return nil }
        let fit = 0.80 * min(canvas.width / rect.width, canvas.height / rect.height)
        return SlideViewportState(centerX: rect.midX, centerY: rect.midY,
                                  scale: min(bounds.max, max(fit, bounds.min)))
    }

    /// Translate without changing size. When the view shrinks, do not crop the stored region.
    public static func movedFrame(_ frame: CGRect, translation: CGSize, canvas: CGSize) -> CGRect {
        func offset(_ origin: Double, _ length: Double, _ limit: Double, _ delta: Double) -> Double {
            let available = limit - length
            return min(max(origin + delta, min(0, available)), max(0, available))
        }
        return CGRect(x: offset(frame.minX, frame.width, canvas.width, translation.width),
                      y: offset(frame.minY, frame.height, canvas.height, translation.height),
                      width: frame.width, height: frame.height)
    }

    /// Computes the true slide-intersected viewport indicator box inside a minimap of size `mapSize`.
    /// Returns `nil` when the viewport is panned completely off-slide rather than pinning a bogus box to an edge.
    public static func minimapViewportBox(
        visibleRect: CGRect,
        slideWidth: Int,
        slideHeight: Int,
        mapSize: CGSize,
        minEdge: Double = 8.0
    ) -> CGRect? {
        guard slideWidth > 0, slideHeight > 0,
              mapSize.width.isFinite, mapSize.height.isFinite,
              mapSize.width > 0, mapSize.height > 0 else {
            return nil
        }
        let std = visibleRect.standardized
        guard std.minX.isFinite, std.minY.isFinite,
              std.width.isFinite, std.height.isFinite,
              std.width > 0, std.height > 0 else {
            return nil
        }
        let slideRect = CGRect(x: 0, y: 0, width: Double(slideWidth), height: Double(slideHeight))
        let intersection = std.intersection(slideRect)
        guard !intersection.isNull, !intersection.isEmpty,
              intersection.width > 1e-6, intersection.height > 1e-6 else {
            return nil
        }

        let scaleX = Double(mapSize.width) / Double(slideWidth)
        let scaleY = Double(mapSize.height) / Double(slideHeight)
        let rawX = Double(intersection.minX) * scaleX
        let rawY = Double(intersection.minY) * scaleY
        let rawW = Double(intersection.width) * scaleX
        let rawH = Double(intersection.height) * scaleY

        let safeMin = max(1.0, minEdge)
        let boxW = min(Double(mapSize.width), max(safeMin, rawW))
        let boxH = min(Double(mapSize.height), max(safeMin, rawH))
        let centerX = rawX + rawW * 0.5
        let centerY = rawY + rawH * 0.5
        let x = min(max(centerX - boxW * 0.5, 0.0), max(0.0, Double(mapSize.width) - boxW))
        let y = min(max(centerY - boxH * 0.5, 0.0), max(0.0, Double(mapSize.height) - boxH))
        return CGRect(x: x, y: y, width: boxW, height: boxH)
    }

    /// Computes vertical top-offset needed for top-right capture controls / toasts to avoid colliding with
    /// the top-left calibrated scale bar at any window width or scale-bar label width.
    public static func captureTopOverlapOffset(
        canvasWidth: CGFloat,
        scaleBarSize: CGSize,
        rightPanelWidth: CGFloat,
        inset: CGFloat = 14,
        horizontalGap: CGFloat = 12,
        verticalGap: CGFloat = 8
    ) -> CGFloat {
        guard canvasWidth.isFinite, canvasWidth > 10,
              scaleBarSize.width.isFinite, scaleBarSize.height.isFinite,
              scaleBarSize.width > 0, scaleBarSize.height > 0,
              rightPanelWidth.isFinite, rightPanelWidth > 0 else {
            return 0
        }
        let requiredWidth = inset + scaleBarSize.width + horizontalGap + rightPanelWidth + inset
        return canvasWidth < requiredWidth ? (scaleBarSize.height + verticalGap) : 0
    }

    /// Resolves and clamps the floating capture control card's top-left origin inside the canvas.
    /// When `userOrigin` is `nil`, docks at the default top-right resting position (clearing the top-left HUD when narrow).
    /// When `userOrigin` is non-nil (after dragging), clamps strictly inside the visible canvas so window resizes
    /// or capture mode changes never leave the dialog partially offscreen.
    public static func floatingControlCardOrigin(
        userOrigin: CGPoint?,
        cardSize: CGSize,
        canvasSize: CGSize,
        topLeftHUDSize: CGSize,
        inset: CGFloat = 14
    ) -> CGPoint {
        let safeInset = max(0, inset.isFinite ? inset : 14)
        guard canvasSize.width.isFinite, canvasSize.height.isFinite,
              canvasSize.width > 10, canvasSize.height > 10 else {
            return CGPoint(x: safeInset, y: safeInset)
        }
        let safeCardW = (cardSize.width.isFinite && cardSize.width > 0) ? cardSize.width : 436
        let safeCardH = (cardSize.height.isFinite && cardSize.height > 0) ? cardSize.height : 244

        let maxX = max(0, canvasSize.width - safeInset - safeCardW)
        let minX = min(safeInset, maxX)
        let maxY = max(0, canvasSize.height - safeInset - safeCardH)
        let minY = min(safeInset, maxY)

        if let userOrigin, userOrigin.x.isFinite, userOrigin.y.isFinite {
            return CGPoint(
                x: min(max(userOrigin.x, minX), maxX),
                y: min(max(userOrigin.y, minY), maxY)
            )
        }

        let topOffset = captureTopOverlapOffset(
            canvasWidth: canvasSize.width,
            scaleBarSize: topLeftHUDSize,
            rightPanelWidth: safeCardW,
            inset: safeInset
        )
        let defaultY = min(safeInset + topOffset, maxY)
        return CGPoint(x: maxX, y: max(minY, defaultY))
    }

    /// Computes the top-right vertical origin for capture confirmation toasts so they never collide with
    /// the top-left HUD or the (possibly user-repositioned) floating capture control card.
    public static func floatingToastTopOffset(
        canvasSize: CGSize,
        topLeftHUDSize: CGSize,
        toastWidth: CGFloat = 376,
        toastHeight: CGFloat = 62,
        controlCardFrame: CGRect?,
        inset: CGFloat = 14,
        spacing: CGFloat = 10
    ) -> CGFloat {
        let safeInset = max(0, inset.isFinite ? inset : 14)
        let baseTop = safeInset + captureTopOverlapOffset(
            canvasWidth: canvasSize.width,
            scaleBarSize: topLeftHUDSize,
            rightPanelWidth: toastWidth,
            inset: safeInset
        )
        guard let card = controlCardFrame, !card.isEmpty,
              canvasSize.width.isFinite, canvasSize.height.isFinite,
              canvasSize.width > 10, canvasSize.height > 10 else {
            return baseTop
        }
        let toastX = max(0, canvasSize.width - safeInset - toastWidth)
        let toastRect = CGRect(x: toastX, y: baseTop, width: toastWidth, height: toastHeight)
        guard toastRect.intersects(card.insetBy(dx: -6, dy: -6)) else {
            return baseTop
        }
        let belowCard = card.maxY + spacing
        let maxAllowedY = max(safeInset, canvasSize.height - safeInset - toastHeight)
        if belowCard <= maxAllowedY {
            return belowCard
        }
        let aboveCard = card.minY - spacing - toastHeight
        if aboveCard >= baseTop {
            return aboveCard
        }
        return min(belowCard, maxAllowedY)
    }

    /// Computes a collision-free center point for the capture dimension badge, respecting both canvas bounds
    /// and the actual (possibly user-repositioned) floating capture card frame.
    public static func dimensionBadgePosition(
        boxRect: CGRect,
        canvasSize: CGSize,
        badgeSize: CGSize = CGSize(width: 210, height: 26),
        rightPanelFrame: CGRect?
    ) -> CGPoint {
        let halfW = max(badgeSize.width * 0.5, 10)
        let halfH = max(badgeSize.height * 0.5, 10)
        let marginX = min(halfW + 6, max(12, canvasSize.width * 0.5))
        let badgeX = min(max(boxRect.midX, marginX), max(marginX, canvasSize.width - marginX))

        let placeInsideTop = boxRect.minY < (badgeSize.height + 12)
        let topBadgeY = placeInsideTop
            ? min(max(halfH + 8, canvasSize.height - halfH - 10), max(halfH + 8, boxRect.minY + halfH + 5))
            : max(halfH + 8, boxRect.minY - halfH - 5)

        if let panel = rightPanelFrame, !panel.isEmpty {
            let expandedPanel = panel.insetBy(dx: -6, dy: -6)
            let topBadgeRect = CGRect(x: badgeX - halfW, y: topBadgeY - halfH, width: halfW * 2, height: halfH * 2)
            if topBadgeRect.intersects(expandedPanel) {
                let belowY = boxRect.maxY + halfH + 5
                let belowRect = CGRect(x: badgeX - halfW, y: belowY - halfH, width: halfW * 2, height: halfH * 2)
                if belowY + halfH <= canvasSize.height - 10 && !belowRect.intersects(expandedPanel) {
                    return CGPoint(x: badgeX, y: belowY)
                }
                let belowPanelY = expandedPanel.maxY + halfH + 4
                if belowPanelY + halfH <= canvasSize.height - 10 {
                    return CGPoint(x: badgeX, y: max(belowPanelY, boxRect.maxY - halfH - 5))
                }
                let abovePanelY = expandedPanel.minY - halfH - 4
                if abovePanelY >= halfH + 8 {
                    return CGPoint(x: badgeX, y: abovePanelY)
                }
                let fallbackY = min(
                    max(halfH + 8, canvasSize.height - halfH - 10),
                    max(expandedPanel.maxY + halfH + 4, boxRect.maxY - halfH - 5)
                )
                return CGPoint(x: badgeX, y: fallbackY)
            }
        }
        return CGPoint(x: badgeX, y: topBadgeY)
    }

    /// Pure-geometry pre-simulation for locking a freehand region into fixed pixel viewfinder mode.
    /// Guarantees uniform aspect-preserving scaling into `[32, 8192]` (max `256:1`), full containment
    /// of `rectL0` on all 4 edges within `containmentToleranceL0`, and `<= maxExpansionRatio` expansion
    /// on both axes before any viewport or preference state is mutated.
    public static func planLockFreeRegionToFixedPixels(
        rectL0: CGRect,
        currentCenterL0: CGPoint,
        currentViewportScale: Double,
        scaleBounds: (min: Double, max: Double),
        slideBaseSize: CGSize,
        canvasPointSize: CGSize,
        backingScaleFactor: Double,
        maxEdge: Int = maxExportEdge,
        maxExpansionRatio: Double = 0.015,
        containmentToleranceL0: Double = 1e-4
    ) -> FixedPixelLockPlan? {
        guard isValidFreeRegion(rectL0),
              currentViewportScale.isFinite, currentViewportScale > 0,
              backingScaleFactor.isFinite, backingScaleFactor >= 1.0,
              scaleBounds.min.isFinite, scaleBounds.max.isFinite,
              scaleBounds.min > 0, scaleBounds.max >= scaleBounds.min,
              slideBaseSize.width > 0, slideBaseSize.height > 0 else {
            return nil
        }

        let std = rectL0.standardized
        let safeCanvasW = canvasPointSize.width > 10 ? Double(canvasPointSize.width) : 1200.0
        let safeCanvasH = canvasPointSize.height > 10 ? Double(canvasPointSize.height) : 800.0
        let safeCanvas = CGSize(width: safeCanvasW, height: safeCanvasH)
        let safeBacking = max(1.0, backingScaleFactor)

        guard maxEdge >= minPixelDimension else { return nil }
        let limit = min(maxEdge, maxExportEdge)
        let rawW = Double(std.width) * currentViewportScale * safeBacking
        let rawH = Double(std.height) * currentViewportScale * safeBacking
        guard rawW.isFinite, rawH.isFinite, rawW > 0, rawH > 0 else { return nil }

        let kMin = max(Double(minPixelDimension) / rawW, Double(minPixelDimension) / rawH)
        let kMax = min(Double(limit) / rawW, Double(limit) / rawH)
        guard kMin.isFinite, kMax.isFinite, kMin <= kMax + 1e-9 else {
            return nil
        }

        let baseK: Double
        if kMin > 1.0 {
            baseK = kMin
        } else if kMax < 1.0 {
            baseK = kMax
        } else {
            baseK = 1.0
        }

        func satisfiesBounds(_ finalL0: CGRect) -> (ok: Bool, maxExpansion: Double) {
            guard finalL0.minX.isFinite, finalL0.minY.isFinite,
                  finalL0.width.isFinite, finalL0.height.isFinite,
                  finalL0.width > 0, finalL0.height > 0 else {
                return (false, .infinity)
            }
            let containsAll = finalL0.minX <= std.minX + containmentToleranceL0
                && finalL0.minY <= std.minY + containmentToleranceL0
                && finalL0.maxX >= std.maxX - containmentToleranceL0
                && finalL0.maxY >= std.maxY - containmentToleranceL0
            guard containsAll else { return (false, .infinity) }
            let wExp = (Double(finalL0.width) - Double(std.width)) / max(Double(std.width), 1e-9)
            let hExp = (Double(finalL0.height) - Double(std.height)) / max(Double(std.height), 1e-9)
            guard wExp >= -1e-4, hExp >= -1e-4,
                  wExp <= maxExpansionRatio + 1e-9,
                  hExp <= maxExpansionRatio + 1e-9 else {
                return (false, .infinity)
            }
            return (true, max(max(0.0, wExp), max(0.0, hExp)))
        }

        func candidatePairs(for targetW: Double, _ targetH: Double) -> [(Int, Int)] {
            let ws = [ceil(targetW), targetW.rounded(), floor(targetW)].map { min(limit, clampedPixelDimension(Int($0))) }
            let hs = [ceil(targetH), targetH.rounded(), floor(targetH)].map { min(limit, clampedPixelDimension(Int($0))) }
            var seen = Set<Int64>()
            var pairs: [(Int, Int)] = []
            for w in ws {
                for h in hs {
                    let key = (Int64(w) << 32) | Int64(h)
                    if seen.insert(key).inserted {
                        pairs.append((w, h))
                    }
                }
            }
            return pairs
        }

        // 1. Try keeping current viewport unchanged when baseK == 1.0 (zero viewport jump).
        if abs(baseK - 1.0) < 1e-9 {
            let visL0 = CGRect(
                x: Double(currentCenterL0.x) - safeCanvasW / (2.0 * currentViewportScale),
                y: Double(currentCenterL0.y) - safeCanvasH / (2.0 * currentViewportScale),
                width: safeCanvasW / currentViewportScale,
                height: safeCanvasH / currentViewportScale
            )
            let viewRect = level0RectToView(std, visibleLevel0Rect: visL0, viewportScale: currentViewportScale)
            let proposedOffset = CGSize(
                width: Double(viewRect.midX) - safeCanvasW * 0.5,
                height: Double(viewRect.midY) - safeCanvasH * 0.5
            )
            var bestInPlace: (plan: FixedPixelLockPlan, score: Double)?
            for (wPx, hPx) in candidatePairs(for: rawW, rawH) {
                let layout = fixedPixelViewfinderLayout(
                    widthPx: wPx,
                    heightPx: hPx,
                    centerOffsetPoints: proposedOffset,
                    canvasPointSize: safeCanvas,
                    backingScaleFactor: safeBacking,
                    visibleLevel0Rect: visL0,
                    viewportScale: currentViewportScale
                )
                let check = satisfiesBounds(layout.level0Rect)
                if check.ok {
                    let plan = FixedPixelLockPlan(
                        widthPx: wPx,
                        heightPx: hPx,
                        centerOffsetPoints: layout.clampedCenterOffset,
                        targetViewportCenterL0: nil,
                        targetViewportScale: nil,
                        finalLevel0Rect: layout.level0Rect
                    )
                    if bestInPlace == nil || check.maxExpansion < bestInPlace!.score {
                        bestInPlace = (plan, check.maxExpansion)
                    }
                }
            }
            if let bestInPlace {
                return bestInPlace.plan
            }
        }

        // 2. Simulate re-centering and adjusting viewport scale to match fitted viewfinder geometry.
        let marginX = Double(slideBaseSize.width) * 0.15
        let marginY = Double(slideBaseSize.height) * 0.15
        let clampedCenterX = min(max(Double(std.midX), -marginX), Double(slideBaseSize.width) + marginX)
        let clampedCenterY = min(max(Double(std.midY), -marginY), Double(slideBaseSize.height) + marginY)
        let clampedCenter = CGPoint(x: clampedCenterX, y: clampedCenterY)

        var kTrials: [Double] = [baseK]
        if kMin > 1.0 {
            let doubled = min(kMax, baseK * 2.0)
            if doubled > baseK + 1e-6 {
                kTrials.append(doubled)
            }
        }

        var bestAdjusted: (plan: FixedPixelLockPlan, score: Double)?
        for k in kTrials {
            let targetW = rawW * k
            let targetH = rawH * k
            for (wPx, hPx) in candidatePairs(for: targetW, targetH) {
                let rawPtW = Double(wPx) / safeBacking
                let rawPtH = Double(hPx) / safeBacking
                let fitRatio: Double
                if rawPtW > safeCanvasW * 0.92 || rawPtH > safeCanvasH * 0.92 {
                    fitRatio = min((safeCanvasW * 0.86) / rawPtW, (safeCanvasH * 0.86) / rawPtH)
                } else {
                    fitRatio = 1.0
                }
                let boxW = max(1e-3, rawPtW * fitRatio)
                let boxH = max(1e-3, rawPtH * fitRatio)

                // Use the smaller scale across both axes so neither width nor height clips `std`.
                let desiredScale = min(boxW / Double(std.width), boxH / Double(std.height))
                guard desiredScale.isFinite, desiredScale > 0 else { continue }
                let clampedScale = min(max(desiredScale, scaleBounds.min), scaleBounds.max)

                let simVisL0 = CGRect(
                    x: clampedCenterX - safeCanvasW / (2.0 * clampedScale),
                    y: clampedCenterY - safeCanvasH / (2.0 * clampedScale),
                    width: safeCanvasW / clampedScale,
                    height: safeCanvasH / clampedScale
                )
                let offsetPts = CGSize(
                    width: (Double(std.midX) - clampedCenterX) * clampedScale,
                    height: (Double(std.midY) - clampedCenterY) * clampedScale
                )
                let layout = fixedPixelViewfinderLayout(
                    widthPx: wPx,
                    heightPx: hPx,
                    centerOffsetPoints: offsetPts,
                    canvasPointSize: safeCanvas,
                    backingScaleFactor: safeBacking,
                    visibleLevel0Rect: simVisL0,
                    viewportScale: clampedScale
                )
                let check = satisfiesBounds(layout.level0Rect)
                if check.ok {
                    let plan = FixedPixelLockPlan(
                        widthPx: wPx,
                        heightPx: hPx,
                        centerOffsetPoints: layout.clampedCenterOffset,
                        targetViewportCenterL0: clampedCenter,
                        targetViewportScale: clampedScale,
                        finalLevel0Rect: layout.level0Rect
                    )
                    if bestAdjusted == nil || check.maxExpansion < bestAdjusted!.score {
                        bestAdjusted = (plan, check.maxExpansion)
                    }
                }
            }
            if let bestAdjusted {
                return bestAdjusted.plan
            }
        }
        return nil
    }

    /// Pure-geometry pre-simulation for locking a freehand region into physical micron capture mode.
    /// Validates both X and Y calibration axes, rounds up to `0.1 µm` to prevent silent cropping,
    /// clamps to `[minMicronDimension, maxMicronDimension]`, and verifies both full containment and
    /// expansion tolerance (`<= maxExpansionRatio`) on both axes.
    public static func planLockFreeRegionToFixedMicrons(
        rectL0: CGRect,
        micronsPerPixelX: Double,
        micronsPerPixelY: Double? = nil,
        maxExpansionRatio: Double = 0.015,
        containmentToleranceL0: Double = 1e-4
    ) -> FixedMicronLockPlan? {
        guard isValidFreeRegion(rectL0),
              micronsPerPixelX.isFinite, micronsPerPixelX > 0 else {
            return nil
        }
        let mppY: Double
        if let explicitY = micronsPerPixelY {
            guard explicitY.isFinite, explicitY > 0 else { return nil }
            mppY = explicitY
        } else {
            mppY = micronsPerPixelX
        }

        let std = rectL0.standardized
        let rawWUm = Double(std.width) * micronsPerPixelX
        let rawHUm = Double(std.height) * mppY
        guard rawWUm.isFinite, rawHUm.isFinite, rawWUm > 0, rawHUm > 0 else { return nil }

        let ceiledWUm = ceil(rawWUm * 10.0 - 1e-9) / 10.0
        let ceiledHUm = ceil(rawHUm * 10.0 - 1e-9) / 10.0
        let clampedWUm = clampedMicronDimension(ceiledWUm)
        let clampedHUm = clampedMicronDimension(ceiledHUm)
        let centerL0 = CGPoint(x: std.midX, y: std.midY)

        let actualL0 = fixedMicronsLevel0Rect(
            widthMicrons: clampedWUm,
            heightMicrons: clampedHUm,
            centerL0: centerL0,
            micronsPerPixelX: micronsPerPixelX,
            micronsPerPixelY: mppY
        )

        let containsAll = actualL0.minX <= std.minX + containmentToleranceL0
            && actualL0.minY <= std.minY + containmentToleranceL0
            && actualL0.maxX >= std.maxX - containmentToleranceL0
            && actualL0.maxY >= std.maxY - containmentToleranceL0
        guard containsAll else { return nil }

        let wExp = (Double(actualL0.width) - Double(std.width)) / max(Double(std.width), 1e-9)
        let hExp = (Double(actualL0.height) - Double(std.height)) / max(Double(std.height), 1e-9)
        guard wExp >= -1e-4, hExp >= -1e-4,
              wExp <= maxExpansionRatio + 1e-9,
              hExp <= maxExpansionRatio + 1e-9 else {
            return nil
        }

        return FixedMicronLockPlan(
            widthMicrons: clampedWUm,
            heightMicrons: clampedHUm,
            centerL0: centerL0,
            finalLevel0Rect: actualL0
        )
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
            // Always reserve an inner drag core so small boxes remain movable from their center
            // instead of having corner/edge handles swallow the entire interior.
            let insetX = min(r, std.width * 0.32)
            let insetY = min(r, std.height * 0.32)
            let innerCore = CGRect(
                x: std.minX + insetX,
                y: std.minY + insetY,
                width: max(0, std.width - insetX * 2),
                height: max(0, std.height - insetY * 2)
            )
            if innerCore.width > 0, innerCore.height > 0, innerCore.contains(point) {
                return .inside
            }

            let corners: [(handle: CaptureHandle, point: CGPoint, isExteriorQuadrant: Bool)] = [
                (.topLeft, CGPoint(x: std.minX, y: std.minY), point.x <= std.minX && point.y <= std.minY),
                (.topRight, CGPoint(x: std.maxX, y: std.minY), point.x >= std.maxX && point.y <= std.minY),
                (.bottomRight, CGPoint(x: std.maxX, y: std.maxY), point.x >= std.maxX && point.y >= std.maxY),
                (.bottomLeft, CGPoint(x: std.minX, y: std.maxY), point.x <= std.minX && point.y >= std.maxY)
            ]
            let interiorCornerRadius = min(r, max(4.0, min(std.width, std.height) * 0.32))
            var bestCorner: (handle: CaptureHandle, distSq: CGFloat)?
            for corner in corners {
                let effectiveR = corner.isExteriorQuadrant ? r : interiorCornerRadius
                let dx = point.x - corner.point.x
                let dy = point.y - corner.point.y
                let distSq = dx * dx + dy * dy
                if distSq <= effectiveR * effectiveR {
                    if bestCorner == nil || distSq < bestCorner!.distSq {
                        bestCorner = (corner.handle, distSq)
                    }
                }
            }
            if let bestCorner {
                return bestCorner.handle
            }

            let edgeBand = CGFloat(max(4.0, handleRadius * 0.7))
            let withinX = point.x >= std.minX - edgeBand && point.x <= std.maxX + edgeBand
            let withinY = point.y >= std.minY - edgeBand && point.y <= std.maxY + edgeBand

            var bestEdge: (handle: CaptureHandle, dist: CGFloat)?
            if withinX {
                let dTop = abs(point.y - std.minY)
                if dTop <= edgeBand && (bestEdge == nil || dTop < bestEdge!.dist) {
                    bestEdge = (.top, dTop)
                }
                let dBottom = abs(point.y - std.maxY)
                if dBottom <= edgeBand && (bestEdge == nil || dBottom < bestEdge!.dist) {
                    bestEdge = (.bottom, dBottom)
                }
            }
            if withinY {
                let dLeft = abs(point.x - std.minX)
                if dLeft <= edgeBand && (bestEdge == nil || dLeft < bestEdge!.dist) {
                    bestEdge = (.left, dLeft)
                }
                let dRight = abs(point.x - std.maxX)
                if dRight <= edgeBand && (bestEdge == nil || dRight < bestEdge!.dist) {
                    bestEdge = (.right, dRight)
                }
            }
            if let bestEdge {
                return bestEdge.handle
            }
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

    /// Parses user-typed dimensions (supporting Chinese IME full-width numerals, decimal points,
    /// standard thousands commas such as `1,024`, and unit suffixes matching `unit`).
    /// Rejects mismatched unit suffixes (e.g. `500px` in `µm` mode) and ambiguous comma strings,
    /// and validates bounds in `Double` before any `Int` conversion so huge inputs never trap.
    public static func parseDimensionInput(
        _ rawInput: String,
        unit: FixedCaptureUnit,
        clamp: Bool = true,
        maxEdge: Int = maxExportEdge
    ) -> Double? {
        var normalized = String()
        normalized.reserveCapacity(rawInput.count)
        for scalar in rawInput.unicodeScalars {
            switch scalar.value {
            case 0xFF10...0xFF19: // Full-width ０..９
                if let ascii = UnicodeScalar(scalar.value - 0xFF10 + 0x30) {
                    normalized.unicodeScalars.append(ascii)
                }
            case 0x3002, 0xFF0E: // 。 ．
                normalized.append(".")
            case 0xFF0C: // ，
                normalized.append(",")
            default:
                normalized.unicodeScalars.append(scalar)
            }
        }

        var trimmed = normalized.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let lower = trimmed.lowercased()
        let pixelSuffixes: [(String, Double)] = [
            ("px", 1.0),
            ("像素", 1.0)
        ]
        let micronSuffixes: [(String, Double)] = [
            ("mm", 1000.0),
            ("毫米", 1000.0),
            ("µm", 1.0),
            ("μm", 1.0),
            ("um", 1.0),
            ("微米", 1.0)
        ]

        let allowedSuffixes = (unit == .pixels) ? pixelSuffixes : micronSuffixes
        let forbiddenSuffixes = (unit == .pixels) ? micronSuffixes : pixelSuffixes

        // Reject unit suffixes that explicitly contradict the active unit mode.
        for (suffix, _) in forbiddenSuffixes where lower.hasSuffix(suffix) {
            return nil
        }

        var factor = 1.0
        for (suffix, mult) in allowedSuffixes where lower.hasSuffix(suffix) {
            trimmed = String(trimmed.dropLast(suffix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            factor = mult
            break
        }
        guard !trimmed.isEmpty else { return nil }

        // Disambiguate commas: strip only well-formed thousands separators (e.g. `1,024` or `12,500.5`);
        // reject ambiguous comma strings (e.g. `1,5` or `10,20`) rather than silently misinterpreting them.
        let numericText: String
        if trimmed.contains(",") {
            guard isValidThousandsGroupedNumber(trimmed) else { return nil }
            numericText = trimmed.replacingOccurrences(of: ",", with: "")
        } else {
            numericText = trimmed
        }

        guard let parsed = Double(numericText), parsed.isFinite, parsed > 0 else { return nil }
        let scaled = parsed * factor
        guard scaled.isFinite, scaled > 0 else { return nil }

        switch unit {
        case .pixels:
            let minD = Double(minPixelDimension)
            let maxD = Double(clampedPixelDimension(maxEdge))
            if clamp {
                let bounded = min(max(scaled.rounded(), minD), maxD)
                return Double(clampedPixelDimension(Int(bounded)))
            } else {
                guard scaled >= minD - 0.5, scaled <= maxD + 0.5 else { return nil }
                let rounded = scaled.rounded()
                guard rounded >= minD, rounded <= maxD else { return nil }
                return rounded
            }
        case .microns:
            if clamp {
                return clampedMicronDimension(scaled)
            } else {
                guard scaled >= minMicronDimension, scaled <= maxMicronDimension else { return nil }
                return scaled
            }
        }
    }

    private static func isValidThousandsGroupedNumber(_ text: String) -> Bool {
        let parts = text.split(separator: ".", maxSplits: 2, omittingEmptySubsequences: false)
        guard parts.count <= 2 else { return false }
        let intPart = parts[0]
        if parts.count == 2 {
            let fracPart = parts[1]
            guard !fracPart.isEmpty, fracPart.allSatisfy(\.isASCII), fracPart.allSatisfy(\.isNumber) else {
                return false
            }
        }
        let groups = intPart.split(separator: ",", omittingEmptySubsequences: false)
        guard groups.count >= 2 else { return false }
        guard let first = groups.first, (1...3).contains(first.count),
              first.allSatisfy({ $0.isASCII && $0.isNumber }) else {
            return false
        }
        for group in groups.dropFirst() {
            guard group.count == 3, group.allSatisfy({ $0.isASCII && $0.isNumber }) else {
                return false
            }
        }
        return true
    }

    /// Editable values must round-trip without the display label's rounding.
    public static func micronInput(_ value: Double) -> String {
        let text = String(value)
        return text.hasSuffix(".0") ? String(text.dropLast(2)) : text
    }

    public static func formatMicrons(_ value: Double) -> String {
        guard value.isFinite, value > 0 else { return "0" }
        if value <= Double(Int.max / 2), abs(value - value.rounded()) < 0.05 {
            return "\(Int(value.rounded()))"
        }
        return String(format: "%.1f", value)
    }

    public static func sanitizeFilenameStem(_ rawTitle: String, reserving suffix: String = "") -> String {
        let disallowed = CharacterSet(charactersIn: "/:\\?%*|\"<>\n\r\t")
        let replaced = rawTitle.unicodeScalars.map { disallowed.contains($0) ? "_" : String($0) }.joined()
        let trimmed = replaced.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ".")))
        // Leave the descriptor and sequence intact. Never split a composed character.
        var room = 255 - suffix.utf8.count
        let prefix = trimmed.prefix { character in
            room -= character.utf8.count
            return room >= 0
        }
        return prefix.isEmpty ? "Slide" : String(prefix)
    }

    /// Generates a non-colliding sequential file URL inside `directoryURL`, e.g. `Slide_1024x1024px_001.png`.
    public static func nextSequentialFileURL(
        in directoryURL: URL,
        stem: String,
        descriptor: String,
        fileExtension: String,
        fileManager: FileManager = .default
    ) -> URL {
        let (prefix, lowerExt, startIndex) = sequentialFilenameSeed(
            in: directoryURL,
            stem: stem,
            descriptor: descriptor,
            fileExtension: fileExtension,
            fileManager: fileManager
        )
        var nextIndex = startIndex
        while true {
            let filename = String(format: "%@%03lld.%@", prefix, Int64(nextIndex), lowerExt)
            let candidate = directoryURL.appendingPathComponent(filename, isDirectory: false)
            if !fileManager.fileExists(atPath: candidate.path) {
                return candidate
            }
            nextIndex = nextIndex == Int.max ? 1 : nextIndex + 1
        }
    }

    /// Atomically reserves a unique sequential file URL inside `directoryURL` using POSIX `O_CREAT | O_EXCL`,
    /// guaranteeing two concurrent windows saving to the same folder can never pick or overwrite the same filename.
    public static func reserveUniqueSequentialFileURL(
        in directoryURL: URL,
        stem: String,
        descriptor: String,
        fileExtension: String,
        fileManager: FileManager = .default
    ) throws -> URL {
        let (prefix, lowerExt, startIndex) = sequentialFilenameSeed(
            in: directoryURL,
            stem: stem,
            descriptor: descriptor,
            fileExtension: fileExtension,
            fileManager: fileManager
        )
        var nextIndex = startIndex
        for _ in 0..<100_000 {
            let filename = String(format: "%@%03lld.%@", prefix, Int64(nextIndex), lowerExt)
            let candidate = directoryURL.appendingPathComponent(filename, isDirectory: false)
            let fd = candidate.withUnsafeFileSystemRepresentation { cPath -> Int32 in
                guard let cPath else { return -1 }
                return Darwin.open(cPath, O_CREAT | O_EXCL | O_WRONLY, S_IRUSR | S_IWUSR | S_IRGRP | S_IROTH)
            }
            if fd >= 0 {
                Darwin.close(fd)
                return candidate
            }
            let err = errno
            if err == EEXIST {
                nextIndex = nextIndex == Int.max ? 1 : nextIndex + 1
                continue
            }
            let message = String(cString: strerror(err))
            throw SlideError.ioFailure(
                OpenLoupeLocalization.format("Cannot create export destination '%@'.", "\(filename) (\(message))")
            )
        }
        throw SlideError.ioFailure(
            OpenLoupeLocalization.format("Cannot create export destination '%@'.", directoryURL.lastPathComponent)
        )
    }

    public enum SafeExportError: Error, Equatable, Sendable {
        case conflictsWithSourceSlide
    }

    /// Safely writes encoded image data into `directoryURL` without overwriting `sourceSlideURL`
    /// (or its MRXS companion directory) or silently clobbering any existing file.
    /// Rejects source-slide collisions up front, writes to a private same-directory temporary file,
    /// and commits with a no-overwrite atomic primitive (`renamex_np(RENAME_EXCL)` -> `link` ->
    /// single-fd `O_CREAT | O_EXCL`) inside `NSFileCoordinator`. Failure cleanup only removes the
    /// private temporary file owned by this operation.
    public static func writeSafeExportImageData(
        _ data: Data,
        in directoryURL: URL,
        preferredStem: String,
        fileExtension: String,
        sourceSlideURL: URL,
        fileManager: FileManager = .default
    ) throws -> URL {
        let lowerExt = fileExtension.lowercased()
        let strippedStem = stripMatchingExtension(from: preferredStem, fileExtension: lowerExt)
        let stem = sanitizeFilenameStem(strippedStem, reserving: "_99999.\(lowerExt)")
        let primaryFilename = "\(stem).\(lowerExt)"
        let primaryURL = directoryURL.appendingPathComponent(primaryFilename, isDirectory: false)
        if conflictsWithSourceSlide(destinationURL: primaryURL, sourceURL: sourceSlideURL, fileManager: fileManager) {
            throw SafeExportError.conflictsWithSourceSlide
        }

        return try commitUniqueImageData(
            data,
            in: directoryURL,
            sourceSlideURL: sourceSlideURL,
            fileManager: fileManager
        ) { attempt in
            attempt == 1 ? primaryFilename : "\(stem)_\(attempt).\(lowerExt)"
        }
    }

    /// Atomically writes encoded sequential screenshot data into `directoryURL` with a non-colliding
    /// numbered filename (`<stem>_<descriptor>_001.<ext>`), never overwriting `sourceSlideURL` or
    /// any file created concurrently by another writer or File Provider sync.
    public static func writeUniqueSequentialImageData(
        _ data: Data,
        in directoryURL: URL,
        stem: String,
        descriptor: String,
        fileExtension: String,
        sourceSlideURL: URL,
        fileManager: FileManager = .default
    ) throws -> URL {
        let (prefix, lowerExt, startIndex) = sequentialFilenameSeed(
            in: directoryURL,
            stem: stem,
            descriptor: descriptor,
            fileExtension: fileExtension,
            fileManager: fileManager
        )
        return try commitUniqueImageData(
            data,
            in: directoryURL,
            sourceSlideURL: sourceSlideURL,
            fileManager: fileManager
        ) { attempt in
            let offset = attempt - 1
            let index = startIndex <= Int.max - offset ? (startIndex + offset) : (offset + 1)
            return String(format: "%@%03lld.%@", prefix, Int64(index), lowerExt)
        }
    }

    public static func stripMatchingExtension(from stem: String, fileExtension: String) -> String {
        let trimmed = stem.trimmingCharacters(in: .whitespacesAndNewlines)
        let lowerExt = fileExtension.lowercased()
        let suffixes: [String] = (lowerExt == "tiff" || lowerExt == "tif")
            ? [".tiff", ".tif"]
            : [".\(lowerExt)"]
        let lowerTrimmed = trimmed.lowercased()
        for suffix in suffixes where lowerTrimmed.hasSuffix(suffix) && trimmed.count > suffix.count {
            return String(trimmed.dropLast(suffix.count))
        }
        return trimmed
    }

    private struct FileIdentity: Equatable {
        let dev: dev_t
        let ino: ino_t
    }

    private static func fileIdentity(of url: URL) -> FileIdentity? {
        url.withUnsafeFileSystemRepresentation { cPath in
            guard let cPath else { return nil }
            var st = stat()
            guard Darwin.lstat(cPath, &st) == 0 else { return nil }
            return FileIdentity(dev: st.st_dev, ino: st.st_ino)
        }
    }

    private static func unlinkIfMatchingIdentity(_ url: URL, expected: FileIdentity?) {
        guard let expected, fileIdentity(of: url) == expected else { return }
        url.withUnsafeFileSystemRepresentation { cPath in
            if let cPath { _ = Darwin.unlink(cPath) }
        }
    }

    /// Exclusively creates a brand-new file at `destinationURL`, failing if any file already exists at that path.
    static func writeNewFileExclusively(_ data: Data, to destinationURL: URL) throws {
        let directoryURL = destinationURL.deletingLastPathComponent()
        let tempURL = directoryURL.appendingPathComponent(".openloupe-export-\(UUID().uuidString).tmp", isDirectory: false)
        var tempIdentity: FileIdentity? = nil
        var tempExists = false
        defer {
            if tempExists {
                unlinkIfMatchingIdentity(tempURL, expected: tempIdentity)
            }
        }
        do {
            try data.write(to: tempURL, options: [.withoutOverwriting])
            tempExists = true
            tempIdentity = fileIdentity(of: tempURL)
        } catch {
            tempExists = false
        }

        let filename = destinationURL.lastPathComponent
        let outcome: ExclusiveCommitOutcome
        if tempExists {
            outcome = commitStagedTempFile(from: tempURL, to: destinationURL, fallbackData: data, filename: filename)
        } else {
            outcome = writeDirectlyExclusively(data, to: destinationURL, filename: filename)
        }
        switch outcome {
        case .committed(let movedTemp):
            if movedTemp { tempExists = false }
        case .exists:
            throw SlideError.ioFailure(
                OpenLoupeLocalization.format("A file named '%@' appeared before export finished. Choose another name or save again to confirm overwriting it.", filename)
            )
        case .failure(let error):
            throw error
        }
    }

    private static func commitUniqueImageData(
        _ data: Data,
        in directoryURL: URL,
        sourceSlideURL: URL,
        fileManager: FileManager,
        filenameForAttempt: (Int) -> String
    ) throws -> URL {
        // Stage our full payload into a private temporary file in the destination directory first
        // so atomic exclusive rename/link either publishes the complete file or leaves nothing behind.
        let tempURL = directoryURL.appendingPathComponent(".openloupe-export-\(UUID().uuidString).tmp", isDirectory: false)
        if conflictsWithSourceSlide(destinationURL: tempURL, sourceURL: sourceSlideURL, fileManager: fileManager) {
            throw SafeExportError.conflictsWithSourceSlide
        }
        var tempExists = false
        var tempIdentity: FileIdentity? = nil
        defer {
            if tempExists {
                unlinkIfMatchingIdentity(tempURL, expected: tempIdentity)
            }
        }

        do {
            try data.write(to: tempURL, options: [.withoutOverwriting])
            tempExists = true
            tempIdentity = fileIdentity(of: tempURL)
        } catch {
            // Fallback when the provider forbids hidden sibling temp files: commit directly via open(O_EXCL) fd below.
            tempExists = false
        }

        let coordinator = NSFileCoordinator()
        for attempt in 1...100_000 {
            let filename = filenameForAttempt(attempt)
            let candidate = directoryURL.appendingPathComponent(filename, isDirectory: false)
            if conflictsWithSourceSlide(destinationURL: candidate, sourceURL: sourceSlideURL, fileManager: fileManager) {
                throw SafeExportError.conflictsWithSourceSlide
            }

            var coordinationError: NSError?
            var commitOutcome: ExclusiveCommitOutcome = .exists
            coordinator.coordinate(writingItemAt: candidate, options: [], error: &coordinationError) { coordinatedDest in
                if conflictsWithSourceSlide(destinationURL: coordinatedDest, sourceURL: sourceSlideURL, fileManager: fileManager) {
                    commitOutcome = .failure(SafeExportError.conflictsWithSourceSlide)
                    return
                }
                if tempExists {
                    commitOutcome = commitStagedTempFile(
                        from: tempURL,
                        to: coordinatedDest,
                        fallbackData: data,
                        filename: filename
                    )
                } else {
                    commitOutcome = writeDirectlyExclusively(data, to: coordinatedDest, filename: filename)
                }
            }
            if let coordinationError {
                throw coordinationError
            }
            switch commitOutcome {
            case .committed(let movedTemp):
                if movedTemp {
                    tempExists = false
                }
                return candidate
            case .exists:
                continue
            case .failure(let error):
                throw error
            }
        }

        throw SlideError.ioFailure(
            OpenLoupeLocalization.format("Cannot create export destination '%@'.", directoryURL.lastPathComponent)
        )
    }

    private enum ExclusiveCommitOutcome {
        case committed(movedTemp: Bool)
        case exists
        case failure(Error)
    }

    private static func commitStagedTempFile(
        from tempURL: URL,
        to destinationURL: URL,
        fallbackData: Data,
        filename: String
    ) -> ExclusiveCommitOutcome {
        let renameResult: Int32 = tempURL.withUnsafeFileSystemRepresentation { srcPath in
            destinationURL.withUnsafeFileSystemRepresentation { dstPath in
                guard let srcPath, let dstPath else { return -1 }
                return Darwin.renamex_np(srcPath, dstPath, UInt32(RENAME_EXCL))
            }
        }
        if renameResult == 0 {
            return .committed(movedTemp: true)
        }
        let renameErr = errno
        if renameErr == EEXIST {
            return .exists
        }
        // Volumes without RENAME_EXCL or single-file Sandbox authorization denying sibling rename:
        if renameErr == ENOTSUP || renameErr == EINVAL || renameErr == EXDEV || renameErr == EPERM || renameErr == EACCES {
            if renameErr == EPERM || renameErr == EACCES {
                return writeDirectlyExclusively(fallbackData, to: destinationURL, filename: filename)
            }
            let linkResult: Int32 = tempURL.withUnsafeFileSystemRepresentation { srcPath in
                destinationURL.withUnsafeFileSystemRepresentation { dstPath in
                    guard let srcPath, let dstPath else { return -1 }
                    return Darwin.link(srcPath, dstPath)
                }
            }
            if linkResult == 0 {
                return .committed(movedTemp: false)
            }
            let linkErr = errno
            if linkErr == EEXIST {
                return .exists
            }
            if linkErr == ENOTSUP || linkErr == EPERM || linkErr == EINVAL || linkErr == EXDEV {
                return writeDirectlyExclusively(fallbackData, to: destinationURL, filename: filename)
            }
            let message = String(cString: strerror(linkErr))
            return .failure(SlideError.ioFailure(
                OpenLoupeLocalization.format("Cannot create export destination '%@'.", "\(filename) (\(message))")
            ))
        }
        let message = String(cString: strerror(renameErr))
        return .failure(SlideError.ioFailure(
            OpenLoupeLocalization.format("Cannot create export destination '%@'.", "\(filename) (\(message))")
        ))
    }

    private static func writeDirectlyExclusively(
        _ data: Data,
        to destinationURL: URL,
        filename: String
    ) -> ExclusiveCommitOutcome {
        // Fallback for ExFAT/FAT32 volumes lacking RENAME_EXCL & hard links: open with O_CREAT | O_EXCL
        // and write all bytes directly through the owned file descriptor without closing & replacing.
        let fd = destinationURL.withUnsafeFileSystemRepresentation { cPath -> Int32 in
            guard let cPath else { return -1 }
            return Darwin.open(cPath, O_CREAT | O_EXCL | O_WRONLY, S_IRUSR | S_IWUSR | S_IRGRP | S_IROTH)
        }
        if fd < 0 {
            let err = errno
            if err == EEXIST {
                return .exists
            }
            let message = String(cString: strerror(err))
            return .failure(SlideError.ioFailure(
                OpenLoupeLocalization.format("Cannot create export destination '%@'.", "\(filename) (\(message))")
            ))
        }

        var createdStat = stat()
        var createdIdentity: FileIdentity? = Darwin.fstat(fd, &createdStat) == 0
            ? FileIdentity(dev: createdStat.st_dev, ino: createdStat.st_ino)
            : nil

        var writeErr: Int32 = 0
        data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            var written = 0
            while written < rawBuf.count {
                let n = Darwin.write(fd, base.advanced(by: written), rawBuf.count - written)
                if n > 0 {
                    written += n
                } else if n < 0 && errno == EINTR {
                    continue
                } else {
                    writeErr = errno
                    break
                }
            }
        }
        if writeErr == 0 {
            if Darwin.fsync(fd) != 0 && errno != ENOTSUP && errno != EINVAL {
                writeErr = errno
            }
        }
        var finalStat = stat()
        if Darwin.fstat(fd, &finalStat) == 0 {
            createdIdentity = FileIdentity(dev: finalStat.st_dev, ino: finalStat.st_ino)
        }
        let closeResult = Darwin.close(fd)
        if writeErr != 0 || closeResult != 0 {
            let code = writeErr != 0 ? writeErr : errno
            // Unlink only if the destination path still refers to the exact inode created by this fd.
            unlinkIfMatchingIdentity(destinationURL, expected: createdIdentity)
            let message = String(cString: strerror(code))
            return .failure(SlideError.ioFailure(
                OpenLoupeLocalization.format("Cannot create export destination '%@'.", "\(filename) (\(message))")
            ))
        }
        return .committed(movedTemp: false)
    }

    /// Returns `true` if writing to `destinationURL` would overwrite or corrupt the currently open
    /// source slide file or its MRXS companion data directory. Resolves symlinks (even when the leaf
    /// does not yet exist), checks inode / file resource identifiers for hard links, and honors
    /// case-insensitive volumes.
    public static func conflictsWithSourceSlide(
        destinationURL: URL,
        sourceURL: URL,
        fileManager: FileManager = .default
    ) -> Bool {
        let destCanonical = canonicalFileURL(destinationURL, fileManager: fileManager)
        let srcCanonical = canonicalFileURL(sourceURL, fileManager: fileManager)
        if urlsPointToSameFilePath(destCanonical, srcCanonical) {
            return true
        }

        if let destID = try? destinationURL.resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier,
           let srcID = try? sourceURL.resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier,
           destID.isEqual(srcID) {
            return true
        }

        if isDescendant(destCanonical, ofDirectory: srcCanonical) {
            return true
        }

        // For 3DHISTECH MRXS slides opened via `Slide.mrxs`, also protect the companion `Slide/` directory
        // (canonicalized in case the companion directory itself is a symlink to another location).
        if srcCanonical.pathExtension.lowercased() == "mrxs" {
            let rawCompanionDir = srcCanonical.deletingPathExtension()
            let canonicalCompanionDir = canonicalFileURL(rawCompanionDir, fileManager: fileManager)
            for dir in [rawCompanionDir, canonicalCompanionDir] {
                if urlsPointToSameFilePath(destCanonical, dir) || isDescendant(destCanonical, ofDirectory: dir) {
                    return true
                }
            }
        }

        // For 3DHISTECH MRXS slides opened directly via `Slidedat.ini`, protect its enclosing data directory.
        if srcCanonical.lastPathComponent.lowercased() == "slidedat.ini" {
            let rawDataDir = srcCanonical.deletingLastPathComponent()
            let canonicalDataDir = canonicalFileURL(rawDataDir, fileManager: fileManager)
            for dir in [rawDataDir, canonicalDataDir] {
                if urlsPointToSameFilePath(destCanonical, dir) || isDescendant(destCanonical, ofDirectory: dir) {
                    return true
                }
            }
        }
        return false
    }

    private static func canonicalFileURL(_ url: URL, fileManager: FileManager) -> URL {
        let standardized = url.standardizedFileURL
        if fileManager.fileExists(atPath: standardized.path) {
            return standardized.resolvingSymlinksInPath().standardizedFileURL
        }
        // Walk up to the deepest existing ancestor so parent symlinks (e.g. `/var` -> `/private/var`) resolve.
        var tailComponents: [String] = []
        var cursor = standardized
        while cursor.path != "/" && !cursor.path.isEmpty && !fileManager.fileExists(atPath: cursor.path) {
            tailComponents.append(cursor.lastPathComponent)
            let parent = cursor.deletingLastPathComponent()
            if parent.path == cursor.path { break }
            cursor = parent
        }
        var resolved = cursor.resolvingSymlinksInPath().standardizedFileURL
        for component in tailComponents.reversed() {
            resolved.appendPathComponent(component)
        }
        return resolved.standardizedFileURL
    }

    private static func urlsPointToSameFilePath(_ lhs: URL, _ rhs: URL) -> Bool {
        let lPath = normalizedDirectoryTrimmedPath(lhs)
        let rPath = normalizedDirectoryTrimmedPath(rhs)
        if lPath == rPath { return true }
        let caseSensitive = (try? lhs.deletingLastPathComponent().resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]).volumeSupportsCaseSensitiveNames)
            ?? (try? rhs.deletingLastPathComponent().resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]).volumeSupportsCaseSensitiveNames)
            ?? false
        if !caseSensitive {
            return lPath.caseInsensitiveCompare(rPath) == .orderedSame
        }
        return false
    }

    private static func isDescendant(_ candidate: URL, ofDirectory directory: URL) -> Bool {
        let dirPath = normalizedDirectoryTrimmedPath(directory)
        let candPath = normalizedDirectoryTrimmedPath(candidate)
        guard !dirPath.isEmpty else { return false }
        let prefix = dirPath == "/" ? "/" : (dirPath + "/")
        if candPath.hasPrefix(prefix) { return true }
        let caseSensitive = (try? directory.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]).volumeSupportsCaseSensitiveNames) ?? false
        if !caseSensitive {
            return candPath.lowercased().hasPrefix(prefix.lowercased())
        }
        return false
    }

    private static func normalizedDirectoryTrimmedPath(_ url: URL) -> String {
        var path = url.standardizedFileURL.path
        while path.count > 1 && path.hasSuffix("/") {
            path.removeLast()
        }
        return path
    }

    /// Abbreviates paths inside the active macOS user's home directory (`/Users/<username>/...` -> `~/...`)
    /// without mislabeling sibling directories such as `/Users/Shared/...` or another user's home.
    /// Works consistently inside App Sandbox where `NSHomeDirectory()` points to the container directory.
    public static func abbreviateUserHomePath(_ path: String, username: String = NSUserName()) -> String {
        let url = URL(fileURLWithPath: path).standardizedFileURL
        let comps = url.pathComponents
        if !username.isEmpty, comps.count >= 3, comps[0] == "/", comps[1] == "Users", comps[2] == username {
            let rest = comps.dropFirst(3)
            return rest.isEmpty ? "~" : "~/" + rest.joined(separator: "/")
        }
        return url.path
    }

    private static func sequentialFilenameSeed(
        in directoryURL: URL,
        stem: String,
        descriptor: String,
        fileExtension: String,
        fileManager: FileManager
    ) -> (prefix: String, lowerExt: String, startIndex: Int) {
        let lowerExt = fileExtension.lowercased()
        let sequence = "_\(Int.max).\(lowerExt)"
        let detail = descriptor.isEmpty ? "" : "_" + sanitizeFilenameStem(descriptor, reserving: "Slide_" + sequence)
        let prefix = sanitizeFilenameStem(stem, reserving: detail + sequence) + detail + "_"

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
        return (prefix, lowerExt, maxExistingIndex == Int.max ? 1 : maxExistingIndex + 1)
    }
}
