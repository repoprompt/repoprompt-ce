#if DEBUG
    import AppKit
    import SwiftUI

    /// Inert leaf instrumentation for AgentTranscriptTailInvalidationDiagnostics (opt-in XCTest).
    /// The recorder and native identity map belong to the test, never to SwiftUI state.
    @MainActor
    package enum AgentTranscriptTailRenderProbe {
        package enum NativeBoundary: String {
            case make, update, replacement, size, ensureLayout, draw
        }

        package enum Event {
            case block(String)
            case body(UUID, String)
            case footer(UUID?, String)
            case native(NativeBoundary, UUID?, CodeBlockTextView)
        }

        package static var sink: ((Event) -> Void)?
    }

    package extension EnvironmentValues {
        @Entry var agentTranscriptProbeRowID: UUID?
    }
#endif
