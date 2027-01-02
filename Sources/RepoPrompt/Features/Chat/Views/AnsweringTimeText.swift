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

/// The whole minutes since a run began, such as `4m`, from its first full minute on. It redraws once a minute and
/// nothing around it.
struct RunMinutesText: View {
    let since: Date

    var body: some View {
        TimelineView(.periodic(from: since, by: 60)) { timeline in
            let minutes = Self.minutes(since: since, now: timeline.date)
            if minutes > 0 {
                Text("\(minutes)m")
                    .monospacedDigit()
                    .accessibilityLabel(Self.spoken(minutes))
            }
        }
    }

    static func minutes(since start: Date, now: Date) -> Int {
        max(0, Int(now.timeIntervalSince(start)) / 60)
    }

    /// "Context Builder, 4 minutes", or only the work's name in the first minute.
    static func description(of signal: TabActivity.Signal, now: Date) -> String {
        let minutes = minutes(since: signal.since, now: now)
        return minutes == 0 ? signal.workName : "\(signal.workName), \(spoken(minutes))"
    }

    private static func spoken(_ minutes: Int) -> String {
        minutes == 1 ? "1 minute" : "\(minutes) minutes"
    }
}
