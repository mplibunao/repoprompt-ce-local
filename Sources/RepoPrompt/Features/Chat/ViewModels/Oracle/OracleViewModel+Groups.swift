import Foundation
import MCP
import RepoPromptDomainRuntime

extension OracleViewModel {
    struct OracleLaneSend {
        let chatID: UUID
        let model: AIModel
        let chatPresetID: UUID?
        let onQueryStarted: OracleQueryStarted
        let onProgress: (String, String?) -> Void
    }

    func tool_oracleSend(
        args: [String: Value],
        promptVM: PromptViewModel,
        completionPolicy: OracleResponseCompletionPolicy,
        tabContext: OracleSendTabContext?
    ) async throws -> [String: Value] {
        guard !MCPToolCallStop.isRequested else { throw CancellationError() }
        let tabID = tabContext?.tabID ?? promptVM.activeComposeTabID
        let activate = shouldActivateOracleChat(tabContext)
        let chatID = args["chat_id"]?.stringValue
        let newChat = args["new_chat"]?.boolValue == true
        let isNamed = chatID?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
        let candidate = newChat ? nil : try await oracleContinuation(
            chatID, tabID: tabID, activateInUI: activate,
            agentModeSessionID: tabContext?.agentModeSessionID, agentModeRunID: tabContext?.agentModeRunID,
            runIsCurrent: tabContext?.runIsCurrent ?? { false }
        )
        let requested = try OracleRosterContract.parseAdditionalOracles(args["additional_oracles"])
        let start = candidate == nil || (candidate?.oracleGroup == nil && chatID == nil && liveMessageCount(for: candidate?.id) == 0)
        guard requested == nil || start else {
            throw MCPError.invalidParams("Use additional_oracles only for a new conversation. Omit it or set new_chat: true.")
        }
        let group: OracleGroupMembership
        var startsChat = false
        if let candidate, let saved = candidate.oracleGroup {
            guard args["model"]?.stringValue == nil else {
                throw ChatToolError.invalidParams(
                    "This chat was started with several Oracles, and a follow-up keeps them. Omit model, or set new_chat: true."
                )
            }
            guard saved.members.contains(where: { $0.chatID == candidate.id }) else { throw Self.oracleGroupUnavailable }
            let chats = try await prepareOracleGroup(saved, tabContext: tabContext, activateInUI: activate, isNamed: isNamed)
            let primary = chats[0]
            group = saved
            await activateResolvedChatSession(primary, resolvedTabID: tabID, activateInUI: activate)
            // The caller is checked against every member before any member changes.
            let rows = sessions.filter { row in chats.contains { $0.id == row.id } }
            guard workspaceManager.activeWorkspaceID == primary.workspaceID,
                  !activate || (currentSessionID == primary.id && promptViewModel.activeComposeTabID == tabID),
                  tabID.map({ workspaceManager.activeChatSessionID(forTabID: $0) == primary.id }) ?? true,
                  (chats + rows).allSatisfy({
                      Self.sessionMatchesOracleOwnerForExplicitContinuation(
                          $0, agentModeSessionID: tabContext?.agentModeSessionID, agentModeRunID: tabContext?.agentModeRunID,
                          runIsCurrent: isNamed && tabContext?.runIsCurrent() ?? false
                      )
                  })
            else {
                releaseOracleGroup(group, unload: false)
                throw Self.oracleGroupUnavailable
            }
        } else {
            let profile = start ? oracleGroupProfile(workspaceID: tabContext?.workspaceID ?? workspaceManager.activeWorkspaceID) : nil
            let configured = profile?.additionalOracleModelRaws ?? []
            let extra = try OracleRosterContract.selectAdditionalOracles(
                requested, from: configured, enabled: profile?.additionalOraclesEnabled ?? true
            )
            let selection = try await selectModel(
                modelParam: args["model"]?.stringValue, mode: Self.oracleMode(args),
                allPresets: ModelPresetsManager.shared.allPresets(), promptVM: promptVM,
                planningModelRawOverride: configured.isEmpty ? nil : profile?.planningModelRaw ?? "",
                additionalOracleModels: extra
            )
            switch selection {
            case let .single(selected):
                if requested?.isEmpty == false {
                    throw ChatToolError.invalidParams("A Model Preset chooses one Oracle. Omit additional_oracles or pass [].")
                }
                return try await tool_chatSend(
                    args: args, promptVM: promptVM, completionPolicy: completionPolicy, tabContext: tabContext, selected: selected
                )
            case let .group(models):
                guard !MCPToolCallStop.isRequested else { throw CancellationError() }
                startsChat = !newChat
                group = await createOracleGroupChats(
                    modelRaws: models, name: args["chat_name"]?.stringValue, tabContext: tabContext, activateInUI: activate
                )
            }
        }

        guard !MCPToolCallStop.isRequested else {
            releaseOracleGroup(group)
            throw CancellationError()
        }
        // Sending the question clears these outcomes.
        let stopped = group.members.enumerated().filter { _, member in
            sessions.first { $0.id == member.chatID }?.oracleLaneOutcome?.status == .cancelled
        }.map { OracleRosterContract.displayLabel(laneIndex: $0.offset) }
        // Nothing refuses the question any more, so the chats of an earlier run now belong to this one.
        for member in group.members {
            applyOracleOwnerIfNeeded(
                sessionID: member.chatID, tabID: tabID,
                agentModeSessionID: tabContext?.agentModeSessionID, agentModeRunID: tabContext?.agentModeRunID
            )
        }
        // The caller can stop waiting without cancelling the task that saves the answers.
        let (replies, sender) = AsyncThrowingStream<OracleGroupResult, Error>.makeStream()
        let worker = Task { @MainActor in
            do {
                let turn = try await runOracleGroup(membership: group, turnID: UUID()) { member, started in
                    try await self.executeOracleLane(
                        member, args: args, completionPolicy: completionPolicy, tabContext: tabContext, onQueryStarted: started
                    )
                }
                await sender.yield(settleOracleGroup(turn))
                sender.finish()
            } catch {
                sender.finish(throwing: error)
            }
        }
        var iterator = replies.makeAsyncIterator()
        guard var result = try await iterator.next(), !Task.isCancelled else {
            if MCPToolCallStop.isRequested {
                worker.cancel()
                await worker.value
            }
            throw CancellationError()
        }
        guard !result.oracleResults.allSatisfy({ $0.status == .cancelled }) else { throw CancellationError() }
        if !stopped.isEmpty {
            result.warnings.append(.init(
                code: "previous_answer_stopped",
                message: "When the group's previous request was stopped, these Oracles hadn't finished: \(stopped.joined(separator: ", ")). "
                    + "Their answers to it may be missing or cut off."
            ))
        }
        var fields = OracleGroupMCPCodec.groupFields(result)
        fields["mode"] = .string(Self.oracleMode(args))
        return oracleReply(fields, tabID: tabID, tabContext: tabContext, startsChat: startsChat)
    }

    func oracleGroupProfile(workspaceID: UUID?) -> AgentModelsSettingsProfile {
        #if DEBUG
            if let oracleProfileForTesting {
                return oracleProfileForTesting
            }
        #endif
        return GlobalSettingsStore.shared.effectiveAgentModelsProfile(workspaceID: workspaceID)
    }

    func createOracleGroupChats(
        modelRaws: [String],
        name: String?,
        tabContext: OracleSendTabContext?,
        activateInUI: Bool
    ) async -> OracleGroupMembership {
        await createOracleGroupChats(
            modelRaws: modelRaws, name: name, tabID: tabContext?.tabID,
            agentModeSessionID: tabContext?.agentModeSessionID, agentModeRunID: tabContext?.agentModeRunID,
            activateInUI: activateInUI
        )
    }

    func createOracleGroupChats(
        modelRaws: [String],
        name: String?,
        tabID: UUID?,
        agentModeSessionID: UUID?,
        agentModeRunID: UUID?,
        activateInUI: Bool
    ) async -> OracleGroupMembership {
        let membership = OracleGroupMembership(
            groupID: UUID(),
            members: modelRaws.map { .init(chatID: UUID(), modelRaw: $0) }
        )
        let base = ChatSession.validatedName(name ?? "New Chat")
        pinOracleGroup(membership)
        for (index, member) in membership.members.enumerated() {
            await startNewChatSession(
                id: member.chatID,
                name: index == 0 ? base : "\(base) · \(OracleRosterContract.displayLabel(laneIndex: index))",
                tabID: tabID,
                agentModeSessionID: agentModeSessionID,
                agentModeRunID: agentModeRunID,
                activateInUI: index == 0 && activateInUI,
                setActiveForTab: index == 0,
                oracleGroup: membership,
                reuseBlankSession: false
            )
        }
        return membership
    }

    static let oracleGroupBusy = ChatToolError.invalidParams(
        "These Oracles are still answering. Wait for that reply before sending a follow-up."
    )
    static let oracleGroupUnavailable = ChatToolError.invalidParams(
        "One of this conversation's Oracle chats is missing or can't be used here, so it can't continue. Its saved chats have not been changed. Set new_chat: true to start again."
    )

    /// `isNamed` says that the caller gave a chat ID. Only then can the group come from an earlier run of the session.
    @discardableResult
    func prepareOracleGroup(
        _ group: OracleGroupMembership, tabContext: OracleSendTabContext?, activateInUI: Bool, isNamed: Bool = false
    ) async throws -> [ChatSession] {
        let tabID = tabContext?.tabID ?? promptViewModel.activeComposeTabID
        let ids = Set(group.members.map(\.chatID))
        guard let workspace = workspaceManager.activeWorkspace,
              tabContext?.workspaceID == nil || tabContext?.workspaceID == workspace.id,
              OracleRosterContract.groupLaneCounts.contains(group.members.count),
              ids.count == group.members.count
        else { throw Self.oracleGroupUnavailable }
        guard !Self.runningOracleGroupIDs.contains(group.groupID) else { throw Self.oracleGroupBusy }

        let binding = tabID.flatMap { workspaceManager.activeChatSessionID(forTabID: $0) }
        let registered = sessions.filter { ids.contains($0.id) }
        pinOracleGroup(group)
        do {
            await drainTrackedAutosaves(for: workspace.id)
            var chats: [ChatSession] = []
            for member in group.members {
                let source = registered.first { $0.id == member.chatID }?.fileURL
                guard let chat = try? await chatData.loadChatSession(id: member.chatID, for: workspace, source: source),
                      chat.id == member.chatID else { throw Self.oracleGroupUnavailable }
                chats.append(chat)
                #if DEBUG
                    await oracleTurnObserverForTesting?(chat.id, .groupMemberLoaded)
                #endif
            }

            func matches(_ chat: ChatSession) -> Bool {
                chat.oracleGroup == group && chat.workspaceID == workspace.id &&
                    Self.sessionBelongsToResolvedTab(chat, tabID: tabID) &&
                    Self.sessionMatchesOracleOwnerForExplicitContinuation(
                        chat, agentModeSessionID: tabContext?.agentModeSessionID, agentModeRunID: tabContext?.agentModeRunID,
                        runIsCurrent: isNamed && tabContext?.runIsCurrent() ?? false
                    )
            }
            let tab = tabID.flatMap { workspaceManager.composeTab(with: $0) }
            let current = sessions.filter { ids.contains($0.id) }
            guard workspaceManager.activeWorkspaceID == workspace.id,
                  !activateInUI || promptViewModel.activeComposeTabID == tabID,
                  tabID == nil || (tab != nil && tab?.activeChatSessionID == binding),
                  chats.allSatisfy({ matches($0) && oracleChatStillExists($0) }),
                  registered.allSatisfy({ row in current.contains { $0.id == row.id } }),
                  current.allSatisfy({ row in
                      matches(row) && chats.contains { $0.id == row.id && $0.fileURL == row.fileURL }
                  })
            else { throw Self.oracleGroupUnavailable }
            guard !chats.contains(where: { isSessionStreaming($0.id) }) else { throw Self.oracleGroupBusy }
            guard !MCPToolCallStop.isRequested else { throw CancellationError() }
            for chat in chats {
                refreshOracleChat(chat)
            }
            return chats
        } catch {
            releaseOracleGroup(group, unload: false)
            throw error
        }
    }

    func pinOracleGroup(_ membership: OracleGroupMembership) {
        Self.runningOracleGroupIDs.insert(membership.groupID)
        for member in membership.members {
            pinSession(member.chatID)
        }
    }

    func releaseOracleGroup(_ membership: OracleGroupMembership, unload: Bool = true) {
        for member in membership.members {
            unpinSession(member.chatID, unload: unload)
        }
        Self.runningOracleGroupIDs.remove(membership.groupID)
        answeringOracleLanes[membership.groupID] = nil
    }

    /// Only this request's queries can be stopped. A lane may already be answering a later message.
    @MainActor
    private final class OracleGroupQueries {
        private(set) var ids: [UUID: UUID] = [:]
        private var stopping: Task<Void, Never>?

        func register(_ queryID: UUID, in chatID: UUID, oracle: OracleViewModel) async {
            ids[chatID] = queryID
            if stopping != nil {
                await oracle.cancelStreaming(in: chatID, ifActiveQueryIs: queryID)
            }
        }

        func stop(in oracle: OracleViewModel) async {
            if stopping == nil {
                stopping = Task { [ids] in
                    for (chatID, queryID) in ids {
                        await oracle.cancelStreaming(in: chatID, ifActiveQueryIs: queryID)
                    }
                }
            }
            await stopping?.value
        }
    }

    struct OracleGroupTurn {
        let membership: OracleGroupMembership
        let turnID: UUID
        let queryIDs: [UUID: UUID]
        let result: OracleGroupResult
    }

    typealias OracleQueryStarted = @MainActor (UUID) async -> Void

    func runOracleGroup(
        membership: OracleGroupMembership,
        turnID: UUID,
        operation: @escaping @MainActor (OracleGroupMembership.Member, @escaping OracleQueryStarted) async throws -> String?
    ) async throws -> OracleGroupTurn {
        let queries = OracleGroupQueries()
        latestOracleTurnIDs[membership.groupID] = turnID
        answeringOracleLanes[membership.groupID] = Set(membership.members.map(\.chatID))

        @MainActor func runLane(_ member: OracleGroupMembership.Member) async throws -> String? {
            defer { answeringOracleLanes[membership.groupID]?.remove(member.chatID) }
            return try await operation(member) { queryID in
                await queries.register(queryID, in: member.chatID, oracle: self)
            }
        }

        let lanes = membership.members.enumerated().map { index, member in
            let chat = sessions.first { $0.id == member.chatID }
            let providerID = AIModel.fromModelName(member.modelRaw).map { model in
                if case let .customProvider(_, provider, _) = model {
                    return provider
                }
                return String(describing: model.providerType)
            }
            return OracleLane(
                laneIndex: index, chatID: chat?.shortID ?? member.chatID.uuidString,
                providerID: providerID, modelID: member.modelRaw
            )
        }
        do {
            let result = try await withTaskCancellationHandler {
                try await OracleGroupCoordinator.run(groupID: membership.groupID, lanes: lanes) { lane in
                    try await runLane(membership.members[lane.laneIndex])
                }
            } onCancel: {
                Task { @MainActor in await queries.stop(in: self) }
            }
            if Task.isCancelled {
                // The coordinator skips runLane for lanes cancelled before they start.
                answeringOracleLanes[membership.groupID] = []
                await queries.stop(in: self)
            }
            return OracleGroupTurn(membership: membership, turnID: turnID, queryIDs: queries.ids, result: result)
        } catch {
            if !(error is CancellationError) {
                recordQuestionFailure(inChat: membership.members.first?.chatID, id: turnID, message: error.localizedDescription)
            }
            releaseOracleGroup(membership)
            throw error
        }
    }

    func executeOracleLane(
        _ member: OracleGroupMembership.Member,
        args: [String: Value],
        completionPolicy: OracleResponseCompletionPolicy,
        tabContext: OracleSendTabContext?,
        onQueryStarted: @escaping OracleQueryStarted
    ) async throws -> String? {
        try Task.checkCancellation()
        guard sessions.contains(where: { $0.id == member.chatID }) else { throw CancellationError() }
        let resolution = PromptViewModel.mcpOraclePlanningModelResolution(
            rawValue: member.modelRaw,
            isModelAvailable: promptViewModel.mcpOracleIsProviderConfigured
        )
        guard case let .configured(model) = resolution else {
            let question = try oracleQuestion(args: args, promptVM: promptViewModel, tabContext: tabContext)
            let message = PromptViewModel.mcpOraclePlanningModelErrorMessage(for: resolution) ?? "Oracle lane model is not configured."
            let id = await recordFailedTurn(in: member.chatID, question: question, error: message, isOracleLane: true)
            await onQueryStarted(id)
            throw OracleLaneFailure(code: .modelUnavailable, message: message)
        }

        let mode = Self.oracleMode(args)
        var partial: String?
        let lane = OracleLaneSend(
            chatID: member.chatID,
            model: model,
            chatPresetID: resolveChatPreset(for: mode, from: nil).id,
            onQueryStarted: onQueryStarted,
            onProgress: { text, _ in partial = text.isEmpty ? nil : text }
        )
        do {
            let reply = try await tool_chatSend(
                args: args, promptVM: promptViewModel, completionPolicy: completionPolicy, tabContext: tabContext, lane: lane
            )
            return reply["response"]?.stringValue
        } catch OracleContextBuilderCompletionError.emptyProcessedContent {
            return nil
        } catch OracleContextBuilderCompletionError.toolRequestOnly {
            // The request is no part of an answer, so the lane reports no partial response.
            throw OracleContextBuilderCompletionError.toolRequestOnly
        } catch {
            let code: OracleLaneErrorCode = error is CancellationError ? .cancelled : .providerFailed
            throw OracleLaneFailure(code: code, message: error.localizedDescription, partialResponse: partial)
        }
    }

    /// A chat can be edited independently. Its modification date can't identify the last group request.
    func latestOracleLaneOutcome(for session: ChatSession) -> OracleLaneOutcome? {
        guard let group = session.oracleGroup, let outcome = session.oracleLaneOutcome else { return nil }
        if let latest = latestOracleTurnIDs[group.groupID] {
            return latest == outcome.turnID ? outcome : nil
        }
        return allLanesSaved(outcome.turnID, for: session, group: group) ? outcome : nil
    }

    /// Forgets this window's last turn of the chat's group. The turn that all of the group's chats then have in common decides
    /// which status shows. A turn that is running, or that some chat lacks, stays.
    func retireSavedOracleTurn(of chat: ChatSession) {
        guard let group = chat.validOracleGroup, let turn = latestOracleTurnIDs[group.groupID],
              answeringOracleLanes[group.groupID] == nil, !Self.runningOracleGroupIDs.contains(group.groupID),
              allLanesSaved(turn, for: chat, group: group) else { return }
        latestOracleTurnIDs[group.groupID] = nil
    }

    /// What the chat list says about a lane. `saved` is the outcome in the chat's file.
    func oracleLaneStatus(of chatID: UUID, in group: OracleGroupMembership, saved: OracleLaneOutcome?) -> String? {
        guard let answering = answeringOracleLanes[group.groupID] else {
            // Until the other window saves its answers, the files hold the outcomes of the request before.
            return Self.runningOracleGroupIDs.contains(group.groupID) ? "answering_in_another_window" : saved?.status.rawValue
        }
        // Every lane has ended and the group is being saved, one lane after the other. A row gets its outcome
        // when its lane's save begins, and until that save ends, the file can hold the outcome of the request before.
        guard !answering.isEmpty else { return sessions.first { $0.id == chatID }?.oracleLaneOutcome?.status.rawValue }
        return answering.contains(chatID) ? "answering" : "awaiting_group"
    }

    /// Whether this is the text a lane had written when its latest group request was stopped.
    func isCutOffAnswer(_ messageID: UUID) -> Bool {
        sessions.contains { $0.oracleLaneOutcome?.status == .cancelled && $0.oracleLaneOutcome?.answerMessageID == messageID }
    }

    func allLanesSaved(_ turnID: UUID, for anchor: ChatSession, group: OracleGroupMembership) -> Bool {
        group.members.allSatisfy { member in
            sessions.contains { $0.id == member.chatID && $0.sharesOracleGroup(with: anchor) && $0.oracleLaneOutcome?.turnID == turnID }
        }
    }

    func settleOracleGroup(
        _ turn: OracleGroupTurn,
        notify: @MainActor (String?) -> Void = { NotificationService.shared.notifyChatComplete(chatName: $0) },
        saveSession: (@MainActor (ChatSession) async throws -> URL)? = nil
    ) async -> OracleGroupResult {
        defer { releaseOracleGroup(turn.membership) }
        var result = turn.result
        // A single failed Oracle shows beside the others, so only a group without any answer has failed. A cancelled
        // Oracle was stopped or lost its chat, so the group then ended by someone's choice.
        if !result.oracleResults.contains(where: { $0.status == .completed || $0.status == .cancelled }) {
            recordQuestionFailure(
                inChat: turn.membership.members.first?.chatID,
                id: turn.turnID,
                message: result.primary.error?.message ?? "None of the Oracles answered."
            )
        }
        for lane in result.oracleResults {
            let id = turn.membership.members[lane.laneIndex].chatID
            guard let queryID = turn.queryIDs[id],
                  await saveOracleLane(lane, in: id, queryID: queryID, turn: turn, saveSession: saveSession)
            else {
                result.warnings.append(.init(
                    code: "result_not_saved",
                    message: "No result saved for \(OracleRosterContract.displayLabel(laneIndex: lane.laneIndex))."
                ))
                continue
            }
        }
        if result.oracleResults.contains(where: { $0.status == .completed }) {
            notify(sessions.first { $0.id == turn.membership.members.first?.chatID }?.name)
        }
        return result
    }

    private func saveOracleLane(
        _ lane: OracleLaneResult,
        in chatID: UUID,
        queryID: UUID,
        turn: OracleGroupTurn,
        saveSession: (@MainActor (ChatSession) async throws -> URL)?
    ) async -> Bool {
        guard let workspaceID = sessions.first(where: { $0.id == chatID })?.workspaceID else { return false }
        func currentIndex() -> Int? {
            guard workspaceManager.activeWorkspaceID == workspaceID else { return nil }
            return sessions.firstIndex { $0.id == chatID && $0.oracleGroup == turn.membership }
        }

        await drainTrackedAutosaves(for: workspaceID)
        guard let index = currentIndex() else { return false }
        let messages = messagesSnapshot(for: chatID)
        let answer = messages.first { $0.id == queryID && !$0.isUser && $0.isFinalized }
        // Stopping a silent lane, including on timeout, removes its placeholder and saves only the question.
        let stopped = lane.status == .cancelled || lane.error?.code == .timeout
        guard answer != nil || (stopped && lane.error?.hasReadablePartialResponse != true) else { return false }
        let outcome = OracleLaneOutcome(
            turnID: turn.turnID,
            status: .init(rawValue: lane.status.rawValue) ?? .failed,
            message: lane.error?.message,
            answerMessageID: answer?.id
        )
        if lane.laneIndex > 0, let primary = sessions.first(where: { $0.id == turn.membership.members.first?.chatID }) {
            let suffix = " · \(OracleRosterContract.displayLabel(laneIndex: lane.laneIndex))"
            if sessions[index].name == "New Chat" + suffix {
                sessions[index].name = primary.name + suffix
            }
        }
        sessions[index].oracleLaneOutcome = outcome
        let messagesBeforeSave = sessions[index].messages
        let markBeforeSave = unsavedRows[chatID]
        var snapshot = sessions[index]
        // A later question can already be streaming. Keep its placeholder out of the saved transcript.
        let hasPendingTurn = isSessionStreaming(chatID) && messages.last?.id == activeQueryId(for: chatID)
        snapshot.messages = Self.storedMessages(from: hasPendingTurn ? Array(messages.dropLast(2)) : messages)
        snapshot.savedAt = Date()
        do {
            let url = if let saveSession {
                try await saveSession(snapshot)
            } else {
                try await autosaveSession(snapshot)
            }
            await drainTrackedAutosaves(for: workspaceID)
            guard let settled = currentIndex(), savedSessionIndex(snapshot, url: url) == settled,
                  sessions[settled].oracleLaneOutcome == outcome else { return false }
            // The end of the turn gives the file this time, even if the answer is gone.
            sessions[settled].savedAt = max(sessions[settled].savedAt, snapshot.savedAt)
            if let answer, finalizedAssistantContent(for: queryID, in: chatID) != answer.content {
                sessions[settled].oracleLaneOutcome = nil
                try await rewriteTranscriptAfterOwnershipMiss(sessionID: chatID, saveSession: saveSession)
                return false
            }
            sessions[settled].fileURL = url
            // A delete or a new question during the save has already changed the row.
            if sessions[settled].messages == messagesBeforeSave {
                sessions[settled].messages = snapshot.messages
            }
            // The file has the row now, so the mark that an earlier failed save left can go. A later change has its own mark,
            // and a question that is still streaming is saved when its turn ends.
            clearUnsavedMark(markBeforeSave, of: chatID)
            return true
        } catch {
            if let index = currentIndex() {
                sessions[index].oracleLaneOutcome = nil
            }
            return false
        }
    }
}
