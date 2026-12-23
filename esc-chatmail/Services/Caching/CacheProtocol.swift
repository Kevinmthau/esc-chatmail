import Foundation

// MARK: - Cache Configuration

/// Configuration options for cache behavior
struct CacheConfiguration: Sendable {
    /// Maximum number of items to store
    let maxItems: Int

    /// Maximum memory size in bytes (optional)
    let maxMemoryBytes: Int?

    /// Time-to-live for cached items in seconds (optional)
    let ttlSeconds: TimeInterval?

    /// Default configuration for general use
    static let `default` = CacheConfiguration(
        maxItems: 100,
        maxMemoryBytes: nil,
        ttlSeconds: nil
    )

    // MARK: - Preset Configurations

    /// Configuration for thumbnail caches (500 items, 50MB)
    static func thumbnailCache() -> CacheConfiguration {
        CacheConfiguration(
            maxItems: 500,
            maxMemoryBytes: 50 * 1024 * 1024,
            ttlSeconds: nil
        )
    }

    /// Configuration for full image caches (20 items, 100MB)
    static func fullImageCache() -> CacheConfiguration {
        CacheConfiguration(
            maxItems: 20,
            maxMemoryBytes: 100 * 1024 * 1024,
            ttlSeconds: nil
        )
    }

    init(
        maxItems: Int,
        maxMemoryBytes: Int? = nil,
        ttlSeconds: TimeInterval? = nil
    ) {
        self.maxItems = maxItems
        self.maxMemoryBytes = maxMemoryBytes
        self.ttlSeconds = ttlSeconds
    }
}

// MARK: - LRU Cache Statistics

/// Statistics for monitoring LRU cache performance
struct LRUCacheStatistics: Sendable {
    var hits: Int = 0
    var misses: Int = 0
    var evictions: Int = 0
    var currentItemCount: Int = 0

    mutating func recordHit() {
        hits += 1
    }

    mutating func recordMiss() {
        misses += 1
    }

    mutating func recordEviction() {
        evictions += 1
    }
}
