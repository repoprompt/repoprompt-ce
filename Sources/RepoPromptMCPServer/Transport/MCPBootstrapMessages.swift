// Exported Swift 5 package values need explicit cross-module Sendable contracts.
// swiftformat:disable redundantSendable
import RepoPromptShared

//
//  MCPBootstrapMessages.swift
//  RepoPrompt
//
//  Shared bootstrap socket handshake message types.
//  Used by both the app (BootstrapSocketServer) and CLI (repoprompt-mcp).
//
//  IMPORTANT: This file must be included in both targets:
//  - RepoPrompt (app)
//  - repoprompt-mcp (CLI)
//

import Foundation

// MARK: - Protocol Version

/// Bootstrap socket protocol versioning.
public enum MCPBootstrapProtocol {
    /// Wire version for external/legacy CLI launches without a run-binding ticket.
    public static let legacyCompatibleVersion = 2
    /// Wire version that carries an explicit one-time `runBindingTicket` for app-launched children.
    public static let runBindingTicketVersion = 3
    /// Supported protocol versions accepted by `BootstrapSocketServer`.
    public static let supportedVersions: ClosedRange<Int> = legacyCompatibleVersion ... runBindingTicketVersion
    /// Current protocol version.
    /// - v1: Initial bootstrap socket implementation
    /// - v2: Added client identity caching for reconnects, improved retry logic
    /// - v3: Added one-time runBindingTicket for deterministic app-managed child binding
    public static let currentVersion = runBindingTicketVersion
    /// Environment variable used by app-launched providers to pass a one-time run-binding ticket.
    public static let runBindingTicketEnvironmentKey = "REPOPROMPT_MCP_RUN_BINDING_TICKET"

    public static func supports(_ version: Int) -> Bool {
        supportedVersions.contains(version)
    }

    /// Sanitizes an optional run-binding ticket before transport or admission lookup.
    public static func sanitizedRunBindingTicket(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed.utf8.count <= 128,
              trimmed.unicodeScalars.allSatisfy({ $0.value >= 0x21 && $0.value <= 0x7E })
        else { return nil }
        return trimmed
    }
}

// MARK: - Timing

/// Shared timing budgets for bootstrap socket startup.
/// Keep proxy startup under common outer host timeouts so retries can engage.
public enum MCPBootstrapTiming {
    public static let initialResponseTimeout: TimeInterval = 5
    public static let initialRequestWriteTimeout: TimeInterval = 5
}

// MARK: - Handshake Request

/// Request sent by CLI when connecting to bootstrap socket.
public struct MCPBootstrapRequest: Codable, Sendable {
    /// Message type identifier (always "connect")
    public let type: String

    /// Unique session token for this CLI instance.
    /// Used by the app to identify this CLI across reconnections.
    public let sessionToken: String

    /// CLI process ID for debugging and diagnostics.
    public let clientPid: Int

    /// Client executable name (e.g., "cursor", "claude", "repoprompt-mcp").
    /// May be nil if detection fails.
    public let clientName: String?

    /// Protocol version for compatibility checking.
    public let protocolVersion: Int

    /// Optional one-time run-binding ticket issued by the app for deterministic child binding (v3+).
    public let runBindingTicket: String?

    public init(
        sessionToken: String,
        clientPid: Int,
        clientName: String?,
        protocolVersion: Int? = nil,
        runBindingTicket: String? = nil
    ) {
        type = "connect"
        self.sessionToken = sessionToken
        self.clientPid = clientPid
        self.clientName = clientName
        self.protocolVersion = protocolVersion ?? (
            runBindingTicket == nil
                ? MCPBootstrapProtocol.legacyCompatibleVersion : MCPBootstrapProtocol.runBindingTicketVersion
        )
        // Preserve malformed input until admission so it cannot silently become a legacy request.
        self.runBindingTicket = MCPBootstrapProtocol.sanitizedRunBindingTicket(runBindingTicket) ?? runBindingTicket
    }

    public var hasValidRunBinding: Bool {
        switch protocolVersion {
        case MCPBootstrapProtocol.legacyCompatibleVersion: runBindingTicket == nil
        case MCPBootstrapProtocol.runBindingTicketVersion: MCPBootstrapProtocol.sanitizedRunBindingTicket(runBindingTicket) != nil
        default: false
        }
    }
}

// MARK: - Handshake Response

/// Response sent by app after receiving connect request.
/// Bootstrap only establishes the transport; user-facing approval happens later during MCP initialize.
public struct MCPBootstrapResponse: Codable, Sendable {
    /// Response type: "accepted" or "rejected"
    public let type: String

    /// Reason for rejection (if type == "rejected")
    public let reason: String?

    /// Error code for programmatic handling
    public let errorCode: String?
    public let agentsMapDirectSendVersion: Int?
    public let externalClientSendVersion: Int?

    public init(
        type: String,
        reason: String? = nil,
        errorCode: String? = nil,
        agentsMapDirectSendVersion: Int? = nil,
        externalClientSendVersion: Int? = nil
    ) {
        self.type = type
        self.reason = reason
        self.errorCode = errorCode
        self.agentsMapDirectSendVersion = agentsMapDirectSendVersion
        self.externalClientSendVersion = externalClientSendVersion
    }

    // MARK: Factory Methods

    /// Creates an accepted response.
    public static func accepted(
        agentsMapDirectSendVersion: Int? = nil,
        externalClientSendVersion: Int? = nil
    ) -> MCPBootstrapResponse {
        MCPBootstrapResponse(
            type: "accepted",
            agentsMapDirectSendVersion: agentsMapDirectSendVersion,
            externalClientSendVersion: externalClientSendVersion
        )
    }

    /// Creates a rejected response with reason.
    public static func rejected(reason: String, errorCode: String? = nil) -> MCPBootstrapResponse {
        MCPBootstrapResponse(type: "rejected", reason: reason, errorCode: errorCode)
    }
}

// MARK: - Error Codes

/// Known error codes for programmatic error handling.
public enum MCPBootstrapErrorCode: String {
    case approvalDenied = "approval_denied"
    case protocolVersionMismatch = "protocol_version_mismatch"
    case serverNotReady = "server_not_ready"
    case serverUnavailable = "server_unavailable"
    case connectionLimitReached = "connection_limit_reached"
    case capacityExceeded = "capacity_exceeded"
    case sessionBlocked = "session_blocked"
    case clientCooldown = "client_cooldown"
}
