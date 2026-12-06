import AppKit
import RepoPromptDesignSystem
import RepoPromptDomainRuntime
import RepoPromptFileSystem
import RepoPromptInstrumentation
import SwiftUI

// MARK: - Ask User Question Summary

struct AskUserQuestionSummary {
    struct Question: Identifiable {
        let id: String
        let header: String?
        let question: String
        let answer: String?
        let skipped: Bool
    }

    let title: String?
    let context: String?
    let questions: [Question]
    let skipped: Bool
    let timedOut: Bool
    let isHistoricalScalar: Bool
    /// True for transcripts saved before ask_user exchanges were persisted: only a status summary
    /// survived, so there are no questions or answers to show.
    var detailsUnavailable = false

    var displayTitle: String {
        if detailsUnavailable {
            return "Question"
        }
        if let title, !title.isEmpty {
            return questions.count > 1 ? "\(title) (\(questions.count) questions)" : title
        }
        return questions.count == 1 ? "Question" : "Clarifying questions (\(questions.count) questions)"
    }

    var contextLine: String? {
        guard let context, !context.isEmpty else { return nil }
        return context
    }

    var statusText: String? {
        if skipped { return "Skipped" }
        if timedOut { return "Timed out" }
        return nil
    }
}

private struct AskUserQuestionArgs: Decodable {
    struct Question: Decodable {
        let id: String?
        let header: String?
        let question: String
    }

    let title: String?
    let context: String?
    let questions: [Question]?
    let question: String?
}

private struct AskUserQuestionResult: Decodable {
    struct Answer: Decodable {
        let answers: [String]?
        let selectedOptions: [String]?
        let customResponse: String?
        let skipped: Bool?

        private enum CodingKeys: String, CodingKey {
            case answers
            case selectedOptions = "selected_options"
            case customResponse = "custom_response"
            case skipped
        }
    }

    let answers: [String: Answer]?
    let response: String?
    let skipped: Bool?
    let timedOut: Bool?

    var hasResponseFields: Bool {
        answers != nil || response != nil || skipped != nil || timedOut != nil
    }

    private enum CodingKeys: String, CodingKey {
        case answers
        case response
        case skipped
        case timedOut = "timed_out"
    }
}

/// Render structured ask_user replies and retained scalar transcripts.
func parseAskUserQuestionSummaryRobust(args: String?, result: String?) -> AskUserQuestionSummary {
    let resultString = result?.trimmingCharacters(in: .whitespacesAndNewlines)
    let argsDTO = askUserQuestionArgs(args: args, result: resultString)
    let resultDTO = decodeAskUserQuestionResult(resultString)
    let structuredQuestions = argsDTO?.questions ?? []
    let isStructured = !structuredQuestions.isEmpty
    let timedOut = resultDTO?.timedOut ?? false
    let skipped = resultDTO?.skipped ?? false

    if isStructured {
        let questions = structuredQuestions.enumerated().map { index, question -> AskUserQuestionSummary.Question in
            let fallbackID = "question_\(index + 1)"
            let id = normalizedNonEmpty(question.id) ?? fallbackID
            let answer = resultDTO?.answers?[id]
            let questionSkipped = answer?.skipped ?? skipped
            return AskUserQuestionSummary.Question(
                id: id,
                header: normalizedNonEmpty(question.header),
                question: question.question,
                answer: questionSkipped ? "Skipped" : displayAnswer(from: answer, timedOut: timedOut),
                skipped: questionSkipped
            )
        }
        return AskUserQuestionSummary(
            title: normalizedNonEmpty(argsDTO?.title),
            context: normalizedNonEmpty(argsDTO?.context),
            questions: questions.isEmpty ? [fallbackQuestion()] : questions,
            skipped: skipped,
            timedOut: timedOut,
            isHistoricalScalar: false
        )
    }

    if argsDTO?.question == nil, isSummaryOnlyAskUserResult(resultString) {
        return AskUserQuestionSummary(
            title: nil,
            context: nil,
            questions: [],
            skipped: skipped,
            timedOut: timedOut,
            isHistoricalScalar: false,
            detailsUnavailable: true
        )
    }

    let question = normalizedNonEmpty(argsDTO?.question) ?? "Question"
    let response: String? = {
        if let resultDTO {
            return normalizedNonEmpty(resultDTO.response)
        }
        return normalizedNonEmpty(resultString)
    }()
    let scalarQuestion = AskUserQuestionSummary.Question(
        id: "question",
        header: nil,
        question: question,
        answer: scalarDisplayAnswer(response: response, skipped: skipped, timedOut: timedOut),
        skipped: skipped
    )
    return AskUserQuestionSummary(
        title: nil,
        context: nil,
        questions: [scalarQuestion],
        skipped: skipped,
        timedOut: timedOut,
        isHistoricalScalar: true
    )
}

/// Saved transcripts drop tool args; their persisted result carries the title and questions instead.
private func askUserQuestionArgs(args: String?, result: String?) -> AskUserQuestionArgs? {
    let fromArgs = ToolJSON.decodeResult(AskUserQuestionArgs.self, from: args)
    if fromArgs?.question != nil || fromArgs?.questions?.isEmpty == false {
        return fromArgs
    }
    let fromResult = ToolJSON.decodeResult(AskUserQuestionArgs.self, from: result)
    return fromResult?.questions?.isEmpty == false ? fromResult : fromArgs
}

/// A bare persisted status summary (`summary_only` with no reply fields) has nothing to render as Q&A.
private func isSummaryOnlyAskUserResult(_ result: String?) -> Bool {
    guard let object = parseJSONObject(result) else { return false }
    return object["summary_only"] as? Bool == true
        && object["answers"] == nil
        && object["response"] == nil
        && object["questions"] == nil
}

private func decodeAskUserQuestionResult(_ result: String?) -> AskUserQuestionResult? {
    let direct = ToolJSON.decodeResult(AskUserQuestionResult.self, from: result)
    if direct?.hasResponseFields == true {
        return direct
    }
    // The MCP formatter encloses JSON in a text block. Claude can supply that block's text
    // directly, while Codex can supply it inside a CallTool result envelope.
    let text = ToolJSON.preferredStructuredResultJSON(from: result, requireEnvelope: true) ?? result
    let openingFence = "```json\n"
    let closingFence = "\n```"
    guard let text, text.hasPrefix(openingFence), text.hasSuffix(closingFence) else { return direct }
    let json = String(text.dropFirst(openingFence.count).dropLast(closingFence.count))
    let unfenced = ToolJSON.decodeResult(AskUserQuestionResult.self, from: json)
    return unfenced?.hasResponseFields == true ? unfenced : direct
}

private func normalizedNonEmpty(_ value: String?) -> String? {
    let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    return trimmed.isEmpty ? nil : trimmed
}

private func fallbackQuestion() -> AskUserQuestionSummary.Question {
    AskUserQuestionSummary.Question(
        id: "question",
        header: nil,
        question: "Question",
        answer: nil,
        skipped: false
    )
}

private func displayAnswer(from answer: AskUserQuestionResult.Answer?, timedOut: Bool) -> String? {
    guard let answer else { return timedOut ? "No response (timed out)" : nil }
    if answer.skipped == true {
        return "Skipped"
    }
    let explicitAnswers = answer.answers?.compactMap(normalizedNonEmpty) ?? []
    if !explicitAnswers.isEmpty {
        return explicitAnswers.joined(separator: ", ")
    }
    var parts = answer.selectedOptions?.compactMap(normalizedNonEmpty) ?? []
    if let custom = normalizedNonEmpty(answer.customResponse) {
        parts.append(custom)
    }
    if !parts.isEmpty {
        return parts.joined(separator: ", ")
    }
    return timedOut ? "No response (timed out)" : "No response"
}

private func scalarDisplayAnswer(response: String?, skipped: Bool, timedOut: Bool) -> String {
    if skipped { return "Skipped" }
    if timedOut { return response ?? "Timed out" }
    return response ?? "No response"
}

/// Parse JSON object from a raw JSON string (no markdown handling).
func parseJSONObject(_ jsonString: String?) -> [String: Any]? {
    guard let data = ToolJSON.data(from: jsonString),
          let obj = try? JSONSerialization.jsonObject(with: data),
          let dict = obj as? [String: Any]
    else { return nil }
    return dict
}

func compactSingleLine(_ text: String, maxLength: Int) -> String {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    let singleLine = trimmed.replacingOccurrences(of: "\n", with: " ")
    if singleLine.count <= maxLength {
        return singleLine
    }
    let endIndex = singleLine.index(singleLine.startIndex, offsetBy: maxLength)
    return String(singleLine[..<endIndex]) + "..."
}

enum AgentAssistantLineDerivation {
    struct PreviewSummary: Equatable {
        let lineCount: Int
        let previewText: String
        let displayedLineCount: Int
        let remainingLineCount: Int
        let needsCollapse: Bool
    }

    static func lineCount(upTo limit: Int, in text: String) -> (count: Int, isExact: Bool) {
        var count = 1
        guard limit >= count else {
            return (count, false)
        }

        for char in text where char.isNewline {
            count += 1
            if count > limit {
                return (count, false)
            }
        }
        return (count, true)
    }

    static func previewSummary(for text: String, previewLineCount: Int) -> PreviewSummary {
        let normalizedPreviewLineCount = max(0, previewLineCount)
        let lines = text.components(separatedBy: .newlines)
        return PreviewSummary(
            lineCount: lines.count,
            previewText: lines.prefix(normalizedPreviewLineCount).joined(separator: "\n"),
            displayedLineCount: min(lines.count, normalizedPreviewLineCount),
            remainingLineCount: max(0, lines.count - normalizedPreviewLineCount),
            needsCollapse: lines.count > normalizedPreviewLineCount
        )
    }
}

struct CollapsibleAssistantTranscriptContent: View {
    let text: String
    var bareURLLinkificationPolicy: BareURLLinkificationPolicy = .disabled
    @ObservedObject private var fontScale = FontScaleManager.shared
    private var fontPreset: FontScalePreset {
        fontScale.preset
    }

    @AgentTranscriptDisclosure("CollapsibleAssistantTranscriptContent") private var isExpanded = false
    private let previewLineCount = 10

    private var collapsedPreviewMaxHeight: CGFloat {
        let font = fontPreset.nsFont
        let lineHeight = ceil(font.ascender - font.descender + font.leading)
        return max(lineHeight, 1) * CGFloat(previewLineCount)
    }

    private var lineSummary: AgentAssistantLineDerivation.PreviewSummary {
        #if DEBUG
            let diagnosticsStartMS = AgentTextDerivationPerfDiagnostics.start()
        #endif
        let summary = AgentAssistantLineDerivation.previewSummary(
            for: text,
            previewLineCount: previewLineCount
        )
        #if DEBUG
            AgentTextDerivationPerfDiagnostics.record(
                source: .assistantPreview,
                startMS: diagnosticsStartMS,
                text: text,
                lineCount: summary.lineCount,
                previewLineCount: previewLineCount,
                displayedLineCount: isExpanded ? summary.lineCount : summary.displayedLineCount,
                remainingLineCount: summary.remainingLineCount,
                needsCollapse: summary.needsCollapse,
                expanded: isExpanded,
                didSplitFullArray: false
            )
        #endif
        return summary
    }

    var body: some View {
        let summary = lineSummary
        VStack(alignment: .leading, spacing: 6) {
            if isExpanded || !summary.needsCollapse {
                MarkdownTextView(
                    text: text,
                    isMarkdown: true,
                    allowInteraction: true,
                    bareURLLinkificationPolicy: bareURLLinkificationPolicy
                )
            } else if bareURLLinkificationPolicy.isEnabled, BareURLLinkifier.containsHTTPHTTPSURLSignal(in: summary.previewText) {
                MarkdownTextView(
                    text: summary.previewText,
                    isMarkdown: true,
                    allowInteraction: true,
                    bareURLLinkificationPolicy: bareURLLinkificationPolicy,
                    suppressBareLinksTouchingEndBoundary: true
                )
                .frame(maxHeight: collapsedPreviewMaxHeight, alignment: .top)
                .clipped()
            } else {
                Text(summary.previewText)
                    .font(fontPreset.standardFont)
                    .foregroundColor(.primary)
                    .lineLimit(previewLineCount)
                    .textSelection(.enabled)
            }

            if summary.needsCollapse {
                Button {
                    if isExpanded {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            $isExpanded.wrappedValue = false
                        }
                    } else {
                        $isExpanded.wrappedValue = true
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                            .font(fontPreset.swiftUIFont(sizeAtNormal: 10, weight: .medium))
                        Text(isExpanded ? "Show less" : "Show \(summary.remainingLineCount) more lines")
                            .font(fontPreset.swiftUIFont(sizeAtNormal: 11))
                    }
                    .foregroundColor(.secondary)
                }
                .buttonStyle(.plain)
            }
        }
    }
}

struct AskUserQuestionResultView: View {
    let summary: AskUserQuestionSummary
    @ObservedObject private var fontScale = FontScaleManager.shared
    private var fontPreset: FontScalePreset {
        fontScale.preset
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if summary.detailsUnavailable {
                Text("The questions and answers were not saved with this transcript.")
                    .font(fontPreset.swiftUIFont(sizeAtNormal: 11))
                    .foregroundColor(.secondary)
                    .textSelection(.enabled)
            }
            ForEach(Array(summary.questions.enumerated()), id: \.element.id) { index, question in
                VStack(alignment: .leading, spacing: 5) {
                    HStack(alignment: .top, spacing: 6) {
                        Text(summary.questions.count == 1 ? "Q" : "Q\(index + 1)")
                            .font(fontPreset.swiftUIFont(sizeAtNormal: 10, weight: .bold))
                            .foregroundColor(.secondary)
                            .frame(width: summary.questions.count == 1 ? 14 : 22, alignment: .leading)
                        VStack(alignment: .leading, spacing: 2) {
                            if let header = question.header {
                                Text(header)
                                    .font(fontPreset.swiftUIFont(sizeAtNormal: 11, weight: .medium))
                                    .foregroundColor(.primary)
                            }
                            Text(question.question)
                                .font(fontPreset.standardFont)
                                .foregroundColor(.primary)
                                .lineLimit(3)
                                .textSelection(.enabled)
                        }
                    }

                    HStack(alignment: .top, spacing: 6) {
                        Text("A")
                            .font(fontPreset.swiftUIFont(sizeAtNormal: 10, weight: .bold))
                            .foregroundColor(.secondary)
                            .frame(width: summary.questions.count == 1 ? 14 : 22, alignment: .leading)
                        Text(question.answer ?? "No response")
                            .font(fontPreset.standardFont)
                            .foregroundColor(question.skipped || summary.timedOut ? .secondary : .primary)
                            .lineLimit(3)
                            .textSelection(.enabled)
                    }
                }
            }
        }
    }
}

// MARK: - Shared Components

// CollapsibleUserMessage is now in Common/CollapsibleUserMessage.swift

struct AgentTranscriptCodePreview: View {
    let content: String
    let language: String?
    let previewLineCount: Int
    var allowInteraction = true
    @AgentTranscriptDisclosure("CodePreview") private var isExpanded = false

    var body: some View {
        CollapsibleCodeBlock(
            content: content,
            language: language,
            previewLineCount: previewLineCount,
            allowInteraction: allowInteraction,
            expansion: $isExpanded
        )
    }
}

// MARK: - Tool Result Content View

/// Renders tool result content with markdown support and collapsible preview
struct ToolResultContentView: View {
    let content: String
    let toolName: String?
    let previewLineCount: Int

    @AgentTranscriptDisclosure("ToolResultContentView") private var isExpanded = false
    @ObservedObject private var fontScale = FontScaleManager.shared
    private var fontPreset: FontScalePreset {
        fontScale.preset
    }

    init(content: String, toolName: String? = nil, previewLineCount: Int = 10) {
        self.content = content
        self.toolName = toolName
        self.previewLineCount = previewLineCount
    }

    private var lines: [String] {
        #if DEBUG
            let diagnosticsStartMS = AgentTextDerivationPerfDiagnostics.start()
        #endif
        let derivedLines = content.components(separatedBy: "\n")
        #if DEBUG
            let diagnosticsIsDiff = diagnosticsStartMS == nil ? nil : isDiffContent
            let diagnosticsIsJSON = diagnosticsStartMS == nil ? nil : isJSONContent
            AgentTextDerivationPerfDiagnostics.record(
                source: .toolResultPreview,
                startMS: diagnosticsStartMS,
                text: content,
                lineCount: derivedLines.count,
                previewLineCount: previewLineCount,
                displayedLineCount: isExpanded ? derivedLines.count : min(derivedLines.count, previewLineCount),
                remainingLineCount: max(0, derivedLines.count - previewLineCount),
                needsCollapse: derivedLines.count > previewLineCount,
                expanded: isExpanded,
                toolName: toolName,
                isDiff: diagnosticsIsDiff,
                isJSON: diagnosticsIsJSON,
                didSplitFullArray: true
            )
        #endif
        return derivedLines
    }

    private var needsCollapse: Bool {
        lines.count > previewLineCount
    }

    private var displayContent: String {
        if isExpanded || !needsCollapse {
            return content
        }
        return lines.prefix(previewLineCount).joined(separator: "\n")
    }

    private var remainingLineCount: Int {
        max(0, lines.count - previewLineCount)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Render based on content type
            if isDiffContent {
                // Render diffs with syntax highlighting
                DiffContentView(content: displayContent)
            } else if isJSONContent {
                // Render JSON with formatting
                AgentTranscriptCodePreview(
                    content: prettyPrintJSON(displayContent),
                    language: "json",
                    previewLineCount: previewLineCount
                )
            } else {
                CodeBlock(content: displayContent, allowTextInteraction: true)
            }

            if needsCollapse, !isDiffContent, !isJSONContent {
                messageExpansionButton(isExpanded: $isExpanded, remainingLineCount: remainingLineCount, fontPreset: fontPreset)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    /// Pretty print JSON if possible
    private func prettyPrintJSON(_ jsonString: String) -> String {
        #if DEBUG
            let diagnosticsStartMS = AgentTextDerivationPerfDiagnostics.start()
        #endif
        let output: String
        let didPrettyPrint: Bool
        if let data = jsonString.data(using: .utf8),
           let json = try? JSONSerialization.jsonObject(with: data),
           let prettyData = try? JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted, .sortedKeys]),
           let prettyString = String(data: prettyData, encoding: .utf8)
        {
            output = prettyString
            didPrettyPrint = true
        } else {
            output = jsonString
            didPrettyPrint = false
        }
        #if DEBUG
            AgentTextDerivationPerfDiagnostics.record(
                source: .toolResultJSONPrettyPrint,
                startMS: diagnosticsStartMS,
                text: jsonString,
                toolName: toolName,
                isJSON: true,
                fields: ["prettyPrinted": String(didPrettyPrint)]
            )
        #endif
        return output
    }

    private var looksLikeMarkdown: Bool {
        false
    }

    /// Check if content looks like a diff
    private var isDiffContent: Bool {
        let diffIndicators = [
            "--- a/",
            "+++ b/",
            "@@ ",
            "Unified Diff",
            "### Unified Diff"
        ]
        return diffIndicators.contains { content.contains($0) }
    }

    /// Check if content is JSON
    private var isJSONContent: Bool {
        let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
        return (trimmed.hasPrefix("{") && trimmed.hasSuffix("}")) ||
            (trimmed.hasPrefix("[") && trimmed.hasSuffix("]"))
    }
}

@MainActor
private func messageExpansionButton(
    isExpanded: Binding<Bool>,
    remainingLineCount: @autoclosure () -> Int,
    fontPreset: FontScalePreset
) -> some View {
    Button(action: {
        withAnimation(.easeInOut(duration: 0.2)) {
            isExpanded.wrappedValue.toggle()
        }
    }) {
        HStack(spacing: 4) {
            Image(systemName: isExpanded.wrappedValue ? "chevron.up" : "chevron.down")
                .font(fontPreset.swiftUIFont(sizeAtNormal: 10, weight: .medium))
            Text(isExpanded.wrappedValue ? "Show less" : "Show \(remainingLineCount()) more lines")
                .font(fontPreset.swiftUIFont(sizeAtNormal: 11))
        }
        .foregroundColor(.secondary)
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
    }
    .buttonStyle(PlainButtonStyle())
}

// MARK: - Diff Content View

/// Renders diff content with proper syntax highlighting for additions/deletions
private struct DiffContentView: View {
    let content: String
    @AgentTranscriptDisclosure("DiffContentView") private var isExpanded = false
    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject private var fontScale = FontScaleManager.shared
    private var fontPreset: FontScalePreset {
        fontScale.preset
    }

    private let previewLineCount = 20

    private var lines: [String] {
        #if DEBUG
            let diagnosticsStartMS = AgentTextDerivationPerfDiagnostics.start()
        #endif
        let derivedLines = content.components(separatedBy: "\n")
        #if DEBUG
            AgentTextDerivationPerfDiagnostics.record(
                source: .diffPreview,
                startMS: diagnosticsStartMS,
                text: content,
                lineCount: derivedLines.count,
                previewLineCount: previewLineCount,
                displayedLineCount: isExpanded ? derivedLines.count : min(derivedLines.count, previewLineCount),
                remainingLineCount: max(0, derivedLines.count - previewLineCount),
                needsCollapse: derivedLines.count > previewLineCount,
                expanded: isExpanded,
                isDiff: true,
                didSplitFullArray: true
            )
        #endif
        return derivedLines
    }

    private var needsCollapse: Bool {
        lines.count > previewLineCount
    }

    private var displayLines: [String] {
        if isExpanded || !needsCollapse {
            return lines
        }
        return Array(lines.prefix(previewLineCount))
    }

    private var remainingLineCount: Int {
        max(0, lines.count - previewLineCount)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ScrollView(.horizontal, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(displayLines.enumerated()), id: \.offset) { _, line in
                        diffLine(line)
                    }
                }
            }
            .semanticTextDirection(.dedicatedLeftToRight)
            .font(fontPreset.swiftUIFont(sizeAtNormal: 11, design: .monospaced))
            .padding(8)
            .background(Color(nsColor: .textBackgroundColor).opacity(0.5))
            .cornerRadius(6)

            if needsCollapse {
                messageExpansionButton(isExpanded: $isExpanded, remainingLineCount: remainingLineCount, fontPreset: fontPreset)
            }
        }
    }

    private func diffLine(_ line: String) -> some View {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        let foreground: Color
        let background: Color
        let weight: Font.Weight
        if trimmed.hasPrefix("+") && !trimmed.hasPrefix("+++") {
            foreground = .green
            background = .green.opacity(0.1)
            weight = .regular
        } else if trimmed.hasPrefix("-") && !trimmed.hasPrefix("---") {
            foreground = .red
            background = .red.opacity(0.1)
            weight = .regular
        } else if trimmed.hasPrefix("@@") {
            foreground = .cyan
            background = .cyan.opacity(0.1)
            weight = .regular
        } else if trimmed.hasPrefix("---") || trimmed.hasPrefix("+++") {
            foreground = .secondary
            background = .clear
            weight = .medium
        } else {
            foreground = .primary.opacity(0.8)
            background = .clear
            weight = .regular
        }

        // SwiftUI's layout direction anchors the row, but its Text still resolves the
        // first strong character. Give the diff marker its own column.
        let hasMarker = line.first.map { "+- ".contains($0) } ?? false
        return HStack(spacing: 0) {
            if hasMarker {
                Text(verbatim: String(line.prefix(1)))
            }
            Text(verbatim: String(line.dropFirst(hasMarker ? 1 : 0)))
        }
        .fontWeight(weight)
        .foregroundStyle(foreground)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(background)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: line))
    }
}

// MARK: - Tagged Files Badge

/// Compact badge showing attached file name(s) in a user message bubble.
/// Shows the file name for a single file, or "+N files attached" for multiple.
struct TaggedFilesBadge: View {
    let attachments: [AgentTaggedFileAttachment]
    @ObservedObject private var fontScale = FontScaleManager.shared
    private var fontPreset: FontScalePreset {
        fontScale.preset
    }

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: "paperclip")
                .font(fontPreset.swiftUIFont(sizeAtNormal: 9, weight: .semibold))
            Text(label)
                .font(fontPreset.swiftUIFont(sizeAtNormal: 11, weight: .medium))
                .lineLimit(1)
        }
        .foregroundStyle(.secondary)
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(Color.secondary.opacity(0.1))
        .clipShape(Capsule())
    }

    private var label: String {
        switch attachments.count {
        case 1:
            attachments[0].displayName
        default:
            "+\(attachments.count) files attached"
        }
    }
}

// MARK: - Preview

#if DEBUG
    struct AgentMessageBubble_Previews: PreviewProvider {
        static var previews: some View {
            ScrollView {
                VStack(spacing: 12) {
                    AgentMessageBubble(item: .user("Hello, can you help me with my code?"), windowID: 0)

                    AgentMessageBubble(item: .assistant("Of course! I'd be happy to help. What would you like to work on?"), windowID: 0)

                    AgentMessageBubble(item: .toolCall(name: "read_file", argsJSON: "{\"path\": \"/src/main.swift\"}"), windowID: 0)

                    AgentMessageBubble(item: .toolResult(name: "read_file", resultJSON: "import Foundation\n\nfunc main() {\n    print(\"Hello\")\n}"), windowID: 0)

                    AgentMessageBubble(item: .system("Agent started"), windowID: 0)

                    AgentMessageBubble(item: .error("Failed to read file: Permission denied"), windowID: 0)

                    AgentMessageBubble(item: .thinking("Analyzing the codebase..."), windowID: 0)
                }
                .padding()
            }
            .frame(width: 500, height: 600)
        }
    }
#endif
