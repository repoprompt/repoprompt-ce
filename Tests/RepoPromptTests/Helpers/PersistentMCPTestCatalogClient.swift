#if DEBUG
    import Foundation
    import MCP

    extension PersistentMCPTestRPCResponse {
        /// A catalog can be invalidated without changing the advertised tools. Only the
        /// server's matching, typed refusal permits one new request on the original route.
        func relistingCatalogIfRequested(
            isolation _: isolated (any Actor)? = #isolation,
            requireCurrentRoute: () async throws -> Void,
            relist: () async throws -> Self
        ) async throws -> Self {
            guard try requestsCatalogRetry() else { return self }
            try Task.checkCancellation()
            try await requireCurrentRoute()
            try Task.checkCancellation()
            let response = try await relist()
            try await requireCurrentRoute()
            try Task.checkCancellation()
            return response
        }

        func requestsCatalogRetry() throws -> Bool {
            let data = Data(rawJSON.utf8)
            guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  object["result"] == nil, object["error"] != nil
            else { return false }
            let decoded = try JSONDecoder().decode(MCP.Response<ListTools>.self, from: data)
            guard decoded.id == .number(id), case let .failure(.internalError(detail)) = decoded.result else { return false }
            return detail == "Tool catalog not ready. Please retry."
        }
    }
#endif
