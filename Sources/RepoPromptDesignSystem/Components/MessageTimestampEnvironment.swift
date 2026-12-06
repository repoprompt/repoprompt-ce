import Foundation
import RepoPromptSettingsCore
import SwiftUI

package extension EnvironmentValues {
    @Entry var showDatesInMessageTimestamps: Bool = false
    @Entry var messageTimestampNow: Date = .now
}

@MainActor
package final class MessageTimestampBoundaryClock: ObservableObject {
    package static let shared = MessageTimestampBoundaryClock()

    @Published package private(set) var now: Date

    private let notificationCenter: NotificationCenter
    private var notificationTokens: [NSObjectProtocol] = []
    private var timer: Timer?

    package init(now: Date = .now, notificationCenter: NotificationCenter = .default) {
        self.now = now
        self.notificationCenter = notificationCenter
        notificationTokens = [
            Notification.Name.NSCalendarDayChanged,
            Notification.Name.NSSystemClockDidChange,
            Notification.Name.NSSystemTimeZoneDidChange,
            NSLocale.currentLocaleDidChangeNotification
        ].map { name in
            notificationCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.refresh()
                }
            }
        }
        scheduleNextBoundary()
    }

    deinit {
        timer?.invalidate()
        for token in notificationTokens {
            notificationCenter.removeObserver(token)
        }
    }

    package static func nextRefreshDate(after date: Date, calendar: Calendar) -> Date {
        let startOfDay = calendar.startOfDay(for: date)
        return calendar.date(byAdding: .day, value: 1, to: startOfDay)
            ?? date.addingTimeInterval(60 * 60)
    }

    private func refresh() {
        now = .now
        scheduleNextBoundary()
    }

    private func scheduleNextBoundary() {
        timer?.invalidate()
        let timer = Timer(
            fire: Self.nextRefreshDate(after: now, calendar: .autoupdatingCurrent),
            interval: 0,
            repeats: false
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refresh()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }
}

private struct MessageTimestampEnvironmentModifier: ViewModifier {
    @ObservedObject private var clock = MessageTimestampBoundaryClock.shared
    @ObservedObject private var globalSettings = GlobalSettingsStore.shared
    @Environment(\.calendar) private var calendar
    @Environment(\.locale) private var locale

    func body(content: Content) -> some View {
        content
            .environment(\.showDatesInMessageTimestamps, globalSettings.showDatesInMessageTimestamps())
            .environment(\.messageTimestampNow, clock.now)
            .environment(\.calendar, calendar)
            .environment(\.locale, locale)
    }
}

package extension View {
    func messageTimestampEnvironment() -> some View {
        modifier(MessageTimestampEnvironmentModifier())
    }
}

package struct MessageTimestampText: View {
    package let date: Date

    package init(date: Date) {
        self.date = date
    }

    @Environment(\.showDatesInMessageTimestamps) private var showDatesInMessageTimestamps
    @Environment(\.messageTimestampNow) private var messageTimestampNow
    @Environment(\.calendar) private var calendar
    @Environment(\.locale) private var locale

    package var body: some View {
        Text(MessageTimestampFormatter.string(
            from: date,
            includeDateContext: showDatesInMessageTimestamps,
            now: messageTimestampNow,
            calendar: calendar,
            locale: locale
        ))
    }
}
