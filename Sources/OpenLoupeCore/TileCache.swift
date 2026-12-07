import Foundation

/// Bounded LRU memory cache for decoded slide tiles with automatic byte-budget eviction.
public actor TileCache {
    private struct Entry {
        let tile: DecodedTile
        let cost: Int
        var stamp: UInt64
    }

    private let maxBytes: Int
    private var currentBytes: Int = 0
    private var tick: UInt64 = 0
    private var storage: [TileKey: Entry] = [:]

    public init(maxBytes: Int = 512 * 1024 * 1024) {
        self.maxBytes = max(16 * 1024 * 1024, maxBytes)
    }

    public func tile(for key: TileKey) -> DecodedTile? {
        guard var entry = storage[key] else { return nil }
        tick &+= 1
        entry.stamp = tick
        storage[key] = entry
        return entry.tile
    }

    public func insert(_ tile: DecodedTile, for key: TileKey) {
        let cost = max(1, tile.estimatedByteCost)
        if let old = storage.removeValue(forKey: key) {
            currentBytes -= old.cost
        }
        tick &+= 1
        storage[key] = Entry(tile: tile, cost: cost, stamp: tick)
        currentBytes += cost
        evictIfNeeded()
    }

    public func removeAll() {
        storage.removeAll(keepingCapacity: false)
        currentBytes = 0
    }

    public var usedBytes: Int { currentBytes }
    public var count: Int { storage.count }

    private func evictIfNeeded() {
        guard currentBytes > maxBytes else { return }
        let sortedKeys = storage.sorted { $0.value.stamp < $1.value.stamp }.map(\.key)
        let target = Int(Double(maxBytes) * 0.8)
        for key in sortedKeys {
            if currentBytes <= target { break }
            if let removed = storage.removeValue(forKey: key) {
                currentBytes -= removed.cost
            }
        }
    }
}
