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
    !previousIdentity.hasSameMutationRoute(as: currentIdentity)
}

func agentContextFilesReviewMutationIsFenced(
    pendingIdentities: Set<WorkspaceSelectionIdentity>,
    targetIdentity: WorkspaceSelectionIdentity?
) -> Bool {
    targetIdentity.map(pendingIdentities.contains) ?? false
}

func agentContextFileBrowseRouteProof(
    activeIdentity: WorkspaceSelectionIdentity?,
    sourceIdentity: WorkspaceSelectionIdentity?,
    lookupContext: WorkspaceLookupContext
) -> AgentContextFileBrowseRouteProof? {
    guard let activeIdentity, activeIdentity == sourceIdentity else { return nil }
    return AgentContextFileBrowseRouteProof(identity: activeIdentity, lookupContext: lookupContext)
}

func agentContextFileBrowseShouldTerminateForTargetChange(
    isBrowseActive: Bool,
    hasMutationTarget: Bool,
    sessionMatchesTarget: Bool
) -> Bool {
    isBrowseActive && (!hasMutationTarget || !sessionMatchesTarget)
}

struct AgentContextDrawerFilesTab: View {
    @ObservedObject var detailStore: AgentContextDrawerDetailStore
    @ObservedObject var modelCoordinator: AgentSelectedFilesModelCoordinator
    let exportContext: AgentContextExportViewContext
    let isSwitchBlankingRows: Bool
    /// This view doesn't observe the prompt manager. Without this value, nothing draws it again when a switch ends.
    /// The checks below still read the prompt manager, because a click or a change can come between two drawings.
    let isSwitchingComposeTab: Bool

    @ObservedObject var browseModel: AgentContextFileBrowseModel
    @ObservedObject private var fontScale = FontScaleManager.shared
    @StateObject private var previewCoordinator = AgentSelectedFilePreviewLoadCoordinator()
    @State private var browseEntryTask: Task<Void, Never>?

    private var fontPreset: FontScalePreset {
        fontScale.preset
    }

    private var currentModel: AgentContextExportModel? {
        modelCoordinator.model
    }

    private var isSwitchHidingRows: Bool {
        isSwitchBlankingRows && !modelCoordinator.displayedModelMatches(exportContext.modelRequestIdentity)
    }

    private var rows: [AgentContextExportRow] {
        isSwitchHidingRows ? [] : modelCoordinator.rowSplit.rows
    }

    private var selectedContextCount: Int? {
        let authoritativeRowCount = modelCoordinator.displayedModelMatches(exportContext.modelRequestIdentity)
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
        return modelCoordinator.displayedFileCodemapCountReadiness(for: exportContext.modelRequestIdentity)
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

    #if DEBUG
        private var drawnTab: WorkspaceSelectionIdentity? {
            isSwitchBlankingRows || rows.isEmpty ? nil : currentModel?.source.selectionIdentity
        }
    #endif

    private var canMutateCurrentModel: Bool {
        guard let routeProof = currentMutationRouteProof else { return false }
        return !agentContextFilesReviewMutationIsFenced(
            pendingIdentities: browseModel.pendingMutationIdentities,
            targetIdentity: routeProof.identity
        )
    }

    private var currentMutationRouteProof: AgentContextFileBrowseRouteProof? {
        guard !isSwitchBlankingRows, !exportContext.promptManager.isSwitchingComposeTab,
              modelCoordinator.canMutateDisplayedModel, let model = currentModel
        else { return nil }
        return agentContextFileBrowseRouteProof(
            activeIdentity: exportContext.selectionCoordinator?.activeSelectionIdentity(),
            sourceIdentity: model.source.selectionIdentity,
            lookupContext: model.lookupContext
        )
    }

    /// An older Swift compiler can't type-check all of these modifiers in one expression. Each part below therefore adds a
    /// few to the part before it, and longer closures are functions.
    var body: some View {
        panelFollowingRows
            .onChange(of: detailStore.filesSubtab) { _, _ in reconcilePreviews() }
            .onChange(of: sortedRowIDs) { _, _ in reconcilePreviews() }
            .onChange(of: isSwitchHidingRows) { _, _ in reconcilePreviews() }
        #if DEBUG
            .onChange(of: drawnTab, initial: true) { _, tab in recordDrawnTabForTesting(tab) }
        #endif
    }

    private var panel: some View {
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
    }

    private var panelFollowingSelection: some View {
        panel
            .onAppear { handleAppear() }
            .onDisappear { handleDisappear() }
            .onReceive(exportContext.selectionChangesPublisher) { change in receiveSelectionChange(change) }
    }

    private var panelFollowingTab: some View {
        panelFollowingSelection
            .onChange(of: exportContext.modelRequestIdentity) { previousIdentity, currentIdentity in
                handleRequestIdentityChange(from: previousIdentity, to: currentIdentity)
            }
            .onChange(of: currentMutationRouteProof) { _, proof in updateMutationRouteProof(proof) }
            .onChange(of: isSwitchBlankingRows) { _, isBlanking in handleBlankingChange(isBlanking) }
            .onChange(of: isSwitchingComposeTab) { _, isSwitching in handleTabSwitchChange(isSwitching) }
    }

    private var panelFollowingModel: some View {
        panelFollowingTab
            .onChange(of: modelCoordinator.model) { _, newModel in handleModelChange(newModel) }
            .onChange(of: browseModel.isActive) { _, isActive in
                previewCoordinator.reconcileVisibleRows(isActive ? [] : previewVisibleRows)
            }
            .onReceive(exportContext.promptManager.$codeMapsGloballyDisabled) { disabled in
                browseModel.setCodeMapsGloballyDisabled(disabled)
            }
    }

    private var panelFollowingRows: some View {
        panelFollowingModel
            .onChange(of: fileRows.count) { _, _ in adjustActiveSubtab() }
            .onChange(of: codemapRows.count) { _, _ in adjustActiveSubtab() }
            .onChange(of: isAwaitingCodemapRows) { _, _ in adjustActiveSubtab() }
    }

    private var sortedRowIDs: [AgentContextExportRow.ID] {
        sortedRows.map(\.id)
    }

    private func handleAppear() {
        browseModel.updateMutationRouteProof(currentMutationRouteProof)
        refreshIfNeeded(flushPendingUI: true)
        adjustActiveSubtab()
    }

    private func handleDisappear() {
        terminateBrowseSession()
        previewCoordinator.reconcileVisibleRows([])
        if !isSwitchBlankingRows {
            modelCoordinator.cancelLoading(keepLoadedModel: true)
        }
    }

    private func receiveSelectionChange(_ change: WorkspaceSelectionCoordinator.Change) {
        guard !isSwitchBlankingRows, !exportContext.promptManager.isSwitchingComposeTab else { return }
        browseModel.applySelectionChange(change, exportRows: modelCoordinator.rowSplit.rows)
        handleSelectionChange(change, isVisible: true)
    }

    private func handleRequestIdentityChange(
        from previousIdentity: AgentSelectedFilesModelIdentity,
        to currentIdentity: AgentSelectedFilesModelIdentity
    ) {
        guard !isSwitchBlankingRows, !exportContext.promptManager.isSwitchingComposeTab, agentContextFilesShouldResetModel(
            previousIdentity: previousIdentity,
            currentIdentity: currentIdentity
        ) else { return }
        resetOrRefresh(isVisible: true)
    }

    private func handleBlankingChange(_ isBlanking: Bool) {
        if isBlanking {
            terminateBrowseSession()
        } else {
            adjustActiveSubtab()
        }
    }

    private func handleTabSwitchChange(_ isSwitching: Bool) {
        // Changes during the switch were ignored. The file view can lack files that weren't found, so storing what
        // it shows would drop them.
        if !isSwitching {
            refreshIfNeeded(preserveDisplayedModel: true, flushPendingUI: false)
            adjustActiveSubtab()
        }
    }

    private func handleModelChange(_ newModel: AgentContextExportModel?) {
        guard browseModel.isActive, let newModel else { return }
        let routeProof = agentContextFileBrowseRouteProof(
            activeIdentity: exportContext.selectionCoordinator?.activeSelectionIdentity(),
            sourceIdentity: newModel.source.selectionIdentity,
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
        // The tab's files can have changed again since this list was requested.
        updateAddList(exportRows: newModel.rows)
    }

    private func reconcilePreviews() {
        previewCoordinator.reconcileVisibleRows(previewVisibleRows)
    }

    #if DEBUG
        private func recordDrawnTabForTesting(_ tab: WorkspaceSelectionIdentity?) {
            detailStore.drawnTabForTesting = tab
            guard detailStore.keepsAddActionForTesting else { return }
            let drawnModel = currentModel
            detailStore.drawnAddActionForTesting = { addFiles(to: drawnModel) }
        }
    #endif

    private var controls: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                filterField
                sortControl
            }

            HStack(spacing: 8) {
                let drawnModel = currentModel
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
                    addFiles(to: drawnModel)
                } label: {
                    Label("Add", systemImage: "plus")
                        .font(fontPreset.captionFont)
                }
                .buttonStyle(CustomButtonStyle(verticalPadding: 4, horizontalPadding: 9))
                .disabled(!canMutateCurrentModel || currentModel == nil)
                .hoverTooltip(canMutateCurrentModel ? "Browse workspace files" : "Selection mutation is unavailable for this Agent context")
                Button {
                    guard let drawnModel else { return }
                    clearSelection(for: drawnModel)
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
        .background(Color(NSColor.textBackgroundColor).opacity(0.65))
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(Color.secondary.opacity(0.18), lineWidth: 0.5)
        )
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
            emptyState(
                icon: "doc.text.magnifyingglass",
                title: "No selected context",
                subtitle: "Selections appear here when the agent or workspace selection adds files."
            )
        } else if isAwaitingCodemapRows {
            ProgressView()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if filteredRows.isEmpty {
            emptyState(
                icon: "line.3.horizontal.decrease.circle",
                title: "No matches",
                subtitle: "No selected files match this filter."
            )
        } else if activeRows.isEmpty {
            emptyState(
                icon: detailStore.filesSubtab == .files ? "doc.text" : "square.grid.2x2",
                title: detailStore.filesSubtab == .files ? "No files" : "No codemaps",
                subtitle: detailStore.filesSubtab == .files
                    ? "Full files and sliced files appear in this subtab."
                    : "Codemap-only files appear in this subtab."
            )
        } else {
            ScrollView(.vertical, showsIndicators: true) {
                LazyVStack(alignment: .leading, spacing: 8) {
                    ForEach(activeRows) { row in
                        selectedFileCard(row)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.trailing, 4)
                .padding(.bottom, 20)
            }
        }
    }

    /// A file's menu can stay open while another tab comes to the front. A click still means the tab that the row was
    /// drawn for.
    private func selectedFileCard(_ row: AgentContextExportRow) -> some View {
        let drawnModel = currentModel
        return AgentContextSelectedFileCard(
            row: row,
            canRemove: canMutateCurrentModel && row.canRemove,
            previewCoordinator: previewCoordinator,
            onLoadContent: { row, purpose in
                guard let model = currentModel else { return nil }
                return await AgentContextExportResolver.loadRowContent(
                    for: row,
                    model: model,
                    store: exportContext.promptManager.workspaceFileContextStore,
                    purpose: purpose
                )
            },
            onPromoteToFullFile: canMutateCurrentModel ? { row in
                guard let drawnModel else { return }
                promoteToFullFile(row, from: drawnModel)
            } : nil,
            onDemoteToCodemap: canMutateCurrentModel ? { row in
                guard let drawnModel else { return }
                demoteToCodemap(row, from: drawnModel)
            } : nil,
            onClearSlices: canMutateCurrentModel ? { row in
                guard let drawnModel else { return }
                clearSlices(row, from: drawnModel)
            } : nil,
            onRemove: { row in
                guard let drawnModel else { return }
                remove(row, from: drawnModel)
            }
        )
    }

    /// An open Add list needs the changes that were ignored during a switch before its checkboxes work again.
    private func updateMutationRouteProof(_ proof: AgentContextFileBrowseRouteProof?) {
        if let proof, browseModel.sessionMatches(identity: proof.identity, lookupContext: proof.lookupContext) {
            updateAddList(exportRows: modelCoordinator.rowSplit.rows)
        }
        browseModel.updateMutationRouteProof(proof)
    }

    private func updateAddList(exportRows: [AgentContextExportRow]) {
        browseModel.updateAuthoritativeSelection(
            exportContext.makeExportSource(flushPendingUI: false).selection,
            exportRows: exportRows
        )
    }

    private func terminateBrowseSession() {
        browseEntryTask?.cancel()
        browseEntryTask = nil
        browseModel.end()
    }

    private func addFiles(to drawnModel: AgentContextExportModel?) {
        guard canMutateCurrentModel, let drawnModel,
              let target = exportContext.activeSelectionMutationTarget(for: drawnModel.source)
        else { return }
        previewCoordinator.reconcileVisibleRows([])
        let lookupContext = drawnModel.lookupContext
        browseModel.updateMutationRouteProof(
            AgentContextFileBrowseRouteProof(identity: target.identity, lookupContext: lookupContext)
        )
        let exportRows = drawnModel.rows
        let codeMapsGloballyDisabled = exportContext.promptManager.codeMapsGloballyDisabled
        browseEntryTask?.cancel()
        browseEntryTask = Task {
            // The tab's files can have changed since the click, when no Add list was open yet to take the event.
            let current = exportContext.makeExportSource(flushPendingUI: false)
            guard current.selectionIdentity == target.identity else { return }
            await browseModel.begin(
                target: AgentContextSelectionMutationTarget(
                    identity: target.identity, expectedSelection: current.selection
                ),
                lookupContext: lookupContext,
                exportRows: exportRows,
                codeMapsGloballyDisabled: codeMapsGloballyDisabled
            )
        }
    }

    private func refreshIfNeeded(force: Bool = false, preserveDisplayedModel: Bool = false, flushPendingUI: Bool) {
        guard !isSwitchBlankingRows, !exportContext.promptManager.isSwitchingComposeTab else { return }
        modelCoordinator.refreshIfNeeded(
            exportContext.makeModelRequest(flushPendingUI: flushPendingUI),
            force: force,
            preserveDisplayedModel: preserveDisplayedModel
        )
    }

    /// A change can take longer than a tab switch. This view still has the old tab then, and would load its files.
    private func refresh(after target: AgentContextSelectionMutationTarget) {
        guard exportContext.selectionCoordinator?.activeSelectionIdentity() == target.identity else { return }
        refreshIfNeeded(force: true, flushPendingUI: true)
    }

    private func resetOrRefresh(isVisible: Bool) {
        guard !isSwitchBlankingRows, !exportContext.promptManager.isSwitchingComposeTab else { return }
        modelCoordinator.invalidate()
        if isVisible {
            refreshIfNeeded(flushPendingUI: false)
        }
    }

    private func handleSelectionChange(_ change: WorkspaceSelectionCoordinator.Change, isVisible: Bool) {
        guard exportContext.tabMatchesSelectionChange(change) else { return }
        if isVisible {
            refreshIfNeeded(force: true, preserveDisplayedModel: true, flushPendingUI: false)
        } else {
            modelCoordinator.invalidate()
        }
    }

    private func clearSelection(for model: AgentContextExportModel) {
        guard let target = exportContext.activeSelectionMutationTarget(for: model.source) else { return }
        let updated = AgentContextExportResolver.removeSelectionSnapshot(
            model.source.selection,
            from: target.expectedSelection
        )
        Task {
            await exportContext.persistSelection(updated, target: target)
            await MainActor.run { refresh(after: target) }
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
            await MainActor.run { refresh(after: target) }
        }
    }

    private func promoteToFullFile(_ row: AgentContextExportRow, from model: AgentContextExportModel) {
        guard row.canPromoteToFullFile else { return }
        mutateSelectionPath(row, model: model) { selectionCoordinator, path, lookupContext, target in
            await selectionCoordinator.promotePathsInSelection(
                checkoutPaths: [path],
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
                checkoutPaths: [path],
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
                checkoutPaths: [path],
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
              let target = exportContext.activeSelectionMutationTarget(for: model.source),
              let path = row.physicalPath
        else { return }
        Task {
            await operation(selectionCoordinator, path, model.lookupContext, target)
            await MainActor.run { refresh(after: target) }
        }
    }

    private func emptyState(icon: String, title: String, subtitle: String) -> some View {
        VStack(spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: 34))
                .foregroundStyle(.secondary.opacity(0.45))
            Text(title)
                .font(fontPreset.standardFont.weight(.semibold))
                .foregroundStyle(.secondary)
            Text(subtitle)
                .font(fontPreset.captionFont)
                .foregroundStyle(.tertiary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 320)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func adjustActiveSubtab() {
        guard !isSwitchBlankingRows, !exportContext.promptManager.isSwitchingComposeTab, !isResolvingWithoutModel else { return }
        if detailStore.filesSubtab == .files, fileRows.isEmpty, !codemapRows.isEmpty {
            detailStore.filesSubtab = .codemaps
        } else if detailStore.filesSubtab == .codemaps, codemapRows.isEmpty, !fileRows.isEmpty, !isAwaitingCodemapRows {
            detailStore.filesSubtab = .files
        }
    }
}
