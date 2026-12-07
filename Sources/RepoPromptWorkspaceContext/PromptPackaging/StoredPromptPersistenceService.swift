import Foundation

package struct StoredPromptImportResult: Equatable {
    package let mergedPrompts: [StoredPromptRecord]
    package let addedCount: Int

    package init(
        mergedPrompts: [StoredPromptRecord],
        addedCount: Int
    ) {
        self.mergedPrompts = mergedPrompts
        self.addedCount = addedCount
    }
}

package enum StoredPromptPersistenceMutationStatus: Equatable {
    case created
    case updated
    case deleted
    case unchanged
    case targetMissing
    case targetChanged
    case targetProtected
}

package struct StoredPromptPersistenceMutationResult: Equatable {
    package let status: StoredPromptPersistenceMutationStatus
    package let prompts: [StoredPromptRecord]

    package init(
        status: StoredPromptPersistenceMutationStatus,
        prompts: [StoredPromptRecord]
    ) {
        self.status = status
        self.prompts = prompts
    }
}

@MainActor
package protocol StoredPromptPersistenceServing {
    func loadPrompts() -> Result<[StoredPromptRecord], Error>
    func savePrompts(_ prompts: [StoredPromptRecord])
    func createPrompt(_ prompt: StoredPromptRecord) -> Result<StoredPromptPersistenceMutationResult, Error>
    func updatePrompt(
        matching expected: StoredPromptRecord,
        replacement: StoredPromptRecord,
        protectedIDs: Set<UUID>
    ) -> Result<StoredPromptPersistenceMutationResult, Error>
    func deletePrompt(
        matching expected: StoredPromptRecord,
        protectedIDs: Set<UUID>
    ) -> Result<StoredPromptPersistenceMutationResult, Error>
    func exportPrompts(to url: URL, prompts: [StoredPromptRecord]) throws
    func importPrompts(from url: URL) throws -> StoredPromptImportResult
}

@MainActor
package struct StoredPromptPersistenceService: StoredPromptPersistenceServing {
    private let storage: PromptStorage

    package init(storage: PromptStorage = .shared) {
        self.storage = storage
    }

    package func loadPrompts() -> Result<[StoredPromptRecord], Error> {
        storage.loadPrompts()
    }

    package func savePrompts(_ prompts: [StoredPromptRecord]) {
        storage.savePrompts(prompts)
    }

    package func createPrompt(_ prompt: StoredPromptRecord) -> Result<StoredPromptPersistenceMutationResult, Error> {
        storage.mutatePrompts { prompts in
            prompts.append(prompt)
            return (.created, true)
        }
        .map { StoredPromptPersistenceMutationResult(status: $0.value, prompts: $0.prompts) }
    }

    package func updatePrompt(
        matching expected: StoredPromptRecord,
        replacement: StoredPromptRecord,
        protectedIDs: Set<UUID>
    ) -> Result<StoredPromptPersistenceMutationResult, Error> {
        storage.mutatePrompts { prompts in
            guard let index = prompts.firstIndex(where: { $0.id == expected.id }) else {
                return (.targetMissing, false)
            }
            let current = prompts[index]
            guard !protectedIDs.contains(current.id) else {
                return (.targetProtected, false)
            }
            guard exactlyMatches(current, expected) else {
                return (.targetChanged, false)
            }
            guard !exactlyMatches(current, replacement) else {
                return (.unchanged, false)
            }
            prompts[index] = replacement
            return (.updated, true)
        }
        .map { StoredPromptPersistenceMutationResult(status: $0.value, prompts: $0.prompts) }
    }

    package func deletePrompt(
        matching expected: StoredPromptRecord,
        protectedIDs: Set<UUID>
    ) -> Result<StoredPromptPersistenceMutationResult, Error> {
        storage.mutatePrompts { prompts in
            guard let index = prompts.firstIndex(where: { $0.id == expected.id }) else {
                return (.targetMissing, false)
            }
            let current = prompts[index]
            guard !protectedIDs.contains(current.id) else {
                return (.targetProtected, false)
            }
            guard exactlyMatches(current, expected) else {
                return (.targetChanged, false)
            }
            prompts.remove(at: index)
            return (.deleted, true)
        }
        .map { StoredPromptPersistenceMutationResult(status: $0.value, prompts: $0.prompts) }
    }

    package func exportPrompts(to url: URL, prompts: [StoredPromptRecord]) throws {
        try storage.exportPrompts(to: url, prompts: prompts)
    }

    package func importPrompts(from url: URL) throws -> StoredPromptImportResult {
        let external = try storage.loadExternalPrompts(from: url)
        let result = try storage.mutatePrompts { prompts in
            let mergeResult = storage.mergeExternalPrompts(current: prompts, external: external)
            prompts = mergeResult.merged
            return (mergeResult.addedCount, mergeResult.addedCount > 0)
        }
        .get()
        return StoredPromptImportResult(
            mergedPrompts: result.prompts,
            addedCount: result.value
        )
    }

    private func exactlyMatches(_ lhs: StoredPromptRecord, _ rhs: StoredPromptRecord) -> Bool {
        lhs.id == rhs.id &&
            lhs.title == rhs.title &&
            lhs.content == rhs.content &&
            lhs.isUserEdited == rhs.isUserEdited
    }
}
