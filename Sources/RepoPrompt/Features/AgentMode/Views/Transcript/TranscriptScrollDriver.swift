import SwiftUI

// MARK: - Scroll Driver Seam

/// Placement used when scrolling a transcript block into view.
enum TranscriptScrollBlockPlacement: Equatable {
    case top
    case center

    var unitPoint: UnitPoint {
        switch self {
        case .top:
            .top
        case .center:
            .center
        }
    }
}

/// Everything the transcript scroll container must be able to do on behalf of the
/// scroll engine. All programmatic transcript scrolling funnels through a driver, so
/// alternative containers (for example a virtualized `NSTableView`) can replace the
/// SwiftUI `ScrollViewProxy` implementation without touching engine policy.
@MainActor
protocol TranscriptScrollDriver {
    /// Scrolls so the live bottom of the transcript is visible.
    func scrollToBottom(animated: Bool)

    /// Scrolls so the block with `blockID` is placed at `placement` in the viewport.
    /// No-ops when the container does not currently host that block.
    func scrollToBlock(id blockID: String, placement: TranscriptScrollBlockPlacement, animated: Bool)
}

/// Reports a scroll container sends back to the scroll engine. The SwiftUI container
/// derives these from `onScrollGeometryChange` / `onScrollPhaseChange`; other
/// containers produce the same events from their native scroll notifications.
enum TranscriptScrollDriverEvent: Equatable {
    /// Scroll geometry changed (offset, content size or viewport size).
    case metricsChanged(AgentTranscriptScrollMetrics)
    /// The user/system scroll phase changed. `metrics` is the geometry at the
    /// moment of the transition.
    case phaseChanged(AgentTranscriptUserScrollPhase, metrics: AgentTranscriptScrollMetrics)
}

struct TranscriptBottomRevealRevisionFence {
    let revision: Int
    let allowsRevisionMismatch: Bool

    func permits(_ currentRevision: Int) -> Bool {
        allowsRevisionMismatch || revision == currentRevision
    }
}

/// One admitted request. The pane owns the tasks and applies the resulting scroll action.
struct TranscriptBottomReveal<Scope: Equatable, EntryID: Equatable> {
    static var revealDelay: Duration {
        .milliseconds(24)
    }

    static var deadline: Duration {
        .milliseconds(300)
    }

    enum Event {
        case reveal(UUID)
        case deadline(UUID)
        case row(TranscriptBottomRevealFrame, viewport: CGSize)
        case tail(TranscriptBottomRevealFrame)
    }

    /// A lazy stack can report a visible row during its estimated layout, then
    /// move it offscreen before settling. For restores, hold that witness until
    /// the existing reveal task fires. Never extend the request deadline.
    struct RevealLayout {
        private var readyID: UUID?
        private var earlyRow: TranscriptBottomRevealFrame?
        private var earlyTail: TranscriptBottomRevealFrame?
        private var movedWitnessID: UUID?
        private var placedWitnessID: UUID?

        mutating func willMoveToRow(witnessID: UUID) {
            movedWitnessID = witnessID
        }

        enum Landing: Equatable {
            case place, wait, finish, finishInPlace, correct
        }

        /// A visible row is an invitation to scroll, not evidence that the
        /// bottom stayed put. Keep the original deadline (and cancellation)
        /// through lazy height corrections. Place at most once per witness
        /// before that deadline. An ordinary jump needs the same protection
        /// only if a preliminary row scroll can displace the footer.
        mutating func landing(for event: Event, witnessID: UUID, measuredAtBottom: Bool, restoring: Bool) -> Landing {
            guard restoring || movedWitnessID == witnessID else { return .finish }
            if case .deadline = event {
                guard placedWitnessID == witnessID else { return .finish }
                if measuredAtBottom { return .finishInPlace }
                return restoring ? .finish : .correct
            }
            guard placedWitnessID != witnessID else { return .wait }
            placedWitnessID = witnessID
            return .place
        }

        mutating func resolve(_ action: Action, for event: Event, revision: Int) -> Action {
            switch (action, event) {
            case let (.finish, .row(frame, _)):
                if readyID == frame.requestID { return .finish }
                earlyRow = frame
                return .ignore
            case let (.finish, .tail(frame)):
                if readyID == frame.requestID { return .finish }
                earlyTail = frame
                return .ignore
            case let (.ignore, .row(frame, _)):
                if earlyRow?.requestID == frame.requestID, frame.presentationRevision == revision {
                    earlyRow = nil
                }
                return .ignore
            case let (.ignore, .tail(frame)):
                if earlyTail?.requestID == frame.requestID, frame.presentationRevision == revision {
                    earlyTail = nil
                }
                return .ignore
            case let (.reveal, .reveal(id)):
                readyID = id
                let witnessed = [earlyRow, earlyTail].contains {
                    $0?.requestID == id && $0?.presentationRevision == revision
                }
                return witnessed ? .finish : .reveal
            default:
                return action
            }
        }
    }

    enum Action: Equatable {
        case ignore, cancel, reveal, finish
    }

    let id: UUID
    private(set) var witnessID = UUID()
    let scope: Scope
    private(set) var entryID: EntryID
    let revisionFence: TranscriptBottomRevealRevisionFence

    init(id: UUID = UUID(), scope: Scope, entryID: EntryID, revisionFence: TranscriptBottomRevealRevisionFence) {
        self.id = id
        self.scope = scope
        self.entryID = entryID
        self.revisionFence = revisionFence
    }

    mutating func retarget(scope: Scope, entryID: EntryID?) -> Bool {
        guard self.scope == scope, revisionFence.allowsRevisionMismatch, let entryID else { return false }
        if self.entryID != entryID {
            self.entryID = entryID
            witnessID = UUID()
        }
        return true
    }

    func action(for event: Event, scope: Scope, entryID: EntryID?, revision: Int, canScroll: Bool) -> Action {
        switch event {
        case let .deadline(id):
            guard self.id == id else { return .ignore }
        // Layout may not run in a hidden or busy window. Preserve the original landing
        // when the request still owns the pane, even without a last-row witness.
        case let .reveal(id):
            guard witnessID == id, self.entryID == entryID, self.scope == scope, canScroll else { return .ignore }
        case let .row(frame, viewport):
            guard frame.isVisible(in: viewport), accepts(frame, entryID: entryID, revision: revision) else { return .ignore }
        case let .tail(frame):
            guard frame.frame.minY <= 0, accepts(frame, entryID: entryID, revision: revision) else { return .ignore }
        }
        guard self.scope == scope, canScroll, revisionFence.permits(revision) else { return .cancel }
        if case .reveal = event { return .reveal }
        return .finish
    }

    private func accepts(_ frame: TranscriptBottomRevealFrame, entryID: EntryID?, revision: Int) -> Bool {
        frame.requestID == witnessID && frame.presentationRevision == revision && self.entryID == entryID
    }
}

struct TranscriptBottomRevealFrame: Equatable {
    let requestID: UUID
    let presentationRevision: Int
    let frame: CGRect

    func isVisible(in viewport: CGSize) -> Bool {
        frame.height > 0 && !frame.intersection(CGRect(origin: .zero, size: viewport)).isEmpty
    }
}

enum TranscriptBottomRevealFrameKey: PreferenceKey {
    static let coordinateSpace = "agentTranscript.bottomRevealViewport"
    static var defaultValue: TranscriptBottomRevealFrame? {
        nil
    }

    static func reduce(value: inout TranscriptBottomRevealFrame?, nextValue: () -> TranscriptBottomRevealFrame?) {
        value = nextValue() ?? value
    }
}

struct TranscriptBottomRevealWitness: ViewModifier {
    let requestID: UUID?
    var presentationRevision = 0
    var onWitness: ((TranscriptBottomRevealFrame) -> Void)?

    func body(content: Content) -> some View {
        content.background {
            if let requestID {
                GeometryReader { geometry in
                    let frame = TranscriptBottomRevealFrame(
                        requestID: requestID,
                        presentationRevision: presentationRevision,
                        frame: geometry.frame(in: .named(TranscriptBottomRevealFrameKey.coordinateSpace))
                    )
                    if let onWitness {
                        Color.clear
                            .onAppear { onWitness(frame) }
                            .onChange(of: frame) { _, updated in onWitness(updated) }
                    } else {
                        Color.clear.preference(
                            key: TranscriptBottomRevealFrameKey.self,
                            value: frame
                        )
                    }
                }
            }
        }
    }
}

// MARK: - SwiftUI ScrollViewProxy Driver

/// `TranscriptScrollDriver` backed by a SwiftUI `ScrollViewProxy`. Scroll targets are
/// the `.id(_:)` values applied to transcript block rows plus the bottom sentinel.
struct SwiftUITranscriptScrollDriver: TranscriptScrollDriver {
    /// `.id(_:)` of the zero-height view placed after the last transcript row.
    static let bottomTargetID = "bottomTarget"

    let proxy: ScrollViewProxy

    func scrollToBottom(animated: Bool) {
        perform(animated: animated) {
            proxy.scrollTo(Self.bottomTargetID, anchor: .bottom)
        }
    }

    func revealBottomEntry(id: AnyHashable, animated: Bool = false) {
        perform(animated: animated) {
            proxy.scrollTo(id, anchor: .bottom)
        }
    }

    func scrollToBlock(id blockID: String, placement: TranscriptScrollBlockPlacement, animated: Bool) {
        perform(animated: animated) {
            proxy.scrollTo(blockID, anchor: placement.unitPoint)
        }
    }

    private func perform(animated: Bool, _ scroll: () -> Void) {
        if animated {
            withAnimation(.easeOut(duration: 0.2)) {
                scroll()
            }
        } else {
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                scroll()
            }
        }
    }
}
