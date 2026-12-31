import Foundation

/// A persistent hash map (a hash array mapped trie) with structural sharing.
///
/// Copying a map is O(1). Mutating a copy duplicates only the trie nodes on the path to the
/// changed key: at most 32 entries per level and `O(log32 n)` levels. An immutable snapshot can
/// therefore be advanced by a small diff while readers keep the previous version, without copying
/// the whole map. Iteration order is unspecified; callers that need an order must sort.
///
/// `copiedEntryCount` accumulates every entry copied or shifted by mutations on this value, so
/// callers can account for the real work of an update (see `takeCopiedEntryCount()`). It is
/// bookkeeping only and does not participate in equality or hashing.
package struct PersistentHashMap<Key: Hashable, Value> {
    /// Package clients specialize the inlinable operations, but must never obtain a mutable
    /// node reference. Every mutation has to go through the map's uniqueness checks.
    @usableFromInline
    enum Entry {
        case pair(key: Key, value: Value, hash: Int)
        case child(Node)
        /// Transient placeholder while a child or value is detached for in-place mutation.
        case vacant
    }

    @usableFromInline
    final class Node {
        @usableFromInline
        var bitmap: UInt32
        @usableFromInline
        var entries: ContiguousArray<Entry>
        /// Collision nodes sit below the last hash level and hold unindexed pairs whose full
        /// hashes are equal.
        @usableFromInline
        let isCollision: Bool

        @inlinable
        init(bitmap: UInt32 = 0, entries: ContiguousArray<Entry> = [], isCollision: Bool = false) {
            self.bitmap = bitmap
            self.entries = entries
            self.isCollision = isCollision
        }

        @inlinable
        func copy() -> Node {
            Node(bitmap: bitmap, entries: entries, isCollision: isCollision)
        }

        @inlinable
        func copyWithInserted(_ entry: Entry, at position: Int, bitmapBit: UInt32) -> Node {
            let existingCount = entries.count
            let next = ContiguousArray<Entry>(unsafeUninitializedCapacity: existingCount + 1) { buffer, initializedCount in
                entries.withUnsafeBufferPointer { source in
                    if let srcBase = source.baseAddress, let dstBase = buffer.baseAddress {
                        for index in 0 ..< position {
                            dstBase.advanced(by: index).initialize(to: srcBase[index])
                        }
                        dstBase.advanced(by: position).initialize(to: entry)
                        for index in position ..< existingCount {
                            dstBase.advanced(by: index + 1).initialize(to: srcBase[index])
                        }
                    } else if let dstBase = buffer.baseAddress {
                        dstBase.initialize(to: entry)
                    }
                }
                initializedCount = existingCount + 1
            }
            return Node(bitmap: bitmap | bitmapBit, entries: next, isCollision: isCollision)
        }

        @inlinable
        func copyReplacing(at position: Int, with entry: Entry) -> Node {
            var next = entries
            next[position] = entry
            return Node(bitmap: bitmap, entries: next, isCollision: isCollision)
        }
    }

    @inlinable
    static var bitsPerLevel: Int {
        5
    }

    @usableFromInline
    var root: Node?
    @usableFromInline
    var _count = 0
    @usableFromInline
    var _copiedEntryCount = 0

    @inlinable
    package var count: Int {
        _count
    }

    @inlinable
    package var copiedEntryCount: Int {
        _copiedEntryCount
    }

    @inlinable
    package init() {}

    @inlinable
    package var isEmpty: Bool {
        _count == 0
    }

    @inlinable
    package subscript(key: Key) -> Value? {
        get { lookup(key, hash: key.hashValue) }
        set {
            if let newValue {
                updateValue(newValue, forKey: key)
            } else {
                removeValue(forKey: key)
            }
        }
    }

    @inlinable
    package subscript(key: Key, default defaultValue: @autoclosure () -> Value) -> Value {
        get { self[key] ?? defaultValue() }
        set { updateValue(newValue, forKey: key) }
    }

    /// Returns and resets the copied/shifted entry count accumulated by mutations.
    @inlinable
    package mutating func takeCopiedEntryCount() -> Int {
        defer { _copiedEntryCount = 0 }
        return _copiedEntryCount
    }

    @inlinable
    @discardableResult
    package mutating func updateValue(_ value: Value, forKey key: Key) -> Value? {
        let hash = key.hashValue
        var copies = 0
        let previous: Value?
        if root == nil {
            root = Node()
        }
        previous = Self.insert(into: &root!, key: key, value: value, hash: hash, shift: 0, copies: &copies)
        _copiedEntryCount += copies
        if previous == nil { _count += 1 }
        return previous
    }

    /// Mutates the value for `key` (inserting `defaultValue()` if absent) in a single trie
    /// traversal, detaching the existing value from a uniquely owned node so nested CoW
    /// collections mutate in place without retaining an extra reference inside the parent node.
    @inlinable
    package mutating func modifyValue(
        forKey key: Key,
        default defaultValue: @autoclosure () -> Value,
        _ body: (inout Value) -> Void
    ) {
        let hash = key.hashValue
        var copies = 0
        if root == nil {
            root = Node()
        }
        let inserted = Self.modify(
            in: &root!,
            key: key,
            hash: hash,
            shift: 0,
            copies: &copies,
            defaultValue: defaultValue,
            body: body
        )
        _copiedEntryCount += copies
        if inserted { _count += 1 }
    }

    @inlinable
    @discardableResult
    package mutating func removeValue(forKey key: Key) -> Value? {
        let hash = key.hashValue
        // Look up first so removing an absent key never copies a shared path.
        guard let previous = lookup(key, hash: hash), root != nil else { return nil }
        var copies = 0
        Self.remove(from: &root!, key: key, hash: hash, shift: 0, copies: &copies)
        _copiedEntryCount += copies
        _count -= 1
        if _count == 0 { root = nil }
        return previous
    }

    // MARK: - Trie operations

    @inlinable
    static func slot(_ hash: Int, _ shift: Int) -> UInt32 {
        UInt32(truncatingIfNeeded: (UInt(bitPattern: hash) >> UInt(shift)) & 31)
    }

    @inlinable
    func lookup(_ key: Key, hash: Int) -> Value? {
        var node = root
        var shift = 0
        while let current = node {
            if current.isCollision {
                for case let .pair(existingKey, value, _) in current.entries where existingKey == key {
                    return value
                }
                return nil
            }
            let bit = UInt32(1) << Self.slot(hash, shift)
            guard current.bitmap & bit != 0 else { return nil }
            let position = (current.bitmap & (bit &- 1)).nonzeroBitCount
            switch current.entries[position] {
            case let .pair(existingKey, value, existingHash):
                return existingHash == hash && existingKey == key ? value : nil
            case let .child(child):
                node = child
                shift += Self.bitsPerLevel
            case .vacant:
                return nil
            }
        }
        return nil
    }

    @inlinable
    static func ensureUnique(_ node: inout Node, copies: inout Int) {
        guard !isKnownUniquelyReferenced(&node) else { return }
        node = node.copy()
        copies += node.entries.count
    }

    @inlinable
    static func insert(
        into node: inout Node,
        key: Key,
        value: Value,
        hash: Int,
        shift: Int,
        copies: inout Int
    ) -> Value? {
        let isUnique = isKnownUniquelyReferenced(&node)
        if node.isCollision {
            if !isUnique {
                node = node.copy()
                copies += node.entries.count
            }
            for index in node.entries.indices {
                guard case let .pair(existingKey, existingValue, _) = node.entries[index],
                      existingKey == key
                else { continue }
                node.entries[index] = .pair(key: key, value: value, hash: hash)
                copies += 1
                return existingValue
            }
            node.entries.append(.pair(key: key, value: value, hash: hash))
            copies += 1
            return nil
        }
        let bit = UInt32(1) << slot(hash, shift)
        let position = (node.bitmap & (bit &- 1)).nonzeroBitCount
        guard node.bitmap & bit != 0 else {
            let entry = Entry.pair(key: key, value: value, hash: hash)
            if isUnique {
                node.entries.insert(entry, at: position)
                node.bitmap |= bit
                copies += node.entries.count - position
            } else {
                let priorCount = node.entries.count
                node = node.copyWithInserted(entry, at: position, bitmapBit: bit)
                copies += priorCount + (node.entries.count - position)
            }
            return nil
        }
        switch node.entries[position] {
        case let .pair(existingKey, existingValue, existingHash):
            let replacement: Entry
            let previous: Value?
            let entryCopies: Int
            if existingHash == hash, existingKey == key {
                replacement = .pair(key: key, value: value, hash: hash)
                previous = existingValue
                entryCopies = 1
            } else {
                replacement = .child(makeNode(
                    .pair(key: existingKey, value: existingValue, hash: existingHash),
                    hash: existingHash,
                    .pair(key: key, value: value, hash: hash),
                    hash: hash,
                    shift: shift + bitsPerLevel
                ))
                previous = nil
                entryCopies = 2
            }
            if isUnique {
                node.entries[position] = replacement
                copies += entryCopies
            } else {
                copies += node.entries.count + entryCopies
                node = node.copyReplacing(at: position, with: replacement)
            }
            return previous
        case var .child(child):
            // Detach so the child is uniquely referenced unless another version shares it.
            if isUnique {
                node.entries[position] = .vacant
            } else {
                copies += node.entries.count
                node = node.copyReplacing(at: position, with: .vacant)
            }
            let previous = insert(into: &child, key: key, value: value, hash: hash, shift: shift + bitsPerLevel, copies: &copies)
            node.entries[position] = .child(child)
            return previous
        case .vacant:
            preconditionFailure("Persistent hash map nodes never retain vacant entries.")
        }
    }

    @inlinable
    static func modify(
        in node: inout Node,
        key: Key,
        hash: Int,
        shift: Int,
        copies: inout Int,
        defaultValue: () -> Value,
        body: (inout Value) -> Void
    ) -> Bool {
        let isUnique = isKnownUniquelyReferenced(&node)
        if node.isCollision {
            if !isUnique {
                node = node.copy()
                copies += node.entries.count
            }
            for index in node.entries.indices {
                guard case .pair(let existingKey, var existingValue, _) = node.entries[index],
                      existingKey == key
                else { continue }
                node.entries[index] = .vacant
                body(&existingValue)
                node.entries[index] = .pair(key: key, value: existingValue, hash: hash)
                copies += 1
                return false
            }
            var created = defaultValue()
            body(&created)
            node.entries.append(.pair(key: key, value: created, hash: hash))
            copies += 1
            return true
        }
        let bit = UInt32(1) << slot(hash, shift)
        let position = (node.bitmap & (bit &- 1)).nonzeroBitCount
        guard node.bitmap & bit != 0 else {
            var created = defaultValue()
            body(&created)
            let entry = Entry.pair(key: key, value: created, hash: hash)
            if isUnique {
                node.entries.insert(entry, at: position)
                node.bitmap |= bit
                copies += node.entries.count - position
            } else {
                let priorCount = node.entries.count
                node = node.copyWithInserted(entry, at: position, bitmapBit: bit)
                copies += priorCount + (node.entries.count - position)
            }
            return true
        }
        switch node.entries[position] {
        case .pair(let existingKey, var existingValue, let existingHash):
            if existingHash == hash, existingKey == key {
                if isUnique {
                    node.entries[position] = .vacant
                    body(&existingValue)
                    node.entries[position] = .pair(key: key, value: existingValue, hash: hash)
                    copies += 1
                } else {
                    body(&existingValue)
                    copies += node.entries.count + 1
                    node = node.copyReplacing(at: position, with: .pair(key: key, value: existingValue, hash: hash))
                }
                return false
            }
            var created = defaultValue()
            body(&created)
            let replacement = Entry.child(makeNode(
                .pair(key: existingKey, value: existingValue, hash: existingHash),
                hash: existingHash,
                .pair(key: key, value: created, hash: hash),
                hash: hash,
                shift: shift + bitsPerLevel
            ))
            if isUnique {
                node.entries[position] = replacement
                copies += 2
            } else {
                copies += node.entries.count + 2
                node = node.copyReplacing(at: position, with: replacement)
            }
            return true
        case var .child(child):
            if isUnique {
                node.entries[position] = .vacant
            } else {
                copies += node.entries.count
                node = node.copyReplacing(at: position, with: .vacant)
            }
            let inserted = modify(
                in: &child,
                key: key,
                hash: hash,
                shift: shift + bitsPerLevel,
                copies: &copies,
                defaultValue: defaultValue,
                body: body
            )
            node.entries[position] = .child(child)
            return inserted
        case .vacant:
            preconditionFailure("Persistent hash map nodes never retain vacant entries.")
        }
    }

    @inlinable
    static func makeNode(
        _ first: Entry,
        hash firstHash: Int,
        _ second: Entry,
        hash secondHash: Int,
        shift: Int
    ) -> Node {
        guard shift < Int.bitWidth else {
            return Node(entries: [first, second], isCollision: true)
        }
        let firstSlot = slot(firstHash, shift)
        let secondSlot = slot(secondHash, shift)
        if firstSlot == secondSlot {
            return Node(
                bitmap: UInt32(1) << firstSlot,
                entries: [.child(makeNode(first, hash: firstHash, second, hash: secondHash, shift: shift + bitsPerLevel))]
            )
        }
        let bitmap = (UInt32(1) << firstSlot) | (UInt32(1) << secondSlot)
        return Node(bitmap: bitmap, entries: firstSlot < secondSlot ? [first, second] : [second, first])
    }

    /// Removes a key known to be present.
    @inlinable
    static func remove(
        from node: inout Node,
        key: Key,
        hash: Int,
        shift: Int,
        copies: inout Int
    ) {
        ensureUnique(&node, copies: &copies)
        if node.isCollision {
            if let index = node.entries.firstIndex(where: {
                if case let .pair(existingKey, _, _) = $0 { return existingKey == key }
                return false
            }) {
                node.entries.remove(at: index)
                copies += node.entries.count - index
            }
            return
        }
        let bit = UInt32(1) << slot(hash, shift)
        let position = (node.bitmap & (bit &- 1)).nonzeroBitCount
        switch node.entries[position] {
        case .pair:
            node.entries.remove(at: position)
            node.bitmap &= ~bit
            copies += node.entries.count - position
        case var .child(child):
            node.entries[position] = .vacant
            remove(from: &child, key: key, hash: hash, shift: shift + bitsPerLevel, copies: &copies)
            if child.entries.isEmpty {
                node.entries.remove(at: position)
                node.bitmap &= ~bit
                copies += node.entries.count - position
            } else if child.entries.count == 1, case let .pair(remainingKey, remainingValue, remainingHash) = child.entries[0] {
                // Keep the trie canonical: a lone pair moves back up to this level.
                node.entries[position] = .pair(key: remainingKey, value: remainingValue, hash: remainingHash)
                copies += 1
            } else {
                node.entries[position] = .child(child)
            }
        case .vacant:
            preconditionFailure("Persistent hash map nodes never retain vacant entries.")
        }
    }
}

extension PersistentHashMap: Sequence {
    package struct Iterator: IteratorProtocol {
        @usableFromInline
        var stack: [(node: Node, index: Int)]

        @inlinable
        init(stack: [(node: Node, index: Int)]) {
            self.stack = stack
        }

        @inlinable
        package mutating func next() -> (key: Key, value: Value)? {
            while let top = stack.last {
                guard top.index < top.node.entries.count else {
                    stack.removeLast()
                    continue
                }
                stack[stack.count - 1].index = top.index + 1
                switch top.node.entries[top.index] {
                case let .pair(key, value, _):
                    return (key, value)
                case let .child(child):
                    stack.append((node: child, index: 0))
                case .vacant:
                    continue
                }
            }
            return nil
        }
    }

    @inlinable
    package func makeIterator() -> Iterator {
        Iterator(stack: root.map { [(node: $0, index: 0)] } ?? [])
    }

    @inlinable
    package var underestimatedCount: Int {
        count
    }

    @inlinable
    package var keys: LazyMapSequence<Self, Key> {
        lazy.map(\.key)
    }

    @inlinable
    package var values: LazyMapSequence<Self, Value> {
        lazy.map(\.value)
    }
}

extension PersistentHashMap: ExpressibleByDictionaryLiteral {
    @inlinable
    package init(dictionaryLiteral elements: (Key, Value)...) {
        self.init()
        for (key, value) in elements {
            updateValue(value, forKey: key)
        }
        _copiedEntryCount = 0
    }
}

extension PersistentHashMap: Equatable where Value: Equatable {
    @inlinable
    package static func == (lhs: Self, rhs: Self) -> Bool {
        guard lhs.count == rhs.count else { return false }
        if lhs.root === rhs.root { return true }
        return lhs.allSatisfy { rhs[$0.key] == $0.value }
    }
}

extension PersistentHashMap: Hashable where Value: Hashable {
    @inlinable
    package func hash(into hasher: inout Hasher) {
        // Order-independent: iteration order depends on the trie layout, not on contents.
        var combined = 0
        for (key, value) in self {
            var entryHasher = Hasher()
            entryHasher.combine(key)
            entryHasher.combine(value)
            combined &+= entryHasher.finalize()
        }
        hasher.combine(count)
        hasher.combine(combined)
    }
}

/// Nodes are only mutated after `isKnownUniquelyReferenced`, the same copy-on-write discipline as
/// the standard collections, so shared versions are never observed mid-mutation.
extension PersistentHashMap: @unchecked Sendable where Key: Sendable, Value: Sendable {}

/// A persistent hash set with structural sharing; see `PersistentHashMap`.
package struct PersistentHashSet<Element: Hashable> {
    @usableFromInline
    var storage = PersistentHashMap<Element, Bool>()

    @inlinable
    package init() {}

    @inlinable
    package var count: Int {
        storage.count
    }

    @inlinable
    package var isEmpty: Bool {
        storage.isEmpty
    }

    @inlinable
    package func contains(_ element: Element) -> Bool {
        storage[element] != nil
    }

    @inlinable
    @discardableResult
    package mutating func insert(_ element: Element) -> Bool {
        storage.updateValue(true, forKey: element) == nil
    }

    @inlinable
    @discardableResult
    package mutating func remove(_ element: Element) -> Element? {
        storage.removeValue(forKey: element) == nil ? nil : element
    }

    @inlinable
    package mutating func takeCopiedEntryCount() -> Int {
        storage.takeCopiedEntryCount()
    }
}

extension PersistentHashSet: Sequence {
    @inlinable
    package func makeIterator() -> LazyMapSequence<PersistentHashMap<Element, Bool>, Element>.Iterator {
        storage.keys.makeIterator()
    }

    @inlinable
    package var underestimatedCount: Int {
        count
    }
}

extension PersistentHashSet: ExpressibleByArrayLiteral {
    @inlinable
    package init(arrayLiteral elements: Element...) {
        self.init()
        for element in elements {
            insert(element)
        }
        _ = takeCopiedEntryCount()
    }
}

extension PersistentHashSet: Hashable {}
extension PersistentHashSet: @unchecked Sendable where Element: Sendable {}
