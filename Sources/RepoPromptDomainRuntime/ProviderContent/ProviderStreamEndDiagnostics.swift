import Foundation

/// Count-only facts about a provider stream that ended without a completion marker.
/// Providers attach these instead of inventing an outcome, so a strict lane can say how
/// the stream ended while still failing closed.
///
/// Never stores payload text, prompt text, credentials, or headers.
public struct ProviderStreamEndDiagnostics: Sendable, Equatable {
    /// Seconds from sending the request to the end of the stream.
    public let elapsedSeconds: Int
    public let byteCount: Int
    /// All lines, including blank SSE event separators.
    public let lineCount: Int
    /// `data:` lines other than `[DONE]`.
    public let dataEventCount: Int
    /// Data events decoded as stream chunks.
    public let decodedEventCount: Int
    /// Decoded chunks that carried no semantic payload (transport keep-alives).
    public let keepaliveEventCount: Int
    /// Data events that could not be decoded as stream chunks.
    public let undecodableEventCount: Int
    /// SSE comment lines (`:` prefix), which proxies commonly send as keep-alives.
    public let commentLineCount: Int
    /// Non-blank lines that are neither comments nor SSE fields, such as a JSON body.
    public let unrecognizedLineCount: Int
    public let sawFinishReason: Bool
    public let sawDoneMarker: Bool
    /// Whether any content or reasoning text was ever received.
    public let receivedContent: Bool
    /// Seconds between the last content/reasoning delta and the end of the stream.
    public let secondsSinceLastContent: Int?

    public init(
        elapsedSeconds: Int,
        byteCount: Int,
        lineCount: Int,
        dataEventCount: Int,
        decodedEventCount: Int,
        keepaliveEventCount: Int,
        undecodableEventCount: Int,
        commentLineCount: Int,
        unrecognizedLineCount: Int,
        sawFinishReason: Bool,
        sawDoneMarker: Bool,
        receivedContent: Bool,
        secondsSinceLastContent: Int?
    ) {
        self.elapsedSeconds = elapsedSeconds
        self.byteCount = byteCount
        self.lineCount = lineCount
        self.dataEventCount = dataEventCount
        self.decodedEventCount = decodedEventCount
        self.keepaliveEventCount = keepaliveEventCount
        self.undecodableEventCount = undecodableEventCount
        self.commentLineCount = commentLineCount
        self.unrecognizedLineCount = unrecognizedLineCount
        self.sawFinishReason = sawFinishReason
        self.sawDoneMarker = sawDoneMarker
        self.receivedContent = receivedContent
        self.secondsSinceLastContent = secondsSinceLastContent
    }

    /// True only when every received event was keep-alive traffic: SSE comments and
    /// data events that decoded to empty deltas. Any unrecognized line, undecodable
    /// payload, or semantic chunk (role, usage, tool data) rules it out.
    public var receivedOnlyKeepalives: Bool {
        !receivedContent
            && unrecognizedLineCount == 0
            && undecodableEventCount == 0
            && decodedEventCount == dataEventCount
            && keepaliveEventCount == decodedEventCount
            && (dataEventCount > 0 || commentLineCount > 0)
    }

    /// A short, user-facing description, e.g. "received only keep-alive events for
    /// 1210 s; no content, no finish reason; 41912 bytes in 361 lines (…)".
    public var summary: String {
        let progress = if receivedContent {
            "last content \(secondsSinceLastContent ?? 0) s before the stream ended after \(elapsedSeconds) s"
        } else if byteCount == 0 {
            "received no data for \(elapsedSeconds) s; no content"
        } else if dataEventCount == 0, unrecognizedLineCount > 0 {
            "received no SSE events for \(elapsedSeconds) s, only \(unrecognizedLineCount) non-SSE lines; no content"
        } else if dataEventCount == 0, commentLineCount == 0 {
            "received no SSE data events for \(elapsedSeconds) s; no content"
        } else if receivedOnlyKeepalives {
            "received only keep-alive events for \(elapsedSeconds) s; no content"
        } else {
            "received no content in \(elapsedSeconds) s"
        }
        var terminal = sawFinishReason ? "finish reason received" : "no finish reason"
        if sawDoneMarker { terminal += ", [DONE] received" }
        let counts = "\(byteCount) bytes in \(lineCount) lines (\(dataEventCount) data events: "
            + "\(keepaliveEventCount) keep-alive, \(undecodableEventCount) undecodable; "
            + "\(commentLineCount) comment lines, \(unrecognizedLineCount) non-SSE lines)"
        return "\(progress), \(terminal); \(counts)"
    }
}

/// Accumulates `ProviderStreamEndDiagnostics` while a provider parses an SSE body.
package struct ProviderStreamEndDiagnosticsRecorder {
    private let startedAt: ContinuousClock.Instant
    private var lastContentAt: ContinuousClock.Instant?
    private var lineCount = 0
    private var dataEventCount = 0
    private var decodedEventCount = 0
    private var keepaliveEventCount = 0
    private var undecodableEventCount = 0
    private var commentLineCount = 0
    private var unrecognizedLineCount = 0
    private var sawFinishReason = false
    private var sawDoneMarker = false

    package init(startedAt: ContinuousClock.Instant = .now) {
        self.startedAt = startedAt
    }

    /// Classifies every received line. `isSSEField` reports whether the line is a field
    /// the parser recognizes (`data:`, `event:`, …).
    package mutating func noteLine(_ line: String, isSSEField: Bool) {
        lineCount += 1
        if line.isEmpty || isSSEField { return }
        if line.hasPrefix(":") {
            commentLineCount += 1
        } else {
            unrecognizedLineCount += 1
        }
    }

    package mutating func noteDataEvent() {
        dataEventCount += 1
    }

    package mutating func noteDecodedEvent(isKeepalive: Bool) {
        decodedEventCount += 1
        if isKeepalive { keepaliveEventCount += 1 }
    }

    package mutating func noteUndecodableEvent() {
        undecodableEventCount += 1
    }

    package mutating func noteContent(at now: ContinuousClock.Instant = .now) {
        lastContentAt = now
    }

    package mutating func noteFinishReason() {
        sawFinishReason = true
    }

    package mutating func noteDoneMarker() {
        sawDoneMarker = true
    }

    package func diagnostics(
        byteCount: Int,
        endedAt: ContinuousClock.Instant = .now
    ) -> ProviderStreamEndDiagnostics {
        ProviderStreamEndDiagnostics(
            elapsedSeconds: Self.wholeSeconds(endedAt - startedAt),
            byteCount: byteCount,
            lineCount: lineCount,
            dataEventCount: dataEventCount,
            decodedEventCount: decodedEventCount,
            keepaliveEventCount: keepaliveEventCount,
            undecodableEventCount: undecodableEventCount,
            commentLineCount: commentLineCount,
            unrecognizedLineCount: unrecognizedLineCount,
            sawFinishReason: sawFinishReason,
            sawDoneMarker: sawDoneMarker,
            receivedContent: lastContentAt != nil,
            secondsSinceLastContent: lastContentAt.map { Self.wholeSeconds(endedAt - $0) }
        )
    }

    private static func wholeSeconds(_ duration: Duration) -> Int {
        max(0, Int(duration.components.seconds))
    }
}
