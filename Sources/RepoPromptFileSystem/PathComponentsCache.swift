import Foundation

/// Caches `path.split(separator: "/")` results to avoid repeated
/// allocations during ignore-rule evaluation.
///
/// Designed to live for the duration of a directory walk; callers are
/// expected to discard the instance afterwards to keep memory bounded.
package struct PathComponentsCache {
    private var storage = [String: [Substring]]()

    /// Return already-cached components for `path` without mutating the cache.
    package func cachedComponents(for path: String) -> [Substring]? {
        storage[path]
    }

    /// Return the cached components for `path`, computing and storing
    /// them on first request.
    package mutating func components(for path: String) -> [Substring] {
        if let cached = storage[path] {
            return cached
        }
        let comps = path.split(separator: "/")
        storage[path] = comps
        return comps
    }

    /// Merge newly computed entries without overwriting existing entries.
    package mutating func merge(_ other: PathComponentsCache) {
        guard !other.storage.isEmpty else { return }
        storage.merge(other.storage) { current, _ in current }
    }

    /// Clear all cached entries.
    package mutating func removeAll() {
        storage.removeAll()
    }

    #if DEBUG
        package var cachedPathsForTesting: Set<String> {
            Set(storage.keys)
        }
    #endif
}
