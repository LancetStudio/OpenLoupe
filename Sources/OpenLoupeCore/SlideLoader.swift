import Accelerate
import CoreGraphics
import CoreText
import Foundation
import ImageIO
import UniformTypeIdentifiers
import simd

/// Unified slide loader that inspects file extensions, directory layouts, and magic bytes
/// to instantiate the appropriate pure-Swift `SlideReader`.
public enum OpenLoupeLoader {
    public static let supportedExtensions: Set<String> = [
        "mrxs", "svs", "ndpi", "tif", "tiff", "btf", "tf8", "ini"
    ]

    public static func open(url: URL, companionDirectoryURL: URL? = nil) throws -> any SlideReader {
        let fm = FileManager.default
        let token = SecurityScopedToken(url: url)
        defer { token.release() }

        var isDir: ObjCBool = false
        let exists = fm.fileExists(atPath: url.path, isDirectory: &isDir)

        // 1. Directory dropped or selected directly: check if it is an MRXS companion folder
        if exists && isDir.boolValue {
            if let _ = findSlidedatIni(in: url) {
                return try MRXSReader(url: url)
            }
            // Or maybe the user selected a parent folder containing a single `.mrxs` + companion folder
            if let items = try? fm.contentsOfDirectory(at: url, includingPropertiesForKeys: nil) {
                let mrxsFiles = items.filter { $0.pathExtension.lowercased() == "mrxs" }
                if mrxsFiles.count == 1, let onlyMRXS = mrxsFiles.first {
                    return try MRXSReader(url: onlyMRXS, companionDirectoryURL: url)
                } else if mrxsFiles.count > 1 {
                    throw SlideError.unsupportedFormat(
                        OpenLoupeLocalization.format("Folder '%@' contains multiple .mrxs slides (%lld). Please select a specific .mrxs file.", url.lastPathComponent, Int64(mrxsFiles.count))
                    )
                }
            }
            throw SlideError.unsupportedFormat(
                OpenLoupeLocalization.format("Folder '%@' does not contain a Slidedat.ini or .mrxs slide.", url.lastPathComponent)
            )
        }

        let ext = url.pathExtension.lowercased()
        let filenameLower = url.lastPathComponent.lowercased()

        // 2. MRXS entry file or Slidedat.ini
        if ext == "mrxs" || filenameLower == "slidedat.ini" {
            return try MRXSReader(url: url, companionDirectoryURL: companionDirectoryURL)
        }

        // 3. TIFF-based whole-slide formats (.svs, .ndpi, .ome.tif/.ome.tiff, .tif/.tiff, .btf/.tf8)
        if ["svs", "ndpi", "tif", "tiff", "btf", "tf8"].contains(ext) {
            return try TIFFPyramidReader(url: url)
        }

        // 4. Magic-byte probe fallback for misnamed TIFF / BigTIFF files
        if exists, let header = try? RandomAccessFile(url: url).read(offset: 0, length: 4), header.count == 4 {
            let isII = header[0] == 0x49 && header[1] == 0x49
            let isMM = header[0] == 0x4D && header[1] == 0x4D
            if isII || isMM {
                return try TIFFPyramidReader(url: url)
            }
        }

        throw SlideError.unsupportedFormat(
            OpenLoupeLocalization.format("Unsupported file extension '.%@'.", ext)
        )
    }

    private static func findSlidedatIni(in dir: URL) -> URL? {
        let direct = dir.appendingPathComponent("Slidedat.ini")
        if FileManager.default.fileExists(atPath: direct.path) {
            return direct
        }
        guard let items = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else {
            return nil
        }
        return items.first { $0.lastPathComponent.lowercased() == "slidedat.ini" }
    }
}

/// High-resolution region compositor & overview renderer used for minimap thumbnails,
/// auto-contrast histogram sampling, and calibrated PNG/TIFF snapshot exports.
public enum SlideCompositor {
    /// Canvas and saved images share the same interpretation of composited RGB values.
    public static var outputColorSpace: CGColorSpace {
        CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    }

    /// Renders an overview image (for the minimap navigator or quick preview) from the coarsest suitable pyramid level.
    public static func renderOverview(
        reader: any SlideReader,
        channelSettings: [ChannelDisplaySetting],
        brightfieldSettings: BrightfieldDisplaySetting = .default,
        maxDimension: Int = 640
    ) async throws -> CGImage? {
        let meta = reader.metadata
        let targetDownsample = max(Double(meta.baseWidth), Double(meta.baseHeight)) / Double(max(64, maxDimension))
        let level = reader.bestLevel(forDownsample: targetDownsample)
        let aspect = Double(meta.baseWidth) / Double(max(1, meta.baseHeight))
        let outW: Int
        let outH: Int
        if aspect >= 1.0 {
            outW = maxDimension
            outH = max(1, Int((Double(maxDimension) / aspect).rounded()))
        } else {
            outH = maxDimension
            outW = max(1, Int((Double(maxDimension) * aspect).rounded()))
        }
        return try await renderRegion(
            reader: reader,
            rectInLevel0: CGRect(x: 0, y: 0, width: meta.baseWidth, height: meta.baseHeight),
            outputSize: CGSize(width: outW, height: outH),
            channelSettings: channelSettings,
            brightfieldSettings: brightfieldSettings,
            includeScaleBar: false,
            forceLevel: level
        )
    }

    /// Applies brightfield display adjustments (brightness, contrast, gamma, saturation) to an already-rendered
    /// overview `CGImage` without re-reading slide tiles from disk.
    public static func applyBrightfieldDisplay(
        _ setting: BrightfieldDisplaySetting,
        to image: CGImage
    ) -> CGImage? {
        let clamped = setting.clamped()
        if clamped.isIdentityColorAdjustment {
            return image
        }
        guard let extracted = try? ImageCodec.extractRGBA8(from: image, targetColorSpace: outputColorSpace) else {
            return image
        }
        let w = extracted.width
        let h = extracted.height
        var rgba = extracted.rgba
        clamped.applyInPlace(rgba: &rgba)
        guard let provider = CGDataProvider(data: rgba as CFData) else {
            return image
        }
        return CGImage(
            width: w,
            height: h,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: w * 4,
            space: outputColorSpace,
            bitmapInfo: CGBitmapInfo(rawValue: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.noneSkipLast.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        )
    }

    private struct SampledTileRegion {
        let tile: DecodedTile
        let x0: Int
        let y0: Int
        let x1: Int
        let y1: Int
    }

    /// Computes highlight-preserving auto-contrast `[minLevel, maxLevel]` per fluorescence channel.
    ///
    /// - When `visibleRectInLevel0` focuses on `< 65%` of the slide, clips each sampled viewport tile
    ///   to its exact visible intersection and evaluates signal sufficiency **per channel**.
    /// - For whole-slide views (or individual channels lacking signal inside the zoomed viewport),
    ///   scans `4×4` sub-blocks per channel on an overview level to locate true positive foci even
    ///   near coarse tile corners, then samples high-resolution (`downsample <= 2.0`) tiles there.
    /// - Uses `99.95% / 99.99%` robust peaks with `+12%` highlight headroom, strict mid-gray spike
    ///   filtering (never stripping saturated bright tissue), and guaranteed `[0, 1]` bounds.
    public static func computeAutoContrast(
        reader: any SlideReader,
        currentSettings: [ChannelDisplaySetting],
        visibleRectInLevel0: CGRect? = nil
    ) async throws -> [ChannelDisplaySetting] {
        let meta = reader.metadata
        guard meta.colorMode == .fluorescenceMultiChannel, !meta.levels.isEmpty else {
            return currentSettings
        }

        let groups = Array(Set(meta.channels.map(\.planeGroup))).sorted()
        let slideArea = max(1.0, Double(meta.baseWidth) * Double(meta.baseHeight))
        let slideBounds = CGRect(x: 0, y: 0, width: Double(meta.baseWidth), height: Double(meta.baseHeight))

        // 1. Collect exact viewport-clipped tile regions when zoomed into a region (< 65% of slide).
        var viewportRegionsByGroup: [Int: [SampledTileRegion]] = [:]
        if let visRect = visibleRectInLevel0?.intersection(slideBounds),
           !visRect.isNull, visRect.width > 16, visRect.height > 16,
           (Double(visRect.width * visRect.height) / slideArea) < 0.65 {
            let reqDS = max(1.0, max(Double(visRect.width), Double(visRect.height)) / 1536.0)
            let candidateLevel = reader.bestLevel(forDownsample: min(reqDS, 4.0))
            let lx0 = visRect.minX / candidateLevel.downsample
            let ly0 = visRect.minY / candidateLevel.downsampleY
            let lx1 = visRect.maxX / candidateLevel.downsample
            let ly1 = visRect.maxY / candidateLevel.downsampleY
            let minCol = max(0, Int(floor(lx0 / Double(candidateLevel.tileWidth))))
            let maxCol = min(candidateLevel.tilesX - 1, Int(floor((lx1 - 1e-6) / Double(candidateLevel.tileWidth))))
            let minRow = max(0, Int(floor(ly0 / Double(candidateLevel.tileHeight))))
            let maxRow = min(candidateLevel.tilesY - 1, Int(floor((ly1 - 1e-6) / Double(candidateLevel.tileHeight))))

            if minCol <= maxCol && minRow <= maxRow {
                let sampleCols = Self.evenlySpacedRange(minCol...maxCol, maxSamples: 4)
                let sampleRows = Self.evenlySpacedRange(minRow...maxRow, maxSamples: 4)
                for group in groups {
                    var regions: [SampledTileRegion] = []
                    for r in sampleRows {
                        for c in sampleCols {
                            try Task.checkCancellation()
                            let tile: DecodedTile?
                            do {
                                tile = try await reader.readTile(level: candidateLevel.index, col: c, row: r, planeGroup: group)
                            } catch is CancellationError {
                                throw CancellationError()
                            } catch {
                                continue
                            }
                            guard let tile else { continue }
                            let tileOriginX = Double(c * candidateLevel.tileWidth)
                            let tileOriginY = Double(r * candidateLevel.tileHeight)
                            let validW = min(tile.width, max(0, candidateLevel.width - c * candidateLevel.tileWidth))
                            let validH = min(tile.height, max(0, candidateLevel.height - r * candidateLevel.tileHeight))
                            let cx0 = max(0, min(validW, Int(floor(lx0 - tileOriginX))))
                            let cy0 = max(0, min(validH, Int(floor(ly0 - tileOriginY))))
                            let cx1 = max(cx0, min(validW, Int(ceil(lx1 - tileOriginX))))
                            let cy1 = max(cy0, min(validH, Int(ceil(ly1 - tileOriginY))))
                            if cx1 > cx0 && cy1 > cy0 {
                                regions.append(SampledTileRegion(tile: tile, x0: cx0, y0: cy0, x1: cx1, y1: cy1))
                            }
                        }
                    }
                    if !regions.isEmpty {
                        viewportRegionsByGroup[group] = regions
                    }
                }
            }
        }

        // First try viewport-clipped samples independently per channel.
        var updated = currentSettings
        var unresolvedChannelIDs = Set<Int>()
        for ch in meta.channels {
            guard let settingIdx = updated.firstIndex(where: { $0.id == ch.id }) else { continue }
            if let vpRegions = viewportRegionsByGroup[ch.planeGroup],
               let bounds = Self.computeChannelContrastBounds(regions: vpRegions, componentIndex: ch.componentIndex) {
                updated[settingIdx].minLevel = bounds.minLevel
                updated[settingIdx].maxLevel = bounds.maxLevel
            } else {
                unresolvedChannelIDs.insert(ch.id)
            }
        }

        // 2. Whole-slide high-res fallback for channels that were not resolved from a zoomed viewport.
        if !unresolvedChannelIDs.isEmpty {
            let unresolvedChannels = meta.channels.filter { unresolvedChannelIDs.contains($0.id) }
            let unresolvedGroups = Array(Set(unresolvedChannels.map(\.planeGroup))).sorted()
            let fineLevel = meta.levels.last(where: { $0.downsample <= 2.0 }) ?? meta.levels[0]
            let totalFineTiles = fineLevel.tilesX * fineLevel.tilesY

            var fineRegionsByGroup: [Int: [SampledTileRegion]] = [:]
            if totalFineTiles <= 16 {
                let cols = Self.evenlySpacedIndices(count: fineLevel.tilesX, maxSamples: 4)
                let rows = Self.evenlySpacedIndices(count: fineLevel.tilesY, maxSamples: 4)
                for group in unresolvedGroups {
                    var regions: [SampledTileRegion] = []
                    for r in rows {
                        for c in cols {
                            try Task.checkCancellation()
                            let tile: DecodedTile?
                            do {
                                tile = try await reader.readTile(level: fineLevel.index, col: c, row: r, planeGroup: group)
                            } catch is CancellationError {
                                throw CancellationError()
                            } catch {
                                continue
                            }
                            if let tile {
                                let validW = min(tile.width, max(0, fineLevel.width - c * fineLevel.tileWidth))
                                let validH = min(tile.height, max(0, fineLevel.height - r * fineLevel.tileHeight))
                                if validW > 0 && validH > 0 {
                                    regions.append(SampledTileRegion(tile: tile, x0: 0, y0: 0, x1: validW, y1: validH))
                                }
                            }
                        }
                    }
                    fineRegionsByGroup[group] = regions
                }
            } else {
                // Scan 4x4 sub-blocks per channel on a coarse scout level so positive foci near
                // coarse tile corners are mapped directly to high-res fine tiles without missing them.
                let scoutLevel = meta.levels.last(where: { max($0.width, $0.height) >= 512 }) ?? meta.levels.last!
                let scoutCols = Self.evenlySpacedIndices(count: scoutLevel.tilesX, maxSamples: 6)
                let scoutRows = Self.evenlySpacedIndices(count: scoutLevel.tilesY, maxSamples: 6)

                var scoutTilesByGroup: [Int: [(col: Int, row: Int, tile: DecodedTile, validW: Int, validH: Int)]] = [:]
                for group in unresolvedGroups {
                    var list: [(Int, Int, DecodedTile, Int, Int)] = []
                    for r in scoutRows {
                        for c in scoutCols {
                            try Task.checkCancellation()
                            let tile: DecodedTile?
                            do {
                                tile = try await reader.readTile(level: scoutLevel.index, col: c, row: r, planeGroup: group)
                            } catch is CancellationError {
                                throw CancellationError()
                            } catch {
                                continue
                            }
                            if let tile {
                                let validW = min(tile.width, max(0, scoutLevel.width - c * scoutLevel.tileWidth))
                                let validH = min(tile.height, max(0, scoutLevel.height - r * scoutLevel.tileHeight))
                                if validW > 0 && validH > 0 {
                                    list.append((c, r, tile, validW, validH))
                                }
                            }
                        }
                    }
                    scoutTilesByGroup[group] = list
                }

                // Rank per-channel sub-block anchors and merge unique high-res coordinates per planeGroup.
                var groupFineCoords: [Int: [(Int, Int)]] = [:]
                for group in unresolvedGroups {
                    let groupChannels = unresolvedChannels.filter { $0.planeGroup == group }
                    let scoutEntries = scoutTilesByGroup[group] ?? []
                    var coords: [(Int, Int)] = []
                    var seen = Set<Int>()
                    let maxTilesPerGroup = 12
                    let perChannelQuota = max(4, maxTilesPerGroup / max(1, groupChannels.count))

                    for ch in groupChannels {
                        var anchors: [(score: Double, normX: Double, normY: Double)] = []
                        for entry in scoutEntries {
                            let subAnchors = Self.channelSubBlockAnchors(
                                tile: entry.tile,
                                componentIndex: ch.componentIndex,
                                tileOriginX: entry.col * scoutLevel.tileWidth,
                                tileOriginY: entry.row * scoutLevel.tileHeight,
                                validW: entry.validW,
                                validH: entry.validH,
                                levelW: scoutLevel.width,
                                levelH: scoutLevel.height,
                                gridDivisions: 4
                            )
                            anchors.append(contentsOf: subAnchors)
                        }
                        anchors.sort { $0.score > $1.score }
                        var addedForChannel = 0
                        for anchor in anchors {
                            if addedForChannel >= perChannelQuota || coords.count >= maxTilesPerGroup { break }
                            let fc = min(fineLevel.tilesX - 1, max(0, Int(anchor.normX * Double(fineLevel.width)) / fineLevel.tileWidth))
                            let fr = min(fineLevel.tilesY - 1, max(0, Int(anchor.normY * Double(fineLevel.height)) / fineLevel.tileHeight))
                            let key = fr * fineLevel.tilesX + fc
                            if seen.insert(key).inserted {
                                coords.append((fc, fr))
                                addedForChannel += 1
                            }
                        }
                    }

                    // Expand around the strongest tissue tile if sparse tissue fell into < 4 fine tiles
                    if coords.count < 4, let top = coords.first {
                        let offsets = [(1, 0), (-1, 0), (0, 1), (0, -1), (1, 1), (-1, -1)]
                        for (dc, dr) in offsets {
                            if coords.count >= 6 { break }
                            let nc = top.0 + dc
                            let nr = top.1 + dr
                            guard nc >= 0, nc < fineLevel.tilesX, nr >= 0, nr < fineLevel.tilesY else { continue }
                            let key = nr * fineLevel.tilesX + nc
                            if seen.insert(key).inserted {
                                coords.append((nc, nr))
                            }
                        }
                    }
                    if coords.isEmpty {
                        let cols = Self.evenlySpacedIndices(count: fineLevel.tilesX, maxSamples: 3)
                        let rows = Self.evenlySpacedIndices(count: fineLevel.tilesY, maxSamples: 3)
                        for r in rows {
                            for c in cols {
                                coords.append((c, r))
                            }
                        }
                    }
                    groupFineCoords[group] = coords
                }

                for group in unresolvedGroups {
                    var regions: [SampledTileRegion] = []
                    for (c, r) in (groupFineCoords[group] ?? []) {
                        try Task.checkCancellation()
                        let tile: DecodedTile?
                        do {
                            tile = try await reader.readTile(level: fineLevel.index, col: c, row: r, planeGroup: group)
                        } catch is CancellationError {
                            throw CancellationError()
                        } catch {
                            continue
                        }
                        if let tile {
                            let validW = min(tile.width, max(0, fineLevel.width - c * fineLevel.tileWidth))
                            let validH = min(tile.height, max(0, fineLevel.height - r * fineLevel.tileHeight))
                            if validW > 0 && validH > 0 {
                                regions.append(SampledTileRegion(tile: tile, x0: 0, y0: 0, x1: validW, y1: validH))
                            }
                        }
                    }
                    // Fallback to scout tiles if fine tiles at mapped coords happened to be empty
                    if regions.isEmpty, let scoutEntries = scoutTilesByGroup[group] {
                        for entry in scoutEntries {
                            regions.append(SampledTileRegion(tile: entry.tile, x0: 0, y0: 0, x1: entry.validW, y1: entry.validH))
                        }
                    }
                    fineRegionsByGroup[group] = regions
                }
            }

            for ch in unresolvedChannels {
                guard let settingIdx = updated.firstIndex(where: { $0.id == ch.id }),
                      let regions = fineRegionsByGroup[ch.planeGroup],
                      let bounds = Self.computeChannelContrastBounds(regions: regions, componentIndex: ch.componentIndex) else {
                    continue
                }
                updated[settingIdx].minLevel = bounds.minLevel
                updated[settingIdx].maxLevel = bounds.maxLevel
            }
        }

        return updated
    }

    private static func computeChannelContrastBounds(
        regions: [SampledTileRegion],
        componentIndex: Int
    ) -> (minLevel: Float, maxLevel: Float)? {
        guard !regions.isEmpty else { return nil }
        let is16Bit = regions.contains { region in
            (region.tile.channelPlane(componentIndex: componentIndex)?.bitDepth ?? 8) > 8
        }

        if is16Bit {
            var hist16 = [Int](repeating: 0, count: 65536)
            var totalCount = 0
            for region in regions {
                guard let plane = region.tile.channelPlane(componentIndex: componentIndex) else { continue }
                let tw = region.tile.width
                let rowStep = ((region.x1 - region.x0) * (region.y1 - region.y0)) > 262_144 ? 2 : 1
                if plane.bitDepth > 8 {
                    plane.data.withUnsafeBytes { raw in
                        guard let ptr = raw.baseAddress?.assumingMemoryBound(to: UInt16.self) else { return }
                        let maxElem = plane.data.count / 2
                        for y in stride(from: region.y0, to: region.y1, by: rowStep) {
                            let rowBase = y * tw
                            for x in stride(from: region.x0, to: region.x1, by: rowStep) {
                                let idx = rowBase + x
                                guard idx < maxElem else { break }
                                let bin = Int(UInt16(littleEndian: ptr[idx]))
                                hist16[bin] += 1
                                totalCount += 1
                            }
                        }
                    }
                } else {
                    plane.data.withUnsafeBytes { raw in
                        guard let ptr = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                        let maxElem = plane.data.count
                        for y in stride(from: region.y0, to: region.y1, by: rowStep) {
                            let rowBase = y * tw
                            for x in stride(from: region.x0, to: region.x1, by: rowStep) {
                                let idx = rowBase + x
                                guard idx < maxElem else { break }
                                let bin = Int(ptr[idx]) * 257
                                hist16[bin] += 1
                                totalCount += 1
                            }
                        }
                    }
                }
            }

            // Only exclude an isolated mid-gray scanner fill spike (~32768/32896); never strip real bright/saturated tissue.
            let fillMode: Int? = {
                var bestBin = 0, bestCount = 0
                for b in 30720...34816 where hist16[b] > bestCount {
                    bestCount = hist16[b]; bestBin = b
                }
                guard totalCount > 0, Double(bestCount) > Double(totalCount) * 0.35 else { return nil }
                let neighborSum = hist16[bestBin - 1] + hist16[bestBin + 1]
                return bestCount > max(64, neighborSum * 4) ? bestBin : nil
            }()

            var signalCount = 0
            for bin in 1..<65536 {
                if let fillMode, abs(bin - fillMode) <= 512 { continue }
                signalCount += hist16[bin]
            }
            guard signalCount >= 64 else { return nil }

            let lowTarget = max(1, Int(Double(signalCount) * 0.02))
            let high9995Target = max(lowTarget + 1, Int(Double(signalCount) * 0.9995))
            let peakTail = max(4, signalCount / 10_000)
            let peakTarget = max(high9995Target, signalCount - peakTail)
            var accum = 0
            var lowBin = 0
            var high9995Bin = 65535
            var peakBin = 65535
            var foundHigh9995 = false
            for bin in 1..<65536 {
                if let fillMode, abs(bin - fillMode) <= 512 { continue }
                let c = hist16[bin]
                if c == 0 { continue }
                accum += c
                if lowBin == 0 && accum >= lowTarget { lowBin = bin }
                if !foundHigh9995 && accum >= high9995Target {
                    high9995Bin = bin
                    foundHigh9995 = true
                }
                if accum >= peakTarget {
                    peakBin = bin
                    break
                }
            }
            let lowPad = max(4, lowBin / 10)
            let rawMin = max(0.0, Float(max(0, lowBin - lowPad)) / 65535.0)
            let p9995Norm = Float(high9995Bin) / 65535.0
            let peakNorm = Float(peakBin) / 65535.0
            let targetHigh = max(p9995Norm, peakNorm * 0.90)
            let headroomMax = rawMin + (targetHigh - rawMin) * 1.12
            let maxVal = min(1.0, max(rawMin + 0.004, headroomMax))
            let minVal = min(rawMin, max(0.0, maxVal - 0.004))
            return (minVal, maxVal)
        } else {
            var hist = [Int](repeating: 0, count: 256)
            var totalCount = 0
            for region in regions {
                guard let plane = region.tile.channelPlane(componentIndex: componentIndex) else { continue }
                let tw = region.tile.width
                plane.data.withUnsafeBytes { raw in
                    guard let ptr = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                    let maxElem = plane.data.count
                    for y in region.y0..<region.y1 {
                        let rowBase = y * tw
                        for x in region.x0..<region.x1 {
                            let idx = rowBase + x
                            guard idx < maxElem else { break }
                            hist[Int(ptr[idx])] += 1
                            totalCount += 1
                        }
                    }
                }
            }

            // Only exclude an isolated mid-gray scanner fill spike (~128); never strip real bright or saturated tissue!
            let fillMode: Int? = {
                var bestBin = 0, bestCount = 0
                for b in 120...136 where hist[b] > bestCount {
                    bestCount = hist[b]; bestBin = b
                }
                guard totalCount > 0, Double(bestCount) > Double(totalCount) * 0.35 else { return nil }
                let neighborSum = hist[bestBin - 1] + hist[bestBin + 1]
                return bestCount > max(64, neighborSum * 4) ? bestBin : nil
            }()

            var signalCount = 0
            for bin in 1..<256 {
                if let fillMode, abs(bin - fillMode) <= 6 { continue }
                signalCount += hist[bin]
            }
            guard signalCount >= 64 else { return nil }

            let lowTarget = max(1, Int(Double(signalCount) * 0.02))
            let high9995Target = max(lowTarget + 1, Int(Double(signalCount) * 0.9995))
            let peakTail = max(4, signalCount / 10_000)
            let peakTarget = max(high9995Target, signalCount - peakTail)
            var accum = 0
            var lowBin = 0
            var high9995Bin = 255
            var peakBin = 255
            var foundHigh9995 = false
            for bin in 1..<256 {
                if let fillMode, abs(bin - fillMode) <= 6 { continue }
                let c = hist[bin]
                if c == 0 { continue }
                accum += c
                if lowBin == 0 && accum >= lowTarget { lowBin = bin }
                if !foundHigh9995 && accum >= high9995Target {
                    high9995Bin = bin
                    foundHigh9995 = true
                }
                if accum >= peakTarget {
                    peakBin = bin
                    break
                }
            }
            let lowPad = max(2, lowBin / 10)
            let rawMin = max(0.0, Float(max(0, lowBin - lowPad)) / 255.0)
            let p9995Norm = Float(high9995Bin) / 255.0
            let peakNorm = Float(peakBin) / 255.0
            let targetHigh = max(p9995Norm, peakNorm * 0.90)
            let headroomMax = rawMin + (targetHigh - rawMin) * 1.12
            // Guard 8-bit channels against crushing white point into dark noise while always clamping <= 1.0.
            let minWhitePoint = max(rawMin + 0.22, 0.35)
            let maxVal = min(1.0, max(minWhitePoint, headroomMax))
            let minVal = min(rawMin, max(0.0, maxVal - 0.05))
            return (minVal, maxVal)
        }
    }

    private static func evenlySpacedRange(_ range: ClosedRange<Int>, maxSamples: Int) -> [Int] {
        let count = range.upperBound - range.lowerBound + 1
        return evenlySpacedIndices(count: count, maxSamples: maxSamples).map { range.lowerBound + $0 }
    }

    private static func channelSubBlockAnchors(
        tile: DecodedTile,
        componentIndex: Int,
        tileOriginX: Int,
        tileOriginY: Int,
        validW: Int,
        validH: Int,
        levelW: Int,
        levelH: Int,
        gridDivisions: Int
    ) -> [(score: Double, normX: Double, normY: Double)] {
        guard let plane = tile.channelPlane(componentIndex: componentIndex),
              validW > 0, validH > 0 else { return [] }
        let tw = tile.width
        let divs = max(1, gridDivisions)
        let cellW = max(1, (validW + divs - 1) / divs)
        let cellH = max(1, (validH + divs - 1) / divs)
        var out: [(Double, Double, Double)] = []
        out.reserveCapacity(divs * divs)

        if plane.bitDepth > 8 {
            plane.data.withUnsafeBytes { raw in
                guard let ptr = raw.baseAddress?.assumingMemoryBound(to: UInt16.self) else { return }
                let maxElem = plane.data.count / 2
                for gy in 0..<divs {
                    let y0 = gy * cellH
                    let y1 = min(validH, y0 + cellH)
                    guard y0 < y1 else { continue }
                    for gx in 0..<divs {
                        let x0 = gx * cellW
                        let x1 = min(validW, x0 + cellW)
                        guard x0 < x1 else { continue }
                        var sum = 0.0
                        var peak = 0.0
                        for y in stride(from: y0, to: y1, by: 2) {
                            let rowBase = y * tw
                            for x in stride(from: x0, to: x1, by: 2) {
                                let idx = rowBase + x
                                guard idx < maxElem else { break }
                                let v = Int(UInt16(littleEndian: ptr[idx]))
                                if v > 0 && abs(v - 32896) > 512 {
                                    let norm = Double(v) / 65535.0
                                    sum += norm
                                    if norm > peak { peak = norm }
                                }
                            }
                        }
                        if sum > 0 {
                            let score = peak * 100.0 + sum
                            let cx = Double(tileOriginX) + Double(x0 + x1) * 0.5
                            let cy = Double(tileOriginY) + Double(y0 + y1) * 0.5
                            let nx = min(max(cx / Double(max(1, levelW)), 0.005), 0.995)
                            let ny = min(max(cy / Double(max(1, levelH)), 0.005), 0.995)
                            out.append((score, nx, ny))
                        }
                    }
                }
            }
        } else {
            plane.data.withUnsafeBytes { raw in
                guard let ptr = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                let maxElem = plane.data.count
                for gy in 0..<divs {
                    let y0 = gy * cellH
                    let y1 = min(validH, y0 + cellH)
                    guard y0 < y1 else { continue }
                    for gx in 0..<divs {
                        let x0 = gx * cellW
                        let x1 = min(validW, x0 + cellW)
                        guard x0 < x1 else { continue }
                        var sum = 0.0
                        var peak = 0.0
                        for y in stride(from: y0, to: y1, by: 2) {
                            let rowBase = y * tw
                            for x in stride(from: x0, to: x1, by: 2) {
                                let idx = rowBase + x
                                guard idx < maxElem else { break }
                                let v = Int(ptr[idx])
                                if v > 0 && abs(v - 128) > 6 {
                                    let norm = Double(v) / 255.0
                                    sum += norm
                                    if norm > peak { peak = norm }
                                }
                            }
                        }
                        if sum > 0 {
                            let score = peak * 100.0 + sum
                            let cx = Double(tileOriginX) + Double(x0 + x1) * 0.5
                            let cy = Double(tileOriginY) + Double(y0 + y1) * 0.5
                            let nx = min(max(cx / Double(max(1, levelW)), 0.005), 0.995)
                            let ny = min(max(cy / Double(max(1, levelH)), 0.005), 0.995)
                            out.append((score, nx, ny))
                        }
                    }
                }
            }
        }
        return out
    }

    private static func evenlySpacedIndices(count: Int, maxSamples: Int) -> [Int] {
        guard count > 0, maxSamples > 0 else { return [] }
        if count <= maxSamples { return Array(0..<count) }
        var out: [Int] = []
        out.reserveCapacity(maxSamples)
        for i in 0..<maxSamples {
            let idx = Int((Double(i) * Double(count - 1) / Double(max(1, maxSamples - 1))).rounded())
            if out.last != idx { out.append(idx) }
        }
        return out
    }

    /// Renders an arbitrary Level-0 viewport rectangle into a crisp `CGImage` (for snapshot export or overview),
    /// optionally burning in a calibrated µm/mm scale bar.
    public static func renderRegion(
        reader: any SlideReader,
        rectInLevel0: CGRect,
        outputSize: CGSize,
        channelSettings: [ChannelDisplaySetting],
        brightfieldSettings: BrightfieldDisplaySetting = .default,
        includeScaleBar: Bool = false,
        forceLevel: PyramidLevel? = nil
    ) async throws -> CGImage? {
        let meta = reader.metadata
        let resolvedBrightfield = brightfieldSettings.clamped()
        let outW = max(1, Int(outputSize.width.rounded()))
        let outH = max(1, Int(outputSize.height.rounded()))
        guard rectInLevel0.width > 0, rectInLevel0.height > 0 else { return nil }

        let reqDownsample = min(Double(rectInLevel0.width) / Double(outW), Double(rectInLevel0.height) / Double(outH))
        let level = forceLevel ?? reader.bestLevel(forDownsample: reqDownsample)

        // Transform Level-0 rect into `level` pixel coordinates
        let lx0 = rectInLevel0.minX / level.downsample
        let ly0 = rectInLevel0.minY / level.downsampleY
        let lx1 = rectInLevel0.maxX / level.downsample
        let ly1 = rectInLevel0.maxY / level.downsampleY

        let minCol = max(0, Int(floor(lx0 / Double(level.tileWidth))))
        let maxCol = min(level.tilesX - 1, Int(floor((lx1 - 1e-6) / Double(level.tileWidth))))
        let minRow = max(0, Int(floor(ly0 / Double(level.tileHeight))))
        let maxRow = min(level.tilesY - 1, Int(floor((ly1 - 1e-6) / Double(level.tileHeight))))

        let bg: SIMD3<Float> = (meta.colorMode == .brightfieldRGB)
            ? resolvedBrightfield.apply(to: meta.backgroundColor)
            : meta.backgroundColor
        var outRGBA = Data(count: outW * outH * 4)
        let bgR = UInt8(clamping: Int((bg.x * 255).rounded()))
        let bgG = UInt8(clamping: Int((bg.y * 255).rounded()))
        let bgB = UInt8(clamping: Int((bg.z * 255).rounded()))
        outRGBA.withUnsafeMutableBytes { ptr in
            guard let p = ptr.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            for i in 0..<(outW * outH) {
                p[i * 4] = bgR; p[i * 4 + 1] = bgG; p[i * 4 + 2] = bgB; p[i * 4 + 3] = 255
            }
        }

        if minCol <= maxCol && minRow <= maxRow {
            let scaleX = (lx1 - lx0) / Double(outW)
            let scaleY = (ly1 - ly0) / Double(outH)

            // Restrict the filter's source before reducing a tile. The same crop must
            // be used in every output band or a band edge becomes a sampling seam.
            func clippedTile(col: Int, row: Int, tile: DecodedTile) -> (x: Int, y: Int, w: Int, h: Int, offset: Int)? {
                let tx = col * level.tileWidth, ty = row * level.tileHeight
                let x = max(tx, Int(floor(lx0))), y = max(ty, Int(floor(ly0)))
                let right = min(tx + tile.width, level.width, Int(ceil(lx1)))
                let bottom = min(ty + tile.height, level.height, Int(ceil(ly1)))
                guard x < right, y < bottom else { return nil }
                return (x, y, right - x, bottom - y, (y - ty) * tile.width + x - tx)
            }

            // When one pixel covers much of a tile, sampling a single tile
            // at its center can omit whole neighbors. Integrate before display mapping.
            let spansX = level.tilesX > 1 && scaleX >= max(2, Double(level.tileWidth) / 2)
            let spansY = level.tilesY > 1 && scaleY >= max(2, Double(level.tileHeight) / 2)
            if spansX || spansY {
                try await renderAreaAverage(reader: reader, level: level, settings: channelSettings,
                                            brightfieldSettings: resolvedBrightfield,
                                            columns: minCol...maxCol, rows: minRow...maxRow,
                                            x: lx0, y: ly0, sx: scaleX, sy: scaleY,
                                            output: &outRGBA, width: outW, height: outH)
            } else if meta.colorMode == .brightfieldRGB {
                for row in minRow...maxRow {
                    for col in minCol...maxCol {
                        try Task.checkCancellation()
                        guard let tile = try await reader.readTile(
                            level: level.index,
                            col: col,
                            row: row,
                            planeGroup: 0,
                            applyEmbeddedICCProfile: resolvedBrightfield.applyEmbeddedICCProfile
                        ),
                              case .rgba8(let tw, let th, let tData) = tile else { continue }
                        guard let crop = clippedTile(col: col, row: row, tile: tile) else { continue }
                        blitRGBATile(
                            tileData: tData.dropFirst(4 * crop.offset), tileW: tw, tileH: th,
                            validW: crop.w, validH: crop.h,
                            tileOriginX: Double(crop.x), tileOriginY: Double(crop.y),
                            lx0: lx0, ly0: ly0, scaleX: scaleX, scaleY: scaleY,
                            brightfieldSettings: resolvedBrightfield,
                            outRGBA: &outRGBA, outW: outW, outH: outH
                        )
                    }
                }
            } else {
                // Banded multi-channel fluorescence floating-point accumulation:
                // bounds peak float buffer to <= 48 MiB even for 8192x8192 exports while strictly
                // bounding boundary-row tile caching (<= 64 MiB total; zero caching on single-band overviews).
                let visibleChannels = meta.channels.compactMap { ch -> (SlideChannel, ChannelDisplaySetting)? in
                    guard let s = channelSettings.first(where: { $0.id == ch.id }), s.isVisible else { return nil }
                    return (ch, s)
                }
                let byGroup = Dictionary(grouping: visibleChannels, by: { $0.0.planeGroup })
                let sortedGroups = byGroup.keys.sorted()

                let bandHeight = min(outH, 512)
                let maxBoundaryCacheBytes = 64 * 1024 * 1024
                var accumRGB = [Float](repeating: 0, count: outW * bandHeight * 3)
                var cachedRowTiles: [TileKey: (tile: DecodedTile?, bytes: Int)] = [:]
                var cachedRowBytes = 0

                var bandY0 = 0
                while bandY0 < outH {
                    try Task.checkCancellation()
                    let bandY1 = min(outH, bandY0 + bandHeight)
                    let curBandH = bandY1 - bandY0
                    let bandFloatCount = outW * curBandH * 3
                    accumRGB.withUnsafeMutableBufferPointer { buf in
                        if let base = buf.baseAddress {
                            base.initialize(repeating: 0, count: bandFloatCount)
                        }
                    }

                    let bandLY0 = ly0 + Double(bandY0) * scaleY
                    let bandLY1 = ly0 + Double(bandY1) * scaleY
                    let bandMinRow = max(minRow, Int(floor(bandLY0 / Double(level.tileHeight))))
                    let bandMaxRow = min(maxRow, Int(floor((bandLY1 - 1e-6) / Double(level.tileHeight))))

                    let hasNextBand = (bandY1 < outH)
                    let nextBandMinRow: Int = hasNextBand
                        ? max(minRow, Int(floor((ly0 + Double(bandY1) * scaleY) / Double(level.tileHeight))))
                        : Int.max

                    // Drop tile rows strictly above the current band so memory stays strictly bounded.
                    if !cachedRowTiles.isEmpty {
                        var kept: [TileKey: (tile: DecodedTile?, bytes: Int)] = [:]
                        var keptBytes = 0
                        for (k, entry) in cachedRowTiles where k.row >= bandMinRow {
                            kept[k] = entry
                            keptBytes += entry.bytes
                        }
                        cachedRowTiles = kept
                        cachedRowBytes = keptBytes
                    }

                    if bandMinRow <= bandMaxRow {
                        for group in sortedGroups {
                            guard let pairs = byGroup[group] else { continue }
                            for row in bandMinRow...bandMaxRow {
                                let retainForNextBand = hasNextBand && (row == bandMaxRow) && (bandMaxRow >= nextBandMinRow)
                                for col in minCol...maxCol {
                                    try Task.checkCancellation()
                                    let tKey = TileKey(level: level.index, col: col, row: row, planeGroup: group)
                                    let tileOpt: DecodedTile?
                                    if let cached = cachedRowTiles.removeValue(forKey: tKey) {
                                        cachedRowBytes = max(0, cachedRowBytes - cached.bytes)
                                        tileOpt = cached.tile
                                    } else {
                                        tileOpt = try await reader.readTile(level: level.index, col: col, row: row, planeGroup: group)
                                    }
                                    if retainForNextBand {
                                        let cost = tileOpt?.estimatedByteCost ?? 0
                                        if cost <= maxBoundaryCacheBytes && (cachedRowBytes + cost) <= maxBoundaryCacheBytes {
                                            cachedRowTiles[tKey] = (tileOpt, cost)
                                            cachedRowBytes += cost
                                        }
                                    }
                                    guard let tile = tileOpt else { continue }
                                    guard let crop = clippedTile(col: col, row: row, tile: tile) else { continue }
                                    for (ch, setting) in pairs {
                                        guard let plane = tile.channelPlane(componentIndex: ch.componentIndex) else { continue }
                                        accumulateFluorescenceTile(
                                            planeData: plane.data.dropFirst(crop.offset * (plane.bitDepth > 8 ? 2 : 1)),
                                            bitDepth: plane.bitDepth,
                                            tileW: tile.width,
                                            tileH: tile.height,
                                            validW: crop.w,
                                            validH: crop.h,
                                            tileOriginX: Double(crop.x),
                                            tileOriginY: Double(crop.y),
                                            lx0: lx0, ly0: ly0, scaleX: scaleX, scaleY: scaleY,
                                            setting: setting,
                                            accumRGB: &accumRGB,
                                            outW: outW,
                                            bandY0: bandY0,
                                            bandY1: bandY1
                                        )
                                    }
                                }
                            }
                        }
                    }

                    outRGBA.withUnsafeMutableBytes { ptr in
                        guard let p = ptr.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                        for localY in 0..<curBandH {
                            let outRowBase = (bandY0 + localY) * outW
                            let accumRowBase = localY * outW
                            for ox in 0..<outW {
                                let aIdx = (accumRowBase + ox) * 3
                                let r = min(max(accumRGB[aIdx], 0), 1)
                                let g = min(max(accumRGB[aIdx + 1], 0), 1)
                                let b = min(max(accumRGB[aIdx + 2], 0), 1)
                                let dIdx = (outRowBase + ox) * 4
                                p[dIdx] = UInt8((r * 255.0).rounded())
                                p[dIdx + 1] = UInt8((g * 255.0).rounded())
                                p[dIdx + 2] = UInt8((b * 255.0).rounded())
                                p[dIdx + 3] = 255
                            }
                        }
                    }

                    bandY0 = bandY1
                }
            }
        }

        guard let provider = CGDataProvider(data: outRGBA as CFData),
              var cgImage = CGImage(
                  width: outW,
                  height: outH,
                  bitsPerComponent: 8,
                  bitsPerPixel: 32,
                  bytesPerRow: outW * 4,
                  space: outputColorSpace,
                  bitmapInfo: CGBitmapInfo(rawValue: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.noneSkipLast.rawValue),
                  provider: provider,
                  decode: nil,
                  shouldInterpolate: true,
                  intent: .defaultIntent
              ) else {
            return nil
        }

        if includeScaleBar, let mpp0 = meta.micronsPerPixelX, mpp0 > 0 {
            let outputMPP = mpp0 * (Double(rectInLevel0.width) / Double(outW))
            if let annotated = drawScaleBar(on: cgImage, micronsPerPixel: outputMPP, darkBackground: meta.colorMode == .fluorescenceMultiChannel) {
                cgImage = annotated
            }
        }
        return cgImage
    }

    /// Encode the physical span of the actual crop, independent of whether
    /// the user chose a visible scale bar. Rounding can differ between axes.
    public static func encodeImageData(_ image: CGImage, asTIFF: Bool, metadata: SlideMetadata, rectInLevel0: CGRect) throws -> Data {
        var properties: CFDictionary?
        if asTIFF, let mx = metadata.micronsPerPixelX {
            let my = metadata.micronsPerPixelY ?? mx
            let x = 25_400 * Double(image.width) / (rectInLevel0.width * mx)
            let y = 25_400 * Double(image.height) / (rectInLevel0.height * my)
            if x.isFinite, y.isFinite, x > 0, y > 0, x <= Double(UInt32.max), y <= Double(UInt32.max) {
                properties = [
                    kCGImagePropertyDPIWidth: x, kCGImagePropertyDPIHeight: y,
                    kCGImagePropertyTIFFDictionary: [
                        kCGImagePropertyTIFFXResolution: x, kCGImagePropertyTIFFYResolution: y,
                        kCGImagePropertyTIFFResolutionUnit: 2
                    ] as [CFString: Any]
                ] as [CFString: Any] as CFDictionary
            }
        }
        return try encodeImageData(image, asTIFF: asTIFF, properties: properties)
    }

    /// Encodes a `CGImage` losslessly into in-memory PNG or TIFF `Data` (e.g. for clipboard copy).
    public static func encodeImageData(_ image: CGImage, asTIFF: Bool = false) throws -> Data {
        try encodeImageData(image, asTIFF: asTIFF, properties: nil)
    }

    private static func encodeImageData(_ image: CGImage, asTIFF: Bool, properties: CFDictionary?) throws -> Data {
        let typeID: CFString = asTIFF ? (UTType.tiff.identifier as CFString) : (UTType.png.identifier as CFString)
        let mutableData = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(mutableData as CFMutableData, typeID, 1, nil) else {
            throw SlideError.ioFailure(OpenLoupeLocalization.string("Cannot create in-memory image encoder."))
        }
        CGImageDestinationAddImage(dest, image, properties)
        guard CGImageDestinationFinalize(dest) else {
            throw SlideError.ioFailure(OpenLoupeLocalization.string("Failed to encode lossless image data."))
        }
        return mutableData as Data
    }

    /// Captures the existence, inode identity, size, and modification/status-change timestamps of a
    /// user-confirmed save destination so asynchronous rendering cannot silently overwrite a file that
    /// appeared, was replaced, or was modified in place after confirmation.
    public struct ExportDestinationSnapshot: Sendable, Equatable {
        public let existedAtConfirmation: Bool
        public let dev: UInt64
        public let ino: UInt64
        public let size: Int64
        public let mtimeSec: Int
        public let mtimeNsec: Int
        public let ctimeSec: Int
        public let ctimeNsec: Int

        public static func capture(for url: URL) -> ExportDestinationSnapshot {
            url.withUnsafeFileSystemRepresentation { cPath in
                guard let cPath else {
                    return ExportDestinationSnapshot(
                        existedAtConfirmation: false, dev: 0, ino: 0,
                        size: 0, mtimeSec: 0, mtimeNsec: 0, ctimeSec: 0, ctimeNsec: 0
                    )
                }
                var st = stat()
                if Darwin.lstat(cPath, &st) == 0 {
                    return ExportDestinationSnapshot(
                        existedAtConfirmation: true,
                        dev: UInt64(bitPattern: Int64(st.st_dev)),
                        ino: UInt64(st.st_ino),
                        size: Int64(st.st_size),
                        mtimeSec: st.st_mtimespec.tv_sec,
                        mtimeNsec: st.st_mtimespec.tv_nsec,
                        ctimeSec: st.st_ctimespec.tv_sec,
                        ctimeNsec: st.st_ctimespec.tv_nsec
                    )
                }
                return ExportDestinationSnapshot(
                    existedAtConfirmation: false, dev: 0, ino: 0,
                    size: 0, mtimeSec: 0, mtimeNsec: 0, ctimeSec: 0, ctimeNsec: 0
                )
            }
        }
    }

    /// Atomically writes pre-encoded PNG or TIFF image bytes to `destinationURL`.
    /// Foundation's `.atomic` uses the system `.itemReplacementDirectory` on macOS App Sandbox,
    /// ensuring an existing destination file is never partially overwritten on error.
    public static func writeEncodedImageAtomically(_ data: Data, to destinationURL: URL) throws {
        try writeEncodedImageAtomically(data, to: destinationURL, expectedDestination: nil)
    }

    /// Atomically writes pre-encoded image bytes while guarding against post-confirmation destination changes.
    public static func writeEncodedImageAtomically(
        _ data: Data,
        to destinationURL: URL,
        expectedDestination: ExportDestinationSnapshot?
    ) throws {
        if let expectedDestination {
            var coordinationError: NSError?
            var innerError: Error?
            let coordinator = NSFileCoordinator()
            coordinator.coordinate(writingItemAt: destinationURL, options: [], error: &coordinationError) { coordinatedURL in
                do {
                    if !expectedDestination.existedAtConfirmation {
                        try SlideCaptureGeometry.writeNewFileExclusively(data, to: coordinatedURL)
                    } else {
                        let current = ExportDestinationSnapshot.capture(for: coordinatedURL)
                        guard current == expectedDestination else {
                            throw SlideError.ioFailure(
                                OpenLoupeLocalization.format(
                                    "The destination file '%@' changed before export finished. Save again to confirm replacing it.",
                                    coordinatedURL.lastPathComponent
                                )
                            )
                        }
                        try data.write(to: coordinatedURL, options: [.atomic])
                    }
                } catch {
                    innerError = error
                }
            }
            if let innerError { throw innerError }
            if let coordinationError { throw coordinationError }
            return
        }
        do {
            try data.write(to: destinationURL, options: [.atomic])
        } catch {
            throw SlideError.ioFailure(
                OpenLoupeLocalization.format("Failed to write exported image '%@'.", destinationURL.lastPathComponent)
            )
        }
    }

    /// Writes a `CGImage` losslessly to PNG or TIFF at `destinationURL`.
    public static func exportImage(_ image: CGImage, to destinationURL: URL, asTIFF: Bool = false) throws {
        let typeID: CFString = asTIFF ? (UTType.tiff.identifier as CFString) : (UTType.png.identifier as CFString)
        guard let dest = CGImageDestinationCreateWithURL(destinationURL as CFURL, typeID, 1, nil) else {
            throw SlideError.ioFailure(
                OpenLoupeLocalization.format("Cannot create export destination '%@'.", destinationURL.lastPathComponent)
            )
        }
        CGImageDestinationAddImage(dest, image, nil)
        guard CGImageDestinationFinalize(dest) else {
            throw SlideError.ioFailure(
                OpenLoupeLocalization.format("Failed to write exported image '%@'.", destinationURL.lastPathComponent)
            )
        }
    }

    /// Computes a physically exact human-readable scale bar length (nm / µm / mm)
    /// Returns a zero-width bar for missing or unrepresentable calibration.
    public static func niceScaleBar(micronsPerPixel: Double, targetPixels: Double = 140.0) -> (pixels: Double, label: String) {
        guard micronsPerPixel.isFinite, micronsPerPixel > 0,
              targetPixels.isFinite, targetPixels > 0 else { return (0, "") }
        let safeTarget = max(targetPixels, 20.0)
        let rawMicrons = micronsPerPixel * safeTarget
        guard rawMicrons.isFinite, rawMicrons > 0 else { return (0, "") }
        let exp10 = floor(log10(rawMicrons))
        let base = pow(10.0, exp10)
        let multipliers: [Double] = [0.5, 1.0, 2.0, 2.5, 5.0, 10.0]

        var best = multipliers[0] * base
        for m in multipliers {
            let candidate = m * base
            if candidate <= rawMicrons * 1.25 {
                best = candidate
            }
        }

        let pixels = best / micronsPerPixel
        guard pixels.isFinite, pixels > 0 else { return (0, "") }
        let label: String
        if best >= 1000.0 {
            let mm = best / 1000.0
            if abs(mm - mm.rounded()) < 1e-6 {
                guard let rounded = Int(exactly: mm.rounded()) else { return (0, "") }
                label = "\(rounded) mm"
            } else {
                label = String(format: "%.1f mm", mm)
            }
        } else if best >= 1.0 {
            if abs(best - best.rounded()) < 1e-6 {
                label = "\(Int(best.rounded())) µm"
            } else {
                label = String(format: "%.1f µm", best)
            }
        } else {
            let nm = best * 1000.0
            if nm >= 1.0 && abs(nm - nm.rounded()) < 1e-4 {
                label = "\(Int(nm.rounded())) nm"
            } else if nm >= 1.0 {
                label = String(format: "%.1f nm", nm)
            } else {
                label = String(format: "%.3g nm", nm)
            }
        }
        return (pixels, label)
    }

    // MARK: - Private Pixel Blitters

    /// Integrate exact source-pixel overlap across tile boundaries, band by band.
    /// Missing tiles contribute background. Never allocate a level-sized mosaic.
    private static func renderAreaAverage(
        reader: any SlideReader, level: PyramidLevel, settings: [ChannelDisplaySetting],
        brightfieldSettings: BrightfieldDisplaySetting,
        columns: ClosedRange<Int>, rows: ClosedRange<Int>, x: Double, y: Double, sx: Double, sy: Double,
        output: inout Data, width: Int, height: Int
    ) async throws {
        let meta = reader.metadata
        let rgb = meta.colorMode == .brightfieldRGB
        let visible = meta.channels.compactMap { ch -> (SlideChannel, ChannelDisplaySetting)? in
            guard let setting = settings.first(where: { $0.id == ch.id }), setting.isVisible else { return nil }
            return (ch, setting)
        }
        let groups = Dictionary(grouping: visible, by: { $0.0.planeGroup })
        let keys = rgb ? [0] : groups.keys.sorted()
        let maxPlanes = rgb ? 3 : (groups.values.map(\.count).max() ?? 1)
        let band = max(1, min(512, (48 * 1024 * 1024) / (width * (16 + 4 * maxPlanes))))
        let background = meta.backgroundColor
        let applyBF = rgb && !brightfieldSettings.isIdentityColorAdjustment
        for start in stride(from: 0, to: height, by: band) {
            let end = min(start + band, height)
            let count = width * (end - start)
            let first = max(rows.lowerBound, Int(floor((y + Double(start) * sy) / Double(level.tileHeight))))
            let last = min(rows.upperBound, Int(ceil((y + Double(end) * sy) / Double(level.tileHeight))) - 1)
            guard first <= last else { continue }
            var colors = Array(repeating: rgb ? background : SIMD3<Float>.zero, count: count)
            for key in keys {
                let channels = groups[key] ?? []
                var sums = Array(repeating: [Float](repeating: 0, count: count), count: rgb ? 3 : channels.count)
                for row in first...last {
                    for col in columns {
                        try Task.checkCancellation()
                        guard let tile = try await reader.readTile(
                            level: level.index,
                            col: col,
                            row: row,
                            planeGroup: key,
                            applyEmbeddedICCProfile: brightfieldSettings.applyEmbeddedICCProfile
                        ) else { continue }
                        let tx = col * level.tileWidth, ty = row * level.tileHeight
                        let w = min(tile.width, level.width - tx), h = min(tile.height, level.height - ty)
                        for c in sums.indices {
                            let data: Data, pitch: Int, offset: Int, baseline: Float
                            if rgb {
                                guard case .rgba8(_, _, let rgba) = tile else { continue }
                                (data, pitch, offset, baseline) = (rgba, 4, c, background[c])
                            } else {
                                guard let plane = tile.channelPlane(componentIndex: channels[c].0.componentIndex) else { continue }
                                (data, pitch, offset, baseline) = (plane.data, plane.bitDepth > 8 ? 2 : 1, 0, 0)
                            }
                            integratePlane(data, pitch: pitch, offset: offset, baseline: baseline,
                                           stride: tile.width, validW: w, validH: h, x: x - Double(tx), y: y - Double(ty),
                                           sx: sx, sy: sy, sums: &sums[c], width: width, start: start, end: end)
                        }
                    }
                }
                for c in sums.indices {
                    if rgb {
                        for i in colors.indices { colors[i][c] += sums[c][i] }
                    } else {
                        let setting = channels[c].1
                        let range = max(setting.maxLevel - setting.minLevel, 1e-5)
                        let gamma = 1 / max(setting.gamma, 0.05)
                        for i in colors.indices {
                            let value = min(1, max(0, (sums[c][i] - setting.minLevel) / range))
                            colors[i] += setting.color * (abs(gamma - 1) < 0.001 ? value : powf(value, gamma))
                        }
                    }
                }
            }
            output.withUnsafeMutableBytes { (out: UnsafeMutableRawBufferPointer) in
                for i in colors.indices {
                    let finalColor = applyBF ? brightfieldSettings.apply(to: colors[i]) : colors[i]
                    for c in 0..<3 {
                        out[4 * (start * width + i) + c] = UInt8((min(1, max(0, finalColor[c])) * 255).rounded())
                    }
                }
            }
        }
    }

    private static func integratePlane(
        _ data: Data, pitch: Int, offset: Int, baseline: Float, stride: Int, validW: Int, validH: Int,
        x: Double, y: Double, sx: Double, sy: Double, sums: inout [Float], width: Int, start: Int, end: Int
    ) {
        let left = max(0, Int(floor(-x / sx))), right = min(width, Int(ceil((Double(validW) - x) / sx)))
        let top = max(start, Int(floor(-y / sy))), bottom = min(end, Int(ceil((Double(validH) - y) / sy)))
        guard left < right, top < bottom, data.count >= stride * validH * pitch else { return }
        let peak = pitch == 2 ? 65535.0 : 255.0
        data.withUnsafeBytes { (src: UnsafeRawBufferPointer) in
            for j in top..<bottom {
                let y0 = max(0, y + Double(j) * sy), y1 = min(Double(validH), y + Double(j + 1) * sy)
                guard y0 < y1 else { continue }
                for i in left..<right {
                    let x0 = max(0, x + Double(i) * sx), x1 = min(Double(validW), x + Double(i + 1) * sx)
                    guard x0 < x1 else { continue }
                    var total = 0.0
                    for v in Int(y0)..<Int(ceil(y1)) {
                        var rowSum = 0.0
                        for u in Int(x0)..<Int(ceil(x1)) {
                            let p = (v * stride + u) * pitch + offset
                            let sample = pitch == 2 ? Int(src[p]) + 256 * Int(src[p + 1]) : Int(src[p])
                            let weight = min(x1, Double(u + 1)) - max(x0, Double(u))
                            rowSum += Double(sample) * weight
                        }
                        total += rowSum * (min(y1, Double(v + 1)) - max(y0, Double(v)))
                    }
                    let area = (x1 - x0) * (y1 - y0)
                    sums[(j - start) * width + i] += Float((total / peak - Double(baseline) * area) / (sx * sy))
                }
            }
        }
    }


    /// Reduce only minified axes before bilinear sampling. Keep the original tile's
    /// footprint so rounded dimensions cannot move shared edges or include TIFF padding.
    private static func samplingBuffer(
        _ bytes: Data, stride: Int, validW: Int, validH: Int, bytesPerPixel: Int,
        scaleX: Double, scaleY: Double
    ) -> (bytes: Data, stride: Int, width: Int, height: Int) {
        let original = (bytes, stride, validW, validH)
        guard scaleX >= 2 || scaleY >= 2 else { return original }
        let w = scaleX >= 2 ? max(1, Int((Double(validW) / scaleX).rounded())) : validW
        let h = scaleY >= 2 ? max(1, Int((Double(validH) / scaleY).rounded())) : validH
        guard w < validW || h < validH else { return original }

        var reduced = Data(count: w * h * bytesPerPixel)
        let status = bytes.withUnsafeBytes { (input: UnsafeRawBufferPointer) in
            reduced.withUnsafeMutableBytes { (output: UnsafeMutableRawBufferPointer) in
                var src = vImage_Buffer(data: UnsafeMutableRawPointer(mutating: input.baseAddress),
                                        height: vImagePixelCount(validH), width: vImagePixelCount(validW),
                                        rowBytes: stride * bytesPerPixel)
                var dst = vImage_Buffer(data: output.baseAddress, height: vImagePixelCount(h),
                                        width: vImagePixelCount(w), rowBytes: w * bytesPerPixel)
                let flags = vImage_Flags(kvImageNoFlags)
                switch bytesPerPixel {
                case 1: return vImageScale_Planar8(&src, &dst, nil, flags)
                case 2: return vImageScale_Planar16U(&src, &dst, nil, flags)
                default: return vImageScale_ARGB8888(&src, &dst, nil, flags)
                }
            }
        }
        return status == kvImageNoError ? (reduced, w, w, h) : original
    }

    private static func blitRGBATile(
        tileData: Data, tileW: Int, tileH: Int,
        validW: Int, validH: Int,
        tileOriginX: Double, tileOriginY: Double,
        lx0: Double, ly0: Double, scaleX: Double, scaleY: Double,
        brightfieldSettings: BrightfieldDisplaySetting,
        outRGBA: inout Data, outW: Int, outH: Int
    ) {
        let oxStart = max(0, Int(floor((tileOriginX - lx0) / scaleX)))
        let oxEnd = min(outW - 1, Int(ceil((tileOriginX + Double(validW) - lx0) / scaleX)))
        let oyStart = max(0, Int(floor((tileOriginY - ly0) / scaleY)))
        let oyEnd = min(outH - 1, Int(ceil((tileOriginY + Double(validH) - ly0) / scaleY)))
        guard oxStart <= oxEnd, oyStart <= oyEnd else { return }
        guard validW > 0, validH > 0, tileW > 0, tileH > 0 else { return }
        guard tileData.count >= ((validH - 1) * tileW + validW) * 4 else { return }

        let samples = samplingBuffer(tileData, stride: tileW, validW: validW, validH: validH,
                                     bytesPerPixel: 4, scaleX: scaleX, scaleY: scaleY)
        let ratioX = Double(samples.width) / Double(validW)
        let ratioY = Double(samples.height) / Double(validH)
        let applyBF = !brightfieldSettings.isIdentityColorAdjustment
        let inv255: Float = 1.0 / 255.0
        samples.bytes.withUnsafeBytes { sRaw in
            outRGBA.withUnsafeMutableBytes { dRaw in
                guard let s = sRaw.baseAddress?.assumingMemoryBound(to: UInt8.self),
                      let d = dRaw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                let maxX = samples.width - 1
                let maxY = samples.height - 1
                for oy in oyStart...oyEnd {
                    let cy = (ly0 + (Double(oy) + 0.5) * scaleY) - tileOriginY
                    guard cy >= 0.0, cy < Double(validH) else { continue }
                    let fy = cy * ratioY - 0.5
                    let yFloor = floor(fy)
                    let y0 = max(0, min(maxY, Int(yFloor)))
                    let y1 = min(maxY, y0 + 1)
                    let ty = Float(max(0.0, min(1.0, fy - Double(y0))))
                    let ity = 1.0 - ty
                    let row0 = y0 * samples.stride
                    let row1 = y1 * samples.stride

                    for ox in oxStart...oxEnd {
                        let cx = (lx0 + (Double(ox) + 0.5) * scaleX) - tileOriginX
                        guard cx >= 0.0, cx < Double(validW) else { continue }
                        let fx = cx * ratioX - 0.5
                        let xFloor = floor(fx)
                        let x0 = max(0, min(maxX, Int(xFloor)))
                        let x1 = min(maxX, x0 + 1)
                        let tx = Float(max(0.0, min(1.0, fx - Double(x0))))
                        let itx = 1.0 - tx

                        let w00 = itx * ity
                        let w10 = tx * ity
                        let w01 = itx * ty
                        let w11 = tx * ty

                        let i00 = (row0 + x0) * 4
                        let i10 = (row0 + x1) * 4
                        let i01 = (row1 + x0) * 4
                        let i11 = (row1 + x1) * 4

                        let r = Float(s[i00]) * w00 + Float(s[i10]) * w10 + Float(s[i01]) * w01 + Float(s[i11]) * w11
                        let g = Float(s[i00 + 1]) * w00 + Float(s[i10 + 1]) * w10 + Float(s[i01 + 1]) * w01 + Float(s[i11 + 1]) * w11
                        let b = Float(s[i00 + 2]) * w00 + Float(s[i10 + 2]) * w10 + Float(s[i01 + 2]) * w01 + Float(s[i11 + 2]) * w11

                        let dIdx = (oy * outW + ox) * 4
                        if applyBF {
                            let adj = brightfieldSettings.apply(to: SIMD3<Float>(r, g, b) * inv255)
                            d[dIdx] = UInt8(clamping: Int((adj.x * 255.0).rounded()))
                            d[dIdx + 1] = UInt8(clamping: Int((adj.y * 255.0).rounded()))
                            d[dIdx + 2] = UInt8(clamping: Int((adj.z * 255.0).rounded()))
                        } else {
                            d[dIdx] = UInt8(clamping: Int(r + 0.5))
                            d[dIdx + 1] = UInt8(clamping: Int(g + 0.5))
                            d[dIdx + 2] = UInt8(clamping: Int(b + 0.5))
                        }
                        d[dIdx + 3] = 255
                    }
                }
            }
        }
    }

    private static func accumulateFluorescenceTile(
        planeData: Data, bitDepth: Int, tileW: Int, tileH: Int,
        validW: Int, validH: Int,
        tileOriginX: Double, tileOriginY: Double,
        lx0: Double, ly0: Double, scaleX: Double, scaleY: Double,
        setting: ChannelDisplaySetting,
        accumRGB: inout [Float], outW: Int, bandY0: Int, bandY1: Int
    ) {
        let oxStart = max(0, Int(floor((tileOriginX - lx0) / scaleX)))
        let oxEnd = min(outW - 1, Int(ceil((tileOriginX + Double(validW) - lx0) / scaleX)))
        let oyStart = max(bandY0, Int(floor((tileOriginY - ly0) / scaleY)))
        let oyEnd = min(bandY1 - 1, Int(ceil((tileOriginY + Double(validH) - ly0) / scaleY)))
        guard oxStart <= oxEnd, oyStart <= oyEnd else { return }
        guard validW > 0, validH > 0, tileW > 0, tileH > 0 else { return }

        let minL = setting.minLevel
        let invRange = 1.0 / max(setting.maxLevel - setting.minLevel, 1e-5)
        let invGamma = 1.0 / max(setting.gamma, 0.05)
        let color = setting.color
        let is16 = bitDepth > 8
        let minNeededBytes = ((validH - 1) * tileW + validW) * (is16 ? 2 : 1)
        guard planeData.count >= minNeededBytes else { return }
        // Filter raw intensities before applying black/white levels and gamma.
        let samples = samplingBuffer(planeData, stride: tileW, validW: validW, validH: validH,
                                     bytesPerPixel: is16 ? 2 : 1, scaleX: scaleX, scaleY: scaleY)
        let ratioX = Double(samples.width) / Double(validW)
        let ratioY = Double(samples.height) / Double(validH)
        let maxX = samples.width - 1
        let maxY = samples.height - 1

        samples.bytes.withUnsafeBytes { sRaw in
            if is16 {
                guard let s16 = sRaw.baseAddress?.assumingMemoryBound(to: UInt16.self) else { return }
                let scale16: Float = 1.0 / 65535.0
                for oy in oyStart...oyEnd {
                    let cy = (ly0 + (Double(oy) + 0.5) * scaleY) - tileOriginY
                    guard cy >= 0.0, cy < Double(validH) else { continue }
                    let fy = cy * ratioY - 0.5
                    let y0 = max(0, min(maxY, Int(floor(fy))))
                    let y1 = min(maxY, y0 + 1)
                    let ty = Float(max(0.0, min(1.0, fy - Double(y0))))
                    let ity = 1.0 - ty
                    let row0 = y0 * samples.stride
                    let row1 = y1 * samples.stride
                    let dstRow = (oy - bandY0) * outW

                    for ox in oxStart...oxEnd {
                        let cx = (lx0 + (Double(ox) + 0.5) * scaleX) - tileOriginX
                        guard cx >= 0.0, cx < Double(validW) else { continue }
                        let fx = cx * ratioX - 0.5
                        let x0 = max(0, min(maxX, Int(floor(fx))))
                        let x1 = min(maxX, x0 + 1)
                        let tx = Float(max(0.0, min(1.0, fx - Double(x0))))
                        let itx = 1.0 - tx

                        let v00 = Float(UInt16(littleEndian: s16[row0 + x0]))
                        let v10 = Float(UInt16(littleEndian: s16[row0 + x1]))
                        let v01 = Float(UInt16(littleEndian: s16[row1 + x0]))
                        let v11 = Float(UInt16(littleEndian: s16[row1 + x1]))
                        let rawVal = (v00 * (itx * ity) + v10 * (tx * ity) + v01 * (itx * ty) + v11 * (tx * ty)) * scale16

                        let norm = min(max((rawVal - minL) * invRange, 0), 1)
                        if norm <= 0 { continue }
                        let v = abs(invGamma - 1.0) < 0.001 ? norm : powf(norm, invGamma)
                        let dIdx = (dstRow + ox) * 3
                        accumRGB[dIdx] += v * color.x
                        accumRGB[dIdx + 1] += v * color.y
                        accumRGB[dIdx + 2] += v * color.z
                    }
                }
            } else {
                guard let s8 = sRaw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                let scale8: Float = 1.0 / 255.0
                for oy in oyStart...oyEnd {
                    let cy = (ly0 + (Double(oy) + 0.5) * scaleY) - tileOriginY
                    guard cy >= 0.0, cy < Double(validH) else { continue }
                    let fy = cy * ratioY - 0.5
                    let y0 = max(0, min(maxY, Int(floor(fy))))
                    let y1 = min(maxY, y0 + 1)
                    let ty = Float(max(0.0, min(1.0, fy - Double(y0))))
                    let ity = 1.0 - ty
                    let row0 = y0 * samples.stride
                    let row1 = y1 * samples.stride
                    let dstRow = (oy - bandY0) * outW

                    for ox in oxStart...oxEnd {
                        let cx = (lx0 + (Double(ox) + 0.5) * scaleX) - tileOriginX
                        guard cx >= 0.0, cx < Double(validW) else { continue }
                        let fx = cx * ratioX - 0.5
                        let x0 = max(0, min(maxX, Int(floor(fx))))
                        let x1 = min(maxX, x0 + 1)
                        let tx = Float(max(0.0, min(1.0, fx - Double(x0))))
                        let itx = 1.0 - tx

                        let v00 = Float(s8[row0 + x0])
                        let v10 = Float(s8[row0 + x1])
                        let v01 = Float(s8[row1 + x0])
                        let v11 = Float(s8[row1 + x1])
                        let rawVal = (v00 * (itx * ity) + v10 * (tx * ity) + v01 * (itx * ty) + v11 * (tx * ty)) * scale8

                        let norm = min(max((rawVal - minL) * invRange, 0), 1)
                        if norm <= 0 { continue }
                        let v = abs(invGamma - 1.0) < 0.001 ? norm : powf(norm, invGamma)
                        let dIdx = (dstRow + ox) * 3
                        accumRGB[dIdx] += v * color.x
                        accumRGB[dIdx + 1] += v * color.y
                        accumRGB[dIdx + 2] += v * color.z
                    }
                }
            }
        }
    }

    private struct ScaleBarLayout {
        let barPixels: Double
        let ctLine: CTLine
        let textW: Double
        let descent: Double
        let pad: Double
        let barHeight: Double
        let padY: Double
        let gap: Double
        let pillW: Double
        let pillH: Double
        let fgColor: CGColor
    }

    /// Returns `true` when an exported image of `(outputWidth, outputHeight)` at `micronsPerPixel`
    /// has enough room to draw the calibrated scale-bar pill without clipping or crowding.
    public static func canFitScaleBar(
        outputWidth: Int,
        outputHeight: Int,
        micronsPerPixel: Double?
    ) -> Bool {
        guard let mpp = micronsPerPixel, mpp.isFinite, mpp > 0,
              outputWidth > 0, outputHeight > 0 else {
            return false
        }
        return scaleBarLayout(width: outputWidth, height: outputHeight, micronsPerPixel: mpp, darkBackground: false) != nil
    }

    private static func scaleBarLayout(
        width w: Int,
        height h: Int,
        micronsPerPixel: Double,
        darkBackground: Bool
    ) -> ScaleBarLayout? {
        let minEdge = Double(min(w, h))
        let targetBarPx: Double
        if w < 320 {
            targetBarPx = max(24.0, Double(w) * 0.22)
        } else {
            targetBarPx = max(60.0, Double(w) * 0.14)
        }
        let bar = niceScaleBar(micronsPerPixel: micronsPerPixel, targetPixels: targetBarPx)
        guard bar.pixels > 0 else { return nil }
        let fgGray: CGFloat = darkBackground ? 1.0 : 0.08
        let fgColor = CGColor(red: fgGray, green: fgGray, blue: fgGray, alpha: 1.0)

        let minFont = minEdge < 320 ? max(9.0, minEdge * 0.045) : 12.0
        let fontSize = CGFloat(max(minFont, min(56.0, minEdge * 0.022)))
        let ctFont: CTFont = CTFontCreateUIFontForLanguage(.emphasizedSystem, fontSize, nil)
            ?? CTFontCreateWithName("HelveticaNeue-Bold" as CFString, fontSize, nil)
        let attrs: [CFString: Any] = [
            kCTFontAttributeName: ctFont,
            kCTForegroundColorAttributeName: fgColor
        ]
        let attrStr = CFAttributedStringCreate(kCFAllocatorDefault, bar.label as CFString, attrs as CFDictionary)!
        let ctLine = CTLineCreateWithAttributedString(attrStr)
        var ascent: CGFloat = 0
        var descent: CGFloat = 0
        var leading: CGFloat = 0
        let textW = Double(CTLineGetTypographicBounds(ctLine, &ascent, &descent, &leading))
        let textH = Double(ascent + descent)

        let pad = minEdge < 320 ? max(6.0, minEdge * 0.03) : max(16.0, minEdge * 0.025)
        let barHeight = minEdge < 320 ? max(2.5, minEdge * 0.012) : max(4.0, minEdge * 0.008)
        let padX = minEdge < 320 ? max(6.0, Double(fontSize) * 0.55) : max(12.0, Double(fontSize) * 0.7)
        let padY = minEdge < 320 ? max(4.0, Double(fontSize) * 0.35) : max(8.0, Double(fontSize) * 0.5)
        let gap = minEdge < 320 ? max(3.0, Double(fontSize) * 0.25) : max(5.0, Double(fontSize) * 0.3)

        let contentW = max(bar.pixels, textW)
        let pillW = contentW + padX * 2.0
        let pillH = barHeight + gap + textH + padY * 2.0
        guard pillW + pad * 2.0 <= Double(w), pillH + pad * 2.0 <= Double(h) else {
            return nil
        }

        return ScaleBarLayout(
            barPixels: bar.pixels,
            ctLine: ctLine,
            textW: textW,
            descent: Double(descent),
            pad: pad,
            barHeight: barHeight,
            padY: padY,
            gap: gap,
            pillW: pillW,
            pillH: pillH,
            fgColor: fgColor
        )
    }

    private static func drawScaleBar(on image: CGImage, micronsPerPixel: Double, darkBackground: Bool) -> CGImage? {
        let w = image.width
        let h = image.height
        guard let layout = scaleBarLayout(
            width: w,
            height: h,
            micronsPerPixel: micronsPerPixel,
            darkBackground: darkBackground
        ) else {
            return image
        }
        let colorSpace = outputColorSpace
        guard let ctx = CGContext(
            data: nil,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: w * 4,
            space: colorSpace,
            bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }

        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))

        // Semi-transparent pill background for guaranteed contrast (bottom-left CGContext origin)
        let bgAlpha: CGFloat = darkBackground ? 0.65 : 0.78
        let bgGray: CGFloat = darkBackground ? 0.05 : 1.0
        ctx.setFillColor(CGColor(red: bgGray, green: bgGray, blue: bgGray, alpha: bgAlpha))
        let pillRect = CGRect(x: layout.pad, y: layout.pad, width: layout.pillW, height: layout.pillH)
        let cornerRadius = min(10.0, layout.pillH * 0.25)
        let path = CGPath(roundedRect: pillRect, cornerWidth: cornerRadius, cornerHeight: cornerRadius, transform: nil)
        ctx.addPath(path)
        ctx.fillPath()

        // Scale bar rectangle centered horizontally at bottom inside the pill
        ctx.setFillColor(layout.fgColor)
        let barX = layout.pad + (layout.pillW - layout.barPixels) * 0.5
        let barY = layout.pad + layout.padY
        ctx.fill(CGRect(x: barX, y: barY, width: layout.barPixels, height: layout.barHeight))

        // Crisp numeric label centered horizontally directly above the scale bar
        ctx.saveGState()
        ctx.textMatrix = .identity
        let textX = layout.pad + (layout.pillW - layout.textW) * 0.5
        let textY = barY + layout.barHeight + layout.gap + layout.descent
        ctx.textPosition = CGPoint(x: textX, y: textY)
        CTLineDraw(layout.ctLine, ctx)
        ctx.restoreGState()

        return ctx.makeImage()
    }
}
