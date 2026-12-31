import Foundation
import os

// SEARCH-HELPER: quota presentation, usage remaining text, reset time, stale wording
//
// Pure projection from the quota domain to small, immutable, `Equatable` view state.
//
// Presentation rules (deliberate, and each one exists to prevent a specific misreading):
//  - Never show a bare number without provenance; anything not fresh states its age.
//  - `unknown` never renders a bar. Absence of data must not look like a full tank.
//  - Always label whether a percentage is *used* or *remaining*; never silently invert.
//  - A bar may clamp, but the printed number never does.
//  - Buckets render in provider order, each with its own windows, never collapsed.
//  - Aggregate-only coverage is labelled as such and never implies a per-model figure.

/// One rendered window row.
package struct ProviderQuotaWindowRow: Equatable, Identifiable {
    package let id: String
    /// Provider label when supplied, otherwise derived from the provider's own window
    /// duration. Never invented.
    package let title: String
    /// The figure with its sense stated, e.g. "62% used" or "38% remaining".
    package let valueText: String
    /// Reset or staleness detail.
    package let detailText: String?
    /// Clamped fraction for the bar, or `nil` when there is nothing to draw.
    package let barFraction: Double?
    package let isReached: Bool
}

/// One rendered bucket section.
package struct ProviderQuotaBucketSection: Equatable, Identifiable {
    package let id: String
    package let title: String
    /// Bucket-level status when the provider declared the bucket reached without naming
    /// which window. Reported alongside the real per-window figures, never instead of them.
    package let statusText: String?
    package let rows: [ProviderQuotaWindowRow]
}

/// Compact, immutable state for the settings surface.
package enum ProviderQuotaViewState: Equatable {
    /// Feature is off; the surface renders nothing at all.
    case hidden
    /// Enabled but never observed.
    case idle(message: String)
    case loading
    case unavailable(message: String)
    case loaded(
        sections: [ProviderQuotaBucketSection],
        footnote: String?,
        accountNotice: String?
    )
}

package enum ProviderQuotaPresenter {
    static let notReportedMessage = "Usage remaining: not reported yet"
    static let unsupportedMessage = "Usage remaining: not available for this provider"

    package static func viewState(for status: ProviderQuotaStatus, now: Date) -> ProviderQuotaViewState {
        switch status {
        case .disabled:
            .hidden
        case .idle:
            .idle(message: notReportedMessage)
        case .loading:
            .loading
        case let .unavailable(reason):
            .unavailable(message: reason)
        case let .failed(reason, previous):
            if let previous, case let .loaded(sections, footnote, notice) = loadedState(snapshot: previous, now: now) {
                .loaded(sections: sections, footnote: [reason, footnote].compactMap(\.self).joined(separator: " "), accountNotice: notice)
            } else {
                .unavailable(message: reason)
            }
        case let .loaded(snapshot):
            loadedState(snapshot: snapshot, now: now)
        }
    }

    private static func loadedState(snapshot: ProviderQuotaSnapshot, now: Date) -> ProviderQuotaViewState {
        let sections = snapshot.buckets.map { bucket in
            section(for: bucket, coverage: snapshot.coverage, now: now)
        }
        guard !sections.isEmpty else {
            return .idle(message: notReportedMessage)
        }

        var footnote: String?
        switch snapshot.availability(now: now) {
        case let .stale(observedAt, reason):
            let age = relativeAge(from: observedAt, to: now)
            footnote = switch reason {
            case .resetElapsed:
                "Last seen \(age) — a limit has since reset, so this may be out of date"
            case .observationAged:
                "Last seen \(age) — may be out of date"
            }
        case let .unsupported(reason):
            footnote = reason
        case .fresh, .unknown:
            footnote = nil
        }

        if snapshot.coverage == .reportedBucketsOnly {
            let provenance = snapshot.accountKey.isIdentified
                ? "Only reported limits are shown; unreported limits are unknown."
                : "Observed in the latest reporting run; account identity and unreported limits are unknown."
            footnote = footnote.map { provenance + " " + $0 } ?? provenance
        }

        // An explicit provider capability flag is authoritative on its own and is reported
        // independently of any percentage.
        let accountNotice: String? = if snapshot.facets.ordinaryUsageAllowed == false {
            "Standard usage unavailable on this account right now"
        } else {
            nil
        }

        return .loaded(sections: sections, footnote: footnote, accountNotice: accountNotice)
    }

    private static func section(
        for bucket: ProviderQuotaBucket,
        coverage: ProviderQuotaCoverage,
        now: Date
    ) -> ProviderQuotaBucketSection {
        var rows = bucket.windows.map { window in
            row(for: window, bucket: bucket, now: now)
        }
        if let spendControl = bucket.spendControl {
            rows.append(spendControlRow(spendControl, bucketID: bucket.bucketID, now: now))
        }
        // Surface a reached bucket conservatively: if the provider named a window, that row
        // already says so; otherwise the bucket says so and every window keeps its figure.
        let hasWindowLevelReached = rows.contains { $0.isReached }
        let statusText: String? = (bucket.isReached == true && !hasWindowLevelReached)
            ? "Limit reached"
            : nil

        return ProviderQuotaBucketSection(
            id: bucket.bucketID.rawValue,
            title: bucketTitle(for: bucket, coverage: coverage),
            statusText: statusText,
            rows: rows
        )
    }

    package static func bucketTitle(for bucket: ProviderQuotaBucket, coverage: ProviderQuotaCoverage) -> String {
        if let label = bucket.displayLabel, !label.isEmpty {
            return label
        }
        switch bucket.scope {
        case let .nativeModelAlias(alias):
            return alias
        case let .quotaGroup(group):
            return group
        case .accountWide:
            // Only claim "all models" when the snapshot genuinely cannot resolve families.
            return coverage == .accountWideAggregateOnly ? "Plan usage (all models)" : "Plan usage"
        case .unattributed:
            return "Plan usage"
        }
    }

    /// The window role a provider's reached-type names, when its own vocabulary identifies
    /// one.
    ///
    /// None of the Codex `RateLimitReachedType` values (`rate_limit_reached`,
    /// `workspace_*_credits_depleted`, `workspace_*_usage_limit_reached`) name a window, so
    /// this returns `nil` for them and callers fall back to bucket-level reporting. Marking
    /// every window of a reached bucket would destroy the real per-window figures, and
    /// inferring the role from a percentage would contradict the rule that an explicit
    /// reached flag is independent of any percentage.
    package static func reachedWindowRole(forReachedType reachedType: String?, windows: [ProviderQuotaWindow]) -> String? {
        guard let reachedType, windows.contains(where: { $0.nativeRole == reachedType }) else { return nil }
        return reachedType
    }

    /// Bars always depict the *used* fraction, so a remaining-sense figure can never render
    /// as the mirror image of a used-sense one. Returns `nil` when the provider declared no
    /// bound to derive from, because a bar would otherwise imply a scale it never stated.
    package static func usedFraction(for percent: ProviderQuotaPercent) -> Double? {
        guard let used = percent.usedPercentIfDerivable else { return nil }
        let bound = percent.declaredUpperBound ?? 100
        return min(max(used, 0), bound) / max(bound, 1)
    }

    private static func row(
        for window: ProviderQuotaWindow,
        bucket: ProviderQuotaBucket,
        now: Date
    ) -> ProviderQuotaWindowRow {
        // Only the window the provider actually named is marked reached; the rest keep their
        // real figures and the bucket reports its own status separately.
        let isReached = window.isReached ?? (
            bucket.isReached == true
                && reachedWindowRole(forReachedType: bucket.reachedType, windows: bucket.windows) == window.nativeRole
        )
        let availability = ProviderQuotaSnapshot.availability(for: window, now: now)

        var details: [String] = []
        if let resetsAt = window.resetsAt {
            let hasReset = resetsAt <= now
            details.append(hasReset ? "Window reset \(relativeAge(from: resetsAt, to: now))" : "Resets \(resetText(resetsAt, now: now))")
        }
        if case let .stale(observedAt, reason) = availability, reason == .observationAged {
            details.append("last seen \(relativeAge(from: observedAt, to: now))")
        }

        guard let percent = window.percent else {
            return ProviderQuotaWindowRow(
                id: rowID(window.key),
                title: windowTitle(for: window),
                valueText: isReached ? "Limit reached — percentage not reported" : notReportedMessage,
                detailText: details.isEmpty ? nil : details.joined(separator: " · "),
                // No bar for an unknown value.
                barFraction: nil,
                isReached: isReached
            )
        }

        return ProviderQuotaWindowRow(
            id: rowID(window.key),
            title: windowTitle(for: window),
            valueText: isReached ? "Limit reached" : percentText(percent),
            detailText: details.isEmpty ? nil : details.joined(separator: " · "),
            barFraction: usedFraction(for: percent),
            isReached: isReached
        )
    }

    private static func spendControlRow(
        _ spendControl: ProviderQuotaSpendControl,
        bucketID: ProviderQuotaBucketID,
        now: Date
    ) -> ProviderQuotaWindowRow {
        var details: [String] = []
        let availability = ProviderQuotaSnapshot.availability(for: spendControl, now: now)
        if let resetsAt = spendControl.resetsAt {
            let hasReset = resetsAt <= now
            details.append(hasReset ? "Spend limit reset \(relativeAge(from: resetsAt, to: now))" : "Resets \(resetText(resetsAt, now: now))")
        }
        if case let .stale(observedAt, reason) = availability, reason == .observationAged {
            details.append("last seen \(relativeAge(from: observedAt, to: now))")
        }
        return ProviderQuotaWindowRow(
            id: "\(bucketID.rawValue)#spendControl",
            title: "Spend limit",
            valueText: spendControl.isReached == true ? "Limit reached" : percentText(spendControl.percent),
            detailText: details.isEmpty ? nil : details.joined(separator: " · "),
            // Codex reports spend control as REMAINING; the bar still shows used.
            barFraction: usedFraction(for: spendControl.percent),
            isReached: spendControl.isReached == true
        )
    }

    private static func rowID(_ key: ProviderQuotaWindowKey) -> String {
        "\(key.bucketID.rawValue)#\(key.nativeRole)"
    }

    /// The printed figure always states its sense and is never clamped, even above the
    /// provider's declared bound.
    package static func percentText(_ percent: ProviderQuotaPercent) -> String {
        let value = formattedNumber(percent.rawValue)
        return switch percent.sense {
        case .used: "\(value)% used"
        case .remaining: "\(value)% remaining"
        }
    }

    /// Window titles come from the provider's own declared duration, or fall back to the
    /// provider's own role name. Nothing is invented.
    package static func windowTitle(for window: ProviderQuotaWindow) -> String {
        guard let duration = window.windowDuration, duration > 0 else {
            return window.nativeRole.prefix(1).uppercased() + window.nativeRole.dropFirst()
        }
        let minutes = Int((duration / 60).rounded())
        if minutes % (60 * 24) == 0 {
            let days = minutes / (60 * 24)
            return days == 7 ? "Weekly limit" : "\(days)-day limit"
        }
        if minutes % 60 == 0 {
            return "\(minutes / 60)-hour limit"
        }
        return "\(minutes)-minute limit"
    }

    private static func formattedNumber(_ value: Double) -> String {
        let rounded = (value * 10).rounded() / 10
        if rounded == rounded.rounded() {
            return String(Int(rounded))
        }
        return String(format: "%.1f", rounded)
    }

    private struct ResetDateFormatterCache {
        let locale = Locale.current
        let calendar = Calendar.current
        let sameDay: DateFormatter
        let multiDay: DateFormatter

        init() {
            let sameDay = DateFormatter()
            sameDay.dateFormat = "HH:mm"
            self.sameDay = sameDay

            let multiDay = DateFormatter()
            multiDay.dateFormat = "MMM d 'at' HH:mm"
            self.multiDay = multiDay
        }
    }

    private static let resetFormatters = OSAllocatedUnfairLock(initialState: ResetDateFormatterCache())

    package static func resetText(_ resetsAt: Date, now: Date) -> String {
        let calendar = Calendar.current
        let isSameDay = calendar.isDate(resetsAt, inSameDayAs: now)
        let currentLocale = Locale.current
        return resetFormatters.withLock { cache in
            // Calendar includes the time zone. Recreate both with the same system
            // defaults as a fresh DateFormatter when user preferences change.
            if cache.locale != currentLocale || cache.calendar != calendar {
                cache = ResetDateFormatterCache()
            }
            let formatter = isSameDay ? cache.sameDay : cache.multiDay
            return formatter.string(from: resetsAt)
        }
    }

    package static func relativeAge(from: Date, to: Date) -> String {
        let seconds = max(to.timeIntervalSince(from), 0)
        if seconds < 90 { return "just now" }
        let minutes = Int((seconds / 60).rounded())
        if minutes < 60 { return "\(minutes) minutes ago" }
        let hours = Int((seconds / 3600).rounded())
        if hours < 24 { return hours == 1 ? "1 hour ago" : "\(hours) hours ago" }
        let days = Int((seconds / 86400).rounded())
        return days == 1 ? "1 day ago" : "\(days) days ago"
    }
}
