import Foundation
@testable import RepoPromptApp
import XCTest

/// One window's unsent changes and another writer's document, both made from the same earlier document.
final class WorkspaceDocumentMergeTests: XCTestCase {
    private typealias Change = (inout WorkspaceModel) -> Void

    private let first = ComposeTabState(name: "One", promptText: "first")
    private let second = ComposeTabState(name: "Two", promptText: "second")
    private let archived = ComposeTabState(name: "Archived", promptText: "archived")
    private let added = ComposeTabState(name: "Added", promptText: "added")
    private let addedThere = ComposeTabState(name: "Added there", promptText: "added there")
    private let preset = WorkspacePreset(name: "Preset")
    private let otherPreset = WorkspacePreset(name: "Other preset")
    private let addedPreset = WorkspacePreset(name: "Added preset")

    private lazy var base = WorkspaceModel(
        name: "Workspace",
        repoPaths: ["/a", "/b"],
        presets: [preset, otherPreset],
        activePresetID: preset.id,
        composeTabs: [first, second],
        activeComposeTabID: first.id,
        stashedTabs: [StashedTab(tab: archived)]
    )

    func testChangesOnBothSidesAreKept() throws {
        let session = UUID()
        let rows: [(label: String, here: Change, there: Change, result: Change)] = [
            ("different fields", { $0.name = "Here" }, { $0.isHiddenInMenus = true }, {
                $0.name = "Here"
                $0.isHiddenInMenus = true
            }),
            ("the same field", { $0.name = "Here" }, { $0.name = "There" }, { $0.name = "Here" }),
            ("folders", { $0.repoPaths = ["/b", "/c"] }, { $0.repoPaths = ["/a", "/b", "/d"] }, {
                $0.repoPaths = ["/b", "/d", "/c"]
            }),
            ("folders in another order", { $0.repoPaths = ["/b", "/a"] }, { $0.name = "There" }, {
                $0.repoPaths = ["/b", "/a"]
                $0.name = "There"
            }),
            ("a new preset and another selection", { $0.presets.append(self.addedPreset) }, {
                $0.activePresetID = self.otherPreset.id
            }, {
                $0.presets.append(self.addedPreset)
                $0.activePresetID = self.otherPreset.id
            }),
            ("a selected preset that was removed there", { $0.activePresetID = self.otherPreset.id }, {
                $0.presets.removeLast()
            }, { $0.presets.removeLast() }),
            ("a changed preset that was removed there", { $0.presets[1].name = "Here" }, { $0.presets.removeLast() }, {
                $0.presets[1].name = "Here"
            }),
            ("fields of one tab", { $0.composeTabs[0].promptText = "here" }, {
                $0.composeTabs[0].isPinned = true
                $0.composeTabs[0].activeAgentSessionID = session
            }, {
                $0.composeTabs[0].promptText = "here"
                $0.composeTabs[0].isPinned = true
                $0.composeTabs[0].activeAgentSessionID = session
            }),
            ("a prompt cleared there", { $0.composeTabs[0].promptText = "here" }, { $0.composeTabs[0].promptText = "" }, {
                $0.composeTabs[0].promptText = "here"
            }),
            ("new tabs", { $0.composeTabs.insert(self.added, at: 0) }, { $0.composeTabs.append(self.addedThere) }, {
                $0.composeTabs = [self.added, self.first, self.second, self.addedThere]
            }),
            ("tabs in another order", { $0.composeTabs.swapAt(0, 1) }, { $0.composeTabs.append(self.addedThere) }, {
                $0.composeTabs = [self.second, self.first, self.addedThere]
            }),
            ("a tab closed here", { $0.composeTabs.removeLast() }, { $0.name = "There" }, {
                $0.composeTabs.removeLast()
                $0.name = "There"
            }),
            ("a tab closed here with new text there", { $0.composeTabs.removeLast() }, {
                $0.composeTabs[1].promptText = "there"
            }, { $0.composeTabs[1].promptText = "there" }),
            ("a tab closed there with new text here", { $0.composeTabs[1].promptText = "here" }, {
                $0.composeTabs.removeLast()
            }, { $0.composeTabs[1].promptText = "here" }),
            ("a tab archived there with new text here", { $0.composeTabs[1].promptText = "here" }, {
                $0.stashedTabs.append(StashedTab(id: session, tab: $0.composeTabs.removeLast(), stashedAt: .distantPast))
            }, {
                $0.composeTabs[1].promptText = "here"
                $0.stashedTabs.append(StashedTab(id: session, tab: $0.composeTabs.removeLast(), stashedAt: .distantPast))
            }),
            ("a tab restored here and renamed there", { $0.composeTabs.append($0.stashedTabs.removeLast().tab) }, {
                $0.stashedTabs[0].tab.name = "There"
            }, {
                $0.composeTabs.append($0.stashedTabs.removeLast().tab)
                $0.composeTabs[2].name = "There"
            }),
            ("a tab closed there with new instructions here", { $0.composeTabs[1].contextBuilder.instructions = "here" }, {
                $0.composeTabs.removeLast()
            }, { $0.composeTabs[1].contextBuilder.instructions = "here" }),
            ("each side archives a different tab, one with new text", {
                $0.composeTabs[0].promptText = "here"
                $0.stashedTabs.append(StashedTab(tab: $0.composeTabs.removeFirst()))
            }, {
                $0.stashedTabs.append(StashedTab(id: session, tab: $0.composeTabs.removeLast(), stashedAt: .distantPast))
            }, {
                $0.composeTabs[0].promptText = "here"
                // The app shows archived tabs by date, so their place in the list has no effect.
                $0.stashedTabs.insert(StashedTab(id: session, tab: $0.composeTabs.removeLast(), stashedAt: .distantPast), at: 0)
            }),
            ("each side closes a different tab", { $0.composeTabs.removeFirst() }, {
                $0.composeTabs.removeLast()
            }, { $0.composeTabs.removeLast() })
        ]
        for row in rows {
            let result = try XCTUnwrap(merge(here: row.here, there: row.there), row.label)
            var expected = base
            row.result(&expected)
            XCTAssertEqual(result.workspace, expected, row.label)
        }
    }

    func testOnlyAChangeOfThisWindowNeedsASave() throws {
        let rows: [(label: String, here: Change, needsSave: Bool)] = [
            ("nothing changed here", { _ in }, false),
            ("another selected tab", {
                $0.activeComposeTabID = self.second.id
                $0.currentPromptText = "second"
                $0.selectedMetaPromptIDs = [UUID()]
            }, false),
            ("a later capture of an unchanged tab", { $0.composeTabs[0].lastModified = .distantFuture }, false),
            ("the same change as there", { $0.composeTabs[0].promptText = "there" }, false),
            ("a changed name", { $0.name = "Here" }, true)
        ]
        for row in rows {
            let result = try XCTUnwrap(merge(here: row.here) { $0.composeTabs[0].promptText = "there" }, row.label)
            XCTAssertEqual(result.keepsOwnChanges, row.needsSave, row.label)
            XCTAssertEqual(result.workspace.composeTabs[0].promptText, "there", row.label)
        }
        let selection = try XCTUnwrap(merge { $0.activeComposeTabID = self.second.id } there: { $0.name = "There" })
        XCTAssertEqual(selection.workspace.activeComposeTabID, second.id, "each window keeps its own selected tab")
    }

    /// A field the merge doesn't know loses this window's change without a trace.
    func testEveryFieldChangedHereIsKept() throws {
        var local = base
        local.name = "Here"
        local.isHiddenInMenus = true
        local.repoPaths = ["/here"]
        local.presets = [addedPreset]
        local.activePresetID = addedPreset.id
        local.customPath = "here"
        local.lastSearchQuery = "here"
        local.copyPresetId = UUID()
        local.copyCustomizations = CopyCustomizations()
        local.chatPresetId = UUID()
        local.activeComposeTabID = second.id
        local.stashedTabs = []
        local.composeTabs[0] = ComposeTabState(
            id: first.id,
            name: "Here",
            isPinned: true,
            activeChatSessionID: UUID(),
            activeAgentSessionID: UUID(),
            worktreeScope: .unavailable,
            selection: StoredSelection(selectedPaths: ["/a/file"]),
            expandedFolders: ["/a"],
            promptText: "here",
            selectedMetaPromptIDs: [UUID()],
            activeSubView: .context,
            contextOverrides: ContextBuilderOverrides(useOverridePrompt: true),
            contextBuilder: ContextBuilderTabConfig(instructions: "here")
        )
        let merged = try XCTUnwrap(merge { $0 = local } there: { $0.composeTabs[1].name = "There" }).workspace
        let elsewhere: Set = [
            "id", "schemaVersion", "dateModified", "lastUsed", "customStoragePath", "isSystemWorkspace",
            "consolidatedIntoWorkspaceID", "ephemeralFlag", "currentPromptText", "selectedMetaPromptIDs",
            "composeTabs", "normalizationRequiresSave"
        ]
        assertEveryField(of: local, isChangedFrom: base, andKeptIn: merged, except: elsewhere)
        assertEveryField(
            of: local.composeTabs[0],
            isChangedFrom: first,
            andKeptIn: merged.composeTabs[0],
            except: ["id", "lastModified"]
        )
        XCTAssertEqual(merged.composeTabs[1].name, "There")
    }

    private func assertEveryField<Value>(
        of local: Value,
        isChangedFrom base: Value,
        andKeptIn merged: Value,
        except elsewhere: Set<String>,
        line: UInt = #line
    ) {
        let values = [base, local, merged].map { Mirror(reflecting: $0).children.map { ($0.label ?? "", "\($0.value)") } }
        for ((base, local), merged) in zip(zip(values[0], values[1]), values[2]) where !elsewhere.contains(base.0) {
            XCTAssertNotEqual(local.1, base.1, "this test must change \(base.0)", line: line)
            XCTAssertEqual(merged.1, local.1, "the merged \(base.0)", line: line)
        }
    }

    /// An agent that works in the source tab must not get the other window's text through its copy.
    func testACopyOfATabKeepsItsWorktreeButNoPinOrSession() throws {
        let result = try XCTUnwrap(merge { $0.composeTabs[0].promptText = "here" } there: {
            $0.composeTabs[0].promptText = "there"
            $0.composeTabs[0].isPinned = true
            $0.composeTabs[0].activeAgentSessionID = UUID()
            $0.composeTabs[0].activeChatSessionID = UUID()
            $0.composeTabs[0].worktreeScope = .unavailable
            $0.composeTabs[0].selection = StoredSelection(selectedPaths: ["/a/file"])
        })
        let copy = result.workspace.composeTabs[1]
        XCTAssertEqual(copy.promptText, "there")
        XCTAssertEqual(copy.selection.selectedPaths, ["/a/file"])
        XCTAssertFalse(copy.isPinned)
        XCTAssertNil(copy.activeAgentSessionID)
        XCTAssertNil(copy.activeChatSessionID)
        XCTAssertEqual(copy.worktreeScope, .unavailable, "work started in the copy must not run in the main checkout")
    }

    /// After a relaunch, only the documents can show that nobody has edited the copy.
    func testACopyFromAnEarlierLaunchIsUpdated() throws {
        var copy = first
        copy.id = WorkspaceDocumentMerge.copyID(of: first.id, number: 1)
        base.composeTabs.insert(copy, at: 1)
        let result = try XCTUnwrap(merge { $0.composeTabs[0].promptText = "here" } there: {
            $0.composeTabs[0].promptText = "there"
        })
        XCTAssertEqual(result.workspace.composeTabs.map(\.promptText), ["here", "there", "second"])
    }

    func testADocumentThatListsATabTwiceIsNotMerged() {
        XCTAssertNil(merge { $0.name = "Here" } there: { $0.composeTabs.append(self.first) })
        XCTAssertNil(merge { $0.name = "Here" } there: { $0.stashedTabs.append(StashedTab(tab: self.first)) })
    }

    private func merge(here: Change, there: Change) -> (workspace: WorkspaceModel, keepsOwnChanges: Bool)? {
        var local = base
        here(&local)
        var incoming = base
        there(&incoming)
        var copyTexts: [UUID: String] = [:]
        return WorkspaceDocumentMerge.merge(base: base, local: local, incoming: incoming, copyTexts: &copyTexts)
    }
}
