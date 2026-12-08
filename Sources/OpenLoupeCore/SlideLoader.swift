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
                if let mrxsFile = items.first(where: { $0.pathExtension.lowercased() == "mrxs" }) {
                    return try MRXSReader(url: mrxsFile, companionDirectoryURL: url)
                }
            }
            throw SlideError.unsupportedFormat("Folder '\(url.lastPathComponent)' does not contain a Slidedat.ini or .mrxs slide")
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

        throw SlideError.unsupportedFormat("Unsupported file extension '.\(ext)'")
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
    /// Renders an overview image (for the minimap navigator or quick preview) from the coarsest suitable pyramid level.
    public static func renderOverview(
        reader: any SlideReader,
        channelSettings: [ChannelDisplaySetting],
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
            includeScaleBar: false,
            forceLevel: level
        )
    }

    /// Computes highlight-preserving auto-contrast `[minLevel, maxLevel]` per fluorescence channel.
    ///
    /// Samples high-resolution tissue tiles (`downsample <= 2` when viewing whole slide, or the
    /// active zoomed viewport when `visibleRectInLevel0` covers `< 65%` of the slide) so sparse
    /// positive immune cells are never diluted by 32×–64× pyramid downsampling. Uses the upper
    /// `99.95%` / `99.99%` robust peak with highlight headroom and an 8-bit noise floor guard so
    /// white points stay balanced without blowing out bright nuclei or membranes.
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

        // 1. Prefer sampling the user's currently zoomed-in viewport when it focuses on tissue (< 65% of slide).
        var groupTiles: [Int: [DecodedTile]] = [:]
        if let visRect = visibleRectInLevel0?.intersection(slideBounds),
           !visRect.isNull, visRect.width > 16, visRect.height > 16,
           (Double(visRect.width * visRect.height) / slideArea) < 0.65 {
            let reqDS = max(1.0, max(Double(visRect.width), Double(visRect.height)) / 1536.0)
            let candidateLevel = reader.bestLevel(forDownsample: min(reqDS, 4.0))
            let lx0 = visRect.minX / candidateLevel.downsample
            let ly0 = visRect.minY / candidateLevel.downsample
            let lx1 = visRect.maxX / candidateLevel.downsample
            let ly1 = visRect.maxY / candidateLevel.downsample
            let minCol = max(0, Int(floor(lx0 / Double(candidateLevel.tileWidth))))
            let maxCol = min(candidateLevel.tilesX - 1, Int(floor((lx1 - 1e-6) / Double(candidateLevel.tileWidth))))
            let minRow = max(0, Int(floor(ly0 / Double(candidateLevel.tileHeight))))
            let maxRow = min(candidateLevel.tilesY - 1, Int(floor((ly1 - 1e-6) / Double(candidateLevel.tileHeight))))

            if minCol <= maxCol && minRow <= maxRow {
                let sampleCols = Self.evenlySpacedRange(minCol...maxCol, maxSamples: 4)
                let sampleRows = Self.evenlySpacedRange(minRow...maxRow, maxSamples: 4)
                var vpTiles: [Int: [DecodedTile]] = [:]
                var vpNonZero = 0
                for group in groups {
                    var tiles: [DecodedTile] = []
                    for r in sampleRows {
                        for c in sampleCols {
                            if let tile = try? await reader.readTile(level: candidateLevel.index, col: c, row: r, planeGroup: group) {
                                tiles.append(tile)
                                if group == groups.first {
                                    vpNonZero += Self.quickNonZeroSampleCount(tile)
                                }
                            }
                        }
                    }
                    vpTiles[group] = tiles
                }
                if vpNonZero >= 64 {
                    groupTiles = vpTiles
                }
            }
        }

        // 2. Whole-slide / fallback: find tissue-rich regions on an overview level, then sample
        //    fine-resolution (`downsample <= 2.0`) tiles inside those regions so single-cell peaks stay intact.
        if groupTiles.isEmpty {
            let fineLevel = meta.levels.last(where: { $0.downsample <= 2.0 }) ?? meta.levels[0]
            let totalFineTiles = fineLevel.tilesX * fineLevel.tilesY

            if totalFineTiles <= 16 {
                let cols = Self.evenlySpacedIndices(count: fineLevel.tilesX, maxSamples: 4)
                let rows = Self.evenlySpacedIndices(count: fineLevel.tilesY, maxSamples: 4)
                for group in groups {
                    var tiles: [DecodedTile] = []
                    for r in rows {
                        for c in cols {
                            if let tile = try? await reader.readTile(level: fineLevel.index, col: c, row: r, planeGroup: group) {
                                tiles.append(tile)
                            }
                        }
                    }
                    groupTiles[group] = tiles
                }
            } else {
                let scoutLevel = meta.levels.last(where: { max($0.width, $0.height) >= 512 }) ?? meta.levels.last!
                let scoutCols = Self.evenlySpacedIndices(count: scoutLevel.tilesX, maxSamples: 6)
                let scoutRows = Self.evenlySpacedIndices(count: scoutLevel.tilesY, maxSamples: 6)

                var rankedAnchors: [(score: Double, normX: Double, normY: Double)] = []
                for r in scoutRows {
                    for c in scoutCols {
                        var score = 0.0
                        for group in groups {
                            if let tile = try? await reader.readTile(level: scoutLevel.index, col: c, row: r, planeGroup: group) {
                                score += Self.tissueEnergyScore(tile)
                            }
                        }
                        if score > 0 {
                            let nx = (Double(c) + 0.5) * Double(scoutLevel.tileWidth) / Double(max(1, scoutLevel.width))
                            let ny = (Double(r) + 0.5) * Double(scoutLevel.tileHeight) / Double(max(1, scoutLevel.height))
                            rankedAnchors.append((score, min(max(nx, 0.02), 0.98), min(max(ny, 0.02), 0.98)))
                        }
                    }
                }
                rankedAnchors.sort { $0.score > $1.score }

                var fineCoords: [(Int, Int)] = []
                var seenCoords = Set<Int>()
                let maxFineTiles = 9
                for anchor in rankedAnchors {
                    if fineCoords.count >= maxFineTiles { break }
                    let fc = min(fineLevel.tilesX - 1, max(0, Int(anchor.normX * Double(fineLevel.width)) / fineLevel.tileWidth))
                    let fr = min(fineLevel.tilesY - 1, max(0, Int(anchor.normY * Double(fineLevel.height)) / fineLevel.tileHeight))
                    let key = fr * fineLevel.tilesX + fc
                    if seenCoords.insert(key).inserted {
                        fineCoords.append((fc, fr))
                    }
                }
                // Ensure multiple distinct high-res tissue tiles even when a single scout tile holds all tissue
                if fineCoords.count < 4, let top = fineCoords.first {
                    let offsets = [(1, 0), (-1, 0), (0, 1), (0, -1), (1, 1), (-1, -1)]
                    for (dc, dr) in offsets {
                        if fineCoords.count >= 6 { break }
                        let nc = top.0 + dc
                        let nr = top.1 + dr
                        guard nc >= 0, nc < fineLevel.tilesX, nr >= 0, nr < fineLevel.tilesY else { continue }
                        let key = nr * fineLevel.tilesX + nc
                        if seenCoords.insert(key).inserted {
                            fineCoords.append((nc, nr))
                        }
                    }
                }
                if fineCoords.isEmpty {
                    let cols = Self.evenlySpacedIndices(count: fineLevel.tilesX, maxSamples: 3)
                    let rows = Self.evenlySpacedIndices(count: fineLevel.tilesY, maxSamples: 3)
                    for r in rows {
                        for c in cols {
                            fineCoords.append((c, r))
                        }
                    }
                }

                for group in groups {
                    var tiles: [DecodedTile] = []
                    for (c, r) in fineCoords {
                        if let tile = try? await reader.readTile(level: fineLevel.index, col: c, row: r, planeGroup: group) {
                            tiles.append(tile)
                        }
                    }
                    groupTiles[group] = tiles
                }
            }
        }

        var updated = currentSettings
        for ch in meta.channels {
            guard let settingIdx = updated.firstIndex(where: { $0.id == ch.id }),
                  let tiles = groupTiles[ch.planeGroup], !tiles.isEmpty else { continue }

            let is16Bit = tiles.contains { tile in
                (tile.channelPlane(componentIndex: ch.componentIndex)?.bitDepth ?? 8) > 8
            }

            if is16Bit {
                var hist16 = [Int](repeating: 0, count: 65536)
                var totalCount = 0
                for tile in tiles {
                    guard let plane = tile.channelPlane(componentIndex: ch.componentIndex) else { continue }
                    if plane.bitDepth > 8 {
                        plane.data.withUnsafeBytes { raw in
                            guard let ptr = raw.baseAddress?.assumingMemoryBound(to: UInt16.self) else { return }
                            let count = plane.data.count / 2
                            let step = count <= 65536 ? 1 : 2
                            for i in stride(from: 0, to: count, by: step) {
                                let bin = Int(UInt16(littleEndian: ptr[i]))
                                hist16[bin] += 1
                                totalCount += 1
                            }
                        }
                    } else {
                        plane.data.withUnsafeBytes { raw in
                            guard let ptr = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                            for i in stride(from: 0, to: plane.data.count, by: 2) {
                                let bin = Int(ptr[i]) * 257
                                hist16[bin] += 1
                                totalCount += 1
                            }
                        }
                    }
                }

                // Exclude exact 0 and any dominant uniform non-zero fill color (e.g. mid-gray padding in sparse slides)
                let fillMode: Int? = {
                    var bestBin = 0, bestCount = 0
                    for b in 1..<65536 where hist16[b] > bestCount {
                        bestCount = hist16[b]; bestBin = b
                    }
                    return (totalCount > 0 && Double(bestCount) > Double(totalCount) * 0.35) ? bestBin : nil
                }()

                var signalCount = 0
                for bin in 1..<65536 {
                    if let fillMode, abs(bin - fillMode) <= 512 { continue }
                    signalCount += hist16[bin]
                }
                guard signalCount > 64 else { continue }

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
                let minVal = max(0.0, Float(max(0, lowBin - lowPad)) / 65535.0)
                let p9995Norm = Float(high9995Bin) / 65535.0
                let peakNorm = Float(peakBin) / 65535.0
                let targetHigh = max(p9995Norm, peakNorm * 0.90)
                let headroomMax = minVal + (targetHigh - minVal) * 1.12
                let maxVal = max(minVal + 0.004, min(1.0, headroomMax))
                updated[settingIdx].minLevel = minVal
                updated[settingIdx].maxLevel = maxVal
            } else {
                var hist = [Int](repeating: 0, count: 256)
                var totalCount = 0
                for tile in tiles {
                    guard let plane = tile.channelPlane(componentIndex: ch.componentIndex) else { continue }
                    plane.data.withUnsafeBytes { raw in
                        guard let ptr = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                        for i in 0..<plane.data.count {
                            let bin = Int(ptr[i])
                            hist[bin] += 1
                            totalCount += 1
                        }
                    }
                }

                // Exclude exact 0 and any dominant uniform non-zero fill color (e.g. 128 gray fill on sparse MRXS)
                let fillMode: Int? = {
                    var bestBin = 0, bestCount = 0
                    for b in 1..<256 where hist[b] > bestCount {
                        bestCount = hist[b]; bestBin = b
                    }
                    return (totalCount > 0 && Double(bestCount) > Double(totalCount) * 0.35) ? bestBin : nil
                }()

                var signalCount = 0
                for bin in 1..<256 {
                    if let fillMode, abs(bin - fillMode) <= 6 { continue }
                    signalCount += hist[bin]
                }
                guard signalCount > 64 else { continue }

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
                let minVal = max(0.0, Float(max(0, lowBin - lowPad)) / 255.0)
                let p9995Norm = Float(high9995Bin) / 255.0
                let peakNorm = Float(peakBin) / 255.0
                let targetHigh = max(p9995Norm, peakNorm * 0.90)
                let headroomMax = minVal + (targetHigh - minVal) * 1.12
                // Guard 8-bit channels against crushing white point into dark noise on sparse/negative stains.
                let minWhitePoint = max(minVal + 0.22, 0.35)
                let maxVal = max(minWhitePoint, min(1.0, headroomMax))
                updated[settingIdx].minLevel = minVal
                updated[settingIdx].maxLevel = maxVal
            }
        }
        return updated
    }

    private static func evenlySpacedRange(_ range: ClosedRange<Int>, maxSamples: Int) -> [Int] {
        let count = range.upperBound - range.lowerBound + 1
        return evenlySpacedIndices(count: count, maxSamples: maxSamples).map { range.lowerBound + $0 }
    }

    private static func quickNonZeroSampleCount(_ tile: DecodedTile) -> Int {
        guard let plane = tile.channelPlane(componentIndex: 0) else { return 0 }
        var count = 0
        if plane.bitDepth > 8 {
            plane.data.withUnsafeBytes { raw in
                guard let ptr = raw.baseAddress?.assumingMemoryBound(to: UInt16.self) else { return }
                let n = plane.data.count / 2
                for i in stride(from: 0, to: n, by: 16) {
                    if UInt16(littleEndian: ptr[i]) > 0 { count += 1 }
                }
            }
        } else {
            plane.data.withUnsafeBytes { raw in
                guard let ptr = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                for i in stride(from: 0, to: plane.data.count, by: 16) {
                    if ptr[i] > 0 { count += 1 }
                }
            }
        }
        return count
    }

    private static func tissueEnergyScore(_ tile: DecodedTile) -> Double {
        var score = 0.0
        let planeCount: Int
        switch tile {
        case .planar8(_, _, let p), .planar16(_, _, let p): planeCount = min(p.count, 4)
        case .rgba8: planeCount = 3
        case .gray8, .gray16: planeCount = 1
        }
        for c in 0..<planeCount {
            guard let plane = tile.channelPlane(componentIndex: c) else { continue }
            if plane.bitDepth > 8 {
                plane.data.withUnsafeBytes { raw in
                    guard let ptr = raw.baseAddress?.assumingMemoryBound(to: UInt16.self) else { return }
                    let n = plane.data.count / 2
                    for i in stride(from: 0, to: n, by: 16) {
                        let v = UInt16(littleEndian: ptr[i])
                        if v > 0 && abs(Int(v) - 32896) > 512 {
                            score += Double(v) / 65535.0
                        }
                    }
                }
            } else {
                plane.data.withUnsafeBytes { raw in
                    guard let ptr = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                    for i in stride(from: 0, to: plane.data.count, by: 16) {
                        let v = Int(ptr[i])
                        if v > 0 && abs(v - 128) > 6 {
                            score += Double(v) / 255.0
                        }
                    }
                }
            }
        }
        return score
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
        includeScaleBar: Bool = false,
        forceLevel: PyramidLevel? = nil
    ) async throws -> CGImage? {
        let meta = reader.metadata
        let outW = max(1, Int(outputSize.width.rounded()))
        let outH = max(1, Int(outputSize.height.rounded()))
        guard rectInLevel0.width > 0, rectInLevel0.height > 0 else { return nil }

        let reqDownsample = Double(rectInLevel0.width) / Double(outW)
        let level = forceLevel ?? reader.bestLevel(forDownsample: reqDownsample)

        // Transform Level-0 rect into `level` pixel coordinates
        let lx0 = rectInLevel0.minX / level.downsample
        let ly0 = rectInLevel0.minY / level.downsample
        let lx1 = rectInLevel0.maxX / level.downsample
        let ly1 = rectInLevel0.maxY / level.downsample

        let minCol = max(0, Int(floor(lx0 / Double(level.tileWidth))))
        let maxCol = min(level.tilesX - 1, Int(floor((lx1 - 1e-6) / Double(level.tileWidth))))
        let minRow = max(0, Int(floor(ly0 / Double(level.tileHeight))))
        let maxRow = min(level.tilesY - 1, Int(floor((ly1 - 1e-6) / Double(level.tileHeight))))

        let bg = meta.backgroundColor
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

            if meta.colorMode == .brightfieldRGB {
                for row in minRow...maxRow {
                    for col in minCol...maxCol {
                        guard let tile = try await reader.readTile(level: level.index, col: col, row: row, planeGroup: 0),
                              case .rgba8(let tw, let th, let tData) = tile else { continue }
                        let validW = min(tw, max(0, level.width - col * level.tileWidth))
                        let validH = min(th, max(0, level.height - row * level.tileHeight))
                        guard validW > 0, validH > 0 else { continue }
                        blitRGBATile(
                            tileData: tData, tileW: tw, tileH: th,
                            validW: validW, validH: validH,
                            tileOriginX: Double(col * level.tileWidth),
                            tileOriginY: Double(row * level.tileHeight),
                            lx0: lx0, ly0: ly0, scaleX: scaleX, scaleY: scaleY,
                            outRGBA: &outRGBA, outW: outW, outH: outH
                        )
                    }
                }
            } else {
                // Multi-channel fluorescence additive floating-point accumulation
                var accumRGB = [Float](repeating: 0, count: outW * outH * 3)
                let visibleChannels = meta.channels.compactMap { ch -> (SlideChannel, ChannelDisplaySetting)? in
                    guard let s = channelSettings.first(where: { $0.id == ch.id }), s.isVisible else { return nil }
                    return (ch, s)
                }
                let byGroup = Dictionary(grouping: visibleChannels, by: { $0.0.planeGroup })

                for (group, pairs) in byGroup {
                    for row in minRow...maxRow {
                        for col in minCol...maxCol {
                            guard let tile = try await reader.readTile(level: level.index, col: col, row: row, planeGroup: group) else { continue }
                            let validW = min(tile.width, max(0, level.width - col * level.tileWidth))
                            let validH = min(tile.height, max(0, level.height - row * level.tileHeight))
                            guard validW > 0, validH > 0 else { continue }
                            let tileOriginX = Double(col * level.tileWidth)
                            let tileOriginY = Double(row * level.tileHeight)
                            for (ch, setting) in pairs {
                                guard let plane = tile.channelPlane(componentIndex: ch.componentIndex) else { continue }
                                accumulateFluorescenceTile(
                                    planeData: plane.data,
                                    bitDepth: plane.bitDepth,
                                    tileW: tile.width,
                                    tileH: tile.height,
                                    validW: validW,
                                    validH: validH,
                                    tileOriginX: tileOriginX,
                                    tileOriginY: tileOriginY,
                                    lx0: lx0, ly0: ly0, scaleX: scaleX, scaleY: scaleY,
                                    setting: setting,
                                    accumRGB: &accumRGB, outW: outW, outH: outH
                                )
                            }
                        }
                    }
                }

                outRGBA.withUnsafeMutableBytes { ptr in
                    guard let p = ptr.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                    let count = outW * outH
                    for i in 0..<count {
                        let r = min(max(accumRGB[i * 3], 0), 1)
                        let g = min(max(accumRGB[i * 3 + 1], 0), 1)
                        let b = min(max(accumRGB[i * 3 + 2], 0), 1)
                        p[i * 4] = UInt8((r * 255.0).rounded())
                        p[i * 4 + 1] = UInt8((g * 255.0).rounded())
                        p[i * 4 + 2] = UInt8((b * 255.0).rounded())
                        p[i * 4 + 3] = 255
                    }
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
                  space: CGColorSpaceCreateDeviceRGB(),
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

    /// Writes a `CGImage` losslessly to PNG or TIFF at `destinationURL`.
    public static func exportImage(_ image: CGImage, to destinationURL: URL, asTIFF: Bool = false) throws {
        let typeID: CFString = asTIFF ? (UTType.tiff.identifier as CFString) : (UTType.png.identifier as CFString)
        guard let dest = CGImageDestinationCreateWithURL(destinationURL as CFURL, typeID, 1, nil) else {
            throw SlideError.ioFailure("Cannot create export destination at '\(destinationURL.lastPathComponent)'")
        }
        CGImageDestinationAddImage(dest, image, nil)
        guard CGImageDestinationFinalize(dest) else {
            throw SlideError.ioFailure("Failed to write exported image '\(destinationURL.lastPathComponent)'")
        }
    }

    /// Computes a physically exact human-readable scale bar length (nm / µm / mm)
    /// guaranteed to stay within `[0.5 * targetPixels, 1.25 * targetPixels]` for any positive `micronsPerPixel`.
    public static func niceScaleBar(micronsPerPixel: Double, targetPixels: Double = 140.0) -> (pixels: Double, label: String) {
        let safeMPP = max(micronsPerPixel, 1e-9)
        let safeTarget = max(targetPixels, 20.0)
        let rawMicrons = safeMPP * safeTarget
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

        let pixels = best / safeMPP
        let label: String
        if best >= 1000.0 {
            let mm = best / 1000.0
            if abs(mm - mm.rounded()) < 1e-6 {
                label = "\(Int(mm.rounded())) mm"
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
                label = String(format: "%.2f nm", nm)
            }
        }
        return (pixels, label)
    }

    // MARK: - Private Pixel Blitters (Bilinear with Edge-Tile Clipping)

    private static func blitRGBATile(
        tileData: Data, tileW: Int, tileH: Int,
        validW: Int, validH: Int,
        tileOriginX: Double, tileOriginY: Double,
        lx0: Double, ly0: Double, scaleX: Double, scaleY: Double,
        outRGBA: inout Data, outW: Int, outH: Int
    ) {
        let oxStart = max(0, Int(floor((tileOriginX - lx0) / scaleX)))
        let oxEnd = min(outW - 1, Int(ceil((tileOriginX + Double(validW) - lx0) / scaleX)))
        let oyStart = max(0, Int(floor((tileOriginY - ly0) / scaleY)))
        let oyEnd = min(outH - 1, Int(ceil((tileOriginY + Double(validH) - ly0) / scaleY)))
        guard oxStart <= oxEnd, oyStart <= oyEnd else { return }

        tileData.withUnsafeBytes { sRaw in
            outRGBA.withUnsafeMutableBytes { dRaw in
                guard let s = sRaw.baseAddress?.assumingMemoryBound(to: UInt8.self),
                      let d = dRaw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                let maxX = validW - 1
                let maxY = validH - 1
                for oy in oyStart...oyEnd {
                    let cy = (ly0 + (Double(oy) + 0.5) * scaleY) - tileOriginY
                    guard cy >= 0.0, cy < Double(validH) else { continue }
                    let fy = cy - 0.5
                    let yFloor = floor(fy)
                    let y0 = max(0, min(maxY, Int(yFloor)))
                    let y1 = min(maxY, y0 + 1)
                    let ty = Float(max(0.0, min(1.0, fy - Double(y0))))
                    let ity = 1.0 - ty
                    let row0 = y0 * tileW
                    let row1 = y1 * tileW

                    for ox in oxStart...oxEnd {
                        let cx = (lx0 + (Double(ox) + 0.5) * scaleX) - tileOriginX
                        guard cx >= 0.0, cx < Double(validW) else { continue }
                        let fx = cx - 0.5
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
                        d[dIdx] = UInt8(clamping: Int(r + 0.5))
                        d[dIdx + 1] = UInt8(clamping: Int(g + 0.5))
                        d[dIdx + 2] = UInt8(clamping: Int(b + 0.5))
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
        accumRGB: inout [Float], outW: Int, outH: Int
    ) {
        let oxStart = max(0, Int(floor((tileOriginX - lx0) / scaleX)))
        let oxEnd = min(outW - 1, Int(ceil((tileOriginX + Double(validW) - lx0) / scaleX)))
        let oyStart = max(0, Int(floor((tileOriginY - ly0) / scaleY)))
        let oyEnd = min(outH - 1, Int(ceil((tileOriginY + Double(validH) - ly0) / scaleY)))
        guard oxStart <= oxEnd, oyStart <= oyEnd else { return }

        let minL = setting.minLevel
        let invRange = 1.0 / max(setting.maxLevel - setting.minLevel, 1e-5)
        let invGamma = 1.0 / max(setting.gamma, 0.05)
        let color = setting.color
        let is16 = bitDepth > 8
        let maxX = validW - 1
        let maxY = validH - 1

        planeData.withUnsafeBytes { sRaw in
            if is16 {
                guard let s16 = sRaw.baseAddress?.assumingMemoryBound(to: UInt16.self) else { return }
                let scale16: Float = 1.0 / 65535.0
                for oy in oyStart...oyEnd {
                    let cy = (ly0 + (Double(oy) + 0.5) * scaleY) - tileOriginY
                    guard cy >= 0.0, cy < Double(validH) else { continue }
                    let fy = cy - 0.5
                    let y0 = max(0, min(maxY, Int(floor(fy))))
                    let y1 = min(maxY, y0 + 1)
                    let ty = Float(max(0.0, min(1.0, fy - Double(y0))))
                    let ity = 1.0 - ty
                    let row0 = y0 * tileW
                    let row1 = y1 * tileW

                    for ox in oxStart...oxEnd {
                        let cx = (lx0 + (Double(ox) + 0.5) * scaleX) - tileOriginX
                        guard cx >= 0.0, cx < Double(validW) else { continue }
                        let fx = cx - 0.5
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
                        let dIdx = (oy * outW + ox) * 3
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
                    let fy = cy - 0.5
                    let y0 = max(0, min(maxY, Int(floor(fy))))
                    let y1 = min(maxY, y0 + 1)
                    let ty = Float(max(0.0, min(1.0, fy - Double(y0))))
                    let ity = 1.0 - ty
                    let row0 = y0 * tileW
                    let row1 = y1 * tileW

                    for ox in oxStart...oxEnd {
                        let cx = (lx0 + (Double(ox) + 0.5) * scaleX) - tileOriginX
                        guard cx >= 0.0, cx < Double(validW) else { continue }
                        let fx = cx - 0.5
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
                        let dIdx = (oy * outW + ox) * 3
                        accumRGB[dIdx] += v * color.x
                        accumRGB[dIdx + 1] += v * color.y
                        accumRGB[dIdx + 2] += v * color.z
                    }
                }
            }
        }
    }

    private static func drawScaleBar(on image: CGImage, micronsPerPixel: Double, darkBackground: Bool) -> CGImage? {
        let w = image.width
        let h = image.height
        let colorSpace = CGColorSpaceCreateDeviceRGB()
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

        let targetBarPx = max(60.0, Double(w) * 0.14)
        let bar = niceScaleBar(micronsPerPixel: micronsPerPixel, targetPixels: targetBarPx)
        let fgGray: CGFloat = darkBackground ? 1.0 : 0.08
        let fgColor = CGColor(red: fgGray, green: fgGray, blue: fgGray, alpha: 1.0)

        let fontSize = CGFloat(max(12.0, min(56.0, Double(min(w, h)) * 0.022)))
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

        let pad = max(16.0, Double(min(w, h)) * 0.025)
        let barHeight = max(4.0, Double(min(w, h)) * 0.008)
        let padX = max(12.0, Double(fontSize) * 0.7)
        let padY = max(8.0, Double(fontSize) * 0.5)
        let gap = max(5.0, Double(fontSize) * 0.3)

        let contentW = max(bar.pixels, textW)
        let pillW = contentW + padX * 2.0
        let pillH = barHeight + gap + textH + padY * 2.0

        // Semi-transparent pill background for guaranteed contrast (bottom-left CGContext origin)
        let bgAlpha: CGFloat = darkBackground ? 0.65 : 0.78
        let bgGray: CGFloat = darkBackground ? 0.05 : 1.0
        ctx.setFillColor(CGColor(red: bgGray, green: bgGray, blue: bgGray, alpha: bgAlpha))
        let pillRect = CGRect(x: pad, y: pad, width: pillW, height: pillH)
        let cornerRadius = min(10.0, pillH * 0.25)
        let path = CGPath(roundedRect: pillRect, cornerWidth: cornerRadius, cornerHeight: cornerRadius, transform: nil)
        ctx.addPath(path)
        ctx.fillPath()

        // Scale bar rectangle centered horizontally at bottom inside the pill
        ctx.setFillColor(fgColor)
        let barX = pad + (pillW - bar.pixels) * 0.5
        let barY = pad + padY
        ctx.fill(CGRect(x: barX, y: barY, width: bar.pixels, height: barHeight))

        // Crisp numeric label centered horizontally directly above the scale bar
        ctx.saveGState()
        ctx.textMatrix = .identity
        let textX = pad + (pillW - textW) * 0.5
        let textY = barY + barHeight + gap + Double(descent)
        ctx.textPosition = CGPoint(x: textX, y: textY)
        CTLineDraw(ctLine, ctx)
        ctx.restoreGState()

        return ctx.makeImage()
    }
}
