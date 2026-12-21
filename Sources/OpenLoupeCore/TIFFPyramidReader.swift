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
    private let stripCache = StripDecodeCache()
    private let jpegRestartCache = JPEGRestartIndexCache()

    private struct StripKey: Hashable, Sendable {
        let ifdOffset: UInt64
        let stripIndex: Int
    }

    /// Single-flight coalesced LRU cache for decoded TIFF strips so adjacent virtual tiles
    /// share a single decode instead of re-decoding the same strip concurrently.
    private actor StripDecodeCache {
        private struct Entry {
            let tile: DecodedTile
            let cost: Int
            var stamp: UInt64
        }

        private let maxBytes: Int
        private var currentBytes: Int = 0
        private var tick: UInt64 = 0
        private var entries: [StripKey: Entry] = [:]
        private var inFlight: [StripKey: Task<DecodedTile, Error>] = [:]

        init(maxBytes: Int = 192 * 1024 * 1024) {
            self.maxBytes = maxBytes
        }

        func decodeOnce(
            key: StripKey,
            loader: @Sendable @escaping () throws -> DecodedTile
        ) async throws -> DecodedTile {
            if var hit = entries[key] {
                tick &+= 1
                hit.stamp = tick
                entries[key] = hit
                return hit.tile
            }
            if let existing = inFlight[key] {
                return try await existing.value
            }

            let task = Task.detached(priority: .userInitiated) {
                try loader()
            }
            inFlight[key] = task
            do {
                let decoded = try await task.value
                inFlight.removeValue(forKey: key)
                let cost = max(1, decoded.estimatedByteCost)
                if cost <= 96 * 1024 * 1024 {
                    if let old = entries.removeValue(forKey: key) {
                        currentBytes -= old.cost
                    }
                    tick &+= 1
                    entries[key] = Entry(tile: decoded, cost: cost, stamp: tick)
                    currentBytes += cost
                    if currentBytes > maxBytes {
                        let sorted = entries.sorted { $0.value.stamp < $1.value.stamp }.map(\.key)
                        let target = Int(Double(maxBytes) * 0.75)
                        for oldKey in sorted {
                            if currentBytes <= target { break }
                            if let removed = entries.removeValue(forKey: oldKey) {
                                currentBytes -= removed.cost
                            }
                        }
                    }
                }
                return decoded
            } catch {
                inFlight.removeValue(forKey: key)
                throw error
            }
        }
    }

    private struct JPEGRestartIndex: Sendable {
        let stripOffset: UInt64
        let stripLength: UInt64
        let imageWidth: Int
        let stripHeight: Int
        let mergedHeaderBytes: Data
        let sofOffset: Int
        let driOffset: Int?
        let mcuWidth: Int
        let mcuHeight: Int
        let mcusPerRow: Int
        let mcuRows: Int
        let restartInterval: Int
        /// Strip-relative byte start offsets for each restart interval plus trailing `stripLength` sentinel.
        let intervalStarts: [UInt64]

        func synthesizeMiniJPEG(width: Int, height: Int, entropySlice: Data) -> Data {
            var header = mergedHeaderBytes
            let w16 = UInt16(clamping: width)
            let h16 = UInt16(clamping: height)
            if sofOffset + 9 <= header.count {
                header[sofOffset + 5] = UInt8((h16 >> 8) & 0xFF)
                header[sofOffset + 6] = UInt8(h16 & 0xFF)
                header[sofOffset + 7] = UInt8((w16 >> 8) & 0xFF)
                header[sofOffset + 8] = UInt8(w16 & 0xFF)
            }
            if let driOffset, driOffset + 6 <= header.count {
                header[driOffset + 4] = 0
                header[driOffset + 5] = 0
            }

            // Trim any leading/trailing RSTm (FF D0..D7) or trailing EOI (FF D9) markers from the slice.
            var start = entropySlice.startIndex
            var end = entropySlice.endIndex
            if end - start >= 2 && entropySlice[start] == 0xFF &&
                entropySlice[start + 1] >= 0xD0 && entropySlice[start + 1] <= 0xD7 {
                start += 2
            }
            while end - start >= 2 && entropySlice[end - 2] == 0xFF &&
                    ((entropySlice[end - 1] >= 0xD0 && entropySlice[end - 1] <= 0xD7) || entropySlice[end - 1] == 0xD9) {
                end -= 2
            }

            var out = Data()
            out.reserveCapacity(header.count + (end - start) + 2)
            out.append(header)
            out.append(entropySlice[start..<end])
            out.append(contentsOf: [0xFF, 0xD9])
            return out
        }
    }

    private actor JPEGRestartIndexCache {
        private var cache: [StripKey: JPEGRestartIndex?] = [:]

        func getOrBuild(
            key: StripKey,
            builder: @Sendable @escaping () throws -> JPEGRestartIndex?
        ) async throws -> JPEGRestartIndex? {
            if let existing = cache[key] {
                return existing
            }
            let built = try await Task.detached(priority: .userInitiated) {
                try builder()
            }.value
            cache[key] = built
            return built
        }
    }

    // MARK: - Internal TIFF Structures

    private struct TIFFIFD: Sendable {
        let index: Int
        let offset: UInt64
        let width: Int
        let height: Int
        let bitsPerSample: Int
        let hasUniformUnsignedSamples: Bool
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
        let ndpiFormatFlag: Bool
        let mcuStarts: [UInt64]

        // SubIFDs
        let subIFDs: [TIFFIFD]

        var isTiled: Bool {
            tileWidth > 0 && tileHeight > 0 && !tileOffsets.isEmpty
        }

        var usesByteStreamCodec: Bool {
            [1, 5, 8, 32946, 32773].contains(compression)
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
            let samplesPerPixel: Int
            let color: SIMD3<Float>?
            let excitationNm: Double?
            let emissionNm: Double?
        }

        let sizeX: Int
        let sizeY: Int
        let sizeC: Int
        let sizeZ: Int
        let sizeT: Int
        let dimensionOrder: String
        let hasExplicitTiffData: Bool
        let hasExternalUUID: Bool
        let hasInvalidExplicitTiffData: Bool
        let imageCount: Int
        let explicitChannelIFDs: [Int: Int]
        let explicitAllFirstImageIFDs: Set<Int>
        let otherImageIFDs: Set<Int>
        let physicalSizeXUm: Double?
        let physicalSizeYUm: Double?
        let channels: [Channel]

        /// Stride between consecutive channels at `Z=0, T=0` based on OME `DimensionOrder`.
        var channelStride: Int {
            let order = dimensionOrder.uppercased()
            let suffix = order.hasPrefix("XY") ? String(order.dropFirst(2)) : order
            var stride = 1
            for ch in suffix {
                if ch == "C" { return max(1, stride) }
                if ch == "Z" { stride *= max(1, sizeZ) }
                else if ch == "T" { stride *= max(1, sizeT) }
            }
            return 1
        }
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
        var firstIFDOffset: UInt64
        if magic == 42 {
            isBig = false
            firstIFDOffset = UInt64(try hdr.readUInt32(at: 4))
            // Hamamatsu NDPI >4 GB extension stores high 32 bits of the first IFD offset at bytes 8..11
            if file.fileSize > UInt64(UInt32.max) && headerData.count >= 12 {
                let hiFirst = UInt64(try hdr.readUInt32(at: 8))
                let cand = firstIFDOffset | (hiFirst << 32)
                if cand >= 12 && cand + 16 <= file.fileSize {
                    firstIFDOffset = cand
                }
            }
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
        let ext = url.pathExtension.lowercased()
        let allowNDPI64 = !isBig && file.fileSize > UInt64(UInt32.max)
        var visited = Set<UInt64>()
        var totalParsedIFDs = 0
        let topIFDs = try Self.parseIFDChain(
            file: file,
            startOffset: firstIFDOffset,
            isLittleEndian: isLE,
            isBigTIFF: isBig,
            allowNDPI64: allowNDPI64,
            visited: &visited,
            depth: 0,
            totalParsedIFDs: &totalParsedIFDs
        )
        guard !topIFDs.isEmpty else {
            throw SlideError.corruptMetadata("TIFF file contains no readable image directories (IFDs)")
        }

        // Detect specific slide format (OME-TIFF, Aperio SVS, Hamamatsu NDPI, or generic TIFF)
        let firstDesc = topIFDs[0].imageDescription ?? ""
        let omeInfo = try Self.parseOMEXML(from: firstDesc, topIFDCount: topIFDs.count, filename: url.lastPathComponent)
        let isNDPI = (ext == "ndpi") || topIFDs.contains { $0.hamamatsuSourceLens != nil || $0.ndpiFormatFlag }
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
            if ome.hasExternalUUID {
                throw SlideError.unsupportedFormat("Multi-file OME-TIFF with external UUID references is not supported.")
            }
            if ome.hasInvalidExplicitTiffData {
                throw SlideError.corruptMetadata("OME-TIFF TiffData contains invalid, out-of-range, or conflicting IFD mappings.")
            }

            mppX = ome.physicalSizeXUm
            mppY = ome.physicalSizeYUm ?? ome.physicalSizeXUm

            // Determine the real primary base IFD for Image 0 (do not assume topIFDs[0] when TiffData points elsewhere).
            let primaryBaseIFDIndex: Int
            if ome.hasExplicitTiffData {
                if let c0 = ome.explicitChannelIFDs[0], c0 >= 0, c0 < topIFDs.count {
                    primaryBaseIFDIndex = c0
                } else if let minExplicit = ome.explicitChannelIFDs.values.min(), minExplicit >= 0, minExplicit < topIFDs.count {
                    primaryBaseIFDIndex = minExplicit
                } else if let anyFirst = ome.explicitAllFirstImageIFDs.min(), anyFirst >= 0, anyFirst < topIFDs.count {
                    primaryBaseIFDIndex = anyFirst
                } else {
                    throw SlideError.corruptMetadata("OME-TIFF Image 0 TiffData does not map any valid IFD in this file.")
                }
            } else {
                primaryBaseIFDIndex = 0
            }

            let primaryIFD = topIFDs[primaryBaseIFDIndex]
            let baseW = primaryIFD.width
            let baseH = primaryIFD.height
            let baseAspect = Double(baseW) / Double(max(1, baseH))

            let candidateTopIFDs: [(index: Int, ifd: TIFFIFD)] = topIFDs.enumerated().compactMap { idx, ifd in
                if ome.imageCount > 1 && ome.otherImageIFDs.contains(idx) {
                    return nil
                }
                return (idx, ifd)
            }
            let baseIFDs = candidateTopIFDs.map(\.ifd).filter { $0.width == baseW && $0.height == baseH }
            let isMultiSamplePacked = (primaryIFD.samplesPerPixel >= ome.sizeC && ome.sizeC > 1)
                && (!ome.hasExplicitTiffData || ome.explicitChannelIFDs.values.count <= 1 || Set(ome.explicitChannelIFDs.values).count == 1)
            let isMultiChannelSeparateIFDs = (ome.sizeC > 1 && !isMultiSamplePacked && (ome.hasExplicitTiffData ? !ome.explicitChannelIFDs.isEmpty : baseIFDs.count >= ome.sizeC))

            if ome.sizeC > 1 && (isMultiChannelSeparateIFDs || (isMultiSamplePacked && ome.channels.count > 1)) {
                // Distinguish fluorescence multi-channel vs brightfield 3-channel RGB OME-TIFF
                let looksBrightfieldRGB = isMultiSamplePacked && ome.sizeC == 3 &&
                    ome.channels.allSatisfy { $0.emissionNm == nil && $0.excitationNm == nil } &&
                    (primaryIFD.photometric == 2 || primaryIFD.photometric == 6) &&
                    primaryIFD.bitsPerSample == 8
                isFluo = !looksBrightfieldRGB
            } else if primaryIFD.samplesPerPixel == 1 {
                isFluo = true
            }

            if isFluo && isMultiChannelSeparateIFDs {
                let channelCount = ome.hasExplicitTiffData ? ome.sizeC : min(ome.sizeC, baseIFDs.count)
                if ome.hasExplicitTiffData {
                    guard ome.explicitChannelIFDs.count == channelCount,
                          Set(ome.explicitChannelIFDs.values).count == channelCount else {
                        throw SlideError.corruptMetadata("OME-TIFF requires a distinct Z=0, T=0 image plane for each separate channel.")
                    }
                }
                let rawStride = ome.channelStride
                let effectiveStride = (baseIFDs.count >= (channelCount - 1) * rawStride + 1) ? rawStride : 1

                var selectedBaseIFDs: [TIFFIFD] = []
                selectedBaseIFDs.reserveCapacity(channelCount)
                for c in 0..<channelCount {
                    if ome.hasExplicitTiffData {
                        guard let explicitIdx = ome.explicitChannelIFDs[c],
                              explicitIdx >= 0, explicitIdx < topIFDs.count else {
                            throw SlideError.corruptMetadata("OME-TIFF explicit TiffData is missing a valid Z=0, T=0 IFD mapping for channel \(c).")
                        }
                        let mappedIFD = topIFDs[explicitIdx]
                        guard mappedIFD.width == baseW && mappedIFD.height == baseH else {
                            throw SlideError.corruptMetadata("OME-TIFF explicit TiffData channel \(c) IFD dimensions (\(mappedIFD.width)×\(mappedIFD.height)) do not match base Image 0 (\(baseW)×\(baseH)).")
                        }
                        selectedBaseIFDs.append(mappedIFD)
                    } else {
                        let idx = min(baseIFDs.count - 1, c * effectiveStride)
                        selectedBaseIFDs.append(baseIFDs[idx])
                    }
                }

                for c in 0..<channelCount {
                    let chMeta = c < ome.channels.count ? ome.channels[c] : nil
                    let chName = chMeta?.name.isEmpty == false ? chMeta!.name : "Channel \(c + 1)"
                    let color = chMeta?.color ?? FluorophorePalette.colorForChannel(name: chName, emissionNm: chMeta?.emissionNm, index: c)
                    channels.append(SlideChannel(
                        id: c,
                        name: chName,
                        defaultColor: color,
                        bitDepth: selectedBaseIFDs[c].bitsPerSample,
                        excitationWavelengthNm: chMeta?.excitationNm,
                        emissionWavelengthNm: chMeta?.emissionNm,
                        planeGroup: c,
                        componentIndex: 0
                    ))
                }

                // Level 0: each channel's base IFD (at Z=0, T=0 per DimensionOrder / TiffData)
                var lvl0: [Int: TIFFIFD] = [:]
                for c in 0..<channelCount { lvl0[c] = selectedBaseIFDs[c] }
                levelMaps.append(lvl0)

                // SubIFD pyramid levels (Bio-Formats / modern OME-TIFF)
                let maxSubLevels = (0..<channelCount).map { selectedBaseIFDs[$0].subIFDs.count }.min() ?? 0
                if maxSubLevels > 0 {
                    for s in 0..<maxSubLevels {
                        var map: [Int: TIFFIFD] = [:]
                        for c in 0..<channelCount {
                            map[c] = selectedBaseIFDs[c].subIFDs[s]
                        }
                        levelMaps.append(map)
                    }
                } else if ome.imageCount <= 1 {
                    // Classic single-Image flat OME-TIFF pyramid: group smaller IFDs matching base aspect ratio.
                    // Never infer cross-IFD pyramids when multiple <Image> elements exist (prevents cross-sample leakage).
                    let smaller = topIFDs.filter { ifd in
                        guard ifd.width > 0, ifd.height > 0, (ifd.width < baseW || ifd.height < baseH) else { return false }
                        let aspect = Double(ifd.width) / Double(ifd.height)
                        return abs(aspect - baseAspect) / max(baseAspect, 0.01) < 0.08
                    }
                    let grouped = Dictionary(grouping: smaller) { "\($0.width)x\($0.height)" }
                    let sortedGroups = grouped.values
                        .filter { $0.count >= channelCount }
                        .sorted { ($0.first?.width ?? 0) > ($1.first?.width ?? 0) }
                    for group in sortedGroups {
                        let grpStride = (group.count >= (channelCount - 1) * rawStride + 1) ? rawStride : 1
                        var map: [Int: TIFFIFD] = [:]
                        for c in 0..<channelCount {
                            map[c] = group[min(group.count - 1, c * grpStride)]
                        }
                        levelMaps.append(map)
                    }
                }
            } else {
                // Single-IFD-per-level (either multi-sample RGB/fluorescence or single grayscale channel)
                let primaryLevels: [TIFFIFD]
                if !primaryIFD.subIFDs.isEmpty {
                    primaryLevels = ([primaryIFD] + primaryIFD.subIFDs).sorted { $0.width > $1.width }
                } else if ome.imageCount > 1 {
                    // Multi-Image OME-TIFF without SubIFDs: never pull unrelated <Image> IFDs into Image 0's pyramid.
                    primaryLevels = [primaryIFD]
                } else {
                    primaryLevels = Self.extractSingleGroupPyramid(from: topIFDs, baseIndex: primaryBaseIFDIndex)
                }
                levelMaps = primaryLevels.map { [0: $0] }
                if isFluo {
                    let count = max(1, primaryIFD.samplesPerPixel)
                    for c in 0..<count {
                        let chMeta = c < ome.channels.count ? ome.channels[c] : nil
                        let chName = chMeta?.name.isEmpty == false ? chMeta!.name : "Channel \(c + 1)"
                        let color = chMeta?.color ?? FluorophorePalette.colorForChannel(name: chName, emissionNm: chMeta?.emissionNm, index: c)
                        channels.append(SlideChannel(
                            id: c,
                            name: chName,
                            defaultColor: color,
                            bitDepth: primaryIFD.bitsPerSample,
                            excitationWavelengthNm: chMeta?.excitationNm,
                            emissionWavelengthNm: chMeta?.emissionNm,
                            planeGroup: 0,
                            componentIndex: c
                        ))
                    }
                } else {
                    channels = Self.defaultRGBChannels(bitDepth: primaryIFD.bitsPerSample)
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
            // Only the byte-stream path unpacks samples directly. Container codecs
            // decode their own bit depths. Unrelated label/preview IFDs are not slide planes.
            for ifd in map.values where ifd.usesByteStreamCodec {
                guard ifd.hasUniformUnsignedSamples, ifd.bitsPerSample == 8 || ifd.bitsPerSample == 16 else {
                    throw SlideError.unsupportedFormat(OpenLoupeLocalization.string(
                        "TIFF pixel data must use unsigned 8-bit or 16-bit samples."
                    ))
                }
            }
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
            let baseIndex = row * tilesX + col

            if ifd.planarConfiguration == 2 && ifd.samplesPerPixel > 1 {
                let spp = ifd.samplesPerPixel
                let tilesPerPlane = try Self.checkedProduct([tilesX, tilesY], maxValue: 100_000_000)
                var planes: [Data] = []
                planes.reserveCapacity(spp)
                var hasAnyData = false
                let planeByteLen = try Self.checkedProduct([ifd.tileWidth, ifd.tileHeight, ifd.bitsPerSample > 8 ? 2 : 1], maxValue: Self.maxDecodedBlockBytes)
                for c in 0..<spp {
                    let tileIndex = c * tilesPerPlane + baseIndex
                    guard tileIndex < ifd.tileOffsets.count, tileIndex < ifd.tileByteCounts.count else {
                        planes.append(Data(count: planeByteLen))
                        continue
                    }
                    let byteCount = try Self.checkedByteCount(ifd.tileByteCounts[tileIndex])
                    if byteCount == 0 {
                        planes.append(Data(count: planeByteLen))
                        continue
                    }
                    hasAnyData = true
                    let raw = try file.read(offset: ifd.tileOffsets[tileIndex], length: byteCount)
                    planes.append(try decodeSinglePlaneBlock(raw: raw, ifd: ifd, blockWidth: ifd.tileWidth, blockHeight: ifd.tileHeight))
                }
                guard hasAnyData else { return nil }
                return combinePlanarSamplePlanes(planes, width: ifd.tileWidth, height: ifd.tileHeight, ifd: ifd)
            }

            guard baseIndex < ifd.tileOffsets.count, baseIndex < ifd.tileByteCounts.count else { return nil }
            let offset = ifd.tileOffsets[baseIndex]
            let byteCount = try Self.checkedByteCount(ifd.tileByteCounts[baseIndex])
            if byteCount == 0 {
                return nil
            }
            let raw = try file.read(offset: offset, length: byteCount)
            return try decodeBlock(raw: raw, ifd: ifd, blockWidth: ifd.tileWidth, blockHeight: ifd.tileHeight)
        } else {
            // Stripped IFD: synthesize virtual tile `(col, row)` using coalesced strip cache or NDPI restart slicing
            return try await readStrippedVirtualTile(ifd: ifd, col: col, row: row)
        }
    }

    public func readAssociatedImage(_ kind: AssociatedImageKind) async throws -> CGImage? {
        guard let ifd = associatedIFDs[kind] else { return nil }
        return try await renderFullIFDToCGImage(ifd)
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
            let isJ2KYCbCr = (comp == 33003) || (ifd.photometric == 6)
            let wrapped = ImageCodec.wrapRawJ2KInJP2(raw, isYCbCr: isJ2KYCbCr)
            if spp == 1 {
                return try ImageCodec.decodeToGrayscale(wrapped)
            } else if isFluorescence {
                let (w, h, planes) = try ImageCodec.decodeToPlanarRGB8(wrapped)
                return .planar8(width: w, height: h, planes: planes)
            } else {
                let (w, h, rgba) = try ImageCodec.decodeToRGBA8(wrapped, convertRawJ2KYCbCr: false)
                return .rgba8(width: w, height: h, data: rgba)
            }
        }

        // Byte-stream codecs (Uncompressed, LZW, Deflate/Zlib, PackBits)
        let bytesPerSample = max(1, (bps + 7) / 8)
        let expectedBytes = try Self.checkedProduct([blockWidth, blockHeight, spp, bytesPerSample], maxValue: Self.maxDecodedBlockBytes)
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

    /// Decodes a single sample plane (used for `PlanarConfiguration == 2` tiled or stripped TIFFs)
    /// into normalized 8-bit or little-endian 16-bit grayscale intensity bytes.
    private func decodeSinglePlaneBlock(raw: Data, ifd: TIFFIFD, blockWidth: Int, blockHeight: Int) throws -> Data {
        let comp = ifd.compression
        let bps = ifd.bitsPerSample
        let is16 = bps > 8
        let pixelCount = blockWidth * blockHeight
        let targetBytes = pixelCount * (is16 ? 2 : 1)

        if comp == 7 || comp == 6 {
            let merged = ImageCodec.mergeTIFFJPEGTables(
                tables: ifd.jpegTables,
                tileData: raw,
                photometric: 1,
                samplesPerPixel: 1
            )
            let gray = try ImageCodec.decodeToGrayscale(merged)
            return normalizePlaneBuffer(gray, targetBytes: targetBytes)
        }

        if comp == 33003 || comp == 33005 || comp == 34712 {
            let wrapped = ImageCodec.wrapRawJ2KInJP2(raw, isYCbCr: false)
            let gray = try ImageCodec.decodeToGrayscale(wrapped)
            return normalizePlaneBuffer(gray, targetBytes: targetBytes)
        }

        let bytesPerSample = max(1, (bps + 7) / 8)
        let expectedBytes = pixelCount * bytesPerSample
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
                samplesPerPixel: 1,
                bitsPerSample: bps,
                isLittleEndian: isLittleEndian
            )
        }

        let invert = (ifd.photometric == 0)
        if is16 {
            var out = Data(count: pixelCount * 2)
            let availPairs = min(pixelCount, decoded.count / 2)
            decoded.withUnsafeBytes { sRaw in
                out.withUnsafeMutableBytes { dRaw in
                    guard let s = sRaw.baseAddress?.assumingMemoryBound(to: UInt8.self),
                          let d = dRaw.baseAddress?.assumingMemoryBound(to: UInt16.self) else { return }
                    for i in 0..<availPairs {
                        var v: UInt16 = isLittleEndian
                            ? (UInt16(s[i * 2]) | (UInt16(s[i * 2 + 1]) << 8))
                            : ((UInt16(s[i * 2]) << 8) | UInt16(s[i * 2 + 1]))
                        if invert { v = UInt16.max &- v }
                        d[i] = v.littleEndian
                    }
                }
            }
            return out
        } else {
            var out = Data(count: pixelCount)
            let avail = min(pixelCount, decoded.count)
            decoded.withUnsafeBytes { sRaw in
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
            return out
        }
    }

    private func normalizePlaneBuffer(_ tile: DecodedTile, targetBytes: Int) -> Data {
        guard let plane = tile.channelPlane(componentIndex: 0) else {
            return Data(count: targetBytes)
        }
        if plane.data.count == targetBytes {
            return plane.data
        }
        var out = Data(count: targetBytes)
        let copyLen = min(targetBytes, plane.data.count)
        plane.data.withUnsafeBytes { sRaw in
            out.withUnsafeMutableBytes { dRaw in
                guard let s = sRaw.baseAddress, let d = dRaw.baseAddress else { return }
                memcpy(d, s, copyLen)
            }
        }
        return out
    }

    private func combinePlanarSamplePlanes(_ planes: [Data], width: Int, height: Int, ifd: TIFFIFD) -> DecodedTile {
        let is16 = ifd.bitsPerSample > 8
        if isFluorescence {
            return is16
                ? .planar16(width: width, height: height, planes: planes)
                : .planar8(width: width, height: height, planes: planes)
        }

        let pixelCount = width * height
        var rgba = Data(count: pixelCount * 4)
        let spp = planes.count
        rgba.withUnsafeMutableBytes { dRaw in
            guard let d = dRaw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            for i in 0..<pixelCount {
                d[i * 4 + 3] = 255
            }
            for c in 0..<min(4, spp) {
                planes[c].withUnsafeBytes { sRaw in
                    if is16 {
                        guard let s16 = sRaw.baseAddress?.assumingMemoryBound(to: UInt16.self) else { return }
                        let count = min(pixelCount, planes[c].count / 2)
                        for i in 0..<count {
                            d[i * 4 + c] = UInt8(UInt16(littleEndian: s16[i]) >> 8)
                        }
                    } else {
                        guard let s8 = sRaw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                        let count = min(pixelCount, planes[c].count)
                        for i in 0..<count {
                            d[i * 4 + c] = s8[i]
                        }
                    }
                }
            }
            if spp == 1 {
                for i in 0..<pixelCount {
                    let v = d[i * 4]
                    d[i * 4 + 1] = v
                    d[i * 4 + 2] = v
                }
            }
        }
        if ifd.photometric == 6 {
            ImageCodec.convertYCbCrToRGBInPlace(&rgba, pixelCount: pixelCount)
        }
        return .rgba8(width: width, height: height, data: rgba)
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

    private func readStrippedVirtualTile(ifd: TIFFIFD, col: Int, row: Int) async throws -> DecodedTile? {
        let tw = ifd.virtualTileWidth
        let th = ifd.virtualTileHeight
        let x0 = col * tw
        let y0 = row * th
        guard x0 < ifd.width, y0 < ifd.height else { return nil }

        let copyW = min(tw, ifd.width - x0)
        let copyH = min(th, ifd.height - y0)
        let rps = max(1, ifd.rowsPerStrip > 0 ? ifd.rowsPerStrip : ifd.height)
        let spp = max(1, ifd.samplesPerPixel)
        let stripsPerPlane = (ifd.height + rps - 1) / rps
        let maxStripCount = ifd.planarConfiguration == 2 && spp > 1
            ? min(stripsPerPlane, ifd.stripOffsets.count / spp)
            : ifd.stripOffsets.count
        guard maxStripCount > 0 else { return nil }

        let firstStrip = y0 / rps
        let lastStrip = min(maxStripCount - 1, (y0 + copyH - 1) / rps)
        guard firstStrip <= lastStrip, firstStrip < maxStripCount else { return nil }

        // Decode or slice overlapping strips
        var stripSlices: [(stripY: Int, stripH: Int, originX: Int, originY: Int, tile: DecodedTile)] = []
        stripSlices.reserveCapacity(lastStrip - firstStrip + 1)

        for stripIdx in firstStrip...lastStrip {
            let stripY = stripIdx * rps
            let stripH = min(rps, ifd.height - stripY)
            let isJPEG = (ifd.compression == 6 || ifd.compression == 7)
            let bytesPerSample = max(1, (ifd.bitsPerSample + 7) / 8)
            let estBytes = Int64(ifd.width) * Int64(stripH) * Int64(max(4, spp * bytesPerSample))
            // Long, shallow scanlines can fit comfortably in memory. Only image
            // decoders need a dimension limit in addition to the byte budget.
            let isGiantStrip = estBytes > 96 * 1024 * 1024 ||
                (!ifd.usesByteStreamCodec && (ifd.width > 16384 || stripH > 16384))
            let hasExplicitNDPIStarts = (stripIdx == 0 && ifd.mcuStarts.count > 1)

            if isJPEG && ifd.planarConfiguration == 1 && (isGiantStrip || hasExplicitNDPIStarts) {
                guard stripIdx < ifd.stripOffsets.count, stripIdx < ifd.stripByteCounts.count else { continue }
                let sOff = ifd.stripOffsets[stripIdx]
                let sLen = ifd.stripByteCounts[stripIdx]
                if sLen == 0 { continue }

                let localY0 = max(0, y0 - stripY)
                let localY1 = min(stripH, y0 + copyH - stripY)
                guard localY0 < localY1 else { continue }

                if let sliced = try await readJPEGStripRegionViaRestartMarkers(
                    ifd: ifd,
                    stripIdx: stripIdx,
                    stripOffset: sOff,
                    stripLength: sLen,
                    stripH: stripH,
                    regionX: x0,
                    regionY: localY0,
                    regionW: copyW,
                    regionH: localY1 - localY0
                ) {
                    stripSlices.append((stripY: stripY + localY0, stripH: localY1 - localY0, originX: x0, originY: stripY + localY0, tile: sliced))
                    continue
                }
                if isGiantStrip {
                    throw SlideError.decodingFailure("Single-strip JPEG (\(ifd.width)×\(stripH)) lacks restart markers required for tiled streaming")
                }
            }

            if isGiantStrip {
                throw SlideError.decodingFailure("Uncompressed/byte-stream strip (\(ifd.width)×\(stripH)) exceeds streaming buffer limit")
            }

            let key = StripKey(ifdOffset: ifd.offset, stripIndex: stripIdx)
            let decoded = try await stripCache.decodeOnce(key: key) { [self] in
                if ifd.planarConfiguration == 2 && spp > 1 {
                    var planes: [Data] = []
                    planes.reserveCapacity(spp)
                    let planeByteLen = try Self.checkedProduct([ifd.width, stripH, ifd.bitsPerSample > 8 ? 2 : 1], maxValue: Self.maxDecodedBlockBytes)
                    for c in 0..<spp {
                        let idx = c * stripsPerPlane + stripIdx
                        guard idx < ifd.stripOffsets.count, idx < ifd.stripByteCounts.count else {
                            planes.append(Data(count: planeByteLen))
                            continue
                        }
                        let len = try Self.checkedByteCount(ifd.stripByteCounts[idx])
                        if len == 0 {
                            planes.append(Data(count: planeByteLen))
                            continue
                        }
                        let raw = try self.file.read(offset: ifd.stripOffsets[idx], length: len)
                        planes.append(try self.decodeSinglePlaneBlock(raw: raw, ifd: ifd, blockWidth: ifd.width, blockHeight: stripH))
                    }
                    return self.combinePlanarSamplePlanes(planes, width: ifd.width, height: stripH, ifd: ifd)
                } else {
                    guard stripIdx < ifd.stripOffsets.count, stripIdx < ifd.stripByteCounts.count else {
                        throw SlideError.ioFailure("Strip \(stripIdx) out of range")
                    }
                    let len = try Self.checkedByteCount(ifd.stripByteCounts[stripIdx])
                    if len == 0 {
                        let blankBytes = try Self.checkedProduct([ifd.width, stripH, self.isFluorescence ? (ifd.bitsPerSample > 8 ? 2 : 1) : 4], maxValue: Self.maxDecodedBlockBytes)
                        return self.isFluorescence
                            ? (ifd.bitsPerSample > 8 ? .gray16(width: ifd.width, height: stripH, data: Data(count: blankBytes)) : .gray8(width: ifd.width, height: stripH, data: Data(count: blankBytes)))
                            : .rgba8(width: ifd.width, height: stripH, data: Data(count: blankBytes))
                    }
                    let raw = try self.file.read(offset: ifd.stripOffsets[stripIdx], length: len)
                    return try self.decodeBlock(raw: raw, ifd: ifd, blockWidth: ifd.width, blockHeight: stripH)
                }
            }
            stripSlices.append((stripY: stripY, stripH: stripH, originX: 0, originY: stripY, tile: decoded))
        }

        guard let firstTile = stripSlices.first?.tile else { return nil }

        // Assemble cropped virtual tile preserving all pixel formats & channels
        switch firstTile {
        case .rgba8:
            let bg = metadata.backgroundColor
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
            for item in stripSlices {
                guard case .rgba8(let sw, let sh, let sData) = item.tile else { continue }
                let yStart = max(y0, item.originY)
                let yEnd = min(y0 + copyH, item.originY + min(item.stripH, sh))
                let localX0 = x0 - item.originX
                let wToCopy = min(copyW, max(0, sw - localX0))
                guard yStart < yEnd, localX0 >= 0, wToCopy > 0 else { continue }
                sData.withUnsafeBytes { sRaw in
                    outRGBA.withUnsafeMutableBytes { dRaw in
                        guard let s = sRaw.baseAddress?.assumingMemoryBound(to: UInt8.self),
                              let d = dRaw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                        for y in yStart..<yEnd {
                            let sy = y - item.originY
                            let dy = y - y0
                            memcpy(d.advanced(by: dy * tw * 4), s.advanced(by: (sy * sw + localX0) * 4), wToCopy * 4)
                        }
                    }
                }
            }
            return .rgba8(width: tw, height: th, data: outRGBA)

        case .gray8:
            var outData = Data(count: tw * th)
            for item in stripSlices {
                guard let plane = item.tile.channelPlane(componentIndex: 0) else { continue }
                let sw = item.tile.width
                let sh = item.tile.height
                let yStart = max(y0, item.originY)
                let yEnd = min(y0 + copyH, item.originY + min(item.stripH, sh))
                let localX0 = x0 - item.originX
                let wToCopy = min(copyW, max(0, sw - localX0))
                guard yStart < yEnd, localX0 >= 0, wToCopy > 0 else { continue }
                plane.data.withUnsafeBytes { sRaw in
                    outData.withUnsafeMutableBytes { dRaw in
                        guard let s = sRaw.baseAddress?.assumingMemoryBound(to: UInt8.self),
                              let d = dRaw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                        for y in yStart..<yEnd {
                            let sy = y - item.originY
                            let dy = y - y0
                            memcpy(d.advanced(by: dy * tw), s.advanced(by: sy * sw + localX0), wToCopy)
                        }
                    }
                }
            }
            return .gray8(width: tw, height: th, data: outData)

        case .gray16:
            var outData = Data(count: tw * th * 2)
            for item in stripSlices {
                guard let plane = item.tile.channelPlane(componentIndex: 0) else { continue }
                let sw = item.tile.width
                let sh = item.tile.height
                let yStart = max(y0, item.originY)
                let yEnd = min(y0 + copyH, item.originY + min(item.stripH, sh))
                let localX0 = x0 - item.originX
                let wToCopy = min(copyW, max(0, sw - localX0))
                guard yStart < yEnd, localX0 >= 0, wToCopy > 0 else { continue }
                plane.data.withUnsafeBytes { sRaw in
                    outData.withUnsafeMutableBytes { dRaw in
                        guard let s = sRaw.baseAddress?.assumingMemoryBound(to: UInt8.self),
                              let d = dRaw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                        for y in yStart..<yEnd {
                            let sy = y - item.originY
                            let dy = y - y0
                            memcpy(d.advanced(by: dy * tw * 2), s.advanced(by: (sy * sw + localX0) * 2), wToCopy * 2)
                        }
                    }
                }
            }
            return .gray16(width: tw, height: th, data: outData)

        case .planar8(_, _, let firstPlanes):
            let planeCount = firstPlanes.count
            var outPlanes = (0..<planeCount).map { _ in Data(count: tw * th) }
            for item in stripSlices {
                guard case .planar8(let sw, let sh, let srcPlanes) = item.tile else { continue }
                let yStart = max(y0, item.originY)
                let yEnd = min(y0 + copyH, item.originY + min(item.stripH, sh))
                let localX0 = x0 - item.originX
                let wToCopy = min(copyW, max(0, sw - localX0))
                guard yStart < yEnd, localX0 >= 0, wToCopy > 0 else { continue }
                for c in 0..<min(planeCount, srcPlanes.count) {
                    srcPlanes[c].withUnsafeBytes { sRaw in
                        outPlanes[c].withUnsafeMutableBytes { dRaw in
                            guard let s = sRaw.baseAddress?.assumingMemoryBound(to: UInt8.self),
                                  let d = dRaw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                            for y in yStart..<yEnd {
                                let sy = y - item.originY
                                let dy = y - y0
                                memcpy(d.advanced(by: dy * tw), s.advanced(by: sy * sw + localX0), wToCopy)
                            }
                        }
                    }
                }
            }
            return .planar8(width: tw, height: th, planes: outPlanes)

        case .planar16(_, _, let firstPlanes):
            let planeCount = firstPlanes.count
            var outPlanes = (0..<planeCount).map { _ in Data(count: tw * th * 2) }
            for item in stripSlices {
                guard case .planar16(let sw, let sh, let srcPlanes) = item.tile else { continue }
                let yStart = max(y0, item.originY)
                let yEnd = min(y0 + copyH, item.originY + min(item.stripH, sh))
                let localX0 = x0 - item.originX
                let wToCopy = min(copyW, max(0, sw - localX0))
                guard yStart < yEnd, localX0 >= 0, wToCopy > 0 else { continue }
                for c in 0..<min(planeCount, srcPlanes.count) {
                    srcPlanes[c].withUnsafeBytes { sRaw in
                        outPlanes[c].withUnsafeMutableBytes { dRaw in
                            guard let s = sRaw.baseAddress?.assumingMemoryBound(to: UInt8.self),
                                  let d = dRaw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                            for y in yStart..<yEnd {
                                let sy = y - item.originY
                                let dy = y - y0
                                memcpy(d.advanced(by: dy * tw * 2), s.advanced(by: (sy * sw + localX0) * 2), wToCopy * 2)
                            }
                        }
                    }
                }
            }
            return .planar16(width: tw, height: th, planes: outPlanes)
        }
    }

    // MARK: - Giant Single-Strip JPEG / NDPI Restart-Marker Tiling

    private func readJPEGStripRegionViaRestartMarkers(
        ifd: TIFFIFD,
        stripIdx: Int,
        stripOffset: UInt64,
        stripLength: UInt64,
        stripH: Int,
        regionX: Int,
        regionY: Int,
        regionW: Int,
        regionH: Int
    ) async throws -> DecodedTile? {
        let key = StripKey(ifdOffset: ifd.offset, stripIndex: stripIdx)
        guard let index = try await jpegRestartCache.getOrBuild(key: key, builder: { [self] in
            try self.buildJPEGRestartIndex(
                ifd: ifd,
                stripIdx: stripIdx,
                stripOffset: stripOffset,
                stripLength: stripLength,
                stripH: stripH
            )
        }) else {
            return nil
        }

        let rInt = index.restartInterval
        guard rInt > 0, index.intervalStarts.count >= 2 else { return nil }

        // Case A: Sub-row or single-row restart blocks (standard Hamamatsu NDPI layout)
        if rInt <= index.mcusPerRow && index.mcusPerRow % rInt == 0 {
            let intervalsPerRow = index.mcusPerRow / rInt
            let blockW = rInt * index.mcuWidth
            let blockH = index.mcuHeight
            guard blockW <= 65535, blockH <= 65535 else { return nil }

            let rMin = max(0, regionY / blockH)
            let rMax = min(index.mcuRows - 1, (regionY + regionH - 1) / blockH)
            let bMin = max(0, regionX / blockW)
            let bMax = min(intervalsPerRow - 1, (regionX + regionW - 1) / blockW)
            guard rMin <= rMax, bMin <= bMax else { return nil }

            return try assembleRestartMarkerRegion(
                index: index,
                ifd: ifd,
                regionX: regionX,
                regionY: regionY,
                regionW: regionW,
                regionH: regionH,
                blockOriginAndInterval: {
                    var jobs: [(bx: Int, by: Int, bw: Int, bh: Int, idx: Int)] = []
                    for r in rMin...rMax {
                        let by = r * blockH
                        let actualH = min(blockH, index.stripHeight - by)
                        for b in bMin...bMax {
                            let bx = b * blockW
                            let actualW = min(blockW, index.imageWidth - bx)
                            let idx = r * intervalsPerRow + b
                            jobs.append((bx, by, actualW, actualH, idx))
                        }
                    }
                    return jobs
                }()
            )
        }

        // Case B: Multi-row horizontal restart bands
        if rInt > index.mcusPerRow && rInt % index.mcusPerRow == 0 && index.imageWidth <= 65535 {
            let bandH = (rInt / index.mcusPerRow) * index.mcuHeight
            guard bandH > 0, bandH <= 65535 else { return nil }
            let bandMin = max(0, regionY / bandH)
            let bandMax = min((index.stripHeight + bandH - 1) / bandH - 1, (regionY + regionH - 1) / bandH)
            guard bandMin <= bandMax else { return nil }

            var jobs: [(bx: Int, by: Int, bw: Int, bh: Int, idx: Int)] = []
            for band in bandMin...bandMax {
                let by = band * bandH
                let actualH = min(bandH, index.stripHeight - by)
                jobs.append((0, by, index.imageWidth, actualH, band))
            }
            return try assembleRestartMarkerRegion(
                index: index,
                ifd: ifd,
                regionX: regionX,
                regionY: regionY,
                regionW: regionW,
                regionH: regionH,
                blockOriginAndInterval: jobs
            )
        }

        return nil
    }

    private func assembleRestartMarkerRegion(
        index: JPEGRestartIndex,
        ifd: TIFFIFD,
        regionX: Int,
        regionY: Int,
        regionW: Int,
        regionH: Int,
        blockOriginAndInterval jobs: [(bx: Int, by: Int, bw: Int, bh: Int, idx: Int)]
    ) throws -> DecodedTile {
        let spp = max(1, ifd.samplesPerPixel)
        if spp == 1 {
            var out = Data(count: regionW * regionH)
            for job in jobs {
                guard job.idx + 1 < index.intervalStarts.count else { continue }
                let s0 = index.intervalStarts[job.idx]
                let s1 = index.intervalStarts[job.idx + 1]
                guard s1 > s0 else { continue }
                let slice = try file.read(offset: index.stripOffset + s0, length: Int(s1 - s0))
                let mini = index.synthesizeMiniJPEG(width: job.bw, height: job.bh, entropySlice: slice)
                let decoded = try ImageCodec.decodeToGrayscale(mini)
                guard let plane = decoded.channelPlane(componentIndex: 0) else { continue }
                let xStart = max(regionX, job.bx)
                let xEnd = min(regionX + regionW, job.bx + min(job.bw, decoded.width))
                let yStart = max(regionY, job.by)
                let yEnd = min(regionY + regionH, job.by + min(job.bh, decoded.height))
                guard xStart < xEnd, yStart < yEnd else { continue }
                let cw = xEnd - xStart
                plane.data.withUnsafeBytes { sRaw in
                    out.withUnsafeMutableBytes { dRaw in
                        guard let s = sRaw.baseAddress?.assumingMemoryBound(to: UInt8.self),
                              let d = dRaw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                        for y in yStart..<yEnd {
                            memcpy(
                                d.advanced(by: (y - regionY) * regionW + (xStart - regionX)),
                                s.advanced(by: (y - job.by) * decoded.width + (xStart - job.bx)),
                                cw
                            )
                        }
                    }
                }
            }
            return .gray8(width: regionW, height: regionH, data: out)
        } else if isFluorescence {
            var planes = (0..<3).map { _ in Data(count: regionW * regionH) }
            for job in jobs {
                guard job.idx + 1 < index.intervalStarts.count else { continue }
                let s0 = index.intervalStarts[job.idx]
                let s1 = index.intervalStarts[job.idx + 1]
                guard s1 > s0 else { continue }
                let slice = try file.read(offset: index.stripOffset + s0, length: Int(s1 - s0))
                let mini = index.synthesizeMiniJPEG(width: job.bw, height: job.bh, entropySlice: slice)
                let (dw, dh, srcPlanes) = try ImageCodec.decodeToPlanarRGB8(mini)
                let xStart = max(regionX, job.bx)
                let xEnd = min(regionX + regionW, job.bx + min(job.bw, dw))
                let yStart = max(regionY, job.by)
                let yEnd = min(regionY + regionH, job.by + min(job.bh, dh))
                guard xStart < xEnd, yStart < yEnd else { continue }
                let cw = xEnd - xStart
                for c in 0..<min(3, srcPlanes.count) {
                    srcPlanes[c].withUnsafeBytes { sRaw in
                        planes[c].withUnsafeMutableBytes { dRaw in
                            guard let s = sRaw.baseAddress?.assumingMemoryBound(to: UInt8.self),
                                  let d = dRaw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                            for y in yStart..<yEnd {
                                memcpy(
                                    d.advanced(by: (y - regionY) * regionW + (xStart - regionX)),
                                    s.advanced(by: (y - job.by) * dw + (xStart - job.bx)),
                                    cw
                                )
                            }
                        }
                    }
                }
            }
            return .planar8(width: regionW, height: regionH, planes: planes)
        } else {
            let bg = metadata.backgroundColor
            var outRGBA = Data(count: regionW * regionH * 4)
            let bgR = UInt8(clamping: Int((bg.x * 255).rounded()))
            let bgG = UInt8(clamping: Int((bg.y * 255).rounded()))
            let bgB = UInt8(clamping: Int((bg.z * 255).rounded()))
            outRGBA.withUnsafeMutableBytes { ptr in
                guard let p = ptr.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                for i in 0..<(regionW * regionH) {
                    p[i * 4] = bgR; p[i * 4 + 1] = bgG; p[i * 4 + 2] = bgB; p[i * 4 + 3] = 255
                }
            }
            for job in jobs {
                guard job.idx + 1 < index.intervalStarts.count else { continue }
                let s0 = index.intervalStarts[job.idx]
                let s1 = index.intervalStarts[job.idx + 1]
                guard s1 > s0 else { continue }
                let slice = try file.read(offset: index.stripOffset + s0, length: Int(s1 - s0))
                let mini = index.synthesizeMiniJPEG(width: job.bw, height: job.bh, entropySlice: slice)
                let (dw, dh, rgba) = try ImageCodec.decodeToRGBA8(mini)
                let xStart = max(regionX, job.bx)
                let xEnd = min(regionX + regionW, job.bx + min(job.bw, dw))
                let yStart = max(regionY, job.by)
                let yEnd = min(regionY + regionH, job.by + min(job.bh, dh))
                guard xStart < xEnd, yStart < yEnd else { continue }
                let cw = xEnd - xStart
                rgba.withUnsafeBytes { sRaw in
                    outRGBA.withUnsafeMutableBytes { dRaw in
                        guard let s = sRaw.baseAddress?.assumingMemoryBound(to: UInt8.self),
                              let d = dRaw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                        for y in yStart..<yEnd {
                            memcpy(
                                d.advanced(by: ((y - regionY) * regionW + (xStart - regionX)) * 4),
                                s.advanced(by: ((y - job.by) * dw + (xStart - job.bx)) * 4),
                                cw * 4
                            )
                        }
                    }
                }
            }
            return .rgba8(width: regionW, height: regionH, data: outRGBA)
        }
    }

    private func buildJPEGRestartIndex(
        ifd: TIFFIFD,
        stripIdx: Int,
        stripOffset: UInt64,
        stripLength: UInt64,
        stripH: Int
    ) throws -> JPEGRestartIndex? {
        let probeLen = Int(min(stripLength, 65536))
        guard probeLen >= 16 else { return nil }
        let rawPrefix = try file.read(offset: stripOffset, length: probeLen)

        // Find end of SOS marker in rawPrefix (entropy start offset inside raw strip)
        func findSOSEnd(in bytes: Data) -> Int? {
            guard bytes.count >= 4 else { return nil }
            var i = 0
            if bytes[0] == 0xFF && bytes[1] == 0xD8 { i = 2 }
            while i + 4 <= bytes.count {
                if bytes[i] != 0xFF { i += 1; continue }
                while i + 1 < bytes.count && bytes[i + 1] == 0xFF { i += 1 }
                guard i + 1 < bytes.count else { break }
                let mk = bytes[i + 1]
                if mk == 0xD8 || mk == 0xD9 || (mk >= 0xD0 && mk <= 0xD7) || mk == 0x01 {
                    i += 2
                    continue
                }
                guard i + 4 <= bytes.count else { break }
                let segLen = (Int(bytes[i + 2]) << 8) | Int(bytes[i + 3])
                guard segLen >= 2, i + 2 + segLen <= bytes.count else { break }
                if mk == 0xDA {
                    return i + 2 + segLen
                }
                i += 2 + segLen
            }
            return nil
        }

        guard let rawHeaderLen = findSOSEnd(in: rawPrefix) else { return nil }
        let rawHeaderSlice = rawPrefix.prefix(rawHeaderLen)
        let mergedHeader = ImageCodec.mergeTIFFJPEGTables(
            tables: ifd.jpegTables,
            tileData: Data(rawHeaderSlice),
            photometric: ifd.photometric,
            samplesPerPixel: max(1, ifd.samplesPerPixel)
        )

        // Parse SOF0/SOF1/SOF2 and DRI inside mergedHeader
        var sofOffset: Int? = nil
        var driOffset: Int? = nil
        var hMax = 1
        var vMax = 1
        var restartInterval = 0
        var pos = 2
        while pos + 4 <= mergedHeader.count {
            if mergedHeader[pos] != 0xFF { pos += 1; continue }
            while pos + 1 < mergedHeader.count && mergedHeader[pos + 1] == 0xFF { pos += 1 }
            guard pos + 1 < mergedHeader.count else { break }
            let mk = mergedHeader[pos + 1]
            if mk == 0xD8 || mk == 0xD9 || (mk >= 0xD0 && mk <= 0xD7) || mk == 0x01 {
                pos += 2
                continue
            }
            guard pos + 4 <= mergedHeader.count else { break }
            let segLen = (Int(mergedHeader[pos + 2]) << 8) | Int(mergedHeader[pos + 3])
            guard segLen >= 2, pos + 2 + segLen <= mergedHeader.count else { break }

            if (mk == 0xC0 || mk == 0xC1 || mk == 0xC2) && segLen >= 8 {
                sofOffset = pos
                let nComp = Int(mergedHeader[pos + 9])
                hMax = 1
                vMax = 1
                for c in 0..<nComp {
                    let cOff = pos + 10 + c * 3
                    if cOff + 2 < pos + 2 + segLen {
                        let samp = mergedHeader[cOff + 1]
                        let hs = max(1, Int((samp >> 4) & 0x0F))
                        let vs = max(1, Int(samp & 0x0F))
                        if hs > hMax { hMax = hs }
                        if vs > vMax { vMax = vs }
                    }
                }
            } else if mk == 0xDD && segLen >= 4 {
                driOffset = pos
                restartInterval = (Int(mergedHeader[pos + 4]) << 8) | Int(mergedHeader[pos + 5])
            } else if mk == 0xDA {
                break
            }
            pos += 2 + segLen
        }

        guard let sofPos = sofOffset, restartInterval > 0 else { return nil }
        let mcuW = max(8, hMax * 8)
        let mcuH = max(8, vMax * 8)
        let mcusPerRow = (ifd.width + mcuW - 1) / mcuW
        let mcuRows = (stripH + mcuH - 1) / mcuH

        var intervalStarts: [UInt64] = []
        if stripIdx == 0 && !ifd.mcuStarts.isEmpty {
            let firstVal = ifd.mcuStarts[0]
            let isAbsolute = (firstVal >= stripOffset && firstVal < stripOffset + stripLength)
            var normalized: [UInt64] = ifd.mcuStarts.map { val in
                isAbsolute ? (val &- stripOffset) : val
            }
            if let firstNorm = normalized.first, firstNorm < UInt64(rawHeaderLen) {
                let shift = UInt64(rawHeaderLen) - firstNorm
                normalized = normalized.map { $0 + shift }
            }
            intervalStarts = normalized.filter { $0 < stripLength }
            if intervalStarts.isEmpty || intervalStarts[0] > UInt64(rawHeaderLen) {
                intervalStarts.insert(UInt64(rawHeaderLen), at: 0)
            }
            intervalStarts.append(stripLength)
        } else {
            // Scan the compressed JPEG strip in 4 MB chunks to locate all RST0..RST7 markers once
            intervalStarts.append(UInt64(rawHeaderLen))
            let chunkBytes = 4 * 1024 * 1024
            var cursor = UInt64(rawHeaderLen)
            var prevWasFF = false
            while cursor < stripLength {
                let toRead = Int(min(UInt64(chunkBytes), stripLength - cursor))
                let chunk = try file.read(offset: stripOffset + cursor, length: toRead)
                chunk.withUnsafeBytes { rawBuf in
                    guard let p = rawBuf.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                    for i in 0..<toRead {
                        let b = p[i]
                        if prevWasFF {
                            if b >= 0xD0 && b <= 0xD7 {
                                intervalStarts.append(cursor + UInt64(i) + 1)
                            }
                            prevWasFF = (b == 0xFF)
                        } else {
                            prevWasFF = (b == 0xFF)
                        }
                    }
                }
                cursor += UInt64(toRead)
            }
            intervalStarts.append(stripLength)
        }

        return JPEGRestartIndex(
            stripOffset: stripOffset,
            stripLength: stripLength,
            imageWidth: ifd.width,
            stripHeight: stripH,
            mergedHeaderBytes: mergedHeader,
            sofOffset: sofPos,
            driOffset: driOffset,
            mcuWidth: mcuW,
            mcuHeight: mcuH,
            mcusPerRow: mcusPerRow,
            mcuRows: mcuRows,
            restartInterval: restartInterval,
            intervalStarts: intervalStarts
        )
    }

    private func renderFullIFDToCGImage(_ ifd: TIFFIFD) async throws -> CGImage? {
        guard ifd.width > 0, ifd.height > 0, ifd.width <= 8192, ifd.height <= 8192 else { return nil }
        if !ifd.isTiled && ifd.stripOffsets.count == 1 && !ifd.stripByteCounts.isEmpty && (ifd.compression == 7 || ifd.compression == 6) {
            let stripLen = try Self.checkedByteCount(ifd.stripByteCounts[0])
            guard stripLen > 0 else { return nil }
            let raw = try file.read(offset: ifd.stripOffsets[0], length: stripLen)
            let merged = ImageCodec.mergeTIFFJPEGTables(
                tables: ifd.jpegTables,
                tileData: raw,
                photometric: ifd.photometric,
                samplesPerPixel: ifd.samplesPerPixel
            )
            return ImageCodec.decodeCGImage(merged)
        }
        // Compose strips/tiles into an RGBA8 buffer (supporting RGB, grayscale 8/16-bit, and planar tiles)
        let rgbaBytes = try Self.checkedProduct([ifd.width, ifd.height, 4], maxValue: 268_435_456)
        var rgba = Data(count: rgbaBytes)
        let tw = ifd.virtualTileWidth
        let th = ifd.virtualTileHeight
        let cols = (ifd.width + tw - 1) / tw
        let rows = (ifd.height + th - 1) / th

        for r in 0..<rows {
            for c in 0..<cols {
                let tile: DecodedTile?
                if ifd.isTiled {
                    let baseIndex = r * cols + c
                    if ifd.planarConfiguration == 2 && ifd.samplesPerPixel > 1 {
                        let spp = ifd.samplesPerPixel
                        let tilesPerPlane = try Self.checkedProduct([cols, rows], maxValue: 100_000_000)
                        let planeByteLen = try Self.checkedProduct([ifd.tileWidth, ifd.tileHeight, ifd.bitsPerSample > 8 ? 2 : 1], maxValue: Self.maxDecodedBlockBytes)
                        var planes: [Data] = []
                        for p in 0..<spp {
                            let idx = p * tilesPerPlane + baseIndex
                            if idx < ifd.tileOffsets.count, idx < ifd.tileByteCounts.count, ifd.tileByteCounts[idx] > 0 {
                                let len = try Self.checkedByteCount(ifd.tileByteCounts[idx])
                                let raw = try file.read(offset: ifd.tileOffsets[idx], length: len)
                                planes.append(try decodeSinglePlaneBlock(raw: raw, ifd: ifd, blockWidth: ifd.tileWidth, blockHeight: ifd.tileHeight))
                            } else {
                                planes.append(Data(count: planeByteLen))
                            }
                        }
                        tile = combinePlanarSamplePlanes(planes, width: ifd.tileWidth, height: ifd.tileHeight, ifd: ifd)
                    } else {
                        guard baseIndex < ifd.tileOffsets.count, baseIndex < ifd.tileByteCounts.count else { continue }
                        let len = try Self.checkedByteCount(ifd.tileByteCounts[baseIndex])
                        if len == 0 { continue }
                        let raw = try file.read(offset: ifd.tileOffsets[baseIndex], length: len)
                        tile = try decodeBlock(raw: raw, ifd: ifd, blockWidth: ifd.tileWidth, blockHeight: ifd.tileHeight)
                    }
                } else {
                    tile = try await readStrippedVirtualTile(ifd: ifd, col: c, row: r)
                }
                guard let tile else { continue }
                let dw = tile.width
                let dh = tile.height
                let x0 = c * tw
                let y0 = r * th
                let cw = min(dw, ifd.width - x0)
                let ch = min(dh, ifd.height - y0)
                guard cw > 0, ch > 0 else { continue }

                switch tile {
                case .rgba8(_, _, let data):
                    data.withUnsafeBytes { sRaw in
                        rgba.withUnsafeMutableBytes { dRaw in
                            guard let s = sRaw.baseAddress?.assumingMemoryBound(to: UInt8.self),
                                  let d = dRaw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                            for y in 0..<ch {
                                memcpy(d.advanced(by: ((y0 + y) * ifd.width + x0) * 4), s.advanced(by: y * dw * 4), cw * 4)
                            }
                        }
                    }
                case .gray8(_, _, let data):
                    data.withUnsafeBytes { sRaw in
                        rgba.withUnsafeMutableBytes { dRaw in
                            guard let s = sRaw.baseAddress?.assumingMemoryBound(to: UInt8.self),
                                  let d = dRaw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                            for y in 0..<ch {
                                let dRow = ((y0 + y) * ifd.width + x0) * 4
                                let sRow = y * dw
                                for x in 0..<cw {
                                    let v = s[sRow + x]
                                    let o = dRow + x * 4
                                    d[o] = v; d[o + 1] = v; d[o + 2] = v; d[o + 3] = 255
                                }
                            }
                        }
                    }
                case .gray16(_, _, let data):
                    data.withUnsafeBytes { sRaw in
                        rgba.withUnsafeMutableBytes { dRaw in
                            guard let s = sRaw.baseAddress?.assumingMemoryBound(to: UInt16.self),
                                  let d = dRaw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                            for y in 0..<ch {
                                let dRow = ((y0 + y) * ifd.width + x0) * 4
                                let sRow = y * dw
                                for x in 0..<cw {
                                    let v = UInt8(UInt16(littleEndian: s[sRow + x]) >> 8)
                                    let o = dRow + x * 4
                                    d[o] = v; d[o + 1] = v; d[o + 2] = v; d[o + 3] = 255
                                }
                            }
                        }
                    }
                case .planar8(_, _, let planes):
                    guard !planes.isEmpty else { continue }
                    let p0 = planes[0]
                    let p1 = planes.count > 1 ? planes[1] : p0
                    let p2 = planes.count > 2 ? planes[2] : p0
                    p0.withUnsafeBytes { rRaw in
                        p1.withUnsafeBytes { gRaw in
                            p2.withUnsafeBytes { bRaw in
                                rgba.withUnsafeMutableBytes { dRaw in
                                    guard let rPtr = rRaw.baseAddress?.assumingMemoryBound(to: UInt8.self),
                                          let gPtr = gRaw.baseAddress?.assumingMemoryBound(to: UInt8.self),
                                          let bPtr = bRaw.baseAddress?.assumingMemoryBound(to: UInt8.self),
                                          let d = dRaw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                                    for y in 0..<ch {
                                        let dRow = ((y0 + y) * ifd.width + x0) * 4
                                        let sRow = y * dw
                                        for x in 0..<cw {
                                            let o = dRow + x * 4
                                            d[o] = rPtr[sRow + x]
                                            d[o + 1] = gPtr[sRow + x]
                                            d[o + 2] = bPtr[sRow + x]
                                            d[o + 3] = 255
                                        }
                                    }
                                }
                            }
                        }
                    }
                case .planar16(_, _, let planes):
                    guard !planes.isEmpty else { continue }
                    let p0 = planes[0]
                    let p1 = planes.count > 1 ? planes[1] : p0
                    let p2 = planes.count > 2 ? planes[2] : p0
                    p0.withUnsafeBytes { rRaw in
                        p1.withUnsafeBytes { gRaw in
                            p2.withUnsafeBytes { bRaw in
                                rgba.withUnsafeMutableBytes { dRaw in
                                    guard let rPtr = rRaw.baseAddress?.assumingMemoryBound(to: UInt16.self),
                                          let gPtr = gRaw.baseAddress?.assumingMemoryBound(to: UInt16.self),
                                          let bPtr = bRaw.baseAddress?.assumingMemoryBound(to: UInt16.self),
                                          let d = dRaw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                                    for y in 0..<ch {
                                        let dRow = ((y0 + y) * ifd.width + x0) * 4
                                        let sRow = y * dw
                                        for x in 0..<cw {
                                            let o = dRow + x * 4
                                            d[o] = UInt8(UInt16(littleEndian: rPtr[sRow + x]) >> 8)
                                            d[o + 1] = UInt8(UInt16(littleEndian: gPtr[sRow + x]) >> 8)
                                            d[o + 2] = UInt8(UInt16(littleEndian: bPtr[sRow + x]) >> 8)
                                            d[o + 3] = 255
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
        return Self.makeCGImageFromRGBA8(rgba, width: ifd.width, height: ifd.height)
    }

    // MARK: - TIFF IFD Binary Parser

    private static let maxDecodedBlockBytes = 256 * 1024 * 1024
    private static let maxSubIFDDepth = 16
    private static let maxTotalIFDs = 8192

    private static func checkedByteCount(_ raw: UInt64, maxBytes: Int = maxDecodedBlockBytes) throws -> Int {
        guard let value = Int(exactly: raw), value >= 0, value <= maxBytes else {
            throw SlideError.corruptMetadata("TIFF block byte count out of safe bounds (\(raw))")
        }
        return value
    }

    private static func checkedDimension(_ raw: UInt64, label: String, maxValue: Int) throws -> Int {
        guard let value = Int(exactly: raw), value >= 0, value <= maxValue else {
            throw SlideError.corruptMetadata("TIFF \(label) out of safe bounds (\(raw))")
        }
        return value
    }

    private static func checkedProduct(_ factors: [Int], maxValue: Int) throws -> Int {
        var acc = 1
        for factor in factors {
            guard factor >= 0 else {
                throw SlideError.corruptMetadata("Negative TIFF dimension in size calculation (\(factor))")
            }
            let (next, overflow) = acc.multipliedReportingOverflow(by: factor)
            guard !overflow, next <= maxValue else {
                throw SlideError.corruptMetadata("TIFF buffer size exceeds safe limit")
            }
            acc = next
        }
        return acc
    }

    private static func parseIFDChain(
        file: RandomAccessFile,
        startOffset: UInt64,
        isLittleEndian: Bool,
        isBigTIFF: Bool,
        allowNDPI64: Bool = false,
        visited: inout Set<UInt64>,
        depth: Int = 0,
        totalParsedIFDs: inout Int
    ) throws -> [TIFFIFD] {
        guard depth <= maxSubIFDDepth else {
            throw SlideError.corruptMetadata("TIFF SubIFD nesting exceeds maximum depth (\(maxSubIFDDepth))")
        }
        var result: [TIFFIFD] = []
        var currentOffset = startOffset
        var idx = 0

        while currentOffset != 0 && idx < 4096 && totalParsedIFDs < maxTotalIFDs {
            guard visited.insert(currentOffset).inserted else { break }
            guard currentOffset < file.fileSize else { break }
            totalParsedIFDs += 1

            let (ifd, nextOffset) = try parseSingleIFD(
                file: file,
                offset: currentOffset,
                index: idx,
                isLittleEndian: isLittleEndian,
                isBigTIFF: isBigTIFF,
                allowNDPI64: allowNDPI64,
                visited: &visited,
                depth: depth,
                totalParsedIFDs: &totalParsedIFDs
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
        allowNDPI64: Bool = false,
        visited: inout Set<UInt64>,
        depth: Int = 0,
        totalParsedIFDs: inout Int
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

        let baseTableBytes = entryCount * entryLen + nextLen
        let tableData = try file.read(offset: offset + UInt64(countLen), length: baseTableBytes)
        let table = BinarySlice(data: tableData, isLittleEndian: isLittleEndian)

        // Pre-scan entries for NDPI >4 GB extended 64-bit high-word block following the IFD
        var ndpiHighWords: [UInt32] = []
        var ndpiNextOffset64: UInt64? = nil
        if allowNDPI64 && !isBigTIFF {
            var hasNDPITag = false
            for e in 0..<entryCount {
                let t = try table.readUInt16(at: e * entryLen)
                if t == 65420 || t == 65421 || t == 65426 {
                    hasNDPITag = true
                    break
                }
            }
            let extStart = offset + UInt64(countLen) + UInt64(entryCount * entryLen)
            let extLen = 8 + entryCount * 4
            if hasNDPITag && extStart + UInt64(extLen) <= file.fileSize,
               let extData = try? file.read(offset: extStart, length: extLen) {
                let extSlice = BinarySlice(data: extData, isLittleEndian: isLittleEndian)
                if let loNext = try? extSlice.readUInt32(at: 0),
                   let hiNext = try? extSlice.readUInt32(at: 4) {
                    let candNext = UInt64(loNext) | (UInt64(hiNext) << 32)
                    if candNext == 0 || candNext < file.fileSize {
                        ndpiNextOffset64 = candNext
                    }
                }
                ndpiHighWords.reserveCapacity(entryCount)
                for e in 0..<entryCount {
                    ndpiHighWords.append((try? extSlice.readUInt32(at: 8 + e * 4)) ?? 0)
                }
            }
        }

        var width = 0
        var height = 0
        var bitsPerSample = 8
        var hasUniformUnsignedSamples = true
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
        var ndpiFormatFlag = false
        var mcuStartsLow: [UInt64] = []
        var mcuStartsHigh: [UInt64] = []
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
            let entryHighWord: UInt64 = e < ndpiHighWords.count ? UInt64(ndpiHighWords[e]) : 0

            func loadRawValueData() throws -> Data {
                if totalBytes <= inlineLimit {
                    return inlineBytes.prefix(Int(totalBytes))
                } else {
                    let s = BinarySlice(data: inlineBytes, isLittleEndian: isLittleEndian)
                    let rawOff = isBigTIFF ? try s.readUInt64(at: 0) : UInt64(try s.readUInt32(at: 0))
                    var valOffset = rawOff
                    if !isBigTIFF && entryHighWord > 0 {
                        let cand64 = rawOff | (entryHighWord << 32)
                        if cand64 <= file.fileSize && totalBytes <= file.fileSize - cand64 {
                            valOffset = cand64
                        }
                    }
                    let readLen = try checkedByteCount(totalBytes)
                    return try file.read(offset: valOffset, length: readLen)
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
                if let v = try readUIntArray().first { width = try checkedDimension(v, label: "ImageWidth", maxValue: 10_000_000) }
            case 257:
                if let v = try readUIntArray().first { height = try checkedDimension(v, label: "ImageLength", maxValue: 10_000_000) }
            case 258:
                let depths = try readUIntArray()
                if let v = depths.first {
                    bitsPerSample = try checkedDimension(v, label: "BitsPerSample", maxValue: 64)
                    if !depths.allSatisfy({ $0 == v }) { hasUniformUnsignedSamples = false }
                }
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
                if !isBigTIFF && stripOffsets.count == 1 && entryHighWord > 0 {
                    let cand64 = stripOffsets[0] | (entryHighWord << 32)
                    if cand64 < file.fileSize {
                        stripOffsets[0] = cand64
                    }
                }
            case 277:
                if let v = try readUIntArray().first { samplesPerPixel = try checkedDimension(v, label: "SamplesPerPixel", maxValue: 64) }
            case 278:
                if let v = try readUIntArray().first {
                    let clampedRows = min(v, UInt64(10_000_000))
                    rowsPerStrip = try checkedDimension(clampedRows, label: "RowsPerStrip", maxValue: 10_000_000)
                }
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
                if let v = try readUIntArray().first { tileWidth = try checkedDimension(v, label: "TileWidth", maxValue: 32_768) }
            case 323:
                if let v = try readUIntArray().first { tileHeight = try checkedDimension(v, label: "TileHeight", maxValue: 32_768) }
            case 324:
                tileOffsets = try readUIntArray()
            case 325:
                tileByteCounts = try readUIntArray()
            case 330:
                subIFDOffsets = try readUIntArray()
            case 339: // SampleFormat defaults to unsigned integers when absent.
                if try readUIntArray().contains(where: { $0 != 1 }) { hasUniformUnsignedSamples = false }
            case 347:
                if totalBytes <= 1024 * 1024 {
                    jpegTables = try loadRawValueData()
                }
            case 65420:
                ndpiFormatFlag = true
            case 65421:
                hamamatsuLens = try readFirstDouble()
            case 65426:
                mcuStartsLow = try readUIntArray()
            case 65432:
                mcuStartsHigh = try readUIntArray()
            default:
                break
            }
        }

        let nextOffPos = entryCount * entryLen
        let nextOffset: UInt64
        if isBigTIFF {
            nextOffset = try table.readUInt64(at: nextOffPos)
        } else if let ndpiNextOffset64 {
            nextOffset = ndpiNextOffset64
        } else {
            nextOffset = UInt64(try table.readUInt32(at: nextOffPos))
        }

        // Combine NDPI 64-bit MCU restart offsets (Tag 65426 low + Tag 65432 high)
        var combinedMcuStarts: [UInt64] = []
        if !mcuStartsLow.isEmpty {
            combinedMcuStarts.reserveCapacity(mcuStartsLow.count)
            for i in 0..<mcuStartsLow.count {
                let hi = i < mcuStartsHigh.count ? mcuStartsHigh[i] : 0
                combinedMcuStarts.append(mcuStartsLow[i] | (hi << 32))
            }
        }

        // Recursively parse SubIFDs if present (bounded by `maxSubIFDDepth` and `maxTotalIFDs`)
        var parsedSubIFDs: [TIFFIFD] = []
        for subOff in subIFDOffsets {
            let chain = try parseIFDChain(
                file: file,
                startOffset: subOff,
                isLittleEndian: isLittleEndian,
                isBigTIFF: isBigTIFF,
                allowNDPI64: allowNDPI64,
                visited: &visited,
                depth: depth + 1,
                totalParsedIFDs: &totalParsedIFDs
            )
            parsedSubIFDs.append(contentsOf: chain)
        }

        let ifd = TIFFIFD(
            index: index,
            offset: offset,
            width: width,
            height: height,
            bitsPerSample: bitsPerSample,
            hasUniformUnsignedSamples: hasUniformUnsignedSamples,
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
            ndpiFormatFlag: ndpiFormatFlag,
            mcuStarts: combinedMcuStarts,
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

    private static func extractSingleGroupPyramid(from topIFDs: [TIFFIFD], baseIndex: Int = 0) -> [TIFFIFD] {
        guard baseIndex >= 0, baseIndex < topIFDs.count else { return [] }
        let base = topIFDs[baseIndex]
        if !base.subIFDs.isEmpty {
            return ([base] + base.subIFDs).sorted { $0.width > $1.width }
        }
        let baseAspect = Double(base.width) / Double(max(1, base.height))
        var levels: [TIFFIFD] = [base]
        for (idx, ifd) in topIFDs.enumerated() where idx != baseIndex {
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
            if key == "mpp", let v = Double(val), v.isFinite, v > 0 {
                mpp = v
            } else if key == "appmag", let v = Double(val), v.isFinite, v > 0 {
                appMag = v
            }
        }
        return (mpp, appMag)
    }

    private static func parseOMEXML(from desc: String, topIFDCount: Int, filename: String) throws -> OMEXMLInfo? {
        guard desc.contains("<OME") || desc.contains(":OME") else { return nil }
        guard let data = desc.data(using: .utf8) else { return nil }

        struct RawTiffDataEntry {
            let ifd: Int
            let hasExplicitIFD: Bool
            let firstC: Int
            let firstZ: Int
            let firstT: Int
            let planeCount: Int?
        }

        final class Delegate: NSObject, XMLParserDelegate {
            let ifdCount: Int
            let filename: String
            var rootUUID: String?
            var referencedUUID: String?
            var referencedFilename: String?

            init(ifdCount: Int, filename: String) {
                self.ifdCount = ifdCount
                self.filename = filename
            }

            var sizeX = 0
            var sizeY = 0
            var sizeC = 1
            var sizeZ = 1
            var sizeT = 1
            var dimensionOrder = "XYCZT"
            var rawFirstImageTiffData: [RawTiffDataEntry] = []
            var otherImageIFDs: Set<Int> = []
            var hasExternalUUID = false
            var hasInvalidExplicitTiffData = false
            var imageCount = 0
            var physX: Double?
            var physY: Double?
            var channels: [OMEXMLInfo.Channel] = []
            var inFirstImage = false
            var finishedFirstImage = false
            var inFirstImageTiffData = false

            func parser(
                _ parser: XMLParser,
                didStartElement elementName: String,
                namespaceURI: String?,
                qualifiedName qName: String?,
                attributes attributeDict: [String: String]
            ) {
                let local = elementName.components(separatedBy: ":").last ?? elementName
                if local == "OME" {
                    rootUUID = attributeDict["UUID"]?.trimmingCharacters(in: .whitespacesAndNewlines)
                } else if local == "Image" {
                    imageCount += 1
                    if !finishedFirstImage {
                        inFirstImage = true
                    }
                } else if local == "Pixels" && (inFirstImage || !finishedFirstImage) {
                    sizeX = Int(attributeDict["SizeX"] ?? "") ?? sizeX
                    sizeY = Int(attributeDict["SizeY"] ?? "") ?? sizeY
                    sizeC = Int(attributeDict["SizeC"] ?? "1") ?? 0
                    sizeZ = Int(attributeDict["SizeZ"] ?? "1") ?? 0
                    sizeT = Int(attributeDict["SizeT"] ?? "1") ?? 0
                    if let dimOrder = attributeDict["DimensionOrder"], !dimOrder.isEmpty {
                        dimensionOrder = dimOrder
                    }
                    physX = lengthInMicrons("PhysicalSizeX", attributes: attributeDict)
                    physY = lengthInMicrons("PhysicalSizeY", attributes: attributeDict)
                } else if local == "TiffData" {
                    let rawIFDStr = attributeDict["IFD"]
                    let hasExplicitIFD = (rawIFDStr != nil)
                    let parsedIFD: Int
                    if let rawIFDStr {
                        guard let v = Int(rawIFDStr), v >= 0 else {
                            if inFirstImage || !finishedFirstImage {
                                hasInvalidExplicitTiffData = true
                            }
                            return
                        }
                        parsedIFD = v
                    } else {
                        parsedIFD = 0
                    }

                    let parsedFirstC = Int(attributeDict["FirstC"] ?? "0") ?? -1
                    let parsedFirstZ = Int(attributeDict["FirstZ"] ?? "0") ?? -1
                    let parsedFirstT = Int(attributeDict["FirstT"] ?? "0") ?? -1
                    var parsedPlaneCount: Int? = nil
                    if let pcStr = attributeDict["PlaneCount"] {
                        guard let pc = Int(pcStr), pc >= 0 else {
                            if inFirstImage || !finishedFirstImage {
                                hasInvalidExplicitTiffData = true
                            }
                            return
                        }
                        parsedPlaneCount = pc
                    }

                    if inFirstImage || !finishedFirstImage {
                        inFirstImageTiffData = true
                        if parsedFirstC < 0 || parsedFirstZ < 0 || parsedFirstT < 0 {
                            hasInvalidExplicitTiffData = true
                            return
                        }
                        rawFirstImageTiffData.append(RawTiffDataEntry(
                            ifd: parsedIFD,
                            hasExplicitIFD: hasExplicitIFD,
                            firstC: parsedFirstC,
                            firstZ: parsedFirstZ,
                            firstT: parsedFirstT,
                            planeCount: parsedPlaneCount
                        ))
                    } else if hasExplicitIFD && parsedIFD < ifdCount {
                        let count = parsedPlaneCount ?? 1
                        for offset in 0..<min(count, ifdCount - parsedIFD) {
                            otherImageIFDs.insert(parsedIFD + offset)
                        }
                    }
                } else if local == "UUID" && inFirstImageTiffData {
                    referencedUUID = ""
                    referencedFilename = attributeDict["FileName"]
                } else if local == "Channel" && (inFirstImage || !finishedFirstImage) {
                    let name = attributeDict["Name"] ?? ""
                    let ex = wavelengthInNanometers("ExcitationWavelength", attributes: attributeDict)
                    let em = wavelengthInNanometers("EmissionWavelength", attributes: attributeDict)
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
                    let samples = Int(attributeDict["SamplesPerPixel"] ?? "1") ?? 1
                    channels.append(OMEXMLInfo.Channel(name: name, samplesPerPixel: samples, color: color, excitationNm: ex, emissionNm: em))
                }
            }

            func parser(_ parser: XMLParser, foundCharacters string: String) {
                referencedUUID?.append(string)
            }

            func parser(_ parser: XMLParser, foundCDATA data: Data) {
                referencedUUID?.append(String(decoding: data, as: UTF8.self))
            }

            func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
                let local = elementName.components(separatedBy: ":").last ?? elementName
                if local == "UUID", let reference = referencedUUID?.trimmingCharacters(in: .whitespacesAndNewlines) {
                    // A self-reference remains local after a rename. Never follow an XML path.
                    if let rootUUID, !rootUUID.isEmpty, !reference.isEmpty {
                        if rootUUID.caseInsensitiveCompare(reference) != .orderedSame { hasExternalUUID = true }
                    } else if referencedFilename != filename {
                        hasExternalUUID = true
                    }
                    referencedUUID = nil
                    referencedFilename = nil
                } else if local == "TiffData" {
                    inFirstImageTiffData = false
                } else if local == "Image" && inFirstImage {
                    inFirstImage = false
                    finishedFirstImage = true
                }
            }

            private func lengthInMicrons(_ key: String, attributes: [String: String], defaultUnit: String = "µm") -> Double? {
                guard let raw = attributes[key], let value = Double(raw), value.isFinite, value > 0 else { return nil }
                let unit = attributes[key + "Unit"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? defaultUnit
                let factor: Double
                switch unit {
                case "fm": factor = 1e-9
                case "pm": factor = 1e-6
                case "Å": factor = 1e-4
                case "nm": factor = 1e-3
                case "µm", "μm", "um": factor = 1
                case "mm": factor = 1e3
                case "cm": factor = 1e4
                case "dm": factor = 1e5
                case "m": factor = 1e6
                case "in": factor = 25_400
                default: return nil // A pixel or reference-frame unit has no physical calibration.
                }
                let microns = value * factor
                return microns.isFinite && microns > 0 ? microns : nil
            }

            private func wavelengthInNanometers(_ key: String, attributes: [String: String]) -> Double? {
                guard let microns = lengthInMicrons(key, attributes: attributes, defaultUnit: "nm") else { return nil }
                let nm = microns * 1000
                return nm <= 100_000 ? nm : nil
            }
        }

        let delegate = Delegate(ifdCount: topIFDCount, filename: filename)
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        guard parser.parse(), delegate.sizeX > 0, delegate.sizeY > 0 else { return nil }

        let safeSizeC = delegate.sizeC
        let safeSizeZ = delegate.sizeZ
        let safeSizeT = delegate.sizeT
        guard safeSizeC > 0, safeSizeZ > 0, safeSizeT > 0 else {
            throw SlideError.corruptMetadata("Invalid OME-TIFF plane dimensions.")
        }
        let safeTopIFDCount = max(0, topIFDCount)

        // Expand OME-TIFF TiffData blocks strictly according to DimensionOrder and OME-TIFF specification:
        // - If PlaneCount is omitted: default is 1 when IFD attribute is present, otherwise topIFDCount.
        // - Traverse slow axes in DimensionOrder (handling cross-axis carry such as FirstZ=1, PlaneCount=2).
        // - Reject out-of-range IFDs or conflicting channel assignments rather than silently swapping channels.
        let order = delegate.dimensionOrder.uppercased()
        let axes = Array(order.dropFirst(2))
        guard order.hasPrefix("XY"), axes.count == 3, Set(axes) == Set(["C", "Z", "T"]) else {
            throw SlideError.corruptMetadata("Invalid OME-TIFF DimensionOrder.")
        }

        // A single packed RGB channel contributes three samples to SizeC, but
        // advances only one IFD per focal plane/time point.
        let packed = delegate.channels.count == 1 && delegate.channels[0].samplesPerPixel == safeSizeC
        let channelPlanes = packed ? 1 : safeSizeC
        func dimSize(_ axis: Character) -> Int {
            switch axis {
            case "C": return channelPlanes
            case "Z": return safeSizeZ
            case "T": return safeSizeT
            default: return 1
            }
        }

        let d0 = dimSize(axes[0])
        let d1 = dimSize(axes[1])
        let d2 = dimSize(axes[2])
        let (p01, ov1) = d0.multipliedReportingOverflow(by: d1)
        let (totalLogicalPlanes, ov2) = p01.multipliedReportingOverflow(by: d2)
        // A representable plane count bounds every in-range linear index and channel stride.
        guard !ov1, !ov2, totalLogicalPlanes > 0 else {
            throw SlideError.corruptMetadata("OME-TIFF plane dimensions are too large.")
        }
        let logicalSpaceCap = totalLogicalPlanes

        var explicitChannelIFDs: [Int: Int] = [:]
        var explicitAllFirstImageIFDs: Set<Int> = []
        var hasInvalidExplicit = delegate.hasInvalidExplicitTiffData

        if !delegate.rawFirstImageTiffData.isEmpty && !hasInvalidExplicit {
            for entry in delegate.rawFirstImageTiffData {
                if entry.firstC >= channelPlanes || entry.firstZ >= safeSizeZ || entry.firstT >= safeSizeT {
                    hasInvalidExplicit = true
                    break
                }
                let rawCount: Int
                if let explicitPC = entry.planeCount {
                    rawCount = explicitPC
                } else {
                    rawCount = entry.hasExplicitIFD ? 1 : safeTopIFDCount
                }
                if rawCount == 0 { continue }

                // Compute starting linear plane index along DimensionOrder
                func coord(_ axis: Character) -> Int {
                    switch axis {
                    case "C": return entry.firstC
                    case "Z": return entry.firstZ
                    case "T": return entry.firstT
                    default: return 0
                    }
                }
                let startIdx = coord(axes[0]) + coord(axes[1]) * d0 + coord(axes[2]) * d0 * d1
                if startIdx >= logicalSpaceCap {
                    hasInvalidExplicit = true
                    break
                }

                // When PlaneCount was explicitly specified (or IFD explicitly specified), out-of-range IFD is an error.
                // When both IFD & PlaneCount were omitted (<TiffData/>), cap at min(logicalSpaceCap - startIdx, safeTopIFDCount - entry.ifd).
                let isUnboundedDefault = (!entry.hasExplicitIFD && entry.planeCount == nil)
                let maxAvailableIFDs = safeTopIFDCount - entry.ifd
                if maxAvailableIFDs <= 0 {
                    hasInvalidExplicit = true
                    break
                }
                if !isUnboundedDefault && rawCount > maxAvailableIFDs {
                    hasInvalidExplicit = true
                    break
                }

                let effectiveCount = min(rawCount, min(maxAvailableIFDs, logicalSpaceCap - startIdx))
                for step in 0..<effectiveCount {
                    let linear = startIdx + step
                    let c0 = linear % d0
                    let rem = linear / d0
                    let c1 = rem % d1
                    let c2 = rem / d1

                    var ch = 0, z = 0, t = 0
                    for (axis, val) in zip(axes, [c0, c1, c2]) {
                        switch axis {
                        case "C": ch = val
                        case "Z": z = val
                        case "T": t = val
                        default: break
                        }
                    }

                    let mappedIFD = entry.ifd + step
                    explicitAllFirstImageIFDs.insert(mappedIFD)
                    if z == 0 && t == 0 {
                        if let existing = explicitChannelIFDs[ch], existing != mappedIFD {
                            hasInvalidExplicit = true
                            break
                        }
                        explicitChannelIFDs[ch] = mappedIFD
                    }
                }
                if hasInvalidExplicit { break }
            }
        }

        return OMEXMLInfo(
            sizeX: delegate.sizeX,
            sizeY: delegate.sizeY,
            sizeC: safeSizeC,
            sizeZ: safeSizeZ,
            sizeT: safeSizeT,
            dimensionOrder: order,
            hasExplicitTiffData: !delegate.rawFirstImageTiffData.isEmpty,
            hasExternalUUID: delegate.hasExternalUUID,
            hasInvalidExplicitTiffData: hasInvalidExplicit,
            imageCount: max(1, delegate.imageCount),
            explicitChannelIFDs: explicitChannelIFDs,
            explicitAllFirstImageIFDs: explicitAllFirstImageIFDs,
            otherImageIFDs: delegate.otherImageIFDs,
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
