import Foundation
import RepoPromptAgentProviderContracts

/// Opaque host-owned routing cleanup handle carried on a Claude controller event listener.
package protocol ClaudeControllerRoutingCleanupToken {}

package typealias ClaudeAttemptEventReservation = (
    listener: ClaudeControllerEventListener,
    subscription: ClaudeAttemptEventSubscription
)

package enum ClaudeAttemptEvent {
    case native(NativeAgentRuntimeEvent)
    case steeringReleased(protectedIDs: Set<UUID>, inputWasAttempted: Bool)
    case settlementRecheck
}

/// One recoverable inbox per attempt. Cancelling its waiter never cancels the controller iterator.
@MainActor
package final class ClaudeAttemptEventSubscription {
    private var events: [ClaudeAttemptEvent] = []
    private var head = 0
    private var waiter: CheckedContinuation<ClaudeAttemptEvent?, Never>?
    package private(set) var isClosed = false
    private var isFinished = false
    private var inputHandoffs = 0
    #if DEBUG
        package var test_onDelivery: ((NativeAgentRuntimeEvent) -> Void)?
    #endif

    package init() {}

    package func append(_ event: ClaudeAttemptEvent) {
        guard !isClosed else { return }
        if let waiter, inputHandoffs == 0 {
            self.waiter = nil
            #if DEBUG
                if case let .native(native) = event { test_onDelivery?(native) }
            #endif
            waiter.resume(returning: event)
        } else {
            events.append(event)
        }
    }

    package func next() async -> ClaudeAttemptEvent? {
        guard !Task.isCancelled, !isClosed else { return nil }
        if inputHandoffs == 0, head < events.count {
            let event = events[head]
            head += 1
            if head >= 256, head >= events.count / 2 {
                events.removeFirst(head)
                head = 0
            }
            #if DEBUG
                if case let .native(native) = event { test_onDelivery?(native) }
            #endif
            return event
        }
        guard !isFinished || inputHandoffs > 0 else { return nil }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { waiter = $0 }
        } onCancel: {
            Task { @MainActor in
                self.waiter?.resume(returning: nil)
                self.waiter = nil
            }
        }
    }

    package var pendingApprovalIDs: [String] {
        events[head...].compactMap { event in
            guard case let .native(.approvalRequest(request)) = event,
                  case let .claudeControl(id) = request.requestID else { return nil }
            return id
        }
    }

    package func cancelPendingApproval(_ id: String) {
        for index in head ..< events.count {
            guard case let .native(.approvalRequest(request)) = events[index],
                  request.requestID == .claudeControl(id) else { continue }
            events[index] = .native(.approvalCancelled(requestID: id))
        }
    }

    package func beginInputHandoff() {
        inputHandoffs += 1
    }

    package func endInputHandoff() {
        inputHandoffs -= 1
        guard inputHandoffs == 0, !isClosed, let waiter else { return }
        self.waiter = nil
        if head < events.count {
            let event = events[head]
            head += 1
            #if DEBUG
                if case let .native(native) = event { test_onDelivery?(native) }
            #endif
            waiter.resume(returning: event)
        } else if isFinished {
            waiter.resume(returning: nil)
        } else {
            self.waiter = waiter
        }
    }

    package func finish() {
        isFinished = true
        guard inputHandoffs == 0 else { return }
        waiter?.resume(returning: nil)
        waiter = nil
    }

    package func attachTransport() {
        guard !isClosed else { return }
        isFinished = false
    }

    package func discardPending() {
        events.removeAll()
        head = 0
    }

    @discardableResult
    package func close() -> [ClaudeAttemptEvent] {
        guard !isClosed else { return [] }
        isClosed = true
        let tail = Array(events[head...])
        events.removeAll()
        head = 0
        waiter?.resume(returning: nil)
        waiter = nil
        return tail
    }
}

/// The only controller-stream iterator. Ownership changes return unread live events here,
/// before terminal publication suspends; idle history is never retained.
@MainActor
package final class ClaudeControllerEventListener {
    /// Original controller registration, copied into a turn's terminal resources before suspension.
    package var routingCleanup: (any ClaudeControllerRoutingCleanupToken)?
    package var adoptionTask: Task<Void, Never>?
    private var task: Task<Void, Never>?
    private var installationID = UUID()
    private var controllerID: ObjectIdentifier?
    private var generation: UInt64?
    package private(set) var subscription: ClaudeAttemptEventSubscription?
    package private(set) var pendingProviderTurnID: UUID? {
        didSet { deferredQueue = nil }
    }

    private var deferredQueue: (installation: UUID, commitID: UUID, instructions: [AgentRunPendingInstruction])?
    private var handoff: [NativeAgentRuntimeEvent] = []
    package private(set) var providerTurnIDs: Set<UUID> = []
    package var runtimeFailure: String?
    package var installationWitness: UUID {
        installationID
    }

    package var onProviderTurn: ((UUID) -> Void)?
    package var onIdleEvent: ((NativeAgentRuntimeEvent) -> Void)?
    package var onStreamEnd: ((UUID) async -> Void)?
    package var onBusyChanged: (() -> Void)?
    private var publishedBusy = false
    private var publishingSubscription: ObjectIdentifier?
    private var publicationWaiters: [CheckedContinuation<Void, Never>] = []
    package var isCurrent: () -> Bool

    package init(isCurrent: @escaping () -> Bool) {
        self.isCurrent = isCurrent
    }

    package var isBusy: Bool {
        pendingProviderTurnID != nil || !providerTurnIDs.isEmpty
    }

    #if DEBUG
        package var test_onDelivery: ((NativeAgentRuntimeEvent) -> Void)?
        package var test_onReceive: ((NativeAgentRuntimeEvent) -> Void)?
        package var test_handoffCount: Int {
            handoff.count
        }
    #endif

    package func hasInstallation(_ id: UUID) -> Bool {
        installationID == id
    }

    /// Only the provider turn waiting on this publication may run ahead of these instructions.
    /// Keep the whole queue in place, including its first draft, until that turn settles.
    package func deferFollowUps(_ instructions: [AgentRunPendingInstruction], after commitID: UUID) -> Bool {
        guard publishingSubscription != nil, subscription == nil, pendingProviderTurnID != nil,
              adoptionTask?.isCancelled == false, runtimeFailure == nil, isCurrent() else { return false }
        deferredQueue = (installationID, commitID, instructions)
        return true
    }

    package func allowsAdoption(over instructions: [AgentRunPendingInstruction], after commitID: UUID?) -> Bool {
        guard let deferredQueue else { return instructions.isEmpty }
        return deferredQueue.installation == installationID && deferredQueue.commitID == commitID
            && deferredQueue.instructions == instructions
    }

    package func awaitTerminalPublication() async {
        guard publishingSubscription != nil else { return }
        await withCheckedContinuation { publicationWaiters.append($0) }
    }

    package func terminalPublished(for inbox: ClaudeAttemptEventSubscription) {
        guard publishingSubscription == ObjectIdentifier(inbox) else { return }
        publishingSubscription = nil
        let waiters = publicationWaiters
        publicationWaiters.removeAll()
        for waiter in waiters {
            waiter.resume()
        }
    }

    package func matches(controller: any NativeAgentRuntimeControlling, handle: NativeAgentRuntimeEventStreamHandle) -> Bool {
        controllerID == ObjectIdentifier(controller) && generation == handle.generation
    }

    package func install(controller: any NativeAgentRuntimeControlling, handle: NativeAgentRuntimeEventStreamHandle) {
        let identity = ObjectIdentifier(controller)
        guard controllerID != identity || generation != handle.generation else { return }
        task?.cancel()
        controllerID = identity
        generation = handle.generation
        subscription?.attachTransport()
        runtimeFailure = nil
        let installation = UUID()
        installationID = installation
        task = Task { [weak self] in
            let coalescedEvents = AgentStreamEventCoalescer.batches(
                of: handle.stream,
                merge: AgentStreamEventCoalescer.mergeNativeClaudeEvent
            )
            for await batch in coalescedEvents {
                guard let self, !Task.isCancelled, installationID == installation else { return }
                guard receiveBatch(batch, expectedInstallation: installation) else { return }
            }
            guard let self, !Task.isCancelled, installationID == installation, isCurrent() else { return }
            await onStreamEnd?(installation)
        }
    }

    package func reserve() -> ClaudeAttemptEventSubscription? {
        guard subscription == nil else { return nil }
        let inbox = ClaudeAttemptEventSubscription()
        #if DEBUG
            inbox.test_onDelivery = { [weak self] event in self?.test_onDelivery?(event) }
        #endif
        subscription = inbox
        if pendingProviderTurnID != nil {
            pendingProviderTurnID = nil
            let events = handoff
            handoff.removeAll()
            for event in events {
                inbox.append(.native(event))
            }
            publishBusyIfChanged()
        }
        return inbox
    }

    package func close(_ inbox: ClaudeAttemptEventSubscription, returningTail: Bool) {
        guard subscription === inbox else {
            inbox.close()
            return
        }
        subscription = nil
        if returningTail, isCurrent() { publishingSubscription = ObjectIdentifier(inbox) }
        let tail = inbox.close()
        if returningTail, isCurrent() {
            for item in tail {
                if case let .native(event) = item { route(event) }
            }
        }
    }

    package func detachTransport() {
        subscription?.discardPending()
        handoff.removeAll()
        pendingProviderTurnID = nil
        providerTurnIDs.removeAll()
        publishBusyIfChanged()
        installationID = UUID()
        task?.cancel()
        task = nil
        controllerID = nil
        generation = nil
    }

    package func retire() {
        adoptionTask?.cancel()
        adoptionTask = nil
        installationID = UUID()
        task?.cancel()
        task = nil
        subscription?.close()
        subscription = nil
        publishingSubscription = nil
        let waiters = publicationWaiters
        publicationWaiters.removeAll()
        for waiter in waiters {
            waiter.resume()
        }
        handoff.removeAll()
        pendingProviderTurnID = nil
        providerTurnIDs.removeAll()
        publishBusyIfChanged()
    }

    package func receive(_ event: NativeAgentRuntimeEvent) {
        guard isCurrent() else { return }
        applyEvent(event)
        publishBusyIfChanged()
    }

    @discardableResult
    package func receiveBatch(
        _ batch: [NativeAgentRuntimeEvent],
        expectedInstallation: UUID? = nil
    ) -> Bool {
        guard !batch.isEmpty else { return true }
        let installation = expectedInstallation ?? installationID
        guard !Task.isCancelled, installationID == installation, isCurrent() else { return false }
        for event in batch {
            // Appending to an attempt inbox is synchronous. Idle callbacks can retire
            // the transport or rebind the session even on the main actor.
            let routedViaSubscription = subscription != nil
            applyEvent(event)
            guard !Task.isCancelled, installationID == installation,
                  routedViaSubscription || isCurrent() else { return false }
        }
        publishBusyIfChanged()
        return true
    }

    private func applyEvent(_ event: NativeAgentRuntimeEvent) {
        #if DEBUG
            test_onReceive?(event)
        #endif
        switch event {
        case let .providerTurnStarted(id): providerTurnIDs.insert(id)
        case let .turnsCompleted(ids, _): providerTurnIDs.subtract(ids)
        case let .turnCompleted(id, _): providerTurnIDs.remove(id)
        default: break
        }
        route(event)
    }

    private func publishBusyIfChanged() {
        guard publishedBusy != isBusy else { return }
        publishedBusy = isBusy
        onBusyChanged?()
    }

    package var pendingApprovalIDs: [String] {
        (subscription?.pendingApprovalIDs ?? []) + handoff.compactMap { event in
            guard case let .approvalRequest(request) = event,
                  case let .claudeControl(id) = request.requestID else { return nil }
            return id
        }
    }

    package func cancelPendingApproval(_ id: String) {
        subscription?.cancelPendingApproval(id)
        for index in handoff.indices {
            guard case let .approvalRequest(request) = handoff[index],
                  request.requestID == .claudeControl(id) else { continue }
            handoff[index] = .approvalCancelled(requestID: id)
        }
    }

    private func route(_ event: NativeAgentRuntimeEvent) {
        if let subscription {
            subscription.append(.native(event))
        } else if pendingProviderTurnID != nil {
            handoff.append(event)
        } else if case let .providerTurnStarted(id) = event {
            pendingProviderTurnID = id
            handoff.append(event)
            onProviderTurn?(id)
        } else {
            onIdleEvent?(event)
        }
    }
}
