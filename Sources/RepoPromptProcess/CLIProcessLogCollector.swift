import Foundation
import os

package enum CLIProcessLogCollectorError: Error {
    case noEntries
    case downloadsDirectoryUnavailable
}

package final class CLIProcessLogCollector: Sendable {
    package init() {}
    private struct Entry {
        let timestamp: Date
        let message: String
    }

    private static func makeTimestampFormatter() -> ISO8601DateFormatter {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }

    private static func makeFilenameFormatter() -> DateFormatter {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        return formatter
    }

    private let entries = OSAllocatedUnfairLock(initialState: [Entry]())

    package var isEmpty: Bool {
        entries.withLock { $0.isEmpty }
    }

    func reset() {
        entries.withLock { $0.removeAll() }
    }

    package func append(_ message: String) {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let entry = Entry(timestamp: Date(), message: trimmed)
        entries.withLock { $0.append(entry) }
    }

    func appendSection(title: String, content: String) {
        let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let block = "\(title)\n```\n\(trimmed)\n```"
        append(block)
    }

    func appendDataSection(title: String, data: Data) {
        guard !data.isEmpty else { return }
        if let string = String(data: data, encoding: .utf8), !string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            appendSection(title: title, content: string)
        } else {
            let base64 = data.base64EncodedString()
            appendSection(title: title, content: "(binary data, \(data.count) bytes)\nBase64: \(base64)")
        }
    }

    func makeMarkdown(title: String) throws -> String {
        let snapshot = entries.withLock { $0 }
        guard !snapshot.isEmpty else { throw CLIProcessLogCollectorError.noEntries }
        let timestampFormatter = Self.makeTimestampFormatter()
        var output = "# \(title)\n\n"
        for entry in snapshot {
            let timestamp = timestampFormatter.string(from: entry.timestamp)
            output.append("## \(timestamp)\n\n\(entry.message)\n\n")
        }
        return output
    }

    package func writeMarkdownToDownloads(baseFilename: String, title: String, timestamp: Date = Date()) throws -> URL {
        let markdown = try makeMarkdown(title: title)
        guard let downloads = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first else {
            throw CLIProcessLogCollectorError.downloadsDirectoryUnavailable
        }
        let filename = "\(baseFilename)-\(Self.makeFilenameFormatter().string(from: timestamp)).md"
        let fileURL = downloads.appendingPathComponent(filename)
        try markdown.write(to: fileURL, atomically: true, encoding: .utf8)
        return fileURL
    }
}
