import Foundation

@MainActor
extension AgentModeViewModel {
    /// Side-effect-free sort date used by the session sidebar.
    /// Uses only the timestamp of the last sent agent-mode message.
    func sessionListSortDate(for tabID: UUID) -> Date? {
        if let session = sessions[tabID] {
            if let lastUserMessageAt = session.lastUserMessageAt {
                return lastUserMessageAt
            }
            if let computed = computeLastUserMessageDate(in: session.items) {
                return computed
            }
        }
        return ownerValidatedSessionListSortDates[tabID]
    }

    struct SidebarSessionDateInfo: Equatable {
        let lastEngagementAt: Date?
        let activityDate: Date?
    }

    struct ArchivedSidebarSessionTabsSnapshot {
        let filteredTabs: [StashedTab]
        let sortedTabs: [StashedTab]
        let dateInfoByStashedTabID: [UUID: SidebarSessionDateInfo]
        let sessionIDByStashedTabID: [UUID: UUID]
    }

    struct ArchivedHUDSessionDescriptor {
        let stashedTab: StashedTab
        let entry: AgentSessionIndexEntry?
        let dateInfo: SidebarSessionDateInfo
        let searchFields: AgentSessionSearchFields
    }

    private struct ArchivedSidebarSessionMetadata {
        let dateInfoByStashedTabID: [UUID: SidebarSessionDateInfo]
        let sessionIDByStashedTabID: [UUID: UUID]
    }

    private struct ArchivedSidebarSessionLookup {
        let entriesByExplicitSessionID: [UUID: AgentSessionIndexEntry]
        let entriesByTabID: [UUID: [AgentSessionIndexEntry]]
        let unreadableSessionIDs: Set<UUID>

        init(sessionIndex: [UUID: AgentSessionIndexEntry], linkedSessionIDs: Set<UUID>, unreadableSessionIDs: Set<UUID>) {
            self.unreadableSessionIDs = unreadableSessionIDs
            entriesByExplicitSessionID = sessionIndex
            // Only a tab without a link looks its chat up by tab ID, so a linked chat always belongs to another tab.
            entriesByTabID = Dictionary(grouping: sessionIndex.values.filter { !linkedSessionIDs.contains($0.id) }, by: \.tabID)
        }

        func explicitEntry(for sessionID: UUID?) -> AgentSessionIndexEntry? {
            guard let sessionID else { return nil }
            return entriesByExplicitSessionID[sessionID]
        }

        func entries(for tabID: UUID) -> [AgentSessionIndexEntry] {
            entriesByTabID[tabID] ?? []
        }
    }

    private func sessionIndexEntryHasContent(_ entry: AgentSessionIndexEntry) -> Bool {
        AgentModeSidebarSessionBuilder.sessionIndexEntryHasContent(entry)
    }

    private func archivedSidebarSessionLookup() -> ArchivedSidebarSessionLookup {
        ArchivedSidebarSessionLookup(
            sessionIndex: ownerValidatedSessionIndex,
            linkedSessionIDs: linkedSessionIDs,
            unreadableSessionIDs: sessionIndexStore.unreadableSessionIDs
        )
    }

    private func preferredArchivedSidebarEntry(
        for tabID: UUID,
        tabName: String?,
        lookup: ArchivedSidebarSessionLookup
    ) -> AgentSessionIndexEntry? {
        AgentModeSidebarSessionBuilder.preferredSidebarEntry(
            for: tabID,
            tabName: tabName,
            entries: lookup.entries(for: tabID)
        )
    }

    private func archivedSidebarEntry(
        for stashedTab: StashedTab,
        lookup: ArchivedSidebarSessionLookup
    ) -> AgentSessionIndexEntry? {
        if let id = stashedTab.tab.activeAgentSessionID {
            return lookup.explicitEntry(for: id)
        }
        return preferredArchivedSidebarEntry(for: stashedTab.tab.id, tabName: stashedTab.tab.name, lookup: lookup)
    }

    /// The chat that an archived tab's row stands for. `entry` comes from `archivedSidebarEntry(for:lookup:)`.
    /// A link counts even when the chat isn't in the index or its file can't be read.
    private func archivedSessionID(
        for stashedTab: StashedTab,
        entry: @autoclosure () -> AgentSessionIndexEntry?
    ) -> UUID? {
        stashedTab.tab.activeAgentSessionID ?? entry()?.id
    }

    private func archivedSessionID(for stashedTab: StashedTab, lookup: ArchivedSidebarSessionLookup) -> UUID? {
        archivedSessionID(for: stashedTab, entry: archivedSidebarEntry(for: stashedTab, lookup: lookup))
    }

    func archivedSessionID(for stash: StashedTab) -> UUID? {
        archivedSessionID(for: stash, entry: archivedSidebarEntry(for: stash, lookup: archivedSidebarSessionLookup()))
    }

    private func archivedSidebarSearchFields(
        for stashedTab: StashedTab,
        entry: AgentSessionIndexEntry?
    ) -> AgentSessionSearchFields {
        AgentModeSidebarSessionBuilder.searchFields(
            title: AgentSessionRestoreSupport.normalizedSessionTitle(entry?.name ?? stashedTab.tab.name),
            entry: entry,
            runState: entry.flatMap { AgentSessionRunState(rawValue: $0.lastRunStateRaw ?? "") },
            isMCPControlled: entry?.isMCPOriginated == true,
            worktree: nil,
            mergeAttention: nil,
            sessionID: archivedSessionID(for: stashedTab, entry: entry),
            tabID: stashedTab.tab.id
        )
    }

    private func shouldFreezeSidebarOrdering(for tabs: [ComposeTabState]) -> Bool {
        let frozenOrder = ownerValidatedSidebarRestoreFrozenOrderByTabID
        guard !ownerValidatedSessionListCacheReady, !frozenOrder.isEmpty else { return false }
        return tabs.allSatisfy { frozenOrder[$0.id] != nil }
    }

    private func frozenSidebarOrderIndex(for tabID: UUID, fallback: Int) -> Int {
        ownerValidatedSidebarRestoreFrozenOrderByTabID[tabID] ?? fallback
    }

    func preferredSidebarEntry(for tabID: UUID, tabName: String? = nil) -> AgentSessionIndexEntry? {
        AgentModeSidebarSessionBuilder.preferredSidebarEntry(
            for: tabID,
            tabName: tabName,
            sessionIndex: ownerValidatedSessionIndex
        )
    }

    func shouldShowArchivedSession(for stashedTab: StashedTab) -> Bool {
        shouldShowArchivedSession(for: stashedTab, lookup: archivedSidebarSessionLookup())
    }

    private func shouldShowArchivedSession(
        for stashedTab: StashedTab,
        lookup: ArchivedSidebarSessionLookup
    ) -> Bool {
        if let entry = archivedSidebarEntry(for: stashedTab, lookup: lookup) {
            return sessionIndexEntryHasContent(entry)
        }
        guard let id = stashedTab.tab.activeAgentSessionID else { return false }
        return lookup.unreadableSessionIDs.contains(id)
    }

    func archivedSessionDateInfo(for stashedTab: StashedTab) -> SidebarSessionDateInfo {
        archivedSessionDateInfo(for: stashedTab, lookup: archivedSidebarSessionLookup())
    }

    func archivedHUDSessionDescriptors(_ stashedTabs: [StashedTab]) -> [ArchivedHUDSessionDescriptor] {
        let lookup = archivedSidebarSessionLookup()
        let filteredTabs = filteredArchivedSessionTabs(
            stashedTabs,
            searchText: nil,
            lookup: lookup
        )
        let dateInfoByID = archivedSessionDateInfoByID(for: filteredTabs, lookup: lookup)
        let sortedTabs = sortedFilteredArchivedSessionTabs(
            filteredTabs,
            diagnosticInputStashedCount: stashedTabs.count,
            diagnosticSearchActive: false,
            dateInfoByID: dateInfoByID
        )
        return sortedTabs.map { stashedTab in
            let entry = archivedSidebarEntry(for: stashedTab, lookup: lookup)
            return ArchivedHUDSessionDescriptor(
                stashedTab: stashedTab,
                entry: entry,
                dateInfo: dateInfoByID[stashedTab.id] ?? archivedSessionDateInfo(for: stashedTab, lookup: lookup),
                searchFields: archivedSidebarSearchFields(for: stashedTab, entry: entry)
            )
        }
    }

    private func archivedSessionDateInfo(
        for stashedTab: StashedTab,
        lookup: ArchivedSidebarSessionLookup
    ) -> SidebarSessionDateInfo {
        archivedSessionDateInfo(
            for: stashedTab,
            entry: archivedSidebarEntry(for: stashedTab, lookup: lookup)
        )
    }

    private func archivedSessionDateInfo(
        for stashedTab: StashedTab,
        entry: AgentSessionIndexEntry?
    ) -> SidebarSessionDateInfo {
        SidebarSessionDateInfo(
            lastEngagementAt: entry?.lastUserMessageAt,
            activityDate: entry.map(AgentSessionRestoreSupport.sidebarActivityDate(for:)) ?? stashedTab.tab.lastModified
        )
    }

    private func archivedSidebarSessionMetadata(
        for stashedTabs: [StashedTab],
        lookup: ArchivedSidebarSessionLookup
    ) -> ArchivedSidebarSessionMetadata {
        var dateInfoByStashedTabID: [UUID: SidebarSessionDateInfo] = [:]
        var sessionIDByStashedTabID: [UUID: UUID] = [:]
        dateInfoByStashedTabID.reserveCapacity(stashedTabs.count)
        sessionIDByStashedTabID.reserveCapacity(stashedTabs.count)

        for stashedTab in stashedTabs {
            let entry = archivedSidebarEntry(for: stashedTab, lookup: lookup)
            dateInfoByStashedTabID[stashedTab.id] = archivedSessionDateInfo(for: stashedTab, entry: entry)
            sessionIDByStashedTabID[stashedTab.id] = archivedSessionID(for: stashedTab, entry: entry)
        }

        return ArchivedSidebarSessionMetadata(
            dateInfoByStashedTabID: dateInfoByStashedTabID,
            sessionIDByStashedTabID: sessionIDByStashedTabID
        )
    }

    /// The chat that the row of each archived tab stands for.
    func archivedSessionIDs(for stashedTabs: [StashedTab]) -> [UUID: UUID] {
        let lookup = archivedSidebarSessionLookup()
        var ids: [UUID: UUID] = [:]
        ids.reserveCapacity(stashedTabs.count)
        for stashedTab in stashedTabs {
            ids[stashedTab.id] = archivedSessionID(for: stashedTab, lookup: lookup)
        }
        return ids
    }

    func archivedSessionTabsForSidebarSnapshot(
        _ stashedTabs: [StashedTab],
        searchText: String? = nil,
        prepareSortedRows: Bool
    ) -> ArchivedSidebarSessionTabsSnapshot {
        let lookup = archivedSidebarSessionLookup()
        let trimmedSearch = searchText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let filteredTabs = filteredArchivedSessionTabs(
            stashedTabs,
            searchText: searchText,
            lookup: lookup
        )
        let metadata = archivedSidebarSessionMetadata(for: filteredTabs, lookup: lookup)
        guard prepareSortedRows else {
            return ArchivedSidebarSessionTabsSnapshot(
                filteredTabs: filteredTabs,
                sortedTabs: [],
                dateInfoByStashedTabID: [:],
                sessionIDByStashedTabID: metadata.sessionIDByStashedTabID
            )
        }
        let sortedTabs = sortedFilteredArchivedSessionTabs(
            filteredTabs,
            diagnosticInputStashedCount: stashedTabs.count,
            diagnosticSearchActive: !trimmedSearch.isEmpty,
            dateInfoByID: metadata.dateInfoByStashedTabID
        )
        return ArchivedSidebarSessionTabsSnapshot(
            filteredTabs: filteredTabs,
            sortedTabs: sortedTabs,
            dateInfoByStashedTabID: metadata.dateInfoByStashedTabID,
            sessionIDByStashedTabID: metadata.sessionIDByStashedTabID
        )
    }

    func filteredArchivedSessionTabs(
        _ stashedTabs: [StashedTab],
        searchText: String? = nil
    ) -> [StashedTab] {
        filteredArchivedSessionTabs(
            stashedTabs,
            searchText: searchText,
            lookup: archivedSidebarSessionLookup()
        )
    }

    private func filteredArchivedSessionTabs(
        _ stashedTabs: [StashedTab],
        searchText: String?,
        lookup: ArchivedSidebarSessionLookup
    ) -> [StashedTab] {
        #if DEBUG
            let startMS = AgentModePerfDiagnostics.timestampMSIfEnabled()
        #endif
        let trimmedSearch = searchText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let query = AgentSessionSearchQuery.parse(trimmedSearch)
        let filteredTabs = stashedTabs.filter { stashed in
            guard shouldShowArchivedSession(for: stashed, lookup: lookup) else { return false }
            guard !query.isEmpty else { return true }
            let entry = archivedSidebarEntry(for: stashed, lookup: lookup)
            return AgentSessionSearchMatcher.matches(
                query: query,
                fields: archivedSidebarSearchFields(for: stashed, entry: entry)
            )
        }
        #if DEBUG
            AgentModePerfDiagnostics.durationEvent(
                "sidebar.filteredArchivedTabs",
                startMS: startMS,
                fields: [
                    "filteredCount": String(filteredTabs.count),
                    "inputStashedCount": String(stashedTabs.count),
                    "searchActive": String(!trimmedSearch.isEmpty)
                ]
            )
        #endif
        return filteredTabs
    }

    /// Sorts archived tabs that have already been filtered by `filteredArchivedSessionTabs(_:searchText:)`.
    /// Use `sortedArchivedSessionTabs(_:searchText:)` when callers need the full filter + sort behavior.
    func sortedFilteredArchivedSessionTabs(_ filteredTabs: [StashedTab]) -> [StashedTab] {
        sortedFilteredArchivedSessionTabs(
            filteredTabs,
            diagnosticInputStashedCount: filteredTabs.count,
            diagnosticSearchActive: nil,
            lookup: archivedSidebarSessionLookup()
        )
    }

    /// Sorts archived tabs that have already been filtered, preserving search attribution for DEBUG metrics.
    func sortedFilteredArchivedSessionTabs(_ filteredTabs: [StashedTab], searchActive: Bool) -> [StashedTab] {
        sortedFilteredArchivedSessionTabs(
            filteredTabs,
            diagnosticInputStashedCount: filteredTabs.count,
            diagnosticSearchActive: searchActive,
            lookup: archivedSidebarSessionLookup()
        )
    }

    func sortedArchivedSessionTabs(
        _ stashedTabs: [StashedTab],
        searchText: String? = nil
    ) -> [StashedTab] {
        archivedSessionTabsForSidebarSnapshot(
            stashedTabs,
            searchText: searchText,
            prepareSortedRows: true
        ).sortedTabs
    }

    private func archivedSessionDateInfoByID(
        for filteredTabs: [StashedTab],
        lookup: ArchivedSidebarSessionLookup
    ) -> [UUID: SidebarSessionDateInfo] {
        Dictionary(
            filteredTabs.map { stashed in
                (stashed.id, archivedSessionDateInfo(for: stashed, lookup: lookup))
            },
            uniquingKeysWith: { existing, _ in existing }
        )
    }

    private func sortedFilteredArchivedSessionTabs(
        _ filteredTabs: [StashedTab],
        diagnosticInputStashedCount: Int,
        diagnosticSearchActive: Bool?,
        lookup: ArchivedSidebarSessionLookup
    ) -> [StashedTab] {
        let dateInfoByID = archivedSessionDateInfoByID(for: filteredTabs, lookup: lookup)
        return sortedFilteredArchivedSessionTabs(
            filteredTabs,
            diagnosticInputStashedCount: diagnosticInputStashedCount,
            diagnosticSearchActive: diagnosticSearchActive,
            dateInfoByID: dateInfoByID
        )
    }

    private func sortedFilteredArchivedSessionTabs(
        _ filteredTabs: [StashedTab],
        diagnosticInputStashedCount: Int,
        diagnosticSearchActive: Bool?,
        dateInfoByID: [UUID: SidebarSessionDateInfo]
    ) -> [StashedTab] {
        #if DEBUG
            let startMS = AgentModePerfDiagnostics.timestampMSIfEnabled()
        #endif
        let sortedTabs = filteredTabs.sorted { lhs, rhs in
            if lhs.tab.isPinned != rhs.tab.isPinned {
                return lhs.tab.isPinned && !rhs.tab.isPinned
            }
            let lhsActivityDate = dateInfoByID[lhs.id]?.activityDate ?? .distantPast
            let rhsActivityDate = dateInfoByID[rhs.id]?.activityDate ?? .distantPast
            if lhsActivityDate != rhsActivityDate {
                return lhsActivityDate > rhsActivityDate
            }
            if lhs.stashedAt != rhs.stashedAt {
                return lhs.stashedAt > rhs.stashedAt
            }
            return lhs.id.uuidString < rhs.id.uuidString
        }
        #if DEBUG
            var fields = [
                "filteredCount": String(filteredTabs.count),
                "inputStashedCount": String(diagnosticInputStashedCount)
            ]
            if let diagnosticSearchActive {
                fields["searchActive"] = String(diagnosticSearchActive)
            } else {
                fields["preFiltered"] = "true"
            }
            AgentModePerfDiagnostics.durationEvent(
                "sidebar.sortedArchivedTabs",
                startMS: startMS,
                fields: fields
            )
        #endif
        return sortedTabs
    }

    private func prefixedPinnedTabs(_ tabs: [ComposeTabState]) -> [ComposeTabState] {
        let pinned = tabs.filter(\.isPinned)
        guard !pinned.isEmpty else { return tabs }
        let unpinned = tabs.filter { !$0.isPinned }
        return pinned + unpinned
    }

    private func makeSessionSidebarStashedTabSignatures(
        for stashedTabs: [StashedTab]
    ) -> [AgentSessionSidebarStashedTabSignature] {
        stashedTabs.enumerated().map { index, stashedTab in
            AgentSessionSidebarStashedTabSignature(
                stashedTabID: stashedTab.id,
                stashedAt: stashedTab.stashedAt,
                rawTabName: stashedTab.tab.name,
                tabMetadata: makeSessionSidebarTabMetadataSignature(
                    for: stashedTab.tab,
                    order: index
                )
            )
        }
    }

    /// Session-linked sidebar data source for runtime behavior and navigation.
    /// Compose tabs stay hidden until they are explicitly linked to an Agent session.
    func sidebarSessions(for tabs: [ComposeTabState]) -> [SidebarSession] {
        buildSidebarSessions(
            for: tabs,
            workspaceID: workspaceManager?.activeWorkspaceID,
            includingTabsWithoutAgentSessions: [],
            isListed: false
        )
    }

    /// Presentation data source for the active Agent Chats list.
    func agentChatsSidebarSessions(for tabs: [ComposeTabState]) -> [SidebarSession] {
        buildSidebarSessions(
            for: tabs,
            workspaceID: workspaceManager?.activeWorkspaceID,
            includingTabsWithoutAgentSessions: Set(tabs.map(\.id)),
            isListed: true
        )
    }

    /// The rows the list shows, which the shortcuts for the next, previous, numbered and parent tab follow.
    func listedSidebarSessions(for tabs: [ComposeTabState], currentTabID: UUID?) -> [SidebarSession] {
        let workspaceID = workspaceManager?.activeWorkspaceID
        return buildSidebarSessions(
            for: tabs,
            workspaceID: workspaceID,
            includingTabsWithoutAgentSessions: listedTabIDsWithoutAgentSessions(
                for: tabs,
                workspaceID: workspaceID,
                currentTabID: currentTabID,
                showAll: UserDefaults.standard.bool(forKey: SettingKeys.agentModeShowComposeTabsWithoutAgentSessions)
            ),
            isListed: true
        )
    }

    /// The switcher's rows: the tabs with an agent session, and the others while they have a signal or an unseen
    /// failure, whatever the list's setting says.
    func switcherSidebarSessions(for tabs: [ComposeTabState]) -> [SidebarSession] {
        let workspaceID = workspaceManager?.activeWorkspaceID
        return buildSidebarSessions(
            for: tabs,
            workspaceID: workspaceID,
            includingTabsWithoutAgentSessions: listedTabIDsWithoutAgentSessions(
                for: tabs,
                workspaceID: workspaceID,
                currentTabID: nil,
                showAll: false
            ),
            isListed: false
        )
    }

    /// A tab without an agent session is listed while Context Builder or an Oracle works in it or its failure is
    /// unseen, and always with "Show chats created by MCP tools" on. The open tab, `currentTabID`, also stays listed
    /// once one of them has worked in it, so its row doesn't vanish when opening it marks the failure as seen or when
    /// the run ends.
    private func listedTabIDsWithoutAgentSessions(
        for tabs: [ComposeTabState],
        workspaceID: UUID?,
        currentTabID: UUID?,
        showAll: Bool
    ) -> Set<UUID> {
        let tabIDs = Set(tabs.map(\.id))
        guard !showAll else { return tabIDs }
        guard let workspaceID, let store = workspaceManager?.tabActivity else { return [] }
        var listed = store.tabsWithSignalOrUnseenFailure(in: workspaceID)
        if let currentTabID, store.activity(for: WorkspaceSelectionIdentity(workspaceID: workspaceID, tabID: currentTabID)) != nil {
            listed.insert(currentTabID)
        }
        return listed.intersection(tabIDs)
    }

    private func unseenTabActivityFailureTabIDs(in workspaceID: UUID?) -> Set<UUID> {
        workspaceManager?.tabActivity.tabsWithUnseenFailure(in: workspaceID) ?? []
    }

    /// The listed rows and `sidebarSessions(for:)` keep one cache slot each, so that auto-archive and the switcher
    /// don't push out the list's rows.
    private func buildSidebarSessions(
        for tabs: [ComposeTabState],
        workspaceID: UUID?,
        includingTabsWithoutAgentSessions includedTabIDs: Set<UUID>,
        isListed: Bool
    ) -> [SidebarSession] {
        let cacheKey = SidebarSessionRowsCacheKey(
            workspaceID: workspaceID,
            rowContentRevision: ui.sessionSidebar.snapshot.rowContentRevision,
            tabMetadataSignatures: makeSessionSidebarTabMetadataSignatures(for: tabs),
            includedTabIDsWithoutAgentSessions: includedTabIDs
        )
        let cachedRows = isListed
            ? agentChatsSidebarRowsCache
            : sidebarSessionRowsCache
        if let cachedRows, cachedRows.key == cacheKey {
            return cachedRows.rows
        }

        let currentIndex = ownerValidatedSessionIndex
        let authoritativeSessionIDByTabID = Dictionary(
            uniqueKeysWithValues: tabs.compactMap { tab in
                authoritativeSessionID(for: tab).map { (tab.id, $0) }
            }
        )
        let rowTabs: [ComposeTabState]
        if tabs.allSatisfy({ includedTabIDs.contains($0.id) }) {
            rowTabs = tabs
        } else {
            let indexEntriesByTabID = Dictionary(grouping: currentIndex.values, by: \.tabID)
            let explicitTabIDBySessionID = Dictionary(
                authoritativeSessionIDByTabID.map { ($0.value, $0.key) },
                uniquingKeysWith: { _, latest in latest }
            )
            rowTabs = tabs.filter { tab in
                if includedTabIDs.contains(tab.id) || authoritativeSessionIDByTabID[tab.id] != nil {
                    return true
                }
                let candidateEntries = (indexEntriesByTabID[tab.id] ?? []).filter { entry in
                    guard let explicitTabID = explicitTabIDBySessionID[entry.id] else { return true }
                    return explicitTabID == tab.id
                }
                return AgentModeSidebarSessionBuilder.preferredSidebarEntry(
                    for: tab.id,
                    tabName: tab.name,
                    entries: candidateEntries
                ) != nil
            }
        }
        let liveSessions = sidebarRuntimeWorkspaceID == workspaceID ? sessions : [:]
        let rows = AgentModeSidebarSessionBuilder(
            allTabs: tabs,
            rowTabs: rowTabs,
            sessions: liveSessions,
            authoritativeSessionIDByTabID: authoritativeSessionIDByTabID,
            sessionIndex: currentIndex,
            sessionListSortDates: ownerValidatedSessionListSortDates,
            sessionListCacheReady: ownerValidatedSessionListCacheReady,
            sidebarRestoreFrozenOrderByTabID: ownerValidatedSidebarRestoreFrozenOrderByTabID,
            mcpControlledTabIDs: mcpControlledTabIDs
        ).build()
        if isListed {
            agentChatsSidebarRowsCache = (cacheKey, rows)
        } else {
            sidebarSessionRowsCache = (cacheKey, rows)
        }
        #if DEBUG
            test_sidebarSessionRowsBuildCount &+= 1
        #endif
        return rows
    }

    func collapsibleSidebarThreadKeys(
        for tabs: [ComposeTabState],
        currentTabID _: UUID?,
        searchText: String,
        diagnosticSource _: String? = nil
    ) -> [AgentSidebarThreadKey] {
        guard searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [] }
        let rows = sidebarSessions(for: tabs)
        guard !rows.isEmpty else { return [] }
        return rows.indices.compactMap { index in
            let nextIndex = rows.index(after: index)
            guard nextIndex < rows.endIndex,
                  rows[nextIndex].depth > rows[index].depth
            else { return nil }
            return AgentSidebarThreadKey.key(sessionID: rows[index].sessionID, tabID: rows[index].tabID)
        }
    }

    func displaySidebarSessions(
        for tabs: [ComposeTabState],
        currentTabID: UUID?,
        searchText: String? = nil,
        diagnosticSource: String? = nil
    ) -> [SidebarSession] {
        filteredSidebarSessions(
            for: tabs,
            currentTabID: currentTabID,
            searchText: searchText ?? sessionSidebarSearchText,
            diagnosticSource: diagnosticSource
        )
    }

    func defaultCollapsedSidebarThreadKeys(
        for tabs: [ComposeTabState],
        searchText: String
    ) -> [AgentSidebarThreadKey] {
        defaultCollapsedSidebarThreadKeys(
            in: sidebarSessions(for: tabs),
            searchText: searchText
        )
    }

    private func defaultCollapsedSidebarThreadKeys(
        in rows: [SidebarSession],
        searchText: String
    ) -> [AgentSidebarThreadKey] {
        guard searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [] }
        return rows.indices.compactMap { index -> AgentSidebarThreadKey? in
            let nextIndex = rows.index(after: index)
            guard rows[index].depth > 0,
                  nextIndex < rows.endIndex,
                  rows[nextIndex].depth > rows[index].depth
            else { return nil }
            return AgentSidebarThreadKey.key(sessionID: rows[index].sessionID, tabID: rows[index].tabID)
        }
    }

    /// Memoized projection consumed by the SwiftUI list. The key names every
    /// correctness input that can change rows: authoritative sidebar generation,
    /// search/collapse/attention state, pagination, selection, workspace identity,
    /// compose/stashed tab state, and archive expansion.
    func sidebarListProjection(
        workspaceID: UUID?,
        composeTabs: [ComposeTabState],
        stashedTabs: [StashedTab],
        currentTabID: UUID?,
        sidebarSnapshot: AgentSessionSidebarSnapshot,
        archivedSessionsExpanded: Bool,
        showComposeTabsWithoutAgentSessions: Bool
    ) -> SidebarListProjection {
        let includedTabIDs = listedTabIDsWithoutAgentSessions(
            for: composeTabs,
            workspaceID: workspaceID,
            currentTabID: currentTabID,
            showAll: showComposeTabsWithoutAgentSessions
        )
        let key = SidebarListProjectionCacheKey(
            workspaceID: workspaceID,
            sidebarSnapshot: sidebarSnapshot,
            currentTabID: currentTabID,
            composeTabMetadataSignatures: makeSessionSidebarTabMetadataSignatures(for: composeTabs),
            stashedTabSignatures: makeSessionSidebarStashedTabSignatures(for: stashedTabs),
            archivedSessionsExpanded: archivedSessionsExpanded,
            includedTabIDsWithoutAgentSessions: includedTabIDs,
            unseenTabActivityFailureTabIDs: unseenTabActivityFailureTabIDs(in: workspaceID)
        )
        if let cached = sidebarListProjectionCache, cached.key == key {
            return cached.projection
        }

        let existingSelectionIdentities = Set(
            composeTabs.map { AgentSidebarSelectionIdentity.active(tabID: $0.id) }
                + stashedTabs.map {
                    AgentSidebarSelectionIdentity.archived(stashedTabID: $0.id, tabID: $0.tab.id)
                }
        )
        let canonicalRows = buildSidebarSessions(
            for: composeTabs,
            workspaceID: workspaceID,
            includingTabsWithoutAgentSessions: includedTabIDs,
            isListed: true
        )
        let filteredSessions = filteredSidebarSessions(
            canonicalRows,
            inputTabCount: composeTabs.count,
            currentTabID: currentTabID,
            searchText: sidebarSnapshot.searchText,
            diagnosticSource: "listProjection"
        )
        let effectiveVisibleSessionCount = effectiveSidebarVisibleSessionCount(
            filteredSessions: filteredSessions,
            currentTabID: currentTabID,
            visibleSessionCount: sidebarSnapshot.visibleSessionCount
        )
        let pagedSessions = pagedSidebarSessions(
            filteredSessions: filteredSessions,
            currentTabID: currentTabID,
            visibleSessionCount: effectiveVisibleSessionCount
        )
        let archivedSessionTabs = archivedSessionTabsForSidebarSnapshot(
            stashedTabs,
            searchText: sidebarSnapshot.searchText,
            prepareSortedRows: archivedSessionsExpanded
        )
        let searchActive = !sidebarSnapshot.searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let pagedArchivedTabs = searchActive
            ? archivedSessionTabs.sortedTabs
            : Array(archivedSessionTabs.sortedTabs.prefix(sidebarSnapshot.archivedVisibleSessionCount))
        let renderedSelectionOrder = pagedSessions.map {
            AgentSidebarSelectionIdentity.active(tabID: $0.tabID)
        } + pagedArchivedTabs.map {
            AgentSidebarSelectionIdentity.archived(stashedTabID: $0.id, tabID: $0.tab.id)
        }
        assert(Set(renderedSelectionOrder).count == renderedSelectionOrder.count)
        let projection = SidebarListProjection(
            workspaceID: workspaceID,
            filteredSessions: filteredSessions,
            pagedSessions: pagedSessions,
            effectiveVisibleSessionCount: effectiveVisibleSessionCount,
            archivedSessionTabsForHeader: archivedSessionTabs.filteredTabs,
            pagedArchivedSessionTabsForRows: pagedArchivedTabs,
            archivedDateInfoByStashedTabID: archivedSessionTabs.dateInfoByStashedTabID,
            archivedSessionIDByStashedTabID: archivedSessionTabs.sessionIDByStashedTabID,
            defaultCollapseSeedKeys: defaultCollapsedSidebarThreadKeys(
                in: canonicalRows,
                searchText: sidebarSnapshot.searchText
            ),
            existingSelectionIdentities: existingSelectionIdentities,
            renderedSelectionOrder: renderedSelectionOrder
        )
        sidebarListProjectionCache = (key, projection)
        #if DEBUG
            test_sidebarListProjectionBuildCount &+= 1
        #endif
        return projection
    }

    func clearArchiveConfirmation(for projection: SidebarListProjection) -> SidebarDeleteConfirmation? {
        let header = projection.archivedSessionTabsForHeader
        guard let workspaceID = projection.workspaceID, !header.isEmpty,
              canPerformDirectSidebarCommand(workspaceID: workspaceID),
              let resolve = promptManager?.agentSessionCascadeSnapshotResolver
        else { return nil }

        var ids = projection.archivedSessionIDByStashedTabID
        // A search can hide one of two archived chats that share a tab ID, or both if Clear takes one along with its parent.
        // With both among the targets, Clear refuses them.
        // An empty chat or one whose file is gone has no row to delete. Clear leaves its archived tab alone.
        let matches = Set(header.map { PromptViewModel.ArchivedTabMutationTarget(stashedTabID: $0.id, tabID: $0.tab.id) })
        let matchesCascade = resolve([], matches, .close, .sidebar)
        let taken = matches.union(matchesCascade.archivedTargets)
        let takenStashIDs = Set(taken.map(\.stashedTabID))
        let takenTabIDs = Set(taken.map(\.tabID))
        // Only the matches and the hidden chats are targets. A child that the cascade adds is not, so Clear stops if it leaves its parent.
        var archived = matches
        let lookup = archivedSidebarSessionLookup()
        for stash in workspaceManager?.activeWorkspace?.stashedTabs ?? [] where takenTabIDs.contains(stash.tab.id) && !takenStashIDs.contains(stash.id) {
            guard shouldShowArchivedSession(for: stash, lookup: lookup),
                  let id = archivedSessionID(for: stash, lookup: lookup)
            else { continue }
            archived.insert(.init(stashedTabID: stash.id, tabID: stash.tab.id))
            ids[stash.id] = id
        }
        var sessionIDs: [AgentSidebarSelectionIdentity: UUID?] = [:]
        for target in archived {
            sessionIDs.updateValue(ids[target.stashedTabID], forKey: .archived(stashedTabID: target.stashedTabID, tabID: target.tabID))
        }
        let cascade = archived == matches ? matchesCascade : resolve([], archived, .close, .sidebar)
        guard archived.allSatisfy({ cascade.archivedChats[$0]?.id == ids[$0.stashedTabID] }) else { return nil }
        return SidebarDeleteConfirmation(targets: .init(
            workspaceID: workspaceID,
            activeDeleteTabIDs: [],
            archivedDeleteTargets: archived,
            stashTabIDs: [],
            pinTabIDs: [],
            unpinTabIDs: [],
            sessionIDs: sessionIDs,
            confirmedCascade: cascade
        ))
    }

    func sidebarBulkMutationTargets(
        selectionState: AgentSidebarSelectionState,
        projection: SidebarListProjection,
        composeTabs: [ComposeTabState],
        stashedTabs: [StashedTab]
    ) -> SidebarBulkMutationTargets? {
        guard let workspaceID = projection.workspaceID,
              selectionState.workspaceID == workspaceID
        else { return nil }
        let selection = selectionState.selectedIdentities
        let validSelection = selection.intersection(projection.renderedSelectionOrder)
        guard validSelection == selection else { return nil }
        let activeRowsByID = Dictionary(uniqueKeysWithValues: projection.pagedSessions.map { ($0.tabID, $0) })
        let composeTabsByID = Dictionary(uniqueKeysWithValues: composeTabs.map { ($0.id, $0) })
        let archivedTabsByID = Dictionary(uniqueKeysWithValues: stashedTabs.map { ($0.id, $0) })
        var activeIDs: Set<UUID> = []
        var archivedTargets: Set<PromptViewModel.ArchivedTabMutationTarget> = []
        var stashIDs: Set<UUID> = []
        var pinIDs: Set<UUID> = []
        var unpinIDs: Set<UUID> = []

        for identity in validSelection {
            switch identity {
            case let .active(tabID):
                guard let row = activeRowsByID[tabID], let tab = composeTabsByID[tabID] else { return nil }
                activeIDs.insert(tabID)
                if row.canStash {
                    stashIDs.insert(tabID)
                }
                if tab.isPinned {
                    unpinIDs.insert(tabID)
                } else {
                    pinIDs.insert(tabID)
                }
            case let .archived(stashedTabID, tabID):
                guard archivedTabsByID[stashedTabID]?.tab.id == tabID else { return nil }
                archivedTargets.insert(.init(stashedTabID: stashedTabID, tabID: tabID))
            }
        }

        return SidebarBulkMutationTargets(
            workspaceID: workspaceID,
            activeDeleteTabIDs: activeIDs,
            archivedDeleteTargets: archivedTargets,
            stashTabIDs: stashIDs,
            pinTabIDs: pinIDs,
            unpinTabIDs: unpinIDs,
            sessionIDs: selectionState.selectedSessionIDs
        )
    }

    func seedDefaultCollapsedSidebarThreads(_ eligibleKeys: [AgentSidebarThreadKey]) {
        ui.sessionSidebar.seedDefaultCollapsedThreads(eligibleKeys: eligibleKeys)
    }

    func filteredSidebarSessions(
        for tabs: [ComposeTabState],
        currentTabID: UUID?,
        searchText: String? = nil,
        diagnosticSource: String? = nil
    ) -> [SidebarSession] {
        filteredSidebarSessions(
            listedSidebarSessions(for: tabs, currentTabID: currentTabID),
            inputTabCount: tabs.count,
            currentTabID: currentTabID,
            searchText: searchText ?? sessionSidebarSearchText,
            diagnosticSource: diagnosticSource ?? "unknown"
        )
    }

    private func filteredSidebarSessions(
        _ sortedSessions: [SidebarSession],
        inputTabCount: Int,
        currentTabID: UUID?,
        searchText: String,
        diagnosticSource: String
    ) -> [SidebarSession] {
        #if DEBUG
            let startMS = AgentModePerfDiagnostics.timestampMSIfEnabled()
        #endif
        let source = diagnosticSource.isEmpty ? "unknown" : diagnosticSource
        let effectiveSearchText = searchText
        let searchTrimmed = effectiveSearchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let result: [SidebarSession]
        if searchTrimmed.isEmpty {
            result = sidebarRowsApplyingThreadCollapse(
                sortedSessions,
                currentTabID: currentTabID,
                searchText: effectiveSearchText,
                diagnosticSource: source
            )
        } else {
            // Build session ID lookup for ancestor inclusion
            let sessionByID: [UUID: SidebarSession] = Dictionary(
                sortedSessions.compactMap { s -> (UUID, SidebarSession)? in
                    guard let sid = s.sessionID else { return nil }
                    return (sid, s)
                },
                uniquingKeysWith: { _, new in new }
            )

            let query = AgentSessionSearchQuery.parse(searchTrimmed)

            // Collect direct matches and include their ancestor chain so matching
            // child sessions remain visible in threaded context. Do not inject
            // the active session unless it is an actual match; otherwise sidebar
            // search presents false positives for arbitrary queries.
            var matchedIDs = Set<UUID>()
            for session in sortedSessions {
                if AgentSessionSearchMatcher.matches(query: query, fields: session.searchFields) {
                    matchedIDs.insert(session.id)
                    var cursor = session.parentSessionID
                    var visitedSessionIDs: Set<UUID> = []
                    while let pid = cursor,
                          visitedSessionIDs.insert(pid).inserted,
                          let parent = sessionByID[pid]
                    {
                        matchedIDs.insert(parent.id)
                        cursor = parent.parentSessionID
                    }
                }
            }

            let filtered = sortedSessions.filter { matchedIDs.contains($0.id) }
            result = sidebarRowsApplyingThreadCollapse(
                filtered,
                currentTabID: currentTabID,
                searchText: effectiveSearchText,
                diagnosticSource: source
            )
        }
        #if DEBUG
            AgentModePerfDiagnostics.durationEvent(
                "sidebar.filteredSessions",
                startMS: startMS,
                fields: [
                    "canonicalCount": String(sortedSessions.count),
                    "currentTabID": AgentModePerfDiagnostics.shortID(currentTabID),
                    "filteredCount": String(result.count),
                    "inputTabCount": String(inputTabCount),
                    "searchActive": String(!searchTrimmed.isEmpty),
                    "source": source
                ]
            )
        #endif
        return result
    }

    private func sidebarRowsApplyingThreadCollapse(
        _ rows: [SidebarSession],
        currentTabID: UUID?,
        searchText: String,
        diagnosticSource: String
    ) -> [SidebarSession] {
        #if DEBUG
            let startMS = AgentModePerfDiagnostics.timestampMSIfEnabled()
        #endif
        let isSearching = !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let source = diagnosticSource.isEmpty ? "unknown" : diagnosticSource
        let collapsedThreadKeys = ui.sessionSidebar.snapshot.collapsedThreadKeys
        guard !rows.isEmpty else {
            #if DEBUG
                AgentModePerfDiagnostics.durationEvent(
                    "sidebar.threadCollapse",
                    startMS: startMS,
                    fields: [
                        "collapsedThreadKeyCount": String(collapsedThreadKeys.count),
                        "displayedRowCount": "0",
                        "hasCurrentTab": String(currentTabID != nil),
                        "hiddenDescendantTotal": "0",
                        "inputRowCount": "0",
                        "searchActive": String(isSearching),
                        "source": source
                    ]
                )
            #endif
            return []
        }
        var parentIndexByIndex = [Int?](repeating: nil, count: rows.count)
        var stack: [Int] = []

        for index in rows.indices {
            while let candidateParentIndex = stack.last,
                  rows[candidateParentIndex].depth >= rows[index].depth
            {
                stack.removeLast()
            }
            parentIndexByIndex[index] = stack.last
            stack.append(index)
        }

        var subtreeSizes = Array(repeating: 1, count: rows.count)
        var subtreeActivityDates = rows.map { sidebarThreadActivityDate(for: $0) }
        var subtreeContainsActiveTab = rows.map { row in
            guard let currentTabID else { return false }
            return row.tabID == currentTabID
        }
        // Count how many rows in each row's subtree carry an unseen
        // run-state attention badge. If a collapsed parent hides a descendant
        // that needs attention, we surface that on the parent's collapsed-
        // count chip.
        let attentionByTabID = ui.sessionSidebar.snapshot.attentionRunStateByTabID
        let unseenFailureTabIDs = unseenTabActivityFailureTabIDs(in: workspaceManager?.activeWorkspaceID)
        func hasUnseenAttention(_ row: SidebarSession) -> Bool {
            attentionByTabID[row.tabID] != nil || unseenFailureTabIDs.contains(row.tabID)
        }
        var subtreeAttentionCounts = rows.map { hasUnseenAttention($0) ? 1 : 0 }
        for index in rows.indices.reversed() {
            guard let parentIndex = parentIndexByIndex[index] else { continue }
            subtreeSizes[parentIndex] += subtreeSizes[index]
            if subtreeActivityDates[index] > subtreeActivityDates[parentIndex] {
                subtreeActivityDates[parentIndex] = subtreeActivityDates[index]
            }
            subtreeContainsActiveTab[parentIndex] = subtreeContainsActiveTab[parentIndex] || subtreeContainsActiveTab[index]
            subtreeAttentionCounts[parentIndex] += subtreeAttentionCounts[index]
        }

        var hasChildren = Array(repeating: false, count: rows.count)
        for parentIndex in parentIndexByIndex.compactMap(\.self) {
            hasChildren[parentIndex] = true
        }

        var hiddenByCollapsedAncestor = Array(repeating: false, count: rows.count)
        var displayedRows: [SidebarSession] = []
        var hiddenDescendantTotal = 0
        displayedRows.reserveCapacity(rows.count)

        for index in rows.indices {
            guard !hiddenByCollapsedAncestor[index] else { continue }
            let key = AgentSidebarThreadKey.key(sessionID: rows[index].sessionID, tabID: rows[index].tabID)
            let rowIsActive = currentTabID.map { rows[index].tabID == $0 } ?? false
            let descendantContainsActiveTab = subtreeContainsActiveTab[index] && !rowIsActive
            let shouldCollapse = hasChildren[index]
                && !isSearching
                && collapsedThreadKeys.contains(key)
                && !descendantContainsActiveTab
            let hiddenDescendantCount = shouldCollapse ? max(0, subtreeSizes[index] - 1) : 0
            hiddenDescendantTotal += hiddenDescendantCount
            // Subtract the parent's own attention (if any) — the parent row
            // keeps its own indicator and we only want to report attention
            // hidden *beneath* the collapsed chevron.
            let selfAttention = hasUnseenAttention(rows[index]) ? 1 : 0
            let hiddenAttentionCount = shouldCollapse
                ? max(0, subtreeAttentionCounts[index] - selfAttention)
                : 0

            displayedRows.append(sidebarRow(
                rows[index],
                threadKey: key,
                hasThreadChildren: hasChildren[index],
                isThreadCollapsed: shouldCollapse,
                hiddenThreadDescendantCount: hiddenDescendantCount,
                hiddenThreadDescendantAttentionCount: hiddenAttentionCount,
                threadActivityDate: subtreeActivityDates[index]
            ))

            guard shouldCollapse, hiddenDescendantCount > 0 else { continue }
            let firstDescendantIndex = index + 1
            let endIndex = min(rows.count, firstDescendantIndex + hiddenDescendantCount)
            for descendantIndex in firstDescendantIndex ..< endIndex {
                hiddenByCollapsedAncestor[descendantIndex] = true
            }
        }
        #if DEBUG
            AgentModePerfDiagnostics.durationEvent(
                "sidebar.threadCollapse",
                startMS: startMS,
                fields: [
                    "collapsedThreadKeyCount": String(collapsedThreadKeys.count),
                    "displayedRowCount": String(displayedRows.count),
                    "hasCurrentTab": String(currentTabID != nil),
                    "hiddenDescendantTotal": String(hiddenDescendantTotal),
                    "inputRowCount": String(rows.count),
                    "searchActive": String(isSearching),
                    "source": source
                ]
            )
        #endif
        return displayedRows
    }

    private func sidebarThreadActivityDate(for row: SidebarSession) -> Date {
        row.lastUserMessageAt ?? row.activityDate
    }

    private func sidebarRow(
        _ row: SidebarSession,
        threadKey: AgentSidebarThreadKey,
        hasThreadChildren: Bool,
        isThreadCollapsed: Bool,
        hiddenThreadDescendantCount: Int,
        hiddenThreadDescendantAttentionCount: Int,
        threadActivityDate: Date
    ) -> SidebarSession {
        SidebarSession(
            id: row.id,
            tabID: row.tabID,
            title: row.title,
            lastUserMessageAt: row.lastUserMessageAt,
            activityDate: row.activityDate,
            isPinned: row.isPinned,
            sessionID: row.sessionID,
            canStash: row.canStash,
            parentSessionID: row.parentSessionID,
            depth: row.depth,
            isMCPControlled: row.isMCPControlled,
            worktree: row.worktree,
            worktreeMergeAttention: row.worktreeMergeAttention,
            threadKey: threadKey,
            hasThreadChildren: hasThreadChildren,
            isThreadCollapsed: isThreadCollapsed,
            hiddenThreadDescendantCount: hiddenThreadDescendantCount,
            hiddenThreadDescendantAttentionCount: hiddenThreadDescendantAttentionCount,
            threadActivityDate: threadActivityDate,
            searchFields: row.searchFields
        )
    }

    func effectiveSidebarVisibleSessionCount(
        filteredSessions: [SidebarSession],
        currentTabID: UUID?,
        visibleSessionCount: Int? = nil
    ) -> Int {
        #if DEBUG
            let startMS = AgentModePerfDiagnostics.timestampMSIfEnabled()
        #endif
        let requestedVisibleCount = max(0, visibleSessionCount ?? sessionSidebarVisibleSessionCount)
        let activeIndex: Int?
        let result: Int
        if let currentTabID,
           let foundActiveIndex = filteredSessions.firstIndex(where: { $0.tabID == currentTabID })
        {
            activeIndex = foundActiveIndex
            result = min(filteredSessions.count, max(requestedVisibleCount, foundActiveIndex + 1))
        } else {
            activeIndex = nil
            result = min(filteredSessions.count, requestedVisibleCount)
        }
        #if DEBUG
            AgentModePerfDiagnostics.durationEvent(
                "sidebar.visibleCount.effective",
                startMS: startMS,
                fields: [
                    "activeIndex": activeIndex.map(String.init) ?? "n/a",
                    "currentTabID": AgentModePerfDiagnostics.shortID(currentTabID),
                    "effectiveVisibleCount": String(result),
                    "expandedForActive": String(result > requestedVisibleCount),
                    "filteredCount": String(filteredSessions.count),
                    "requestedVisibleCount": String(requestedVisibleCount)
                ]
            )
        #endif
        return result
    }

    func effectiveSidebarVisibleSessionCount(
        for tabs: [ComposeTabState],
        currentTabID: UUID?,
        searchText: String? = nil,
        visibleSessionCount: Int? = nil
    ) -> Int {
        let filtered = filteredSidebarSessions(
            for: tabs,
            currentTabID: currentTabID,
            searchText: searchText
        )
        return effectiveSidebarVisibleSessionCount(
            filteredSessions: filtered,
            currentTabID: currentTabID,
            visibleSessionCount: visibleSessionCount
        )
    }

    func pagedSidebarSessions(
        filteredSessions: [SidebarSession],
        currentTabID: UUID?,
        visibleSessionCount: Int? = nil
    ) -> [SidebarSession] {
        let limit = effectiveSidebarVisibleSessionCount(
            filteredSessions: filteredSessions,
            currentTabID: currentTabID,
            visibleSessionCount: visibleSessionCount
        )
        return Array(filteredSessions.prefix(limit))
    }

    func pagedSidebarSessions(
        for tabs: [ComposeTabState],
        currentTabID: UUID?,
        searchText: String? = nil,
        visibleSessionCount: Int? = nil
    ) -> [SidebarSession] {
        let filtered = filteredSidebarSessions(
            for: tabs,
            currentTabID: currentTabID,
            searchText: searchText
        )
        return pagedSidebarSessions(
            filteredSessions: filtered,
            currentTabID: currentTabID,
            visibleSessionCount: visibleSessionCount
        )
    }

    func sessionSidebarOrderedTabIDs(
        for tabs: [ComposeTabState],
        currentTabID: UUID?,
        searchText: String? = nil
    ) -> [UUID] {
        filteredSidebarSessions(
            for: tabs,
            currentTabID: currentTabID,
            searchText: searchText
        )
        .map(\.tabID)
    }

    func adjacentSidebarSessionTabID(
        from activeTabID: UUID?,
        forward: Bool,
        in tabs: [ComposeTabState],
        currentTabID: UUID?,
        searchText: String? = nil,
        visibleSessionCount: Int? = nil
    ) -> UUID? {
        let orderedTabIDs = pagedSidebarSessions(
            for: tabs,
            currentTabID: currentTabID,
            searchText: searchText,
            visibleSessionCount: visibleSessionCount
        )
        .map(\.tabID)
        guard !orderedTabIDs.isEmpty else { return nil }
        guard orderedTabIDs.count > 1 else { return orderedTabIDs.first }
        guard let activeTabID,
              let currentIndex = orderedTabIDs.firstIndex(of: activeTabID)
        else {
            return forward ? orderedTabIDs.first : orderedTabIDs.last
        }
        let offset = forward ? 1 : -1
        let nextIndex = (currentIndex + offset + orderedTabIDs.count) % orderedTabIDs.count
        return orderedTabIDs[nextIndex]
    }

    func sessionSidebarShortcutTabID(
        at index: Int,
        in tabs: [ComposeTabState],
        currentTabID: UUID?,
        searchText: String? = nil,
        visibleSessionCount: Int? = nil
    ) -> UUID? {
        guard index >= 0 else { return nil }
        let pagedSessions = pagedSidebarSessions(
            for: tabs,
            currentTabID: currentTabID,
            searchText: searchText,
            visibleSessionCount: visibleSessionCount
        )
        guard index < pagedSessions.count else { return nil }
        return pagedSessions[index].tabID
    }

    func adjacentParentSidebarSessionTabID(
        from activeTabID: UUID?,
        forward: Bool,
        in tabs: [ComposeTabState]
    ) -> UUID? {
        Self.adjacentParentSidebarSessionTabID(
            from: activeTabID,
            forward: forward,
            rows: listedSidebarSessions(for: tabs, currentTabID: activeTabID)
        )
    }

    static func adjacentParentSidebarSessionTabID(
        from activeTabID: UUID?,
        forward: Bool,
        rows: [SidebarSession]
    ) -> UUID? {
        let rootIndices = rows.indices.filter { rows[$0].depth == 0 }
        guard !rootIndices.isEmpty else { return nil }
        guard rootIndices.count > 1 else {
            let rootIndex = rootIndices[0]
            let rootTabID = rows[rootIndex].tabID
            guard let activeTabID,
                  let activeIndex = rows.firstIndex(where: { $0.tabID == activeTabID })
            else {
                return rootTabID
            }
            return activeIndex == rootIndex ? nil : rootTabID
        }
        guard let activeTabID,
              let activeIndex = rows.firstIndex(where: { $0.tabID == activeTabID })
        else {
            return rows[forward ? rootIndices[0] : rootIndices[rootIndices.count - 1]].tabID
        }

        let currentRootOrdinal = rootIndices.lastIndex(where: { $0 <= activeIndex }) ?? 0
        let offset = forward ? 1 : -1
        let nextRootOrdinal = (currentRootOrdinal + offset + rootIndices.count) % rootIndices.count
        return rows[rootIndices[nextRootOrdinal]].tabID
    }

    /// Deterministic ordering for the Agent Mode tab sidebar fallback.
    func sortTabsForSessionSidebar(_ tabs: [ComposeTabState]) -> [ComposeTabState] {
        let sortDates = Dictionary(uniqueKeysWithValues: tabs.map { ($0.id, sessionListSortDate(for: $0.id)) })
        let originalOrder = Dictionary(uniqueKeysWithValues: tabs.enumerated().map { ($1.id, $0) })
        let useFrozenRestoreOrder = shouldFreezeSidebarOrdering(for: tabs)
        let baseSortedTabs = tabs.sorted { lhs, rhs in
            let lhsIndex = originalOrder[lhs.id] ?? .max
            let rhsIndex = originalOrder[rhs.id] ?? .max
            if useFrozenRestoreOrder {
                let lhsFrozenIndex = frozenSidebarOrderIndex(for: lhs.id, fallback: lhsIndex)
                let rhsFrozenIndex = frozenSidebarOrderIndex(for: rhs.id, fallback: rhsIndex)
                if lhsFrozenIndex != rhsFrozenIndex {
                    return lhsFrozenIndex < rhsFrozenIndex
                }
            }

            let lhsDate = sortDates[lhs.id] ?? nil
            let rhsDate = sortDates[rhs.id] ?? nil
            switch (lhsDate, rhsDate) {
            case let (lhsDate?, rhsDate?):
                if lhsDate != rhsDate {
                    return lhsDate > rhsDate
                }
            case (.some, .none):
                return true
            case (.none, .some):
                return false
            case (.none, .none):
                break
            }

            if lhsIndex != rhsIndex {
                return lhsIndex < rhsIndex
            }
            return lhs.id.uuidString < rhs.id.uuidString
        }
        return prefixedPinnedTabs(baseSortedTabs)
    }

    func computeLastUserMessageDate(in items: [AgentChatItem]) -> Date? {
        Self.computeLastUserMessageDateNonisolated(in: items)
    }

    private nonisolated static func computeLastUserMessageDateNonisolated(in items: [AgentChatItem]) -> Date? {
        AgentTranscriptIO.lastUserInteractionDate(in: items)
    }
}

// MARK: - Worktree visual indicators

@MainActor
extension AgentModeViewModel {
    /// Worktree visual indicators for the Agent session bound to `tabID`, in
    /// binding order. Reads live-session bindings when available, otherwise the
    /// persisted session index entry so restored sessions still resolve.
    func worktreeIndicators(forTabID tabID: UUID) -> [AgentWorktreeIndicator] {
        AgentWorktreeIndicatorResolver.indicators(for: worktreeBindingSummaries(forTabID: tabID))
    }

    /// Worktree indicators for `tabID` keyed by logical workspace-root path.
    /// Both the raw and standardized path forms are inserted so callers can
    /// match a workspace root row regardless of how its path was recorded.
    func worktreeIndicatorsByLogicalRootPath(forTabID tabID: UUID) -> [String: AgentWorktreeIndicator] {
        var map: [String: AgentWorktreeIndicator] = [:]
        for indicator in worktreeIndicators(forTabID: tabID) {
            let raw = indicator.logicalRootPath.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !raw.isEmpty else { continue }
            map[raw] = indicator
            map[URL(fileURLWithPath: raw).standardizedFileURL.path] = indicator
        }
        return map
    }

    private func worktreeBindingSummaries(forTabID tabID: UUID) -> [AgentSessionWorktreeBindingSummary] {
        guard let sessionID = boundSessionID(for: tabID) else { return [] }
        if let liveSession = sessions[tabID],
           liveSession.activeAgentSessionID == sessionID,
           !liveSession.worktreeBindings.isEmpty
        {
            return liveSession.worktreeBindings.worktreeBindingSummaries
        }
        guard let entry = preferredSidebarEntry(for: tabID), entry.id == sessionID else { return [] }
        return entry.worktreeBindingSummaries
    }

    /// Worktree merge attentions for `tabID` keyed by logical workspace-root
    /// paths. The active merge attention is attached to every root that is
    /// either bound as the merge source or whose path matches the merge target
    /// worktree path so the workspace roots section can render a `MERGE → X`
    /// capsule without layout jitter.
    func worktreeMergeAttentionsByLogicalRootPath(forTabID tabID: UUID) -> [String: AgentWorktreeMergeAttention] {
        let operations = worktreeMergeOperations(forTabID: tabID)
        guard let attention = AgentWorktreeMergeBlockerSelector.sidebarAttention(in: operations) else {
            return [:]
        }
        let bindings = worktreeBindingSummaries(forTabID: tabID)
        var map: [String: AgentWorktreeMergeAttention] = [:]
        let registerPath: (String) -> Void = { raw in
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            map[trimmed] = attention
            map[URL(fileURLWithPath: trimmed).standardizedFileURL.path] = attention
        }
        for binding in bindings {
            registerPath(binding.logicalRootPath)
        }
        registerPath(attention.targetPath)
        return map
    }

    private func worktreeMergeOperations(forTabID tabID: UUID) -> [AgentSessionWorktreeMergeOperation] {
        guard let sessionID = boundSessionID(for: tabID),
              let liveSession = sessions[tabID],
              liveSession.activeAgentSessionID == sessionID
        else { return [] }
        return liveSession.worktreeMergeOperations
    }
}
