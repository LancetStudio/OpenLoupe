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
    }

    private var channels: [ChannelSpec] = []

    mutating func addChannelWithSubIFD(fullWidth: Int, fullTile: Data, subWidth: Int, subTile: Data, description: String?) {
        channels.append(ChannelSpec(fullWidth: fullWidth, fullTile: fullTile, subWidth: subWidth, subTile: subTile, description: description))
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
                subIFDOff: nil, description: nil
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
                subIFDOff: subIFDOff, description: descOff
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
        description: (UInt64, UInt64)?
    ) -> UInt64 {
        var entries: [(UInt16, UInt16, UInt64, UInt64)] = [
            (256, 4, 1, UInt64(width)),
            (257, 4, 1, UInt64(width)),
            (258, 3, 1, 16), // 16-bit
            (259, 3, 1, 8),  // Deflate
            (262, 3, 1, 1),  // BlackIsZero
            (277, 3, 1, 1),  // 1 sample
            (317, 3, 1, 2),  // Predictor = 2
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
