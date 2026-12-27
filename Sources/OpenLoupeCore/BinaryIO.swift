import Darwin
import Foundation

/// Thread-safe, lock-free random-access read-only file backed by POSIX `pread`.
/// Safe for concurrent multi-task tile reading without seeking race conditions.
public final class RandomAccessFile: @unchecked Sendable {
    public let url: URL
    public let fileSize: UInt64
    private let fd: Int32
    private let closeLock = NSLock()
    private var isClosed = false

    public init(url: URL) throws {
        self.url = url
        let fd = url.withUnsafeFileSystemRepresentation { cPath -> Int32 in
            guard let cPath else { return -1 }
            return Darwin.open(cPath, O_RDONLY)
        }
        guard fd >= 0 else {
            let err = errno
            if err == ENOENT {
                throw SlideError.fileNotFound(url)
            }
            let message = String(cString: strerror(err))
            throw SlideError.ioFailure(
                OpenLoupeLocalization.format("Cannot open '%@': %@", url.lastPathComponent, message)
            )
        }

        var st = stat()
        guard fstat(fd, &st) == 0 else {
            Darwin.close(fd)
            throw SlideError.ioFailure(
                OpenLoupeLocalization.format("Cannot read file size for '%@'.", url.lastPathComponent)
            )
        }
        guard st.st_size >= 0 else {
            Darwin.close(fd)
            throw SlideError.ioFailure(
                OpenLoupeLocalization.format("Cannot read file size for '%@'.", url.lastPathComponent)
            )
        }
        self.fd = fd
        self.fileSize = UInt64(st.st_size)
    }

    public func read(offset: UInt64, length: Int) throws -> Data {
        guard length >= 0 else {
            throw SlideError.ioFailure(
                OpenLoupeLocalization.format("Read out of bounds in '%@'.", url.lastPathComponent)
            )
        }
        if length == 0 {
            return Data()
        }
        guard offset <= fileSize, UInt64(length) <= fileSize - offset else {
            throw SlideError.ioFailure(
                OpenLoupeLocalization.format("Read out of bounds in '%@'.", url.lastPathComponent)
            )
        }

        var data = Data(count: length)
        var totalRead = 0
        try data.withUnsafeMutableBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            while totalRead < length {
                let n = Darwin.pread(fd, base.advanced(by: totalRead), length - totalRead, off_t(offset) + off_t(totalRead))
                if n > 0 {
                    totalRead += n
                } else if n == 0 {
                    throw SlideError.ioFailure(
                        OpenLoupeLocalization.format("Unexpected end of file in '%@'.", url.lastPathComponent)
                    )
                } else {
                    if errno == EINTR { continue }
                    let message = String(cString: strerror(errno))
                    throw SlideError.ioFailure(
                        OpenLoupeLocalization.format("Failed to read '%@': %@", url.lastPathComponent, message)
                    )
                }
            }
        }
        return data
    }

    public func close() {
        closeLock.lock()
        defer { closeLock.unlock() }
        guard !isClosed else { return }
        isClosed = true
        Darwin.close(fd)
    }

    deinit {
        close()
    }
}

/// Zero-copy endian-aware binary cursor over `Data`.
public struct BinarySlice: Sendable {
    public let data: Data
    public let isLittleEndian: Bool

    public init(data: Data, isLittleEndian: Bool = true) {
        self.data = data
        self.isLittleEndian = isLittleEndian
    }

    public var count: Int { data.count }

    public func readUInt8(at offset: Int) throws -> UInt8 {
        guard offset >= 0, offset < data.count else {
            throw SlideError.ioFailure(OpenLoupeLocalization.string("Unexpected end of binary data."))
        }
        return data[data.startIndex + offset]
    }

    public func readUInt16(at offset: Int) throws -> UInt16 {
        guard offset >= 0, offset <= data.count, data.count - offset >= 2 else {
            throw SlideError.ioFailure(OpenLoupeLocalization.string("Unexpected end of binary data."))
        }
        let i = data.startIndex + offset
        let b0 = UInt16(data[i])
        let b1 = UInt16(data[i + 1])
        return isLittleEndian ? (b0 | (b1 << 8)) : ((b0 << 8) | b1)
    }

    public func readInt16(at offset: Int) throws -> Int16 {
        Int16(bitPattern: try readUInt16(at: offset))
    }

    public func readUInt32(at offset: Int) throws -> UInt32 {
        guard offset >= 0, offset <= data.count, data.count - offset >= 4 else {
            throw SlideError.ioFailure(OpenLoupeLocalization.string("Unexpected end of binary data."))
        }
        let i = data.startIndex + offset
        let b0 = UInt32(data[i])
        let b1 = UInt32(data[i + 1])
        let b2 = UInt32(data[i + 2])
        let b3 = UInt32(data[i + 3])
        if isLittleEndian {
            return b0 | (b1 << 8) | (b2 << 16) | (b3 << 24)
        } else {
            return (b0 << 24) | (b1 << 16) | (b2 << 8) | b3
        }
    }

    public func readInt32(at offset: Int) throws -> Int32 {
        Int32(bitPattern: try readUInt32(at: offset))
    }

    public func readUInt64(at offset: Int) throws -> UInt64 {
        guard offset >= 0, offset <= data.count, data.count - offset >= 8 else {
            throw SlideError.ioFailure(OpenLoupeLocalization.string("Unexpected end of binary data."))
        }
        let lo = UInt64(try readUInt32(at: offset))
        let hi = UInt64(try readUInt32(at: offset + 4))
        return isLittleEndian ? (lo | (hi << 32)) : ((lo << 32) | hi)
    }

    public func readInt64(at offset: Int) throws -> Int64 {
        Int64(bitPattern: try readUInt64(at: offset))
    }

    public func readFloat32(at offset: Int) throws -> Float {
        Float(bitPattern: try readUInt32(at: offset))
    }

    public func readFloat64(at offset: Int) throws -> Double {
        Double(bitPattern: try readUInt64(at: offset))
    }
}
