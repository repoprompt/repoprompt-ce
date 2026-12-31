import RepoPromptACPProviders
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptDesignSystem
import RepoPromptSettingsCore
import RepoPromptWorkspaceContext

//
//  AgentInputBar.swift
//  RepoPrompt
//
//  Input bar for Agent Mode with shared send/cancel controls.
//  Uses ComposerChrome for the floating bubble container.
//

import AppKit
import Combine
import RepoPromptInstrumentation
import SwiftUI
import UniformTypeIdentifiers

struct AgentComposerActions {
    enum Submission {
        case accepted(Task<AgentModeViewModel.UserTurnSubmissionResult, Never>)
        case rejected(AgentSessionComposerSubmitClaimRejection)
    }

    /// Only unbound human drafts use this. Existing sessions send through their writer.
    var submitDraft: ((String) async -> AgentModeViewModel.UserTurnSubmissionResult)?
    var sendTitle: String?
    /// Retained closures must refresh when an unbound draft changes destination without changing ID.
    var presentationIdentity: AnyHashable?
    var prepareReprompt: (AgentComposerSubmitTarget, String, _ allowsNewRewrite: Bool) -> Bool = { _, _, _ in false }
    enum QueueIntent {
        case explicit, returnPreference, providerFollowUp
    }

    var canSteerMessage: (AgentComposerSubmitTarget) -> Bool = { _ in false }
    var queueMessage: (AgentComposerSubmitTarget, String, QueueIntent) -> AgentModeViewModel.QueueComposerMessageResult = { _, _, _ in .notEligible }
    var cancelQueuedMessage: (_ tabID: UUID, _ id: UUID) -> Bool = { _, _ in false }
    var promoteQueuedMessage: (_ tabID: UUID, _ id: UUID) -> AgentModeViewModel.UserTurnSubmissionResult = { _, _ in .blocked(message: "") }
    var toggleComputerUse: (UUID, ObjectIdentifier) async -> Void = { _, _ in }
    let storeDraft: (_ tabID: UUID, _ text: String, _ acknowledgedSequence: UInt64) -> Void
    let loadDraft: (_ tabID: UUID) -> AgentComposerDraftSnapshot
    let send: (_ attempt: AgentComposerSubmitAttempt, _ text: String) -> Submission
    let cancelRun: (_ target: AgentRunCancelTarget) async -> Void
    let cancelBackground: (_ target: OracleBackgroundCancelTarget) async -> Void
    let cancelRouting: (_ tabID: UUID) async -> Void
    var beginAttachmentPaste: (UUID) -> AgentRuntimeSubscription? = { _ in nil }
    let prepareFileAttachment: (_ tabID: UUID) -> (([URL]) async -> Void)?
    var acknowledgeAttachmentNotice: (AgentImageAttachmentNoticeProps) -> Void = { _ in }
    let removePendingAttachment: (_ tabID: UUID, _ attachmentID: UUID) -> Void
    let commitTaggedFile: (_ tabID: UUID, _ suggestion: MentionSuggestion, _ displayName: String) -> Void
    let removeTaggedFile: (_ tabID: UUID, _ attachmentID: UUID) -> Void
    let agentWorkspaceLookupContext: (_ tabID: UUID?) async -> WorkspaceLookupContext
    let slashSkillSuggestions: (_ query: String) async -> [MentionSuggestion]
    let modelMentionCandidates: (AgentProviderKind?) -> [AgentModelTagCandidate]
    let modelOptions: (_ agent: AgentProviderKind, _ includeClaudeEffortVariants: Bool) -> [AgentModelOption]
    let canSelectAgentInCurrentChat: (_ agent: AgentProviderKind) -> Bool
    let selectAgentModel: (_ agent: AgentProviderKind, _ rawModel: String) -> Void
    var reviewAgentModel: (_ agent: AgentProviderKind, _ rawModel: String, _ cursorParameterIntent: AgentModeViewModel.ProviderSwitchCursorParameterIntent?) -> Bool = { _, _, _ in false }
    let reasoningEffortOptionsForCurrentSelection: () -> [CodexReasoningEffort]
    let selectReasoningEffort: (_ effort: CodexReasoningEffort?) -> Void
    let selectACPModelParameter: (_ target: ACPModelParameterSelection, _ openCodeDiscoveryKey: OpenCodeACPModelParameterKey?) -> Void
    var clearCursorModelParameter: (ACPModelParameterIdentity) -> Void = { _ in }
    var canMutateCursorModel: (_ tabID: UUID?) -> Bool = { _ in false }
    let setAutoEditEnabled: (_ enabled: Bool) -> Void
    let setProviderPermissionLevel: (_ id: AgentProviderPermissionLevelID) -> Void
    let applyCodexToolSettingMutation: (_ mutation: CodexToolSettingMutation) -> Void
    let applyClaudeToolSettingMutation: (_ mutation: ClaudeToolSettingMutation) -> Void
    let setClaudeEffortLevel: (_ level: ClaudeCodeEffortLevel) -> Void
    let openCLIProvidersSettings: () -> Void
}

struct AgentProviderSwitchComposerGeometry: Equatable {
    private static let bannerVisibilityThreshold: CGFloat = 0.5
    private static let statusPillOverlap: CGFloat = 8

    let bannerHeight: CGFloat
    let rawOverflow: CGFloat
    let composerOnlyInset: CGFloat
    let composerOnlyClearance: CGFloat
    let statusPillHeight: CGFloat

    var hasBanner: Bool {
        bannerHeight >= Self.bannerVisibilityThreshold
    }

    var effectiveComposerInset: CGFloat {
        hasBanner ? bannerHeight + bannerGap : composerOnlyInset
    }

    var effectiveTranscriptClearance: CGFloat {
        hasBanner ? effectiveComposerInset + AgentComposerView.transcriptBottomExtraPadding : composerOnlyClearance
    }

    var bannerGap: CGFloat {
        guard hasBanner else { return 0 }
        let statusPillTopOverflow = composerOnlyInset - Self.statusPillOverlap + statusPillHeight
        return max(rawOverflow, statusPillTopOverflow)
    }

    var statusPillBottomPadding: CGFloat {
        AgentInputBar.footerHeight + ComposerChrome<EmptyView, EmptyView>.baseBarHeight + composerOnlyInset - Self.statusPillOverlap
    }

    init(
        bannerHeight: CGFloat,
        rawOverflow: CGFloat,
        composerOnlyInset: CGFloat,
        composerOnlyClearance: CGFloat,
        statusPillHeight: CGFloat
    ) {
        self.bannerHeight = max(0, bannerHeight.isFinite ? bannerHeight : 0)
        self.rawOverflow = max(0, rawOverflow.isFinite ? rawOverflow : 0)
        self.composerOnlyInset = max(0, composerOnlyInset.isFinite ? composerOnlyInset : 0)
        self.composerOnlyClearance = max(0, composerOnlyClearance.isFinite ? composerOnlyClearance : 0)
        self.statusPillHeight = max(0, statusPillHeight.isFinite ? statusPillHeight : 0)
    }
}

struct AgentInputBar: View {
    @Environment(\.agentModePerfRecorder) private var perfRecorder
    let agentModeVM: AgentModeViewModel?
    let composerUI: AgentComposerUIStore
    let statusPillsUI: AgentStatusPillsUIStore
    let openContextDrawerFiles: () -> Void
    let oracleViewModel: OracleViewModel?
    let promptManager: PromptViewModel?
    let workspaceSearchService: WorkspaceSearchService?
    let selectionCoordinator: WorkspaceSelectionCoordinator?
    let runtimeVM: AgentRuntimeSidebarViewModel?
    let windowID: Int
    let currentTabID: UUID?
    var subject = AgentComposerSubject.currentTab
    var actionsOverride: AgentComposerActions?
    var ownerIsCurrent: @MainActor () -> Bool = { true }
    var projectChip: AnyView?
    var selectWorkflowOverride: ((AgentWorkflowDefinition?) -> Void)?

    @Binding var resetTextFieldTrigger: Bool
    @Binding var composerBottomInset: CGFloat
    @Binding var transcriptBottomClearance: CGFloat

    @FocusState var isFocused: Bool
    @State private var detachedRepromptStore = AgentRepromptUIStore()
    @State private var providerSwitchBannerHeight: CGFloat = 0
    @State private var composerOnlyBottomInset: CGFloat = 0
    @State private var composerOnlyBottomClearance: CGFloat = 0
    @State private var composerBubbleTopOverflow: CGFloat = 0
    @State private var statusPillHeight: CGFloat = 0

    /// Height of the footer spacing below the composer chrome
    static let footerHeight: CGFloat = 28

    private var composerPlaceholderText: String {
        if let stagedSlashCommand = statusPillsUI.snapshot.stagedSlashCommand {
            switch stagedSlashCommand.action {
            case .setObjective where stagedSlashCommand.appliesSelectedWorkflowContext:
                return "Describe the Codex goal — selected workflow context will be included."
            case .setObjective:
                return "Describe the Codex goal..."
            case .show, .pause, .resume, .clear:
                return "Press Return to run the Codex goal command."
            }
        }
        if let workflow = statusPillsUI.snapshot.selectedWorkflow {
            if let builtIn = workflow.builtInWorkflow {
                return builtIn.composerGuidanceText
            }
            if let description = workflow.descriptionText?.trimmingCharacters(in: .whitespacesAndNewlines), !description.isEmpty {
                return description
            }
        }
        return "Send a message..."
    }

    var body: some View {
        #if DEBUG
            let _ = perfRecorder.increment("ui.body.inputBar")
        #endif
        let bannerViewModel = subject.isDraft ? nil : agentModeVM
        let geometry = AgentProviderSwitchComposerGeometry(
            bannerHeight: bannerViewModel == nil ? 0 : providerSwitchBannerHeight,
            rawOverflow: composerBubbleTopOverflow,
            composerOnlyInset: composerOnlyBottomInset,
            composerOnlyClearance: composerOnlyBottomClearance,
            statusPillHeight: statusPillHeight
        )
        AgentProviderSwitchPresentation(
            viewModel: bannerViewModel,
            tabID: currentTabID,
            content: composer,
            bannerGap: geometry.bannerGap,
            bannerHeight: $providerSwitchBannerHeight
        )
        .disabled(composerUI.isConfiguring)
        .onChange(of: geometry.effectiveComposerInset) { _, inset in composerBottomInset = inset }
        .onChange(of: geometry.effectiveTranscriptClearance) { _, clearance in transcriptBottomClearance = clearance }
        .overlay(alignment: .bottom) {
            statusPills
                .onGeometryChange(for: CGFloat.self) { proxy in
                    proxy.size.height.rounded(.up)
                } action: { height in
                    statusPillHeight = height
                }
                .padding(.bottom, geometry.statusPillBottomPadding)
        }
    }

    private var composer: some View {
        AgentComposerView(
            props: composerUI.props,
            placeholderText: composerPlaceholderText,
            actions: composerActions,
            promptManager: promptManager,
            workspaceSearchService: workspaceSearchService,
            selectionCoordinator: selectionCoordinator,
            windowID: windowID,
            currentTabID: currentTabID,
            repromptViewModel: subject.isDraft ? nil : agentModeVM,
            subject: subject,
            repromptStore: agentModeVM?.repromptUIStore ?? detachedRepromptStore,
            pendingSubmissionStore: composerUI,
            resetTextFieldTrigger: $resetTextFieldTrigger,
            composerBottomInset: $composerOnlyBottomInset,
            transcriptBottomClearance: $composerOnlyBottomClearance,
            bubbleTopOverflow: $composerBubbleTopOverflow,
            isFocused: _isFocused
        )
        .equatable()
    }

    private var composerActions: AgentComposerActions {
        actionsOverride ?? AgentComposerActions.make(vm: agentModeVM!, subject: subject, composerUI: composerUI, windowID: windowID, isCurrent: ownerIsCurrent, openInWorkspace: openContextDrawerFiles)
    }

    @ViewBuilder
    private var statusPills: some View {
        #if DEBUG
            let _ = perfRecorder.increment("ui.body.inputBar.statusPills")
        #endif
        AgentStatusPillsRow(
            agentModeVM: agentModeVM,
            statusPillsUI: statusPillsUI,
            computerUse: composerUI.props.computerUse,
            computerUseTarget: composerUI.props.submitTarget,
            toggleComputerUse: composerActions.toggleComputerUse,
            openContextDrawerFiles: openContextDrawerFiles,
            oracleViewModel: oracleViewModel,
            promptManager: promptManager,
            selectionCoordinator: selectionCoordinator,
            runtimeVM: runtimeVM,
            windowID: windowID,
            subject: subject, projectChip: projectChip,
            setAutoEdit: composerActions.setAutoEditEnabled,
            selectWorkflow: { workflow in
                if let selectWorkflowOverride { selectWorkflowOverride(workflow) }
                else if subject.isCurrent { agentModeVM?.selectWorkflow(workflow) }
                else { agentModeVM?.selectWorkflow(workflow, tabID: currentTabID) }
            }
        )
        .padding(.horizontal, 28)
        .disabled(composerUI.hasPendingSubmission(tabID: currentTabID))
    }
}

enum AgentFileMentionText {
    static func attachmentDisplayName(for suggestion: MentionSuggestion) -> String {
        let trimmedPath = suggestion.relativePath.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedPath.isEmpty {
            return trimmedPath
        }
        return suggestion.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func removingTaggedMention(
        displayName: String,
        relativePath: String,
        from text: String,
        isEligibleModel: (String) -> Bool
    ) -> String {
        guard !text.isEmpty else { return text }
        var candidates: [String] = []
        appendNonEmpty(displayName, to: &candidates)
        appendNonEmpty(relativePath, to: &candidates)
        guard !candidates.isEmpty else { return text }

        let paths = candidates.map { AgentUserTurnPreparationPolicy.escapePathForAtCommand($0) }
        let reduced = paths.reduce(text) { removingTaggedPath($1, from: $0) }
        // A restored draft may also have a legacy file token. If both spellings
        // occur, protect the plain one only when it names a current model.
        return paths.filter { $0.contains("\\:") }.reduce(reduced) { result, path in
            let legacy = path.replacingOccurrences(of: "\\:", with: ":")
            let remaining = removingTaggedPath(legacy, from: result)
            if reduced != text, remaining != result, isEligibleModel(legacy) { return result }
            return remaining
        }
    }

    private static func appendNonEmpty(_ value: String, to candidates: inout [String]) {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !candidates.contains(trimmed) else { return }
        candidates.append(trimmed)
    }

    private static func removingTaggedPath(_ escapedPath: String, from text: String) -> String {
        // Consume one trailing horizontal space after the token when present.
        // `FileTagMentionHelper.commitHighlighted` inserts mentions as "@path " and without
        // consuming that space explicit chip removal would leave a visible gap.
        let pattern = "(?<!\\S)@\(NSRegularExpression.escapedPattern(for: escapedPath))(?=$|\\s)[ \\t]?"
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return text }
        let range = NSRange(location: 0, length: (text as NSString).length)
        let reduced = regex.stringByReplacingMatches(in: text, options: [], range: range, withTemplate: "")
        guard reduced != text else { return text }
        return reduced.replacingOccurrences(of: "[ \\t]{2,}", with: " ", options: .regularExpression)
    }
}

struct AgentAttachmentIntake {
    struct Prepared: Equatable {
        let url: URL
        let isTemporary: Bool
    }

    private let fileManager: FileManager
    private let temporaryRoot: URL
    private let preferredImageTypes: [UTType] = [.png, .jpeg, .heic, .heif, .gif, .bmp, .tiff]

    init(fileManager: FileManager = .default, temporaryRoot: URL? = nil) {
        self.fileManager = fileManager
        self.temporaryRoot = temporaryRoot
            ?? MCPFilesystemConstants.identity.temporaryRootURL(fileManager: fileManager)
            .appendingPathComponent("AgentAttachmentInput", isDirectory: true)
    }

    /// Files copied from Finder or any file URL on the pasteboard come first; raw image data, such as a
    /// screenshot, is the fallback. Plain text is never read as a reference to a file.
    func preparedAttachments(from pasteboard: NSPasteboard) -> [Prepared] {
        let files = preparedFileURLs(from: pasteboard)
        if !files.isEmpty {
            return files
        }

        var prepared = preparedImageDataRepresentations(from: pasteboard)
        if prepared.isEmpty {
            prepared = preparedNSImageObjects(from: pasteboard)
        }

        return deduplicated(prepared)
    }

    func shouldConsumePasteAsAttachment(from pasteboard: NSPasteboard) -> Bool {
        if !AttachmentPasteboard.regularFileURLs(in: pasteboard).isEmpty {
            return true
        }
        if hasExplicitImagePasteboardType(in: pasteboard) {
            return true
        }
        return shouldConsumeNSImageReadablePasteboard(pasteboard)
    }

    /// Build the same per-item intake used by SwiftUI. A file representation wins only within
    /// its own item; a separate raw-image item must not disappear beside file URL items.
    func dropProviders(from pasteboard: NSPasteboard) -> [NSItemProvider] {
        (pasteboard.pasteboardItems ?? []).compactMap { item in
            if item.types.contains(.fileURL) {
                let value: NSSecureCoding = if let data = item.data(forType: .fileURL) {
                    data as NSData
                } else {
                    (item.string(forType: .fileURL) ?? "") as NSString
                }
                return NSItemProvider(item: value, typeIdentifier: UTType.fileURL.identifier)
            }
            guard let identifier = bestImageTypeIdentifier(from: item.types.map(\.rawValue)) else { return nil }
            let data = item.data(forType: NSPasteboard.PasteboardType(identifier)) ?? Data()
            let canonical = canonicalImageType(forIdentifier: identifier)?.identifier ?? identifier
            return NSItemProvider(item: data as NSData, typeIdentifier: canonical)
        }
    }

    func loadPreparedAttachments(
        from providers: [NSItemProvider],
        completion: @escaping (_ prepared: [Prepared], _ failures: [AgentAttachmentFailure]) -> Void
    ) -> Bool {
        let candidates = providers.filter {
            $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier)
                || bestImageTypeIdentifier(from: $0.registeredTypeIdentifiers) != nil
        }
        guard !candidates.isEmpty else {
            return false
        }

        let lockQueue = DispatchQueue(label: "AgentAttachmentIntake.lock")
        let group = DispatchGroup()
        var prepared: [Prepared] = []
        var failures: [AgentAttachmentFailure] = []

        func fail(_ fileName: String, _ reason: String) {
            lockQueue.sync {
                failures.append(AgentAttachmentFailure(fileName: fileName, reason: reason))
            }
        }

        func appendImageData(from provider: NSItemProvider, typeIdentifier: String) {
            provider.loadDataRepresentation(forTypeIdentifier: typeIdentifier) { data, _ in
                defer { group.leave() }
                guard let data, !data.isEmpty,
                      let fileURL = try? writeTemporaryImageData(data, typeIdentifier: typeIdentifier)
                else {
                    fail(provider.suggestedName ?? "image", "The dropped image could not be read.")
                    return
                }
                lockQueue.sync {
                    prepared.append(Prepared(url: fileURL, isTemporary: true))
                }
            }
        }

        for provider in candidates {
            if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                group.enter()
                provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                    let fileURL = droppedFileURL(from: item)
                    if let fileURL, AttachmentPasteboard.isRegularFile(fileURL) {
                        lockQueue.sync {
                            prepared.append(Prepared(url: fileURL.standardizedFileURL, isTemporary: false))
                        }
                        group.leave()
                        return
                    }

                    guard let imageTypeIdentifier = bestImageTypeIdentifier(from: provider.registeredTypeIdentifiers) else {
                        if let fileURL {
                            fail(
                                fileURL.lastPathComponent,
                                AttachmentPasteboard.isDirectory(fileURL)
                                    ? AgentAttachmentStore.Error.sourceIsNotFile.localizedDescription
                                    : "The item is not a regular file."
                            )
                        } else {
                            fail(provider.suggestedName ?? "dropped item", "The dropped item could not be read.")
                        }
                        group.leave()
                        return
                    }
                    appendImageData(from: provider, typeIdentifier: imageTypeIdentifier)
                }
                continue
            }

            guard let imageTypeIdentifier = bestImageTypeIdentifier(from: provider.registeredTypeIdentifiers) else {
                continue
            }
            group.enter()
            appendImageData(from: provider, typeIdentifier: imageTypeIdentifier)
        }

        group.notify(queue: .main) {
            lockQueue.sync {
                let deduplicatedPrepared = deduplicated(prepared)
                let reportedFailures = failures
                DispatchQueue.main.async {
                    completion(deduplicatedPrepared, reportedFailures)
                }
            }
        }
        return true
    }

    func cleanupTemporaryFiles(_ prepared: [Prepared]) {
        let temporaryPrefix = temporaryRoot.path + "/"
        for entry in prepared where entry.isTemporary {
            let standardized = entry.url.standardizedFileURL
            guard standardized.path.hasPrefix(temporaryPrefix) else { continue }
            try? fileManager.removeItem(at: standardized)
        }
    }

    private func writeTemporaryImageData(_ data: Data, typeIdentifier: String) throws -> URL {
        try fileManager.createDirectory(at: temporaryRoot, withIntermediateDirectories: true)
        let fileExtension = (UTType(typeIdentifier)?.preferredFilenameExtension ?? "png")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let destinationURL = temporaryRoot
            .appendingPathComponent("pasted-image-\(UUID().uuidString)")
            .appendingPathExtension(fileExtension.isEmpty ? "png" : fileExtension)
        try data.write(to: destinationURL, options: .atomic)
        return destinationURL
    }

    private func bestImageTypeIdentifier(from identifiers: [String]) -> String? {
        let imageIdentifiers = identifiers.compactMap { identifier -> (raw: String, canonical: UTType)? in
            guard let canonical = canonicalImageType(forIdentifier: identifier) else { return nil }
            return (identifier, canonical)
        }
        guard !imageIdentifiers.isEmpty else { return nil }

        for preferred in preferredImageTypes {
            if let match = imageIdentifiers.first(where: { $0.canonical == preferred }) {
                return match.raw
            }
        }
        return imageIdentifiers.first?.raw
    }

    private func bestImagePasteboardType(from types: [NSPasteboard.PasteboardType]) -> NSPasteboard.PasteboardType? {
        imagePasteboardTypeCandidates(from: types).first
    }

    private func imagePasteboardTypeCandidates(from types: [NSPasteboard.PasteboardType]) -> [NSPasteboard.PasteboardType] {
        let imageTypes = types.compactMap { type -> (raw: NSPasteboard.PasteboardType, canonical: UTType)? in
            guard let canonical = canonicalImageType(forPasteboardType: type) else { return nil }
            return (type, canonical)
        }
        guard !imageTypes.isEmpty else { return [] }

        var ordered: [NSPasteboard.PasteboardType] = []
        for preferred in preferredImageTypes {
            for candidate in imageTypes where candidate.canonical == preferred {
                if !ordered.contains(candidate.raw) {
                    ordered.append(candidate.raw)
                }
            }
        }
        for candidate in imageTypes where !ordered.contains(candidate.raw) {
            ordered.append(candidate.raw)
        }
        return ordered
    }

    private func canonicalImageType(forIdentifier identifier: String) -> UTType? {
        ImagePasteboardTypes.canonicalImageType(forIdentifier: identifier)
    }

    private func canonicalImageType(forPasteboardType type: NSPasteboard.PasteboardType) -> UTType? {
        canonicalImageType(forIdentifier: type.rawValue)
    }

    private func preparedImageDataRepresentations(from pasteboard: NSPasteboard) -> [Prepared] {
        var prepared: [Prepared] = []

        for item in pasteboard.pasteboardItems ?? [] {
            guard let representation = firstImageDataRepresentation(in: item),
                  let fileURL = try? writeTemporaryImageData(
                      representation.data,
                      typeIdentifier: representation.typeIdentifier
                  )
            else { continue }
            prepared.append(Prepared(url: fileURL, isTemporary: true))
        }

        if prepared.isEmpty,
           let representation = firstImageDataRepresentation(in: pasteboard),
           let fileURL = try? writeTemporaryImageData(
               representation.data,
               typeIdentifier: representation.typeIdentifier
           )
        {
            prepared.append(Prepared(url: fileURL, isTemporary: true))
        }

        return prepared
    }

    private func preparedNSImageObjects(from pasteboard: NSPasteboard) -> [Prepared] {
        guard let images = pasteboard.readObjects(forClasses: [NSImage.self], options: nil) as? [NSImage] else {
            return []
        }

        var prepared: [Prepared] = []
        for image in images {
            guard let representation = imageDataRepresentation(from: image),
                  let fileURL = try? writeTemporaryImageData(
                      representation.data,
                      typeIdentifier: representation.typeIdentifier
                  )
            else { continue }
            prepared.append(Prepared(url: fileURL, isTemporary: true))
        }
        return prepared
    }

    private func firstImageDataRepresentation(
        in item: NSPasteboardItem
    ) -> (data: Data, typeIdentifier: String)? {
        for pasteboardType in imagePasteboardTypeCandidates(from: item.types) {
            guard let data = item.data(forType: pasteboardType), !data.isEmpty else { continue }
            let typeIdentifier = canonicalImageType(forPasteboardType: pasteboardType)?.identifier ?? pasteboardType.rawValue
            return (data, typeIdentifier)
        }
        return nil
    }

    private func firstImageDataRepresentation(
        in pasteboard: NSPasteboard
    ) -> (data: Data, typeIdentifier: String)? {
        guard let types = pasteboard.types else { return nil }
        for pasteboardType in imagePasteboardTypeCandidates(from: types) {
            guard let data = pasteboard.data(forType: pasteboardType), !data.isEmpty else { continue }
            let typeIdentifier = canonicalImageType(forPasteboardType: pasteboardType)?.identifier ?? pasteboardType.rawValue
            return (data, typeIdentifier)
        }
        return nil
    }

    private func imageDataRepresentation(from image: NSImage) -> (data: Data, typeIdentifier: String)? {
        guard let tiffData = image.tiffRepresentation, !tiffData.isEmpty else {
            return nil
        }
        if let bitmap = NSBitmapImageRep(data: tiffData),
           let pngData = bitmap.representation(using: .png, properties: [:]),
           !pngData.isEmpty
        {
            return (pngData, UTType.png.identifier)
        }
        return (tiffData, UTType.tiff.identifier)
    }

    private func preparedFileURLs(from pasteboard: NSPasteboard) -> [Prepared] {
        deduplicated(
            AttachmentPasteboard.regularFileURLs(in: pasteboard).map { Prepared(url: $0, isTemporary: false) }
        )
    }

    private func shouldConsumeNSImageReadablePasteboard(_ pasteboard: NSPasteboard) -> Bool {
        guard pasteboard.canReadObject(forClasses: [NSImage.self], options: nil) else {
            return false
        }
        let plainString = pasteboard.string(forType: .string) ?? ""
        return plainString.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func hasExplicitImagePasteboardType(in pasteboard: NSPasteboard) -> Bool {
        if let types = pasteboard.types,
           bestImagePasteboardType(from: types) != nil
        {
            return true
        }
        for item in pasteboard.pasteboardItems ?? [] {
            if bestImagePasteboardType(from: item.types) != nil {
                return true
            }
        }
        return false
    }

    private func droppedFileURL(from item: NSSecureCoding?) -> URL? {
        if let data = item as? Data {
            return URL(dataRepresentation: data, relativeTo: nil)
        }
        if let url = item as? URL {
            return url
        }
        if let nsURL = item as? NSURL {
            return nsURL as URL
        }
        if let string = item as? String, let url = URL(string: string), url.isFileURL {
            return url
        }
        return nil
    }

    private func deduplicated(_ prepared: [Prepared]) -> [Prepared] {
        var seenPaths: Set<String> = []
        var result: [Prepared] = []
        for entry in prepared {
            let path = entry.url.standardizedFileURL.path
            guard !seenPaths.contains(path) else { continue }
            seenPaths.insert(path)
            result.append(entry)
        }
        return result
    }
}
