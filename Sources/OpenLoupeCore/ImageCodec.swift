import CoreGraphics
import Foundation
import ImageIO
import zlib

public enum ImageCodec {
    /// Decodes a JPEG, PNG, BMP, or JPEG 2000 tile blob into raw RGBA8 bytes using
    /// device-RGB color space (no ColorSync cross-channel bleed) and `noneSkipLast` alpha.
    public static func decodeToRGBA8(
        _ data: Data,
        convertRawJ2KYCbCr: Bool = false
    ) throws -> (width: Int, height: Int, rgba: Data) {
        guard let cgImage = decodeCGImage(data) else {
            throw SlideError.decodingFailure("ImageIO could not decode compressed tile (\(data.count) bytes)")
        }
        var (w, h, rgba) = try extractRGBA8(from: cgImage)
        if convertRawJ2KYCbCr && isJ2KWithoutMCT(data) {
            convertYCbCrToRGBInPlace(&rgba, pixelCount: w * h)
        }
        return (w, h, rgba)
    }

    /// Decodes a JPEG, PNG, BMP, or JPEG 2000 tile blob into 3 independent 8-bit planar channels (R, G, B)
    /// without ColorSync conversion — ideal for MRXS fluorescence RGB-packed tiles.
    public static func decodeToPlanarRGB8(_ data: Data) throws -> (width: Int, height: Int, planes: [Data]) {
        let (w, h, rgba) = try decodeToRGBA8(data, convertRawJ2KYCbCr: false)
        let count = w * h
        var rPlane = Data(count: count)
        var gPlane = Data(count: count)
        var bPlane = Data(count: count)

        rgba.withUnsafeBytes { src in
            rPlane.withUnsafeMutableBytes { rDst in
                gPlane.withUnsafeMutableBytes { gDst in
                    bPlane.withUnsafeMutableBytes { bDst in
                        guard let s = src.baseAddress?.assumingMemoryBound(to: UInt8.self),
                              let r = rDst.baseAddress?.assumingMemoryBound(to: UInt8.self),
                              let g = gDst.baseAddress?.assumingMemoryBound(to: UInt8.self),
                              let b = bDst.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                        for i in 0..<count {
                            let idx = i * 4
                            r[i] = s[idx]
                            g[i] = s[idx + 1]
                            b[i] = s[idx + 2]
                        }
                    }
                }
            }
        }
        return (w, h, [rPlane, gPlane, bPlane])
    }

    /// Decodes a compressed grayscale (or single-channel) image into 8-bit or 16-bit intensity bytes.
    public static func decodeToGrayscale(_ data: Data) throws -> DecodedTile {
        guard let cgImage = decodeCGImage(data) else {
            throw SlideError.decodingFailure("ImageIO could not decode grayscale tile (\(data.count) bytes)")
        }
        let w = cgImage.width
        let h = cgImage.height
        let bpc = cgImage.bitsPerComponent
        let graySpace = CGColorSpaceCreateDeviceGray()

        if bpc > 8 {
            var out = Data(count: w * h * 2)
            let ok = out.withUnsafeMutableBytes { ptr -> Bool in
                guard let base = ptr.baseAddress else { return false }
                let bitmapInfo = CGBitmapInfo.byteOrder16Little.rawValue | CGImageAlphaInfo.none.rawValue
                guard let ctx = CGContext(
                    data: base,
                    width: w,
                    height: h,
                    bitsPerComponent: 16,
                    bytesPerRow: w * 2,
                    space: graySpace,
                    bitmapInfo: bitmapInfo
                ) else { return false }
                ctx.interpolationQuality = .none
                ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: w, height: h))
                return true
            }
            guard ok else {
                throw SlideError.decodingFailure("Failed to render 16-bit grayscale tile")
            }
            return .gray16(width: w, height: h, data: out)
        } else {
            var out = Data(count: w * h)
            let ok = out.withUnsafeMutableBytes { ptr -> Bool in
                guard let base = ptr.baseAddress else { return false }
                let bitmapInfo = CGImageAlphaInfo.none.rawValue
                guard let ctx = CGContext(
                    data: base,
                    width: w,
                    height: h,
                    bitsPerComponent: 8,
                    bytesPerRow: w,
                    space: graySpace,
                    bitmapInfo: bitmapInfo
                ) else { return false }
                ctx.interpolationQuality = .none
                ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: w, height: h))
                return true
            }
            guard ok else {
                throw SlideError.decodingFailure("Failed to render 8-bit grayscale tile")
            }
            return .gray8(width: w, height: h, data: out)
        }
    }

    public static func decodeCGImage(_ data: Data) -> CGImage? {
        guard !data.isEmpty else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceShouldCache: false,
            kCGImageSourceShouldAllowFloat: false
        ]
        guard let source = CGImageSourceCreateWithData(data as CFData, options as CFDictionary) else {
            return nil
        }
        return CGImageSourceCreateImageAtIndex(source, 0, options as CFDictionary)
    }

    public static func extractRGBA8(from cgImage: CGImage) throws -> (width: Int, height: Int, rgba: Data) {
        let w = cgImage.width
        let h = cgImage.height
        guard w > 0, h > 0 else {
            throw SlideError.decodingFailure("Zero-sized decoded image")
        }
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        var rgba = Data(count: w * h * 4)
        let ok = rgba.withUnsafeMutableBytes { ptr -> Bool in
            guard let base = ptr.baseAddress else { return false }
            let bitmapInfo = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.noneSkipLast.rawValue
            guard let ctx = CGContext(
                data: base,
                width: w,
                height: h,
                bitsPerComponent: 8,
                bytesPerRow: w * 4,
                space: colorSpace,
                bitmapInfo: bitmapInfo
            ) else { return false }
            ctx.interpolationQuality = .none
            ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard ok else {
            throw SlideError.decodingFailure("Failed to extract RGBA8 pixels from CGImage")
        }
        // Set alpha channel to 255 explicitly since noneSkipLast leaves alpha undefined.
        rgba.withUnsafeMutableBytes { ptr in
            guard let p = ptr.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            let count = w * h
            for i in 0..<count {
                p[i * 4 + 3] = 255
            }
        }
        return (w, h, rgba)
    }

    /// Merges TIFF Tag 347 `JPEGTables` with a raw TIFF JPEG tile/strip payload.
    /// Injects an Adobe APP14 RGB marker when `photometric == 2` (RGB) and no APP14 marker exists,
    /// preventing ImageIO from misinterpreting RGB JPEG tiles as YCbCr.
    public static func mergeTIFFJPEGTables(
        tables: Data?,
        tileData: Data,
        photometric: UInt16,
        samplesPerPixel: Int
    ) -> Data {
        let hasValidTables = (tables?.count ?? 0) >= 4
        var merged = Data()
        merged.reserveCapacity((tables?.count ?? 0) + tileData.count + 20)

        if let tables, hasValidTables {
            // Copy tables without trailing EOI (FF D9)
            var endIdx = tables.endIndex
            if endIdx >= tables.startIndex + 2 &&
                tables[endIdx - 2] == 0xFF && tables[endIdx - 1] == 0xD9 {
                endIdx -= 2
            }
            merged.append(tables[tables.startIndex..<endIdx])
        } else {
            // Ensure SOI exists at start
            if tileData.count >= 2 && tileData[tileData.startIndex] == 0xFF && tileData[tileData.startIndex + 1] == 0xD8 {
                merged.append(contentsOf: [0xFF, 0xD8])
            } else {
                merged.append(contentsOf: [0xFF, 0xD8])
            }
        }

        // Inject Adobe APP14 RGB marker if TIFF PhotometricInterpretation == 2 (RGB) and 3 components
        // and neither tables nor tile already contain an Adobe APP14 marker.
        if photometric == 2 && samplesPerPixel == 3 {
            let tablesHasAdobe = tables.map(containsAdobeAPP14) ?? false
            let tileHasAdobe = containsAdobeAPP14(tileData)
            if !tablesHasAdobe && !tileHasAdobe {
                let adobeRGB: [UInt8] = [
                    0xFF, 0xEE, 0x00, 0x0E,
                    0x41, 0x64, 0x6F, 0x62, 0x65, // "Adobe"
                    0x00, 0x64, // version 100
                    0x00, 0x00, // flags0
                    0x00, 0x00, // flags1
                    0x00        // color transform = 0 (RGB / CMYK, no YCbCr)
                ]
                merged.append(contentsOf: adobeRGB)
            }
        }

        // Append tileData without leading SOI (FF D8)
        var startIdx = tileData.startIndex
        if tileData.count >= 2 && tileData[startIdx] == 0xFF && tileData[startIdx + 1] == 0xD8 {
            startIdx += 2
        }
        merged.append(tileData[startIdx..<tileData.endIndex])
        return merged
    }

    private static func containsAdobeAPP14(_ data: Data) -> Bool {
        let needle: [UInt8] = [0xFF, 0xEE, 0x00, 0x0E, 0x41, 0x64, 0x6F, 0x62, 0x65]
        return data.range(of: Data(needle)) != nil
    }

    /// Inspects a raw J2K codestream (`FF 4F FF 51`) COD marker (`FF 52`) to detect
    /// whether Multiple Component Transform (MCT) is 0 (raw YCbCr planes in Aperio 33003).
    private static func isJ2KWithoutMCT(_ data: Data) -> Bool {
        guard data.count >= 16 else { return false }
        let s = data.startIndex
        // Only apply to raw J2K codestreams starting with SOC (FF 4F)
        guard data[s] == 0xFF, data[s + 1] == 0x4F else { return false }
        // Scan headers until SOD (FF 93)
        var pos = s + 2
        let limit = min(data.endIndex, s + 2048)
        while pos + 4 <= limit {
            if data[pos] != 0xFF { break }
            let marker = data[pos + 1]
            if marker == 0x93 { break } // SOD
            let segLen = (Int(data[pos + 2]) << 8) | Int(data[pos + 3])
            if segLen < 2 || pos + 2 + segLen > data.endIndex { break }
            if marker == 0x52 && segLen >= 10 {
                // COD segment layout after marker(2) + Lcod(2):
                // Scod(1), SGcod: progressionOrder(1), numLayers(2), mct(1)
                let mct = data[pos + 2 + 2 + 1 + 1 + 2]
                return mct == 0
            }
            pos += 2 + segLen
        }
        return false
    }

    public static func convertYCbCrToRGBInPlace(_ rgba: inout Data, pixelCount: Int) {
        rgba.withUnsafeMutableBytes { ptr in
            guard let p = ptr.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            for i in 0..<pixelCount {
                let idx = i * 4
                let y = Float(p[idx])
                let cb = Float(p[idx + 1]) - 128.0
                let cr = Float(p[idx + 2]) - 128.0
                let r = min(max(y + 1.402 * cr, 0), 255)
                let g = min(max(y - 0.344136 * cb - 0.714136 * cr, 0), 255)
                let b = min(max(y + 1.772 * cb, 0), 255)
                p[idx] = UInt8(r + 0.5)
                p[idx + 1] = UInt8(g + 0.5)
                p[idx + 2] = UInt8(b + 0.5)
            }
        }
    }

    /// Decompresses RFC 1950 zlib (with automatic fallback to raw deflate) using system `zlib`.
    public static func decompressZlib(_ input: Data, expectedBytes: Int? = nil) throws -> Data {
        if input.isEmpty { return Data() }
        do {
            return try inflateStream(input, windowBits: 15 + 32, expectedBytes: expectedBytes)
        } catch {
            return try inflateStream(input, windowBits: -15, expectedBytes: expectedBytes)
        }
    }

    private static func inflateStream(_ input: Data, windowBits: Int32, expectedBytes: Int?) throws -> Data {
        var stream = z_stream()
        let initStatus = inflateInit2_(&stream, windowBits, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
        guard initStatus == Z_OK else {
            throw SlideError.decodingFailure("zlib inflateInit2 failed with status \(initStatus)")
        }
        defer { inflateEnd(&stream) }

        let initialCap = max(expectedBytes ?? (input.count * 4), 4096)
        var output = Data()
        output.reserveCapacity(min(initialCap, 64 * 1024 * 1024))

        let chunkSize = 65536
        var chunk = [UInt8](repeating: 0, count: chunkSize)

        let status: Int32 = input.withUnsafeBytes { rawIn in
            guard let inPtr = rawIn.baseAddress?.assumingMemoryBound(to: Bytef.self) else {
                return Z_DATA_ERROR
            }
            stream.next_in = UnsafeMutablePointer(mutating: inPtr)
            stream.avail_in = uInt(input.count)

            var ret: Int32 = Z_OK
            repeat {
                let produced: Int = chunk.withUnsafeMutableBufferPointer { outBuf in
                    stream.next_out = outBuf.baseAddress
                    stream.avail_out = uInt(chunkSize)
                    ret = zlib.inflate(&stream, Z_NO_FLUSH)
                    return chunkSize - Int(stream.avail_out)
                }
                if produced > 0 {
                    output.append(contentsOf: chunk[0..<produced])
                }
                if ret == Z_BUF_ERROR && stream.avail_in == 0 {
                    break
                }
            } while ret == Z_OK
            return ret
        }

        guard status == Z_STREAM_END || (status == Z_OK && !output.isEmpty) else {
            throw SlideError.decodingFailure("zlib inflate failed with status \(status)")
        }
        return output
    }

    /// Standard TIFF 6.0 MSB-first LZW decompressor (Compression = 5, earlyChange = 1).
    public static func decompressTIFFLZW(_ input: Data, expectedBytes: Int? = nil) throws -> Data {
        guard !input.isEmpty else { return Data() }

        let clearCode = 256
        let eoiCode = 257

        var output = Data()
        if let expectedBytes, expectedBytes > 0 {
            output.reserveCapacity(min(expectedBytes, 64 * 1024 * 1024))
        }

        // Prefix/suffix table (max 4096 codes) avoids allocating thousands of `[UInt8]` arrays.
        var prefix = [Int](repeating: -1, count: 4096)
        var suffix = [UInt8](repeating: 0, count: 4096)
        var firstByte = [UInt8](repeating: 0, count: 4096)
        var length = [Int](repeating: 1, count: 4096)
        for i in 0..<256 {
            suffix[i] = UInt8(i)
            firstByte[i] = UInt8(i)
            length[i] = 1
        }

        var nextCode = 258
        var codeSize = 9

        var bitBuffer: UInt64 = 0
        var bitCount = 0
        var bytePos = 0
        let totalBytes = input.count
        var stack = [UInt8]()
        stack.reserveCapacity(4096)

        try input.withUnsafeBytes { rawIn in
            guard let bytes = rawIn.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }

            @inline(__always)
            func readCode(_ bits: Int) -> Int? {
                while bitCount < bits {
                    guard bytePos < totalBytes else { return nil }
                    bitBuffer = (bitBuffer << 8) | UInt64(bytes[bytePos])
                    bytePos += 1
                    bitCount += 8
                }
                bitCount -= bits
                let mask = (UInt64(1) << bits) - 1
                return Int((bitBuffer >> bitCount) & mask)
            }

            @inline(__always)
            func emitCode(_ code: Int) {
                stack.removeAll(keepingCapacity: true)
                var c = code
                var guardCount = 0
                while c >= 0 && guardCount < 4096 {
                    stack.append(suffix[c])
                    c = prefix[c]
                    guardCount += 1
                }
                for b in stack.reversed() {
                    output.append(b)
                }
            }

            var prevCode = -1
            while let code = readCode(codeSize) {
                if code == eoiCode {
                    break
                }
                if code == clearCode {
                    nextCode = 258
                    codeSize = 9
                    prevCode = -1
                    continue
                }

                if prevCode == -1 {
                    guard code < 256 else {
                        throw SlideError.decodingFailure("Corrupt TIFF LZW stream: initial code \(code) >= 256")
                    }
                    output.append(UInt8(code))
                    prevCode = code
                    continue
                }

                let curFirstByte: UInt8
                if code < nextCode {
                    emitCode(code)
                    curFirstByte = firstByte[code]
                } else if code == nextCode {
                    curFirstByte = firstByte[prevCode]
                    emitCode(prevCode)
                    output.append(curFirstByte)
                } else {
                    throw SlideError.decodingFailure("Corrupt TIFF LZW code \(code) > nextCode \(nextCode)")
                }

                if nextCode < 4096 {
                    prefix[nextCode] = prevCode
                    suffix[nextCode] = curFirstByte
                    firstByte[nextCode] = firstByte[prevCode]
                    length[nextCode] = length[prevCode] + 1
                    nextCode += 1
                    // TIFF LZW early-change thresholds
                    if nextCode == 511 && codeSize == 9 { codeSize = 10 }
                    else if nextCode == 1023 && codeSize == 10 { codeSize = 11 }
                    else if nextCode == 2047 && codeSize == 11 { codeSize = 12 }
                }
                prevCode = code

                if let expectedBytes, output.count >= expectedBytes {
                    break
                }
            }
        }

        return output
    }

    /// TIFF PackBits (Compression = 32773) decompressor.
    public static func decompressPackBits(_ input: Data, expectedBytes: Int? = nil) -> Data {
        var output = Data()
        if let expectedBytes, expectedBytes > 0 {
            output.reserveCapacity(min(expectedBytes, 64 * 1024 * 1024))
        }
        input.withUnsafeBytes { raw in
            guard let ptr = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            var i = 0
            let n = input.count
            while i < n {
                let header = Int8(bitPattern: ptr[i])
                i += 1
                if header >= 0 {
                    let count = Int(header) + 1
                    let avail = min(count, n - i)
                    output.append(ptr.advanced(by: i), count: avail)
                    i += avail
                } else if header != -128 {
                    let count = Int(-Int(header)) + 1
                    guard i < n else { break }
                    let val = ptr[i]
                    i += 1
                    output.append(contentsOf: repeatElement(val, count: count))
                }
                if let expectedBytes, output.count >= expectedBytes {
                    break
                }
            }
        }
        return output
    }

    /// Reverses TIFF Horizontal Differencing Predictor (Predictor = 2) in-place.
    public static func undoHorizontalPredictor(
        data: inout Data,
        width: Int,
        height: Int,
        samplesPerPixel: Int,
        bitsPerSample: Int,
        isLittleEndian: Bool
    ) {
        guard width > 1, height > 0, samplesPerPixel > 0 else { return }
        if bitsPerSample == 8 {
            let rowBytes = width * samplesPerPixel
            guard data.count >= rowBytes * height else { return }
            data.withUnsafeMutableBytes { raw in
                guard let p = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                for y in 0..<height {
                    let base = y * rowBytes
                    for x in samplesPerPixel..<rowBytes {
                        p[base + x] = p[base + x] &+ p[base + x - samplesPerPixel]
                    }
                }
            }
        } else if bitsPerSample == 16 {
            let rowSamples = width * samplesPerPixel
            let rowBytes = rowSamples * 2
            guard data.count >= rowBytes * height else { return }
            data.withUnsafeMutableBytes { raw in
                guard let p = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                for y in 0..<height {
                    let base = y * rowBytes
                    for s in samplesPerPixel..<rowSamples {
                        let curOff = base + s * 2
                        let prevOff = base + (s - samplesPerPixel) * 2
                        let curVal: UInt16
                        let prevVal: UInt16
                        if isLittleEndian {
                            curVal = UInt16(p[curOff]) | (UInt16(p[curOff + 1]) << 8)
                            prevVal = UInt16(p[prevOff]) | (UInt16(p[prevOff + 1]) << 8)
                        } else {
                            curVal = (UInt16(p[curOff]) << 8) | UInt16(p[curOff + 1])
                            prevVal = (UInt16(p[prevOff]) << 8) | UInt16(p[prevOff + 1])
                        }
                        let sum = curVal &+ prevVal
                        if isLittleEndian {
                            p[curOff] = UInt8(sum & 0xFF)
                            p[curOff + 1] = UInt8(sum >> 8)
                        } else {
                            p[curOff] = UInt8(sum >> 8)
                            p[curOff + 1] = UInt8(sum & 0xFF)
                        }
                    }
                }
            }
        }
    }
}
