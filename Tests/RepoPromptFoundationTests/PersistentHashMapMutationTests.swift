import RepoPromptFoundation
import XCTest

final class PersistentHashMapMutationTests: XCTestCase {
    func testModifyValueDetachesUniqueNestedValuesAndIsolatesPinnedMaps() {
        // `modifyValue` detaches nested CoW values from uniquely owned nodes so bulk updates
        // mutate nested maps in place without retaining an extra reference, while pinned
        // snapshots remain immutable.
        var nested = PersistentHashMap<Int, PersistentHashMap<Int, Int>>()
        for index in 0 ..< 16 {
            nested.modifyValue(forKey: 7, default: PersistentHashMap()) { inner in
                inner[index] = index * 10
            }
        }
        _ = nested.takeCopiedEntryCount()
        let beforeUniqueCopies = nested[7]?.count
        XCTAssertEqual(beforeUniqueCopies, 16)
        // Updating a uniquely owned outer map mutates the nested map in place (no root copy).
        var innerCopiesOnUnique = 0
        nested.modifyValue(forKey: 7, default: PersistentHashMap()) { inner in
            _ = inner.takeCopiedEntryCount()
            inner[0] = 999
            innerCopiesOnUnique = inner.takeCopiedEntryCount()
        }
        XCTAssertEqual(innerCopiesOnUnique, 1)
        XCTAssertEqual(nested[7]?[0], 999)

        // Pinning preserves the previous snapshot across `modifyValue`.
        let pinnedNested = nested
        nested.modifyValue(forKey: 7, default: PersistentHashMap()) { inner in
            inner[0] = 1234
            inner[99] = 5678
        }
        XCTAssertEqual(pinnedNested[7]?[0], 999)
        XCTAssertNil(pinnedNested[7]?[99])
        XCTAssertEqual(nested[7]?[0], 1234)
        XCTAssertEqual(nested[7]?[99], 5678)
    }

    func testModifyValuePreservesCollidingSiblingsAndAnExistingIterator() {
        struct Key: Hashable {
            let id: Int
            func hash(into hasher: inout Hasher) {
                hasher.combine(0)
            }
        }
        let first = Key(id: 1)
        let second = Key(id: 2)
        let third = Key(id: 3)
        var defaults = 0
        func initial() -> [Int] {
            defaults += 1
            return []
        }

        var map = PersistentHashMap<Key, [Int]>()
        map.modifyValue(forKey: first, default: initial()) { $0.append(10) }
        map.modifyValue(forKey: second, default: initial()) { $0.append(20) }
        map.modifyValue(forKey: first, default: initial()) { $0.append(11) }
        XCTAssertEqual(defaults, 2)
        XCTAssertEqual(map.count, 2)

        let pinned = map
        var iterator = map.makeIterator()
        map.modifyValue(forKey: second, default: initial()) { $0.append(21) }
        map.modifyValue(forKey: third, default: initial()) { $0.append(30) }
        XCTAssertEqual(defaults, 3)
        XCTAssertEqual(map.count, 3)
        XCTAssertEqual(map[first], [10, 11])
        XCTAssertEqual(map[second], [20, 21])
        XCTAssertEqual(map[third], [30])
        XCTAssertEqual(pinned[second], [20])
        XCTAssertNil(pinned[third])
        XCTAssertEqual(map.removeValue(forKey: first), [10, 11])
        var previous: [Key: [Int]] = [:]
        while let entry = iterator.next() {
            previous[entry.key] = entry.value
        }
        XCTAssertEqual(previous, [first: [10, 11], second: [20]])
    }
}
