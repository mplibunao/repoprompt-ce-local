import Foundation

/// Follow-up work queued for the next turn boundary. The turn that delivers it sends one provider
/// text with every image and tagged file of the messages it stands for.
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
    /// The messages it stands for, in the order they were sent.
    let messages: [Message]

    /// The submission whose queued input-token estimate the delivering turn consumes; an entry
    /// standing for several messages holds all of their estimates under this one.
    var submissionID: UUID? {
        messages.compactMap(\.optimisticUserItemID).first
    }

    var attachments: [AgentImageAttachment] {
        messages.flatMap(\.attachments)
    }

    var taggedFileAttachments: [AgentTaggedFileAttachment] {
        messages.flatMap(\.taggedFileAttachments)
    }
}
