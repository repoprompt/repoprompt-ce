import Foundation
import Observation
import RepoPromptDesignSystem
import XCTest

final class MessageTimestampFormatterTests: XCTestCase {
    @MainActor
    func testDayChangeInvalidatesTheObservedClockBeforeTheNextTimer() async {
        let center = NotificationCenter()
        let future = Date().addingTimeInterval(3 * 86400)
        let clock = MessageTimestampBoundaryClock(now: future, notificationCenter: center)
        let changed = expectation(description: "Clock responded to a calendar day change")
        withObservationTracking {
            _ = clock.now
        } onChange: {
            changed.fulfill()
        }
        center.post(name: .NSCalendarDayChanged, object: nil)
        await fulfillment(of: [changed], timeout: 5)
        XCTAssertLessThan(clock.now, future)
    }

    func testIncludeDateContextDistinguishesEarlierDeliveryFromSameDay() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "UTC"))
        let locale = Locale(identifier: "en_US_POSIX")
        let delivered = Date(timeIntervalSince1970: 1_790_000_000)

        let sameDay = MessageTimestampFormatter.string(
            from: delivered,
            includeDateContext: true,
            now: delivered.addingTimeInterval(60),
            calendar: calendar,
            locale: locale
        )
        let earlier = MessageTimestampFormatter.string(
            from: delivered,
            includeDateContext: true,
            now: delivered.addingTimeInterval(60 * 60 * 24 * 40),
            calendar: calendar,
            locale: locale
        )
        XCTAssertNotEqual(sameDay, earlier, "an older delivery must carry its date")
    }
}
