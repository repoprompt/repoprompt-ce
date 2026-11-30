import Darwin
import Foundation
import RepoPromptFileSystem
import RepoPromptSettingsCore
import RepoPromptVCS

/// Shared defaults and legacy key handling for app-wide ignore preferences.
///
/// Kept outside `IgnoreRulesManager` so JSON-backed settings, legacy mirrors,
/// and runtime ignore-rule loading agree on the canonical defaults/version.
extension IgnoreSettingsDefaults {
    static func resolvedGlobalIgnoreDefaults(defaults: UserDefaults = .standard) -> String {
        let storedObject = defaults.object(forKey: globalIgnoreDefaultsKey)
        let stored = defaults.string(forKey: globalIgnoreDefaultsKey)
        let storedVersion = defaults.object(forKey: globalIgnoreDefaultsVersionKey) as? Int ?? 0

        guard storedObject != nil, let stored else {
            defaults.set(canonicalGlobalIgnoreDefaults, forKey: globalIgnoreDefaultsKey)
            defaults.set(currentGlobalIgnoreDefaultsVersion, forKey: globalIgnoreDefaultsVersionKey)
            return canonicalGlobalIgnoreDefaults
        }

        guard storedVersion < currentGlobalIgnoreDefaultsVersion else {
            return stored
        }

        guard !stored.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            defaults.set(canonicalGlobalIgnoreDefaults, forKey: globalIgnoreDefaultsKey)
            defaults.set(currentGlobalIgnoreDefaultsVersion, forKey: globalIgnoreDefaultsVersionKey)
            return canonicalGlobalIgnoreDefaults
        }

        let have = normalizedPatterns(stored)
        let required = normalizedPatterns(canonicalGlobalIgnoreDefaults)
        let missing = required.subtracting(have)

        guard !missing.isEmpty else {
            defaults.set(currentGlobalIgnoreDefaultsVersion, forKey: globalIgnoreDefaultsVersionKey)
            return stored
        }

        let upgraded = stored.trimmingCharacters(in: .whitespacesAndNewlines)
            + "\n\n# (Auto-upgraded to v\(currentGlobalIgnoreDefaultsVersion))\n"
            + missing.sorted().joined(separator: "\n")
            + "\n"
        defaults.set(upgraded, forKey: globalIgnoreDefaultsKey)
        defaults.set(currentGlobalIgnoreDefaultsVersion, forKey: globalIgnoreDefaultsVersionKey)
        return upgraded
    }

    private static func normalizedPatterns(_ text: String) -> Set<String> {
        Set(
            text
                .components(separatedBy: .newlines)
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty && !$0.hasPrefix("#") }
        )
    }
}

extension IgnoreRulePolicy {
    static func resolvingLoadedRoot(_ rawRoot: URL) throws -> IgnoreRulePolicy {
        let loadedRoot = rawRoot.resolvingSymlinksInPath().standardizedFileURL
        try validateLoadedRootDirectory(at: loadedRoot)

        var candidate = loadedRoot
        while true {
            let dotGit = candidate.appendingPathComponent(".git")
            var dotGitStatus = stat()
            if lstat(dotGit.path, &dotGitStatus) == 0 {
                let kind = dotGitStatus.st_mode & S_IFMT
                guard kind == S_IFDIR || kind == S_IFREG,
                      let layout = GitRepositoryLayoutResolver.resolve(atWorkTreeRoot: candidate),
                      validatedContainingGitLayout(layout)
                else { throw IgnoreRulePolicyResolutionError.ambiguousGitTopology }
                let repositoryRoot = layout.workTreeRoot.resolvingSymlinksInPath().standardizedFileURL
                guard repositoryRoot == candidate,
                      loadedRoot.path == repositoryRoot.path
                      || loadedRoot.path.hasPrefix(repositoryRoot.path + "/")
                else { throw IgnoreRulePolicyResolutionError.ambiguousGitTopology }
                let relativePath = loadedRoot.path == repositoryRoot.path
                    ? ""
                    : String(loadedRoot.path.dropFirst(repositoryRoot.path.count + 1))
                let prefix = try GitRepositoryRelativeRootPrefix(relativePath)
                guard prefix.value.split(separator: "/").first != ".git" else {
                    throw IgnoreRulePolicyResolutionError.ambiguousGitTopology
                }
                return .gitRoot(repositoryRelativeRootPrefix: prefix)
            }
            let code = errno
            if candidate == loadedRoot, code == EACCES || code == EPERM {
                throw IgnoreRulePolicyResolutionError.unreadableRootDirectory(loadedRoot.path, posixCode: code)
            }
            guard code == ENOENT else { throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO) }
            guard candidate.path != "/" else { break }
            let parent = candidate.deletingLastPathComponent()
            guard parent.path != candidate.path else { break }
            candidate = parent
        }
        return .nonGitRoot
    }

    private static func validateLoadedRootDirectory(at loadedRoot: URL) throws {
        let path = loadedRoot.path
        var loadedStatus = stat()
        guard lstat(path, &loadedStatus) == 0 else {
            let code = errno
            throw rootAvailabilityError(for: path, posixCode: code)
        }

        var fileType = loadedStatus.st_mode & S_IFMT
        if fileType == S_IFLNK {
            // `resolvingSymlinksInPath()` leaves unresolved symlinks (broken targets, loops,
            // or inaccessible targets) as `S_IFLNK`; `stat` classifies why resolution failed.
            guard stat(path, &loadedStatus) == 0 else {
                let code = errno
                throw rootAvailabilityError(for: path, posixCode: code)
            }
            fileType = loadedStatus.st_mode & S_IFMT
        }

        guard fileType == S_IFDIR else {
            throw IgnoreRulePolicyResolutionError.notADirectory(path)
        }

        if faccessat(AT_FDCWD, path, R_OK | X_OK, AT_EACCESS) != 0 {
            let code = errno
            throw rootAvailabilityError(for: path, posixCode: code)
        }
    }

    static func rootAvailabilityError(for path: String, posixCode: Int32) -> IgnoreRulePolicyResolutionError {
        switch posixCode {
        case ENOENT:
            .missingRootDirectory(path)
        case ENOTDIR:
            .notADirectory(path)
        default:
            .unreadableRootDirectory(path, posixCode: posixCode)
        }
    }

    private static func validatedContainingGitLayout(_ layout: GitRepositoryLayout) -> Bool {
        func isRegularFile(_ url: URL) -> Bool {
            var value = stat()
            return lstat(url.path, &value) == 0 && value.st_mode & S_IFMT == S_IFREG
        }
        func isDirectory(_ url: URL) -> Bool {
            var value = stat()
            return lstat(url.path, &value) == 0 && value.st_mode & S_IFMT == S_IFDIR
        }
        return isDirectory(layout.gitDir)
            && isDirectory(layout.commonDir)
            && isRegularFile(layout.gitDir.appendingPathComponent("HEAD"))
            && isRegularFile(layout.commonDir.appendingPathComponent("config"))
            && isDirectory(layout.commonDir.appendingPathComponent("objects"))
    }
}

extension GitRepositoryRelativeRootPrefix: IgnoreRepositoryRootPrefix {}

extension IgnoreRulesManager {
    static let shared = FileSystemAppIntegration.makeIgnoreRulesManager()
}

extension WorkspaceRootByteExactPathKey {
    static func rootRelativePath(repositoryRelativePath: String, prefix: GitRepositoryRelativeRootPrefix) -> String? {
        let pathBytes = Array(repositoryRelativePath.utf8)
        let prefixBytes = Array(prefix.value.utf8)
        guard !prefixBytes.isEmpty else { return repositoryRelativePath }
        let requiredPrefix = prefixBytes + [UInt8(ascii: "/")]
        guard pathBytes.starts(with: requiredPrefix), pathBytes.count > requiredPrefix.count else { return nil }
        return String(decoding: pathBytes.dropFirst(requiredPrefix.count), as: UTF8.self)
    }
}
