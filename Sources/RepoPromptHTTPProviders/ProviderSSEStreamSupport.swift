import Foundation
import RepoPromptAIContracts
import SwiftOpenAI

/// An error an OpenAI-compatible endpoint (or a proxy in front of it) reported inside
/// an HTTP 200 SSE body, after the response headers were already sent.
///
/// Recognized shapes:
/// - a `data:` payload whose top-level `error` is a string, object, or number;
/// - any `data:` payload that follows an `event: error` line in the same SSE event
///   (an object with `message`/`detail`, a JSON string, or plain text).
///
/// `null`, `false`, `0`, and empty `error` values mean "no error", because some
/// endpoints include such fields in ordinary chunks.
///
/// Only allowlisted fields reach `detail` (`message`/`detail`, `type`, `code`, `param`
/// as strings or numbers, each sanitized and length-capped). Other fields, nested
/// objects, and arrays are never echoed: an upstream error object can carry copies of
/// the prompt or request headers.
struct ProviderInBandStreamError: Equatable {
    static let unrecognizedMessage = "The upstream sent an unrecognized error payload."
    static let missingMessage = "The upstream reported an error without a message."
    private static let messageLimit = 300
    private static let fieldLimit = 64

    let message: String
    let type: String?
    let code: String?
    let param: String?
    /// An HTTP-like status carried by a numeric `code` or `status`; classification only.
    let httpStatus: Int?
    /// A textual `status` (for example `UNAVAILABLE`); classification only.
    let statusText: String?

    /// "message. Type: t. Code: c. Param: p", the format `CustomOpenAIProvider` already
    /// uses for HTTP error bodies. Built only from sanitized allowlisted fields.
    var detail: String {
        var parts = [message]
        if let type { parts.append("Type: \(type)") }
        if let code { parts.append("Code: \(code)") }
        if let param { parts.append("Param: \(param)") }
        return parts.joined(separator: ". ")
    }

    /// Whether replaying the request could plausibly succeed: an explicit 408/429/5xx
    /// status, or an overloaded/rate-limit/server/timeout/unavailable type. Permanent
    /// markers (authentication, invalid request, permission, quota, billing, not found)
    /// and unknown shapes are not transient, so they never repeat billable work.
    var isTransient: Bool {
        let markers = [type, code, statusText].compactMap { $0?.lowercased() }
        let permanent = ["auth", "invalid", "permission", "forbidden", "quota", "billing", "insufficient", "not_found", "notfound", "unsupported", "policy"]
        if markers.contains(where: { marker in permanent.contains { marker.contains($0) } }) {
            return false
        }
        if let httpStatus {
            return httpStatus == 408 || httpStatus == 429 || (500 ... 599).contains(httpStatus)
        }
        let transient = ["overloaded", "rate_limit", "ratelimit", "rate-limit", "too_many_requests", "server_error", "internal_error", "timeout", "timed_out", "unavailable"]
        return markers.contains { marker in transient.contains { marker.contains($0) } }
    }

    static func parse(payload: some StringProtocol, isErrorEvent: Bool) -> ProviderInBandStreamError? {
        let json = try? JSONSerialization.jsonObject(with: Data(payload.utf8), options: [.fragmentsAllowed])
        if let object = json as? [String: Any] {
            if let error = object["error"], !isAbsent(error) {
                return from(errorValue: error, envelope: object)
            }
            return isErrorEvent ? from(errorValue: object, envelope: nil) : nil
        }
        guard isErrorEvent else { return nil }
        if let json {
            return from(errorValue: json, envelope: nil)
        }
        // An `event: error` with a plain-text payload: the text is the message.
        let text = sanitized(String(payload), limit: messageLimit)
        return ProviderInBandStreamError(fields: text.map { ["message": $0] } ?? [:])
    }

    private static func from(errorValue: Any, envelope: [String: Any]?) -> ProviderInBandStreamError {
        if let string = errorValue as? String {
            var fields = scalarFields(of: envelope ?? [:])
            fields["message"] = sanitized(string, limit: messageLimit)
            return ProviderInBandStreamError(fields: fields)
        }
        if let object = errorValue as? [String: Any] {
            let own = scalarFields(of: object)
            let inherited = scalarFields(of: envelope ?? [:]).filter { $0.key != "message" }
            return ProviderInBandStreamError(fields: own.merging(inherited) { mine, _ in mine })
        }
        if let number = errorValue as? NSNumber, !isBoolean(number) {
            return ProviderInBandStreamError(fields: ["code": number.stringValue])
        }
        return ProviderInBandStreamError(fields: [:])
    }

    /// Reads only the allowlisted scalar fields. `message` falls back to `detail`, then
    /// to a string `error`.
    private static func scalarFields(of object: [String: Any]) -> [String: String] {
        var fields: [String: String] = [:]
        let message = ["message", "detail", "error"].lazy
            .compactMap { object[$0] as? String }
            .compactMap { sanitized($0, limit: messageLimit) }
            .first
        fields["message"] = message
        for key in ["type", "code", "param", "status"] {
            fields[key] = scalarText(object[key]).flatMap { sanitized($0, limit: fieldLimit) }
        }
        return fields
    }

    private init(fields: [String: String]) {
        let type = fields["type"]
        let code = fields["code"]
        let status = fields["status"]
        if let message = fields["message"] {
            self.message = message
        } else if type != nil || code != nil {
            message = Self.missingMessage
        } else {
            message = Self.unrecognizedMessage
        }
        self.type = type
        self.code = code
        param = fields["param"]
        httpStatus = Self.httpStatus(code) ?? Self.httpStatus(status)
        statusText = status
    }

    private static func httpStatus(_ text: String?) -> Int? {
        guard let text, let value = Int(text), (100 ... 599).contains(value) else { return nil }
        return value
    }

    private static func isAbsent(_ value: Any) -> Bool {
        switch value {
        case is NSNull:
            true
        case let number as NSNumber:
            number == 0
        case let string as String:
            string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case let object as [String: Any]:
            object.isEmpty
        case let array as [Any]:
            array.isEmpty
        default:
            false
        }
    }

    private static func isBoolean(_ number: NSNumber) -> Bool {
        CFGetTypeID(number) == CFBooleanGetTypeID()
    }

    private static func scalarText(_ value: Any?) -> String? {
        switch value {
        case let string as String:
            string
        case let number as NSNumber where !isBoolean(number):
            number.stringValue
        default:
            nil
        }
    }

    /// Collapses control characters and whitespace runs, then caps the length.
    private static func sanitized(_ text: String, limit: Int) -> String? {
        let collapsed = text.unicodeScalars
            .map { CharacterSet.controlCharacters.contains($0) || CharacterSet.whitespacesAndNewlines.contains($0) ? " " : String($0) }
            .joined()
            .split(separator: " ", omittingEmptySubsequences: true)
            .joined(separator: " ")
        guard !collapsed.isEmpty else { return nil }
        return collapsed.count > limit ? String(collapsed.prefix(limit)) + "..." : collapsed
    }
}

/// SSE field parsing per the HTML event-stream format: the value follows the colon
/// with at most one leading space removed.
enum ProviderSSELine {
    static func value(of field: String, in line: String) -> Substring? {
        guard line.hasPrefix(field) else { return nil }
        var rest = line.dropFirst(field.count)
        guard rest.first == ":" else { return nil }
        rest = rest.dropFirst()
        if rest.first == " " { rest = rest.dropFirst() }
        return rest
    }

    /// Lines that carry an SSE field this parser recognizes (as opposed to non-SSE text).
    static func isField(_ line: String) -> Bool {
        ["data", "event", "id", "retry"].contains { line == $0 || line.hasPrefix($0 + ":") }
    }
}

/// Tracks an SSE `event:` field so it applies only to the event it belongs to: the next
/// `data:` line, and never past the blank line that ends the event.
struct ProviderSSEEventState {
    private var pendingErrorEvent = false

    /// Consumes blank lines (event boundaries) and `event:` lines; returns false for
    /// every other line.
    mutating func consumeNonDataLine(_ line: String) -> Bool {
        if line.isEmpty {
            pendingErrorEvent = false
            return true
        }
        guard let name = ProviderSSELine.value(of: "event", in: line) else { return false }
        pendingErrorEvent = name == "error"
        return true
    }

    /// Whether the data line being handled belongs to an `event: error`. Resets the state.
    mutating func takeIsErrorEvent() -> Bool {
        defer { pendingErrorEvent = false }
        return pendingErrorEvent
    }
}

/// Counts the bytes of a response body.
/// Created and read by the single task that iterates the body.
final class ProviderStreamByteCounter {
    private(set) var count = 0

    func add() {
        count += 1
    }
}

/// Splits a response body into SSE lines: CRLF, LF, or CR terminate a line, and blank
/// lines are kept because they end SSE events. (Foundation's `lines` drops blank lines
/// and also splits on characters such as U+2028 that may appear inside JSON strings.)
/// A final unterminated line is still yielded.
struct ProviderSSELines<Base: AsyncSequence>: AsyncSequence where Base.Element == UInt8 {
    typealias Element = String

    let base: Base
    let counter: ProviderStreamByteCounter

    struct AsyncIterator: AsyncIteratorProtocol {
        var base: Base.AsyncIterator
        let counter: ProviderStreamByteCounter
        private var buffer: [UInt8] = []
        private var lookahead: UInt8?
        private var finished = false

        init(base: Base.AsyncIterator, counter: ProviderStreamByteCounter) {
            self.base = base
            self.counter = counter
        }

        mutating func next() async throws -> String? {
            guard !finished else { return nil }
            while true {
                let byte: UInt8
                if let pending = lookahead {
                    lookahead = nil
                    byte = pending
                } else if let read = try await nextByte() {
                    byte = read
                } else {
                    finished = true
                    return buffer.isEmpty ? nil : takeLine()
                }
                switch byte {
                case 0x0A:
                    return takeLine()
                case 0x0D:
                    if let following = try await nextByte() {
                        if following != 0x0A { lookahead = following }
                    } else {
                        finished = true
                    }
                    return takeLine()
                default:
                    buffer.append(byte)
                }
            }
        }

        private mutating func nextByte() async throws -> UInt8? {
            guard let byte = try await base.next() else { return nil }
            counter.add()
            return byte
        }

        private mutating func takeLine() -> String {
            defer { buffer.removeAll(keepingCapacity: true) }
            return String(decoding: buffer, as: UTF8.self)
        }
    }

    func makeAsyncIterator() -> AsyncIterator {
        AsyncIterator(base: base.makeAsyncIterator(), counter: counter)
    }
}

/// Builds the chat-completions streaming request that the pinned SwiftOpenAI
/// (`1211782e`) `DefaultOpenAIService.startStreamedChat` sends: `OpenAIAPI.chat`
/// path composition, `Endpoint.request` headers, and `stream`/`stream_options`.
///
/// `OpenAIProvider` parses the SSE body itself because the SDK's `fetchStream` decodes
/// every `data:` line as an all-optional `ChatCompletionChunkObject` and drops `event:`
/// lines, so in-band `{"error": …}` payloads silently decode as empty chunks.
enum OpenAIChatStreamRequest {
    static func make(
        parameters: ChatCompletionParameters,
        apiKey: String,
        baseURL: String,
        version: String,
        includeUsage: Bool
    ) throws -> URLRequest {
        let versionPart = version.isEmpty ? "" : "/\(version)"
        let endpointPath = String("\(versionPart)/chat/completions".dropFirst())
        guard var components = URLComponents(string: baseURL) else {
            throw AIProviderError.invalidConfiguration(detail: "The OpenAI-compatible base URL is invalid.")
        }
        // Same rules as SwiftOpenAI `Endpoint.urlComponents`: keep a proxy base path,
        // except the Azure placeholder path.
        let basePath = components.path
        if basePath.contains(".azure.com") || basePath.isEmpty {
            components.path = "/" + endpointPath
        } else {
            components.path = basePath + (basePath.hasSuffix("/") ? "" : "/") + endpointPath
        }
        guard let url = components.url else {
            throw AIProviderError.invalidConfiguration(detail: "The OpenAI-compatible base URL is invalid.")
        }

        var request = URLRequest(url: url)
        request.addValue("application/json", forHTTPHeaderField: "Content-Type")
        request.addValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.httpMethod = "POST"
        request.httpBody = try JSONEncoder().encode(
            StreamingBody(parameters: parameters, includeUsage: includeUsage)
        )
        return request
    }

    /// `ChatCompletionParameters.stream`/`streamOptions` are internal to the SDK, so the
    /// streaming fields are added to the same top-level JSON object here.
    private struct StreamingBody: Encodable {
        let parameters: ChatCompletionParameters
        let includeUsage: Bool

        private enum CodingKeys: String, CodingKey {
            case stream
            case streamOptions = "stream_options"
        }

        func encode(to encoder: Encoder) throws {
            try parameters.encode(to: encoder)
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(true, forKey: .stream)
            if includeUsage {
                try container.encode(["include_usage": true], forKey: .streamOptions)
            }
        }
    }
}
