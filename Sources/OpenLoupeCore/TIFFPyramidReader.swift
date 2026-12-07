import CoreGraphics
import Foundation
import simd

/// Pure-Swift pyramidal TIFF / BigTIFF / Aperio SVS / Hamamatsu NDPI / OME-TIFF reader
/// built directly on Apple system frameworks (ImageIO, CoreGraphics, Foundation, zlib).
public final class TIFFPyramidReader: SlideReader, @unchecked Sendable {
    public let metadata: SlideMetadata

    private let file: RandomAccessFile
    private let accessGroup: SecurityScopedAccessGroup
    private let isLittleEndian: Bool
    private let isBigTIFF: Bool
    /// For each pyramid level `L`, maps `planeGroup` -> underlying `TIFFIFD` serving that group.
    private let levelIFDs: [[Int: TIFFIFD]]
    private let associatedIFDs: [AssociatedImageKind: TIFFIFD]
    private let isFluorescence: Bool

    // MARK: - Internal TIFF Structures

    private struct TIFFIFD: Sendable {
        let index: Int
        let offset: UInt64
        let width: Int
        let height: Int
        let bitsPerSample: Int
        let samplesPerPixel: Int
        let compression: UInt16
        let photometric: UInt16
        let planarConfiguration: UInt16
        let predictor: UInt16
        let newSubfileType: UInt32
        let imageDescription: String?

        // Tiled layout
        let tileWidth: Int
        let tileHeight: Int
        let tileOffsets: [UInt64]
        let tileByteCounts: [UInt64]

        // Stripped layout
        let rowsPerStrip: Int
        let stripOffsets: [UInt64]
        let stripByteCounts: [UInt64]

        // Shared JPEG tables (Tag 347)
        let jpegTables: Data?

        // Physical resolution
        let xResolution: Double?
        let yResolution: Double?
        let resolutionUnit: UInt16

        // Hamamatsu NDPI
        let hamamatsuSourceLens: Double?

        // SubIFDs
        let subIFDs: [TIFFIFD]

        var isTiled: Bool {
            tileWidth > 0 && tileHeight > 0 && !tileOffsets.isEmpty
        }

        var virtualTileWidth: Int {
            if isTiled { return tileWidth }
            return min(width, 512)
        }

        var virtualTileHeight: Int {
            if isTiled { return tileHeight }
            return min(height, max(rowsPerStrip > 0 ? min(rowsPerStrip, 512) : 512, 256))
        }

        var mppFromTIFFResolution: (x: Double?, y: Double?) {
            let factor: Double
            switch resolutionUnit {
            case 2: factor = 25_400.0 // inch -> µm
            case 3: factor = 10_000.0 // cm -> µm
            default: return (nil, nil)
            }
            let mx = xResolution.flatMap { $0 > 0 ? factor / $0 : nil }
            let my = yResolution.flatMap { $0 > 0 ? factor / $0 : nil }
            return (mx, my)
        }
    }

    private struct OMEXMLInfo: Sendable {
        struct Channel: Sendable {
            let name: String
            let color: SIMD3<Float>?
            let excitationNm: Double?
            let emissionNm: Double?
        }

        let sizeX: Int
        let sizeY: Int
        let sizeC: Int
        let sizeZ: Int
        let sizeT: Int
        let physicalSizeXUm: Double?
        let physicalSizeYUm: Double?
        let channels: [Channel]
    }

    // MARK: - Init

    public init(url: URL) throws {
        let token = SecurityScopedToken(url: url)
        self.accessGroup = SecurityScopedAccessGroup(tokens: [token])
        let file = try RandomAccessFile(url: url)
        self.file = file

        // Read TIFF / BigTIFF header (first 16 bytes)
        guard file.fileSize >= 8 else {
            throw SlideError.invalidHeader("File too small for TIFF header (\(file.fileSize) bytes)")
        }
        let headerData = try file.read(offset: 0, length: Int(min(16, file.fileSize)))
        let b0 = headerData[0]
        let b1 = headerData[1]
        let isLE: Bool
        if b0 == 0x49 && b1 == 0x49 {
            isLE = true
        } else if b0 == 0x4D && b1 == 0x4D {
            isLE = false
        } else {
            throw SlideError.invalidHeader("Invalid TIFF byte-order mark: 0x\(String(format: "%02X%02X", b0, b1))")
        }
        self.isLittleEndian = isLE

        let hdr = BinarySlice(data: headerData, isLittleEndian: isLE)
        let magic = try hdr.readUInt16(at: 2)
        let isBig: Bool
        let firstIFDOffset: UInt64
        if magic == 42 {
            isBig = false
            firstIFDOffset = UInt64(try hdr.readUInt32(at: 4))
        } else if magic == 43 {
            guard headerData.count >= 16 else {
                throw SlideError.invalidHeader("Truncated BigTIFF header")
            }
            let offsetBytes = try hdr.readUInt16(at: 4)
            guard offsetBytes == 8 else {
                throw SlideError.invalidHeader("Unsupported BigTIFF offset byte size: \(offsetBytes)")
            }
            isBig = true
            firstIFDOffset = try hdr.readUInt64(at: 8)
        } else {
            throw SlideError.invalidHeader("Unknown TIFF magic number: \(magic)")
        }
        self.isBigTIFF = isBig

        // Parse top-level IFDs (and their SubIFDs)
        var visited = Set<UInt64>()
        let topIFDs = try Self.parseIFDChain(
            file: file,
            startOffset: firstIFDOffset,
            isLittleEndian: isLE,
            isBigTIFF: isBig,
            visited: &visited
        )
        guard !topIFDs.isEmpty else {
            throw SlideError.corruptMetadata("TIFF file contains no readable image directories (IFDs)")
        }

        // Detect specific slide format (OME-TIFF, Aperio SVS, Hamamatsu NDPI, or generic TIFF)
        let ext = url.pathExtension.lowercased()
        let firstDesc = topIFDs[0].imageDescription ?? ""
        let omeInfo = Self.parseOMEXML(from: firstDesc)
        let isNDPI = (ext == "ndpi") || topIFDs.contains { $0.hamamatsuSourceLens != nil }
        let isSVS = !isNDPI && omeInfo == nil && ((ext == "svs") || firstDesc.localizedCaseInsensitiveContains("Aperio"))

        let format: SlideFormat
        if omeInfo != nil || url.lastPathComponent.lowercased().hasSuffix(".ome.tif") || url.lastPathComponent.lowercased().hasSuffix(".ome.tiff") {
            format = .omeTiff
        } else if isSVS {
            format = .svs
        } else if isNDPI {
            format = .ndpi
        } else {
            format = .tiff
        }

        // Organize IFDs into pyramid levels, channels, and associated images
        var levelMaps: [[Int: TIFFIFD]] = []
        var assocMap: [AssociatedImageKind: TIFFIFD] = [:]
        var channels: [SlideChannel] = []
        var isFluo = false
        var objectiveMag: Double? = nil
        var mppX: Double? = nil
        var mppY: Double? = nil
        var props: [String: String] = [:]

        props["TIFF Layout"] = isBig ? "BigTIFF (64-bit)" : "Classic TIFF (32-bit)"
        props["Directories (IFDs)"] = "\(topIFDs.count)"

        if let ome = omeInfo {
            // OME-TIFF multi-channel / pyramidal organization
            mppX = ome.physicalSizeXUm
            mppY = ome.physicalSizeYUm ?? ome.physicalSizeXUm

            let baseW = topIFDs[0].width
            let baseH = topIFDs[0].height
            let baseIFDs = topIFDs.filter { $0.width == baseW && $0.height == baseH }
            let isMultiSamplePacked = (baseIFDs.count == 1 && baseIFDs[0].samplesPerPixel >= ome.sizeC && ome.sizeC > 1)
            let isMultiChannelSeparateIFDs = (ome.sizeC > 1 && baseIFDs.count >= ome.sizeC)

            if ome.sizeC > 1 && (isMultiChannelSeparateIFDs || (isMultiSamplePacked && ome.channels.count > 1)) {
                // Distinguish fluorescence multi-channel vs brightfield 3-channel RGB OME-TIFF
                let looksBrightfieldRGB = isMultiSamplePacked && ome.sizeC == 3 &&
                    ome.channels.allSatisfy { $0.emissionNm == nil && $0.excitationNm == nil } &&
                    (topIFDs[0].photometric == 2 || topIFDs[0].photometric == 6) &&
                    topIFDs[0].bitsPerSample == 8
                isFluo = !looksBrightfieldRGB
            } else if topIFDs[0].samplesPerPixel == 1 {
                isFluo = true
            }

            if isFluo && isMultiChannelSeparateIFDs {
                let channelCount = min(ome.sizeC, baseIFDs.count)
                for c in 0..<channelCount {
                    let chMeta = c < ome.channels.count ? ome.channels[c] : nil
                    let chName = chMeta?.name.isEmpty == false ? chMeta!.name : "Channel \(c + 1)"
                    let color = chMeta?.color ?? FluorophorePalette.colorForChannel(name: chName, emissionNm: chMeta?.emissionNm, index: c)
                    channels.append(SlideChannel(
                        id: c,
                        name: chName,
                        defaultColor: color,
                        bitDepth: baseIFDs[c].bitsPerSample,
                        excitationWavelengthNm: chMeta?.excitationNm,
                        emissionWavelengthNm: chMeta?.emissionNm,
                        planeGroup: c,
                        componentIndex: 0
                    ))
                }

                // Level 0: each channel's base IFD
                var lvl0: [Int: TIFFIFD] = [:]
                for c in 0..<channelCount { lvl0[c] = baseIFDs[c] }
                levelMaps.append(lvl0)

                // SubIFD pyramid levels (Bio-Formats / modern OME-TIFF)
                let maxSubLevels = (0..<channelCount).map { baseIFDs[$0].subIFDs.count }.min() ?? 0
                if maxSubLevels > 0 {
                    for s in 0..<maxSubLevels {
                        var map: [Int: TIFFIFD] = [:]
                        for c in 0..<channelCount {
                            map[c] = baseIFDs[c].subIFDs[s]
                        }
                        levelMaps.append(map)
                    }
                } else {
                    // Classic flat OME-TIFF pyramid: group smaller IFDs by resolution
                    let smaller = topIFDs.filter { $0.width < baseW || $0.height < baseH }
                    let grouped = Dictionary(grouping: smaller) { "\($0.width)x\($0.height)" }
                    let sortedGroups = grouped.values
                        .filter { $0.count >= channelCount }
                        .sorted { ($0.first?.width ?? 0) > ($1.first?.width ?? 0) }
                    for group in sortedGroups {
                        var map: [Int: TIFFIFD] = [:]
                        for c in 0..<channelCount {
                            map[c] = group[c]
                        }
                        levelMaps.append(map)
                    }
                }
            } else {
                // Single-IFD-per-level (either multi-sample RGB/fluorescence or single grayscale channel)
                let primaryLevels = Self.extractSingleGroupPyramid(from: topIFDs)
                levelMaps = primaryLevels.map { [0: $0] }
                if isFluo {
                    let count = max(1, topIFDs[0].samplesPerPixel)
                    for c in 0..<count {
                        let chMeta = c < ome.channels.count ? ome.channels[c] : nil
                        let chName = chMeta?.name.isEmpty == false ? chMeta!.name : "Channel \(c + 1)"
                        let color = chMeta?.color ?? FluorophorePalette.colorForChannel(name: chName, emissionNm: chMeta?.emissionNm, index: c)
                        channels.append(SlideChannel(
                            id: c,
                            name: chName,
                            defaultColor: color,
                            bitDepth: topIFDs[0].bitsPerSample,
                            excitationWavelengthNm: chMeta?.excitationNm,
                            emissionWavelengthNm: chMeta?.emissionNm,
                            planeGroup: 0,
                            componentIndex: c
                        ))
                    }
                } else {
                    channels = Self.defaultRGBChannels(bitDepth: topIFDs[0].bitsPerSample)
                }
            }
        } else if isSVS {
            // Aperio SVS organization
            let aperioMeta = Self.parseAperioDescription(firstDesc)
            mppX = aperioMeta.mpp
            mppY = aperioMeta.mpp
            objectiveMag = aperioMeta.appMag
            if let mag = aperioMeta.appMag { props["AppMag"] = "\(mag)×" }
            if let mpp = aperioMeta.mpp { props["MPP"] = String(format: "%.4f µm/px", mpp) }

            var pyramidCandidates: [TIFFIFD] = []
            for (idx, ifd) in topIFDs.enumerated() {
                let descLower = (ifd.imageDescription ?? "").lowercased()
                if idx == 0 {
                    pyramidCandidates.append(ifd)
                } else if descLower.contains("label") {
                    assocMap[.label] = ifd
                } else if descLower.contains("macro") {
                    assocMap[.macro] = ifd
                } else if idx == 1 && !ifd.isTiled {
                    assocMap[.thumbnail] = ifd
                } else if ifd.isTiled {
                    pyramidCandidates.append(ifd)
                } else if assocMap[.thumbnail] == nil {
                    assocMap[.thumbnail] = ifd
                }
            }
            pyramidCandidates.sort { $0.width > $1.width }
            levelMaps = pyramidCandidates.map { [0: $0] }
            channels = Self.defaultRGBChannels(bitDepth: topIFDs[0].bitsPerSample)
        } else if isNDPI {
            // Hamamatsu NDPI organization
            var pyramidCandidates: [TIFFIFD] = []
            for ifd in topIFDs {
                if let lens = ifd.hamamatsuSourceLens {
                    if lens == -1 {
                        assocMap[.macro] = ifd
                    } else if lens == -2 {
                        assocMap[.thumbnail] = ifd
                    } else {
                        if objectiveMag == nil || lens > (objectiveMag ?? 0) {
                            objectiveMag = lens
                        }
                        pyramidCandidates.append(ifd)
                    }
                } else {
                    pyramidCandidates.append(ifd)
                }
            }
            if pyramidCandidates.isEmpty {
                pyramidCandidates = [topIFDs[0]]
            }
            pyramidCandidates.sort { $0.width > $1.width }
            levelMaps = pyramidCandidates.map { [0: $0] }
            let res = pyramidCandidates[0].mppFromTIFFResolution
            mppX = res.x
            mppY = res.y ?? res.x
            if let mag = objectiveMag { props["SourceLens"] = "\(mag)×" }
            channels = Self.defaultRGBChannels(bitDepth: pyramidCandidates[0].bitsPerSample)
        } else {
            // Generic TIFF / BigTIFF (supports both brightfield RGB pyramids & multi-page grayscale fluorescence stacks)
            let baseW = topIFDs[0].width
            let baseH = topIFDs[0].height
            let sameSizeGray = topIFDs.filter { $0.width == baseW && $0.height == baseH && $0.samplesPerPixel == 1 }

            if sameSizeGray.count > 1 && topIFDs[0].samplesPerPixel == 1 {
                // Multi-channel grayscale TIFF stack
                isFluo = true
                var lvl0: [Int: TIFFIFD] = [:]
                for (c, ifd) in sameSizeGray.enumerated() {
                    lvl0[c] = ifd
                    channels.append(SlideChannel(
                        id: c,
                        name: "Channel \(c + 1)",
                        defaultColor: FluorophorePalette.colorForChannel(name: "Channel \(c + 1)", index: c),
                        bitDepth: ifd.bitsPerSample,
                        planeGroup: c,
                        componentIndex: 0
                    ))
                }
                levelMaps.append(lvl0)
                let maxSub = sameSizeGray.map(\.subIFDs.count).min() ?? 0
                for s in 0..<maxSub {
                    var map: [Int: TIFFIFD] = [:]
                    for (c, ifd) in sameSizeGray.enumerated() {
                        map[c] = ifd.subIFDs[s]
                    }
                    levelMaps.append(map)
                }
            } else {
                let primaryLevels = Self.extractSingleGroupPyramid(from: topIFDs)
                levelMaps = primaryLevels.map { [0: $0] }
                if primaryLevels[0].samplesPerPixel == 1 {
                    isFluo = true
                    channels = [
                        SlideChannel(
                            id: 0,
                            name: "Channel 1",
                            defaultColor: SIMD3<Float>(0.95, 0.95, 0.95),
                            bitDepth: primaryLevels[0].bitsPerSample,
                            planeGroup: 0,
                            componentIndex: 0
                        )
                    ]
                } else {
                    channels = Self.defaultRGBChannels(bitDepth: primaryLevels[0].bitsPerSample)
                }
            }
            let res = topIFDs[0].mppFromTIFFResolution
            mppX = res.x
            mppY = res.y ?? res.x
        }

        guard !levelMaps.isEmpty, let baseIFD = levelMaps[0][0] else {
            throw SlideError.corruptMetadata("No pyramid image levels found in TIFF")
        }

        // Build PyramidLevel descriptors
        var levels: [PyramidLevel] = []
        let baseW = baseIFD.width
        for (idx, map) in levelMaps.enumerated() {
            guard let refIFD = map[0] ?? map.values.first else { continue }
            let ds = max(1.0, Double(baseW) / Double(max(1, refIFD.width)))
            levels.append(PyramidLevel(
                index: idx,
                width: refIFD.width,
                height: refIFD.height,
                downsample: ds,
                tileWidth: refIFD.virtualTileWidth,
                tileHeight: refIFD.virtualTileHeight,
                micronsPerPixelX: mppX.map { $0 * ds },
                micronsPerPixelY: (mppY ?? mppX).map { $0 * ds }
            ))
        }

        self.levelIFDs = levelMaps
        self.associatedIFDs = assocMap
        self.isFluorescence = isFluo

        let compressionDesc = Self.compressionName(baseIFD.compression)
        props["Compression"] = compressionDesc
        props["Bit Depth"] = "\(baseIFD.bitsPerSample)-bit"

        self.metadata = SlideMetadata(
            title: url.deletingPathExtension().lastPathComponent,
            sourceURL: url,
            format: format,
            colorMode: isFluo ? .fluorescenceMultiChannel : .brightfieldRGB,
            levels: levels,
            channels: channels,
            objectiveMagnification: objectiveMag,
            micronsPerPixelX: mppX,
            micronsPerPixelY: mppY ?? mppX,
            backgroundColor: isFluo ? SIMD3<Float>(0, 0, 0) : SIMD3<Float>(1, 1, 1),
            availableAssociatedImages: AssociatedImageKind.allCases.filter { assocMap[$0] != nil },
            properties: props
        )
    }

    // MARK: - SlideReader

    public func readTile(level: Int, col: Int, row: Int, planeGroup: Int) async throws -> DecodedTile? {
        guard level >= 0, level < levelIFDs.count,
              let ifd = levelIFDs[level][planeGroup] else {
            return nil
        }

        if ifd.isTiled {
            let tilesX = (ifd.width + ifd.tileWidth - 1) / ifd.tileWidth
            let tilesY = (ifd.height + ifd.tileHeight - 1) / ifd.tileHeight
            guard col >= 0, row >= 0, col < tilesX, row < tilesY else { return nil }
            let tileIndex = row * tilesX + col
            guard tileIndex < ifd.tileOffsets.count, tileIndex < ifd.tileByteCounts.count else { return nil }
            let offset = ifd.tileOffsets[tileIndex]
            let byteCount = Int(ifd.tileByteCounts[tileIndex])
            if byteCount == 0 {
                return nil
            }
            let raw = try file.read(offset: offset, length: byteCount)
            return try decodeBlock(raw: raw, ifd: ifd, blockWidth: ifd.tileWidth, blockHeight: ifd.tileHeight)
        } else {
            // Stripped IFD: synthesize virtual tile `(col, row)` by reading only overlapping strips
            return try readStrippedVirtualTile(ifd: ifd, col: col, row: row)
        }
    }

    public func readAssociatedImage(_ kind: AssociatedImageKind) async throws -> CGImage? {
        guard let ifd = associatedIFDs[kind] else { return nil }
        return try renderFullIFDToCGImage(ifd)
    }

    // MARK: - Block & Strip Decoding

    private func decodeBlock(raw: Data, ifd: TIFFIFD, blockWidth: Int, blockHeight: Int) throws -> DecodedTile {
        let comp = ifd.compression
        let spp = max(1, ifd.samplesPerPixel)
        let bps = ifd.bitsPerSample

        // Compressed image container codecs (JPEG, JPEG 2000)
        if comp == 7 || comp == 6 {
            let merged = ImageCodec.mergeTIFFJPEGTables(
                tables: ifd.jpegTables,
                tileData: raw,
                photometric: ifd.photometric,
                samplesPerPixel: spp
            )
            if spp == 1 {
                return try ImageCodec.decodeToGrayscale(merged)
            } else if isFluorescence {
                let (w, h, planes) = try ImageCodec.decodeToPlanarRGB8(merged)
                return .planar8(width: w, height: h, planes: planes)
            } else {
                let (w, h, rgba) = try ImageCodec.decodeToRGBA8(merged)
                return .rgba8(width: w, height: h, data: rgba)
            }
        }

        if comp == 33003 || comp == 33005 || comp == 34712 {
            if spp == 1 {
                return try ImageCodec.decodeToGrayscale(raw)
            } else {
                let (w, h, rgba) = try ImageCodec.decodeToRGBA8(raw, convertRawJ2KYCbCr: comp == 33003)
                return .rgba8(width: w, height: h, data: rgba)
            }
        }

        // Byte-stream codecs (Uncompressed, LZW, Deflate/Zlib, PackBits)
        let bytesPerSample = max(1, (bps + 7) / 8)
        let expectedBytes = blockWidth * blockHeight * spp * bytesPerSample
        var decoded: Data
        switch comp {
        case 1:
            decoded = raw
        case 5:
            decoded = try ImageCodec.decompressTIFFLZW(raw, expectedBytes: expectedBytes)
        case 8, 32946:
            decoded = try ImageCodec.decompressZlib(raw, expectedBytes: expectedBytes)
        case 32773:
            decoded = ImageCodec.decompressPackBits(raw, expectedBytes: expectedBytes)
        default:
            throw SlideError.unsupportedCompression("TIFF compression code \(comp)")
        }

        if ifd.predictor == 2 {
            ImageCodec.undoHorizontalPredictor(
                data: &decoded,
                width: blockWidth,
                height: blockHeight,
                samplesPerPixel: ifd.planarConfiguration == 2 ? 1 : spp,
                bitsPerSample: bps,
                isLittleEndian: isLittleEndian
            )
        }

        return packRawPixels(decoded, width: blockWidth, height: blockHeight, ifd: ifd)
    }

    private func packRawPixels(_ raw: Data, width: Int, height: Int, ifd: TIFFIFD) -> DecodedTile {
        let spp = max(1, ifd.samplesPerPixel)
        let bps = ifd.bitsPerSample
        let pixelCount = width * height
        let invert = (ifd.photometric == 0)

        if spp == 1 {
            if bps == 16 {
                let need = pixelCount * 2
                var out = Data(count: need)
                let availPairs = min(pixelCount, raw.count / 2)
                raw.withUnsafeBytes { sRaw in
                    out.withUnsafeMutableBytes { dRaw in
                        guard let s = sRaw.baseAddress?.assumingMemoryBound(to: UInt8.self),
                              let d = dRaw.baseAddress?.assumingMemoryBound(to: UInt16.self) else { return }
                        for i in 0..<availPairs {
                            var v: UInt16
                            if isLittleEndian {
                                v = UInt16(s[i * 2]) | (UInt16(s[i * 2 + 1]) << 8)
                            } else {
                                v = (UInt16(s[i * 2]) << 8) | UInt16(s[i * 2 + 1])
                            }
                            if invert { v = UInt16.max &- v }
                            d[i] = v.littleEndian
                        }
                    }
                }
                return .gray16(width: width, height: height, data: out)
            } else {
                var out = Data(count: pixelCount)
                let avail = min(pixelCount, raw.count)
                raw.withUnsafeBytes { sRaw in
                    out.withUnsafeMutableBytes { dRaw in
                        guard let s = sRaw.baseAddress?.assumingMemoryBound(to: UInt8.self),
                              let d = dRaw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                        if invert {
                            for i in 0..<avail { d[i] = 255 &- s[i] }
                        } else {
                            memcpy(d, s, avail)
                        }
                    }
                }
                return .gray8(width: width, height: height, data: out)
            }
        }

        // Multi-sample fluorescence
        if isFluorescence {
            if bps == 16 {
                var planes = (0..<spp).map { _ in Data(count: pixelCount * 2) }
                raw.withUnsafeBytes { sRaw in
                    guard let s = sRaw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                    let availPixels = min(pixelCount, raw.count / (spp * 2))
                    for c in 0..<spp {
                        planes[c].withUnsafeMutableBytes { dRaw in
                            guard let d = dRaw.baseAddress?.assumingMemoryBound(to: UInt16.self) else { return }
                            for i in 0..<availPixels {
                                let off = (i * spp + c) * 2
                                let v = isLittleEndian
                                    ? (UInt16(s[off]) | (UInt16(s[off + 1]) << 8))
                                    : ((UInt16(s[off]) << 8) | UInt16(s[off + 1]))
                                d[i] = v.littleEndian
                            }
                        }
                    }
                }
                return .planar16(width: width, height: height, planes: planes)
            } else {
                var planes = (0..<spp).map { _ in Data(count: pixelCount) }
                raw.withUnsafeBytes { sRaw in
                    guard let s = sRaw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                    let availPixels = min(pixelCount, raw.count / spp)
                    for c in 0..<spp {
                        planes[c].withUnsafeMutableBytes { dRaw in
                            guard let d = dRaw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                            for i in 0..<availPixels {
                                d[i] = s[i * spp + c]
                            }
                        }
                    }
                }
                return .planar8(width: width, height: height, planes: planes)
            }
        }

        // Brightfield RGB / RGBA
        var rgba = Data(count: pixelCount * 4)
        let bytesPerSample = max(1, (bps + 7) / 8)
        let availPixels = min(pixelCount, raw.count / (spp * bytesPerSample))
        raw.withUnsafeBytes { sRaw in
            rgba.withUnsafeMutableBytes { dRaw in
                guard let s = sRaw.baseAddress?.assumingMemoryBound(to: UInt8.self),
                      let d = dRaw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                for i in 0..<availPixels {
                    let dst = i * 4
                    if bps == 16 {
                        let base = i * spp * 2
                        let hiOff = isLittleEndian ? 1 : 0
                        d[dst] = s[base + hiOff]
                        d[dst + 1] = spp > 1 ? s[base + 2 + hiOff] : d[dst]
                        d[dst + 2] = spp > 2 ? s[base + 4 + hiOff] : d[dst]
                        d[dst + 3] = 255
                    } else {
                        let base = i * spp
                        d[dst] = s[base]
                        d[dst + 1] = spp > 1 ? s[base + 1] : d[dst]
                        d[dst + 2] = spp > 2 ? s[base + 2] : d[dst]
                        d[dst + 3] = spp > 3 ? s[base + 3] : 255
                    }
                }
            }
        }
        if ifd.photometric == 6 {
            ImageCodec.convertYCbCrToRGBInPlace(&rgba, pixelCount: pixelCount)
        }
        return .rgba8(width: width, height: height, data: rgba)
    }

    private func readStrippedVirtualTile(ifd: TIFFIFD, col: Int, row: Int) throws -> DecodedTile? {
        let tw = ifd.virtualTileWidth
        let th = ifd.virtualTileHeight
        let x0 = col * tw
        let y0 = row * th
        guard x0 < ifd.width, y0 < ifd.height else { return nil }

        let copyW = min(tw, ifd.width - x0)
        let copyH = min(th, ifd.height - y0)
        let rps = max(1, ifd.rowsPerStrip > 0 ? ifd.rowsPerStrip : ifd.height)

        let firstStrip = y0 / rps
        let lastStrip = min(ifd.stripOffsets.count - 1, (y0 + copyH - 1) / rps)
        guard firstStrip <= lastStrip, firstStrip < ifd.stripOffsets.count else { return nil }

        // Special fast path for single-strip full-image compressed IFDs (common in small pyramid levels / NDPI thumbnails)
        let bg = metadata.backgroundColor
        if !isFluorescence {
            var outRGBA = Data(count: tw * th * 4)
            let bgR = UInt8(clamping: Int((bg.x * 255).rounded()))
            let bgG = UInt8(clamping: Int((bg.y * 255).rounded()))
            let bgB = UInt8(clamping: Int((bg.z * 255).rounded()))
            outRGBA.withUnsafeMutableBytes { ptr in
                guard let p = ptr.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                for i in 0..<(tw * th) {
                    p[i * 4] = bgR; p[i * 4 + 1] = bgG; p[i * 4 + 2] = bgB; p[i * 4 + 3] = 255
                }
            }

            for stripIdx in firstStrip...lastStrip {
                guard stripIdx < ifd.stripOffsets.count, stripIdx < ifd.stripByteCounts.count else { continue }
                let stripY = stripIdx * rps
                let stripH = min(rps, ifd.height - stripY)
                let len = Int(ifd.stripByteCounts[stripIdx])
                if len == 0 { continue }
                let raw = try file.read(offset: ifd.stripOffsets[stripIdx], length: len)
                let decoded = try decodeBlock(raw: raw, ifd: ifd, blockWidth: ifd.width, blockHeight: stripH)
                guard case .rgba8(let sw, let sh, let sData) = decoded else { continue }

                let yStart = max(y0, stripY)
                let yEnd = min(y0 + copyH, stripY + min(stripH, sh))
                let wToCopy = min(copyW, max(0, sw - x0))
                guard yStart < yEnd, wToCopy > 0 else { continue }

                sData.withUnsafeBytes { sRaw in
                    outRGBA.withUnsafeMutableBytes { dRaw in
                        guard let s = sRaw.baseAddress?.assumingMemoryBound(to: UInt8.self),
                              let d = dRaw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                        for y in yStart..<yEnd {
                            let sy = y - stripY
                            let dy = y - y0
                            memcpy(
                                d.advanced(by: dy * tw * 4),
                                s.advanced(by: (sy * sw + x0) * 4),
                                wToCopy * 4
                            )
                        }
                    }
                }
            }
            return .rgba8(width: tw, height: th, data: outRGBA)
        } else {
            // Fluorescence grayscale 8-bit or 16-bit stripped tile
            let is16 = ifd.bitsPerSample > 8
            let elemBytes = is16 ? 2 : 1
            var outData = Data(count: tw * th * elemBytes)
            for stripIdx in firstStrip...lastStrip {
                guard stripIdx < ifd.stripOffsets.count, stripIdx < ifd.stripByteCounts.count else { continue }
                let stripY = stripIdx * rps
                let stripH = min(rps, ifd.height - stripY)
                let len = Int(ifd.stripByteCounts[stripIdx])
                if len == 0 { continue }
                let raw = try file.read(offset: ifd.stripOffsets[stripIdx], length: len)
                let decoded = try decodeBlock(raw: raw, ifd: ifd, blockWidth: ifd.width, blockHeight: stripH)
                guard let plane = decoded.channelPlane(componentIndex: 0) else { continue }
                let sw = decoded.width
                let sh = decoded.height
                let yStart = max(y0, stripY)
                let yEnd = min(y0 + copyH, stripY + min(stripH, sh))
                let wToCopy = min(copyW, max(0, sw - x0))
                guard yStart < yEnd, wToCopy > 0 else { continue }

                plane.data.withUnsafeBytes { sRaw in
                    outData.withUnsafeMutableBytes { dRaw in
                        guard let s = sRaw.baseAddress?.assumingMemoryBound(to: UInt8.self),
                              let d = dRaw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                        for y in yStart..<yEnd {
                            let sy = y - stripY
                            let dy = y - y0
                            memcpy(
                                d.advanced(by: dy * tw * elemBytes),
                                s.advanced(by: (sy * sw + x0) * elemBytes),
                                wToCopy * elemBytes
                            )
                        }
                    }
                }
            }
            return is16 ? .gray16(width: tw, height: th, data: outData) : .gray8(width: tw, height: th, data: outData)
        }
    }

    private func renderFullIFDToCGImage(_ ifd: TIFFIFD) throws -> CGImage? {
        guard ifd.width > 0, ifd.height > 0, ifd.width <= 8192, ifd.height <= 8192 else { return nil }
        if !ifd.isTiled && ifd.stripOffsets.count == 1 && (ifd.compression == 7 || ifd.compression == 6) {
            let raw = try file.read(offset: ifd.stripOffsets[0], length: Int(ifd.stripByteCounts[0]))
            let merged = ImageCodec.mergeTIFFJPEGTables(
                tables: ifd.jpegTables,
                tileData: raw,
                photometric: ifd.photometric,
                samplesPerPixel: ifd.samplesPerPixel
            )
            return ImageCodec.decodeCGImage(merged)
        }
        // Compose strips/tiles into an RGBA8 buffer
        var rgba = Data(count: ifd.width * ifd.height * 4)
        let tw = ifd.virtualTileWidth
        let th = ifd.virtualTileHeight
        let cols = (ifd.width + tw - 1) / tw
        let rows = (ifd.height + th - 1) / th

        for r in 0..<rows {
            for c in 0..<cols {
                let tile: DecodedTile?
                if ifd.isTiled {
                    let idx = r * cols + c
                    guard idx < ifd.tileOffsets.count, idx < ifd.tileByteCounts.count else { continue }
                    let len = Int(ifd.tileByteCounts[idx])
                    if len == 0 { continue }
                    let raw = try file.read(offset: ifd.tileOffsets[idx], length: len)
                    tile = try decodeBlock(raw: raw, ifd: ifd, blockWidth: ifd.tileWidth, blockHeight: ifd.tileHeight)
                } else {
                    tile = try readStrippedVirtualTile(ifd: ifd, col: c, row: r)
                }
                guard case .rgba8(let dw, let dh, let data) = tile else { continue }
                let x0 = c * tw
                let y0 = r * th
                let cw = min(dw, ifd.width - x0)
                let ch = min(dh, ifd.height - y0)
                data.withUnsafeBytes { sRaw in
                    rgba.withUnsafeMutableBytes { dRaw in
                        guard let s = sRaw.baseAddress?.assumingMemoryBound(to: UInt8.self),
                              let d = dRaw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                        for y in 0..<ch {
                            memcpy(d.advanced(by: ((y0 + y) * ifd.width + x0) * 4), s.advanced(by: y * dw * 4), cw * 4)
                        }
                    }
                }
            }
        }
        return Self.makeCGImageFromRGBA8(rgba, width: ifd.width, height: ifd.height)
    }

    // MARK: - TIFF IFD Binary Parser

    private static func parseIFDChain(
        file: RandomAccessFile,
        startOffset: UInt64,
        isLittleEndian: Bool,
        isBigTIFF: Bool,
        visited: inout Set<UInt64>
    ) throws -> [TIFFIFD] {
        var result: [TIFFIFD] = []
        var currentOffset = startOffset
        var idx = 0

        while currentOffset != 0 && idx < 4096 {
            guard visited.insert(currentOffset).inserted else { break }
            guard currentOffset < file.fileSize else { break }

            let (ifd, nextOffset) = try parseSingleIFD(
                file: file,
                offset: currentOffset,
                index: idx,
                isLittleEndian: isLittleEndian,
                isBigTIFF: isBigTIFF,
                visited: &visited
            )
            result.append(ifd)
            currentOffset = nextOffset
            idx += 1
        }
        return result
    }

    private static func parseSingleIFD(
        file: RandomAccessFile,
        offset: UInt64,
        index: Int,
        isLittleEndian: Bool,
        isBigTIFF: Bool,
        visited: inout Set<UInt64>
    ) throws -> (TIFFIFD, UInt64) {
        let countLen = isBigTIFF ? 8 : 2
        let entryLen = isBigTIFF ? 20 : 12
        let nextLen = isBigTIFF ? 8 : 4

        let countData = try file.read(offset: offset, length: countLen)
        let countSlice = BinarySlice(data: countData, isLittleEndian: isLittleEndian)
        let entryCount: Int
        if isBigTIFF {
            entryCount = Int(min(try countSlice.readUInt64(at: 0), 4096))
        } else {
            entryCount = Int(try countSlice.readUInt16(at: 0))
        }

        let tableBytes = entryCount * entryLen + nextLen
        let tableData = try file.read(offset: offset + UInt64(countLen), length: tableBytes)
        let table = BinarySlice(data: tableData, isLittleEndian: isLittleEndian)

        var width = 0
        var height = 0
        var bitsPerSample = 8
        var samplesPerPixel = 1
        var compression: UInt16 = 1
        var photometric: UInt16 = 2
        var planarConfig: UInt16 = 1
        var predictor: UInt16 = 1
        var newSubfileType: UInt32 = 0
        var imageDescription: String? = nil

        var tileWidth = 0
        var tileHeight = 0
        var tileOffsets: [UInt64] = []
        var tileByteCounts: [UInt64] = []

        var rowsPerStrip = 0
        var stripOffsets: [UInt64] = []
        var stripByteCounts: [UInt64] = []

        var jpegTables: Data? = nil
        var xRes: Double? = nil
        var yRes: Double? = nil
        var resUnit: UInt16 = 2
        var hamamatsuLens: Double? = nil
        var subIFDOffsets: [UInt64] = []

        for e in 0..<entryCount {
            let base = e * entryLen
            let tag = try table.readUInt16(at: base)
            let type = try table.readUInt16(at: base + 2)
            let count: UInt64
            let inlineBytes: Data
            if isBigTIFF {
                count = try table.readUInt64(at: base + 4)
                inlineBytes = tableData.subdata(in: (base + 12)..<(base + 20))
            } else {
                count = UInt64(try table.readUInt32(at: base + 4))
                inlineBytes = tableData.subdata(in: (base + 8)..<(base + 12))
            }

            let elemSize = tiffTypeByteSize(type)
            guard elemSize > 0, count > 0, count <= 10_000_000 else { continue }
            let totalBytes = count * UInt64(elemSize)
            let inlineLimit: UInt64 = isBigTIFF ? 8 : 4

            func loadRawValueData() throws -> Data {
                if totalBytes <= inlineLimit {
                    return inlineBytes.prefix(Int(totalBytes))
                } else {
                    let s = BinarySlice(data: inlineBytes, isLittleEndian: isLittleEndian)
                    let valOffset = isBigTIFF ? try s.readUInt64(at: 0) : UInt64(try s.readUInt32(at: 0))
                    return try file.read(offset: valOffset, length: Int(totalBytes))
                }
            }

            func readUIntArray() throws -> [UInt64] {
                let raw = try loadRawValueData()
                let s = BinarySlice(data: raw, isLittleEndian: isLittleEndian)
                var out: [UInt64] = []
                out.reserveCapacity(Int(count))
                for i in 0..<Int(count) {
                    let off = i * elemSize
                    switch type {
                    case 1, 7: out.append(UInt64(try s.readUInt8(at: off)))
                    case 3: out.append(UInt64(try s.readUInt16(at: off)))
                    case 4, 13: out.append(UInt64(try s.readUInt32(at: off)))
                    case 16, 18: out.append(try s.readUInt64(at: off))
                    case 8: out.append(UInt64(max(0, Int(try s.readInt16(at: off)))))
                    case 9: out.append(UInt64(max(0, Int(try s.readInt32(at: off)))))
                    case 17: out.append(UInt64(max(0, try s.readInt64(at: off))))
                    default: break
                    }
                }
                return out
            }

            func readFirstDouble() throws -> Double? {
                let raw = try loadRawValueData()
                let s = BinarySlice(data: raw, isLittleEndian: isLittleEndian)
                switch type {
                case 5: // RATIONAL
                    let num = Double(try s.readUInt32(at: 0))
                    let den = Double(try s.readUInt32(at: 4))
                    return den != 0 ? num / den : nil
                case 10: // SRATIONAL
                    let num = Double(try s.readInt32(at: 0))
                    let den = Double(try s.readInt32(at: 4))
                    return den != 0 ? num / den : nil
                case 11: // FLOAT
                    return Double(try s.readFloat32(at: 0))
                case 12: // DOUBLE
                    return try s.readFloat64(at: 0)
                case 3:
                    return Double(try s.readUInt16(at: 0))
                case 4:
                    return Double(try s.readUInt32(at: 0))
                case 9:
                    return Double(try s.readInt32(at: 0))
                default:
                    return nil
                }
            }

            switch tag {
            case 254:
                if let v = try readUIntArray().first { newSubfileType = UInt32(clamping: v) }
            case 256:
                if let v = try readUIntArray().first { width = Int(v) }
            case 257:
                if let v = try readUIntArray().first { height = Int(v) }
            case 258:
                if let v = try readUIntArray().first { bitsPerSample = Int(v) }
            case 259:
                if let v = try readUIntArray().first { compression = UInt16(clamping: v) }
            case 262:
                if let v = try readUIntArray().first { photometric = UInt16(clamping: v) }
            case 270:
                if totalBytes <= 16 * 1024 * 1024 {
                    let raw = try loadRawValueData()
                    let trimmed = raw.prefix { $0 != 0 }
                    imageDescription = String(data: trimmed, encoding: .utf8) ?? String(data: trimmed, encoding: .isoLatin1)
                }
            case 273:
                stripOffsets = try readUIntArray()
            case 277:
                if let v = try readUIntArray().first { samplesPerPixel = Int(v) }
            case 278:
                if let v = try readUIntArray().first { rowsPerStrip = Int(v) }
            case 279:
                stripByteCounts = try readUIntArray()
            case 282:
                xRes = try readFirstDouble()
            case 283:
                yRes = try readFirstDouble()
            case 284:
                if let v = try readUIntArray().first { planarConfig = UInt16(clamping: v) }
            case 296:
                if let v = try readUIntArray().first { resUnit = UInt16(clamping: v) }
            case 317:
                if let v = try readUIntArray().first { predictor = UInt16(clamping: v) }
            case 322:
                if let v = try readUIntArray().first { tileWidth = Int(v) }
            case 323:
                if let v = try readUIntArray().first { tileHeight = Int(v) }
            case 324:
                tileOffsets = try readUIntArray()
            case 325:
                tileByteCounts = try readUIntArray()
            case 330:
                subIFDOffsets = try readUIntArray()
            case 347:
                if totalBytes <= 1024 * 1024 {
                    jpegTables = try loadRawValueData()
                }
            case 65421:
                hamamatsuLens = try readFirstDouble()
            default:
                break
            }
        }

        let nextOffPos = entryCount * entryLen
        let nextOffset: UInt64
        if isBigTIFF {
            nextOffset = try table.readUInt64(at: nextOffPos)
        } else {
            nextOffset = UInt64(try table.readUInt32(at: nextOffPos))
        }

        // Recursively parse SubIFDs if present
        var parsedSubIFDs: [TIFFIFD] = []
        for subOff in subIFDOffsets {
            let chain = try parseIFDChain(
                file: file,
                startOffset: subOff,
                isLittleEndian: isLittleEndian,
                isBigTIFF: isBigTIFF,
                visited: &visited
            )
            parsedSubIFDs.append(contentsOf: chain)
        }

        let ifd = TIFFIFD(
            index: index,
            offset: offset,
            width: width,
            height: height,
            bitsPerSample: bitsPerSample,
            samplesPerPixel: samplesPerPixel,
            compression: compression,
            photometric: photometric,
            planarConfiguration: planarConfig,
            predictor: predictor,
            newSubfileType: newSubfileType,
            imageDescription: imageDescription,
            tileWidth: tileWidth,
            tileHeight: tileHeight,
            tileOffsets: tileOffsets,
            tileByteCounts: tileByteCounts,
            rowsPerStrip: rowsPerStrip,
            stripOffsets: stripOffsets,
            stripByteCounts: stripByteCounts,
            jpegTables: jpegTables,
            xResolution: xRes,
            yResolution: yRes,
            resolutionUnit: resUnit,
            hamamatsuSourceLens: hamamatsuLens,
            subIFDs: parsedSubIFDs
        )
        return (ifd, nextOffset)
    }

    private static func tiffTypeByteSize(_ type: UInt16) -> Int {
        switch type {
        case 1, 2, 6, 7: return 1
        case 3, 8: return 2
        case 4, 9, 11, 13: return 4
        case 5, 10, 12, 16, 17, 18: return 8
        default: return 0
        }
    }

    // MARK: - Metadata Helpers (Aperio SVS, OME-XML, Pyramid)

    private static func extractSingleGroupPyramid(from topIFDs: [TIFFIFD]) -> [TIFFIFD] {
        guard let base = topIFDs.first else { return [] }
        if !base.subIFDs.isEmpty {
            return ([base] + base.subIFDs).sorted { $0.width > $1.width }
        }
        let baseAspect = Double(base.width) / Double(max(1, base.height))
        var levels: [TIFFIFD] = [base]
        for ifd in topIFDs.dropFirst() {
            guard ifd.width > 0, ifd.height > 0 else { continue }
            let aspect = Double(ifd.width) / Double(ifd.height)
            // Keep pyramid layers whose aspect ratio matches the base slide closely
            if abs(aspect - baseAspect) / max(baseAspect, 0.01) < 0.08 && ifd.width < base.width {
                levels.append(ifd)
            }
        }
        levels.sort { $0.width > $1.width }
        // Deduplicate same width
        var dedup: [TIFFIFD] = []
        var seenW = Set<Int>()
        for l in levels {
            if seenW.insert(l.width).inserted { dedup.append(l) }
        }
        return dedup
    }

    private static func parseAperioDescription(_ desc: String) -> (mpp: Double?, appMag: Double?) {
        var mpp: Double?
        var appMag: Double?
        for token in desc.components(separatedBy: CharacterSet(charactersIn: "|;\n\r")) {
            let trimmed = token.trimmingCharacters(in: .whitespaces)
            guard let eq = trimmed.firstIndex(of: "=") else { continue }
            let key = trimmed[..<eq].trimmingCharacters(in: .whitespaces).lowercased()
            let val = trimmed[trimmed.index(after: eq)...].trimmingCharacters(in: .whitespaces)
            if key == "mpp", let v = Double(val), v > 0 {
                mpp = v
            } else if key == "appmag", let v = Double(val), v > 0 {
                appMag = v
            }
        }
        return (mpp, appMag)
    }

    private static func parseOMEXML(from desc: String) -> OMEXMLInfo? {
        guard desc.contains("<OME") || desc.contains(":OME") else { return nil }
        guard let data = desc.data(using: .utf8) else { return nil }

        final class Delegate: NSObject, XMLParserDelegate {
            var sizeX = 0
            var sizeY = 0
            var sizeC = 1
            var sizeZ = 1
            var sizeT = 1
            var physX: Double?
            var physY: Double?
            var channels: [OMEXMLInfo.Channel] = []
            var inFirstImage = false
            var finishedFirstImage = false

            func parser(
                _ parser: XMLParser,
                didStartElement elementName: String,
                namespaceURI: String?,
                qualifiedName qName: String?,
                attributes attributeDict: [String: String]
            ) {
                let local = elementName.components(separatedBy: ":").last ?? elementName
                if local == "Image" {
                    if !finishedFirstImage {
                        inFirstImage = true
                    }
                } else if local == "Pixels" && (inFirstImage || !finishedFirstImage) {
                    sizeX = Int(attributeDict["SizeX"] ?? "") ?? sizeX
                    sizeY = Int(attributeDict["SizeY"] ?? "") ?? sizeY
                    sizeC = Int(attributeDict["SizeC"] ?? "") ?? sizeC
                    sizeZ = Int(attributeDict["SizeZ"] ?? "") ?? sizeZ
                    sizeT = Int(attributeDict["SizeT"] ?? "") ?? sizeT
                    if let px = Double(attributeDict["PhysicalSizeX"] ?? "") {
                        physX = convertUnitToMicrons(px, unit: attributeDict["PhysicalSizeXUnit"])
                    }
                    if let py = Double(attributeDict["PhysicalSizeY"] ?? "") {
                        physY = convertUnitToMicrons(py, unit: attributeDict["PhysicalSizeYUnit"])
                    }
                } else if local == "Channel" && (inFirstImage || !finishedFirstImage) {
                    let name = attributeDict["Name"] ?? ""
                    let ex = Double(attributeDict["ExcitationWavelength"] ?? "")
                    let em = Double(attributeDict["EmissionWavelength"] ?? "")
                    var color: SIMD3<Float>? = nil
                    if let colorStr = attributeDict["Color"], let signed = Int64(colorStr) {
                        let u = UInt32(truncatingIfNeeded: signed)
                        let r = Float((u >> 24) & 0xFF) / 255.0
                        let g = Float((u >> 16) & 0xFF) / 255.0
                        let b = Float((u >> 8) & 0xFF) / 255.0
                        if r + g + b > 0.01 {
                            color = SIMD3<Float>(r, g, b)
                        }
                    }
                    channels.append(OMEXMLInfo.Channel(name: name, color: color, excitationNm: ex, emissionNm: em))
                }
            }

            func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
                let local = elementName.components(separatedBy: ":").last ?? elementName
                if local == "Image" && inFirstImage {
                    inFirstImage = false
                    finishedFirstImage = true
                }
            }

            private func convertUnitToMicrons(_ value: Double, unit: String?) -> Double {
                switch (unit ?? "µm").lowercased() {
                case "nm": return value / 1000.0
                case "mm": return value * 1000.0
                case "cm": return value * 10_000.0
                case "m": return value * 1_000_000.0
                default: return value // µm / um
                }
            }
        }

        let delegate = Delegate()
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        guard parser.parse(), delegate.sizeX > 0, delegate.sizeY > 0 else { return nil }
        return OMEXMLInfo(
            sizeX: delegate.sizeX,
            sizeY: delegate.sizeY,
            sizeC: max(1, delegate.sizeC),
            sizeZ: max(1, delegate.sizeZ),
            sizeT: max(1, delegate.sizeT),
            physicalSizeXUm: delegate.physX,
            physicalSizeYUm: delegate.physY,
            channels: delegate.channels
        )
    }

    private static func defaultRGBChannels(bitDepth: Int) -> [SlideChannel] {
        [
            SlideChannel(id: 0, name: "Red", defaultColor: SIMD3<Float>(1, 0, 0), bitDepth: bitDepth, planeGroup: 0, componentIndex: 0),
            SlideChannel(id: 1, name: "Green", defaultColor: SIMD3<Float>(0, 1, 0), bitDepth: bitDepth, planeGroup: 0, componentIndex: 1),
            SlideChannel(id: 2, name: "Blue", defaultColor: SIMD3<Float>(0, 0, 1), bitDepth: bitDepth, planeGroup: 0, componentIndex: 2)
        ]
    }

    private static func compressionName(_ code: UInt16) -> String {
        switch code {
        case 1: return "Uncompressed"
        case 5: return "LZW"
        case 6, 7: return "JPEG"
        case 8, 32946: return "Deflate (Zlib)"
        case 32773: return "PackBits"
        case 33003: return "JPEG 2000 (YCbCr)"
        case 33005: return "JPEG 2000 (RGB)"
        case 34712: return "JPEG 2000"
        default: return "Code \(code)"
        }
    }

    private static func makeCGImageFromRGBA8(_ data: Data, width: Int, height: Int) -> CGImage? {
        guard let provider = CGDataProvider(data: data as CFData) else { return nil }
        return CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.noneSkipLast.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        )
    }
}
