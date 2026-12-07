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

    mutating func addStrippedGray8IFD(width: Int, height: Int, pixels: Data, description: String?) {
        var entries: [TagEntry] = []
        entries.append(u32Tag(256, UInt32(width)))
        entries.append(u32Tag(257, UInt32(height)))
        entries.append(u16Tag(258, 8))
        entries.append(u16Tag(259, 1))
        entries.append(u16Tag(262, 1)) // BlackIsZero
        if let description { entries.append(asciiTag(270, description)) }
        entries.append(TagEntry(tag: 273, type: 4, count: 1, valueBytes: Data(repeating: 0, count: 4)))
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
