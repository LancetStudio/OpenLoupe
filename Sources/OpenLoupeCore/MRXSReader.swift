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

    // Stitched virtual-tile state (active whenever position buffer, overlaps, or sparse fluorescence fill exist)
    private let usesStitchedVirtualGrid: Bool
    private let stitchedBuckets: [TileKey: [PlacedSubtile]]
    private let stitchedLevelPositionsPerImage: [Int]
    private let rawImageCache: RawImageDecodeCache?

    internal var debugOpenDataFileCount: Int {
        dataFilePool.currentOpenFileCount
    }

    private struct RawRecordKey: Hashable, Sendable {
        let fileNumber: Int
        let offset: UInt64
        let size: Int
    }

    private struct PlacedSubtile: Sendable {
        let record: TileRecord
        let srcX: Float
        let srcY: Float
        let width: Float
        let height: Float
        let dstX: Float
        let dstY: Float
        let camDstX: Float
        let camDstY: Float
        let camW: Float
        let camH: Float
    }

    private struct CameraPosition: Sendable {
        let flag: UInt8
        let pos0X: Int64
        let pos0Y: Int64
    }

    private struct PositionBufferRecord: Sendable {
        let record: TileRecord
        let isCompressed: Bool
    }

    /// Coalesced single-flight LRU cache for raw decoded MIRAX images shared across adjacent stitched virtual tiles.
    private actor RawImageDecodeCache {
        private struct Entry {
            let tile: DecodedTile
            let cost: Int
            var stamp: UInt64
        }

        private let maxBytes: Int
        private var currentBytes: Int = 0
        private var tick: UInt64 = 0
        private var entries: [RawRecordKey: Entry] = [:]
        private var inFlight: [RawRecordKey: Task<DecodedTile, Error>] = [:]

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
            key: RawRecordKey,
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
        private let allowedDirectoryPath: String
        private let maxOpenFiles: Int
        private let lock = NSLock()
        private var openFiles: [Int: OpenEntry] = [:]
        private var tick: UInt64 = 0

        init(urls: [URL], allowedDirectoryURL: URL, maxOpenFiles: Int = 24) {
            self.urls = urls
            self.allowedDirectoryPath = allowedDirectoryURL.resolvingSymlinksInPath().standardizedFileURL.path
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
                throw SlideError.ioFailure(
                    OpenLoupeLocalization.format("Invalid MRXS data file index (%lld).", Int64(fileNumber))
                )
            }
            guard length >= 0, length <= MRXSReader.maxDecodedTileBytes else {
                throw SlideError.decodingFailure(OpenLoupeLocalization.string("MRXS tile dimensions exceed memory budget."))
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
                let resolvedTargetPath = targetURL.resolvingSymlinksInPath().standardizedFileURL.path
                let dirPrefix = allowedDirectoryPath.hasSuffix("/") ? allowedDirectoryPath : (allowedDirectoryPath + "/")
                guard resolvedTargetPath.hasPrefix(dirPrefix) else {
                    throw SlideError.ioFailure(
                        OpenLoupeLocalization.format("MRXS data file '%@' is outside the companion folder.", targetURL.lastPathComponent)
                    )
                }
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
        let overlapX: Double
        let overlapY: Double
        let mppX: Double?
        let mppY: Double?
        let imageFormat: String
        let fillBGR: Int
        let fillColorRGB: SIMD3<Float>
    }

    private struct MRXSFilterChannel: Sendable {
        let index: Int
        let name: String
        let rawColorRGB: SIMD3<Float>
        let modifiedColorRGB: SIMD3<Float>
        let modifyEnabled: Bool
        let storingChannel: Int
        let dataFilterLevel: String
        let excitationNm: Double?
        let emissionNm: Double?

        var hasAnyDeclaredColor: Bool {
            (rawColorRGB.x + rawColorRGB.y + rawColorRGB.z) > 0.01
                || (modifiedColorRGB.x + modifiedColorRGB.y + modifiedColorRGB.z) > 0.01
        }
    }

    private struct MRXSHierLayer: Sendable {
        let index: Int
        let name: String
        let count: Int
        let values: [String]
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
            let realIniURL = url.standardizedFileURL.resolvingSymlinksInPath()
            let expectedParent = realIniURL.deletingLastPathComponent()
            if let companionDirectoryURL {
                heldTokens.append(SecurityScopedToken(url: companionDirectoryURL))
                let nestedParent = companionDirectoryURL.appendingPathComponent(expectedParent.lastPathComponent)
                if Self.directoriesMatch(companionDirectoryURL, expected: expectedParent) {
                    resolvedDataDir = companionDirectoryURL
                } else if Self.directoriesMatch(nestedParent, expected: expectedParent) {
                    resolvedDataDir = nestedParent
                } else {
                    throw SlideError.companionDirectoryMismatch(
                        expectedDirectoryURL: expectedParent,
                        selectedDirectoryURL: companionDirectoryURL
                    )
                }
            } else {
                guard fm.isReadableFile(atPath: expectedParent.path) else {
                    throw SlideError.companionDirectoryAccessRequired(expectedDirectoryURL: expectedParent)
                }
                resolvedDataDir = expectedParent
            }
            displayTitle = expectedParent.lastPathComponent
            sourceURL = url
        } else if url.pathExtension.lowercased() == "mrxs" {
            // Resolve symlinked .mrxs anchor first so expected companion directory follows the real slide location.
            let resolvedAnchor = url.standardizedFileURL.resolvingSymlinksInPath()
            let expectedDir = resolvedAnchor.deletingPathExtension()
            if let companionDirectoryURL {
                heldTokens.append(SecurityScopedToken(url: companionDirectoryURL))
                // User might have selected either the companion folder itself or its parent folder.
                // Verify directory identity strictly against expectedDir (even if a parent folder also contains a Slidedat.ini).
                let nestedDir = companionDirectoryURL.appendingPathComponent(expectedDir.lastPathComponent)
                let directMatches = Self.directoriesMatch(companionDirectoryURL, expected: expectedDir)
                let nestedMatches = !directMatches && Self.directoriesMatch(nestedDir, expected: expectedDir)

                if directMatches {
                    guard Self.findFileCaseInsensitive(named: "Slidedat.ini", in: companionDirectoryURL) != nil else {
                        throw SlideError.companionDirectoryMissing(expectedDirectoryURL: expectedDir)
                    }
                    resolvedDataDir = companionDirectoryURL
                } else if nestedMatches {
                    guard Self.findFileCaseInsensitive(named: "Slidedat.ini", in: nestedDir) != nil else {
                        throw SlideError.companionDirectoryMissing(expectedDirectoryURL: expectedDir)
                    }
                    resolvedDataDir = nestedDir
                } else {
                    throw SlideError.companionDirectoryMismatch(
                        expectedDirectoryURL: expectedDir,
                        selectedDirectoryURL: companionDirectoryURL
                    )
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
                        throw SlideError.corruptMetadata(
                            OpenLoupeLocalization.format("Slidedat.ini was not found inside '%@'.", expectedDir.lastPathComponent)
                        )
                    }
                } else {
                    // Under macOS App Sandbox, `fileExists` returns false for sibling folders without permission.
                    let probeParent = expectedDir.deletingLastPathComponent()
                    if !fm.isReadableFile(atPath: probeParent.path) || Self.readAccessDenied(expectedDir) {
                        throw SlideError.companionDirectoryAccessRequired(expectedDirectoryURL: expectedDir)
                    }
                    throw SlideError.companionDirectoryMissing(expectedDirectoryURL: expectedDir)
                }
            }
            displayTitle = expectedDir.lastPathComponent
            sourceURL = url
        } else {
            throw SlideError.unsupportedFormat(
                OpenLoupeLocalization.format("'%@' is not a valid MRXS slide or folder.", url.lastPathComponent)
            )
        }

        self.accessGroup = SecurityScopedAccessGroup(tokens: heldTokens)
        self.dataDirectoryURL = resolvedDataDir

        // Build a single case-insensitive lookup map for the data directory (O(N) instead of O(N^2))
        let dirMap = Self.buildCaseInsensitiveLookupMap(in: resolvedDataDir)

        // Locate Slidedat.ini
        guard let iniURL = dirMap["slidedat.ini"] ?? Self.findFileCaseInsensitive(named: "Slidedat.ini", in: resolvedDataDir) else {
            throw SlideError.corruptMetadata(
                OpenLoupeLocalization.format("Slidedat.ini was not found inside '%@'.", resolvedDataDir.lastPathComponent)
            )
        }

        let ini = try Self.parseSlidedatINI(at: iniURL)
        self.ini = ini

        // Locate Index.dat
        guard let indexURL = dirMap[ini.indexFileName.lowercased()] ?? Self.findFileCaseInsensitive(named: ini.indexFileName, in: resolvedDataDir) else {
            if companionDirectoryURL == nil, Self.readAccessDenied(resolvedDataDir.appendingPathComponent(ini.indexFileName)) {
                throw SlideError.companionDirectoryAccessRequired(expectedDirectoryURL: resolvedDataDir)
            }
            throw SlideError.corruptIndex(
                OpenLoupeLocalization.format("Index file '%@' was not found inside '%@'.", ini.indexFileName, resolvedDataDir.lastPathComponent)
            )
        }

        if companionDirectoryURL == nil, !fm.isReadableFile(atPath: indexURL.path) {
            throw SlideError.companionDirectoryAccessRequired(expectedDirectoryURL: resolvedDataDir)
        }

        // Validate Data*.dat file paths without eagerly opening all file descriptors
        var resolvedDataURLs: [URL] = []
        resolvedDataURLs.reserveCapacity(ini.dataFileNames.count)
        for name in ini.dataFileNames {
            guard let fileURL = dirMap[name.lowercased()] ?? Self.findFileCaseInsensitive(named: name, in: resolvedDataDir) else {
                throw SlideError.ioFailure(
                    OpenLoupeLocalization.format("Missing MRXS data file '%@' in '%@'.", name, resolvedDataDir.lastPathComponent)
                )
            }
            resolvedDataURLs.append(fileURL)
        }
        self.dataFilePool = DataFilePool(urls: resolvedDataURLs, allowedDirectoryURL: resolvedDataDir, maxOpenFiles: 24)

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
                return hasNamedFilter || hasWavelength || f.hasAnyDeclaredColor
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
                let rawSum = f.rawColorRGB.x + f.rawColorRGB.y + f.rawColorRGB.z
                let modSum = f.modifiedColorRGB.x + f.modifiedColorRGB.y + f.modifiedColorRGB.z
                let modifiedDiffers = abs(f.modifiedColorRGB.x - f.rawColorRGB.x) > 0.01
                    || abs(f.modifiedColorRGB.y - f.rawColorRGB.y) > 0.01
                    || abs(f.modifiedColorRGB.z - f.rawColorRGB.z) > 0.01
                let color: SIMD3<Float>
                if f.modifyEnabled && modifiedDiffers && modSum > 0.01 {
                    color = f.modifiedColorRGB
                } else if let hinted = Self.colorHintFromSlideTitle(displayTitle, filterName: f.name) {
                    color = hinted
                } else if f.modifyEnabled && modSum > 0.01 {
                    color = f.modifiedColorRGB
                } else if rawSum > 0.01 {
                    color = f.rawColorRGB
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
            throw SlideError.corruptMetadata(OpenLoupeLocalization.string("Slidedat.ini contains no valid zoom levels."))
        }
        let baseStep = max(1, steps[0])
        let groupCount = max(1, distinctFilterLevels.count)

        var allL0Indices = Set<Int>()
        for g in 0..<groupCount {
            if let l0Map = parsedIndex.tileMaps[TileGroupLevelKey(planeGroup: g, level: 0)] {
                allL0Indices.formUnion(l0Map.keys)
            }
        }

        let nominalL0Cols = max(1, (ini.tileCountX + baseStep - 1) / baseStep)
        let nominalL0Rows = max(1, (ini.tileCountY + baseStep - 1) / baseStep)
        let nominalL0TileCount = nominalL0Cols * nominalL0Rows
        let hasSparseFluorescenceFill = isFluo && (baseZoom.fillBGR != 0) && !allL0Indices.isEmpty && (allL0Indices.count < nominalL0TileCount)
        let hasPositionBuffer = parsedIndex.positionRecord != nil
        let hasNominalOverlap = abs(ini.overlapX) > 1e-6 || abs(ini.overlapY) > 1e-6
        let needsStitching = hasPositionBuffer || hasNominalOverlap || hasSparseFluorescenceFill

        var pyramidLevels: [PyramidLevel] = []
        var builtBuckets: [TileKey: [PlacedSubtile]] = [:]
        var builtPosPerImage: [Int] = []
        let bg: SIMD3<Float> = isFluo ? SIMD3<Float>(0, 0, 0) : baseZoom.fillColorRGB

        if needsStitching {
            let div = max(1, ini.cameraDivisions)
            let floorCamCols = max(1, ini.tileCountX / div)
            let floorCamRows = max(1, ini.tileCountY / div)
            let ceilCamCols = max(1, (ini.tileCountX + div - 1) / div)
            let ceilCamRows = max(1, (ini.tileCountY + div - 1) / div)

            var cameraPositions: [CameraPosition] = []
            var camCols = floorCamCols
            var camRows = floorCamRows

            if let decodedPos = try Self.loadCameraPositions(
                record: parsedIndex.positionRecord,
                dataFilePool: self.dataFilePool,
                floorCount: floorCamCols * floorCamRows,
                ceilCount: ceilCamCols * ceilCamRows,
                baseStep: baseStep
            ) {
                cameraPositions = decodedPos
                // The last camera row may be partial even when every column is complete.
                if decodedPos.count == ceilCamCols * ceilCamRows {
                    camCols = ceilCamCols
                    camRows = ceilCamRows
                }
            }

            // An implicit grid may be very sparse. Compute its coordinates only
            // for indexed tiles instead of allocating one entry per camera.
            var advanceX: Int64 = 0
            var advanceY: Int64 = 0
            if cameraPositions.isEmpty {
                camCols = ceilCamCols
                camRows = ceilCamRows
                guard let dx = Int32(exactly: (Double(baseZoom.tileWidth * div) - ini.overlapX * Double(baseStep)).rounded()),
                      let dy = Int32(exactly: (Double(baseZoom.tileHeight * div) - ini.overlapY * Double(baseStep)).rounded()),
                      dx > 0, dy > 0 else {
                    throw SlideError.corruptMetadata(OpenLoupeLocalization.string("Invalid MRXS overlap or geometry configuration."))
                }
                advanceX = Int64(dx)
                advanceY = Int64(dy)
            }

            func position(x: Int, y: Int) -> CameraPosition? {
                if cameraPositions.isEmpty {
                    return CameraPosition(flag: 1, pos0X: Int64(x) * advanceX, pos0Y: Int64(y) * advanceY)
                }
                let index = y * camCols + x
                return cameraPositions.indices.contains(index) ? cameraPositions[index] : nil
            }
            let hasExplicitFlags = cameraPositions.isEmpty || cameraPositions.contains { $0.flag != 0 }
            func isValidCamera(_ cam: CameraPosition, xp: Int, yp: Int) -> Bool {
                if hasExplicitFlags {
                    return cam.flag != 0
                } else if cam.pos0X == 0 && cam.pos0Y == 0 && (xp != 0 || yp != 0) {
                    return false
                }
                return true
            }

            // Build active camera seed sets: prefer Level 0 across all groups when present; when Level 0
            // is completely empty, derive active cameras from each group's finest non-empty zoom level so
            // stitched L1+ tiles still populate `stitchedBuckets` and render cleanly.
            var seedLevels: [(levelIndex: Int, indices: Set<Int>)] = []
            if !allL0Indices.isEmpty {
                seedLevels.append((levelIndex: 0, indices: allL0Indices))
            } else {
                var byLevel: [Int: Set<Int>] = [:]
                for g in 0..<groupCount {
                    for lvl in 1..<ini.zoomLevels.count {
                        if let map = parsedIndex.tileMaps[TileGroupLevelKey(planeGroup: g, level: lvl)],
                           !map.isEmpty {
                            byLevel[lvl, default: []].formUnion(map.keys)
                            break
                        }
                    }
                }
                for lvl in byLevel.keys.sorted() {
                    if let indices = byLevel[lvl], !indices.isEmpty {
                        seedLevels.append((levelIndex: lvl, indices: indices))
                    }
                }
            }

            var activeCameras = Set<Int>()
            var minOrigin0X = Int64.max
            var minOrigin0Y = Int64.max
            var maxExtent0X = Int64.min
            var maxExtent0Y = Int64.min

            for (seedLevelIdx, seedIndices) in seedLevels {
                let seedZoom = ini.zoomLevels[seedLevelIdx]
                let seedConcat = max(1, steps[seedLevelIdx])
                let seedPositionsPerImage = max(1, seedConcat / div)
                let seedSubSpan0W: Int64
                let seedSubSpan0H: Int64
                if seedLevelIdx == 0 {
                    seedSubSpan0W = Int64(baseZoom.tileWidth * min(baseStep, div))
                    seedSubSpan0H = Int64(baseZoom.tileHeight * min(baseStep, div))
                } else {
                    seedSubSpan0W = max(Int64(1), Int64((Double(seedZoom.tileWidth) / Double(seedPositionsPerImage) * Double(seedConcat)).rounded()))
                    seedSubSpan0H = max(Int64(1), Int64((Double(seedZoom.tileHeight) / Double(seedPositionsPerImage) * Double(seedConcat)).rounded()))
                }

                for imageIdx in seedIndices.sorted() {
                    let ix = imageIdx % ini.tileCountX
                    let iy = imageIdx / ini.tileCountX
                    for yi in 0..<seedPositionsPerImage {
                        let yy = iy + yi * div
                        guard yy < ini.tileCountY else { break }
                        let yp = yy / div
                        guard yp >= 0, yp < camRows else { continue }
                        for xi in 0..<seedPositionsPerImage {
                            let xx = ix + xi * div
                            guard xx < ini.tileCountX else { break }
                            let xp = xx / div
                            guard xp >= 0, xp < camCols else { continue }
                            let cp = yp * camCols + xp
                            guard let cam = position(x: xp, y: yp), isValidCamera(cam, xp: xp, yp: yp) else { continue }

                            activeCameras.insert(cp)
                            let p0X = cam.pos0X + Int64(baseZoom.tileWidth) * Int64(xx - xp * div)
                            let p0Y = cam.pos0Y + Int64(baseZoom.tileHeight) * Int64(yy - yp * div)
                            minOrigin0X = min(minOrigin0X, p0X)
                            minOrigin0Y = min(minOrigin0Y, p0Y)
                            maxExtent0X = max(maxExtent0X, p0X + seedSubSpan0W)
                            maxExtent0Y = max(maxExtent0Y, p0Y + seedSubSpan0H)
                        }
                    }
                }
            }

            let origin0X: Int64
            let origin0Y: Int64
            let baseWidth: Int
            let baseHeight: Int
            if activeCameras.isEmpty || minOrigin0X >= maxExtent0X || minOrigin0Y >= maxExtent0Y {
                origin0X = 0
                origin0Y = 0
                baseWidth = max(1, Int(ceil((Double(ini.tileCountX) / Double(baseStep)) * Double(baseZoom.tileWidth))))
                baseHeight = max(1, Int(ceil((Double(ini.tileCountY) / Double(baseStep)) * Double(baseZoom.tileHeight))))
            } else {
                origin0X = minOrigin0X
                origin0Y = minOrigin0Y
                let span0X = max(Int64(baseStep), maxExtent0X - origin0X)
                let span0Y = max(Int64(baseStep), maxExtent0Y - origin0Y)
                baseWidth = max(1, Int((span0X + Int64(baseStep) - 1) / Int64(baseStep)))
                baseHeight = max(1, Int((span0Y + Int64(baseStep) - 1) / Int64(baseStep)))
            }

            let vTileSize = 512
            for (idx, z) in ini.zoomLevels.enumerated() {
                let concat = max(1, steps[idx])
                let positionsPerImage = max(1, concat / div)
                let imagesPerPosition = max(1, div / concat)
                let subW = Double(z.tileWidth) / Double(positionsPerImage)
                let subH = Double(z.tileHeight) / Double(positionsPerImage)

                // Prune ultra-coarse levels whose sub-tiles shrink below one 8x8 JPEG DCT block
                // once a compact overview level (<= 512 px) is already present.
                if idx > 0, let prev = pyramidLevels.last,
                   (subW < 8.0 || subH < 8.0),
                   max(prev.width, prev.height) <= 512 {
                    break
                }

                let ds = max(1.0, Double(concat) / Double(baseStep))
                let levelW = max(1, Int(ceil(Double(baseWidth) / ds)))
                let levelH = max(1, Int(ceil(Double(baseHeight) / ds)))
                let pyrLevel = PyramidLevel(
                    index: idx,
                    width: levelW,
                    height: levelH,
                    downsample: ds,
                    tileWidth: vTileSize,
                    tileHeight: vTileSize,
                    micronsPerPixelX: z.mppX ?? baseZoom.mppX.map { $0 * ds },
                    micronsPerPixelY: (z.mppY ?? z.mppX) ?? (baseZoom.mppY ?? baseZoom.mppX).map { $0 * ds }
                )
                pyramidLevels.append(pyrLevel)
                builtPosPerImage.append(positionsPerImage)

                let camW = Float(subW * Double(imagesPerPosition))
                let camH = Float(subH * Double(imagesPerPosition))
                let vTilesX = pyrLevel.tilesX
                let vTilesY = pyrLevel.tilesY

                for group in 0..<groupCount {
                    guard let levelMap = parsedIndex.tileMaps[TileGroupLevelKey(planeGroup: group, level: idx)] else {
                        continue
                    }
                    for imageIdx in levelMap.keys.sorted() {
                        guard let record = levelMap[imageIdx] else { continue }
                        let ix = imageIdx % ini.tileCountX
                        let iy = imageIdx / ini.tileCountX
                        for yi in 0..<positionsPerImage {
                            let yy = iy + yi * div
                            guard yy < ini.tileCountY else { break }
                            let yp = yy / div
                            guard yp >= 0, yp < camRows else { continue }
                            for xi in 0..<positionsPerImage {
                                let xx = ix + xi * div
                                guard xx < ini.tileCountX else { break }
                                let xp = xx / div
                                guard xp >= 0, xp < camCols else { continue }
                                let cp = yp * camCols + xp
                                guard activeCameras.contains(cp),
                                      let cam = position(x: xp, y: yp),
                                      isValidCamera(cam, xp: xp, yp: yp) else { continue }
                                let pos0X = cam.pos0X + Int64(baseZoom.tileWidth) * Int64(xx - xp * div)
                                let pos0Y = cam.pos0Y + Int64(baseZoom.tileHeight) * Int64(yy - yp * div)
                                let dstX = Double(pos0X - origin0X) / Double(concat)
                                let dstY = Double(pos0Y - origin0Y) / Double(concat)
                                let camDstX = Double(cam.pos0X - origin0X) / Double(concat)
                                let camDstY = Double(cam.pos0Y - origin0Y) / Double(concat)

                                let minCol = max(0, Int(floor(dstX / Double(vTileSize))))
                                let maxCol = min(vTilesX - 1, Int(floor((dstX + subW - 1e-5) / Double(vTileSize))))
                                let minRow = max(0, Int(floor(dstY / Double(vTileSize))))
                                let maxRow = min(vTilesY - 1, Int(floor((dstY + subH - 1e-5) / Double(vTileSize))))
                                guard minCol <= maxCol, minRow <= maxRow else { continue }

                                let placed = PlacedSubtile(
                                    record: record,
                                    srcX: Float(Double(xi) * subW),
                                    srcY: Float(Double(yi) * subH),
                                    width: Float(subW),
                                    height: Float(subH),
                                    dstX: Float(dstX),
                                    dstY: Float(dstY),
                                    camDstX: Float(camDstX),
                                    camDstY: Float(camDstY),
                                    camW: camW,
                                    camH: camH
                                )
                                for r in minRow...maxRow {
                                    for c in minCol...maxCol {
                                        builtBuckets[TileKey(level: idx, col: c, row: r, planeGroup: group), default: []].append(placed)
                                    }
                                }
                            }
                        }
                    }
                }
            }

            self.usesStitchedVirtualGrid = true
            self.stitchedBuckets = builtBuckets
            self.stitchedLevelPositionsPerImage = builtPosPerImage
            #if os(iOS)
            self.rawImageCache = RawImageDecodeCache(maxBytes: 32 * 1024 * 1024)
            #else
            self.rawImageCache = RawImageDecodeCache(maxBytes: 128 * 1024 * 1024)
            #endif
        } else {
            let baseWidth = max(1, Int(ceil((Double(ini.tileCountX) / Double(baseStep)) * Double(baseZoom.tileWidth))))
            let baseHeight = max(1, Int(ceil((Double(ini.tileCountY) / Double(baseStep)) * Double(baseZoom.tileHeight))))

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
                    downsampleY: dsY,
                    tileWidth: z.tileWidth,
                    tileHeight: z.tileHeight,
                    micronsPerPixelX: z.mppX ?? baseZoom.mppX.map { $0 * dsX },
                    micronsPerPixelY: (z.mppY ?? z.mppX) ?? (baseZoom.mppY ?? baseZoom.mppX).map { $0 * dsY }
                ))
            }

            self.usesStitchedVirtualGrid = false
            self.stitchedBuckets = [:]
            self.stitchedLevelPositionsPerImage = []
            self.rawImageCache = nil
        }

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

    public func purgeDecodedImages() async {
        await rawImageCache?.purge()
    }

    public func readTile(level: Int, col: Int, row: Int, planeGroup: Int) async throws -> DecodedTile? {
        guard level >= 0, level < metadata.levels.count, col >= 0, row >= 0 else {
            return nil
        }

        if usesStitchedVirtualGrid {
            return try await readStitchedVirtualTile(level: level, col: col, row: row, planeGroup: planeGroup)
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
        guard record.size <= Self.maxDecodedTileBytes else {
            throw SlideError.decodingFailure(OpenLoupeLocalization.string("MRXS tile dimensions exceed memory budget."))
        }

        let rawPayload = try dataFilePool.read(fileNumber: record.fileNumber, offset: record.offset, length: record.size)
        let targetW = ini.zoomLevels[level].tileWidth
        let targetH = ini.zoomLevels[level].tileHeight
        let (targetPixels, pxOverflow) = targetW.multipliedReportingOverflow(by: targetH)
        guard !pxOverflow, targetPixels > 0, targetPixels <= Self.maxDecodedTilePixels else {
            throw SlideError.decodingFailure(OpenLoupeLocalization.string("MRXS tile dimensions exceed memory budget."))
        }

        if isFluorescence {
            let decoded = try ImageCodec.decodeToPlanarFluorescence(rawPayload)
            try Self.validateDecodedTileBudget(decoded)
            switch decoded {
            case .planar8(let w, let h, let planes):
                let (bytes, bOv) = targetPixels.multipliedReportingOverflow(by: max(1, planes.count))
                guard !bOv, bytes <= Self.maxDecodedTileBytes else {
                    throw SlideError.decodingFailure(OpenLoupeLocalization.string("MRXS tile dimensions exceed memory budget."))
                }
                if w == targetW && h == targetH {
                    return .planar8(width: w, height: h, planes: planes)
                }
                let padded = planes.map { Self.padOrCropGray8($0, srcW: w, srcH: h, dstW: targetW, dstH: targetH, fill: 0) }
                return .planar8(width: targetW, height: targetH, planes: padded)
            case .planar16(let w, let h, let planes):
                let (bytes, bOv) = targetPixels.multipliedReportingOverflow(by: max(1, planes.count) * 2)
                guard !bOv, bytes <= Self.maxDecodedTileBytes else {
                    throw SlideError.decodingFailure(OpenLoupeLocalization.string("MRXS tile dimensions exceed memory budget."))
                }
                if w == targetW && h == targetH {
                    return .planar16(width: w, height: h, planes: planes)
                }
                let padded = planes.map { Self.padOrCropGray16($0, srcW: w, srcH: h, dstW: targetW, dstH: targetH, fill: 0) }
                return .planar16(width: targetW, height: targetH, planes: padded)
            default:
                return decoded
            }
        } else {
            let (w, h, rgba) = try ImageCodec.decodeToRGBA8(rawPayload)
            let decodedTile = DecodedTile.rgba8(width: w, height: h, data: rgba)
            try Self.validateDecodedTileBudget(decodedTile)
            let (bytes, bOv) = targetPixels.multipliedReportingOverflow(by: 4)
            guard !bOv, bytes <= Self.maxDecodedTileBytes else {
                throw SlideError.decodingFailure(OpenLoupeLocalization.string("MRXS tile dimensions exceed memory budget."))
            }
            if w == targetW && h == targetH {
                return decodedTile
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

    private static func validateDecodedTileBudget(_ tile: DecodedTile) throws {
        let (px, pxOv) = tile.width.multipliedReportingOverflow(by: tile.height)
        guard !pxOv, px > 0, px <= Self.maxDecodedTilePixels else {
            throw SlideError.decodingFailure(OpenLoupeLocalization.string("MRXS tile dimensions exceed memory budget."))
        }
        let totalBytes: Int
        switch tile {
        case .rgba8(_, _, let d): totalBytes = d.count
        case .gray8(_, _, let d): totalBytes = d.count
        case .gray16(_, _, let d): totalBytes = d.count
        case .planar8(_, _, let ps): totalBytes = ps.reduce(0) { $0 + $1.count }
        case .planar16(_, _, let ps): totalBytes = ps.reduce(0) { $0 + $1.count }
        }
        guard totalBytes <= Self.maxDecodedTileBytes else {
            throw SlideError.decodingFailure(OpenLoupeLocalization.string("MRXS tile dimensions exceed memory budget."))
        }
    }

    private func readStitchedVirtualTile(level: Int, col: Int, row: Int, planeGroup: Int) async throws -> DecodedTile? {
        let key = TileKey(level: level, col: col, row: row, planeGroup: planeGroup)
        guard let subtiles = stitchedBuckets[key], !subtiles.isEmpty,
              let cache = rawImageCache else {
            return nil
        }

        let pyrLevel = metadata.levels[level]
        let vW = pyrLevel.tileWidth
        let vH = pyrLevel.tileHeight
        let (vPixels, vPxOv) = vW.multipliedReportingOverflow(by: vH)
        guard !vPxOv, vPixels > 0, vPixels <= Self.maxDecodedTilePixels,
              vPixels <= Self.maxDecodedTileBytes / 16 else {
            throw SlideError.decodingFailure(OpenLoupeLocalization.string("MRXS tile dimensions exceed memory budget."))
        }
        let vOriginX = col * vW
        let vOriginY = row * vH
        let validW = min(vW, max(0, pyrLevel.width - vOriginX))
        let validH = min(vH, max(0, pyrLevel.height - vOriginY))
        guard validW > 0, validH > 0 else { return nil }

        // Decode every unique raw MIRAX image referenced by this virtual tile once via coalesced LRU cache.
        var decodedByRecord: [RawRecordKey: DecodedTile] = [:]
        decodedByRecord.reserveCapacity(subtiles.count)
        let pool = self.dataFilePool
        let fluo = self.isFluorescence

        for sub in subtiles {
            let r = sub.record
            let rKey = RawRecordKey(fileNumber: r.fileNumber, offset: r.offset, size: r.size)
            if decodedByRecord[rKey] != nil { continue }
            guard r.fileNumber >= 0, r.fileNumber < pool.count, r.size > 0 else { continue }
            guard r.size <= Self.maxDecodedTileBytes else {
                throw SlideError.decodingFailure(OpenLoupeLocalization.string("MRXS tile dimensions exceed memory budget."))
            }
            let tile = try await cache.decodeOnce(key: rKey) {
                let rawPayload = try pool.read(fileNumber: r.fileNumber, offset: r.offset, length: r.size)
                let decoded: DecodedTile
                if fluo {
                    decoded = try ImageCodec.decodeToPlanarFluorescence(rawPayload)
                } else {
                    let (w, h, rgba) = try ImageCodec.decodeToRGBA8(rawPayload)
                    decoded = .rgba8(width: w, height: h, data: rgba)
                }
                try Self.validateDecodedTileBudget(decoded)
                return decoded
            }
            decodedByRecord[rKey] = tile
        }
        guard !decodedByRecord.isEmpty else { return nil }

        let positionsPerImage = level < stitchedLevelPositionsPerImage.count ? stitchedLevelPositionsPerImage[level] : 1
        let pixelCount = vW * vH
        var weightSum = [Float](repeating: 0, count: pixelCount)
        var accumR = [Float](repeating: 0, count: pixelCount)
        var accumG = [Float](repeating: 0, count: pixelCount)
        var accumB = [Float](repeating: 0, count: pixelCount)

        if isFluorescence {
            let is16Bit = decodedByRecord.values.contains {
                if case .planar16 = $0 { return true }
                return false
            }

            if is16Bit {
                for sub in subtiles {
                    let rKey = RawRecordKey(fileNumber: sub.record.fileNumber, offset: sub.record.offset, size: sub.record.size)
                    guard let rawTile = decodedByRecord[rKey] else { continue }
                    Self.compositeSubtileFluorescence16(
                        sub: sub,
                        rawTile: rawTile,
                        positionsPerImage: positionsPerImage,
                        vOriginX: vOriginX, vOriginY: vOriginY,
                        vW: vW, validW: validW, validH: validH,
                        weightSum: &weightSum,
                        accumR: &accumR, accumG: &accumG, accumB: &accumB
                    )
                }
                var outR = Data(count: pixelCount * 2)
                var outG = Data(count: pixelCount * 2)
                var outB = Data(count: pixelCount * 2)
                outR.withUnsafeMutableBytes { drRaw in
                    outG.withUnsafeMutableBytes { dgRaw in
                        outB.withUnsafeMutableBytes { dbRaw in
                            guard let dr = drRaw.baseAddress?.assumingMemoryBound(to: UInt16.self),
                                  let dg = dgRaw.baseAddress?.assumingMemoryBound(to: UInt16.self),
                                  let db = dbRaw.baseAddress?.assumingMemoryBound(to: UInt16.self) else { return }
                            for i in 0..<pixelCount {
                                let w = weightSum[i]
                                guard w > 0 else { continue }
                                let invW = 1.0 / w
                                dr[i] = UInt16(clamping: Int(accumR[i] * invW + 0.5)).littleEndian
                                dg[i] = UInt16(clamping: Int(accumG[i] * invW + 0.5)).littleEndian
                                db[i] = UInt16(clamping: Int(accumB[i] * invW + 0.5)).littleEndian
                            }
                        }
                    }
                }
                return .planar16(width: vW, height: vH, planes: [outR, outG, outB])
            } else {
                for sub in subtiles {
                    let rKey = RawRecordKey(fileNumber: sub.record.fileNumber, offset: sub.record.offset, size: sub.record.size)
                    guard let rawTile = decodedByRecord[rKey],
                          case .planar8(let rawW, let rawH, let srcPlanes) = rawTile,
                          srcPlanes.count >= 3 else { continue }
                    Self.compositeSubtileFluorescence8(
                        sub: sub,
                        rawW: rawW, rawH: rawH, srcPlanes: srcPlanes,
                        positionsPerImage: positionsPerImage,
                        vOriginX: vOriginX, vOriginY: vOriginY,
                        vW: vW, validW: validW, validH: validH,
                        weightSum: &weightSum,
                        accumR: &accumR, accumG: &accumG, accumB: &accumB
                    )
                }
                var outR = Data(count: pixelCount)
                var outG = Data(count: pixelCount)
                var outB = Data(count: pixelCount)
                outR.withUnsafeMutableBytes { drRaw in
                    outG.withUnsafeMutableBytes { dgRaw in
                        outB.withUnsafeMutableBytes { dbRaw in
                            guard let dr = drRaw.baseAddress?.assumingMemoryBound(to: UInt8.self),
                                  let dg = dgRaw.baseAddress?.assumingMemoryBound(to: UInt8.self),
                                  let db = dbRaw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                            for i in 0..<pixelCount {
                                let w = weightSum[i]
                                guard w > 0 else { continue }
                                let invW = 1.0 / w
                                dr[i] = UInt8(clamping: Int(accumR[i] * invW + 0.5))
                                dg[i] = UInt8(clamping: Int(accumG[i] * invW + 0.5))
                                db[i] = UInt8(clamping: Int(accumB[i] * invW + 0.5))
                            }
                        }
                    }
                }
                return .planar8(width: vW, height: vH, planes: [outR, outG, outB])
            }
        } else {
            let bg = metadata.backgroundColor
            let fillR = UInt8(clamping: Int((bg.x * 255).rounded()))
            let fillG = UInt8(clamping: Int((bg.y * 255).rounded()))
            let fillB = UInt8(clamping: Int((bg.z * 255).rounded()))
            for sub in subtiles {
                let rKey = RawRecordKey(fileNumber: sub.record.fileNumber, offset: sub.record.offset, size: sub.record.size)
                guard let rawTile = decodedByRecord[rKey],
                      case .rgba8(let rawW, let rawH, let srcRGBA) = rawTile else { continue }
                Self.compositeSubtileBrightfieldRGBA8(
                    sub: sub,
                    rawW: rawW, rawH: rawH, srcRGBA: srcRGBA,
                    positionsPerImage: positionsPerImage,
                    vOriginX: vOriginX, vOriginY: vOriginY,
                    vW: vW, validW: validW, validH: validH,
                    weightSum: &weightSum,
                    accumR: &accumR, accumG: &accumG, accumB: &accumB
                )
            }
            var outRGBA = Data(count: pixelCount * 4)
            outRGBA.withUnsafeMutableBytes { dRaw in
                guard let d = dRaw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                for i in 0..<pixelCount {
                    let o = i * 4
                    let w = weightSum[i]
                    if w > 0 {
                        let invW = 1.0 / w
                        d[o] = UInt8(clamping: Int(accumR[i] * invW + 0.5))
                        d[o + 1] = UInt8(clamping: Int(accumG[i] * invW + 0.5))
                        d[o + 2] = UInt8(clamping: Int(accumB[i] * invW + 0.5))
                    } else {
                        d[o] = fillR
                        d[o + 1] = fillG
                        d[o + 2] = fillB
                    }
                    d[o + 3] = 255
                }
            }
            return .rgba8(width: vW, height: vH, data: outRGBA)
        }
    }

    public func readAssociatedImage(_ kind: AssociatedImageKind) async throws -> CGImage? {
        guard let record = associatedEntries[kind],
              record.fileNumber >= 0, record.fileNumber < dataFilePool.count,
              record.size > 0 else {
            return nil
        }
        guard record.size <= Self.maxDecodedTileBytes else {
            throw SlideError.decodingFailure(OpenLoupeLocalization.string("MRXS tile dimensions exceed memory budget."))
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
            throw SlideError.corruptMetadata(OpenLoupeLocalization.string("Cannot decode Slidedat.ini text encoding."))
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
            throw SlideError.corruptMetadata(OpenLoupeLocalization.format("Required section '%@' is missing from Slidedat.ini.", "[GENERAL]"))
        }
        guard let hier = sections["HIERARCHICAL"] else {
            throw SlideError.corruptMetadata(OpenLoupeLocalization.format("Required section '%@' is missing from Slidedat.ini.", "[HIERARCHICAL]"))
        }
        guard let datafile = sections["DATAFILE"] else {
            throw SlideError.corruptMetadata(OpenLoupeLocalization.format("Required section '%@' is missing from Slidedat.ini.", "[DATAFILE]"))
        }

        guard let slideID = general["SLIDE_ID"], !slideID.isEmpty else {
            throw SlideError.corruptMetadata(OpenLoupeLocalization.format("Invalid MRXS metadata entry '%@' in Slidedat.ini.", "GENERAL.SLIDE_ID"))
        }
        // Index.dat stores the flattened image index as a signed 32-bit integer.
        guard let tileCountX = Int(general["IMAGENUMBER_X"] ?? ""), tileCountX > 0,
              let tileCountY = Int(general["IMAGENUMBER_Y"] ?? ""), tileCountY > 0,
              tileCountX <= (Int(Int32.max) + 1) / tileCountY else {
            throw SlideError.corruptMetadata(OpenLoupeLocalization.format("Invalid MRXS metadata entry '%@' in Slidedat.ini.", "GENERAL.IMAGENUMBER_X/Y"))
        }

        let slideVersion = general["SLIDE_VERSION"] ?? general["CURRENT_SLIDE_VERSION"] ?? ""
        let slideType = general["SLIDE_TYPE"] ?? ""
        let parsedObjMag = Double(general["OBJECTIVE_MAGNIFICATION"] ?? "")
        let objectiveMag: Double? = {
            guard let v = parsedObjMag, v.isFinite, v > 0, v <= 10_000 else { return nil }
            return v
        }()
        let bitDepth = max(8, min(16, Int(general["VIMSLIDE_SLIDE_BITDEPTH"] ?? "") ?? 8))
        let cameraDivisions = max(
            1,
            min(64, Int(general["CAMERAIMAGEDIVISIONSPERSIDE"] ?? general["CAMERA_IMAGE_DIVISIONS_PER_SIDE"] ?? "") ?? 1)
        )
        let indexFileName = (hier["INDEXFILE"] ?? "Index.dat").trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.isSafeSingleFilename(indexFileName) else {
            throw SlideError.corruptMetadata(OpenLoupeLocalization.format("Invalid MRXS metadata entry '%@' in Slidedat.ini.", "HIERARCHICAL.INDEXFILE"))
        }

        // Parse HIER_* layers dynamically
        let hierCount = Int(hier["HIER_COUNT"] ?? "") ?? 0
        guard hierCount >= 0, hierCount <= 64 else {
            throw SlideError.corruptMetadata(OpenLoupeLocalization.format("Invalid MRXS metadata entry '%@' in Slidedat.ini.", "HIER_COUNT"))
        }
        var hierLayers: [MRXSHierLayer] = []
        hierLayers.reserveCapacity(hierCount)
        var zoomHierIndex = 0
        var filterHierIndex: Int? = nil

        for i in 0..<hierCount {
            let name = hier["HIER_\(i)_NAME"] ?? ""
            let count = Int(hier["HIER_\(i)_COUNT"] ?? "") ?? 0
            guard count >= 0, count <= 4096 else {
                throw SlideError.corruptMetadata(OpenLoupeLocalization.format("Invalid MRXS metadata entry '%@' in Slidedat.ini.", "HIER_\(i)_COUNT"))
            }
            var vals: [String] = []
            vals.reserveCapacity(count)
            for j in 0..<count {
                vals.append(hier["HIER_\(i)_VAL_\(j)"] ?? "")
            }
            hierLayers.append(MRXSHierLayer(index: i, name: name, count: count, values: vals))
            let lower = name.lowercased()
            if lower.contains("zoom") && !lower.contains("mask") {
                zoomHierIndex = i
            } else if lower.contains("filter") && filterHierIndex == nil {
                filterHierIndex = i
            }
        }

        // Parse NONHIER_* layers
        let nonHierCount = Int(hier["NONHIER_COUNT"] ?? "") ?? 0
        guard nonHierCount >= 0, nonHierCount <= 256 else {
            throw SlideError.corruptMetadata(OpenLoupeLocalization.format("Invalid MRXS metadata entry '%@' in Slidedat.ini.", "NONHIER_COUNT"))
        }
        var nonHierLayers: [MRXSNonHierLayer] = []
        nonHierLayers.reserveCapacity(nonHierCount)
        for i in 0..<nonHierCount {
            let name = hier["NONHIER_\(i)_NAME"] ?? ""
            let count = Int(hier["NONHIER_\(i)_COUNT"] ?? "") ?? 0
            guard count >= 0, count <= 4096 else {
                throw SlideError.corruptMetadata(OpenLoupeLocalization.format("Invalid MRXS metadata entry '%@' in Slidedat.ini.", "NONHIER_\(i)_COUNT"))
            }
            var vals: [String] = []
            vals.reserveCapacity(count)
            for j in 0..<count {
                vals.append(hier["NONHIER_\(i)_VAL_\(j)"] ?? "")
            }
            nonHierLayers.append(MRXSNonHierLayer(index: i, name: name, values: vals))
        }

        // Parse DATAFILE list strictly preserving original file indices (missing FILE_i rejects the slide rather than shifting indices)
        let fileCount = Int(datafile["FILE_COUNT"] ?? "") ?? 0
        guard fileCount > 0, fileCount <= 65_536 else {
            throw SlideError.corruptMetadata(OpenLoupeLocalization.format("Invalid MRXS metadata entry '%@' in Slidedat.ini.", "DATAFILE.FILE_COUNT"))
        }
        var dataFileNames: [String] = []
        dataFileNames.reserveCapacity(fileCount)
        for i in 0..<fileCount {
            guard let rawFn = datafile["FILE_\(i)"]?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !rawFn.isEmpty else {
                throw SlideError.corruptMetadata(OpenLoupeLocalization.format("Invalid MRXS metadata entry '%@' in Slidedat.ini.", "DATAFILE.FILE_\(i)"))
            }
            guard Self.isSafeSingleFilename(rawFn) else {
                throw SlideError.corruptMetadata(OpenLoupeLocalization.format("Invalid MRXS metadata entry '%@' in Slidedat.ini.", "DATAFILE.FILE_\(i)"))
            }
            dataFileNames.append(rawFn)
        }

        // Parse zoom levels
        let isFluoHint = slideType.lowercased().contains("fluo")
        let zoomCount = hierLayers.first(where: { $0.index == zoomHierIndex })?.count ?? 0
        var zoomLevels: [MRXSZoomLevel] = []
        for lvl in 0..<zoomCount {
            let secName = (hier["HIER_\(zoomHierIndex)_VAL_\(lvl)_SECTION"] ?? "LAYER_\(zoomHierIndex)_LEVEL_\(lvl)_SECTION").uppercased()
            let sec = sections[secName] ?? sections["LAYER_0_LEVEL_\(lvl)_SECTION"] ?? [:]
            let w = Int(sec["DIGITIZER_WIDTH"] ?? "") ?? 256
            let h = Int(sec["DIGITIZER_HEIGHT"] ?? "") ?? 256
            let concat = Int(sec["IMAGE_CONCAT_FACTOR"] ?? "") ?? (lvl == 0 ? 0 : 1)
            let ovX = Double(sec["OVERLAP_X"] ?? "") ?? 0
            let ovY = Double(sec["OVERLAP_Y"] ?? "") ?? 0
            let (tilePx, tilePxOverflow) = w.multipliedReportingOverflow(by: h)
            guard (1...32_768).contains(w), (1...32_768).contains(h),
                  !tilePxOverflow, tilePx <= Self.maxDecodedTilePixels,
                  (0...28).contains(concat), ovX.isFinite, ovY.isFinite else {
                throw SlideError.corruptMetadata(OpenLoupeLocalization.string("Invalid MRXS overlap or geometry configuration."))
            }
            let mppX = Double(sec["MICROMETER_PER_PIXEL_X"] ?? "").flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
            let mppY = Double(sec["MICROMETER_PER_PIXEL_Y"] ?? "").flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
            let fmt = sec["IMAGE_FORMAT"] ?? general["COMPRESSION"] ?? "JPEG"
            let fillBGR = Int(sec["IMAGE_FILL_COLOR_BGR"] ?? "") ?? (isFluoHint ? 0 : 0xFFFFFF)
            let fillRGB = SIMD3<Float>(
                Float(fillBGR & 0xFF) / 255.0,
                Float((fillBGR >> 8) & 0xFF) / 255.0,
                Float((fillBGR >> 16) & 0xFF) / 255.0
            )
            zoomLevels.append(MRXSZoomLevel(
                index: lvl,
                tileWidth: w,
                tileHeight: h,
                concatFactor: concat,
                overlapX: ovX,
                overlapY: ovY,
                mppX: mppX,
                mppY: mppY,
                imageFormat: fmt,
                fillBGR: fillBGR,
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
                let mr = Float(Int(sec["MODIFIED_COLOR_R"] ?? "") ?? 0) / 255.0
                let mg = Float(Int(sec["MODIFIED_COLOR_G"] ?? "") ?? 0) / 255.0
                let mb = Float(Int(sec["MODIFIED_COLOR_B"] ?? "") ?? 0) / 255.0
                let modifyEnabled = (sec["MODIFY"] ?? "ON").trimmingCharacters(in: .whitespacesAndNewlines).uppercased() != "OFF"
                let storingCh = Int(sec["STORING_CHANNEL_NUMBER"] ?? "") ?? (fIdx % 3)
                let dataFL = sec["DATA_IN_THIS_FILTER_LEVEL"] ?? "FilterLevel_\(fIdx / 3)"
                let exNm = parseWavelengthCenter(sec["EXCITATION_WAVELENGTH"])
                let emNm = parseWavelengthCenter(sec["EMISSION_WAVELENGTH"])

                filters.append(MRXSFilterChannel(
                    index: fIdx,
                    name: filterName,
                    rawColorRGB: SIMD3<Float>(r, g, b),
                    modifiedColorRGB: SIMD3<Float>(mr, mg, mb),
                    modifyEnabled: modifyEnabled,
                    storingChannel: storingCh,
                    dataFilterLevel: dataFL,
                    excitationNm: exNm,
                    emissionNm: emNm
                ))
            }
        }

        // Nominal level-0 overlaps
        let overlapX = zoomLevels.first?.overlapX ?? 0
        let overlapY = zoomLevels.first?.overlapY ?? 0

        var props: [String: String] = [:]
        props["Slide Version"] = slideVersion
        if !slideType.isEmpty { props["Slide Type"] = slideType }
        props["Tile Grid"] = "\(tileCountX) × \(tileCountY)"
        props["Data Files"] = "\(dataFileNames.count)"
        if let mag = objectiveMag {
            props["Objective"] = abs(mag - mag.rounded()) < 0.05
                ? "\(Int(mag.rounded()))×"
                : String(format: "%.2g×", mag)
        }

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

    public static func parseWavelengthCenter(_ raw: String?) -> Double? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let direct = Double(trimmed), direct.isFinite, direct > 0, direct <= 100_000 {
            return direct
        }
        // Extract the first positive numeric token (handles formats like "527/20", "450±25", "455nm", "BP 460/50").
        var numberBuffer = ""
        var sawDecimalPoint = false
        for scalar in trimmed.unicodeScalars {
            if CharacterSet.decimalDigits.contains(scalar) {
                numberBuffer.unicodeScalars.append(scalar)
            } else if scalar == "." && !numberBuffer.isEmpty && !sawDecimalPoint {
                sawDecimalPoint = true
                numberBuffer.unicodeScalars.append(scalar)
            } else if !numberBuffer.isEmpty {
                break
            }
        }
        guard !numberBuffer.isEmpty, let val = Double(numberBuffer),
              val.isFinite, val > 0, val <= 100_000 else {
            return nil
        }
        return val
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
        let positionRecord: PositionBufferRecord?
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
            throw SlideError.corruptIndex(OpenLoupeLocalization.string("Index.dat is incomplete or corrupt."))
        }

        let versionStr = String(bytes: data[0..<versionLen], encoding: .ascii) ?? ""
        guard versionStr == "01.02" else {
            throw SlideError.corruptIndex(OpenLoupeLocalization.format("Unsupported Index.dat version '%@'.", versionStr))
        }

        let foundID = String(bytes: data[versionLen..<headerAfterID], encoding: .ascii) ?? ""
        guard foundID.caseInsensitiveCompare(ini.slideID) == .orderedSame else {
            throw SlideError.corruptIndex(OpenLoupeLocalization.string("Index.dat slide ID does not match Slidedat.ini."))
        }

        let hierRoot = Int(try slice.readUInt32(at: headerAfterID))
        let nonHierRoot = Int(try slice.readUInt32(at: headerAfterID + 4))
        guard hierRoot > 0, hierRoot < data.count else {
            throw SlideError.corruptIndex(OpenLoupeLocalization.string("Index.dat is incomplete or corrupt."))
        }

        let zoomCount = ini.zoomLevels.count
        var tileMaps: [TileGroupLevelKey: [Int: TileRecord]] = [:]

        // Helper: read one hierarchical record at `recordIndex` into a dictionary keyed by `imageIndex`.
        // Legitimate empty/sparse levels (`listHead == 0` or `firstPage == 0`) return nil / empty map,
        // while truncated, cyclic, or out-of-bounds page chains throw `SlideError.corruptIndex`.
        func readHierRecord(at recordIndex: Int, strict: Bool = false) throws -> [Int: TileRecord]? {
            let ptrOffset = hierRoot + recordIndex * 4
            guard ptrOffset >= 0, ptrOffset + 4 <= data.count else {
                if strict {
                    throw SlideError.corruptIndex(
                        OpenLoupeLocalization.string("MRXS Index.dat hierarchy pointer table is truncated.")
                    )
                }
                return nil
            }
            let listHead = Int(try slice.readUInt32(at: ptrOffset))
            if listHead == 0 { return nil }
            guard listHead > 0, listHead + 8 <= data.count else {
                if strict {
                    throw SlideError.corruptIndex(
                        OpenLoupeLocalization.string("MRXS Index.dat contains an out-of-bounds hierarchy pointer.")
                    )
                }
                return nil
            }
            let firstZero = Int(try slice.readInt32(at: listHead))
            let firstPage = Int(try slice.readUInt32(at: listHead + 4))
            if firstZero != 0 {
                if strict {
                    throw SlideError.corruptIndex(
                        OpenLoupeLocalization.string("MRXS Index.dat contains a malformed hierarchy list header.")
                    )
                }
                return nil
            }

            var map: [Int: TileRecord] = [:]
            var visitedPages = Set<Int>()
            var pagePtr = firstPage
            var safetyCounter = 0

            while pagePtr != 0 {
                safetyCounter += 1
                guard safetyCounter <= 1_000_000,
                      visitedPages.insert(pagePtr).inserted,
                      pagePtr > 0, pagePtr + 8 <= data.count else {
                    throw SlideError.corruptIndex(
                        OpenLoupeLocalization.string("MRXS Index.dat contains a cyclic or truncated tile index page.")
                    )
                }
                let count = Int(try slice.readUInt32(at: pagePtr))
                let nextPage = Int(try slice.readUInt32(at: pagePtr + 4))
                let (entryBytes, entryOverflow) = count.multipliedReportingOverflow(by: 16)
                guard count >= 0, !entryOverflow, pagePtr + 8 + entryBytes <= data.count else {
                    throw SlideError.corruptIndex(
                        OpenLoupeLocalization.string("MRXS Index.dat contains a truncated tile record page.")
                    )
                }

                var cursor = pagePtr + 8
                for _ in 0..<count {
                    let imageIdx = Int(try slice.readInt32(at: cursor))
                    let tileOffset = UInt64(try slice.readUInt32(at: cursor + 4))
                    let tileSize = Int(try slice.readUInt32(at: cursor + 8))
                    let fileno = Int(try slice.readInt32(at: cursor + 12))
                    if imageIdx >= 0 && tileSize > 0 && fileno >= 0 && fileno < ini.dataFileNames.count {
                        guard tileSize <= Self.maxDecodedTileBytes else {
                            throw SlideError.corruptIndex(
                                OpenLoupeLocalization.string("MRXS tile dimensions exceed memory budget.")
                            )
                        }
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

        // Compute base record offset and Cartesian product stride for each HIER layer.
        // In 3DHISTECH Index.dat, hier_root is a multi-dimensional array [hier_N]...[hier_1][hier_0]
        // where HIER_0 (zoom levels) has stride 1 and HIER_1 (filter levels) has stride HIER_0_COUNT.
        // On 4+ channel fluorescence slides, Filter 3 often references DATA_IN_THIS_FILTER_LEVEL = FilterLevel_3
        // (slot 3 * zoomCount), leaving FilterLevel_1 and FilterLevel_2 empty!
        var hierBases: [Int: Int] = [:]
        var cumulativeBases: [Int: Int] = [:]
        var productStrides: [Int: Int] = [:]
        var runningCount = 0
        var runningProduct = 1
        for (order, layer) in ini.hierLayers.enumerated() {
            hierBases[layer.index] = order * zoomCount
            cumulativeBases[layer.index] = runningCount
            productStrides[layer.index] = runningProduct
            runningCount += layer.count
            // A stride beyond the pointer table cannot reference a record.
            runningProduct = min(data.count / 4 + 1, runningProduct * max(1, layer.count))
        }

        let zoomBase = hierBases[ini.zoomHierIndex] ?? 0

        if !filterLevelNames.isEmpty, let fHier = ini.filterHierIndex {
            let filterLayer = ini.hierLayers.first(where: { $0.index == fHier })
            let filterStride = max(zoomCount, productStrides[fHier] ?? zoomCount)
            let cumulativeFilterBase = cumulativeBases[fHier] ?? (hierBases[fHier] ?? (2 * zoomCount))
            let strideFilterBase = hierBases[fHier] ?? cumulativeFilterBase

            let hierTableRecordCount: Int
            if nonHierRoot >= hierRoot && nonHierRoot <= data.count {
                hierTableRecordCount = (nonHierRoot - hierRoot) / 4
            } else {
                // When nonHierRoot == 0 (no non-hierarchical section) or does not follow hierRoot,
                // bound the hierarchy pointer table by data.count and the earliest valid listHead
                // located after hierRoot so strict index validation remains active.
                var tableEnd = data.count
                var idx = 0
                while hierRoot + (idx + 1) * 4 <= tableEnd {
                    let ptrOffset = hierRoot + idx * 4
                    let candidateHead = Int(try slice.readUInt32(at: ptrOffset))
                    if candidateHead >= hierRoot + (idx + 1) * 4 && candidateHead + 8 <= tableEnd {
                        let firstZero = Int(try slice.readInt32(at: candidateHead))
                        let firstPage = Int(try slice.readUInt32(at: candidateHead + 4))
                        if firstZero == 0 && (firstPage == 0 || (firstPage > 0 && firstPage + 8 <= data.count)) {
                            tableEnd = candidateHead
                        }
                    }
                    idx += 1
                }
                hierTableRecordCount = max(0, (tableEnd - hierRoot) / 4)
            }

            func baseHasLevel0Tiles(_ baseSlot: Int, propagateCorruption: Bool = false) throws -> Bool {
                if propagateCorruption {
                    let strict = baseSlot >= 0 && baseSlot < hierTableRecordCount
                    if let map = try readHierRecord(at: baseSlot, strict: strict), !map.isEmpty {
                        return true
                    }
                    return false
                }
                if let map = try? readHierRecord(at: baseSlot, strict: false), !map.isEmpty {
                    return true
                }
                return false
            }

            func baseHasAnyTiles(_ baseSlot: Int, propagateCorruption: Bool = false) throws -> Bool {
                for lvl in 0..<zoomCount {
                    let slot = baseSlot + lvl
                    if propagateCorruption {
                        let strict = slot >= 0 && slot < hierTableRecordCount
                        if let map = try readHierRecord(at: slot, strict: strict), !map.isEmpty {
                            return true
                        }
                    } else if let map = try? readHierRecord(at: slot, strict: false), !map.isEmpty {
                        return true
                    }
                }
                return false
            }

            // Pre-compute exact filter slots for ALL logical groups (including group 0 when the first active
            // filter is sparse, e.g. FilterLevel_2) so sparse groups never read physical slot 0 or steal another slot.
            var exactSlotByGroup: [Int: Int] = [:]
            for g in 0..<filterLevelNames.count {
                let flLower = filterLevelNames[g].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                var k: Int? = filterLayer?.values.firstIndex(where: {
                    $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == flLower
                })
                if k == nil, flLower.hasPrefix("filterlevel_"),
                   let parsed = Int(flLower.dropFirst("filterlevel_".count)), parsed >= 0 {
                    k = parsed
                }
                if let k, k <= data.count / 4 / filterStride {
                    exactSlotByGroup[g] = zoomBase + k * filterStride
                }
            }
            let allExactSlots = Set(exactSlotByGroup.values)
            var usedGroupBases: Set<Int> = []

            for groupIdx in 0..<filterLevelNames.count {
                let ownExactSlot = exactSlotByGroup[groupIdx]
                let groupOffset = max(0, groupIdx - 1) * zoomCount
                var candidates: [Int] = []
                func addCandidate(_ slot: Int) {
                    guard slot >= 0, !candidates.contains(slot), !usedGroupBases.contains(slot) else { return }
                    if slot != ownExactSlot && allExactSlots.contains(slot) { return }
                    candidates.append(slot)
                }
                if let ownSlot = ownExactSlot { addCandidate(ownSlot) }
                if groupIdx == 0 {
                    // Only fall back to zoomBase (physical slot 0) when group 0 did not resolve to a higher filter slot.
                    if ownExactSlot == nil || ownExactSlot == zoomBase {
                        addCandidate(zoomBase)
                    } else {
                        if cumulativeFilterBase != zoomBase { addCandidate(cumulativeFilterBase) }
                        if strideFilterBase != zoomBase { addCandidate(strideFilterBase) }
                    }
                } else {
                    addCandidate(zoomBase + groupIdx * filterStride)
                    addCandidate(cumulativeFilterBase + groupOffset)
                    addCandidate(strideFilterBase + groupOffset)
                }

                let fallbackCandidates = candidates.filter { $0 != ownExactSlot }
                let chosenBase: Int?
                if let ownSlot = ownExactSlot {
                    let ownSlotFitsInTable = ownSlot >= 0 && ownSlot + zoomCount <= hierTableRecordCount
                    if try baseHasLevel0Tiles(ownSlot, propagateCorruption: true) {
                        chosenBase = ownSlot
                    } else if let overlappingFallback = fallbackCandidates.first(where: {
                        // In legacy non-Cartesian cumulative tables with a smaller intermediate layer,
                        // cumulativeFilterBase can lie strictly inside (ownSlot ..< ownSlot + zoomCount);
                        // avoid mistaking that fallback's L0 record for ownSlot's L1+ record.
                        $0 > ownSlot && $0 < ownSlot + zoomCount && ((try? baseHasLevel0Tiles($0)) == true)
                    }) {
                        chosenBase = overlappingFallback
                    } else if try baseHasAnyTiles(ownSlot, propagateCorruption: true) {
                        // Prefer ownExactSlot if it has tiles at ANY zoom level (e.g. empty L0, valid L1+)
                        // before falling back to unrelated unlisted slots.
                        chosenBase = ownSlot
                    } else if !ownSlotFitsInTable && hierTableRecordCount >= zoomCount {
                        // Only fall back to legacy cumulative/stride candidates when the hierarchy pointer
                        // table cannot accommodate ownExactSlot (genuine legacy non-Cartesian layout).
                        // When all fallback candidates are also empty, pick the first in-bounds candidate
                        // (or leave the filter group empty) instead of strict-reading out-of-bounds ownSlot.
                        chosenBase = fallbackCandidates.first(where: { (try? baseHasLevel0Tiles($0)) == true })
                            ?? fallbackCandidates.first(where: { (try? baseHasAnyTiles($0)) == true })
                            ?? fallbackCandidates.first(where: { $0 >= 0 && $0 + zoomCount <= hierTableRecordCount })
                    } else {
                        // Complete Cartesian hierarchy accommodates ownExactSlot (or pointer table is genuinely
                        // truncated below one zoom chain): keep ownExactSlot empty or propagate truncation strictly.
                        chosenBase = ownSlot
                    }
                } else {
                    chosenBase = candidates.first(where: { (try? baseHasLevel0Tiles($0)) == true })
                        ?? candidates.first(where: { (try? baseHasAnyTiles($0)) == true })
                        ?? candidates.first(where: { $0 >= 0 && $0 + zoomCount <= hierTableRecordCount })
                        ?? (candidates.first ?? (groupIdx == 0 ? zoomBase : (cumulativeFilterBase + groupOffset)))
                }
                guard let chosenBase else { continue }
                usedGroupBases.insert(chosenBase)

                for lvl in 0..<zoomCount {
                    if let map = try readHierRecord(at: chosenBase + lvl, strict: true) {
                        tileMaps[TileGroupLevelKey(planeGroup: groupIdx, level: lvl)] = map
                    }
                }
            }
        } else {
            // Brightfield or single-hierarchy MRXS without a filter layer: group 0 lives at zoomBase.
            for lvl in 0..<zoomCount {
                if let map = try readHierRecord(at: zoomBase + lvl, strict: true) {
                    tileMaps[TileGroupLevelKey(planeGroup: 0, level: lvl)] = map
                }
            }
        }

        // Helper: walk a non-hierarchical linked list of pages and return the first valid record.
        // When `strict` is true (used for position buffers), corrupt/truncated/cyclic page chains throw
        // `SlideError.corruptIndex`, and over-budget records (`sz > maxDecodedTileBytes`) are returned
        // intact so `loadCameraPositions` fails explicitly instead of treating them as absent.
        func readFirstNonHierRecord(at recordIndex: Int, strict: Bool = false) throws -> TileRecord? {
            let ptrOffset = nonHierRoot + recordIndex * 4
            guard ptrOffset >= 0, ptrOffset + 4 <= data.count else {
                if strict {
                    throw SlideError.corruptIndex(
                        OpenLoupeLocalization.string("Index.dat is incomplete or corrupt.")
                    )
                }
                return nil
            }
            let listHead = Int(try slice.readUInt32(at: ptrOffset))
            if listHead == 0 { return nil }
            guard listHead > 0, listHead + 8 <= data.count else {
                if strict {
                    throw SlideError.corruptIndex(
                        OpenLoupeLocalization.string("Index.dat is incomplete or corrupt.")
                    )
                }
                return nil
            }
            var visited = Set<Int>()
            var pagePtr = listHead
            var safety = 0
            while pagePtr != 0 {
                safety += 1
                guard safety <= 4096,
                      visited.insert(pagePtr).inserted,
                      pagePtr > 0, pagePtr + 8 <= data.count else {
                    if strict {
                        throw SlideError.corruptIndex(
                            OpenLoupeLocalization.string("Index.dat is incomplete or corrupt.")
                        )
                    }
                    break
                }
                let count = Int(try slice.readUInt32(at: pagePtr))
                let nextPage = Int(try slice.readUInt32(at: pagePtr + 4))
                let (entryBytes, entryOverflow) = count.multipliedReportingOverflow(by: 20)
                guard count >= 0, !entryOverflow, entryBytes <= data.count - (pagePtr + 8) else {
                    if strict {
                        throw SlideError.corruptIndex(
                            OpenLoupeLocalization.string("Index.dat is incomplete or corrupt.")
                        )
                    }
                    break
                }
                if count > 0 {
                    for i in 0..<count {
                        let recStart = pagePtr + 8 + i * 20
                        // Non-hierarchical entry: 2x int32 padding + offset + size + fileno (20 bytes)
                        let off = UInt64(try slice.readUInt32(at: recStart + 8))
                        let sz = Int(try slice.readUInt32(at: recStart + 12))
                        let fno = Int(try slice.readInt32(at: recStart + 16))
                        if sz > 0 {
                            guard fno >= 0, fno < ini.dataFileNames.count else {
                                if strict {
                                    throw SlideError.corruptIndex(
                                        OpenLoupeLocalization.string("Index.dat is incomplete or corrupt.")
                                    )
                                }
                                continue
                            }
                            if !strict && sz > Self.maxDecodedTileBytes {
                                continue
                            }
                            return TileRecord(imageIndex: 0, offset: off, size: sz, fileNumber: fno)
                        }
                    }
                }
                pagePtr = nextPage
            }
            return nil
        }

        // Parse Non-Hierarchical associated images (thumbnail, macro, label) and slide position buffer
        var associated: [AssociatedImageKind: TileRecord] = [:]
        var vimslidePosIndices: [Int] = []
        var stitchingPosIndices: [Int] = []
        if nonHierRoot > 0, nonHierRoot < data.count {
            var nonHierRecordIdx = 0
            for layer in ini.nonHierLayers {
                let layerLower = layer.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                for (valIdx, valName) in layer.values.enumerated() {
                    let valLower = valName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    if layerLower == "vimslide_position_buffer" && valIdx == 0 {
                        vimslidePosIndices.append(nonHierRecordIdx)
                    } else if layerLower == "stitchingintensitylayer" && valIdx == 0 {
                        stitchingPosIndices.append(nonHierRecordIdx)
                    } else {
                        let kind: AssociatedImageKind?
                        switch valLower {
                        case "scandatalayer_slidepreview": kind = .thumbnail
                        case "scandatalayer_slidethumbnail": kind = .macro
                        case "scandatalayer_slidebarcode": kind = .label
                        default: kind = nil
                        }
                        if let kind, let rec = try readFirstNonHierRecord(at: nonHierRecordIdx) {
                            associated[kind] = rec
                        }
                    }
                    nonHierRecordIdx += 1
                }
            }
        }

        var vimslidePosRecord: TileRecord? = nil
        for idx in vimslidePosIndices where vimslidePosRecord == nil {
            vimslidePosRecord = try readFirstNonHierRecord(at: idx, strict: true)
        }
        var stitchingPosRecord: TileRecord? = nil
        if vimslidePosRecord == nil {
            for idx in stitchingPosIndices where stitchingPosRecord == nil {
                stitchingPosRecord = try readFirstNonHierRecord(at: idx, strict: true)
            }
        }

        let positionRecord: PositionBufferRecord?
        if let vimRec = vimslidePosRecord {
            positionRecord = PositionBufferRecord(record: vimRec, isCompressed: false)
        } else if let stitchRec = stitchingPosRecord {
            positionRecord = PositionBufferRecord(record: stitchRec, isCompressed: true)
        } else {
            positionRecord = nil
        }

        return ParsedIndex(tileMaps: tileMaps, associated: associated, positionRecord: positionRecord)
    }

    // MARK: - Slide Position Buffer & Sub-Tile Compositing Helpers

    private static func loadCameraPositions(
        record: PositionBufferRecord?,
        dataFilePool: DataFilePool,
        floorCount: Int,
        ceilCount: Int,
        baseStep: Int
    ) throws -> [CameraPosition]? {
        guard let record else {
            return nil
        }
        guard record.record.fileNumber >= 0,
              record.record.fileNumber < dataFilePool.count,
              record.record.size > 0 else {
            throw SlideError.corruptIndex(
                OpenLoupeLocalization.string("Index.dat is incomplete or corrupt.")
            )
        }
        guard record.record.size <= Self.maxDecodedTileBytes else {
            throw SlideError.corruptIndex(
                OpenLoupeLocalization.string("MRXS tile dimensions exceed memory budget.")
            )
        }
        let raw = try dataFilePool.read(
            fileNumber: record.record.fileNumber,
            offset: record.record.offset,
            length: record.record.size
        )

        let (expectedFloorBytes, floorOverflow) = floorCount.multipliedReportingOverflow(by: 9)
        let (expectedCeilBytes, ceilOverflow) = ceilCount.multipliedReportingOverflow(by: 9)
        let validFloorBytes = !floorOverflow && expectedFloorBytes > 0 ? expectedFloorBytes : -1
        let validCeilBytes = !ceilOverflow && expectedCeilBytes > 0 ? expectedCeilBytes : -1
        let expectedMaxBytes: Int? = {
            let maxExpected = max(validFloorBytes, validCeilBytes)
            return maxExpected > 0 ? maxExpected : nil
        }()

        let payload: Data
        let looksZlib = raw.count >= 2
            && (raw[raw.startIndex] & 0x0F) == 8
            && (raw[raw.startIndex] >> 4) <= 7
            && (((Int(raw[raw.startIndex]) << 8) | Int(raw[raw.startIndex + 1])) % 31 == 0)
        if record.isCompressed || (raw.count != validFloorBytes && raw.count != validCeilBytes && looksZlib) {
            let decompressed = try ImageCodec.decompressZlib(raw, expectedBytes: expectedMaxBytes)
            guard decompressed.count <= Self.maxDecodedTileBytes else {
                throw SlideError.corruptIndex(
                    OpenLoupeLocalization.string("MRXS tile dimensions exceed memory budget.")
                )
            }
            payload = decompressed
        } else {
            payload = raw
        }

        guard payload.count >= 9, payload.count % 9 == 0 else {
            throw SlideError.corruptIndex(
                OpenLoupeLocalization.string("Index.dat is incomplete or corrupt.")
            )
        }
        let count = payload.count / 9
        let slice = BinarySlice(data: payload, isLittleEndian: true)
        var out: [CameraPosition] = []
        out.reserveCapacity(count)
        let step64 = Int64(max(1, baseStep))
        for i in 0..<count {
            let off = i * 9
            let flag = payload[payload.startIndex + off]
            let rx = try slice.readInt32(at: off + 1)
            let ry = try slice.readInt32(at: off + 5)
            out.append(CameraPosition(
                flag: flag,
                pos0X: Int64(rx) * step64,
                pos0Y: Int64(ry) * step64
            ))
        }
        return out
    }

    private static func compositeSubtileBrightfieldRGBA8(
        sub: PlacedSubtile,
        rawW: Int, rawH: Int, srcRGBA: Data,
        positionsPerImage: Int,
        vOriginX: Int, vOriginY: Int,
        vW: Int, validW: Int, validH: Int,
        weightSum: inout [Float],
        accumR: inout [Float],
        accumG: inout [Float],
        accumB: inout [Float]
    ) {
        let ox0 = max(0, Int(floor(sub.dstX)) - vOriginX)
        let ox1 = min(validW - 1, Int(ceil(sub.dstX + sub.width)) - vOriginX)
        let oy0 = max(0, Int(floor(sub.dstY)) - vOriginY)
        let oy1 = min(validH - 1, Int(ceil(sub.dstY + sub.height)) - vOriginY)
        guard ox0 <= ox1, oy0 <= oy1, rawW > 0, rawH > 0 else { return }

        let dstMaxX = sub.dstX + sub.width
        let dstMaxY = sub.dstY + sub.height
        let camMaxX = sub.camDstX + sub.camW
        let camMaxY = sub.camDstY + sub.camH

        let sLoX = max(0, min(rawW - 1, Int(ceil(sub.srcX - 1e-3))))
        let sHiX = max(sLoX, min(rawW - 1, Int(floor(sub.srcX + sub.width - 1.0 + 1e-3))))
        let sLoY = max(0, min(rawH - 1, Int(ceil(sub.srcY - 1e-3))))
        let sHiY = max(sLoY, min(rawH - 1, Int(floor(sub.srcY + sub.height - 1.0 + 1e-3))))

        let useNearest = positionsPerImage == 1
            && abs(sub.dstX - sub.dstX.rounded()) < 1e-4
            && abs(sub.dstY - sub.dstY.rounded()) < 1e-4
            && abs(sub.srcX - sub.srcX.rounded()) < 1e-4
            && abs(sub.srcY - sub.srcY.rounded()) < 1e-4

        srcRGBA.withUnsafeBytes { sRaw in
            weightSum.withUnsafeMutableBufferPointer { wBuf in
                accumR.withUnsafeMutableBufferPointer { rBuf in
                    accumG.withUnsafeMutableBufferPointer { gBuf in
                        accumB.withUnsafeMutableBufferPointer { bBuf in
                            guard let s = sRaw.baseAddress?.assumingMemoryBound(to: UInt8.self),
                                  let wPtr = wBuf.baseAddress,
                                  let ar = rBuf.baseAddress,
                                  let ag = gBuf.baseAddress,
                                  let ab = bBuf.baseAddress else { return }
                            for oy in oy0...oy1 {
                                let gy = Float(vOriginY + oy) + 0.5
                                guard gy >= sub.dstY, gy < dstMaxY else { continue }
                                let my = min(gy - sub.camDstY, camMaxY - gy)
                                let sy = sub.srcY + (gy - sub.dstY)
                                let rowBase = oy * vW

                                if useNearest {
                                    let iy = min(sHiY, max(sLoY, Int(floor(sy))))
                                    let sRow = iy * rawW
                                    for ox in ox0...ox1 {
                                        let gx = Float(vOriginX + ox) + 0.5
                                        guard gx >= sub.dstX, gx < dstMaxX else { continue }
                                        let d = max(1e-3, min(min(gx - sub.camDstX, camMaxX - gx), my))
                                        let dn = min(1.0, d / max(64.0, 0.25 * min(sub.camW, sub.camH)))
                                        let dn2 = dn * dn
                                        let w = dn2 * dn2
                                        let idx = rowBase + ox
                                        let ix = min(sHiX, max(sLoX, Int(floor(sub.srcX + (gx - sub.dstX)))))
                                        let sIdx = (sRow + ix) * 4
                                        wPtr[idx] += w
                                        ar[idx] += Float(s[sIdx]) * w
                                        ag[idx] += Float(s[sIdx + 1]) * w
                                        ab[idx] += Float(s[sIdx + 2]) * w
                                    }
                                } else {
                                    let fy = min(Float(sHiY), max(Float(sLoY), sy - 0.5))
                                    let y0 = Int(floor(fy))
                                    let y1 = min(sHiY, y0 + 1)
                                    let ty = fy - Float(y0)
                                    let ity = 1.0 - ty
                                    let sRow0 = y0 * rawW
                                    let sRow1 = y1 * rawW
                                    for ox in ox0...ox1 {
                                        let gx = Float(vOriginX + ox) + 0.5
                                        guard gx >= sub.dstX, gx < dstMaxX else { continue }
                                        let d = max(1e-3, min(min(gx - sub.camDstX, camMaxX - gx), my))
                                        let dn = min(1.0, d / max(64.0, 0.25 * min(sub.camW, sub.camH)))
                                        let dn2 = dn * dn
                                        let w = dn2 * dn2
                                        let idx = rowBase + ox
                                        let fx = min(Float(sHiX), max(Float(sLoX), sub.srcX + (gx - sub.dstX) - 0.5))
                                        let x0 = Int(floor(fx))
                                        let x1 = min(sHiX, x0 + 1)
                                        let tx = fx - Float(x0)
                                        let itx = 1.0 - tx
                                        let w00 = itx * ity, w10 = tx * ity, w01 = itx * ty, w11 = tx * ty
                                        let i00 = (sRow0 + x0) * 4, i10 = (sRow0 + x1) * 4
                                        let i01 = (sRow1 + x0) * 4, i11 = (sRow1 + x1) * 4
                                        let r = Float(s[i00]) * w00 + Float(s[i10]) * w10 + Float(s[i01]) * w01 + Float(s[i11]) * w11
                                        let g = Float(s[i00 + 1]) * w00 + Float(s[i10 + 1]) * w10 + Float(s[i01 + 1]) * w01 + Float(s[i11 + 1]) * w11
                                        let b = Float(s[i00 + 2]) * w00 + Float(s[i10 + 2]) * w10 + Float(s[i01 + 2]) * w01 + Float(s[i11 + 2]) * w11
                                        wPtr[idx] += w
                                        ar[idx] += r * w
                                        ag[idx] += g * w
                                        ab[idx] += b * w
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    private static func compositeSubtileFluorescence8(
        sub: PlacedSubtile,
        rawW: Int, rawH: Int, srcPlanes: [Data],
        positionsPerImage: Int,
        vOriginX: Int, vOriginY: Int,
        vW: Int, validW: Int, validH: Int,
        weightSum: inout [Float],
        accumR: inout [Float],
        accumG: inout [Float],
        accumB: inout [Float]
    ) {
        let ox0 = max(0, Int(floor(sub.dstX)) - vOriginX)
        let ox1 = min(validW - 1, Int(ceil(sub.dstX + sub.width)) - vOriginX)
        let oy0 = max(0, Int(floor(sub.dstY)) - vOriginY)
        let oy1 = min(validH - 1, Int(ceil(sub.dstY + sub.height)) - vOriginY)
        guard ox0 <= ox1, oy0 <= oy1, rawW > 0, rawH > 0 else { return }

        let dstMaxX = sub.dstX + sub.width
        let dstMaxY = sub.dstY + sub.height
        let camMaxX = sub.camDstX + sub.camW
        let camMaxY = sub.camDstY + sub.camH

        let sLoX = max(0, min(rawW - 1, Int(ceil(sub.srcX - 1e-3))))
        let sHiX = max(sLoX, min(rawW - 1, Int(floor(sub.srcX + sub.width - 1.0 + 1e-3))))
        let sLoY = max(0, min(rawH - 1, Int(ceil(sub.srcY - 1e-3))))
        let sHiY = max(sLoY, min(rawH - 1, Int(floor(sub.srcY + sub.height - 1.0 + 1e-3))))

        let useNearest = positionsPerImage == 1
            && abs(sub.dstX - sub.dstX.rounded()) < 1e-4
            && abs(sub.dstY - sub.dstY.rounded()) < 1e-4
            && abs(sub.srcX - sub.srcX.rounded()) < 1e-4
            && abs(sub.srcY - sub.srcY.rounded()) < 1e-4

        srcPlanes[0].withUnsafeBytes { srRaw in
            srcPlanes[1].withUnsafeBytes { sgRaw in
                srcPlanes[2].withUnsafeBytes { sbRaw in
                    weightSum.withUnsafeMutableBufferPointer { wBuf in
                        accumR.withUnsafeMutableBufferPointer { rBuf in
                            accumG.withUnsafeMutableBufferPointer { gBuf in
                                accumB.withUnsafeMutableBufferPointer { bBuf in
                                    guard let sr = srRaw.baseAddress?.assumingMemoryBound(to: UInt8.self),
                                          let sg = sgRaw.baseAddress?.assumingMemoryBound(to: UInt8.self),
                                          let sb = sbRaw.baseAddress?.assumingMemoryBound(to: UInt8.self),
                                          let wPtr = wBuf.baseAddress,
                                          let ar = rBuf.baseAddress,
                                          let ag = gBuf.baseAddress,
                                          let ab = bBuf.baseAddress else { return }
                                    for oy in oy0...oy1 {
                                        let gy = Float(vOriginY + oy) + 0.5
                                        guard gy >= sub.dstY, gy < dstMaxY else { continue }
                                        let my = min(gy - sub.camDstY, camMaxY - gy)
                                        let sy = sub.srcY + (gy - sub.dstY)
                                        let rowBase = oy * vW

                                        if useNearest {
                                            let iy = min(sHiY, max(sLoY, Int(floor(sy))))
                                            let sRow = iy * rawW
                                            for ox in ox0...ox1 {
                                                let gx = Float(vOriginX + ox) + 0.5
                                                guard gx >= sub.dstX, gx < dstMaxX else { continue }
                                                let d = max(1e-3, min(min(gx - sub.camDstX, camMaxX - gx), my))
                                        let dn = min(1.0, d / max(64.0, 0.25 * min(sub.camW, sub.camH)))
                                        let dn2 = dn * dn
                                        let w = dn2 * dn2
                                                let idx = rowBase + ox
                                                let ix = min(sHiX, max(sLoX, Int(floor(sub.srcX + (gx - sub.dstX)))))
                                                let sIdx = sRow + ix
                                                wPtr[idx] += w
                                                ar[idx] += Float(sr[sIdx]) * w
                                                ag[idx] += Float(sg[sIdx]) * w
                                                ab[idx] += Float(sb[sIdx]) * w
                                            }
                                        } else {
                                            let fy = min(Float(sHiY), max(Float(sLoY), sy - 0.5))
                                            let y0 = Int(floor(fy))
                                            let y1 = min(sHiY, y0 + 1)
                                            let ty = fy - Float(y0)
                                            let ity = 1.0 - ty
                                            let sRow0 = y0 * rawW
                                            let sRow1 = y1 * rawW
                                            for ox in ox0...ox1 {
                                                let gx = Float(vOriginX + ox) + 0.5
                                                guard gx >= sub.dstX, gx < dstMaxX else { continue }
                                                let d = max(1e-3, min(min(gx - sub.camDstX, camMaxX - gx), my))
                                        let dn = min(1.0, d / max(64.0, 0.25 * min(sub.camW, sub.camH)))
                                        let dn2 = dn * dn
                                        let w = dn2 * dn2
                                                let idx = rowBase + ox
                                                let fx = min(Float(sHiX), max(Float(sLoX), sub.srcX + (gx - sub.dstX) - 0.5))
                                                let x0 = Int(floor(fx))
                                                let x1 = min(sHiX, x0 + 1)
                                                let tx = fx - Float(x0)
                                                let itx = 1.0 - tx
                                                let w00 = itx * ity, w10 = tx * ity, w01 = itx * ty, w11 = tx * ty
                                                let i00 = sRow0 + x0, i10 = sRow0 + x1
                                                let i01 = sRow1 + x0, i11 = sRow1 + x1
                                                let r = Float(sr[i00]) * w00 + Float(sr[i10]) * w10 + Float(sr[i01]) * w01 + Float(sr[i11]) * w11
                                                let g = Float(sg[i00]) * w00 + Float(sg[i10]) * w10 + Float(sg[i01]) * w01 + Float(sg[i11]) * w11
                                                let b = Float(sb[i00]) * w00 + Float(sb[i10]) * w10 + Float(sb[i01]) * w01 + Float(sb[i11]) * w11
                                                wPtr[idx] += w
                                                ar[idx] += r * w
                                                ag[idx] += g * w
                                                ab[idx] += b * w
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    private static func compositeSubtileFluorescence16(
        sub: PlacedSubtile,
        rawTile: DecodedTile,
        positionsPerImage: Int,
        vOriginX: Int, vOriginY: Int,
        vW: Int, validW: Int, validH: Int,
        weightSum: inout [Float],
        accumR: inout [Float],
        accumG: inout [Float],
        accumB: inout [Float]
    ) {
        let rawW = rawTile.width
        let rawH = rawTile.height
        let ox0 = max(0, Int(floor(sub.dstX)) - vOriginX)
        let ox1 = min(validW - 1, Int(ceil(sub.dstX + sub.width)) - vOriginX)
        let oy0 = max(0, Int(floor(sub.dstY)) - vOriginY)
        let oy1 = min(validH - 1, Int(ceil(sub.dstY + sub.height)) - vOriginY)
        guard ox0 <= ox1, oy0 <= oy1, rawW > 0, rawH > 0 else { return }

        let dstMaxX = sub.dstX + sub.width
        let dstMaxY = sub.dstY + sub.height
        let camMaxX = sub.camDstX + sub.camW
        let camMaxY = sub.camDstY + sub.camH

        let sLoX = max(0, min(rawW - 1, Int(ceil(sub.srcX - 1e-3))))
        let sHiX = max(sLoX, min(rawW - 1, Int(floor(sub.srcX + sub.width - 1.0 + 1e-3))))
        let sLoY = max(0, min(rawH - 1, Int(ceil(sub.srcY - 1e-3))))
        let sHiY = max(sLoY, min(rawH - 1, Int(floor(sub.srcY + sub.height - 1.0 + 1e-3))))

        let useNearest = positionsPerImage == 1
            && abs(sub.dstX - sub.dstX.rounded()) < 1e-4
            && abs(sub.dstY - sub.dstY.rounded()) < 1e-4
            && abs(sub.srcX - sub.srcX.rounded()) < 1e-4
            && abs(sub.srcY - sub.srcY.rounded()) < 1e-4

        let srcPlanes16: [Data]
        switch rawTile {
        case .planar16(_, _, let planes) where planes.count >= 3:
            srcPlanes16 = planes
        case .planar8(_, _, let planes8) where planes8.count >= 3:
            srcPlanes16 = planes8.map { p8 in
                var p16 = Data(count: p8.count * 2)
                p8.withUnsafeBytes { sRaw in
                    p16.withUnsafeMutableBytes { dRaw in
                        guard let s = sRaw.baseAddress?.assumingMemoryBound(to: UInt8.self),
                              let d = dRaw.baseAddress?.assumingMemoryBound(to: UInt16.self) else { return }
                        for i in 0..<p8.count { d[i] = (UInt16(s[i]) * 257).littleEndian }
                    }
                }
                return p16
            }
        default:
            return
        }

        srcPlanes16[0].withUnsafeBytes { srRaw in
            srcPlanes16[1].withUnsafeBytes { sgRaw in
                srcPlanes16[2].withUnsafeBytes { sbRaw in
                    weightSum.withUnsafeMutableBufferPointer { wBuf in
                        accumR.withUnsafeMutableBufferPointer { rBuf in
                            accumG.withUnsafeMutableBufferPointer { gBuf in
                                accumB.withUnsafeMutableBufferPointer { bBuf in
                                    guard let sr = srRaw.baseAddress?.assumingMemoryBound(to: UInt16.self),
                                          let sg = sgRaw.baseAddress?.assumingMemoryBound(to: UInt16.self),
                                          let sb = sbRaw.baseAddress?.assumingMemoryBound(to: UInt16.self),
                                          let wPtr = wBuf.baseAddress,
                                          let ar = rBuf.baseAddress,
                                          let ag = gBuf.baseAddress,
                                          let ab = bBuf.baseAddress else { return }
                                    for oy in oy0...oy1 {
                                        let gy = Float(vOriginY + oy) + 0.5
                                        guard gy >= sub.dstY, gy < dstMaxY else { continue }
                                        let my = min(gy - sub.camDstY, camMaxY - gy)
                                        let sy = sub.srcY + (gy - sub.dstY)
                                        let rowBase = oy * vW

                                        if useNearest {
                                            let iy = min(sHiY, max(sLoY, Int(floor(sy))))
                                            let sRow = iy * rawW
                                            for ox in ox0...ox1 {
                                                let gx = Float(vOriginX + ox) + 0.5
                                                guard gx >= sub.dstX, gx < dstMaxX else { continue }
                                                let d = max(1e-3, min(min(gx - sub.camDstX, camMaxX - gx), my))
                                        let dn = min(1.0, d / max(64.0, 0.25 * min(sub.camW, sub.camH)))
                                        let dn2 = dn * dn
                                        let w = dn2 * dn2
                                                let idx = rowBase + ox
                                                let ix = min(sHiX, max(sLoX, Int(floor(sub.srcX + (gx - sub.dstX)))))
                                                let sIdx = sRow + ix
                                                wPtr[idx] += w
                                                ar[idx] += Float(UInt16(littleEndian: sr[sIdx])) * w
                                                ag[idx] += Float(UInt16(littleEndian: sg[sIdx])) * w
                                                ab[idx] += Float(UInt16(littleEndian: sb[sIdx])) * w
                                            }
                                        } else {
                                            let fy = min(Float(sHiY), max(Float(sLoY), sy - 0.5))
                                            let y0 = Int(floor(fy))
                                            let y1 = min(sHiY, y0 + 1)
                                            let ty = fy - Float(y0)
                                            let ity = 1.0 - ty
                                            let sRow0 = y0 * rawW
                                            let sRow1 = y1 * rawW
                                            for ox in ox0...ox1 {
                                                let gx = Float(vOriginX + ox) + 0.5
                                                guard gx >= sub.dstX, gx < dstMaxX else { continue }
                                                let d = max(1e-3, min(min(gx - sub.camDstX, camMaxX - gx), my))
                                        let dn = min(1.0, d / max(64.0, 0.25 * min(sub.camW, sub.camH)))
                                        let dn2 = dn * dn
                                        let w = dn2 * dn2
                                                let idx = rowBase + ox
                                                let fx = min(Float(sHiX), max(Float(sLoX), sub.srcX + (gx - sub.dstX) - 0.5))
                                                let x0 = Int(floor(fx))
                                                let x1 = min(sHiX, x0 + 1)
                                                let tx = fx - Float(x0)
                                                let itx = 1.0 - tx
                                                let w00 = itx * ity, w10 = tx * ity, w01 = itx * ty, w11 = tx * ty
                                                let i00 = sRow0 + x0, i10 = sRow0 + x1
                                                let i01 = sRow1 + x0, i11 = sRow1 + x1
                                                let r = Float(UInt16(littleEndian: sr[i00])) * w00
                                                    + Float(UInt16(littleEndian: sr[i10])) * w10
                                                    + Float(UInt16(littleEndian: sr[i01])) * w01
                                                    + Float(UInt16(littleEndian: sr[i11])) * w11
                                                let g = Float(UInt16(littleEndian: sg[i00])) * w00
                                                    + Float(UInt16(littleEndian: sg[i10])) * w10
                                                    + Float(UInt16(littleEndian: sg[i01])) * w01
                                                    + Float(UInt16(littleEndian: sg[i11])) * w11
                                                let b = Float(UInt16(littleEndian: sb[i00])) * w00
                                                    + Float(UInt16(littleEndian: sb[i10])) * w10
                                                    + Float(UInt16(littleEndian: sb[i01])) * w01
                                                    + Float(UInt16(littleEndian: sb[i11])) * w11
                                                wPtr[idx] += w
                                                ar[idx] += r * w
                                                ag[idx] += g * w
                                                ab[idx] += b * w
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    // MARK: - Helpers

    /// Detects explicit `<filterName>-<color>` annotations in microscopy slide filenames
    /// (e.g. `CD14-520-GREEN+CD15-690-RED+CD11B-620-MAGENTA`).
    private static func colorHintFromSlideTitle(_ title: String, filterName: String) -> SIMD3<Float>? {
        let cleanFilter = filterName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard cleanFilter.count >= 2 else { return nil }
        let tokens = title.lowercased().components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }
        guard tokens.count >= 2 else { return nil }
        let colorMap: [String: SIMD3<Float>] = [
            "blue": SIMD3<Float>(0.15, 0.45, 1.00),
            "dapi": SIMD3<Float>(0.15, 0.45, 1.00),
            "green": SIMD3<Float>(0.10, 0.95, 0.25),
            "yellow": SIMD3<Float>(1.00, 0.85, 0.10),
            "gold": SIMD3<Float>(1.00, 0.85, 0.10),
            "orange": SIMD3<Float>(1.00, 0.45, 0.10),
            "magenta": SIMD3<Float>(1.00, 0.15, 0.90),
            "purple": SIMD3<Float>(0.80, 0.20, 1.00),
            "pink": SIMD3<Float>(1.00, 0.25, 0.75),
            "red": SIMD3<Float>(1.00, 0.15, 0.18),
            "cyan": SIMD3<Float>(0.05, 0.92, 0.98),
            "aqua": SIMD3<Float>(0.05, 0.92, 0.98),
            "white": SIMD3<Float>(0.96, 0.96, 0.96)
        ]
        for i in 0..<(tokens.count - 1) where tokens[i] == cleanFilter {
            if let rgb = colorMap[tokens[i + 1]] {
                return rgb
            }
        }
        return nil
    }

    private static func readAccessDenied(_ url: URL) -> Bool {
        do {
            _ = try FileManager.default.attributesOfItem(atPath: url.path)
            return false
        } catch {
            return (error as? CocoaError)?.code == .fileReadNoPermission
        }
    }

    private static let maxDecodedTilePixels = 64 * 1024 * 1024
    private static let maxDecodedTileBytes = 256 * 1024 * 1024

    private static func buildCaseInsensitiveLookupMap(in directory: URL) -> [String: URL] {
        guard let items = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else {
            return [:]
        }
        var map: [String: URL] = [:]
        map.reserveCapacity(items.count)
        for item in items {
            guard isInsideDirectory(item, directory: directory) else { continue }
            let resolved = item.resolvingSymlinksInPath()
            let isReg = (try? resolved.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile ?? false
            guard isReg else { continue }
            map[item.lastPathComponent.lowercased()] = item
        }
        return map
    }

    private static func isSafeSingleFilename(_ name: String) -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed != ".",
              trimmed != "..",
              !trimmed.contains("/"),
              !trimmed.contains("\\"),
              !trimmed.contains("\0") else {
            return false
        }
        return true
    }

    private static func isInsideDirectory(_ fileURL: URL, directory: URL) -> Bool {
        let basePath = directory.resolvingSymlinksInPath().standardizedFileURL.path
        let targetPath = fileURL.resolvingSymlinksInPath().standardizedFileURL.path
        let prefix = basePath.hasSuffix("/") ? basePath : (basePath + "/")
        return targetPath.hasPrefix(prefix)
    }

    private static func findFileCaseInsensitive(named targetName: String, in directory: URL) -> URL? {
        guard isSafeSingleFilename(targetName) else { return nil }
        func isValidRegularInside(_ url: URL) -> Bool {
            guard isInsideDirectory(url, directory: directory) else { return false }
            let resolved = url.resolvingSymlinksInPath()
            return (try? resolved.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile ?? false
        }
        let direct = directory.appendingPathComponent(targetName, isDirectory: false)
        if FileManager.default.fileExists(atPath: direct.path), isValidRegularInside(direct) {
            return direct
        }
        let targetLower = targetName.lowercased()
        guard let items = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else {
            return nil
        }
        guard let match = items.first(where: { $0.lastPathComponent.lowercased() == targetLower }),
              isValidRegularInside(match) else {
            return nil
        }
        return match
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

    private static func padOrCropGray16(_ src: Data, srcW: Int, srcH: Int, dstW: Int, dstH: Int, fill: UInt16) -> Data {
        var out = Data(count: dstW * dstH * 2)
        let copyBytes = min(srcW, dstW) * 2
        let copyH = min(srcH, dstH)
        src.withUnsafeBytes { sRaw in
            out.withUnsafeMutableBytes { dRaw in
                guard let s = sRaw.baseAddress?.assumingMemoryBound(to: UInt8.self),
                      let d = dRaw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                if fill != 0 {
                    let d16 = dRaw.baseAddress!.assumingMemoryBound(to: UInt16.self)
                    let le = fill.littleEndian
                    for i in 0..<(dstW * dstH) { d16[i] = le }
                }
                for y in 0..<copyH {
                    memcpy(d.advanced(by: y * dstW * 2), s.advanced(by: y * srcW * 2), copyBytes)
                }
            }
        }
        return out
    }

    /// Verifies that `candidate` refers to the exact same filesystem directory as `expected`.
    /// Prefers `fileResourceIdentifierKey` (handles case-insensitive APFS & symlinks reliably) and falls back
    /// to exact symlink-resolved normalized path comparison when resource identifiers are unavailable (e.g. some network volumes).
    static func directoriesMatch(_ candidate: URL, expected: URL) -> Bool {
        let candReal = candidate.standardizedFileURL.resolvingSymlinksInPath()
        let expReal = expected.standardizedFileURL.resolvingSymlinksInPath()

        let candRes = (try? candReal.resourceValues(forKeys: [.fileResourceIdentifierKey]))?.fileResourceIdentifier
        let expRes = (try? expReal.resourceValues(forKeys: [.fileResourceIdentifierKey]))?.fileResourceIdentifier
        if let candRes, let expRes {
            return candRes.isEqual(expRes)
        }
        return candReal.path == expReal.path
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
