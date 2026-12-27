import Foundation

/// A user instruction queued for delivery at the next turn boundary. It carries the submissions
/// it stands for, so the turn that delivers it consumes their queued input-token estimate and no
/// other, and so it can give them back to the composer if it never runs.
struct AgentQueuedInstruction: Equatable {
    /// One message as it was sent, so it can go back whole if no agent gets it.
    struct Message: Equatable {
        /// Its transcript row, which its queued input-token estimate is filed under.
        let optimisticUserItemID: UUID?
        /// What the user typed, before workflow wrapping or slash-skill expansion.
        let draftText: String
        let attachments: [AgentImageAttachment]
        let taggedFileAttachments: [AgentTaggedFileAttachment]
        /// Sent through `agent_run` rather than typed in the app. Its text never goes to the message
        /// box; its caller is told when it isn't delivered.
        let isFromAgentRun: Bool
        /// The conversation it was sent in. It goes back only while the tab still shows it.
        let binding: AgentPersistentSessionBindingIdentity?
        /// The workflow it was sent with, when it was typed in the app.
        let workflowSelection: AgentTabSession.SentWorkflowSelection?
        /// The attempt a Claude steer was meant for. Nil for any other message, which can wait
        /// longer than the attempt it was queued behind.
        var targetRunAttemptID: UUID?
    }

    /// The provider text the delivering turn sends, after workflow wrapping.
    let text: String
    /// The submission whose queued input-token estimate the delivering turn consumes; an entry
    /// standing for several submissions holds all of their estimates under this one. `nil` for an
    /// instruction that has no queued estimate.
    let submissionID: UUID?
    /// Every optimistic user item this entry stands for, in submission order.
    let constituentSubmissionIDs: [UUID]
    /// What the user typed for this entry, before workflow wrapping or slash-skill expansion; an
    /// entry standing for several submissions joins their drafts with newlines.
    let restorationDraftText: String
}
