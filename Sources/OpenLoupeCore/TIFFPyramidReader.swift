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
    /// Parsed brightfield RGB ICC color spaces keyed by IFD offset (Tag `34675`), plus base IFD fallback.
    private let ifdRGBColorSpaces: [UInt64: CGColorSpace]
    private let baseRGBColorSpace: CGColorSpace?
    private static let supportedCompressions: Set<UInt16> = [1, 5, 6, 7, 8, 32773, 32946, 33003, 33005, 34712]
    private static let maxICCProfileBytes: UInt64 = 4 * 1024 * 1024
    #if os(iOS)
    private let stripCache = StripDecodeCache(maxBytes: 48 * 1024 * 1024)
    #else
    private let stripCache = StripDecodeCache(maxBytes: 192 * 1024 * 1024)
    #endif
    private let jpegRestartCache = JPEGRestartIndexCache()

    private struct StripKey: Hashable, Sendable {
        let ifdOffset: UInt64
        let stripIndex: Int
        let applyICC: Bool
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

        init(maxBytes: Int) {
            self.maxBytes = maxBytes
        }

        private var generation: UInt64 = 0

        func purge() {
            generation &+= 1
            entries.removeAll()
            currentBytes = 0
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
            let initialGeneration = generation
            inFlight[key] = task
            do {
                let decoded = try await task.value
                inFlight.removeValue(forKey: key)
                guard initialGeneration == generation else { return decoded }
                let cost = max(1, decoded.estimatedByteCost)
                if cost <= maxBytes / 2 {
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
        let chromaSampling: (x: Int, y: Int)?
        let orientation: Int
        let colorMap: [UInt8]

        var swapsAxes: Bool { orientation >= 5 }
        var displayWidth: Int { swapsAxes ? height : width }
        var displayHeight: Int { swapsAxes ? width : height }
        var displayTileWidth: Int { swapsAxes ? virtualTileHeight : virtualTileWidth }
        var displayTileHeight: Int { swapsAxes ? virtualTileWidth : virtualTileHeight }
        var isGray: Bool { samplesPerPixel == 1 && photometric != 3 }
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

        // Shared JPEG tables (Tag 347) & embedded ICC profile (Tag 34675)
        let jpegTables: Data?
        let iccProfileData: Data?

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
            throw SlideError.invalidHeader(
                OpenLoupeLocalization.format("File is too small to be a valid TIFF (%lld bytes).", Int64(file.fileSize))
            )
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
            throw SlideError.invalidHeader(
                OpenLoupeLocalization.format("Invalid TIFF byte-order mark (0x%@).", String(format: "%02X%02X", b0, b1))
            )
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
                if cand >= 12 && file.fileSize >= 16 && cand <= file.fileSize - 16 {
                    firstIFDOffset = cand
                }
            }
        } else if magic == 43 {
            guard headerData.count >= 16 else {
                throw SlideError.invalidHeader(OpenLoupeLocalization.string("Truncated BigTIFF header."))
            }
            let offsetBytes = try hdr.readUInt16(at: 4)
            guard offsetBytes == 8 else {
                throw SlideError.invalidHeader(
                    OpenLoupeLocalization.format("Unsupported BigTIFF offset size (%lld bytes).", Int64(offsetBytes))
                )
            }
            isBig = true
            firstIFDOffset = try hdr.readUInt64(at: 8)
        } else {
            throw SlideError.invalidHeader(
                OpenLoupeLocalization.format("Unknown TIFF magic number (%lld).", Int64(magic))
            )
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
            throw SlideError.corruptMetadata(OpenLoupeLocalization.string("TIFF file contains no readable image directories."))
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
                throw SlideError.unsupportedFormat(OpenLoupeLocalization.string("Multi-file OME-TIFF with external UUID references is not supported."))
            }
            if ome.hasInvalidExplicitTiffData {
                throw SlideError.corruptMetadata(OpenLoupeLocalization.string("OME-TIFF TiffData contains invalid, out-of-range, or conflicting IFD mappings."))
            }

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
                    throw SlideError.corruptMetadata(OpenLoupeLocalization.string("OME-TIFF Image 0 TiffData does not map any valid IFD in this file."))
                }
            } else {
                primaryBaseIFDIndex = 0
            }

            let primaryIFD = topIFDs[primaryBaseIFDIndex]
            let omeMatchesPrimaryDimensions: Bool = {
                guard ome.sizeX > 0 && ome.sizeY > 0 else { return true }
                let matchesRaw = (ome.sizeX == primaryIFD.width && ome.sizeY == primaryIFD.height)
                let matchesDisplay = (ome.sizeX == primaryIFD.displayWidth && ome.sizeY == primaryIFD.displayHeight)
                return matchesRaw || matchesDisplay
            }()
            // Keep mppX/mppY in raw sensor axes here; display-axis swapping happens once at level build time.
            let omeAlreadyInDisplayAxes = primaryIFD.swapsAxes
                && ome.sizeX > 0 && ome.sizeY > 0
                && !(ome.sizeX == primaryIFD.width && ome.sizeY == primaryIFD.height)
                && (ome.sizeX == primaryIFD.displayWidth && ome.sizeY == primaryIFD.displayHeight)
            let trustedOMEMppX: Double?
            let trustedOMEMppY: Double?
            if omeMatchesPrimaryDimensions {
                if omeAlreadyInDisplayAxes {
                    trustedOMEMppX = ome.physicalSizeYUm ?? ome.physicalSizeXUm
                    trustedOMEMppY = ome.physicalSizeXUm ?? ome.physicalSizeYUm
                } else {
                    trustedOMEMppX = ome.physicalSizeXUm
                    trustedOMEMppY = ome.physicalSizeYUm
                }
            } else {
                trustedOMEMppX = nil
                trustedOMEMppY = nil
            }
            // Use the mapped image's tags, never a thumbnail's print resolution.
            // A conflicting TIFF resolution must not override explicit OME calibration,
            // and mismatched OME Pixels dimensions must not supply untrusted calibration.
            let resolution = primaryIFD.mppFromTIFFResolution
            func agrees(_ physical: Double?, _ tagged: Double?) -> Bool {
                guard let physical, let tagged else { return true }
                return abs(physical - tagged) <= physical * 0.005
            }
            let consistent = agrees(trustedOMEMppX, resolution.x) && agrees(trustedOMEMppY, resolution.y)
            mppX = trustedOMEMppX ?? (consistent && omeMatchesPrimaryDimensions ? resolution.x : nil)
            mppY = trustedOMEMppY ?? (consistent && omeMatchesPrimaryDimensions ? resolution.y : nil) ?? mppX
            let baseW = primaryIFD.displayWidth
            let baseH = primaryIFD.displayHeight
            let baseAspect = Double(baseW) / Double(max(1, baseH))

            let candidateTopIFDs: [(index: Int, ifd: TIFFIFD)] = topIFDs.enumerated().compactMap { idx, ifd in
                if ome.imageCount > 1 && ome.otherImageIFDs.contains(idx) {
                    return nil
                }
                return (idx, ifd)
            }
            let baseIFDs = candidateTopIFDs.map(\.ifd).filter { $0.displayWidth == baseW && $0.displayHeight == baseH }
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
            } else if primaryIFD.isGray {
                isFluo = true
            }

            if isFluo && isMultiChannelSeparateIFDs {
                let channelCount = ome.hasExplicitTiffData ? ome.sizeC : min(ome.sizeC, baseIFDs.count)
                if ome.hasExplicitTiffData {
                    guard ome.explicitChannelIFDs.count == channelCount,
                          Set(ome.explicitChannelIFDs.values).count == channelCount else {
                        throw SlideError.corruptMetadata(OpenLoupeLocalization.string("OME-TIFF requires a distinct image plane for each channel at the same Z and T."))
                    }
                }
                let rawStride = ome.channelStride
                if !ome.hasExplicitTiffData && rawStride > 1 && baseIFDs.count < (channelCount - 1) * rawStride + 1 {
                    throw SlideError.corruptMetadata(
                        OpenLoupeLocalization.string("OME-TIFF does not contain enough image planes for its declared Z/T/C dimensions.")
                    )
                }
                let effectiveStride = rawStride

                var selectedBaseIFDs: [TIFFIFD] = []
                selectedBaseIFDs.reserveCapacity(channelCount)
                for c in 0..<channelCount {
                    if ome.hasExplicitTiffData {
                        guard let explicitIdx = ome.explicitChannelIFDs[c],
                              explicitIdx >= 0, explicitIdx < topIFDs.count else {
                            throw SlideError.corruptMetadata(
                                OpenLoupeLocalization.format("OME-TIFF explicit TiffData is missing a valid IFD mapping for channel %lld.", Int64(c))
                            )
                        }
                        let mappedIFD = topIFDs[explicitIdx]
                        guard mappedIFD.displayWidth == baseW && mappedIFD.displayHeight == baseH else {
                            throw SlideError.corruptMetadata(
                                OpenLoupeLocalization.format("OME-TIFF channel %lld dimensions do not match base image dimensions.", Int64(c))
                            )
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

                // Level 0: each channel's base IFD on the same focal plane and time point
                var lvl0: [Int: TIFFIFD] = [:]
                for c in 0..<channelCount { lvl0[c] = selectedBaseIFDs[c] }
                levelMaps.append(lvl0)

                // SubIFD pyramid levels (Bio-Formats / modern OME-TIFF)
                let sortedSubIFDs = selectedBaseIFDs.map { ifd in
                    ifd.subIFDs.sorted { ($0.displayWidth, $0.displayHeight) > ($1.displayWidth, $1.displayHeight) }
                }
                let maxSubLevels = sortedSubIFDs.map(\.count).min() ?? 0
                if maxSubLevels > 0 {
                    for s in 0..<maxSubLevels {
                        var map: [Int: TIFFIFD] = [:]
                        for c in 0..<channelCount {
                            map[c] = sortedSubIFDs[c][s]
                        }
                        levelMaps.append(map)
                    }
                } else if ome.imageCount <= 1 && !ome.hasExplicitTiffData {
                    // Classic single-Image flat OME-TIFF pyramid without explicit TiffData:
                    // group smaller IFDs matching base aspect ratio. Never infer flat pyramids when explicit
                    // TiffData maps L0 channels (could reorder/swap channels on zoom-out) or multiple <Image> exist.
                    let smaller = topIFDs.filter { ifd in
                        guard ifd.displayWidth > 0, ifd.displayHeight > 0, (ifd.displayWidth < baseW || ifd.displayHeight < baseH) else { return false }
                        let aspect = Double(ifd.displayWidth) / Double(ifd.displayHeight)
                        return abs(aspect - baseAspect) / max(baseAspect, 0.01) < 0.08
                    }
                    let grouped = Dictionary(grouping: smaller) { "\($0.displayWidth)x\($0.displayHeight)" }
                    let sortedGroups = grouped.values
                        .filter { $0.count >= (channelCount - 1) * rawStride + 1 }
                        .sorted { ($0.first?.displayWidth ?? 0) > ($1.first?.displayWidth ?? 0) }
                    for group in sortedGroups {
                        var map: [Int: TIFFIFD] = [:]
                        for c in 0..<channelCount {
                            map[c] = group[c * rawStride]
                        }
                        levelMaps.append(map)
                    }
                }
            } else {
                // Single-IFD-per-level (either multi-sample RGB/fluorescence or single grayscale channel)
                let primaryLevels: [TIFFIFD]
                if !primaryIFD.subIFDs.isEmpty {
                    primaryLevels = ([primaryIFD] + primaryIFD.subIFDs).sorted { $0.displayWidth > $1.displayWidth }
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
            pyramidCandidates.sort { $0.displayWidth > $1.displayWidth }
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
            pyramidCandidates.sort { $0.displayWidth > $1.displayWidth }
            levelMaps = pyramidCandidates.map { [0: $0] }
            let res = pyramidCandidates[0].mppFromTIFFResolution
            mppX = res.x
            mppY = res.y ?? res.x
            if let mag = objectiveMag { props["SourceLens"] = "\(mag)×" }
            channels = Self.defaultRGBChannels(bitDepth: pyramidCandidates[0].bitsPerSample)
        } else {
            // Generic TIFF / BigTIFF (supports both brightfield RGB pyramids & multi-page grayscale fluorescence stacks)
            let baseW = topIFDs[0].displayWidth
            let baseH = topIFDs[0].displayHeight
            let sameSizeGray = topIFDs.filter { $0.displayWidth == baseW && $0.displayHeight == baseH && $0.isGray }

            if sameSizeGray.count > 1 && topIFDs[0].isGray {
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
                let sortedSubIFDs = sameSizeGray.map { ifd in
                    ifd.subIFDs.sorted { ($0.displayWidth, $0.displayHeight) > ($1.displayWidth, $1.displayHeight) }
                }
                let maxSub = sortedSubIFDs.map(\.count).min() ?? 0
                for s in 0..<maxSub {
                    var map: [Int: TIFFIFD] = [:]
                    for c in 0..<sortedSubIFDs.count {
                        map[c] = sortedSubIFDs[c][s]
                    }
                    levelMaps.append(map)
                }
            } else {
                let primaryLevels = Self.extractSingleGroupPyramid(from: topIFDs)
                levelMaps = primaryLevels.map { [0: $0] }
                if primaryLevels[0].isGray {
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
            throw SlideError.corruptMetadata(OpenLoupeLocalization.string("No pyramid image levels were found in this TIFF file."))
        }

        // Build PyramidLevel descriptors
        var levels: [PyramidLevel] = []
        if baseIFD.swapsAxes { swap(&mppX, &mppY) }
        let baseW = baseIFD.displayWidth
        for (idx, map) in levelMaps.enumerated() {
            guard let refIFD = map[0] ?? map.values.first else { continue }
            // Only the byte-stream path unpacks samples directly. Container codecs
            // decode their own bit depths. Unrelated label/preview IFDs are not slide planes.
            for ifd in map.values {
                guard ifd.width > 0, ifd.height > 0 else {
                    throw SlideError.corruptMetadata(OpenLoupeLocalization.string("Missing TIFF image dimensions."))
                }
                guard ifd.displayWidth == refIFD.displayWidth, ifd.displayHeight == refIFD.displayHeight else {
                    throw SlideError.corruptMetadata(OpenLoupeLocalization.string("Channel dimensions differ within a TIFF level."))
                }
                guard Self.supportedCompressions.contains(ifd.compression) else {
                    throw SlideError.unsupportedCompression(
                        OpenLoupeLocalization.format(
                            "TIFF compression '%@' (code %lld) is not supported.",
                            Self.compressionName(ifd.compression),
                            Int64(ifd.compression)
                        )
                    )
                }
                if ifd.photometric == 3 {
                    guard ifd.usesByteStreamCodec, ifd.samplesPerPixel == 1,
                          [8, 16].contains(ifd.bitsPerSample), ifd.colorMap.count == 3 * (1 << ifd.bitsPerSample) else {
                        throw SlideError.unsupportedFormat(OpenLoupeLocalization.string("Invalid or unsupported TIFF color map."))
                    }
                }
                if ifd.photometric == 5 && ifd.usesByteStreamCodec && ifd.samplesPerPixel != 4 {
                    throw SlideError.unsupportedFormat(OpenLoupeLocalization.string("Expected four CMYK samples per pixel."))
                }
                if ifd.usesByteStreamCodec {
                    if ifd.photometric == 6, let sampling = ifd.chromaSampling,
                       sampling.x != 1 || sampling.y != 1 {
                        guard ifd.planarConfiguration == 1, ifd.samplesPerPixel == 3, ifd.predictor == 1 else {
                            throw SlideError.unsupportedFormat(OpenLoupeLocalization.string("Unsupported subsampled TIFF YCbCr layout."))
                        }
                    }
                    guard ifd.hasUniformUnsignedSamples, ifd.bitsPerSample == 8 || ifd.bitsPerSample == 16 else {
                        throw SlideError.unsupportedFormat(OpenLoupeLocalization.string(
                            "TIFF pixel data must use unsigned 8-bit or 16-bit samples."
                        ))
                    }
                } else if ifd.planarConfiguration == 2 {
                    // Compressed multi-plane TIFFs decode each plane independently into a shared
                    // unsigned 8-bit or 16-bit buffer, so sample format and bit depth must be uniform.
                    guard ifd.hasUniformUnsignedSamples, ifd.bitsPerSample == 8 || ifd.bitsPerSample == 16 else {
                        throw SlideError.unsupportedFormat(OpenLoupeLocalization.string(
                            "TIFF pixel data must use unsigned 8-bit or 16-bit samples."
                        ))
                    }
                }
            }
            let ds = max(1.0, Double(baseW) / Double(max(1, refIFD.displayWidth)))
            let dsY = max(1.0, Double(baseIFD.displayHeight) / Double(refIFD.displayHeight))
            levels.append(PyramidLevel(
                index: idx,
                width: refIFD.displayWidth,
                height: refIFD.displayHeight,
                downsample: ds, downsampleY: dsY,
                tileWidth: refIFD.displayTileWidth,
                tileHeight: refIFD.displayTileHeight,
                micronsPerPixelX: mppX.map { $0 * ds },
                micronsPerPixelY: (mppY ?? mppX).map { $0 * dsY }
            ))
        }

        self.levelIFDs = levelMaps
        self.associatedIFDs = assocMap
        self.isFluorescence = isFluo

        // Parse embedded ICC profiles (Tag 34675) for brightfield color management only.
        // Fluorescence channels must preserve raw sensor intensities without ColorSync transforms.
        var parsedColorSpaces: [UInt64: CGColorSpace] = [:]
        if !isFluo {
            let allBrightfieldIFDs = levelMaps.flatMap { $0.values } + Array(assocMap.values)
            for ifd in allBrightfieldIFDs {
                if let iccData = ifd.iccProfileData,
                   parsedColorSpaces[ifd.offset] == nil,
                   let cs = CGColorSpace(iccData: iccData as CFData),
                   cs.model == .rgb {
                    parsedColorSpaces[ifd.offset] = cs
                }
            }
        }
        self.ifdRGBColorSpaces = parsedColorSpaces
        self.baseRGBColorSpace = parsedColorSpaces[baseIFD.offset]

        let pyramidIFDs = levelMaps.flatMap { $0.values }
        let hasPyramidICC = !isFluo && pyramidIFDs.contains { ifd in
            if parsedColorSpaces[ifd.offset] != nil { return true }
            if let tables = ifd.jpegTables, ImageCodec.hasEmbeddedICCProfile(tables) { return true }
            return Self.probeCompressedContainerICC(in: ifd, file: file)
        }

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
            hasEmbeddedICCProfile: hasPyramidICC,
            properties: props
        )
    }

    // MARK: - SlideReader

    public func purgeDecodedImages() async {
        await stripCache.purge()
    }

    public func readTile(level: Int, col: Int, row: Int, planeGroup: Int) async throws -> DecodedTile? {
        try await readTile(level: level, col: col, row: row, planeGroup: planeGroup, applyEmbeddedICCProfile: true)
    }

    public func readTile(
        level: Int,
        col: Int,
        row: Int,
        planeGroup: Int,
        applyEmbeddedICCProfile: Bool
    ) async throws -> DecodedTile? {
        guard level >= 0, level < levelIFDs.count,
              let ifd = levelIFDs[level][planeGroup] else {
            return nil
        }

        let grid = metadata.levels[level]
        guard col >= 0, row >= 0, col < grid.tilesX, row < grid.tilesY else { return nil }
        let tile: DecodedTile?
        if ifd.orientation == 1 && grid.tileWidth == ifd.virtualTileWidth && grid.tileHeight == ifd.virtualTileHeight {
            tile = try await readNativeTile(ifd, col: col, row: row, applyICC: applyEmbeddedICCProfile)
        } else {
            tile = try await readDisplayTile(ifd, col: col, row: row, width: grid.tileWidth, height: grid.tileHeight, applyICC: applyEmbeddedICCProfile)
        }
        // A monochrome scanner level still participates in the brightfield pipeline.
        guard !isFluorescence, ifd.isGray, let tile, let gray = tile.channelPlane(componentIndex: 0) else { return tile }
        let count = try Self.checkedProduct([tile.width, tile.height, 4], maxValue: Self.maxDecodedBlockBytes)
        let step = gray.bitDepth > 8 ? 2 : 1
        var rgba = Data(repeating: 255, count: count)
        gray.data.withUnsafeBytes { (src: UnsafeRawBufferPointer) in
            rgba.withUnsafeMutableBytes { (dst: UnsafeMutableRawBufferPointer) in
                for i in 0..<min(count / 4, src.count / step) {
                    let v = src[i * step + step - 1]
                    dst[i * 4] = v
                    dst[i * 4 + 1] = v
                    dst[i * 4 + 2] = v
                }
            }
        }
        return .rgba8(width: tile.width, height: tile.height, data: rgba)
    }

    /// Each plane may have its own storage grid. Map the requested display rectangle
    /// back to native coordinates before decoding, excluding padding at image edges.
    private func readDisplayTile(_ ifd: TIFFIFD, col: Int, row: Int, width: Int, height: Int, applyICC: Bool) async throws -> DecodedTile? {
        let flipX = [2, 3, 6, 7].contains(ifd.orientation)
        let flipY = [3, 4, 7, 8].contains(ifd.orientation)
        let x = col * width, y = row * height
        let w = min(width, ifd.displayWidth - x), h = min(height, ifd.displayHeight - y)
        guard w > 0, h > 0 else { return nil }
        let u = flipX ? ifd.displayWidth - x - w : x
        let v = flipY ? ifd.displayHeight - y - h : y
        let sx = ifd.swapsAxes ? v : u, sy = ifd.swapsAxes ? u : v
        let ex = sx + (ifd.swapsAxes ? h : w), ey = sy + (ifd.swapsAxes ? w : h)
        let tw = ifd.virtualTileWidth, th = ifd.virtualTileHeight
        var planes: [Data] = []
        var pixelBytes = 0
        var planar = false
        for r in (sy / th)...((ey - 1) / th) {
            for c in (sx / tw)...((ex - 1) / tw) {
                try Task.checkCancellation()
                guard let tile = try await readNativeTile(ifd, col: c, row: r, applyICC: applyICC) else { continue }
                let sources: [Data], bytes: Int, isPlanar: Bool
                switch tile {
                case .rgba8(_, _, let data): (sources, bytes, isPlanar) = ([data], 4, false)
                case .gray8(_, _, let data): (sources, bytes, isPlanar) = ([data], 1, false)
                case .gray16(_, _, let data): (sources, bytes, isPlanar) = ([data], 2, false)
                case .planar8(_, _, let data): (sources, bytes, isPlanar) = (data, 1, true)
                case .planar16(_, _, let data): (sources, bytes, isPlanar) = (data, 2, true)
                }
                if planes.isEmpty {
                    guard !sources.isEmpty else { continue }
                    pixelBytes = bytes
                    planar = isPlanar
                    let size = try Self.checkedProduct([width, height, bytes], maxValue: Self.maxDecodedBlockBytes / sources.count)
                    planes = Array(repeating: Data(repeating: bytes == 4 ? 255 : 0, count: size), count: sources.count)
                }
                guard pixelBytes == bytes, sources.count == planes.count, isPlanar == planar else {
                    throw SlideError.corruptMetadata(OpenLoupeLocalization.string("Inconsistent tile samples in TIFF plane."))
                }
                let ox = c * tw, oy = r * th
                let left = max(sx, ox), top = max(sy, oy)
                let right = min(ex, ox + min(tw, tile.width)), bottom = min(ey, oy + min(th, tile.height))
                guard left < right, top < bottom else { continue }
                let xStep = ifd.swapsAxes ? (flipY ? -width : width) : (flipX ? -1 : 1)
                for (i, source) in sources.enumerated() {
                    guard source.count >= tile.width * tile.height * bytes else {
                        throw SlideError.decodingFailure(OpenLoupeLocalization.string("Truncated TIFF pixel buffer."))
                    }
                    source.withUnsafeBytes { src in
                        planes[i].withUnsafeMutableBytes { dst in
                            guard let input = src.baseAddress, let output = dst.baseAddress else { return }
                            for j in top..<bottom {
                                let dx = (ifd.swapsAxes ? j : left) - u
                                let dy = (ifd.swapsAxes ? left : j) - v
                                let start = (flipY ? h - 1 - dy : dy) * width + (flipX ? w - 1 - dx : dx)
                                let offset = (j - oy) * tile.width + left - ox
                                if xStep == 1 {
                                    memcpy(output + start * bytes, input + offset * bytes, (right - left) * bytes)
                                } else {
                                    for k in 0..<(right - left) {
                                        memcpy(output + (start + k * xStep) * bytes, input + (offset + k) * bytes, bytes)
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
        guard let first = planes.first else { return nil }
        if pixelBytes == 4 { return .rgba8(width: width, height: height, data: first) }
        if planar {
            return pixelBytes == 2 ? .planar16(width: width, height: height, planes: planes)
                                   : .planar8(width: width, height: height, planes: planes)
        }
        return pixelBytes == 2 ? .gray16(width: width, height: height, data: first)
                               : .gray8(width: width, height: height, data: first)
    }

    private func readNativeTile(_ ifd: TIFFIFD, col: Int, row: Int, applyICC: Bool) async throws -> DecodedTile? {
        if ifd.isTiled {
            let tilesX = (ifd.width + ifd.tileWidth - 1) / ifd.tileWidth
            let tilesY = (ifd.height + ifd.tileHeight - 1) / ifd.tileHeight
            guard col >= 0, row >= 0, col < tilesX, row < tilesY else { return nil }
            let baseIndex = row * tilesX + col

            if ifd.planarConfiguration == 2 && ifd.samplesPerPixel > 1 {
                let spp = ifd.samplesPerPixel
                let tilesPerPlane = try Self.checkedProduct([tilesX, tilesY], maxValue: 100_000_000)
                let bytesPerSample = ifd.bitsPerSample > 8 ? 2 : 1
                let (planeByteLen, _) = try Self.checkedAggregatePlanarBytes(
                    planeCount: spp,
                    blockWidth: ifd.tileWidth,
                    blockHeight: ifd.tileHeight,
                    bytesPerSample: bytesPerSample,
                    enforceBrightfieldRGBA: !isFluorescence
                )
                var planes: [Data] = []
                planes.reserveCapacity(spp)
                var hasAnyData = false
                for c in 0..<spp {
                    let tileIndex = c * tilesPerPlane + baseIndex
                    guard tileIndex < ifd.tileOffsets.count, tileIndex < ifd.tileByteCounts.count else {
                        throw SlideError.corruptMetadata(
                            OpenLoupeLocalization.string("TIFF tile offset table is truncated.")
                        )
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
                return combinePlanarSamplePlanes(planes, width: ifd.tileWidth, height: ifd.tileHeight, ifd: ifd, applyICC: applyICC)
            }

            guard baseIndex < ifd.tileOffsets.count, baseIndex < ifd.tileByteCounts.count else {
                throw SlideError.corruptMetadata(
                    OpenLoupeLocalization.string("TIFF tile offset table is truncated.")
                )
            }
            let offset = ifd.tileOffsets[baseIndex]
            let byteCount = try Self.checkedByteCount(ifd.tileByteCounts[baseIndex])
            if byteCount == 0 {
                return nil
            }
            let raw = try file.read(offset: offset, length: byteCount)
            return try decodeBlock(raw: raw, ifd: ifd, blockWidth: ifd.tileWidth, blockHeight: ifd.tileHeight, applyICC: applyICC)
        } else {
            // Stripped IFD: synthesize virtual tile `(col, row)` using coalesced strip cache or NDPI restart slicing
            return try await readStrippedVirtualTile(ifd: ifd, col: col, row: row, applyICC: applyICC)
        }
    }

    public func readAssociatedImage(_ kind: AssociatedImageKind) async throws -> CGImage? {
        guard let ifd = associatedIFDs[kind] else { return nil }
        return try await renderFullIFDToCGImage(ifd)
    }

    // MARK: - Block & Strip Decoding

    // JPEG codestreams do not carry the enclosing TIFF's WhiteIsZero tag.
    private func decodeGrayImage(_ data: Data, ifd: TIFFIFD) throws -> DecodedTile {
        let tile = try ImageCodec.decodeToGrayscale(data)
        guard ifd.photometric == 0, var plane = tile.channelPlane(componentIndex: 0) else { return tile }
        plane.data.withUnsafeMutableBytes { (bytes: UnsafeMutableRawBufferPointer) in
            for i in bytes.indices { bytes[i] = ~bytes[i] }
        }
        return plane.bitDepth > 8 ? .gray16(width: tile.width, height: tile.height, data: plane.data)
                                   : .gray8(width: tile.width, height: tile.height, data: plane.data)
    }

    private func brightfieldICCColorSpace(for ifd: TIFFIFD, inheritBase: Bool = true) -> CGColorSpace? {
        guard !isFluorescence else { return nil }
        if let specific = ifdRGBColorSpaces[ifd.offset] {
            return specific
        }
        return inheritBase ? baseRGBColorSpace : nil
    }

    private func applyBrightfieldICCIfNeeded(_ rgba: inout Data, width: Int, height: Int, ifd: TIFFIFD, applyICC: Bool) {
        guard applyICC, let icc = brightfieldICCColorSpace(for: ifd) else { return }
        rgba = ImageCodec.convertRGBA8ColorSpace(
            rgba,
            width: width,
            height: height,
            from: icc,
            to: SlideCompositor.outputColorSpace
        )
    }

    private func decodeBlock(raw: Data, ifd: TIFFIFD, blockWidth: Int, blockHeight: Int, applyICC: Bool) throws -> DecodedTile {
        let comp = ifd.compression
        let spp = max(1, ifd.samplesPerPixel)
        let bps = ifd.bitsPerSample

        func validateDecodedDimensions(_ tile: DecodedTile) throws -> DecodedTile {
            let validDims: Bool
            if ifd.isTiled {
                validDims = (tile.width == blockWidth && tile.height == blockHeight)
            } else {
                validDims = (tile.width == blockWidth && tile.height >= blockHeight && tile.height <= max(blockHeight, ifd.rowsPerStrip))
            }
            guard validDims else {
                throw SlideError.decodingFailure(
                    OpenLoupeLocalization.format(
                        "Decoded TIFF block dimensions (%lld×%lld) do not match declared dimensions (%lld×%lld).",
                        Int64(tile.width), Int64(tile.height), Int64(blockWidth), Int64(blockHeight)
                    )
                )
            }
            return tile
        }

        // Compressed image container codecs (JPEG, JPEG 2000)
        if comp == 7 || comp == 6 {
            let merged = ImageCodec.mergeTIFFJPEGTables(
                tables: ifd.jpegTables,
                tileData: raw,
                photometric: ifd.photometric,
                samplesPerPixel: spp
            )
            if spp == 1 {
                return try validateDecodedDimensions(try decodeGrayImage(merged, ifd: ifd))
            } else if isFluorescence {
                let (w, h, planes) = try ImageCodec.decodeToPlanarRGB8(merged)
                return try validateDecodedDimensions(.planar8(width: w, height: h, planes: planes))
            } else {
                let hasContainerICC = ImageCodec.hasEmbeddedICCProfile(merged)
                var (w, h, rgba) = try ImageCodec.decodeToRGBA8(
                    merged,
                    convertRawJ2KYCbCr: false,
                    targetColorSpace: (applyICC && hasContainerICC) ? SlideCompositor.outputColorSpace : nil,
                    ignoreEmbeddedColorSpace: !applyICC && hasContainerICC
                )
                if !hasContainerICC {
                    applyBrightfieldICCIfNeeded(&rgba, width: w, height: h, ifd: ifd, applyICC: applyICC)
                }
                return try validateDecodedDimensions(.rgba8(width: w, height: h, data: rgba))
            }
        }

        if comp == 33003 || comp == 33005 || comp == 34712 {
            let isJ2KYCbCr = (comp == 33003) || (ifd.photometric == 6)
            let wrapped = ImageCodec.wrapRawJ2KInJP2(raw, isYCbCr: isJ2KYCbCr)
            if spp == 1 {
                return try validateDecodedDimensions(try decodeGrayImage(wrapped, ifd: ifd))
            } else if isFluorescence {
                return try validateDecodedDimensions(try ImageCodec.decodeToPlanarFluorescence(wrapped, expectedChannels: spp))
            } else {
                let hasContainerICC = ImageCodec.hasEmbeddedICCProfile(wrapped)
                var (w, h, rgba) = try ImageCodec.decodeToRGBA8(
                    wrapped,
                    convertRawJ2KYCbCr: false,
                    targetColorSpace: (applyICC && hasContainerICC) ? SlideCompositor.outputColorSpace : nil,
                    ignoreEmbeddedColorSpace: !applyICC && hasContainerICC
                )
                if !hasContainerICC {
                    applyBrightfieldICCIfNeeded(&rgba, width: w, height: h, ifd: ifd, applyICC: applyICC)
                }
                return try validateDecodedDimensions(.rgba8(width: w, height: h, data: rgba))
            }
        }

        // Byte-stream codecs (Uncompressed, LZW, Deflate/Zlib, PackBits)
        let bytesPerSample = max(1, (bps + 7) / 8)
        let fullBytes = try Self.checkedProduct([blockWidth, blockHeight, spp, bytesPerSample], maxValue: Self.maxDecodedBlockBytes)
        let sampling = ifd.chromaSampling ?? (x: 2, y: 2)
        let grouped = ifd.photometric == 6 && spp == 3 && ifd.predictor == 1 && (sampling.x > 1 || sampling.y > 1)
        let groupSize = sampling.x * sampling.y + 2
        let packedBytes = grouped ? try Self.checkedProduct([
            (blockWidth + sampling.x - 1) / sampling.x, (blockHeight + sampling.y - 1) / sampling.y,
            groupSize, bytesPerSample
        ], maxValue: Self.maxDecodedBlockBytes) : fullBytes
        let expectedBytes = ifd.chromaSampling == nil ? max(fullBytes, packedBytes) : packedBytes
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
            throw SlideError.unsupportedCompression(
                OpenLoupeLocalization.format(
                    "TIFF compression '%@' (code %lld) is not supported.",
                    Self.compressionName(comp),
                    Int64(comp)
                )
            )
        }

        // A clump contains X*Y luma values and a shared Cb/Cr pair, including
        // padding at the right and bottom. Some ungrouped writers omit tag 530.
        if grouped && !(ifd.chromaSampling == nil && decoded.count == fullBytes && packedBytes != fullBytes) {
            guard decoded.count >= packedBytes else {
                throw SlideError.decodingFailure(OpenLoupeLocalization.string("Truncated TIFF YCbCr data."))
            }
            let count = try Self.checkedProduct([blockWidth, blockHeight, 4], maxValue: Self.maxDecodedBlockBytes)
            var rgba = Data(repeating: 255, count: count)
            let high = bps == 16 && isLittleEndian ? 1 : 0
            decoded.withUnsafeBytes { (src: UnsafeRawBufferPointer) in
                rgba.withUnsafeMutableBytes { (dst: UnsafeMutableRawBufferPointer) in
                    var base = high
                    for y in stride(from: 0, to: blockHeight, by: sampling.y) {
                        for x in stride(from: 0, to: blockWidth, by: sampling.x) {
                            let chroma = base + (groupSize - 2) * bytesPerSample
                            for j in 0..<min(sampling.y, blockHeight - y) {
                                for i in 0..<min(sampling.x, blockWidth - x) {
                                    let p = 4 * ((y + j) * blockWidth + x + i)
                                    dst[p] = src[base + (j * sampling.x + i) * bytesPerSample]
                                    dst[p + 1] = src[chroma]
                                    dst[p + 2] = src[chroma + bytesPerSample]
                                }
                            }
                            base += groupSize * bytesPerSample
                        }
                    }
                }
            }
            convertPhotometric(&rgba, ifd: ifd)
            applyBrightfieldICCIfNeeded(&rgba, width: blockWidth, height: blockHeight, ifd: ifd, applyICC: applyICC)
            return .rgba8(width: blockWidth, height: blockHeight, data: rgba)
        }
        guard decoded.count >= fullBytes else {
            throw SlideError.decodingFailure(
                OpenLoupeLocalization.format(
                    "Truncated TIFF pixel block (%lld of %lld bytes).",
                    Int64(decoded.count),
                    Int64(fullBytes)
                )
            )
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

        return packRawPixels(decoded, width: blockWidth, height: blockHeight, ifd: ifd, applyICC: applyICC)
    }

    /// Decodes a single sample plane (used for `PlanarConfiguration == 2` tiled or stripped TIFFs)
    /// into normalized 8-bit or little-endian 16-bit grayscale intensity bytes.
    private func decodeSinglePlaneBlock(raw: Data, ifd: TIFFIFD, blockWidth: Int, blockHeight: Int) throws -> Data {
        guard ifd.hasUniformUnsignedSamples, ifd.bitsPerSample == 8 || ifd.bitsPerSample == 16 else {
            throw SlideError.unsupportedFormat(OpenLoupeLocalization.string(
                "TIFF pixel data must use unsigned 8-bit or 16-bit samples."
            ))
        }
        let comp = ifd.compression
        let bps = ifd.bitsPerSample
        let is16 = bps > 8

        if comp == 7 || comp == 6 {
            let merged = ImageCodec.mergeTIFFJPEGTables(
                tables: ifd.jpegTables,
                tileData: raw,
                photometric: 1,
                samplesPerPixel: 1
            )
            let gray = try decodeGrayImage(merged, ifd: ifd)
            return try validateAndExtractSinglePlaneBuffer(gray, ifd: ifd, blockWidth: blockWidth, blockHeight: blockHeight)
        }

        if comp == 33003 || comp == 33005 || comp == 34712 {
            let wrapped = ImageCodec.wrapRawJ2KInJP2(raw, isYCbCr: false)
            let gray = try decodeGrayImage(wrapped, ifd: ifd)
            return try validateAndExtractSinglePlaneBuffer(gray, ifd: ifd, blockWidth: blockWidth, blockHeight: blockHeight)
        }

        let bytesPerSample = max(1, (bps + 7) / 8)
        let expectedBytes = try Self.checkedProduct([blockWidth, blockHeight, bytesPerSample], maxValue: Self.maxDecodedBlockBytes)
        let pixelCount = blockWidth * blockHeight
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
            throw SlideError.unsupportedCompression(
                OpenLoupeLocalization.format(
                    "TIFF compression '%@' (code %lld) is not supported.",
                    Self.compressionName(comp),
                    Int64(comp)
                )
            )
        }

        guard decoded.count >= expectedBytes else {
            throw SlideError.decodingFailure(
                OpenLoupeLocalization.format(
                    "Truncated TIFF pixel block (%lld of %lld bytes).",
                    Int64(decoded.count),
                    Int64(expectedBytes)
                )
            )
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

    private func validateAndExtractSinglePlaneBuffer(
        _ tile: DecodedTile,
        ifd: TIFFIFD,
        blockWidth: Int,
        blockHeight: Int
    ) throws -> Data {
        let validDims: Bool
        if ifd.isTiled {
            validDims = (tile.width == blockWidth && tile.height == blockHeight)
        } else {
            validDims = (tile.width == blockWidth && tile.height >= blockHeight && tile.height <= max(blockHeight, ifd.rowsPerStrip))
        }
        guard validDims else {
            throw SlideError.decodingFailure(
                OpenLoupeLocalization.format(
                    "Decoded TIFF block dimensions (%lld×%lld) do not match declared dimensions (%lld×%lld).",
                    Int64(tile.width), Int64(tile.height), Int64(blockWidth), Int64(blockHeight)
                )
            )
        }
        guard let plane = tile.channelPlane(componentIndex: 0) else {
            throw SlideError.decodingFailure(OpenLoupeLocalization.string("Decoded image tile is empty."))
        }
        guard plane.bitDepth == ifd.bitsPerSample else {
            throw SlideError.decodingFailure(
                OpenLoupeLocalization.format(
                    "Decoded TIFF block bit depth (%lld-bit) does not match declared bit depth (%lld-bit).",
                    Int64(plane.bitDepth), Int64(ifd.bitsPerSample)
                )
            )
        }
        let bytesPerSample = ifd.bitsPerSample == 16 ? 2 : 1
        let targetBytes = try Self.checkedProduct([blockWidth, blockHeight, bytesPerSample], maxValue: Self.maxDecodedBlockBytes)
        let decodedBytes = try Self.checkedProduct([tile.width, tile.height, bytesPerSample], maxValue: Self.maxDecodedBlockBytes)
        guard plane.data.count >= decodedBytes, plane.data.count >= targetBytes else {
            throw SlideError.decodingFailure(
                OpenLoupeLocalization.format(
                    "Truncated TIFF pixel block (%lld of %lld bytes).",
                    Int64(plane.data.count),
                    Int64(targetBytes)
                )
            )
        }
        if plane.data.count == targetBytes {
            return plane.data
        }
        return Data(plane.data.prefix(targetBytes))
    }

    private func combinePlanarSamplePlanes(_ planes: [Data], width: Int, height: Int, ifd: TIFFIFD, applyICC: Bool) -> DecodedTile {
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
            if spp == 1 || (spp == 2 && ifd.photometric <= 1) {
                for i in 0..<pixelCount {
                    let v = d[i * 4]
                    d[i * 4 + 1] = v
                    d[i * 4 + 2] = v
                }
            }
        }
        convertPhotometric(&rgba, ifd: ifd)
        applyBrightfieldICCIfNeeded(&rgba, width: width, height: height, ifd: ifd, applyICC: applyICC)
        return .rgba8(width: width, height: height, data: rgba)
    }

    private func convertPhotometric(_ rgba: inout Data, ifd: TIFFIFD) {
        if ifd.photometric == 6 {
            ImageCodec.convertYCbCrToRGBInPlace(&rgba, pixelCount: rgba.count / 4)
        } else if ifd.photometric == 5 {
            // The fourth separated sample is black ink, not transparency.
            rgba.withUnsafeMutableBytes { (bytes: UnsafeMutableRawBufferPointer) in
                for i in stride(from: 0, to: bytes.count, by: 4) {
                    let white = 255 - Int(bytes[i + 3])
                    for c in 0..<3 { bytes[i + c] = UInt8(((255 - Int(bytes[i + c])) * white + 127) / 255) }
                    bytes[i + 3] = 255
                }
            }
        }
    }

    private func packRawPixels(_ raw: Data, width: Int, height: Int, ifd: TIFFIFD, applyICC: Bool) -> DecodedTile {
        let spp = max(1, ifd.samplesPerPixel)
        let bps = ifd.bitsPerSample
        let pixelCount = width * height
        let invert = (ifd.photometric == 0)

        if ifd.photometric == 3, spp == 1, [8, 16].contains(bps), ifd.colorMap.count == 3 * (1 << bps) {
            let entries = 1 << bps
            var rgba = Data(repeating: 255, count: pixelCount * 4)
            rgba.withUnsafeMutableBytes { (out: UnsafeMutableRawBufferPointer) in
                raw.withUnsafeBytes { (src: UnsafeRawBufferPointer) in
                    for i in 0..<min(pixelCount, raw.count / (bps / 8)) {
                        let index = bps == 8 ? Int(src[i]) :
                            Int(src[2 * i + (isLittleEndian ? 0 : 1)]) + 256 * Int(src[2 * i + (isLittleEndian ? 1 : 0)])
                        for c in 0..<3 { out[4 * i + c] = ifd.colorMap[c * entries + index] }
                    }
                }
            }
            applyBrightfieldICCIfNeeded(&rgba, width: width, height: height, ifd: ifd, applyICC: applyICC)
            return .rgba8(width: width, height: height, data: rgba)
        }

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
                    if spp == 2 && ifd.photometric <= 1 {
                        // Grayscale plus an extra sample. Never treat alpha as green.
                        let high = bps == 16 && isLittleEndian ? 1 : 0
                        let gray = s[i * spp * bytesPerSample + high]
                        let value = invert ? ~gray : gray
                        d[dst] = value
                        d[dst + 1] = value
                        d[dst + 2] = value
                        d[dst + 3] = 255
                    } else if bps == 16 {
                        let base = i * spp * 2
                        let hiOff = isLittleEndian ? 1 : 0
                        d[dst] = s[base + hiOff]
                        d[dst + 1] = spp > 1 ? s[base + 2 + hiOff] : d[dst]
                        d[dst + 2] = spp > 2 ? s[base + 4 + hiOff] : d[dst]
                        d[dst + 3] = ifd.photometric == 5 && spp >= 4 ? s[base + 6 + hiOff] : 255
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
        convertPhotometric(&rgba, ifd: ifd)
        applyBrightfieldICCIfNeeded(&rgba, width: width, height: height, ifd: ifd, applyICC: applyICC)
        return .rgba8(width: width, height: height, data: rgba)
    }

    private func readStrippedVirtualTile(ifd: TIFFIFD, col: Int, row: Int, applyICC: Bool) async throws -> DecodedTile? {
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
        guard stripsPerPlane > 0 else { return nil }

        let firstStrip = y0 / rps
        let lastStrip = min(stripsPerPlane - 1, (y0 + copyH - 1) / rps)
        guard firstStrip <= lastStrip else { return nil }

        // Stream strips one at a time directly into the cropped virtual tile buffer so peak memory
        // stays O(virtualTile + singleStrip) and every strip's pixel format / bit depth is strictly validated.
        enum VirtualAccumulator {
            case rgba8(Data)
            case gray8(Data)
            case gray16(Data)
            case planar8([Data])
            case planar16([Data])
        }
        var accumulator: VirtualAccumulator? = nil

        func appendStripSlice(originX: Int, originY: Int, stripH: Int, tile: DecodedTile) throws {
            let sw = tile.width
            let sh = tile.height
            guard sw > 0, sh > 0 else {
                throw SlideError.decodingFailure(OpenLoupeLocalization.string("Decoded TIFF strip is empty."))
            }
            let yStart = max(y0, originY)
            let yEnd = min(y0 + copyH, originY + min(stripH, sh))
            let localX0 = x0 - originX
            let wToCopy = min(copyW, max(0, sw - localX0))

            if accumulator == nil {
                switch tile {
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
                    accumulator = .rgba8(outRGBA)
                case .gray8:
                    accumulator = .gray8(Data(repeating: isFluorescence ? 0 : 255, count: tw * th))
                case .gray16:
                    accumulator = .gray16(Data(repeating: isFluorescence ? 0 : 255, count: tw * th * 2))
                case .planar8(_, _, let firstPlanes):
                    accumulator = .planar8((0..<firstPlanes.count).map { _ in Data(count: tw * th) })
                case .planar16(_, _, let firstPlanes):
                    accumulator = .planar16((0..<firstPlanes.count).map { _ in Data(count: tw * th * 2) })
                }
            }

            switch (accumulator, tile) {
            case (.rgba8(var outRGBA), .rgba8(_, _, let sData)):
                let needed = try Self.checkedProduct([sw, sh, 4], maxValue: Self.maxDecodedBlockBytes)
                guard sData.count >= needed else {
                    throw SlideError.decodingFailure(OpenLoupeLocalization.string("TIFF strip buffer is truncated."))
                }
                if yStart < yEnd, localX0 >= 0, wToCopy > 0 {
                    sData.withUnsafeBytes { sRaw in
                        outRGBA.withUnsafeMutableBytes { dRaw in
                            guard let s = sRaw.baseAddress?.assumingMemoryBound(to: UInt8.self),
                                  let d = dRaw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                            for y in yStart..<yEnd {
                                let sy = y - originY
                                let dy = y - y0
                                memcpy(d.advanced(by: dy * tw * 4), s.advanced(by: (sy * sw + localX0) * 4), wToCopy * 4)
                            }
                        }
                    }
                }
                accumulator = .rgba8(outRGBA)

            case (.gray8(var outData), .gray8(_, _, let sData)):
                let needed = try Self.checkedProduct([sw, sh], maxValue: Self.maxDecodedBlockBytes)
                guard sData.count >= needed else {
                    throw SlideError.decodingFailure(OpenLoupeLocalization.string("TIFF strip buffer is truncated."))
                }
                if yStart < yEnd, localX0 >= 0, wToCopy > 0 {
                    sData.withUnsafeBytes { sRaw in
                        outData.withUnsafeMutableBytes { dRaw in
                            guard let s = sRaw.baseAddress?.assumingMemoryBound(to: UInt8.self),
                                  let d = dRaw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                            for y in yStart..<yEnd {
                                let sy = y - originY
                                let dy = y - y0
                                memcpy(d.advanced(by: dy * tw), s.advanced(by: sy * sw + localX0), wToCopy)
                            }
                        }
                    }
                }
                accumulator = .gray8(outData)

            case (.gray16(var outData), .gray16(_, _, let sData)):
                let needed = try Self.checkedProduct([sw, sh, 2], maxValue: Self.maxDecodedBlockBytes)
                guard sData.count >= needed else {
                    throw SlideError.decodingFailure(OpenLoupeLocalization.string("TIFF strip buffer is truncated."))
                }
                if yStart < yEnd, localX0 >= 0, wToCopy > 0 {
                    sData.withUnsafeBytes { sRaw in
                        outData.withUnsafeMutableBytes { dRaw in
                            guard let s = sRaw.baseAddress?.assumingMemoryBound(to: UInt8.self),
                                  let d = dRaw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                            for y in yStart..<yEnd {
                                let sy = y - originY
                                let dy = y - y0
                                memcpy(d.advanced(by: dy * tw * 2), s.advanced(by: (sy * sw + localX0) * 2), wToCopy * 2)
                            }
                        }
                    }
                }
                accumulator = .gray16(outData)

            case (.planar8(var outPlanes), .planar8(_, _, let srcPlanes)):
                guard srcPlanes.count == outPlanes.count else {
                    throw SlideError.decodingFailure(OpenLoupeLocalization.string("TIFF strip channel count mismatch."))
                }
                let needed = try Self.checkedProduct([sw, sh], maxValue: Self.maxDecodedBlockBytes)
                for p in srcPlanes where p.count < needed {
                    throw SlideError.decodingFailure(OpenLoupeLocalization.string("TIFF strip buffer is truncated."))
                }
                if yStart < yEnd, localX0 >= 0, wToCopy > 0 {
                    for c in 0..<outPlanes.count {
                        srcPlanes[c].withUnsafeBytes { sRaw in
                            outPlanes[c].withUnsafeMutableBytes { dRaw in
                                guard let s = sRaw.baseAddress?.assumingMemoryBound(to: UInt8.self),
                                      let d = dRaw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                                for y in yStart..<yEnd {
                                    let sy = y - originY
                                    let dy = y - y0
                                    memcpy(d.advanced(by: dy * tw), s.advanced(by: sy * sw + localX0), wToCopy)
                                }
                            }
                        }
                    }
                }
                accumulator = .planar8(outPlanes)

            case (.planar16(var outPlanes), .planar16(_, _, let srcPlanes)):
                guard srcPlanes.count == outPlanes.count else {
                    throw SlideError.decodingFailure(OpenLoupeLocalization.string("TIFF strip channel count mismatch."))
                }
                let needed = try Self.checkedProduct([sw, sh, 2], maxValue: Self.maxDecodedBlockBytes)
                for p in srcPlanes where p.count < needed {
                    throw SlideError.decodingFailure(OpenLoupeLocalization.string("TIFF strip buffer is truncated."))
                }
                if yStart < yEnd, localX0 >= 0, wToCopy > 0 {
                    for c in 0..<outPlanes.count {
                        srcPlanes[c].withUnsafeBytes { sRaw in
                            outPlanes[c].withUnsafeMutableBytes { dRaw in
                                guard let s = sRaw.baseAddress?.assumingMemoryBound(to: UInt8.self),
                                      let d = dRaw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                                for y in yStart..<yEnd {
                                    let sy = y - originY
                                    let dy = y - y0
                                    memcpy(d.advanced(by: dy * tw * 2), s.advanced(by: (sy * sw + localX0) * 2), wToCopy * 2)
                                }
                            }
                        }
                    }
                }
                accumulator = .planar16(outPlanes)

            default:
                throw SlideError.decodingFailure(OpenLoupeLocalization.string("TIFF strip pixel format or bit depth mismatch."))
            }
        }

        let planeCount = ifd.planarConfiguration == 2 ? spp : 1
        for stripIdx in firstStrip...lastStrip {
            for c in 0..<planeCount {
                let index = c * stripsPerPlane + stripIdx
                guard index < ifd.stripOffsets.count, index < ifd.stripByteCounts.count else {
                    throw SlideError.corruptMetadata(
                        OpenLoupeLocalization.string("TIFF strip offset table is truncated.")
                    )
                }
            }
            // Leave explicit zero-byte sparse rows at the output background.
            if (0..<planeCount).allSatisfy({ c in
                ifd.stripByteCounts[c * stripsPerPlane + stripIdx] == 0
            }) { continue }
            let stripY = stripIdx * rps
            let stripH = min(rps, ifd.height - stripY)
            let isJPEG = (ifd.compression == 6 || ifd.compression == 7)
            let bytesPerSample = max(1, (ifd.bitsPerSample + 7) / 8)
            let (stripPixels, stripPxOverflow) = ifd.width.multipliedReportingOverflow(by: stripH)
            let (estBytes, estOverflow) = stripPixels.multipliedReportingOverflow(by: max(4, spp * bytesPerSample))
            // Long, shallow scanlines can fit comfortably in memory. Only image
            // decoders need a dimension limit in addition to the byte budget.
            let isGiantStrip = stripPxOverflow || estOverflow || estBytes > 96 * 1024 * 1024 ||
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
                    regionH: localY1 - localY0,
                    applyICC: applyICC
                ) {
                    try appendStripSlice(originX: x0, originY: stripY + localY0, stripH: localY1 - localY0, tile: sliced)
                    continue
                }
                if isGiantStrip {
                    throw SlideError.decodingFailure(
                        OpenLoupeLocalization.format("Single-strip JPEG (%lld×%lld) lacks restart markers required for tiled streaming.", Int64(ifd.width), Int64(stripH))
                    )
                }
            }

            if isGiantStrip {
                throw SlideError.decodingFailure(
                    OpenLoupeLocalization.format("Uncompressed TIFF strip (%lld×%lld) exceeds streaming buffer limit.", Int64(ifd.width), Int64(stripH))
                )
            }

            let key = StripKey(ifdOffset: ifd.offset, stripIndex: stripIdx, applyICC: applyICC)
            let decoded = try await stripCache.decodeOnce(key: key) { [self] in
                if ifd.planarConfiguration == 2 && spp > 1 {
                    let bytesPerSample = ifd.bitsPerSample > 8 ? 2 : 1
                    let (planeByteLen, _) = try Self.checkedAggregatePlanarBytes(
                        planeCount: spp,
                        blockWidth: ifd.width,
                        blockHeight: stripH,
                        bytesPerSample: bytesPerSample,
                        enforceBrightfieldRGBA: !self.isFluorescence
                    )
                    var planes: [Data] = []
                    planes.reserveCapacity(spp)
                    for c in 0..<spp {
                        let idx = c * stripsPerPlane + stripIdx
                        guard idx < ifd.stripOffsets.count, idx < ifd.stripByteCounts.count else {
                            throw SlideError.corruptMetadata(
                                OpenLoupeLocalization.string("TIFF strip offset table is truncated.")
                            )
                        }
                        let len = try Self.checkedByteCount(ifd.stripByteCounts[idx])
                        if len == 0 {
                            planes.append(Data(count: planeByteLen))
                            continue
                        }
                        let raw = try self.file.read(offset: ifd.stripOffsets[idx], length: len)
                        planes.append(try self.decodeSinglePlaneBlock(raw: raw, ifd: ifd, blockWidth: ifd.width, blockHeight: stripH))
                    }
                    return self.combinePlanarSamplePlanes(planes, width: ifd.width, height: stripH, ifd: ifd, applyICC: applyICC)
                } else {
                    guard stripIdx < ifd.stripOffsets.count, stripIdx < ifd.stripByteCounts.count else {
                        throw SlideError.ioFailure(
                            OpenLoupeLocalization.format("TIFF strip index %lld is out of range.", Int64(stripIdx))
                        )
                    }
                    let len = try Self.checkedByteCount(ifd.stripByteCounts[stripIdx])
                    let raw = try self.file.read(offset: ifd.stripOffsets[stripIdx], length: len)
                    return try self.decodeBlock(raw: raw, ifd: ifd, blockWidth: ifd.width, blockHeight: stripH, applyICC: applyICC)
                }
            }
            try appendStripSlice(originX: 0, originY: stripY, stripH: stripH, tile: decoded)
        }

        switch accumulator {
        case .rgba8(let outRGBA):
            return .rgba8(width: tw, height: th, data: outRGBA)
        case .gray8(let outData):
            return .gray8(width: tw, height: th, data: outData)
        case .gray16(let outData):
            return .gray16(width: tw, height: th, data: outData)
        case .planar8(let outPlanes):
            return .planar8(width: tw, height: th, planes: outPlanes)
        case .planar16(let outPlanes):
            return .planar16(width: tw, height: th, planes: outPlanes)
        case nil:
            return nil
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
        regionH: Int,
        applyICC: Bool
    ) async throws -> DecodedTile? {
        let key = StripKey(ifdOffset: ifd.offset, stripIndex: stripIdx, applyICC: true)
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
                applyICC: applyICC,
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
                applyICC: applyICC,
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
        applyICC: Bool,
        blockOriginAndInterval jobs: [(bx: Int, by: Int, bw: Int, bh: Int, idx: Int)]
    ) throws -> DecodedTile {
        func readRestartSlice(for jobIdx: Int) throws -> Data {
            guard jobIdx >= 0, jobIdx + 1 < index.intervalStarts.count else {
                throw SlideError.decodingFailure(OpenLoupeLocalization.string("Corrupt JPEG restart marker index."))
            }
            let s0 = index.intervalStarts[jobIdx]
            let s1 = index.intervalStarts[jobIdx + 1]
            guard s1 > s0 else {
                throw SlideError.decodingFailure(OpenLoupeLocalization.string("Corrupt JPEG restart marker index."))
            }
            let (readOffset, offOverflow) = index.stripOffset.addingReportingOverflow(s0)
            guard !offOverflow else {
                throw SlideError.decodingFailure(OpenLoupeLocalization.string("Corrupt JPEG restart marker index."))
            }
            let sliceLength = try Self.checkedByteCount(s1 - s0)
            return try file.read(offset: readOffset, length: sliceLength)
        }

        let spp = max(1, ifd.samplesPerPixel)
        if spp == 1 {
            var expectedBitDepth: Int? = nil
            var out = Data()
            for job in jobs {
                let slice = try readRestartSlice(for: job.idx)
                let mini = index.synthesizeMiniJPEG(width: job.bw, height: job.bh, entropySlice: slice)
                let decoded = try decodeGrayImage(mini, ifd: ifd)
                guard let plane = decoded.channelPlane(componentIndex: 0) else { continue }
                let blockBitDepth = plane.bitDepth > 8 ? 16 : 8
                let bytesPerSample = blockBitDepth == 16 ? 2 : 1
                if let expected = expectedBitDepth {
                    guard expected == blockBitDepth else {
                        throw SlideError.decodingFailure(
                            OpenLoupeLocalization.string("TIFF strip pixel format or bit depth mismatch.")
                        )
                    }
                } else {
                    expectedBitDepth = blockBitDepth
                    let outBytes = try Self.checkedProduct([regionW, regionH, bytesPerSample], maxValue: Self.maxDecodedBlockBytes)
                    out = Data(count: outBytes)
                }

                let requiredSrcBytes = try Self.checkedProduct([decoded.width, decoded.height, bytesPerSample], maxValue: Self.maxDecodedBlockBytes)
                guard plane.data.count >= requiredSrcBytes else {
                    throw SlideError.decodingFailure(OpenLoupeLocalization.string("TIFF strip buffer is truncated."))
                }

                let xStart = max(regionX, job.bx)
                let xEnd = min(regionX + regionW, job.bx + min(job.bw, decoded.width))
                let yStart = max(regionY, job.by)
                let yEnd = min(regionY + regionH, job.by + min(job.bh, decoded.height))
                guard xStart < xEnd, yStart < yEnd else { continue }
                let cw = xEnd - xStart
                let dstRowBytes = regionW * bytesPerSample
                let srcRowBytes = decoded.width * bytesPerSample
                let copyBytes = cw * bytesPerSample
                plane.data.withUnsafeBytes { sRaw in
                    out.withUnsafeMutableBytes { dRaw in
                        guard let s = sRaw.baseAddress?.assumingMemoryBound(to: UInt8.self),
                              let d = dRaw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                        for y in yStart..<yEnd {
                            memcpy(
                                d.advanced(by: (y - regionY) * dstRowBytes + (xStart - regionX) * bytesPerSample),
                                s.advanced(by: (y - job.by) * srcRowBytes + (xStart - job.bx) * bytesPerSample),
                                copyBytes
                            )
                        }
                    }
                }
            }
            let finalBitDepth = expectedBitDepth ?? (ifd.bitsPerSample > 8 ? 16 : 8)
            if expectedBitDepth == nil {
                let bytesPerSample = finalBitDepth == 16 ? 2 : 1
                let outBytes = try Self.checkedProduct([regionW, regionH, bytesPerSample], maxValue: Self.maxDecodedBlockBytes)
                out = Data(count: outBytes)
            }
            return finalBitDepth == 16
                ? .gray16(width: regionW, height: regionH, data: out)
                : .gray8(width: regionW, height: regionH, data: out)
        } else if isFluorescence {
            let (planeBytes, _) = try Self.checkedAggregatePlanarBytes(
                planeCount: 3,
                blockWidth: regionW,
                blockHeight: regionH,
                bytesPerSample: 1
            )
            var planes = (0..<3).map { _ in Data(count: planeBytes) }
            for job in jobs {
                let slice = try readRestartSlice(for: job.idx)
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
            let rgbaBytes = try Self.checkedProduct([regionW, regionH, 4], maxValue: Self.maxDecodedBlockBytes)
            var outRGBA = Data(count: rgbaBytes)
            let bgR = UInt8(clamping: Int((bg.x * 255).rounded()))
            let bgG = UInt8(clamping: Int((bg.y * 255).rounded()))
            let bgB = UInt8(clamping: Int((bg.z * 255).rounded()))
            outRGBA.withUnsafeMutableBytes { ptr in
                guard let p = ptr.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                for i in 0..<(regionW * regionH) {
                    p[i * 4] = bgR; p[i * 4 + 1] = bgG; p[i * 4 + 2] = bgB; p[i * 4 + 3] = 255
                }
            }
            let hasContainerICC = ImageCodec.hasEmbeddedICCProfile(index.mergedHeaderBytes)
            for job in jobs {
                let slice = try readRestartSlice(for: job.idx)
                let mini = index.synthesizeMiniJPEG(width: job.bw, height: job.bh, entropySlice: slice)
                let (dw, dh, rgba) = try ImageCodec.decodeToRGBA8(
                    mini,
                    convertRawJ2KYCbCr: false,
                    targetColorSpace: (applyICC && hasContainerICC) ? SlideCompositor.outputColorSpace : nil,
                    ignoreEmbeddedColorSpace: !applyICC && hasContainerICC
                )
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
            if !hasContainerICC {
                applyBrightfieldICCIfNeeded(&outRGBA, width: regionW, height: regionH, ifd: ifd, applyICC: applyICC)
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

        guard stripOffset <= file.fileSize, stripLength <= file.fileSize - stripOffset else {
            throw SlideError.ioFailure(OpenLoupeLocalization.string("TIFF strip offset table is truncated."))
        }
        let stripEnd = stripOffset + stripLength
        var intervalStarts: [UInt64] = []
        if stripIdx == 0 && !ifd.mcuStarts.isEmpty {
            let firstVal = ifd.mcuStarts[0]
            let isAbsolute = (firstVal >= stripOffset && firstVal < stripEnd)
            var normalized: [UInt64] = []
            normalized.reserveCapacity(ifd.mcuStarts.count)
            for val in ifd.mcuStarts {
                let rel: UInt64
                if isAbsolute {
                    guard val >= stripOffset, val < stripEnd else { return nil }
                    rel = val - stripOffset
                } else {
                    guard val < stripLength else { return nil }
                    rel = val
                }
                normalized.append(rel)
            }
            if let firstNorm = normalized.first, firstNorm < UInt64(rawHeaderLen) {
                let shift = UInt64(rawHeaderLen) - firstNorm
                var shiftedStarts: [UInt64] = []
                shiftedStarts.reserveCapacity(normalized.count)
                for rel in normalized {
                    let (shifted, overflow) = rel.addingReportingOverflow(shift)
                    guard !overflow, shifted < stripLength else { return nil }
                    shiftedStarts.append(shifted)
                }
                normalized = shiftedStarts
            }
            // Enforce strict monotonic increasing interval starts within the strip entropy payload.
            var lastStart: UInt64 = 0
            for pos in normalized {
                guard pos >= UInt64(rawHeaderLen), pos < stripLength else { return nil }
                if !intervalStarts.isEmpty {
                    guard pos > lastStart else { return nil }
                }
                intervalStarts.append(pos)
                lastStart = pos
            }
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
        if brightfieldICCColorSpace(for: ifd, inheritBase: false) == nil && ifd.orientation == 1 && ifd.photometric != 0 && !ifd.isTiled && ifd.stripOffsets.count == 1 && !ifd.stripByteCounts.isEmpty && (ifd.compression == 7 || ifd.compression == 6) {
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
        let rgbaBytes = try Self.checkedProduct([ifd.displayWidth, ifd.displayHeight, 4], maxValue: 268_435_456)
        var rgba = Data(count: rgbaBytes)
        let tw = ifd.displayTileWidth
        let th = ifd.displayTileHeight
        let cols = (ifd.displayWidth + tw - 1) / tw
        let rows = (ifd.displayHeight + th - 1) / th

        for r in 0..<rows {
            for c in 0..<cols {
                let tile = if ifd.orientation == 1 {
                    try await readNativeTile(ifd, col: c, row: r, applyICC: true)
                } else {
                    try await readDisplayTile(ifd, col: c, row: r, width: tw, height: th, applyICC: true)
                }
                guard let tile else { continue }
                let dw = tile.width
                let dh = tile.height
                let x0 = c * tw
                let y0 = r * th
                let cw = min(dw, ifd.displayWidth - x0)
                let ch = min(dh, ifd.displayHeight - y0)
                guard cw > 0, ch > 0 else { continue }

                switch tile {
                case .rgba8(_, _, let data):
                    data.withUnsafeBytes { sRaw in
                        rgba.withUnsafeMutableBytes { dRaw in
                            guard let s = sRaw.baseAddress?.assumingMemoryBound(to: UInt8.self),
                                  let d = dRaw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                            for y in 0..<ch {
                                memcpy(d.advanced(by: ((y0 + y) * ifd.displayWidth + x0) * 4), s.advanced(by: y * dw * 4), cw * 4)
                            }
                        }
                    }
                case .gray8(_, _, let data):
                    data.withUnsafeBytes { sRaw in
                        rgba.withUnsafeMutableBytes { dRaw in
                            guard let s = sRaw.baseAddress?.assumingMemoryBound(to: UInt8.self),
                                  let d = dRaw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                            for y in 0..<ch {
                                let dRow = ((y0 + y) * ifd.displayWidth + x0) * 4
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
                                let dRow = ((y0 + y) * ifd.displayWidth + x0) * 4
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
                                        let dRow = ((y0 + y) * ifd.displayWidth + x0) * 4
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
                                        let dRow = ((y0 + y) * ifd.displayWidth + x0) * 4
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
        return Self.makeCGImageFromRGBA8(rgba, width: ifd.displayWidth, height: ifd.displayHeight)
    }

    // MARK: - TIFF IFD Binary Parser

    private static let maxDecodedBlockBytes = 256 * 1024 * 1024
    private static let maxSubIFDDepth = 16
    private static let maxTotalIFDs = 8192
    private static let maxContainerICCProbeBytes = 65_536

    /// Bounded header probe for brightfield JPEG/JP2 pyramid IFDs that omit TIFF Tag `34675`
    /// and `JPEGTables` ICC yet embed an APP2 ICC profile or JP2 `colr` ICC box inside tile/strip payloads.
    private static func probeCompressedContainerICC(in ifd: TIFFIFD, file: RandomAccessFile) -> Bool {
        guard ifd.samplesPerPixel > 1 else { return false }
        let isJPEG = (ifd.compression == 6 || ifd.compression == 7)
        let isJP2 = (ifd.compression == 33003 || ifd.compression == 33005 || ifd.compression == 34712)
        guard isJPEG || isJP2 else { return false }

        let offsets = ifd.isTiled ? ifd.tileOffsets : ifd.stripOffsets
        let counts = ifd.isTiled ? ifd.tileByteCounts : ifd.stripByteCounts
        let limit = min(offsets.count, counts.count)
        guard limit > 0 else { return false }

        // Scan up to the first 64 blocks to skip leading empty/sparse border tiles without scanning whole gigapixel slides.
        let maxBlocksToCheck = min(limit, 64)
        for idx in 0..<maxBlocksToCheck {
            let byteCount = counts[idx]
            guard byteCount > 0 else { continue }
            let offset = offsets[idx]
            guard offset < file.fileSize else { return false }
            let probeLen = Int(min(byteCount, UInt64(maxContainerICCProbeBytes), file.fileSize - offset))
            guard probeLen >= 12, let prefix = try? file.read(offset: offset, length: probeLen) else {
                return false
            }
            if isJPEG {
                let merged = ImageCodec.mergeTIFFJPEGTables(
                    tables: ifd.jpegTables,
                    tileData: prefix,
                    photometric: ifd.photometric,
                    samplesPerPixel: ifd.samplesPerPixel
                )
                return ImageCodec.hasEmbeddedICCProfile(merged)
            } else {
                return ImageCodec.hasEmbeddedICCProfile(prefix)
            }
        }
        return false
    }

    private static func checkedByteCount(_ raw: UInt64, maxBytes: Int = maxDecodedBlockBytes) throws -> Int {
        guard let value = Int(exactly: raw), value >= 0, value <= maxBytes else {
            throw SlideError.corruptMetadata(OpenLoupeLocalization.string("TIFF metadata value exceeds safe bounds."))
        }
        return value
    }

    private static func checkedDimension(_ raw: UInt64, label: String, maxValue: Int) throws -> Int {
        guard let value = Int(exactly: raw), value >= 0, value <= maxValue else {
            throw SlideError.corruptMetadata(OpenLoupeLocalization.string("TIFF metadata value exceeds safe bounds."))
        }
        return value
    }

    private static func checkedAggregatePlanarBytes(
        planeCount: Int,
        blockWidth: Int,
        blockHeight: Int,
        bytesPerSample: Int,
        enforceBrightfieldRGBA: Bool = false
    ) throws -> (planeBytes: Int, totalBytes: Int) {
        guard planeCount > 0, blockWidth > 0, blockHeight > 0, bytesPerSample > 0 else {
            throw SlideError.decodingFailure(
                OpenLoupeLocalization.string("Multi-plane TIFF block exceeds memory limit.")
            )
        }
        let (pixels, pxOverflow) = blockWidth.multipliedReportingOverflow(by: blockHeight)
        let (planeBytes, planeOverflow) = pixels.multipliedReportingOverflow(by: bytesPerSample)
        let (totalBytes, totalOverflow) = planeBytes.multipliedReportingOverflow(by: planeCount)
        guard !pxOverflow, !planeOverflow, !totalOverflow,
              planeBytes <= Self.maxDecodedBlockBytes,
              totalBytes <= Self.maxDecodedBlockBytes else {
            throw SlideError.decodingFailure(
                OpenLoupeLocalization.string("Multi-plane TIFF block exceeds memory limit.")
            )
        }
        if enforceBrightfieldRGBA {
            let (rgbaBytes, rgbaOverflow) = pixels.multipliedReportingOverflow(by: 4)
            guard !rgbaOverflow, rgbaBytes <= Self.maxDecodedBlockBytes else {
                throw SlideError.decodingFailure(
                    OpenLoupeLocalization.string("Multi-plane TIFF block exceeds memory limit.")
                )
            }
        }
        return (planeBytes, totalBytes)
    }

    private static func checkedProduct(_ factors: [Int], maxValue: Int) throws -> Int {
        var acc = 1
        for factor in factors {
            guard factor >= 0 else {
                throw SlideError.corruptMetadata(OpenLoupeLocalization.string("TIFF metadata value exceeds safe bounds."))
            }
            let (next, overflow) = acc.multipliedReportingOverflow(by: factor)
            guard !overflow, next <= maxValue else {
                throw SlideError.corruptMetadata(OpenLoupeLocalization.string("TIFF metadata value exceeds safe bounds."))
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
            throw SlideError.corruptMetadata(OpenLoupeLocalization.string("TIFF SubIFD nesting exceeds maximum supported depth."))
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
        var chromaSampling: (x: Int, y: Int)?
        var orientation = 1
        var colorMap: [UInt8] = []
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
        var iccProfileData: Data? = nil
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
                } else {
                    hasUniformUnsignedSamples = false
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
            case 274:
                if let value = try readUIntArray().first, (1...8).contains(value) {
                    orientation = Int(value)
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
            case 320:
                if totalBytes <= 3 * 65_536 * 2 {
                    colorMap = try readUIntArray().map { UInt8(clamping: $0 >> 8) }
                }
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
                let formats = try readUIntArray()
                if formats.isEmpty || formats.contains(where: { $0 != 1 }) { hasUniformUnsignedSamples = false }
            case 347:
                if totalBytes <= 1024 * 1024 {
                    jpegTables = try loadRawValueData()
                }
            case 34675:
                if totalBytes <= maxICCProfileBytes {
                    iccProfileData = try loadRawValueData()
                }
            case 530:
                let sampling = try readUIntArray()
                guard sampling.count == 2, sampling.allSatisfy({ [1, 2, 4].contains($0) }) else {
                    throw SlideError.unsupportedFormat(OpenLoupeLocalization.string("Invalid TIFF YCbCr subsampling."))
                }
                chromaSampling = (Int(sampling[0]), Int(sampling[1]))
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
            chromaSampling: chromaSampling,
            orientation: orientation,
            colorMap: colorMap,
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
            iccProfileData: iccProfileData,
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
            return ([base] + base.subIFDs).sorted { $0.displayWidth > $1.displayWidth }
        }
        let baseAspect = Double(base.displayWidth) / Double(max(1, base.displayHeight))
        var levels: [TIFFIFD] = [base]
        for (idx, ifd) in topIFDs.enumerated() where idx != baseIndex {
            guard ifd.displayWidth > 0, ifd.displayHeight > 0 else { continue }
            let aspect = Double(ifd.displayWidth) / Double(ifd.displayHeight)
            // Keep pyramid layers whose aspect ratio matches the base slide closely
            if abs(aspect - baseAspect) / max(baseAspect, 0.01) < 0.08 && ifd.displayWidth < base.displayWidth {
                levels.append(ifd)
            }
        }
        levels.sort { $0.displayWidth > $1.displayWidth }
        // Deduplicate same width
        var dedup: [TIFFIFD] = []
        var seenW = Set<Int>()
        for l in levels {
            if seenW.insert(l.displayWidth).inserted { dedup.append(l) }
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
            throw SlideError.corruptMetadata(OpenLoupeLocalization.string("Invalid OME-TIFF plane dimensions."))
        }
        let safeTopIFDCount = max(0, topIFDCount)

        // Expand OME-TIFF TiffData blocks strictly according to DimensionOrder and OME-TIFF specification:
        // - If PlaneCount is omitted: default is 1 when IFD attribute is present, otherwise topIFDCount.
        // - Traverse slow axes in DimensionOrder (handling cross-axis carry such as FirstZ=1, PlaneCount=2).
        // - Reject out-of-range IFDs or conflicting channel assignments rather than silently swapping channels.
        let order = delegate.dimensionOrder.uppercased()
        let axes = Array(order.dropFirst(2))
        guard order.hasPrefix("XY"), axes.count == 3, Set(axes) == Set(["C", "Z", "T"]) else {
            throw SlideError.corruptMetadata(OpenLoupeLocalization.string("Invalid OME-TIFF DimensionOrder."))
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
            throw SlideError.corruptMetadata(OpenLoupeLocalization.string("OME-TIFF plane dimensions exceed safe limits."))
        }
        let logicalSpaceCap = totalLogicalPlanes

        var explicitChannelIFDs: [Int: Int] = [:]
        var firstPlane = (t: Int.max, z: Int.max)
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
                    // Some acquisitions omit Z=0/T=0. Select one coherent plane
                    // in logical order, retaining the actual channel indices.
                    if (t, z) < firstPlane {
                        firstPlane = (t, z)
                        explicitChannelIFDs.removeAll(keepingCapacity: true)
                    }
                    if (t, z) == firstPlane {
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
        case 3: return "CCITT Group 3"
        case 4: return "CCITT Group 4"
        case 5: return "LZW"
        case 6, 7: return "JPEG"
        case 8, 32946: return "Deflate (Zlib)"
        case 32773: return "PackBits"
        case 33003: return "JPEG 2000 (YCbCr)"
        case 33005: return "JPEG 2000 (RGB)"
        case 34676: return "SGI LogLuminance"
        case 34677: return "SGI Log24"
        case 34712: return "JPEG 2000"
        case 34887: return "LERC"
        case 34925: return "LZMA"
        case 50000: return "Zstd"
        case 50001: return "WebP"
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
            space: SlideCompositor.outputColorSpace,
            bitmapInfo: CGBitmapInfo(rawValue: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.noneSkipLast.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        )
    }
}
