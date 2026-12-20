/// Presentation-only page limits on an already flattened sidebar tree.
enum AgentSidebarSessionPaging {
    /// The active subtree can extend a page beyond the requested limit. Continue
    /// from the rows already shown without charging for pins or their ancestors.
    static func ordinaryCount(in rows: [AgentModeViewModel.SidebarSession]) -> Int {
        pinBearingRows(in: rows).count(where: { !$0 })
    }

    private static func pinBearingRows(in rows: [AgentModeViewModel.SidebarSession]) -> [Bool] {
        var parentIndexByIndex = [Int?](repeating: nil, count: rows.count)
        var stack: [Int] = []
        for index in rows.indices {
            while let parent = stack.last, rows[parent].depth >= rows[index].depth {
                stack.removeLast()
            }
            parentIndexByIndex[index] = stack.last
            stack.append(index)
        }
        var pinBearing = rows.map(\.isPinned)
        for index in rows.indices.reversed() where pinBearing[index] {
            if let parent = parentIndexByIndex[index] {
                pinBearing[parent] = true
            }
        }
        return pinBearing
    }

    /// Page ordinary rows independently from pins and their required visible ancestors. A prefix
    /// cannot do this: ordinary siblings can exhaust it before the next pin-bearing thread.
    /// Flattened depths already account for missing parents and cycles promoted to roots.
    static func pageRows(
        containingUnpinned unpinnedLimit: Int,
        in rows: [AgentModeViewModel.SidebarSession],
        throughIndex: Int? = nil
    ) -> [AgentModeViewModel.SidebarSession] {
        let pinBearing = pinBearingRows(in: rows)
        let effectiveThroughIndex: Int = throughIndex.map { start in
            guard rows.indices.contains(start) else { return start }
            let baseDepth = rows[start].depth
            var end = start
            while end + 1 < rows.count, rows[end + 1].depth > baseDepth {
                end += 1
            }
            return end
        } ?? -1

        var unpinnedSeen = 0
        return rows.indices.compactMap { index in
            if !pinBearing[index] {
                guard unpinnedSeen < unpinnedLimit || index <= effectiveThroughIndex else { return nil }
                unpinnedSeen += 1
            }
            return rows[index]
        }
    }
}
