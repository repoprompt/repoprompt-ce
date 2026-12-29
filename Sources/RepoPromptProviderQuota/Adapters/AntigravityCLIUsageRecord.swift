import Foundation

/// Display-only quota group for Antigravity CLI usage readings.
///
/// Only groups with unambiguous model-ID mapping are represented here. Argon models are
/// intentionally excluded because user reports indicate they can drain standard Gemini quota
/// rather than their own WTU weekly bucket; unmapped models fall back to a neutral entry point.
package enum AntigravityUsageGroup: Hashable, CaseIterable {
    case gemini
    case thirdParty

    package var bucketID: ProviderQuotaBucketID {
        switch self {
        case .gemini: ProviderQuotaBucketID(rawValue: "agy.group.gemini", isSynthesized: true)
        case .thirdParty: ProviderQuotaBucketID(rawValue: "agy.group.3p", isSynthesized: true)
        }
    }

    package var displayName: String {
        switch self {
        case .gemini: "Gemini"
        case .thirdParty: "Third-party models"
        }
    }

    package init?(modelRaw: String) {
        let normalized = modelRaw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalized.isEmpty, !normalized.contains("argon") else { return nil }
        if normalized.hasPrefix("gemini-") {
            self = .gemini
        } else if normalized.hasPrefix("claude-") || normalized.hasPrefix("gpt-") {
            self = .thirdParty
        } else {
            return nil
        }
    }
}

/// Projects only recognized account limits from `agy usage --json`. The command
/// does not identify the account. Never retain its free-form response or session fields.
package enum AntigravityCLIUsageRecord {
    package static let maximumBytes = 65536

    private struct Payload: Decodable {
        let status: String
        let command: Command

        struct Command: Decodable {
            let name: String
            let data: Usage
        }

        struct Usage: Decodable {
            let groups: [Group]
        }

        struct Group: Decodable {
            let buckets: [Bucket]

            private enum CodingKeys: String, CodingKey { case buckets }

            init(from decoder: Decoder) throws {
                let fields = try? decoder.container(keyedBy: CodingKeys.self)
                buckets = (try? fields?.decode([Bucket].self, forKey: .buckets)) ?? []
            }
        }
    }

    private struct Bucket: Decodable {
        let id: String?
        let window: String?
        let fraction: Double?
        let reset: String?
        let disabled: Bool

        enum CodingKeys: String, CodingKey {
            case id, window, disabled
            case fraction = "remaining_fraction"
            case reset = "reset_time"
        }

        /// One malformed or newly introduced bucket must not hide other groups.
        init(from decoder: Decoder) throws {
            let fields = try? decoder.container(keyedBy: CodingKeys.self)
            id = try? fields?.decode(String.self, forKey: .id)
            window = try? fields?.decode(String.self, forKey: .window)
            fraction = try? fields?.decode(Double.self, forKey: .fraction)
            reset = try? fields?.decode(String.self, forKey: .reset)
            if let fields, fields.contains(.disabled) {
                disabled = (try? fields.decode(Bool.self, forKey: .disabled)) ?? true
            } else {
                disabled = false
            }
        }
    }

    /// Native IDs define both the group and the order, independent of localized labels.
    private static let groups: [(bucketID: ProviderQuotaBucketID, label: String, ids: [String])] = [
        (AntigravityUsageGroup.gemini.bucketID, AntigravityUsageGroup.gemini.displayName, ["gemini-5h", "gemini-weekly"]),
        (AntigravityUsageGroup.thirdParty.bucketID, AntigravityUsageGroup.thirdParty.displayName, ["3p-5h", "3p-weekly"]),
        (ProviderQuotaBucketID(rawValue: "agy.group.gemini-argon-wtu", isSynthesized: true), "Gemini Argon (WTU)", ["gemini-argon-wtu-weekly"])
    ]

    /// agy prints help on either stream. Ignore examples, wrapped descriptions
    /// and unrelated diagnostics, even if their first word is "usage".
    package static func advertisesUsage(in help: Data) -> Bool {
        let lines = String(decoding: help, as: UTF8.self).split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        guard let header = lines.firstIndex(of: "Available subcommands:") else { return false }
        return lines.dropFirst(header + 1).prefix { $0.hasPrefix("  ") }.contains {
            $0.hasPrefix("  usage  ") || $0.hasPrefix("  usage\t")
        }
    }

    package static func snapshot(from data: Data, at now: Date = Date()) -> ProviderQuotaSnapshot? {
        guard data.count <= maximumBytes,
              let payload = try? JSONDecoder().decode(Payload.self, from: data),
              payload.status == "SUCCESS", payload.command.name == "usage" else { return nil }
        let reported = payload.command.data.groups.flatMap(\.buckets)
        let iso = ISO8601DateFormatter()
        let fractionalISO = ISO8601DateFormatter()
        fractionalISO.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let buckets: [ProviderQuotaBucket] = groups.compactMap { group in
            let bucketID = group.bucketID
            let windows = group.ids.compactMap { id -> ProviderQuotaWindow? in
                let matches = reported.filter { $0.id == id }
                let fiveHour = id.hasSuffix("-5h")
                guard matches.count == 1, let reading = matches.first, !reading.disabled,
                      reading.window == (fiveHour ? "5h" : "weekly") else { return nil }
                let fraction = reading.fraction.flatMap { (0 ... 1).contains($0) ? $0 : nil }
                let reset = reading.reset.flatMap { fractionalISO.date(from: $0) ?? iso.date(from: $0) }
                // An untouched window may have a Unix epoch sentinel.
                let resetsAt = reset.flatMap { $0.timeIntervalSince1970 > 0 ? $0 : nil }
                guard fraction != nil || resetsAt != nil else { return nil }
                return ProviderQuotaWindow(
                    key: ProviderQuotaWindowKey(bucketID: bucketID, nativeRole: id),
                    percent: fraction.map { ProviderQuotaPercent(rawValue: $0 * 100, sense: .remaining, declaredUpperBound: 100) },
                    windowDuration: fiveHour ? 5 * 3600 : 7 * 24 * 3600,
                    resetsAt: resetsAt,
                    observedAt: now
                )
            }
            guard !windows.isEmpty else { return nil }
            return ProviderQuotaBucket(
                bucketID: bucketID,
                displayLabel: group.label,
                nativeModelAlias: nil,
                scope: .unattributed,
                reachedType: nil,
                isReached: nil,
                planType: nil,
                credits: nil,
                spendControl: nil,
                windows: windows
            )
        }
        guard !buckets.isEmpty else { return nil }
        return ProviderQuotaSnapshot(
            accountKey: ProviderAccountKey(lineage: .provider(id: .antigravity), opaqueAccountID: nil),
            buckets: buckets,
            facets: .empty,
            source: .providerRead(.antigravity),
            coverage: .reportedBucketsOnly,
            observedAt: now
        )
    }
}
