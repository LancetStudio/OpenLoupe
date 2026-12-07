import CoreGraphics
import Foundation
import simd

/// Clean-room, pure-Swift reader for 3DHISTECH MIRAX (`.mrxs`) whole-slide images.
/// Supports both brightfield RGB slides and multi-channel fluorescence slides
/// (including multi-filter-level RGB-packed channels such as FilterLevel_0 / FilterLevel_1 / ...).
public final class MRXSReader: SlideReader, @unchecked Sendable {
    public let metadata: SlideMetadata

    private let dataDirectoryURL: URL
    private let accessGroup: SecurityScopedAccessGroup
    private let ini: MRXSIniData
    private let tileMaps: [TileGroupLevelKey: [Int: TileRecord]]
    private let levelSteps: [Int]
    private let dataFilePool: DataFilePool
    private let associatedEntries: [AssociatedImageKind: TileRecord]
    private let isFluorescence: Bool
    private let planeGroupIsPackedRGB: [Int: Bool]

    internal var debugOpenDataFileCount: Int {
        dataFilePool.currentOpenFileCount
    }

    /// Bounded LRU pool of `RandomAccessFile` descriptors so slides with 100–400+ `Data*.dat`
    /// files never hit macOS's default per-process `RLIMIT_NOFILE` limit (`EMFILE`).
    /// Evicted handles drop out of the dictionary without explicit `close()`, letting ARC
    /// close each FD in `RandomAccessFile.deinit` only after any concurrent `pread` finishes.
    private final class DataFilePool: @unchecked Sendable {
        private struct OpenEntry {
            let file: RandomAccessFile
            var stamp: UInt64
        }

        private let urls: [URL]
        private let maxOpenFiles: Int
        private let lock = NSLock()
        private var openFiles: [Int: OpenEntry] = [:]
        private var tick: UInt64 = 0

        init(urls: [URL], maxOpenFiles: Int = 24) {
            self.urls = urls
            self.maxOpenFiles = max(4, maxOpenFiles)
        }

        var count: Int { urls.count }

        var currentOpenFileCount: Int {
            lock.lock()
            defer { lock.unlock() }
            return openFiles.count
        }

        func read(fileNumber: Int, offset: UInt64, length: Int) throws -> Data {
            guard fileNumber >= 0, fileNumber < urls.count else {
                throw SlideError.ioFailure("Invalid MRXS data file index \(fileNumber)")
            }

            let raf: RandomAccessFile
            lock.lock()
            if var hit = openFiles[fileNumber] {
                tick &+= 1
                hit.stamp = tick
                openFiles[fileNumber] = hit
                raf = hit.file
                lock.unlock()
            } else {
                let targetURL = urls[fileNumber]
                lock.unlock()
                let opened = try RandomAccessFile(url: targetURL)
                lock.lock()
                if var existing = openFiles[fileNumber] {
                    tick &+= 1
                    existing.stamp = tick
                    openFiles[fileNumber] = existing
                    raf = existing.file
                } else {
                    tick &+= 1
                    openFiles[fileNumber] = OpenEntry(file: opened, stamp: tick)
                    if openFiles.count > maxOpenFiles,
                       let oldestKey = openFiles.min(by: { $0.value.stamp < $1.value.stamp })?.key {
                        openFiles.removeValue(forKey: oldestKey)
                    }
                    raf = opened
                }
                lock.unlock()
            }

            return try raf.read(offset: offset, length: length)
        }
    }

    private struct TileGroupLevelKey: Hashable, Sendable {
        let planeGroup: Int
        let level: Int
    }

    private struct TileRecord: Sendable {
        let imageIndex: Int
        let offset: UInt64
        let size: Int
        let fileNumber: Int
    }

    private struct MRXSZoomLevel: Sendable {
        let index: Int
        let tileWidth: Int
        let tileHeight: Int
        let concatFactor: Int
        let mppX: Double?
        let mppY: Double?
        let imageFormat: String
        let fillColorRGB: SIMD3<Float>
    }

    private struct MRXSFilterChannel: Sendable {
        let index: Int
        let name: String
        let colorRGB: SIMD3<Float>
        let storingChannel: Int
        let dataFilterLevel: String
        let excitationNm: Double?
        let emissionNm: Double?
    }

    private struct MRXSHierLayer: Sendable {
        let index: Int
        let name: String
        let count: Int
    }

    private struct MRXSNonHierLayer: Sendable {
        let index: Int
        let name: String
        let values: [String]
    }

    private struct MRXSIniData: Sendable {
        let slideID: String
        let slideVersion: String
        let slideType: String
        let indexFileName: String
        let tileCountX: Int
        let tileCountY: Int
        let objectiveMagnification: Double?
        let bitDepth: Int
        let hierLayers: [MRXSHierLayer]
        let nonHierLayers: [MRXSNonHierLayer]
        let zoomHierIndex: Int
        let filterHierIndex: Int?
        let zoomLevels: [MRXSZoomLevel]
        let filters: [MRXSFilterChannel]
        let dataFileNames: [String]
        let overlapX: Double
        let overlapY: Double
        let cameraDivisions: Int
        let rawProperties: [String: String]
    }

    // MARK: - Opening & Sandbox Resolution

    /// Opens an `.mrxs` anchor file, a `Slidedat.ini` file, or a companion MRXS data directory.
    /// When `companionDirectoryURL` is supplied (e.g. after sandbox user folder grant), its
    /// security-scoped token is retained for the lifetime of the reader.
    public init(url: URL, companionDirectoryURL: URL? = nil) throws {
        let fm = FileManager.default
        let inputToken = SecurityScopedToken(url: url)
        var heldTokens: [SecurityScopedToken] = [inputToken]

        let resolvedDataDir: URL
        let displayTitle: String
        let sourceURL: URL

        var isDir: ObjCBool = false
        let exists = fm.fileExists(atPath: url.path, isDirectory: &isDir)

        if exists && isDir.boolValue {
            // User opened the companion data directory directly.
            resolvedDataDir = url
            displayTitle = url.lastPathComponent
            sourceURL = url
        } else if url.lastPathComponent.lowercased() == "slidedat.ini" {
            // User opened Slidedat.ini inside the data directory.
            if let companionDirectoryURL {
                heldTokens.append(SecurityScopedToken(url: companionDirectoryURL))
                resolvedDataDir = companionDirectoryURL
            } else {
                let parent = url.deletingLastPathComponent()
                resolvedDataDir = parent
            }
            displayTitle = resolvedDataDir.lastPathComponent
            sourceURL = url
        } else if url.pathExtension.lowercased() == "mrxs" {
            let expectedDir = url.deletingPathExtension()
            if let companionDirectoryURL {
                heldTokens.append(SecurityScopedToken(url: companionDirectoryURL))
                // User might have selected either the companion folder itself or its parent folder.
                let nestedDir = companionDirectoryURL.appendingPathComponent(expectedDir.lastPathComponent)
                if Self.findFileCaseInsensitive(named: "Slidedat.ini", in: companionDirectoryURL) != nil {
                    resolvedDataDir = companionDirectoryURL
                } else if Self.findFileCaseInsensitive(named: "Slidedat.ini", in: nestedDir) != nil {
                    resolvedDataDir = nestedDir
                } else {
                    throw SlideError.companionDirectoryMissing(expectedDirectoryURL: expectedDir)
                }
            } else {
                // Attempt to read sibling directory (succeeds outside sandbox or when parent was already granted).
                var siblingIsDir: ObjCBool = false
                if fm.fileExists(atPath: expectedDir.path, isDirectory: &siblingIsDir), siblingIsDir.boolValue {
                    if let probeIni = Self.findFileCaseInsensitive(named: "Slidedat.ini", in: expectedDir),
                       fm.isReadableFile(atPath: probeIni.path) {
                        resolvedDataDir = expectedDir
                    } else if !fm.isReadableFile(atPath: expectedDir.path) {
                        throw SlideError.companionDirectoryAccessRequired(expectedDirectoryURL: expectedDir)
                    } else {
                        throw SlideError.corruptMetadata("Slidedat.ini not found inside '\(expectedDir.lastPathComponent)'")
                    }
                } else {
                    // Under macOS App Sandbox, `fileExists` returns false for sibling folders without permission.
                    let probeParent = url.deletingLastPathComponent()
                    if !fm.isReadableFile(atPath: probeParent.path) {
                        throw SlideError.companionDirectoryAccessRequired(expectedDirectoryURL: expectedDir)
                    }
                    throw SlideError.companionDirectoryMissing(expectedDirectoryURL: expectedDir)
                }
            }
            displayTitle = expectedDir.lastPathComponent
            sourceURL = url
        } else {
            throw SlideError.unsupportedFormat("Not an MRXS slide or directory: \(url.lastPathComponent)")
        }

        self.accessGroup = SecurityScopedAccessGroup(tokens: heldTokens)
        self.dataDirectoryURL = resolvedDataDir

        // Build a single case-insensitive lookup map for the data directory (O(N) instead of O(N^2))
        let dirMap = Self.buildCaseInsensitiveLookupMap(in: resolvedDataDir)

        // Locate Slidedat.ini
        guard let iniURL = dirMap["slidedat.ini"] ?? Self.findFileCaseInsensitive(named: "Slidedat.ini", in: resolvedDataDir) else {
            throw SlideError.corruptMetadata("Slidedat.ini not found inside '\(resolvedDataDir.lastPathComponent)'")
        }

        let ini = try Self.parseSlidedatINI(at: iniURL)
        self.ini = ini

        // Locate Index.dat
        guard let indexURL = dirMap[ini.indexFileName.lowercased()] ?? Self.findFileCaseInsensitive(named: ini.indexFileName, in: resolvedDataDir) else {
            throw SlideError.corruptIndex("\(ini.indexFileName) not found inside '\(resolvedDataDir.lastPathComponent)'")
        }

        // Validate Data*.dat file paths without eagerly opening all file descriptors
        var resolvedDataURLs: [URL] = []
        resolvedDataURLs.reserveCapacity(ini.dataFileNames.count)
        for name in ini.dataFileNames {
            guard let fileURL = dirMap[name.lowercased()] ?? Self.findFileCaseInsensitive(named: name, in: resolvedDataDir) else {
                throw SlideError.ioFailure("Missing MRXS data file '\(name)' in '\(resolvedDataDir.lastPathComponent)'")
            }
            resolvedDataURLs.append(fileURL)
        }
        self.dataFilePool = DataFilePool(urls: resolvedDataURLs, maxOpenFiles: 24)

        // Determine fluorescence vs brightfield mode and map FilterLevels -> planeGroup indices.
        // Real 3DHISTECH brightfield slides also include a 3-entry "Default" filter hierarchy,
        // so explicit SLIDE_TYPE_BRIGHTFIELD must always take precedence.
        let distinctFilterLevels = Self.orderedDistinctFilterLevels(from: ini.filters)
        let slideTypeLower = ini.slideType.lowercased()
        let isFluo: Bool
        if slideTypeLower.contains("brightfield") {
            isFluo = false
        } else if slideTypeLower.contains("fluo") {
            isFluo = true
        } else {
            isFluo = ini.filters.contains { f in
                let trimmed = f.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                let hasNamedFilter = !trimmed.isEmpty && trimmed != "default"
                let hasWavelength = f.emissionNm != nil || f.excitationNm != nil
                let hasColor = (f.colorRGB.x + f.colorRGB.y + f.colorRGB.z) > 0.01
                return hasNamedFilter || hasWavelength || hasColor
            }
        }
        self.isFluorescence = isFluo

        var filterLevelToGroup: [String: Int] = [:]
        for (idx, flName) in distinctFilterLevels.enumerated() {
            filterLevelToGroup[flName] = idx
        }
        if filterLevelToGroup.isEmpty {
            filterLevelToGroup["FilterLevel_0"] = 0
        }

        // Parse Index.dat
        let parsedIndex = try Self.parseIndexDat(
            at: indexURL,
            ini: ini,
            filterLevelNames: distinctFilterLevels.isEmpty ? ["FilterLevel_0"] : distinctFilterLevels
        )
        self.tileMaps = parsedIndex.tileMaps
        self.associatedEntries = parsedIndex.associated

        // Compute effective coordinate steps per zoom level
        var steps: [Int] = []
        var cumulativeConcat = 0
        for level in ini.zoomLevels {
            cumulativeConcat += level.concatFactor
            let nominalStep = 1 << min(cumulativeConcat, 28)
            steps.append(max(1, nominalStep))
        }
        self.levelSteps = steps

        // Build SlideChannels
        var channels: [SlideChannel] = []
        var groupPacked: [Int: Bool] = [:]
        if isFluo {
            for (idx, f) in ini.filters.enumerated() {
                let group = filterLevelToGroup[f.dataFilterLevel] ?? 0
                let comp = max(0, min(2, f.storingChannel))
                groupPacked[group] = true
                let color: SIMD3<Float>
                if f.colorRGB.x + f.colorRGB.y + f.colorRGB.z > 0.01 {
                    color = f.colorRGB
                } else {
                    color = FluorophorePalette.colorForChannel(name: f.name, emissionNm: f.emissionNm, index: idx)
                }
                channels.append(SlideChannel(
                    id: idx,
                    name: f.name.isEmpty ? "Channel \(idx + 1)" : f.name,
                    defaultColor: color,
                    bitDepth: ini.bitDepth > 8 ? 16 : 8,
                    excitationWavelengthNm: f.excitationNm,
                    emissionWavelengthNm: f.emissionNm,
                    planeGroup: group,
                    componentIndex: comp
                ))
            }
        } else {
            groupPacked[0] = false
            channels = [
                SlideChannel(id: 0, name: "Red", defaultColor: SIMD3<Float>(1, 0, 0), bitDepth: 8, planeGroup: 0, componentIndex: 0),
                SlideChannel(id: 1, name: "Green", defaultColor: SIMD3<Float>(0, 1, 0), bitDepth: 8, planeGroup: 0, componentIndex: 1),
                SlideChannel(id: 2, name: "Blue", defaultColor: SIMD3<Float>(0, 0, 1), bitDepth: 8, planeGroup: 0, componentIndex: 2)
            ]
        }
        self.planeGroupIsPackedRGB = groupPacked

        // Build PyramidLevels (normalize downsample relative to Level 0's concat step so sub-sampled
        // quick-save MRXS files whose Level 0 has IMAGE_CONCAT_FACTOR > 0 still report L0 downsample == 1.0)
        guard let baseZoom = ini.zoomLevels.first else {
            throw SlideError.corruptMetadata("Slidedat.ini contains no zoom levels")
        }
        let baseStep = max(1, steps[0])
        let baseWidth = max(1, Int(ceil((Double(ini.tileCountX) / Double(baseStep)) * Double(baseZoom.tileWidth))))
        let baseHeight = max(1, Int(ceil((Double(ini.tileCountY) / Double(baseStep)) * Double(baseZoom.tileHeight))))

        var pyramidLevels: [PyramidLevel] = []
        for (idx, z) in ini.zoomLevels.enumerated() {
            let relStep = Double(steps[idx]) / Double(baseStep)
            let dsX = max(1.0, (relStep * Double(baseZoom.tileWidth)) / Double(max(1, z.tileWidth)))
            let dsY = max(1.0, (relStep * Double(baseZoom.tileHeight)) / Double(max(1, z.tileHeight)))
            let levelW = max(1, Int(ceil(Double(baseWidth) / dsX)))
            let levelH = max(1, Int(ceil(Double(baseHeight) / dsY)))
            pyramidLevels.append(PyramidLevel(
                index: idx,
                width: levelW,
                height: levelH,
                downsample: dsX,
                tileWidth: z.tileWidth,
                tileHeight: z.tileHeight,
                micronsPerPixelX: z.mppX ?? baseZoom.mppX.map { $0 * dsX },
                micronsPerPixelY: (z.mppY ?? z.mppX) ?? (baseZoom.mppY ?? baseZoom.mppX).map { $0 * dsY }
            ))
        }

        let bg: SIMD3<Float> = isFluo ? SIMD3<Float>(0, 0, 0) : baseZoom.fillColorRGB
        let assocKinds = AssociatedImageKind.allCases.filter { parsedIndex.associated[$0] != nil }

        self.metadata = SlideMetadata(
            title: displayTitle,
            sourceURL: sourceURL,
            format: .mrxs,
            colorMode: isFluo ? .fluorescenceMultiChannel : .brightfieldRGB,
            levels: pyramidLevels,
            channels: channels,
            objectiveMagnification: ini.objectiveMagnification,
            micronsPerPixelX: baseZoom.mppX,
            micronsPerPixelY: baseZoom.mppY ?? baseZoom.mppX,
            backgroundColor: bg,
            availableAssociatedImages: assocKinds,
            properties: ini.rawProperties
        )
    }

    // MARK: - SlideReader

    public func readTile(level: Int, col: Int, row: Int, planeGroup: Int) async throws -> DecodedTile? {
        guard level >= 0, level < ini.zoomLevels.count, col >= 0, row >= 0 else {
            return nil
        }
        let step = levelSteps[level]
        let imageX = col * step
        let imageY = row * step
        guard imageX < ini.tileCountX, imageY < ini.tileCountY else {
            return nil
        }
        let imageIndex = imageY * ini.tileCountX + imageX

        guard let levelMap = tileMaps[TileGroupLevelKey(planeGroup: planeGroup, level: level)],
              let record = levelMap[imageIndex] else {
            return nil
        }

        guard record.fileNumber >= 0, record.fileNumber < dataFilePool.count, record.size > 0 else {
            return nil
        }

        let rawPayload = try dataFilePool.read(fileNumber: record.fileNumber, offset: record.offset, length: record.size)
        let targetW = ini.zoomLevels[level].tileWidth
        let targetH = ini.zoomLevels[level].tileHeight

        if isFluorescence {
            let (w, h, planes) = try ImageCodec.decodeToPlanarRGB8(rawPayload)
            if w == targetW && h == targetH {
                return .planar8(width: w, height: h, planes: planes)
            }
            let padded = planes.map { Self.padOrCropGray8($0, srcW: w, srcH: h, dstW: targetW, dstH: targetH, fill: 0) }
            return .planar8(width: targetW, height: targetH, planes: padded)
        } else {
            let (w, h, rgba) = try ImageCodec.decodeToRGBA8(rawPayload)
            if w == targetW && h == targetH {
                return .rgba8(width: w, height: h, data: rgba)
            }
            let bg = metadata.backgroundColor
            let padded = Self.padOrCropRGBA8(
                rgba,
                srcW: w, srcH: h,
                dstW: targetW, dstH: targetH,
                fillR: UInt8(clamping: Int((bg.x * 255).rounded())),
                fillG: UInt8(clamping: Int((bg.y * 255).rounded())),
                fillB: UInt8(clamping: Int((bg.z * 255).rounded()))
            )
            return .rgba8(width: targetW, height: targetH, data: padded)
        }
    }

    public func readAssociatedImage(_ kind: AssociatedImageKind) async throws -> CGImage? {
        guard let record = associatedEntries[kind],
              record.fileNumber >= 0, record.fileNumber < dataFilePool.count,
              record.size > 0 else {
            return nil
        }
        let payload = try dataFilePool.read(fileNumber: record.fileNumber, offset: record.offset, length: record.size)
        return ImageCodec.decodeCGImage(payload)
    }

    // MARK: - Slidedat.ini Parsing

    private static func parseSlidedatINI(at url: URL) throws -> MRXSIniData {
        let rawData = try Data(contentsOf: url)
        let text: String
        if let utf8 = String(data: rawData, encoding: .utf8) {
            text = utf8.hasPrefix("\u{FEFF}") ? String(utf8.dropFirst()) : utf8
        } else if let latin1 = String(data: rawData, encoding: .isoLatin1) {
            text = latin1
        } else {
            throw SlideError.corruptMetadata("Cannot decode Slidedat.ini text encoding")
        }

        // Case-insensitive INI dictionary: [UPPER_SECTION: [UPPER_KEY: VALUE]]
        var sections: [String: [String: String]] = [:]
        var currentSection = ""
        for rawLine in text.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty || line.hasPrefix(";") || line.hasPrefix("#") {
                continue
            }
            if line.hasPrefix("[") && line.hasSuffix("]") {
                currentSection = String(line.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces).uppercased()
                if sections[currentSection] == nil {
                    sections[currentSection] = [:]
                }
            } else if let eq = line.firstIndex(of: "=") {
                let key = String(line[..<eq]).trimmingCharacters(in: .whitespaces).uppercased()
                let value = String(line[line.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
                sections[currentSection, default: [:]][key] = value
            }
        }

        guard let general = sections["GENERAL"] else {
            throw SlideError.corruptMetadata("Missing [GENERAL] section in Slidedat.ini")
        }
        guard let hier = sections["HIERARCHICAL"] else {
            throw SlideError.corruptMetadata("Missing [HIERARCHICAL] section in Slidedat.ini")
        }
        guard let datafile = sections["DATAFILE"] else {
            throw SlideError.corruptMetadata("Missing [DATAFILE] section in Slidedat.ini")
        }

        guard let slideID = general["SLIDE_ID"], !slideID.isEmpty else {
            throw SlideError.corruptMetadata("Missing GENERAL.SLIDE_ID")
        }
        guard let tileCountX = Int(general["IMAGENUMBER_X"] ?? ""), tileCountX > 0,
              let tileCountY = Int(general["IMAGENUMBER_Y"] ?? ""), tileCountY > 0 else {
            throw SlideError.corruptMetadata("Missing or invalid GENERAL.IMAGENUMBER_X/Y")
        }

        let slideVersion = general["SLIDE_VERSION"] ?? general["CURRENT_SLIDE_VERSION"] ?? ""
        let slideType = general["SLIDE_TYPE"] ?? ""
        let objectiveMag = Double(general["OBJECTIVE_MAGNIFICATION"] ?? "")
        let bitDepth = Int(general["VIMSLIDE_SLIDE_BITDEPTH"] ?? "") ?? 8
        let cameraDivisions = max(1, Int(general["CAMERA_IMAGE_DIVISIONS_PER_SIDE"] ?? "") ?? 1)
        let indexFileName = hier["INDEXFILE"] ?? "Index.dat"

        // Parse HIER_* layers dynamically
        let hierCount = Int(hier["HIER_COUNT"] ?? "") ?? 0
        var hierLayers: [MRXSHierLayer] = []
        var zoomHierIndex = 0
        var filterHierIndex: Int? = nil

        for i in 0..<hierCount {
            let name = hier["HIER_\(i)_NAME"] ?? ""
            let count = Int(hier["HIER_\(i)_COUNT"] ?? "") ?? 0
            hierLayers.append(MRXSHierLayer(index: i, name: name, count: count))
            let lower = name.lowercased()
            if lower.contains("zoom") && !lower.contains("mask") {
                zoomHierIndex = i
            } else if lower.contains("filter") && filterHierIndex == nil {
                filterHierIndex = i
            }
        }

        // Parse NONHIER_* layers
        let nonHierCount = Int(hier["NONHIER_COUNT"] ?? "") ?? 0
        var nonHierLayers: [MRXSNonHierLayer] = []
        for i in 0..<nonHierCount {
            let name = hier["NONHIER_\(i)_NAME"] ?? ""
            let count = Int(hier["NONHIER_\(i)_COUNT"] ?? "") ?? 0
            var vals: [String] = []
            for j in 0..<count {
                vals.append(hier["NONHIER_\(i)_VAL_\(j)"] ?? "")
            }
            nonHierLayers.append(MRXSNonHierLayer(index: i, name: name, values: vals))
        }

        // Parse DATAFILE list
        let fileCount = Int(datafile["FILE_COUNT"] ?? "") ?? 0
        var dataFileNames: [String] = []
        dataFileNames.reserveCapacity(fileCount)
        for i in 0..<fileCount {
            if let fn = datafile["FILE_\(i)"], !fn.isEmpty {
                dataFileNames.append(fn)
            }
        }
        guard !dataFileNames.isEmpty else {
            throw SlideError.corruptMetadata("DATAFILE section lists no data files")
        }

        // Parse zoom levels
        let zoomCount = hierLayers.first(where: { $0.index == zoomHierIndex })?.count ?? 0
        var zoomLevels: [MRXSZoomLevel] = []
        for lvl in 0..<zoomCount {
            let secName = (hier["HIER_\(zoomHierIndex)_VAL_\(lvl)_SECTION"] ?? "LAYER_\(zoomHierIndex)_LEVEL_\(lvl)_SECTION").uppercased()
            let sec = sections[secName] ?? sections["LAYER_0_LEVEL_\(lvl)_SECTION"] ?? [:]
            let w = Int(sec["DIGITIZER_WIDTH"] ?? "") ?? 256
            let h = Int(sec["DIGITIZER_HEIGHT"] ?? "") ?? 256
            let concat = Int(sec["IMAGE_CONCAT_FACTOR"] ?? "") ?? (lvl == 0 ? 0 : 1)
            let mppX = Double(sec["MICROMETER_PER_PIXEL_X"] ?? "")
            let mppY = Double(sec["MICROMETER_PER_PIXEL_Y"] ?? "")
            let fmt = sec["IMAGE_FORMAT"] ?? general["COMPRESSION"] ?? "JPEG"
            let fillBGR = Int(sec["IMAGE_FILL_COLOR_BGR"] ?? "") ?? 0xFFFFFF
            let fillRGB = SIMD3<Float>(
                Float(fillBGR & 0xFF) / 255.0,
                Float((fillBGR >> 8) & 0xFF) / 255.0,
                Float((fillBGR >> 16) & 0xFF) / 255.0
            )
            zoomLevels.append(MRXSZoomLevel(
                index: lvl,
                tileWidth: max(1, w),
                tileHeight: max(1, h),
                concatFactor: max(0, concat),
                mppX: mppX,
                mppY: mppY,
                imageFormat: fmt,
                fillColorRGB: fillRGB
            ))
        }

        // Parse fluorescence filter channels (if a filter hierarchy exists)
        var filters: [MRXSFilterChannel] = []
        if let fHier = filterHierIndex,
           let fLayer = hierLayers.first(where: { $0.index == fHier }) {
            for fIdx in 0..<fLayer.count {
                let secName = (hier["HIER_\(fHier)_VAL_\(fIdx)_SECTION"] ?? "LAYER_\(fHier)_LEVEL_\(fIdx)_SECTION").uppercased()
                guard let sec = sections[secName] else { continue }
                let filterName = sec["FILTER_NAME"] ?? hier["HIER_\(fHier)_VAL_\(fIdx)"] ?? "Channel \(fIdx + 1)"
                let r = Float(Int(sec["COLOR_R"] ?? "") ?? 0) / 255.0
                let g = Float(Int(sec["COLOR_G"] ?? "") ?? 0) / 255.0
                let b = Float(Int(sec["COLOR_B"] ?? "") ?? 0) / 255.0
                let storingCh = Int(sec["STORING_CHANNEL_NUMBER"] ?? "") ?? (fIdx % 3)
                let dataFL = sec["DATA_IN_THIS_FILTER_LEVEL"] ?? "FilterLevel_\(fIdx / 3)"
                let exNm = parseWavelengthCenter(sec["EXCITATION_WAVELENGTH"])
                let emNm = parseWavelengthCenter(sec["EMISSION_WAVELENGTH"])

                filters.append(MRXSFilterChannel(
                    index: fIdx,
                    name: filterName,
                    colorRGB: SIMD3<Float>(r, g, b),
                    storingChannel: storingCh,
                    dataFilterLevel: dataFL,
                    excitationNm: exNm,
                    emissionNm: emNm
                ))
            }
        }

        // Parse nominal overlaps if present
        var overlapX: Double = 0
        var overlapY: Double = 0
        if let lvl0 = sections["LAYER_\(zoomHierIndex)_LEVEL_0_SECTION"] {
            overlapX = Double(lvl0["OVERLAP_X"] ?? "") ?? 0
            overlapY = Double(lvl0["OVERLAP_Y"] ?? "") ?? 0
        }

        var props: [String: String] = [:]
        props["Slide Version"] = slideVersion
        if !slideType.isEmpty { props["Slide Type"] = slideType }
        props["Tile Grid"] = "\(tileCountX) × \(tileCountY)"
        props["Data Files"] = "\(dataFileNames.count)"
        if let mag = objectiveMag { props["Objective"] = "\(Int(mag))×" }

        return MRXSIniData(
            slideID: slideID,
            slideVersion: slideVersion,
            slideType: slideType,
            indexFileName: indexFileName,
            tileCountX: tileCountX,
            tileCountY: tileCountY,
            objectiveMagnification: objectiveMag,
            bitDepth: bitDepth,
            hierLayers: hierLayers,
            nonHierLayers: nonHierLayers,
            zoomHierIndex: zoomHierIndex,
            filterHierIndex: filterHierIndex,
            zoomLevels: zoomLevels,
            filters: filters,
            dataFileNames: dataFileNames,
            overlapX: overlapX,
            overlapY: overlapY,
            cameraDivisions: cameraDivisions,
            rawProperties: props
        )
    }

    private static func parseWavelengthCenter(_ raw: String?) -> Double? {
        guard let raw, !raw.isEmpty else { return nil }
        if let direct = Double(raw) { return direct > 0 ? direct : nil }
        if let first = raw.components(separatedBy: CharacterSet(charactersIn: "±/,- ")).first,
           let val = Double(first) {
            return val > 0 ? val : nil
        }
        return nil
    }

    private static func orderedDistinctFilterLevels(from filters: [MRXSFilterChannel]) -> [String] {
        var unique: [(name: String, parsedIndex: Int?, order: Int)] = []
        var seen = Set<String>()
        for (idx, f) in filters.enumerated() {
            if seen.insert(f.dataFilterLevel).inserted {
                let lower = f.dataFilterLevel.lowercased()
                let parsed: Int?
                if lower.hasPrefix("filterlevel_"),
                   let num = Int(lower.dropFirst("filterlevel_".count)) {
                    parsed = num
                } else {
                    parsed = nil
                }
                unique.append((f.dataFilterLevel, parsed, idx))
            }
        }
        unique.sort { lhs, rhs in
            switch (lhs.parsedIndex, rhs.parsedIndex) {
            case (let l?, let r?) where l != r: return l < r
            case (_?, nil): return true
            case (nil, _?): return false
            default: return lhs.order < rhs.order
            }
        }
        return unique.map(\.name)
    }

    // MARK: - Index.dat Binary Parser

    private struct ParsedIndex: Sendable {
        let tileMaps: [TileGroupLevelKey: [Int: TileRecord]]
        let associated: [AssociatedImageKind: TileRecord]
    }

    private static func parseIndexDat(
        at url: URL,
        ini: MRXSIniData,
        filterLevelNames: [String]
    ) throws -> ParsedIndex {
        let data = try Data(contentsOf: url)
        let slice = BinarySlice(data: data, isLittleEndian: true)

        // Header: 5-byte ASCII version ("01.02") + SLIDE_ID (ASCII) + hier_root (int32) + nonhier_root (int32)
        let versionLen = 5
        let idBytes = Array(ini.slideID.utf8)
        let headerAfterID = versionLen + idBytes.count
        guard data.count >= headerAfterID + 8 else {
            throw SlideError.corruptIndex("Index.dat too small (\(data.count) bytes)")
        }

        let versionStr = String(bytes: data[0..<versionLen], encoding: .ascii) ?? ""
        guard versionStr == "01.02" else {
            throw SlideError.corruptIndex("Unsupported Index.dat version '\(versionStr)' (expected '01.02')")
        }

        let foundID = String(bytes: data[versionLen..<headerAfterID], encoding: .ascii) ?? ""
        guard foundID.caseInsensitiveCompare(ini.slideID) == .orderedSame else {
            throw SlideError.corruptIndex("Index.dat SLIDE_ID mismatch ('\(foundID)' != '\(ini.slideID)')")
        }

        let hierRoot = Int(try slice.readUInt32(at: headerAfterID))
        let nonHierRoot = Int(try slice.readUInt32(at: headerAfterID + 4))
        guard hierRoot > 0, hierRoot < data.count else {
            throw SlideError.corruptIndex("Invalid hier_root pointer \(hierRoot)")
        }

        let zoomCount = ini.zoomLevels.count
        var tileMaps: [TileGroupLevelKey: [Int: TileRecord]] = [:]

        // Helper: read one hierarchical record at `recordIndex` into a dictionary keyed by `imageIndex`
        func readHierRecord(at recordIndex: Int) -> [Int: TileRecord]? {
            let ptrOffset = hierRoot + recordIndex * 4
            guard ptrOffset >= 0, ptrOffset + 4 <= data.count else { return nil }
            guard let listHead = try? Int(slice.readUInt32(at: ptrOffset)),
                  listHead > 0, listHead + 8 <= data.count else { return nil }
            guard let firstZero = try? Int(slice.readInt32(at: listHead)),
                  let firstPage = try? Int(slice.readUInt32(at: listHead + 4)) else { return nil }
            if firstZero != 0 { return nil }

            var map: [Int: TileRecord] = [:]
            var visitedPages = Set<Int>()
            var pagePtr = firstPage
            var safetyCounter = 0

            while pagePtr != 0 && safetyCounter < 1_000_000 {
                safetyCounter += 1
                guard visitedPages.insert(pagePtr).inserted else { break }
                guard pagePtr > 0, pagePtr + 8 <= data.count else { break }
                guard let count = try? Int(slice.readUInt32(at: pagePtr)),
                      let nextPage = try? Int(slice.readUInt32(at: pagePtr + 4)) else { break }
                guard count >= 0, pagePtr + 8 + count * 16 <= data.count else { break }

                var cursor = pagePtr + 8
                for _ in 0..<count {
                    guard let imageIdx = try? Int(slice.readInt32(at: cursor)),
                          let tileOffset = try? UInt64(slice.readUInt32(at: cursor + 4)),
                          let tileSize = try? Int(slice.readUInt32(at: cursor + 8)),
                          let fileno = try? Int(slice.readInt32(at: cursor + 12)) else { break }
                    if imageIdx >= 0 && tileSize > 0 && fileno >= 0 && fileno < ini.dataFileNames.count {
                        map[imageIdx] = TileRecord(
                            imageIndex: imageIdx,
                            offset: tileOffset,
                            size: tileSize,
                            fileNumber: fileno
                        )
                    }
                    cursor += 16
                }
                pagePtr = nextPage
            }
            return map
        }

        // Compute base record offset for each HIER layer.
        // Primary rule (3DHISTECH fluorescence & brightfield): each HIER layer allocates `zoomCount`
        // sequential slots in the hier offset table (`order * zoomCount`).
        var hierBases: [Int: Int] = [:]
        var cumulativeBases: [Int: Int] = [:]
        var runningCount = 0
        for (order, layer) in ini.hierLayers.enumerated() {
            hierBases[layer.index] = order * zoomCount
            cumulativeBases[layer.index] = runningCount
            runningCount += layer.count
        }

        let zoomBase = hierBases[ini.zoomHierIndex] ?? 0

        // Group 0 (FilterLevel_0 or brightfield RGB) always lives at the zoom hierarchy base.
        for lvl in 0..<zoomCount {
            if let map = readHierRecord(at: zoomBase + lvl) {
                tileMaps[TileGroupLevelKey(planeGroup: 0, level: lvl)] = map
            }
        }

        // Additional FilterLevel groups (FilterLevel_1, FilterLevel_2, ...)
        if filterLevelNames.count > 1, let fHier = ini.filterHierIndex {
            let cumulativeFilterBase = cumulativeBases[fHier] ?? (hierBases[fHier] ?? (2 * zoomCount))
            let strideFilterBase = hierBases[fHier] ?? cumulativeFilterBase

            func baseHasAnyTiles(_ baseSlot: Int) -> Bool {
                for lvl in 0..<zoomCount {
                    if let map = readHierRecord(at: baseSlot + lvl), !map.isEmpty {
                        return true
                    }
                }
                return false
            }

            for groupIdx in 1..<filterLevelNames.count {
                let groupOffset = (groupIdx - 1) * zoomCount
                // Prefer exact MIRAX cumulative HIER_k_COUNT offset across all zoom levels;
                // fall back to fixed `order * zoomCount` only if cumulative slots are completely empty.
                let cumCandidate = cumulativeFilterBase + groupOffset
                let strideCandidate = strideFilterBase + groupOffset
                let chosenBase: Int
                if baseHasAnyTiles(cumCandidate) {
                    chosenBase = cumCandidate
                } else if strideCandidate != cumCandidate && baseHasAnyTiles(strideCandidate) {
                    chosenBase = strideCandidate
                } else {
                    chosenBase = cumCandidate
                }

                for lvl in 0..<zoomCount {
                    if let map = readHierRecord(at: chosenBase + lvl) {
                        tileMaps[TileGroupLevelKey(planeGroup: groupIdx, level: lvl)] = map
                    }
                }
            }
        }

        // Parse Non-Hierarchical associated images (thumbnail, macro, label)
        var associated: [AssociatedImageKind: TileRecord] = [:]
        if nonHierRoot > 0, nonHierRoot < data.count {
            var nonHierRecordIdx = 0
            for layer in ini.nonHierLayers {
                for valName in layer.values {
                    let kind: AssociatedImageKind?
                    switch valName.lowercased() {
                    case "scandatalayer_slidepreview": kind = .thumbnail
                    case "scandatalayer_slidethumbnail": kind = .macro
                    case "scandatalayer_slidebarcode": kind = .label
                    default: kind = nil
                    }
                    if let kind {
                        let ptrOffset = nonHierRoot + nonHierRecordIdx * 4
                        if ptrOffset + 4 <= data.count,
                           let listHead = try? Int(slice.readUInt32(at: ptrOffset)),
                           listHead > 0, listHead + 8 <= data.count,
                           let pagePtr = try? Int(slice.readUInt32(at: listHead + 4)),
                           pagePtr > 0, pagePtr + 8 + 20 <= data.count,
                           let count = try? Int(slice.readUInt32(at: pagePtr)),
                           count >= 1 {
                            // Non-hierarchical entry: 2x int32 padding + offset + size + fileno (20 bytes)
                            let recStart = pagePtr + 8
                            if let off = try? UInt64(slice.readUInt32(at: recStart + 8)),
                               let sz = try? Int(slice.readUInt32(at: recStart + 12)),
                               let fno = try? Int(slice.readInt32(at: recStart + 16)),
                               sz > 0, fno >= 0, fno < ini.dataFileNames.count {
                                associated[kind] = TileRecord(imageIndex: 0, offset: off, size: sz, fileNumber: fno)
                            }
                        }
                    }
                    nonHierRecordIdx += 1
                }
            }
        }

        return ParsedIndex(tileMaps: tileMaps, associated: associated)
    }

    // MARK: - Helpers

    private static func buildCaseInsensitiveLookupMap(in directory: URL) -> [String: URL] {
        guard let items = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else {
            return [:]
        }
        var map: [String: URL] = [:]
        map.reserveCapacity(items.count)
        for item in items {
            map[item.lastPathComponent.lowercased()] = item
        }
        return map
    }

    private static func findFileCaseInsensitive(named targetName: String, in directory: URL) -> URL? {
        let direct = directory.appendingPathComponent(targetName)
        if FileManager.default.fileExists(atPath: direct.path) {
            return direct
        }
        let targetLower = targetName.lowercased()
        guard let items = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else {
            return nil
        }
        return items.first { $0.lastPathComponent.lowercased() == targetLower }
    }

    private static func padOrCropGray8(_ src: Data, srcW: Int, srcH: Int, dstW: Int, dstH: Int, fill: UInt8) -> Data {
        var out = Data(repeating: fill, count: dstW * dstH)
        let copyW = min(srcW, dstW)
        let copyH = min(srcH, dstH)
        src.withUnsafeBytes { sRaw in
            out.withUnsafeMutableBytes { dRaw in
                guard let s = sRaw.baseAddress?.assumingMemoryBound(to: UInt8.self),
                      let d = dRaw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                for y in 0..<copyH {
                    memcpy(d.advanced(by: y * dstW), s.advanced(by: y * srcW), copyW)
                }
            }
        }
        return out
    }

    private static func padOrCropRGBA8(
        _ src: Data,
        srcW: Int, srcH: Int,
        dstW: Int, dstH: Int,
        fillR: UInt8, fillG: UInt8, fillB: UInt8
    ) -> Data {
        var out = Data(count: dstW * dstH * 4)
        out.withUnsafeMutableBytes { dRaw in
            guard let d = dRaw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            let count = dstW * dstH
            for i in 0..<count {
                let o = i * 4
                d[o] = fillR
                d[o + 1] = fillG
                d[o + 2] = fillB
                d[o + 3] = 255
            }
            let copyW = min(srcW, dstW) * 4
            let copyH = min(srcH, dstH)
            src.withUnsafeBytes { sRaw in
                guard let s = sRaw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                for y in 0..<copyH {
                    memcpy(d.advanced(by: y * dstW * 4), s.advanced(by: y * srcW * 4), copyW)
                }
            }
        }
        return out
    }
}
