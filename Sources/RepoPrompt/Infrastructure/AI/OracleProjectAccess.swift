import Foundation
import RepoPromptDomainRuntime

/// What an Oracle may do with the project while it answers.
enum OracleAccessLevel {
    /// It answers from the packed context alone.
    case packedContext
    /// It works in the project's folders as an agent with its own tools.
    case fullAgent

    static func level(for model: AIModel) -> OracleAccessLevel {
        switch model.providerType {
        case .antigravity:
            .fullAgent
        case .anthropic, .openAI, .ollama, .azure, .openRouter, .gemini, .deepseek, .customProvider, .fireworks, .grok,
             .groq, .zAI, .claudeCode, .codex, .openCode, .cursor, .grokBuild:
            .packedContext
        }
    }
}

/// The project's folders and the selected files of one question to an Oracle, whichever Oracle answers it.
struct OracleProjectAccess: Equatable {
    struct Root: Equatable {
        /// The folder on disk. In a worktree tab it is the worktree.
        let physicalPath: String
        /// The folder that the packed paths are shown under.
        let logicalPath: String
    }

    struct File: Equatable {
        let physicalPath: String
        /// Nil for the whole file.
        let lineRanges: [LineRange]?
    }

    /// The working folder first. Never empty.
    let roots: [Root]
    /// The selected files whose contents the packed context holds, in the order of their blocks.
    let files: [File]

    private init(roots: [Root], files: [File]) {
        self.roots = roots
        self.files = files
    }

    /// The folders of the tab's own lookup context. Without one, the workspace's own roots: the scope that packing then
    /// uses also holds other sessions' worktrees. The app's Git data folder is never part of the project, although the
    /// context of a discovery run holds it.
    static func make(
        tabLookupContext: WorkspaceLookupContext?,
        store: WorkspaceFileContextStore,
        contentRecords: [ResolvedPromptFileBlockRecord]
    ) async -> OracleProjectAccess? {
        let context = tabLookupContext ?? .visibleWorkspace
        let projectContext = WorkspaceLookupContext(
            rootScope: context.rootScope.excludingWorkspaceGitData,
            bindingProjection: context.bindingProjection
        )
        let mappings = await projectContext.domainMutationPhysicalRootMappings(store: store)
        return make(mappings: mappings, contentRecords: contentRecords)
    }

    /// Nil when no folder is open. The working folder is the root that holds the most selected files, the earlier
    /// one on a tie, because an agent's commands start there.
    static func make(
        mappings: [DomainMutationPhysicalRootMapping],
        contentRecords: [ResolvedPromptFileBlockRecord]
    ) -> OracleProjectAccess? {
        guard !mappings.isEmpty else { return nil }
        let files = contentRecords.map {
            File(physicalPath: $0.file.standardizedFullPath, lineRanges: $0.renderedLineRanges)
        }
        var roots = mappings.map { Root(physicalPath: $0.physicalRoot, logicalPath: $0.canonicalRoot) }
        var fileCounts = Array(repeating: 0, count: roots.count)
        for file in files {
            // A file inside a nested root counts for that root only.
            let owner = roots.indices
                .filter { StandardizedPath.isDescendant(file.physicalPath, of: roots[$0].physicalPath) }
                .max { roots[$0].physicalPath.count < roots[$1].physicalPath.count }
            if let owner {
                fileCounts[owner] += 1
            }
        }
        if let most = fileCounts.max(), let working = fileCounts.firstIndex(of: most) {
            roots.insert(roots.remove(at: working), at: 0)
        }
        return OracleProjectAccess(roots: roots, files: files)
    }

    /// Tells an Oracle that works in the project where it is and what a call is for.
    var note: String {
        let folderLines = roots.count > 1 || roots[0].physicalPath != roots[0].logicalPath
            ? roots.map { "In the paths above, \($0.logicalPath) is \($0.physicalPath).\n" }.joined()
            : ""
        return """
        <project_access>
        You are working in this project while you answer. Your working folder is \(roots[0].physicalPath).
        \(folderLines)The files above were picked for this question. Read other files, search, and run what you need to check your answer: commands, tests, builds.
        Someone else may be working in this folder at the same time. To try a change, make your own copy first (a temporary folder or a Git worktree of your own), test there, and remove it when you are done. Change the files in this folder only if the question asks you to.
        Your tools may reach beyond this project, for example other agents, other apps or the screen. Use them only as far as the question needs, and don't start agents, ask another Oracle, send messages or control the Mac unless the question asks for it.
        End with your complete answer in one message. Text you write before a tool call is treated as a progress note.
        </project_access>
        """
    }
}
