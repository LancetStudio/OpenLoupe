import CoreGraphics
import Foundation
import ImageIO
import zlib

public enum ImageCodec {
    /// Wraps a raw JPEG 2000 codestream (`FF 4F FF 51 ...`, as stored in Aperio SVS 33003/33005)
    /// inside a minimal ISO/IEC 15444-1 `.jp2` container with an explicit `colr` enumerated color space
    /// (`18` = sYCC for 33003 YCbCr 4:2:0, `16` = sRGB for 33005 RGB, `17` = grayscale for 1-component).
    /// Without this container, Apple ImageIO drops subsampled chroma planes on raw `FF 4F` codestreams
    /// and decodes YCbCr tiles as monochrome grayscale.
    public static func wrapRawJ2KInJP2(_ data: Data, isYCbCr: Bool) -> Data {
        guard data.count >= 45 else { return data }
        let s = data.startIndex
        // Only wrap raw J2K codestreams starting with SOC (FF 4F) + SIZ (FF 51)
        guard data[s] == 0xFF, data[s + 1] == 0x4F, data[s + 2] == 0xFF, data[s + 3] == 0x51 else {
            return data
        }

        func readU16BE(_ off: Int) -> UInt16 {
            (UInt16(data[s + off]) << 8) | UInt16(data[s + off + 1])
        }
        func readU32BE(_ off: Int) -> UInt32 {
            (UInt32(data[s + off]) << 24)
                | (UInt32(data[s + off + 1]) << 16)
                | (UInt32(data[s + off + 2]) << 8)
                | UInt32(data[s + off + 3])
        }

        // SIZ marker layout relative to SOC at s:
        // 0..1: FF 4F (SOC), 2..3: FF 51 (SIZ), 4..5: Lsiz, 6..7: Rsiz,
        // 8..11: Xsiz, 12..15: Ysiz, 16..19: XOsiz, 20..23: YOsiz,
        // 24..27: XTsiz, 28..31: YTsiz, 32..35: XTOsiz, 36..39: YTOsiz,
        // 40..41: Csiz, 42..: [Ssiz, XRsiz, YRsiz] * Csiz
        let xsiz = readU32BE(8)
        let ysiz = readU32BE(12)
        let xosiz = readU32BE(16)
        let yosiz = readU32BE(20)
        let csiz = readU16BE(40)
        guard xsiz > xosiz, ysiz > yosiz, csiz >= 1, csiz <= 4 else { return data }

        let width = xsiz - xosiz
        let height = ysiz - yosiz
        let bpcField = data[s + 42] // (bitDepth - 1) in low 7 bits, sign in bit 7

        let enumCS: UInt32
        if csiz == 1 {
            enumCS = 17 // Greyscale
        } else if isYCbCr {
            enumCS = 18 // sYCC (handles 4:2:0 chroma upsampling + YCbCr->sRGB natively in ImageIO)
        } else {
            enumCS = 16 // sRGB
        }

        func u32BE(_ v: UInt32) -> [UInt8] {
            [UInt8((v >> 24) & 0xFF), UInt8((v >> 16) & 0xFF), UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF)]
        }
        func makeBox(_ type: [UInt8], body: Data) -> Data {
            var box = Data()
            box.reserveCapacity(8 + body.count)
            box.append(contentsOf: u32BE(UInt32(8 + body.count)))
            box.append(contentsOf: type)
            box.append(body)
            return box
        }

        var out = Data()
        out.reserveCapacity(data.count + 96)
        // 1. Signature box ('jP  ')
        out.append(contentsOf: [0x00, 0x00, 0x00, 0x0C, 0x6A, 0x50, 0x20, 0x20, 0x0D, 0x0A, 0x87, 0x0A])
        // 2. File Type box ('ftyp')
        let ftypBody = Data([0x6A, 0x70, 0x32, 0x20, 0x00, 0x00, 0x00, 0x00, 0x6A, 0x70, 0x32, 0x20])
        out.append(makeBox([0x66, 0x74, 0x79, 0x70], body: ftypBody))
        // 3. JP2 Header superbox ('jp2h' = 'ihdr' + 'colr')
        var ihdr = Data()
        ihdr.append(contentsOf: u32BE(height))
        ihdr.append(contentsOf: u32BE(width))
        ihdr.append(UInt8((csiz >> 8) & 0xFF))
        ihdr.append(UInt8(csiz & 0xFF))
        ihdr.append(bpcField)
        ihdr.append(7) // Compression type = 7 (JPEG 2000)
        ihdr.append(0) // Colorspace unknown = 0
        ihdr.append(0) // IPR = 0
        var colr = Data([1, 0, 0]) // METH=1 (Enumerated), PREC=0, APPROX=0
        colr.append(contentsOf: u32BE(enumCS))
        var jp2h = Data()
        jp2h.append(makeBox([0x69, 0x68, 0x64, 0x72], body: ihdr))
        jp2h.append(makeBox([0x63, 0x6F, 0x6C, 0x72], body: colr))
        out.append(makeBox([0x6A, 0x70, 0x32, 0x68], body: jp2h))
        // 4. Contiguous Codestream box ('jp2c')
        out.append(contentsOf: u32BE(UInt32(8 + data.count)))
        out.append(contentsOf: [0x6A, 0x70, 0x32, 0x63])
        out.append(data)
        return out
    }

    public static let maxDecodedImagePixels = 64 * 1024 * 1024
    public static let maxDecodedImageBytes = 256 * 1024 * 1024

    /// Validates decoded image dimensions and required byte count against memory budgets
    /// using overflow-safe arithmetic before allocating any pixel buffers or drawing into a `CGContext`.
    @discardableResult
    private static func checkedDecodedPixelCount(
        width: Int,
        height: Int,
        bytesPerPixel: Int
    ) throws -> Int {
        guard width > 0, height > 0, bytesPerPixel > 0 else {
            throw SlideError.decodingFailure(OpenLoupeLocalization.string("Decoded image tile is empty."))
        }
        let (pixels, pxOverflow) = width.multipliedReportingOverflow(by: height)
        guard !pxOverflow, pixels > 0, pixels <= maxDecodedImagePixels else {
            throw SlideError.decodingFailure(OpenLoupeLocalization.string("Decoded image dimensions exceed memory budget."))
        }
        let (bytes, byteOverflow) = pixels.multipliedReportingOverflow(by: bytesPerPixel)
        guard !byteOverflow, bytes <= maxDecodedImageBytes else {
            throw SlideError.decodingFailure(OpenLoupeLocalization.string("Decoded image dimensions exceed memory budget."))
        }
        return pixels
    }

    private static func createValidatedCGImage(
        _ data: Data,
        bytesPerPixel8Bit: Int,
        bytesPerPixel16Bit: Int,
        failureMessage: @autoclosure () -> String
    ) throws -> CGImage {
        guard !data.isEmpty else {
            throw SlideError.decodingFailure(failureMessage())
        }
        let options: [CFString: Any] = [
            kCGImageSourceShouldCache: false,
            kCGImageSourceShouldAllowFloat: false
        ]
        guard let source = CGImageSourceCreateWithData(data as CFData, options as CFDictionary) else {
            throw SlideError.decodingFailure(failureMessage())
        }
        if let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any],
           let w = (props[kCGImagePropertyPixelWidth as String] as? NSNumber)?.intValue,
           let h = (props[kCGImagePropertyPixelHeight as String] as? NSNumber)?.intValue {
            let depth = (props[kCGImagePropertyDepth as String] as? NSNumber)?.intValue ?? 8
            let bpp = depth > 8 ? bytesPerPixel16Bit : bytesPerPixel8Bit
            _ = try checkedDecodedPixelCount(width: w, height: h, bytesPerPixel: bpp)
        }
        guard let cgImage = CGImageSourceCreateImageAtIndex(source, 0, options as CFDictionary) else {
            throw SlideError.decodingFailure(failureMessage())
        }
        let decodedBPP = cgImage.bitsPerComponent > 8 ? bytesPerPixel16Bit : bytesPerPixel8Bit
        _ = try checkedDecodedPixelCount(width: cgImage.width, height: cgImage.height, bytesPerPixel: decodedBPP)
        return cgImage
    }

    /// Decodes a JPEG, PNG, BMP, or JPEG 2000 tile blob into raw RGBA8 bytes.
    /// Defaults to `DeviceRGB` (no ColorSync cross-channel bleed); brightfield callers with
    /// embedded ICC profiles may supply `targetColorSpace` (e.g. sRGB) for single-pass conversion.
    public static func decodeToRGBA8(
        _ data: Data,
        convertRawJ2KYCbCr: Bool = false,
        targetColorSpace: CGColorSpace? = nil,
        ignoreEmbeddedColorSpace: Bool = false
    ) throws -> (width: Int, height: Int, rgba: Data) {
        let decodeInput = (data.count >= 4 && data[data.startIndex] == 0xFF && data[data.startIndex + 1] == 0x4F)
            ? wrapRawJ2KInJP2(data, isYCbCr: convertRawJ2KYCbCr)
            : data
        let cgImage = try createValidatedCGImage(
            decodeInput,
            bytesPerPixel8Bit: 4,
            bytesPerPixel16Bit: 4,
            failureMessage: OpenLoupeLocalization.format("Unable to decode compressed tile (%lld bytes).", Int64(data.count))
        )
        return try extractRGBA8(
            from: cgImage,
            targetColorSpace: targetColorSpace,
            ignoreEmbeddedColorSpace: ignoreEmbeddedColorSpace
        )
    }

    /// Detects whether a JPEG, JP2, or PNG container embeds its own ICC color profile so callers
    /// avoid double-converting when the enclosing TIFF IFD also carries Tag `34675`.
    public static func hasEmbeddedICCProfile(_ data: Data) -> Bool {
        let s = data.startIndex
        let end = data.endIndex
        guard end - s >= 12 else { return false }

        // JPEG: scan segments before SOS for APP2 (0xFFE2) "ICC_PROFILE\0"
        if data[s] == 0xFF && data[s + 1] == 0xD8 {
            var i = s + 2
            while i + 4 <= end {
                guard data[i] == 0xFF else { break }
                while i + 1 < end && data[i + 1] == 0xFF { i += 1 }
                guard i + 1 < end else { break }
                let mk = data[i + 1]
                if mk == 0xD9 || mk == 0xDA { break }
                if mk == 0x01 || (mk >= 0xD0 && mk <= 0xD8) {
                    i += 2
                    continue
                }
                guard i + 4 <= end else { break }
                let segLen = (Int(data[i + 2]) << 8) | Int(data[i + 3])
                guard segLen >= 2 else { break }
                if mk == 0xE2 && segLen >= 16 && i + 16 <= end {
                    // "ICC_PROFILE\0" (match even when probing a bounded header prefix shorter than segLen)
                    let sig: [UInt8] = [0x49, 0x43, 0x43, 0x5F, 0x50, 0x52, 0x4F, 0x46, 0x49, 0x4C, 0x45, 0x00]
                    var matched = true
                    for k in 0..<sig.count where data[i + 4 + k] != sig[k] {
                        matched = false
                        break
                    }
                    if matched { return true }
                }
                guard i + 2 + segLen <= end else { break }
                i += 2 + segLen
            }
            return false
        }

        // JP2 container signature: 00 00 00 0C 'jP  '
        if data[s] == 0x00 && data[s + 1] == 0x00 && data[s + 2] == 0x00 && data[s + 3] == 0x0C &&
            data[s + 4] == 0x6A && data[s + 5] == 0x50 && data[s + 6] == 0x20 && data[s + 7] == 0x20 {
            func scanBoxes(from startPos: Int, to limit: Int, depth: Int) -> Bool {
                guard depth < 4 else { return false }
                var p = startPos
                while p + 8 <= limit {
                    let rawLen = (UInt64(data[p]) << 24)
                        | (UInt64(data[p + 1]) << 16)
                        | (UInt64(data[p + 2]) << 8)
                        | UInt64(data[p + 3])
                    let b0 = data[p + 4], b1 = data[p + 5], b2 = data[p + 6], b3 = data[p + 7]
                    let headerSize: Int
                    let boxEnd: Int?
                    if rawLen == 0 {
                        headerSize = 8
                        boxEnd = limit
                    } else if rawLen == 1 {
                        guard p + 16 <= limit else { break }
                        var xl: UInt64 = 0
                        for k in 0..<8 { xl = (xl << 8) | UInt64(data[p + 8 + k]) }
                        guard xl >= 16 else { break }
                        headerSize = 16
                        boxEnd = (xl <= UInt64(limit - p)) ? (p + Int(xl)) : nil
                    } else {
                        guard rawLen >= 8 else { break }
                        headerSize = 8
                        boxEnd = (rawLen <= UInt64(limit - p)) ? (p + Int(rawLen)) : nil
                    }
                    let effectiveEnd = boxEnd ?? limit
                    // 'colr': METH == 2 (Restricted ICC) or 3 (Any ICC)
                    if b0 == 0x63 && b1 == 0x6F && b2 == 0x6C && b3 == 0x72 && p + headerSize + 1 <= effectiveEnd {
                        let meth = data[p + headerSize]
                        if meth == 2 || meth == 3 { return true }
                    }
                    // 'jp2h' superbox
                    if b0 == 0x6A && b1 == 0x70 && b2 == 0x32 && b3 == 0x68 {
                        if scanBoxes(from: p + headerSize, to: effectiveEnd, depth: depth + 1) { return true }
                    }
                    guard let nextPos = boxEnd, nextPos > p else { break }
                    p = nextPos
                }
                return false
            }
            return scanBoxes(from: s, to: end, depth: 0)
        }

        // PNG signature: scan chunks before IDAT for 'iCCP'
        if data[s] == 0x89 && data[s + 1] == 0x50 && data[s + 2] == 0x4E && data[s + 3] == 0x47 {
            var p = s + 8
            while p + 12 <= end {
                let len = (Int(data[p]) << 24) | (Int(data[p + 1]) << 16) | (Int(data[p + 2]) << 8) | Int(data[p + 3])
                guard len >= 0, p + 12 + len <= end else { break }
                let t0 = data[p + 4], t1 = data[p + 5], t2 = data[p + 6], t3 = data[p + 7]
                if t0 == 0x69 && t1 == 0x43 && t2 == 0x43 && t3 == 0x50 { return true } // iCCP
                if t0 == 0x49 && t1 == 0x44 && t2 == 0x41 && t3 == 0x54 { break } // IDAT
                p += 12 + len
            }
        }
        return false
    }

    /// Converts an RGBA8 pixel buffer from `sourceColorSpace` to `destinationColorSpace` via ColorSync.
    /// Preserves opaque alpha (`255`). Returns the original buffer if conversion cannot be initialized.
    public static func convertRGBA8ColorSpace(
        _ rgba: Data,
        width: Int,
        height: Int,
        from sourceColorSpace: CGColorSpace,
        to destinationColorSpace: CGColorSpace
    ) -> Data {
        guard let pixelCount = try? checkedDecodedPixelCount(width: width, height: height, bytesPerPixel: 4),
              rgba.count >= pixelCount * 4 else { return rgba }
        let bitmapInfo = CGBitmapInfo(rawValue: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.noneSkipLast.rawValue)
        guard let provider = CGDataProvider(data: rgba as CFData),
              let srcImage = CGImage(
                  width: width,
                  height: height,
                  bitsPerComponent: 8,
                  bitsPerPixel: 32,
                  bytesPerRow: width * 4,
                  space: sourceColorSpace,
                  bitmapInfo: bitmapInfo,
                  provider: provider,
                  decode: nil,
                  shouldInterpolate: false,
                  intent: .defaultIntent
              ) else {
            return rgba
        }
        var converted = Data(count: pixelCount * 4)
        let ok = converted.withUnsafeMutableBytes { ptr -> Bool in
            guard let base = ptr.baseAddress else { return false }
            guard let ctx = CGContext(
                data: base,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: destinationColorSpace,
                bitmapInfo: bitmapInfo.rawValue
            ) else { return false }
            ctx.interpolationQuality = .none
            ctx.draw(srcImage, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard ok else { return rgba }
        converted.withUnsafeMutableBytes { ptr in
            guard let p = ptr.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            let count = width * height
            for i in 0..<count {
                p[i * 4 + 3] = 255
            }
        }
        return converted
    }

    /// Decodes a JPEG, PNG, BMP, or JPEG 2000 tile blob into 3 independent 8-bit planar channels (R, G, B)
    /// without ColorSync conversion — ideal for MRXS fluorescence RGB-packed tiles.
    /// Automatically detects unmarked 4:4:4 raw-channel fluorescence JPEGs (e.g. 3DHISTECH IJL 1.5
    /// tiles written with JFIF APP0, `sf=11` on all 3 components, and identical quantization table `qt`)
    /// and patches an Adobe APP14 `transform=0` header so ImageIO does not apply a bogus YCbCr→RGB matrix.
    public static func decodeToPlanarRGB8(_ data: Data) throws -> (width: Int, height: Int, planes: [Data]) {
        let normalized = patchUnmarkedRawFluorescenceJPEG(data)
        let (w, h, rgba) = try decodeToRGBA8(normalized, convertRawJ2KYCbCr: false)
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

    /// Decodes a JPEG, PNG, BMP, or JPEG 2000 fluorescence tile into independent planar channels
    /// (preserving 16-bit precision for >8-bit tiles as `.planar16`, and 8-bit as `.planar8`,
    /// and extracting all 4 planes when the decoded image carries 4 components).
    public static func decodeToPlanarFluorescence(_ data: Data, expectedChannels: Int? = nil) throws -> DecodedTile {
        let normalized = patchUnmarkedRawFluorescenceJPEG(data)
        let decodeInput = (normalized.count >= 4 && normalized[normalized.startIndex] == 0xFF && normalized[normalized.startIndex + 1] == 0x4F)
            ? wrapRawJ2KInJP2(normalized, isYCbCr: false)
            : normalized
        let cgImage = try createValidatedCGImage(
            decodeInput,
            bytesPerPixel8Bit: 4,
            bytesPerPixel16Bit: 8,
            failureMessage: OpenLoupeLocalization.format("Unable to decode fluorescence tile (%lld bytes).", Int64(data.count))
        )

        let w = cgImage.width
        let h = cgImage.height
        let bpc = cgImage.bitsPerComponent
        let count = try checkedDecodedPixelCount(width: w, height: h, bytesPerPixel: bpc > 8 ? 8 : 4)
        let bpp = cgImage.bitsPerPixel
        let componentsPerPixel = bpc > 0 ? (bpp / bpc) : 0
        let hasFourthChannel = componentsPerPixel == 4 &&
            cgImage.alphaInfo != .none &&
            cgImage.alphaInfo != .noneSkipLast &&
            cgImage.alphaInfo != .noneSkipFirst
        let wantFourChannels = hasFourthChannel && (expectedChannels == nil || expectedChannels! >= 4)

        // Direct raw extraction for 4-channel interleaved 8-bit or 16-bit images so the 4th fluorescence
        // channel is never dropped or distorted by alpha premultiplication.
        if wantFourChannels,
           (bpc == 8 || bpc == 16),
           !cgImage.bitmapInfo.contains(.floatComponents),
           let providerData = cgImage.dataProvider?.data {
            let bpr = cgImage.bytesPerRow
            let bytesPerComponent = bpc / 8
            let pixelBytes = 4 * bytesPerComponent
            let (rowSpan, rowOverflow) = (h - 1).multipliedReportingOverflow(by: bpr)
            let (lastRowBytes, lastRowOverflow) = w.multipliedReportingOverflow(by: pixelBytes)
            let (minNeeded, minNeededOverflow) = rowSpan.addingReportingOverflow(lastRowBytes)
            if !rowOverflow, !lastRowOverflow, !minNeededOverflow,
               bpr >= lastRowBytes, CFDataGetLength(providerData) >= minNeeded, let base = CFDataGetBytePtr(providerData) {
                let isFirstAlpha = cgImage.alphaInfo == .first || cgImage.alphaInfo == .premultipliedFirst
                if bpc == 16 {
                    let isBigEndian = cgImage.bitmapInfo.contains(.byteOrder16Big)
                    var c0 = Data(count: count * 2)
                    var c1 = Data(count: count * 2)
                    var c2 = Data(count: count * 2)
                    var c3 = Data(count: count * 2)
                    c0.withUnsafeMutableBytes { p0 in
                        c1.withUnsafeMutableBytes { p1 in
                            c2.withUnsafeMutableBytes { p2 in
                                c3.withUnsafeMutableBytes { p3 in
                                    guard let d0 = p0.baseAddress?.assumingMemoryBound(to: UInt16.self),
                                          let d1 = p1.baseAddress?.assumingMemoryBound(to: UInt16.self),
                                          let d2 = p2.baseAddress?.assumingMemoryBound(to: UInt16.self),
                                          let d3 = p3.baseAddress?.assumingMemoryBound(to: UInt16.self) else { return }
                                    for y in 0..<h {
                                        let row = base.advanced(by: y * bpr)
                                        for x in 0..<w {
                                            let px = row.advanced(by: x * 8)
                                            @inline(__always) func rd(_ idx: Int) -> UInt16 {
                                                let o = idx * 2
                                                return isBigEndian
                                                    ? (UInt16(px[o]) << 8) | UInt16(px[o + 1])
                                                    : UInt16(px[o]) | (UInt16(px[o + 1]) << 8)
                                            }
                                            let outIdx = y * w + x
                                            if isFirstAlpha {
                                                d0[outIdx] = rd(1); d1[outIdx] = rd(2); d2[outIdx] = rd(3); d3[outIdx] = rd(0)
                                            } else {
                                                d0[outIdx] = rd(0); d1[outIdx] = rd(1); d2[outIdx] = rd(2); d3[outIdx] = rd(3)
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                    return .planar16(width: w, height: h, planes: [c0, c1, c2, c3])
                } else {
                    var c0 = Data(count: count)
                    var c1 = Data(count: count)
                    var c2 = Data(count: count)
                    var c3 = Data(count: count)
                    c0.withUnsafeMutableBytes { p0 in
                        c1.withUnsafeMutableBytes { p1 in
                            c2.withUnsafeMutableBytes { p2 in
                                c3.withUnsafeMutableBytes { p3 in
                                    guard let d0 = p0.baseAddress?.assumingMemoryBound(to: UInt8.self),
                                          let d1 = p1.baseAddress?.assumingMemoryBound(to: UInt8.self),
                                          let d2 = p2.baseAddress?.assumingMemoryBound(to: UInt8.self),
                                          let d3 = p3.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                                    for y in 0..<h {
                                        let row = base.advanced(by: y * bpr)
                                        for x in 0..<w {
                                            let px = row.advanced(by: x * 4)
                                            let outIdx = y * w + x
                                            if isFirstAlpha {
                                                d0[outIdx] = px[1]; d1[outIdx] = px[2]; d2[outIdx] = px[3]; d3[outIdx] = px[0]
                                            } else {
                                                d0[outIdx] = px[0]; d1[outIdx] = px[1]; d2[outIdx] = px[2]; d3[outIdx] = px[3]
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                    return .planar8(width: w, height: h, planes: [c0, c1, c2, c3])
                }
            }
        }

        if cgImage.bitsPerComponent > 8 {
            let colorSpace = CGColorSpaceCreateDeviceRGB()
            var rgba16 = Data(count: count * 8)
            let ok = rgba16.withUnsafeMutableBytes { ptr -> Bool in
                guard let base = ptr.baseAddress else { return false }
                let bitmapInfo = CGBitmapInfo.byteOrder16Little.rawValue | CGImageAlphaInfo.noneSkipLast.rawValue
                guard let ctx = CGContext(
                    data: base,
                    width: w,
                    height: h,
                    bitsPerComponent: 16,
                    bytesPerRow: w * 8,
                    space: colorSpace,
                    bitmapInfo: bitmapInfo
                ) else { return false }
                ctx.interpolationQuality = .none
                ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: w, height: h))
                return true
            }
            guard ok else {
                throw SlideError.decodingFailure(OpenLoupeLocalization.string("Unable to decode 16-bit fluorescence channel data."))
            }

            var rPlane = Data(count: count * 2)
            var gPlane = Data(count: count * 2)
            var bPlane = Data(count: count * 2)
            rgba16.withUnsafeBytes { src in
                rPlane.withUnsafeMutableBytes { rDst in
                    gPlane.withUnsafeMutableBytes { gDst in
                        bPlane.withUnsafeMutableBytes { bDst in
                            guard let s = src.baseAddress?.assumingMemoryBound(to: UInt16.self),
                                  let r = rDst.baseAddress?.assumingMemoryBound(to: UInt16.self),
                                  let g = gDst.baseAddress?.assumingMemoryBound(to: UInt16.self),
                                  let b = bDst.baseAddress?.assumingMemoryBound(to: UInt16.self) else { return }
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
            return .planar16(width: w, height: h, planes: [rPlane, gPlane, bPlane])
        }

        let (ew, eh, rgba) = try extractRGBA8(from: cgImage)
        let extractedCount = ew * eh
        var rPlane = Data(count: extractedCount)
        var gPlane = Data(count: extractedCount)
        var bPlane = Data(count: extractedCount)
        rgba.withUnsafeBytes { src in
            rPlane.withUnsafeMutableBytes { rDst in
                gPlane.withUnsafeMutableBytes { gDst in
                    bPlane.withUnsafeMutableBytes { bDst in
                        guard let s = src.baseAddress?.assumingMemoryBound(to: UInt8.self),
                              let r = rDst.baseAddress?.assumingMemoryBound(to: UInt8.self),
                              let g = gDst.baseAddress?.assumingMemoryBound(to: UInt8.self),
                              let b = bDst.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                        for i in 0..<extractedCount {
                            let idx = i * 4
                            r[i] = s[idx]
                            g[i] = s[idx + 1]
                            b[i] = s[idx + 2]
                        }
                    }
                }
            }
        }
        return .planar8(width: ew, height: eh, planes: [rPlane, gPlane, bPlane])
    }

    /// Detects 3-channel 4:4:4 raw-plane fluorescence JPEGs (such as 3DHISTECH MRXS tiles encoded by
    /// Intel JPEG Library with `sf=11` and shared `qt` across all 3 components, yet carrying a `JFIF`
    /// APP0 tag and no Adobe APP14 tag). Strips `APP0` and injects Adobe `APP14 (colorTransform = 0)`
    /// so ImageIO decodes the 3 fluorescence planes directly without applying YCbCr→RGB conversion.
    public static func patchUnmarkedRawFluorescenceJPEG(_ data: Data) -> Data {
        guard data.count >= 24 else { return data }
        let s = data.startIndex
        guard data[s] == 0xFF, data[s + 1] == 0xD8 else { return data }

        var i = s + 2
        let end = data.endIndex
        var app0Ranges: [Range<Int>] = []
        var isRawThreePlane444 = false

        while i + 2 <= end {
            guard data[i] == 0xFF else { break }
            // Skip fill 0xFF bytes
            while i + 1 < end && data[i + 1] == 0xFF { i += 1 }
            guard i + 1 < end else { break }
            let mk = data[i + 1]
            if mk == 0xD9 || mk == 0xDA { break } // EOI or SOS
            if mk == 0x01 || (mk >= 0xD0 && mk <= 0xD8) {
                i += 2
                continue
            }
            guard i + 4 <= end else { break }
            let segLen = (Int(data[i + 2]) << 8) | Int(data[i + 3])
            guard segLen >= 2, i + 2 + segLen <= end else { break }
            let segEnd = i + 2 + segLen

            if mk == 0xEE && segLen >= 14 {
                // Existing Adobe APP14 marker -> trust the stream's explicit color transform
                if data[i + 4] == 0x41, data[i + 5] == 0x64, data[i + 6] == 0x6F,
                   data[i + 7] == 0x62, data[i + 8] == 0x65 {
                    return data
                }
            } else if mk == 0xE0 && segLen >= 7 {
                // JFIF APP0 marker
                if data[i + 4] == 0x4A, data[i + 5] == 0x46, data[i + 6] == 0x49, data[i + 7] == 0x46 {
                    app0Ranges.append(i..<segEnd)
                }
            } else if (mk == 0xC0 || mk == 0xC1 || mk == 0xC2) && segLen >= 17 {
                let nComp = Int(data[i + 9])
                if nComp == 3 {
                    let sf0 = data[i + 11], qt0 = data[i + 12]
                    let sf1 = data[i + 14], qt1 = data[i + 15]
                    let sf2 = data[i + 17], qt2 = data[i + 18]
                    if sf0 == 0x11 && sf1 == 0x11 && sf2 == 0x11 && qt0 == qt1 && qt1 == qt2 {
                        isRawThreePlane444 = true
                    }
                }
            }
            i = segEnd
        }

        guard isRawThreePlane444 else { return data }

        var out = Data()
        out.reserveCapacity(data.count + 16)
        out.append(contentsOf: [0xFF, 0xD8])
        // Adobe APP14 with colorTransform = 0 (raw 3-component RGB / no YCbCr conversion)
        out.append(contentsOf: [
            0xFF, 0xEE, 0x00, 0x0E,
            0x41, 0x64, 0x6F, 0x62, 0x65, // "Adobe"
            0x00, 0x64, // version 100
            0x00, 0x00, // flags0
            0x00, 0x00, // flags1
            0x00        // transform = 0 (RGB / independent channels)
        ])
        var cursor = s + 2
        for r in app0Ranges {
            if cursor < r.lowerBound {
                out.append(data[cursor..<r.lowerBound])
            }
            cursor = r.upperBound
        }
        if cursor < end {
            out.append(data[cursor..<end])
        }
        return out
    }

    /// Decodes a compressed grayscale (or single-channel) image into 8-bit or 16-bit intensity bytes.
    public static func decodeToGrayscale(_ data: Data) throws -> DecodedTile {
        let cgImage = try createValidatedCGImage(
            data,
            bytesPerPixel8Bit: 1,
            bytesPerPixel16Bit: 2,
            failureMessage: OpenLoupeLocalization.format("Unable to decode grayscale tile (%lld bytes).", Int64(data.count))
        )
        let w = cgImage.width
        let h = cgImage.height
        let bpc = cgImage.bitsPerComponent
        let pixelCount = try checkedDecodedPixelCount(width: w, height: h, bytesPerPixel: bpc > 8 ? 2 : 1)
        let graySpace = CGColorSpaceCreateDeviceGray()

        if bpc > 8 {
            var out = Data(count: pixelCount * 2)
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
                throw SlideError.decodingFailure(OpenLoupeLocalization.string("Unable to render decoded tile pixels."))
            }
            return .gray16(width: w, height: h, data: out)
        } else {
            var out = Data(count: pixelCount)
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
                throw SlideError.decodingFailure(OpenLoupeLocalization.string("Unable to render decoded tile pixels."))
            }
            return .gray8(width: w, height: h, data: out)
        }
    }

    public static func decodeCGImage(_ data: Data) -> CGImage? {
        try? createValidatedCGImage(
            data,
            bytesPerPixel8Bit: 1,
            bytesPerPixel16Bit: 2,
            failureMessage: ""
        )
    }

    public static func extractRGBA8(
        from cgImage: CGImage,
        targetColorSpace: CGColorSpace? = nil,
        ignoreEmbeddedColorSpace: Bool = false
    ) throws -> (width: Int, height: Int, rgba: Data) {
        let w = cgImage.width
        let h = cgImage.height
        let count = try checkedDecodedPixelCount(width: w, height: h, bytesPerPixel: 4)
        let deviceRGB = CGColorSpaceCreateDeviceRGB()
        let drawImage: CGImage
        let colorSpace: CGColorSpace
        if ignoreEmbeddedColorSpace,
           cgImage.colorSpace?.model == .rgb,
           let stripped = cgImage.copy(colorSpace: deviceRGB) {
            drawImage = stripped
            colorSpace = deviceRGB
        } else {
            drawImage = cgImage
            colorSpace = targetColorSpace ?? deviceRGB
        }
        var rgba = Data(count: count * 4)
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
            ctx.draw(drawImage, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard ok else {
            throw SlideError.decodingFailure(OpenLoupeLocalization.string("Unable to render decoded tile pixels."))
        }
        // Set alpha channel to 255 explicitly since noneSkipLast leaves alpha undefined.
        rgba.withUnsafeMutableBytes { ptr in
            guard let p = ptr.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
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

    private static let maxDecompressedBytes = 256 * 1024 * 1024

    private enum InflateError: Error {
        case budgetExceeded(Int)
    }

    /// Decompresses RFC 1950 zlib (with automatic fallback to raw deflate) using system `zlib`.
    public static func decompressZlib(_ input: Data, expectedBytes: Int? = nil) throws -> Data {
        if input.isEmpty { return Data() }
        let maxOutputBytes: Int
        if let expectedBytes, expectedBytes >= 0 {
            let padded = expectedBytes <= Self.maxDecompressedBytes - 65_536
                ? expectedBytes + 65_536
                : Self.maxDecompressedBytes
            maxOutputBytes = min(Self.maxDecompressedBytes, max(padded, 65_536))
        } else {
            maxOutputBytes = Self.maxDecompressedBytes
        }
        do {
            return try inflateStream(input, windowBits: 15 + 32, expectedBytes: expectedBytes, maxOutputBytes: maxOutputBytes)
        } catch InflateError.budgetExceeded {
            throw SlideError.decodingFailure(
                OpenLoupeLocalization.string("Decompressed Deflate stream exceeds memory limit.")
            )
        } catch {
            do {
                return try inflateStream(input, windowBits: -15, expectedBytes: expectedBytes, maxOutputBytes: maxOutputBytes)
            } catch InflateError.budgetExceeded {
                throw SlideError.decodingFailure(
                    OpenLoupeLocalization.string("Decompressed Deflate stream exceeds memory limit.")
                )
            }
        }
    }

    private static func inflateStream(_ input: Data, windowBits: Int32, expectedBytes: Int?, maxOutputBytes: Int) throws -> Data {
        var stream = z_stream()
        let initStatus = inflateInit2_(&stream, windowBits, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
        guard initStatus == Z_OK else {
            throw SlideError.decodingFailure(
                OpenLoupeLocalization.format("Unable to decompress Deflate stream (code %lld).", Int64(initStatus))
            )
        }
        defer { inflateEnd(&stream) }

        let initialCap = max(min(expectedBytes ?? (input.count * 4), maxOutputBytes), 4096)
        var output = Data()
        output.reserveCapacity(min(initialCap, 64 * 1024 * 1024))

        let chunkSize = 65536
        var chunk = [UInt8](repeating: 0, count: chunkSize)
        var exceededBudget = false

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
                    if output.count + produced > maxOutputBytes {
                        exceededBudget = true
                        return Z_MEM_ERROR
                    }
                    output.append(contentsOf: chunk[0..<produced])
                }
                if ret == Z_BUF_ERROR && stream.avail_in == 0 {
                    break
                }
            } while ret == Z_OK
            return ret
        }

        if exceededBudget {
            throw InflateError.budgetExceeded(maxOutputBytes)
        }
        guard status == Z_STREAM_END || (status == Z_OK && !output.isEmpty) else {
            throw SlideError.decodingFailure(
                OpenLoupeLocalization.format("Unable to decompress Deflate stream (code %lld).", Int64(status))
            )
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

            if let expectedBytes, expectedBytes > Self.maxDecompressedBytes {
                throw SlideError.decodingFailure(OpenLoupeLocalization.string("TIFF LZW decompressed size exceeds memory limit."))
            }
            let lzwLimit = expectedBytes ?? Self.maxDecompressedBytes
            var stack = [UInt8]()
            stack.reserveCapacity(256)

            @inline(__always)
            func appendBoundedByte(_ b: UInt8) throws -> Bool {
                if output.count >= lzwLimit {
                    if expectedBytes == nil {
                        throw SlideError.decodingFailure(OpenLoupeLocalization.string("TIFF LZW decompressed size exceeds memory limit."))
                    }
                    return false
                }
                output.append(b)
                return output.count < lzwLimit
            }

            func emitCode(_ code: Int) throws -> Bool {
                stack.removeAll(keepingCapacity: true)
                var c = code
                var guardCount = 0
                while c >= 0 && guardCount < 4096 {
                    stack.append(suffix[c])
                    c = prefix[c]
                    guardCount += 1
                }
                let remaining = lzwLimit - output.count
                if stack.count > remaining {
                    if expectedBytes == nil {
                        throw SlideError.decodingFailure(OpenLoupeLocalization.string("TIFF LZW decompressed size exceeds memory limit."))
                    }
                    for b in stack.reversed().prefix(max(0, remaining)) {
                        output.append(b)
                    }
                    return false
                }
                for b in stack.reversed() {
                    output.append(b)
                }
                return output.count < lzwLimit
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
                        throw SlideError.decodingFailure(OpenLoupeLocalization.string("Corrupt TIFF LZW compressed stream."))
                    }
                    if !(try appendBoundedByte(UInt8(code))) { break }
                    prevCode = code
                    continue
                }

                let curFirstByte: UInt8
                if code < nextCode {
                    if !(try emitCode(code)) { break }
                    curFirstByte = firstByte[code]
                } else if code == nextCode {
                    curFirstByte = firstByte[prevCode]
                    if !(try emitCode(prevCode)) { break }
                    if !(try appendBoundedByte(curFirstByte)) { break }
                } else {
                    throw SlideError.decodingFailure(OpenLoupeLocalization.string("Corrupt TIFF LZW compressed stream."))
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
            }
        }

        return output
    }

    /// TIFF PackBits (Compression = 32773) decompressor.
    public static func decompressPackBits(_ input: Data, expectedBytes: Int? = nil) -> Data {
        let limit = min(expectedBytes ?? Self.maxDecompressedBytes, Self.maxDecompressedBytes)
        guard limit > 0 else { return Data() }
        var output = Data()
        if let expectedBytes, expectedBytes > 0 {
            output.reserveCapacity(min(expectedBytes, 64 * 1024 * 1024))
        }
        input.withUnsafeBytes { raw in
            guard let ptr = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            var i = 0
            let n = input.count
            while i < n && output.count < limit {
                let remaining = limit - output.count
                let header = Int8(bitPattern: ptr[i])
                i += 1
                if header >= 0 {
                    let count = Int(header) + 1
                    let avail = min(count, n - i)
                    let toCopy = min(avail, remaining)
                    if toCopy > 0 {
                        output.append(ptr.advanced(by: i), count: toCopy)
                    }
                    i += avail
                } else if header != -128 {
                    let count = Int(-Int(header)) + 1
                    guard i < n else { break }
                    let val = ptr[i]
                    i += 1
                    let toCopy = min(count, remaining)
                    if toCopy > 0 {
                        output.append(contentsOf: repeatElement(val, count: toCopy))
                    }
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
