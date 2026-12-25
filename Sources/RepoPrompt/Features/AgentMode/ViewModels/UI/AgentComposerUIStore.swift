import Combine
import Foundation

@MainActor
final class AgentComposerUIStore: ObservableObject {
    @Published private(set) var props: AgentComposerProps
    @Published private(set) var revision: UInt64 = 0
    /// Notices for the composer of one chat. They are events and not part of `props`, so a chat that
    /// isn't on screen misses its notice instead of showing it once it no longer applies, and a
    /// notice for a background chat doesn't rebuild the visible composer.
    let notices = PassthroughSubject<AgentComposerNotice, Never>()

    init(props: AgentComposerProps = .empty) {
        self.props = props
    }

    func update(_ nextProps: AgentComposerProps) {
        guard props != nextProps else {
            #if DEBUG
                AgentModePerfDiagnostics.recordStoreUpdate("composer", published: false)
            #endif
            return
        }
        props = nextProps
        revision &+= 1
        #if DEBUG
            AgentModePerfDiagnostics.recordStoreUpdate("composer", published: true, details: ["revision": String(revision)])
        #endif
    }
}
