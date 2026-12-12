import CryptoKit
import Foundation
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime
import RepoPromptShared

@MainActor
final class AgentsMapDirectSendService {
    typealias Wire = AgentsMapDirectSend

    private static let capacity = 512
    private static let ttl: Duration = .seconds(15 * 60)

    private enum Channel: String { case agentsMap, externalClient }

    private struct Entry {
        let channel: Channel
        let target: Wire.Target
        let digest: SHA256.Digest
        let reservation: UUID
        var settlement: Settlement
        var waiter: CheckedContinuation<Wire.Response, Never>?
    }

    private enum Settlement {
        case inFlight(Task<Void, Never>)
        case terminal(Wire.Response, expires: ContinuousClock.Instant)
    }

    let epoch: UUID
    private let now: () -> ContinuousClock.Instant
    private let resolve: @MainActor (Wire.Lookup, UUID) -> Wire.Response
    private let submit: @MainActor (UUID, Wire.Target, String, AgentExternalInputMetadata) async -> Wire.Response
    /// There is exactly one admitted namespace: the local app/user integration principal.
    private var entries: [UUID: Entry] = [:]

    init(
        epoch: UUID = UUID(), now: @escaping () -> ContinuousClock.Instant = { .now },
        resolve: @escaping @MainActor (Wire.Lookup, UUID) -> Wire.Response,
        submit: @escaping @MainActor (UUID, Wire.Target, String, AgentExternalInputMetadata) async -> Wire.Response
    ) {
        self.epoch = epoch
        self.now = now
        self.resolve = resolve
        self.submit = submit
    }

    func handle(_ request: Wire.Request) async -> Wire.Response {
        await handle(request, channel: .agentsMap, metadata: .init(origin: .agentsMap, clientLabel: "Agents Map"))
    }

    func handleExternalClient(_ request: ExternalClientSend.Request) async -> Wire.Response {
        let metadata: AgentExternalInputMetadata = if case let .submit(_, _, _, label, context) = request {
            .init(origin: .externalClient, clientLabel: label, context: context)
        } else {
            .init(origin: .externalClient)
        }
        return await handle(request.legacyIdentity, channel: .externalClient, metadata: metadata)
    }

    private func handle(_ request: Wire.Request, channel: Channel, metadata: AgentExternalInputMetadata) async -> Wire.Response {
        switch request {
        case let .resolve(lookup):
            return resolve(lookup, epoch)
        case let .receipt(id, appEpoch):
            guard appEpoch == epoch else {
                return Self.refusal(request, status: .error, code: .epochMismatch, unknown: true)
            }
            guard let entry = retainedEntry(id), entry.channel == channel else {
                return Self.refusal(request, status: .error, code: .receiptUnavailable, unknown: true)
            }
            return replay(entry, request: request)
        case let .submit(id, target, text):
            guard target.appEpoch == epoch else {
                return Self.refusal(request, status: .closedOrMissing, code: .epochMismatch)
            }
            let digest = Self.digest(channel: channel, target: target, text: text, metadata: metadata)
            if let entry = retainedEntry(id) {
                guard entry.channel == channel, entry.target == target, entry.digest == digest else {
                    return Self.refusal(request, status: .error, code: .keyConflict)
                }
                return replay(entry, request: request)
            }
            let instant = now()
            entries = entries.filter { _, entry in
                if case let .terminal(_, expiry) = entry.settlement {
                    return instant < expiry
                }
                return true
            }
            guard entries.count < Self.capacity else {
                return Self.refusal(request, status: .busy, code: .ledgerFull)
            }

            // The app owns this task, not the connection awaiting a reply. No suspension
            // occurs between reserving the key and installing the sole submission task.
            let reservation = UUID()
            let task = Task { @MainActor in
                let reply = await submit(id, target, text, metadata)
                let waiter = entries[id]?.waiter
                entries[id]?.waiter = nil
                entries[id]?.settlement = .terminal(reply, expires: now().advanced(by: Self.ttl))
                waiter?.resume(returning: reply)
            }
            entries[id] = Entry(channel: channel, target: target, digest: digest, reservation: reservation, settlement: .inFlight(task))
            let pending = Self.refusal(request, status: .error, code: .inProgress, unknown: true)
            return await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    if Task.isCancelled {
                        continuation.resume(returning: pending)
                    } else if case let .terminal(reply, _) = entries[id]?.settlement {
                        continuation.resume(returning: reply)
                    } else {
                        entries[id]?.waiter = continuation
                    }
                }
            } onCancel: {
                Task { @MainActor in
                    guard self.entries[id]?.reservation == reservation else { return }
                    let waiter = self.entries[id]?.waiter
                    self.entries[id]?.waiter = nil
                    waiter?.resume(returning: pending)
                }
            }
        }
    }

    private static func digest(channel: Channel, target: Wire.Target, text: String, metadata: AgentExternalInputMetadata) -> SHA256.Digest {
        var hasher = SHA256()
        // Length-prefix exact UTF-8 values; distinguish absent optional fields from present values.
        for field in [
            channel.rawValue,
            "1",
            String(target.windowID),
            target.workspaceID.uuidString,
            target.tabID.uuidString,
            target.sessionID.uuidString,
            target.appEpoch.uuidString,
            target.persistentBindingGeneration.uuidString,
            target.bindingTransitionGeneration,
            text,
            metadata.clientLabel,
            metadata.context
        ] as [String?] {
            if let field {
                hasher.update(data: Data("\(field.utf8.count):".utf8))
                hasher.update(data: Data(field.utf8))
            } else {
                hasher.update(data: Data("-:".utf8))
            }
        }
        return hasher.finalize()
    }

    private func retainedEntry(_ id: UUID) -> Entry? {
        guard let entry = entries[id] else { return nil }
        if case let .terminal(_, expiry) = entry.settlement, now() >= expiry {
            return nil
        }
        return entry
    }

    private func replay(_ entry: Entry, request: Wire.Request) -> Wire.Response {
        switch entry.settlement {
        case .inFlight: Self.refusal(request, status: .error, code: .inProgress, unknown: true)
        case let .terminal(reply, _): reply
        }
    }

    nonisolated static func refusal(
        _ request: Wire.Request, status: Wire.Status, code: Wire.Reason.Code, unknown: Bool = false
    ) -> Wire.Response {
        let id: UUID
        switch request {
        case .resolve:
            return .resolve(status: status, target: nil, reason: .init(code, acceptanceUnknown: unknown))
        case let .receipt(requestID, _), let .submit(requestID, _, _):
            id = requestID
        }
        return .receipt(
            id: id, status: status, accepted: false, persisted: false, dispatched: false,
            transcriptItemID: nil, target: nil, reason: .init(code, acceptanceUnknown: unknown)
        )
    }
}
