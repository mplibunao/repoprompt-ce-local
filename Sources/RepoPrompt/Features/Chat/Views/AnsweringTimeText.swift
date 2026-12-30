import SwiftUI

/// The time since a request began, such as `4:12`, updated every second while its Oracle answers.
struct AnsweringTimeText: View {
    var label: String?
    let since: Date

    var body: some View {
        TimelineView(.periodic(from: since, by: 1)) { timeline in
            Text(Self.text(label: label, since: since, now: timeline.date))
                .monospacedDigit()
        }
    }

    static func text(label: String? = nil, since start: Date, now: Date) -> String {
        let seconds = max(0, Int(now.timeIntervalSince(start)))
        let time = String(format: "%d:%02d", seconds / 60, seconds % 60)
        return label.map { "\($0) · \(time)" } ?? time
    }
}
