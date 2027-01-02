import RepoPromptDesignSystem
import RepoPromptWorkspaceContext
import SwiftUI

func presentedSelectedContextCount(
    authoritativeRowCount: Int?,
    isSwitchBlankingRows: Bool
) -> Int? {
    guard !isSwitchBlankingRows else { return nil }
    return authoritativeRowCount
}

func agentContextFilesShouldResetModel(
    previousIdentity: AgentSelectedFilesModelIdentity,
    currentIdentity: AgentSelectedFilesModelIdentity
) -> Bool {
    previousIdentity.mutationRoute != currentIdentity.mutationRoute
}

func agentContextFilesCanMutateCurrentModel(
    isSwitchBlankingRows: Bool,
    isSwitchingComposeTab: Bool,
    canMutateDisplayedModel: Bool,
    sourceTabID: UUID?,
    activeTabID: UUID?
) -> Bool {
    !isSwitchBlankingRows
        && !isSwitchingComposeTab
        && canMutateDisplayedModel
        && sourceTabID != nil
        && sourceTabID == activeTabID
}

func agentContextFilesReviewMutationIsFenced(
    pendingIdentities: Set<WorkspaceSelectionIdentity>,
    targetIdentity: WorkspaceSelectionIdentity?
) -> Bool {
    targetIdentity.map(pendingIdentities.contains) ?? false
}

func agentContextFileBrowseRouteProof(
    activeIdentity: WorkspaceSelectionIdentity?,
    sourceTabID: UUID?,
    lookupContext: WorkspaceLookupContext
) -> AgentContextFileBrowseRouteProof? {
    guard let activeIdentity, activeIdentity.tabID == sourceTabID else { return nil }
    return AgentContextFileBrowseRouteProof(identity: activeIdentity, lookupContext: lookupContext)
}

func agentContextFileBrowseShouldTerminateForTargetChange(
    isBrowseActive: Bool,
    hasMutationTarget: Bool,
    sessionMatchesTarget: Bool
) -> Bool {
    isBrowseActive && (!hasMutationTarget || !sessionMatchesTarget)
}

struct AgentContextDrawerFilesTab: View, AgentContextDrawerModelRefreshing {
    @Bindable var detailStore: AgentContextDrawerDetailStore
    let modelCoordinator: AgentSelectedFilesModelCoordinator
    let exportContext: AgentContextExportViewContext
    let renderSnapshot: AgentContextExportRenderSnapshot
    let isSwitchBlankingRows: Bool

    let browseModel: AgentContextFileBrowseModel
    @Environment(\.repoPromptFontScalePreset) private var fontPreset
    @State private var previewCoordinator = AgentSelectedFilePreviewLoadCoordinator()
    @State private var browseEntryTask: Task<Void, Never>?

    private var currentModel: AgentContextExportModel? {
        modelCoordinator.model
    }

    private var isSwitchHidingRows: Bool {
        isSwitchBlankingRows && !modelCoordinator.displayedModelMatches(renderSnapshot.modelRequestIdentity)
    }

    private var rows: [AgentContextExportRow] {
        isSwitchHidingRows ? [] : modelCoordinator.rowSplit.rows
    }

    private var selectedContextCount: Int? {
        let authoritativeRowCount = modelCoordinator.displayedModelMatches(renderSnapshot.modelRequestIdentity)
            ? modelCoordinator.rowSplit.rows.count
            : nil
        return presentedSelectedContextCount(
            authoritativeRowCount: authoritativeRowCount,
            isSwitchBlankingRows: isSwitchBlankingRows
        )
    }

    private var isResolvingWithoutModel: Bool {
        modelCoordinator.isLoading && currentModel == nil
    }

    private var trimmedFilterText: String {
        detailStore.fileFilterText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var hasActiveFilter: Bool {
        !trimmedFilterText.isEmpty
    }

    private var filteredRows: [AgentContextExportRow] {
        let query = trimmedFilterText
        guard !query.isEmpty else { return rows }
        return rows.filter { row in
            row.displayName.localizedCaseInsensitiveContains(query)
                || row.displayPath.localizedCaseInsensitiveContains(query)
                || row.rootDisplayName.localizedCaseInsensitiveContains(query)
                || (row.physicalPath?.localizedCaseInsensitiveContains(query) ?? false)
                || (row.directoryDisplay?.localizedCaseInsensitiveContains(query) ?? false)
        }
    }

    private var sortedRows: [AgentContextExportRow] {
        detailStore.selectionSort.sortedRows(filteredRows)
    }

    private var fileRows: [AgentContextExportRow] {
        sortedRows.filter { $0.kind != .codemap }
    }

    private var codemapRows: [AgentContextExportRow] {
        sortedRows.filter { $0.kind == .codemap }
    }

    private var displayedCountReadiness: AgentContextFileCodemapCountReadiness? {
        guard !isSwitchHidingRows else { return nil }
        return modelCoordinator.displayedFileCodemapCountReadiness(for: renderSnapshot.modelRequestIdentity)
    }

    private var fileSubtabCountReadiness: AgentContextCountReadiness {
        guard let displayedCountReadiness else { return .unknown }
        return switch displayedCountReadiness.file {
        case .known:
            .known(fileRows.count)
        case .unknown:
            .unknown
        }
    }

    private var codemapSubtabCountReadiness: AgentContextCountReadiness {
        guard let displayedCountReadiness else { return .unknown }
        return switch displayedCountReadiness.codemap {
        case let .known(count) where count == modelCoordinator.rowSplit.codemapRows.count:
            .known(codemapRows.count)
        case let .known(count):
            hasActiveFilter ? .unknown : .known(count)
        case .unknown:
            .unknown
        }
    }

    private var isAwaitingCodemapRows: Bool {
        guard detailStore.filesSubtab == .codemaps, codemapRows.isEmpty else { return false }
        return switch codemapSubtabCountReadiness {
        case .known:
            false
        case .unknown:
            true
        }
    }

    private var activeRows: [AgentContextExportRow] {
        switch detailStore.filesSubtab {
        case .files: fileRows
        case .codemaps: codemapRows
        }
    }

    private var previewVisibleRows: [AgentContextExportRow] {
        (isSwitchHidingRows || browseModel.isActive) ? [] : activeRows
    }

    private var canMutateDisplayedModel: Bool {
        agentContextFilesCanMutateCurrentModel(
            isSwitchBlankingRows: isSwitchBlankingRows,
            isSwitchingComposeTab: exportContext.promptManager.isSwitchingComposeTab,
            canMutateDisplayedModel: modelCoordinator.canMutateDisplayedModel,
            sourceTabID: currentModel?.source.tabID,
            activeTabID: exportContext.selectionCoordinator?.activeTabID()
        )
    }

    private var canMutateCurrentModel: Bool {
        guard let routeProof = currentMutationRouteProof else { return false }
        return !agentContextFilesReviewMutationIsFenced(
            pendingIdentities: browseModel.pendingMutationIdentities,
            targetIdentity: routeProof.identity
        )
    }

    private var currentMutationRouteProof: AgentContextFileBrowseRouteProof? {
        guard canMutateDisplayedModel,
              let model = currentModel
        else { return nil }
        return agentContextFileBrowseRouteProof(
            activeIdentity: exportContext.selectionCoordinator?.activeSelectionIdentity(),
            sourceTabID: model.source.tabID,
            lookupContext: model.lookupContext
        )
    }

    /// Keep the observer chain in opaque segments so type checking stays bounded.
    private var lifecycleContent: some View {
        VStack(alignment: .leading, spacing: 14) {
            if browseModel.isActive {
                AgentContextFileBrowseView(model: browseModel)
            } else {
                controls
                subtabSwitcher
                content
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 16)
        .onAppear {
            browseModel.updateMutationRouteProof(currentMutationRouteProof)
            refreshIfNeeded()
            adjustActiveSubtab()
        }
        .onDisappear {
            terminateBrowseSession()
            previewCoordinator.reconcileVisibleRows([])
            if !isSwitchBlankingRows {
                modelCoordinator.cancelLoading(keepLoadedModel: true)
            }
        }
    }

    private var modelObservedContent: some View {
        lifecycleContent
            .onReceive(exportContext.selectionChangesPublisher) { change in
                guard !isSwitchBlankingRows else { return }
                guard !exportContext.promptManager.isSwitchingComposeTab else { return }
                browseModel.applySelectionChange(change, exportRows: modelCoordinator.rowSplit.rows)
                handleSelectionChange(change, isVisible: true)
            }
            .onChange(of: renderSnapshot.modelRequestIdentity) { previousIdentity, currentIdentity in
                guard !isSwitchBlankingRows else { return }
                guard !exportContext.promptManager.isSwitchingComposeTab else { return }
                guard agentContextFilesShouldResetModel(
                    previousIdentity: previousIdentity,
                    currentIdentity: currentIdentity
                ) else { return }
                resetOrRefresh(isVisible: true)
            }
            .onChange(of: currentMutationRouteProof) { _, proof in
                browseModel.updateMutationRouteProof(proof)
            }
            .onChange(of: isSwitchBlankingRows) { _, isBlanking in
                if isBlanking {
                    terminateBrowseSession()
                }
            }
            .onChange(of: modelCoordinator.model) { _, newModel in
                guard browseModel.isActive, let newModel else { return }
                let routeProof = agentContextFileBrowseRouteProof(
                    activeIdentity: exportContext.selectionCoordinator?.activeSelectionIdentity(),
                    sourceTabID: newModel.source.tabID,
                    lookupContext: newModel.lookupContext
                )
                let sessionMatchesTarget = routeProof.map {
                    browseModel.sessionMatches(identity: $0.identity, lookupContext: $0.lookupContext)
                } ?? false
                if agentContextFileBrowseShouldTerminateForTargetChange(
                    isBrowseActive: browseModel.isActive,
                    hasMutationTarget: routeProof != nil,
                    sessionMatchesTarget: sessionMatchesTarget
                ) {
                    terminateBrowseSession()
                    return
                }
                browseModel.updateAuthoritativeSelection(newModel.source.selection, exportRows: newModel.rows)
            }
    }

    var body: some View {
        modelObservedContent
            .onChange(of: browseModel.isActive) { _, isActive in
                previewCoordinator.reconcileVisibleRows(isActive ? [] : previewVisibleRows)
            }
            .onChange(of: exportContext.promptManager.codeMapsGloballyDisabled, initial: true) { _, disabled in
                browseModel.setCodeMapsGloballyDisabled(disabled)
            }
            .onChange(of: fileRows.count) { _, _ in adjustActiveSubtab() }
            .onChange(of: codemapRows.count) { _, _ in adjustActiveSubtab() }
            .onChange(of: isAwaitingCodemapRows) { _, _ in adjustActiveSubtab() }
            .onChange(of: detailStore.filesSubtab) { _, _ in
                previewCoordinator.reconcileVisibleRows(previewVisibleRows)
            }
            .onChange(of: sortedRows.map(\.id)) { _, _ in
                previewCoordinator.reconcileVisibleRows(previewVisibleRows)
            }
            .onChange(of: isSwitchHidingRows) { _, _ in
                previewCoordinator.reconcileVisibleRows(previewVisibleRows)
            }
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                filterField
                sortControl
            }

            HStack(spacing: 8) {
                if let selectedContextCount {
                    Text("Selected context: \(selectedContextCount)")
                        .font(fontPreset.captionFont.weight(.medium))
                        .foregroundStyle(.secondary)
                }
                if hasActiveFilter {
                    Text("\(filteredRows.count) matching")
                        .font(fontPreset.captionFont)
                        .foregroundStyle(.tertiary)
                }
                Spacer()
                Button {
                    enterBrowseMode()
                } label: {
                    Label("Add", systemImage: "plus")
                        .font(fontPreset.captionFont)
                }
                .buttonStyle(CustomButtonStyle(verticalPadding: 4, horizontalPadding: 9))
                .disabled(!canMutateCurrentModel || currentModel == nil)
                .hoverTooltip(canMutateCurrentModel ? "Browse workspace files" : "Selection mutation is unavailable for this Agent context")
                Button {
                    guard let model = currentModel else { return }
                    clearSelection(for: model)
                } label: {
                    Label("Clear", systemImage: "xmark.circle")
                        .font(fontPreset.captionFont)
                }
                .buttonStyle(CustomButtonStyle(verticalPadding: 4, horizontalPadding: 9))
                .disabled(rows.isEmpty || !canMutateCurrentModel || currentModel == nil)
                .hoverTooltip(canMutateCurrentModel ? "Clear selected context" : "Selection mutation is unavailable for this Agent context")
            }
        }
    }

    private var filterField: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
            TextField("Filter selected files", text: $detailStore.fileFilterText)
                .textFieldStyle(.plain)
            if !detailStore.fileFilterText.isEmpty {
                Button {
                    detailStore.fileFilterText = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.tertiary)
                }
                .buttonStyle(.plain)
                .hoverTooltip("Clear filter")
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity)
        .agentContextDrawerTextInputSurface()
    }

    private var sortControl: some View {
        Menu {
            ForEach(AgentContextDrawerUIStore.SelectionSort.allCases) { sort in
                Button {
                    detailStore.selectionSort = sort
                } label: {
                    HStack {
                        Text(sort.label)
                        if sort == detailStore.selectionSort {
                            Spacer()
                            Image(systemName: "checkmark")
                        }
                    }
                }
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "line.3.horizontal.decrease")
                    .font(fontPreset.swiftUIFont(sizeAtNormal: 11, weight: .medium))
                Text("Sort")
                Text(detailStore.selectionSort.label)
                    .fontWeight(.semibold)
                    .foregroundStyle(.primary)
            }
            .font(fontPreset.captionFont)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(Color(NSColor.textBackgroundColor).opacity(0.65))
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .stroke(Color.secondary.opacity(0.18), lineWidth: 0.5)
            )
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .hoverTooltip("Sort selected context")
    }

    private var subtabSwitcher: some View {
        HStack(spacing: 0) {
            subtabButton(icon: "doc.text", title: "Files", count: fileSubtabCountReadiness, subtab: .files)
            subtabButton(
                icon: "square.grid.2x2",
                title: "Codemaps",
                count: codemapSubtabCountReadiness,
                subtab: .codemaps
            )
        }
        .background(Color(NSColor.controlBackgroundColor).opacity(0.28))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(Color.secondary.opacity(0.16), lineWidth: 0.5)
        )
    }

    private func subtabButton(
        icon: String,
        title: String,
        count: AgentContextCountReadiness,
        subtab: AgentContextDrawerUIStore.FilesSubtab
    ) -> some View {
        let isActive = detailStore.filesSubtab == subtab
        return Button {
            detailStore.filesSubtab = subtab
        } label: {
            HStack(spacing: 7) {
                Image(systemName: icon)
                    .font(fontPreset.swiftUIFont(sizeAtNormal: 12, weight: .medium))
                Text(title)
                    .font(fontPreset.captionFont.weight(.semibold))
                countText(count)
                    .font(fontPreset.captionFont.weight(.medium))
                    .foregroundStyle(countForegroundStyle(count, isActive: isActive))
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .frame(maxWidth: .infinity)
            .foregroundStyle(isActive ? Color.primary : Color.secondary)
            .background(isActive ? Color.accentColor.opacity(0.16) : Color.clear)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(isActive)
    }

    private func countText(_ readiness: AgentContextCountReadiness) -> Text {
        switch readiness {
        case let .known(count):
            Text("\(count)")
        case .unknown:
            Text("—")
        }
    }

    private func countForegroundStyle(
        _ readiness: AgentContextCountReadiness,
        isActive: Bool
    ) -> HierarchicalShapeStyle {
        switch readiness {
        case .known:
            isActive ? .primary : .secondary
        case .unknown:
            .secondary
        }
    }

    @ViewBuilder
    private var content: some View {
        if isSwitchHidingRows || (modelCoordinator.isLoading && currentModel == nil) {
            ProgressView()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if rows.isEmpty {
            agentContextDrawerEmptyState(
                fontPreset: fontPreset,
                icon: "doc.text.magnifyingglass",
                title: "No selected context",
                subtitle: "Selections appear here when the agent or workspace selection adds files."
            )
        } else if isAwaitingCodemapRows {
            ProgressView()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if filteredRows.isEmpty {
            agentContextDrawerEmptyState(
                fontPreset: fontPreset,
                icon: "line.3.horizontal.decrease.circle",
                title: "No matches",
                subtitle: "No selected files match this filter."
            )
        } else if activeRows.isEmpty {
            agentContextDrawerEmptyState(
                fontPreset: fontPreset,
                icon: detailStore.filesSubtab == .files ? "doc.text" : "square.grid.2x2",
                title: detailStore.filesSubtab == .files ? "No files" : "No codemaps",
                subtitle: detailStore.filesSubtab == .files
                    ? "Full files and sliced files appear in this subtab."
                    : "Codemap-only files appear in this subtab."
            )
        } else {
            let canMutate = canMutateCurrentModel
            let route = SelectedFilesRoute(
                model: ObjectIdentifier(modelCoordinator),
                source: renderSnapshot.modelRequestIdentity.mutationRoute,
                subtab: detailStore.filesSubtab
            )
            let virtualRows = activeRows.map { row in
                AppKitVirtualizedListRow(
                    id: row.id,
                    renderKey: SelectedFileRowRenderKey(
                        row: row,
                        canMutate: canMutate
                    ),
                    estimatedHeight: 54
                )
            }
            AppKitVirtualizedListView(
                resetToken: route,
                rows: virtualRows,
                contentInsets: NSEdgeInsets(top: 0, left: 0, bottom: 20, right: 4),
                rowSpacing: 8,
                observesDynamicHeight: false
            ) { _, key in
                AnyView(selectedFileCard(key.row, canMutate: key.canMutate))
            }
        }
    }

    /// Preserve scroll position when the contents of a selection change.
    private struct SelectedFilesRoute: Hashable {
        let model: ObjectIdentifier
        let source: AgentSelectedFilesModelIdentity.MutationRoute
        let subtab: AgentContextDrawerUIStore.FilesSubtab
    }

    private struct SelectedFileRowRenderKey: Equatable {
        let row: AgentContextExportRow
        let canMutate: Bool
    }

    private var displayedRowModel: AgentContextExportModel? {
        modelCoordinator.displayedModel(for: renderSnapshot.modelRequestIdentity.mutationRoute)
    }

    private func selectedFileCard(_ row: AgentContextExportRow, canMutate: Bool) -> some View {
        AgentContextSelectedFileCard(
            row: row,
            canRemove: canMutate && row.canRemove,
            previewCoordinator: previewCoordinator,
            onLoadContent: { row, purpose in
                guard let model = displayedRowModel else { return nil }
                return await AgentContextExportResolver.loadRowContent(
                    for: row,
                    model: model,
                    store: exportContext.promptManager.workspaceFileContextStore,
                    purpose: purpose
                )
            },
            onPromoteToFullFile: canMutate ? { row in
                guard canMutateCurrentModel, let model = displayedRowModel else { return }
                promoteToFullFile(row, from: model)
            } : nil,
            onDemoteToCodemap: canMutate ? { row in
                guard canMutateCurrentModel, let model = displayedRowModel else { return }
                demoteToCodemap(row, from: model)
            } : nil,
            onClearSlices: canMutate ? { row in
                guard canMutateCurrentModel, let model = displayedRowModel else { return }
                clearSlices(row, from: model)
            } : nil,
            onRemove: { row in
                guard canMutateCurrentModel, let model = displayedRowModel else { return }
                remove(row, from: model)
            }
        )
    }

    private func terminateBrowseSession() {
        browseEntryTask?.cancel()
        browseEntryTask = nil
        browseModel.end()
    }

    private func enterBrowseMode() {
        guard canMutateCurrentModel,
              let model = currentModel,
              let target = exportContext.activeSelectionMutationTarget(for: model.source)
        else { return }
        previewCoordinator.reconcileVisibleRows([])
        let lookupContext = model.lookupContext
        browseModel.updateMutationRouteProof(
            AgentContextFileBrowseRouteProof(identity: target.identity, lookupContext: lookupContext)
        )
        let exportRows = modelCoordinator.rowSplit.rows
        let codeMapsGloballyDisabled = exportContext.promptManager.codeMapsGloballyDisabled
        browseEntryTask?.cancel()
        browseEntryTask = Task {
            await browseModel.begin(
                target: target,
                lookupContext: lookupContext,
                exportRows: exportRows,
                codeMapsGloballyDisabled: codeMapsGloballyDisabled
            )
        }
    }

    var isContextModelRefreshBlanked: Bool {
        isSwitchBlankingRows
    }

    private func clearSelection(for model: AgentContextExportModel) {
        guard let target = exportContext.activeSelectionMutationTarget(for: model.source) else { return }
        let updated = AgentContextExportResolver.removeSelectionSnapshot(
            model.source.selection,
            from: target.expectedSelection
        )
        Task {
            await exportContext.persistSelection(updated, target: target)
            await MainActor.run { refreshIfNeeded(force: true) }
        }
    }

    private func remove(_ row: AgentContextExportRow, from model: AgentContextExportModel) {
        guard row.canRemove,
              let target = exportContext.activeSelectionMutationTarget(for: model.source)
        else { return }
        Task {
            let updated = await AgentContextExportResolver.removeRow(
                row,
                from: target.expectedSelection,
                lookupContext: model.lookupContext,
                store: exportContext.promptManager.workspaceFileContextStore
            )
            await exportContext.persistSelection(updated, target: target)
            await MainActor.run { refreshIfNeeded(force: true) }
        }
    }

    private func promoteToFullFile(_ row: AgentContextExportRow, from model: AgentContextExportModel) {
        guard row.canPromoteToFullFile else { return }
        mutateSelectionPath(row, model: model) { selectionCoordinator, path, lookupContext, target in
            await selectionCoordinator.promotePathsInSelection(
                paths: [path],
                for: target.identity,
                expectedCurrentSelection: target.expectedSelection,
                lookupContext: lookupContext
            )
        }
    }

    private func demoteToCodemap(_ row: AgentContextExportRow, from model: AgentContextExportModel) {
        guard row.canDemoteToCodemap else { return }
        mutateSelectionPath(row, model: model) { selectionCoordinator, path, lookupContext, target in
            await selectionCoordinator.demotePathsInSelection(
                paths: [path],
                for: target.identity,
                expectedCurrentSelection: target.expectedSelection,
                lookupContext: lookupContext
            )
        }
    }

    private func clearSlices(_ row: AgentContextExportRow, from model: AgentContextExportModel) {
        guard row.canClearSlices else { return }
        mutateSelectionPath(row, model: model) { selectionCoordinator, path, lookupContext, target in
            await selectionCoordinator.clearSlicesInSelection(
                paths: [path],
                for: target.identity,
                expectedCurrentSelection: target.expectedSelection,
                lookupContext: lookupContext
            )
        }
    }

    private func mutateSelectionPath(
        _ row: AgentContextExportRow,
        model: AgentContextExportModel,
        operation: @escaping (
            WorkspaceSelectionCoordinator,
            String,
            WorkspaceLookupContext,
            AgentContextSelectionMutationTarget
        ) async -> Void
    ) {
        guard let selectionCoordinator = exportContext.selectionCoordinator,
              let target = exportContext.activeSelectionMutationTarget(for: model.source)
        else { return }
        let path = row.physicalPath ?? row.displayPath
        Task {
            await operation(selectionCoordinator, path, model.lookupContext, target)
            await MainActor.run { refreshIfNeeded(force: true) }
        }
    }

    private func adjustActiveSubtab() {
        guard !isSwitchBlankingRows else { return }
        guard !exportContext.promptManager.isSwitchingComposeTab else { return }
        guard !isResolvingWithoutModel else { return }
        if detailStore.filesSubtab == .files, fileRows.isEmpty, !codemapRows.isEmpty {
            detailStore.filesSubtab = .codemaps
        } else if detailStore.filesSubtab == .codemaps, codemapRows.isEmpty, !fileRows.isEmpty, !isAwaitingCodemapRows {
            detailStore.filesSubtab = .files
        }
    }
}
