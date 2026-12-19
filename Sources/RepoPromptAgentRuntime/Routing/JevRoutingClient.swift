import Foundation
import os

package protocol JevHTTPTransport: Sendable {
    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse)
}

package struct JevURLSessionTransport: JevHTTPTransport {
    package func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let response = response as? HTTPURLResponse else { throw JevRoutingClientError.invalidResponse }
        return (data, response)
    }

    package init() {}
}

// swiftformat:disable:next redundantSendable
package struct JevModelList: Decodable, Equatable, Sendable {
    // swiftformat:disable:next redundantSendable
    package struct Model: Decodable, Equatable, Sendable {
        package let name: String

        package init(name: String) {
            self.name = name
        }
    }

    package let models: [Model]

    package init(
        models: [Model]
    ) {
        self.models = models
    }
}

package struct JevRoutingWireRequest: Encodable, Equatable {
    package struct Question: Encodable, Equatable {
        package let type: String
        package let instructions: String
        package let criteria: [String: String]

        package init(
            type: String,
            instructions: String,
            criteria: [String: String]
        ) {
            self.type = type
            self.instructions = instructions
            self.criteria = criteria
        }
    }

    package let model: String
    package let state: String

    package init(
        model: String,
        state: String,
        questions: [String: Question]
    ) {
        self.model = model
        self.state = state
        self.questions = questions
    }

    package let questions: [String: Question]
}

package struct JevRoutingWireResponse: Decodable, Equatable {
    package struct Answer: Decodable, Equatable {
        package let type: String
        package let choice: String
        package let probabilities: [String: Double]
        package let confidence: Double

        package init(
            type: String,
            choice: String,
            probabilities: [String: Double],
            confidence: Double
        ) {
            self.type = type
            self.choice = choice
            self.probabilities = probabilities
            self.confidence = confidence
        }
    }

    package struct Usage: Decodable, Equatable {
        package let inputTokens: Int
        package let outputTokens: Int

        package enum CodingKeys: String, CodingKey {
            case inputTokens = "input_tokens"
            case outputTokens = "output_tokens"
        }

        package init(
            inputTokens: Int,
            outputTokens: Int
        ) {
            self.inputTokens = inputTokens
            self.outputTokens = outputTokens
        }
    }

    package let model: String

    package init(
        model: String,
        answers: [String: Answer],
        usage: Usage
    ) {
        self.model = model
        self.answers = answers
        self.usage = usage
    }

    package let answers: [String: Answer]
    package let usage: Usage
}

package enum JevRoutingClientError: Error, Equatable {
    case invalidResponse
    case authentication
    case invalidRequest
    case rateLimited
    case overloaded
    case timeout
    case service(statusCode: Int)
    case decoding
}

package protocol JevRoutingClientProtocol: Sendable {
    func listModels(apiKey: String, timeout: Duration) async throws -> JevModelList
    func judge(request: JevRoutingWireRequest, apiKey: String, timeout: Duration) async throws -> JevRoutingWireResponse
}

package struct JevRoutingClient: JevRoutingClientProtocol {
    package static let baseURL = URL(string: "https://api.typesafe.ai")!
    package static let outerDeadline: Duration = .seconds(5)

    private let transport: any JevHTTPTransport
    private let sleep: @Sendable (Duration) async throws -> Void
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder

    package init(
        transport: any JevHTTPTransport = JevURLSessionTransport(),
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
        self.transport = transport
        self.sleep = sleep
        encoder = JSONEncoder()
        decoder = JSONDecoder()
    }

    package func listModels(apiKey: String, timeout: Duration = Self.outerDeadline) async throws -> JevModelList {
        let request = try makeRequest(path: "/v1/models", method: "GET", apiKey: apiKey, body: nil, timeout: timeout)
        return try await perform(request, timeout: timeout, as: JevModelList.self)
    }

    package func judge(
        request wireRequest: JevRoutingWireRequest,
        apiKey: String,
        timeout: Duration = Self.outerDeadline
    ) async throws -> JevRoutingWireResponse {
        let body = try encoder.encode(wireRequest)
        let request = try makeRequest(path: "/v1/systemone", method: "POST", apiKey: apiKey, body: body, timeout: timeout)
        return try await perform(request, timeout: timeout, as: JevRoutingWireResponse.self)
    }

    private func makeRequest(
        path: String,
        method: String,
        apiKey: String,
        body: Data?,
        timeout: Duration
    ) throws -> URLRequest {
        guard let url = URL(string: path, relativeTo: Self.baseURL) else { throw JevRoutingClientError.invalidResponse }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        request.httpMethod = method
        request.httpBody = body
        request.timeoutInterval = max(0.001, timeout.routingTimeInterval)
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if body != nil { request.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        return request
    }

    private func perform<T: Decodable>(
        _ request: URLRequest,
        timeout: Duration,
        as type: T.Type
    ) async throws -> T {
        let result = try await JevOwnedFirstResult<JevTransportResult>().run([
            {
                let (data, response) = try await transport.data(for: request)
                return JevTransportResult(data: data, response: response)
            },
            {
                try await sleep(timeout)
                throw JevRoutingClientError.timeout
            }
        ])
        switch result.response.statusCode {
        case 200 ..< 300:
            do { return try decoder.decode(type, from: result.data) }
            catch { throw JevRoutingClientError.decoding }
        case 401, 403: throw JevRoutingClientError.authentication
        case 422: throw JevRoutingClientError.invalidRequest
        case 429: throw JevRoutingClientError.rateLimited
        case 529: throw JevRoutingClientError.overloaded
        default: throw JevRoutingClientError.service(statusCode: result.response.statusCode)
        }
    }
}

private struct JevTransportResult {
    let data: Data
    let response: HTTPURLResponse
}

/// Settles the awaiting caller on the first result without structurally waiting for a
/// cancellation-ignoring loser. Losers remain owned, receive cancellation, and cannot publish late.
package final class JevOwnedFirstResult<Value: Sendable>: Sendable {
    private struct State {
        var continuation: CheckedContinuation<Value, Error>?
        var settledResult: Result<Value, Error>?
        var tasks: [Task<Void, Never>] = []
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    package init() {}

    package func run(
        _ operations: [@Sendable () async throws -> Value]
    ) async throws -> Value {
        try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { continuation in
                guard install(continuation) else { return }
                let started = operations.map { operation in
                    Task { [weak self] in
                        do { try await self?.settle(.success(operation())) }
                        catch { self?.settle(.failure(error)) }
                    }
                }
                install(started)
            }
        }, onCancel: {
            self.settle(.failure(CancellationError()))
        })
    }

    private func install(_ newContinuation: CheckedContinuation<Value, Error>) -> Bool {
        let settled = state.withLock { state -> Result<Value, Error>? in
            if let settledResult = state.settledResult {
                return settledResult
            }
            state.continuation = newContinuation
            return nil
        }
        if let settled {
            newContinuation.resume(with: settled)
            return false
        }
        return true
    }

    private func install(_ newTasks: [Task<Void, Never>]) {
        let shouldCancel = state.withLock { state -> Bool in
            if state.settledResult != nil {
                return true
            }
            state.tasks = newTasks
            return false
        }
        if shouldCancel {
            newTasks.forEach { $0.cancel() }
        }
    }

    private func settle(_ result: Result<Value, Error>) {
        let action = state.withLock { state -> (CheckedContinuation<Value, Error>?, [Task<Void, Never>])? in
            guard state.settledResult == nil else { return nil }
            state.settledResult = result
            let continuation = state.continuation
            state.continuation = nil
            let tasks = state.tasks
            state.tasks.removeAll()
            return (continuation, tasks)
        }
        guard let (continuation, tasks) = action else { return }
        tasks.forEach { $0.cancel() }
        continuation?.resume(with: result)
    }
}
