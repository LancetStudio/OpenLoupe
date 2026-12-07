import CoreGraphics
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

    /// Computes suggested auto-contrast `[minLevel, maxLevel]` (1st–99.8th percentile) per channel
    /// by sampling the coarsest pyramid level (fast, zero full-slide decode).
    public static func computeAutoContrast(
        reader: any SlideReader,
        currentSettings: [ChannelDisplaySetting]
    ) async throws -> [ChannelDisplaySetting] {
        let meta = reader.metadata
        guard meta.colorMode == .fluorescenceMultiChannel,
              let coarseLevel = meta.levels.last else {
            return currentSettings
        }

        let groups = Set(meta.channels.map(\.planeGroup))
        var groupTiles: [Int: [DecodedTile]] = [:]
        for group in groups {
            var tiles: [DecodedTile] = []
            for r in 0..<min(coarseLevel.tilesY, 6) {
                for c in 0..<min(coarseLevel.tilesX, 6) {
                    if let tile = try? await reader.readTile(level: coarseLevel.index, col: c, row: r, planeGroup: group) {
                        tiles.append(tile)
                    }
                }
            }
            groupTiles[group] = tiles
        }

        var updated = currentSettings
        for ch in meta.channels {
            guard let settingIdx = updated.firstIndex(where: { $0.id == ch.id }),
                  let tiles = groupTiles[ch.planeGroup], !tiles.isEmpty else { continue }

            var hist = [Int](repeating: 0, count: 256)
            var nonZeroCount = 0
            for tile in tiles {
                guard let plane = tile.channelPlane(componentIndex: ch.componentIndex) else { continue }
                if plane.bitDepth == 16 {
                    plane.data.withUnsafeBytes { raw in
                        guard let ptr = raw.baseAddress?.assumingMemoryBound(to: UInt16.self) else { return }
                        let count = plane.data.count / 2
                        for i in stride(from: 0, to: count, by: 2) {
                            let bin = Int(UInt16(littleEndian: ptr[i]) >> 8)
                            hist[bin] += 1
                            if bin > 0 { nonZeroCount += 1 }
                        }
                    }
                } else {
                    plane.data.withUnsafeBytes { raw in
                        guard let ptr = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                        for i in stride(from: 0, to: plane.data.count, by: 2) {
                            let bin = Int(ptr[i])
                            hist[bin] += 1
                            if bin > 0 { nonZeroCount += 1 }
                        }
                    }
                }
            }

            guard nonZeroCount > 16 else { continue }
            // Ignore exact 0 background pixels when picking upper stretch percentile on sparse slides
            let lowTarget = max(1, Int(Double(nonZeroCount) * 0.02))
            let highTarget = max(lowTarget + 1, Int(Double(nonZeroCount) * 0.995))
            var accum = 0
            var lowBin = 0
            var highBin = 255
            for bin in 1..<256 {
                accum += hist[bin]
                if lowBin == 0 && accum >= lowTarget { lowBin = bin }
                if accum >= highTarget { highBin = bin; break }
            }
            let minVal = max(0.0, Float(max(0, lowBin - 2)) / 255.0)
            let maxVal = max(minVal + 0.05, min(1.0, Float(highBin + 4) / 255.0))
            updated[settingIdx].minLevel = minVal
            updated[settingIdx].maxLevel = maxVal
        }
        return updated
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
                        blitRGBATile(
                            tileData: tData, tileW: tw, tileH: th,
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
                            let tileOriginX = Double(col * level.tileWidth)
                            let tileOriginY = Double(row * level.tileHeight)
                            for (ch, setting) in pairs {
                                guard let plane = tile.channelPlane(componentIndex: ch.componentIndex) else { continue }
                                accumulateFluorescenceTile(
                                    planeData: plane.data,
                                    bitDepth: plane.bitDepth,
                                    tileW: tile.width,
                                    tileH: tile.height,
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

    /// Computes a clean human-readable scale bar length (10 µm, 20 µm, 50 µm, ..., 5 mm) targeting ~120–200 px.
    public static func niceScaleBar(micronsPerPixel: Double, targetPixels: Double = 140.0) -> (pixels: Double, label: String) {
        let rawMicrons = max(0.1, micronsPerPixel * targetPixels)
        let niceSteps: [Double] = [1, 2, 5, 10, 20, 25, 50, 100, 200, 250, 500, 1000, 2000, 5000, 10000, 20000]
        var best = niceSteps[0]
        for step in niceSteps {
            if step <= rawMicrons * 1.25 {
                best = step
            }
        }
        let pixels = best / micronsPerPixel
        let label = best >= 1000.0
            ? (best.truncatingRemainder(dividingBy: 1000.0) == 0 ? "\(Int(best / 1000.0)) mm" : String(format: "%.1f mm", best / 1000.0))
            : "\(Int(best)) µm"
        return (pixels, label)
    }

    // MARK: - Private Pixel Blitters

    private static func blitRGBATile(
        tileData: Data, tileW: Int, tileH: Int,
        tileOriginX: Double, tileOriginY: Double,
        lx0: Double, ly0: Double, scaleX: Double, scaleY: Double,
        outRGBA: inout Data, outW: Int, outH: Int
    ) {
        let oxStart = max(0, Int(floor((tileOriginX - lx0) / scaleX)))
        let oxEnd = min(outW - 1, Int(ceil((tileOriginX + Double(tileW) - lx0) / scaleX)))
        let oyStart = max(0, Int(floor((tileOriginY - ly0) / scaleY)))
        let oyEnd = min(outH - 1, Int(ceil((tileOriginY + Double(tileH) - ly0) / scaleY)))
        guard oxStart <= oxEnd, oyStart <= oyEnd else { return }

        tileData.withUnsafeBytes { sRaw in
            outRGBA.withUnsafeMutableBytes { dRaw in
                guard let s = sRaw.baseAddress?.assumingMemoryBound(to: UInt8.self),
                      let d = dRaw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                for oy in oyStart...oyEnd {
                    let sy = Int(floor((ly0 + (Double(oy) + 0.5) * scaleY) - tileOriginY))
                    guard sy >= 0, sy < tileH else { continue }
                    for ox in oxStart...oxEnd {
                        let sx = Int(floor((lx0 + (Double(ox) + 0.5) * scaleX) - tileOriginX))
                        guard sx >= 0, sx < tileW else { continue }
                        let sIdx = (sy * tileW + sx) * 4
                        let dIdx = (oy * outW + ox) * 4
                        d[dIdx] = s[sIdx]
                        d[dIdx + 1] = s[sIdx + 1]
                        d[dIdx + 2] = s[sIdx + 2]
                        d[dIdx + 3] = 255
                    }
                }
            }
        }
    }

    private static func accumulateFluorescenceTile(
        planeData: Data, bitDepth: Int, tileW: Int, tileH: Int,
        tileOriginX: Double, tileOriginY: Double,
        lx0: Double, ly0: Double, scaleX: Double, scaleY: Double,
        setting: ChannelDisplaySetting,
        accumRGB: inout [Float], outW: Int, outH: Int
    ) {
        let oxStart = max(0, Int(floor((tileOriginX - lx0) / scaleX)))
        let oxEnd = min(outW - 1, Int(ceil((tileOriginX + Double(tileW) - lx0) / scaleX)))
        let oyStart = max(0, Int(floor((tileOriginY - ly0) / scaleY)))
        let oyEnd = min(outH - 1, Int(ceil((tileOriginY + Double(tileH) - ly0) / scaleY)))
        guard oxStart <= oxEnd, oyStart <= oyEnd else { return }

        let minL = setting.minLevel
        let invRange = 1.0 / max(setting.maxLevel - setting.minLevel, 1e-5)
        let invGamma = 1.0 / max(setting.gamma, 0.05)
        let color = setting.color
        let is16 = bitDepth > 8

        planeData.withUnsafeBytes { sRaw in
            if is16 {
                guard let s16 = sRaw.baseAddress?.assumingMemoryBound(to: UInt16.self) else { return }
                for oy in oyStart...oyEnd {
                    let sy = Int(floor((ly0 + (Double(oy) + 0.5) * scaleY) - tileOriginY))
                    guard sy >= 0, sy < tileH else { continue }
                    for ox in oxStart...oxEnd {
                        let sx = Int(floor((lx0 + (Double(ox) + 0.5) * scaleX) - tileOriginX))
                        guard sx >= 0, sx < tileW else { continue }
                        let rawVal = Float(UInt16(littleEndian: s16[sy * tileW + sx])) / 65535.0
                        let norm = min(max((rawVal - minL) * invRange, 0), 1)
                        if norm <= 0 { continue }
                        let v = invGamma == 1.0 ? norm : powf(norm, invGamma)
                        let dIdx = (oy * outW + ox) * 3
                        accumRGB[dIdx] += v * color.x
                        accumRGB[dIdx + 1] += v * color.y
                        accumRGB[dIdx + 2] += v * color.z
                    }
                }
            } else {
                guard let s8 = sRaw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                for oy in oyStart...oyEnd {
                    let sy = Int(floor((ly0 + (Double(oy) + 0.5) * scaleY) - tileOriginY))
                    guard sy >= 0, sy < tileH else { continue }
                    for ox in oxStart...oxEnd {
                        let sx = Int(floor((lx0 + (Double(ox) + 0.5) * scaleX) - tileOriginX))
                        guard sx >= 0, sx < tileW else { continue }
                        let rawVal = Float(s8[sy * tileW + sx]) / 255.0
                        let norm = min(max((rawVal - minL) * invRange, 0), 1)
                        if norm <= 0 { continue }
                        let v = invGamma == 1.0 ? norm : powf(norm, invGamma)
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

        let bar = niceScaleBar(micronsPerPixel: micronsPerPixel, targetPixels: Double(w) * 0.14)
        let pad = max(20.0, Double(w) * 0.025)
        let barHeight = max(6.0, Double(h) * 0.008)
        let pillW = bar.pixels + 28.0
        let pillH = barHeight + 28.0

        // Semi-transparent pill background for guaranteed contrast
        let bgAlpha: CGFloat = darkBackground ? 0.60 : 0.72
        let bgGray: CGFloat = darkBackground ? 0.05 : 1.0
        ctx.setFillColor(CGColor(red: bgGray, green: bgGray, blue: bgGray, alpha: bgAlpha))
        let pillRect = CGRect(x: pad - 14, y: pad - 10, width: pillW, height: pillH)
        let path = CGPath(roundedRect: pillRect, cornerWidth: 8, cornerHeight: 8, transform: nil)
        ctx.addPath(path)
        ctx.fillPath()

        // Scale bar rectangle
        let fgGray: CGFloat = darkBackground ? 1.0 : 0.08
        ctx.setFillColor(CGColor(red: fgGray, green: fgGray, blue: fgGray, alpha: 1.0))
        ctx.fill(CGRect(x: pad, y: pad + 2, width: bar.pixels, height: barHeight))

        return ctx.makeImage()
    }
}
