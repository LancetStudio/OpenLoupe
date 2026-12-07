import Foundation

/// RAII wrapper that guarantees every `startAccessingSecurityScopedResource()` call
/// is paired with `stopAccessingSecurityScopedResource()` on `deinit`.
public final class SecurityScopedToken: @unchecked Sendable {
    public let url: URL
    private let didStartAccessing: Bool
    private let lock = NSLock()
    private var released = false

    public init(url: URL) {
        self.url = url
        self.didStartAccessing = url.startAccessingSecurityScopedResource()
    }

    public func release() {
        lock.lock()
        defer { lock.unlock() }
        guard !released else { return }
        released = true
        if didStartAccessing {
            url.stopAccessingSecurityScopedResource()
        }
    }

    deinit {
        release()
    }
}

/// Holds one or more active security-scoped tokens for the lifetime of an open slide
/// (e.g., both a `.mrxs` anchor file and its sibling data directory).
public final class SecurityScopedAccessGroup: @unchecked Sendable {
    private let tokens: [SecurityScopedToken]

    public init(urls: [URL]) {
        var unique: [URL] = []
        var seen = Set<String>()
        for url in urls {
            let key = url.standardizedFileURL.path
            if seen.insert(key).inserted {
                unique.append(url)
            }
        }
        self.tokens = unique.map { SecurityScopedToken(url: $0) }
    }

    public init(tokens: [SecurityScopedToken]) {
        self.tokens = tokens
    }

    public func releaseAll() {
        for token in tokens {
            token.release()
        }
    }

    deinit {
        releaseAll()
    }
}
