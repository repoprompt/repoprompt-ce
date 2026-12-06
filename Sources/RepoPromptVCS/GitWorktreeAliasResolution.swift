import Foundation

package struct GitResolvedWorktreeRecord: Equatable {
    package let record: GitWorktreePorcelainRecord
    package let pathURL: URL
    package let layout: GitRepositoryLayout?

    package init(
        record: GitWorktreePorcelainRecord,
        pathURL: URL,
        layout: GitRepositoryLayout?
    ) {
        self.record = record
        self.pathURL = pathURL
        self.layout = layout
    }
}

package struct GitWorktreeAliasResolution: Equatable {
    package let records: [GitResolvedWorktreeRecord]
    package let collapsedAliasCount: Int

    package init(records: [GitResolvedWorktreeRecord], collapsedAliasCount: Int) {
        self.records = records
        self.collapsedAliasCount = collapsedAliasCount
    }
}

package enum GitWorktreeAliasConflict: String, Error, Equatable {
    case recordMetadata = "record_metadata"
    case repositoryLayout = "repository_layout"
}

package extension GitWorktreePorcelainParser {
    static func shouldFallbackFromWorktreeListZError(_ stderr: String) -> Bool {
        let lowercased = stderr.lowercased()
        return lowercased.contains("unknown option")
            || lowercased.contains("unknown switch")
            || lowercased.contains("invalid option")
            || lowercased.contains("usage: git worktree")
    }

    static func normalizedWorktreeRecords(
        _ records: [GitWorktreePorcelainRecord],
        currentLayout: GitRepositoryLayout?,
        resolvedMainRoot: URL?
    ) -> [GitWorktreePorcelainRecord] {
        guard let currentLayout else { return records }
        let commonGitDirPath = currentLayout.commonDir.standardizedFileURL.path

        return records.compactMap { record in
            let recordPath = URL(fileURLWithPath: record.path).standardizedFileURL.path
            guard recordPath == commonGitDirPath else {
                return record
            }
            guard let resolvedMainRoot else {
                return nil
            }
            var normalized = record
            normalized.path = resolvedMainRoot.standardizedFileURL.path
            return normalized
        }
    }

    static func collapseEquivalentWorktreeAliases(
        _ records: [GitWorktreePorcelainRecord],
        resolveLayout: (URL) -> GitRepositoryLayout? = {
            GitRepositoryLayoutResolver.resolve(atWorkTreeRoot: $0)
        }
    ) throws -> GitWorktreeAliasResolution {
        var resolvedRecords: [GitResolvedWorktreeRecord] = []
        var indexByPath: [String: Int] = [:]
        var collapsedAliasCount = 0

        for sourceRecord in records {
            let sourceURL = URL(fileURLWithPath: sourceRecord.path)
            let pathURL = sourceURL.standardizedFileURL
            var record = sourceRecord
            record.path = pathURL.path
            let layout = resolveLayout(sourceURL).map(standardizedRepositoryLayout)
            let candidate = GitResolvedWorktreeRecord(record: record, pathURL: pathURL, layout: layout)

            if let existingIndex = indexByPath[pathURL.path] {
                let existing = resolvedRecords[existingIndex]
                guard repositoryLayoutsAreEquivalent(existing.layout, candidate.layout) else {
                    throw GitWorktreeAliasConflict.repositoryLayout
                }
                guard existing.record == candidate.record else {
                    throw GitWorktreeAliasConflict.recordMetadata
                }
                collapsedAliasCount += 1
                continue
            }

            indexByPath[pathURL.path] = resolvedRecords.count
            resolvedRecords.append(candidate)
        }

        return GitWorktreeAliasResolution(
            records: resolvedRecords,
            collapsedAliasCount: collapsedAliasCount
        )
    }

    static func repositoryLayoutsAreEquivalent(
        _ lhs: GitRepositoryLayout?,
        _ rhs: GitRepositoryLayout?
    ) -> Bool {
        guard let lhs, let rhs else { return false }
        return lhs.workTreeRoot.path == rhs.workTreeRoot.path
            && lhs.dotGitPath.path == rhs.dotGitPath.path
            && lhs.gitDir.path == rhs.gitDir.path
            && lhs.commonDir.path == rhs.commonDir.path
            && lhs.isWorktree == rhs.isWorktree
    }

    static func standardizedRepositoryLayout(_ layout: GitRepositoryLayout) -> GitRepositoryLayout {
        GitRepositoryLayout(
            workTreeRoot: layout.workTreeRoot.standardizedFileURL,
            dotGitPath: layout.dotGitPath.standardizedFileURL,
            gitDir: layout.gitDir.standardizedFileURL,
            commonDir: layout.commonDir.standardizedFileURL,
            isWorktree: layout.isWorktree
        )
    }
}
