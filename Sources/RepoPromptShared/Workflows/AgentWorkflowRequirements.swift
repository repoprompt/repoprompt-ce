public enum RepoPromptContextBuilderResponseType: String, Hashable, Sendable {
    case clarify, plan, question, review
}

public extension RepoPromptBuiltInAgentWorkflow {
    enum Requirement: Hashable, Sendable {
        case contextBuilder(Set<RepoPromptContextBuilderResponseType>, export: Bool = false)
        case fileActions(Set<String>)
        case manageSelection(Set<String>)
        case agentRun(Set<String>)
        case agentManage(Set<String>)
        case askUser, readFile, fileTree, applyEdits
        case git(Set<String>)
        case askOracle
        case prompt(Set<String>)

        public var toolName: String {
            switch self {
            case .contextBuilder: "context_builder"
            case .fileActions: "file_actions"
            case .manageSelection: "manage_selection"
            case .agentRun: "agent_run"
            case .agentManage: "agent_manage"
            case .applyEdits: "apply_edits"
            case .askUser: "ask_user"
            case .readFile: "read_file"
            case .fileTree: "get_file_tree"
            case .git: "git"
            case .askOracle: "ask_oracle"
            case .prompt: "prompt"
            }
        }
    }

    var requirements: [Requirement] {
        switch self {
        case .deepPlan: [.contextBuilder([.plan], export: true), .fileActions(["create", "delete"]), .agentRun(["start", "wait"]), .askUser, .readFile]
        case .investigate: [.contextBuilder([.question]), .askOracle, .agentRun(["start", "wait"]), .manageSelection(["add", "remove"])]
        case .refactor: [.contextBuilder([.review, .plan], export: true), .agentRun(["start", "wait", "steer"]), .readFile]
        case .review: [.contextBuilder([.review]), .git(["status", "log", "diff"])]
        case .build: [.contextBuilder([.plan]), .fileTree, .applyEdits]
        case .orchestrate: [.contextBuilder([.plan], export: true), .agentRun(["start", "wait", "steer"]), .agentManage(["list_agents"]), .applyEdits]
        case .optimize: [.contextBuilder([.plan], export: true), .agentRun(["start", "wait", "steer"]), .manageSelection(["set"]), .askOracle]
        case .oracleExport: [.contextBuilder([.clarify]), .prompt(["export"])]
        }
    }
}
