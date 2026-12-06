import Foundation

package struct ClaudeControllerLaunchPolicy: Equatable {
    package let permissionMode: String?
    package let allowNativeBashTool: Bool?
    package let mcpStrictMode: Bool?

    package init(
        permissionMode: String?,
        allowNativeBashTool: Bool?,
        mcpStrictMode: Bool?
    ) {
        self.permissionMode = permissionMode
        self.allowNativeBashTool = allowNativeBashTool
        self.mcpStrictMode = mcpStrictMode
    }

    package static func resolve(
        permissionMode: String?,
        isSafeDefaults: Bool,
        bashToolEnabled: () -> Bool,
        mcpStrictModeEnabled: () -> Bool
    ) -> ClaudeControllerLaunchPolicy {
        if isSafeDefaults {
            ClaudeControllerLaunchPolicy(
                permissionMode: permissionMode,
                allowNativeBashTool: false,
                mcpStrictMode: true
            )
        } else {
            ClaudeControllerLaunchPolicy(
                permissionMode: permissionMode,
                allowNativeBashTool: bashToolEnabled(),
                mcpStrictMode: mcpStrictModeEnabled()
            )
        }
    }
}
