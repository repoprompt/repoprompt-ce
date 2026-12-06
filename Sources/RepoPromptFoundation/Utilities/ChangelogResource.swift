import Foundation

package struct ChangelogVersion: Identifiable, Equatable, Sendable {
    package let id: String
    package let buildNumber: Int
    package let date: Date
    package let changes: String

    package init(id: String, buildNumber: Int, date: Date, changes: String) {
        self.id = id
        self.buildNumber = buildNumber
        self.date = date
        self.changes = changes
    }
}

package enum ChangelogResourceError: Error, Equatable, LocalizedError, Sendable {
    case unsupportedSchemaVersion(Int)
    case emptyEntries
    case emptyVersionID(index: Int)
    case nonPositiveBuildNumber(index: Int, buildNumber: Int)
    case invalidISO8601Date(index: Int, value: String)
    case invalidJSON(String)
    case unreadableFile(path: String, underlyingDescription: String)

    package var errorDescription: String? {
        switch self {
        case let .unsupportedSchemaVersion(version):
            "Unsupported changelog schema version: \(version)"
        case .emptyEntries:
            "Changelog resource must contain at least one entry"
        case let .emptyVersionID(index):
            "Changelog entry at index \(index) has an empty version id"
        case let .nonPositiveBuildNumber(index, buildNumber):
            "Changelog entry at index \(index) has non-positive buildNumber: \(buildNumber)"
        case let .invalidISO8601Date(index, value):
            "Changelog entry at index \(index) has invalid ISO-8601 date: \(value)"
        case let .invalidJSON(message):
            "Malformed changelog JSON: \(message)"
        case let .unreadableFile(path, underlyingDescription):
            "Failed to read changelog resource at \(path): \(underlyingDescription)"
        }
    }
}

package struct ChangelogCatalog: Equatable, Sendable {
    package let entries: [ChangelogVersion]

    package init(entries: [ChangelogVersion]) throws {
        guard !entries.isEmpty else {
            throw ChangelogResourceError.emptyEntries
        }
        self.entries = entries
    }

    private init(uncheckedEntries: [ChangelogVersion]) {
        entries = uncheckedEntries
    }

    package static func fallback(id: String, buildNumber: Int) -> ChangelogCatalog {
        let safeID = id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "0.0.0" : id
        let entry = ChangelogVersion(
            id: safeID,
            buildNumber: max(0, buildNumber),
            date: .distantPast,
            changes: ""
        )
        return ChangelogCatalog(uncheckedEntries: [entry])
    }

    package var current: ChangelogVersion {
        entries[0]
    }

    package var currentVersionString: String {
        current.buildNumber == 1 ? current.id : "\(current.id) (\(current.buildNumber))"
    }

    package var currentVersionStringLabel: String {
        "\(current.id)"
    }

    package func formattedChangelog(for version: ChangelogVersion) -> String {
        // Don't show build number for current version since it's in the title
        if version.buildNumber == current.buildNumber {
            "\n\(version.changes)"
        } else {
            """
            ---
            ## Version \(version.id)
            \(version.changes)
            """
        }
    }

    package var fullChangelog: String {
        entries.map { formattedChangelog(for: $0) }.joined(separator: "\n\n")
    }
}

package enum ChangelogResourceLoader {
    package static let resourceName = "changelog"
    package static let resourceExtension = "json"
    package static let supportedSchemaVersion = 1

    private struct RawDocument: Decodable {
        let schemaVersion: Int
        let entries: [RawEntry]
    }

    private struct RawEntry: Decodable {
        let id: String
        let buildNumber: Int
        let date: String
        let changes: String
    }

    package static func load(from url: URL) throws -> ChangelogCatalog {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            throw ChangelogResourceError.unreadableFile(
                path: url.path,
                underlyingDescription: error.localizedDescription
            )
        }
        return try decode(from: data)
    }

    package static func decode(from data: Data) throws -> ChangelogCatalog {
        let document: RawDocument
        do {
            document = try JSONDecoder().decode(RawDocument.self, from: data)
        } catch {
            throw ChangelogResourceError.invalidJSON(error.localizedDescription)
        }

        guard document.schemaVersion == supportedSchemaVersion else {
            throw ChangelogResourceError.unsupportedSchemaVersion(document.schemaVersion)
        }
        guard !document.entries.isEmpty else {
            throw ChangelogResourceError.emptyEntries
        }

        let formatter = ISO8601DateFormatter()
        var versions: [ChangelogVersion] = []
        versions.reserveCapacity(document.entries.count)

        for (index, raw) in document.entries.enumerated() {
            guard !raw.id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw ChangelogResourceError.emptyVersionID(index: index)
            }
            guard raw.buildNumber > 0 else {
                throw ChangelogResourceError.nonPositiveBuildNumber(index: index, buildNumber: raw.buildNumber)
            }
            // Round-trip the UTC timestamp to reject normalized dates and ignored suffixes.
            guard let date = formatter.date(from: raw.date),
                  formatter.string(from: date) == raw.date
            else {
                throw ChangelogResourceError.invalidISO8601Date(index: index, value: raw.date)
            }
            versions.append(
                ChangelogVersion(
                    id: raw.id,
                    buildNumber: raw.buildNumber,
                    date: date,
                    changes: raw.changes
                )
            )
        }

        return try ChangelogCatalog(entries: versions)
    }
}
