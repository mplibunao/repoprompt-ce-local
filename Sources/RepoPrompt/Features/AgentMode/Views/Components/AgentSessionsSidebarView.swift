import SwiftUI

// MARK: - Sessions Sidebar

struct AgentModeSessionsSidebarView: View {
    let rootsStore: AgentWorkspaceRootsSidebarStore
    let agentModeVM: AgentModeViewModel
    @ObservedObject var sidebarUI: AgentSessionSidebarUIStore
    @ObservedObject var promptManager: PromptViewModel
    /// Plain `let` — this view only forwards the reference into the workspace
    /// roots section; it does not read any published state. Observing would
    /// invalidate the entire sessions sidebar on unrelated API settings
    /// changes (model lists, connection state, etc.).
    let apiSettingsVM: APISettingsViewModel
    let currentTabID: UUID?
    let onManageWorkspaces: () -> Void

    @State private var isCollapseAllThreadsButtonHovered = false
    @State private var isCollapseAllThreadsButtonFlashing = false
    @State private var collapseAllThreadsButtonClickTick = 0
    @ObservedObject private var fontScale = FontScaleManager.shared
    private var fontPreset: FontScalePreset {
        fontScale.preset
    }

    private var searchHorizontalPadding: CGFloat {
        fontPreset.scaledClamped(8, max: 12)
    }

    private var searchVerticalPadding: CGFloat {
        fontPreset.scaledClamped(6, max: 9)
    }

    private var searchCornerRadius: CGFloat {
        fontPreset.scaledClamped(16, max: 20)
    }

    private var searchControlHeight: CGFloat {
        fontPreset.scaledClamped(30, min: 30, max: 40)
    }

    private var searchIconSize: CGFloat {
        fontPreset.scaledClamped(14, max: 18)
    }

    private var searchClearIconSize: CGFloat {
        fontPreset.scaledClamped(12, max: 16)
    }

    private var topBarSpacing: CGFloat {
        fontPreset.scaledClamped(4, max: 6)
    }

    private var topBarHorizontalPadding: CGFloat {
        fontPreset.scaledClamped(8, max: 12)
    }

    private var topBarVerticalPadding: CGFloat {
        fontPreset.scaledClamped(8, max: 11)
    }

    private var collapseButtonHitSize: CGFloat {
        min(max(24, searchControlHeight), 32)
    }

    /// Worktree indicators for the active session, keyed by logical
    /// workspace-root path. Drives the `WT <label>` capsules on bound root
    /// rows. Empty when there is no active tab or it has no worktree bindings.
    private var worktreeIndicatorsByLogicalRootPath: [String: AgentWorktreeIndicator] {
        guard let currentTabID else { return [:] }
        return agentModeVM.worktreeIndicatorsByLogicalRootPath(forTabID: currentTabID)
    }

    /// Worktree merge attentions for the active session, keyed by logical
    /// workspace-root path. Drives the `MERGE → <target>` capsules on bound
    /// root rows. Empty when there is no active tab or no live merge.
    private var worktreeMergeAttentionsByLogicalRootPath: [String: AgentWorktreeMergeAttention] {
        guard let currentTabID else { return [:] }
        return agentModeVM.worktreeMergeAttentionsByLogicalRootPath(forTabID: currentTabID)
    }

    var body: some View {
        #if DEBUG
            let _ = Self.recordBodyMetric()
        #endif
        VStack(spacing: 0) {
            // Search box at top
            HStack(spacing: topBarSpacing) {
                sessionSearchBox
                    .frame(maxWidth: .infinity)
                collapseAllThreadsButton
            }
            .padding(.horizontal, topBarHorizontalPadding)
            .padding(.vertical, topBarVerticalPadding)
            .animation(.easeInOut(duration: 0.15), value: agentModeVM.sidebarCollapseAllState(
                for: promptManager.currentComposeTabs,
                currentTabID: currentTabID,
                searchText: sidebarUI.snapshot.searchText,
                diagnosticSource: "sidebarTopBar.animation"
            ))

            AgentModeSessionsListView(
                agentModeVM: agentModeVM,
                sidebarUI: sidebarUI,
                promptManager: promptManager,
                currentTabID: currentTabID,
                activeWorkspaceID: agentModeVM.workspaceManager?.activeWorkspaceID
            )
            .equatable()

            // Always-visible workspace roots section at bottom
            AgentWorkspaceRootsSectionView(
                rootsStore: rootsStore,
                promptManager: promptManager,
                apiSettingsVM: apiSettingsVM,
                onManageWorkspaces: onManageWorkspaces,
                worktreeIndicatorsByLogicalRootPath: worktreeIndicatorsByLogicalRootPath,
                worktreeMergeAttentionsByLogicalRootPath: worktreeMergeAttentionsByLogicalRootPath,
                branchSwitchActions: AgentWorkspaceBranchSwitchActions(
                    loadOptions: { row in
                        try await promptManager.gitViewModel.loadGitBranchSwitchOptions(forRootPath: row.fullPath)
                    },
                    preflight: { row, branchName in
                        try await promptManager.gitViewModel.preflightGitBranchSwitch(
                            branchName: branchName,
                            forRootPath: row.fullPath
                        )
                    },
                    switchBranch: { row, preflight in
                        try await agentModeVM.switchGitBranchFromWorkspaceRoot(
                            row,
                            preflight: preflight,
                            gitViewModel: promptManager.gitViewModel,
                            currentTabID: currentTabID
                        )
                    },
                    isAgentRunActive: {
                        agentModeVM.isAgentRunActive(tabID: currentTabID)
                    }
                )
            )
        }
    }

    @ViewBuilder
    private var collapseAllThreadsButton: some View {
        let tabs = promptManager.currentComposeTabs
        let search = sidebarUI.snapshot.searchText
        let state = agentModeVM.sidebarCollapseAllState(
            for: tabs,
            currentTabID: currentTabID,
            searchText: search,
            diagnosticSource: "collapseAllButton.body"
        )
        if state != .hidden {
            let tooltip = state == .canCollapse ? "Collapse all sub-agent threads" : "Expand all sub-agent threads"
            Button {
                collapseAllThreadsButtonClickTick &+= 1
                isCollapseAllThreadsButtonFlashing = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
                    isCollapseAllThreadsButtonFlashing = false
                }
                withAnimation(.easeInOut(duration: 0.15)) {
                    switch agentModeVM.sidebarCollapseAllState(
                        for: tabs,
                        currentTabID: currentTabID,
                        searchText: sidebarUI.snapshot.searchText,
                        diagnosticSource: "collapseAllButton.action"
                    ) {
                    case .canCollapse:
                        agentModeVM.collapseAllSidebarThreads(for: tabs, currentTabID: currentTabID)
                    case .canExpand:
                        agentModeVM.expandAllSidebarThreads(for: tabs, currentTabID: currentTabID)
                    case .hidden:
                        break
                    }
                }
            } label: {
                Image(systemName: state == .canCollapse ? "rectangle.compress.vertical" : "rectangle.expand.vertical")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(collapseAllThreadsButtonColor)
                    .contentTransition(.symbolEffect(.replace.downUp))
                    .symbolEffect(.bounce.down, value: collapseAllThreadsButtonClickTick)
                    .frame(width: collapseButtonHitSize, height: collapseButtonHitSize)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { isCollapseAllThreadsButtonHovered = $0 }
            .hoverTooltip(tooltip)
            .accessibilityLabel(tooltip)
            .accessibilityHint("Double tap to toggle whether sub-agent chats are shown inline or collapsed under their parent.")
            .accessibilityAddTraits(.isButton)
            .transition(.opacity.combined(with: .scale(scale: 0.9)))
        }
    }

    #if DEBUG
        private static func recordBodyMetric() {
            AgentModePerfDiagnostics.increment("ui.body.agentSessionsSidebar")
        }
    #endif

    private var collapseAllThreadsButtonColor: Color {
        if isCollapseAllThreadsButtonFlashing {
            return .accentColor
        }
        if isCollapseAllThreadsButtonHovered {
            return Color(NSColor.labelColor).opacity(0.85)
        }
        return Color(NSColor.secondaryLabelColor).opacity(0.6)
    }

    /// Search box for filtering sessions.
    private var sessionSearchBox: some View {
        HStack(spacing: fontPreset.scaledClamped(6, max: 8)) {
            Image(systemName: "magnifyingglass")
                .foregroundColor(Color(NSColor.labelColor).opacity(0.6))
                .font(.system(size: searchIconSize))

            TextField("Search", text: agentModeVM.sidebarSearchBinding())
                .textFieldStyle(PlainTextFieldStyle())
                .font(fontPreset.swiftUIFont(sizeAtNormal: 13))
                .foregroundColor(Color(NSColor.labelColor))
                .onKeyPress(.escape) {
                    if !sidebarUI.snapshot.searchText.isEmpty {
                        agentModeVM.clearSessionSidebarSearchText()
                        return .handled
                    }
                    return .ignored
                }

            if !sidebarUI.snapshot.searchText.isEmpty {
                Button(action: { agentModeVM.clearSessionSidebarSearchText() }) {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundColor(.secondary)
                        .font(.system(size: searchClearIconSize))
                }
                .buttonStyle(PlainButtonStyle())
            }
        }
        .padding(.horizontal, searchHorizontalPadding)
        .padding(.vertical, searchVerticalPadding)
        .frame(minHeight: searchControlHeight)
        .background(Color.clear)
        .cornerRadius(searchCornerRadius)
        .overlay(
            RoundedRectangle(cornerRadius: searchCornerRadius)
                .stroke(Color(NSColor.systemGray).opacity(0.75), lineWidth: 0.5)
        )
    }
}

// MARK: - Sessions List

private struct AgentSidebarSelectionRenderIdentity: Equatable {
    let workspaceID: UUID?
    let renderedOrder: [AgentSidebarSelectionIdentity]
}

/// Compact, evenly-sized pill used for the sidebar bulk-action row. Renders an
/// SF Symbol plus the affected-chat count and matches the app's plain,
/// `fontPreset`-scaled chip language rather than bordered system buttons.
private struct BulkActionChipLabel: View {
    let systemImage: String
    let count: Int
    var isDestructive = false
    var isHovered = false

    @ObservedObject private var fontScale = FontScaleManager.shared
    private var fontPreset: FontScalePreset {
        fontScale.preset
    }

    private var cornerRadius: CGFloat {
        fontPreset.scaledClamped(8, max: 11)
    }

    private var horizontalPadding: CGFloat {
        fontPreset.scaledClamped(6, max: 9)
    }

    private var verticalPadding: CGFloat {
        fontPreset.scaledClamped(5, max: 7)
    }

    private var iconSize: CGFloat {
        fontPreset.scaledClamped(11, max: 14)
    }

    private var fillColor: Color {
        if isDestructive {
            return Color.red.opacity(isHovered ? 0.22 : 0.12)
        }
        return Color(NSColor.labelColor).opacity(isHovered ? 0.14 : 0.07)
    }

    private var foreground: Color {
        if isDestructive {
            return .red
        }
        return isHovered ? Color(NSColor.labelColor) : .secondary
    }

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: systemImage)
                .font(.system(size: iconSize, weight: .semibold))
            Text("\(count)")
                .font(fontPreset.swiftUIFont(sizeAtNormal: 12, weight: .medium))
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, horizontalPadding)
        .padding(.vertical, verticalPadding)
        .background(
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous).fill(fillColor)
        )
        .foregroundStyle(foreground)
        .contentShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
    }
}

private struct BulkActionChip: View {
    let systemImage: String
    let verb: String
    let count: Int
    var isDestructive = false
    var tooltip: String?
    let action: () -> Void

    @State private var isHovered = false

    private var accessibilityText: String {
        "\(verb) \(count) \(count == 1 ? "chat" : "chats")"
    }

    var body: some View {
        Button(action: action) {
            BulkActionChipLabel(
                systemImage: systemImage,
                count: count,
                isDestructive: isDestructive,
                isHovered: isHovered
            )
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .hoverTooltip(tooltip ?? verb)
        .accessibilityLabel(accessibilityText)
    }
}

struct AgentModeSessionsListView: View, Equatable {
    let agentModeVM: AgentModeViewModel
    @ObservedObject var sidebarUI: AgentSessionSidebarUIStore
    // Only changes to the workspace snapshot should redraw the list while someone types.
    let promptManager: PromptViewModel
    let currentTabID: UUID?
    let activeWorkspaceID: UUID?
    @State private var workspaceSnapshot: PromptViewModel.SidebarWorkspaceSnapshot?
    @State private var rowActions = AgentSidebarRowActions()
    @State private var sectionDay: Date
    @State private var archivedSessionsExpanded = false
    @State private var showingClearArchivedConfirmation = false
    @State private var showingBulkDeleteConfirmation = false
    @AppStorage(SettingKeys.agentModeShowComposeTabsWithoutAgentSessions)
    private var showComposeTabsWithoutAgentSessions = false
    @ObservedObject private var fontScale = FontScaleManager.shared

    init(
        agentModeVM: AgentModeViewModel,
        sidebarUI: AgentSessionSidebarUIStore,
        promptManager: PromptViewModel,
        currentTabID: UUID?,
        activeWorkspaceID: UUID?,
        initialDay: Date = Date()
    ) {
        _sectionDay = State(initialValue: initialDay)
        self.agentModeVM = agentModeVM
        self.sidebarUI = sidebarUI
        self.promptManager = promptManager
        self.currentTabID = currentTabID
        self.activeWorkspaceID = activeWorkspaceID
        _workspaceSnapshot = State(initialValue: promptManager.sidebarWorkspaceSnapshot)
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.agentModeVM === rhs.agentModeVM
            && lhs.sidebarUI === rhs.sidebarUI
            && lhs.promptManager === rhs.promptManager
            && lhs.currentTabID == rhs.currentTabID
            && lhs.activeWorkspaceID == rhs.activeWorkspaceID
    }

    private var fontPreset: FontScalePreset {
        fontScale.preset
    }

    private var listRowSpacing: CGFloat {
        fontPreset.scaledClamped(2, max: 3)
    }

    private var listHorizontalPadding: CGFloat {
        fontPreset.scaledClamped(8, max: 12)
    }

    private var showMoreHorizontalPadding: CGFloat {
        fontPreset.scaledClamped(10, max: 14)
    }

    private var showMoreVerticalPadding: CGFloat {
        fontPreset.scaledClamped(8, max: 12)
    }

    private var dividerVerticalPadding: CGFloat {
        fontPreset.scaledClamped(8, max: 12)
    }

    private var archivedHeaderSpacing: CGFloat {
        fontPreset.scaledClamped(8, max: 11)
    }

    private var archivedHeaderHorizontalPadding: CGFloat {
        fontPreset.scaledClamped(10, max: 14)
    }

    private var archivedHeaderBottomPadding: CGFloat {
        fontPreset.scaledClamped(4, max: 6)
    }

    private var bulkBarRowSpacing: CGFloat {
        fontPreset.scaledClamped(8, max: 10)
    }

    private var bulkChipSpacing: CGFloat {
        fontPreset.scaledClamped(6, max: 8)
    }

    private var bulkBarInnerHorizontalPadding: CGFloat {
        fontPreset.scaledClamped(10, max: 14)
    }

    private var bulkBarInnerVerticalPadding: CGFloat {
        fontPreset.scaledClamped(8, max: 11)
    }

    private var bulkBarCornerRadius: CGFloat {
        fontPreset.scaledClamped(12, max: 16)
    }

    var body: some View {
        #if DEBUG
            let _ = Self.recordBodyMetric()
        #endif
        let sidebarSnapshot = sidebarUI.snapshot
        let activeWorkspaceSnapshot = workspaceSnapshot.flatMap { snapshot in
            activeWorkspaceID == snapshot.workspaceID ? snapshot : nil
        }
        let snapshot = agentModeVM.sidebarListProjection(
            workspaceID: activeWorkspaceSnapshot?.workspaceID,
            composeTabs: activeWorkspaceSnapshot?.composeTabs ?? [],
            stashedTabs: activeWorkspaceSnapshot?.stashedTabs ?? [],
            currentTabID: currentTabID,
            sidebarSnapshot: sidebarSnapshot,
            archivedSessionsExpanded: archivedSessionsExpanded,
            showComposeTabsWithoutAgentSessions: showComposeTabsWithoutAgentSessions
        )
        let selectionRenderIdentity = AgentSidebarSelectionRenderIdentity(
            workspaceID: snapshot.workspaceID,
            renderedOrder: snapshot.renderedSelectionOrder
        )
        let defaultCollapseSeedKeys = snapshot.defaultCollapseSeedKeys
        let activeSections = AgentSidebarDateSectionBuilder.activeSections(for: snapshot.pagedSessions, now: sectionDay)
        let renderedActiveRows = AgentSidebarDateSectionBuilder.renderedActiveRows(for: activeSections)
        #if DEBUG
            let _ = AgentSidebarRowRenderProbe.onActiveRows?(renderedActiveRows)
        #endif
        let selectionState = sidebarUI.selectionState
        let showsSelectionPresentation = selectionState.showsSelectionPresentation
        let isInteractionEnabled = !selectionState.isMutationInFlight
        let selectionChangedChat = isInteractionEnabled && showsSelectionPresentation
            && snapshot.sessionIDs(for: selectionState.selectedIdentities).contains { selectionState.selectedSessionIDs[$0.key] != $0.value }
        let allowsDirectMutations = !showsSelectionPresentation && isInteractionEnabled
        let archivedHeaderProgressOperation = selectionState.archivedHeaderCommandProgressOperation.flatMap {
            $0.workspaceID == snapshot.workspaceID ? $0 : nil
        }
        let renderedProgressRowIdentities = snapshot.pagedSessions.map {
            AgentSidebarSelectionIdentity.active(tabID: $0.tabID)
        } + (archivedSessionsExpanded ? snapshot.pagedArchivedSessionTabsForRows.map {
            AgentSidebarSelectionIdentity.archived(stashedTabID: $0.id, tabID: $0.tab.id)
        } : [])
        let fallbackProgressOperation = selectionState.commandFallbackProgressOperation(
            existingIdentities: snapshot.existingSelectionIdentities,
            renderedIdentities: Set(renderedProgressRowIdentities),
            workspaceID: snapshot.workspaceID
        )
        let _ = rowActions.bind(agentModeVM: agentModeVM, promptManager: promptManager, projection: snapshot)
        VStack(spacing: 4) {
            if showsSelectionPresentation {
                if let operation = selectionState.inFlightAction {
                    inFlightBulkActionBar(selectionState: selectionState, operation: operation)
                } else if let bulkTargets = agentModeVM.sidebarBulkMutationTargets(
                    selectionState: selectionState,
                    projection: snapshot,
                    composeTabs: activeWorkspaceSnapshot?.composeTabs ?? [],
                    stashedTabs: activeWorkspaceSnapshot?.stashedTabs ?? []
                ) {
                    bulkActionBar(
                        selectionState: selectionState,
                        targets: bulkTargets,
                        renderedOrder: snapshot.renderedSelectionOrder
                    )
                }
            } else if let notice = selectionState.notice {
                bulkNotice(notice)
                    .padding(.horizontal, listHorizontalPadding)
                    .padding(.top, 4)
            }
            ScrollView {
                VStack(spacing: listRowSpacing) {
                    AgentSidebarKeyedRowList(
                        items: renderedActiveRows,
                        showsHeader: \.showsHeader,
                        headerTitle: \.headerTitle,
                        isFirstHeader: \.isFirstHeader
                    ) { item in
                        let session = item.session
                        let hasAgentSession = session.sessionID != nil
                        let runState: AgentSessionRunState = hasAgentSession
                            ? agentModeVM.runState(for: session.tabID)
                            : .idle
                        let attentionRunState: AgentSessionRunState? = hasAgentSession
                            ? sidebarSnapshot.attentionRunStateByTabID[session.tabID]
                            : nil
                        AgentSidebarActiveRow(
                            model: .active(
                                session: session,
                                workspaceID: snapshot.workspaceID,
                                isActive: session.tabID == currentTabID,
                                runState: runState,
                                attentionRunState: attentionRunState,
                                selectionState: selectionState
                            ),
                            actions: rowActions
                        )
                        .equatable()
                    }

                    if snapshot.hasMoreSessions {
                        Button {
                            agentModeVM.showMoreSidebarSessions()
                        } label: {
                            Text("Show more (\(snapshot.remainingSessionCount))")
                                .font(fontPreset.swiftUIFont(sizeAtNormal: 12, weight: .medium))
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .buttonStyle(.plain)
                        .padding(.horizontal, showMoreHorizontalPadding)
                        .padding(.vertical, showMoreVerticalPadding)
                        .foregroundColor(.accentColor)
                    }

                    if !snapshot.archivedSessionTabsForHeader.isEmpty || archivedHeaderProgressOperation != nil {
                        Divider()
                            .padding(.vertical, dividerVerticalPadding)

                        VStack(spacing: listRowSpacing) {
                            let archivedCount = archivedHeaderProgressOperation?.targetCount
                                ?? snapshot.archivedSessionTabsForHeader.count
                            HStack(spacing: archivedHeaderSpacing) {
                                Button {
                                    withAnimation(.easeInOut(duration: 0.15)) {
                                        archivedSessionsExpanded.toggle()
                                    }
                                } label: {
                                    HStack(spacing: archivedHeaderSpacing) {
                                        Image(systemName: "chevron.right")
                                            .font(.system(size: fontPreset.scaledClamped(11, max: 14), weight: .semibold))
                                            .foregroundStyle(.secondary)
                                            .rotationEffect(.degrees(archivedSessionsExpanded ? 90 : 0))
                                            .animation(.easeInOut(duration: 0.15), value: archivedSessionsExpanded)
                                        Image(systemName: "archivebox")
                                            .font(.system(size: fontPreset.scaledClamped(13, max: 16)))
                                            .foregroundStyle(.secondary)
                                        Text("Archived Sessions")
                                            .font(fontPreset.swiftUIFont(sizeAtNormal: 12, weight: .semibold))
                                            .foregroundStyle(.secondary)
                                        Text("\(archivedCount)")
                                            .font(fontPreset.swiftUIFont(sizeAtNormal: 11))
                                            .foregroundStyle(.tertiary)
                                        Spacer()
                                    }
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)

                                if archivedHeaderProgressOperation != nil {
                                    HStack(spacing: 5) {
                                        ProgressView().controlSize(.small)
                                        Text("Clearing…")
                                            .font(fontPreset.swiftUIFont(sizeAtNormal: 11, weight: .medium))
                                    }
                                    .foregroundStyle(.tertiary)
                                    .allowsHitTesting(false)
                                    .accessibilityElement(children: .ignore)
                                    .accessibilityLabel("Clearing archived sessions")
                                } else {
                                    Button("Clear…") {
                                        showingClearArchivedConfirmation = true
                                    }
                                    .buttonStyle(.plain)
                                    .font(fontPreset.swiftUIFont(sizeAtNormal: 11, weight: .medium))
                                    .foregroundStyle(.tertiary)
                                    .disabled(!allowsDirectMutations)
                                    .popover(isPresented: $showingClearArchivedConfirmation, arrowEdge: .bottom) {
                                        VStack(alignment: .leading, spacing: 12) {
                                            Text("Clear archived sessions?")
                                                .font(.headline)
                                            Text("This permanently deletes \(snapshot.archivedSessionTabsForHeader.count) archived sessions. Related active and archived sub-agent chats may also be deleted.")
                                                .font(.subheadline)
                                                .foregroundStyle(.secondary)
                                            HStack {
                                                Spacer()
                                                Button("Cancel") {
                                                    showingClearArchivedConfirmation = false
                                                }
                                                Button("Clear") {
                                                    showingClearArchivedConfirmation = false
                                                    guard let workspaceID = snapshot.workspaceID,
                                                          agentModeVM.canPerformDirectSidebarCommand(workspaceID: workspaceID)
                                                    else { return }
                                                    let archivedTargets = Set(snapshot.archivedSessionTabsForHeader.map {
                                                        PromptViewModel.ArchivedTabMutationTarget(
                                                            stashedTabID: $0.id,
                                                            tabID: $0.tab.id
                                                        )
                                                    })
                                                    guard !archivedTargets.isEmpty else { return }
                                                    rowActions.performBulkAction(
                                                        .delete,
                                                        origin: .command,
                                                        commandProgressPlacement: .archivedHeader,
                                                        targets: .init(
                                                            workspaceID: workspaceID,
                                                            activeDeleteTabIDs: [],
                                                            archivedDeleteTargets: archivedTargets,
                                                            stashTabIDs: [],
                                                            pinTabIDs: [],
                                                            unpinTabIDs: []
                                                        )
                                                    )
                                                }
                                                .keyboardShortcut(.defaultAction)
                                                .disabled(!allowsDirectMutations)
                                            }
                                        }
                                        .padding()
                                        .frame(width: 300)
                                    }
                                }
                            }
                            .padding(.horizontal, archivedHeaderHorizontalPadding)
                            .padding(.bottom, archivedHeaderBottomPadding)

                            if archivedSessionsExpanded {
                                ArchivedSessionsList(
                                    tabs: snapshot.pagedArchivedSessionTabsForRows,
                                    sectionDay: sectionDay,
                                    hasMore: snapshot.hasMoreArchivedSessions,
                                    remainingCount: snapshot.remainingArchivedSessionCount,
                                    dateInfoByStashedTabID: snapshot.archivedDateInfoByStashedTabID,
                                    sessionIDByStashedTabID: snapshot.archivedSessionIDByStashedTabID,
                                    workspaceID: snapshot.workspaceID,
                                    selectionState: selectionState,
                                    agentModeVM: agentModeVM,
                                    rowActions: rowActions
                                )
                            }
                        }
                    }
                }
                .padding(.horizontal, listHorizontalPadding)
            }
            .overlay(alignment: .topTrailing) {
                if let fallbackProgressOperation {
                    ProgressView()
                        .controlSize(.small)
                        .frame(width: 16, height: 16)
                        .padding(6)
                        .background(.regularMaterial, in: Circle())
                        .padding(.top, 4)
                        .padding(.trailing, listHorizontalPadding)
                        .allowsHitTesting(false)
                        .accessibilityLabel(fallbackProgressOperation.kind.rowProgressAccessibilityLabel)
                }
            }
        }
        .id(snapshot.workspaceID)
        .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged).receive(on: DispatchQueue.main)) { _ in
            sectionDay = Date()
        }
        .onReceive(promptManager.$sidebarWorkspaceSnapshot.removeDuplicates()) { next in
            guard next != workspaceSnapshot else { return }
            workspaceSnapshot = next
        }
        .task(id: activeWorkspaceID) {
            showingClearArchivedConfirmation = false
            showingBulkDeleteConfirmation = false
        }
        .task(id: selectionState.inFlightAction?.token) {
            guard selectionState.inFlightAction != nil else { return }
            showingClearArchivedConfirmation = false
            showingBulkDeleteConfirmation = false
        }
        .task(id: defaultCollapseSeedKeys) {
            agentModeVM.seedDefaultCollapsedSidebarThreads(defaultCollapseSeedKeys)
        }
        .onChange(of: selectionChangedChat, initial: true) { _, changed in
            guard changed else { return }
            showingBulkDeleteConfirmation = false
            sidebarUI.clearSelection()
            if sidebarUI.selectionState.notice == nil {
                sidebarUI.showStaleChatNotice()
            }
        }
        .task(id: selectionRenderIdentity) {
            sidebarUI.reconcileSelection(
                renderedOrder: selectionRenderIdentity.renderedOrder,
                workspaceID: selectionRenderIdentity.workspaceID
            )
            if snapshot.renderedSelectionOrder.isEmpty {
                showingBulkDeleteConfirmation = false
            }
        }
    }

    private func inFlightBulkActionBar(
        selectionState: AgentSidebarSelectionState,
        operation: AgentSidebarBulkActionOperation
    ) -> some View {
        let selectedCount = selectionState.selectedIdentities.count
        return VStack(alignment: .leading, spacing: bulkBarRowSpacing) {
            HStack(spacing: 8) {
                Text("1 selected")
                    .font(fontPreset.swiftUIFont(sizeAtNormal: 12, weight: .semibold))
                Spacer(minLength: 8)
                Text("Select All")
                    .font(fontPreset.swiftUIFont(sizeAtNormal: 11, weight: .medium))
                Text("Cancel")
                    .font(fontPreset.swiftUIFont(sizeAtNormal: 11, weight: .medium))
            }
            HStack(spacing: bulkChipSpacing) {
                BulkActionChipLabel(systemImage: "trash", count: operation.targetCount)
            }
        }
        .hidden()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .overlay(alignment: .topLeading) {
            VStack(alignment: .leading, spacing: bulkBarRowSpacing) {
                if selectedCount > 0 {
                    Text("\(selectedCount) selected")
                        .font(fontPreset.swiftUIFont(sizeAtNormal: 12, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .accessibilityAddTraits(.isHeader)
                } else {
                    Text("1 selected")
                        .font(fontPreset.swiftUIFont(sizeAtNormal: 12, weight: .semibold))
                        .hidden()
                        .accessibilityHidden(true)
                }

                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text("\(operation.kind.rawValue.capitalized) \(operation.targetCount) \(operation.targetCount == 1 ? "chat" : "chats")…")
                        .font(fontPreset.swiftUIFont(sizeAtNormal: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer(minLength: 0)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, bulkBarInnerHorizontalPadding)
        .padding(.vertical, bulkBarInnerVerticalPadding)
        .background(
            RoundedRectangle(cornerRadius: bulkBarCornerRadius, style: .continuous)
                .fill(Color(NSColor.systemGray).opacity(0.12))
                .overlay(
                    RoundedRectangle(cornerRadius: bulkBarCornerRadius, style: .continuous)
                        .stroke(Color(NSColor.systemGray).opacity(0.3), lineWidth: 0.5)
                )
        )
        .padding(.horizontal, listHorizontalPadding)
        .padding(.top, 4)
    }

    private func bulkActionBar(
        selectionState: AgentSidebarSelectionState,
        targets: AgentModeViewModel.SidebarBulkMutationTargets,
        renderedOrder: [AgentSidebarSelectionIdentity]
    ) -> some View {
        let selectedCount = selectionState.selectedIdentities.count
        let deleteCount = targets.activeDeleteTabIDs.count + targets.archivedDeleteTargets.count
        let canSelectAll = selectedCount != renderedOrder.count
        return VStack(alignment: .leading, spacing: bulkBarRowSpacing) {
            HStack(spacing: 8) {
                Text("\(selectedCount) selected")
                    .font(fontPreset.swiftUIFont(sizeAtNormal: 12, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 8)
                Button("Select All") {
                    guard let projection = rowActions.projection, projection.workspaceID == targets.workspaceID else { return }
                    sidebarUI.selectAll(renderedOrder: projection.renderedSelectionOrder, workspaceID: targets.workspaceID, projection: projection)
                }
                .buttonStyle(.plain)
                .font(fontPreset.swiftUIFont(sizeAtNormal: 11, weight: .medium))
                .foregroundStyle(canSelectAll ? Color.accentColor : Color.secondary.opacity(0.5))
                .disabled(!canSelectAll)
                Button("Cancel") { sidebarUI.clearSelection() }
                    .buttonStyle(.plain)
                    .font(fontPreset.swiftUIFont(sizeAtNormal: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                    .keyboardShortcut(.cancelAction)
            }

            HStack(spacing: bulkChipSpacing) {
                if !targets.pinTabIDs.isEmpty {
                    BulkActionChip(systemImage: "pin", verb: "Pin", count: targets.pinTabIDs.count) {
                        rowActions.performBulkAction(.pin, origin: .selection, commandProgressPlacement: nil, targets: targets)
                    }
                }
                if !targets.unpinTabIDs.isEmpty {
                    BulkActionChip(systemImage: "pin.slash", verb: "Unpin", count: targets.unpinTabIDs.count) {
                        rowActions.performBulkAction(.unpin, origin: .selection, commandProgressPlacement: nil, targets: targets)
                    }
                }
                if !targets.stashTabIDs.isEmpty {
                    BulkActionChip(
                        systemImage: "tray.and.arrow.down",
                        verb: "Stash",
                        count: targets.stashTabIDs.count,
                        tooltip: "Stash — related sub-agent chats may also be stashed"
                    ) {
                        rowActions.performBulkAction(.stash, origin: .selection, commandProgressPlacement: nil, targets: targets)
                    }
                }
                BulkActionChip(
                    systemImage: "trash",
                    verb: "Delete",
                    count: deleteCount,
                    isDestructive: true
                ) {
                    showingBulkDeleteConfirmation = true
                }
                .popover(isPresented: $showingBulkDeleteConfirmation, arrowEdge: .bottom) {
                    bulkDeleteConfirmation(targets: targets)
                }
            }

            if let notice = selectionState.notice {
                bulkNotice(notice)
            }
        }
        .padding(.horizontal, bulkBarInnerHorizontalPadding)
        .padding(.vertical, bulkBarInnerVerticalPadding)
        .background(
            RoundedRectangle(cornerRadius: bulkBarCornerRadius, style: .continuous)
                .fill(Color(NSColor.systemGray).opacity(0.12))
                .overlay(
                    RoundedRectangle(cornerRadius: bulkBarCornerRadius, style: .continuous)
                        .stroke(Color(NSColor.systemGray).opacity(0.3), lineWidth: 0.5)
                )
        )
        .padding(.horizontal, listHorizontalPadding)
        .padding(.top, 4)
    }

    @ViewBuilder
    private func bulkDeleteConfirmation(targets: AgentModeViewModel.SidebarBulkMutationTargets) -> some View {
        let count = targets.activeDeleteTabIDs.count + targets.archivedDeleteTargets.count
        VStack(alignment: .leading, spacing: 12) {
            Text("Delete \(count) chats?").font(.headline)
            Text("This permanently deletes \(targets.activeDeleteTabIDs.count) active chats and \(targets.archivedDeleteTargets.count) archived chats. Related sub-agent chats may also be removed. This cannot be undone.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("Cancel") { showingBulkDeleteConfirmation = false }
                    .keyboardShortcut(.cancelAction)
                Button("Delete", role: .destructive) {
                    showingBulkDeleteConfirmation = false
                    rowActions.performBulkAction(.delete, origin: .selection, commandProgressPlacement: nil, targets: targets)
                }
            }
        }
        .padding()
        .frame(width: 340)
    }

    private func bulkNotice(_ notice: AgentSidebarBulkActionNotice) -> some View {
        let presentation: (icon: String, color: Color, accessibilityPrefix: String) = switch notice.severity {
        case .error:
            ("exclamationmark.triangle.fill", .red, "Error")
        case .warning:
            ("exclamationmark.triangle", .orange, "Warning")
        case .information:
            ("info.circle", .secondary, "Information")
        }
        return HStack(alignment: .top, spacing: 6) {
            Image(systemName: presentation.icon)
                .font(.system(size: fontPreset.scaledClamped(11, max: 14)))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(notice.title).font(fontPreset.swiftUIFont(sizeAtNormal: 11, weight: .semibold))
                Text(notice.message).font(fontPreset.swiftUIFont(sizeAtNormal: 10))
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(presentation.accessibilityPrefix): \(notice.title). \(notice.message)")
            Spacer(minLength: 0)
            Button { sidebarUI.dismissBulkActionNotice() } label: { Image(systemName: "xmark") }
                .buttonStyle(.plain)
                .font(.system(size: fontPreset.scaledClamped(10, max: 13)))
                .accessibilityLabel("Dismiss action notice")
        }
        .foregroundStyle(presentation.color)
    }

    #if DEBUG
        private static func recordBodyMetric() {
            AgentModePerfDiagnostics.increment("ui.body.agentSessionsList")
        }
    #endif
}

/// Date-bucket section header used by the Agent Mode sidebar (`Today` /
/// `Yesterday` / `Previous`).
///
/// Visual language:
/// - Title-case label at 11pt `.medium` / `.secondary` so the separator reads
///   as structural navigation rather than a bold heading — it stays
///   subordinate to the top-level "Archived Sessions" label (12pt semibold)
///   and to active row titles (13pt regular/semibold).
/// - No hairline divider: groups are broken by whitespace alone to stay out
///   of the way of the rounded pill row backgrounds that dominate the list.
/// - `isFirst` collapses the top padding on the leading header so the search
///   box / "Archived Sessions" affordance above doesn't produce a double gap,
///   while subsequent headers get a deliberate breathing-room break.
private struct AgentSidebarDateSectionHeader: View {
    let title: String
    var isFirst: Bool = false
    @ObservedObject private var fontScale = FontScaleManager.shared
    private var fontPreset: FontScalePreset {
        fontScale.preset
    }

    private var horizontalPadding: CGFloat {
        fontPreset.scaledClamped(10, max: 14)
    }

    private var topPadding: CGFloat {
        isFirst ? fontPreset.scaledClamped(2, max: 3) : fontPreset.scaledClamped(14, max: 20)
    }

    private var bottomPadding: CGFloat {
        fontPreset.scaledClamped(4, max: 6)
    }

    var body: some View {
        HStack(spacing: 0) {
            Text(title)
                .font(fontPreset.swiftUIFont(sizeAtNormal: 11, weight: .medium))
                .foregroundStyle(.secondary)
                .textCase(nil)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, horizontalPadding)
        .padding(.top, topPadding)
        .padding(.bottom, bottomPadding)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityAddTraits(.isHeader)
    }
}

enum AgentSidebarDateSectionBucket: CaseIterable, Hashable, Identifiable {
    case today
    case yesterday
    case previous

    var id: Self {
        self
    }

    var title: String {
        switch self {
        case .today:
            "Today"
        case .yesterday:
            "Yesterday"
        case .previous:
            "Previous"
        }
    }

    static func bucket(
        for date: Date,
        relativeTo now: Date = Date(),
        calendar: Calendar = .current
    ) -> AgentSidebarDateSectionBucket {
        let clampedDate = min(date, now)
        let todayStart = calendar.startOfDay(for: now)
        let dateStart = calendar.startOfDay(for: clampedDate)
        if dateStart == todayStart {
            return .today
        }
        if let yesterdayStart = calendar.date(byAdding: .day, value: -1, to: todayStart),
           calendar.isDate(dateStart, inSameDayAs: yesterdayStart)
        {
            return .yesterday
        }
        return .previous
    }
}

struct AgentSidebarActiveDateGroup {
    let bucket: AgentSidebarDateSectionBucket
    let rows: [AgentModeViewModel.SidebarSession]
}

struct AgentSidebarActiveDateSection {
    let bucket: AgentSidebarDateSectionBucket
    var groups: [AgentSidebarActiveDateGroup]
}

struct AgentSidebarArchivedDateRow: Identifiable {
    let stashed: StashedTab
    let dateInfo: AgentModeViewModel.SidebarSessionDateInfo

    var id: UUID {
        stashed.id
    }
}

struct AgentSidebarArchivedDateSection {
    let bucket: AgentSidebarDateSectionBucket
    var rows: [AgentSidebarArchivedDateRow]
}

struct AgentSidebarRenderedActiveRow: Identifiable {
    let session: AgentModeViewModel.SidebarSession
    let showsHeader: Bool
    let isFirstHeader: Bool
    let headerTitle: String

    var id: UUID {
        session.tabID
    }
}

struct AgentSidebarRenderedArchivedRow: Identifiable {
    let row: AgentSidebarArchivedDateRow
    let showsHeader: Bool
    let isFirstHeader: Bool
    let headerTitle: String

    var id: UUID {
        row.id
    }
}

/// One flat `ForEach` keyed by each row's own ID so section or group changes
/// don't destroy a row's SwiftUI state mid-press.
struct AgentSidebarKeyedRowList<Item: Identifiable, Row: View>: View {
    let items: [Item]
    let showsHeader: (Item) -> Bool
    let headerTitle: (Item) -> String
    let isFirstHeader: (Item) -> Bool
    @ViewBuilder let row: (Item) -> Row

    var body: some View {
        ForEach(items) { item in
            if showsHeader(item) {
                AgentSidebarDateSectionHeader(
                    title: headerTitle(item),
                    isFirst: isFirstHeader(item)
                )
            }
            row(item)
        }
    }
}

enum AgentSidebarDateSectionBuilder {
    static func activeSections(
        for rows: [AgentModeViewModel.SidebarSession],
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> [AgentSidebarActiveDateSection] {
        #if DEBUG
            let startMS = AgentModePerfDiagnostics.timestampMSIfEnabled()
        #endif
        let groups = activeGroups(for: rows, now: now, calendar: calendar)
        var sections: [AgentSidebarActiveDateSection] = []
        for group in groups {
            if sections.last?.bucket == group.bucket {
                sections[sections.count - 1].groups.append(group)
            } else {
                sections.append(AgentSidebarActiveDateSection(
                    bucket: group.bucket,
                    groups: [group]
                ))
            }
        }
        #if DEBUG
            AgentModePerfDiagnostics.durationEvent(
                "sidebar.dateSections.active",
                startMS: startMS,
                fields: [
                    "groupCount": String(groups.count),
                    "rowCount": String(rows.count),
                    "sectionCount": String(sections.count)
                ]
            )
        #endif
        return sections
    }

    static func activeGroups(
        for rows: [AgentModeViewModel.SidebarSession],
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> [AgentSidebarActiveDateGroup] {
        var groups: [AgentSidebarActiveDateGroup] = []
        var currentRows: [AgentModeViewModel.SidebarSession] = []

        func flushCurrentRows() {
            guard let firstRow = currentRows.first else { return }
            let date = currentRows
                .map { $0.threadActivityDate ?? $0.lastUserMessageAt ?? $0.activityDate }
                .max() ?? firstRow.activityDate
            let bucket = AgentSidebarDateSectionBucket.bucket(
                for: date,
                relativeTo: now,
                calendar: calendar
            )
            groups.append(AgentSidebarActiveDateGroup(
                bucket: bucket,
                rows: currentRows
            ))
            currentRows.removeAll(keepingCapacity: true)
        }

        for row in rows {
            if row.depth == 0 {
                flushCurrentRows()
            }
            currentRows.append(row)
        }
        flushCurrentRows()
        return groups
    }

    static func archivedSections(
        for tabs: [StashedTab],
        now: Date = Date(),
        calendar: Calendar = .current,
        dateInfo: (StashedTab) -> AgentModeViewModel.SidebarSessionDateInfo
    ) -> [AgentSidebarArchivedDateSection] {
        #if DEBUG
            let startMS = AgentModePerfDiagnostics.timestampMSIfEnabled()
        #endif
        var sections: [AgentSidebarArchivedDateSection] = []
        for stashed in tabs {
            let info = dateInfo(stashed)
            let bucketDate = info.lastEngagementAt ?? info.activityDate ?? stashed.stashedAt
            let bucket = AgentSidebarDateSectionBucket.bucket(
                for: bucketDate,
                relativeTo: now,
                calendar: calendar
            )
            let row = AgentSidebarArchivedDateRow(stashed: stashed, dateInfo: info)
            if sections.last?.bucket == bucket {
                sections[sections.count - 1].rows.append(row)
            } else {
                sections.append(AgentSidebarArchivedDateSection(
                    bucket: bucket,
                    rows: [row]
                ))
            }
        }
        #if DEBUG
            AgentModePerfDiagnostics.durationEvent(
                "sidebar.dateSections.archived",
                startMS: startMS,
                fields: [
                    "rowCount": String(sections.reduce(0) { $0 + $1.rows.count }),
                    "sectionCount": String(sections.count),
                    "tabCount": String(tabs.count)
                ]
            )
        #endif
        return sections
    }

    static func renderedActiveRows(
        for sections: [AgentSidebarActiveDateSection]
    ) -> [AgentSidebarRenderedActiveRow] {
        var rendered: [AgentSidebarRenderedActiveRow] = []
        var hasShownHeader = false
        for section in sections {
            var isFirstRowOfSection = true
            for group in section.groups {
                for session in group.rows {
                    let showsHeader = isFirstRowOfSection
                    rendered.append(AgentSidebarRenderedActiveRow(
                        session: session,
                        showsHeader: showsHeader,
                        isFirstHeader: showsHeader && !hasShownHeader,
                        headerTitle: section.bucket.title
                    ))
                    if showsHeader {
                        hasShownHeader = true
                        isFirstRowOfSection = false
                    }
                }
            }
        }
        return rendered
    }

    static func renderedArchivedRows(
        for sections: [AgentSidebarArchivedDateSection]
    ) -> [AgentSidebarRenderedArchivedRow] {
        var rendered: [AgentSidebarRenderedArchivedRow] = []
        var hasShownHeader = false
        for section in sections {
            for (index, row) in section.rows.enumerated() {
                let showsHeader = index == 0
                rendered.append(AgentSidebarRenderedArchivedRow(
                    row: row,
                    showsHeader: showsHeader,
                    isFirstHeader: showsHeader && !hasShownHeader,
                    headerTitle: section.bucket.title
                ))
                if showsHeader {
                    hasShownHeader = true
                }
            }
        }
        return rendered
    }
}

// MARK: - Archived Sessions List

struct ArchivedSessionsList: View {
    let tabs: [StashedTab]
    let sectionDay: Date
    let hasMore: Bool
    let remainingCount: Int
    let dateInfoByStashedTabID: [UUID: AgentModeViewModel.SidebarSessionDateInfo]
    let sessionIDByStashedTabID: [UUID: UUID]
    let workspaceID: UUID?
    let selectionState: AgentSidebarSelectionState
    let agentModeVM: AgentModeViewModel
    let rowActions: AgentSidebarRowActions
    @ObservedObject private var fontScale = FontScaleManager.shared

    private var fontPreset: FontScalePreset {
        fontScale.preset
    }

    var body: some View {
        let sections = AgentSidebarDateSectionBuilder.archivedSections(
            for: tabs,
            now: sectionDay,
            dateInfo: { dateInfoByStashedTabID[$0.id] ?? agentModeVM.archivedSessionDateInfo(for: $0) }
        )
        let renderedRows = AgentSidebarDateSectionBuilder.renderedArchivedRows(for: sections)
        VStack(spacing: fontPreset.scaledClamped(2, max: 3)) {
            AgentSidebarKeyedRowList(
                items: renderedRows,
                showsHeader: \.showsHeader,
                headerTitle: \.headerTitle,
                isFirstHeader: \.isFirstHeader
            ) { item in
                let stashed = item.row.stashed
                AgentSidebarArchivedRow(
                    model: .archived(
                        stashed: stashed,
                        sessionID: sessionIDByStashedTabID[stashed.id],
                        workspaceID: workspaceID,
                        selectionState: selectionState
                    ),
                    stashed: stashed,
                    actions: rowActions
                )
                .equatable()
            }
            if hasMore {
                Button {
                    agentModeVM.showMoreArchivedSidebarSessions()
                } label: {
                    Text("Show more (\(remainingCount))")
                        .font(fontPreset.swiftUIFont(sizeAtNormal: 12, weight: .medium))
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(.plain)
                .padding(.horizontal, fontPreset.scaledClamped(10, max: 14))
                .padding(.vertical, fontPreset.scaledClamped(8, max: 12))
                .foregroundColor(.accentColor)
            }
        }
        .padding(.top, fontPreset.scaledClamped(4, max: 6))
    }
}
