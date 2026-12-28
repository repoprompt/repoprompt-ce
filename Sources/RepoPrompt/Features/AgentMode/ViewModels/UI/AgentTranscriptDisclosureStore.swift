import Foundation
import Observation
import OSLog
import RepoPromptShared

/// Windows share explicit choices, never transcript snapshots or scroll state.
@MainActor
@Observable
final class AgentTranscriptDisclosureStore {
    nonisolated static let assistantMessage = "CollapsibleAssistantTranscriptContent"

    struct Key: Hashable {
        let workspaceID: UUID?
        let tabID: UUID?
        let itemID: UUID
        let control: String
        var isTool = false
    }

    private struct Scope: Hashable, Codable {
        let workspaceID: UUID?
        let tabID: UUID
    }

    private struct Item: Hashable, Codable {
        let id: UUID
        let control: String
        let isTool: Bool

        init(_ key: Key) {
            id = key.itemID
            control = key.control
            isTool = key.isTool
        }

        var participatesInExpandAll: Bool {
            isTool || control == AgentTranscriptDisclosureStore.assistantMessage
        }
    }

    private struct Choices: Codable {
        var items: [Item: Bool] = [:]
        var blocks: [String: Bool] = [:]
        var bulk: Bool?
    }

    struct Summary {
        let hasFoldedBlocks: Bool
        let hasFoldedContent: Bool

        init(blocks: Bool = false, items: Bool = false) {
            hasFoldedBlocks = blocks
            hasFoldedContent = blocks || items
        }
    }

    private struct State: Codable {
        var version = 1
        var order: [Scope] = []
        var tabs: [Scope: Choices] = [:]

        mutating func edit(_ scope: Scope, _ change: (inout Choices) -> Void) {
            change(&tabs[scope, default: Choices()])
            order.removeAll { $0 == scope }
            order.append(scope)
            if order.count > 200 { tabs.removeValue(forKey: order.removeFirst()) }
        }
    }

    private(set) var revision: UInt64 = 0
    @ObservationIgnored private var state = State()
    @ObservationIgnored private var summaries: [Scope: Summary] = [:]
    @ObservationIgnored private var persistenceURL: URL?
    @ObservationIgnored private var pendingLoadChanges: [(inout State) -> Void]?
    @ObservationIgnored private var io: Task<Void, Never>?
    @ObservationIgnored private var needsWrite = false

    init(persistenceURL: URL? = nil) {
        guard let persistenceURL else { return }
        self.persistenceURL = persistenceURL
        pendingLoadChanges = []
        io = Task(priority: .utility) {
            if var loaded = await Self.read(from: persistenceURL) {
                // A window may receive clicks or clear a chat while the initial read is in flight.
                for change in pendingLoadChanges ?? [] {
                    change(&loaded)
                }
                state = loaded
                summaries.removeAll()
                revision &+= 1
            } else {
                // Keep an unreadable file intact and continue with in-memory choices.
                self.persistenceURL = nil
            }
            pendingLoadChanges = nil
            io = nil
            scheduleWrite()
        }
    }

    func disclosureChoice(for key: Key) -> Bool? {
        guard let tabID = key.tabID else { return nil }
        return state.tabs[Scope(workspaceID: key.workspaceID, tabID: tabID)]?.items[Item(key)]
    }

    func setDisclosureChoice(_ value: Bool, for key: Key) {
        guard let tabID = key.tabID, disclosureChoice(for: key) != value else { return }
        let scope = Scope(workspaceID: key.workspaceID, tabID: tabID)
        update { $0.edit(scope) { $0.items[Item(key)] = value } }
    }

    func blockDisclosureChoice(workspaceID: UUID?, tabID: UUID?, blockID: String) -> Bool? {
        _ = revision
        guard let tabID else { return nil }
        let choices = state.tabs[Scope(workspaceID: workspaceID, tabID: tabID)]
        return choices?.blocks[blockID] ?? choices?.bulk
    }

    func isFoldedByToolCommand(workspaceID: UUID?, tabID: UUID?, blockID: String) -> Bool {
        guard let tabID, let choices = state.tabs[Scope(workspaceID: workspaceID, tabID: tabID)] else { return false }
        return choices.bulk == false && choices.blocks[blockID] == nil
    }

    func setBlockDisclosureChoice(_ value: Bool, workspaceID: UUID?, tabID: UUID?, blockID: String) {
        guard let tabID else { return }
        let scope = Scope(workspaceID: workspaceID, tabID: tabID)
        guard state.tabs[scope]?.blocks[blockID] != value else { return }
        update { $0.edit(scope) { $0.blocks[blockID] = value } }
    }

    func activeBulkToolFoldTarget(for tabID: UUID?, workspaceID: UUID?) -> Bool? {
        guard let tabID else { return nil }
        return state.tabs[Scope(workspaceID: workspaceID, tabID: tabID)]?.bulk
    }

    /// A manually folded card changes the rail but not the set of visible rows.
    func summary(for tabID: UUID?, workspaceID: UUID?) -> Summary {
        guard let tabID else { return Summary() }
        let scope = Scope(workspaceID: workspaceID, tabID: tabID)
        if let cached = summaries[scope] { return cached }
        guard let choices = state.tabs[scope] else { return Summary() }
        let summary = Summary(
            blocks: choices.bulk == false || choices.blocks.values.contains(false),
            items: choices.items.contains { !$0.value && $0.key.participatesInExpandAll }
        )
        summaries[scope] = summary
        return summary
    }

    func setAllToolDisclosures(expanded: Bool, workspaceID: UUID?, tabID: UUID?) {
        guard let tabID else { return }
        let scope = Scope(workspaceID: workspaceID, tabID: tabID)
        update { state in
            state.edit(scope) { choices in
                choices.items = choices.items.filter { expanded ? !$0.key.participatesInExpandAll : !$0.key.isTool }
                choices.blocks.removeAll()
                choices.bulk = expanded
            }
        }
    }

    func clearDisclosureChoices(for tabID: UUID, workspaceID: UUID?) {
        let scope = Scope(workspaceID: workspaceID, tabID: tabID)
        guard pendingLoadChanges != nil || state.tabs[scope] != nil else { return }
        update { state in
            state.order.removeAll { $0 == scope }
            state.tabs.removeValue(forKey: scope)
        }
    }

    private func update(_ change: @escaping (inout State) -> Void) {
        pendingLoadChanges?.append(change)
        change(&state)
        summaries.removeAll(keepingCapacity: true)
        revision &+= 1
        needsWrite = true
        scheduleWrite()
    }

    /// One writer, at most one newer snapshot waiting. A late write can never undo a newer choice.
    private func scheduleWrite() {
        guard let persistenceURL, io == nil, needsWrite else { return }
        io = Task(priority: .utility) {
            while needsWrite {
                needsWrite = false
                await Self.write(state, to: persistenceURL)
            }
            io = nil
        }
    }

    func waitForPersistence() async {
        while let io {
            await io.value
        }
    }

    @concurrent
    private nonisolated static func read(from url: URL) async -> State? {
        do {
            try AppProfileLocations.current.validateMetadataFile(url)
            let state = try JSONDecoder().decode(State.self, from: Data(contentsOf: url))
            guard state.version == 1, state.order.count <= 200, state.order.count == state.tabs.count,
                  Set(state.order) == Set(state.tabs.keys) else { return nil }
            return state
        } catch CocoaError.fileReadNoSuchFile {
            return State()
        } catch {
            Logger(subsystem: "com.repoprompt.agents", category: "Transcript").error("Could not read saved transcript disclosures")
            return nil
        }
    }

    @concurrent
    private nonisolated static func write(_ state: State, to url: URL) async {
        do {
            try AppProfileLocations.current.validateMetadataFile(url)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try AppProfileLocations.current.validateMetadataFile(url)
            try JSONEncoder().encode(state).write(to: url, options: .atomic)
        } catch {
            Logger(subsystem: "com.repoprompt.agents", category: "Transcript").error("Could not save transcript disclosures")
        }
    }
}
