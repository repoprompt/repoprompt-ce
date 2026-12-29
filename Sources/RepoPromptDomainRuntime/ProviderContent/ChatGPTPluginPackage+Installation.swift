import Darwin
import Foundation

package extension ChatGPTPluginPackage {
    enum InstallationError: LocalizedError {
        case notInstalled
        case needsUpdate
        case conflictingSource
        case registrationFailed
        case verificationFailed
        case disabled

        package var errorDescription: String? {
            switch self {
            case .notInstalled:
                "No CE-managed installation was found. Choose Install Plugin to add it."
            case .needsUpdate:
                "This plugin is from an earlier build or location. Install the current version to update it."
            case .conflictingSource:
                "A marketplace with this name already points elsewhere. Check the source in ChatGPT’s plugin settings."
            case .registrationFailed:
                "The plugin manager could not register the local marketplace. Check your ChatGPT plugin settings."
            case .verificationFailed:
                "Could not verify the installed plugin. Check its version and source in ChatGPT before using it."
            case .disabled:
                "The plugin is installed but disabled. Enable it in ChatGPT’s plugin settings."
            }
        }
    }

    /// Use the host's own registration commands. Never parse or rewrite the user's
    /// config.toml here, and never remove a conflicting marketplace.
    func install(
        from source: URL, codexHome: URL, execute: @Sendable ([String]) async throws -> Data
    ) async throws {
        try Task.checkCancellation()
        try Self.ensureDirectory(codexHome)
        let registered = try await isRegistered(source: source, execute: execute)
        let cache = cacheDirectory(in: codexHome)
        guard cache.resolvingSymlinksInPath().path == cache.path else { throw Failure.unsafeDestination }
        if FileManager.default.fileExists(atPath: cache.path) { try verify(at: cache) }

        try Task.checkCancellation()
        try publish(at: source)
        if !registered {
            let registration = try await execute(["plugin", "marketplace", "add", source.path, "--json"])
            let response = try JSONDecoder().decode(Registration.self, from: registration)
            guard response.marketplaceName == marketplace, Self.matches(response.installedRoot, expected: source) else {
                throw InstallationError.registrationFailed
            }
        }

        try Task.checkCancellation()
        try verifySource(at: source)
        let added = try await execute(["plugin", "add", pluginID, "--json"])
        let receipt = try JSONDecoder().decode(Receipt.self, from: added)
        guard receipt.pluginId == pluginID, receipt.version == version, Self.matches(receipt.installedPath, expected: cache) else {
            throw InstallationError.verificationFailed
        }
        try await checkCopy(source: source, cache: cache, execute: execute)
    }

    /// Explicit check from Settings. A missing profile must stay missing. In
    /// particular, never run plugin add to discover or repair a disabled copy.
    func checkInstallation(
        from source: URL, codexHome: URL, execute: @Sendable ([String]) async throws -> Data
    ) async throws {
        try Task.checkCancellation()
        guard FileManager.default.fileExists(atPath: codexHome.path) else { throw InstallationError.notInstalled }
        guard codexHome.resolvingSymlinksInPath().path == codexHome.path,
              source.resolvingSymlinksInPath().path == source.path
        else { throw Failure.unsafeDestination }
        guard try await isRegistered(source: source, execute: execute) else { throw InstallationError.notInstalled }
        try await checkCopy(source: source, cache: cacheDirectory(in: codexHome), execute: execute)
    }

    /// The manager copies files with their original timestamps. The version
    /// directory itself is created locally when the plugin is installed.
    func installedCopyCreationDate(in codexHome: URL) throws -> Date? {
        let cache = cacheDirectory(in: codexHome)
        guard cache.resolvingSymlinksInPath().path == cache.path else { throw Failure.unsafeDestination }
        return try cache.resourceValues(forKeys: [.creationDateKey]).creationDate
    }

    private func cacheDirectory(in codexHome: URL) -> URL {
        codexHome.appendingPathComponent("plugins/cache/\(marketplace)/\(name)/\(version)")
    }

    /// The plugin manager returns realpath spelling, including /private for
    /// macOS's /tmp and /var aliases. Resolve only the CE-owned destination,
    /// never an arbitrary link supplied in a receipt. Publication and copy
    /// verification still reject symlinks within each tree.
    private static func matches(_ reported: String?, expected: URL) -> Bool {
        guard let reported else { return false }
        if reported == expected.path { return true }
        guard let resolved = realpath(expected.path, nil) else { return false }
        defer { free(resolved) }
        return reported == String(cString: resolved)
    }

    private func isRegistered(source: URL, execute: @Sendable ([String]) async throws -> Data) async throws -> Bool {
        let known = try await execute(["plugin", "marketplace", "list", "--json"])
        let matches = try JSONDecoder().decode(Sources.self, from: known).marketplaces.filter { $0.name == marketplace }
        guard !matches.isEmpty else { return false }
        guard matches.count == 1, Self.matches(matches.first?.root, expected: source) else { throw InstallationError.conflictingSource }
        return true
    }

    private func checkCopy(source: URL, cache: URL, execute: @Sendable ([String]) async throws -> Data) async throws {
        let listing = try await execute(["plugin", "list", "--marketplace", marketplace, "--json"])
        let installed = try JSONDecoder().decode(Listing.self, from: listing).installed.filter { $0.pluginId == pluginID }
        guard !installed.isEmpty else { throw InstallationError.notInstalled }
        guard installed.count == 1, let item = installed.first, item.installed else { throw InstallationError.verificationFailed }
        guard item.version == version else { throw InstallationError.needsUpdate }
        guard item.source.source == "local", Self.matches(item.source.path, expected: source.appendingPathComponent(directory)),
              cache.resolvingSymlinksInPath().path == cache.path
        else { throw InstallationError.verificationFailed }
        try verifySource(at: source)
        try verify(at: cache)
        guard item.enabled else { throw InstallationError.disabled }
    }

    private struct Sources: Decodable {
        struct Entry: Decodable {
            let name: String
            let root: String?
        }

        let marketplaces: [Entry]
    }

    private struct Registration: Decodable {
        let marketplaceName: String
        let installedRoot: String
    }

    private struct Receipt: Decodable {
        let pluginId: String
        let version: String
        let installedPath: String
    }

    private struct Listing: Decodable {
        struct Entry: Decodable {
            struct Source: Decodable {
                let source: String
                let path: String?
            }

            let pluginId: String
            let version: String
            let installed: Bool
            let enabled: Bool
            let source: Source
        }

        let installed: [Entry]
    }
}
