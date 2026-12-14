import Foundation
import MCP
import RepoPromptShared

enum AgentsMapSendMethod: MCP.Method {
    static let name = AgentsMapDirectSend.method
    typealias Parameters = AgentsMapDirectSend.Request
    typealias Result = AgentsMapDirectSend.Response
}

enum ExternalClientSendMethod: MCP.Method {
    static let name = ExternalClientSend.method
    typealias Parameters = ExternalClientSend.Request
    typealias Result = ExternalClientSend.Response
}

package enum AgentsMapDirectSendCLI {
    enum CallFailure: Error {
        case notSent
        case unsupportedMethod
        case outcomeUnknown
    }

    package static func run(validArguments: Bool, externalClient: Bool = false) async -> Int32 {
        let response: AgentsMapDirectSend.Response
        if validArguments {
            do {
                response = try await exchange(readDocument(FileHandle.standardInput), externalClient: externalClient)
            } catch {
                response = failure(.invalidRequest)
            }
        } else {
            response = failure(.invalidRequest)
        }
        do {
            var output = try JSONEncoder().encode(response)
            output.append(0x0A)
            try FileHandle.standardOutput.write(contentsOf: output)
            return 0
        } catch {
            return MCPCLIExitCode.connectionFailed.rawValue
        }
    }

    private static func readDocument(_ input: FileHandle) throws -> Data {
        var document = Data()
        while document.count <= AgentsMapDirectSend.maximumRequestBytes {
            let remaining = AgentsMapDirectSend.maximumRequestBytes + 1 - document.count
            guard let chunk = try input.read(upToCount: remaining), !chunk.isEmpty else { break }
            document.append(chunk)
        }
        return document
    }

    private static func exchange(_ document: Data, externalClient: Bool) async -> AgentsMapDirectSend.Response {
        let request: AgentsMapDirectSend.Request
        let externalRequest: ExternalClientSend.Request?
        do {
            if externalClient {
                let decoded = try ExternalClientSend.Request.decodeDocument(document)
                externalRequest = decoded
                request = decoded.legacyIdentity
            } else {
                externalRequest = nil
                request = try .decodeDocument(document)
            }
        } catch {
            let code: AgentsMapDirectSend.Reason.Code = if case AgentsMapDirectSend.ValidationError.unsupportedVersion = error {
                .unsupportedVersion
            } else {
                .invalidRequest
            }
            guard document.count <= AgentsMapDirectSend.maximumRequestBytes,
                  String(data: document, encoding: .utf8) != nil,
                  let object = (try? JSONSerialization.jsonObject(with: document)) as? [String: Any]
            else { return failure(code) }
            let id = (object["request_id"] as? String).flatMap(UUID.init(uuidString:))
            return failure(code, id: id, resolve: object["op"] as? String == "resolve", unknown: object["op"] as? String == "receipt")
        }

        let id: UUID?
        let resolve: Bool
        let receipt: Bool
        switch request {
        case .resolve:
            (id, resolve, receipt) = (nil, true, false)
        case let .submit(requestID, _, _):
            (id, resolve, receipt) = (requestID, false, false)
        case let .receipt(requestID, _):
            (id, resolve, receipt) = (requestID, false, true)
        }

        let session = InteractiveMCPClientSession(
            sessionToken: UUID().uuidString, clientName: externalClient ? ExternalClientSend.clientName : AgentsMapDirectSend.clientName
        )
        do {
            try await session.connect(fetchInitialTools: false, deadline: ContinuousClock.now.advanced(by: .seconds(5)))
        } catch {
            let code: AgentsMapDirectSend.Reason.Code = switch error {
            case InteractiveSessionError.appNotRunning, InteractiveSessionError.bootstrapSocketUnavailable:
                .appUnavailable
            case InteractiveSessionError.approvalDenied, MCPError.connectionClosed:
                .connectionDenied
            case CallFailure.unsupportedMethod:
                .unsupportedMethod
            default:
                .transportNotSent
            }
            return failure(code, id: id, resolve: resolve, unknown: receipt)
        }

        let response: AgentsMapDirectSend.Response
        do {
            let reply = if let externalRequest {
                try await session.sendExternalClientRequest(externalRequest)
            } else {
                try await session.sendAgentsMapRequest(request)
            }
            switch reply {
            case .resolve where resolve:
                response = reply
            case let .receipt(replyID, _, _, _, _, _, _, _) where !resolve && replyID == id:
                response = reply
            default:
                response = failure(.outcomeUnknown, id: id, resolve: resolve, unknown: !resolve)
            }
        } catch MCPError.methodNotFound {
            response = failure(.unsupportedMethod, id: id, resolve: resolve, unknown: receipt)
        } catch CallFailure.notSent {
            response = failure(.transportNotSent, id: id, resolve: resolve, unknown: receipt)
        } catch {
            response = failure(.outcomeUnknown, id: id, resolve: resolve, unknown: !resolve)
        }
        await session.disconnect()
        return response
    }

    private static func failure(
        _ code: AgentsMapDirectSend.Reason.Code, id: UUID? = nil, resolve: Bool = false, unknown: Bool = false
    ) -> AgentsMapDirectSend.Response {
        let reason = AgentsMapDirectSend.Reason(code, acceptanceUnknown: unknown)
        if resolve {
            return .resolve(status: .error, target: nil, reason: reason)
        }
        return .receipt(
            id: id, status: .error, accepted: false, persisted: false, dispatched: false,
            transcriptItemID: nil, target: nil, reason: reason
        )
    }
}
