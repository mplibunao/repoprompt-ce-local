#if DEBUG
    import AppKit
    @testable import RepoPromptApp
    import SwiftUI
    import XCTest

    @MainActor
    final class AgentSidebarRenderingTests: XCTestCase {
        private var previousPerfOverride: Bool?

        override func setUp() async throws {
            try await super.setUp()
            _ = NSApplication.shared
            previousPerfOverride = AgentModePerfDiagnostics.debugProcessOverrideEnabled
            AgentSidebarRowRenderProbe.onActiveRows = nil
            AgentSidebarRowRenderProbe.onActiveRowBody = nil
        }

        override func tearDown() async throws {
            AgentSidebarRowRenderProbe.onActiveRows = nil
            AgentSidebarRowRenderProbe.onActiveRowBody = nil
            AgentModePerfDiagnostics.setDebugProcessOverrideEnabled(previousPerfOverride)
            try await super.tearDown()
        }

        func testSingleTitleChangeRedrawsOneRowAndUnrelatedPromptPublishRedrawsNone() async throws {
            let fixture = Fixture(chatCount: 40)
            AgentModePerfDiagnostics.setDebugProcessOverrideEnabled(true)
            let listBodiesAtStart = Self.perfCounter("ui.body.agentSessionsList")
            let parentTracker = ParentUpdateTracker()
            var renderedModels: [AgentSidebarRowModel] = []
            AgentSidebarRowRenderProbe.onActiveRowBody = { model, _ in
                renderedModels.append(model)
            }

            let host = fixture.host(parentTracker: parentTracker)
            try await waitUntil(in: host, label: "all 40 rows render initially") {
                Set(renderedModels.map(\.tabID)).count == 40
            }
            XCTAssertEqual(Set(renderedModels.map(\.tabID)).count, 40)

            // 1. Renaming one chat redraws only that row.
            let targetIndex = 20
            let targetTabID = fixture.workspace.composeTabs[targetIndex].id
            let renamedTitle = "Chat 20 Renamed"
            renderedModels.removeAll()

            fixture.workspace.composeTabs[targetIndex].name = renamedTitle
            fixture.publishTabs()
            try await waitUntil(in: host, label: "renamed row redraws with new title") {
                renderedModels.contains { $0.tabID == targetTabID && $0.title == renamedTitle }
            }

            XCTAssertEqual(
                Set(renderedModels.map(\.tabID)),
                [targetTabID],
                "Renaming one chat must redraw only that row"
            )

            // 2. An unrelated PromptViewModel publish redraws the observing parent but zero list/row bodies.
            renderedModels.removeAll()
            let listBodiesBefore = Self.perfCounter("ui.body.agentSessionsList")
            XCTAssertGreaterThan(listBodiesBefore, listBodiesAtStart, "The list body counter must record the initial layout")

            fixture.prompt.promptText = "Unrelated prompt edit"
            try await waitUntil(in: host, label: "parent applied the new prompt to the hosted view") {
                parentTracker.renderedPrompt == "Unrelated prompt edit"
            }

            XCTAssertTrue(
                renderedModels.isEmpty,
                "An unrelated PromptViewModel publish must redraw zero sidebar rows"
            )
            XCTAssertEqual(
                Self.perfCounter("ui.body.agentSessionsList") - listBodiesBefore,
                0,
                "An unrelated PromptViewModel publish must not redraw AgentModeSessionsListView"
            )
        }

        func testShiftClickUsesLatestRenderedOrderWhenRowModelIsUnchanged() async throws {
            let fixture = Fixture(chatCount: 3)
            let tabs = fixture.workspace.composeTabs.map(\.id)
            let tabA = tabs[0]
            let tabB = tabs[1]
            let tabC = tabs[2]
            var order: [UUID] = []
            var rows: [UUID: AgentSessionRow] = [:]
            AgentSidebarRowRenderProbe.onActiveRows = { order = $0.map(\.id) }
            AgentSidebarRowRenderProbe.onActiveRowBody = { model, row in rows[model.tabID] = row }
            let host = fixture.host()
            try await waitUntil(in: host, label: "three chats in their original order") {
                order == tabs && rows.count == 3
            }
            let selectA = try XCTUnwrap(rows[tabA]?.onSelectionGesture)
            XCTAssertEqual(selectA(.toggle), .selectionChanged)
            try await waitUntil(in: host, label: "A selected and C in selection mode") {
                rows[tabA]?.isSelected == true && rows[tabC]?.showsSelectionPresentation == true
            }

            let shiftClick = try XCTUnwrap(rows[tabC]?.onSelectionGesture)
            rows.removeAll()
            fixture.workspace.composeTabs[1].isPinned = true
            fixture.publishTabs()
            try await waitUntil(in: host, label: "pinning B moves it above A") {
                order == [tabB, tabA, tabC] && rows[tabB]?.isPinned == true
            }
            XCTAssertNil(rows[tabC], "C should keep its original click handler")
            XCTAssertEqual(shiftClick(.range), .selectionChanged)
            XCTAssertEqual(
                fixture.viewModel.ui.sessionSidebar.selectionState.selectedIdentities,
                [.active(tabID: tabA), .active(tabID: tabC)],
                "Shift-clicking a skipped row must select using the current on-screen order"
            )
        }

        func testRenameFromPreviousChatLeavesReplacementInSameTabAlone() async throws {
            let fixture = Fixture(chatCount: 2)
            fixture.enableRowCommands()
            let tabID = fixture.workspace.composeTabs[1].id
            var currentRow: AgentSessionRow?
            var displayedSessionID: UUID?
            AgentSidebarRowRenderProbe.onActiveRowBody = { model, row in
                guard model.tabID == tabID else { return }
                currentRow = row
                displayedSessionID = model.sessionID
            }
            let host = fixture.host()
            try await waitUntil(in: host, label: "original chat") { currentRow != nil }
            let oldRename = try XCTUnwrap(currentRow?.onRename)

            let replacement = UUID()
            fixture.replaceSecondChat(with: replacement, refreshList: false)
            oldRename("Title for the original chat")
            XCTAssertEqual(fixture.manager.activeWorkspace?.composeTabs.last?.name, "Replacement", "An old rename must leave the replacement alone")
            XCTAssertEqual(fixture.viewModel.ui.sessionSidebar.selectionState.notice?.severity, .warning, "A stale rename must warn")
            XCTAssertEqual(fixture.prompt.sidebarWorkspaceSnapshot?.composeTabs.last?.activeAgentSessionID, replacement, "A stale rename must refresh the list")
            try await waitUntil(in: host, label: "replacement chat") { displayedSessionID == replacement }

            currentRow?.onRename("New title")
            XCTAssertEqual(fixture.manager.activeWorkspace?.composeTabs.last?.name, "New title")
        }

        private func temporaryChatStore() async -> AgentSessionDataService {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            let store = AgentSessionDataService()
            await store.test_setWorkspaceRootOverride(root)
            addTeardownBlock {
                await store.test_finishMetadataIndexJobs()
                try FileManager.default.removeItem(at: root)
            }

            return store
        }

        func testDeleteKeepsThePreviousChatOfTheSameTab() async throws {
            enum Path: CaseIterable { case open, archived, workspaceChanged }
            let store = await temporaryChatStore()
            for path in Path.allCases {
                let fixture = Fixture(chatCount: 2)
                fixture.enableRemoval(store: store)
                let vm = fixture.viewModel
                let prompt = fixture.prompt

                let tab = fixture.workspace.composeTabs[1]
                let selected = try XCTUnwrap(tab.activeAgentSessionID)
                let old = AgentSession(composeTabID: tab.id, name: "Earlier")
                let current = AgentSession(id: selected, composeTabID: tab.id, name: "Current")
                let oldFile = try await store.saveAgentSession(old, for: fixture.workspace)
                let before = try Data(contentsOf: oldFile)
                let currentFile = try await store.saveAgentSession(current, for: fixture.workspace)
                var entries = vm.ownerValidatedSessionIndex
                // The index prefers the previous chat once the tab loses its explicit link.
                entries[old.id] = indexedChat(old.id, tabID: tab.id, at: .distantFuture)
                fixture.installIndex(entries)

                var archived: Set<PromptViewModel.ArchivedTabMutationTarget> = []
                if path == .archived {
                    let stash = StashedTab(tab: fixture.workspace.composeTabs.removeLast())
                    fixture.workspace.stashedTabs = [stash]
                    archived.insert(.init(stashedTabID: stash.id, tabID: tab.id))
                    fixture.publishTabs()
                }
                let report = await prompt.deleteComposeAndStashedTabs(
                    composeTabIDs: path == .archived ? [] : [tab.id],
                    archivedTargets: archived,
                    onProjectionRemovalCommitted: { _ in
                        if path == .workspaceChanged {
                            let other = WorkspaceModel(name: "Other", repoPaths: [], ephemeralFlag: true)
                            fixture.manager.workspaces.append(other)
                            fixture.manager.activeWorkspace = other
                            let next = AgentModeViewModel.TabSession(tabID: tab.id)
                            next.workspaceID = other.id
                            XCTAssertNotNil(vm.test_installPersistentSessionBinding(sessionID: UUID(), on: next))
                            vm.test_installLiveSession(next)
                        }
                    }
                )

                XCTAssertTrue(report.rejections.isEmpty && report.cleanupIssues.isEmpty, "\(path) failed to remove the chat")
                XCTAssertFalse(FileManager.default.fileExists(atPath: currentFile.path), "The confirmed file must go (\(path))")
                XCTAssertEqual(try? Data(contentsOf: oldFile), before, "The earlier file must stay (\(path))")
                if path != .workspaceChanged {
                    XCTAssertEqual(vm.ownerValidatedSessionIndex[old.id], entries[old.id], "The earlier index entry must stay (\(path))")
                    XCTAssertNil(vm.ownerValidatedSessionIndex[selected], "The confirmed index entry must go (\(path))")
                }
            }
        }

        func testDeleteKeepsAChatReopenedInAnotherTabDuringCleanup() async throws {
            let fixture = Fixture(chatCount: 2)
            let store = await temporaryChatStore()
            fixture.enableRemoval(store: store)
            let tab = fixture.workspace.composeTabs[1]
            let chat = try XCTUnwrap(tab.activeAgentSessionID)
            let file = try await store.saveAgentSession(
                AgentSession(id: chat, composeTabID: tab.id, name: "Reopened"), for: fixture.workspace
            )
            let before = try Data(contentsOf: file)
            let reopened = ComposeTabState(name: "Reopened", activeAgentSessionID: chat)
            let entry = indexedChat(chat, tabID: reopened.id, at: Date())
            let report = await fixture.prompt.deleteComposeAndStashedTabs(
                composeTabIDs: [tab.id], archivedTargets: [],
                onProjectionRemovalCommitted: { _ in
                    fixture.workspace.composeTabs[1] = reopened
                    fixture.installIndex([chat: entry])
                    fixture.publishTabs(refreshList: false)
                }
            )

            XCTAssertEqual(report.removedComposeTabIDs, [tab.id])
            XCTAssertEqual(fixture.manager.activeWorkspace?.composeTabs.last?.id, reopened.id)
            XCTAssertEqual(try? Data(contentsOf: file), before, "The reopened chat must keep its file")
            XCTAssertEqual(fixture.viewModel.ownerValidatedSessionIndex[chat], entry, "The reopened chat must keep its index entry")
            XCTAssertEqual(report.cleanupIssues.map(\.tabID), [tab.id])
        }

        func testClosingAnUnlinkedTabKeepsItsIndexedChats() async throws {
            enum Command: CaseIterable { case close, left, right }
            for command in Command.allCases {
                let fixture = Fixture(chatCount: 2)
                fixture.enableRemoval()
                let owner = fixture.workspace.composeTabs[0]
                let linked = try XCTUnwrap(owner.activeAgentSessionID)
                var tab = fixture.workspace.composeTabs[1]
                let earlier = try XCTUnwrap(tab.activeAgentSessionID)
                tab.activeAgentSessionID = nil
                fixture.workspace.composeTabs = command == .left ? [tab, owner] : [owner, tab]
                var entries = fixture.viewModel.ownerValidatedSessionIndex
                entries[linked] = indexedChat(linked, tabID: tab.id, at: .distantFuture)
                fixture.installIndex(entries)
                fixture.publishTabs()
                var deleted: [UUID] = []
                fixture.viewModel.test_setAgentSessionDeleter { id, _ in deleted.append(id) }

                switch command {
                case .close: await fixture.prompt.closeComposeTab(tab.id)
                case .left: await fixture.prompt.closeTabsToLeft(of: owner.id)
                case .right: await fixture.prompt.closeTabsToRight(of: owner.id)
                }
                XCTAssertEqual(fixture.manager.activeWorkspace?.composeTabs.map(\.id), [owner.id])
                XCTAssertTrue(deleted.isEmpty, "Closing an unlinked tab must keep both files (\(command))")
                XCTAssertEqual(fixture.viewModel.ownerValidatedSessionIndex[earlier], entries[earlier])
                XCTAssertEqual(fixture.viewModel.ownerValidatedSessionIndex[linked], entries[linked])
            }
        }

        func testRecreatingOneOfTwoArchivedLinksKeepsTheChatFileAndIndex() async throws {
            let store = await temporaryChatStore()
            for switchWorkspace in [false, true] {
                let fixture = Fixture(chatCount: 3)
                fixture.enableRemoval(store: store)
                let original = StashedTab(tab: fixture.workspace.composeTabs.removeLast())
                let chat = try XCTUnwrap(original.tab.activeAgentSessionID)
                var other = StashedTab(tab: fixture.workspace.composeTabs.removeLast())
                other.tab.activeAgentSessionID = chat
                fixture.workspace.stashedTabs = [original, other]
                fixture.publishTabs()
                let file = try await store.saveAgentSession(
                    AgentSession(id: chat, composeTabID: original.tab.id, name: "Shared"), for: fixture.workspace
                )
                let entry = try XCTUnwrap(fixture.viewModel.ownerValidatedSessionIndex[chat])

                let report = await fixture.prompt.deleteComposeAndStashedTabs(
                    composeTabIDs: [],
                    archivedTargets: [.init(stashedTabID: original.id, tabID: original.tab.id)],
                    onProjectionRemovalCommitted: { _ in
                        fixture.workspace.stashedTabs = [original]
                        fixture.publishTabs(refreshList: false)
                        if switchWorkspace {
                            let next = WorkspaceModel(name: "Next", repoPaths: [], ephemeralFlag: true)
                            fixture.manager.workspaces.append(next)
                            fixture.manager.activeWorkspace = next
                        }
                    }
                )

                XCTAssertEqual(report.removedStashedTabIDs, [original.id, other.id])
                XCTAssertTrue(FileManager.default.fileExists(atPath: file.path), "The second link must spare the recreated chat (switched \(switchWorkspace))")
                if !switchWorkspace {
                    XCTAssertEqual(fixture.viewModel.ownerValidatedSessionIndex[chat], entry)
                }
            }
        }

        func testClearCannotMatchAnEarlierChatWhileTheIndexLoads() throws {
            let fixture = Fixture(chatCount: 2)
            fixture.enableRemoval()
            let archive = StashedTab(tab: fixture.workspace.composeTabs.removeLast())
            fixture.workspace.stashedTabs = [archive]
            let linked = try XCTUnwrap(archive.tab.activeAgentSessionID)
            let earlier = UUID()
            fixture.installIndex([earlier: indexedChat(earlier, tabID: archive.tab.id, at: Date())])
            let vm = fixture.viewModel
            vm.setSessionSidebarSearchText(earlier.uuidString)
            fixture.publishTabs()

            XCTAssertFalse(vm.shouldShowArchivedSession(for: archive), "The previous chat must not supply the missing content")
            XCTAssertNil(vm.clearArchiveConfirmation(for: fixture.projection(expanded: false)), "Searching for the old ID must not authorize Clear")
            vm.sessionIndexStore.unreadableSessionIDs = [linked]
            XCTAssertTrue(vm.filteredArchivedSessionTabs([archive], searchText: earlier.uuidString).isEmpty, "A listed stash must not use an earlier ID")
            XCTAssertEqual(vm.filteredArchivedSessionTabs([archive], searchText: archive.tab.name), [archive])
        }

        func testCollapsedClearKeepsTheChatThatMatchedTheSearch() throws {
            let fixture = Fixture(chatCount: 2)
            fixture.enableRemoval()
            var archive = StashedTab(tab: fixture.workspace.composeTabs.removeLast())
            let match = try XCTUnwrap(archive.tab.activeAgentSessionID)
            archive.tab.activeAgentSessionID = nil
            fixture.workspace.stashedTabs = [archive]
            let vm = fixture.viewModel
            vm.setSessionSidebarSearchText(match.uuidString)
            fixture.publishTabs()
            let projection = fixture.projection(expanded: false)
            XCTAssertNotNil(vm.clearArchiveConfirmation(for: projection))

            let next = UUID()
            fixture.installIndex([next: indexedChat(next, tabID: archive.tab.id, at: Date())])

            XCTAssertNil(vm.clearArchiveConfirmation(for: projection), "Clear must not offer a replacement chat for the old search")
        }

        func testClearKeepsAnArchivedChildThatDetachesDuringOpenCleanup() async throws {
            let store = await temporaryChatStore()
            for shared in [false, true] {
                let fixture = Fixture(chatCount: 4)
                fixture.enableRemoval(store: store)
                let parent = StashedTab(tab: fixture.workspace.composeTabs.removeLast())
                let child = StashedTab(tab: fixture.workspace.composeTabs.removeLast())
                let childID = try XCTUnwrap(child.tab.activeAgentSessionID)
                if shared {
                    fixture.workspace.composeTabs[1].activeAgentSessionID = childID
                }
                let open = fixture.workspace.composeTabs[1]
                let openID = try XCTUnwrap(open.activeAgentSessionID)
                var entries = fixture.viewModel.ownerValidatedSessionIndex
                entries[childID]?.parentSessionID = parent.tab.activeAgentSessionID
                entries[openID]?.parentSessionID = parent.tab.activeAgentSessionID
                fixture.installIndex(entries)
                fixture.workspace.stashedTabs = [parent, child]
                let vm = fixture.viewModel
                vm.setSessionSidebarSearchText("\"\(parent.tab.name)\"")
                fixture.publishTabs()
                let clear = try XCTUnwrap(vm.clearArchiveConfirmation(for: fixture.projection()))
                XCTAssertEqual(clear.targets.archivedDeleteTargets.map(\.stashedTabID), [parent.id])
                let file = try await store.saveAgentSession(
                    AgentSession(id: childID, composeTabID: child.tab.id, name: "Child"), for: fixture.workspace
                )
                let before = try Data(contentsOf: file)
                if !shared {
                    _ = try await store.saveAgentSession(
                        AgentSession(id: openID, composeTabID: open.id, name: "Open"), for: fixture.workspace
                    )
                }
                vm.test_setComposeTabRemovalTeardownObserver { tabID in
                    guard tabID == open.id else { return }
                    entries[childID]?.parentSessionID = nil
                    fixture.installIndex(entries)
                }

                await vm.performSidebarBulkAction(.delete, origin: .command, commandProgressPlacement: .archivedHeader, targets: clear.targets, promptManager: fixture.prompt)

                XCTAssertEqual(fixture.manager.activeWorkspace?.stashedTabs, [parent, child], "Clear must spare a child that left the tree")
                XCTAssertEqual(try? Data(contentsOf: file), before, "Keep the detached child file (shared \(shared))")
                XCTAssertEqual(fixture.prompt.sidebarWorkspaceSnapshot?.stashedTabs, [parent, child])
                XCTAssertTrue(vm.ui.sessionSidebar.selectionState.notice?.message.contains("1 open tab") == true)
            }
        }

        func testRefusedArchivePreflightLeavesTheOpenChildAlone() async throws {
            let fixture = Fixture(chatCount: 3)
            fixture.enableRemoval()
            let parent = StashedTab(tab: fixture.workspace.composeTabs.removeLast())
            let open = fixture.workspace.composeTabs[1]
            var entries = fixture.viewModel.ownerValidatedSessionIndex
            try entries[XCTUnwrap(open.activeAgentSessionID)]?.parentSessionID = parent.tab.activeAgentSessionID
            fixture.installIndex(entries)
            fixture.workspace.stashedTabs = [parent]
            fixture.publishTabs()
            let vm = fixture.viewModel
            let clear = try XCTUnwrap(vm.clearArchiveConfirmation(for: fixture.projection()))
            var deleted: [UUID] = []
            vm.test_setAgentSessionDeleter { id, _ in deleted.append(id) }
            let token = fixture.prompt.setComposeTabsRemovalPreflight { _, reason, _ in
                if reason == .deleteStashed {
                    return .abort(.init(stage: .requiredSessionFlush, tabID: parent.tab.id, message: "Save failed"))
                }
                return .proceed
            }
            defer { fixture.prompt.removeComposeTabsRemovalPreflight(token) }

            await vm.performSidebarBulkAction(.delete, origin: .command, commandProgressPlacement: .archivedHeader, targets: clear.targets, promptManager: fixture.prompt)

            XCTAssertEqual(vm.ui.sessionSidebar.selectionState.notice?.message, "Save failed")
            XCTAssertEqual(fixture.manager.activeWorkspace?.composeTabs.last?.id, open.id, "A refused Clear must keep the open child")
            XCTAssertEqual(fixture.manager.activeWorkspace?.stashedTabs, [parent])
            XCTAssertTrue(deleted.isEmpty)
        }

        func testClearRefusesDifferentChatsSharingOneArchivedTab() async throws {
            enum Hidden: CaseIterable { case none, second, both }
            for hidden in Hidden.allCases {
                let fixture = Fixture(chatCount: 3)
                fixture.enableRemoval()
                let first = StashedTab(tab: fixture.workspace.composeTabs.removeLast())
                let parent = StashedTab(tab: fixture.workspace.composeTabs.removeLast())
                var second = StashedTab(tab: first.tab)
                let id = UUID()
                second.tab.activeAgentSessionID = id
                var entries = fixture.viewModel.ownerValidatedSessionIndex
                entries[id] = indexedChat(id, tabID: first.tab.id, at: Date())
                try entries[XCTUnwrap(first.tab.activeAgentSessionID)]?.parentSessionID = parent.tab.activeAgentSessionID
                fixture.installIndex(entries)
                fixture.workspace.stashedTabs = [parent, first, second]
                let vm = fixture.viewModel
                let matches: Set<UUID>
                switch hidden {
                case .none:
                    matches = [parent.id, first.id, second.id]
                case .second:
                    vm.setSessionSidebarSearchText("\"\(first.tab.name)\"")
                    matches = [first.id]
                case .both:
                    // Clear takes the first chat along with its parent.
                    vm.setSessionSidebarSearchText("\"\(parent.tab.name)\"")
                    matches = [parent.id]
                }
                fixture.publishTabs()
                XCTAssertEqual(Set(fixture.projection().archivedSessionTabsForHeader.map(\.id)), matches)
                let clear = try XCTUnwrap(vm.clearArchiveConfirmation(for: fixture.projection()))
                vm.clearSessionSidebarSearchText()
                var deleted: [UUID] = []
                vm.test_setAgentSessionDeleter { id, _ in deleted.append(id) }

                await vm.performSidebarBulkAction(.delete, origin: .command, commandProgressPlacement: .archivedHeader, targets: clear.targets, promptManager: fixture.prompt)

                XCTAssertEqual(
                    fixture.manager.activeWorkspace?.stashedTabs, [parent, first, second],
                    "Clear must refuse conflicting stashes before removing rows (hidden \(hidden))"
                )
                XCTAssertTrue(deleted.isEmpty)
                XCTAssertTrue(vm.ui.sessionSidebar.selectionState.notice?.message.contains("one at a time") == true)
                try await deleteArchivedRow(second, chatID: id, in: fixture)
                XCTAssertEqual(fixture.manager.activeWorkspace?.stashedTabs, [parent, first])
                XCTAssertEqual(deleted, [id], "Deleting one stash must remove its own file")
            }
        }

        func testClearKeepsChatsArchivedAfterConfirmationOpened() async throws {
            enum Archive: CaseIterable { case collapsed, paged, filtered }
            let store = await temporaryChatStore()
            for archive in Archive.allCases {
                let fixture = Fixture(chatCount: 4)
                fixture.enableRemoval(store: store)
                let vm = fixture.viewModel
                let original = StashedTab(tab: fixture.workspace.composeTabs.removeLast())
                let second = StashedTab(tab: fixture.workspace.composeTabs.removeLast())
                fixture.workspace.stashedTabs = [original, second]
                vm.sessionSidebarArchivedVisibleSessionCount = 1
                if archive == .filtered {
                    vm.setSessionSidebarSearchText("\"\(original.tab.name)\"")
                }
                fixture.publishTabs()
                let projection = fixture.projection(expanded: archive != .collapsed)
                let confirmation = try XCTUnwrap(vm.clearArchiveConfirmation(for: projection))
                let later = StashedTab(tab: fixture.workspace.composeTabs.removeLast())
                fixture.workspace.stashedTabs.append(later)
                fixture.publishTabs()
                var files: [(stash: UUID, chat: UUID, url: URL)] = []
                for row in fixture.workspace.stashedTabs {
                    let chat = try XCTUnwrap(row.tab.activeAgentSessionID)
                    let file = try await store.saveAgentSession(
                        AgentSession(id: chat, composeTabID: row.tab.id, name: row.tab.name), for: fixture.workspace
                    )
                    files.append((row.id, chat, file))
                }
                vm.clearSessionSidebarSearchText()

                await vm.performSidebarBulkAction(
                    .delete, origin: .command, commandProgressPlacement: .archivedHeader,
                    targets: confirmation.targets, promptManager: fixture.prompt
                )
                let kept = archive == .filtered ? [second.id, later.id] : [later.id]
                XCTAssertEqual(fixture.manager.activeWorkspace?.stashedTabs.map(\.id), kept, "Clear must remove only the original matches (\(archive))")
                for file in files {
                    let keep = kept.contains(file.stash)
                    XCTAssertEqual(FileManager.default.fileExists(atPath: file.url.path), keep, "Clear must remove only the matched files")
                    XCTAssertEqual(vm.ownerValidatedSessionIndex[file.chat] != nil, keep, "Clear must remove only the matched index entries")
                }
            }
        }

        func testClearStopsWhenAnArchivedChatOrItsChildrenChange() async throws {
            for replaceParent in [true, false] {
                let fixture = Fixture(chatCount: 3)
                fixture.enableRowCommands()
                let vm = fixture.viewModel
                vm.test_setSidebarAutoArchiveDependencies(promptManager: fixture.prompt, workspaceManager: fixture.manager)
                let original = StashedTab(tab: fixture.workspace.composeTabs.removeLast())
                fixture.workspace.stashedTabs = [original]
                fixture.publishTabs()
                let confirmation = try XCTUnwrap(vm.clearArchiveConfirmation(for: fixture.projection()))
                let other = fixture.workspace.composeTabs[1]
                if replaceParent {
                    fixture.workspace.stashedTabs[0].tab.activeAgentSessionID = UUID()
                    fixture.publishTabs(refreshList: false)
                } else {
                    var entries = vm.ownerValidatedSessionIndex
                    try entries[XCTUnwrap(other.activeAgentSessionID)]?.parentSessionID = original.tab.activeAgentSessionID
                    fixture.installIndex(entries)
                }

                await vm.performSidebarBulkAction(
                    .delete, origin: .command, commandProgressPlacement: .archivedHeader,
                    targets: confirmation.targets, promptManager: fixture.prompt
                )
                XCTAssertEqual(fixture.manager.activeWorkspace?.stashedTabs, fixture.workspace.stashedTabs, "Clear must spare a changed family (replacement \(replaceParent))")
                XCTAssertEqual(fixture.manager.activeWorkspace?.composeTabs.last?.id, other.id, "Clear must spare a new child")
                XCTAssertEqual(vm.ui.sessionSidebar.selectionState.notice?.severity, .warning)
                XCTAssertEqual(fixture.prompt.sidebarWorkspaceSnapshot?.stashedTabs, fixture.workspace.stashedTabs, "A refused Clear must refresh the archive")
            }
        }

        func testDeleteStopsIfTheTabChangesChatDuringPreflight() async throws {
            let fixture = Fixture(chatCount: 2)
            fixture.enableRowCommands()
            let tabID = fixture.workspace.composeTabs[1].id
            let replacement = UUID()
            var delete: (() -> Void)?
            AgentSidebarRowRenderProbe.onActiveRowBody = { model, row in
                if model.tabID == tabID {
                    delete = row.onDelete
                }
            }
            let host = fixture.host()
            try await waitUntil(in: host, label: "original chat") { delete != nil }
            fixture.prompt.agentSessionCascadeSnapshotResolver = { _, _, _, _ in .init() }
            let token = fixture.prompt.setComposeTabsRemovalPreflight { ids, _, _ in
                XCTAssertEqual(ids, [tabID])
                fixture.replaceSecondChat(with: replacement)
                return .proceed
            }
            defer { fixture.prompt.removeComposeTabsRemovalPreflight(token) }

            try XCTUnwrap(delete)()
            let sidebar = fixture.viewModel.ui.sessionSidebar
            try await waitUntil(in: host, label: "delete finished after the switch") {
                fixture.workspace.composeTabs[1].activeAgentSessionID == replacement && !sidebar.selectionState.isMutationInFlight
            }
            let retained = fixture.manager.activeWorkspace?.composeTabs.first { $0.id == tabID }
            XCTAssertEqual(retained?.activeAgentSessionID, replacement, "Delete must spare the replacement chat")
            XCTAssertEqual(sidebar.selectionState.notice?.severity, .warning)
        }

        func testBulkDeleteRefusesTheWholeSelectionWhenOneChatChanges() async throws {
            for (duringPreflight, initiallyBound) in [(false, true), (true, true), (false, false)] {
                let fixture = Fixture(chatCount: 3)
                fixture.enableRowCommands()
                let tabIDs = fixture.workspace.composeTabs.map(\.id)
                if !initiallyBound {
                    let original = try XCTUnwrap(fixture.workspace.composeTabs[1].activeAgentSessionID)
                    fixture.workspace.composeTabs[1].activeAgentSessionID = nil
                    fixture.installIndex(fixture.viewModel.ownerValidatedSessionIndex.filter { $0.key != original })
                    fixture.publishTabs()
                }
                let sidebar = fixture.viewModel.ui.sessionSidebar
                let displayed = fixture.projection()
                for id in tabIDs.suffix(2) {
                    let result = fixture.viewModel.handleSidebarSelectionGesture(
                        .toggle, identity: .active(tabID: id), projection: displayed, workspaceID: fixture.workspace.id
                    )
                    XCTAssertEqual(result, .selectionChanged)
                }
                let replacement = UUID()
                if !duringPreflight {
                    // Another window changed the tab. The confirmation rebuilds before the selection clears.
                    fixture.replaceSecondChat(with: replacement, refreshList: false)
                }
                let targets = try XCTUnwrap(fixture.viewModel.sidebarBulkMutationTargets(
                    selectionState: sidebar.selectionState,
                    projection: fixture.projection(),
                    composeTabs: fixture.workspace.composeTabs,
                    stashedTabs: []
                ))
                XCTAssertEqual(targets.activeDeleteTabIDs, Set(tabIDs.suffix(2)))
                fixture.prompt.agentSessionCascadeSnapshotResolver = { _, _, _, _ in .init() }
                var reachedPreflight = false
                let token = fixture.prompt.setComposeTabsRemovalPreflight { _, _, _ in
                    reachedPreflight = true
                    if duringPreflight {
                        fixture.replaceSecondChat(with: replacement, refreshList: false)
                    }
                    return .proceed
                }
                defer { fixture.prompt.removeComposeTabsRemovalPreflight(token) }
                try await perform(.delete, targets: targets, in: fixture)
                XCTAssertEqual(reachedPreflight, duringPreflight, "A replacement before confirmation must stop Delete before preflight")
                XCTAssertEqual(fixture.manager.activeWorkspace?.composeTabs.map(\.id), tabIDs, "Delete must keep both selected tabs (during preflight \(duringPreflight), initially bound \(initiallyBound))")
                XCTAssertEqual(fixture.manager.activeWorkspace?.composeTabs.first { $0.id == tabIDs[1] }?.activeAgentSessionID, replacement)
                XCTAssertEqual(sidebar.selectionState.notice?.severity, .warning)
            }
        }

        func testBulkDeleteStopsWhenASelectedArchivedChatChanges() async throws {
            let fixture = Fixture(chatCount: 3)
            fixture.enableRowCommands()
            let archived = StashedTab(tab: fixture.workspace.composeTabs.removeLast())
            fixture.workspace.stashedTabs = [archived]
            fixture.publishTabs()
            let sidebar = fixture.viewModel.ui.sessionSidebar
            let displayed = fixture.projection()
            let activeID = fixture.workspace.composeTabs[1].id
            let selection: [AgentSidebarSelectionIdentity] = [
                .active(tabID: activeID), .archived(stashedTabID: archived.id, tabID: archived.tab.id)
            ]
            for row in selection {
                XCTAssertEqual(fixture.viewModel.handleSidebarSelectionGesture(
                    .toggle, identity: row, projection: displayed, workspaceID: fixture.workspace.id
                ), .selectionChanged)
            }

            let replacement = UUID()
            fixture.workspace.stashedTabs[0].tab.activeAgentSessionID = replacement
            // The archive lists a linked chat only by its own index entry.
            var entries = fixture.viewModel.ownerValidatedSessionIndex
            entries[replacement] = indexedChat(replacement, tabID: archived.tab.id, at: Date())
            fixture.installIndex(entries)
            fixture.publishTabs(refreshList: false)
            let targets = try XCTUnwrap(fixture.viewModel.sidebarBulkMutationTargets(
                selectionState: sidebar.selectionState, projection: fixture.projection(),
                composeTabs: fixture.workspace.composeTabs, stashedTabs: fixture.workspace.stashedTabs
            ))
            fixture.prompt.agentSessionCascadeSnapshotResolver = { _, _, _, _ in .init() }
            var reachedPreflight = false
            let token = fixture.prompt.setComposeTabsRemovalPreflight { _, _, _ in
                reachedPreflight = true
                return .proceed
            }
            defer { fixture.prompt.removeComposeTabsRemovalPreflight(token) }
            try await perform(.delete, targets: targets, in: fixture)
            XCTAssertFalse(reachedPreflight, "A replaced archive selection must stop the whole Delete before preflight")
            XCTAssertTrue(fixture.manager.activeWorkspace?.composeTabs.contains { $0.id == activeID } == true)
            XCTAssertEqual(fixture.manager.activeWorkspace?.stashedTabs.first?.tab.activeAgentSessionID, replacement)
            XCTAssertEqual(fixture.prompt.sidebarWorkspaceSnapshot?.stashedTabs.first?.tab.activeAgentSessionID, replacement, "A refused Delete must refresh the archive")
            XCTAssertEqual(sidebar.selectionState.notice?.severity, .warning)
        }

        func testArchivedParentStaysWhenAnArchivedChildAppearsDuringPreflight() async throws {
            let fixture = Fixture(chatCount: 3)
            fixture.enableRowCommands()
            fixture.viewModel.test_setSidebarAutoArchiveDependencies(promptManager: fixture.prompt, workspaceManager: fixture.manager)
            let child = StashedTab(tab: fixture.workspace.composeTabs.removeLast())
            let parent = StashedTab(tab: fixture.workspace.composeTabs.removeLast())
            let parentID = try XCTUnwrap(parent.tab.activeAgentSessionID)
            let childID = try XCTUnwrap(child.tab.activeAgentSessionID)
            fixture.workspace.stashedTabs = [parent]
            fixture.publishTabs()
            let token = fixture.prompt.setComposeTabsRemovalPreflight { _, reason, _ in
                XCTAssertEqual(reason, .deleteStashed)
                fixture.workspace.stashedTabs.append(child)
                var entries = fixture.viewModel.ownerValidatedSessionIndex
                entries[childID]?.parentSessionID = parentID
                fixture.installIndex(entries)
                fixture.publishTabs(refreshList: false)
                return .proceed
            }
            defer { fixture.prompt.removeComposeTabsRemovalPreflight(token) }
            try await deleteArchivedRow(parent, chatID: parentID, in: fixture)
            XCTAssertEqual(fixture.manager.activeWorkspace?.stashedTabs.map(\.id), [parent.id, child.id], "A new archived child must stop parent deletion")
            XCTAssertEqual(fixture.viewModel.ui.sessionSidebar.selectionState.notice?.severity, .warning)
        }

        func testDeleteFollowsTheDisplayedChatAfterOneChatMovesToAnotherTab() async throws {
            for deleteMovedChat in [true, false] {
                let fixture = Fixture(chatCount: 3)
                fixture.enableRemoval()
                let tabs = fixture.workspace.composeTabs
                let chatA = try XCTUnwrap(tabs[1].activeAgentSessionID)
                let chatB = try XCTUnwrap(tabs[2].activeAgentSessionID)
                fixture.workspace.composeTabs[2].activeAgentSessionID = nil
                var entries = fixture.viewModel.ownerValidatedSessionIndex
                entries[chatA] = indexedChat(chatA, tabID: tabs[2].id, at: .distantFuture)
                fixture.installIndex(entries)
                fixture.publishTabs()
                XCTAssertEqual(fixture.viewModel.boundSessionID(for: tabs[2].id), chatA)
                XCTAssertEqual(fixture.projection().pagedSessions.first { $0.tabID == tabs[2].id }?.sessionID, chatB)
                let selected = deleteMovedChat ? tabs[1].id : tabs[2].id
                let keep = deleteMovedChat ? tabs[2].id : tabs[1].id
                let chat = deleteMovedChat ? chatA : chatB
                var deleted: [UUID] = []
                fixture.viewModel.test_setAgentSessionDeleter { id, _ in deleted.append(id) }
                let targets = AgentModeViewModel.SidebarBulkMutationTargets(
                    workspaceID: fixture.workspace.id, activeDeleteTabIDs: [selected], archivedDeleteTargets: [],
                    stashTabIDs: [], pinTabIDs: [], unpinTabIDs: [], sessionIDs: [.active(tabID: selected): chat]
                )
                try await perform(.delete, targets: targets, in: fixture, origin: .command)
                XCTAssertEqual(fixture.manager.activeWorkspace?.composeTabs.map(\.id), [tabs[0].id, keep], "Delete only the tab showing the selected chat")
                XCTAssertEqual(deleted, [chat], "Delete the displayed chat file (moved \(deleteMovedChat))")
            }
        }

        func testDeletingAnIndexedOpenRowSparesTheArchivedTabWithThatChat() async throws {
            let fixture = Fixture(chatCount: 3)
            fixture.enableRemoval()
            let archived = StashedTab(tab: fixture.workspace.composeTabs.removeLast())
            let chatID = try XCTUnwrap(archived.tab.activeAgentSessionID)
            fixture.workspace.stashedTabs = [archived]
            fixture.workspace.composeTabs[1].activeAgentSessionID = nil
            let open = fixture.workspace.composeTabs[1]
            fixture.installIndex([chatID: indexedChat(chatID, tabID: open.id, at: Date())])
            fixture.publishTabs()
            XCTAssertEqual(fixture.projection().pagedSessions.first { $0.tabID == open.id }?.sessionID, chatID)
            fixture.viewModel.test_setAgentSessionDeleter { _, _ in }

            let targets = AgentModeViewModel.SidebarBulkMutationTargets(
                workspaceID: fixture.workspace.id, activeDeleteTabIDs: [open.id], archivedDeleteTargets: [],
                stashTabIDs: [], pinTabIDs: [], unpinTabIDs: [], sessionIDs: [.active(tabID: open.id): chatID]
            )
            try await perform(.delete, targets: targets, in: fixture, origin: .command)
            XCTAssertEqual(fixture.manager.activeWorkspace?.stashedTabs, [archived], "Deleting an indexed open row must spare the archived tab")
            XCTAssertEqual(fixture.manager.activeWorkspace?.composeTabs.last?.id, open.id)
            XCTAssertEqual(fixture.viewModel.ui.sessionSidebar.selectionState.notice?.severity, .warning)
        }

        func testAnArchivedTabWithoutALinkLeavesAnOpenTabsChatAlone() async throws {
            let fixture = Fixture(chatCount: 3)
            fixture.enableRemoval()
            var archived = StashedTab(tab: fixture.workspace.composeTabs.removeLast())
            let unlinked = try XCTUnwrap(archived.tab.activeAgentSessionID)
            archived.tab.activeAgentSessionID = nil
            fixture.workspace.stashedTabs = [archived]
            let open = fixture.workspace.composeTabs[1]
            let chatID = try XCTUnwrap(open.activeAgentSessionID)
            var entries = fixture.viewModel.ownerValidatedSessionIndex
            // The open tab's chat used the archived tab before, and is the newer one of the two.
            entries[chatID] = indexedChat(chatID, tabID: archived.tab.id, at: .distantFuture)
            fixture.installIndex(entries)
            fixture.publishTabs()
            XCTAssertEqual(fixture.projection().archivedSessionIDByStashedTabID, [archived.id: unlinked], "The archived row must show its own chat")
            var deleted: [UUID] = []
            fixture.viewModel.test_setAgentSessionDeleter { id, _ in deleted.append(id) }

            let report = await fixture.prompt.closeComposeTab(open.id)
            XCTAssertEqual(report.rejections.map(\.message), [])
            XCTAssertEqual(deleted, [chatID])
            XCTAssertEqual(fixture.manager.activeWorkspace?.stashedTabs, [archived], "Deleting the open chat must leave the archived tab alone")
        }

        func testAnOpenChatIsDeletedWhileAnArchivedTabKeepsItsTabID() async {
            let fixture = Fixture(chatCount: 2)
            fixture.enableRemoval()
            let open = fixture.workspace.composeTabs[1]
            // Restoring one of two archived tabs with the same ID leaves the other one in the archive.
            let archived = StashedTab(tab: ComposeTabState(id: open.id, name: "Blank"))
            fixture.workspace.stashedTabs = [archived]
            fixture.publishTabs()
            var deleted: [UUID?] = []
            fixture.viewModel.test_setAgentSessionDeleter { id, _ in deleted.append(id) }

            let report = await fixture.prompt.closeComposeTab(open.id)
            XCTAssertEqual(report.cleanupIssues.map(\.message), [], "The archived tab must not stand for the deleted chat")
            XCTAssertEqual(deleted, [open.activeAgentSessionID])
            XCTAssertEqual(fixture.manager.activeWorkspace?.stashedTabs, [archived])
        }

        func testACommandActsOnTheWorkspaceItStartedIn() async {
            let fixture = Fixture(chatCount: 2)
            fixture.enableRemoval()
            var tab = fixture.workspace.composeTabs[1]
            tab.activeAgentSessionID = UUID()
            // Two workspaces can have a tab with the same ID and different chats.
            let other = WorkspaceModel(
                name: "Other", repoPaths: [], ephemeralFlag: true, composeTabs: [fixture.workspace.composeTabs[0], tab], activeComposeTabID: tab.id
            )
            fixture.manager.workspaces.append(other)
            var deleted: [UUID] = []
            fixture.viewModel.test_setAgentSessionDeleter { id, _ in deleted.append(id) }

            // Runs when the command first waits.
            Task { fixture.manager.activeWorkspace = other }
            let report = await fixture.prompt.closeComposeTab(tab.id)

            XCTAssertEqual(fixture.manager.activeWorkspaceID, other.id, "Precondition: the other workspace opened")
            XCTAssertEqual(deleted, [], "Keep the chat of the workspace that opened")
            XCTAssertEqual(fixture.manager.workspaces.map(\.composeTabs.count), [2, 2])
            XCTAssertEqual(report.rejections.map(\.reason), [.mutationContextChanged])
        }

        func testDeletingAnOpenChatAlsoDeletesItsArchivedCopyAndOlderChildren() async throws {
            let fixture = Fixture(chatCount: 3)
            fixture.enableRemoval()
            let tabs = fixture.workspace.composeTabs
            let parent = try XCTUnwrap(tabs[1].activeAgentSessionID)
            var copy = StashedTab(tab: fixture.workspace.composeTabs.removeLast())
            copy.tab.activeAgentSessionID = parent
            fixture.workspace.stashedTabs = [copy]
            var entries = fixture.viewModel.ownerValidatedSessionIndex
            // The order of a dictionary varies. With many children, one of them almost always comes before the parent.
            let children = (0 ..< 12).map { _ in UUID() }
            for child in children {
                entries[child] = indexedChat(child, tabID: tabs[0].id, at: .distantPast, parent: parent)
            }
            fixture.installIndex(entries)
            fixture.publishTabs()
            var deleted: Set<UUID> = []
            fixture.viewModel.test_setAgentSessionDeleter { id, _ in deleted.insert(id) }

            let report = await fixture.prompt.closeComposeTab(tabs[1].id)
            XCTAssertEqual(report.rejections.map(\.message), [], "The archived copy must go with the open one")
            XCTAssertEqual(fixture.manager.activeWorkspace?.stashedTabs, [])
            XCTAssertEqual(deleted, Set(children).union([parent]))
        }

        func testDeleteRemovesOpenAndArchivedCopiesOfTheSameChatOnce() async throws {
            let fixture = Fixture(chatCount: 4)
            fixture.enableRemoval()
            var deleted: [UUID] = []
            fixture.viewModel.test_setAgentSessionDeleter { id, _ in deleted.append(id) }
            let original = StashedTab(tab: fixture.workspace.composeTabs.removeLast())
            let chatID = try XCTUnwrap(original.tab.activeAgentSessionID)
            var copy = StashedTab(tab: fixture.workspace.composeTabs.removeLast())
            copy.tab.activeAgentSessionID = chatID
            fixture.workspace.composeTabs[1].activeAgentSessionID = chatID
            fixture.workspace.stashedTabs = [original, copy]
            fixture.publishTabs()

            try await deleteArchivedRow(original, chatID: chatID, in: fixture)
            XCTAssertEqual(fixture.manager.activeWorkspace?.composeTabs.map(\.id), [fixture.workspace.composeTabs[0].id])
            XCTAssertEqual(fixture.manager.activeWorkspace?.stashedTabs, [], "Delete must remove both archived copies")
            XCTAssertEqual(deleted, [chatID], "Delete must remove the shared chat file once")
            XCTAssertNil(fixture.viewModel.ui.sessionSidebar.selectionState.notice, "Removing all copies must succeed without a warning")
        }

        private func deleteArchivedRow(_ archived: StashedTab, chatID: UUID, in fixture: Fixture) async throws {
            let targets = AgentModeViewModel.SidebarBulkMutationTargets(
                workspaceID: fixture.workspace.id, activeDeleteTabIDs: [],
                archivedDeleteTargets: [.init(stashedTabID: archived.id, tabID: archived.tab.id)],
                stashTabIDs: [], pinTabIDs: [], unpinTabIDs: [],
                sessionIDs: [.archived(stashedTabID: archived.id, tabID: archived.tab.id): chatID]
            )
            try await perform(.delete, targets: targets, in: fixture, origin: .command)
        }

        func testReplacementClearsTheSelectionWhenTheListRefreshes() async throws {
            let fixture = Fixture(chatCount: 2)
            let sidebar = fixture.viewModel.ui.sessionSidebar
            let tabID = fixture.workspace.composeTabs[1].id
            var secondRow: AgentSessionRow?
            AgentSidebarRowRenderProbe.onActiveRowBody = { model, row in
                if model.tabID == tabID {
                    secondRow = row
                }
            }
            let host = fixture.host()
            try await waitUntil(in: host, label: "second chat") { secondRow != nil }
            XCTAssertEqual(secondRow?.onSelectionGesture(.toggle), .selectionChanged)
            try await waitUntil(in: host, label: "row selected") { secondRow?.isSelected == true }
            fixture.replaceSecondChat(with: UUID())
            try await waitUntil(in: host, label: "stale selection dismissed") { sidebar.selectionState.notice != nil }
            XCTAssertTrue(sidebar.selectionState.selectedIdentities.isEmpty, "A replacement must clear the selection")
            XCTAssertEqual(sidebar.selectionState.notice?.severity, .warning)

            try await waitUntil(in: host, label: "replacement row") { secondRow?.isSelected == false }
            XCTAssertEqual(secondRow?.onSelectionGesture(.toggle), .selectionChanged)
            let token = try XCTUnwrap(sidebar.beginBulkAction(
                kind: .delete, origin: .selection, presentationTargets: [.active(tabID: tabID)],
                commandProgressPlacement: nil, workspaceID: fixture.workspace.id
            ))
            let partial = AgentSidebarBulkActionNotice(severity: .warning, title: "Bulk action partially completed", message: "One chat changed.")
            fixture.replaceSecondChat(with: UUID())
            sidebar.finishBulkAction(token: token, workspaceID: fixture.workspace.id, notice: partial)
            try await waitUntil(in: host, label: "selection cleared after partial deletion") { sidebar.selectionState.selectedIdentities.isEmpty }
            XCTAssertEqual(sidebar.selectionState.notice, partial, "A refresh must preserve the partial result")
        }

        func testDeletingAParentRemovesItsIndexedChildAfterTheUnlinkedTabCloses() async throws {
            let fixture = Fixture(chatCount: 3)
            fixture.enableRemoval()
            let tabs = fixture.workspace.composeTabs
            let parent = try XCTUnwrap(tabs[2].activeAgentSessionID)
            let child = try XCTUnwrap(tabs[1].activeAgentSessionID)
            var entries = fixture.viewModel.ownerValidatedSessionIndex
            entries[child]?.parentSessionID = parent
            fixture.workspace.composeTabs[1].activeAgentSessionID = nil
            fixture.installIndex(entries)
            fixture.publishTabs()
            var deleted: Set<UUID> = []
            fixture.viewModel.test_setAgentSessionDeleter { id, _ in deleted.insert(id) }

            await fixture.prompt.closeComposeTab(tabs[1].id)
            XCTAssertTrue(deleted.isEmpty)
            await fixture.prompt.closeComposeTab(tabs[2].id)

            XCTAssertEqual(deleted, [parent, child], "Closing the child's tab must preserve its relationship to the parent")
        }

        func testParentRemovalSparesTheUnrelatedChatNowInItsChildsTab() async throws {
            for action in [AgentSidebarBulkActionKind.delete, .stash] {
                let fixture = Fixture(chatCount: 3)
                fixture.enableRemoval()
                let tabs = fixture.workspace.composeTabs
                let parent = try XCTUnwrap(tabs[2].activeAgentSessionID)
                let current = try XCTUnwrap(tabs[1].activeAgentSessionID)
                let older = UUID()
                var entries = fixture.viewModel.ownerValidatedSessionIndex
                entries[older] = indexedChat(older, tabID: tabs[1].id, at: .distantPast, parent: parent)
                fixture.workspace.composeTabs[1].activeAgentSessionID = nil
                fixture.installIndex(entries)
                fixture.publishTabs()
                XCTAssertEqual(fixture.projection().pagedSessions.first { $0.tabID == tabs[1].id }?.sessionID, current)
                var deleted: Set<UUID> = []
                fixture.viewModel.test_setAgentSessionDeleter { id, _ in deleted.insert(id) }
                let targets = AgentModeViewModel.SidebarBulkMutationTargets(
                    workspaceID: fixture.workspace.id, activeDeleteTabIDs: [tabs[2].id], archivedDeleteTargets: [],
                    stashTabIDs: [tabs[2].id], pinTabIDs: [], unpinTabIDs: [], sessionIDs: [.active(tabID: tabs[2].id): parent]
                )

                try await perform(action, targets: targets, in: fixture, origin: .command)
                let workspace = try XCTUnwrap(fixture.manager.activeWorkspace)
                XCTAssertEqual(workspace.composeTabs.map(\.id), [tabs[0].id, tabs[1].id], "Remove only the parent tab (\(action))")
                XCTAssertEqual(workspace.stashedTabs.map(\.tab.id), action == .stash ? [tabs[2].id] : [])
                XCTAssertEqual(deleted, action == .delete ? [parent, older] : [], "Only Delete removes the older child and parent")
                let remaining = fixture.viewModel.ownerValidatedSessionIndex
                XCTAssertEqual(remaining[current], entries[current], "Keep the unrelated chat in the index")
                XCTAssertEqual(remaining[older], action == .delete ? nil : entries[older], "Only Delete drops the older child from the index")
            }
        }

        func testDirectRemovalStopsWhenAChildChangesInTheSameTabDuringPreflight() async throws {
            enum Command: CaseIterable { case archive, delete, selection }
            for command in Command.allCases {
                let fixture = Fixture(chatCount: 3)
                fixture.enableRowCommands()
                fixture.viewModel.test_setSidebarAutoArchiveDependencies(promptManager: fixture.prompt, workspaceManager: fixture.manager)
                let tabs = fixture.workspace.composeTabs
                let parent = try XCTUnwrap(tabs[2].activeAgentSessionID)
                let child = try XCTUnwrap(tabs[1].activeAgentSessionID)
                let replacement = UUID()
                var entries = fixture.viewModel.ownerValidatedSessionIndex
                entries[child]?.parentSessionID = parent
                fixture.installIndex(entries)
                let token = fixture.prompt.setComposeTabsRemovalPreflight { ids, _, _ in
                    XCTAssertEqual(ids, [tabs[1].id, tabs[2].id])
                    entries[child] = nil
                    entries[replacement] = self.indexedChat(replacement, tabID: tabs[1].id, at: Date(), parent: parent)
                    fixture.workspace.composeTabs[1].activeAgentSessionID = replacement
                    fixture.installIndex(entries)
                    fixture.publishTabs(refreshList: false)
                    return .proceed
                }
                defer { fixture.prompt.removeComposeTabsRemovalPreflight(token) }

                let report = switch command {
                case .archive: await fixture.prompt.stashTab(tabs[2].id)
                case .delete: await fixture.prompt.closeComposeTab(tabs[2].id)
                case .selection: await fixture.prompt.deleteComposeAndStashedTabs(composeTabIDs: [tabs[2].id], archivedTargets: [])
                }
                let workspace = try XCTUnwrap(fixture.manager.activeWorkspace)
                XCTAssertEqual(workspace.composeTabs.map(\.id), tabs.map(\.id), "Keep both tabs after the child changes (\(command))")
                XCTAssertEqual(workspace.composeTabs.first { $0.id == tabs[1].id }?.activeAgentSessionID, replacement)
                XCTAssertEqual(report.rejections.map(\.reason), [.mutationContextChanged])
            }
        }

        func testDirectDeleteChecksTheArchivedChildAfterTheParentTabCloses() async throws {
            for replaceChild in [false, true] {
                let fixture = Fixture(chatCount: 3)
                fixture.enableRowCommands()
                fixture.viewModel.test_setSidebarAutoArchiveDependencies(promptManager: fixture.prompt, workspaceManager: fixture.manager)
                let child = StashedTab(tab: fixture.workspace.composeTabs.removeLast())
                let parent = fixture.workspace.composeTabs[1]
                let childID = try XCTUnwrap(child.tab.activeAgentSessionID)
                let replacement = UUID()
                fixture.workspace.stashedTabs = [child]
                var entries = fixture.viewModel.ownerValidatedSessionIndex
                entries[childID]?.parentSessionID = parent.activeAgentSessionID
                fixture.installIndex(entries)
                fixture.publishTabs()
                let token = fixture.prompt.setComposeTabsRemovalPreflight { _, reason, _ in
                    if replaceChild, reason == .deleteStashed {
                        // Another child of the same parent, so only the chat in the archived tab differs.
                        entries[childID] = nil
                        entries[replacement] = self.indexedChat(replacement, tabID: child.tab.id, at: Date(), parent: parent.activeAgentSessionID)
                        fixture.installIndex(entries)
                        fixture.workspace = fixture.manager.activeWorkspace ?? fixture.workspace
                        fixture.workspace.stashedTabs[0].tab.activeAgentSessionID = replacement
                        fixture.publishTabs(refreshList: false)
                    }
                    return .proceed
                }
                defer { fixture.prompt.removeComposeTabsRemovalPreflight(token) }

                let report = await fixture.prompt.closeComposeTab(parent.id, isMutationContextCurrent: {
                    fixture.manager.activeWorkspace?.composeTabs.contains { $0.id == parent.id } == true
                })
                XCTAssertEqual(report.removedComposeTabIDs, replaceChild ? [] : [parent.id], "Keep the parent if the archived child changes during preflight")
                let archive = try XCTUnwrap(fixture.manager.activeWorkspace?.stashedTabs)
                if replaceChild {
                    XCTAssertEqual(archive.first?.tab.activeAgentSessionID, replacement, "Keep the replacement archived child")
                    XCTAssertEqual(report.rejections.map(\.reason), [.mutationContextChanged])
                } else {
                    XCTAssertTrue(archive.isEmpty, "Delete the unchanged archived child after closing the parent")
                }
            }
        }

        func testClickOnStaleRowRefreshesTheListAndActivatesTheTab() async throws {
            let fixture = Fixture(chatCount: 2)
            fixture.enableRowCommands()
            let tabID = fixture.workspace.composeTabs[1].id
            var row: AgentSessionRow?
            AgentSidebarRowRenderProbe.onActiveRowBody = { model, current in
                if model.tabID == tabID {
                    row = current
                }
            }
            let host = fixture.host()
            try await waitUntil(in: host, label: "original chat") { row != nil }
            let old = try XCTUnwrap(row)
            let replacement = UUID()
            fixture.replaceSecondChat(with: replacement, refreshList: false)
            XCTAssertEqual(old.onSelectionGesture(.primary), .activate, "A stale click must activate the tab")
            XCTAssertEqual(fixture.prompt.sidebarWorkspaceSnapshot?.composeTabs.last?.activeAgentSessionID, replacement, "A stale click must refresh the list")
            old.onSelect()
            try await waitUntil(in: host, label: "replacement tab opens") { fixture.manager.activeWorkspace?.activeComposeTabID == tabID }
            XCTAssertEqual(fixture.manager.activeWorkspace?.activeComposeTabID, tabID, "Opening must follow the tab")
        }

        func testStaleRestoreRefreshesTheArchiveAndWarns() async throws {
            let fixture = Fixture(chatCount: 2)
            fixture.enableRowCommands()
            let archived = StashedTab(tab: fixture.workspace.composeTabs.removeLast())
            fixture.workspace.stashedTabs = [archived]
            fixture.publishTabs()
            let actions = AgentSidebarRowActions()
            actions.bind(agentModeVM: fixture.viewModel, promptManager: fixture.prompt, projection: fixture.projection())
            let model = AgentSidebarRowModel.archived(
                stashed: archived, sessionID: archived.tab.activeAgentSessionID,
                workspaceID: fixture.workspace.id, selectionState: fixture.viewModel.ui.sessionSidebar.selectionState
            )
            let host = fixture.host()
            let replacement = UUID()
            fixture.workspace.stashedTabs[0].tab.activeAgentSessionID = replacement
            fixture.publishTabs(refreshList: false)
            actions.restoreArchived(model)
            let sidebar = fixture.viewModel.ui.sessionSidebar
            try await waitUntil(in: host, label: "restore refused") {
                sidebar.selectionState.notice != nil || fixture.manager.activeWorkspace?.stashedTabs.isEmpty == true
            }
            XCTAssertEqual(sidebar.selectionState.notice?.severity, .warning, "A stale restore must warn")
            XCTAssertEqual(fixture.prompt.sidebarWorkspaceSnapshot?.stashedTabs.first?.tab.activeAgentSessionID, replacement, "Restore must leave the replacement archived")
        }

        func testDayChangeMovesAnIdleChatFromTodayToYesterday() async throws {
            let yesterday = Calendar.current.startOfDay(for: Date()).addingTimeInterval(-60)
            let fixture = Fixture(chatCount: 1, now: yesterday)
            var header: String?
            AgentSidebarRowRenderProbe.onActiveRows = { header = $0.first(where: \.showsHeader)?.headerTitle }
            let host = fixture.host(initialDay: yesterday)
            try await waitUntil(in: host, label: "initial header") { header == "Today" }

            NotificationCenter.default.post(name: .NSCalendarDayChanged, object: nil)
            try await waitUntil(in: host, label: "calendar day change") { header == "Yesterday" }
            XCTAssertEqual(header, "Yesterday", "The day change must update the header without another edit")
        }

        func testLiveSessionWithoutIndexEntryUpdatesWorktreeAndMergeBadges() throws {
            let viewModel = AgentModeViewModel(codexControllerFactory: { _, _, _, _, _, _ in
                preconditionFailure("A sidebar refresh must not start a session")
            })
            let sessionID = UUID()
            let tab = ComposeTabState(name: "Chat", activeAgentSessionID: sessionID)
            let session = AgentModeViewModel.TabSession(tabID: tab.id)
            session.hasLoadedPersistedState = true
            XCTAssertNotNil(viewModel.test_installPersistentSessionBinding(sessionID: sessionID, on: session))
            viewModel.test_installLiveSession(session)
            XCTAssertNil(viewModel.ownerValidatedSessionIndex[sessionID])

            func refreshRow() throws -> AgentModeViewModel.SidebarSession {
                viewModel.syncSidebarUIState(refresh: true, reason: .metadataUpdated, sidebarTabs: [tab])
                return try XCTUnwrap(viewModel.sidebarSessions(for: [tab]).first)
            }
            XCTAssertNil(try refreshRow().worktree)
            session.worktreeBindings = [.init(
                id: "binding", repositoryID: "project", repoKey: "app",
                logicalRootPath: "/tmp/app", worktreeID: "topic", worktreeRootPath: "/tmp/topic",
                visualLabel: "Topic", source: "test"
            )]
            let bound = try refreshRow()
            XCTAssertEqual(bound.worktree?.rawLabel, "Topic", "A live binding must update the worktree marker")
            XCTAssertNil(bound.worktreeMergeAttention)

            session.worktreeMergeOperations = [mergeOperation(.conflicted)]
            XCTAssertEqual(try refreshRow().worktreeMergeAttention?.kind, .conflicted, "A merge conflict must update the badge")
        }

        func testCompletedLiveMergeHidesAnIndexedConflict() throws {
            let fixture = Fixture(chatCount: 1)
            let tab = fixture.workspace.composeTabs[0]
            let id = try XCTUnwrap(tab.activeAgentSessionID)
            let session = AgentModeViewModel.TabSession(tabID: tab.id)
            session.hasLoadedPersistedState = true
            XCTAssertNotNil(fixture.viewModel.test_installPersistentSessionBinding(sessionID: id, on: session))
            fixture.viewModel.test_installLiveSession(session)
            var entries = fixture.viewModel.ownerValidatedSessionIndex
            entries[id]?.activeWorktreeMergeSummaries = [.init(operation: mergeOperation(.conflicted))]
            fixture.installIndex(entries)
            fixture.publishTabs()
            XCTAssertEqual(fixture.projection().pagedSessions.first?.worktreeMergeAttention?.kind, .conflicted)
            session.worktreeMergeOperations = [mergeOperation(.completed)]
            fixture.viewModel.syncSidebarUIState(refresh: true, reason: .metadataUpdated, sidebarTabs: [tab])
            let row = try XCTUnwrap(fixture.projection().pagedSessions.first)
            XCTAssertNil(row.worktreeMergeAttention, "A completed live merge must clear the indexed conflict")
        }

        private func mergeOperation(_ status: AgentSessionWorktreeMergeOperation.Status) -> AgentSessionWorktreeMergeOperation {
            func endpoint(_ name: String) -> GitWorktreeMergeEndpoint {
                GitWorktreeMergeEndpoint(
                    worktreeID: name, repositoryID: "project", repoKey: "app", path: "/tmp/\(name)",
                    name: name, branch: name, head: name, isMain: name == "main"
                )
            }
            return .init(
                id: "merge", source: endpoint("topic"), target: endpoint("main"), mergeBase: "base",
                sourceHead: "topic", targetHeadBefore: "main", status: status
            )
        }

        func testRowViewStateSurvivesReorderAndSectionFirstRowChange() throws {
            let now = Date(timeIntervalSince1970: 1_760_000_000)
            let tab0 = UUID()
            let tab1 = UUID()
            let tab2 = UUID()

            let initialRows = [
                Self.sidebarSession(tabID: tab0, title: "Row 0", activityDate: now.addingTimeInterval(-10)),
                Self.sidebarSession(tabID: tab1, title: "Row 1", activityDate: now.addingTimeInterval(-20)),
                Self.sidebarSession(tabID: tab2, title: "Row 2", activityDate: now.addingTimeInterval(-30))
            ]
            let initialSections = AgentSidebarDateSectionBuilder.activeSections(for: initialRows, now: now)

            let host = NSHostingView(rootView: KeyedRowStateProbeList(sections: initialSections))
            host.frame = NSRect(x: 0, y: 0, width: 300, height: 400)
            host.layoutSubtreeIfNeeded()

            let row1View = try XCTUnwrap(Self.probeView(for: tab1, in: host))
            row1View.inFlightPressTabID = tab1
            let row1Identity = ObjectIdentifier(row1View)

            // 1. Row 2 moves past Row 1 and replaces Row 0 as the Today section's first row.
            let reorderedRows = [
                Self.sidebarSession(tabID: tab2, title: "Row 2", activityDate: now.addingTimeInterval(-5)),
                Self.sidebarSession(tabID: tab0, title: "Row 0", activityDate: now.addingTimeInterval(-10)),
                Self.sidebarSession(tabID: tab1, title: "Row 1", activityDate: now.addingTimeInterval(-20))
            ]
            let reorderedSections = AgentSidebarDateSectionBuilder.activeSections(for: reorderedRows, now: now)
            host.rootView = KeyedRowStateProbeList(sections: reorderedSections)
            host.layoutSubtreeIfNeeded()

            let afterReorderView = try XCTUnwrap(Self.probeView(for: tab1, in: host))
            XCTAssertEqual(
                ObjectIdentifier(afterReorderView),
                row1Identity,
                "Row view instance must survive another chat moving past it and changing the section's first row"
            )
            XCTAssertEqual(afterReorderView.inFlightPressTabID, tab1)

            // 2. Row 1 becomes the section's first row (its header flips from hidden to shown).
            let yesterday = now.addingTimeInterval(-86400)
            let promotedRows = [
                Self.sidebarSession(tabID: tab1, title: "Row 1", activityDate: now.addingTimeInterval(-20)),
                Self.sidebarSession(tabID: tab2, title: "Row 2", activityDate: yesterday),
                Self.sidebarSession(tabID: tab0, title: "Row 0", activityDate: yesterday.addingTimeInterval(-10))
            ]
            let promotedSections = AgentSidebarDateSectionBuilder.activeSections(for: promotedRows, now: now)
            host.rootView = KeyedRowStateProbeList(sections: promotedSections)
            host.layoutSubtreeIfNeeded()

            let afterHeaderFlipView = try XCTUnwrap(Self.probeView(for: tab1, in: host))
            XCTAssertEqual(
                ObjectIdentifier(afterHeaderFlipView),
                row1Identity,
                "Row view instance must survive becoming the first row of its date section"
            )
            XCTAssertEqual(afterHeaderFlipView.inFlightPressTabID, tab1)
        }

        /// A tab without an agent session is listed while Context Builder works in it and while its failure is unseen,
        /// for both values of "Show chats created by MCP tools". With the setting off it then leaves the list, unless it
        /// is the open tab, which stays until another tab is opened. The shortcuts follow the same rows.
        func testATabWithoutAnAgentSessionIsListedWhileItWorksOrHasAnUnseenFailure() async throws {
            let settingKey = SettingKeys.agentModeShowComposeTabsWithoutAgentSessions
            let previousSetting = UserDefaults.standard.object(forKey: settingKey)
            defer { UserDefaults.standard.set(previousSetting, forKey: settingKey) }
            var order: [UUID] = []
            var models: [UUID: AgentSidebarRowModel] = [:]
            var rows: [UUID: AgentSessionRow] = [:]
            AgentSidebarRowRenderProbe.onActiveRows = { order = $0.map(\.id) }
            AgentSidebarRowRenderProbe.onActiveRowBody = { model, row in
                models[model.tabID] = model
                rows[model.tabID] = row
            }

            for showsAll in [false, true] {
                let label = "with the setting \(showsAll ? "on" : "off")"
                UserDefaults.standard.set(showsAll, forKey: settingKey)
                let fixture = Fixture(chatCount: 1)
                let tab = ComposeTabState(name: "MCP chat")
                fixture.workspace.composeTabs.append(tab)
                fixture.publishTabs()
                let key = WorkspaceSelectionIdentity(workspaceID: fixture.workspace.id, tabID: tab.id)
                let store = fixture.manager.tabActivity
                order = []
                models.removeAll()
                rows.removeAll()
                let host = fixture.host()
                try await waitUntil(in: host, label: "the chat renders \(label)") {
                    order.contains(fixture.workspace.composeTabs[0].id)
                }
                XCTAssertEqual(order.contains(tab.id), showsAll, label)
                func shortcutOrder(openTabID: UUID?) -> [UUID] {
                    fixture.viewModel.sessionSidebarOrderedTabIDs(for: fixture.workspace.composeTabs, currentTabID: openTabID)
                }
                XCTAssertEqual(shortcutOrder(openTabID: tab.id).contains(tab.id), showsAll, "Open, but nothing has worked in it \(label)")

                store.setBuilder(
                    .init(claimID: UUID(), startedAt: Date(), answerStartedAt: nil, canStop: true),
                    workspaceID: key.workspaceID,
                    tabID: key.tabID
                )
                try await waitUntil(in: host, label: "the run shows \(label)") {
                    order.contains(tab.id) && models[tab.id]?.activitySignal != nil && models[tab.id]?.runState == .running
                }
                XCTAssertEqual(
                    shortcutOrder(openTabID: fixture.workspace.activeComposeTabID), order, "The shortcuts follow other rows \(label)"
                )

                fixture.manager.recordTabActivityFailure(.builder, in: key, id: UUID(), message: "Failed", chatID: nil)
                store.setBuilder(nil, workspaceID: nil, tabID: key.tabID)
                try await waitUntil(in: host, label: "the failure shows \(label)") {
                    models[tab.id]?.attentionRunState == .failed && models[tab.id]?.activitySignal == nil
                }
                // The agent's next run calls this. It must leave Context Builder's failure alone.
                fixture.viewModel.acknowledgeSidebarRunAttention(tabID: tab.id)
                XCTAssertEqual(store.tabsWithUnseenFailure(in: key.workspaceID), [tab.id], label)

                try XCTUnwrap(rows[tab.id]?.onDismissAttention, label)()
                try await waitUntil(in: host, label: "the dismissed row \(showsAll ? "stays" : "leaves") \(label)") {
                    order.contains(tab.id) == showsAll && (!showsAll || models[tab.id]?.attentionRunState == nil)
                }

                fixture.manager.recordTabActivityFailure(.builder, in: key, id: UUID(), message: "Failed again", chatID: nil)
                try await waitUntil(in: host, label: "the second failure shows \(label)") {
                    order.contains(tab.id) && models[tab.id]?.attentionRunState == .failed
                }
                fixture.workspace.activeComposeTabID = tab.id
                fixture.publishTabs()
                fixture.viewModel.markTabActivityFailuresSeen(tabID: tab.id)
                try await waitUntil(in: host, label: "the failed tab's row stays once it is open \(label)") {
                    order.contains(tab.id) && models[tab.id]?.isActive == true && models[tab.id]?.attentionRunState == nil
                }
                XCTAssertEqual(shortcutOrder(openTabID: tab.id), order, "The shortcuts lose the open tab \(label)")

                store.setBuilder(
                    .init(claimID: UUID(), startedAt: Date(), answerStartedAt: nil, canStop: true),
                    workspaceID: key.workspaceID,
                    tabID: key.tabID
                )
                try await waitUntil(in: host, label: "the open tab's run shows \(label)") {
                    models[tab.id]?.activitySignal != nil
                }
                store.setBuilder(nil, workspaceID: nil, tabID: key.tabID)
                try await waitUntil(in: host, label: "the open tab's row stays after its run \(label)") {
                    order.contains(tab.id) && models[tab.id]?.activitySignal == nil
                }

                fixture.workspace.activeComposeTabID = fixture.workspace.composeTabs[0].id
                fixture.publishTabs()
                try await waitUntil(in: host, label: "the row \(showsAll ? "stays" : "leaves") once another tab is open \(label)") {
                    order.contains(tab.id) == showsAll && models[fixture.workspace.composeTabs[0].id]?.isActive == true
                }
            }
        }

        /// The list redraws when only the tab activity changes, and a collapsed parent's chip counts a hidden child's
        /// unseen failure.
        func testAStoreChangeAloneRedrawsTheListAndACollapsedParentCountsItsChildsFailure() async throws {
            let fixture = Fixture(chatCount: 2)
            let parent = fixture.workspace.composeTabs[0]
            let child = fixture.workspace.composeTabs[1]
            let parentSessionID = try XCTUnwrap(parent.activeAgentSessionID)
            let childSessionID = try XCTUnwrap(child.activeAgentSessionID)
            let now = Date()
            fixture.installIndex([
                parentSessionID: indexedChat(parentSessionID, tabID: parent.id, at: now),
                childSessionID: indexedChat(childSessionID, tabID: child.id, at: now.addingTimeInterval(-10), parent: parentSessionID)
            ])
            fixture.viewModel.setSidebarThreadCollapsed(true, for: AgentSidebarThreadKey.key(sessionID: parentSessionID, tabID: parent.id))
            fixture.publishTabs()
            var models: [UUID: AgentSidebarRowModel] = [:]
            AgentSidebarRowRenderProbe.onActiveRowBody = { model, _ in models[model.tabID] = model }
            let host = fixture.host()
            try await waitUntil(in: host, label: "the parent renders collapsed over its child") {
                models[parent.id]?.isThreadCollapsed == true && models[parent.id]?.hiddenThreadDescendantCount == 1
            }
            XCTAssertEqual(models[parent.id]?.hiddenThreadDescendantAttentionCount, 0)

            fixture.manager.recordTabActivityFailure(
                .builder,
                in: WorkspaceSelectionIdentity(workspaceID: fixture.workspace.id, tabID: child.id),
                id: UUID(),
                message: "Failed",
                chatID: nil
            )
            try await waitUntil(in: host, label: "the parent's chip counts the child's failure") {
                models[parent.id]?.hiddenThreadDescendantAttentionCount == 1
            }

            // The list redraws itself once after it appears, which can show the failure above without the store's help.
            // That has happened by this point, so only the store can show the next change.
            fixture.viewModel.markTabActivityFailuresSeen(tabID: child.id)
            try await waitUntil(in: host, label: "the parent's chip drops the seen failure") {
                models[parent.id]?.hiddenThreadDescendantAttentionCount == 0
            }
        }

        /// VoiceOver hears a row's title and, once, its state, and the disclosure button keeps its own label. A label on
        /// the whole row replaces all of them with the title.
        func testVoiceOverReadsARowsStateOnceBesideItsTitle() async throws {
            // SwiftUI builds the accessibility tree only for an assistive client, which announces itself this way.
            let assistiveClient = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
            let before = NSApp.accessibilityAttributeValue(assistiveClient) as? Bool ?? false
            NSApp.accessibilitySetValue(true, forAttribute: assistiveClient)
            defer { NSApp.accessibilitySetValue(before, forAttribute: assistiveClient) }

            let since = Date().addingTimeInterval(-250)
            let title = "Chat: Not selected"
            let cases: [(name: String, row: AgentSessionRow, spoken: [String])] = [
                ("quiet", voicedRow(), [title]),
                ("agent running", voicedRow(.running), ["Running", title]),
                ("Context Builder", voicedRow(.running, signal: .builder(since: since)), [title, "Context Builder, 4 minutes"]),
                ("Oracle", voicedRow(.running, signal: .oracle(since: since)), [title, "Oracle, 4 minutes"]),
                (
                    "Oracle beside a disclosure button",
                    voicedRow(.running, signal: .oracle(since: since), hasChildren: true),
                    ["Collapse sub-agent chats", title, "Oracle, 4 minutes"]
                ),
                (
                    "Context Builder while a command's progress replaces its mark",
                    voicedRow(.running, signal: .builder(since: since), progress: .delete),
                    ["Context Builder", title, AgentSidebarBulkActionKind.delete.rowProgressAccessibilityLabel]
                ),
                ("unseen failure", voicedRow(attention: .failed), ["Failed in background — select or dismiss to clear", title])
            ]
            for (name, row, spoken) in cases {
                let host = hosted(row)
                var elements: [VoicedElement] = []
                try await waitUntil(in: host, label: "the \(name) row is spoken") {
                    elements = voicedElements(in: host)
                    return elements.map(\.text) == spoken
                }
                XCTAssertEqual(elements.map(\.text), spoken, name)
                XCTAssertEqual(elements.filter { $0.actions == ["Select chat"] }.map(\.text), [title], name)
            }

            let switcherRows: [(AgentNavigationHUDItem, String)] = [
                (switcherItem(.running, signal: .builder(since: since)), "Chat, Running, Context Builder, 4 minutes, workspace Work"),
                (switcherItem(.idle, attention: .failed), "Chat, Failed, workspace Work")
            ]
            for (item, spoken) in switcherRows {
                let host = hosted(AgentNavigationHUDRow(
                    item: item, isSelected: false, fontPreset: .normal, now: Date(), shortcutNumber: nil,
                    showsSubagentRollup: false, onHover: {}, action: {}
                ))
                var elements: [VoicedElement] = []
                try await waitUntil(in: host, label: "the switcher's row is spoken") {
                    elements = voicedElements(in: host)
                    return !elements.isEmpty
                }
                XCTAssertEqual(elements.count, 1)
                XCTAssertEqual(elements.first?.text.hasPrefix(spoken), true, elements.first?.text ?? "nothing")
            }
        }

        // MARK: - Fixture & helpers

        private struct VoicedElement {
            let text: String
            let actions: [String]
        }

        private func hosted(_ view: some View) -> NSView {
            let host = NSHostingView(rootView: view.frame(width: 400, height: 60))
            host.frame = NSRect(x: 0, y: 0, width: 400, height: 60)
            let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            addTeardownBlock { @MainActor in window.close() }
            return host
        }

        /// SwiftUI's elements answer the accessibility getters without conforming to `NSAccessibilityProtocol`.
        private func voicedElements(in element: NSObject) -> [VoicedElement] {
            func read(_ getter: String) -> Any? {
                let selector = Selector((getter))
                return element.responds(to: selector) ? element.perform(selector)?.takeUnretainedValue() : nil
            }
            let text = ["accessibilityLabel", "accessibilityValue"].compactMap { read($0) as? String }.filter { !$0.isEmpty }
            let actions = (read("accessibilityCustomActions") as? [NSAccessibilityCustomAction] ?? []).map(\.name)
            let children = (read("accessibilityChildren") as? [NSObject] ?? []).flatMap { voicedElements(in: $0) }
            return (text.isEmpty ? [] : [VoicedElement(text: text.joined(separator: ": "), actions: actions)]) + children
        }

        private func voicedRow(
            _ runState: AgentSessionRunState = .idle,
            attention: AgentSessionRunState? = nil,
            signal: TabActivity.Signal? = nil,
            hasChildren: Bool = false,
            progress: AgentSidebarBulkActionKind? = nil
        ) -> AgentSessionRow {
            AgentSessionRow(
                title: "Chat", isActive: false, isPinned: false, isMCPControlled: false, runState: runState,
                attentionRunState: attention, activitySignal: signal, threadDepth: 0, hasThreadChildren: hasChildren,
                onToggleThreadCollapse: hasChildren ? {} : nil, commandProgressKind: progress,
                onSelectionGesture: { _ in .ignored }, onSelect: {}, onTogglePin: {}, onDelete: {}, onRename: { _ in },
                sessionIDCopyAction: AgentSidebarSessionIDCopyAction(sessionID: nil, clipboardWriter: { _ in })
            )
        }

        private func switcherItem(
            _ runState: AgentSessionRunState,
            attention: AgentSessionRunState? = nil,
            signal: TabActivity.Signal? = nil
        ) -> AgentNavigationHUDItem {
            AgentNavigationHUDItem(
                windowID: 1, workspaceID: UUID(), tabID: UUID(), sessionID: nil, title: "Chat", workspaceTitle: "Work",
                windowTitle: "Work", parentSessionID: nil, depth: 0, subagentCount: 0, subagentAttentionCount: 0,
                isActiveTab: false, runState: runState, attentionState: attention, activitySignal: signal,
                attentionMarkedAt: nil, activityDate: Date(), worktree: nil, worktreeLabel: nil, mergeAttention: nil,
                mergeLabel: nil, isMCPControlled: false, isArchived: false, searchFields: .empty
            )
        }

        @MainActor
        private final class Fixture {
            let viewModel: AgentModeViewModel
            let manager: WorkspaceManagerViewModel
            let prompt: PromptViewModel
            var workspace: WorkspaceModel

            init(chatCount: Int, now: Date = Date()) {
                let fileManager = WorkspaceFilesViewModel()
                let keyManager = KeyManager(secureService: SecureKeysService(secureStorage: TestSecureStorageBackend()))
                let apiSettings = APISettingsViewModel(
                    aiQueriesService: AIQueriesService(keyManager: keyManager),
                    keyManager: keyManager,
                    loadStoredDataOnInit: false
                )
                let prompt = PromptViewModel(
                    fileManager: fileManager,
                    apiSettingsViewModel: apiSettings,
                    windowID: -1,
                    settingsManager: WindowSettingsManager(windowID: -1)
                )
                let manager = WorkspaceManagerViewModel(
                    fileManager: fileManager,
                    promptViewModel: prompt,
                    performInitialWorkspaceActivation: false
                )
                let viewModel = AgentModeViewModel(codexControllerFactory: { _, _, _, _, _, _ in
                    preconditionFailure("Sidebar rendering tests must not start a Codex session")
                })

                var tabs: [ComposeTabState] = []
                var entries: [UUID: AgentSessionIndexEntry] = [:]
                tabs.reserveCapacity(chatCount)
                entries.reserveCapacity(chatCount)

                for index in 0 ..< chatCount {
                    let sessionID = UUID()
                    let timestamp = now.addingTimeInterval(-Double(index * 10))
                    var tab = ComposeTabState(name: "Chat \(index)", activeAgentSessionID: sessionID)
                    tab.lastModified = timestamp
                    tabs.append(tab)
                    entries[sessionID] = AgentSessionIndexEntry(
                        id: sessionID,
                        tabID: tab.id,
                        name: "Chat \(index)",
                        lastUserMessageAt: timestamp,
                        savedAt: timestamp,
                        lastRunStateRaw: AgentSessionRunState.idle.rawValue,
                        itemCount: 1,
                        agentKindRaw: nil,
                        agentModelRaw: nil,
                        agentReasoningEffortRaw: nil,
                        autoEditEnabled: false,
                        parentSessionID: nil,
                        hasUnknownConversationContent: false,
                        isMCPOriginated: false,
                        worktreeBindingSummaries: [],
                        activeWorktreeMergeSummaries: []
                    )
                }

                let workspace = WorkspaceModel(
                    name: "Sidebar rendering",
                    repoPaths: [],
                    ephemeralFlag: true,
                    composeTabs: tabs,
                    activeComposeTabID: tabs.first?.id
                )
                manager.workspaces = [workspace]
                manager.activeWorkspace = workspace
                viewModel.workspaceManager = manager

                self.viewModel = viewModel
                self.manager = manager
                self.prompt = prompt
                self.workspace = workspace
                installIndex(entries)

                for _ in 0 ..< chatCount {
                    guard viewModel.ui.sessionSidebar.snapshot.visibleSessionCount < chatCount else { break }
                    viewModel.showMoreSidebarSessions()
                }
                prompt.loadComposeTabsFromWorkspace(workspace)
                viewModel.syncSidebarUIState(refresh: true, reason: .sessionList, sidebarTabs: workspace.composeTabs)
            }

            func host(initialDay: Date = Date(), parentTracker: ParentUpdateTracker? = nil) -> NSHostingView<HostedSidebarListParent> {
                let host = NSHostingView(
                    rootView: HostedSidebarListParent(
                        agentModeVM: viewModel,
                        sidebarUI: viewModel.ui.sessionSidebar,
                        tabActivity: manager.tabActivity,
                        promptManager: prompt,
                        initialDay: initialDay,
                        parentTracker: parentTracker
                    )
                )
                host.frame = NSRect(x: 0, y: 0, width: 320, height: 2400)
                host.layoutSubtreeIfNeeded()
                return host
            }

            func projection(expanded: Bool = true) -> AgentModeViewModel.SidebarListProjection {
                viewModel.sidebarListProjection(
                    workspaceID: workspace.id,
                    composeTabs: workspace.composeTabs,
                    stashedTabs: workspace.stashedTabs,
                    currentTabID: workspace.activeComposeTabID,
                    sidebarSnapshot: viewModel.ui.sessionSidebar.snapshot,
                    archivedSessionsExpanded: expanded,
                    showComposeTabsWithoutAgentSessions: true
                )
            }

            func installIndex(_ entries: [UUID: AgentSessionIndexEntry]) {
                let owner = AgentModeViewModel.SessionIndexOwner(workspaceID: workspace.id, activationEpoch: 1)
                viewModel.test_installSessionIndexSnapshot(entries, owner: owner, latestOwner: owner, activeWorkspace: workspace)
            }

            func enableRowCommands() {
                viewModel.promptManager = prompt
                prompt.attachWorkspaceManager(manager)
            }

            func enableRemoval(store: AgentSessionDataService? = nil) {
                enableRowCommands()
                if let store {
                    viewModel.test_setAgentSessionStore(store)
                }
                viewModel.test_setSidebarAutoArchiveDependencies(promptManager: prompt, workspaceManager: manager)
                _ = prompt.setComposeTabsRemovalPreflight { [viewModel] tabs, reason, workspace in
                    await viewModel.preflightComposeTabsRemoval(tabs, reason: reason, workspaceID: workspace)
                }
                _ = prompt.addComposeTabsDidRemoveListener { [viewModel] tabs, chats, deletion, reason, workspace in
                    await viewModel.handleComposeTabsDidRemove(tabs, chatsByTabID: chats, deletion: deletion, reason: reason, workspaceID: workspace)
                }
            }

            func replaceSecondChat(with sessionID: UUID, refreshList: Bool = true) {
                let session = AgentModeViewModel.TabSession(tabID: workspace.composeTabs[1].id)
                XCTAssertNotNil(viewModel.test_installPersistentSessionBinding(sessionID: sessionID, on: session))
                viewModel.test_installLiveSession(session)
                workspace.composeTabs[1].activeAgentSessionID = sessionID
                workspace.composeTabs[1].name = "Replacement"
                publishTabs(refreshList: refreshList)
            }

            func publishTabs(refreshList: Bool = true) {
                manager.workspaces[0] = workspace
                manager.activeWorkspace = workspace
                guard refreshList else { return }
                prompt.loadComposeTabsFromWorkspace(workspace)
                viewModel.syncSidebarUIState(refresh: true, reason: .metadataUpdated, sidebarTabs: workspace.composeTabs)
            }
        }

        private static func sidebarSession(
            tabID: UUID,
            title: String,
            activityDate: Date
        ) -> AgentModeViewModel.SidebarSession {
            AgentModeViewModel.SidebarSession(
                id: tabID,
                tabID: tabID,
                title: title,
                lastUserMessageAt: activityDate,
                activityDate: activityDate,
                isPinned: false,
                sessionID: tabID,
                parentSessionID: nil,
                depth: 0,
                isMCPControlled: false
            )
        }

        private static func perfCounter(_ name: String) -> Int {
            let counters = AgentModePerfDiagnostics.debugStateSnapshot(lineLimit: 1)["counters"] as? [String: Int]
            return counters?[name] ?? 0
        }

        private static func probeView(for tabID: UUID, in root: NSView) -> RowLifetimeProbeNSView? {
            if let probe = root as? RowLifetimeProbeNSView, probe.tabID == tabID {
                return probe
            }
            for subview in root.subviews {
                if let match = probeView(for: tabID, in: subview) {
                    return match
                }
            }
            return nil
        }

        private func indexedChat(_ id: UUID, tabID: UUID, at date: Date, parent: UUID? = nil) -> AgentSessionIndexEntry {
            AgentSessionIndexEntry(
                id: id, tabID: tabID, name: "Indexed chat", lastUserMessageAt: date, savedAt: date,
                lastRunStateRaw: nil, itemCount: 1, agentKindRaw: nil, agentModelRaw: nil, agentReasoningEffortRaw: nil,
                autoEditEnabled: false, parentSessionID: parent, hasUnknownConversationContent: false, isMCPOriginated: false,
                worktreeBindingSummaries: [], activeWorktreeMergeSummaries: []
            )
        }

        private func perform(
            _ action: AgentSidebarBulkActionKind,
            targets: AgentModeViewModel.SidebarBulkMutationTargets,
            in fixture: Fixture,
            origin: AgentSidebarBulkActionOrigin = .selection
        ) async throws {
            var finished = false
            Task {
                await fixture.viewModel.performSidebarBulkAction(
                    action, origin: origin, commandProgressPlacement: origin == .command ? .row : nil,
                    targets: targets, promptManager: fixture.prompt
                )
                finished = true
            }
            try await waitUntil(label: "sidebar action completed") { finished }
        }

        private func waitUntil(
            in host: NSView? = nil,
            timeout: TimeInterval = 5,
            label: String,
            _ condition: () -> Bool
        ) async throws {
            let deadline = ProcessInfo.processInfo.systemUptime + timeout
            while ProcessInfo.processInfo.systemUptime < deadline {
                host?.layoutSubtreeIfNeeded()
                if condition() {
                    return
                }
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTFail("Timed out waiting until \(label)")
        }
    }

    @MainActor
    private final class ParentUpdateTracker {
        var renderedPrompt: String?
    }

    /// Mirrors `AgentModeSessionsSidebarView`: observes `PromptViewModel` and hosts
    /// `AgentModeSessionsListView(...).equatable()`.
    private struct HostedSidebarListParent: View {
        let agentModeVM: AgentModeViewModel
        let sidebarUI: AgentSessionSidebarUIStore
        let tabActivity: TabActivityStore
        @ObservedObject var promptManager: PromptViewModel
        let initialDay: Date
        let parentTracker: ParentUpdateTracker?

        var body: some View {
            AgentModeSessionsListView(
                agentModeVM: agentModeVM,
                sidebarUI: sidebarUI,
                tabActivity: tabActivity,
                promptManager: promptManager,
                currentTabID: promptManager.activeComposeTabID,
                activeWorkspaceID: agentModeVM.workspaceManager?.activeWorkspaceID,
                initialDay: initialDay
            )
            .equatable()
            .onChange(of: promptManager.promptText) { _, text in
                parentTracker?.renderedPrompt = text
            }
        }
    }

    private struct KeyedRowStateProbeList: View {
        let sections: [AgentSidebarActiveDateSection]

        var body: some View {
            VStack(spacing: 2) {
                AgentSidebarKeyedRowList(
                    items: AgentSidebarDateSectionBuilder.renderedActiveRows(for: sections),
                    showsHeader: \.showsHeader,
                    headerTitle: \.headerTitle,
                    isFirstHeader: \.isFirstHeader
                ) { item in
                    RowLifetimeProbeRepresentable(tabID: item.session.tabID)
                }
            }
        }
    }

    private struct RowLifetimeProbeRepresentable: NSViewRepresentable {
        let tabID: UUID

        func makeNSView(context _: Context) -> RowLifetimeProbeNSView {
            let view = RowLifetimeProbeNSView()
            view.tabID = tabID
            return view
        }

        func updateNSView(_ view: RowLifetimeProbeNSView, context _: Context) {
            view.tabID = tabID
        }
    }

    private final class RowLifetimeProbeNSView: NSView {
        var tabID: UUID?
        var inFlightPressTabID: UUID?

        override var intrinsicContentSize: NSSize {
            NSSize(width: 280, height: 32)
        }
    }
#endif
