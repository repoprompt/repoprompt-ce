import Foundation
import JSONSchema
import MCP
import Ontology
import RepoPromptDomainRuntime
import RepoPromptFoundation
import RepoPromptMCPServer
import RepoPromptWorkspaceContext
import RepoPromptWorkspaceCore

/// An unsatisfied prerequisite rejects discovery without rolling back earlier selection or binding effects.
enum MCPContextBuilderSelectionPrerequisiteError: Error, Equatable, LocalizedError, CustomStringConvertible {
    case deferred
    case invalidated

    var description: String {
        switch self {
        case .deferred:
            "context_builder_selection_prerequisite_deferred: Context Builder discovery was not started because its selection prerequisite was deferred."
        case .invalidated:
            "context_builder_selection_prerequisite_invalidated: Context Builder discovery was not started because its selection prerequisite was invalidated."
        }
    }

    var errorDescription: String? {
        description
    }
}

@MainActor
final class MCPContextBuilderToolProvider: MCPAppToolProviding {
    let group: MCPAppToolGroup = .contextBuilder

    private let runtime: MCPAppToolBinder
    typealias Execute = @MainActor @Sendable (MCPContextBuilderRequest, [String: Value], ToolInvocationContext) async throws -> Value
    let execute: Execute

    init(runtime: MCPAppToolBinder, execute: @escaping Execute) {
        self.runtime = runtime
        self.execute = execute
    }

    func buildTools() -> [Tool] {
        [contextBuilderTool()]
    }

    private func contextBuilderTool() -> Tool {
        runtime.tool(
            name: MCPWindowToolName.contextBuilder,
            freshnessPolicy: .providerManaged,
            description: """
            Intelligently explore the codebase and build optimal file context for a task.

            A Context Builder agent analyzes your codebase, selects relevant files within a token budget, and rewrites your instructions into a clarified prompt. Describe **what** you need, not **where** to look — the agent discovers the right files autonomously. Mention what you know and what you're unsure about; being too prescriptive narrows discovery.

            **response_type** (what happens after context building):
            | Type | Behavior |
            |------|----------|
            | (omit) or `clarify` | Context only — returns selection and prompt for you to use |
            | `question` | Answers a question about the codebase using built context |
            | `plan` | Generates implementation plan for the task |
            | `review` | Generates code review with git diff context |

            **Oracle preset**: For app-backed `plan`, `question`, or `review` runs, pass `oracle_preset` to select an exposed Model Preset by name or UUID. The preset determines the complete ordered Oracle roster and request prompt; it is separate from the Context Builder discovery `agent` and `model`. Omit it to use automatic Model Preset selection. Direct-headless execution rejects this app-only argument.

            **Structuring instructions** (XML tags):
            - `<task>`: Main goal
            - `<context>`: Background, constraints, known file references
            - `<discovery_agent-guidelines>`: Optional starting hints for the agent (not passed to follow-up model). The agent explores beyond these freely — omit if you don't have specific leads.

            **Example**:
            ```
            <task>Add user authentication using JWT</task>
            <context>The app has an existing session system. See docs/auth-spec.md for requirements.</context>
            <discovery_agent-guidelines>There may be auth-related code in src/auth/ already</discovery_agent-guidelines>
            ```

            **Exporting**: Pass `export_response: true` (requires a `response_type` that generates a response) to write the result to a file and get back `oracle_export_path` plus `oracle_export_instruction`. To hand the export to a child agent, include `oracle_export_path` inside the `message` (or `messages`) you send on your next delegation call; your system prompt names the specific delegation tool available to you.

            **Workflow**: Continue with `ask_oracle(chat_id: "<returned_id>", new_chat: false)`. Refine with `manage_selection`.

            **Agent mode behavior**: If this tool is invoked during an Agent Mode run, it reuses the current agent tab instead of creating a new tab.

            **Timing**: 30s-5min depending on codebase size and task complexity.
            """,
            annotations: .repoPromptLocalEphemeralState,
            inputSchema: .object(
                properties: [
                    "instructions": .string(description: "Your request, ideally structured with XML tags: <task> for the main goal, <context> for background/constraints/file references, <discovery_agent-guidelines> for optional starting hints. Describe what you need — the agent finds the right files."),
                    "response_type": .string(description: "Optional: 'plan' to generate implementation plan, 'question' to ask a question, or 'review' to generate a code review. Omit or 'clarify' to just return context.", enum: ["plan", "question", "review", "clarify"]),
                    "oracle_preset": .string(
                        description: "App-backed only: exposed Model Preset name or UUID for a plan, question, or review response. This selects the Oracle roster and prompt independently of the discovery model.",
                        minLength: 1,
                        maxLength: OracleRosterContract.maximumModelIdentifierLength
                    ),
                    "context_pack_ref": .string(description: "Direct-headless only: canonical oracle-pack:sha256 reference to an already persisted frozen Context Builder package. Mutually exclusive with instructions."),
                    "export_response": .boolean(description: "When true, export the generated response to a file and return `oracle_export_path` plus `oracle_export_instruction`. Requires a response_type that generates a response. Include `oracle_export_path` inside the `message` you send on your next delegation call; the specific delegation tool is named by your system prompt.")
                ],
                required: []
            )
        ) { [execute] invocation, args in
            try await execute(MCPContextBuilderRequest(args), args, invocation.context)
        }
    }
}
