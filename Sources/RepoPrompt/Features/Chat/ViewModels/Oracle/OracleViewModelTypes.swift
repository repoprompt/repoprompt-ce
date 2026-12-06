import Combine
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import RepoPromptFileSystem
import RepoPromptHTTPProviders
import RepoPromptInstrumentation
import RepoPromptSettingsCore
import RepoPromptWorkspaceContext
import SwiftUI

#if DEBUG
    private var oracleViewModelDebugLoggingEnabled = false
#endif

func oracleViewModelDebugLog(_ message: @autoclosure () -> String) {
    #if DEBUG
        guard oracleViewModelDebugLoggingEnabled else { return }
        print("[OracleViewModel] \(message())")
    #endif
}

/// MessageReaper - Gradually releases messages to prevent UI stalls
@MainActor
protocol MessageReaperTimerFactory {
    func makeRepeatingTimer(
        interval: TimeInterval,
        block: @escaping (Timer) -> Void
    ) -> Timer
}

private struct DefaultMessageReaperTimerFactory: MessageReaperTimerFactory {
    func makeRepeatingTimer(
        interval: TimeInterval,
        block: @escaping (Timer) -> Void
    ) -> Timer {
        Timer.scheduledTimer(withTimeInterval: interval, repeats: true, block: block)
    }
}

@MainActor
private final class MessageReaperState {
    private var bins: [[AIChatMessage]] = []
    private var timer: Timer?
    private var timerChunkSize = 0
    private let timerFactory: any MessageReaperTimerFactory

    /// Minimum tick interval to prevent busy-loop when interval=0.0 is passed
    private static let minTickInterval: TimeInterval = 1.0 / 60.0 // ~16ms

    init(timerFactory: any MessageReaperTimerFactory) {
        self.timerFactory = timerFactory
    }

    deinit {
        timer?.invalidate()
    }

    func drain(
        _ source: inout [AIChatMessage],
        chunkSize: Int = 64,
        interval: TimeInterval = 0.0
    ) {
        guard !source.isEmpty else { return }
        var old = [AIChatMessage]()
        swap(&old, &source) // O(1) – UI becomes responsive immediately
        bins.append(old)
        startTimerIfNeeded(chunkSize: chunkSize, interval: interval)
    }

    private func startTimerIfNeeded(chunkSize: Int, interval: TimeInterval) {
        guard timer == nil else { return }
        timerChunkSize = max(1, chunkSize)
        // Sanitize interval and enforce minimum to prevent busy-loop
        let sanitized = interval.isFinite ? interval : 0
        let tickInterval = max(Self.minTickInterval, max(0.0, sanitized))
        let newTimer = timerFactory.makeRepeatingTimer(interval: tickInterval) { [state = self] timer in
            MainActor.assumeIsolated {
                state.handleDrainTimer(timer)
            }
        }
        newTimer.tolerance = tickInterval * 0.2 // Reduce energy churn
        timer = newTimer
    }

    private func handleDrainTimer(_ timer: Timer) {
        guard !bins.isEmpty else {
            timer.invalidate()
            self.timer = nil
            return
        }

        var bucket = bins.removeLast()
        let n = min(timerChunkSize, bucket.count)

        // Proactively shrink heavy fields before deallocation
        for i in 0 ..< n {
            var message = bucket[i]
            message.makeLightweight()
            bucket[i] = message
        }

        // Keep deallocation bounded to a small slice per tick
        autoreleasepool {
            bucket.removeFirst(n)
        }

        if !bucket.isEmpty {
            bins.append(bucket)
        } else if bins.isEmpty {
            timer.invalidate()
            self.timer = nil
        }
    }
}

@MainActor
final class MessageReaper {
    private let state: MessageReaperState

    convenience init() {
        self.init(timerFactory: DefaultMessageReaperTimerFactory())
    }

    init(timerFactory: any MessageReaperTimerFactory) {
        state = MessageReaperState(timerFactory: timerFactory)
    }

    func drain(
        _ source: inout [AIChatMessage],
        chunkSize: Int = 64,
        interval: TimeInterval = 0.0
    ) {
        state.drain(&source, chunkSize: chunkSize, interval: interval)
    }
}

/// High-level modes a chat turn can operate in.
enum ChatMode: String, Codable {
    case chat
    case plan
    case review

    init(from decoder: Decoder) throws {
        let rawValue = try decoder.singleValueContainer().decode(String.self)
        switch rawValue {
        case "plan": self = .plan
        case "review": self = .review
        case "chat", "edit": self = .chat
        default: self = .chat
        }
    }

    /// Human-readable description for logging / UI.
    var description: String {
        switch self {
        case .chat: "Standard conversation mode"
        case .plan: "High-level planning (read-only)"
        case .review: "Code review mode (diff-focused, no edits)"
        }
    }
}

/// Stores ephemeral message state that shouldn't be cleared when the messages array is cleared
@MainActor
class EphemeralMessageState {
    /// Maps message IDs to their reasoning content
    private var reasoningContentMap: [UUID: String] = [:]

    /// Get reasoning content for a message with guard for nil UUID
    func reasoningContent(for messageId: UUID?) -> String {
        guard let id = messageId else {
            #if DEBUG
                print("Warning: Attempted to access reasoning content with nil messageId")
            #endif
            return ""
        }
        return reasoningContentMap[id] ?? ""
    }

    /// Set reasoning content for a message with guards for nil UUID and content
    func setReasoningContent(_ content: String?, for messageId: UUID?) {
        guard let id = messageId else {
            #if DEBUG
                print("Warning: Attempted to set reasoning content with nil messageId")
            #endif
            return
        }

        // If content is nil, treat it as removing the content
        if content == nil {
            reasoningContentMap.removeValue(forKey: id)
            return
        }

        reasoningContentMap[id] = ReasoningTextFormatter.normalize(content!)
    }

    /// Append to existing reasoning content with guards
    func appendReasoningContent(_ delta: String?, for messageId: UUID?) {
        guard let id = messageId else {
            #if DEBUG
                print("Warning: Attempted to append reasoning content with nil messageId")
            #endif
            return
        }

        // Don't append nil or empty strings
        guard let delta, !delta.isEmpty else {
            return
        }

        let updated = reasoningContentMap[id, default: ""] + delta
        reasoningContentMap[id] = ReasoningTextFormatter.normalize(updated)
    }

    /// Clear all ephemeral state (optional, for memory management)
    func clearAll() {
        reasoningContentMap.removeAll()
    }

    /// Clear state for a specific message with guard for nil UUID
    func clear(for messageId: UUID?) {
        guard let id = messageId else {
            #if DEBUG
                print("Warning: Attempted to clear reasoning content with nil messageId")
            #endif
            return
        }
        reasoningContentMap.removeValue(forKey: id)
    }

    /// Utility method to check if content exists for a message
    func hasContent(for messageId: UUID?) -> Bool {
        guard let id = messageId else { return false }
        return reasoningContentMap[id] != nil
    }
}

// MARK: - Message Finalisation Hub

struct OracleMessageLifecycleActivityEvent: Equatable {
    enum Kind: String {
        case streamActivity = "stream_activity"
        case streamInactivityWatchdogFired = "stream_inactivity_watchdog_fired"
        case finalizationWatchdogArmed = "finalization_watchdog_armed"
        case finalizationWatchdogFired = "finalization_watchdog_fired"
        case finalizationWatchdogCancelled = "finalization_watchdog_cancelled"
        case providerStopObserved = "provider_stop_observed"
        case finalizationStarted = "finalization_started"
        case finalizationCompleted = "finalization_completed"
        case streamCancelled = "stream_cancelled"
        case streamFailed = "stream_failed"
    }

    let kind: Kind

    var resetsInactivityTimeout: Bool {
        switch kind {
        case .streamActivity,
             .streamInactivityWatchdogFired,
             .providerStopObserved,
             .finalizationStarted,
             .finalizationCompleted,
             .streamCancelled,
             .streamFailed:
            true
        case .finalizationWatchdogArmed,
             .finalizationWatchdogFired,
             .finalizationWatchdogCancelled:
            false
        }
    }

    var entersFinalization: Bool {
        switch kind {
        case .streamInactivityWatchdogFired,
             .providerStopObserved,
             .finalizationStarted,
             .finalizationCompleted,
             .streamCancelled,
             .streamFailed:
            true
        case .streamActivity,
             .finalizationWatchdogArmed,
             .finalizationWatchdogFired,
             .finalizationWatchdogCancelled:
            false
        }
    }

    var message: String {
        switch kind {
        case .streamActivity:
            "Oracle stream activity observed"
        case .streamInactivityWatchdogFired:
            "Oracle stream inactivity watchdog fired"
        case .finalizationWatchdogArmed:
            "Oracle finalization watchdog armed"
        case .finalizationWatchdogFired:
            "Oracle finalization watchdog fired"
        case .finalizationWatchdogCancelled:
            "Oracle finalization watchdog cancelled"
        case .providerStopObserved:
            "Oracle provider stop observed"
        case .finalizationStarted:
            "Oracle message finalization started"
        case .finalizationCompleted:
            "Oracle message finalization completed"
        case .streamCancelled:
            "Oracle stream cancellation entered finalization"
        case .streamFailed:
            "Oracle stream failure entered finalization"
        }
    }
}

actor MessageFinalisationHub {
    private struct WaiterKey: Hashable {
        let messageID: UUID
        let waiterID: UUID
    }

    private var waiters: [UUID: [UUID: CheckedContinuation<Void, Never>]] = [:]
    private var cancelledWaiters: Set<WaiterKey> = []
    private var completedOutcomes: [UUID: OracleMessageFinalizationOutcome] = [:]
    private var completedContents: [UUID: String] = [:]

    func register(
        _ id: UUID,
        waiterID: UUID,
        cont: CheckedContinuation<Void, Never>
    ) {
        let key = WaiterKey(messageID: id, waiterID: waiterID)
        if completedOutcomes[id] != nil || cancelledWaiters.remove(key) != nil {
            cont.resume()
            return
        }
        waiters[id, default: [:]][waiterID] = cont
    }

    func fulfil(
        _ id: UUID,
        outcome: OracleMessageFinalizationOutcome,
        finalizedContent: String? = nil
    ) {
        if completedOutcomes[id] == nil {
            completedOutcomes[id] = outcome
            if let finalizedContent {
                completedContents[id] = finalizedContent
            }
        }
        cancelledWaiters = Set(cancelledWaiters.filter { $0.messageID != id })
        guard let list = waiters.removeValue(forKey: id) else { return }
        for continuation in list.values {
            continuation.resume()
        }
    }

    /// Cancels only the requesting task's waiter. Message completion remains authoritative
    /// for every other current or future waiter.
    func cancel(_ id: UUID, waiterID: UUID) {
        guard completedOutcomes[id] == nil else { return }
        if let continuation = waiters[id]?.removeValue(forKey: waiterID) {
            if waiters[id]?.isEmpty == true {
                waiters.removeValue(forKey: id)
            }
            continuation.resume()
        } else {
            cancelledWaiters.insert(WaiterKey(messageID: id, waiterID: waiterID))
        }
    }

    func isCompleted(_ id: UUID) -> Bool {
        completedOutcomes[id] != nil
    }

    func outcome(for id: UUID) -> OracleMessageFinalizationOutcome? {
        completedOutcomes[id]
    }

    func finalizedContent(for id: UUID) -> String? {
        completedContents[id]
    }

    /// Clean up any orphaned waiters (safety mechanism)
    func cleanup() {
        let allWaiters = waiters.values.flatMap(\.values)
        waiters.removeAll()
        cancelledWaiters.removeAll()
        for continuation in allWaiters {
            continuation.resume()
        }
    }
}

struct SessionRunState {
    var pendingAttachmentPreparationID: UUID?
    var activeQueryId: UUID?
    var activeStreamId: ChatStreamID?
    var isStreaming: Bool {
        activeQueryId != nil && activeStreamId != nil
    }
}

enum ChatSessionScope: String, CaseIterable, Identifiable {
    case activeTabOnly
    case all
    case unassigned

    var id: String {
        rawValue
    }

    var label: String {
        switch self {
        case .activeTabOnly:
            "This Tab"
        case .all:
            "All"
        case .unassigned:
            "Unassigned"
        }
    }
}
