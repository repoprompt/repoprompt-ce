import Foundation
import RepoPromptMCPToolOutput
import RepoPromptWorkspaceContext

/// Sendable single-pass read-file slicing and reply projection used by the MainActor provider.
enum MCPReadFileToolProjection {
    struct PreparedReply {
        let reply: ToolResultDTOs.ReadFileReply
        let returnedLineCount: Int
    }

    @MainActor
    static func makeReply(
        preparedContent: WorkspaceInteractiveReadPreparedContent,
        startLine1Based: Int?,
        lineCount: Int?,
        displayPath: String,
        worktreeScope: ToolResultDTOs.WorktreeScopeDTO? = nil
    ) async throws -> PreparedReply {
        try await MCPProviderProjectionWorker.run(
            toolName: MCPWindowToolName.readFile,
            phase: "prepared_slice_dto"
        ) {
            let slice = try WorkspaceInteractiveReadProcessor.slice(
                preparedContent,
                startLine1Based: startLine1Based,
                lineCount: lineCount
            )
            return PreparedReply(
                reply: ToolResultDTOs.ReadFileReply(
                    content: slice.content,
                    totalLines: slice.totalLines,
                    firstLine: slice.firstLine,
                    lastLine: slice.lastLine,
                    message: slice.startExceededFileLength
                        ? "Requested start_line exceeds file length."
                        : nil,
                    displayPath: displayPath,
                    worktreeScope: worktreeScope
                ),
                returnedLineCount: slice.returnedLineCount
            )
        }
    }
}
