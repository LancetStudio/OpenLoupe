import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers
import XCTest
import simd
import zlib
@testable import OpenLoupeCore

final class OpenLoupeCoreTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("OpenLoupeTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
    }

    // MARK: - 1. Multi-Channel Fluorescence MRXS (5 Channels across FilterLevel_0 & FilterLevel_1)

    func testFluorescenceMRXS5ChannelMultiFilterLevel() async throws {
        let slideURL = try createSyntheticFluorescenceMRXS(named: "Synthetic_5Ch_IF_20X")

        let reader = try OpenLoupeLoader.open(url: slideURL)
        let meta = reader.metadata

        XCTAssertEqual(meta.format, .mrxs)
        XCTAssertEqual(meta.colorMode, .fluorescenceMultiChannel)
        XCTAssertEqual(meta.channels.count, 5)
        XCTAssertEqual(meta.channels.map(\.name), ["DAPI", "MarkerA-520", "MarkerB-620", "MarkerC-690", "MarkerD-480"])
        XCTAssertEqual(meta.channels[0].planeGroup, 0)
        XCTAssertEqual(meta.channels[0].componentIndex, 0)
        XCTAssertEqual(meta.channels[1].planeGroup, 0)
        XCTAssertEqual(meta.channels[1].componentIndex, 1)
        XCTAssertEqual(meta.channels[2].planeGroup, 0)
        XCTAssertEqual(meta.channels[2].componentIndex, 2)
        XCTAssertEqual(meta.channels[3].planeGroup, 1)
        XCTAssertEqual(meta.channels[3].componentIndex, 0)
        XCTAssertEqual(meta.channels[4].planeGroup, 1)
        XCTAssertEqual(meta.channels[4].componentIndex, 1)

        XCTAssertEqual(meta.levels.count, 2)
        XCTAssertEqual(meta.baseWidth, 512)
        XCTAssertEqual(meta.baseHeight, 512)
        XCTAssertEqual(meta.micronsPerPixelX ?? 0, 0.325, accuracy: 1e-4)
        XCTAssertEqual(meta.objectiveMagnification, 20)
        XCTAssertTrue(meta.availableAssociatedImages.contains(.thumbnail))
        XCTAssertTrue(meta.availableAssociatedImages.contains(.label))

        // Verify FilterLevel_0 tile (0,0) carries strong signal in R=DAPI (~200), G=MarkerA (~140), B=MarkerB (~80)
        let fl0Tile = try await reader.readTile(level: 0, col: 0, row: 0, planeGroup: 0)
        XCTAssertNotNil(fl0Tile)
        let dapiPlane = fl0Tile?.channelPlane(componentIndex: 0)
        let markerAPlane = fl0Tile?.channelPlane(componentIndex: 1)
        let markerBPlane = fl0Tile?.channelPlane(componentIndex: 2)
        XCTAssertEqual(dapiPlane?.bitDepth, 8)
        XCTAssertEqual(Double(dapiPlane!.data[128 * 256 + 128]), 200.0, accuracy: 12.0)
        XCTAssertEqual(Double(markerAPlane!.data[128 * 256 + 128]), 140.0, accuracy: 12.0)
        XCTAssertEqual(Double(markerBPlane!.data[128 * 256 + 128]), 80.0, accuracy: 12.0)

        // Verify FilterLevel_1 tile (0,0) carries strong signal in R=MarkerC (~220), G=MarkerD (~110)
        let fl1Tile = try await reader.readTile(level: 0, col: 0, row: 0, planeGroup: 1)
        XCTAssertNotNil(fl1Tile)
        let markerCPlane = fl1Tile?.channelPlane(componentIndex: 0)
        let markerDPlane = fl1Tile?.channelPlane(componentIndex: 1)
        XCTAssertEqual(Double(markerCPlane!.data[128 * 256 + 128]), 220.0, accuracy: 12.0)
        XCTAssertEqual(Double(markerDPlane!.data[128 * 256 + 128]), 110.0, accuracy: 12.0)

        // Verify associated thumbnail & label decode cleanly
        let thumb = try await reader.readAssociatedImage(.thumbnail)
        let label = try await reader.readAssociatedImage(.label)
        XCTAssertEqual(thumb?.width, 64)
        XCTAssertEqual(label?.width, 64)

        // Verify compositor renders composite & single-channel solo cleanly
        var settings = ChannelDisplaySetting.defaultSettings(for: meta.channels)
        let overview = try await SlideCompositor.renderOverview(reader: reader, channelSettings: settings, maxDimension: 256)
        XCTAssertEqual(overview?.width, 256)
        XCTAssertEqual(overview?.height, 256)

        // Auto-contrast completes without crashing
        settings = try await SlideCompositor.computeAutoContrast(reader: reader, currentSettings: settings)
        XCTAssertGreaterThan(settings[0].maxLevel, settings[0].minLevel)

        // Also test opening the companion directory directly (App Sandbox folder drop)
        let dirReader = try OpenLoupeLoader.open(url: slideURL.deletingPathExtension())
        XCTAssertEqual(dirReader.metadata.channels.count, 5)
    }

    // MARK: - 2. Brightfield RGB MRXS

    func testBrightfieldMRXS() async throws {
        let slideURL = try createSyntheticBrightfieldMRXS(named: "Synthetic_HE_40x")
        let reader = try OpenLoupeLoader.open(url: slideURL)
        XCTAssertEqual(reader.metadata.format, .mrxs)
        XCTAssertEqual(reader.metadata.colorMode, .brightfieldRGB)
        XCTAssertEqual(reader.metadata.baseWidth, 512)
        XCTAssertEqual(reader.metadata.baseHeight, 512)
        let tile = try await reader.readTile(level: 0, col: 0, row: 0, planeGroup: 0)
        guard case .rgba8(let w, let h, let rgba) = tile else {
            XCTFail("Expected RGBA8 tile for brightfield MRXS")
            return
        }
        XCTAssertEqual(w, 256)
        XCTAssertEqual(h, 256)
        // H&E pink-ish synthetic tile (R~210, G~130, B~180)
        let center = (128 * 256 + 128) * 4
        XCTAssertEqual(Double(rgba[center]), 210, accuracy: 12)
        XCTAssertEqual(Double(rgba[center + 1]), 130, accuracy: 12)
        XCTAssertEqual(Double(rgba[center + 2]), 180, accuracy: 12)
        XCTAssertEqual(rgba[center + 3], 255)
    }

    // MARK: - 3. Aperio SVS (Tiled JPEG + Pyramid + Thumbnail + MPP/AppMag)

    func testAperioSVSWithPyramidAndMetadata() async throws {
        let svsURL = try createSyntheticSVS(named: "TCGA_Sample.svs")
        let reader = try OpenLoupeLoader.open(url: svsURL)
        let meta = reader.metadata

        XCTAssertEqual(meta.format, .svs)
        XCTAssertEqual(meta.colorMode, .brightfieldRGB)
        XCTAssertEqual(meta.objectiveMagnification, 40)
        XCTAssertEqual(meta.micronsPerPixelX ?? 0, 0.2525, accuracy: 1e-5)
        XCTAssertEqual(meta.levels.count, 2)
        XCTAssertEqual(meta.baseWidth, 512)
        XCTAssertEqual(meta.levels[1].width, 256)
        XCTAssertTrue(meta.availableAssociatedImages.contains(.thumbnail))
        XCTAssertTrue(meta.availableAssociatedImages.contains(.label))

        let tile = try await reader.readTile(level: 0, col: 0, row: 0, planeGroup: 0)
        guard case .rgba8(let w, let h, let rgba) = tile else {
            XCTFail("Expected RGBA8 tile from SVS")
            return
        }
        XCTAssertEqual(w, 256)
        XCTAssertEqual(h, 256)
        let center = (128 * 256 + 128) * 4
        XCTAssertEqual(Double(rgba[center]), 180, accuracy: 12)
        XCTAssertEqual(Double(rgba[center + 1]), 90, accuracy: 12)
        XCTAssertEqual(Double(rgba[center + 2]), 160, accuracy: 12)
    }

    // MARK: - 4. Hamamatsu NDPI (SourceLens + Macro + Stripped JPEG)

    func testHamamatsuNDPI() async throws {
        let ndpiURL = try createSyntheticNDPI(named: "NanoZoomer_Slide.ndpi")
        let reader = try OpenLoupeLoader.open(url: ndpiURL)
        let meta = reader.metadata

        XCTAssertEqual(meta.format, .ndpi)
        XCTAssertEqual(meta.colorMode, .brightfieldRGB)
        XCTAssertEqual(meta.objectiveMagnification, 40)
        XCTAssertEqual(meta.micronsPerPixelX ?? 0, 0.227, accuracy: 0.005)
        XCTAssertTrue(meta.availableAssociatedImages.contains(.macro))

        let tile = try await reader.readTile(level: 0, col: 0, row: 0, planeGroup: 0)
        guard case .rgba8(let w, let h, _) = tile else {
            XCTFail("Expected RGBA8 tile from NDPI")
            return
        }
        XCTAssertEqual(w, 256)
        XCTAssertEqual(h, 256)

        let macro = try await reader.readAssociatedImage(.macro)
        XCTAssertEqual(macro?.width, 64)
    }

    // MARK: - 5. 16-bit Multi-Channel OME-TIFF (BigTIFF + Deflate + Horizontal Predictor + SubIFDs)

    func testBigTIFF16BitMultiChannelOMETIFF() async throws {
        let omeURL = try createSynthetic16BitOMETIFF(named: "Multiplex_IF.ome.tif")
        let reader = try OpenLoupeLoader.open(url: omeURL)
        let meta = reader.metadata

        XCTAssertEqual(meta.format, .omeTiff)
        XCTAssertEqual(meta.colorMode, .fluorescenceMultiChannel)
        XCTAssertEqual(meta.channels.count, 3)
        XCTAssertEqual(meta.channels.map(\.name), ["DAPI", "CK-520", "CD8-690"])
        XCTAssertEqual(meta.channels[0].bitDepth, 16)
        XCTAssertEqual(meta.levels.count, 2)
        XCTAssertEqual(meta.baseWidth, 256)
        XCTAssertEqual(meta.levels[1].width, 128)
        XCTAssertEqual(meta.micronsPerPixelX ?? 0, 0.5, accuracy: 1e-4)

        // Check channel 0 (value ~40000) and channel 2 (value ~55000) after Deflate + Predictor=2 reversal
        let ch0 = try await reader.readTile(level: 0, col: 0, row: 0, planeGroup: 0)
        let ch2 = try await reader.readTile(level: 0, col: 0, row: 0, planeGroup: 2)
        guard case .gray16(_, _, let d0) = ch0,
              case .gray16(_, _, let d2) = ch2 else {
            XCTFail("Expected 16-bit grayscale tiles")
            return
        }
        let v0 = d0.withUnsafeBytes { UInt16(littleEndian: $0.load(fromByteOffset: 20 * 2, as: UInt16.self)) }
        let v2 = d2.withUnsafeBytes { UInt16(littleEndian: $0.load(fromByteOffset: 20 * 2, as: UInt16.self)) }
        XCTAssertEqual(v0, 40000)
        XCTAssertEqual(v2, 55000)

        // Export region with scale bar to PNG
        let settings = ChannelDisplaySetting.defaultSettings(for: meta.channels)
        let cg = try await SlideCompositor.renderRegion(
            reader: reader,
            rectInLevel0: CGRect(x: 0, y: 0, width: 256, height: 256),
            outputSize: CGSize(width: 256, height: 256),
            channelSettings: settings,
            includeScaleBar: true
        )
        XCTAssertNotNil(cg)
        let exportURL = tempDir.appendingPathComponent("snapshot.png")
        try SlideCompositor.exportImage(cg!, to: exportURL, asTIFF: false)
        XCTAssertTrue(FileManager.default.fileExists(atPath: exportURL.path))
    }

    // MARK: - 6. Codecs & TileCache Unit Tests

    func testTIFFLZWDecompressionAndPackBits() throws {
        // Test PackBits round-trip: literal [1,2,3] + repeat 0xAA x 5
        let packed = Data([0x02, 0x01, 0x02, 0x03, 0xFC, 0xAA])
        let unpacked = ImageCodec.decompressPackBits(packed, expectedBytes: 8)
        XCTAssertEqual(Array(unpacked), [1, 2, 3, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA])

        // Test TIFF MSB-first LZW stream encoding "ABABA" (Clear=256, 65, 66, 258, 65, EOI=257)
        let codes = [256, 65, 66, 258, 65, 257]
        var bitBuf: UInt64 = 0
        var bitCnt = 0
        var lzwBytes = Data()
        for c in codes {
            bitBuf = (bitBuf << 9) | UInt64(c)
            bitCnt += 9
            while bitCnt >= 8 {
                bitCnt -= 8
                lzwBytes.append(UInt8((bitBuf >> bitCnt) & 0xFF))
            }
        }
        if bitCnt > 0 {
            lzwBytes.append(UInt8((bitBuf << (8 - bitCnt)) & 0xFF))
        }
        let decoded = try ImageCodec.decompressTIFFLZW(lzwBytes, expectedBytes: 5)
        XCTAssertEqual(String(data: decoded, encoding: .ascii), "ABABA")
    }

    func testMovingPinchAndDoubleTapPreserveTheSourcePixel() {
        let viewport = SlideViewportState(centerX: 50_000, centerY: 70_000, scale: 0.035)
        let anchor = CGPoint(x: 141, y: 213)
        for size in [CGSize(width: 390, height: 608), CGSize(width: 834, height: 540)] {
            let initial = viewport.visibleLevel0Rect(viewSize: size)
            let source = SlideCaptureGeometry.viewPointToLevel0(anchor, visibleLevel0Rect: initial, viewportScale: viewport.scale)
            for point in [anchor, CGPoint(x: 160, y: 134)] {
                let next = viewport.zoomed(scale: 0.17, from: anchor, to: point, viewSize: size)
                let result = SlideCaptureGeometry.level0ToViewPoint(
                    source, visibleLevel0Rect: next.visibleLevel0Rect(viewSize: size), viewportScale: next.scale)
                XCTAssertEqual(result.x, point.x, accuracy: 0.00001)
                XCTAssertEqual(result.y, point.y, accuracy: 0.00001)
            }
            XCTAssertEqual(viewport.zoomed(scale: .nan, from: anchor, to: anchor, viewSize: size), viewport)
        }
    }

    func testMemoryPressureKeepsOpenReadersUsable() async throws {
        let mrxs = try createSyntheticFluorescenceMRXS(named: "Mobile_IF")
        let tiff = tempDir.appendingPathComponent("Strips.tif")
        var builder = SimpleClassicTIFFBuilder()
        builder.addStrippedUncompressedRGBIFD(width: 64, height: 64,
                                             pixels: Data(repeating: 90, count: 64 * 64 * 3), description: nil)
        try builder.finalize().write(to: tiff)
        for url in [mrxs, tiff] {
            let reader = try OpenLoupeLoader.open(url: url)
            let before = try await reader.readTile(level: 0, col: 0, row: 0, planeGroup: 0)
            await reader.purgeDecodedImages()
            let after = try await reader.readTile(level: 0, col: 0, row: 0, planeGroup: 0)
            let expected = try XCTUnwrap(before?.channelPlane(componentIndex: 0)?.data)
            XCTAssertEqual(after?.channelPlane(componentIndex: 0)?.data, expected)
        }
    }

    func testTileCacheEviction() async {
        let cache = TileCache(maxBytes: 16 * 1024 * 1024)
        let tile = DecodedTile.rgba8(width: 256, height: 256, data: Data(count: 256 * 256 * 4))
        for i in 0..<80 {
            await cache.insert(tile, for: TileKey(level: 0, col: i, row: 0))
        }
        let used = await cache.usedBytes
        XCTAssertLessThanOrEqual(used, 16 * 1024 * 1024)
        let recent = await cache.tile(for: TileKey(level: 0, col: 79, row: 0))
        XCTAssertNotNil(recent)
    }

    // MARK: - 7. Regression: MRXS Bounded FD Pool, Non-Power-of-2 Downsample, Out-of-Order FilterLevels & Case-Insensitive INI

    func testMRXSBoundedFDPoolAndNonPowerOfTwoDownsampleAndFilterOrdering() async throws {
        let stem = "Synthetic_64Dat_NonPow2"
        let mrxsURL = tempDir.appendingPathComponent("\(stem).mrxs")
        let dirURL = tempDir.appendingPathComponent(stem, isDirectory: true)
        try FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)
        try Data().write(to: mrxsURL)

        let slideID = "TESTPOOL00000064"
        let fl0Tile = try makeJPEG(width: 256, height: 256, r: 190, g: 90, b: 40)
        let fl1Tile = try makeJPEG(width: 256, height: 256, r: 230, g: 150, b: 20)

        var dataFileLines: [String] = []
        var fl0RecsL0: [(Int32, UInt32, UInt32, Int32)] = []
        var fl1RecsL0: [(Int32, UInt32, UInt32, Int32)] = []

        // Create 64 Data*.dat files (exceeding the 24-FD pool limit) and distribute tiles across all 64
        // IMAGENUMBER_X = 7, IMAGENUMBER_Y = 5 -> 35 tiles in L0 across files 0..34 (FL0) and 35..63 (FL1)
        for i in 0..<64 {
            let fn = String(format: "Data%04d.dat", i)
            dataFileLines.append("FILE_\(i) = \(fn)")
            var blob = Data(repeating: 0, count: 32)
            let payload = i < 35 ? fl0Tile : fl1Tile
            let off = UInt32(blob.count)
            blob.append(payload)
            try blob.write(to: dirURL.appendingPathComponent(fn))

            if i < 35 {
                fl0RecsL0.append((Int32(i), off, UInt32(payload.count), Int32(i)))
            } else {
                let tileIdx = i - 35 // 0..<29
                fl1RecsL0.append((Int32(tileIdx), off, UInt32(payload.count), Int32(i)))
            }
        }

        // Deliberately list FilterLevel_1 BEFORE FilterLevel_0, set HIER_1_COUNT = 1 (!= zoomCount = 3),
        // and write uppercase SLIDEDAT.INI.
        let ini = """
        [GENERAL]
        SLIDE_ID = \(slideID)
        SLIDE_VERSION = 02.02
        SLIDE_TYPE = SLIDE_TYPE_FLUORESCENCE
        OBJECTIVE_MAGNIFICATION = 20
        VIMSLIDE_SLIDE_BITDEPTH = 8
        IMAGENUMBER_X = 7
        IMAGENUMBER_Y = 5

        [HIERARCHICAL]
        INDEXFILE = Index.dat
        HIER_COUNT = 3
        HIER_0_NAME = Slide zoom level
        HIER_0_COUNT = 3
        HIER_0_VAL_0_SECTION = LAYER_0_LEVEL_0_SECTION
        HIER_0_VAL_1_SECTION = LAYER_0_LEVEL_1_SECTION
        HIER_0_VAL_2_SECTION = LAYER_0_LEVEL_2_SECTION
        HIER_1_NAME = Slide mask level
        HIER_1_COUNT = 1
        HIER_2_NAME = Slide filter level
        HIER_2_COUNT = 2
        HIER_2_VAL_0_SECTION = LAYER_2_LEVEL_0_SECTION
        HIER_2_VAL_1_SECTION = LAYER_2_LEVEL_1_SECTION
        NONHIER_COUNT = 0

        [DATAFILE]
        FILE_COUNT = 64
        \(dataFileLines.joined(separator: "\n"))

        [LAYER_0_LEVEL_0_SECTION]
        DIGITIZER_WIDTH = 256
        DIGITIZER_HEIGHT = 256
        IMAGE_CONCAT_FACTOR = 0
        MICROMETER_PER_PIXEL_X = 0.325
        MICROMETER_PER_PIXEL_Y = 0.325

        [LAYER_0_LEVEL_1_SECTION]
        DIGITIZER_WIDTH = 256
        DIGITIZER_HEIGHT = 256
        IMAGE_CONCAT_FACTOR = 1

        [LAYER_0_LEVEL_2_SECTION]
        DIGITIZER_WIDTH = 256
        DIGITIZER_HEIGHT = 256
        IMAGE_CONCAT_FACTOR = 1

        [LAYER_2_LEVEL_0_SECTION]
        FILTER_NAME = FarRed
        STORING_CHANNEL_NUMBER = 0
        DATA_IN_THIS_FILTER_LEVEL = FilterLevel_1

        [LAYER_2_LEVEL_1_SECTION]
        FILTER_NAME = DAPI
        STORING_CHANNEL_NUMBER = 0
        DATA_IN_THIS_FILTER_LEVEL = FilterLevel_0
        """
        try ini.data(using: .utf8)!.write(to: dirURL.appendingPathComponent("SLIDEDAT.INI"))

        // Cumulative HIER slots: 0..2 = Zoom (FL0), 3 = Mask (count 1), 4..6 = FilterLevel_1
        let indexData = buildMRXSIndexDat(
            slideID: slideID,
            hierRecords: [
                fl0RecsL0,
                [(0, 32, UInt32(fl0Tile.count), 0)],
                [(0, 32, UInt32(fl0Tile.count), 0)],
                [], // HIER_1 (count = 1)
                fl1RecsL0,
                [(0, 32, UInt32(fl1Tile.count), 35)],
                [(0, 32, UInt32(fl1Tile.count), 35)]
            ],
            nonHierRecords: []
        )
        try indexData.write(to: dirURL.appendingPathComponent("Index.dat"))

        let reader = try OpenLoupeLoader.open(url: mrxsURL)
        let meta = reader.metadata

        // 1. Exact pyramid downsamples (1, 2, 4) and unpadded level dimensions for IMAGENUMBER_X=7, Y=5
        XCTAssertEqual(meta.levels.count, 3)
        XCTAssertEqual(meta.levels[0].downsample, 1.0, accuracy: 1e-6)
        XCTAssertEqual(meta.levels[1].downsample, 2.0, accuracy: 1e-6)
        XCTAssertEqual(meta.levels[2].downsample, 4.0, accuracy: 1e-6)
        XCTAssertEqual(meta.levels[2].width, 448)  // ceil(7*256 / 4) = 448, not 512
        XCTAssertEqual(meta.levels[2].height, 320) // ceil(5*256 / 4) = 320, not 512

        // 2. FilterLevel_0 maps to planeGroup 0 even when listed after FilterLevel_1
        let dapi = meta.channels.first(where: { $0.name == "DAPI" })
        let farRed = meta.channels.first(where: { $0.name == "FarRed" })
        XCTAssertEqual(dapi?.planeGroup, 0)
        XCTAssertEqual(farRed?.planeGroup, 1)

        // 3. Read tiles across all 64 Data*.dat files and assert FD pool stays bounded <= 24
        for idx in 0..<35 {
            let t = try await reader.readTile(level: 0, col: idx % 7, row: idx / 7, planeGroup: 0)
            XCTAssertNotNil(t)
        }
        for idx in 0..<29 {
            let t = try await reader.readTile(level: 0, col: idx % 7, row: idx / 7, planeGroup: 1)
            XCTAssertNotNil(t)
            if idx == 0 {
                let p0 = t?.channelPlane(componentIndex: farRed!.componentIndex)
                XCTAssertEqual(Double(p0!.data[128 * 256 + 128]), 230.0, accuracy: 12.0)
            }
        }
        let mrxsReader = try XCTUnwrap(reader as? MRXSReader)
        XCTAssertLessThanOrEqual(mrxsReader.debugOpenDataFileCount, 24)
        XCTAssertGreaterThan(mrxsReader.debugOpenDataFileCount, 0)
    }

    // MARK: - 8. Regression: NDPI Restart-Marker Slicing, PlanarConfiguration=2, Stripped Multi-Sample, OME XYZCT & Grayscale Label

    func testNDPIRestartMarkerSlicingAndPlanarTIFFAndXYZCTAndGrayscaleLabel() async throws {
        // 8a. NDPI JPEG with DRI restart markers + Tag 65426 (McuStarts)
        let topStripJPEG = try makeJPEG(width: 32, height: 16, r: 220, g: 40, b: 40)
        let botStripJPEG = try makeJPEG(width: 32, height: 16, r: 40, g: 80, b: 230)
        let (restartedJPEG, mcuOffsets) = try buildSyntheticRestartJPEG(bandJPEGs: [topStripJPEG, botStripJPEG], width: 32, bandHeight: 16)

        let ndpiURL = tempDir.appendingPathComponent("Restart_Test.ndpi")
        var ndpiBuilder = SimpleClassicTIFFBuilder()
        ndpiBuilder.addStrippedNDPIWithMcuStarts(
            width: 32, height: 32, strip: restartedJPEG,
            mcuStarts: mcuOffsets, xResCm: 44052, sourceLens: 40.0
        )
        try ndpiBuilder.finalize().write(to: ndpiURL)

        let ndpiReader = try OpenLoupeLoader.open(url: ndpiURL)
        let ndpiTile = try await ndpiReader.readTile(level: 0, col: 0, row: 0, planeGroup: 0)
        guard case .rgba8(let nw, let nh, let nrgba) = ndpiTile else {
            XCTFail("Expected RGBA8 tile from NDPI restart-marker slicer")
            return
        }
        XCTAssertEqual(nw, 32)
        XCTAssertEqual(nh, 32)
        let topPx = (4 * nw + 16) * 4
        let botPx = (24 * nw + 16) * 4
        XCTAssertGreaterThan(nrgba[topPx], 170)
        XCTAssertLessThan(nrgba[topPx + 2], 90)
        XCTAssertGreaterThan(nrgba[botPx + 2], 170)
        XCTAssertLessThan(nrgba[botPx], 90)

        // 8b. PlanarConfiguration = 2 (Planar RGB tiled TIFF + grayscale associated label)
        let planarURL = tempDir.appendingPathComponent("Planar_Test.svs")
        var planarBuilder = SimpleClassicTIFFBuilder()
        let planeR = Data(repeating: 210, count: 64 * 64)
        let planeG = Data(repeating: 120, count: 64 * 64)
        let planeB = Data(repeating: 55, count: 64 * 64)
        planarBuilder.addTiledPlanarRGBIFD(
            width: 64, height: 64, tileWidth: 64, tileHeight: 64,
            planes: [planeR, planeG, planeB],
            description: "Aperio Planar Test |AppMag = 20|MPP = 0.5"
        )
        planarBuilder.addStrippedGray8IFD(
            width: 32, height: 32,
            pixels: Data(repeating: 180, count: 32 * 32),
            description: "Aperio Label 32x32"
        )
        try planarBuilder.finalize().write(to: planarURL)

        let planarReader = try OpenLoupeLoader.open(url: planarURL)
        let pTile = try await planarReader.readTile(level: 0, col: 0, row: 0, planeGroup: 0)
        guard case .rgba8(_, _, let pRGBA) = pTile else {
            XCTFail("Expected RGBA8 tile for PlanarConfiguration=2 RGB")
            return
        }
        XCTAssertEqual(pRGBA[0], 210)
        XCTAssertEqual(pRGBA[1], 120)
        XCTAssertEqual(pRGBA[2], 55)
        XCTAssertEqual(pRGBA[3], 255)

        // Grayscale associated label must decode non-black (~180)
        let labelImg = try await planarReader.readAssociatedImage(.label)
        XCTAssertNotNil(labelImg)
        let (_, _, labelRGBA) = try ImageCodec.extractRGBA8(from: XCTUnwrap(labelImg))
        XCTAssertEqual(labelRGBA[0], 180)
        XCTAssertEqual(labelRGBA[1], 180)
        XCTAssertEqual(labelRGBA[2], 180)

        // 8c. Stripped multi-sample (3-channel) fluorescence TIFF preserves all 3 channels
        let strippedFluoURL = tempDir.appendingPathComponent("Stripped_3Ch.ome.tif")
        let strippedOME = """
        <?xml version="1.0" encoding="UTF-8"?>
        <OME xmlns="http://www.openmicroscopy.org/Schemas/OME/2016-06">
          <Image ID="Image:0" Name="StrippedFluo">
            <Pixels ID="Pixels:0" DimensionOrder="XYCZT" Type="uint8" SizeX="64" SizeY="64" SizeC="3" SizeZ="1" SizeT="1">
              <Channel ID="Channel:0:0" Name="DAPI" EmissionWavelength="450"/>
              <Channel ID="Channel:0:1" Name="Green" EmissionWavelength="520"/>
              <Channel ID="Channel:0:2" Name="Red" EmissionWavelength="690"/>
            </Pixels>
          </Image>
        </OME>
        """
        var interleaved3 = Data(count: 64 * 64 * 3)
        for i in 0..<(64 * 64) {
            interleaved3[i * 3] = 50
            interleaved3[i * 3 + 1] = 140
            interleaved3[i * 3 + 2] = 230
        }
        var sfBuilder = SimpleClassicTIFFBuilder()
        sfBuilder.addStrippedUncompressedRGBIFD(width: 64, height: 64, pixels: interleaved3, description: strippedOME)
        try sfBuilder.finalize().write(to: strippedFluoURL)

        let sfReader = try OpenLoupeLoader.open(url: strippedFluoURL)
        XCTAssertEqual(sfReader.metadata.colorMode, .fluorescenceMultiChannel)
        let sfTile = try await sfReader.readTile(level: 0, col: 0, row: 0, planeGroup: 0)
        XCTAssertEqual(sfTile?.channelPlane(componentIndex: 0)?.data[0], 50)
        XCTAssertEqual(sfTile?.channelPlane(componentIndex: 1)?.data[0], 140)
        XCTAssertEqual(sfTile?.channelPlane(componentIndex: 2)?.data[0], 230)

        // 8d. OME-TIFF DimensionOrder="XYZCT" (SizeZ=2, SizeC=2) picks Z=0 per channel, not Z=1 of Channel 0
        let xyzctURL = tempDir.appendingPathComponent("ZStack_XYZCT.ome.tif")
        let xyzctOME = """
        <?xml version="1.0" encoding="UTF-8"?>
        <OME xmlns="http://www.openmicroscopy.org/Schemas/OME/2016-06">
          <Image ID="Image:0" Name="ZStack">
            <Pixels ID="Pixels:0" DimensionOrder="XYZCT" Type="uint8" SizeX="32" SizeY="32" SizeC="2" SizeZ="2" SizeT="1">
              <Channel ID="Channel:0:0" Name="DAPI" EmissionWavelength="450"/>
              <Channel ID="Channel:0:1" Name="Marker" EmissionWavelength="520"/>
            </Pixels>
          </Image>
        </OME>
        """
        var zBuilder = SimpleClassicTIFFBuilder()
        // Order in XYZCT: (Z=0,C=0)=100, (Z=1,C=0)=111, (Z=0,C=1)=200, (Z=1,C=1)=222
        zBuilder.addStrippedGray8IFD(width: 32, height: 32, pixels: Data(repeating: 100, count: 32 * 32), description: xyzctOME)
        zBuilder.addStrippedGray8IFD(width: 32, height: 32, pixels: Data(repeating: 111, count: 32 * 32), description: nil)
        zBuilder.addStrippedGray8IFD(width: 32, height: 32, pixels: Data(repeating: 200, count: 32 * 32), description: nil)
        zBuilder.addStrippedGray8IFD(width: 32, height: 32, pixels: Data(repeating: 222, count: 32 * 32), description: nil)
        try zBuilder.finalize().write(to: xyzctURL)

        let zReader = try OpenLoupeLoader.open(url: xyzctURL)
        XCTAssertEqual(zReader.metadata.channels.count, 2)
        let ch0Tile = try await zReader.readTile(level: 0, col: 0, row: 0, planeGroup: 0)
        let ch1Tile = try await zReader.readTile(level: 0, col: 0, row: 0, planeGroup: 1)
        XCTAssertEqual(ch0Tile?.channelPlane(componentIndex: 0)?.data[0], 100)
        XCTAssertEqual(ch1Tile?.channelPlane(componentIndex: 0)?.data[0], 200)
    }

    // MARK: - 9. Regression: Scale Bar Text Label, 12-bit-in-16-bit Auto-Contrast, Universal niceScaleBar & Edge Clipping

    func testScaleBarTextRenderingAnd16BitDimAutoContrastAndEdgeClipping() async throws {
        // 9a. Universal niceScaleBar stays within [50, 175] px across extreme magnifications
        for mpp in [1e-4, 0.005, 0.25, 2.0, 50.0, 500.0, 2000.0] {
            let bar = SlideCompositor.niceScaleBar(micronsPerPixel: mpp, targetPixels: 130.0)
            XCTAssertGreaterThanOrEqual(bar.pixels, 50.0, "MPP \(mpp) underflowed: \(bar)")
            XCTAssertLessThanOrEqual(bar.pixels, 175.0, "MPP \(mpp) overflowed: \(bar)")
            XCTAssertFalse(bar.label.isEmpty)
        }

        // 9b. Dim 12-bit-in-16-bit fluorescence OME-TIFF (values 400..1200 / 65535 = 0.006..0.018)
        let dimURL = tempDir.appendingPathComponent("Dim12BitIn16Bit.ome.tif")
        let dimOME = """
        <?xml version="1.0" encoding="UTF-8"?>
        <OME xmlns="http://www.openmicroscopy.org/Schemas/OME/2016-06">
          <Image ID="Image:0" Name="Dim12Bit">
            <Pixels ID="Pixels:0" DimensionOrder="XYCZT" Type="uint16" SizeX="128" SizeY="128" SizeC="1" SizeZ="1" SizeT="1" PhysicalSizeX="0.5" PhysicalSizeXUnit="µm" PhysicalSizeY="0.5" PhysicalSizeYUnit="µm">
              <Channel ID="Channel:0:0" Name="DimMarker" EmissionWavelength="520"/>
            </Pixels>
          </Image>
        </OME>
        """
        var dimRaw = Data(count: 128 * 128 * 2)
        dimRaw.withUnsafeMutableBytes { (ptr: UnsafeMutableRawBufferPointer) in
            guard let base = ptr.baseAddress else { return }
            let p = base.assumingMemoryBound(to: UInt16.self)
            for y in 0..<128 {
                let rowOffset = y * 128
                for x in 0..<128 {
                    let val: UInt16
                    if x >= 32 && x < 96 && y >= 32 && y < 96 {
                        let offset = ((x - 32) * 12 + (y - 32)) % 801
                        val = UInt16(400 + offset)
                    } else {
                        val = 0
                    }
                    p[rowOffset + x] = val.littleEndian
                }
            }
        }
        var dimBuilder = SimpleBigTIFFBuilder()
        dimBuilder.addChannelWithSubIFD(
            fullWidth: 128, fullTile: try compressZlib(dimRaw),
            subWidth: 128, subTile: try compressZlib(dimRaw),
            description: dimOME, predictor: 1
        )
        try dimBuilder.finalize().write(to: dimURL)

        let dimReader = try OpenLoupeLoader.open(url: dimURL)
        let initial = ChannelDisplaySetting.defaultSettings(for: dimReader.metadata.channels)
        let stretched = try await SlideCompositor.computeAutoContrast(reader: dimReader, currentSettings: initial)
        XCTAssertLessThan(stretched[0].maxLevel, 0.04, "Dim 12-bit signal should stretch below old 0.05 floor")
        XCTAssertGreaterThan(stretched[0].maxLevel, 0.015)
        XCTAssertLessThan(stretched[0].minLevel, stretched[0].maxLevel)

        // 9c. Scale bar burn-in draws bright text pixels in the text region above the horizontal bar
        let rendered = try await SlideCompositor.renderRegion(
            reader: dimReader,
            rectInLevel0: CGRect(x: 0, y: 0, width: 128, height: 128),
            outputSize: CGSize(width: 512, height: 512),
            channelSettings: [ChannelDisplaySetting(id: 0, name: "Dim", color: SIMD3<Float>(0, 0, 0), isVisible: false)],
            includeScaleBar: true
        )
        let barCG = try XCTUnwrap(rendered)
        let (bw, bh, barRGBA) = try ImageCodec.extractRGBA8(from: barCG)
        // CGImage row 0 is top; scale bar pill is at bottom-left (bottom ~100 px, left ~220 px).
        // Horizontal bar sits near y = bh - 26 ..< bh - 20; text sits above it around y = bh - 55 ..< bh - 34.
        var brightTextPixels = 0
        for y in max(0, bh - 62)..<max(0, bh - 32) {
            for x in 10..<min(bw, 220) {
                let r = barRGBA[(y * bw + x) * 4]
                if r > 180 { brightTextPixels += 1 }
            }
        }
        XCTAssertGreaterThan(brightTextPixels, 20, "Scale bar label text must be rendered above the scale bar line")

        // 9d. Edge-tile clipping hides right-side encoder padding on non-tile-multiple tiled TIFF
        let edgeURL = tempDir.appendingPathComponent("EdgeClip.tif")
        var leftTile = Data(count: 256 * 256 * 3)
        var rightTile = Data(count: 256 * 256 * 3)
        for y in 0..<256 {
            for x in 0..<256 {
                let lOff = (y * 256 + x) * 3
                leftTile[lOff] = 220; leftTile[lOff + 1] = 180; leftTile[lOff + 2] = 200
                // Valid columns in right tile are x < 44 (256 + 44 = 300); padding x >= 44 is black (0,0,0)
                if x < 44 {
                    rightTile[lOff] = 220; rightTile[lOff + 1] = 180; rightTile[lOff + 2] = 200
                }
            }
        }
        var edgeBuilder = SimpleClassicTIFFBuilder()
        edgeBuilder.addTiledUncompressedRGBIFD(
            width: 300, height: 256, tileWidth: 256, tileHeight: 256,
            tiles: [leftTile, rightTile]
        )
        try edgeBuilder.finalize().write(to: edgeURL)

        let edgeReader = try OpenLoupeLoader.open(url: edgeURL)
        let edgeRendered = try await SlideCompositor.renderRegion(
            reader: edgeReader,
            rectInLevel0: CGRect(x: 0, y: 0, width: 360, height: 256),
            outputSize: CGSize(width: 360, height: 256),
            channelSettings: ChannelDisplaySetting.defaultSettings(for: edgeReader.metadata.channels),
            includeScaleBar: false
        )
        let edgeCG = try XCTUnwrap(edgeRendered)
        let (ew, _, edgeRGBA) = try ImageCodec.extractRGBA8(from: edgeCG)
        let validPx = (128 * ew + 280) * 4
        let outsidePx = (128 * ew + 325) * 4
        XCTAssertEqual(edgeRGBA[validPx], 220)
        XCTAssertEqual(edgeRGBA[outsidePx], 255, "Padding pixels past slide width must be clipped to white background")
        XCTAssertEqual(edgeRGBA[outsidePx + 1], 255)
        XCTAssertEqual(edgeRGBA[outsidePx + 2], 255)
    }

    // MARK: - 10. Regression: Real-Scanner Fixes (JP2K SIZ->JP2 Wrapper, Brightfield MRXS Default Filters & Concat L0, Mid-Gray Fill Auto-Contrast)

    func testRealScannerRegressions_JP2KWrapper_BrightfieldMRXS_MidGrayAutoContrast() async throws {
        // 10a. Raw J2K (SOC FF 4F + SIZ FF 51) wrapped into ISO/IEC 15444-1 .jp2 container
        // Verify exact SIZ byte offsets: Csiz at offset 40..41, Ssiz0 at offset 42.
        func makeMinimalRawJ2K(width: UInt32, height: UInt32, components: UInt16, bpcField: UInt8) -> Data {
            var d = Data()
            func appendU16BE(_ v: UInt16) { d.append(UInt8(v >> 8)); d.append(UInt8(v & 0xFF)) }
            func appendU32BE(_ v: UInt32) {
                d.append(UInt8((v >> 24) & 0xFF)); d.append(UInt8((v >> 16) & 0xFF))
                d.append(UInt8((v >> 8) & 0xFF)); d.append(UInt8(v & 0xFF))
            }
            d.append(contentsOf: [0xFF, 0x4F, 0xFF, 0x51]) // SOC + SIZ
            appendU16BE(UInt16(38 + Int(components) * 3))  // Lsiz
            appendU16BE(0)                                  // Rsiz
            appendU32BE(width)                              // Xsiz (8..11)
            appendU32BE(height)                             // Ysiz (12..15)
            appendU32BE(0); appendU32BE(0)                  // XOsiz, YOsiz (16..23)
            appendU32BE(width); appendU32BE(height)         // XTsiz, YTsiz (24..31)
            appendU32BE(0); appendU32BE(0)                  // XTOsiz, YTOsiz (32..39)
            appendU16BE(components)                         // Csiz (40..41)
            for _ in 0..<components {
                d.append(contentsOf: [bpcField, 1, 1])      // Ssiz, XRsiz, YRsiz (42..)
            }
            d.append(contentsOf: [0xFF, 0xD9])              // EOC
            return d
        }

        let rawYCbCr = makeMinimalRawJ2K(width: 256, height: 240, components: 3, bpcField: 7)
        let jp2YCbCr = ImageCodec.wrapRawJ2KInJP2(rawYCbCr, isYCbCr: true)
        XCTAssertEqual(Array(jp2YCbCr.prefix(12)), [0x00, 0x00, 0x00, 0x0C, 0x6A, 0x50, 0x20, 0x20, 0x0D, 0x0A, 0x87, 0x0A])
        // Locate 'ihdr' and 'colr' boxes and check fields
        let ihdrRange = try XCTUnwrap(jp2YCbCr.range(of: Data("ihdr".utf8)))
        let ihdrBody = ihdrRange.upperBound
        let ihdrH = (UInt32(jp2YCbCr[ihdrBody]) << 24) | (UInt32(jp2YCbCr[ihdrBody + 1]) << 16)
            | (UInt32(jp2YCbCr[ihdrBody + 2]) << 8) | UInt32(jp2YCbCr[ihdrBody + 3])
        let ihdrW = (UInt32(jp2YCbCr[ihdrBody + 4]) << 24) | (UInt32(jp2YCbCr[ihdrBody + 5]) << 16)
            | (UInt32(jp2YCbCr[ihdrBody + 6]) << 8) | UInt32(jp2YCbCr[ihdrBody + 7])
        let ihdrNC = (UInt16(jp2YCbCr[ihdrBody + 8]) << 8) | UInt16(jp2YCbCr[ihdrBody + 9])
        let ihdrBPC = jp2YCbCr[ihdrBody + 10]
        XCTAssertEqual(ihdrH, 240)
        XCTAssertEqual(ihdrW, 256)
        XCTAssertEqual(ihdrNC, 3)
        XCTAssertEqual(ihdrBPC, 7)

        let colrRange = try XCTUnwrap(jp2YCbCr.range(of: Data("colr".utf8)))
        let colrCSOff = colrRange.upperBound + 3
        let enumCSYCbCr = (UInt32(jp2YCbCr[colrCSOff]) << 24) | (UInt32(jp2YCbCr[colrCSOff + 1]) << 16)
            | (UInt32(jp2YCbCr[colrCSOff + 2]) << 8) | UInt32(jp2YCbCr[colrCSOff + 3])
        XCTAssertEqual(enumCSYCbCr, 18, "Aperio 33003 YCbCr J2K must map to sYCC (18)")
        XCTAssertEqual(jp2YCbCr.suffix(rawYCbCr.count), rawYCbCr)
        // Idempotent when already wrapped
        XCTAssertEqual(ImageCodec.wrapRawJ2KInJP2(jp2YCbCr, isYCbCr: true), jp2YCbCr)

        // 33005 sRGB (16) and 1-component Greyscale (17)
        let jp2RGB = ImageCodec.wrapRawJ2KInJP2(rawYCbCr, isYCbCr: false)
        let colrRGBOff = try XCTUnwrap(jp2RGB.range(of: Data("colr".utf8))).upperBound + 3
        let enumCSRGB = (UInt32(jp2RGB[colrRGBOff]) << 24) | (UInt32(jp2RGB[colrRGBOff + 1]) << 16)
            | (UInt32(jp2RGB[colrRGBOff + 2]) << 8) | UInt32(jp2RGB[colrRGBOff + 3])
        XCTAssertEqual(enumCSRGB, 16, "RGB J2K must map to sRGB (16)")

        let rawGray = makeMinimalRawJ2K(width: 128, height: 128, components: 1, bpcField: 15)
        let jp2Gray = ImageCodec.wrapRawJ2KInJP2(rawGray, isYCbCr: true)
        let colrGrayOff = try XCTUnwrap(jp2Gray.range(of: Data("colr".utf8))).upperBound + 3
        let enumCSGray = (UInt32(jp2Gray[colrGrayOff]) << 24) | (UInt32(jp2Gray[colrGrayOff + 1]) << 16)
            | (UInt32(jp2Gray[colrGrayOff + 2]) << 8) | UInt32(jp2Gray[colrGrayOff + 3])
        XCTAssertEqual(enumCSGray, 17, "1-component J2K must map to Greyscale (17)")

        // 10b. Brightfield MRXS with Default filter hierarchy + Level-0 IMAGE_CONCAT_FACTOR > 0
        let stem = "Synthetic_Brightfield_ConcatL0"
        let mrxsURL = tempDir.appendingPathComponent("\(stem).mrxs")
        let dirURL = tempDir.appendingPathComponent(stem, isDirectory: true)
        try FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)
        try Data().write(to: mrxsURL)

        let slideID = "TESTBFCONCAT0001"
        let bfIni = """
        [GENERAL]
        SLIDE_ID = \(slideID)
        SLIDE_VERSION = 01.03
        SLIDE_TYPE = SLIDE_TYPE_BRIGHTFIELD
        OBJECTIVE_MAGNIFICATION = 20
        VIMSLIDE_SLIDE_BITDEPTH = 8
        IMAGENUMBER_X = 8
        IMAGENUMBER_Y = 8

        [HIERARCHICAL]
        INDEXFILE = Index.dat
        HIER_COUNT = 2
        HIER_0_NAME = Slide zoom level
        HIER_0_COUNT = 2
        HIER_0_VAL_0_SECTION = LAYER_0_LEVEL_0_SECTION
        HIER_0_VAL_1_SECTION = LAYER_0_LEVEL_1_SECTION
        HIER_1_NAME = Slide filter level
        HIER_1_COUNT = 3
        HIER_1_VAL_0_SECTION = LAYER_1_LEVEL_0_SECTION
        HIER_1_VAL_1_SECTION = LAYER_1_LEVEL_1_SECTION
        HIER_1_VAL_2_SECTION = LAYER_1_LEVEL_2_SECTION
        NONHIER_COUNT = 0

        [DATAFILE]
        FILE_COUNT = 1
        FILE_0 = Data0000.dat

        [LAYER_0_LEVEL_0_SECTION]
        DIGITIZER_WIDTH = 256
        DIGITIZER_HEIGHT = 256
        IMAGE_CONCAT_FACTOR = 2
        MICROMETER_PER_PIXEL_X = 0.92
        MICROMETER_PER_PIXEL_Y = 0.92

        [LAYER_0_LEVEL_1_SECTION]
        DIGITIZER_WIDTH = 256
        DIGITIZER_HEIGHT = 256
        IMAGE_CONCAT_FACTOR = 1

        [LAYER_1_LEVEL_0_SECTION]
        FILTER_NAME = Default
        STORING_CHANNEL_NUMBER = 0
        DATA_IN_THIS_FILTER_LEVEL = FilterLevel_0

        [LAYER_1_LEVEL_1_SECTION]
        FILTER_NAME = Default
        STORING_CHANNEL_NUMBER = 1
        DATA_IN_THIS_FILTER_LEVEL = FilterLevel_0

        [LAYER_1_LEVEL_2_SECTION]
        FILTER_NAME = Default
        STORING_CHANNEL_NUMBER = 2
        DATA_IN_THIS_FILTER_LEVEL = FilterLevel_0
        """
        try bfIni.data(using: .utf8)!.write(to: dirURL.appendingPathComponent("Slidedat.ini"))
        let heTile = try makeJPEG(width: 256, height: 256, r: 215, g: 135, b: 185)
        var blob = Data(repeating: 0, count: 64)
        let off = UInt32(blob.count); blob.append(heTile)
        try blob.write(to: dirURL.appendingPathComponent("Data0000.dat"))
        // L0 step = 2^2 = 4 (col=0 -> imgIdx=0, col=1 -> imgIdx=4); L1 step = 8 (col=0 -> imgIdx=0)
        let bfIndex = buildMRXSIndexDat(
            slideID: slideID,
            hierRecords: [
                [(0, off, UInt32(heTile.count), 0)],
                [(0, off, UInt32(heTile.count), 0)]
            ],
            nonHierRecords: []
        )
        try bfIndex.write(to: dirURL.appendingPathComponent("Index.dat"))

        let bfReader = try OpenLoupeLoader.open(url: mrxsURL)
        XCTAssertEqual(bfReader.metadata.colorMode, .brightfieldRGB, "SLIDE_TYPE_BRIGHTFIELD with Default filters must not be misclassified as fluorescence")
        XCTAssertEqual(bfReader.metadata.levels.count, 2)
        XCTAssertEqual(bfReader.metadata.levels[0].downsample, 1.0, accuracy: 1e-6, "L0 downsample must normalize relative to baseStep when IMAGE_CONCAT_FACTOR > 0")
        XCTAssertEqual(bfReader.metadata.levels[1].downsample, 2.0, accuracy: 1e-6)
        XCTAssertEqual(bfReader.metadata.levels[0].width, 512)  // 8 / 4 * 256 = 512
        XCTAssertEqual(bfReader.metadata.levels[0].height, 512)
        let bfTile = try await bfReader.readTile(level: 0, col: 0, row: 0, planeGroup: 0)
        guard case .rgba8(_, _, let bfRGBA) = bfTile else {
            XCTFail("Expected RGBA8 tile from brightfield MRXS")
            return
        }
        XCTAssertEqual(Double(bfRGBA[0]), 215, accuracy: 12)

        // 10c. Fluorescence auto-contrast excludes dominant mid-gray (128) scanner fill background
        let grayFillURL = tempDir.appendingPathComponent("MidGrayFill_Fluo.ome.tif")
        let grayFillOME = """
        <?xml version="1.0" encoding="UTF-8"?>
        <OME xmlns="http://www.openmicroscopy.org/Schemas/OME/2016-06">
          <Image ID="Image:0" Name="MidGrayFill">
            <Pixels ID="Pixels:0" DimensionOrder="XYCZT" Type="uint8" SizeX="128" SizeY="128" SizeC="1" SizeZ="1" SizeT="1">
              <Channel ID="Channel:0:0" Name="FITC" EmissionWavelength="520"/>
            </Pixels>
          </Image>
        </OME>
        """
        // 85% of pixels are uniform 128 scanner fill; 15% of pixels span tissue signal 40..235
        var grayFillPixels = Data(repeating: 128, count: 128 * 128)
        let tissueCount = (128 * 128 * 15) / 100
        for i in 0..<tissueCount {
            grayFillPixels[i] = UInt8(40 + (i * 195) / max(1, tissueCount - 1))
        }
        var gfBuilder = SimpleClassicTIFFBuilder()
        gfBuilder.addStrippedGray8IFD(width: 128, height: 128, pixels: grayFillPixels, description: grayFillOME)
        try gfBuilder.finalize().write(to: grayFillURL)

        let gfReader = try OpenLoupeLoader.open(url: grayFillURL)
        let gfSettings = ChannelDisplaySetting.defaultSettings(for: gfReader.metadata.channels)
        let gfStretched = try await SlideCompositor.computeAutoContrast(reader: gfReader, currentSettings: gfSettings)
        XCTAssertLessThan(gfStretched[0].minLevel, 0.30, "Auto-contrast must exclude dominant 128 fill spike instead of clamping minLevel near 0.50")
        XCTAssertGreaterThan(gfStretched[0].maxLevel, 0.75, "Auto-contrast must capture bright tissue above 128 fill spike")
        XCTAssertGreaterThan(gfStretched[0].maxLevel - gfStretched[0].minLevel, 0.45)

        // 10d. Unmarked 4:4:4 raw fluorescence JPEG (JFIF APP0 + sf=11 + shared qt=0, no APP14)
        // gets APP0 stripped and Adobe APP14 (transform=0) injected; normal YCbCr JPEG stays untouched.
        let fakeRawFluoJPEG = Data([
            0xFF, 0xD8,
            // APP0 JFIF (16 bytes payload)
            0xFF, 0xE0, 0x00, 0x10, 0x4A, 0x46, 0x49, 0x46, 0x00, 0x01, 0x01, 0x00, 0x00, 0x01, 0x00, 0x01, 0x00, 0x00,
            // SOF0 3 components: id=1,2,3 all sf=0x11, qt=0x00
            0xFF, 0xC0, 0x00, 0x11, 0x08, 0x00, 0x10, 0x00, 0x10, 0x03,
            0x01, 0x11, 0x00,
            0x02, 0x11, 0x00,
            0x03, 0x11, 0x00,
            // SOS + EOI
            0xFF, 0xDA, 0x00, 0x02, 0xFF, 0xD9
        ])
        let patchedFluo = ImageCodec.patchUnmarkedRawFluorescenceJPEG(fakeRawFluoJPEG)
        XCTAssertNotEqual(patchedFluo, fakeRawFluoJPEG)
        XCTAssertNil(patchedFluo.range(of: Data("JFIF".utf8)), "APP0 JFIF must be removed so ImageIO honors APP14")
        let adobeRange = try XCTUnwrap(patchedFluo.range(of: Data("Adobe".utf8)))
        XCTAssertEqual(patchedFluo[adobeRange.upperBound + 6], 0, "Adobe APP14 colorTransform must be 0 (raw RGB)")
        // Idempotent once APP14 exists
        XCTAssertEqual(ImageCodec.patchUnmarkedRawFluorescenceJPEG(patchedFluo), patchedFluo)
        // Standard YCbCr JPEG (chroma subsampled / qt=1) must not be modified
        let stdYCbCr = try makeJPEG(width: 32, height: 32, r: 200, g: 120, b: 160)
        XCTAssertEqual(ImageCodec.patchUnmarkedRawFluorescenceJPEG(stdYCbCr), stdYCbCr)
    }

    // MARK: - 11. Regression: MIRAX Camera-Overlap Stitching & Eliminating 128-Gray Pink Minimap Fill

    func testMRXSRejectsUnrepresentableGridAndStitchingGeometry() throws {
        let slide = try createSyntheticBrightfieldMRXS(named: "InvalidGrid")
        let iniURL = slide.deletingPathExtension().appendingPathComponent("Slidedat.ini")
        let ini = try String(contentsOf: iniURL, encoding: .utf8)
        for (key, value) in [("IMAGENUMBER_X = 2", "IMAGENUMBER_X = \(Int.max)"),
                             ("DIGITIZER_WIDTH = 256", "DIGITIZER_WIDTH = \(Int.max)"),
                             ("IMAGE_CONCAT_FACTOR = 0", "IMAGE_CONCAT_FACTOR = \(Int.max)"),
                             ("IMAGE_CONCAT_FACTOR = 0", "OVERLAP_X = NaN"),
                             ("IMAGE_CONCAT_FACTOR = 0", "OVERLAP_Y = 1e90")] {
            try ini.replacingOccurrences(of: key, with: value).write(to: iniURL, atomically: true, encoding: .utf8)
            XCTAssertThrowsError(try OpenLoupeLoader.open(url: slide), value) { error in
                guard case SlideError.corruptMetadata = error else { return XCTFail("Unexpected error: \(error)") }
            }
        }
    }

    func testUnrepresentableCalibrationOmitsScaleBar() {
        for mpp in [Double.infinity, .nan, 0, -1, 1e25, .greatestFiniteMagnitude] {
            let bar = SlideCompositor.niceScaleBar(micronsPerPixel: mpp)
            XCTAssertEqual(bar.pixels, 0)
            XCTAssertTrue(bar.label.isEmpty)
        }
        XCTAssertFalse(SlideMagnification.formatEditableDraft(1e25).isEmpty)
    }

    func testMRXSInvalidCalibrationDoesNotCreateAScale() throws {
        let slide = try createSyntheticBrightfieldMRXS(named: "Uncalibrated")
        let iniURL = slide.deletingPathExtension().appendingPathComponent("Slidedat.ini")
        let ini = try String(contentsOf: iniURL, encoding: .utf8)
            .replacingOccurrences(of: "MICROMETER_PER_PIXEL_X = 0.242", with: "MICROMETER_PER_PIXEL_X = inf")
            .replacingOccurrences(of: "MICROMETER_PER_PIXEL_Y = 0.242", with: "MICROMETER_PER_PIXEL_Y = -1")
        try ini.write(to: iniURL, atomically: true, encoding: .utf8)
        let meta = try OpenLoupeLoader.open(url: slide).metadata
        XCTAssertNil(meta.micronsPerPixelX)
        XCTAssertNil(meta.micronsPerPixelY)
        XCTAssertNil(meta.levels[0].micronsPerPixelX)
        XCTAssertNil(meta.levels[0].micronsPerPixelY)
        XCTAssertEqual(meta.levels[1].micronsPerPixelX, 0.484)
    }

    func testMRXSStitchingKeepsPartialBottomCameraRow() async throws {
        // Two tile columns fill one camera. Three rows need one full camera and a half row.
        let slide = try createSyntheticBrightfieldMRXS(named: "PartialRow")
        let folder = slide.deletingPathExtension()
        let iniURL = folder.appendingPathComponent("Slidedat.ini")
        let ini = try String(contentsOf: iniURL, encoding: .utf8)
            .replacingOccurrences(of: "IMAGENUMBER_Y = 2", with: "IMAGENUMBER_Y = 3\nCameraImageDivisionsPerSide = 2")
            .replacingOccurrences(of: "NONHIER_COUNT = 0", with: """
            NONHIER_COUNT = 1
            NONHIER_0_NAME = VIMSLIDE_POSITION_BUFFER
            NONHIER_0_COUNT = 1
            NONHIER_0_VAL_0 = default
            """)
        try ini.write(to: iniURL, atomically: true, encoding: .utf8)
        let dataURL = folder.appendingPathComponent("Data0000.dat")
        var blob = try Data(contentsOf: dataURL)
        let topLength = UInt32(blob.count - 64)
        let bottom = try makeJPEG(width: 256, height: 256, r: 30, g: 190, b: 70)
        let bottomOffset = UInt32(blob.count)
        blob.append(bottom)
        let positionsOffset = UInt32(blob.count)
        // Active cameras at (0,0) and (0,512), encoded as flag, int32 X, int32 Y.
        blob.append(contentsOf: [1,0,0,0,0,0,0,0,0, 1,0,0,0,0,0,2,0,0])
        try blob.write(to: dataURL)
        let index = buildMRXSIndexDat(slideID: "TESTBF0000000001", hierRecords: [[
            (0, 64, topLength, 0), (1, 64, topLength, 0), (2, 64, topLength, 0), (3, 64, topLength, 0),
            (4, bottomOffset, UInt32(bottom.count), 0), (5, bottomOffset, UInt32(bottom.count), 0)
        ], []], nonHierRecords: [(positionsOffset, 18, 0)])
        try index.write(to: folder.appendingPathComponent("Index.dat"))

        let reader = try OpenLoupeLoader.open(url: slide)
        XCTAssertEqual(reader.metadata.baseWidth, 512)
        XCTAssertEqual(reader.metadata.baseHeight, 768)
        let result = try await SlideCompositor.renderRegion(
            reader: reader, rectInLevel0: CGRect(x: 0, y: 0, width: 512, height: 768),
            outputSize: CGSize(width: 512, height: 768), channelSettings: []
        )
        let pixels = try ImageCodec.extractRGBA8(from: XCTUnwrap(result)).rgba
        let offset = (640 * 512 + 384) * 4
        XCTAssertEqual(Int(pixels[offset]), 30, accuracy: 5)
        XCTAssertEqual(Int(pixels[offset + 1]), 190, accuracy: 5)
    }

    func testMRXSCameraOverlapStitchingAndGrayFillElimination() async throws {
        // Synthetic 3-channel fluorescence MRXS:
        // - CameraImageDivisionsPerSide = 2, IMAGENUMBER_X = 6 (3 cameras wide), IMAGENUMBER_Y = 4 (2 cameras tall)
        // - Tile size = 64x64 -> each full camera frame is 128x128
        // - Only 2x1 cameras active: cam (1, 1) at (1000, 2000) and cam (2, 1) at (1096, 2004)
        //   -> 32 px horizontal overlap (128 - 96 = 32), 4 px vertical stage tilt (dy = +4)
        // - Inactive cameras have flag=0 in VIMSLIDE_POSITION_BUFFER and are filled with (128,128,128) in L1/L2 JPEGs
        let stem = "Synthetic_Overlap_Fluo"
        let mrxsURL = tempDir.appendingPathComponent("\(stem).mrxs")
        let dirURL = tempDir.appendingPathComponent(stem, isDirectory: true)
        try FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)
        try Data().write(to: mrxsURL)

        let slideID = "TESTOVLFLUO00001"
        let ini = """
        [GENERAL]
        SLIDE_ID = \(slideID)
        SLIDE_VERSION = 01.02
        CURRENT_SLIDE_VERSION = 2
        SLIDE_TYPE = SLIDE_TYPE_FLUORESCENCE
        OBJECTIVE_MAGNIFICATION = 20
        VIMSLIDE_SLIDE_BITDEPTH = 8
        IMAGENUMBER_X = 6
        IMAGENUMBER_Y = 4
        CameraImageDivisionsPerSide = 2

        [HIERARCHICAL]
        INDEXFILE = Index.dat
        HIER_COUNT = 2
        HIER_0_NAME = Slide zoom level
        HIER_0_COUNT = 3
        HIER_0_VAL_0_SECTION = LAYER_0_LEVEL_0_SECTION
        HIER_0_VAL_1_SECTION = LAYER_0_LEVEL_1_SECTION
        HIER_0_VAL_2_SECTION = LAYER_0_LEVEL_2_SECTION
        HIER_1_NAME = Slide filter level
        HIER_1_COUNT = 3
        HIER_1_VAL_0_SECTION = LAYER_1_LEVEL_0_SECTION
        HIER_1_VAL_1_SECTION = LAYER_1_LEVEL_1_SECTION
        HIER_1_VAL_2_SECTION = LAYER_1_LEVEL_2_SECTION
        NONHIER_COUNT = 1
        NONHIER_0_NAME = VIMSLIDE_POSITION_BUFFER
        NONHIER_0_COUNT = 1
        NONHIER_0_VAL_0 = default

        [DATAFILE]
        FILE_COUNT = 1
        FILE_0 = Data0000.dat

        [LAYER_0_LEVEL_0_SECTION]
        DIGITIZER_WIDTH = 64
        DIGITIZER_HEIGHT = 64
        OVERLAP_X = 32
        OVERLAP_Y = 24
        IMAGE_CONCAT_FACTOR = 0
        IMAGE_FORMAT = PNG
        IMAGE_FILL_COLOR_BGR = 8421504
        MICROMETER_PER_PIXEL_X = 0.325
        MICROMETER_PER_PIXEL_Y = 0.325

        [LAYER_0_LEVEL_1_SECTION]
        DIGITIZER_WIDTH = 64
        DIGITIZER_HEIGHT = 64
        OVERLAP_X = 16
        OVERLAP_Y = 12
        IMAGE_CONCAT_FACTOR = 1
        IMAGE_FORMAT = PNG
        IMAGE_FILL_COLOR_BGR = 8421504

        [LAYER_0_LEVEL_2_SECTION]
        DIGITIZER_WIDTH = 64
        DIGITIZER_HEIGHT = 64
        OVERLAP_X = 8
        OVERLAP_Y = 6
        IMAGE_CONCAT_FACTOR = 1
        IMAGE_FORMAT = PNG
        IMAGE_FILL_COLOR_BGR = 8421504

        [LAYER_1_LEVEL_0_SECTION]
        FILTER_NAME = Red
        COLOR_R = 255
        COLOR_G = 0
        COLOR_B = 0
        STORING_CHANNEL_NUMBER = 0
        DATA_IN_THIS_FILTER_LEVEL = FilterLevel_0

        [LAYER_1_LEVEL_1_SECTION]
        FILTER_NAME = Green
        COLOR_R = 0
        COLOR_G = 255
        COLOR_B = 0
        STORING_CHANNEL_NUMBER = 1
        DATA_IN_THIS_FILTER_LEVEL = FilterLevel_0

        [LAYER_1_LEVEL_2_SECTION]
        FILTER_NAME = Blue
        COLOR_R = 0
        COLOR_G = 0
        COLOR_B = 255
        STORING_CHANNEL_NUMBER = 2
        DATA_IN_THIS_FILTER_LEVEL = FilterLevel_0
        """
        try ini.data(using: .utf8)!.write(to: dirURL.appendingPathComponent("Slidedat.ini"))

        // Helper: render an 8-bit PNG with custom pixel painter
        func makePNG8(width: Int, height: Int, paint: (Int, Int) -> (UInt8, UInt8, UInt8)) throws -> Data {
            var rgba = Data(count: width * height * 4)
            rgba.withUnsafeMutableBytes { ptr in
                guard let p = ptr.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                for y in 0..<height {
                    for x in 0..<width {
                        let (r, g, b) = paint(x, y)
                        let o = (y * width + x) * 4
                        p[o] = r; p[o + 1] = g; p[o + 2] = b; p[o + 3] = 255
                    }
                }
            }
            let provider = CGDataProvider(data: rgba as CFData)!
            let cg = CGImage(
                width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGBitmapInfo(rawValue: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.noneSkipLast.rawValue),
                provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
            )!
            let out = NSMutableData()
            let dest = CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil)!
            CGImageDestinationAddImage(dest, cg, nil)
            XCTAssertTrue(CGImageDestinationFinalize(dest))
            return out as Data
        }

        // Put a single crisp 6x6 bright red spot at global stage coordinate (1112, 2036):
        // - In cam (1, 1) origin (1000, 2000): local (112, 36) -> tile (ix=3, iy=2) local (48, 36)
        // - In cam (2, 1) origin (1096, 2004): local (16, 32)  -> tile (ix=4, iy=2) local (16, 32)
        // Note: both cameras see this EXACT same spot inside their 32 px overlap band [1096..1128]!
        let blankTile = try makePNG8(width: 64, height: 64) { _, _ in (0, 0, 0) }
        let cam1TopRight = try makePNG8(width: 64, height: 64) { x, y in
            (x >= 45 && x < 51 && y >= 33 && y < 39) ? (240, 0, 0) : (0, 0, 0)
        }
        let cam2TopLeft = try makePNG8(width: 64, height: 64) { x, y in
            (x >= 13 && x < 19 && y >= 29 && y < 35) ? (240, 0, 0) : (0, 0, 0)
        }
        // L1 tile (2, 2) = cam (1,1) downsampled 2x (all black + tiny red dot); L1 tile (0, 0) = inactive gray (128,128,128)
        let l1Active = try makePNG8(width: 64, height: 64) { x, y in
            (x >= 54 && x < 58 && y >= 16 && y < 20) ? (240, 0, 0) : (0, 0, 0)
        }
        let l1InactiveGray = try makePNG8(width: 64, height: 64) { _, _ in (128, 128, 128) }
        // L2 tile (0, 0) spans 2x2 cameras: cam(0,0), cam(1,0), cam(0,1) are INACTIVE (128,128,128) and ONLY cam(1,1) (bottom-right quadrant [32..<64, 32..<64]) is active black!
        let l2Mixed = try makePNG8(width: 64, height: 64) { x, y in
            if x >= 32 && y >= 32 {
                return (x >= 59 && x < 62 && y >= 40 && y < 43) ? (240, 0, 0) : (0, 0, 0)
            }
            return (128, 128, 128)
        }
        // L2 tile (4, 0) spans cam(2,0) (top-left inactive 128) and cam(2,1) (bottom-left active [0..<32, 32..<64])
        let l2RightMixed = try makePNG8(width: 64, height: 64) { x, y in
            if x < 32 && y >= 32 {
                return (x >= 3 && x < 6 && y >= 39 && y < 42) ? (240, 0, 0) : (0, 0, 0)
            }
            return (128, 128, 128)
        }

        // Build VIMSLIDE_POSITION_BUFFER: 3x2 = 6 camera positions, 9 bytes each
        var posBuf = Data()
        func appendPos(flag: UInt8, x: Int32, y: Int32) {
            posBuf.append(flag)
            var lx = x.littleEndian; withUnsafeBytes(of: &lx) { posBuf.append(contentsOf: $0) }
            var ly = y.littleEndian; withUnsafeBytes(of: &ly) { posBuf.append(contentsOf: $0) }
        }
        appendPos(flag: 0, x: 0, y: 0)       // cam (0,0) inactive
        appendPos(flag: 0, x: 0, y: 0)       // cam (1,0) inactive
        appendPos(flag: 0, x: 0, y: 0)       // cam (2,0) inactive
        appendPos(flag: 0, x: 0, y: 0)       // cam (0,1) inactive
        appendPos(flag: 1, x: 1000, y: 2000) // cam (1,1) active
        appendPos(flag: 1, x: 1096, y: 2004) // cam (2,1) active (overlapX=32, dy=+4)

        var dataBlob = Data(repeating: 0, count: 64)
        func appendBlob(_ d: Data) -> (UInt32, UInt32) {
            let off = UInt32(dataBlob.count)
            dataBlob.append(d)
            return (off, UInt32(d.count))
        }
        let (offBlank, szBlank) = appendBlob(blankTile)
        let (offC1TR, szC1TR) = appendBlob(cam1TopRight)
        let (offC2TL, szC2TL) = appendBlob(cam2TopLeft)
        let (offL1Act, szL1Act) = appendBlob(l1Active)
        let (offL1Gray, szL1Gray) = appendBlob(l1InactiveGray)
        let (offL2Mix, szL2Mix) = appendBlob(l2Mixed)
        let (offL2RMix, szL2RMix) = appendBlob(l2RightMixed)
        let (offPos, szPos) = appendBlob(posBuf)
        try dataBlob.write(to: dirURL.appendingPathComponent("Data0000.dat"))

        // L0 tiles for cam(1,1) -> ix=2..3, iy=2..3; cam(2,1) -> ix=4..5, iy=2..3
        let l0Recs: [(Int32, UInt32, UInt32, Int32)] = [
            (2 * 6 + 2, offBlank, szBlank, 0),
            (2 * 6 + 3, offC1TR, szC1TR, 0),
            (3 * 6 + 2, offBlank, szBlank, 0),
            (3 * 6 + 3, offBlank, szBlank, 0),
            (2 * 6 + 4, offC2TL, szC2TL, 0),
            (2 * 6 + 5, offBlank, szBlank, 0),
            (3 * 6 + 4, offBlank, szBlank, 0),
            (3 * 6 + 5, offBlank, szBlank, 0)
        ]
        // L1 tiles (step=2): include inactive (0,0) gray tile to verify it is ignored
        let l1Recs: [(Int32, UInt32, UInt32, Int32)] = [
            (0 * 6 + 0, offL1Gray, szL1Gray, 0),
            (2 * 6 + 2, offL1Act, szL1Act, 0),
            (2 * 6 + 4, offBlank, szBlank, 0)
        ]
        // L2 tiles (step=4): (0,0) and (4,0), both filled with (128,128,128) in inactive quadrants
        let l2Recs: [(Int32, UInt32, UInt32, Int32)] = [
            (0 * 6 + 0, offL2Mix, szL2Mix, 0),
            (0 * 6 + 4, offL2RMix, szL2RMix, 0)
        ]

        let indexData = buildMRXSIndexDat(
            slideID: slideID,
            hierRecords: [l0Recs, l1Recs, l2Recs],
            nonHierRecords: [(offPos, szPos, 0)]
        )
        try indexData.write(to: dirURL.appendingPathComponent("Index.dat"))

        let reader = try OpenLoupeLoader.open(url: mrxsURL)
        let meta = reader.metadata

        // Active bounding box: x = 1000 ..< (1096 + 128 = 1224) -> width 224; y = 2000 ..< (2004 + 128 = 2132) -> height 132
        XCTAssertEqual(meta.baseWidth, 224)
        XCTAssertEqual(meta.baseHeight, 132)

        // 1. Render full Level-0 stitched region and count distinct red spots across x: must be ONE contiguous 6-px spot at x=109..114, NOT duplicated 32 px apart!
        let settings = ChannelDisplaySetting.defaultSettings(for: meta.channels)
        let fullL0 = try await SlideCompositor.renderRegion(
            reader: reader,
            rectInLevel0: CGRect(x: 0, y: 0, width: 224, height: 132),
            outputSize: CGSize(width: 224, height: 132),
            channelSettings: settings,
            includeScaleBar: false,
            forceLevel: meta.levels[0]
        )
        let (fw, fh, fRGBA) = try ImageCodec.extractRGBA8(from: XCTUnwrap(fullL0))
        var redXs: [Int] = []
        for x in 0..<fw {
            let idx = (36 * fw + x) * 4
            if fRGBA[idx] > 180 {
                redXs.append(x)
            }
        }
        XCTAssertEqual(redXs.count, 6, "Feature in 32 px camera overlap must appear ONCE (6 px wide), not duplicated (got \(redXs))")
        XCTAssertEqual(redXs.first, 109)
        XCTAssertEqual(redXs.last, 114)
        // Confirm empty corner outside tilted cam(2,1) (top-right corner x=200, y=1) is pure black (0,0,0)
        let cornerIdx = (1 * fw + 200) * 4
        XCTAssertEqual(fRGBA[cornerIdx], 0)
        XCTAssertEqual(fRGBA[cornerIdx + 1], 0)
        XCTAssertEqual(fRGBA[cornerIdx + 2], 0)

        // 2. Render overview (using coarsest level L2 whose raw JPEGs were 75% filled with (128,128,128)):
        // Must have ZERO gray/pink (128,128,128) bleed!
        let overview = try await SlideCompositor.renderOverview(reader: reader, channelSettings: settings, maxDimension: 128)
        let (ow, oh, oRGBA) = try ImageCodec.extractRGBA8(from: XCTUnwrap(overview))
        var pinkOrGrayPixels = 0
        for i in 0..<(ow * oh) {
            let g = oRGBA[i * 4 + 1], b = oRGBA[i * 4 + 2]
            // Any pixel where green or blue > 20 came from 128-gray fill leak!
            if g > 20 || b > 20 {
                pinkOrGrayPixels += 1
            }
        }
        XCTAssertEqual(pinkOrGrayPixels, 0, "Fluorescence overview must filter out inactive (128,128,128) scanner fill with zero pink/gray bleed")
        XCTAssertGreaterThan(fh, 0)
    }

    func testMRXSVersion22ZlibStitchingIntensityLayerAnd16BitPNG() async throws {
        // Modern MIRAX v2.2 fluorescence slide:
        // - StitchingIntensityLayer (zlib-compressed 9-byte position buffer) with negative coordinates (-120, -80)
        // - 16-bit RGB PNG fluorescence tiles (preserving >8-bit intensity values)
        let stem = "Synthetic_Mirax22_16Bit"
        let mrxsURL = tempDir.appendingPathComponent("\(stem).mrxs")
        let dirURL = tempDir.appendingPathComponent(stem, isDirectory: true)
        try FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)
        try Data().write(to: mrxsURL)

        let slideID = "TESTMIRAX22PNG16"
        let ini = """
        [GENERAL]
        SLIDE_ID = \(slideID)
        SLIDE_VERSION = 01.02
        CURRENT_SLIDE_VERSION = 2.2
        SLIDE_TYPE = SLIDE_TYPE_FLUORESCENCE
        OBJECTIVE_MAGNIFICATION = 40
        VIMSLIDE_SLIDE_BITDEPTH = 16
        IMAGENUMBER_X = 2
        IMAGENUMBER_Y = 1
        CameraImageDivisionsPerSide = 1

        [HIERARCHICAL]
        INDEXFILE = Index.dat
        HIER_COUNT = 2
        HIER_0_NAME = Slide zoom level
        HIER_0_COUNT = 1
        HIER_0_VAL_0_SECTION = LAYER_0_LEVEL_0_SECTION
        HIER_1_NAME = Slide filter level
        HIER_1_COUNT = 2
        HIER_1_VAL_0_SECTION = LAYER_1_LEVEL_0_SECTION
        HIER_1_VAL_1_SECTION = LAYER_1_LEVEL_1_SECTION
        NONHIER_COUNT = 1
        NONHIER_0_NAME = StitchingIntensityLayer
        NONHIER_0_COUNT = 1
        NONHIER_0_VAL_0 = StitchingIntensityLevel

        [DATAFILE]
        FILE_COUNT = 1
        FILE_0 = Data0000.dat

        [LAYER_0_LEVEL_0_SECTION]
        DIGITIZER_WIDTH = 64
        DIGITIZER_HEIGHT = 64
        OVERLAP_X = 16
        OVERLAP_Y = 0
        IMAGE_CONCAT_FACTOR = 0
        IMAGE_FORMAT = PNG
        IMAGE_FILL_COLOR_BGR = 8421504
        MICROMETER_PER_PIXEL_X = 0.25
        MICROMETER_PER_PIXEL_Y = 0.25

        [LAYER_1_LEVEL_0_SECTION]
        FILTER_NAME = DAPI
        MODIFIED_COLOR_R = 0
        MODIFIED_COLOR_G = 128
        MODIFIED_COLOR_B = 255
        STORING_CHANNEL_NUMBER = 0
        DATA_IN_THIS_FILTER_LEVEL = FilterLevel_0

        [LAYER_1_LEVEL_1_SECTION]
        FILTER_NAME = Marker16
        COLOR_R = 255
        COLOR_G = 0
        COLOR_B = 255
        STORING_CHANNEL_NUMBER = 1
        DATA_IN_THIS_FILTER_LEVEL = FilterLevel_0
        """
        try ini.data(using: .utf8)!.write(to: dirURL.appendingPathComponent("Slidedat.ini"))

        func makePNG16(width: Int, height: Int, r16: UInt16, g16: UInt16, b16: UInt16) throws -> Data {
            var rgba16 = Data(count: width * height * 8)
            rgba16.withUnsafeMutableBytes { ptr in
                guard let p = ptr.baseAddress?.assumingMemoryBound(to: UInt16.self) else { return }
                for i in 0..<(width * height) {
                    p[i * 4] = r16.littleEndian
                    p[i * 4 + 1] = g16.littleEndian
                    p[i * 4 + 2] = b16.littleEndian
                    p[i * 4 + 3] = UInt16.max.littleEndian
                }
            }
            let provider = CGDataProvider(data: rgba16 as CFData)!
            let cg = CGImage(
                width: width, height: height, bitsPerComponent: 16, bitsPerPixel: 64,
                bytesPerRow: width * 8, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGBitmapInfo(rawValue: CGBitmapInfo.byteOrder16Little.rawValue | CGImageAlphaInfo.noneSkipLast.rawValue),
                provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
            )!
            let out = NSMutableData()
            let dest = CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil)!
            CGImageDestinationAddImage(dest, cg, nil)
            XCTAssertTrue(CGImageDestinationFinalize(dest))
            return out as Data
        }

        let tileLeft = try makePNG16(width: 64, height: 64, r16: 1200, g16: 42000, b16: 0)
        let tileRight = try makePNG16(width: 64, height: 64, r16: 1200, g16: 42000, b16: 0)

        // Position buffer with NEGATIVE stage coordinates: cam0=(-120, -80), cam1=(-72, -80) -> overlap = 64 - 48 = 16 px
        var rawPos = Data()
        func appendPos(flag: UInt8, x: Int32, y: Int32) {
            rawPos.append(flag)
            var lx = x.littleEndian; withUnsafeBytes(of: &lx) { rawPos.append(contentsOf: $0) }
            var ly = y.littleEndian; withUnsafeBytes(of: &ly) { rawPos.append(contentsOf: $0) }
        }
        appendPos(flag: 1, x: -120, y: -80)
        appendPos(flag: 1, x: -72, y: -80)
        let compressedPos = try compressZlib(rawPos)

        var dataBlob = Data(repeating: 0, count: 64)
        let offL = UInt32(dataBlob.count); dataBlob.append(tileLeft)
        let offR = UInt32(dataBlob.count); dataBlob.append(tileRight)
        let offP = UInt32(dataBlob.count); dataBlob.append(compressedPos)
        try dataBlob.write(to: dirURL.appendingPathComponent("Data0000.dat"))

        let indexData = buildMRXSIndexDat(
            slideID: slideID,
            hierRecords: [[(0, offL, UInt32(tileLeft.count), 0), (1, offR, UInt32(tileRight.count), 0)]],
            nonHierRecords: [(offP, UInt32(compressedPos.count), 0)]
        )
        try indexData.write(to: dirURL.appendingPathComponent("Index.dat"))

        let reader = try OpenLoupeLoader.open(url: mrxsURL)
        let meta = reader.metadata
        // Normalized active width = (-72 + 64) - (-120) = 112 (64 + 64 - 16 overlap), height = 64
        XCTAssertEqual(meta.baseWidth, 112)
        XCTAssertEqual(meta.baseHeight, 64)
        // MODIFIED_COLOR_R/G/B fallback used for DAPI when COLOR_R/G/B omitted
        XCTAssertEqual(meta.channels[0].defaultColor.z, 1.0, accuracy: 0.01)

        let stitched = try await reader.readTile(level: 0, col: 0, row: 0, planeGroup: 0)
        guard case .planar16(let w, _, let planes) = stitched else {
            XCTFail("Expected 16-bit stitched planar tile for 16-bit PNG MRXS")
            return
        }
        let rVal = planes[0].withUnsafeBytes { UInt16(littleEndian: $0.load(fromByteOffset: (32 * w + 56) * 2, as: UInt16.self)) }
        let gVal = planes[1].withUnsafeBytes { UInt16(littleEndian: $0.load(fromByteOffset: (32 * w + 56) * 2, as: UInt16.self)) }
        XCTAssertEqual(rVal, 1200, "16-bit dim fluorescence value must be preserved without 8-bit truncation")
        XCTAssertEqual(gVal, 42000)
    }

    func testSlideMagnificationPresetsFormattingAndChineseIMEInputParsing() {
        XCTAssertEqual(SlideMagnification.defaultPresets, [5, 10, 15, 20])

        // Base magnification precedence: objective > 10/mpp > 20x default
        XCTAssertEqual(
            SlideMagnification.effectiveBaseMagnification(objectiveMagnification: 20, micronsPerPixelX: 0.274),
            20.0,
            accuracy: 1e-9
        )
        XCTAssertEqual(
            SlideMagnification.effectiveBaseMagnification(objectiveMagnification: nil, micronsPerPixelX: 0.25),
            40.0,
            accuracy: 1e-9
        )
        XCTAssertEqual(
            SlideMagnification.effectiveBaseMagnification(objectiveMagnification: nil, micronsPerPixelX: nil),
            20.0,
            accuracy: 1e-9
        )

        // Formatting
        XCTAssertEqual(SlideMagnification.formatMagnification(0.14), "0.14×")
        XCTAssertEqual(SlideMagnification.formatMagnification(5.0), "5.0×")
        XCTAssertEqual(SlideMagnification.formatMagnification(12.5), "12.5×")
        XCTAssertEqual(SlideMagnification.formatMagnification(120.0), "120×")
        XCTAssertEqual(SlideMagnification.formatEditableDraft(0.14), "0.14")
        XCTAssertEqual(SlideMagnification.formatEditableDraft(10.0), "10")
        XCTAssertEqual(SlideMagnification.formatEditableDraft(12.5), "12.5")

        // Parsing ASCII, suffixes, percentages, and Chinese IME full-width punctuation
        XCTAssertEqual(SlideMagnification.parseInputToScale("5", baseMagnification: 20) ?? -1, 0.25, accuracy: 1e-9)
        XCTAssertEqual(SlideMagnification.parseInputToScale("10x", baseMagnification: 20) ?? -1, 0.50, accuracy: 1e-9)
        XCTAssertEqual(SlideMagnification.parseInputToScale("15×", baseMagnification: 20) ?? -1, 0.75, accuracy: 1e-9)
        XCTAssertEqual(SlideMagnification.parseInputToScale("20X", baseMagnification: 20) ?? -1, 1.00, accuracy: 1e-9)
        XCTAssertEqual(SlideMagnification.parseInputToScale("12.5", baseMagnification: 20) ?? -1, 0.625, accuracy: 1e-9)
        XCTAssertEqual(SlideMagnification.parseInputToScale("0.14", baseMagnification: 20) ?? -1, 0.007, accuracy: 1e-9)
        XCTAssertEqual(SlideMagnification.parseInputToScale("10倍", baseMagnification: 20) ?? -1, 0.50, accuracy: 1e-9)
        XCTAssertEqual(SlideMagnification.parseInputToScale(" １２。５× ", baseMagnification: 20) ?? -1, 0.625, accuracy: 1e-9)
        XCTAssertEqual(SlideMagnification.parseInputToScale("7,5", baseMagnification: 20) ?? -1, 0.375, accuracy: 1e-9)
        XCTAssertEqual(SlideMagnification.parseInputToScale("50%", baseMagnification: 20) ?? -1, 0.50, accuracy: 1e-9)
        XCTAssertEqual(SlideMagnification.parseInputToScale("５０％", baseMagnification: 40) ?? -1, 0.50, accuracy: 1e-9)

        // Invalid input rejection
        XCTAssertNil(SlideMagnification.parseInputToScale("", baseMagnification: 20))
        XCTAssertNil(SlideMagnification.parseInputToScale("   ", baseMagnification: 20))
        XCTAssertNil(SlideMagnification.parseInputToScale("0", baseMagnification: 20))
        XCTAssertNil(SlideMagnification.parseInputToScale("-5", baseMagnification: 20))
        XCTAssertNil(SlideMagnification.parseInputToScale("abc", baseMagnification: 20))
    }

    func testScrollWheelZoomFactorCoversDiscreteSmoothMomentumAndClamping() {
        // Discrete mouse wheel (slow macOS accelerated notch ±0.1 & standard ±1.0)
        let slowUp = SlideMagnification.scrollWheelZoomFactor(deltaY: 0.1, hasPreciseDeltas: false)
        let slowDown = SlideMagnification.scrollWheelZoomFactor(deltaY: -0.1, hasPreciseDeltas: false)
        XCTAssertEqual(slowUp ?? 0, exp(0.09), accuracy: 1e-9)
        XCTAssertEqual(slowDown ?? 0, exp(-0.09), accuracy: 1e-9)

        let clickUp = SlideMagnification.scrollWheelZoomFactor(deltaY: 1.0, hasPreciseDeltas: false)
        let clickDown = SlideMagnification.scrollWheelZoomFactor(deltaY: -1.0, hasPreciseDeltas: false)
        XCTAssertEqual(clickUp ?? 0, exp(0.12), accuracy: 1e-9)
        XCTAssertEqual(clickDown ?? 0, exp(-0.12), accuracy: 1e-9)

        // Smooth / precise mice (Magic Mouse, Logitech Options+, Mos, LinearMouse, trackpad) must zoom, not pan
        let smoothUp = SlideMagnification.scrollWheelZoomFactor(deltaY: 10.0, hasPreciseDeltas: true)
        let smoothDown = SlideMagnification.scrollWheelZoomFactor(deltaY: -10.0, hasPreciseDeltas: true)
        XCTAssertEqual(smoothUp ?? 0, exp(0.08), accuracy: 1e-9)
        XCTAssertEqual(smoothDown ?? 0, exp(-0.08), accuracy: 1e-9)

        // Post-lift inertial momentum & zero/non-finite deltas are ignored
        XCTAssertNil(SlideMagnification.scrollWheelZoomFactor(deltaY: 12.0, hasPreciseDeltas: true, isMomentum: true))
        XCTAssertNil(SlideMagnification.scrollWheelZoomFactor(deltaY: 0.0, hasPreciseDeltas: true))
        XCTAssertNil(SlideMagnification.scrollWheelZoomFactor(deltaY: .nan, hasPreciseDeltas: false))
        XCTAssertNil(SlideMagnification.scrollWheelZoomFactor(deltaY: .infinity, hasPreciseDeltas: false))

        // Extreme fast-spin deltas are safely clamped to exp(±0.45)
        XCTAssertEqual(SlideMagnification.scrollWheelZoomFactor(deltaY: 200.0, hasPreciseDeltas: false) ?? 0, exp(0.45), accuracy: 1e-9)
        XCTAssertEqual(SlideMagnification.scrollWheelZoomFactor(deltaY: -200.0, hasPreciseDeltas: true) ?? 0, exp(-0.45), accuracy: 1e-9)
    }

    func testMRXSFourChannelCartesianFilterLevel3AndTitleColorHintsAndFeatheredSeam() async throws {
        // Real 4-channel 3DHISTECH fluorescence layout:
        // HIER_0_COUNT = 2 (ZoomLevel_0..1), HIER_1_COUNT = 4 (FilterLevel_0..3)
        // Channels 0..2 live in FilterLevel_0 (Cartesian slots 0..1), FilterLevel_1 (slots 2..3) and
        // FilterLevel_2 (slots 4..5) are EMPTY, and Channel 3 ("690") lives in FilterLevel_3 (slots 6..7)!
        let stem = "Sample-CD14-520-GREEN+CD15-690-RED+CD11B-620-MAGENTA-20X"
        let mrxsURL = tempDir.appendingPathComponent("\(stem).mrxs")
        let dirURL = tempDir.appendingPathComponent(stem, isDirectory: true)
        try FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)
        try Data().write(to: mrxsURL)

        let slideID = "TEST4CHFILTERLVL3"
        let ini = """
        [GENERAL]
        SLIDE_ID = \(slideID)
        SLIDE_VERSION = 01.02
        CURRENT_SLIDE_VERSION = 2.2
        SLIDE_TYPE = SLIDE_TYPE_FLUORESCENCE
        OBJECTIVE_MAGNIFICATION = 20
        VIMSLIDE_SLIDE_BITDEPTH = 8
        IMAGENUMBER_X = 2
        IMAGENUMBER_Y = 1
        CameraImageDivisionsPerSide = 1

        [HIERARCHICAL]
        INDEXFILE = Index.dat
        HIER_COUNT = 2
        HIER_0_NAME = Slide zoom level
        HIER_0_COUNT = 2
        HIER_0_VAL_0 = ZoomLevel_0
        HIER_0_VAL_0_SECTION = LAYER_0_LEVEL_0_SECTION
        HIER_0_VAL_1 = ZoomLevel_1
        HIER_0_VAL_1_SECTION = LAYER_0_LEVEL_1_SECTION
        HIER_1_NAME = Slide filter level
        HIER_1_COUNT = 4
        HIER_1_VAL_0 = FilterLevel_0
        HIER_1_VAL_0_SECTION = LAYER_1_LEVEL_0_SECTION
        HIER_1_VAL_1 = FilterLevel_1
        HIER_1_VAL_1_SECTION = LAYER_1_LEVEL_1_SECTION
        HIER_1_VAL_2 = FilterLevel_2
        HIER_1_VAL_2_SECTION = LAYER_1_LEVEL_2_SECTION
        HIER_1_VAL_3 = FilterLevel_3
        HIER_1_VAL_3_SECTION = LAYER_1_LEVEL_3_SECTION
        NONHIER_COUNT = 1
        NONHIER_0_NAME = VIMSLIDE_POSITION_BUFFER
        NONHIER_0_COUNT = 1
        NONHIER_0_VAL_0 = default

        [DATAFILE]
        FILE_COUNT = 1
        FILE_0 = Data0000.dat

        [LAYER_0_LEVEL_0_SECTION]
        DIGITIZER_WIDTH = 64
        DIGITIZER_HEIGHT = 64
        IMAGE_CONCAT_FACTOR = 0
        OVERLAP_X = 24
        OVERLAP_Y = 0
        MICROMETER_PER_PIXEL_X = 0.274
        MICROMETER_PER_PIXEL_Y = 0.274
        IMAGE_FORMAT = PNG
        IMAGE_FILL_COLOR_BGR = 8421504

        [LAYER_0_LEVEL_1_SECTION]
        DIGITIZER_WIDTH = 64
        DIGITIZER_HEIGHT = 64
        IMAGE_CONCAT_FACTOR = 1
        OVERLAP_X = 12
        OVERLAP_Y = 0
        IMAGE_FORMAT = PNG
        IMAGE_FILL_COLOR_BGR = 8421504

        [LAYER_1_LEVEL_0_SECTION]
        FILTER_NAME = DAPI
        COLOR_R = 0
        COLOR_G = 0
        COLOR_B = 255
        MODIFIED_COLOR_R = 38
        MODIFIED_COLOR_G = 115
        MODIFIED_COLOR_B = 255
        MODIFY = ON
        STORING_CHANNEL_NUMBER = 0
        DATA_IN_THIS_FILTER_LEVEL = FilterLevel_0

        [LAYER_1_LEVEL_1_SECTION]
        FILTER_NAME = 520
        COLOR_R = 0
        COLOR_G = 255
        COLOR_B = 0
        STORING_CHANNEL_NUMBER = 1
        DATA_IN_THIS_FILTER_LEVEL = FilterLevel_0

        [LAYER_1_LEVEL_2_SECTION]
        FILTER_NAME = 620
        COLOR_R = 255
        COLOR_G = 128
        COLOR_B = 0
        MODIFIED_COLOR_R = 255
        MODIFIED_COLOR_G = 128
        MODIFIED_COLOR_B = 0
        STORING_CHANNEL_NUMBER = 2
        DATA_IN_THIS_FILTER_LEVEL = FilterLevel_0

        [LAYER_1_LEVEL_3_SECTION]
        FILTER_NAME = 690
        COLOR_R = 255
        COLOR_G = 0
        COLOR_B = 0
        STORING_CHANNEL_NUMBER = 0
        DATA_IN_THIS_FILTER_LEVEL = FilterLevel_3
        """
        try ini.data(using: .utf8)!.write(to: dirURL.appendingPathComponent("Slidedat.ini"))

        func makeSolidPNG8(width: Int, height: Int, r: UInt8, g: UInt8, b: UInt8) throws -> Data {
            var rgba = Data(count: width * height * 4)
            rgba.withUnsafeMutableBytes { ptr in
                guard let p = ptr.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                for i in 0..<(width * height) {
                    p[i * 4] = r; p[i * 4 + 1] = g; p[i * 4 + 2] = b; p[i * 4 + 3] = 255
                }
            }
            let provider = CGDataProvider(data: rgba as CFData)!
            let cg = CGImage(
                width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGBitmapInfo(rawValue: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.noneSkipLast.rawValue),
                provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
            )!
            let out = NSMutableData()
            let dest = CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil)!
            CGImageDestinationAddImage(dest, cg, nil)
            XCTAssertTrue(CGImageDestinationFinalize(dest))
            return out as Data
        }

        // Two overlapping cameras (cam0 at x=0, cam1 at x=40 -> 24 px overlap [40..64]):
        // FilterLevel_0: cam0 has intensity 80, cam1 has intensity 120 -> feathered midpoint x=52 should blend near 100!
        // FilterLevel_3: cam0 & cam1 carry channel "690" (R=220) in storingChannel 0!
        let fl0Cam0 = try makeSolidPNG8(width: 64, height: 64, r: 80, g: 40, b: 60)
        let fl0Cam1 = try makeSolidPNG8(width: 64, height: 64, r: 120, g: 40, b: 60)
        let fl3Cam0 = try makeSolidPNG8(width: 64, height: 64, r: 220, g: 0, b: 0)
        let fl3Cam1 = try makeSolidPNG8(width: 64, height: 64, r: 220, g: 0, b: 0)

        var posBuf = Data()
        func appendPos(flag: UInt8, x: Int32, y: Int32) {
            posBuf.append(flag)
            var lx = x.littleEndian; withUnsafeBytes(of: &lx) { posBuf.append(contentsOf: $0) }
            var ly = y.littleEndian; withUnsafeBytes(of: &ly) { posBuf.append(contentsOf: $0) }
        }
        appendPos(flag: 1, x: 0, y: 0)
        appendPos(flag: 1, x: 40, y: 0)

        var blob = Data(repeating: 0, count: 64)
        let o00 = UInt32(blob.count); blob.append(fl0Cam0)
        let o01 = UInt32(blob.count); blob.append(fl0Cam1)
        let o30 = UInt32(blob.count); blob.append(fl3Cam0)
        let o31 = UInt32(blob.count); blob.append(fl3Cam1)
        let oPos = UInt32(blob.count); blob.append(posBuf)
        try blob.write(to: dirURL.appendingPathComponent("Data0000.dat"))

        // Cartesian hier table: 4 filter levels * 2 zoom levels = 8 slots.
        // Slots 0..1 = FilterLevel_0; Slots 2..5 = empty FilterLevel_1 & FilterLevel_2; Slots 6..7 = FilterLevel_3!
        let indexData = buildMRXSIndexDat(
            slideID: slideID,
            hierRecords: [
                [(0, o00, UInt32(fl0Cam0.count), 0), (1, o01, UInt32(fl0Cam1.count), 0)], // slot 0: FL0 Z0
                [(0, o00, UInt32(fl0Cam0.count), 0)],                                     // slot 1: FL0 Z1
                [], [],                                                                   // slots 2..3: FL1 empty
                [], [],                                                                   // slots 4..5: FL2 empty
                [(0, o30, UInt32(fl3Cam0.count), 0), (1, o31, UInt32(fl3Cam1.count), 0)], // slot 6: FL3 Z0
                [(0, o30, UInt32(fl3Cam0.count), 0)]                                      // slot 7: FL3 Z1
            ],
            nonHierRecords: [(oPos, UInt32(posBuf.count), 0)]
        )
        try indexData.write(to: dirURL.appendingPathComponent("Index.dat"))

        let reader = try OpenLoupeLoader.open(url: mrxsURL)
        let meta = reader.metadata
        XCTAssertEqual(meta.channels.count, 4)

        // 1. Explicit MODIFIED_COLOR (38, 115, 255) overrides raw COLOR (0, 0, 255) on DAPI
        XCTAssertEqual(meta.channels[0].defaultColor.x, 38.0 / 255.0, accuracy: 0.01)
        XCTAssertEqual(meta.channels[0].defaultColor.y, 115.0 / 255.0, accuracy: 0.01)

        // 2. Title hint "620-MAGENTA" overrides unchanged factory Orange (255, 128, 0) on channel "620"
        let ch620 = try XCTUnwrap(meta.channels.first(where: { $0.name == "620" }))
        XCTAssertGreaterThan(ch620.defaultColor.x, 0.9)
        XCTAssertLessThan(ch620.defaultColor.y, 0.25)
        XCTAssertGreaterThan(ch620.defaultColor.z, 0.8)

        // 3. Channel 4 ("690") loads from Cartesian FilterLevel_3 slot 6 (not empty FilterLevel_1 slot 2!)
        let ch690 = try XCTUnwrap(meta.channels.first(where: { $0.name == "690" }))
        let tileFL3 = try await reader.readTile(level: 0, col: 0, row: 0, planeGroup: ch690.planeGroup)
        guard case .planar8(let w3, _, let planes3) = tileFL3 else {
            XCTFail("Expected non-nil planar8 tile for 4th channel FilterLevel_3")
            return
        }
        XCTAssertEqual(planes3[ch690.componentIndex][32 * w3 + 52], 220, "4th channel stored at Cartesian FilterLevel_3 slot must load intact")

        // 4. Feathered seam blending: non-overlap cam0 (x=10) == 80, overlap midpoint (x=52) ~= 100, non-overlap cam1 (x=90) == 120
        let tileFL0 = try await reader.readTile(level: 0, col: 0, row: 0, planeGroup: 0)
        guard case .planar8(let w0, _, let planes0) = tileFL0 else {
            XCTFail("Expected planar8 tile for FilterLevel_0")
            return
        }
        let pR = planes0[0]
        XCTAssertEqual(pR[32 * w0 + 10], 80, "Non-overlapping cam0 pixel must stay untouched")
        XCTAssertEqual(Double(pR[32 * w0 + 52]), 100.0, accuracy: 4.0, "Midpoint of overlap band must feather smoothly between 80 and 120")
        XCTAssertEqual(pR[32 * w0 + 90], 120, "Non-overlapping cam1 pixel must stay untouched")
    }

    func testHighlightPreservingSparseAutoContrastAndStrictBestLevel() async throws {
        // 1. Sparse 8-bit immune marker (only 0.2% positive cells at 210..240 over 99.8% dim stroma 8..18)
        //    plus a negative-control dark channel (4..14/255):
        //    - Sparse marker must NOT crush maxLevel to background noise (must preserve highlights >= 0.78).
        //    - Negative dark channel must obey the 8-bit floor (>= 0.35) so noise never blows up.
        let url = tempDir.appendingPathComponent("sparse_immune.ome.tif")
        let w = 256, h = 256
        var sparsePixels = Data(count: w * h)
        var darkPixels = Data(count: w * h)
        for y in 0..<h {
            for x in 0..<w {
                let idx = y * w + x
                sparsePixels[idx] = UInt8(8 + ((x + y) % 10))
                darkPixels[idx] = UInt8(4 + ((x * 3 + y) % 10))
            }
        }
        // Paint ~0.2% sparse positive immune cells (~130 pixels out of 65,536) at intensity 220..240
        for dy in 0..<10 {
            for dx in 0..<13 {
                sparsePixels[(40 + dy) * w + (60 + dx)] = UInt8(220 + ((dx + dy) % 20))
            }
        }

        let omeXML = """
        <?xml version="1.0" encoding="UTF-8"?>
        <OME xmlns="http://www.openmicroscopy.org/Schemas/OME/2016-06">
          <Image ID="Image:0" Name="SparseImmune">
            <Pixels ID="Pixels:0" DimensionOrder="XYCZT" Type="uint8" SizeX="\(w)" SizeY="\(h)" SizeZ="1" SizeC="2" SizeT="1">
              <Channel ID="Channel:0:0" Name="CD15"/>
              <Channel ID="Channel:0:1" Name="NegativeCtrl"/>
            </Pixels>
          </Image>
        </OME>
        """
        var builder = SimpleClassicTIFFBuilder()
        builder.addStrippedGray8IFD(width: w, height: h, pixels: sparsePixels, description: omeXML)
        builder.addStrippedGray8IFD(width: w, height: h, pixels: darkPixels, description: nil)
        try builder.finalize().write(to: url)

        let reader = try OpenLoupeLoader.open(url: url)
        let initial = ChannelDisplaySetting.defaultSettings(for: reader.metadata.channels)
        let auto = try await SlideCompositor.computeAutoContrast(reader: reader, currentSettings: initial)
        XCTAssertEqual(auto.count, 2)
        XCTAssertGreaterThanOrEqual(auto[0].maxLevel, 0.78, "Sparse 0.2% positive marker must preserve bright cells without crushing white point")
        XCTAssertLessThan(auto[0].minLevel, 0.12)
        XCTAssertGreaterThanOrEqual(auto[1].maxLevel, 0.35, "Dark negative-control 8-bit channel must respect noise floor guard")

        // 2. Viewport-aware auto-contrast focuses on zoomed-in ROI (< 65% slide area)
        let brightROI = CGRect(x: 32, y: 24, width: 64, height: 64)
        let vpAuto = try await SlideCompositor.computeAutoContrast(
            reader: reader,
            currentSettings: initial,
            visibleRectInLevel0: brightROI
        )
        XCTAssertGreaterThanOrEqual(vpAuto[0].maxLevel, 0.80)

        // 3. Strict bestLevel(forDownsample:) must never upscale a 2x coarser level when requestedDownsample == 1.75
        final class MockLevelsReader: SlideReader {
            let metadata: SlideMetadata
            init() {
                let levels = [
                    PyramidLevel(index: 0, width: 4096, height: 4096, downsample: 1.0, tileWidth: 512, tileHeight: 512),
                    PyramidLevel(index: 1, width: 2048, height: 2048, downsample: 2.0, tileWidth: 512, tileHeight: 512),
                    PyramidLevel(index: 2, width: 1024, height: 1024, downsample: 4.0, tileWidth: 512, tileHeight: 512)
                ]
                self.metadata = SlideMetadata(
                    title: "Mock", sourceURL: URL(fileURLWithPath: "/tmp/mock.tif"),
                    format: .tiff, colorMode: .brightfieldRGB, levels: levels, channels: []
                )
            }
            func readTile(level: Int, col: Int, row: Int, planeGroup: Int) async throws -> DecodedTile? { nil }
            func readAssociatedImage(_ kind: AssociatedImageKind) async throws -> CGImage? { nil }
        }
        let mock = MockLevelsReader()
        XCTAssertEqual(mock.bestLevel(forDownsample: 1.75).index, 0, "Must use L0 instead of upscaling coarser L1 by 14%")
        XCTAssertEqual(mock.bestLevel(forDownsample: 1.99).index, 0, "Must keep L0 until requestedDownsample reaches L1")
        XCTAssertEqual(mock.bestLevel(forDownsample: 2.0).index, 1)
        XCTAssertEqual(mock.bestLevel(forDownsample: 3.6).index, 1)
        XCTAssertEqual(mock.bestLevel(forDownsample: 4.0).index, 2)
    }

    func testCodexAutoContrastRegressions_BrightTissueMode_ViewportClip_CornerScout_UpperClamp() async throws {
        // 1. 40% uniform bright tissue at 220/255 + 60% dim stroma at 10..30/255 must NOT be
        //    stripped as mid-gray fill (maxLevel must preserve bright 220 tissue >= 0.85).
        //    Also test extreme bright channel (230..250/255) never pushes maxLevel > 1.0!
        let url = tempDir.appendingPathComponent("codex_autocontrast_regressions.ome.tif")
        let w = 256, h = 256
        var bright40 = Data(count: w * h)
        var veryBright = Data(count: w * h)
        var vpEmptyCh0 = Data(count: w * h)
        var vpCroppedCh1 = Data(count: w * h)

        for y in 0..<h {
            for x in 0..<w {
                let idx = y * w + x
                // 40% bright at 220, 60% dim 10..30
                bright40[idx] = (y < (h * 40) / 100) ? 220 : UInt8(10 + ((x + y) % 21))
                // Very high black floor (230..250) -> tests maxVal <= 1.0 clamp
                veryBright[idx] = UInt8(230 + ((x + y) % 21))
                // Channel 0 empty inside ROI [0..<64, 0..<64], bright outside
                vpEmptyCh0[idx] = (x < 64 && y < 64) ? 0 : 180
                // Channel 1 moderate (120) inside ROI [0..<64, 0..<64], saturated 255 outside ROI
                vpCroppedCh1[idx] = (x < 64 && y < 64) ? UInt8(100 + ((x + y) % 21)) : 255
            }
        }

        let omeXML = """
        <?xml version="1.0" encoding="UTF-8"?>
        <OME xmlns="http://www.openmicroscopy.org/Schemas/OME/2016-06">
          <Image ID="Image:0" Name="CodexRegressions">
            <Pixels ID="Pixels:0" DimensionOrder="XYCZT" Type="uint8" SizeX="\(w)" SizeY="\(h)" SizeZ="1" SizeC="4" SizeT="1">
              <Channel ID="Channel:0:0" Name="Bright40"/>
              <Channel ID="Channel:0:1" Name="VeryBright"/>
              <Channel ID="Channel:0:2" Name="EmptyInROI"/>
              <Channel ID="Channel:0:3" Name="CroppedROI"/>
            </Pixels>
          </Image>
        </OME>
        """
        var builder = SimpleClassicTIFFBuilder()
        builder.addStrippedGray8IFD(width: w, height: h, pixels: bright40, description: omeXML)
        builder.addStrippedGray8IFD(width: w, height: h, pixels: veryBright, description: nil)
        builder.addStrippedGray8IFD(width: w, height: h, pixels: vpEmptyCh0, description: nil)
        builder.addStrippedGray8IFD(width: w, height: h, pixels: vpCroppedCh1, description: nil)
        try builder.finalize().write(to: url)

        let reader = try OpenLoupeLoader.open(url: url)
        let initial = ChannelDisplaySetting.defaultSettings(for: reader.metadata.channels)

        // Whole-slide checks (#1 bright40 & #10 upper clamp <= 1.0)
        let whole = try await SlideCompositor.computeAutoContrast(reader: reader, currentSettings: initial)
        XCTAssertGreaterThanOrEqual(whole[0].maxLevel, 0.85, "40% bright tissue at 220 must not be misclassified as scanner fill")
        XCTAssertLessThanOrEqual(whole[1].maxLevel, 1.0, "8-bit maxLevel must never exceed 1.0")
        XCTAssertLessThan(whole[1].minLevel, whole[1].maxLevel)

        // Viewport-clipped & per-channel independent checks (#3)
        let roi = CGRect(x: 0, y: 0, width: 64, height: 64)
        let vp = try await SlideCompositor.computeAutoContrast(reader: reader, currentSettings: initial, visibleRectInLevel0: roi)
        // Channel 3 ("CroppedROI") only has values 100..120 inside ROI [0..64], while 255 lives outside ROI in same tile:
        // Clipped maxLevel must reflect ~120/255 (~0.47..0.55), NOT be polluted by 255 outside ROI!
        XCTAssertLessThan(vp[3].maxLevel, 0.70, "Viewport auto-contrast must clip to visible intersection and exclude out-of-viewport 255")
        XCTAssertGreaterThan(vp[3].maxLevel, 0.40)
        // Channel 2 ("EmptyInROI") had 0 signal inside ROI -> must independently fall back to whole-slide (~180/255)
        XCTAssertGreaterThan(vp[2].maxLevel, 0.65, "Channel empty in viewport must independently fall back to whole-slide")

        // 2. Corner positive focus on multi-level slide (#4 sub-block scout):
        //    Center of scout tile is dim (12/255), while top-left corner holds bright positive cells (230/255).
        final class CornerFocusReader: SlideReader {
            let metadata: SlideMetadata
            init() {
                let levels = [
                    PyramidLevel(index: 0, width: 4096, height: 4096, downsample: 1.0, tileWidth: 512, tileHeight: 512),
                    PyramidLevel(index: 1, width: 2048, height: 2048, downsample: 2.0, tileWidth: 512, tileHeight: 512),
                    PyramidLevel(index: 2, width: 512, height: 512, downsample: 8.0, tileWidth: 512, tileHeight: 512)
                ]
                let ch = [SlideChannel(id: 0, name: "CD15", defaultColor: SIMD3<Float>(1, 0, 0), bitDepth: 8, planeGroup: 0, componentIndex: 0)]
                self.metadata = SlideMetadata(
                    title: "CornerFocus", sourceURL: URL(fileURLWithPath: "/tmp/corner.tif"),
                    format: .tiff, colorMode: .fluorescenceMultiChannel, levels: levels, channels: ch
                )
            }
            func readTile(level: Int, col: Int, row: Int, planeGroup: Int) async throws -> DecodedTile? {
                var data = Data(repeating: 12, count: 512 * 512)
                if level == 2 && col == 0 && row == 0 {
                    // Bright tumor island in top-left 1/4 corner of scout tile, geometric center (256, 256) stays 12!
                    for y in 16..<96 {
                        for x in 16..<96 { data[y * 512 + x] = 230 }
                    }
                } else if level == 1 && col == 0 && row == 0 {
                    // Corresponding fine tile at (0, 0) carries true bright positive cells
                    for y in 64..<320 {
                        for x in 64..<320 { data[y * 512 + x] = 230 }
                    }
                }
                return .gray8(width: 512, height: 512, data: data)
            }
            func readAssociatedImage(_ kind: AssociatedImageKind) async throws -> CGImage? { nil }
        }
        let cornerReader = CornerFocusReader()
        let cornerAuto = try await SlideCompositor.computeAutoContrast(
            reader: cornerReader,
            currentSettings: ChannelDisplaySetting.defaultSettings(for: cornerReader.metadata.channels)
        )
        XCTAssertGreaterThanOrEqual(cornerAuto[0].maxLevel, 0.85, "Sub-block scout must discover corner positive focus rather than sampling only geometric tile center")
    }

    private func buildSyntheticRestartJPEG(bandJPEGs: [Data], width: Int, bandHeight: Int) throws -> (Data, [UInt32]) {
        // Parse header + entropy from band 0, compute mcusPerRow from SOF sampling factors,
        // inject DRI = mcusPerRow * (bandHeight / mcuH), and concatenate each band's entropy separated by RSTm.
        func splitHeaderAndEntropy(_ jpeg: Data) -> (header: Data, sofPos: Int, mcuW: Int, mcuH: Int, entropy: Data) {
            var i = 2
            var sofPos = 0
            var hMax = 1
            var vMax = 1
            var sosEnd = 0
            while i + 4 <= jpeg.count {
                if jpeg[i] == 0xFF {
                    let mk = jpeg[i + 1]
                    let len = (Int(jpeg[i + 2]) << 8) | Int(jpeg[i + 3])
                    if mk == 0xC0 || mk == 0xC1 {
                        sofPos = i
                        let nComp = Int(jpeg[i + 9])
                        hMax = 1; vMax = 1
                        for c in 0..<nComp {
                            let s = jpeg[i + 10 + c * 3 + 1]
                            hMax = max(hMax, Int((s >> 4) & 0x0F))
                            vMax = max(vMax, Int(s & 0x0F))
                        }
                    } else if mk == 0xDA {
                        sosEnd = i + 2 + len
                        break
                    }
                    i += 2 + len
                } else { i += 1 }
            }
            var end = jpeg.count
            if end >= 2 && jpeg[end - 2] == 0xFF && jpeg[end - 1] == 0xD9 { end -= 2 }
            return (Data(jpeg[0..<sosEnd]), sofPos, hMax * 8, vMax * 8, Data(jpeg[sosEnd..<end]))
        }

        let first = splitHeaderAndEntropy(bandJPEGs[0])
        let mcusPerRow = (width + first.mcuW - 1) / first.mcuW
        let mcuRowsPerBand = (bandHeight + first.mcuH - 1) / first.mcuH
        let driInterval = UInt16(mcusPerRow * mcuRowsPerBand)

        var header = Data()
        header.append(first.header[0..<first.sofPos])
        header.append(contentsOf: [0xFF, 0xDD, 0x00, 0x04, UInt8(driInterval >> 8), UInt8(driInterval & 0xFF)])
        var sofTail = Data(first.header[first.sofPos..<first.header.count])
        let totalH = UInt16(bandHeight * bandJPEGs.count)
        sofTail[5] = UInt8(totalH >> 8)
        sofTail[6] = UInt8(totalH & 0xFF)
        header.append(sofTail)

        var stream = header
        var offsets: [UInt32] = []
        for (idx, jpeg) in bandJPEGs.enumerated() {
            if idx > 0 {
                stream.append(contentsOf: [0xFF, UInt8(0xD0 + ((idx - 1) & 7))])
            }
            offsets.append(UInt32(stream.count))
            let parts = splitHeaderAndEntropy(jpeg)
            stream.append(parts.entropy)
        }
        stream.append(contentsOf: [0xFF, 0xD9])
        return (stream, offsets)
    }

    // MARK: - Synthetic Fixture Builders

    private func makeJPEG(width: Int, height: Int, r: UInt8, g: UInt8, b: UInt8) throws -> Data {
        var rgba = Data(count: width * height * 4)
        rgba.withUnsafeMutableBytes { ptr in
            guard let p = ptr.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            for i in 0..<(width * height) {
                p[i * 4] = r; p[i * 4 + 1] = g; p[i * 4 + 2] = b; p[i * 4 + 3] = 255
            }
        }
        let provider = CGDataProvider(data: rgba as CFData)!
        let cg = CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
            bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.noneSkipLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
        )!
        let out = NSMutableData()
        let dest = CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(dest, cg, [kCGImageDestinationLossyCompressionQuality: 0.98] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        return out as Data
    }

    private func compressZlib(_ input: Data) throws -> Data {
        var stream = z_stream()
        XCTAssertEqual(deflateInit_(&stream, Z_DEFAULT_COMPRESSION, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)), Z_OK)
        defer { deflateEnd(&stream) }
        let outCap = max(input.count + 128, 1024)
        var out = Data(count: outCap)
        let produced: Int = input.withUnsafeBytes { inRaw in
            out.withUnsafeMutableBytes { outRaw in
                stream.next_in = UnsafeMutablePointer(mutating: inRaw.baseAddress!.assumingMemoryBound(to: Bytef.self))
                stream.avail_in = uInt(input.count)
                stream.next_out = outRaw.baseAddress!.assumingMemoryBound(to: Bytef.self)
                stream.avail_out = uInt(outCap)
                let res = deflate(&stream, Z_FINISH)
                XCTAssertEqual(res, Z_STREAM_END)
                return Int(stream.total_out)
            }
        }
        return out.prefix(produced)
    }

    private func createSyntheticFluorescenceMRXS(named stem: String) throws -> URL {
        let mrxsURL = tempDir.appendingPathComponent("\(stem).mrxs")
        let dirURL = tempDir.appendingPathComponent(stem, isDirectory: true)
        try FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)
        try Data().write(to: mrxsURL)

        let slideID = "TESTFLUO00000001"
        let ini = """
        [GENERAL]
        SLIDE_ID = \(slideID)
        SLIDE_VERSION = 02.02
        SLIDE_TYPE = SLIDE_TYPE_FLUORESCENCE
        COMPRESSION = JPEG
        COMPRESSION_FACTOR = 95
        OBJECTIVE_MAGNIFICATION = 20
        VIMSLIDE_SLIDE_BITDEPTH = 8
        IMAGENUMBER_X = 2
        IMAGENUMBER_Y = 2

        [HIERARCHICAL]
        INDEXFILE = Index.dat
        HIER_COUNT = 3
        HIER_0_NAME = Slide zoom level
        HIER_0_COUNT = 2
        HIER_0_VAL_0 = ZoomLevel_0
        HIER_0_VAL_0_SECTION = LAYER_0_LEVEL_0_SECTION
        HIER_0_VAL_1 = ZoomLevel_1
        HIER_0_VAL_1_SECTION = LAYER_0_LEVEL_1_SECTION
        HIER_1_NAME = Slide mask level
        HIER_1_COUNT = 2
        HIER_2_NAME = Slide filter level
        HIER_2_COUNT = 5
        HIER_2_VAL_0_SECTION = LAYER_2_LEVEL_0_SECTION
        HIER_2_VAL_1_SECTION = LAYER_2_LEVEL_1_SECTION
        HIER_2_VAL_2_SECTION = LAYER_2_LEVEL_2_SECTION
        HIER_2_VAL_3_SECTION = LAYER_2_LEVEL_3_SECTION
        HIER_2_VAL_4_SECTION = LAYER_2_LEVEL_4_SECTION
        NONHIER_COUNT = 1
        NONHIER_0_NAME = Scan data layer
        NONHIER_0_COUNT = 2
        NONHIER_0_VAL_0 = ScanDataLayer_SlidePreview
        NONHIER_0_VAL_1 = ScanDataLayer_SlideBarcode

        [DATAFILE]
        FILE_COUNT = 1
        FILE_0 = Data0000.dat

        [LAYER_0_LEVEL_0_SECTION]
        DIGITIZER_WIDTH = 256
        DIGITIZER_HEIGHT = 256
        IMAGE_CONCAT_FACTOR = 0
        MICROMETER_PER_PIXEL_X = 0.325
        MICROMETER_PER_PIXEL_Y = 0.325
        IMAGE_FORMAT = JPEG
        IMAGE_FILL_COLOR_BGR = 0

        [LAYER_0_LEVEL_1_SECTION]
        DIGITIZER_WIDTH = 256
        DIGITIZER_HEIGHT = 256
        IMAGE_CONCAT_FACTOR = 1
        MICROMETER_PER_PIXEL_X = 0.650
        MICROMETER_PER_PIXEL_Y = 0.650
        IMAGE_FORMAT = JPEG
        IMAGE_FILL_COLOR_BGR = 0

        [LAYER_2_LEVEL_0_SECTION]
        FILTER_NAME = DAPI
        EXCITATION_WAVELENGTH = 377
        EMISSION_WAVELENGTH = 447
        COLOR_R = 40
        COLOR_G = 110
        COLOR_B = 255
        STORING_CHANNEL_NUMBER = 0
        DATA_IN_THIS_FILTER_LEVEL = FilterLevel_0

        [LAYER_2_LEVEL_1_SECTION]
        FILTER_NAME = MarkerA-520
        EXCITATION_WAVELENGTH = 480
        EMISSION_WAVELENGTH = 520
        COLOR_R = 25
        COLOR_G = 240
        COLOR_B = 60
        STORING_CHANNEL_NUMBER = 1
        DATA_IN_THIS_FILTER_LEVEL = FilterLevel_0

        [LAYER_2_LEVEL_2_SECTION]
        FILTER_NAME = MarkerB-620
        EXCITATION_WAVELENGTH = 590
        EMISSION_WAVELENGTH = 620
        COLOR_R = 255
        COLOR_G = 40
        COLOR_B = 230
        STORING_CHANNEL_NUMBER = 2
        DATA_IN_THIS_FILTER_LEVEL = FilterLevel_0

        [LAYER_2_LEVEL_3_SECTION]
        FILTER_NAME = MarkerC-690
        EXCITATION_WAVELENGTH = 650
        EMISSION_WAVELENGTH = 690
        COLOR_R = 255
        COLOR_G = 40
        COLOR_B = 45
        STORING_CHANNEL_NUMBER = 0
        DATA_IN_THIS_FILTER_LEVEL = FilterLevel_1

        [LAYER_2_LEVEL_4_SECTION]
        FILTER_NAME = MarkerD-480
        EXCITATION_WAVELENGTH = 435
        EMISSION_WAVELENGTH = 480
        COLOR_R = 10
        COLOR_G = 235
        COLOR_B = 250
        STORING_CHANNEL_NUMBER = 1
        DATA_IN_THIS_FILTER_LEVEL = FilterLevel_1
        """
        try ini.data(using: .utf8)!.write(to: dirURL.appendingPathComponent("Slidedat.ini"))

        // Build Data0000.dat
        let fl0Tile = try makeJPEG(width: 256, height: 256, r: 200, g: 140, b: 80)
        let fl1Tile = try makeJPEG(width: 256, height: 256, r: 220, g: 110, b: 0)
        let assocImg = try makeJPEG(width: 64, height: 64, r: 60, g: 180, b: 220)

        var dataBlob = Data(repeating: 0, count: 64) // dummy header padding
        let fl0Off = UInt32(dataBlob.count); dataBlob.append(fl0Tile)
        let fl1Off = UInt32(dataBlob.count); dataBlob.append(fl1Tile)
        let assocOff = UInt32(dataBlob.count); dataBlob.append(assocImg)
        try dataBlob.write(to: dirURL.appendingPathComponent("Data0000.dat"))

        // Build Index.dat (6 hier records: 0..1=FL0 zoom, 2..3=mask empty, 4..5=FL1 zoom; 2 nonhier records)
        let indexData = buildMRXSIndexDat(
            slideID: slideID,
            hierRecords: [
                [(0, fl0Off, UInt32(fl0Tile.count), 0), (1, fl0Off, UInt32(fl0Tile.count), 0), (2, fl0Off, UInt32(fl0Tile.count), 0), (3, fl0Off, UInt32(fl0Tile.count), 0)],
                [(0, fl0Off, UInt32(fl0Tile.count), 0)],
                [],
                [],
                [(0, fl1Off, UInt32(fl1Tile.count), 0), (1, fl1Off, UInt32(fl1Tile.count), 0), (2, fl1Off, UInt32(fl1Tile.count), 0), (3, fl1Off, UInt32(fl1Tile.count), 0)],
                [(0, fl1Off, UInt32(fl1Tile.count), 0)]
            ],
            nonHierRecords: [
                (assocOff, UInt32(assocImg.count), 0),
                (assocOff, UInt32(assocImg.count), 0)
            ]
        )
        try indexData.write(to: dirURL.appendingPathComponent("Index.dat"))
        return mrxsURL
    }

    private func createSyntheticBrightfieldMRXS(named stem: String) throws -> URL {
        let mrxsURL = tempDir.appendingPathComponent("\(stem).mrxs")
        let dirURL = tempDir.appendingPathComponent(stem, isDirectory: true)
        try FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)
        try Data().write(to: mrxsURL)

        let slideID = "TESTBF0000000001"
        let ini = """
        [GENERAL]
        SLIDE_ID = \(slideID)
        SLIDE_VERSION = 01.09
        SLIDE_TYPE = SLIDE_TYPE_BRIGHTFIELD
        OBJECTIVE_MAGNIFICATION = 40
        VIMSLIDE_SLIDE_BITDEPTH = 8
        IMAGENUMBER_X = 2
        IMAGENUMBER_Y = 2

        [HIERARCHICAL]
        INDEXFILE = Index.dat
        HIER_COUNT = 1
        HIER_0_NAME = Slide zoom level
        HIER_0_COUNT = 2
        HIER_0_VAL_0_SECTION = LAYER_0_LEVEL_0_SECTION
        HIER_0_VAL_1_SECTION = LAYER_0_LEVEL_1_SECTION
        NONHIER_COUNT = 0

        [DATAFILE]
        FILE_COUNT = 1
        FILE_0 = Data0000.dat

        [LAYER_0_LEVEL_0_SECTION]
        DIGITIZER_WIDTH = 256
        DIGITIZER_HEIGHT = 256
        IMAGE_CONCAT_FACTOR = 0
        MICROMETER_PER_PIXEL_X = 0.242
        MICROMETER_PER_PIXEL_Y = 0.242
        IMAGE_FILL_COLOR_BGR = 16777215

        [LAYER_0_LEVEL_1_SECTION]
        DIGITIZER_WIDTH = 256
        DIGITIZER_HEIGHT = 256
        IMAGE_CONCAT_FACTOR = 1
        MICROMETER_PER_PIXEL_X = 0.484
        MICROMETER_PER_PIXEL_Y = 0.484
        IMAGE_FILL_COLOR_BGR = 16777215
        """
        try ini.data(using: .utf8)!.write(to: dirURL.appendingPathComponent("Slidedat.ini"))

        let heTile = try makeJPEG(width: 256, height: 256, r: 210, g: 130, b: 180)
        var dataBlob = Data(repeating: 0, count: 64)
        let off = UInt32(dataBlob.count); dataBlob.append(heTile)
        try dataBlob.write(to: dirURL.appendingPathComponent("Data0000.dat"))

        let indexData = buildMRXSIndexDat(
            slideID: slideID,
            hierRecords: [
                [(0, off, UInt32(heTile.count), 0)],
                [(0, off, UInt32(heTile.count), 0)]
            ],
            nonHierRecords: []
        )
        try indexData.write(to: dirURL.appendingPathComponent("Index.dat"))
        return mrxsURL
    }

    private func buildMRXSIndexDat(
        slideID: String,
        hierRecords: [[(Int32, UInt32, UInt32, Int32)]],
        nonHierRecords: [(UInt32, UInt32, Int32)]
    ) -> Data {
        func appendU32(_ d: inout Data, _ v: UInt32) {
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { d.append(contentsOf: $0) }
        }
        func appendI32(_ d: inout Data, _ v: Int32) {
            appendU32(&d, UInt32(bitPattern: v))
        }

        var d = Data()
        d.append("01.02".data(using: .ascii)!)
        d.append(slideID.data(using: .ascii)!)
        let rootPos = d.count
        appendU32(&d, 0) // hier_root placeholder
        appendU32(&d, 0) // nonhier_root placeholder

        let hierRoot = UInt32(d.count)
        let hierTablePos = d.count
        for _ in 0..<hierRecords.count { appendU32(&d, 0) }

        let nonHierRoot = UInt32(d.count)
        let nonHierTablePos = d.count
        for _ in 0..<nonHierRecords.count { appendU32(&d, 0) }

        // Write hier list heads + pages
        var hierHeadPtrs: [UInt32] = []
        for recs in hierRecords {
            let headPtr = UInt32(d.count)
            hierHeadPtrs.append(headPtr)
            if recs.isEmpty {
                appendI32(&d, 0)
                appendU32(&d, 0)
            } else {
                let pagePtr = UInt32(d.count + 8)
                appendI32(&d, 0)
                appendU32(&d, pagePtr)
                appendU32(&d, UInt32(recs.count))
                appendU32(&d, 0) // next page = 0
                for (imgIdx, off, sz, fno) in recs {
                    appendI32(&d, imgIdx)
                    appendU32(&d, off)
                    appendU32(&d, sz)
                    appendI32(&d, fno)
                }
            }
        }

        // Write non-hier list heads + pages
        var nonHierHeadPtrs: [UInt32] = []
        for (off, sz, fno) in nonHierRecords {
            let headPtr = UInt32(d.count)
            nonHierHeadPtrs.append(headPtr)
            let pagePtr = UInt32(d.count + 8)
            appendI32(&d, 0)
            appendU32(&d, pagePtr)
            appendU32(&d, 1) // 1 entry
            appendU32(&d, 0) // next page = 0
            appendU32(&d, 0) // pad1
            appendU32(&d, 0) // pad2
            appendU32(&d, off)
            appendU32(&d, sz)
            appendI32(&d, fno)
        }

        // Patch pointers
        func patchU32(_ pos: Int, _ val: UInt32) {
            var le = val.littleEndian
            withUnsafeBytes(of: &le) { bytes in
                d.replaceSubrange(pos..<(pos + 4), with: bytes)
            }
        }
        patchU32(rootPos, hierRoot)
        patchU32(rootPos + 4, nonHierRoot)
        for (i, ptr) in hierHeadPtrs.enumerated() { patchU32(hierTablePos + i * 4, ptr) }
        for (i, ptr) in nonHierHeadPtrs.enumerated() { patchU32(nonHierTablePos + i * 4, ptr) }
        return d
    }

    // Minimal Classic TIFF writer for SVS and NDPI synthetic fixtures
    private func createSyntheticSVS(named name: String) throws -> URL {
        let url = tempDir.appendingPathComponent(name)
        let tile = try makeJPEG(width: 256, height: 256, r: 180, g: 90, b: 160)
        let thumb = try makeJPEG(width: 64, height: 64, r: 180, g: 90, b: 160)

        var w = SimpleClassicTIFFBuilder()
        // IFD 0: 512x512 tiled Aperio level 0
        w.addTiledJPEGIFD(
            width: 512, height: 512, tileWidth: 256, tileHeight: 256,
            tiles: [tile, tile, tile, tile],
            description: "Aperio Image Library v12.0\r\n512x512 [0,0,256,256] |AppMag = 40|MPP = 0.2525"
        )
        // IFD 1: stripped thumbnail
        w.addStrippedJPEGIFD(width: 64, height: 64, strip: thumb, description: "Aperio Thumbnail")
        // IFD 2: 256x256 tiled pyramid level 1
        w.addTiledJPEGIFD(width: 256, height: 256, tileWidth: 256, tileHeight: 256, tiles: [tile], description: "Aperio Level 1")
        // IFD 3: label
        w.addStrippedJPEGIFD(width: 64, height: 64, strip: thumb, description: "Aperio Label 64x64")

        try w.finalize().write(to: url)
        return url
    }

    private func createSyntheticNDPI(named name: String) throws -> URL {
        let url = tempDir.appendingPathComponent(name)
        let img = try makeJPEG(width: 256, height: 256, r: 200, g: 120, b: 150)
        let macro = try makeJPEG(width: 64, height: 64, r: 240, g: 240, b: 240)

        var w = SimpleClassicTIFFBuilder()
        // 44052 px/cm -> 10000 / 44052 = 0.2270 µm/px
        w.addStrippedJPEGIFD(width: 256, height: 256, strip: img, description: nil, xResCm: 44052, sourceLens: 40.0)
        w.addStrippedJPEGIFD(width: 64, height: 64, strip: macro, description: nil, xResCm: 500, sourceLens: -1.0)
        try w.finalize().write(to: url)
        return url
    }

    private func createSynthetic16BitOMETIFF(named name: String) throws -> URL {
        let url = tempDir.appendingPathComponent(name)
        let omeXML = """
        <?xml version="1.0" encoding="UTF-8"?>
        <OME xmlns="http://www.openmicroscopy.org/Schemas/OME/2016-06">
          <Image ID="Image:0" Name="Multiplex">
            <Pixels ID="Pixels:0" DimensionOrder="XYCZT" Type="uint16" SizeX="256" SizeY="256" SizeC="3" SizeZ="1" SizeT="1" PhysicalSizeX="0.5" PhysicalSizeXUnit="µm" PhysicalSizeY="0.5" PhysicalSizeYUnit="µm">
              <Channel ID="Channel:0:0" Name="DAPI" Color="65535" ExcitationWavelength="377" EmissionWavelength="447"/>
              <Channel ID="Channel:0:1" Name="CK-520" Color="16711935" ExcitationWavelength="480" EmissionWavelength="520"/>
              <Channel ID="Channel:0:2" Name="CD8-690" Color="-16776961" ExcitationWavelength="650" EmissionWavelength="690"/>
            </Pixels>
          </Image>
        </OME>
        """

        func make16BitDeflatePred2Tile(size: Int, value: UInt16) throws -> Data {
            var raw = Data(count: size * size * 2)
            raw.withUnsafeMutableBytes { ptr in
                let p = ptr.baseAddress!.assumingMemoryBound(to: UInt16.self)
                for y in 0..<size {
                    let rowBase = y * size
                    // Horizontal differencing predictor: first pixel = value, subsequent deltas = 0!
                    p[rowBase] = value.littleEndian
                    for x in 1..<size {
                        p[rowBase + x] = 0
                    }
                }
            }
            return try compressZlib(raw)
        }

        let vals: [UInt16] = [40000, 28000, 55000]
        var builder = SimpleBigTIFFBuilder()
        for (idx, val) in vals.enumerated() {
            let fullTile = try make16BitDeflatePred2Tile(size: 256, value: val)
            let halfTile = try make16BitDeflatePred2Tile(size: 128, value: val)
            builder.addChannelWithSubIFD(
                fullWidth: 256, fullTile: fullTile,
                subWidth: 128, subTile: halfTile,
                description: idx == 0 ? omeXML : nil
            )
        }
        try builder.finalize().write(to: url)
        return url
    }

    // MARK: - 19. Capture Geometry, Fixed Pixel/Micron Consistency, Handles, Parsing & Sequential Naming

    func testSelectionFocusCentersAndRespectsZoomLimits() throws {
        let rect = CGRect(x: 100, y: 300, width: 200, height: 50)
        let canvas = CGSize(width: 400, height: 600)
        let fit = try XCTUnwrap(SlideCaptureGeometry.focusViewport(for: rect, canvas: canvas, bounds: (0.1, 10)))
        XCTAssertEqual(fit.centerX, 200)
        XCTAssertEqual(fit.centerY, 325)
        XCTAssertEqual(fit.scale, 1.6, accuracy: 0.00001)
        XCTAssertEqual(SlideCaptureGeometry.focusViewport(for: rect, canvas: canvas, bounds: (0.1, 1))?.scale, 1)
        XCTAssertEqual(SlideCaptureGeometry.focusViewport(for: rect, canvas: canvas, bounds: (2, 4))?.scale, 2)
        XCTAssertNil(SlideCaptureGeometry.focusViewport(for: .zero, canvas: canvas, bounds: (1, 4)))
        XCTAssertNil(SlideCaptureGeometry.focusViewport(for: rect, canvas: .zero, bounds: (1, 4)))
        XCTAssertNil(SlideCaptureGeometry.focusViewport(for: rect, canvas: canvas, bounds: (4, 1)))
    }

    func testMovingCaptureFrameNeverResizesAtEdgesOrAfterRotation() {
        let original = CGRect(x: 10, y: 45, width: 240, height: 110)
        let moved = SlideCaptureGeometry.movedFrame(original, translation: CGSize(width: -400, height: 700),
                                                    canvas: CGSize(width: 300, height: 400))
        XCTAssertEqual(moved, CGRect(x: 0, y: 290, width: 240, height: 110))
        let rotated = SlideCaptureGeometry.movedFrame(moved, translation: CGSize(width: -100, height: -50),
                                                      canvas: CGSize(width: 200, height: 500))
        XCTAssertEqual(rotated, CGRect(x: -40, y: 240, width: 240, height: 110))
    }

    func testMobilePixelLimitsApplyBeforeLockAndDuringDimensionEditing() throws {
        XCTAssertNil(SlideCaptureGeometry.parseDimensionInput("6000", unit: .pixels, clamp: false, maxEdge: 4096))
        XCTAssertEqual(SlideCaptureGeometry.parseDimensionInput("6000", unit: .pixels, maxEdge: 4096), 4096)
        XCTAssertEqual(SlideCaptureGeometry.parseDimensionInput("6000", unit: .pixels, clamp: false), 6000)
        XCTAssertEqual(SlideCaptureGeometry.parseDimensionInput("6000", unit: .microns, clamp: false, maxEdge: 4096), 6000)
        let region = CGRect(x: 2000, y: 1000, width: 6000, height: 3000)
        let plan = try XCTUnwrap(SlideCaptureGeometry.planLockFreeRegionToFixedPixels(
            rectL0: region, currentCenterL0: CGPoint(x: 5000, y: 2500), currentViewportScale: 0.05,
            scaleBounds: (0.002, 8), slideBaseSize: CGSize(width: 10000, height: 5000),
            canvasPointSize: CGSize(width: 390, height: 650), backingScaleFactor: 3, maxEdge: 4096))
        XCTAssertLessThanOrEqual(plan.widthPx, 4096)
        XCTAssertLessThanOrEqual(plan.heightPx, 4096)
        XCTAssertTrue(plan.finalLevel0Rect.insetBy(dx: -0.001, dy: -0.001).contains(region))
    }

    func testCaptureGeometryFixedPixelViewfinderAndMicronTissueConsistency() {
        let canvas = CGSize(width: 1000, height: 700)
        // 40x slide zoomed to 20x display magnification -> physicalPixelsPerLevel0 = 0.5
        // On 2x Retina: viewport.scale = 0.25 -> visible L0 = 4000 x 2800
        let visL0Retina = CGRect(x: 1000, y: 2000, width: 4000, height: 2800)
        let retinaLayout = SlideCaptureGeometry.fixedPixelViewfinderLayout(
            widthPx: 1024,
            heightPx: 768,
            centerOffsetPoints: .zero,
            canvasPointSize: canvas,
            backingScaleFactor: 2.0,
            visibleLevel0Rect: visL0Retina,
            viewportScale: 0.25
        )
        XCTAssertEqual(retinaLayout.outputWidth, 1024)
        XCTAssertEqual(retinaLayout.outputHeight, 768)
        XCTAssertEqual(retinaLayout.displayFitRatio, 1.0, accuracy: 1e-6)
        XCTAssertEqual(retinaLayout.viewRect.width, 512.0, accuracy: 1e-6)
        XCTAssertEqual(retinaLayout.viewRect.height, 384.0, accuracy: 1e-6)
        XCTAssertEqual(retinaLayout.level0Rect.width, 2048.0, accuracy: 1e-6)
        XCTAssertEqual(retinaLayout.level0Rect.height, 1536.0, accuracy: 1e-6)

        // Same 20x magnification on 1x non-Retina monitor: viewport.scale = 0.5 -> L0 tissue span MUST match identically!
        let visL0NonRetina = CGRect(x: 1000, y: 2000, width: 2400, height: 1800)
        let nonRetinaLayout = SlideCaptureGeometry.fixedPixelViewfinderLayout(
            widthPx: 1024,
            heightPx: 768,
            centerOffsetPoints: .zero,
            canvasPointSize: CGSize(width: 1200, height: 900),
            backingScaleFactor: 1.0,
            visibleLevel0Rect: visL0NonRetina,
            viewportScale: 0.5
        )
        XCTAssertEqual(nonRetinaLayout.displayFitRatio, 1.0, accuracy: 1e-6)
        XCTAssertEqual(nonRetinaLayout.level0Rect.width, retinaLayout.level0Rect.width, accuracy: 1e-6)
        XCTAssertEqual(nonRetinaLayout.level0Rect.height, retinaLayout.level0Rect.height, accuracy: 1e-6)

        // Oversized pixel request (3000 x 2000 px) inside 1000 x 700 pt canvas auto-fits preserving exact 3:2 aspect ratio
        let oversized = SlideCaptureGeometry.fixedPixelViewfinderLayout(
            widthPx: 3000,
            heightPx: 2000,
            centerOffsetPoints: CGSize(width: 5000, height: -5000),
            canvasPointSize: canvas,
            backingScaleFactor: 2.0,
            visibleLevel0Rect: visL0Retina,
            viewportScale: 0.25
        )
        XCTAssertEqual(oversized.outputWidth, 3000)
        XCTAssertEqual(oversized.outputHeight, 2000)
        XCTAssertLessThan(oversized.displayFitRatio, 1.0)
        XCTAssertLessThanOrEqual(oversized.viewRect.width, canvas.width * 0.86 + 0.01)
        XCTAssertLessThanOrEqual(oversized.viewRect.height, canvas.height * 0.86 + 0.01)
        XCTAssertEqual(oversized.viewRect.width / oversized.viewRect.height, 1.5, accuracy: 1e-5)
        XCTAssertGreaterThanOrEqual(oversized.viewRect.minX, -0.01)
        XCTAssertGreaterThanOrEqual(oversized.viewRect.minY, -0.01)
        XCTAssertLessThanOrEqual(oversized.viewRect.maxX, canvas.width + 0.01)
        XCTAssertLessThanOrEqual(oversized.viewRect.maxY, canvas.height + 0.01)

        // Physical micron mode: exact tissue footprint & zoom-independent cross-scanner output
        let umRect = SlideCaptureGeometry.fixedMicronsLevel0Rect(
            widthMicrons: 500.0,
            heightMicrons: 400.0,
            centerL0: CGPoint(x: 5000, y: 6000),
            micronsPerPixelX: 0.25,
            micronsPerPixelY: 0.25
        )
        XCTAssertEqual(umRect.width, 2000.0, accuracy: 1e-6)
        XCTAssertEqual(umRect.height, 1600.0, accuracy: 1e-6)
        XCTAssertEqual(umRect.midX, 5000.0, accuracy: 1e-6)
        XCTAssertEqual(umRect.midY, 6000.0, accuracy: 1e-6)

        let nativeDims = SlideCaptureGeometry.micronsOutputDimensions(
            widthMicrons: 500,
            heightMicrons: 400,
            micronsPerPixelX: 0.25,
            preset: .native1to1
        )
        XCTAssertEqual(nativeDims.width, 2000)
        XCTAssertEqual(nativeDims.height, 1600)

        // Cross-scanner consistency: 0.25 µm/px vs 0.325 µm/px produce identical pixels with .longEdge2048
        let scannerA = SlideCaptureGeometry.micronsOutputDimensions(
            widthMicrons: 400,
            heightMicrons: 300,
            micronsPerPixelX: 0.25,
            preset: .longEdge2048
        )
        let scannerB = SlideCaptureGeometry.micronsOutputDimensions(
            widthMicrons: 400,
            heightMicrons: 300,
            micronsPerPixelX: 0.325,
            preset: .longEdge2048
        )
        XCTAssertEqual(scannerA.width, 2048)
        XCTAssertEqual(scannerA.height, 1536)
        XCTAssertEqual(scannerA.width, scannerB.width)
        XCTAssertEqual(scannerA.height, scannerB.height)
    }

    func testCaptureHandlesResizingChineseIMEInputAndSequentialNaming() throws {
        let box = CGRect(x: 100, y: 100, width: 200, height: 100)
        XCTAssertEqual(SlideCaptureGeometry.hitTestHandle(pointInView: CGPoint(x: 100, y: 100), boxInView: box, resizable: true), .topLeft)
        XCTAssertEqual(SlideCaptureGeometry.hitTestHandle(pointInView: CGPoint(x: 300, y: 200), boxInView: box, resizable: true), .bottomRight)
        XCTAssertEqual(SlideCaptureGeometry.hitTestHandle(pointInView: CGPoint(x: 200, y: 100), boxInView: box, resizable: true), .top)
        XCTAssertEqual(SlideCaptureGeometry.hitTestHandle(pointInView: CGPoint(x: 200, y: 150), boxInView: box, resizable: true), .inside)
        XCTAssertNil(SlideCaptureGeometry.hitTestHandle(pointInView: CGPoint(x: 20, y: 20), boxInView: box, resizable: true))
        // Non-resizable fixed box returns .inside even on corners
        XCTAssertEqual(SlideCaptureGeometry.hitTestHandle(pointInView: CGPoint(x: 100, y: 100), boxInView: box, resizable: false), .inside)

        // Aspect-locked corner resize preserves 2:1 ratio
        let resized = SlideCaptureGeometry.resizedRect(
            initialRect: box,
            handle: .bottomRight,
            currentPoint: CGPoint(x: 400, y: 210),
            lockAspect: true,
            minEdge: 10
        )
        XCTAssertEqual(resized.width / resized.height, 2.0, accuracy: 1e-5)
        XCTAssertEqual(resized.minX, 100.0, accuracy: 1e-5)
        XCTAssertEqual(resized.minY, 100.0, accuracy: 1e-5)

        // Full-width Chinese IME dimension input parsing & mm -> µm conversion
        XCTAssertEqual(SlideCaptureGeometry.parseDimensionInput("１０２４px", unit: .pixels), 1024)
        XCTAssertEqual(SlideCaptureGeometry.parseDimensionInput("500像素", unit: .pixels), 500)
        XCTAssertEqual(SlideCaptureGeometry.parseDimensionInput("10", unit: .pixels), 32)
        XCTAssertEqual(SlideCaptureGeometry.parseDimensionInput("99999", unit: .pixels), 8192)
        XCTAssertEqual(SlideCaptureGeometry.parseDimensionInput("２５０。５µm", unit: .microns) ?? 0, 250.5, accuracy: 1e-5)
        XCTAssertEqual(SlideCaptureGeometry.parseDimensionInput("0.5mm", unit: .microns) ?? 0, 500.0, accuracy: 1e-5)
        XCTAssertNil(SlideCaptureGeometry.parseDimensionInput("abc", unit: .pixels))

        // Sequential non-overwriting file naming & stem sanitization
        let outDir = tempDir.appendingPathComponent("ConsistentCaptures", isDirectory: true)
        try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

        let url1 = SlideCaptureGeometry.nextSequentialFileURL(
            in: outDir,
            stem: "HER2/Case:01",
            descriptor: "1024x1024px",
            fileExtension: "png"
        )
        XCTAssertEqual(url1.lastPathComponent, "HER2_Case_01_1024x1024px_001.png")
        try Data([1, 2, 3]).write(to: url1)

        let url2 = SlideCaptureGeometry.nextSequentialFileURL(
            in: outDir,
            stem: "HER2/Case:01",
            descriptor: "1024x1024px",
            fileExtension: "png"
        )
        XCTAssertEqual(url2.lastPathComponent, "HER2_Case_01_1024x1024px_002.png")
        try Data([4, 5, 6]).write(to: outDir.appendingPathComponent("HER2_Case_01_1024x1024px_007.png"))

        let urlNext = SlideCaptureGeometry.nextSequentialFileURL(
            in: outDir,
            stem: "HER2/Case:01",
            descriptor: "1024x1024px",
            fileExtension: "png"
        )
        XCTAssertEqual(urlNext.lastPathComponent, "HER2_Case_01_1024x1024px_008.png")
    }

    func testCroppedRegionRenderEncodingAndSmallCropScaleBarSafety() async throws {
        let slideURL = try createSyntheticSVS(named: "Crop_Capture_Test.svs")
        let reader = try OpenLoupeLoader.open(url: slideURL)
        let settings = ChannelDisplaySetting.defaultSettings(for: reader.metadata.channels)

        // Render an exact cropped region (160 x 120 px) with scale bar enabled (small-crop overflow guard)
        let cg = try await SlideCompositor.renderRegion(
            reader: reader,
            rectInLevel0: CGRect(x: 64, y: 64, width: 160, height: 120),
            outputSize: CGSize(width: 160, height: 120),
            channelSettings: settings,
            includeScaleBar: true
        )
        let image = try XCTUnwrap(cg)
        XCTAssertEqual(image.width, 160)
        XCTAssertEqual(image.height, 120)

        // Verify lossless PNG and TIFF in-memory encoding (used by Clipboard copy)
        let pngData = try SlideCompositor.encodeImageData(image, asTIFF: false)
        let tiffData = try SlideCompositor.encodeImageData(image, asTIFF: true)
        XCTAssertEqual(Array(pngData.prefix(8)), [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        XCTAssertGreaterThan(tiffData.count, 100)

        let pngSource = try XCTUnwrap(CGImageSourceCreateWithData(pngData as CFData, nil))
        let decodedPNG = try XCTUnwrap(CGImageSourceCreateImageAtIndex(pngSource, 0, nil))
        XCTAssertEqual(decodedPNG.width, 160)
        XCTAssertEqual(decodedPNG.height, 120)
    }

    // MARK: - 20. Live In-App Bilingual Language Switching & Persistence

    func testAppLanguagePersistenceAppleLanguagesSyncAndBundleLookup() throws {
        let suiteName = "OpenLoupeLocalizationTest-\(UUID().uuidString)"
        let testDefaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let originalLang = OpenLoupeLocalization.currentLanguage
        defer {
            testDefaults.removePersistentDomain(forName: suiteName)
            _ = OpenLoupeLocalization.reload(from: .standard)
            if OpenLoupeLocalization.currentLanguage != originalLang {
                OpenLoupeLocalization.setLanguage(originalLang, defaults: testDefaults)
                _ = OpenLoupeLocalization.reload(from: .standard)
            }
        }

        // 1. Persists preference and syncs AppleLanguages cleanly while preserving region formatting
        OpenLoupeLocalization.setLanguage(.zhHans, defaults: testDefaults)
        XCTAssertEqual(OpenLoupeLocalization.currentLanguage, .zhHans)
        XCTAssertEqual(testDefaults.string(forKey: OpenLoupeLocalization.preferenceDefaultsKey), "zh-Hans")
        XCTAssertEqual(testDefaults.stringArray(forKey: "AppleLanguages"), ["zh-Hans"])
        let zhLocale = OpenLoupeLocalization.effectiveLocale(regionIdentifier: "CN")
        XCTAssertEqual(zhLocale.language.languageCode?.identifier, "zh")
        XCTAssertEqual(zhLocale.language.script?.identifier, "Hans")
        XCTAssertEqual(zhLocale.region?.identifier, "CN")
        XCTAssertEqual(OpenLoupeLocalization.effectiveLocale(regionIdentifier: nil).identifier, "zh-Hans")

        OpenLoupeLocalization.setLanguage(.english, defaults: testDefaults)
        XCTAssertEqual(OpenLoupeLocalization.currentLanguage, .english)
        XCTAssertEqual(testDefaults.stringArray(forKey: "AppleLanguages"), ["en"])
        let enLocale = OpenLoupeLocalization.effectiveLocale(regionIdentifier: "CN")
        XCTAssertEqual(enLocale.language.languageCode?.identifier, "en")
        XCTAssertEqual(enLocale.region?.identifier, "CN")
        XCTAssertEqual(OpenLoupeLocalization.effectiveLocale(regionIdentifier: nil).identifier, "en")

        OpenLoupeLocalization.setLanguage(.system, defaults: testDefaults)
        XCTAssertEqual(OpenLoupeLocalization.currentLanguage, .system)
        XCTAssertNil(testDefaults.persistentDomain(forName: suiteName)?["AppleLanguages"])
        XCTAssertEqual(OpenLoupeLocalization.reload(from: testDefaults), .system)

        // 2. Build a minimal synthetic .bundle with en.lproj & zh-Hans.lproj and verify live switching
        //    including returning to `.system` after a launch-time override (independent of Bundle.main cache).
        let fakeBundleURL = tempDir.appendingPathComponent("TestLoc.bundle", isDirectory: true)
        let enDir = fakeBundleURL.appendingPathComponent("en.lproj", isDirectory: true)
        let zhDir = fakeBundleURL.appendingPathComponent("zh-Hans.lproj", isDirectory: true)
        try FileManager.default.createDirectory(at: enDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: zhDir, withIntermediateDirectories: true)
        try "\"Open Slide…\" = \"Open Slide…\";\n\"Saved %@\" = \"Saved %@\";\n".write(
            to: enDir.appendingPathComponent("Localizable.strings"),
            atomically: true,
            encoding: .utf8
        )
        try "\"Open Slide…\" = \"打开切片…\";\n\"Saved %@\" = \"已保存 %@\";\n".write(
            to: zhDir.appendingPathComponent("Localizable.strings"),
            atomically: true,
            encoding: .utf8
        )
        let fakeBundle = try XCTUnwrap(Bundle(url: fakeBundleURL))

        XCTAssertEqual(OpenLoupeLocalization.string("Open Slide…", bundle: fakeBundle, language: .english), "Open Slide…")
        XCTAssertEqual(OpenLoupeLocalization.string("Open Slide…", bundle: fakeBundle, language: .zhHans), "打开切片…")
        XCTAssertEqual(OpenLoupeLocalization.format("Saved %@", "A.png", bundle: fakeBundle, language: .english), "Saved A.png")
        XCTAssertEqual(OpenLoupeLocalization.format("Saved %@", "A.png", bundle: fakeBundle, language: .zhHans), "已保存 A.png")

        // Verify `.system` resolves strictly from explicit system preference languages rather than stale bundle cache
        XCTAssertEqual(
            OpenLoupeLocalization.resolvedLocalization(in: fakeBundle, for: .system, systemLanguages: ["zh-Hans-CN", "en-US"]),
            "zh-Hans"
        )
        XCTAssertEqual(
            OpenLoupeLocalization.string("Open Slide…", bundle: fakeBundle, language: .system, systemLanguages: ["zh-Hans-CN"]),
            "打开切片…"
        )
        XCTAssertEqual(
            OpenLoupeLocalization.effectiveLocale(for: .system, in: fakeBundle, systemLanguages: ["zh-Hans-CN"], regionIdentifier: "CN").language.languageCode?.identifier,
            "zh"
        )
        XCTAssertEqual(
            OpenLoupeLocalization.resolvedLocalization(in: fakeBundle, for: .system, systemLanguages: ["en-US", "zh-Hans-CN"]),
            "en"
        )
        XCTAssertEqual(
            OpenLoupeLocalization.string("Open Slide…", bundle: fakeBundle, language: .system, systemLanguages: ["en-US"]),
            "Open Slide…"
        )
        XCTAssertEqual(
            OpenLoupeLocalization.effectiveLocale(for: .system, in: fakeBundle, systemLanguages: ["en-US"], regionIdentifier: "US").language.languageCode?.identifier,
            "en"
        )
    }

    // MARK: - 21. Dual-Model Audit Regressions (Capture Input, Atomic Naming, Security & Parser Hardening)

    func testCaptureDimensionInputSafetyDisambiguationAndConcurrentAtomicReservation() async throws {
        // 1. Huge numbers never trap Int conversion (both clamped and live-typed unclamped modes)
        XCTAssertEqual(SlideCaptureGeometry.parseDimensionInput("1e20", unit: .pixels, clamp: true), 8192)
        XCTAssertNil(SlideCaptureGeometry.parseDimensionInput("1e20", unit: .pixels, clamp: false))
        XCTAssertEqual(SlideCaptureGeometry.parseDimensionInput("999999999999999999999", unit: .pixels, clamp: true), 8192)
        XCTAssertNil(SlideCaptureGeometry.parseDimensionInput("999999999999999999999", unit: .pixels, clamp: false))
        XCTAssertFalse(SlideCaptureGeometry.formatMicrons(1e30).isEmpty)

        // 2. Reject mismatched unit suffixes instead of silently dropping them
        XCTAssertNil(SlideCaptureGeometry.parseDimensionInput("500px", unit: .microns))
        XCTAssertNil(SlideCaptureGeometry.parseDimensionInput("500像素", unit: .microns))
        XCTAssertNil(SlideCaptureGeometry.parseDimensionInput("2mm", unit: .pixels))
        XCTAssertNil(SlideCaptureGeometry.parseDimensionInput("2毫米", unit: .pixels))
        XCTAssertNil(SlideCaptureGeometry.parseDimensionInput("500µm", unit: .pixels))
        XCTAssertNil(SlideCaptureGeometry.parseDimensionInput("500um", unit: .pixels))
        XCTAssertNil(SlideCaptureGeometry.parseDimensionInput("500微米", unit: .pixels))

        // 3. Standard thousands grouping works; ambiguous comma strings are rejected
        XCTAssertEqual(SlideCaptureGeometry.parseDimensionInput("1,024", unit: .pixels), 1024)
        XCTAssertEqual(SlideCaptureGeometry.parseDimensionInput("2,048px", unit: .pixels), 2048)
        XCTAssertEqual(SlideCaptureGeometry.parseDimensionInput("1,024.5µm", unit: .microns) ?? 0, 1024.5, accuracy: 1e-5)
        XCTAssertNil(SlideCaptureGeometry.parseDimensionInput("1,5", unit: .pixels))
        XCTAssertNil(SlideCaptureGeometry.parseDimensionInput("10,20", unit: .microns))

        // 4. Concurrent atomic sequential file reservation never hands out duplicate paths
        let outDir = tempDir.appendingPathComponent("AtomicCaptureOut", isDirectory: true)
        try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
        let reserved: [URL] = try await withThrowingTaskGroup(of: URL.self) { group in
            for _ in 0..<16 {
                group.addTask {
                    try SlideCaptureGeometry.reserveUniqueSequentialFileURL(
                        in: outDir,
                        stem: "SlideA",
                        descriptor: "1024x1024px",
                        fileExtension: "png"
                    )
                }
            }
            var urls: [URL] = []
            for try await u in group {
                urls.append(u)
            }
            return urls
        }
        XCTAssertEqual(reserved.count, 16)
        XCTAssertEqual(Set(reserved.map(\.lastPathComponent)).count, 16)
    }

    func testParserHardeningBigTIFFOverflowSVSMissingCountsMRXSMetadataTraversalAndSubIFDDepth() async throws {
        // 1. BigTIFF with ImageWidth > Int.max throws corruptMetadata instead of trapping
        do {
            var data = Data()
            func appendU16(_ v: UInt16) { var le = v.littleEndian; withUnsafeBytes(of: &le) { data.append(contentsOf: $0) } }
            func appendU64(_ v: UInt64) { var le = v.littleEndian; withUnsafeBytes(of: &le) { data.append(contentsOf: $0) } }
            data.append(contentsOf: [0x49, 0x49]) // II
            appendU16(43) // BigTIFF
            appendU16(8)
            appendU16(0)
            appendU64(16) // first IFD at offset 16
            appendU64(1) // 1 entry
            appendU16(256) // ImageWidth
            appendU16(16) // LONG8
            appendU64(1)
            appendU64(UInt64(Int.max) + 100) // overflows Int
            appendU64(0) // next IFD = 0
            let badBigTiff = tempDir.appendingPathComponent("overflow_width.btf")
            try data.write(to: badBigTiff)
            XCTAssertThrowsError(try TIFFPyramidReader(url: badBigTiff))
        }

        // 2. SVS single-strip JPEG thumbnail missing StripByteCounts never crashes on index [0]
        do {
            let jpeg = try makeJPEG(width: 64, height: 64, r: 220, g: 180, b: 200)
            var data = Data()
            func appendU16(_ v: UInt16) { var le = v.littleEndian; withUnsafeBytes(of: &le) { data.append(contentsOf: $0) } }
            func appendU32(_ v: UInt32) { var le = v.littleEndian; withUnsafeBytes(of: &le) { data.append(contentsOf: $0) } }
            // Header
            data.append(contentsOf: [0x49, 0x49])
            appendU16(42)
            let ifd0Offset: UInt32 = 8
            appendU32(ifd0Offset)

            // Build 2 IFDs: IFD0 tiled SVS main image, IFD1 stripped JPEG thumbnail WITHOUT tag 279 (StripByteCounts)
            let ifd0ByteLen = 2 + 9 * 12 + 4
            let ifd1ByteLen = 2 + 6 * 12 + 4
            let ifd1Offset = UInt32(8 + ifd0ByteLen)
            let tileOffset = 8 + ifd0ByteLen + ifd1ByteLen
            let descBytes = Array("Aperio Image Library v12\0".utf8)
            let descOffset = tileOffset + jpeg.count

            // IFD0 (9 entries)
            appendU16(9)
            func writeEntry(_ tag: UInt16, _ type: UInt16, _ count: UInt32, _ val: UInt32) {
                appendU16(tag); appendU16(type); appendU32(count); appendU32(val)
            }
            writeEntry(256, 4, 1, 64) // width
            writeEntry(257, 4, 1, 64) // height
            writeEntry(258, 3, 1, 8) // bps
            writeEntry(259, 3, 1, 7) // JPEG
            writeEntry(270, 2, UInt32(descBytes.count), UInt32(descOffset))
            writeEntry(277, 3, 1, 3) // spp
            writeEntry(322, 4, 1, 64) // tileW
            writeEntry(323, 4, 1, 64) // tileH
            writeEntry(324, 4, 1, UInt32(tileOffset)) // tileOffsets
            appendU32(ifd1Offset)

            // IFD1 (6 entries): stripped JPEG, has StripOffsets (273) but intentionally omits StripByteCounts (279)
            appendU16(6)
            writeEntry(256, 4, 1, 64)
            writeEntry(257, 4, 1, 64)
            writeEntry(258, 3, 1, 8)
            writeEntry(259, 3, 1, 7)
            writeEntry(273, 4, 1, UInt32(tileOffset)) // StripOffsets
            writeEntry(277, 3, 1, 3)
            appendU32(0) // end of chain

            data.append(jpeg)
            data.append(contentsOf: descBytes)

            let svsURL = tempDir.appendingPathComponent("missing_strip_counts.svs")
            try data.write(to: svsURL)
            let reader = try TIFFPyramidReader(url: svsURL)
            // Must not trap with index-out-of-range; returns nil or throws cleanly
            _ = try? await reader.readAssociatedImage(.thumbnail)
        }

        // 3. Deeply nested SubIFDs (> 16 levels) throw corruptMetadata instead of overflowing the call stack
        do {
            var data = Data()
            func appendU16(_ v: UInt16) { var le = v.littleEndian; withUnsafeBytes(of: &le) { data.append(contentsOf: $0) } }
            func appendU32(_ v: UInt32) { var le = v.littleEndian; withUnsafeBytes(of: &le) { data.append(contentsOf: $0) } }
            data.append(contentsOf: [0x49, 0x49])
            appendU16(42)
            appendU32(8)
            let depthCount = 20
            let ifdSize: UInt32 = 2 + 3 * 12 + 4 // 42 bytes each
            for level in 0..<depthCount {
                let nextSubOffset: UInt32 = (level + 1 < depthCount) ? (8 + UInt32(level + 1) * ifdSize) : 0
                appendU16(nextSubOffset > 0 ? 3 : 2)
                appendU16(256); appendU16(4); appendU32(1); appendU32(64)
                appendU16(257); appendU16(4); appendU32(1); appendU32(64)
                if nextSubOffset > 0 {
                    appendU16(330); appendU16(4); appendU32(1); appendU32(nextSubOffset)
                }
                appendU32(0)
            }
            let deepURL = tempDir.appendingPathComponent("deep_subifd.tif")
            try data.write(to: deepURL)
            XCTAssertThrowsError(try TIFFPyramidReader(url: deepURL))
        }

        // 4. MRXS negative HIER_COUNT, missing FILE_1 index hole, and path traversal are rejected cleanly
        func makeMRXSDir(name: String, iniContent: String) throws -> URL {
            let dir = tempDir.appendingPathComponent(name, isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try iniContent.write(to: dir.appendingPathComponent("Slidedat.ini"), atomically: true, encoding: .utf8)
            try Data("01.02TESTID".utf8).write(to: dir.appendingPathComponent("Index.dat"))
            try Data([0x00]).write(to: dir.appendingPathComponent("Data0000.dat"))
            try Data([0x00]).write(to: dir.appendingPathComponent("Data0002.dat"))
            return dir
        }

        let negHierDir = try makeMRXSDir(name: "MRXS_NegHier", iniContent: """
        [GENERAL]
        SLIDE_ID=TESTID
        IMAGENUMBER_X=4
        IMAGENUMBER_Y=4
        OBJECTIVE_MAGNIFICATION=1e300
        [HIERARCHICAL]
        HIER_COUNT=-1
        INDEXFILE=Index.dat
        [DATAFILE]
        FILE_COUNT=1
        FILE_0=Data0000.dat
        """)
        XCTAssertThrowsError(try MRXSReader(url: negHierDir))

        let holeFileDir = try makeMRXSDir(name: "MRXS_FileHole", iniContent: """
        [GENERAL]
        SLIDE_ID=TESTID
        IMAGENUMBER_X=4
        IMAGENUMBER_Y=4
        [HIERARCHICAL]
        HIER_COUNT=1
        HIER_0_NAME=Slide zoom level
        HIER_0_COUNT=1
        HIER_0_VAL_0=ZoomLevel_0
        INDEXFILE=Index.dat
        [DATAFILE]
        FILE_COUNT=3
        FILE_0=Data0000.dat
        FILE_2=Data0002.dat
        """)
        XCTAssertThrowsError(try MRXSReader(url: holeFileDir))

        let traversalDir = try makeMRXSDir(name: "MRXS_Traversal", iniContent: """
        [GENERAL]
        SLIDE_ID=TESTID
        IMAGENUMBER_X=4
        IMAGENUMBER_Y=4
        [HIERARCHICAL]
        HIER_COUNT=1
        HIER_0_NAME=Slide zoom level
        HIER_0_COUNT=1
        HIER_0_VAL_0=ZoomLevel_0
        INDEXFILE=../outside_index.dat
        [DATAFILE]
        FILE_COUNT=1
        FILE_0=../outside_data.dat
        """)
        XCTAssertThrowsError(try MRXSReader(url: traversalDir))
    }

    func testBandedFluorescenceRenderAcrossMultipleBandsAndCancellation() async throws {
        // Synthesize a 2-channel 8-bit fluorescence slide with output height 700 (> 512 band height)
        // to verify multi-band stitching matches expected color continuously across the y=512 seam,
        // and verify cooperative cancellation throws CancellationError promptly.
        let ch0 = Data(repeating: 200, count: 64 * 64)
        let ch1 = Data(repeating: 150, count: 64 * 64)
        let tile = DecodedTile.planar8(width: 64, height: 64, planes: [ch0, ch1])
        let level = PyramidLevel(index: 0, width: 64, height: 64, downsample: 1.0, tileWidth: 64, tileHeight: 64)
        let channels = [
            SlideChannel(id: 0, name: "DAPI", defaultColor: SIMD3<Float>(0, 0, 1), bitDepth: 8, planeGroup: 0, componentIndex: 0),
            SlideChannel(id: 1, name: "FITC", defaultColor: SIMD3<Float>(0, 1, 0), bitDepth: 8, planeGroup: 0, componentIndex: 1)
        ]
        final class BandedMockReader: SlideReader, @unchecked Sendable {
            let metadata: SlideMetadata
            let tiles: [TileKey: DecodedTile]
            init(metadata: SlideMetadata, tiles: [TileKey: DecodedTile]) {
                self.metadata = metadata
                self.tiles = tiles
            }
            func readTile(level: Int, col: Int, row: Int, planeGroup: Int) async throws -> DecodedTile? {
                tiles[TileKey(level: level, col: col, row: row, planeGroup: planeGroup)]
            }
            func readAssociatedImage(_ kind: AssociatedImageKind) async throws -> CGImage? { nil }
        }

        let meta = SlideMetadata(
            title: "BandedFluo",
            sourceURL: tempDir.appendingPathComponent("banded.ome.tif"),
            format: .omeTiff,
            colorMode: .fluorescenceMultiChannel,
            levels: [level],
            channels: channels,
            micronsPerPixelX: 0.5,
            micronsPerPixelY: 0.5,
            backgroundColor: SIMD3<Float>(0, 0, 0)
        )
        let reader = BandedMockReader(metadata: meta, tiles: [TileKey(level: 0, col: 0, row: 0, planeGroup: 0): tile])
        let settings = ChannelDisplaySetting.defaultSettings(for: channels)

        let rendered = try await SlideCompositor.renderRegion(
            reader: reader,
            rectInLevel0: CGRect(x: 0, y: 0, width: 64, height: 64),
            outputSize: CGSize(width: 120, height: 700),
            channelSettings: settings,
            includeScaleBar: false
        )
        let cg = try XCTUnwrap(rendered)
        XCTAssertEqual(cg.width, 120)
        XCTAssertEqual(cg.height, 700)

        func samplePixel(_ img: CGImage, x: Int, y: Int) throws -> (Int, Int, Int) {
            let data = try XCTUnwrap(img.dataProvider?.data as Data?)
            let bpr = img.bytesPerRow
            let off = y * bpr + x * 4
            return (Int(data[off]), Int(data[off + 1]), Int(data[off + 2]))
        }

        // Compare pixel above band boundary (y=500) and below band boundary (y=520) — must be identical
        let (rAbove, gAbove, bAbove) = try samplePixel(cg, x: 60, y: 500)
        let (rBelow, gBelow, bBelow) = try samplePixel(cg, x: 60, y: 520)
        XCTAssertEqual(rAbove, rBelow)
        XCTAssertEqual(gAbove, gBelow)
        XCTAssertEqual(bAbove, bBelow)
        XCTAssertEqual(gAbove, 150, accuracy: 2)
        XCTAssertEqual(bAbove, 200, accuracy: 2)

        // Pre-cancelled task must throw CancellationError
        let cancelledTask = Task {
            try await SlideCompositor.renderRegion(
                reader: reader,
                rectInLevel0: CGRect(x: 0, y: 0, width: 64, height: 64),
                outputSize: CGSize(width: 120, height: 700),
                channelSettings: settings,
                includeScaleBar: false
            )
        }
        cancelledTask.cancel()
        do {
            _ = try await cancelledTask.value
            XCTFail("Expected CancellationError for cancelled renderRegion task")
        } catch is CancellationError {
            // Expected
        }
    }

    // MARK: - 22. Round 1-3 Audit Regressions (MRXS Identity, OME-TIFF Mapping/Isolation, Bounded Cache, GPU Budget, Lock Geometry, Atomic Write, Minimap/HUD)

    func testMRXSCompanionDirectoryIdentityAndMultiMRXSParentProtection() async throws {
        let pairDir = tempDir.appendingPathComponent("MRXSPair", isDirectory: true)
        try FileManager.default.createDirectory(at: pairDir, withIntermediateDirectories: true)

        func makeMRXS(in parent: URL, stem: String, r: UInt8, g: UInt8, b: UInt8) throws -> (mrxs: URL, dir: URL) {
            let mrxsURL = parent.appendingPathComponent("\(stem).mrxs")
            let dirURL = parent.appendingPathComponent(stem, isDirectory: true)
            try FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)
            try Data().write(to: mrxsURL)
            let slideID = String((stem + "0000000000000000").prefix(16))
            let ini = """
            [GENERAL]
            SLIDE_ID = \(slideID)
            SLIDE_VERSION = 01.09
            SLIDE_TYPE = SLIDE_TYPE_BRIGHTFIELD
            OBJECTIVE_MAGNIFICATION = 20
            VIMSLIDE_SLIDE_BITDEPTH = 8
            IMAGENUMBER_X = 1
            IMAGENUMBER_Y = 1
            [HIERARCHICAL]
            INDEXFILE = Index.dat
            HIER_COUNT = 1
            HIER_0_NAME = Slide zoom level
            HIER_0_COUNT = 1
            HIER_0_VAL_0_SECTION = LAYER_0_LEVEL_0_SECTION
            NONHIER_COUNT = 0
            [DATAFILE]
            FILE_COUNT = 1
            FILE_0 = Data0000.dat
            [LAYER_0_LEVEL_0_SECTION]
            DIGITIZER_WIDTH = 64
            DIGITIZER_HEIGHT = 64
            IMAGE_CONCAT_FACTOR = 0
            MICROMETER_PER_PIXEL_X = 0.5
            MICROMETER_PER_PIXEL_Y = 0.5
            """
            try ini.data(using: .utf8)!.write(to: dirURL.appendingPathComponent("Slidedat.ini"))
            let tile = try makeJPEG(width: 64, height: 64, r: r, g: g, b: b)
            var blob = Data(repeating: 0, count: 32)
            let off = UInt32(blob.count); blob.append(tile)
            try blob.write(to: dirURL.appendingPathComponent("Data0000.dat"))
            let idx = buildMRXSIndexDat(slideID: slideID, hierRecords: [[(0, off, UInt32(tile.count), 0)]], nonHierRecords: [])
            try idx.write(to: dirURL.appendingPathComponent("Index.dat"))
            return (mrxsURL, dirURL)
        }

        let slideA = try makeMRXS(in: pairDir, stem: "SlideA", r: 220, g: 40, b: 40)
        let slideB = try makeMRXS(in: pairDir, stem: "SlideB", r: 40, g: 80, b: 220)

        // 1. Selecting wrong sibling companion folder B for SlideA.mrxs must throw companionDirectoryMismatch
        do {
            _ = try OpenLoupeLoader.open(url: slideA.mrxs, companionDirectoryURL: slideB.dir)
            XCTFail("Expected companionDirectoryMismatch when pairing SlideA.mrxs with SlideB/")
        } catch SlideError.companionDirectoryMismatch(let expected, let selected) {
            XCTAssertEqual(expected.lastPathComponent, "SlideA")
            XCTAssertEqual(selected.lastPathComponent, "SlideB")
        }

        // 2. Direct companion folder grant succeeds and reads SlideA pixels (red)
        let directReader = try OpenLoupeLoader.open(url: slideA.mrxs, companionDirectoryURL: slideA.dir)
        let directTile = try await directReader.readTile(level: 0, col: 0, row: 0, planeGroup: 0)
        guard case .rgba8(_, _, let directRGBA) = directTile else {
            return XCTFail("Expected RGBA8 tile from SlideA")
        }
        XCTAssertGreaterThan(directRGBA[(32 * 64 + 32) * 4], 180)
        XCTAssertLessThan(directRGBA[(32 * 64 + 32) * 4 + 2], 80)

        // 3. Parent folder grant succeeds even if the parent folder itself contains a decoy Slidedat.ini
        try "[GENERAL]\nSLIDE_ID = DECOY\n".data(using: .utf8)!.write(to: pairDir.appendingPathComponent("Slidedat.ini"))
        let parentGrantReader = try OpenLoupeLoader.open(url: slideA.mrxs, companionDirectoryURL: pairDir)
        XCTAssertEqual(parentGrantReader.metadata.title, "SlideA")
        try FileManager.default.removeItem(at: pairDir.appendingPathComponent("Slidedat.ini"))

        // 4. Symlinked .mrxs anchor and symlinked companion directory resolve by file resource identity
        let symlinkDir = tempDir.appendingPathComponent("MRXSSymlinks", isDirectory: true)
        try FileManager.default.createDirectory(at: symlinkDir, withIntermediateDirectories: true)
        let aliasMRXS = symlinkDir.appendingPathComponent("AliasSlideA.mrxs")
        let aliasCompDir = symlinkDir.appendingPathComponent("LinkedDirA")
        try FileManager.default.createSymbolicLink(at: aliasMRXS, withDestinationURL: slideA.mrxs)
        try FileManager.default.createSymbolicLink(at: aliasCompDir, withDestinationURL: slideA.dir)
        let symReader = try OpenLoupeLoader.open(url: aliasMRXS, companionDirectoryURL: aliasCompDir)
        XCTAssertEqual(symReader.metadata.title, "SlideA")

        // 5. Direct Slidedat.ini open with mismatched companionDirectoryURL throws companionDirectoryMismatch
        let iniA = slideA.dir.appendingPathComponent("Slidedat.ini")
        do {
            _ = try OpenLoupeLoader.open(url: iniA, companionDirectoryURL: slideB.dir)
            XCTFail("Expected companionDirectoryMismatch for direct Slidedat.ini with wrong folder")
        } catch SlideError.companionDirectoryMismatch {
            // Expected
        }

        // 6. Opening a parent directory containing multiple .mrxs files rejects ambiguity instead of silently opening .first
        do {
            _ = try OpenLoupeLoader.open(url: pairDir)
            XCTFail("Expected unsupportedFormat when directory contains multiple .mrxs files")
        } catch SlideError.unsupportedFormat {
            // Expected
        }

        // 7. Opening a parent directory with a single .mrxs file still succeeds
        let singleParent = tempDir.appendingPathComponent("SingleMRXSParent", isDirectory: true)
        try FileManager.default.createDirectory(at: singleParent, withIntermediateDirectories: true)
        _ = try makeMRXS(in: singleParent, stem: "SoloSlide", r: 50, g: 200, b: 60)
        let soloReader = try OpenLoupeLoader.open(url: singleParent)
        XCTAssertEqual(soloReader.metadata.title, "SoloSlide")
    }

    private func openGrayOME(_ name: String, dimensions: String, content: String, planes: Int = 1,
                             uuid: String? = nil) throws -> any SlideReader {
        let identity = uuid.map { " UUID=\"\($0)\"" } ?? ""
        let xml = """
        <OME xmlns="http://www.openmicroscopy.org/Schemas/OME/2016-06"\(identity)>
          <Image ID="Image:0"><Pixels ID="Pixels:0" Type="uint8" SizeX="16" SizeY="16" \(dimensions)>
            \(content)
          </Pixels></Image>
        </OME>
        """
        var builder = SimpleClassicTIFFBuilder()
        for i in 0..<planes {
            builder.addStrippedGray8IFD(width: 16, height: 16, pixels: Data(repeating: UInt8(i + 1), count: 256),
                                       description: i == 0 ? xml : nil)
        }
        let url = tempDir.appendingPathComponent("\(name).ome.tif")
        try builder.finalize().write(to: url)
        return try OpenLoupeLoader.open(url: url)
    }

    func testOMESelfReferencesSurviveRenameAndPreservePlaneOrder() async throws {
        let id = "urn:uuid:88888888-1111-4444-aaaa-888888888888"
        let reader = try openGrayOME("renamed", dimensions: #"DimensionOrder="XYCZT" SizeC="2" SizeZ="1" SizeT="1" PhysicalSizeX="0.25""#,
            content: """
            <Channel ID="Channel:0:0" Name="Red"/><Channel ID="Channel:0:1" Name="Green"/>
            <TiffData IFD="1" FirstC="0"><UUID FileName="original.ome.tif"> \(id.uppercased()) </UUID></TiffData>
            <TiffData IFD="0" FirstC="1"><UUID FileName="original.ome.tif"><![CDATA[\(id)]]></UUID></TiffData>
            """, planes: 2, uuid: id)
        XCTAssertEqual(reader.metadata.micronsPerPixelX, 0.25)
        XCTAssertEqual(reader.metadata.channels.map(\.name), ["Red", "Green"])
        for group in 0...1 {
            let tile = try await reader.readTile(level: 0, col: 0, row: 0, planeGroup: group)
            XCTAssertEqual(tile?.channelPlane(componentIndex: 0)?.data.first, UInt8(2 - group))
        }
    }

    func testOMEForeignUUIDCannotReadLocalPixels() throws {
        let dimensions = #"DimensionOrder="XYCZT" SizeC="1" SizeZ="1" SizeT="1""#
        for filename in ["", #" FileName="local.ome.tif""#] {
            let xml = "<TiffData IFD=\"0\"><UUID\(filename)>urn:uuid:11111111-1111-4444-aaaa-111111111111</UUID></TiffData>"
            XCTAssertThrowsError(try openGrayOME("local", dimensions: dimensions, content: xml,
                                                uuid: "urn:uuid:22222222-2222-4444-aaaa-222222222222")) { error in
                guard case SlideError.unsupportedFormat = error else { return XCTFail("Unexpected error: \(error)") }
            }
        }
    }

    func testOMEPackedRGBStackUsesOneIFDPerFocalPlane() async throws {
        let xml = """
        <OME xmlns="http://www.openmicroscopy.org/Schemas/OME/2016-06">
          <Image ID="Image:0"><Pixels ID="Pixels:0" DimensionOrder="XYCZT" Type="uint8"
             SizeX="16" SizeY="16" SizeC="3" SizeZ="2" SizeT="1" Interleaved="true">
            <Channel ID="Channel:0:0" SamplesPerPixel="3"/>
            <TiffData IFD="0" PlaneCount="2"/>
          </Pixels></Image>
        </OME>
        """
        var builder = SimpleClassicTIFFBuilder()
        for z in 0...1 {
            let rgb = Data(Array(repeating: [UInt8(10 + z), 50, 200], count: 256).joined())
            builder.addStrippedUncompressedRGBIFD(width: 16, height: 16, pixels: rgb, description: z == 0 ? xml : nil)
        }
        let url = tempDir.appendingPathComponent("RGB_ZStack.ome.tif")
        try builder.finalize().write(to: url)
        let reader = try OpenLoupeLoader.open(url: url)
        XCTAssertEqual(reader.metadata.colorMode, .brightfieldRGB)
        XCTAssertEqual(reader.metadata.levels.count, 1)
        let tile = try await reader.readTile(level: 0, col: 0, row: 0, planeGroup: 0)
        guard case .rgba8(_, _, let bytes) = tile else { return XCTFail("Expected a packed RGB tile") }
        XCTAssertEqual(Array(bytes.prefix(4)), [10, 50, 200, 255])
    }

    func testWideTIFFStripWithinMemoryLimitKeepsLast16BitPixel() async throws {
        let width = 20_000
        var pixels = Data(count: width * 2 * 2)
        pixels[pixels.count - 2] = 0x34
        pixels[pixels.count - 1] = 0x12
        var builder = SimpleClassicTIFFBuilder()
        builder.addStrippedGray8IFD(width: width, height: 2, pixels: pixels, description: nil, bits: 16, sampleFormat: 1)
        let url = tempDir.appendingPathComponent("wide-strip.tif")
        try builder.finalize().write(to: url)
        let reader = try OpenLoupeLoader.open(url: url)
        let tw = try XCTUnwrap(reader.metadata.levels.first).tileWidth
        let tile = try await reader.readTile(level: 0, col: (width - 1) / tw, row: 0, planeGroup: 0)
        guard case .gray16(let stride, _, let bytes) = tile else { return XCTFail("Expected unsigned 16-bit pixels") }
        let offset = 2 * (stride + (width - 1) % tw)
        XCTAssertEqual(Array(bytes.dropFirst(offset).prefix(2)), [0x34, 0x12])
    }

    func testTIFFDoesNotInterpretSignedOrFloatingSamplesAsUnsignedBytes() throws {
        for (depth, format) in [(8, 2), (16, 2), (16, 3), (32, 3), (32, 1), (12, 1)] {
            var builder = SimpleClassicTIFFBuilder()
            builder.addStrippedGray8IFD(width: 16, height: 16, pixels: Data(repeating: 1, count: 256 * depth / 8),
                                        description: nil, bits: UInt16(depth), sampleFormat: UInt16(format))
            let url = tempDir.appendingPathComponent("unsupported-\(depth)-\(format).tif")
            try builder.finalize().write(to: url)
            XCTAssertThrowsError(try OpenLoupeLoader.open(url: url), "bits=\(depth) format=\(format)") { error in
                guard case SlideError.unsupportedFormat = error else { return XCTFail("Unexpected error: \(error)") }
            }
        }
    }

    func testOMELengthUnitsForCalibrationAndFluorescence() throws {
        let dimensions = #"DimensionOrder="XYCZT" SizeC="1" SizeZ="1" SizeT="1""#
        let meta = try openGrayOME("units", dimensions: dimensions + #" PhysicalSizeX="250000" PhysicalSizeXUnit="pm" PhysicalSizeY="500" PhysicalSizeYUnit="nm""#,
            content: #"<Channel ID="Channel:0:0" ExcitationWavelength="0.488" ExcitationWavelengthUnit="µm" EmissionWavelength="5200" EmissionWavelengthUnit="Å"/><TiffData/>"#).metadata
        XCTAssertEqual(try XCTUnwrap(meta.micronsPerPixelX), 0.25, accuracy: 1e-8)
        XCTAssertEqual(try XCTUnwrap(meta.micronsPerPixelY), 0.5, accuracy: 1e-8)
        let channel = try XCTUnwrap(meta.channels.first)
        XCTAssertEqual(try XCTUnwrap(channel.excitationWavelengthNm), 488, accuracy: 1e-8)
        XCTAssertEqual(try XCTUnwrap(channel.emissionWavelengthNm), 520, accuracy: 1e-8)
        XCTAssertEqual(channel.defaultColor, FluorophorePalette.colorForChannel(name: channel.name, emissionNm: 520, index: 0))

        let unknown = try openGrayOME("uncalibrated", dimensions: dimensions + #" PhysicalSizeX="1" PhysicalSizeXUnit="pixel" PhysicalSizeY="NaN""#,
            content: #"<Channel ID="Channel:0:0" ExcitationWavelength="488" EmissionWavelength="2" EmissionWavelengthUnit="reference frame"/><TiffData/>"#).metadata
        XCTAssertNil(unknown.micronsPerPixelX)
        XCTAssertNil(unknown.micronsPerPixelY)
        XCTAssertEqual(unknown.channels.first?.excitationWavelengthNm, 488)
        XCTAssertNil(unknown.channels.first?.emissionWavelengthNm)
    }

    func testOMEGrayscaleChannelsCannotShareAPhysicalPlane() throws {
        let dimensions = #"DimensionOrder="XYCZT" SizeC="2" SizeZ="1" SizeT="1""#
        let content = #"<TiffData IFD="0" FirstC="0"/><TiffData IFD="0" FirstC="1"/>"#
        XCTAssertThrowsError(try openGrayOME("same-plane", dimensions: dimensions, content: content, planes: 2))
    }

    func testOMERejectsUnrepresentableOrAmbiguousPlaneMappings() throws {
        let cases = [
            (#"DimensionOrder="XYZTC" SizeC="2" SizeZ="9223372036854775807" SizeT="2""#, "<TiffData/>"),
            (#"DimensionOrder="XYCZT" SizeC="1" SizeZ="1" SizeT="1""#, #"<TiffData IFD="1" PlaneCount="9223372036854775807"/>"#),
            (#"DimensionOrder="XYCCZ" SizeC="2" SizeZ="1" SizeT="1""#, "<TiffData/>"),
            (#"DimensionOrder="XYZTC" SizeC="2" SizeZ="0" SizeT="1""#, "<TiffData/>")
        ]
        for (index, pair) in cases.enumerated() {
            XCTAssertThrowsError(try openGrayOME("invalid-\(index)", dimensions: pair.0, content: pair.1, planes: 2)) { error in
                guard case SlideError.corruptMetadata = error else { return XCTFail("Unexpected error: \(error)") }
            }
        }
    }

    func testOMETIFFDimensionOrderAndTiffDataMappingAndValidation() async throws {
        // 1. All 6 DimensionOrder permutations with SizeC=2, SizeZ=2, SizeT=2 (8 planes total).
        // Encode each plane value = 100*C + 10*Z + T + 1 so (Z=0,T=0) has C0=1, C1=101.
        let orders = ["XYCZT", "XYCTZ", "XYZCT", "XYZTC", "XYTCZ", "XYTZC"]
        for order in orders {
            let axes = Array(order.dropFirst(2)) // e.g. ["C", "Z", "T"]
            func planeCoords(linearIdx: Int) -> (c: Int, z: Int, t: Int) {
                var rem = linearIdx
                var vals: [Character: Int] = [:]
                for ax in axes {
                    vals[ax] = rem % 2
                    rem /= 2
                }
                return (vals["C"] ?? 0, vals["Z"] ?? 0, vals["T"] ?? 0)
            }

            let xml = """
            <?xml version="1.0" encoding="UTF-8"?>
            <OME xmlns="http://www.openmicroscopy.org/Schemas/OME/2016-06">
              <Image ID="Image:0" Name="Order_\(order)">
                <Pixels ID="Pixels:0" DimensionOrder="\(order)" Type="uint8" SizeX="16" SizeY="16" SizeC="2" SizeZ="2" SizeT="2">
                  <Channel ID="Channel:0:0" Name="Ch0"/>
                  <Channel ID="Channel:0:1" Name="Ch1"/>
                  <TiffData/>
                </Pixels>
              </Image>
            </OME>
            """
            var builder = SimpleClassicTIFFBuilder()
            for ifd in 0..<8 {
                let coords = planeCoords(linearIdx: ifd)
                let pixelVal = UInt8(coords.c * 100 + coords.z * 10 + coords.t + 1)
                builder.addStrippedGray8IFD(
                    width: 16, height: 16,
                    pixels: Data(repeating: pixelVal, count: 16 * 16),
                    description: ifd == 0 ? xml : nil
                )
            }
            let url = tempDir.appendingPathComponent("Order_\(order).ome.tif")
            try builder.finalize().write(to: url)

            let reader = try OpenLoupeLoader.open(url: url)
            XCTAssertEqual(reader.metadata.channels.count, 2, "Failed for \(order)")
            let c0 = try await reader.readTile(level: 0, col: 0, row: 0, planeGroup: 0)
            let c1 = try await reader.readTile(level: 0, col: 0, row: 0, planeGroup: 1)
            XCTAssertEqual(c0?.channelPlane(componentIndex: 0)?.data[0], 1, "C0 mismatch for \(order)")
            XCTAssertEqual(c1?.channelPlane(componentIndex: 0)?.data[0], 101, "C1 mismatch for \(order)")
        }

        // 2. Cross-axis carry (XYZCT, SizeZ=2, SizeC=2, SizeT=1):
        //    First TiffData has FirstZ=1, FirstC=0, IFD=0, PlaneCount=2 -> IFD 0 = (Z=1,C=0), IFD 1 carries to (Z=0,C=1).
        //    Second TiffData has FirstZ=0, FirstC=0, IFD=2 (omitted PlaneCount defaults to 1!).
        do {
            let xml = """
            <?xml version="1.0" encoding="UTF-8"?>
            <OME xmlns="http://www.openmicroscopy.org/Schemas/OME/2016-06">
              <Image ID="Image:0" Name="CarryTest">
                <Pixels ID="Pixels:0" DimensionOrder="XYZCT" Type="uint8" SizeX="16" SizeY="16" SizeC="2" SizeZ="2" SizeT="1">
                  <Channel ID="Channel:0:0" Name="C0"/>
                  <Channel ID="Channel:0:1" Name="C1"/>
                  <TiffData FirstZ="1" FirstC="0" FirstT="0" IFD="0" PlaneCount="2"/>
                  <TiffData FirstZ="0" FirstC="0" FirstT="0" IFD="2"/>
                </Pixels>
              </Image>
            </OME>
            """
            var b = SimpleClassicTIFFBuilder()
            b.addStrippedGray8IFD(width: 16, height: 16, pixels: Data(repeating: 11, count: 256), description: xml) // IFD 0: Z1,C0
            b.addStrippedGray8IFD(width: 16, height: 16, pixels: Data(repeating: 77, count: 256), description: nil) // IFD 1: Z0,C1 (carried!)
            b.addStrippedGray8IFD(width: 16, height: 16, pixels: Data(repeating: 33, count: 256), description: nil) // IFD 2: Z0,C0 (non-zero primary base IFD!)
            let url = tempDir.appendingPathComponent("Carry_NonZeroBase.ome.tif")
            try b.finalize().write(to: url)

            let r = try OpenLoupeLoader.open(url: url)
            let t0 = try await r.readTile(level: 0, col: 0, row: 0, planeGroup: 0)
            let t1 = try await r.readTile(level: 0, col: 0, row: 0, planeGroup: 1)
            XCTAssertEqual(t0?.channelPlane(componentIndex: 0)?.data[0], 33)
            XCTAssertEqual(t1?.channelPlane(componentIndex: 0)?.data[0], 77)
        }

        // 3. Explicit TiffData missing channel 1 must throw corruptMetadata (no silent stride fallback)
        do {
            let xml = """
            <?xml version="1.0" encoding="UTF-8"?>
            <OME xmlns="http://www.openmicroscopy.org/Schemas/OME/2016-06">
              <Image ID="Image:0" Name="MissingC1">
                <Pixels ID="Pixels:0" DimensionOrder="XYCZT" Type="uint8" SizeX="16" SizeY="16" SizeC="2" SizeZ="1" SizeT="1">
                  <Channel ID="Channel:0:0" Name="C0"/>
                  <Channel ID="Channel:0:1" Name="C1"/>
                  <TiffData FirstC="0" FirstZ="0" FirstT="0" IFD="0" PlaneCount="1"/>
                </Pixels>
              </Image>
            </OME>
            """
            var b = SimpleClassicTIFFBuilder()
            b.addStrippedGray8IFD(width: 16, height: 16, pixels: Data(repeating: 10, count: 256), description: xml)
            b.addStrippedGray8IFD(width: 16, height: 16, pixels: Data(repeating: 20, count: 256), description: nil)
            let url = tempDir.appendingPathComponent("MissingC1.ome.tif")
            try b.finalize().write(to: url)
            XCTAssertThrowsError(try OpenLoupeLoader.open(url: url))
        }

        // 4. Conflicting duplicate TiffData for same (C=0, Z=0, T=0) must throw corruptMetadata
        do {
            let xml = """
            <?xml version="1.0" encoding="UTF-8"?>
            <OME xmlns="http://www.openmicroscopy.org/Schemas/OME/2016-06">
              <Image ID="Image:0" Name="Conflict">
                <Pixels ID="Pixels:0" DimensionOrder="XYCZT" Type="uint8" SizeX="16" SizeY="16" SizeC="1" SizeZ="1" SizeT="1">
                  <Channel ID="Channel:0:0" Name="C0"/>
                  <TiffData FirstC="0" IFD="0" PlaneCount="1"/>
                  <TiffData FirstC="0" IFD="1" PlaneCount="1"/>
                </Pixels>
              </Image>
            </OME>
            """
            var b = SimpleClassicTIFFBuilder()
            b.addStrippedGray8IFD(width: 16, height: 16, pixels: Data(repeating: 10, count: 256), description: xml)
            b.addStrippedGray8IFD(width: 16, height: 16, pixels: Data(repeating: 20, count: 256), description: nil)
            let url = tempDir.appendingPathComponent("Conflict.ome.tif")
            try b.finalize().write(to: url)
            XCTAssertThrowsError(try OpenLoupeLoader.open(url: url))
        }

        // 5. Out-of-range IFD index in TiffData must throw corruptMetadata
        do {
            let xml = """
            <?xml version="1.0" encoding="UTF-8"?>
            <OME xmlns="http://www.openmicroscopy.org/Schemas/OME/2016-06">
              <Image ID="Image:0" Name="OOB">
                <Pixels ID="Pixels:0" DimensionOrder="XYCZT" Type="uint8" SizeX="16" SizeY="16" SizeC="1" SizeZ="1" SizeT="1">
                  <Channel ID="Channel:0:0" Name="C0"/>
                  <TiffData FirstC="0" IFD="5" PlaneCount="1"/>
                </Pixels>
              </Image>
            </OME>
            """
            var b = SimpleClassicTIFFBuilder()
            b.addStrippedGray8IFD(width: 16, height: 16, pixels: Data(repeating: 10, count: 256), description: xml)
            let url = tempDir.appendingPathComponent("OOB.ome.tif")
            try b.finalize().write(to: url)
            XCTAssertThrowsError(try OpenLoupeLoader.open(url: url))
        }

        // 6. External multi-file OME-TIFF (<UUID FileName="other.ome.tif">) must throw unsupportedFormat
        do {
            let xml = """
            <?xml version="1.0" encoding="UTF-8"?>
            <OME xmlns="http://www.openmicroscopy.org/Schemas/OME/2016-06">
              <Image ID="Image:0" Name="Companion">
                <Pixels ID="Pixels:0" DimensionOrder="XYCZT" Type="uint8" SizeX="16" SizeY="16" SizeC="2" SizeZ="1" SizeT="1">
                  <Channel ID="Channel:0:0" Name="C0"/>
                  <Channel ID="Channel:0:1" Name="C1"/>
                  <TiffData FirstC="0" IFD="0" PlaneCount="1"/>
                  <TiffData FirstC="1" IFD="0" PlaneCount="1"><UUID FileName="external_c1.ome.tif">urn:uuid:1111</UUID></TiffData>
                </Pixels>
              </Image>
            </OME>
            """
            var b = SimpleClassicTIFFBuilder()
            b.addStrippedGray8IFD(width: 16, height: 16, pixels: Data(repeating: 10, count: 256), description: xml)
            let url = tempDir.appendingPathComponent("ExternalRef.ome.tif")
            try b.finalize().write(to: url)
            XCTAssertThrowsError(try OpenLoupeLoader.open(url: url))
        }
    }

    func testOMETIFFMultiImageIsolationAndSubIFDPreservation() async throws {
        // 1. Multi-Image OME-TIFF where Image:1 is half-size with identical aspect ratio (e.g., macro/overview image):
        //    must NOT be misclassified as a pyramid level of Image:0.
        do {
            let xml = """
            <?xml version="1.0" encoding="UTF-8"?>
            <OME xmlns="http://www.openmicroscopy.org/Schemas/OME/2016-06">
              <Image ID="Image:0" Name="MainSlide">
                <Pixels ID="Pixels:0" DimensionOrder="XYCZT" Type="uint8" SizeX="64" SizeY="64" SizeC="2" SizeZ="1" SizeT="1">
                  <Channel ID="Channel:0:0" Name="DAPI"/>
                  <Channel ID="Channel:0:1" Name="GFP"/>
                  <TiffData FirstC="0" IFD="0" PlaneCount="2"/>
                </Pixels>
              </Image>
              <Image ID="Image:1" Name="MacroImage">
                <Pixels ID="Pixels:1" DimensionOrder="XYCZT" Type="uint8" SizeX="32" SizeY="32" SizeC="2" SizeZ="1" SizeT="1">
                  <Channel ID="Channel:1:0" Name="Macro0"/>
                  <Channel ID="Channel:1:1" Name="Macro1"/>
                  <TiffData FirstC="0" IFD="2" PlaneCount="2"/>
                </Pixels>
              </Image>
            </OME>
            """
            var b = SimpleClassicTIFFBuilder()
            b.addStrippedGray8IFD(width: 64, height: 64, pixels: Data(repeating: 100, count: 64 * 64), description: xml)
            b.addStrippedGray8IFD(width: 64, height: 64, pixels: Data(repeating: 150, count: 64 * 64), description: nil)
            b.addStrippedGray8IFD(width: 32, height: 32, pixels: Data(repeating: 250, count: 32 * 32), description: nil)
            b.addStrippedGray8IFD(width: 32, height: 32, pixels: Data(repeating: 250, count: 32 * 32), description: nil)
            let url = tempDir.appendingPathComponent("MultiImage_Flat.ome.tif")
            try b.finalize().write(to: url)

            let reader = try OpenLoupeLoader.open(url: url)
            XCTAssertEqual(reader.metadata.levels.count, 1, "Second OME <Image> must not be fused as pyramid level 1")
            XCTAssertEqual(reader.metadata.baseWidth, 64)
            XCTAssertEqual(reader.metadata.channels.count, 2)
        }

        // 2. Multi-Image OME-TIFF where Image:0 has explicit SubIFDs: SubIFDs MUST still be preserved while Image:1 is isolated.
        do {
            let xml = """
            <?xml version="1.0" encoding="UTF-8"?>
            <OME xmlns="http://www.openmicroscopy.org/Schemas/OME/2016-06">
              <Image ID="Image:0" Name="SubIFDPrimary">
                <Pixels ID="Pixels:0" DimensionOrder="XYCZT" Type="uint16" SizeX="128" SizeY="128" SizeC="1" SizeZ="1" SizeT="1">
                  <Channel ID="Channel:0:0" Name="DAPI"/>
                  <TiffData FirstC="0" IFD="0" PlaneCount="1"/>
                </Pixels>
              </Image>
              <Image ID="Image:1" Name="SecondaryLabel">
                <Pixels ID="Pixels:1" DimensionOrder="XYCZT" Type="uint16" SizeX="128" SizeY="128" SizeC="1" SizeZ="1" SizeT="1">
                  <Channel ID="Channel:1:0" Name="Label"/>
                  <TiffData FirstC="0" IFD="1" PlaneCount="1"/>
                </Pixels>
              </Image>
            </OME>
            """
            let fullRaw = Data(repeating: 0x20, count: 128 * 128 * 2)
            let subRaw = Data(repeating: 0x20, count: 64 * 64 * 2)
            let secondaryRaw = Data(repeating: 0x90, count: 128 * 128 * 2)
            var b = SimpleBigTIFFBuilder()
            b.addChannelWithSubIFD(
                fullWidth: 128, fullTile: try compressZlib(fullRaw),
                subWidth: 64, subTile: try compressZlib(subRaw),
                description: xml, predictor: 1
            )
            b.addChannelWithSubIFD(
                fullWidth: 128, fullTile: try compressZlib(secondaryRaw),
                subWidth: 64, subTile: try compressZlib(subRaw),
                description: nil, predictor: 1
            )
            let url = tempDir.appendingPathComponent("MultiImage_SubIFD.ome.tif")
            try b.finalize().write(to: url)

            let reader = try OpenLoupeLoader.open(url: url)
            XCTAssertEqual(reader.metadata.levels.count, 2, "Genuine SubIFDs on Image:0 must remain intact in multi-Image OME-TIFF")
            XCTAssertEqual(reader.metadata.levels[0].width, 128)
            XCTAssertEqual(reader.metadata.levels[1].width, 64)
            XCTAssertEqual(reader.metadata.channels.count, 1)
        }

        // 3. Single-Image flat-pyramid OME-TIFF (Bio-Formats style without SubIFDs) remains backward-compatible
        do {
            let xml = """
            <?xml version="1.0" encoding="UTF-8"?>
            <OME xmlns="http://www.openmicroscopy.org/Schemas/OME/2016-06">
              <Image ID="Image:0" Name="SingleFlatPyramid">
                <Pixels ID="Pixels:0" DimensionOrder="XYCZT" Type="uint8" SizeX="64" SizeY="64" SizeC="2" SizeZ="1" SizeT="1">
                  <Channel ID="Channel:0:0" Name="C0"/>
                  <Channel ID="Channel:0:1" Name="C1"/>
                </Pixels>
              </Image>
            </OME>
            """
            var b = SimpleClassicTIFFBuilder()
            b.addStrippedGray8IFD(width: 64, height: 64, pixels: Data(repeating: 80, count: 64 * 64), description: xml)
            b.addStrippedGray8IFD(width: 64, height: 64, pixels: Data(repeating: 160, count: 64 * 64), description: nil)
            b.addStrippedGray8IFD(width: 32, height: 32, pixels: Data(repeating: 80, count: 32 * 32), description: nil)
            b.addStrippedGray8IFD(width: 32, height: 32, pixels: Data(repeating: 160, count: 32 * 32), description: nil)
            let url = tempDir.appendingPathComponent("SingleFlatPyramid.ome.tif")
            try b.finalize().write(to: url)

            let reader = try OpenLoupeLoader.open(url: url)
            XCTAssertEqual(reader.metadata.levels.count, 2)
            XCTAssertEqual(reader.metadata.levels[1].width, 32)
        }
    }

    func testMixedChannelTileSizesUseTheSameCoordinates() async throws {
        for (a, b) in [(32, 16), (16, 32)] {
            var builder = SimpleClassicTIFFBuilder()
            for edge in [a, b] {
                let tiles = (0..<(64 / edge * (32 / edge))).map { tile in
                    let x = (tile % (64 / edge)) * edge
                    let y = (tile / (64 / edge)) * edge
                    return Data((0..<(edge * edge)).map { UInt8(x + $0 % edge + 2 * (y + $0 / edge)) })
                }
                builder.addRawIFD(width: 64, height: 32, samples: 1, photo: 1, blocks: tiles, tileEdge: edge)
            }
            let url = tempDir.appendingPathComponent("Mixed-\(a).tif")
            try builder.finalize().write(to: url)
            let reader = try OpenLoupeLoader.open(url: url)
            let level = reader.metadata.levels[0]
            for row in 0..<level.tilesY {
                for col in 0..<level.tilesX {
                    let first = try await reader.readTile(level: 0, col: col, row: row, planeGroup: 0)
                    let second = try await reader.readTile(level: 0, col: col, row: row, planeGroup: 1)
                    let expected = try XCTUnwrap(first?.channelPlane(componentIndex: 0)?.data)
                    XCTAssertEqual(second?.channelPlane(componentIndex: 0)?.data, expected)
                }
            }
        }
    }

    func testSparseFirstStripPreservesPackedFluorescence() async throws {
        let xml = """
        <OME xmlns="http://www.openmicroscopy.org/Schemas/OME/2016-06">
          <Image ID="Image:0"><Pixels ID="Pixels:0" DimensionOrder="XYCZT" Type="uint8"
             SizeX="16" SizeY="16" SizeC="2" SizeZ="1" SizeT="1" Interleaved="true">
            <Channel ID="Channel:0:0"/><Channel ID="Channel:0:1"/>
            <TiffData IFD="0" PlaneCount="1"/>
          </Pixels></Image>
        </OME>
        """
        var builder = SimpleClassicTIFFBuilder()
        builder.addRawIFD(width: 16, height: 16, samples: 2, photo: 1,
                          blocks: [Data(), Data(Array(repeating: [UInt8(17), 213], count: 128).joined())], description: xml)
        let url = tempDir.appendingPathComponent("Sparse.ome.tif")
        try builder.finalize().write(to: url)
        let reader = try OpenLoupeLoader.open(url: url)
        let tile = try await reader.readTile(level: 0, col: 0, row: 0, planeGroup: 0)
        for (i, value) in [UInt8(17), 213].enumerated() {
            let plane = try XCTUnwrap(tile?.channelPlane(componentIndex: i)?.data)
            XCTAssertEqual(plane.prefix(128), Data(count: 128))
            XCTAssertEqual(plane.suffix(128), Data(repeating: value, count: 128))
        }
    }

    func testTIFFOrientationsAndAnisotropicCalibration() async throws {
        let expected: [[UInt8]] = [
            [1,2,3,4,5,6], [3,2,1,6,5,4], [6,5,4,3,2,1], [4,5,6,1,2,3],
            [1,4,2,5,3,6], [4,1,5,2,6,3], [6,3,5,2,4,1], [3,6,2,5,1,4]
        ]
        for orientation in 1...8 {
            var builder = SimpleClassicTIFFBuilder()
            builder.addRawIFD(width: 3, height: 2, samples: 1, photo: 1, blocks: [Data(1...6)], orientation: UInt16(orientation))
            let url = tempDir.appendingPathComponent("Orientation-\(orientation).tif")
            try builder.finalize().write(to: url)
            let reader = try OpenLoupeLoader.open(url: url)
            let meta = reader.metadata
            XCTAssertEqual(meta.baseWidth, orientation < 5 ? 3 : 2)
            XCTAssertEqual(meta.baseHeight, orientation < 5 ? 2 : 3)
            XCTAssertEqual(meta.micronsPerPixelX, orientation < 5 ? 0.25 : 0.5)
            XCTAssertEqual(meta.micronsPerPixelY, orientation < 5 ? 0.5 : 0.25)
            let tile = try await reader.readTile(level: 0, col: 0, row: 0, planeGroup: 0)
            let plane = try XCTUnwrap(tile?.channelPlane(componentIndex: 0)?.data)
            XCTAssertEqual(Array(plane.prefix(6)), expected[orientation - 1])
        }
    }

    func testPaletteAndCMYKProduceOpaqueRGB() async throws {
        var map = [UInt16](repeating: 0, count: 768)
        map[1] = 65535
        map[256 + 2] = 65535
        for photo: UInt16 in [3, 5] {
            var builder = SimpleClassicTIFFBuilder()
            builder.addRawIFD(width: 3, height: 1, samples: photo == 3 ? 1 : 4, photo: photo,
                              blocks: [photo == 3 ? Data([1,2,0]) : Data([0,255,255,0,255,0,255,0,0,0,0,255])],
                              palette: photo == 3 ? map : nil)
            let url = tempDir.appendingPathComponent("Colors-\(photo).tif")
            try builder.finalize().write(to: url)
            let reader = try OpenLoupeLoader.open(url: url)
            XCTAssertEqual(reader.metadata.colorMode, .brightfieldRGB)
            let tile = try await reader.readTile(level: 0, col: 0, row: 0, planeGroup: 0)
            guard case .rgba8(_, _, let bytes) = tile else { return XCTFail("Expected RGB") }
            XCTAssertEqual(Array(bytes.prefix(12)), [255,0,0,255,0,255,0,255,0,0,0,255])
        }
    }

    func testOMENonzeroFocalPlanePreservesChannelMapping() async throws {
        let dimensions = #"DimensionOrder="XYCZT" SizeC="2" SizeZ="2" SizeT="1""#
        let channels = #"<Channel ID="Channel:0:0" Name="Red"/><Channel ID="Channel:0:1" Name="Green"/>"#
        let green = #"<TiffData IFD="0" FirstC="1" FirstZ="1"/>"#
        XCTAssertThrowsError(try openGrayOME("partial", dimensions: dimensions, content: channels + green))
        let reader = try openGrayOME("second", dimensions: dimensions,
            content: channels + green + #"<TiffData IFD="1" FirstC="0" FirstZ="1"/>"#, planes: 2)
        XCTAssertEqual(reader.metadata.channels.map(\.name), ["Red", "Green"])
        for group in 0...1 {
            let tile = try await reader.readTile(level: 0, col: 0, row: 0, planeGroup: group)
            XCTAssertEqual(tile?.channelPlane(componentIndex: 0)?.data.first, UInt8(2 - group))
        }
    }

    func testOMEResolutionFallbackUsesOnlyConsistentTags() throws {
        for (n, x, y) in [(0, "", 0.5), (1, "0.25", 0.5), (2, "0.75", 0.75)] {
            let attribute = x.isEmpty ? "" : "PhysicalSizeX=\"\(x)\""
            let xml = """
            <OME><Image ID="Image:0"><Pixels ID="Pixels:0" SizeX="16" SizeY="16" SizeC="1" SizeZ="1"
              SizeT="1" DimensionOrder="XYCZT" Type="uint8" \(attribute)><Channel ID="Channel:0:0"/>
              <TiffData/></Pixels></Image></OME>
            """
            var builder = SimpleClassicTIFFBuilder()
            builder.addRawIFD(width: 16, height: 16, samples: 1, photo: 1, blocks: [Data(count: 256)], description: xml)
            let url = tempDir.appendingPathComponent("scale-\(n).ome.tif")
            try builder.finalize().write(to: url)
            let meta = try OpenLoupeLoader.open(url: url).metadata
            XCTAssertEqual(meta.micronsPerPixelX, Double(x) ?? 0.25)
            XCTAssertEqual(meta.micronsPerPixelY, y)
        }
    }

    func testGrayscaleAlphaScannerAndSubsampledYCbCr() async throws {
        let cases: [(UInt16, UInt16, Data, String?, [UInt8])] = [
            (2, 1, Data([51,255,51,255,51,255,51,255]), nil, [51,51,51]),
            (1, 1, Data(repeating: 61, count: 4), "Aperio Image Library v12.4.0|MPP = 0.5", [61,61,61]),
            (3, 6, Data([76,76,76,76,85,255]), nil, [254,0,0])
        ]
        for (samples, photo, data, description, expected) in cases {
            var builder = SimpleClassicTIFFBuilder()
            builder.addRawIFD(width: 2, height: 2, samples: samples, photo: photo, blocks: [data],
                              description: description, chroma: photo == 6 ? [2,2] : nil)
            let url = tempDir.appendingPathComponent("samples-\(samples).tif")
            try builder.finalize().write(to: url)
            let reader = try OpenLoupeLoader.open(url: url)
            let tile = try await reader.readTile(level: 0, col: 0, row: 0, planeGroup: 0)
            guard case .rgba8(_, _, let bytes) = tile else { return XCTFail("Expected brightfield pixels") }
            for i in stride(from: 0, to: 16, by: 4) { XCTAssertEqual(Array(bytes[i..<(i+3)]), expected) }
        }
    }

    func testCroppedReductionExcludesBrightSurroundings() async throws {
        for samples in [1, 3] {
            var pixels = Data(repeating: 255, count: 64 * 64 * samples)
            for y in 16..<48 { pixels.resetBytes(in: ((64*y+16)*samples)..<((64*y+48)*samples)) }
            var builder = SimpleClassicTIFFBuilder()
            builder.addRawIFD(width: 64, height: 64, samples: UInt16(samples), photo: samples == 1 ? 1 : 2, blocks: [pixels])
            let url = tempDir.appendingPathComponent("crop-\(samples).tif")
            try builder.finalize().write(to: url)
            let reader = try OpenLoupeLoader.open(url: url)
            let image = try await SlideCompositor.renderRegion(reader: reader, rectInLevel0: CGRect(x: 16, y: 16, width: 32, height: 32),
                outputSize: CGSize(width: 8, height: 8), channelSettings: ChannelDisplaySetting.defaultSettings(for: reader.metadata.channels))
            let bytes = try XCTUnwrap(image?.dataProvider?.data) as Data
            XCTAssertTrue(stride(from: 0, to: bytes.count, by: 4).allSatisfy { bytes[$0] == 0 })
        }
    }

    func testRoundedPyramidFillsLastRow() async throws {
        var builder = SimpleClassicTIFFBuilder()
        for (w, h) in [(128, 131), (32, 32)] {
            builder.addRawIFD(width: w, height: h, samples: 3, photo: 2, blocks: [Data(repeating: 77, count: w*h*3)])
        }
        let url = tempDir.appendingPathComponent("rounded.tif")
        try builder.finalize().write(to: url)
        let reader = try OpenLoupeLoader.open(url: url)
        XCTAssertEqual(reader.metadata.levels.last?.downsampleY, 131.0 / 32.0)
        let image = try await SlideCompositor.renderRegion(reader: reader, rectInLevel0: CGRect(x: 0, y: 0, width: 128, height: 131),
            outputSize: CGSize(width: 32, height: 32), channelSettings: [])
        let data = try XCTUnwrap(image?.dataProvider?.data) as Data
        XCTAssertEqual(Array(data.suffix(4)), [77,77,77,255])
    }

    func testLongSequentialFilenamePreservesUnicodeAndCounter() throws {
        let stem = String(repeating: "切片", count: 42)
        for index in 1...2 {
            let url = try SlideCaptureGeometry.reserveUniqueSequentialFileURL(
                in: tempDir, stem: stem, descriptor: "1024x1024px", fileExtension: "tiff")
            XCTAssertTrue(url.lastPathComponent.hasPrefix("切片"))
            XCTAssertTrue(url.lastPathComponent.hasSuffix("_1024x1024px_00\(index).tiff"))
            XCTAssertLessThanOrEqual(url.lastPathComponent.utf8.count, 255)
        }
    }

    func testCrossTileReductionAndTIFFCalibration() async throws {
        for samples in [1, 3] {
            var builder = SimpleClassicTIFFBuilder()
            let blocks = [UInt8(0), 255, 0, 255].map { Data(repeating: $0, count: 16 * 16 * samples) }
            builder.addRawIFD(width: 64, height: 16, samples: UInt16(samples), photo: samples == 1 ? 1 : 2, blocks: blocks, tileEdge: 16)
            let url = tempDir.appendingPathComponent("Bands-\(samples).tif")
            try builder.finalize().write(to: url)
            let reader = try OpenLoupeLoader.open(url: url)
            let settings = [ChannelDisplaySetting(id: 0, name: "Gray", color: SIMD3(repeating: 1), gamma: 2)]
            let crop = CGRect(x: 0, y: 0, width: 64, height: 16)
            let result = try await SlideCompositor.renderRegion(reader: reader, rectInLevel0: crop,
                                                                outputSize: CGSize(width: 2, height: 4), channelSettings: settings)
            let image = try XCTUnwrap(result)
            let bytes = try XCTUnwrap(image.dataProvider?.data) as Data
            for i in stride(from: 0, to: bytes.count, by: 4) {
                XCTAssertEqual(bytes[i], samples == 1 ? 180 : 128)
            }
            let saved = tempDir.appendingPathComponent("Reduced-\(samples).tif")
            try SlideCompositor.encodeImageData(image, asTIFF: true, metadata: reader.metadata, rectInLevel0: crop).write(to: saved)
            let meta = try OpenLoupeLoader.open(url: saved).metadata
            XCTAssertEqual(meta.micronsPerPixelX, 8)
            XCTAssertEqual(meta.micronsPerPixelY, 2)
        }
    }

    func testMicronEditingPreservesFractionalDimensions() {
        for value in [1.001, 1.25, 2.75, 172.145123, 100000.0] {
            let draft = SlideCaptureGeometry.micronInput(value)
            XCTAssertEqual(SlideCaptureGeometry.parseDimensionInput(draft, unit: .microns, clamp: false), value)
        }
    }

    func testDownsampledCaptureSuppressesStripesBeforeApplyingChannelGamma() async throws {
        final class StripeReader: SlideReader {
            let metadata: SlideMetadata
            let tile: DecodedTile

            init(bytesPerPixel: Int) {
                // Odd valid width and black row padding exercise source pitch and edge clipping.
                let width = 701, pitch = 720, height = 70
                let level = PyramidLevel(index: 0, width: width, height: height, downsample: 1,
                                         tileWidth: pitch, tileHeight: height)
                metadata = SlideMetadata(
                    title: "Stripes", sourceURL: URL(fileURLWithPath: "/tmp/stripes.tif"), format: .tiff,
                    colorMode: bytesPerPixel == 4 ? .brightfieldRGB : .fluorescenceMultiChannel, levels: [level],
                    channels: [SlideChannel(id: 0, name: "Test", defaultColor: SIMD3(repeating: 1),
                                            bitDepth: bytesPerPixel == 2 ? 16 : 8)], micronsPerPixelX: 0.25
                )
                var bytes = Data(repeating: 0, count: pitch * height * bytesPerPixel)
                for y in 0..<height {
                    for x in stride(from: 1, to: width, by: 2) {
                        for component in 0..<bytesPerPixel {
                            bytes[(y * pitch + x) * bytesPerPixel + component] = 255
                        }
                    }
                }
                switch bytesPerPixel {
                case 4: tile = .rgba8(width: pitch, height: height, data: bytes)
                case 2: tile = .gray16(width: pitch, height: height, data: bytes)
                default: tile = .gray8(width: pitch, height: height, data: bytes)
                }
            }
            func readTile(level: Int, col: Int, row: Int, planeGroup: Int) async throws -> DecodedTile? { tile }
            func readAssociatedImage(_ kind: AssociatedImageKind) async throws -> CGImage? { nil }
        }
        for bpp in [1, 2, 4] {
            let reader = StripeReader(bytesPerPixel: bpp)
            let setting = ChannelDisplaySetting(id: 0, name: "Test", color: SIMD3(repeating: 1), gamma: 2)
            let result = try await SlideCompositor.renderRegion(
                reader: reader, rectInLevel0: CGRect(x: 0, y: 0, width: 700, height: 70),
                outputSize: CGSize(width: 200, height: 20), channelSettings: [setting]
            )
            let image = try XCTUnwrap(result)
            let bytes = try XCTUnwrap(image.dataProvider?.data) as Data
            let samples = (5..<195).map { Int(bytes[10 * image.bytesPerRow + $0 * 4]) }
            let expected = bpp == 4 ? 128 : 180
            XCTAssertLessThanOrEqual(samples.max()! - samples.min()!, 16, "bpp=\(bpp)")
            XCTAssertEqual(Double(samples.reduce(0, +)) / Double(samples.count), Double(expected), accuracy: 2)
            XCTAssertEqual(image.colorSpace?.name, CGColorSpace.sRGB)
        }
    }

    func testAnnotatedCaptureRetainsSRGBWhenEncoded() async throws {
        let reader = CountingMockFluorescenceReader(tilesX: 1, tilesY: 1, tileSize: 256,
                                                    planeCountPerGroup: 1, pixelValue: 32768)
        let result = try await SlideCompositor.renderRegion(
            reader: reader, rectInLevel0: CGRect(x: 0, y: 0, width: 256, height: 256),
            outputSize: CGSize(width: 256, height: 256),
            channelSettings: ChannelDisplaySetting.defaultSettings(for: reader.metadata.channels), includeScaleBar: true
        )
        let image = try XCTUnwrap(result)
        XCTAssertEqual(image.colorSpace?.name, CGColorSpace.sRGB)
        for asTIFF in [false, true] {
            let bytes = try SlideCompositor.encodeImageData(image, asTIFF: asTIFF)
            let source = try XCTUnwrap(CGImageSourceCreateWithData(bytes as CFData, nil))
            let decoded = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
            XCTAssertEqual(decoded.colorSpace?.name, CGColorSpace.sRGB)
        }
    }

    func testFluorescenceBandedCompositorBoundedRowCacheAndMultiBandAccuracy() async throws {
        // 1. Standard multi-band render: boundary row tiles read once and reused across the 512 px band seam
        let mock = CountingMockFluorescenceReader(
            tilesX: 2, tilesY: 3, tileSize: 128, planeCountPerGroup: 1, pixelValue: 40000
        )
        let settings = [
            ChannelDisplaySetting(id: 0, name: "Ch0", color: SIMD3<Float>(0, 1, 0), isVisible: true, minLevel: 0, maxLevel: 1, gamma: 1)
        ]

        // Single-band overview (outH = 128 <= 512): each of the 6 tiles read exactly once
        let overview = try await SlideCompositor.renderOverview(reader: mock, channelSettings: settings, maxDimension: 128)
        XCTAssertNotNil(overview)
        XCTAssertEqual(mock.totalReadCount, 6)

        mock.resetCounts()
        // Multi-band render (outH = 700 crosses band seam y = 512 inside tile row 2 -> 6 unique tiles total)
        let multiBand = try await SlideCompositor.renderRegion(
            reader: mock,
            rectInLevel0: CGRect(x: 0, y: 0, width: 256, height: 384),
            outputSize: CGSize(width: 256, height: 700),
            channelSettings: settings,
            includeScaleBar: false
        )
        let mbCG = try XCTUnwrap(multiBand)
        XCTAssertEqual(mbCG.width, 256)
        XCTAssertEqual(mbCG.height, 700)
        // Because row 2 is cached at the 512 px band boundary (well under 64 MiB), every tile is read only once
        XCTAssertEqual(mock.totalReadCount, 6)

        let (_, _, rgba) = try ImageCodec.extractRGBA8(from: mbCG)
        let pxAbove = (510 * 256 + 100) * 4
        let pxBelow = (514 * 256 + 100) * 4
        XCTAssertEqual(rgba[pxAbove + 1], rgba[pxBelow + 1], "Pixels across band seam must match identically")
        XCTAssertGreaterThan(rgba[pxAbove + 1], 140)

        // 2. Budget-cap regression (> 64 MiB boundary row): uses CoW shared planar16 planes so test RAM stays tiny
        //    while estimatedByteCost per tile = 1024 * 1024 * 2 * 4 = 8 MiB -> 10 columns = 80 MiB > 64 MiB cap.
        let wideMock = CountingMockFluorescenceReader(
            tilesX: 10, tilesY: 2, tileSize: 1024, planeCountPerGroup: 4, pixelValue: 32768
        )
        let wideRendered = try await SlideCompositor.renderRegion(
            reader: wideMock,
            rectInLevel0: CGRect(x: 0, y: 0, width: 10240, height: 2048),
            outputSize: CGSize(width: 320, height: 640),
            channelSettings: settings,
            includeScaleBar: false
        )
        let wideCG = try XCTUnwrap(wideRendered)
        XCTAssertEqual(wideCG.width, 320)
        XCTAssertEqual(wideCG.height, 640)
        // Row 1 spans band seam y=512; only <= 8 of the 10 tiles (64 MiB) fit in boundary cache,
        // so >= 2 tiles on row 1 are re-read cleanly without blowing past 64 MiB RAM.
        XCTAssertGreaterThan(wideMock.totalReadCount, 20)
        let (_, _, wideRGBA) = try ImageCodec.extractRGBA8(from: wideCG)
        let wideAboveOff = (510 * 320 + 280) * 4 + 1
        let wideBelowOff = (514 * 320 + 280) * 4 + 1
        XCTAssertEqual(wideRGBA[wideAboveOff], wideRGBA[wideBelowOff])
    }

    func testGPUTileAdmissionPlanPackedChannelsAtomicCellsAndOversizedCell() {
        let level0 = PyramidLevel(index: 0, width: 4096, height: 4096, downsample: 1.0, tileWidth: 1024, tileHeight: 1024)
        let packed8Channels = (0..<8).map { i in
            SlideChannel(id: i, name: "Ch\(i)", defaultColor: SIMD3<Float>(1, 1, 1), bitDepth: 16, planeGroup: 0, componentIndex: i)
        }
        let packedMeta = SlideMetadata(
            title: "Packed8",
            sourceURL: URL(fileURLWithPath: "/tmp/packed8.ome.tif"),
            format: .omeTiff,
            colorMode: .fluorescenceMultiChannel,
            levels: [level0],
            channels: packed8Channels,
            objectiveMagnification: 40,
            micronsPerPixelX: 0.25,
            micronsPerPixelY: 0.25
        )

        // 1. Even if only 1 channel in planeGroup 0 is visible, cost must include ALL 2 RGBA16 packs (16 B/px * 1.34)
        let tileCost = SlideGPUTileBudget.estimatedTileBytes(level: level0, planeGroup: 0, metadata: packedMeta)
        let expectedMinCost = Int((Double(1024 * 1024 * 16) * 1.34).rounded(.up))
        XCTAssertEqual(tileCost, expectedMinCost)

        // 2. Multi-group atomic cell admission: 3 separate planeGroups per cell; budget fits exactly 2 full cells + half a 3rd
        let multiGroupChannels = [
            SlideChannel(id: 0, name: "DAPI", defaultColor: SIMD3<Float>(0, 0, 1), bitDepth: 16, planeGroup: 0, componentIndex: 0),
            SlideChannel(id: 1, name: "FITC", defaultColor: SIMD3<Float>(0, 1, 0), bitDepth: 16, planeGroup: 1, componentIndex: 0),
            SlideChannel(id: 2, name: "Cy5", defaultColor: SIMD3<Float>(1, 0, 0), bitDepth: 16, planeGroup: 2, componentIndex: 0)
        ]
        let multiMeta = SlideMetadata(
            title: "MultiGroup",
            sourceURL: URL(fileURLWithPath: "/tmp/mg.ome.tif"),
            format: .omeTiff,
            colorMode: .fluorescenceMultiChannel,
            levels: [level0],
            channels: multiGroupChannels,
            objectiveMagnification: 40,
            micronsPerPixelX: 0.25,
            micronsPerPixelY: 0.25
        )
        let singleGroupCost = SlideGPUTileBudget.estimatedTileBytes(level: level0, planeGroup: 0, metadata: multiMeta)
        let cellCost = singleGroupCost * 3
        let plan = SlideGPUTileBudget.planAdmission(
            primaryLevel: level0,
            primaryColRange: 0...3,
            primaryRowRange: 0...3,
            fallbackLevel: nil,
            neededGroups: [0, 1, 2],
            metadata: multiMeta,
            frameBudgetBytes: cellCost * 2 + singleGroupCost * 2 // enough for 2.66 cells -> MUST admit strictly 2 whole cells!
        )
        XCTAssertTrue(plan.isPrimaryViewportConstrained)
        XCTAssertEqual(plan.admittedCells.count, 2)
        XCTAssertEqual(plan.admittedKeys.count, 6)
        // Deterministic center-outward tie-breaking for 0...3 (center = 1.5, 1.5): (row=1, col=1) then (row=1, col=2)
        XCTAssertTrue(plan.admittedCells.contains(GPUTileCell(level: 0, col: 1, row: 1)))
        XCTAssertTrue(plan.admittedCells.contains(GPUTileCell(level: 0, col: 2, row: 1)))
        for cell in plan.admittedCells {
            for g in 0..<3 {
                XCTAssertTrue(plan.admittedKeys.contains(TileKey(level: cell.level, col: cell.col, row: cell.row, planeGroup: g)))
            }
        }

        // 3. Single cell exceeding total budget must admit 0 cells without pinning oversized textures
        let zeroPlan = SlideGPUTileBudget.planAdmission(
            primaryLevel: level0,
            primaryColRange: 0...1,
            primaryRowRange: 0...1,
            fallbackLevel: nil,
            neededGroups: [0, 1, 2],
            metadata: multiMeta,
            frameBudgetBytes: cellCost - 1
        )
        XCTAssertTrue(zeroPlan.isPrimaryViewportConstrained)
        XCTAssertTrue(zeroPlan.admittedCells.isEmpty)
        XCTAssertTrue(zeroPlan.admittedKeys.isEmpty)
    }

    func testFreeRegionValidityAndLockToFixedSizePureSimulation() {
        // 1. Single source of truth for freehand region validity
        XCTAssertFalse(SlideCaptureGeometry.isValidFreeRegion(nil))
        XCTAssertFalse(SlideCaptureGeometry.isValidFreeRegion(.zero))
        XCTAssertFalse(SlideCaptureGeometry.isValidFreeRegion(CGRect(x: 10, y: 10, width: 0.5, height: 100)))
        XCTAssertFalse(SlideCaptureGeometry.isValidFreeRegion(CGRect(x: 10, y: 10, width: 100, height: 0.5)))
        XCTAssertFalse(SlideCaptureGeometry.isValidFreeRegion(CGRect(x: Double.nan, y: 0, width: 100, height: 100)))
        XCTAssertFalse(SlideCaptureGeometry.isValidFreeRegion(CGRect(x: 0, y: 0, width: Double.infinity, height: 100)))
        XCTAssertTrue(SlideCaptureGeometry.isValidFreeRegion(CGRect(x: 10, y: 10, width: 1, height: 1)))
        XCTAssertTrue(SlideCaptureGeometry.isValidFreeRegion(CGRect(x: 50, y: 50, width: -20, height: -20)))

        let slideSize = CGSize(width: 100_000, height: 100_000)
        let canvas = CGSize(width: 1200, height: 800)
        let scaleBounds = (min: 0.002, max: 12.5)

        // 2. Non-integer selection (100.4 x 50.4 L0 px) locks in-place without clipping and <= 1.5% expansion
        let nonIntRect = CGRect(x: 5000, y: 5000, width: 100.4, height: 50.4)
        let nonIntPlan = SlideCaptureGeometry.planLockFreeRegionToFixedPixels(
            rectL0: nonIntRect,
            currentCenterL0: CGPoint(x: 5050.2, y: 5025.2),
            currentViewportScale: 1.0,
            scaleBounds: scaleBounds,
            slideBaseSize: slideSize,
            canvasPointSize: canvas,
            backingScaleFactor: 1.0
        )
        let p1 = try! XCTUnwrap(nonIntPlan)
        XCTAssertFalse(p1.requiresViewportUpdate)
        XCTAssertLessThanOrEqual(p1.finalLevel0Rect.minX, nonIntRect.minX + 1e-4)
        XCTAssertLessThanOrEqual(p1.finalLevel0Rect.minY, nonIntRect.minY + 1e-4)
        XCTAssertGreaterThanOrEqual(p1.finalLevel0Rect.maxX, nonIntRect.maxX - 1e-4)
        XCTAssertGreaterThanOrEqual(p1.finalLevel0Rect.maxY, nonIntRect.maxY - 1e-4)
        XCTAssertLessThanOrEqual((p1.finalLevel0Rect.width - nonIntRect.width) / nonIntRect.width, 0.015 + 1e-9)
        XCTAssertLessThanOrEqual((p1.finalLevel0Rect.height - nonIntRect.height) / nonIntRect.height, 0.015 + 1e-9)

        // 3. Tiny selection (< 32 px) uniformly scales up into [32, 8192] with aligned zoom and full containment
        let tinyRect = CGRect(x: 1000, y: 1000, width: 10, height: 10)
        let tinyPlan = SlideCaptureGeometry.planLockFreeRegionToFixedPixels(
            rectL0: tinyRect,
            currentCenterL0: CGPoint(x: 1005, y: 1005),
            currentViewportScale: 1.0,
            scaleBounds: scaleBounds,
            slideBaseSize: slideSize,
            canvasPointSize: canvas,
            backingScaleFactor: 1.0
        )
        let pTiny = try! XCTUnwrap(tinyPlan)
        XCTAssertGreaterThanOrEqual(pTiny.widthPx, 32)
        XCTAssertGreaterThanOrEqual(pTiny.heightPx, 32)
        XCTAssertLessThanOrEqual(pTiny.finalLevel0Rect.minX, tinyRect.minX + 1e-4)
        XCTAssertGreaterThanOrEqual(pTiny.finalLevel0Rect.maxX, tinyRect.maxX - 1e-4)

        // 4. Oversized selection (> 8192 px) uniformly scales down into <= 8192 and aligns viewport scale
        let hugeRect = CGRect(x: 20000, y: 20000, width: 10000, height: 8000)
        let hugePlan = SlideCaptureGeometry.planLockFreeRegionToFixedPixels(
            rectL0: hugeRect,
            currentCenterL0: CGPoint(x: 25000, y: 24000),
            currentViewportScale: 0.5,
            scaleBounds: scaleBounds,
            slideBaseSize: slideSize,
            canvasPointSize: canvas,
            backingScaleFactor: 2.0
        )
        let pHuge = try! XCTUnwrap(hugePlan)
        XCTAssertLessThanOrEqual(pHuge.widthPx, 8192)
        XCTAssertLessThanOrEqual(pHuge.heightPx, 8192)
        XCTAssertTrue(pHuge.requiresViewportUpdate)
        XCTAssertLessThanOrEqual(pHuge.finalLevel0Rect.minX, hugeRect.minX + 1e-4)
        XCTAssertLessThanOrEqual(pHuge.finalLevel0Rect.minY, hugeRect.minY + 1e-4)
        XCTAssertGreaterThanOrEqual(pHuge.finalLevel0Rect.maxX, hugeRect.maxX - 1e-4)
        XCTAssertGreaterThanOrEqual(pHuge.finalLevel0Rect.maxY, hugeRect.maxY - 1e-4)

        // 5. Aspect ratio 250:1 (within 256:1) succeeds; 300:1 (> 256:1) rejects cleanly with nil
        let ar250 = CGRect(x: 5000, y: 5000, width: 5000, height: 20)
        XCTAssertNotNil(SlideCaptureGeometry.planLockFreeRegionToFixedPixels(
            rectL0: ar250,
            currentCenterL0: CGPoint(x: 7500, y: 5010),
            currentViewportScale: 0.2,
            scaleBounds: scaleBounds,
            slideBaseSize: slideSize,
            canvasPointSize: canvas,
            backingScaleFactor: 1.0
        ))
        let ar300 = CGRect(x: 5000, y: 5000, width: 6000, height: 20)
        XCTAssertNil(SlideCaptureGeometry.planLockFreeRegionToFixedPixels(
            rectL0: ar300,
            currentCenterL0: CGPoint(x: 8000, y: 5010),
            currentViewportScale: 0.2,
            scaleBounds: scaleBounds,
            slideBaseSize: slideSize,
            canvasPointSize: canvas,
            backingScaleFactor: 1.0
        ))

        // 6. Zoom limit violation returns nil (zero mutations on caller side)
        XCTAssertNil(SlideCaptureGeometry.planLockFreeRegionToFixedPixels(
            rectL0: hugeRect,
            currentCenterL0: CGPoint(x: 25000, y: 24000),
            currentViewportScale: 0.5,
            scaleBounds: (min: 0.5, max: 12.5),
            slideBaseSize: slideSize,
            canvasPointSize: canvas,
            backingScaleFactor: 2.0
        ))

        // 7. Physical microns mode: ceiling to 0.1 µm prevents cropping; asymmetric MPP validated; clamp extremes rejected
        let umRect = CGRect(x: 1000, y: 1000, width: 80.16, height: 30.04) // @ 0.25/0.5 µm/px -> 20.04 x 15.02 µm
        let umPlan = SlideCaptureGeometry.planLockFreeRegionToFixedMicrons(
            rectL0: umRect,
            micronsPerPixelX: 0.25,
            micronsPerPixelY: 0.5
        )
        let pUm = try! XCTUnwrap(umPlan)
        XCTAssertEqual(pUm.widthMicrons, 20.1, accuracy: 1e-6)
        XCTAssertEqual(pUm.heightMicrons, 15.1, accuracy: 1e-6)
        XCTAssertLessThanOrEqual(pUm.finalLevel0Rect.minX, umRect.minX + 1e-4)
        XCTAssertLessThanOrEqual(pUm.finalLevel0Rect.minY, umRect.minY + 1e-4)
        XCTAssertGreaterThanOrEqual(pUm.finalLevel0Rect.maxX, umRect.maxX - 1e-4)
        XCTAssertGreaterThanOrEqual(pUm.finalLevel0Rect.maxY, umRect.maxY - 1e-4)

        // Tiny 0.3 µm selection clamped to 1.0 µm exceeds 1.5% expansion -> nil
        XCTAssertNil(SlideCaptureGeometry.planLockFreeRegionToFixedMicrons(
            rectL0: CGRect(x: 10, y: 10, width: 1.2, height: 1.2),
            micronsPerPixelX: 0.25
        ))
        // Huge 120,000 µm selection clamped to 100,000 µm would crop -> nil
        XCTAssertNil(SlideCaptureGeometry.planLockFreeRegionToFixedMicrons(
            rectL0: CGRect(x: 0, y: 0, width: 480_000, height: 1000),
            micronsPerPixelX: 0.25
        ))
        // Non-positive Y calibration rejected
        XCTAssertNil(SlideCaptureGeometry.planLockFreeRegionToFixedMicrons(
            rectL0: umRect,
            micronsPerPixelX: 0.25,
            micronsPerPixelY: 0.0
        ))
    }

    func testAtomicImageWriteCreateAndOverwriteIntegrity() throws {
        let targetURL = tempDir.appendingPathComponent("atomic_out.png")
        let payloadA = Data([0x89, 0x50, 0x4E, 0x47, 1, 2, 3, 4])
        let payloadB = Data([0x49, 0x49, 0x2A, 0x00, 9, 8, 7, 6, 5])

        try SlideCompositor.writeEncodedImageAtomically(payloadA, to: targetURL)
        XCTAssertEqual(try Data(contentsOf: targetURL), payloadA)

        // Overwriting an existing file replaces contents cleanly via atomic replacement
        try SlideCompositor.writeEncodedImageAtomically(payloadB, to: targetURL)
        XCTAssertEqual(try Data(contentsOf: targetURL), payloadB)

        // Writing to a non-existent directory throws SlideError.ioFailure
        let badURL = tempDir.appendingPathComponent("NoSuchSubdir/out.png")
        XCTAssertThrowsError(try SlideCompositor.writeEncodedImageAtomically(payloadA, to: badURL))
    }

    func testMinimapViewportBoxAndCaptureDynamicOverlapLayout() {
        let mapSize = CGSize(width: 160, height: 100)

        // 1. Minimap true intersection: completely off-slide returns nil
        XCTAssertNil(SlideCaptureGeometry.minimapViewportBox(
            visibleRect: CGRect(x: -500, y: 0, width: 400, height: 400),
            slideWidth: 1000, slideHeight: 1000, mapSize: mapSize
        ))
        XCTAssertNil(SlideCaptureGeometry.minimapViewportBox(
            visibleRect: CGRect(x: 1100, y: 1100, width: 200, height: 200),
            slideWidth: 1000, slideHeight: 1000, mapSize: mapSize
        ))

        // 2. Partial off-left edge clips cleanly to [0, 500] -> width = 80 pt (half of 160 pt)
        let leftClipped = try! XCTUnwrap(SlideCaptureGeometry.minimapViewportBox(
            visibleRect: CGRect(x: -500, y: 200, width: 1000, height: 500),
            slideWidth: 1000, slideHeight: 1000, mapSize: mapSize
        ))
        XCTAssertEqual(leftClipped.minX, 0, accuracy: 1e-6)
        XCTAssertEqual(leftClipped.width, 80, accuracy: 1e-6)
        XCTAssertEqual(leftClipped.minY, 20, accuracy: 1e-6)
        XCTAssertEqual(leftClipped.height, 50, accuracy: 1e-6)

        // 3. Partial off-right & bottom edges clip accurately
        let brClipped = try! XCTUnwrap(SlideCaptureGeometry.minimapViewportBox(
            visibleRect: CGRect(x: 750, y: 800, width: 500, height: 500),
            slideWidth: 1000, slideHeight: 1000, mapSize: mapSize
        ))
        XCTAssertEqual(brClipped.minX, 120, accuracy: 1e-6)
        XCTAssertEqual(brClipped.width, 40, accuracy: 1e-6)
        XCTAssertEqual(brClipped.minY, 80, accuracy: 1e-6)
        XCTAssertEqual(brClipped.height, 20, accuracy: 1e-6)

        // 4. Zoomed-in tiny viewport enforces minEdge=8 centered at intersection center
        let tinyBox = try! XCTUnwrap(SlideCaptureGeometry.minimapViewportBox(
            visibleRect: CGRect(x: 499, y: 499, width: 2, height: 2),
            slideWidth: 1000, slideHeight: 1000, mapSize: mapSize
        ))
        XCTAssertEqual(tinyBox.width, 8, accuracy: 1e-6)
        XCTAssertEqual(tinyBox.height, 8, accuracy: 1e-6)
        XCTAssertEqual(tinyBox.midX, 80, accuracy: 1e-6)
        XCTAssertEqual(tinyBox.midY, 50, accuracy: 1e-6)

        // 5. Dynamic top-left scale bar vs top-right capture card overlap avoidance
        let wideBar = CGSize(width: 240, height: 32)
        // Required width = 14 + 240 + 12 + 416 + 14 = 696
        XCTAssertEqual(SlideCaptureGeometry.captureTopOverlapOffset(canvasWidth: 720, scaleBarSize: wideBar, rightPanelWidth: 416), 0)
        XCTAssertEqual(SlideCaptureGeometry.captureTopOverlapOffset(canvasWidth: 680, scaleBarSize: wideBar, rightPanelWidth: 416), 40, accuracy: 1e-6)
        // Toast-only width (376) triggers at 14 + 240 + 12 + 376 + 14 = 656
        XCTAssertEqual(SlideCaptureGeometry.captureTopOverlapOffset(canvasWidth: 640, scaleBarSize: wideBar, rightPanelWidth: 376), 40, accuracy: 1e-6)
        XCTAssertEqual(SlideCaptureGeometry.captureTopOverlapOffset(canvasWidth: 640, scaleBarSize: .zero, rightPanelWidth: 416), 0)

        // 6. Dimension badge respects shifted rightPanelFrame without intersecting it
        let shiftedCard = CGRect(x: 250, y: 54, width: 416, height: 210)
        let boxNearCard = CGRect(x: 320, y: 90, width: 200, height: 140)
        let badgeCenter = SlideCaptureGeometry.dimensionBadgePosition(
            boxRect: boxNearCard,
            canvasSize: CGSize(width: 680, height: 600),
            badgeSize: CGSize(width: 200, height: 26),
            rightPanelFrame: shiftedCard
        )
        let badgeRect = CGRect(x: badgeCenter.x - 100, y: badgeCenter.y - 13, width: 200, height: 26)
        XCTAssertFalse(badgeRect.intersects(shiftedCard), "Dimension badge must avoid shifted top-right capture card")

        // 7. Draggable floating capture card clamping & default docking
        let canvas = CGSize(width: 1000, height: 700)
        let cardSize = CGSize(width: 436, height: 280)
        let defaultOrigin = SlideCaptureGeometry.floatingControlCardOrigin(
            userOrigin: nil,
            cardSize: cardSize,
            canvasSize: canvas,
            topLeftHUDSize: CGSize(width: 160, height: 32)
        )
        XCTAssertEqual(defaultOrigin.x, 1000 - 14 - 436, accuracy: 1e-6)
        XCTAssertEqual(defaultOrigin.y, 14, accuracy: 1e-6)

        // Dragged beyond top-left & bottom-right clamps strictly inside [inset, max]
        let clampedTL = SlideCaptureGeometry.floatingControlCardOrigin(
            userOrigin: CGPoint(x: -120, y: -50),
            cardSize: cardSize,
            canvasSize: canvas,
            topLeftHUDSize: .zero
        )
        XCTAssertEqual(clampedTL.x, 14, accuracy: 1e-6)
        XCTAssertEqual(clampedTL.y, 14, accuracy: 1e-6)

        let clampedBR = SlideCaptureGeometry.floatingControlCardOrigin(
            userOrigin: CGPoint(x: 900, y: 650),
            cardSize: cardSize,
            canvasSize: canvas,
            topLeftHUDSize: .zero
        )
        XCTAssertEqual(clampedBR.x, 1000 - 14 - 436, accuracy: 1e-6)
        XCTAssertEqual(clampedBR.y, 700 - 14 - 280, accuracy: 1e-6)

        // Toast dodges top-right card when card is docked there, and sits at top-right when card is moved to bottom-left
        let dockedCardFrame = CGRect(origin: defaultOrigin, size: cardSize)
        let toastBelowDocked = SlideCaptureGeometry.floatingToastTopOffset(
            canvasSize: canvas,
            topLeftHUDSize: .zero,
            controlCardFrame: dockedCardFrame
        )
        XCTAssertEqual(toastBelowDocked, dockedCardFrame.maxY + 10, accuracy: 1e-6)

        let movedLeftFrame = CGRect(x: 24, y: 380, width: cardSize.width, height: cardSize.height)
        let toastWhenMovedAway = SlideCaptureGeometry.floatingToastTopOffset(
            canvasSize: canvas,
            topLeftHUDSize: .zero,
            controlCardFrame: movedLeftFrame
        )
        XCTAssertEqual(toastWhenMovedAway, 14, accuracy: 1e-6)

        // 8. Centered logarithmic gamma slider mapping round-trips cleanly around neutral 1.0
        XCTAssertEqual(ChannelDisplaySetting.normalizedGammaPosition(for: 0.3), 0.0, accuracy: 1e-6)
        XCTAssertEqual(ChannelDisplaySetting.normalizedGammaPosition(for: 1.0), 0.5, accuracy: 1e-6)
        XCTAssertEqual(ChannelDisplaySetting.normalizedGammaPosition(for: 2.5), 1.0, accuracy: 1e-6)
        XCTAssertEqual(ChannelDisplaySetting.gammaValue(forNormalizedPosition: 0.5), 1.0, accuracy: 1e-6)
        XCTAssertEqual(ChannelDisplaySetting.gammaValue(forNormalizedPosition: 0.51, snapToNeutralTolerance: 0.018), 1.0, accuracy: 1e-6)
        for sample in [Float(0.35), 0.6, 0.85, 1.0, 1.35, 1.85, 2.4] {
            let pos = ChannelDisplaySetting.normalizedGammaPosition(for: sample)
            let roundTripped = ChannelDisplaySetting.gammaValue(forNormalizedPosition: pos)
            XCTAssertEqual(roundTripped, sample, accuracy: 1e-5)
        }

        // 9. MRXS emission wavelength parsing handles units & filter cube prefixes
        XCTAssertEqual(MRXSReader.parseWavelengthCenter("527") ?? -1, 527, accuracy: 1e-6)
        XCTAssertEqual(MRXSReader.parseWavelengthCenter("527/20") ?? -1, 527, accuracy: 1e-6)
        XCTAssertEqual(MRXSReader.parseWavelengthCenter("455nm") ?? -1, 455, accuracy: 1e-6)
        XCTAssertEqual(MRXSReader.parseWavelengthCenter("BP 460/50") ?? -1, 460, accuracy: 1e-6)
        XCTAssertEqual(MRXSReader.parseWavelengthCenter("DAPI 461.5±20 nm") ?? -1, 461.5, accuracy: 1e-6)
        XCTAssertNil(MRXSReader.parseWavelengthCenter("0"))
        XCTAssertNil(MRXSReader.parseWavelengthCenter(""))
        XCTAssertNil(MRXSReader.parseWavelengthCenter("N/A"))
    }

    // MARK: - 25. Overwrite Protection, Truncation, ICC, Compression, O(budget) Admission & Small-Box Hit-Testing

    func testSourceSlideOverwriteConflictProtection() throws {
        let slideURL = tempDir.appendingPathComponent("Case01.tiff")
        try Data([0x49, 0x49, 42, 0]).write(to: slideURL)

        // Exact same path
        XCTAssertTrue(SlideCaptureGeometry.conflictsWithSourceSlide(destinationURL: slideURL, sourceURL: slideURL))

        // Symlink pointing to source slide
        let symlinkURL = tempDir.appendingPathComponent("Case01_link.tiff")
        try FileManager.default.createSymbolicLink(at: symlinkURL, withDestinationURL: slideURL)
        XCTAssertTrue(SlideCaptureGeometry.conflictsWithSourceSlide(destinationURL: symlinkURL, sourceURL: slideURL))

        // Hard link pointing to same inode
        let hardlinkURL = tempDir.appendingPathComponent("Case01_hard.tiff")
        try FileManager.default.linkItem(at: slideURL, to: hardlinkURL)
        XCTAssertTrue(SlideCaptureGeometry.conflictsWithSourceSlide(destinationURL: hardlinkURL, sourceURL: slideURL))

        // Distinct snapshot path in the same directory is allowed
        let safeSnapshot = tempDir.appendingPathComponent("Case01_snapshot.tiff")
        XCTAssertFalse(SlideCaptureGeometry.conflictsWithSourceSlide(destinationURL: safeSnapshot, sourceURL: slideURL))

        // MRXS companion directory protection (including new non-existent files inside companion folder)
        let mrxsURL = tempDir.appendingPathComponent("TumorSlide.mrxs")
        let companionDir = tempDir.appendingPathComponent("TumorSlide", isDirectory: true)
        try Data().write(to: mrxsURL)
        try FileManager.default.createDirectory(at: companionDir, withIntermediateDirectories: true)
        let insideCompanion = companionDir.appendingPathComponent("export.tiff")
        XCTAssertTrue(SlideCaptureGeometry.conflictsWithSourceSlide(destinationURL: mrxsURL, sourceURL: mrxsURL))
        XCTAssertTrue(SlideCaptureGeometry.conflictsWithSourceSlide(destinationURL: companionDir, sourceURL: mrxsURL))
        XCTAssertTrue(SlideCaptureGeometry.conflictsWithSourceSlide(destinationURL: insideCompanion, sourceURL: mrxsURL))
        XCTAssertFalse(SlideCaptureGeometry.conflictsWithSourceSlide(
            destinationURL: tempDir.appendingPathComponent("TumorSlide_snapshot.tiff"),
            sourceURL: mrxsURL
        ))
    }

    func testTruncatedTIFFBlockRejectedWhileSparseZeroByteTileAndShortLastStripPreserved() async throws {
        // 1. Truncated uncompressed 16x16 RGB tile (expected 768 bytes, only 120 bytes stored) must throw decodingFailure
        var truncBuilder = SimpleClassicTIFFBuilder()
        truncBuilder.addRawIFD(
            width: 16, height: 16, samples: 3, photo: 2,
            blocks: [Data(repeating: 128, count: 120)],
            tileEdge: 16
        )
        let truncURL = tempDir.appendingPathComponent("truncated_tile.tif")
        try truncBuilder.finalize().write(to: truncURL)
        let truncReader = try OpenLoupeLoader.open(url: truncURL)
        do {
            _ = try await truncReader.readTile(level: 0, col: 0, row: 0, planeGroup: 0)
            XCTFail("Expected truncated TIFF block to throw SlideError.decodingFailure")
        } catch SlideError.decodingFailure {
            // Expected
        }

        // 2. Sparse 0-byte tile must still return nil without error
        var sparseBuilder = SimpleClassicTIFFBuilder()
        sparseBuilder.addRawIFD(
            width: 32, height: 16, samples: 3, photo: 2,
            blocks: [Data(), Data(repeating: 200, count: 16 * 16 * 3)],
            tileEdge: 16
        )
        let sparseURL = tempDir.appendingPathComponent("sparse_tile.tif")
        try sparseBuilder.finalize().write(to: sparseURL)
        let sparseReader = try OpenLoupeLoader.open(url: sparseURL)
        let emptyTile = try await sparseReader.readTile(level: 0, col: 0, row: 0, planeGroup: 0)
        XCTAssertNil(emptyTile)
        let validTile = try await sparseReader.readTile(level: 0, col: 1, row: 0, planeGroup: 0)
        XCTAssertNotNil(validTile)

        // 3. Short last strip (width=16, height=10, rowsPerStrip=8 -> strip 0 has 8 rows, strip 1 has 2 rows) must succeed
        var shortStripBuilder = SimpleClassicTIFFBuilder()
        shortStripBuilder.addRawIFD(
            width: 16, height: 10, samples: 3, photo: 2,
            blocks: [Data(repeating: 90, count: 16 * 8 * 3), Data(repeating: 150, count: 16 * 2 * 3)],
            rowsPerStrip: 8
        )
        let shortStripURL = tempDir.appendingPathComponent("short_last_strip.tif")
        try shortStripBuilder.finalize().write(to: shortStripURL)
        let shortStripReader = try OpenLoupeLoader.open(url: shortStripURL)
        let stripTile = try await shortStripReader.readTile(level: 0, col: 0, row: 0, planeGroup: 0)
        XCTAssertNotNil(stripTile)
    }

    func testBrightfieldEmbeddedDisplayP3ICCProfileConvertsToSRGBAndFluorescenceSkipsICC() async throws {
        let p3Space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.displayP3))
        let p3ICC = try XCTUnwrap(p3Space.copyICCData() as Data?)

        // Brightfield 2-level pyramid: Level 0 has Display P3 Tag 34675, Level 1 omits it (must inherit base ICC)
        let pixelRGB: [UInt8] = [180, 60, 80]
        var lvl0Bytes = Data(capacity: 32 * 32 * 3)
        for _ in 0..<(32 * 32) { lvl0Bytes.append(contentsOf: pixelRGB) }
        var lvl1Bytes = Data(capacity: 16 * 16 * 3)
        for _ in 0..<(16 * 16) { lvl1Bytes.append(contentsOf: pixelRGB) }

        var bfBuilder = SimpleClassicTIFFBuilder()
        bfBuilder.addRawIFD(width: 32, height: 32, samples: 3, photo: 2, blocks: [lvl0Bytes], tileEdge: 32, iccProfile: p3ICC)
        bfBuilder.addRawIFD(width: 16, height: 16, samples: 3, photo: 2, blocks: [lvl1Bytes], tileEdge: 16, iccProfile: nil)
        let bfURL = tempDir.appendingPathComponent("brightfield_p3.tif")
        try bfBuilder.finalize().write(to: bfURL)

        let bfReader = try OpenLoupeLoader.open(url: bfURL)
        XCTAssertEqual(bfReader.metadata.levels.count, 2)

        for levelIdx in 0..<2 {
            let rawTile = try await bfReader.readTile(level: levelIdx, col: 0, row: 0, planeGroup: 0)
            let tile = try XCTUnwrap(rawTile)
            guard case .rgba8(_, _, let rgba) = tile else {
                XCTFail("Expected brightfield RGBA8 tile")
                return
            }
            // Display P3 (180, 60, 80) -> sRGB (~196, ~47, ~78)
            XCTAssertEqual(Int(rgba[0]), 196, accuracy: 3, "Level \(levelIdx) R should convert P3->sRGB")
            XCTAssertEqual(Int(rgba[1]), 47, accuracy: 3, "Level \(levelIdx) G should convert P3->sRGB")
            XCTAssertEqual(Int(rgba[2]), 78, accuracy: 3, "Level \(levelIdx) B should convert P3->sRGB")
            XCTAssertEqual(rgba[3], 255)
        }

        // Fluorescence 3-sample OME-TIFF with Tag 34675 must NOT ColorSync-alter raw sensor intensities
        let omeXML = """
        <?xml version="1.0" encoding="UTF-8"?>
        <OME xmlns="http://www.openmicroscopy.org/Schemas/OME/2016-06">
          <Image ID="Image:0" Name="FluoICC">
            <Pixels ID="Pixels:0" DimensionOrder="XYCZT" Type="uint8" SizeX="16" SizeY="16" SizeC="3" SizeZ="1" SizeT="1">
              <Channel ID="Channel:0" Name="DAPI" SamplesPerPixel="1"/>
              <Channel ID="Channel:1" Name="FITC" SamplesPerPixel="1"/>
              <Channel ID="Channel:2" Name="Cy5" SamplesPerPixel="1"/>
            </Pixels>
          </Image>
        </OME>
        """
        var fluoBuilder = SimpleClassicTIFFBuilder()
        fluoBuilder.addRawIFD(width: 16, height: 16, samples: 1, photo: 1, blocks: [Data(repeating: 180, count: 256)], tileEdge: 16, description: omeXML, iccProfile: p3ICC)
        fluoBuilder.addRawIFD(width: 16, height: 16, samples: 1, photo: 1, blocks: [Data(repeating: 60, count: 256)], tileEdge: 16, iccProfile: p3ICC)
        fluoBuilder.addRawIFD(width: 16, height: 16, samples: 1, photo: 1, blocks: [Data(repeating: 80, count: 256)], tileEdge: 16, iccProfile: p3ICC)
        let fluoURL = tempDir.appendingPathComponent("fluo_p3.ome.tif")
        try fluoBuilder.finalize().write(to: fluoURL)

        let fluoReader = try OpenLoupeLoader.open(url: fluoURL)
        XCTAssertEqual(fluoReader.metadata.colorMode, .fluorescenceMultiChannel)
        let rawCh0 = try await fluoReader.readTile(level: 0, col: 0, row: 0, planeGroup: 0)
        let rawCh1 = try await fluoReader.readTile(level: 0, col: 0, row: 0, planeGroup: 1)
        let ch0 = try XCTUnwrap(rawCh0)
        let ch1 = try XCTUnwrap(rawCh1)
        XCTAssertEqual(ch0.channelPlane(componentIndex: 0)?.data.first, 180)
        XCTAssertEqual(ch1.channelPlane(componentIndex: 0)?.data.first, 60)
        XCTAssertTrue(bfReader.metadata.hasEmbeddedICCProfile)
        XCTAssertFalse(fluoReader.metadata.hasEmbeddedICCProfile)
    }

    func testBrightfieldDisplaySettingClampingParityAndPureWhiteGammaPreservation() {
        let clamped = BrightfieldDisplaySetting(
            brightness: 2.0,
            contrast: 0.1,
            gamma: Float.nan,
            saturation: -5.0,
            applyEmbeddedICCProfile: false
        )
        XCTAssertEqual(clamped.brightness, BrightfieldDisplaySetting.brightnessRange.upperBound, accuracy: 1e-6)
        XCTAssertEqual(clamped.contrast, BrightfieldDisplaySetting.contrastRange.lowerBound, accuracy: 1e-6)
        XCTAssertEqual(clamped.gamma, 1.0, accuracy: 1e-6)
        XCTAssertEqual(clamped.saturation, BrightfieldDisplaySetting.saturationRange.lowerBound, accuracy: 1e-6)
        XCTAssertFalse(clamped.applyEmbeddedICCProfile)
        XCTAssertFalse(clamped.isDefault)
        XCTAssertFalse(clamped.isIdentityColorAdjustment)
        XCTAssertTrue(BrightfieldDisplaySetting.default.isDefault)
        XCTAssertTrue(BrightfieldDisplaySetting.default.isIdentityColorAdjustment)

        // Gamma < 1 darkens H&E midtones while preserving pure white slide glass (1,1,1) and black (0,0,0)
        let darkenMidtones = BrightfieldDisplaySetting(gamma: 0.65)
        let whiteOut = darkenMidtones.apply(to: SIMD3<Float>(1, 1, 1))
        let blackOut = darkenMidtones.apply(to: SIMD3<Float>(0, 0, 0))
        let midOut = darkenMidtones.apply(to: SIMD3<Float>(0.75, 0.40, 0.72))
        XCTAssertEqual(whiteOut.x, 1.0, accuracy: 1e-5)
        XCTAssertEqual(whiteOut.y, 1.0, accuracy: 1e-5)
        XCTAssertEqual(whiteOut.z, 1.0, accuracy: 1e-5)
        XCTAssertEqual(blackOut.x, 0.0, accuracy: 1e-5)
        XCTAssertLessThan(midOut.x, 0.75)
        XCTAssertLessThan(midOut.y, 0.40)

        // Saturation == 0 converts to exact Rec. 709 grayscale
        let mono = BrightfieldDisplaySetting(saturation: 0.0)
        let gray = mono.apply(to: SIMD3<Float>(0.88, 0.30, 0.85))
        let expectedLuma: Float = 0.88 * 0.2126 + 0.30 * 0.7152 + 0.85 * 0.0722
        XCTAssertEqual(gray.x, expectedLuma, accuracy: 1e-4)
        XCTAssertEqual(gray.y, expectedLuma, accuracy: 1e-4)
        XCTAssertEqual(gray.z, expectedLuma, accuracy: 1e-4)

        // Direct property mutation with out-of-range/NaN values must still clamp consistently in apply(to:)
        var mutated = BrightfieldDisplaySetting.default
        mutated.brightness = 5.0
        mutated.contrast = -2.0
        mutated.gamma = Float.nan
        mutated.saturation = Float.infinity
        let mutatedOut = mutated.apply(to: SIMD3<Float>(0.5, 0.5, 0.5))
        let clampedOut = mutated.clamped().apply(to: SIMD3<Float>(0.5, 0.5, 0.5))
        XCTAssertTrue(mutatedOut.x.isFinite && mutatedOut.y.isFinite && mutatedOut.z.isFinite)
        XCTAssertEqual(mutatedOut.x, clampedOut.x, accuracy: 1e-6)
        XCTAssertEqual(mutatedOut.y, clampedOut.y, accuracy: 1e-6)
        XCTAssertEqual(mutatedOut.z, clampedOut.z, accuracy: 1e-6)

        // Exact parity between apply(to:) and LUT-accelerated applyInPlace(rgba:)
        let combined = BrightfieldDisplaySetting(brightness: -0.14, contrast: 1.25, gamma: 0.82, saturation: 0.68)
        let testPixels: [(UInt8, UInt8, UInt8)] = [
            (255, 255, 255),
            (0, 0, 0),
            (224, 120, 222),
            (197, 137, 193),
            (84, 42, 136),
            (240, 210, 235)
        ]
        var buf = Data()
        for p in testPixels { buf.append(contentsOf: [p.0, p.1, p.2, 255]) }
        combined.applyInPlace(rgba: &buf)
        for (idx, p) in testPixels.enumerated() {
            let expected = combined.apply(to: SIMD3<Float>(Float(p.0) / 255.0, Float(p.1) / 255.0, Float(p.2) / 255.0))
            XCTAssertEqual(Int(buf[idx * 4]), Int((expected.x * 255.0).rounded()), accuracy: 1)
            XCTAssertEqual(Int(buf[idx * 4 + 1]), Int((expected.y * 255.0).rounded()), accuracy: 1)
            XCTAssertEqual(Int(buf[idx * 4 + 2]), Int((expected.z * 255.0).rounded()), accuracy: 1)
            XCTAssertEqual(buf[idx * 4 + 3], 255)
        }
    }

    func testBrightfieldICCToggleStripCacheIsolationAndCompositorParity() async throws {
        let p3Space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.displayP3))
        let p3ICC = try XCTUnwrap(p3Space.copyICCData() as Data?)

        // Stripped brightfield TIFF with Display P3 Tag 34675 so we test StripDecodeCache key isolation too
        let pixelRGB: [UInt8] = [180, 60, 80]
        var stripBytes = Data(capacity: 32 * 32 * 3)
        for _ in 0..<(32 * 32) { stripBytes.append(contentsOf: pixelRGB) }

        var builder = SimpleClassicTIFFBuilder()
        builder.addRawIFD(width: 32, height: 32, samples: 3, photo: 2, blocks: [stripBytes], rowsPerStrip: 32, iccProfile: p3ICC)
        let url = tempDir.appendingPathComponent("brightfield_p3_strip.tif")
        try builder.finalize().write(to: url)

        let reader = try OpenLoupeLoader.open(url: url)
        XCTAssertTrue(reader.metadata.hasEmbeddedICCProfile)

        // Read with ICC enabled first (populates stripCache with applyICC=true)
        let rawTileICC = try await reader.readTile(level: 0, col: 0, row: 0, planeGroup: 0, applyEmbeddedICCProfile: true)
        let tileICC = try XCTUnwrap(rawTileICC)
        guard case .rgba8(_, _, let rgbaICC) = tileICC else {
            XCTFail("Expected RGBA8 tile with ICC")
            return
        }
        XCTAssertEqual(Int(rgbaICC[0]), 196, accuracy: 3)
        XCTAssertEqual(Int(rgbaICC[1]), 47, accuracy: 3)

        // Read with ICC disabled immediately after: must NOT return cached ICC-converted strip!
        let rawTileNoICC = try await reader.readTile(level: 0, col: 0, row: 0, planeGroup: 0, applyEmbeddedICCProfile: false)
        let tileRaw = try XCTUnwrap(rawTileNoICC)
        guard case .rgba8(_, _, let rgbaRaw) = tileRaw else {
            XCTFail("Expected RGBA8 tile without ICC")
            return
        }
        XCTAssertEqual(rgbaRaw[0], 180)
        XCTAssertEqual(rgbaRaw[1], 60)
        XCTAssertEqual(rgbaRaw[2], 80)

        // Verify SlideCompositor.renderRegion honors both applyEmbeddedICCProfile=false and brightness/saturation adjustments
        let adjusted = BrightfieldDisplaySetting(
            brightness: -0.15,
            contrast: 1.1,
            gamma: 0.9,
            saturation: 0.5,
            applyEmbeddedICCProfile: false
        )
        let renderedOpt = try await SlideCompositor.renderRegion(
            reader: reader,
            rectInLevel0: CGRect(x: 0, y: 0, width: 32, height: 32),
            outputSize: CGSize(width: 16, height: 16),
            channelSettings: [],
            brightfieldSettings: adjusted,
            includeScaleBar: false
        )
        let rendered = try XCTUnwrap(renderedOpt)
        let (_, _, outRGBA) = try ImageCodec.extractRGBA8(from: rendered, targetColorSpace: SlideCompositor.outputColorSpace)
        let expected = adjusted.apply(to: SIMD3<Float>(180.0 / 255.0, 60.0 / 255.0, 80.0 / 255.0))
        XCTAssertEqual(Int(outRGBA[0]), Int((expected.x * 255.0).rounded()), accuracy: 2)
        XCTAssertEqual(Int(outRGBA[1]), Int((expected.y * 255.0).rounded()), accuracy: 2)
        XCTAssertEqual(Int(outRGBA[2]), Int((expected.z * 255.0).rounded()), accuracy: 2)

        // Verify SlideCompositor.applyBrightfieldDisplay matches renderRegion output from a raw overview
        let rawOverviewOpt = try await SlideCompositor.renderOverview(
            reader: reader,
            channelSettings: [],
            brightfieldSettings: BrightfieldDisplaySetting(applyEmbeddedICCProfile: false),
            maxDimension: 64
        )
        let rawOverview = try XCTUnwrap(rawOverviewOpt)
        let adjustedOverview = try XCTUnwrap(SlideCompositor.applyBrightfieldDisplay(adjusted, to: rawOverview))
        let (_, _, ovRGBA) = try ImageCodec.extractRGBA8(from: adjustedOverview, targetColorSpace: SlideCompositor.outputColorSpace)
        XCTAssertEqual(Int(ovRGBA[0]), Int(outRGBA[0]), accuracy: 1)
        XCTAssertEqual(Int(ovRGBA[1]), Int(outRGBA[1]), accuracy: 1)
        XCTAssertEqual(Int(ovRGBA[2]), Int(outRGBA[2]), accuracy: 1)

        // Verify concurrent ICC on/off reads never cross-contaminate StripDecodeCache
        try await withThrowingTaskGroup(of: (Bool, UInt8, UInt8).self) { group in
            for i in 0..<16 {
                let useICC = (i % 2 == 0)
                group.addTask {
                    let tile = try await reader.readTile(level: 0, col: 0, row: 0, planeGroup: 0, applyEmbeddedICCProfile: useICC)
                    guard case .rgba8(_, _, let rgba)? = tile else {
                        throw SlideError.decodingFailure("Missing RGBA8 tile")
                    }
                    return (useICC, rgba[0], rgba[1])
                }
            }
            for try await (useICC, r, g) in group {
                if useICC {
                    XCTAssertEqual(Int(r), 196, accuracy: 3)
                    XCTAssertEqual(Int(g), 47, accuracy: 3)
                } else {
                    XCTAssertEqual(r, 180)
                    XCTAssertEqual(g, 60)
                }
            }
        }

        // Verify container-ICC JPEG bypass when ignoreEmbeddedColorSpace == true (safe buffer lifetime)
        let jpegData = try Self.makeSinglePixelJPEG(rgba: [180, 60, 80, 255], colorSpace: p3Space)
        XCTAssertTrue(ImageCodec.hasEmbeddedICCProfile(jpegData))
        let (_, _, jpegConverted) = try ImageCodec.decodeToRGBA8(
            jpegData,
            targetColorSpace: SlideCompositor.outputColorSpace,
            ignoreEmbeddedColorSpace: false
        )
        let (_, _, jpegRaw) = try ImageCodec.decodeToRGBA8(
            jpegData,
            targetColorSpace: nil,
            ignoreEmbeddedColorSpace: true
        )
        XCTAssertEqual(Int(jpegConverted[0]), 196, accuracy: 4)
        XCTAssertEqual(Int(jpegRaw[0]), 180, accuracy: 3)
        XCTAssertEqual(Int(jpegRaw[1]), 60, accuracy: 3)

        // Verify tile-embedded JPEG APP2 ICC detection when Tag 34675 and JPEGTables are both absent
        let p3TileJPEG = try Self.makeSolidJPEG(width: 16, height: 16, rgba: [180, 60, 80, 255], colorSpace: p3Space)
        var jpegTileBuilder = SimpleClassicTIFFBuilder()
        jpegTileBuilder.addRawIFD(
            width: 16, height: 16, samples: 3, photo: 6,
            blocks: [p3TileJPEG], tileEdge: 16, compression: 7, iccProfile: nil
        )
        let jpegTileURL = tempDir.appendingPathComponent("brightfield_tile_app2_icc.tif")
        try jpegTileBuilder.finalize().write(to: jpegTileURL)
        let jpegTileReader = try OpenLoupeLoader.open(url: jpegTileURL)
        XCTAssertTrue(jpegTileReader.metadata.hasEmbeddedICCProfile, "Tile-embedded JPEG APP2 ICC must be detected without Tag 34675")
        let jpegTileOnOpt = try await jpegTileReader.readTile(level: 0, col: 0, row: 0, planeGroup: 0, applyEmbeddedICCProfile: true)
        let jpegTileOffOpt = try await jpegTileReader.readTile(level: 0, col: 0, row: 0, planeGroup: 0, applyEmbeddedICCProfile: false)
        guard case .rgba8(_, _, let jtOn)? = jpegTileOnOpt,
              case .rgba8(_, _, let jtOff)? = jpegTileOffOpt else {
            XCTFail("Expected RGBA8 tiles for JPEG APP2 ICC slide")
            return
        }
        XCTAssertEqual(Int(jtOn[0]), 196, accuracy: 4)
        XCTAssertEqual(Int(jtOff[0]), 180, accuracy: 4)
        XCTAssertEqual(Int(jtOff[1]), 60, accuracy: 4)

        // Verify non-ICC brightfield JPEG tile reports hasEmbeddedICCProfile == false
        let plainJPEG = try Self.makeSolidJPEG(width: 16, height: 16, rgba: [180, 60, 80, 255], colorSpace: CGColorSpaceCreateDeviceRGB())
        XCTAssertFalse(ImageCodec.hasEmbeddedICCProfile(plainJPEG))
        var plainBuilder = SimpleClassicTIFFBuilder()
        plainBuilder.addRawIFD(width: 16, height: 16, samples: 3, photo: 6, blocks: [plainJPEG], tileEdge: 16, compression: 7, iccProfile: nil)
        let plainURL = tempDir.appendingPathComponent("brightfield_tile_no_icc.tif")
        try plainBuilder.finalize().write(to: plainURL)
        let plainReader = try OpenLoupeLoader.open(url: plainURL)
        XCTAssertFalse(plainReader.metadata.hasEmbeddedICCProfile)

        // Verify JP2 XLBox (LBox == 1, 64-bit length) colr METH=2 ICC detection
        var colrBody = Data([2, 0, 0]) // METH=2 (Restricted ICC)
        colrBody.append(contentsOf: [0, 0, 0, 0])
        var colrXLBox = Data([0, 0, 0, 1, 0x63, 0x6F, 0x6C, 0x72]) // LBox=1, TBox='colr'
        var colrLen64 = UInt64(16 + colrBody.count).bigEndian
        withUnsafeBytes(of: &colrLen64) { colrXLBox.append(contentsOf: $0) }
        colrXLBox.append(colrBody)
        var jp2hXLBox = Data([0, 0, 0, 1, 0x6A, 0x70, 0x32, 0x68]) // LBox=1, TBox='jp2h'
        var jp2hLen64 = UInt64(16 + colrXLBox.count).bigEndian
        withUnsafeBytes(of: &jp2hLen64) { jp2hXLBox.append(contentsOf: $0) }
        jp2hXLBox.append(colrXLBox)
        var jp2XL = Data([0x00, 0x00, 0x00, 0x0C, 0x6A, 0x50, 0x20, 0x20, 0x0D, 0x0A, 0x87, 0x0A])
        jp2XL.append(jp2hXLBox)
        XCTAssertTrue(ImageCodec.hasEmbeddedICCProfile(jp2XL), "JP2 XLBox (LBox=1) colr METH=2 ICC must be detected")
    }

    func testBrightfieldFloatCompositorParityExtremeStretchAreaAverageAndEmptyBackdrop() async throws {
        // 1. Float bilinear sampling parity under extreme brightness/contrast/gamma (no premature 8-bit quantization):
        // Adjacent black (0) and white (255) pixels magnified 1.5x -> midpoint sample is exact float 0.5.
        // With brightness = -0.5, contrast = 2.0, gamma = 2.5: (0.5 - 0.5)*2 + 0.5 - 0.5 = 0.0 -> output 0 (not ~28).
        var bwRGB = Data(capacity: 2 * 1 * 3)
        bwRGB.append(contentsOf: [0, 0, 0, 255, 255, 255])
        var bwBuilder = SimpleClassicTIFFBuilder()
        bwBuilder.addRawIFD(width: 2, height: 1, samples: 3, photo: 2, blocks: [bwRGB], rowsPerStrip: 1)
        let bwURL = tempDir.appendingPathComponent("brightfield_float_midpoint.tif")
        try bwBuilder.finalize().write(to: bwURL)
        let bwReader = try OpenLoupeLoader.open(url: bwURL)

        let extreme = BrightfieldDisplaySetting(brightness: -0.5, contrast: 2.0, gamma: 2.5, saturation: 1.0)
        let magOpt = try await SlideCompositor.renderRegion(
            reader: bwReader,
            rectInLevel0: CGRect(x: 0, y: 0, width: 2, height: 1),
            outputSize: CGSize(width: 3, height: 1),
            channelSettings: [],
            brightfieldSettings: extreme,
            includeScaleBar: false
        )
        let magImg = try XCTUnwrap(magOpt)
        let (_, _, magRGBA) = try ImageCodec.extractRGBA8(from: magImg, targetColorSpace: SlideCompositor.outputColorSpace)
        // Center pixel (ox = 1) samples exact midpoint x = 1.0 -> fx = 0.5 between 0 and 255 -> float 0.5 -> 0
        XCTAssertEqual(magRGBA[4], 0, "Center interpolated pixel must adjust in float space without premature 8-bit rounding")
        XCTAssertEqual(magRGBA[5], 0)
        XCTAssertEqual(magRGBA[6], 0)

        // 2. Multi-tile renderAreaAverage path + off-slide background parity
        let tileA = Data(repeating: 0, count: 16 * 16 * 3)
        let tileB = Data(repeating: 255, count: 16 * 16 * 3)
        var gridBuilder = SimpleClassicTIFFBuilder()
        gridBuilder.addRawIFD(width: 32, height: 16, samples: 3, photo: 2, blocks: [tileA, tileB], tileEdge: 16)
        let gridURL = tempDir.appendingPathComponent("brightfield_area_avg.tif")
        try gridBuilder.finalize().write(to: gridURL)
        let gridReader = try OpenLoupeLoader.open(url: gridURL)

        // scaleX = 32 / 1 = 32 >= tileWidth / 2 (8) -> exercises renderAreaAverage with 50% black + 50% white = float 0.5
        let areaOpt = try await SlideCompositor.renderRegion(
            reader: gridReader,
            rectInLevel0: CGRect(x: 0, y: 0, width: 32, height: 16),
            outputSize: CGSize(width: 1, height: 1),
            channelSettings: [],
            brightfieldSettings: extreme,
            includeScaleBar: false
        )
        let areaImg = try XCTUnwrap(areaOpt)
        let (_, _, areaRGBA) = try ImageCodec.extractRGBA8(from: areaImg, targetColorSpace: SlideCompositor.outputColorSpace)
        XCTAssertEqual(areaRGBA[0], 0, "Area-average brightfield must adjust in float before 8-bit quantization")
        XCTAssertEqual(areaRGBA[1], 0)
        XCTAssertEqual(areaRGBA[2], 0)

        // Off-slide backdrop must also receive brightfield display adjustment
        let dim = BrightfieldDisplaySetting(brightness: -0.25)
        let offSlideOpt = try await SlideCompositor.renderRegion(
            reader: gridReader,
            rectInLevel0: CGRect(x: 100, y: 100, width: 16, height: 16),
            outputSize: CGSize(width: 8, height: 8),
            channelSettings: [],
            brightfieldSettings: dim,
            includeScaleBar: false
        )
        let offSlideImg = try XCTUnwrap(offSlideOpt)
        let (_, _, offRGBA) = try ImageCodec.extractRGBA8(from: offSlideImg, targetColorSpace: SlideCompositor.outputColorSpace)
        let expectedBG = UInt8((dim.apply(to: SIMD3<Float>(1, 1, 1)).x * 255.0).rounded())
        XCTAssertEqual(Int(offRGBA[0]), Int(expectedBG), accuracy: 1)
        XCTAssertEqual(Int(offRGBA[1]), Int(expectedBG), accuracy: 1)
        XCTAssertEqual(Int(offRGBA[2]), Int(expectedBG), accuracy: 1)
    }

    private static func makeSinglePixelJPEG(rgba: [UInt8], colorSpace: CGColorSpace) throws -> Data {
        try makeSolidJPEG(width: 1, height: 1, rgba: rgba, colorSpace: colorSpace)
    }

    private static func makeSolidJPEG(width: Int, height: Int, rgba: [UInt8], colorSpace: CGColorSpace) throws -> Data {
        var pixels = Data(capacity: width * height * 4)
        for _ in 0..<(width * height) { pixels.append(contentsOf: rgba) }
        let cgImage: CGImage = try pixels.withUnsafeMutableBytes { rawBuf in
            guard let base = rawBuf.baseAddress,
                  let ctx = CGContext(
                    data: base,
                    width: width,
                    height: height,
                    bitsPerComponent: 8,
                    bytesPerRow: width * 4,
                    space: colorSpace,
                    bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.noneSkipLast.rawValue
                  ),
                  let image = ctx.makeImage() else {
                throw SlideError.decodingFailure("Unable to construct test JPEG CGImage")
            }
            return image
        }
        let jpegData = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(jpegData, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw SlideError.ioFailure("Unable to create JPEG destination")
        }
        CGImageDestinationAddImage(dest, cgImage, [kCGImageDestinationLossyCompressionQuality: 1.0] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else {
            throw SlideError.ioFailure("Unable to finalize test JPEG")
        }
        return jpegData as Data
    }

    func testUnsupportedTIFFCompressionFailsImmediatelyOnOpen() throws {
        for code: UInt16 in [34676, 50000] {
            var builder = SimpleClassicTIFFBuilder()
            builder.addRawIFD(
                width: 32, height: 32, samples: 3, photo: 2,
                blocks: [Data(repeating: 0, count: 32)],
                tileEdge: 32,
                compression: code
            )
            let url = tempDir.appendingPathComponent("unsupported_\(code).tif")
            try builder.finalize().write(to: url)
            XCTAssertThrowsError(try OpenLoupeLoader.open(url: url)) { error in
                guard case SlideError.unsupportedCompression = error else {
                    XCTFail("Expected SlideError.unsupportedCompression for code \(code), got \(error)")
                    return
                }
            }
        }
    }

    func testBoundedGPUTileAdmissionMatchesReferenceAndScalesToGiantSingleLevelGrid() {
        let level = PyramidLevel(index: 0, width: 204_800, height: 204_800, downsample: 1.0, tileWidth: 256, tileHeight: 256)
        let meta = SlideMetadata(
            title: "GiantSingleLevel",
            sourceURL: URL(fileURLWithPath: "/tmp/giant.tif"),
            format: .tiff,
            colorMode: .brightfieldRGB,
            levels: [level],
            channels: [
                SlideChannel(id: 0, name: "R", defaultColor: SIMD3<Float>(1, 0, 0), bitDepth: 8, planeGroup: 0, componentIndex: 0)
            ],
            objectiveMagnification: 40,
            micronsPerPixelX: 0.25,
            micronsPerPixelY: 0.25
        )
        let cellCost = SlideGPUTileBudget.estimatedTileBytes(level: level, planeGroup: 0, metadata: meta)

        // 1. Exact parity against brute-force reference on both square grid and thin strip
        for (colRange, rowRange, k) in [(0...19, 0...19, 37), (0...400, 0...1, 45)] {
            let plan = SlideGPUTileBudget.planAdmission(
                primaryLevel: level,
                primaryColRange: colRange,
                primaryRowRange: rowRange,
                fallbackLevel: nil,
                neededGroups: [0],
                metadata: meta,
                frameBudgetBytes: cellCost * k
            )
            let centerCol = (Double(colRange.lowerBound) + Double(colRange.upperBound)) * 0.5
            let centerRow = (Double(rowRange.lowerBound) + Double(rowRange.upperBound)) * 0.5
            var expected: [(row: Int, col: Int, distSq: Double)] = []
            for r in rowRange {
                for c in colRange {
                    let dc = Double(c) - centerCol
                    let dr = Double(r) - centerRow
                    expected.append((r, c, dc * dc + dr * dr))
                }
            }
            expected.sort { lhs, rhs in
                if abs(lhs.distSq - rhs.distSq) > 1e-9 { return lhs.distSq < rhs.distSq }
                if lhs.row != rhs.row { return lhs.row < rhs.row }
                return lhs.col < rhs.col
            }
            let expectedSet = Set(expected.prefix(k).map { GPUTileCell(level: 0, col: $0.col, row: $0.row) })
            XCTAssertEqual(plan.admittedCells, expectedSet)
            XCTAssertTrue(plan.isPrimaryViewportConstrained)
        }

        // 2. Giant 800 x 800 = 640,000-cell viewport with 400-cell budget stays fast and accurate
        let t0 = CFAbsoluteTimeGetCurrent()
        let giantPlan = SlideGPUTileBudget.planAdmission(
            primaryLevel: level,
            primaryColRange: 0...799,
            primaryRowRange: 0...799,
            fallbackLevel: nil,
            neededGroups: [0],
            metadata: meta,
            frameBudgetBytes: cellCost * 400
        )
        let elapsed = CFAbsoluteTimeGetCurrent() - t0
        XCTAssertEqual(giantPlan.admittedCells.count, 400)
        XCTAssertTrue(giantPlan.isPrimaryViewportConstrained)
        XCTAssertTrue(giantPlan.admittedCells.contains(GPUTileCell(level: 0, col: 399, row: 399)))
        XCTAssertTrue(giantPlan.admittedCells.contains(GPUTileCell(level: 0, col: 400, row: 400)))
        XCTAssertLessThan(elapsed, 0.25, "O(budget) tile admission should not stall on 640k-cell grids")
    }

    func testSmallCaptureBoxHitTestingAndScaleBarFitThreshold() {
        // Small 12x12 box on macOS (r=10): center must remain draggable (.inside), corners must pick nearest corner
        let smallMacBox = CGRect(x: 100, y: 100, width: 12, height: 12)
        XCTAssertEqual(SlideCaptureGeometry.hitTestHandle(pointInView: CGPoint(x: 106, y: 106), boxInView: smallMacBox, resizable: true, handleRadius: 10), .inside)
        XCTAssertEqual(SlideCaptureGeometry.hitTestHandle(pointInView: CGPoint(x: 112, y: 112), boxInView: smallMacBox, resizable: true, handleRadius: 10), .bottomRight)
        XCTAssertEqual(SlideCaptureGeometry.hitTestHandle(pointInView: CGPoint(x: 100, y: 100), boxInView: smallMacBox, resizable: true, handleRadius: 10), .topLeft)
        XCTAssertEqual(SlideCaptureGeometry.hitTestHandle(pointInView: CGPoint(x: 112, y: 100), boxInView: smallMacBox, resizable: true, handleRadius: 10), .topRight)
        XCTAssertEqual(SlideCaptureGeometry.hitTestHandle(pointInView: CGPoint(x: 100, y: 112), boxInView: smallMacBox, resizable: true, handleRadius: 10), .bottomLeft)

        // Small 32x32 box on iOS (touch handleRadius=22): center stays .inside, edges & corners stay distinct
        let smallIOSBox = CGRect(x: 200, y: 200, width: 32, height: 32)
        XCTAssertEqual(SlideCaptureGeometry.hitTestHandle(pointInView: CGPoint(x: 216, y: 216), boxInView: smallIOSBox, resizable: true, handleRadius: 22), .inside)
        XCTAssertEqual(SlideCaptureGeometry.hitTestHandle(pointInView: CGPoint(x: 216, y: 200), boxInView: smallIOSBox, resizable: true, handleRadius: 22), .top)
        XCTAssertEqual(SlideCaptureGeometry.hitTestHandle(pointInView: CGPoint(x: 232, y: 232), boxInView: smallIOSBox, resizable: true, handleRadius: 22), .bottomRight)

        // Scale bar fit check mirrors drawScaleBar threshold
        XCTAssertFalse(SlideCompositor.canFitScaleBar(outputWidth: 40, outputHeight: 40, micronsPerPixel: 0.25))
        XCTAssertTrue(SlideCompositor.canFitScaleBar(outputWidth: 1024, outputHeight: 768, micronsPerPixel: 0.25))
        XCTAssertFalse(SlideCompositor.canFitScaleBar(outputWidth: 1024, outputHeight: 768, micronsPerPixel: nil))
    }

    // MARK: - 23. Bilingual Resources, Privacy Manifest & P0/P1/P2 Audit Regressions

    func testBilingualStringsParityInfoPlistAndPrivacyManifest() throws {
        let testFileURL = URL(fileURLWithPath: #filePath)
        let repoRoot = testFileURL
            .deletingLastPathComponent() // OpenLoupeCoreTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // OpenLoupe
        let resourcesDir = repoRoot
            .appendingPathComponent("Sources/OpenLoupeApp/Resources", isDirectory: true)

        let enURL = resourcesDir.appendingPathComponent("en.lproj/Localizable.strings")
        let zhURL = resourcesDir.appendingPathComponent("zh-Hans.lproj/Localizable.strings")
        let enInfoURL = resourcesDir.appendingPathComponent("en.lproj/InfoPlist.strings")
        let zhInfoURL = resourcesDir.appendingPathComponent("zh-Hans.lproj/InfoPlist.strings")
        let macPlistURL = resourcesDir.appendingPathComponent("Info.plist")
        let iosPlistURL = resourcesDir.appendingPathComponent("Info-iOS.plist")
        let privacyURL = resourcesDir.appendingPathComponent("PrivacyInfo.xcprivacy")

        let enDict = try XCTUnwrap(NSDictionary(contentsOf: enURL) as? [String: String])
        let zhDict = try XCTUnwrap(NSDictionary(contentsOf: zhURL) as? [String: String])
        XCTAssertEqual(Set(enDict.keys), Set(zhDict.keys), "en.lproj and zh-Hans.lproj Localizable.strings keys must match exactly")
        XCTAssertGreaterThan(enDict.count, 400)

        let enInfo = try XCTUnwrap(NSDictionary(contentsOf: enInfoURL) as? [String: String])
        let zhInfo = try XCTUnwrap(NSDictionary(contentsOf: zhInfoURL) as? [String: String])
        XCTAssertEqual(Set(enInfo.keys), Set(zhInfo.keys), "en.lproj and zh-Hans.lproj InfoPlist.strings keys must match exactly")

        // Validate every CFBundleTypeName and UTTypeDescription declared in both macOS & iOS plists
        for plistURL in [macPlistURL, iosPlistURL] {
            let plist = try XCTUnwrap(NSDictionary(contentsOf: plistURL) as? [String: Any])
            let docTypes = try XCTUnwrap(plist["CFBundleDocumentTypes"] as? [[String: Any]])
            for entry in docTypes {
                let typeName = try XCTUnwrap(entry["CFBundleTypeName"] as? String)
                XCTAssertNotNil(enInfo[typeName], "Missing EN InfoPlist.strings key for \(typeName)")
                XCTAssertNotNil(zhInfo[typeName], "Missing ZH InfoPlist.strings key for \(typeName)")
            }
            let utTypes = try XCTUnwrap(plist["UTImportedTypeDeclarations"] as? [[String: Any]])
            for entry in utTypes {
                let desc = try XCTUnwrap(entry["UTTypeDescription"] as? String)
                XCTAssertNotNil(enInfo[desc], "Missing EN InfoPlist.strings key for UTTypeDescription \(desc)")
                XCTAssertNotNil(zhInfo[desc], "Missing ZH InfoPlist.strings key for UTTypeDescription \(desc)")
            }
        }

        // Verify iOS Photo Library add description (prevents Share Sheet Save Image TCC crash)
        let iosPlist = try XCTUnwrap(NSDictionary(contentsOf: iosPlistURL) as? [String: Any])
        XCTAssertFalse((iosPlist["NSPhotoLibraryAddUsageDescription"] as? String ?? "").isEmpty)
        XCTAssertNotNil(enInfo["NSPhotoLibraryAddUsageDescription"])
        XCTAssertNotNil(zhInfo["NSPhotoLibraryAddUsageDescription"])

        // Verify PrivacyInfo.xcprivacy declares UserDefaults (CA92.1) & FileTimestamp (C617.1)
        let privacy = try XCTUnwrap(NSDictionary(contentsOf: privacyURL) as? [String: Any])
        XCTAssertEqual(privacy["NSPrivacyTracking"] as? Bool, false)
        let apiTypes = try XCTUnwrap(privacy["NSPrivacyAccessedAPITypes"] as? [[String: Any]])
        var reasonsByCategory: [String: Set<String>] = [:]
        for entry in apiTypes {
            if let cat = entry["NSPrivacyAccessedAPIType"] as? String,
               let reasons = entry["NSPrivacyAccessedAPITypeReasons"] as? [String] {
                reasonsByCategory[cat] = Set(reasons)
            }
        }
        XCTAssertTrue(reasonsByCategory["NSPrivacyAccessedAPICategoryUserDefaults"]?.contains("CA92.1") == true)
        XCTAssertTrue(reasonsByCategory["NSPrivacyAccessedAPICategoryFileTimestamp"]?.contains("C617.1") == true)
        XCTAssertTrue(reasonsByCategory["NSPrivacyAccessedAPICategoryFileTimestamp"]?.contains("3B52.1") == true)

        // Verify positional argument ordering in Chinese MRXS error strings
        let indexTemplate = try XCTUnwrap(zhDict["Index file '%@' was not found inside '%@'."])
        XCTAssertEqual(
            String(format: indexTemplate, "Index.dat", "SlideData"),
            "在“SlideData”中未找到索引文件“Index.dat”。"
        )
        let dataTemplate = try XCTUnwrap(zhDict["Missing MRXS data file '%@' in '%@'."])
        XCTAssertEqual(
            String(format: dataTemplate, "Data0000.dat", "SlideData"),
            "“SlideData”中缺少 MRXS 数据文件“Data0000.dat”。"
        )

        // Verify style hygiene & 64-bit format specifier consistency
        for (key, value) in enDict {
            XCTAssertFalse(key.contains("%d") || value.contains("%d"), "Legacy 32-bit %d specifier in EN key: \(key)")
        }
        for (key, value) in zhDict {
            XCTAssertFalse(value.contains("%d"), "Legacy 32-bit %d specifier in ZH key: \(key)")
            XCTAssertFalse(value.contains("「") || value.contains("」"), "Corner brackets found in ZH value for key: \(key)")
            XCTAssertFalse(value.contains("你"), "Informal '你' found in ZH value for key: \(key)")
            XCTAssertFalse(value.contains("标尺"), "Non-unified '标尺' found in ZH value for key: \(key)")
        }

        // Verify SlideFormat & core messages resolve against a real bundle copy of en/zh-Hans resources
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("OpenLoupeBilingualTest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let bundleURL = tempDir.appendingPathComponent("AppResources.bundle", isDirectory: true)
        try FileManager.default.createDirectory(at: bundleURL.appendingPathComponent("en.lproj", isDirectory: true), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: bundleURL.appendingPathComponent("zh-Hans.lproj", isDirectory: true), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: enURL, to: bundleURL.appendingPathComponent("en.lproj/Localizable.strings"))
        try FileManager.default.copyItem(at: zhURL, to: bundleURL.appendingPathComponent("zh-Hans.lproj/Localizable.strings"))
        let bundle = try XCTUnwrap(Bundle(url: bundleURL))

        XCTAssertEqual(OpenLoupeLocalization.string("Pyramidal TIFF", bundle: bundle, language: .english), "Pyramidal TIFF")
        XCTAssertEqual(OpenLoupeLocalization.string("Pyramidal TIFF", bundle: bundle, language: .zhHans), "金字塔 TIFF")
        XCTAssertEqual(
            OpenLoupeLocalization.string("Output size is too small to include a calibrated scale bar.", bundle: bundle, language: .zhHans),
            "输出尺寸过小，未添加校准比例尺。"
        )

        // Verify EVERY OpenLoupeLocalization.string / .format key in OpenLoupeCore exists in both en and zh-Hans
        let coreDir = repoRoot.appendingPathComponent("Sources/OpenLoupeCore", isDirectory: true)
        let callRegex = try NSRegularExpression(
            pattern: #"OpenLoupeLocalization\.(?:string|format)\(\s*"((?:\\.|[^"\\])*)""#
        )
        let specRegex = try NSRegularExpression(
            pattern: #"%%|%(?:\d+\$)?[-+#0 ]*(?:\d+)?(?:\.\d+)?(?:ll|l|h|hh|z|t|j)?[@dDuUxXoOfeEgGcCsSp]"#
        )
        func normalizedSpecifiers(in template: String) -> [String] {
            let ns = template as NSString
            let matches = specRegex.matches(in: template, range: NSRange(location: 0, length: ns.length))
            return matches.compactMap { m -> String? in
                let raw = ns.substring(with: m.range)
                if raw == "%%" { return nil }
                if let dollar = raw.firstIndex(of: "$") {
                    return "%" + raw[raw.index(after: dollar)...]
                }
                return raw
            }.sorted()
        }
        var coreKeys = Set<String>()
        if let enumerator = FileManager.default.enumerator(at: coreDir, includingPropertiesForKeys: nil) {
            for case let fileURL as URL in enumerator where fileURL.pathExtension == "swift" {
                let source = try String(contentsOf: fileURL, encoding: .utf8)
                let ns = source as NSString
                for match in callRegex.matches(in: source, range: NSRange(location: 0, length: ns.length)) {
                    let rawKey = ns.substring(with: match.range(at: 1))
                    let unescaped = rawKey
                        .replacingOccurrences(of: #"\""#, with: "\"")
                        .replacingOccurrences(of: #"\n"#, with: "\n")
                        .replacingOccurrences(of: #"\\"#, with: "\\")
                    coreKeys.insert(unescaped)
                }
            }
        }
        XCTAssertGreaterThan(coreKeys.count, 50)
        for key in coreKeys.sorted() {
            XCTAssertNotNil(enDict[key], "Missing EN Localizable.strings key for OpenLoupeCore string: \(key)")
            XCTAssertNotNil(zhDict[key], "Missing ZH Localizable.strings key for OpenLoupeCore string: \(key)")
            if let enVal = enDict[key], let zhVal = zhDict[key] {
                XCTAssertEqual(
                    normalizedSpecifiers(in: enVal),
                    normalizedSpecifiers(in: zhVal),
                    "Format specifier mismatch between EN and ZH for key: \(key)"
                )
            }
        }
    }

    func testSafeExportFileProtectionAndSlidedatIniParentDirectoryGuard() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("OpenLoupeSafeExport-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // 1. Direct TIFF source slide overwrite must be rejected before writing any bytes
        let sourceSlide = tempDir.appendingPathComponent("Case01.tiff")
        let originalBytes = Data("ORIGINAL_SLIDE_BYTES".utf8)
        try originalBytes.write(to: sourceSlide)

        XCTAssertThrowsError(
            try SlideCaptureGeometry.writeSafeExportImageData(
                Data("EXPORT_BYTES".utf8),
                in: tempDir,
                preferredStem: "Case01",
                fileExtension: "tiff",
                sourceSlideURL: sourceSlide
            )
        ) { error in
            XCTAssertEqual(error as? SlideCaptureGeometry.SafeExportError, .conflictsWithSourceSlide)
        }
        XCTAssertEqual(try Data(contentsOf: sourceSlide), originalBytes)

        // 1b. Redundant extension in preferredStem must still detect source-slide overwrite
        XCTAssertThrowsError(
            try SlideCaptureGeometry.writeSafeExportImageData(
                Data("EXPORT_BYTES".utf8),
                in: tempDir,
                preferredStem: "Case01.tiff",
                fileExtension: "tiff",
                sourceSlideURL: sourceSlide
            )
        ) { error in
            XCTAssertEqual(error as? SlideCaptureGeometry.SafeExportError, .conflictsWithSourceSlide)
        }
        XCTAssertEqual(try Data(contentsOf: sourceSlide), originalBytes)

        // 2. MRXS opened via .mrxs, folder, OR Slidedat.ini must protect the entire data directory
        let mrxsFile = tempDir.appendingPathComponent("Case02.mrxs")
        let mrxsDir = tempDir.appendingPathComponent("Case02", isDirectory: true)
        let slidedatINI = mrxsDir.appendingPathComponent("Slidedat.ini")
        try FileManager.default.createDirectory(at: mrxsDir, withIntermediateDirectories: true)
        try Data().write(to: mrxsFile)
        try Data("[GENERAL]\n".utf8).write(to: slidedatINI)

        for entryURL in [mrxsFile, mrxsDir, slidedatINI] {
            XCTAssertTrue(
                SlideCaptureGeometry.conflictsWithSourceSlide(
                    destinationURL: mrxsDir.appendingPathComponent("export.png"),
                    sourceURL: entryURL
                ),
                "MRXS data directory must be protected when opened via \(entryURL.lastPathComponent)"
            )
            XCTAssertThrowsError(
                try SlideCaptureGeometry.writeSafeExportImageData(
                    Data("EXPORT".utf8),
                    in: mrxsDir,
                    preferredStem: "export",
                    fileExtension: "png",
                    sourceSlideURL: entryURL
                )
            ) { error in
                XCTAssertEqual(error as? SlideCaptureGeometry.SafeExportError, .conflictsWithSourceSlide)
            }
        }

        // 2b. Symlinked MRXS companion directory must protect the real target directory as well
        let realTargetDir = tempDir.appendingPathComponent("RealMRXSStorage", isDirectory: true)
        try FileManager.default.createDirectory(at: realTargetDir, withIntermediateDirectories: true)
        let symMrxsFile = tempDir.appendingPathComponent("SymCase.mrxs")
        let symCompanionDir = tempDir.appendingPathComponent("SymCase", isDirectory: true)
        try Data().write(to: symMrxsFile)
        try FileManager.default.createSymbolicLink(at: symCompanionDir, withDestinationURL: realTargetDir)
        XCTAssertTrue(
            SlideCaptureGeometry.conflictsWithSourceSlide(
                destinationURL: realTargetDir.appendingPathComponent("capture.png"),
                sourceURL: symMrxsFile
            )
        )

        // 3. Non-conflicting export & sequential capture succeed without clobbering existing sibling files
        let firstExport = try SlideCaptureGeometry.writeSafeExportImageData(
            Data("FIRST".utf8),
            in: tempDir,
            preferredStem: "Case01_snapshot",
            fileExtension: "png",
            sourceSlideURL: sourceSlide
        )
        let secondExport = try SlideCaptureGeometry.writeSafeExportImageData(
            Data("SECOND".utf8),
            in: tempDir,
            preferredStem: "Case01_snapshot",
            fileExtension: "png",
            sourceSlideURL: sourceSlide
        )
        let seq1 = try SlideCaptureGeometry.writeUniqueSequentialImageData(
            Data("SEQ1".utf8),
            in: tempDir,
            stem: "Case01",
            descriptor: "viewport",
            fileExtension: "png",
            sourceSlideURL: sourceSlide
        )
        let seq2 = try SlideCaptureGeometry.writeUniqueSequentialImageData(
            Data("SEQ2".utf8),
            in: tempDir,
            stem: "Case01",
            descriptor: "viewport",
            fileExtension: "png",
            sourceSlideURL: sourceSlide
        )
        XCTAssertEqual(firstExport.lastPathComponent, "Case01_snapshot.png")
        XCTAssertEqual(secondExport.lastPathComponent, "Case01_snapshot_2.png")
        XCTAssertEqual(seq1.lastPathComponent, "Case01_viewport_001.png")
        XCTAssertEqual(seq2.lastPathComponent, "Case01_viewport_002.png")
        XCTAssertEqual(try Data(contentsOf: firstExport), Data("FIRST".utf8))
        XCTAssertEqual(try Data(contentsOf: secondExport), Data("SECOND".utf8))
        XCTAssertEqual(try Data(contentsOf: seq1), Data("SEQ1".utf8))
        XCTAssertEqual(try Data(contentsOf: seq2), Data("SEQ2".utf8))
    }

    func testTruncatedTIFFTileTableMismatchedOMEDimensionsAndNDPIOffsetOverflowSafety() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("OpenLoupeTIFFHardening-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // 1. Truncated TileOffsets / TileByteCounts (32x16 image with 16x16 tiles expects 2 tiles, only 1 provided)
        do {
            let truncatedURL = tempDir.appendingPathComponent("truncated_tiles.tif")
            var data = Data([0x49, 0x49, 42, 0])
            func appendU16(_ v: UInt16) { var le = v.littleEndian; withUnsafeBytes(of: &le) { data.append(contentsOf: $0) } }
            func appendU32(_ v: UInt32) { var le = v.littleEndian; withUnsafeBytes(of: &le) { data.append(contentsOf: $0) } }
            let tileBytes = Data(repeating: 200, count: 16 * 16)
            let ifdOff: UInt32 = 8
            appendU32(ifdOff)
            let entryCount: UInt16 = 10
            let tileDataOff = UInt32(8 + 2 + Int(entryCount) * 12 + 4)
            appendU16(entryCount)
            func entry(_ tag: UInt16, _ type: UInt16, _ count: UInt32, _ val: UInt32) {
                appendU16(tag); appendU16(type); appendU32(count); appendU32(val)
            }
            entry(256, 4, 1, 32)   // ImageWidth = 32 (2 tiles across)
            entry(257, 4, 1, 16)   // ImageLength = 16
            entry(258, 3, 1, 8)    // BitsPerSample
            entry(259, 3, 1, 1)    // Uncompressed
            entry(262, 3, 1, 1)    // BlackIsZero
            entry(277, 3, 1, 1)    // SamplesPerPixel
            entry(322, 4, 1, 16)   // TileWidth
            entry(323, 4, 1, 16)   // TileHeight
            entry(324, 4, 1, tileDataOff)         // ONLY 1 tile offset (truncated!)
            entry(325, 4, 1, UInt32(tileBytes.count)) // ONLY 1 tile byte count (truncated!)
            appendU32(0)
            data.append(tileBytes)
            try data.write(to: truncatedURL)

            let truncatedReader = try TIFFPyramidReader(url: truncatedURL)
            do {
                _ = try await truncatedReader.readTile(level: 0, col: 1, row: 0, planeGroup: 0)
                XCTFail("Expected SlideError.corruptMetadata for truncated tile table")
            } catch SlideError.corruptMetadata {
                // Expected
            }
            do {
                _ = try await SlideCompositor.renderRegion(
                    reader: truncatedReader,
                    rectInLevel0: CGRect(x: 0, y: 0, width: 32, height: 16),
                    outputSize: CGSize(width: 32, height: 16),
                    channelSettings: ChannelDisplaySetting.defaultSettings(for: truncatedReader.metadata.channels),
                    includeScaleBar: false
                )
                XCTFail("Expected renderRegion to reject truncated tile index table instead of silently producing blank tiles")
            } catch SlideError.corruptMetadata {
                // Expected
            }
        }

        // 2. Explicit 0-byte sparse tile (full-length 2-element table with second byteCount == 0) remains valid
        do {
            let sparseURL = tempDir.appendingPathComponent("sparse_tile.tif")
            var data = Data([0x49, 0x49, 42, 0])
            func appendU16(_ v: UInt16) { var le = v.littleEndian; withUnsafeBytes(of: &le) { data.append(contentsOf: $0) } }
            func appendU32(_ v: UInt32) { var le = v.littleEndian; withUnsafeBytes(of: &le) { data.append(contentsOf: $0) } }
            let tileBytes = Data(repeating: 180, count: 16 * 16)
            appendU32(8)
            let entryCount: UInt16 = 10
            let offsetsArrayOff = UInt32(8 + 2 + Int(entryCount) * 12 + 4)
            let countsArrayOff = offsetsArrayOff + 8
            let tileDataOff = countsArrayOff + 8
            appendU16(entryCount)
            func entry(_ tag: UInt16, _ type: UInt16, _ count: UInt32, _ val: UInt32) {
                appendU16(tag); appendU16(type); appendU32(count); appendU32(val)
            }
            entry(256, 4, 1, 32)
            entry(257, 4, 1, 16)
            entry(258, 3, 1, 8)
            entry(259, 3, 1, 1)
            entry(262, 3, 1, 1)
            entry(277, 3, 1, 1)
            entry(322, 4, 1, 16)
            entry(323, 4, 1, 16)
            entry(324, 4, 2, offsetsArrayOff)
            entry(325, 4, 2, countsArrayOff)
            appendU32(0)
            appendU32(tileDataOff); appendU32(0)
            appendU32(UInt32(tileBytes.count)); appendU32(0)
            data.append(tileBytes)
            try data.write(to: sparseURL)

            let reader = try TIFFPyramidReader(url: sparseURL)
            let tile0 = try await reader.readTile(level: 0, col: 0, row: 0, planeGroup: 0)
            let tile1 = try await reader.readTile(level: 0, col: 1, row: 0, planeGroup: 0)
            XCTAssertNotNil(tile0)
            XCTAssertNil(tile1)
        }

        // 3. Mismatched OME-XML SizeX/SizeY vs actual primary IFD must not apply untrusted OME PhysicalSizeX/Y
        do {
            let mismatchURL = tempDir.appendingPathComponent("mismatch.ome.tif")
            let omeXML = """
            <?xml version="1.0" encoding="UTF-8"?>
            <OME xmlns="http://www.openmicroscopy.org/Schemas/OME/2016-06">
              <Image ID="Image:0" Name="Mismatch">
                <Pixels ID="Pixels:0" DimensionOrder="XYCZT" Type="uint8" SizeX="4096" SizeY="4096" SizeC="1" SizeZ="1" SizeT="1" PhysicalSizeX="0.25" PhysicalSizeXUnit="µm" PhysicalSizeY="0.25" PhysicalSizeYUnit="µm">
                  <Channel ID="Channel:0" Name="DAPI" SamplesPerPixel="1"/>
                  <TiffData IFD="0" FirstC="0" FirstZ="0" FirstT="0" PlaneCount="1"/>
                </Pixels>
              </Image>
            </OME>
            """
            let tile = Data(repeating: 99, count: 16 * 16)
            var builder = SimpleClassicTIFFBuilder()
            builder.addStrippedGray8IFD(width: 16, height: 16, pixels: tile, description: omeXML)
            try builder.finalize().write(to: mismatchURL)

            let reader = try TIFFPyramidReader(url: mismatchURL)
            XCTAssertEqual(reader.metadata.baseWidth, 16)
            XCTAssertEqual(reader.metadata.baseHeight, 16)
            XCTAssertNil(reader.metadata.micronsPerPixelX, "Mismatched OME SizeX/SizeY must discard untrusted OME calibration")
            XCTAssertNil(reader.metadata.micronsPerPixelY)
        }

        // 4. Classic TIFF >4 GiB with near-UInt64.max NDPI hi-offset must not trap with integer overflow
        do {
            let sparseHugeURL = tempDir.appendingPathComponent("huge_ndpi_overflow.tif")
            let fd = sparseHugeURL.withUnsafeFileSystemRepresentation { cPath -> Int32 in
                guard let cPath else { return -1 }
                return Darwin.open(cPath, O_CREAT | O_RDWR | O_TRUNC, S_IRUSR | S_IWUSR)
            }
            XCTAssertGreaterThanOrEqual(fd, 0)
            defer { if fd >= 0 { Darwin.close(fd) } }
            // Header: II 42, firstIFDOffset = 0xFFFFFFFC, NDPI hiFirst = 0xFFFFFFFF -> cand = 0xFFFFFFFF_FFFFFFFC (cand + 16 would overflow!)
            var header = Data([0x49, 0x49, 42, 0])
            var lo = UInt32(0xFFFF_FFFC).littleEndian
            var hi = UInt32(0xFFFF_FFFF).littleEndian
            withUnsafeBytes(of: &lo) { header.append(contentsOf: $0) }
            withUnsafeBytes(of: &hi) { header.append(contentsOf: $0) }
            _ = header.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
            // Make sparse file > 4 GiB (0 real blocks allocated on APFS)
            XCTAssertEqual(Darwin.ftruncate(fd, off_t(UInt64(UInt32.max) + 64)), 0)

            // Must throw cleanly (not crash with Swift overflow trap!)
            XCTAssertThrowsError(try TIFFPyramidReader(url: sparseHugeURL))
        }

        // 5. Rotated (Orientation=6) anisotropic OME-TIFF swaps calibration ONCE (raw 0.25x/0.50y -> display 0.50x/0.25y)
        do {
            let rotatedURL = tempDir.appendingPathComponent("rotated_aniso.ome.tif")
            let omeXML = """
            <?xml version="1.0" encoding="UTF-8"?>
            <OME xmlns="http://www.openmicroscopy.org/Schemas/OME/2016-06">
              <Image ID="Image:0" Name="RotatedAniso">
                <Pixels ID="Pixels:0" DimensionOrder="XYCZT" Type="uint8" SizeX="32" SizeY="16" SizeC="1" SizeZ="1" SizeT="1" PhysicalSizeX="0.25" PhysicalSizeXUnit="µm" PhysicalSizeY="0.50" PhysicalSizeYUnit="µm">
                  <Channel ID="Channel:0" Name="DAPI" SamplesPerPixel="1"/>
                  <TiffData IFD="0" FirstC="0" FirstZ="0" FirstT="0" PlaneCount="1"/>
                </Pixels>
              </Image>
            </OME>
            """
            let pixels = Data(repeating: 120, count: 32 * 16)
            var builder = SimpleClassicTIFFBuilder()
            builder.addStrippedGray8IFD(width: 32, height: 16, pixels: pixels, description: omeXML, orientation: 6)
            try builder.finalize().write(to: rotatedURL)

            let reader = try TIFFPyramidReader(url: rotatedURL)
            XCTAssertEqual(reader.metadata.baseWidth, 16)
            XCTAssertEqual(reader.metadata.baseHeight, 32)
            XCTAssertEqual(reader.metadata.micronsPerPixelX ?? 0, 0.50, accuracy: 1e-6)
            XCTAssertEqual(reader.metadata.micronsPerPixelY ?? 0, 0.25, accuracy: 1e-6)
        }

        // 6. Stripped TIFF with truncated StripOffsets/StripByteCounts throws corruptMetadata instead of silent blanks
        do {
            let truncStripURL = tempDir.appendingPathComponent("truncated_strips.tif")
            var data = Data([0x49, 0x49, 42, 0])
            func appendU16(_ v: UInt16) { var le = v.littleEndian; withUnsafeBytes(of: &le) { data.append(contentsOf: $0) } }
            func appendU32(_ v: UInt32) { var le = v.littleEndian; withUnsafeBytes(of: &le) { data.append(contentsOf: $0) } }
            let strip0 = Data(repeating: 150, count: 16 * 8)
            appendU32(8)
            let entryCount: UInt16 = 9
            let stripOff = UInt32(8 + 2 + Int(entryCount) * 12 + 4)
            appendU16(entryCount)
            func entry(_ tag: UInt16, _ type: UInt16, _ count: UInt32, _ val: UInt32) {
                appendU16(tag); appendU16(type); appendU32(count); appendU32(val)
            }
            entry(256, 4, 1, 16)       // ImageWidth = 16
            entry(257, 4, 1, 16)       // ImageLength = 16 (expects 2 strips with RowsPerStrip=8)
            entry(258, 3, 1, 8)        // BitsPerSample
            entry(259, 3, 1, 1)        // Uncompressed
            entry(262, 3, 1, 1)        // BlackIsZero
            entry(273, 4, 1, stripOff) // ONLY 1 StripOffset (truncated!)
            entry(277, 3, 1, 1)        // SamplesPerPixel
            entry(278, 4, 1, 8)        // RowsPerStrip = 8
            entry(279, 4, 1, UInt32(strip0.count)) // ONLY 1 StripByteCount (truncated!)
            appendU32(0)
            data.append(strip0)
            try data.write(to: truncStripURL)

            let reader = try TIFFPyramidReader(url: truncStripURL)
            do {
                _ = try await reader.readTile(level: 0, col: 0, row: 0, planeGroup: 0)
                XCTFail("Expected SlideError.corruptMetadata for truncated strip table")
            } catch SlideError.corruptMetadata {
                // Expected
            }
        }

        // 7. Out-of-order NDPI mcuStarts must not trap with UInt64 overflow
        do {
            let badNDPIURL = tempDir.appendingPathComponent("bad_mcu_order.ndpi")
            let jpeg = try makeJPEG(width: 64, height: 64, r: 200, g: 160, b: 180)
            var builder = SimpleClassicTIFFBuilder()
            // Descending mcuStarts previously triggered `&-` wrap + `+ shift` UInt64 overflow
            builder.addStrippedNDPIWithMcuStarts(
                width: 64,
                height: 64,
                strip: jpeg,
                mcuStarts: [120, 4],
                xResCm: 40_000,
                sourceLens: 40
            )
            try builder.finalize().write(to: badNDPIURL)

            let reader = try TIFFPyramidReader(url: badNDPIURL)
            // Must decode cleanly via safe fallback without overflowing/trapping
            let tile = try await reader.readTile(level: 0, col: 0, row: 0, planeGroup: 0)
            XCTAssertNotNil(tile)
        }
    }

    func testAbbreviateUserHomePathOnlyMatchesCurrentUser() {
        XCTAssertEqual(
            SlideCaptureGeometry.abbreviateUserHomePath("/Users/alice/Desktop/Figures", username: "alice"),
            "~/Desktop/Figures"
        )
        XCTAssertEqual(
            SlideCaptureGeometry.abbreviateUserHomePath("/Users/alice", username: "alice"),
            "~"
        )
        XCTAssertEqual(
            SlideCaptureGeometry.abbreviateUserHomePath("/Users/Shared/Figures", username: "alice"),
            "/Users/Shared/Figures"
        )
        XCTAssertEqual(
            SlideCaptureGeometry.abbreviateUserHomePath("/Users/bob/Desktop", username: "alice"),
            "/Users/bob/Desktop"
        )
        XCTAssertEqual(
            SlideCaptureGeometry.abbreviateUserHomePath("/Volumes/SSD/Slides", username: "alice"),
            "/Volumes/SSD/Slides"
        )
    }

    // MARK: - Dual-Model Audit Regressions (OL-02, OL-04, OL-05, OL-06, OL-07, OL-09)

    func testDualModelAuditRegressions_DeflateBudget_MRXSHardening_SaveDestinationGuard() async throws {
        // OL-02: Deflate bomb exceeding expectedBytes budget fails fast without OOM
        let zeros = Data(repeating: 0, count: 512 * 1024)
        let compressed = try (zeros as NSData).compressed(using: .zlib) as Data
        var zlibWrapped = Data([0x78, 0x9C])
        zlibWrapped.append(compressed)
        XCTAssertThrowsError(try ImageCodec.decompressZlib(zlibWrapped, expectedBytes: 1024))

        // OL-04: MRXS Slidedat.ini declaring 32768x32768 single tile is rejected at open time
        let giantDir = tempDir.appendingPathComponent("MRXS_GiantTile", isDirectory: true)
        try FileManager.default.createDirectory(at: giantDir, withIntermediateDirectories: true)
        let giantINI = """
        [GENERAL]
        SLIDE_ID = GIANT00000000001
        SLIDE_VERSION = 01.09
        SLIDE_TYPE = SLIDE_TYPE_BRIGHTFIELD
        IMAGENUMBER_X = 1
        IMAGENUMBER_Y = 1
        [HIERARCHICAL]
        INDEXFILE = Index.dat
        HIER_COUNT = 1
        HIER_0_NAME = Slide zoom level
        HIER_0_COUNT = 1
        HIER_0_VAL_0_SECTION = LAYER_0_LEVEL_0_SECTION
        NONHIER_COUNT = 0
        [DATAFILE]
        FILE_COUNT = 1
        FILE_0 = Data0000.dat
        [LAYER_0_LEVEL_0_SECTION]
        DIGITIZER_WIDTH = 32768
        DIGITIZER_HEIGHT = 32768
        IMAGE_CONCAT_FACTOR = 0
        """
        try giantINI.data(using: .utf8)!.write(to: giantDir.appendingPathComponent("Slidedat.ini"))
        try Data().write(to: giantDir.appendingPathComponent("Data0000.dat"))
        try buildMRXSIndexDat(slideID: "GIANT00000000001", hierRecords: [[]], nonHierRecords: []).write(to: giantDir.appendingPathComponent("Index.dat"))
        XCTAssertThrowsError(try MRXSReader(url: giantDir))

        // OL-05: Truncated / cyclic MRXS Index.dat page throws corruptIndex instead of silently returning blank tiles
        let corruptDir = tempDir.appendingPathComponent("MRXS_CorruptIndex", isDirectory: true)
        try FileManager.default.createDirectory(at: corruptDir, withIntermediateDirectories: true)
        let smallINI = giantINI
            .replacingOccurrences(of: "GIANT00000000001", with: "CORRUPT000000001")
            .replacingOccurrences(of: "32768", with: "64")
        try smallINI.data(using: .utf8)!.write(to: corruptDir.appendingPathComponent("Slidedat.ini"))
        try Data(count: 64).write(to: corruptDir.appendingPathComponent("Data0000.dat"))
        let goodIdx = buildMRXSIndexDat(slideID: "CORRUPT000000001", hierRecords: [[(0, 0, 16, 0)]], nonHierRecords: [])
        let truncatedIdx = goodIdx.prefix(goodIdx.count - 8)
        try truncatedIdx.write(to: corruptDir.appendingPathComponent("Index.dat"))
        XCTAssertThrowsError(try MRXSReader(url: corruptDir))

        // OL-06: Non-stitched MRXS preserves anisotropic downsampleY
        let anisoDir = tempDir.appendingPathComponent("MRXS_Aniso", isDirectory: true)
        try FileManager.default.createDirectory(at: anisoDir, withIntermediateDirectories: true)
        let anisoINI = """
        [GENERAL]
        SLIDE_ID = ANISO00000000001
        SLIDE_VERSION = 01.09
        SLIDE_TYPE = SLIDE_TYPE_BRIGHTFIELD
        IMAGENUMBER_X = 2
        IMAGENUMBER_Y = 2
        [HIERARCHICAL]
        INDEXFILE = Index.dat
        HIER_COUNT = 1
        HIER_0_NAME = Slide zoom level
        HIER_0_COUNT = 2
        HIER_0_VAL_0_SECTION = LAYER_0_LEVEL_0_SECTION
        HIER_0_VAL_1_SECTION = LAYER_0_LEVEL_1_SECTION
        NONHIER_COUNT = 0
        [DATAFILE]
        FILE_COUNT = 1
        FILE_0 = Data0000.dat
        [LAYER_0_LEVEL_0_SECTION]
        DIGITIZER_WIDTH = 64
        DIGITIZER_HEIGHT = 128
        IMAGE_CONCAT_FACTOR = 0
        [LAYER_0_LEVEL_1_SECTION]
        DIGITIZER_WIDTH = 64
        DIGITIZER_HEIGHT = 64
        IMAGE_CONCAT_FACTOR = 1
        """
        try anisoINI.data(using: .utf8)!.write(to: anisoDir.appendingPathComponent("Slidedat.ini"))
        try Data(count: 64).write(to: anisoDir.appendingPathComponent("Data0000.dat"))
        try buildMRXSIndexDat(slideID: "ANISO00000000001", hierRecords: [[], []], nonHierRecords: []).write(to: anisoDir.appendingPathComponent("Index.dat"))
        let anisoReader = try MRXSReader(url: anisoDir)
        XCTAssertEqual(anisoReader.metadata.levels.count, 2)
        XCTAssertEqual(anisoReader.metadata.levels[1].downsample, 2.0, accuracy: 1e-6)
        XCTAssertEqual(anisoReader.metadata.levels[1].downsampleY, 4.0, accuracy: 1e-6)

        // OL-07: Post-confirmation save guard refuses to clobber a file that appeared or changed since confirmation
        let saveDir = tempDir.appendingPathComponent("SaveGuard", isDirectory: true)
        try FileManager.default.createDirectory(at: saveDir, withIntermediateDirectories: true)
        let newDest = saveDir.appendingPathComponent("export_new.png")
        let snapMissing = SlideCompositor.ExportDestinationSnapshot.capture(for: newDest)
        XCTAssertFalse(snapMissing.existedAtConfirmation)
        let intruder = Data("OTHER_APP_FILE".utf8)
        try intruder.write(to: newDest)
        XCTAssertThrowsError(try SlideCompositor.writeEncodedImageAtomically(Data("MY_EXPORT".utf8), to: newDest, expectedDestination: snapMissing))
        XCTAssertEqual(try Data(contentsOf: newDest), intruder)

        let existingDest = saveDir.appendingPathComponent("export_existing.png")
        try Data("OLD_VERSION".utf8).write(to: existingDest)
        let snapExisting = SlideCompositor.ExportDestinationSnapshot.capture(for: existingDest)
        XCTAssertTrue(snapExisting.existedAtConfirmation)
        try FileManager.default.removeItem(at: existingDest)
        try Data("REPLACED_BY_OTHER".utf8).write(to: existingDest)
        XCTAssertThrowsError(try SlideCompositor.writeEncodedImageAtomically(Data("MY_EXPORT".utf8), to: existingDest, expectedDestination: snapExisting))
        XCTAssertEqual(try Data(contentsOf: existingDest), Data("REPLACED_BY_OTHER".utf8))

        // OL-09: Symlinked Slidedat.ini pointing outside MRXS directory is rejected
        let escapeDir = tempDir.appendingPathComponent("MRXS_SymlinkEscape", isDirectory: true)
        try FileManager.default.createDirectory(at: escapeDir, withIntermediateDirectories: true)
        let outsideINI = tempDir.appendingPathComponent("outside_slidedat.ini")
        try anisoINI.data(using: .utf8)!.write(to: outsideINI)
        try FileManager.default.createSymbolicLink(at: escapeDir.appendingPathComponent("Slidedat.ini"), withDestinationURL: outsideINI)
        try Data(count: 64).write(to: escapeDir.appendingPathComponent("Data0000.dat"))
        try buildMRXSIndexDat(slideID: "ANISO00000000001", hierRecords: [[], []], nonHierRecords: []).write(to: escapeDir.appendingPathComponent("Index.dat"))
        XCTAssertThrowsError(try MRXSReader(url: escapeDir))

        // OL-02 R2: PackBits never exceeds expectedBytes even on a single 128-byte repeat run
        let repeat128 = Data([UInt8(bitPattern: Int8(-127)), 0xAB, UInt8(bitPattern: Int8(-127)), 0xCD])
        let pbCapped = ImageCodec.decompressPackBits(repeat128, expectedBytes: 5)
        XCTAssertEqual(pbCapped.count, 5)
        XCTAssertEqual(pbCapped, Data(repeating: 0xAB, count: 5))

        // OL-05 R2: Truncated Index.dat hierarchy pointer table throws corruptIndex in strict mode
        let truncPtrDir = tempDir.appendingPathComponent("MRXS_TruncPtrTable", isDirectory: true)
        try FileManager.default.createDirectory(at: truncPtrDir, withIntermediateDirectories: true)
        try anisoINI.data(using: .utf8)!.write(to: truncPtrDir.appendingPathComponent("Slidedat.ini"))
        try Data(count: 64).write(to: truncPtrDir.appendingPathComponent("Data0000.dat"))
        // Build an Index.dat whose hier_root only contains 1 record pointer instead of 2 zoom levels.
        let oneRecIdx = buildMRXSIndexDat(slideID: "ANISO00000000001", hierRecords: [[]], nonHierRecords: [])
        let headerOnlyIdx = oneRecIdx.prefix(oneRecIdx.count - 4)
        try headerOnlyIdx.write(to: truncPtrDir.appendingPathComponent("Index.dat"))
        XCTAssertThrowsError(try MRXSReader(url: truncPtrDir))

        // OL-05 R2: Sparse multi-filter MRXS where FilterLevel_3 only has L1 tiles must NOT steal FilterLevel_2's L0 slot
        let sparseFluoDir = tempDir.appendingPathComponent("MRXS_SparseFilterGroups", isDirectory: true)
        try FileManager.default.createDirectory(at: sparseFluoDir, withIntermediateDirectories: true)
        let sparseINI = """
        [GENERAL]
        SLIDE_ID = SPARSE0000000001
        SLIDE_VERSION = 01.09
        SLIDE_TYPE = SLIDE_TYPE_FLUORESCENCE
        IMAGENUMBER_X = 1
        IMAGENUMBER_Y = 1
        [HIERARCHICAL]
        INDEXFILE = Index.dat
        HIER_COUNT = 2
        HIER_0_NAME = Slide zoom level
        HIER_0_COUNT = 2
        HIER_0_VAL_0_SECTION = L0
        HIER_0_VAL_1_SECTION = L1
        HIER_1_NAME = Slide filter level
        HIER_1_COUNT = 4
        HIER_1_VAL_0 = FilterLevel_0
        HIER_1_VAL_0_SECTION = FILTER_0
        HIER_1_VAL_1 = FilterLevel_1
        HIER_1_VAL_2 = FilterLevel_2
        HIER_1_VAL_2_SECTION = FILTER_1
        HIER_1_VAL_3 = FilterLevel_3
        HIER_1_VAL_3_SECTION = FILTER_2
        NONHIER_COUNT = 0
        [DATAFILE]
        FILE_COUNT = 1
        FILE_0 = Data0000.dat
        [L0]
        DIGITIZER_WIDTH = 16
        DIGITIZER_HEIGHT = 16
        IMAGE_CONCAT_FACTOR = 0
        [L1]
        DIGITIZER_WIDTH = 16
        DIGITIZER_HEIGHT = 16
        IMAGE_CONCAT_FACTOR = 1
        [FILTER_0]
        FILTER_NAME = DAPI
        STORING_CHANNEL_NUMBER = 0
        DATA_IN_THIS_FILTER_LEVEL = FilterLevel_0
        [FILTER_1]
        FILTER_NAME = FITC
        STORING_CHANNEL_NUMBER = 0
        DATA_IN_THIS_FILTER_LEVEL = FilterLevel_2
        [FILTER_2]
        FILTER_NAME = TRITC
        STORING_CHANNEL_NUMBER = 0
        DATA_IN_THIS_FILTER_LEVEL = FilterLevel_3
        """
        try sparseINI.data(using: .utf8)!.write(to: sparseFluoDir.appendingPathComponent("Slidedat.ini"))
        // Write two distinguishable 16x16 PNGs into Data0000.dat
        func makeSolidPNG(r: UInt8, g: UInt8, b: UInt8) throws -> Data {
            var px = Data(count: 16 * 16 * 4)
            for i in 0..<(16 * 16) {
                px[i * 4] = r; px[i * 4 + 1] = g; px[i * 4 + 2] = b; px[i * 4 + 3] = 255
            }
            let cs = CGColorSpaceCreateDeviceRGB()
            let ctx = CGContext(data: nil, width: 16, height: 16, bitsPerComponent: 8, bytesPerRow: 64, space: cs,
                                bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.noneSkipLast.rawValue)!
            _ = px.withUnsafeBytes { memcpy(ctx.data!, $0.baseAddress!, 16 * 16 * 4) }
            let cg = ctx.makeImage()!
            let out = NSMutableData()
            let dst = CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil)!
            CGImageDestinationAddImage(dst, cg, nil)
            XCTAssertTrue(CGImageDestinationFinalize(dst))
            return out as Data
        }
        let pngA = try makeSolidPNG(r: 200, g: 0, b: 0)
        let pngB = try makeSolidPNG(r: 0, g: 150, b: 0)
        let pngC = try makeSolidPNG(r: 0, g: 0, b: 90)
        var datBlob = Data()
        let offA = UInt32(datBlob.count); datBlob.append(pngA)
        let offB = UInt32(datBlob.count); datBlob.append(pngB)
        let offC = UInt32(datBlob.count); datBlob.append(pngC)
        try datBlob.write(to: sparseFluoDir.appendingPathComponent("Data0000.dat"))
        // 4 filter slots * 2 zoom levels = 8 hier records:
        // slot 0 (FilterLevel_0): L0=pngA, L1=[]
        // slot 1 (FilterLevel_1): empty
        // slot 2 (FilterLevel_2): L0=pngB, L1=[]
        // slot 3 (FilterLevel_3): L0=[], L1=pngC
        let sparseIdx = buildMRXSIndexDat(
            slideID: "SPARSE0000000001",
            hierRecords: [
                [(0, offA, UInt32(pngA.count), 0)], [],
                [], [],
                [(0, offB, UInt32(pngB.count), 0)], [],
                [], [(0, offC, UInt32(pngC.count), 0)],
            ],
            nonHierRecords: []
        )
        try sparseIdx.write(to: sparseFluoDir.appendingPathComponent("Index.dat"))
        let sparseReader = try MRXSReader(url: sparseFluoDir)
        let g2L0 = try await sparseReader.readTile(level: 0, col: 0, row: 0, planeGroup: 2)
        XCTAssertNil(g2L0, "OL-05 R2: FilterLevel_3 stole FilterLevel_2's L0 tile!")
        let g2L1 = try await sparseReader.readTile(level: 1, col: 0, row: 0, planeGroup: 2)
        XCTAssertNotNil(g2L1, "OL-05 R2: FilterLevel_3 missed its own L1 tile!")
    }

    func testAuditP1Regressions_SparseFirstMRXS_OMETiffOrderAndStride_InPlaceExport_JPEGDims() async throws {
        // 1. MRXS sparse non-zero first active filter (FilterLevel_2 & FilterLevel_3; slot 0 has decoy 200, slot 2 has 150)
        func makeSolidPNG(r: UInt8, g: UInt8, b: UInt8, size: Int = 16) throws -> Data {
            var px = [UInt8](repeating: 255, count: size * size * 4)
            for i in 0..<(size * size) { px[i * 4] = r; px[i * 4 + 1] = g; px[i * 4 + 2] = b }
            let cs = CGColorSpace(name: CGColorSpace.sRGB)!
            let ctx = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: size * 4, space: cs,
                                bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.noneSkipLast.rawValue)!
            _ = px.withUnsafeBytes { memcpy(ctx.data!, $0.baseAddress!, size * size * 4) }
            let cg = ctx.makeImage()!
            let out = NSMutableData()
            let dst = CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil)!
            CGImageDestinationAddImage(dst, cg, nil)
            XCTAssertTrue(CGImageDestinationFinalize(dst))
            return out as Data
        }
        let sparseFirstDir = tempDir.appendingPathComponent("MRXS_SparseFirst", isDirectory: true)
        try FileManager.default.createDirectory(at: sparseFirstDir, withIntermediateDirectories: true)
        let sparseFirstIni = """
        [GENERAL]
        SLIDE_ID = SPARSEFIRST00001
        SLIDE_TYPE = SLIDE_TYPE_FLUORESCENCE
        IMAGENUMBER_X = 1
        IMAGENUMBER_Y = 1
        IMAGE_NUMBER_OF_ZOOMLEVELS = 2
        [HIERARCHICAL]
        HIER_COUNT = 2
        HIER_0_NAME = Slide zoom level
        HIER_0_COUNT = 2
        HIER_0_VAL_0 = ZoomLevel_0
        HIER_0_VAL_1 = ZoomLevel_1
        HIER_0_VAL_0_SECTION = LAYER_0_LEVEL_0_SECTION
        HIER_0_VAL_1_SECTION = LAYER_0_LEVEL_1_SECTION
        HIER_1_NAME = Slide filter level
        HIER_1_COUNT = 4
        HIER_1_VAL_0 = FilterLevel_0
        HIER_1_VAL_1 = FilterLevel_1
        HIER_1_VAL_2 = FilterLevel_2
        HIER_1_VAL_2_SECTION = FILTER_0
        HIER_1_VAL_3 = FilterLevel_3
        HIER_1_VAL_3_SECTION = FILTER_1
        [LAYER_0_LEVEL_0_SECTION]
        DIGITIZER_WIDTH = 16
        DIGITIZER_HEIGHT = 16
        IMAGE_CONCAT_FACTOR = 0
        IMAGE_FORMAT = PNG
        [LAYER_0_LEVEL_1_SECTION]
        DIGITIZER_WIDTH = 16
        DIGITIZER_HEIGHT = 16
        IMAGE_CONCAT_FACTOR = 1
        IMAGE_FORMAT = PNG
        [DATAFILE]
        FILE_COUNT = 1
        FILE_0 = Data0000.dat
        [FILTER_0]
        FILTER_NAME = FITC
        DATA_IN_THIS_FILTER_LEVEL = FilterLevel_2
        STORING_CHANNEL_NUMBER = 0
        [FILTER_1]
        FILTER_NAME = Cy5
        DATA_IN_THIS_FILTER_LEVEL = FilterLevel_3
        STORING_CHANNEL_NUMBER = 0
        """
        try sparseFirstIni.write(to: sparseFirstDir.appendingPathComponent("Slidedat.ini"), atomically: true, encoding: .utf8)
        let decoySlot0 = try makeSolidPNG(r: 200, g: 0, b: 0)
        let trueSlot2 = try makeSolidPNG(r: 150, g: 0, b: 0)
        let trueSlot3 = try makeSolidPNG(r: 90, g: 0, b: 0)
        var datBlob = Data()
        let off0 = UInt32(datBlob.count); datBlob.append(decoySlot0)
        let off2 = UInt32(datBlob.count); datBlob.append(trueSlot2)
        let off3 = UInt32(datBlob.count); datBlob.append(trueSlot3)
        try datBlob.write(to: sparseFirstDir.appendingPathComponent("Data0000.dat"))
        let idxWithDecoy = buildMRXSIndexDat(
            slideID: "SPARSEFIRST00001",
            hierRecords: [
                [(0, off0, UInt32(decoySlot0.count), 0)], [],
                [], [],
                [(0, off2, UInt32(trueSlot2.count), 0)], [],
                [(0, off3, UInt32(trueSlot3.count), 0)], []
            ],
            nonHierRecords: []
        )
        try idxWithDecoy.write(to: sparseFirstDir.appendingPathComponent("Index.dat"))
        let sfReader = try MRXSReader(url: sparseFirstDir)
        let fitcTile = try await sfReader.readTile(level: 0, col: 0, row: 0, planeGroup: 0)
        XCTAssertEqual(fitcTile?.channelPlane(componentIndex: 0)?.data[0], 150,
                       "First active sparse FilterLevel_2 must read slot 2 (150), not physical slot 0 (200)")
        let cy5Tile = try await sfReader.readTile(level: 0, col: 0, row: 0, planeGroup: 1)
        XCTAssertEqual(cy5Tile?.channelPlane(componentIndex: 0)?.data[0], 90)

        // Also verify slot 0 completely empty still loads FilterLevel_2 cleanly
        let idxEmptySlot0 = buildMRXSIndexDat(
            slideID: "SPARSEFIRST00001",
            hierRecords: [
                [], [],
                [], [],
                [(0, off2, UInt32(trueSlot2.count), 0)], [],
                [(0, off3, UInt32(trueSlot3.count), 0)], []
            ],
            nonHierRecords: []
        )
        try idxEmptySlot0.write(to: sparseFirstDir.appendingPathComponent("Index.dat"))
        let sfReaderEmpty0 = try MRXSReader(url: sparseFirstDir)
        let fitcTile2 = try await sfReaderEmpty0.readTile(level: 0, col: 0, row: 0, planeGroup: 0)
        XCTAssertEqual(fitcTile2?.channelPlane(componentIndex: 0)?.data[0], 150)

        // 2. Flat OME-TIFF with reordered explicit TiffData must NOT infer unmapped downsampled IFDs that swap channels
        let reorderedOMEURL = tempDir.appendingPathComponent("ReorderedExplicit.ome.tif")
        let reorderedOME = """
        <?xml version="1.0" encoding="UTF-8"?>
        <OME xmlns="http://www.openmicroscopy.org/Schemas/OME/2016-06">
          <Image ID="Image:0" Name="Swapped">
            <Pixels ID="Pixels:0" DimensionOrder="XYCZT" Type="uint8" SizeX="16" SizeY="16" SizeC="2" SizeZ="1" SizeT="1">
              <Channel ID="Channel:0:0" Name="Red" EmissionWavelength="620"/>
              <Channel ID="Channel:0:1" Name="Green" EmissionWavelength="520"/>
              <TiffData IFD="1" FirstC="0" FirstZ="0" FirstT="0" PlaneCount="1"/>
              <TiffData IFD="0" FirstC="1" FirstZ="0" FirstT="0" PlaneCount="1"/>
            </Pixels>
          </Image>
        </OME>
        """
        var reorderedBuilder = SimpleClassicTIFFBuilder()
        reorderedBuilder.addStrippedGray8IFD(width: 16, height: 16, pixels: Data(repeating: 10, count: 256), description: reorderedOME)
        reorderedBuilder.addStrippedGray8IFD(width: 16, height: 16, pixels: Data(repeating: 220, count: 256), description: nil)
        reorderedBuilder.addStrippedGray8IFD(width: 8, height: 8, pixels: Data(repeating: 10, count: 64), description: nil)
        reorderedBuilder.addStrippedGray8IFD(width: 8, height: 8, pixels: Data(repeating: 220, count: 64), description: nil)
        try reorderedBuilder.finalize().write(to: reorderedOMEURL)
        let reorderedReader = try OpenLoupeLoader.open(url: reorderedOMEURL)
        XCTAssertEqual(reorderedReader.metadata.levels.count, 1,
                       "Explicit TiffData OME-TIFF must not infer flat downsampled levels in raw IFD order")
        let l0Red = try await reorderedReader.readTile(level: 0, col: 0, row: 0, planeGroup: 0)
        let l0Green = try await reorderedReader.readTile(level: 0, col: 0, row: 0, planeGroup: 1)
        XCTAssertEqual(l0Red?.channelPlane(componentIndex: 0)?.data[0], 220)
        XCTAssertEqual(l0Green?.channelPlane(componentIndex: 0)?.data[0], 10)

        // 3. Incomplete OME-TIFF (XYZCT, SizeZ=2, SizeC=2, only 2 IFDs) must fail instead of turning Z-slices into channels
        let incompleteZURL = tempDir.appendingPathComponent("IncompleteXYZCT.ome.tif")
        let incompleteZOME = """
        <?xml version="1.0" encoding="UTF-8"?>
        <OME xmlns="http://www.openmicroscopy.org/Schemas/OME/2016-06">
          <Image ID="Image:0" Name="TruncatedZ">
            <Pixels ID="Pixels:0" DimensionOrder="XYZCT" Type="uint8" SizeX="16" SizeY="16" SizeC="2" SizeZ="2" SizeT="1">
              <Channel ID="Channel:0:0" Name="Red" EmissionWavelength="620"/>
              <Channel ID="Channel:0:1" Name="Green" EmissionWavelength="520"/>
            </Pixels>
          </Image>
        </OME>
        """
        var incBuilder = SimpleClassicTIFFBuilder()
        incBuilder.addStrippedGray8IFD(width: 16, height: 16, pixels: Data(repeating: 11, count: 256), description: incompleteZOME)
        incBuilder.addStrippedGray8IFD(width: 16, height: 16, pixels: Data(repeating: 21, count: 256), description: nil)
        try incBuilder.finalize().write(to: incompleteZURL)
        XCTAssertThrowsError(try OpenLoupeLoader.open(url: incompleteZURL),
                             "Incomplete OME-TIFF missing Z/C planes must be rejected")

        // 4. ExportDestinationSnapshot detects in-place modification (same inode) after save confirmation
        let exportTarget = tempDir.appendingPathComponent("in_place_guard.png")
        try Data("ORIGINAL-CONTENT".utf8).write(to: exportTarget)
        let confirmedSnap = SlideCompositor.ExportDestinationSnapshot.capture(for: exportTarget)
        let fh = try FileHandle(forWritingTo: exportTarget)
        try fh.seek(toOffset: 0)
        try fh.write(contentsOf: Data("MODIFIED-INPLACE".utf8))
        try fh.close()
        XCTAssertThrowsError(
            try SlideCompositor.writeEncodedImageAtomically(
                Data("EXPORTED-BYTES".utf8),
                to: exportTarget,
                expectedDestination: confirmedSnap
            ),
            "In-place modification of confirmed destination must block overwrite"
        )
        XCTAssertEqual(try Data(contentsOf: exportTarget), Data("MODIFIED-INPLACE".utf8))

        // 5. Tiled JPEG TIFF whose compressed tile decodes to 16x16 instead of declared 32x32 is rejected
        func makeSolidJPEG(size: Int) throws -> Data {
            let cs = CGColorSpace(name: CGColorSpace.sRGB)!
            let ctx = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: size * 4, space: cs,
                                bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.noneSkipLast.rawValue)!
            ctx.setFillColor(red: 0, green: 0, blue: 0, alpha: 1)
            ctx.fill(CGRect(x: 0, y: 0, width: size, height: size))
            let cg = ctx.makeImage()!
            let out = NSMutableData()
            let dst = CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil)!
            CGImageDestinationAddImage(dst, cg, nil)
            XCTAssertTrue(CGImageDestinationFinalize(dst))
            return out as Data
        }
        let smallJPEG = try makeSolidJPEG(size: 16)
        var badTileTIFF = Data([0x49, 0x49, 0x2A, 0x00, 0x08, 0x00, 0x00, 0x00])
        func u16(_ v: UInt16) { var le = v.littleEndian; withUnsafeBytes(of: &le) { badTileTIFF.append(contentsOf: $0) } }
        func u32(_ v: UInt32) { var le = v.littleEndian; withUnsafeBytes(of: &le) { badTileTIFF.append(contentsOf: $0) } }
        let entries: [(UInt16, UInt16, UInt32, UInt32)] = [
            (256, 4, 1, 32), (257, 4, 1, 32), (258, 3, 3, 0), // bps offset patched below
            (259, 3, 1, 7), (262, 3, 1, 2), (277, 3, 1, 3),
            (322, 4, 1, 32), (323, 4, 1, 32),
            (324, 4, 1, 0), (325, 4, 1, UInt32(smallJPEG.count))
        ]
        let ifdEnd = 8 + 2 + entries.count * 12 + 4
        let bpsOff = UInt32(ifdEnd)
        let tileOff = bpsOff + 6
        u16(UInt16(entries.count))
        for (tag, type, count, val) in entries {
            u16(tag); u16(type); u32(count)
            if tag == 258 { u32(bpsOff) }
            else if tag == 324 { u32(tileOff) }
            else { u32(val) }
        }
        u32(0)
        u16(8); u16(8); u16(8)
        badTileTIFF.append(smallJPEG)
        let badTileURL = tempDir.appendingPathComponent("MismatchedJPEGTile.svs")
        try badTileTIFF.write(to: badTileURL)
        let badTileReader = try OpenLoupeLoader.open(url: badTileURL)
        do {
            _ = try await badTileReader.readTile(level: 0, col: 0, row: 0, planeGroup: 0)
            XCTFail("Expected decodingFailure for 16x16 JPEG inside declared 32x32 TIFF tile")
        } catch {
            // Expected decodingFailure
        }
    }

    func testAuditP1P2Regressions_SubIFDSorting_PlanarJPEGValidation_SparseMRXS_ImplicitOverlap() async throws {
        // MARK: Helper writers
        func appendU16(_ d: inout Data, _ v: UInt16) {
            var le = v.littleEndian; withUnsafeBytes(of: &le) { d.append(contentsOf: $0) }
        }
        func appendU32(_ d: inout Data, _ v: UInt32) {
            var le = v.littleEndian; withUnsafeBytes(of: &le) { d.append(contentsOf: $0) }
        }
        func patchU32(_ d: inout Data, at pos: Int, value: UInt32) {
            var le = value.littleEndian; withUnsafeBytes(of: &le) { d.replaceSubrange(pos..<(pos + 4), with: $0) }
        }
        func readU32(_ d: Data, at pos: Int) -> UInt32 {
            UInt32(d[pos])
                | (UInt32(d[pos + 1]) << 8)
                | (UInt32(d[pos + 2]) << 16)
                | (UInt32(d[pos + 3]) << 24)
        }
        func makeGrayJPEG(size: Int, value: UInt8) throws -> Data {
            let cs = CGColorSpaceCreateDeviceGray()
            let ctx = CGContext(
                data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: size,
                space: cs, bitmapInfo: CGImageAlphaInfo.none.rawValue
            )!
            memset(ctx.data!, Int32(value), size * size)
            let cg = ctx.makeImage()!
            let out = NSMutableData()
            let dst = CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil)!
            CGImageDestinationAddImage(dst, cg, [kCGImageDestinationLossyCompressionQuality: 1.0] as CFDictionary)
            XCTAssertTrue(CGImageDestinationFinalize(dst))
            return out as Data
        }
        func makeSolidPNG(r: UInt8, g: UInt8, b: UInt8, size: Int = 16) throws -> Data {
            var px = [UInt8](repeating: 255, count: size * size * 4)
            for i in 0..<(size * size) { px[i * 4] = r; px[i * 4 + 1] = g; px[i * 4 + 2] = b }
            let cs = CGColorSpace(name: CGColorSpace.sRGB)!
            let ctx = CGContext(
                data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: size * 4,
                space: cs, bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.noneSkipLast.rawValue
            )!
            _ = px.withUnsafeBytes { memcpy(ctx.data!, $0.baseAddress!, size * size * 4) }
            let cg = ctx.makeImage()!
            let out = NSMutableData()
            let dst = CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil)!
            CGImageDestinationAddImage(dst, cg, nil)
            XCTAssertTrue(CGImageDestinationFinalize(dst))
            return out as Data
        }
        func buildMultiChannelSubIFDTIFF(
            channels: [(baseWidth: Int, baseVal: UInt8, subIFDs: [(width: Int, val: UInt8)], description: String?)]
        ) -> Data {
            var out = Data([0x49, 0x49, 42, 0])
            let firstIFDPtrPos = out.count
            appendU32(&out, 0)

            func writeGrayIFD(
                width: Int,
                val: UInt8,
                description: String?,
                subIFDOffsets: [UInt32]
            ) -> (offset: UInt32, nextPtrPos: Int) {
                let pixels = Data(repeating: val, count: width * width)
                let stripOff = UInt32(out.count)
                out.append(pixels)

                var descOffLen: (UInt32, UInt32)?
                if let description {
                    var bytes = Data(description.utf8)
                    bytes.append(0)
                    let off = UInt32(out.count)
                    out.append(bytes)
                    descOffLen = (off, UInt32(bytes.count))
                }

                var subArrVal: UInt32 = 0
                if subIFDOffsets.count == 1 {
                    subArrVal = subIFDOffsets[0]
                } else if subIFDOffsets.count > 1 {
                    subArrVal = UInt32(out.count)
                    for off in subIFDOffsets { appendU32(&out, off) }
                }

                var entries: [(UInt16, UInt16, UInt32, UInt32)] = [
                    (256, 4, 1, UInt32(width)),
                    (257, 4, 1, UInt32(width)),
                    (258, 3, 1, 8),
                    (259, 3, 1, 1),
                    (262, 3, 1, 1),
                    (273, 4, 1, stripOff),
                    (277, 3, 1, 1),
                    (278, 4, 1, UInt32(width)),
                    (279, 4, 1, UInt32(pixels.count))
                ]
                if let (dOff, dLen) = descOffLen {
                    entries.append((270, 2, dLen, dOff))
                }
                if !subIFDOffsets.isEmpty {
                    entries.append((330, 4, UInt32(subIFDOffsets.count), subArrVal))
                }
                entries.sort { $0.0 < $1.0 }

                let ifdStart = UInt32(out.count)
                appendU16(&out, UInt16(entries.count))
                for (tag, type, count, valOrOff) in entries {
                    appendU16(&out, tag); appendU16(&out, type); appendU32(&out, count); appendU32(&out, valOrOff)
                }
                let nextPos = out.count
                appendU32(&out, 0)
                return (ifdStart, nextPos)
            }

            var prevNextPos = firstIFDPtrPos
            for ch in channels {
                var subOffsets: [UInt32] = []
                for sub in ch.subIFDs {
                    let (subOff, _) = writeGrayIFD(width: sub.width, val: sub.val, description: nil, subIFDOffsets: [])
                    subOffsets.append(subOff)
                }
                let (baseOff, nextPos) = writeGrayIFD(
                    width: ch.baseWidth, val: ch.baseVal, description: ch.description, subIFDOffsets: subOffsets
                )
                patchU32(&out, at: prevNextPos, value: baseOff)
                prevNextPos = nextPos
            }
            return out
        }

        // 1. P1-2: Multi-channel OME-TIFF & multi-page grayscale TIFF SubIFDs in coarsest-to-finest / mismatched order
        do {
            let omeXML = """
            <?xml version="1.0" encoding="UTF-8"?>
            <OME xmlns="http://www.openmicroscopy.org/Schemas/OME/2016-06">
              <Image ID="Image:0" Name="UnsortedSubIFDs">
                <Pixels ID="Pixels:0" DimensionOrder="XYCZT" Type="uint8" SizeX="32" SizeY="32" SizeC="2" SizeZ="1" SizeT="1">
                  <Channel ID="Channel:0:0" Name="DAPI" EmissionWavelength="460"/>
                  <Channel ID="Channel:0:1" Name="GFP" EmissionWavelength="520"/>
                </Pixels>
              </Image>
            </OME>
            """
            let omeURL = tempDir.appendingPathComponent("UnsortedSubIFDs.ome.tif")
            try buildMultiChannelSubIFDTIFF(channels: [
                (baseWidth: 32, baseVal: 200, subIFDs: [(8, 55), (16, 110)], description: omeXML),
                (baseWidth: 32, baseVal: 210, subIFDs: [(16, 220), (8, 77)], description: nil)
            ]).write(to: omeURL)
            let omeReader = try OpenLoupeLoader.open(url: omeURL)
            XCTAssertEqual(omeReader.metadata.format, .omeTiff)
            XCTAssertEqual(omeReader.metadata.levels.map(\.width), [32, 16, 8])
            XCTAssertEqual(omeReader.metadata.levels.map(\.height), [32, 16, 8])
            let o1c0 = try await omeReader.readTile(level: 1, col: 0, row: 0, planeGroup: 0)
            let o1c1 = try await omeReader.readTile(level: 1, col: 0, row: 0, planeGroup: 1)
            let o2c0 = try await omeReader.readTile(level: 2, col: 0, row: 0, planeGroup: 0)
            let o2c1 = try await omeReader.readTile(level: 2, col: 0, row: 0, planeGroup: 1)
            XCTAssertEqual(o1c0?.channelPlane(componentIndex: 0)?.data[0], 110)
            XCTAssertEqual(o1c1?.channelPlane(componentIndex: 0)?.data[0], 220)
            XCTAssertEqual(o2c0?.channelPlane(componentIndex: 0)?.data[0], 55)
            XCTAssertEqual(o2c1?.channelPlane(componentIndex: 0)?.data[0], 77)

            let grayURL = tempDir.appendingPathComponent("UnsortedGraySubIFDs.tif")
            try buildMultiChannelSubIFDTIFF(channels: [
                (baseWidth: 32, baseVal: 180, subIFDs: [(8, 44), (16, 99)], description: nil),
                (baseWidth: 32, baseVal: 190, subIFDs: [(16, 150), (8, 66)], description: nil)
            ]).write(to: grayURL)
            let grayReader = try OpenLoupeLoader.open(url: grayURL)
            XCTAssertEqual(grayReader.metadata.colorMode, .fluorescenceMultiChannel)
            XCTAssertEqual(grayReader.metadata.levels.map(\.width), [32, 16, 8])
            let g1c0 = try await grayReader.readTile(level: 1, col: 0, row: 0, planeGroup: 0)
            let g1c1 = try await grayReader.readTile(level: 1, col: 0, row: 0, planeGroup: 1)
            let g2c0 = try await grayReader.readTile(level: 2, col: 0, row: 0, planeGroup: 0)
            let g2c1 = try await grayReader.readTile(level: 2, col: 0, row: 0, planeGroup: 1)
            XCTAssertEqual(g1c0?.channelPlane(componentIndex: 0)?.data[0], 99)
            XCTAssertEqual(g1c1?.channelPlane(componentIndex: 0)?.data[0], 150)
            XCTAssertEqual(g2c0?.channelPlane(componentIndex: 0)?.data[0], 44)
            XCTAssertEqual(g2c1?.channelPlane(componentIndex: 0)?.data[0], 66)
        }

        // 2. P1-3: PlanarConfiguration == 2 tiled JPEG dimension & bit-depth mismatch rejection
        do {
            func buildPlanar2TiledJPEGTIFF(
                size: Int,
                samplesPerPixel: UInt16,
                bitsPerSample: UInt16,
                photometric: UInt16,
                planeJPEGs: [Data]
            ) -> Data {
                var out = Data([0x49, 0x49, 42, 0])
                let firstIFDPtr = out.count
                appendU32(&out, 0)

                var offsets: [UInt32] = []
                for jpeg in planeJPEGs {
                    offsets.append(UInt32(out.count))
                    out.append(jpeg)
                }

                var bpsData = Data()
                for _ in 0..<samplesPerPixel { appendU16(&bpsData, bitsPerSample) }
                let bpsField: Data
                if bpsData.count <= 4 {
                    var padded = bpsData
                    while padded.count < 4 { padded.append(0) }
                    bpsField = padded
                } else {
                    let off = UInt32(out.count)
                    out.append(bpsData)
                    var b = Data(); appendU32(&b, off)
                    bpsField = b
                }

                let offsStart = UInt32(out.count)
                for o in offsets { appendU32(&out, o) }
                let countsStart = UInt32(out.count)
                for j in planeJPEGs { appendU32(&out, UInt32(j.count)) }

                func u32Field(_ v: UInt32) -> Data { var d = Data(); appendU32(&d, v); return d }
                let entries: [(UInt16, UInt16, UInt32, Data)] = [
                    (256, 4, 1, u32Field(UInt32(size))),
                    (257, 4, 1, u32Field(UInt32(size))),
                    (258, 3, UInt32(samplesPerPixel), bpsField),
                    (259, 3, 1, u32Field(7)), // JPEG
                    (262, 3, 1, u32Field(UInt32(photometric))),
                    (277, 3, 1, u32Field(UInt32(samplesPerPixel))),
                    (284, 3, 1, u32Field(2)), // PlanarConfiguration = 2
                    (322, 4, 1, u32Field(UInt32(size))),
                    (323, 4, 1, u32Field(UInt32(size))),
                    (324, 4, UInt32(planeJPEGs.count), u32Field(offsStart)),
                    (325, 4, UInt32(planeJPEGs.count), u32Field(countsStart))
                ]
                let ifdStart = UInt32(out.count)
                patchU32(&out, at: firstIFDPtr, value: ifdStart)
                appendU16(&out, UInt16(entries.count))
                for (tag, type, count, field) in entries {
                    appendU16(&out, tag); appendU16(&out, type); appendU32(&out, count); out.append(field)
                }
                appendU32(&out, 0)
                return out
            }

            let jpg16R = try makeGrayJPEG(size: 16, value: 200)
            let jpg16G = try makeGrayJPEG(size: 16, value: 100)
            let jpg16B = try makeGrayJPEG(size: 16, value: 50)

            // 2a. Dimension mismatch: declared 32x32 tile carrying 16x16 JPEG planes
            let badDimURL = tempDir.appendingPathComponent("Planar2BadDims.tif")
            try buildPlanar2TiledJPEGTIFF(
                size: 32, samplesPerPixel: 3, bitsPerSample: 8, photometric: 2,
                planeJPEGs: [jpg16R, jpg16G, jpg16B]
            ).write(to: badDimURL)
            let badDimReader = try TIFFPyramidReader(url: badDimURL)
            do {
                _ = try await badDimReader.readTile(level: 0, col: 0, row: 0, planeGroup: 0)
                XCTFail("Expected SlideError.decodingFailure for PlanarConfiguration=2 JPEG dimension mismatch")
            } catch SlideError.decodingFailure {
                // Expected
            }

            // 2b. Bit-depth mismatch: declared 16-bit samples carrying 8-bit JPEG planes
            let badDepthURL = tempDir.appendingPathComponent("Planar2BadBitDepth.tif")
            try buildPlanar2TiledJPEGTIFF(
                size: 16, samplesPerPixel: 2, bitsPerSample: 16, photometric: 1,
                planeJPEGs: [jpg16R, jpg16G]
            ).write(to: badDepthURL)
            let badDepthReader = try TIFFPyramidReader(url: badDepthURL)
            do {
                _ = try await badDepthReader.readTile(level: 0, col: 0, row: 0, planeGroup: 0)
                XCTFail("Expected SlideError.decodingFailure for PlanarConfiguration=2 8-bit JPEG in 16-bit TIFF")
            } catch SlideError.decodingFailure {
                // Expected
            }

            // 2c. Valid matching PlanarConfiguration=2 8-bit tiled JPEG succeeds
            let goodPlanarURL = tempDir.appendingPathComponent("Planar2Valid.tif")
            try buildPlanar2TiledJPEGTIFF(
                size: 16, samplesPerPixel: 3, bitsPerSample: 8, photometric: 2,
                planeJPEGs: [jpg16R, jpg16G, jpg16B]
            ).write(to: goodPlanarURL)
            let goodReader = try TIFFPyramidReader(url: goodPlanarURL)
            let tile = try await goodReader.readTile(level: 0, col: 0, row: 0, planeGroup: 0)
            guard case .rgba8(let w, let h, let rgba) = tile else {
                return XCTFail("Expected .rgba8 tile for valid PlanarConfiguration=2 RGB JPEG")
            }
            XCTAssertEqual(w, 16)
            XCTAssertEqual(h, 16)
            XCTAssertEqual(Double(rgba[0]), 200.0, accuracy: 10.0)
            XCTAssertEqual(Double(rgba[1]), 100.0, accuracy: 10.0)
            XCTAssertEqual(Double(rgba[2]), 50.0, accuracy: 10.0)
        }

        // 3. P1-4: Sparse MRXS ownExactSlot Level 1+ preservation & corruptIndex propagation
        do {
            let dir = tempDir.appendingPathComponent("MRXS_SparseOwnSlotP14", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let slideID = "SPARSEP140000001"
            let ini = """
            [GENERAL]
            SLIDE_ID = \(slideID)
            SLIDE_VERSION = 01.09
            SLIDE_TYPE = SLIDE_TYPE_FLUORESCENCE
            IMAGENUMBER_X = 1
            IMAGENUMBER_Y = 1
            [HIERARCHICAL]
            INDEXFILE = Index.dat
            HIER_COUNT = 2
            HIER_0_NAME = Slide zoom level
            HIER_0_COUNT = 2
            HIER_0_VAL_0_SECTION = L0
            HIER_0_VAL_1_SECTION = L1
            HIER_1_NAME = Slide filter level
            HIER_1_COUNT = 4
            HIER_1_VAL_0 = FilterLevel_0
            HIER_1_VAL_0_SECTION = FILTER_0
            HIER_1_VAL_1 = FilterLevel_1
            HIER_1_VAL_2 = FilterLevel_2
            HIER_1_VAL_2_SECTION = FILTER_1
            HIER_1_VAL_3 = FilterLevel_3
            NONHIER_COUNT = 0
            [DATAFILE]
            FILE_COUNT = 1
            FILE_0 = Data0000.dat
            [L0]
            DIGITIZER_WIDTH = 16
            DIGITIZER_HEIGHT = 16
            IMAGE_CONCAT_FACTOR = 0
            IMAGE_FORMAT = PNG
            [L1]
            DIGITIZER_WIDTH = 16
            DIGITIZER_HEIGHT = 16
            IMAGE_CONCAT_FACTOR = 1
            IMAGE_FORMAT = PNG
            [FILTER_0]
            FILTER_NAME = DAPI
            STORING_CHANNEL_NUMBER = 0
            DATA_IN_THIS_FILTER_LEVEL = FilterLevel_0
            [FILTER_1]
            FILTER_NAME = FITC
            STORING_CHANNEL_NUMBER = 0
            DATA_IN_THIS_FILTER_LEVEL = FilterLevel_2
            """
            try ini.write(to: dir.appendingPathComponent("Slidedat.ini"), atomically: true, encoding: .utf8)

            let pngA = try makeSolidPNG(r: 200, g: 0, b: 0)
            let pngDecoy = try makeSolidPNG(r: 240, g: 0, b: 0)
            let pngB = try makeSolidPNG(r: 120, g: 0, b: 0)
            var blob = Data()
            let offA = UInt32(blob.count); blob.append(pngA)
            let offDecoy = UInt32(blob.count); blob.append(pngDecoy)
            let offB = UInt32(blob.count); blob.append(pngB)
            try blob.write(to: dir.appendingPathComponent("Data0000.dat"))

            // 3a. FilterLevel_2 has empty L0 + valid L1, while unlisted FilterLevel_1 (slot 2) has a decoy L0 tile.
            let l1OnlyIdx = buildMRXSIndexDat(
                slideID: slideID,
                hierRecords: [
                    [(0, offA, UInt32(pngA.count), 0)], [],         // slot 0..1: FilterLevel_0
                    [(0, offDecoy, UInt32(pngDecoy.count), 0)], [], // slot 2..3: unlisted FilterLevel_1 (decoy L0!)
                    [], [(0, offB, UInt32(pngB.count), 0)],         // slot 4..5: FilterLevel_2 (empty L0, valid L1!)
                    [], []                                          // slot 6..7: FilterLevel_3
                ],
                nonHierRecords: []
            )
            try l1OnlyIdx.write(to: dir.appendingPathComponent("Index.dat"))
            let reader = try MRXSReader(url: dir)
            let fl2L0 = try await reader.readTile(level: 0, col: 0, row: 0, planeGroup: 1)
            XCTAssertNil(fl2L0, "FilterLevel_2 must not steal unlisted FilterLevel_1's decoy L0 tile")
            let fl2L1 = try await reader.readTile(level: 1, col: 0, row: 0, planeGroup: 1)
            XCTAssertEqual(fl2L1?.channelPlane(componentIndex: 0)?.data[0], 120,
                           "FilterLevel_2 must preserve its own L1 tile")

            // 3b. Cyclic page on FilterLevel_2's L1 record (with empty L0 & valid unlisted FilterLevel_1 decoy) throws corruptIndex.
            let hierRootPos = 5 + slideID.utf8.count
            let hierRoot = Int(readU32(l1OnlyIdx, at: hierRootPos))
            var corruptL1Idx = l1OnlyIdx
            let l1ListHead = Int(readU32(corruptL1Idx, at: hierRoot + 5 * 4))
            let l1FirstPage = readU32(corruptL1Idx, at: l1ListHead + 4)
            patchU32(&corruptL1Idx, at: Int(l1FirstPage) + 4, value: l1FirstPage) // self-cycle
            try corruptL1Idx.write(to: dir.appendingPathComponent("Index.dat"))
            XCTAssertThrowsError(try MRXSReader(url: dir)) { error in
                guard case SlideError.corruptIndex = error else {
                    return XCTFail("Expected SlideError.corruptIndex for cyclic ownExactSlot L1, got \(error)")
                }
            }

            // 3c. Out-of-bounds hierarchy pointer on FilterLevel_2's L0 record (with valid unlisted decoy) throws corruptIndex.
            var oobL0Idx = l1OnlyIdx
            patchU32(&oobL0Idx, at: hierRoot + 4 * 4, value: 0x7FFF_FFFF)
            try oobL0Idx.write(to: dir.appendingPathComponent("Index.dat"))
            XCTAssertThrowsError(try MRXSReader(url: dir)) { error in
                guard case SlideError.corruptIndex = error else {
                    return XCTFail("Expected SlideError.corruptIndex for OOB ownExactSlot pointer, got \(error)")
                }
            }
        }

        // 4. P2-2: MRXS implicit grid non-positive advance (overlap >= tileStride) rejection
        do {
            let dir = tempDir.appendingPathComponent("MRXS_ImplicitOverlapP22", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let slideID = "OVERLAPP22000001"
            let tilePNG = try makeSolidPNG(r: 180, g: 160, b: 140)
            try tilePNG.write(to: dir.appendingPathComponent("Data0000.dat"))
            let idx = buildMRXSIndexDat(
                slideID: slideID,
                hierRecords: [[(0, 0, UInt32(tilePNG.count), 0)]],
                nonHierRecords: []
            )
            try idx.write(to: dir.appendingPathComponent("Index.dat"))

            func writeOverlapINI(ovX: Double, ovY: Double) throws {
                let ini = """
                [GENERAL]
                SLIDE_ID = \(slideID)
                SLIDE_VERSION = 01.09
                SLIDE_TYPE = SLIDE_TYPE_BRIGHTFIELD
                IMAGENUMBER_X = 2
                IMAGENUMBER_Y = 2
                CameraImageDivisionsPerSide = 1
                [HIERARCHICAL]
                INDEXFILE = Index.dat
                HIER_COUNT = 1
                HIER_0_NAME = Slide zoom level
                HIER_0_COUNT = 1
                HIER_0_VAL_0_SECTION = L0
                NONHIER_COUNT = 0
                [DATAFILE]
                FILE_COUNT = 1
                FILE_0 = Data0000.dat
                [L0]
                DIGITIZER_WIDTH = 16
                DIGITIZER_HEIGHT = 16
                IMAGE_CONCAT_FACTOR = 0
                OVERLAP_X = \(ovX)
                OVERLAP_Y = \(ovY)
                IMAGE_FORMAT = PNG
                """
                try ini.write(to: dir.appendingPathComponent("Slidedat.ini"), atomically: true, encoding: .utf8)
            }

            for (ovX, ovY) in [(16.0, 0.0), (24.0, 0.0), (0.0, 16.0)] {
                try writeOverlapINI(ovX: ovX, ovY: ovY)
                XCTAssertThrowsError(try MRXSReader(url: dir), "Expected corruptMetadata for overlap (\(ovX), \(ovY)) >= stride 16") { error in
                    guard case SlideError.corruptMetadata = error else {
                        return XCTFail("Expected SlideError.corruptMetadata, got \(error)")
                    }
                }
            }

            try writeOverlapINI(ovX: 4.0, ovY: 4.0)
            let validReader = try MRXSReader(url: dir)
            XCTAssertGreaterThan(validReader.metadata.baseWidth, 0)
        }
    }

    func testCodexUltraAuditRegressions_SparseMRXSEmptyAndZeroNonHier_PlanarBudget_PlanarMixedBPS() async throws {
        func appendU16(_ d: inout Data, _ v: UInt16) {
            var le = v.littleEndian; withUnsafeBytes(of: &le) { d.append(contentsOf: $0) }
        }
        func appendU32(_ d: inout Data, _ v: UInt32) {
            var le = v.littleEndian; withUnsafeBytes(of: &le) { d.append(contentsOf: $0) }
        }
        func patchU32(_ d: inout Data, at pos: Int, value: UInt32) {
            var le = value.littleEndian; withUnsafeBytes(of: &le) { d.replaceSubrange(pos..<(pos + 4), with: $0) }
        }
        func readU32(_ d: Data, at pos: Int) -> UInt32 {
            UInt32(d[pos])
                | (UInt32(d[pos + 1]) << 8)
                | (UInt32(d[pos + 2]) << 16)
                | (UInt32(d[pos + 3]) << 24)
        }
        func makeSolidPNG(r: UInt8, g: UInt8, b: UInt8, size: Int = 16) throws -> Data {
            var px = [UInt8](repeating: 255, count: size * size * 4)
            for i in 0..<(size * size) { px[i * 4] = r; px[i * 4 + 1] = g; px[i * 4 + 2] = b }
            let cs = CGColorSpace(name: CGColorSpace.sRGB)!
            let ctx = CGContext(
                data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: size * 4,
                space: cs, bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.noneSkipLast.rawValue
            )!
            _ = px.withUnsafeBytes { memcpy(ctx.data!, $0.baseAddress!, size * size * 4) }
            let cg = ctx.makeImage()!
            let out = NSMutableData()
            let dst = CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil)!
            CGImageDestinationAddImage(dst, cg, nil)
            XCTAssertTrue(CGImageDestinationFinalize(dst))
            return out as Data
        }
        func makeGrayJPEG(size: Int, value: UInt8) throws -> Data {
            let cs = CGColorSpaceCreateDeviceGray()
            let ctx = CGContext(
                data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: size,
                space: cs, bitmapInfo: CGImageAlphaInfo.none.rawValue
            )!
            memset(ctx.data!, Int32(value), size * size)
            let cg = ctx.makeImage()!
            let out = NSMutableData()
            let dst = CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil)!
            CGImageDestinationAddImage(dst, cg, [kCGImageDestinationLossyCompressionQuality: 1.0] as CFDictionary)
            XCTAssertTrue(CGImageDestinationFinalize(dst))
            return out as Data
        }
        func buildPlanar2TIFF(
            width: Int,
            height: Int,
            isTiled: Bool,
            blockWidth: Int,
            blockHeight: Int,
            compression: UInt16,
            photometric: UInt16,
            bitsPerSample: [UInt16],
            sampleFormat: [UInt16]? = nil,
            planePayloads: [Data]
        ) -> Data {
            var out = Data([0x49, 0x49, 42, 0])
            let firstIFDPtr = out.count
            appendU32(&out, 0)

            var offsets: [UInt32] = []
            for payload in planePayloads {
                offsets.append(UInt32(out.count))
                out.append(payload)
            }

            func u32Field(_ v: UInt32) -> Data {
                var d = Data(); appendU32(&d, v); return d
            }
            func u16ArrayField(_ values: [UInt16]) -> Data {
                var raw = Data()
                for v in values { appendU16(&raw, v) }
                if raw.count <= 4 {
                    while raw.count < 4 { raw.append(0) }
                    return raw
                }
                let off = UInt32(out.count)
                out.append(raw)
                return u32Field(off)
            }
            func u32ArrayField(_ values: [UInt32]) -> Data {
                if values.count == 1 {
                    return u32Field(values[0])
                }
                let off = UInt32(out.count)
                for v in values { appendU32(&out, v) }
                return u32Field(off)
            }

            let spp = UInt32(planePayloads.count)
            let bpsField = u16ArrayField(bitsPerSample)
            let sfField = sampleFormat.map(u16ArrayField)
            let offsField = u32ArrayField(offsets)
            let countsField = u32ArrayField(planePayloads.map { UInt32($0.count) })

            var entries: [(UInt16, UInt16, UInt32, Data)] = [
                (256, 4, 1, u32Field(UInt32(width))),
                (257, 4, 1, u32Field(UInt32(height))),
                (258, 3, UInt32(bitsPerSample.count), bpsField),
                (259, 3, 1, u32Field(UInt32(compression))),
                (262, 3, 1, u32Field(UInt32(photometric))),
                (277, 3, 1, u32Field(spp)),
                (284, 3, 1, u32Field(2)) // PlanarConfiguration = 2
            ]
            if isTiled {
                entries.append((322, 4, 1, u32Field(UInt32(blockWidth))))
                entries.append((323, 4, 1, u32Field(UInt32(blockHeight))))
                entries.append((324, 4, UInt32(offsets.count), offsField))
                entries.append((325, 4, UInt32(planePayloads.count), countsField))
            } else {
                entries.append((273, 4, UInt32(offsets.count), offsField))
                entries.append((278, 4, 1, u32Field(UInt32(blockHeight))))
                entries.append((279, 4, UInt32(planePayloads.count), countsField))
            }
            if let sampleFormat, let sfField {
                entries.append((339, 3, UInt32(sampleFormat.count), sfField))
            }
            entries.sort { $0.0 < $1.0 }

            let ifdStart = UInt32(out.count)
            patchU32(&out, at: firstIFDPtr, value: ifdStart)
            appendU16(&out, UInt16(entries.count))
            for (tag, type, count, field) in entries {
                appendU16(&out, tag); appendU16(&out, type); appendU32(&out, count); out.append(field)
            }
            appendU32(&out, 0)
            return out
        }

        // 1. Codex #3 (P1): Empty sparse FilterLevel_2 must NOT cross-bleed unlisted FilterLevel_1 decoy,
        //    and nonHierRoot == 0 must preserve strict index validation (never masking corrupt/cyclic pointers).
        do {
            let dir = tempDir.appendingPathComponent("MRXS_Codex3_SparseAndZeroNonHier", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let slideID = "CODEX3MRXS000001"
            let ini = """
            [GENERAL]
            SLIDE_ID = \(slideID)
            SLIDE_VERSION = 01.09
            SLIDE_TYPE = SLIDE_TYPE_FLUORESCENCE
            IMAGENUMBER_X = 1
            IMAGENUMBER_Y = 1
            [HIERARCHICAL]
            INDEXFILE = Index.dat
            HIER_COUNT = 2
            HIER_0_NAME = Slide zoom level
            HIER_0_COUNT = 2
            HIER_0_VAL_0_SECTION = L0
            HIER_0_VAL_1_SECTION = L1
            HIER_1_NAME = Slide filter level
            HIER_1_COUNT = 4
            HIER_1_VAL_0 = FilterLevel_0
            HIER_1_VAL_0_SECTION = FILTER_0
            HIER_1_VAL_1 = FilterLevel_1
            HIER_1_VAL_2 = FilterLevel_2
            HIER_1_VAL_2_SECTION = FILTER_1
            HIER_1_VAL_3 = FilterLevel_3
            NONHIER_COUNT = 0
            [DATAFILE]
            FILE_COUNT = 1
            FILE_0 = Data0000.dat
            [L0]
            DIGITIZER_WIDTH = 16
            DIGITIZER_HEIGHT = 16
            IMAGE_CONCAT_FACTOR = 0
            IMAGE_FORMAT = PNG
            [L1]
            DIGITIZER_WIDTH = 16
            DIGITIZER_HEIGHT = 16
            IMAGE_CONCAT_FACTOR = 1
            IMAGE_FORMAT = PNG
            [FILTER_0]
            FILTER_NAME = DAPI
            STORING_CHANNEL_NUMBER = 0
            DATA_IN_THIS_FILTER_LEVEL = FilterLevel_0
            [FILTER_1]
            FILTER_NAME = FITC
            STORING_CHANNEL_NUMBER = 0
            DATA_IN_THIS_FILTER_LEVEL = FilterLevel_2
            """
            try ini.write(to: dir.appendingPathComponent("Slidedat.ini"), atomically: true, encoding: .utf8)

            let pngA = try makeSolidPNG(r: 200, g: 0, b: 0)
            let pngDecoy = try makeSolidPNG(r: 240, g: 0, b: 0)
            let pngB = try makeSolidPNG(r: 120, g: 0, b: 0)
            var blob = Data()
            let offA = UInt32(blob.count); blob.append(pngA)
            let offDecoy = UInt32(blob.count); blob.append(pngDecoy)
            let offB = UInt32(blob.count); blob.append(pngB)
            try blob.write(to: dir.appendingPathComponent("Data0000.dat"))

            let emptyFl2Idx = buildMRXSIndexDat(
                slideID: slideID,
                hierRecords: [
                    [(0, offA, UInt32(pngA.count), 0)], [],         // slot 0..1: FilterLevel_0
                    [(0, offDecoy, UInt32(pngDecoy.count), 0)], [], // slot 2..3: unlisted FilterLevel_1 decoy
                    [], [],                                         // slot 4..5: FilterLevel_2 completely empty!
                    [], []                                          // slot 6..7: FilterLevel_3
                ],
                nonHierRecords: []
            )
            let hierRootPos = 5 + slideID.utf8.count
            let nonHierRootPos = hierRootPos + 4
            let hierRoot = Int(readU32(emptyFl2Idx, at: hierRootPos))

            // 1a. Complete Cartesian table with nonHierRoot > hierRoot: empty FilterLevel_2 must stay empty.
            try emptyFl2Idx.write(to: dir.appendingPathComponent("Index.dat"))
            let readerStandard = try MRXSReader(url: dir)
            let fl0L0 = try await readerStandard.readTile(level: 0, col: 0, row: 0, planeGroup: 0)
            XCTAssertEqual(fl0L0?.channelPlane(componentIndex: 0)?.data[0], 200)
            let fl2L0 = try await readerStandard.readTile(level: 0, col: 0, row: 0, planeGroup: 1)
            let fl2L1 = try await readerStandard.readTile(level: 1, col: 0, row: 0, planeGroup: 1)
            XCTAssertNil(fl2L0, "Empty FilterLevel_2 must NOT cross-bleed unlisted FilterLevel_1 decoy L0 tile")
            XCTAssertNil(fl2L1, "Empty FilterLevel_2 must remain empty at L1")

            // 1b. Same sparse slide with nonHierRoot == 0: empty FilterLevel_2 still must stay empty.
            var zeroNonHierEmptyIdx = emptyFl2Idx
            patchU32(&zeroNonHierEmptyIdx, at: nonHierRootPos, value: 0)
            try zeroNonHierEmptyIdx.write(to: dir.appendingPathComponent("Index.dat"))
            let readerZeroNH = try MRXSReader(url: dir)
            let fl2L0ZeroNH = try await readerZeroNH.readTile(level: 0, col: 0, row: 0, planeGroup: 1)
            let fl2L1ZeroNH = try await readerZeroNH.readTile(level: 1, col: 0, row: 0, planeGroup: 1)
            XCTAssertNil(fl2L0ZeroNH, "Empty FilterLevel_2 must NOT cross-bleed unlisted FilterLevel_1 when nonHierRoot == 0")
            XCTAssertNil(fl2L1ZeroNH, "Empty FilterLevel_2 must remain empty at L1 when nonHierRoot == 0")

            // 1c. nonHierRoot == 0 + out-of-bounds pointer on FilterLevel_2 L0 must throw corruptIndex.
            var zeroNonHierOOBIdx = zeroNonHierEmptyIdx
            patchU32(&zeroNonHierOOBIdx, at: hierRoot + 4 * 4, value: 0x7FFF_FFFF)
            try zeroNonHierOOBIdx.write(to: dir.appendingPathComponent("Index.dat"))
            XCTAssertThrowsError(try MRXSReader(url: dir)) { error in
                guard case SlideError.corruptIndex = error else {
                    return XCTFail("Expected SlideError.corruptIndex for OOB ownExactSlot with nonHierRoot == 0, got \(error)")
                }
            }

            // 1d. nonHierRoot == 0 + malformed hierarchy list header (firstZero != 0) on FilterLevel_2 L0 throws corruptIndex.
            var zeroNonHierBadHeaderIdx = zeroNonHierEmptyIdx
            let fl2HeadPtr = Int(readU32(zeroNonHierBadHeaderIdx, at: hierRoot + 4 * 4))
            patchU32(&zeroNonHierBadHeaderIdx, at: fl2HeadPtr, value: 1)
            try zeroNonHierBadHeaderIdx.write(to: dir.appendingPathComponent("Index.dat"))
            XCTAssertThrowsError(try MRXSReader(url: dir)) { error in
                guard case SlideError.corruptIndex = error else {
                    return XCTFail("Expected SlideError.corruptIndex for malformed list header with nonHierRoot == 0, got \(error)")
                }
            }

            // 1e. nonHierRoot == 0 + cyclic page on FilterLevel_2 L1 throws corruptIndex.
            var zeroNonHierCyclicIdx = buildMRXSIndexDat(
                slideID: slideID,
                hierRecords: [
                    [(0, offA, UInt32(pngA.count), 0)], [],
                    [(0, offDecoy, UInt32(pngDecoy.count), 0)], [],
                    [], [(0, offB, UInt32(pngB.count), 0)],
                    [], []
                ],
                nonHierRecords: []
            )
            patchU32(&zeroNonHierCyclicIdx, at: nonHierRootPos, value: 0)
            let l1Head = Int(readU32(zeroNonHierCyclicIdx, at: hierRoot + 5 * 4))
            let l1Page = readU32(zeroNonHierCyclicIdx, at: l1Head + 4)
            patchU32(&zeroNonHierCyclicIdx, at: Int(l1Page) + 4, value: l1Page)
            try zeroNonHierCyclicIdx.write(to: dir.appendingPathComponent("Index.dat"))
            XCTAssertThrowsError(try MRXSReader(url: dir)) { error in
                guard case SlideError.corruptIndex = error else {
                    return XCTFail("Expected SlideError.corruptIndex for cyclic L1 page with nonHierRoot == 0, got \(error)")
                }
            }
        }

        // 2. Codex #4 (P1): Multi-plane TIFF whose per-plane size is <256 MiB but aggregate across all planes >256 MiB
        //    must be rejected cleanly with SlideError.decodingFailure before allocating plane buffers.
        do {
            let dummyPlane = Data(repeating: 0xAA, count: 16)

            // 2a. Tiled PlanarConfiguration=2: 8192x8192x16-bit = 128 MiB/plane (<256 MiB), 4 planes = 512 MiB (>256 MiB).
            let tiledBudgetURL = tempDir.appendingPathComponent("Planar2TiledAggregateBudgetExceeded.tif")
            try buildPlanar2TIFF(
                width: 8192, height: 8192, isTiled: true, blockWidth: 8192, blockHeight: 8192,
                compression: 1, photometric: 1,
                bitsPerSample: [16, 16, 16, 16],
                planePayloads: [dummyPlane, dummyPlane, dummyPlane, dummyPlane]
            ).write(to: tiledBudgetURL)
            let tiledBudgetReader = try TIFFPyramidReader(url: tiledBudgetURL)
            do {
                _ = try await tiledBudgetReader.readTile(level: 0, col: 0, row: 0, planeGroup: 0)
                XCTFail("Expected SlideError.decodingFailure when tiled multi-plane aggregate exceeds 256 MiB")
            } catch SlideError.decodingFailure {
                // Expected
            }

            // 2b. Tiled PlanarConfiguration=2 RGB: 16384x8192x8-bit = 128 MiB/plane (<256 MiB), 3 planes = 384 MiB (>256 MiB).
            let tiledRGBBudgetURL = tempDir.appendingPathComponent("Planar2TiledRGBAggregateBudgetExceeded.tif")
            try buildPlanar2TIFF(
                width: 16384, height: 8192, isTiled: true, blockWidth: 16384, blockHeight: 8192,
                compression: 1, photometric: 2,
                bitsPerSample: [8, 8, 8],
                planePayloads: [dummyPlane, dummyPlane, dummyPlane]
            ).write(to: tiledRGBBudgetURL)
            let tiledRGBBudgetReader = try TIFFPyramidReader(url: tiledRGBBudgetURL)
            do {
                _ = try await tiledRGBBudgetReader.readTile(level: 0, col: 0, row: 0, planeGroup: 0)
                XCTFail("Expected SlideError.decodingFailure when tiled RGB multi-plane aggregate exceeds 256 MiB")
            } catch SlideError.decodingFailure {
                // Expected
            }

            // 2c. Stripped PlanarConfiguration=2: 8192x8192x16-bit = 128 MiB/plane, 4 planes = 512 MiB (>256 MiB).
            let strippedBudgetURL = tempDir.appendingPathComponent("Planar2StrippedAggregateBudgetExceeded.tif")
            try buildPlanar2TIFF(
                width: 8192, height: 8192, isTiled: false, blockWidth: 8192, blockHeight: 8192,
                compression: 1, photometric: 1,
                bitsPerSample: [16, 16, 16, 16],
                planePayloads: [dummyPlane, dummyPlane, dummyPlane, dummyPlane]
            ).write(to: strippedBudgetURL)
            let strippedBudgetReader = try TIFFPyramidReader(url: strippedBudgetURL)
            do {
                _ = try await strippedBudgetReader.readTile(level: 0, col: 0, row: 0, planeGroup: 0)
                XCTFail("Expected SlideError.decodingFailure when stripped multi-plane aggregate exceeds memory budget")
            } catch SlideError.decodingFailure {
                // Expected
            }
        }

        // 3. Codex #5 (P2): Compressed PlanarConfiguration == 2 TIFFs (JPEG / JP2) must enforce uniform
        //    supported unsigned sample format and per-plane BitsPerSample uniformity (e.g. rejecting [8, 16, 8]).
        do {
            let jpgR = try makeGrayJPEG(size: 16, value: 200)
            let jpgG = try makeGrayJPEG(size: 16, value: 100)
            let jpgB = try makeGrayJPEG(size: 16, value: 50)

            // 3a. Compressed JPEG PlanarConfiguration=2 with mixed [8, 16, 8] BitsPerSample -> unsupportedFormat
            let mixedJPEGURL = tempDir.appendingPathComponent("Planar2JPEGMixedBPS.tif")
            try buildPlanar2TIFF(
                width: 16, height: 16, isTiled: true, blockWidth: 16, blockHeight: 16,
                compression: 7, photometric: 2,
                bitsPerSample: [8, 16, 8],
                planePayloads: [jpgR, jpgG, jpgB]
            ).write(to: mixedJPEGURL)
            XCTAssertThrowsError(try TIFFPyramidReader(url: mixedJPEGURL)) { error in
                guard case SlideError.unsupportedFormat = error else {
                    return XCTFail("Expected SlideError.unsupportedFormat for compressed planar JPEG with [8, 16, 8], got \(error)")
                }
            }

            // 3b. Compressed JPEG PlanarConfiguration=2 with signed/float SampleFormat -> unsupportedFormat
            for (label, sf) in [("Signed", UInt16(2)), ("Float", UInt16(3))] {
                let badSFURL = tempDir.appendingPathComponent("Planar2JPEG\(label)SF.tif")
                try buildPlanar2TIFF(
                    width: 16, height: 16, isTiled: true, blockWidth: 16, blockHeight: 16,
                    compression: 7, photometric: 2,
                    bitsPerSample: [8, 8, 8],
                    sampleFormat: [sf, sf, sf],
                    planePayloads: [jpgR, jpgG, jpgB]
                ).write(to: badSFURL)
                XCTAssertThrowsError(try TIFFPyramidReader(url: badSFURL)) { error in
                    guard case SlideError.unsupportedFormat = error else {
                        return XCTFail("Expected SlideError.unsupportedFormat for \(label) compressed planar JPEG, got \(error)")
                    }
                }
            }

            // 3c. Compressed JP2 PlanarConfiguration=2 with mixed [8, 16, 8] or unsupported [12, 12, 12] -> unsupportedFormat
            for (label, bps) in [("MixedBPS", [UInt16(8), 16, 8]), ("12Bit", [UInt16(12), 12, 12])] {
                let badJP2URL = tempDir.appendingPathComponent("Planar2JP2\(label).tif")
                try buildPlanar2TIFF(
                    width: 16, height: 16, isTiled: true, blockWidth: 16, blockHeight: 16,
                    compression: 34712, photometric: 2,
                    bitsPerSample: bps,
                    planePayloads: [jpgR, jpgG, jpgB]
                ).write(to: badJP2URL)
                XCTAssertThrowsError(try TIFFPyramidReader(url: badJP2URL)) { error in
                    guard case SlideError.unsupportedFormat = error else {
                        return XCTFail("Expected SlideError.unsupportedFormat for compressed planar JP2 \(label), got \(error)")
                    }
                }
            }
        }
    }

    // MARK: - 24. P1/P2 Hardening Regressions (Pre-Allocation Budgets, Stitched Empty-L0 MRXS, Legacy Non-Cartesian MRXS, >8-bit Grayscale Restart JPEG)

    func testP1_1_OversizedCompressedHeaderAndMRXSPayloadRejectedBeforeAllocation() throws {
        func jpegSeg(_ marker: UInt8, _ body: [UInt8]) -> Data {
            let len = UInt16(body.count + 2)
            var out = Data([0xFF, marker, UInt8((len >> 8) & 0xFF), UInt8(len & 0xFF)])
            out.append(contentsOf: body)
            return out
        }
        func makeHeaderOnlyJPEG(width: UInt16, height: UInt16, precision: UInt8, sofMarker: UInt8) -> Data {
            var d = Data([0xFF, 0xD8])
            if precision == 8 {
                d.append(jpegSeg(0xDB, [0x00] + [UInt8](repeating: 1, count: 64)))
            } else {
                var qBody: [UInt8] = [0x10]
                for _ in 0..<64 { qBody.append(contentsOf: [0x00, 0x01]) }
                d.append(jpegSeg(0xDB, qBody))
            }
            d.append(jpegSeg(sofMarker, [
                precision,
                UInt8((height >> 8) & 0xFF), UInt8(height & 0xFF),
                UInt8((width >> 8) & 0xFF), UInt8(width & 0xFF),
                1, 1, 0x11, 0
            ]))
            d.append(jpegSeg(0xC4, [0x00, 1] + [UInt8](repeating: 0, count: 15) + [0]))
            d.append(jpegSeg(0xC4, [0x10, 1] + [UInt8](repeating: 0, count: 15) + [0]))
            d.append(jpegSeg(0xDA, [1, 1, 0x00, 0, 63, 0]))
            d.append(contentsOf: [0x00, 0xFF, 0xD9])
            return d
        }

        // 1a. 10000x10000 8-bit JPEG (100M pixels > 64M budget, 400 MB RGBA8 > 256 MiB) rejected before allocation
        let huge8BitJPEG = makeHeaderOnlyJPEG(width: 10_000, height: 10_000, precision: 8, sofMarker: 0xC0)
        XCTAssertNil(ImageCodec.decodeCGImage(huge8BitJPEG))
        XCTAssertThrowsError(try ImageCodec.decodeToRGBA8(huge8BitJPEG)) { error in
            guard case SlideError.decodingFailure = error else {
                return XCTFail("Expected SlideError.decodingFailure for 10000x10000 RGBA8 JPEG, got \(error)")
            }
        }
        XCTAssertThrowsError(try ImageCodec.decodeToGrayscale(huge8BitJPEG)) { error in
            guard case SlideError.decodingFailure = error else {
                return XCTFail("Expected SlideError.decodingFailure for 10000x10000 grayscale JPEG, got \(error)")
            }
        }
        XCTAssertThrowsError(try ImageCodec.decodeToPlanarFluorescence(huge8BitJPEG)) { error in
            guard case SlideError.decodingFailure = error else {
                return XCTFail("Expected SlideError.decodingFailure for 10000x10000 fluorescence JPEG, got \(error)")
            }
        }

        // 1b. Direct extractRGBA8(from:) call on an unguarded lazy 10000x10000 CGImage rejected before allocation
        let rawSource = try XCTUnwrap(CGImageSourceCreateWithData(huge8BitJPEG as CFData, nil))
        let lazyHugeCG = try XCTUnwrap(CGImageSourceCreateImageAtIndex(rawSource, 0, [kCGImageSourceShouldCache: false] as CFDictionary))
        XCTAssertEqual(lazyHugeCG.width, 10_000)
        XCTAssertEqual(lazyHugeCG.height, 10_000)
        XCTAssertThrowsError(try ImageCodec.extractRGBA8(from: lazyHugeCG)) { error in
            guard case SlideError.decodingFailure = error else {
                return XCTFail("Expected SlideError.decodingFailure in extractRGBA8 for 10000x10000 CGImage, got \(error)")
            }
        }

        // 1c. 8192x8192 12-bit SOF1 JPEG (64M pixels, 16-bit fluorescence requires 512 MiB > 256 MiB) rejected before allocation
        let huge12BitJPEG = makeHeaderOnlyJPEG(width: 8192, height: 8192, precision: 12, sofMarker: 0xC1)
        XCTAssertThrowsError(try ImageCodec.decodeToPlanarFluorescence(huge12BitJPEG)) { error in
            guard case SlideError.decodingFailure = error else {
                return XCTFail("Expected SlideError.decodingFailure for 8192x8192 12-bit fluorescence JPEG, got \(error)")
            }
        }

        // 1d. Oversized MRXS Index.dat tile record (> 256 MiB) rejected before attempting DataFilePool.read
        let mrxsDir = tempDir.appendingPathComponent("MRXS_OversizedTileRecord", isDirectory: true)
        try FileManager.default.createDirectory(at: mrxsDir, withIntermediateDirectories: true)
        let slideID = "OVERSIZEP1100001"
        let ini = """
        [GENERAL]
        SLIDE_ID = \(slideID)
        SLIDE_VERSION = 01.09
        SLIDE_TYPE = SLIDE_TYPE_BRIGHTFIELD
        IMAGENUMBER_X = 1
        IMAGENUMBER_Y = 1
        [HIERARCHICAL]
        INDEXFILE = Index.dat
        HIER_COUNT = 1
        HIER_0_NAME = Slide zoom level
        HIER_0_COUNT = 1
        HIER_0_VAL_0_SECTION = L0
        NONHIER_COUNT = 0
        [DATAFILE]
        FILE_COUNT = 1
        FILE_0 = Data0000.dat
        [L0]
        DIGITIZER_WIDTH = 16
        DIGITIZER_HEIGHT = 16
        IMAGE_CONCAT_FACTOR = 0
        IMAGE_FORMAT = PNG
        """
        try ini.write(to: mrxsDir.appendingPathComponent("Slidedat.ini"), atomically: true, encoding: .utf8)
        try Data(count: 64).write(to: mrxsDir.appendingPathComponent("Data0000.dat"))
        let oversizedRecordSize: UInt32 = 300 * 1024 * 1024
        let badIdx = buildMRXSIndexDat(
            slideID: slideID,
            hierRecords: [[(0, 0, oversizedRecordSize, 0)]],
            nonHierRecords: []
        )
        try badIdx.write(to: mrxsDir.appendingPathComponent("Index.dat"))
        XCTAssertThrowsError(try MRXSReader(url: mrxsDir)) { error in
            guard case SlideError.corruptIndex = error else {
                return XCTFail("Expected SlideError.corruptIndex for >256 MiB MRXS tile record, got \(error)")
            }
        }
    }

    func testP1_2_StitchedMRXSEmptyLevel0ValidLevel1RendersCorrectly() async throws {
        func makeQuadrantPNG(tl: (UInt8, UInt8, UInt8), other: (UInt8, UInt8, UInt8), size: Int = 16) throws -> Data {
            var px = [UInt8](repeating: 255, count: size * size * 4)
            for y in 0..<size {
                for x in 0..<size {
                    let c = (x < size / 2 && y < size / 2) ? tl : other
                    let o = (y * size + x) * 4
                    px[o] = c.0; px[o + 1] = c.1; px[o + 2] = c.2; px[o + 3] = 255
                }
            }
            let cs = CGColorSpace(name: CGColorSpace.sRGB)!
            let ctx = CGContext(
                data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: size * 4,
                space: cs, bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.noneSkipLast.rawValue
            )!
            _ = px.withUnsafeBytes { memcpy(ctx.data!, $0.baseAddress!, size * size * 4) }
            let cg = ctx.makeImage()!
            let out = NSMutableData()
            let dst = CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil)!
            CGImageDestinationAddImage(dst, cg, nil)
            XCTAssertTrue(CGImageDestinationFinalize(dst))
            return out as Data
        }
        func appendI32(_ d: inout Data, _ v: Int32) {
            var le = v.littleEndian; withUnsafeBytes(of: &le) { d.append(contentsOf: $0) }
        }

        // 2a. Nominal overlap stitching with completely empty Level 0 and valid Level 1
        do {
            let dir = tempDir.appendingPathComponent("MRXS_StitchedEmptyL0Overlap", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let slideID = "STITCHOVP1200001"
            let ini = """
            [GENERAL]
            SLIDE_ID = \(slideID)
            SLIDE_VERSION = 01.09
            SLIDE_TYPE = SLIDE_TYPE_BRIGHTFIELD
            IMAGENUMBER_X = 2
            IMAGENUMBER_Y = 2
            CameraImageDivisionsPerSide = 1
            [HIERARCHICAL]
            INDEXFILE = Index.dat
            HIER_COUNT = 1
            HIER_0_NAME = Slide zoom level
            HIER_0_COUNT = 2
            HIER_0_VAL_0_SECTION = L0
            HIER_0_VAL_1_SECTION = L1
            NONHIER_COUNT = 0
            [DATAFILE]
            FILE_COUNT = 1
            FILE_0 = Data0000.dat
            [L0]
            DIGITIZER_WIDTH = 16
            DIGITIZER_HEIGHT = 16
            IMAGE_CONCAT_FACTOR = 0
            OVERLAP_X = 4
            OVERLAP_Y = 4
            IMAGE_FORMAT = PNG
            [L1]
            DIGITIZER_WIDTH = 16
            DIGITIZER_HEIGHT = 16
            IMAGE_CONCAT_FACTOR = 1
            IMAGE_FORMAT = PNG
            """
            try ini.write(to: dir.appendingPathComponent("Slidedat.ini"), atomically: true, encoding: .utf8)
            let l1PNG = try makeQuadrantPNG(tl: (180, 90, 40), other: (180, 90, 40))
            try l1PNG.write(to: dir.appendingPathComponent("Data0000.dat"))
            let idx = buildMRXSIndexDat(
                slideID: slideID,
                hierRecords: [
                    [],                                 // Level 0 empty
                    [(0, 0, UInt32(l1PNG.count), 0)]    // Level 1 valid
                ],
                nonHierRecords: []
            )
            try idx.write(to: dir.appendingPathComponent("Index.dat"))

            let reader = try MRXSReader(url: dir)
            XCTAssertEqual(reader.metadata.levels.count, 2)
            XCTAssertEqual(reader.metadata.baseWidth, 28)
            XCTAssertEqual(reader.metadata.baseHeight, 28)
            XCTAssertEqual(reader.metadata.levels[1].width, 14)
            XCTAssertEqual(reader.metadata.levels[1].height, 14)

            let l0Tile = try await reader.readTile(level: 0, col: 0, row: 0, planeGroup: 0)
            XCTAssertNil(l0Tile)
            let l1Tile = try await reader.readTile(level: 1, col: 0, row: 0, planeGroup: 0)
            guard case .rgba8(let w, _, let rgba) = l1Tile else {
                return XCTFail("Expected stitched .rgba8 tile at Level 1 when Level 0 is empty")
            }
            let pxOff = (7 * w + 7) * 4
            XCTAssertEqual(rgba[pxOff], 180)
            XCTAssertEqual(rgba[pxOff + 1], 90)
            XCTAssertEqual(rgba[pxOff + 2], 40)
            XCTAssertEqual(rgba[pxOff + 3], 255)
        }

        // 2b. Position-buffer stitching with empty Level 0, valid Level 1, and mixed camera active flags (only camera 0 active)
        do {
            let dir = tempDir.appendingPathComponent("MRXS_StitchedEmptyL0PosBuf", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let slideID = "STITCHPBP1200002"
            let ini = """
            [GENERAL]
            SLIDE_ID = \(slideID)
            SLIDE_VERSION = 01.09
            SLIDE_TYPE = SLIDE_TYPE_BRIGHTFIELD
            IMAGENUMBER_X = 2
            IMAGENUMBER_Y = 2
            CameraImageDivisionsPerSide = 1
            [HIERARCHICAL]
            INDEXFILE = Index.dat
            HIER_COUNT = 1
            HIER_0_NAME = Slide zoom level
            HIER_0_COUNT = 2
            HIER_0_VAL_0_SECTION = L0
            HIER_0_VAL_1_SECTION = L1
            NONHIER_COUNT = 1
            NONHIER_0_NAME = VIMSLIDE_POSITION_BUFFER
            NONHIER_0_COUNT = 1
            NONHIER_0_VAL_0 = default
            [DATAFILE]
            FILE_COUNT = 1
            FILE_0 = Data0000.dat
            [L0]
            DIGITIZER_WIDTH = 16
            DIGITIZER_HEIGHT = 16
            IMAGE_CONCAT_FACTOR = 0
            IMAGE_FORMAT = PNG
            [L1]
            DIGITIZER_WIDTH = 16
            DIGITIZER_HEIGHT = 16
            IMAGE_CONCAT_FACTOR = 1
            IMAGE_FORMAT = PNG
            """
            try ini.write(to: dir.appendingPathComponent("Slidedat.ini"), atomically: true, encoding: .utf8)

            let l1PNG = try makeQuadrantPNG(tl: (210, 40, 20), other: (0, 0, 250))
            var posBuf = Data()
            // Camera (0,0): flag = 1 at (100, 200)
            posBuf.append(1); appendI32(&posBuf, 100); appendI32(&posBuf, 200)
            // Cameras (1,0), (0,1), (1,1): flag = 0 (unscanned)
            for _ in 0..<3 {
                posBuf.append(0); appendI32(&posBuf, 0); appendI32(&posBuf, 0)
            }

            var blob = Data()
            let l1Off = UInt32(blob.count); blob.append(l1PNG)
            let posOff = UInt32(blob.count); blob.append(posBuf)
            try blob.write(to: dir.appendingPathComponent("Data0000.dat"))

            let idx = buildMRXSIndexDat(
                slideID: slideID,
                hierRecords: [
                    [],
                    [(0, l1Off, UInt32(l1PNG.count), 0)]
                ],
                nonHierRecords: [(posOff, UInt32(posBuf.count), 0)]
            )
            try idx.write(to: dir.appendingPathComponent("Index.dat"))

            let reader = try MRXSReader(url: dir)
            XCTAssertEqual(reader.metadata.baseWidth, 16)
            XCTAssertEqual(reader.metadata.baseHeight, 16)
            XCTAssertEqual(reader.metadata.levels[1].width, 8)
            XCTAssertEqual(reader.metadata.levels[1].height, 8)

            let l1Tile = try await reader.readTile(level: 1, col: 0, row: 0, planeGroup: 0)
            guard case .rgba8(let w, _, let rgba) = l1Tile else {
                return XCTFail("Expected stitched .rgba8 tile at Level 1 with VIMSLIDE_POSITION_BUFFER")
            }
            let pxOff = (4 * w + 4) * 4
            XCTAssertEqual(rgba[pxOff], 210)
            XCTAssertEqual(rgba[pxOff + 1], 40)
            XCTAssertEqual(rgba[pxOff + 2], 20)
            XCTAssertEqual(rgba[pxOff + 3], 255)
        }
    }

    func testP2_1_LegacyNonCartesianMRXSEmptySparseFilterFallback() async throws {
        func makeSolidPNG(r: UInt8, g: UInt8, b: UInt8, size: Int = 16) throws -> Data {
            var px = [UInt8](repeating: 255, count: size * size * 4)
            for i in 0..<(size * size) { px[i * 4] = r; px[i * 4 + 1] = g; px[i * 4 + 2] = b }
            let cs = CGColorSpace(name: CGColorSpace.sRGB)!
            let ctx = CGContext(
                data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: size * 4,
                space: cs, bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.noneSkipLast.rawValue
            )!
            _ = px.withUnsafeBytes { memcpy(ctx.data!, $0.baseAddress!, size * size * 4) }
            let cg = ctx.makeImage()!
            let out = NSMutableData()
            let dst = CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil)!
            CGImageDestinationAddImage(dst, cg, nil)
            XCTAssertTrue(CGImageDestinationFinalize(dst))
            return out as Data
        }

        let dir = tempDir.appendingPathComponent("MRXS_LegacyNonCartesianEmptySparse", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let slideID = "LEGACYP210000001"
        let ini = """
        [GENERAL]
        SLIDE_ID = \(slideID)
        SLIDE_VERSION = 01.09
        SLIDE_TYPE = SLIDE_TYPE_FLUORESCENCE
        IMAGENUMBER_X = 1
        IMAGENUMBER_Y = 1
        [HIERARCHICAL]
        INDEXFILE = Index.dat
        HIER_COUNT = 2
        HIER_0_NAME = Slide zoom level
        HIER_0_COUNT = 2
        HIER_0_VAL_0_SECTION = L0
        HIER_0_VAL_1_SECTION = L1
        HIER_1_NAME = Slide filter level
        HIER_1_COUNT = 4
        HIER_1_VAL_0 = FilterLevel_0
        HIER_1_VAL_0_SECTION = FILTER_0
        HIER_1_VAL_1 = FilterLevel_1
        HIER_1_VAL_2 = FilterLevel_2
        HIER_1_VAL_2_SECTION = FILTER_1
        HIER_1_VAL_3 = FilterLevel_3
        NONHIER_COUNT = 0
        [DATAFILE]
        FILE_COUNT = 1
        FILE_0 = Data0000.dat
        [L0]
        DIGITIZER_WIDTH = 16
        DIGITIZER_HEIGHT = 16
        IMAGE_CONCAT_FACTOR = 0
        IMAGE_FORMAT = PNG
        [L1]
        DIGITIZER_WIDTH = 16
        DIGITIZER_HEIGHT = 16
        IMAGE_CONCAT_FACTOR = 1
        IMAGE_FORMAT = PNG
        [FILTER_0]
        FILTER_NAME = DAPI
        STORING_CHANNEL_NUMBER = 0
        DATA_IN_THIS_FILTER_LEVEL = FilterLevel_0
        [FILTER_1]
        FILTER_NAME = FITC
        STORING_CHANNEL_NUMBER = 0
        DATA_IN_THIS_FILTER_LEVEL = FilterLevel_2
        """
        try ini.write(to: dir.appendingPathComponent("Slidedat.ini"), atomically: true, encoding: .utf8)

        let pngA = try makeSolidPNG(r: 200, g: 0, b: 0)
        try pngA.write(to: dir.appendingPathComponent("Data0000.dat"))

        // 3a. Legacy 4-record non-Cartesian pointer table (slots 0..1 = DAPI, slots 2..3 = empty fallback; ownSlot=4 is OOB)
        let legacy4Idx = buildMRXSIndexDat(
            slideID: slideID,
            hierRecords: [
                [(0, 0, UInt32(pngA.count), 0)], [],
                [], []
            ],
            nonHierRecords: []
        )
        try legacy4Idx.write(to: dir.appendingPathComponent("Index.dat"))
        let reader4 = try MRXSReader(url: dir)
        let g0L0 = try await reader4.readTile(level: 0, col: 0, row: 0, planeGroup: 0)
        XCTAssertEqual(g0L0?.channelPlane(componentIndex: 0)?.data[0], 200)
        let g1L0 = try await reader4.readTile(level: 0, col: 0, row: 0, planeGroup: 1)
        let g1L1 = try await reader4.readTile(level: 1, col: 0, row: 0, planeGroup: 1)
        XCTAssertNil(g1L0)
        XCTAssertNil(g1L1)

        // 3b. Legacy 2-record pointer table (only DAPI present; no in-bounds fallback for empty FilterLevel_2)
        let legacy2Idx = buildMRXSIndexDat(
            slideID: slideID,
            hierRecords: [
                [(0, 0, UInt32(pngA.count), 0)], []
            ],
            nonHierRecords: []
        )
        try legacy2Idx.write(to: dir.appendingPathComponent("Index.dat"))
        let reader2 = try MRXSReader(url: dir)
        let g0L0Two = try await reader2.readTile(level: 0, col: 0, row: 0, planeGroup: 0)
        XCTAssertEqual(g0L0Two?.channelPlane(componentIndex: 0)?.data[0], 200)
        let g1L0Two = try await reader2.readTile(level: 0, col: 0, row: 0, planeGroup: 1)
        let g1L1Two = try await reader2.readTile(level: 1, col: 0, row: 0, planeGroup: 1)
        XCTAssertNil(g1L0Two)
        XCTAssertNil(g1L1Two)
    }

    func testP2_2_HighBitDepthGrayscaleRestartMarkerJPEG() async throws {
        func jpegSeg(_ marker: UInt8, _ body: [UInt8]) -> Data {
            let len = UInt16(body.count + 2)
            var out = Data([0xFF, marker, UInt8((len >> 8) & 0xFF), UInt8(len & 0xFF)])
            out.append(contentsOf: body)
            return out
        }
        func packBits(_ bits: String) -> Data {
            var padded = bits
            while padded.count % 8 != 0 { padded.append("1") }
            var out = Data()
            var idx = padded.startIndex
            while idx < padded.endIndex {
                let next = padded.index(idx, offsetBy: 8)
                let b = UInt8(padded[idx..<next], radix: 2)!
                out.append(b)
                if b == 0xFF { out.append(0x00) }
                idx = next
            }
            return out
        }
        func binary(_ value: Int, width: Int) -> String {
            let raw = String(value, radix: 2)
            return raw.count < width ? String(repeating: "0", count: width - raw.count) + raw : raw
        }

        // Build a valid 12-bit Extended Sequential (SOF1) grayscale JPEG (16x8, 2 MCUs, DRI=1)
        // 12-bit IDCT DC scaling: pixel = 2048 + DC/8 (range 0..4095 -> scaled to 0..65535)
        // MCU 0 (x=0..7): DC = +12000 -> 3548/4095 (~56782 in 16-bit)
        // MCU 1 (x=8..15): DC = -12000 -> 548/4095 (~8770 in 16-bit)
        var jpg = Data([0xFF, 0xD8])
        var dqtBody: [UInt8] = [0x10]
        for _ in 0..<64 { dqtBody.append(contentsOf: [0x00, 0x01]) }
        jpg.append(jpegSeg(0xDB, dqtBody))
        jpg.append(jpegSeg(0xC1, [12, 0, 8, 0, 16, 1, 1, 0x11, 0]))
        jpg.append(jpegSeg(0xC4, [0x00, 0, 3] + [UInt8](repeating: 0, count: 14) + [0, 13, 14]))
        jpg.append(jpegSeg(0xC4, [0x10, 1] + [UInt8](repeating: 0, count: 15) + [0x00]))
        jpg.append(jpegSeg(0xDD, [0, 1]))
        jpg.append(jpegSeg(0xDA, [1, 1, 0x00, 0, 63, 0]))
        let mcu0Start = UInt32(jpg.count)
        jpg.append(packBits("10" + binary(12_000, width: 14) + "0"))
        jpg.append(contentsOf: [0xFF, 0xD0]) // RST0
        let mcu1Start = UInt32(jpg.count)
        jpg.append(packBits("10" + binary(16_383 - 12_000, width: 14) + "0"))
        jpg.append(contentsOf: [0xFF, 0xD9]) // EOI

        func build12BitGrayRestartTIFF(photometric: UInt16) -> Data {
            func appendU16(_ d: inout Data, _ v: UInt16) {
                var le = v.littleEndian; withUnsafeBytes(of: &le) { d.append(contentsOf: $0) }
            }
            func appendU32(_ d: inout Data, _ v: UInt32) {
                var le = v.littleEndian; withUnsafeBytes(of: &le) { d.append(contentsOf: $0) }
            }
            func patchU32(_ d: inout Data, at pos: Int, value: UInt32) {
                var le = value.littleEndian; withUnsafeBytes(of: &le) { d.replaceSubrange(pos..<(pos + 4), with: $0) }
            }
            var out = Data([0x49, 0x49, 42, 0])
            let firstIFDPtr = out.count
            appendU32(&out, 0)
            let stripOff = UInt32(out.count)
            out.append(jpg)
            let mcuStartsOff = UInt32(out.count)
            appendU32(&out, mcu0Start)
            appendU32(&out, mcu1Start)

            let entries: [(UInt16, UInt16, UInt32, UInt32)] = [
                (256, 4, 1, 16),
                (257, 4, 1, 8),
                (258, 3, 1, 12),
                (259, 3, 1, 7),
                (262, 3, 1, UInt32(photometric)),
                (273, 4, 1, stripOff),
                (277, 3, 1, 1),
                (278, 4, 1, 8),
                (279, 4, 1, UInt32(jpg.count)),
                (65426, 4, 2, mcuStartsOff)
            ]
            let ifdStart = UInt32(out.count)
            patchU32(&out, at: firstIFDPtr, value: ifdStart)
            appendU16(&out, UInt16(entries.count))
            for (tag, type, count, val) in entries {
                appendU16(&out, tag); appendU16(&out, type); appendU32(&out, count); appendU32(&out, val)
            }
            appendU32(&out, 0)
            return out
        }

        func readU16LE(_ data: Data, pixelIndex: Int) -> UInt16 {
            let o = pixelIndex * 2
            return UInt16(data[o]) | (UInt16(data[o + 1]) << 8)
        }

        // 4a. BlackIsZero (photometric = 1): left half bright (> 45000), right half dark (< 15000) across all 8 rows
        let minIsBlackURL = tempDir.appendingPathComponent("Gray12Restart_BlackIsZero.tif")
        try build12BitGrayRestartTIFF(photometric: 1).write(to: minIsBlackURL)
        let reader = try TIFFPyramidReader(url: minIsBlackURL)
        let tile = try await reader.readTile(level: 0, col: 0, row: 0, planeGroup: 0)
        guard case .gray16(let w, let h, let data) = tile else {
            return XCTFail("Expected .gray16 tile for 12-bit grayscale restart-marker JPEG, got \(String(describing: tile))")
        }
        XCTAssertEqual(w, 16)
        XCTAssertEqual(h, 8)
        XCTAssertEqual(data.count, 16 * 8 * 2)
        for y in 0..<8 {
            XCTAssertGreaterThan(readU16LE(data, pixelIndex: y * 16 + 0), 45_000, "Row \(y) left block should be bright 16-bit")
            XCTAssertGreaterThan(readU16LE(data, pixelIndex: y * 16 + 7), 45_000, "Row \(y) left block edge should be bright 16-bit")
            XCTAssertLessThan(readU16LE(data, pixelIndex: y * 16 + 8), 15_000, "Row \(y) right block should be dark 16-bit")
            XCTAssertLessThan(readU16LE(data, pixelIndex: y * 16 + 15), 15_000, "Row \(y) right block edge should be dark 16-bit")
        }

        // 4b. WhiteIsZero (photometric = 0): inverted 16-bit values (left half dark, right half bright)
        let minIsWhiteURL = tempDir.appendingPathComponent("Gray12Restart_WhiteIsZero.tif")
        try build12BitGrayRestartTIFF(photometric: 0).write(to: minIsWhiteURL)
        let invReader = try TIFFPyramidReader(url: minIsWhiteURL)
        let invTile = try await invReader.readTile(level: 0, col: 0, row: 0, planeGroup: 0)
        guard case .gray16(let iw, let ih, let invData) = invTile else {
            return XCTFail("Expected .gray16 tile for inverted 12-bit grayscale restart-marker JPEG")
        }
        XCTAssertEqual(iw, 16)
        XCTAssertEqual(ih, 8)
        XCTAssertLessThan(readU16LE(invData, pixelIndex: 0), 20_000)
        XCTAssertGreaterThan(readU16LE(invData, pixelIndex: 7 * 16 + 15), 50_000)
    }

    func testP2_3_OverBudgetMRXSPositionBufferThrowsInsteadOfRegularGridFallback() throws {
        let tile = try makeJPEG(width: 16, height: 16, r: 180, g: 120, b: 90)
        let overBudgetSize: UInt32 = 300 * 1024 * 1024

        func makeIni(slideID: String, nonHierLayer: String, nonHierVal: String, overlapX: Int = 0) -> String {
            """
            [GENERAL]
            SLIDE_ID = \(slideID)
            SLIDE_VERSION = 01.09
            SLIDE_TYPE = SLIDE_TYPE_BRIGHTFIELD
            IMAGENUMBER_X = 2
            IMAGENUMBER_Y = 1
            CameraImageDivisionsPerSide = 1
            [HIERARCHICAL]
            INDEXFILE = Index.dat
            HIER_COUNT = 1
            HIER_0_NAME = Slide zoom level
            HIER_0_COUNT = 1
            HIER_0_VAL_0_SECTION = L0
            NONHIER_COUNT = 1
            NONHIER_0_NAME = \(nonHierLayer)
            NONHIER_0_COUNT = 1
            NONHIER_0_VAL_0 = \(nonHierVal)
            [DATAFILE]
            FILE_COUNT = 1
            FILE_0 = Data0000.dat
            [L0]
            DIGITIZER_WIDTH = 16
            DIGITIZER_HEIGHT = 16
            OVERLAP_X = \(overlapX)
            OVERLAP_Y = 0
            IMAGE_CONCAT_FACTOR = 0
            IMAGE_FORMAT = JPEG
            """
        }

        // 1. Over-budget uncompressed VIMSLIDE_POSITION_BUFFER (> 256 MiB) with zero nominal overlap
        // must throw SlideError.corruptIndex instead of silently opening with an unstitched regular grid.
        do {
            let dir = tempDir.appendingPathComponent("MRXS_OverBudgetPosBuf_NoOverlap", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let slideID = "POSBUDGET0000001"
            try makeIni(slideID: slideID, nonHierLayer: "VIMSLIDE_POSITION_BUFFER", nonHierVal: "default", overlapX: 0)
                .write(to: dir.appendingPathComponent("Slidedat.ini"), atomically: true, encoding: .utf8)
            try tile.write(to: dir.appendingPathComponent("Data0000.dat"))
            let idx = buildMRXSIndexDat(
                slideID: slideID,
                hierRecords: [[(0, 0, UInt32(tile.count), 0), (1, 0, UInt32(tile.count), 0)]],
                nonHierRecords: [(0, overBudgetSize, 0)]
            )
            try idx.write(to: dir.appendingPathComponent("Index.dat"))
            XCTAssertThrowsError(try MRXSReader(url: dir)) { error in
                guard case SlideError.corruptIndex = error else {
                    return XCTFail("Expected SlideError.corruptIndex for >256 MiB VIMSLIDE_POSITION_BUFFER, got \(error)")
                }
            }
        }

        // 2. Over-budget VIMSLIDE_POSITION_BUFFER with nominal overlap must also throw SlideError.corruptIndex
        // instead of falling back to the nominal-overlap regular camera grid.
        do {
            let dir = tempDir.appendingPathComponent("MRXS_OverBudgetPosBuf_WithOverlap", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let slideID = "POSBUDGET0000002"
            try makeIni(slideID: slideID, nonHierLayer: "VIMSLIDE_POSITION_BUFFER", nonHierVal: "default", overlapX: 4)
                .write(to: dir.appendingPathComponent("Slidedat.ini"), atomically: true, encoding: .utf8)
            try tile.write(to: dir.appendingPathComponent("Data0000.dat"))
            let idx = buildMRXSIndexDat(
                slideID: slideID,
                hierRecords: [[(0, 0, UInt32(tile.count), 0), (1, 0, UInt32(tile.count), 0)]],
                nonHierRecords: [(0, overBudgetSize, 0)]
            )
            try idx.write(to: dir.appendingPathComponent("Index.dat"))
            XCTAssertThrowsError(try MRXSReader(url: dir)) { error in
                guard case SlideError.corruptIndex = error else {
                    return XCTFail("Expected SlideError.corruptIndex for >256 MiB VIMSLIDE_POSITION_BUFFER with overlap, got \(error)")
                }
            }
        }

        // 3. Compressed StitchingIntensityLayer whose decompressed output exceeds budget must throw instead of silently falling back.
        do {
            let dir = tempDir.appendingPathComponent("MRXS_OverBudgetCompressedPosBuf", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let slideID = "POSBUDGET0000003"
            try makeIni(slideID: slideID, nonHierLayer: "StitchingIntensityLayer", nonHierVal: "StitchingIntensityLevel", overlapX: 4)
                .write(to: dir.appendingPathComponent("Slidedat.ini"), atomically: true, encoding: .utf8)
            let deflateBomb = try compressZlib(Data(count: 128 * 1024))
            var blob = tile
            let bombOff = UInt32(blob.count)
            blob.append(deflateBomb)
            try blob.write(to: dir.appendingPathComponent("Data0000.dat"))
            let idx = buildMRXSIndexDat(
                slideID: slideID,
                hierRecords: [[(0, 0, UInt32(tile.count), 0), (1, 0, UInt32(tile.count), 0)]],
                nonHierRecords: [(bombOff, UInt32(deflateBomb.count), 0)]
            )
            try idx.write(to: dir.appendingPathComponent("Index.dat"))
            XCTAssertThrowsError(try MRXSReader(url: dir)) { error in
                guard case SlideError.decodingFailure = error else {
                    return XCTFail("Expected SlideError.decodingFailure for over-budget compressed StitchingIntensityLayer, got \(error)")
                }
            }
        }

        // 4. Truncated/malformed present VIMSLIDE_POSITION_BUFFER (non-multiple of 9 bytes) must throw corruptIndex.
        do {
            let dir = tempDir.appendingPathComponent("MRXS_TruncatedPosBuf", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let slideID = "POSBUDGET0000004"
            try makeIni(slideID: slideID, nonHierLayer: "VIMSLIDE_POSITION_BUFFER", nonHierVal: "default", overlapX: 0)
                .write(to: dir.appendingPathComponent("Slidedat.ini"), atomically: true, encoding: .utf8)
            var blob = tile
            let truncOff = UInt32(blob.count)
            blob.append(Data([1, 0, 0, 0, 0]))
            try blob.write(to: dir.appendingPathComponent("Data0000.dat"))
            let idx = buildMRXSIndexDat(
                slideID: slideID,
                hierRecords: [[(0, 0, UInt32(tile.count), 0), (1, 0, UInt32(tile.count), 0)]],
                nonHierRecords: [(truncOff, 5, 0)]
            )
            try idx.write(to: dir.appendingPathComponent("Index.dat"))
            XCTAssertThrowsError(try MRXSReader(url: dir)) { error in
                guard case SlideError.corruptIndex = error else {
                    return XCTFail("Expected SlideError.corruptIndex for truncated VIMSLIDE_POSITION_BUFFER, got \(error)")
                }
            }
        }

        // 5. Control: genuinely absent/empty VIMSLIDE_POSITION_BUFFER (zero-length record or zero list head) still opens cleanly.
        do {
            let dir = tempDir.appendingPathComponent("MRXS_AbsentPosBufControl", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let slideID = "POSBUDGET0000005"
            try makeIni(slideID: slideID, nonHierLayer: "VIMSLIDE_POSITION_BUFFER", nonHierVal: "default", overlapX: 0)
                .write(to: dir.appendingPathComponent("Slidedat.ini"), atomically: true, encoding: .utf8)
            try tile.write(to: dir.appendingPathComponent("Data0000.dat"))
            let emptyRecIdx = buildMRXSIndexDat(
                slideID: slideID,
                hierRecords: [[(0, 0, UInt32(tile.count), 0), (1, 0, UInt32(tile.count), 0)]],
                nonHierRecords: [(0, 0, 0)]
            )
            try emptyRecIdx.write(to: dir.appendingPathComponent("Index.dat"))
            let reader = try MRXSReader(url: dir)
            XCTAssertEqual(reader.metadata.baseWidth, 32)
            XCTAssertEqual(reader.metadata.baseHeight, 16)
        }
    }
}

private final class CountingMockFluorescenceReader: SlideReader, @unchecked Sendable {
    let metadata: SlideMetadata
    private let tileSize: Int
    private let planeCountPerGroup: Int
    private let sharedPlaneData: Data
    private let lock = NSLock()
    private var _totalReadCount: Int = 0

    var totalReadCount: Int {
        lock.withLock { _totalReadCount }
    }

    func resetCounts() {
        lock.withLock { _totalReadCount = 0 }
    }

    private func incrementReadCount() {
        lock.withLock { _totalReadCount += 1 }
    }

    init(tilesX: Int, tilesY: Int, tileSize: Int, planeCountPerGroup: Int, pixelValue: UInt16) {
        self.tileSize = tileSize
        self.planeCountPerGroup = planeCountPerGroup
        var buf = Data(count: tileSize * tileSize * 2)
        buf.withUnsafeMutableBytes { raw in
            guard let ptr = raw.baseAddress?.assumingMemoryBound(to: UInt16.self) else { return }
            let le = pixelValue.littleEndian
            for i in 0..<(tileSize * tileSize) {
                ptr[i] = le
            }
        }
        self.sharedPlaneData = buf

        let level = PyramidLevel(
            index: 0,
            width: tilesX * tileSize,
            height: tilesY * tileSize,
            downsample: 1.0,
            tileWidth: tileSize,
            tileHeight: tileSize
        )
        let channels = (0..<planeCountPerGroup).map { idx in
            SlideChannel(
                id: idx,
                name: "Ch\(idx)",
                defaultColor: SIMD3<Float>(0, 1, 0),
                bitDepth: 16,
                planeGroup: 0,
                componentIndex: idx
            )
        }
        self.metadata = SlideMetadata(
            title: "MockFluo",
            sourceURL: URL(fileURLWithPath: "/tmp/mock.ome.tif"),
            format: .omeTiff,
            colorMode: .fluorescenceMultiChannel,
            levels: [level],
            channels: channels,
            objectiveMagnification: 20,
            micronsPerPixelX: 0.5,
            micronsPerPixelY: 0.5
        )
    }

    func readTile(level: Int, col: Int, row: Int, planeGroup: Int) async throws -> DecodedTile? {
        incrementReadCount()
        if planeCountPerGroup == 1 {
            return .gray16(width: tileSize, height: tileSize, data: sharedPlaneData)
        } else {
            return .planar16(width: tileSize, height: tileSize, planes: Array(repeating: sharedPlaneData, count: planeCountPerGroup))
        }
    }

    func readAssociatedImage(_ kind: AssociatedImageKind) async throws -> CGImage? {
        nil
    }
}

// MARK: - Minimal Test-Only Classic TIFF & BigTIFF Builders

private struct SimpleClassicTIFFBuilder {
    private struct TagEntry {
        let tag: UInt16
        let type: UInt16
        let count: UInt32
        let valueBytes: Data
    }

    private struct PageSpec {
        var entries: [TagEntry]
    }

    private var pages: [PageSpec] = []

    mutating func addRawIFD(width: Int, height: Int, samples: UInt16, photo: UInt16, blocks: [Data],
                            tileEdge: Int? = nil, rowsPerStrip: Int? = nil, compression: UInt16 = 1,
                            orientation: UInt16 = 1, palette: [UInt16]? = nil, description: String? = nil,
                            chroma: [UInt16]? = nil, iccProfile: Data? = nil) {
        var entries = [
            u32Tag(256, UInt32(width)), u32Tag(257, UInt32(height)),
            u16ArrayTag(258, Array(repeating: 8, count: Int(samples))), u16Tag(259, compression),
            u16Tag(262, photo), u16Tag(274, orientation), u16Tag(277, samples),
            rationalTag(282, num: 40000, den: 1), rationalTag(283, num: 20000, den: 1), u16Tag(296, 3)
        ]
        if let description { entries.append(asciiTag(270, description)) }
        if let palette { entries.append(u16ArrayTag(320, palette)) }
        if let chroma { entries.append(u16ArrayTag(530, chroma)) }
        if let iccProfile { entries.append(TagEntry(tag: 34675, type: 7, count: UInt32(iccProfile.count), valueBytes: iccProfile)) }
        if let tileEdge {
            entries += [u32Tag(322, UInt32(tileEdge)), u32Tag(323, UInt32(tileEdge))]
        } else {
            entries.append(u32Tag(278, UInt32(rowsPerStrip ?? (height / max(1, blocks.count)))))
        }
        entries.append(u32ArrayTag(tileEdge == nil ? 273 : 324, Array(repeating: 0, count: blocks.count)))
        entries.append(u32ArrayTag(tileEdge == nil ? 279 : 325, blocks.map { UInt32($0.count) }))
        pages.append(PageSpec(entries: entries))
        tilePayloads.append(blocks)
        isTiledFlags.append(tileEdge != nil)
    }

    mutating func addTiledJPEGIFD(width: Int, height: Int, tileWidth: Int, tileHeight: Int, tiles: [Data], description: String?) {
        var entries: [TagEntry] = []
        entries.append(u32Tag(256, UInt32(width)))
        entries.append(u32Tag(257, UInt32(height)))
        entries.append(u16ArrayTag(258, [8, 8, 8]))
        entries.append(u16Tag(259, 7)) // JPEG
        entries.append(u16Tag(262, 6)) // YCbCr
        if let description { entries.append(asciiTag(270, description)) }
        entries.append(u16Tag(277, 3))
        entries.append(u32Tag(322, UInt32(tileWidth)))
        entries.append(u32Tag(323, UInt32(tileHeight)))
        // Placeholder tile offsets (324) and counts (325)
        entries.append(TagEntry(tag: 324, type: 4, count: UInt32(tiles.count), valueBytes: Data(repeating: 0, count: tiles.count * 4)))
        entries.append(u32ArrayTag(325, tiles.map { UInt32($0.count) }))
        pages.append(PageSpec(entries: entries))
        tilePayloads.append(tiles)
        isTiledFlags.append(true)
    }

    mutating func addStrippedJPEGIFD(width: Int, height: Int, strip: Data, description: String?, xResCm: UInt32? = nil, sourceLens: Float? = nil) {
        var entries: [TagEntry] = []
        entries.append(u32Tag(256, UInt32(width)))
        entries.append(u32Tag(257, UInt32(height)))
        entries.append(u16ArrayTag(258, [8, 8, 8]))
        entries.append(u16Tag(259, 7))
        entries.append(u16Tag(262, 6))
        if let description { entries.append(asciiTag(270, description)) }
        entries.append(TagEntry(tag: 273, type: 4, count: 1, valueBytes: Data(repeating: 0, count: 4)))
        entries.append(u16Tag(277, 3))
        entries.append(u32Tag(278, UInt32(height)))
        entries.append(u32Tag(279, UInt32(strip.count)))
        if let xResCm {
            entries.append(rationalTag(282, num: xResCm, den: 1))
            entries.append(rationalTag(283, num: xResCm, den: 1))
            entries.append(u16Tag(296, 3)) // cm
        }
        if let sourceLens {
            entries.append(floatTag(65421, sourceLens))
        }
        pages.append(PageSpec(entries: entries))
        tilePayloads.append([strip])
        isTiledFlags.append(false)
    }

    mutating func addStrippedNDPIWithMcuStarts(width: Int, height: Int, strip: Data, mcuStarts: [UInt32], xResCm: UInt32, sourceLens: Float) {
        var entries: [TagEntry] = []
        entries.append(u32Tag(256, UInt32(width)))
        entries.append(u32Tag(257, UInt32(height)))
        entries.append(u16ArrayTag(258, [8, 8, 8]))
        entries.append(u16Tag(259, 7))
        entries.append(u16Tag(262, 6))
        entries.append(TagEntry(tag: 273, type: 4, count: 1, valueBytes: Data(repeating: 0, count: 4)))
        entries.append(u16Tag(277, 3))
        entries.append(u32Tag(278, UInt32(height)))
        entries.append(u32Tag(279, UInt32(strip.count)))
        entries.append(rationalTag(282, num: xResCm, den: 1))
        entries.append(rationalTag(283, num: xResCm, den: 1))
        entries.append(u16Tag(296, 3))
        entries.append(u32Tag(65420, 1))
        entries.append(floatTag(65421, sourceLens))
        entries.append(u32ArrayTag(65426, mcuStarts))
        pages.append(PageSpec(entries: entries))
        tilePayloads.append([strip])
        isTiledFlags.append(false)
    }

    mutating func addTiledPlanarRGBIFD(width: Int, height: Int, tileWidth: Int, tileHeight: Int, planes: [Data], description: String?) {
        var entries: [TagEntry] = []
        entries.append(u32Tag(256, UInt32(width)))
        entries.append(u32Tag(257, UInt32(height)))
        entries.append(u16ArrayTag(258, [8, 8, 8]))
        entries.append(u16Tag(259, 1)) // Uncompressed
        entries.append(u16Tag(262, 2)) // RGB
        if let description { entries.append(asciiTag(270, description)) }
        entries.append(u16Tag(277, 3))
        entries.append(u16Tag(284, 2)) // PlanarConfiguration = 2
        entries.append(u32Tag(322, UInt32(tileWidth)))
        entries.append(u32Tag(323, UInt32(tileHeight)))
        entries.append(TagEntry(tag: 324, type: 4, count: UInt32(planes.count), valueBytes: Data(repeating: 0, count: planes.count * 4)))
        entries.append(u32ArrayTag(325, planes.map { UInt32($0.count) }))
        pages.append(PageSpec(entries: entries))
        tilePayloads.append(planes)
        isTiledFlags.append(true)
    }

    mutating func addTiledUncompressedRGBIFD(width: Int, height: Int, tileWidth: Int, tileHeight: Int, tiles: [Data]) {
        var entries: [TagEntry] = []
        entries.append(u32Tag(256, UInt32(width)))
        entries.append(u32Tag(257, UInt32(height)))
        entries.append(u16ArrayTag(258, [8, 8, 8]))
        entries.append(u16Tag(259, 1))
        entries.append(u16Tag(262, 2))
        entries.append(u16Tag(277, 3))
        entries.append(u32Tag(322, UInt32(tileWidth)))
        entries.append(u32Tag(323, UInt32(tileHeight)))
        entries.append(TagEntry(tag: 324, type: 4, count: UInt32(tiles.count), valueBytes: Data(repeating: 0, count: tiles.count * 4)))
        entries.append(u32ArrayTag(325, tiles.map { UInt32($0.count) }))
        pages.append(PageSpec(entries: entries))
        tilePayloads.append(tiles)
        isTiledFlags.append(true)
    }

    mutating func addStrippedGray8IFD(width: Int, height: Int, pixels: Data, description: String?,
                                    bits: UInt16 = 8, sampleFormat: UInt16? = nil, orientation: UInt16? = nil) {
        var entries: [TagEntry] = []
        entries.append(u32Tag(256, UInt32(width)))
        entries.append(u32Tag(257, UInt32(height)))
        entries.append(u16Tag(258, bits))
        if let sampleFormat { entries.append(u16Tag(339, sampleFormat)) }
        entries.append(u16Tag(259, 1))
        entries.append(u16Tag(262, 1)) // BlackIsZero
        if let description { entries.append(asciiTag(270, description)) }
        entries.append(TagEntry(tag: 273, type: 4, count: 1, valueBytes: Data(repeating: 0, count: 4)))
        if let orientation { entries.append(u16Tag(274, orientation)) }
        entries.append(u16Tag(277, 1))
        entries.append(u32Tag(278, UInt32(height)))
        entries.append(u32Tag(279, UInt32(pixels.count)))
        pages.append(PageSpec(entries: entries))
        tilePayloads.append([pixels])
        isTiledFlags.append(false)
    }

    mutating func addStrippedUncompressedRGBIFD(width: Int, height: Int, pixels: Data, description: String?) {
        var entries: [TagEntry] = []
        entries.append(u32Tag(256, UInt32(width)))
        entries.append(u32Tag(257, UInt32(height)))
        entries.append(u16ArrayTag(258, [8, 8, 8]))
        entries.append(u16Tag(259, 1))
        entries.append(u16Tag(262, 2))
        if let description { entries.append(asciiTag(270, description)) }
        entries.append(TagEntry(tag: 273, type: 4, count: 1, valueBytes: Data(repeating: 0, count: 4)))
        entries.append(u16Tag(277, 3))
        entries.append(u32Tag(278, UInt32(height)))
        entries.append(u32Tag(279, UInt32(pixels.count)))
        pages.append(PageSpec(entries: entries))
        tilePayloads.append([pixels])
        isTiledFlags.append(false)
    }

    private var tilePayloads: [[Data]] = []
    private var isTiledFlags: [Bool] = []

    func finalize() -> Data {
        var out = Data()
        out.append(contentsOf: [0x49, 0x49, 42, 0]) // II, 42
        let firstIFDPtrPos = out.count
        appendU32(&out, 0)

        // Write all image payloads first and record offsets
        var allPayloadOffsets: [[UInt32]] = []
        for payloads in tilePayloads {
            var offs: [UInt32] = []
            for p in payloads {
                offs.append(UInt32(out.count))
                out.append(p)
            }
            allPayloadOffsets.append(offs)
        }

        // Write each IFD sequentially
        var prevNextPtrPos = firstIFDPtrPos
        for (pIdx, var page) in pages.enumerated() {
            let offsets = allPayloadOffsets[pIdx]
            let offTag: UInt16 = isTiledFlags[pIdx] ? 324 : 273
            var offBytes = Data()
            for o in offsets { appendU32(&offBytes, o) }
            page.entries = page.entries.map { entry in
                entry.tag == offTag ? TagEntry(tag: offTag, type: 4, count: UInt32(offsets.count), valueBytes: offBytes) : entry
            }
            page.entries.sort { $0.tag < $1.tag }

            // Write out-of-line tag values first
            var resolvedInline: [Data] = []
            for entry in page.entries {
                if entry.valueBytes.count <= 4 {
                    var padded = entry.valueBytes
                    while padded.count < 4 { padded.append(0) }
                    resolvedInline.append(padded)
                } else {
                    let valOff = UInt32(out.count)
                    out.append(entry.valueBytes)
                    var b = Data(); appendU32(&b, valOff)
                    resolvedInline.append(b)
                }
            }

            // Write IFD header & entries
            let ifdStart = UInt32(out.count)
            patchU32(&out, at: prevNextPtrPos, value: ifdStart)
            appendU16(&out, UInt16(page.entries.count))
            for (eIdx, entry) in page.entries.enumerated() {
                appendU16(&out, entry.tag)
                appendU16(&out, entry.type)
                appendU32(&out, entry.count)
                out.append(resolvedInline[eIdx])
            }
            prevNextPtrPos = out.count
            appendU32(&out, 0) // next IFD
        }
        return out
    }

    private func u16Tag(_ tag: UInt16, _ v: UInt16) -> TagEntry {
        var d = Data(); appendU16(&d, v); return TagEntry(tag: tag, type: 3, count: 1, valueBytes: d)
    }
    private func u16ArrayTag(_ tag: UInt16, _ vs: [UInt16]) -> TagEntry {
        var d = Data(); for v in vs { appendU16(&d, v) }; return TagEntry(tag: tag, type: 3, count: UInt32(vs.count), valueBytes: d)
    }
    private func u32Tag(_ tag: UInt16, _ v: UInt32) -> TagEntry {
        var d = Data(); appendU32(&d, v); return TagEntry(tag: tag, type: 4, count: 1, valueBytes: d)
    }
    private func u32ArrayTag(_ tag: UInt16, _ vs: [UInt32]) -> TagEntry {
        var d = Data(); for v in vs { appendU32(&d, v) }; return TagEntry(tag: tag, type: 4, count: UInt32(vs.count), valueBytes: d)
    }
    private func rationalTag(_ tag: UInt16, num: UInt32, den: UInt32) -> TagEntry {
        var d = Data(); appendU32(&d, num); appendU32(&d, den); return TagEntry(tag: tag, type: 5, count: 1, valueBytes: d)
    }
    private func floatTag(_ tag: UInt16, _ v: Float) -> TagEntry {
        var d = Data(); appendU32(&d, v.bitPattern); return TagEntry(tag: tag, type: 11, count: 1, valueBytes: d)
    }
    private func asciiTag(_ tag: UInt16, _ s: String) -> TagEntry {
        var d = s.data(using: .utf8)!; d.append(0); return TagEntry(tag: tag, type: 2, count: UInt32(d.count), valueBytes: d)
    }
    private func appendU16(_ d: inout Data, _ v: UInt16) {
        var le = v.littleEndian; withUnsafeBytes(of: &le) { d.append(contentsOf: $0) }
    }
    private func appendU32(_ d: inout Data, _ v: UInt32) {
        var le = v.littleEndian; withUnsafeBytes(of: &le) { d.append(contentsOf: $0) }
    }
    private func patchU32(_ d: inout Data, at pos: Int, value: UInt32) {
        var le = value.littleEndian; withUnsafeBytes(of: &le) { d.replaceSubrange(pos..<(pos + 4), with: $0) }
    }
}

private struct SimpleBigTIFFBuilder {
    private struct ChannelSpec {
        let fullWidth: Int
        let fullTile: Data
        let subWidth: Int
        let subTile: Data
        let description: String?
        let predictor: UInt16
    }

    private var channels: [ChannelSpec] = []

    mutating func addChannelWithSubIFD(fullWidth: Int, fullTile: Data, subWidth: Int, subTile: Data, description: String?, predictor: UInt16 = 2) {
        channels.append(ChannelSpec(fullWidth: fullWidth, fullTile: fullTile, subWidth: subWidth, subTile: subTile, description: description, predictor: predictor))
    }

    func finalize() -> Data {
        var out = Data()
        out.append(contentsOf: [0x49, 0x49]) // II
        appendU16(&out, 43) // BigTIFF
        appendU16(&out, 8)  // 8-byte offsets
        appendU16(&out, 0)
        let firstIFDPos = out.count
        appendU64(&out, 0)

        var prevNextPos = firstIFDPos
        for ch in channels {
            let subTileOff = UInt64(out.count); out.append(ch.subTile)
            let subIFDOff = writeSingleTileIFD(
                into: &out, width: ch.subWidth, tileOff: subTileOff, tileCount: UInt64(ch.subTile.count),
                subIFDOff: nil, description: nil, predictor: ch.predictor
            )
            let fullTileOff = UInt64(out.count); out.append(ch.fullTile)
            let descOff: (UInt64, UInt64)?
            if let desc = ch.description {
                var bytes = desc.data(using: .utf8)!; bytes.append(0)
                let off = UInt64(out.count)
                out.append(bytes)
                descOff = (off, UInt64(bytes.count))
            } else {
                descOff = nil
            }
            let fullIFDOff = writeSingleTileIFD(
                into: &out, width: ch.fullWidth, tileOff: fullTileOff, tileCount: UInt64(ch.fullTile.count),
                subIFDOff: subIFDOff, description: descOff, predictor: ch.predictor
            )
            patchU64(&out, at: prevNextPos, value: fullIFDOff)
            prevNextPos = out.count - 8
        }
        return out
    }

    private func writeSingleTileIFD(
        into out: inout Data,
        width: Int,
        tileOff: UInt64,
        tileCount: UInt64,
        subIFDOff: UInt64?,
        description: (UInt64, UInt64)?,
        predictor: UInt16
    ) -> UInt64 {
        var entries: [(UInt16, UInt16, UInt64, UInt64)] = [
            (256, 4, 1, UInt64(width)),
            (257, 4, 1, UInt64(width)),
            (258, 3, 1, 16), // 16-bit
            (259, 3, 1, 8),  // Deflate
            (262, 3, 1, 1),  // BlackIsZero
            (277, 3, 1, 1),  // 1 sample
            (317, 3, 1, UInt64(predictor)),
            (322, 4, 1, UInt64(width)),
            (323, 4, 1, UInt64(width)),
            (324, 16, 1, tileOff),
            (325, 16, 1, tileCount)
        ]
        if let (dOff, dLen) = description {
            entries.append((270, 2, dLen, dOff))
        }
        if let subIFDOff {
            entries.append((330, 18, 1, subIFDOff)) // IFD8
        }
        entries.sort { $0.0 < $1.0 }

        let start = UInt64(out.count)
        appendU64(&out, UInt64(entries.count))
        for (tag, type, count, val) in entries {
            appendU16(&out, tag)
            appendU16(&out, type)
            appendU64(&out, count)
            appendU64(&out, val)
        }
        appendU64(&out, 0) // next IFD
        return start
    }

    private func appendU16(_ d: inout Data, _ v: UInt16) {
        var le = v.littleEndian; withUnsafeBytes(of: &le) { d.append(contentsOf: $0) }
    }
    private func appendU64(_ d: inout Data, _ v: UInt64) {
        var le = v.littleEndian; withUnsafeBytes(of: &le) { d.append(contentsOf: $0) }
    }
    private func patchU64(_ d: inout Data, at pos: Int, value: UInt64) {
        var le = value.littleEndian; withUnsafeBytes(of: &le) { d.replaceSubrange(pos..<(pos + 8), with: $0) }
    }
}
