import CryptoKit
import Foundation

/// Joins this window's unsent changes to a workspace with a document that somebody else has saved since.
enum WorkspaceDocumentMerge {
    /// Returns `incoming` with the changes put back that `local` made since `base`. When both sides changed
    /// a value, this window's stays, and another prompt goes into a copy of its tab. `keepsOwnChanges` says
    /// whether the result still has something to save.
    ///
    /// `origins` has, by tab ID, what this window's version of a tab comes from when the base can lack that
    /// tab: a copy as this window last wrote it, or a tab as it was before the other side closed it. Returns nil
    /// when a document lists a tab or a preset twice, because the two can't be told apart.
    static func merge(
        base: WorkspaceModel,
        local: WorkspaceModel,
        incoming: WorkspaceModel,
        origins: inout [UUID: ComposeTabState]
    ) -> (workspace: WorkspaceModel, keepsOwnChanges: Bool)? {
        let documents = [base, local, incoming]
        guard !documents.contains(where: listsAnItemTwice) else { return nil }

        var fields = Fields(base: base, local: local, result: incoming)
        fields.keepChanges(
            of: \.name, \.isHiddenInMenus, \.customPath, \.lastSearchQuery, \.copyPresetId, \.copyCustomizations,
            \.chatPresetId, \.activePresetID
        )
        var result = fields.result
        result.repoPaths = mergedPaths(base: base.repoPaths, local: local.repoPaths, incoming: incoming.repoPaths)
        result.presets = mergedList(documents.map(\.presets), isWorthKeeping: !=) { base, local, incoming in
            local == base ? incoming : local
        }
        if let active = result.activePresetID, !result.presets.contains(where: { $0.id == active }) {
            result.activePresetID = result.presets.first { $0.id == incoming.activePresetID }?.id
        }

        let texts = documents.map { Dictionary(uniqueKeysWithValues: allTabs(of: $0).map { ($0.id, $0.promptText) }) }
        for tab in allTabs(of: base) where texts[1][tab.id] != nil && texts[2][tab.id] == nil {
            origins[tab.id] = tab
        }
        var conflicts: [(tab: ComposeTabState, previousText: String)] = []
        let tabs = mergedList(documents.map(allTabs), isWorthKeeping: hasOwnContent) { base, local, incoming in
            // Two windows can add the same tab, such as the copy of one source tab. Without a known origin, both
            // texts count as new. They also do if the other document still has the original text in another tab,
            // because then nobody has typed over it.
            var origin = base ?? origins[local.id] ?? incoming
            if base == nil, origins[local.id] == nil || texts[2].contains(where: { $0.key != local.id && $0.value == origin.promptText }) {
                origin.promptText = ""
            }
            if ![origin.promptText, local.promptText, ""].contains(incoming.promptText), local.promptText != origin.promptText {
                conflicts.append((incoming, origin.promptText))
            }
            return mergedTab(base: origin, local: local, incoming: incoming)
        }
        place(tabs, in: &result, documents: documents)
        for conflict in conflicts {
            // A copy with the text that the source tab had before is outdated. If both sides still have that text
            // in a tab, maybe nobody has typed over it, and it stays.
            let isOutdated = texts[1...].contains { !$0.values.contains(conflict.previousText) }
            putCopy(of: conflict.tab, replacing: isOutdated ? conflict.previousText : nil, into: &result, origins: &origins)
        }

        // The selected tab, the workspace's copies of its prompt and prompt list, and the time of use don't
        // count as changes. Two windows that show different tabs would otherwise save in turns without end.
        let keepsOwnChanges = result != incoming
        if keepsOwnChanges {
            result.dateModified = max(local.dateModified, incoming.dateModified)
        }
        result.lastUsed = max(local.lastUsed, incoming.lastUsed)
        let selected = [local.activeComposeTabID, incoming.activeComposeTabID].compactMap(\.self)
        result.activeComposeTabID = selected.first { id in result.composeTabs.contains { $0.id == id } }
            ?? result.composeTabs.first?.id
        return (result, keepsOwnChanges)
    }

    /// The ID of a copy tab. It depends only on the source tab, so every window and every later launch finds
    /// the same copy.
    static func copyID(of tabID: UUID, number: Int) -> UUID {
        SHA256.hash(data: Data("\(tabID.uuidString)/other-window/\(number)".utf8)).withUnsafeBytes {
            UUID(uuid: $0.loadUnaligned(as: uuid_t.self))
        }
    }

    // MARK: - Fields and lists

    private struct Fields<Value> {
        let base: Value
        let local: Value
        var result: Value

        mutating func keepChanges<each Field: Equatable>(of fields: repeat WritableKeyPath<Value, each Field>) {
            repeat keepChange(of: each fields)
        }

        private mutating func keepChange(of field: WritableKeyPath<Value, some Equatable>) {
            guard local[keyPath: field] != base[keyPath: field] else { return }
            result[keyPath: field] = local[keyPath: field]
        }
    }

    static func listsAnItemTwice(_ document: WorkspaceModel) -> Bool {
        [allTabs(of: document).map(\.id), document.presets.map(\.id)].contains { Set($0).count != $0.count }
    }

    /// Merges `[base, local, incoming]` by ID, in the incoming order unless this window reordered the items.
    /// An item that one side removed is gone, unless the other side changed it in a way worth keeping.
    private static func mergedList<Item: Identifiable>(
        _ documents: [[Item]],
        isWorthKeeping: (_ item: Item, _ base: Item) -> Bool,
        merged: (_ base: Item?, _ local: Item, _ incoming: Item) -> Item
    ) -> [Item] {
        let byID = documents.map { Dictionary($0.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first }) }
        let isReordered = documents[1].map(\.id).filter { byID[0][$0] != nil }
            != documents[0].map(\.id).filter { byID[1][$0] != nil }
        let (leading, other) = isReordered ? (1, 2) : (2, 1)
        var ids = documents[leading].map(\.id)
        for (index, item) in documents[other].enumerated() where byID[leading][item.id] == nil {
            ids.insert(item.id, at: min(index, ids.count))
        }
        return ids.compactMap { id in
            let base = byID[0][id]
            switch (byID[1][id], byID[2][id]) {
            case let (local?, incoming?): return merged(base, local, incoming)
            case let (item?, nil), let (nil, item?): return base.map { isWorthKeeping(item, $0) } ?? true ? item : nil
            case (nil, nil): return nil
            }
        }
    }

    private static func mergedPaths(base: [String], local: [String], incoming: [String]) -> [String] {
        let normalized = WorkspaceManagerViewModel.normalizedRepoPathsForComparison
        let (basePaths, localPaths, incomingPaths) = (normalized(base), normalized(local), normalized(incoming))
        guard localPaths != basePaths else { return incoming }
        guard incomingPaths != basePaths else { return local }
        return zip(incoming, incomingPaths).filter { !basePaths.contains($1) || localPaths.contains($1) }.map(\.0)
            + zip(local, localPaths).filter { !basePaths.contains($1) && !incomingPaths.contains($1) }.map(\.0)
    }

    // MARK: - Tabs

    private static func allTabs(of workspace: WorkspaceModel) -> [ComposeTabState] {
        workspace.composeTabs + workspace.stashedTabs.map(\.tab)
    }

    /// Whether a tab that the other side closed has something in it that would be missed.
    private static func hasOwnContent(_ tab: ComposeTabState, comparedTo base: ComposeTabState) -> Bool {
        tab.promptText != base.promptText || tab.name != base.name || tab.isPinned != base.isPinned
            || tab.activeAgentSessionID != base.activeAgentSessionID || tab.activeChatSessionID != base.activeChatSessionID
            || tab.contextBuilder.instructions != base.contextBuilder.instructions
            || tab.contextOverrides != base.contextOverrides
    }

    /// Whether `local` has something that would be missed if only `base` were left. The app changes other values by
    /// itself when it opens a workspace, such as the chat, the selected presets and the open folders.
    static func hasContentToMiss(_ local: WorkspaceModel, comparedTo base: WorkspaceModel) -> Bool {
        let normalized = WorkspaceManagerViewModel.normalizedRepoPathsForComparison
        return local.name != base.name || local.presets != base.presets
            || normalized(local.repoPaths) != normalized(base.repoPaths)
            || !allTabs(of: local).allSatisfy { tab in
                allTabs(of: base).contains { old in
                    tab.id == old.id && tab.promptText == old.promptText && tab.name == old.name && tab.isPinned == old.isPinned
                        && tab.contextBuilder.instructions == old.contextBuilder.instructions
                        && Set(tab.selection.selectedPaths).isSubset(of: old.selection.selectedPaths)
                }
            }
    }

    private static func mergedTab(base: ComposeTabState, local: ComposeTabState, incoming: ComposeTabState) -> ComposeTabState {
        var local = local
        // Another order of the same files isn't a change of this window.
        if local.selection.isEquivalent(to: base.selection) {
            local.selection = base.selection
        }
        var fields = Fields(base: base, local: local, result: incoming)
        fields.keepChanges(
            of: \.name, \.isPinned, \.activeChatSessionID, \.activeAgentSessionID, \.worktreeScope, \.selection,
            \.expandedFolders, \.promptText, \.selectedMetaPromptIDs, \.activeSubView, \.contextOverrides,
            \.contextBuilder.instructions, \.contextBuilder.followUpTypeRaw, \.contextBuilder.selectedContextBuilderPromptIDs
        )
        if fields.result != incoming {
            fields.result.lastModified = max(local.lastModified, incoming.lastModified)
        }
        return fields.result
    }

    /// Splits the merged tabs into open and archived ones. Archiving and restoring are changes like any other.
    private static func place(_ tabs: [ComposeTabState], in result: inout WorkspaceModel, documents: [WorkspaceModel]) {
        let isArchived = documents.map { document in
            Dictionary(uniqueKeysWithValues: document.composeTabs.map { ($0.id, false) }
                + document.stashedTabs.map { ($0.tab.id, true) })
        }
        let stashes = Dictionary(
            (documents[2].stashedTabs + documents[1].stashedTabs).map { ($0.tab.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        result.composeTabs = []
        result.stashedTabs = []
        for tab in tabs {
            let (base, local, incoming) = (isArchived[0][tab.id], isArchived[1][tab.id], isArchived[2][tab.id])
            if (local == base ? incoming ?? local : local ?? incoming) == true, var stash = stashes[tab.id] {
                stash.tab = tab
                result.stashedTabs.append(stash)
            } else {
                result.composeTabs.append(tab)
            }
        }
        // Without an open tab, the model's cleanup would make one from an old prompt field.
        if result.composeTabs.isEmpty {
            result.composeTabs = documents[2].composeTabs.map { open in tabs.first { $0.id == open.id } ?? open }
            result.stashedTabs.removeAll { isArchived[2][$0.tab.id] == false }
        }
    }

    /// Puts another window's text for a tab into that tab's copy. It replaces only `outdatedText`, and only if this
    /// window put that text there and nobody has edited the copy since. Otherwise the text goes into the next copy.
    private static func putCopy(
        of tab: ComposeTabState,
        replacing outdatedText: String?,
        into workspace: inout WorkspaceModel,
        origins: inout [UUID: ComposeTabState]
    ) {
        for number in 1... {
            let id = copyID(of: tab.id, number: number)
            if let index = workspace.composeTabs.firstIndex(where: { $0.id == id }) {
                let text = workspace.composeTabs[index].promptText
                if text == tab.promptText {
                    return
                }
                guard text == outdatedText, let own = origins[id], own.promptText == text,
                      own.lastModified == workspace.composeTabs[index].lastModified else { continue }
                workspace.composeTabs[index].promptText = tab.promptText
                workspace.composeTabs[index].lastModified = tab.lastModified
                origins[id] = workspace.composeTabs[index]
            } else if workspace.stashedTabs.contains(where: { $0.tab.id == id }) {
                continue
            } else {
                var copy = tab
                copy.id = id
                copy.name = number == 1 ? "\(tab.name) (other window)" : "\(tab.name) (other window \(number))"
                copy.isPinned = false
                copy.activeChatSessionID = nil
                copy.activeAgentSessionID = nil
                let source = workspace.composeTabs.firstIndex { $0.id == tab.id }
                let index = source.map { $0 + number } ?? workspace.composeTabs.count
                workspace.composeTabs.insert(copy, at: min(index, workspace.composeTabs.count))
                origins[id] = copy
            }
            return
        }
    }
}
