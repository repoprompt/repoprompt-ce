import Foundation
import RepoPromptAIContracts

/// Persisted chat mode, independent of the prompt presentation view model.
package enum SettingsPlanActMode: String, CaseIterable, Codable {
    case chat = "Chat"
    case plan = "Plan"
    case edit = "Edit"
    case review = "Review"
}

/// Stable settings identity only; provider discovery and execution remain app policy.
package enum SettingsAgentKind: String, CaseIterable, Hashable {
    case claudeCode
    case codexExec
    case openCode
    case cursor
    case grokBuild
    case antigravity
    case devin
    case claudeCodeGLM
    case kimiCode
    case customClaudeCompatible

    package var acpProviderID: ACPProviderID? {
        switch self {
        case .openCode: .openCode
        case .cursor: .cursor
        case .grokBuild: .grokBuild
        case .antigravity: .antigravity
        case .devin: .devin
        case .claudeCode, .codexExec, .claudeCodeGLM, .kimiCode, .customClaudeCompatible: nil
        }
    }
}

/// Emitted synchronously after the same state/write boundaries as the app adapters.
/// No app notification names or UI objects cross the core boundary.
package enum GlobalSettingsEvent: Equatable {
    case notificationPreferencesChanged
    case agentModelsSettingsChanged(scope: AgentModelsEditingScope)
    case settingsInstalled
    case worktreeLocationLabelsChanged
}

/// Immutable ignore policy input; filesystem compilation and matching are separate owners.
package struct GlobalIgnoreSettingsSnapshot: Equatable {
    package let respectRepoIgnore: Bool
    package let respectCursorignore: Bool
    package let globalIgnoreDefaults: String
    package let enableHierarchicalIgnores: Bool

    package init(
        respectRepoIgnore: Bool,
        respectCursorignore: Bool,
        globalIgnoreDefaults: String,
        enableHierarchicalIgnores: Bool
    ) {
        self.respectRepoIgnore = respectRepoIgnore
        self.respectCursorignore = respectCursorignore
        self.globalIgnoreDefaults = globalIgnoreDefaults
        self.enableHierarchicalIgnores = enableHierarchicalIgnores
    }
}

@MainActor
package protocol GlobalIgnoreSettingsProviding {
    func globalIgnoreSettingsSnapshot() -> GlobalIgnoreSettingsSnapshot
}

extension GlobalSettingsStore: GlobalIgnoreSettingsProviding {
    package func globalIgnoreSettingsSnapshot() -> GlobalIgnoreSettingsSnapshot {
        GlobalIgnoreSettingsSnapshot(
            respectRepoIgnore: respectRepoIgnore(),
            respectCursorignore: respectCursorignore(),
            globalIgnoreDefaults: globalIgnoreDefaults(),
            enableHierarchicalIgnores: enableHierarchicalIgnores()
        )
    }
}

/// Retains the existing DEBUG XCTest isolation without depending on app launch wiring.
package enum SettingsProcessEnvironment {
    package static var isUnitTestProcess: Bool {
        #if DEBUG
            NSClassFromString("XCTestCase") != nil
                || ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
                || isTestRunner(executablePath: ProcessInfo.processInfo.arguments.first)
        #else
            false
        #endif
    }

    #if DEBUG
        /// SwiftPM workers may omit XCTestConfigurationFilePath. Inspect only the
        /// executable, since a regular app may be asked to open a test bundle.
        static func isTestRunner(executablePath: String?) -> Bool {
            guard let executablePath, !executablePath.isEmpty else { return false }
            let url = URL(fileURLWithPath: executablePath)
            if url.lastPathComponent == "xctest" || url.pathExtension == "xctest" { return true }
            let bundle = url.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            return bundle.pathExtension == "xctest"
        }
    #endif
}
