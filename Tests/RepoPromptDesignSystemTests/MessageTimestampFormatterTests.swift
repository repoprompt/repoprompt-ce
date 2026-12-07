import Foundation
import RepoPromptDesignSystem
import XCTest

final class MessageTimestampFormatterTests: XCTestCase {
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
