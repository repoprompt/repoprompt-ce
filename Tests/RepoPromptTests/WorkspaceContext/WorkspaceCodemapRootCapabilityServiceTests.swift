import Darwin
import Foundation
@testable import RepoPromptApp
import RepoPromptPersistence
import RepoPromptShared
import RepoPromptTestSupport
@testable import RepoPromptWorkspaceContext
import XCTest

final class WorkspaceCodemapRootCapabilityServiceTests: XCTestCase {
    func testProcessWideProviderDefersBindingServicesUntilFirstEngineAndRetainsIdentity() throws {
        // Artifact stores reject symlink components; Foundation may retain the /var alias.
        let fixtureRoot = try makeTemporaryRoot()
        let physicalPath = try XCTUnwrap(fixtureRoot.path.withCString { pointer -> String? in
            guard let resolved = realpath(pointer, nil) else { return nil }
            defer { free(resolved) }
            return String(cString: resolved)
        })
        let rootURL = URL(fileURLWithPath: physicalPath, isDirectory: true)
        let suppliedSalts = CodemapLockedValues<Data>()
        let salt = Data(repeating: 0x4D, count: GitBlobRepositoryNamespace.saltByteCount)
        let capability = WorkspaceCodemapRootCapabilityService(namespaceSalt: salt)
        let identity = GitBlobIdentityService()
        let materialization = GitBlobSourceMaterializationService()
        let provider = CodeMapArtifactRuntime.makeProcessWideProvider(
            bindingServicesFactory: { suppliedSalt in
                suppliedSalts.append(suppliedSalt)
                return WorkspaceCodemapBindingEngineServices(
                    capability: capability,
                    identity: identity,
                    materialization: materialization
                )
            },
            identity: .repoPromptCE(.debug),
            applicationSupportRootURL: rootURL,
            namespaceSaltProvider: { _, _ in salt }
        )
        XCTAssertTrue(suppliedSalts.values.isEmpty)
        let runtime = try provider.runtime()
        XCTAssertTrue(suppliedSalts.values.isEmpty, "Artifact storage does not require Git binding services")
        XCTAssertTrue(try provider.runtime() === runtime)
        let engine = try runtime.bindingEngine()
        XCTAssertTrue(try runtime.bindingEngine() === engine)
        XCTAssertEqual(suppliedSalts.values, [salt])
    }

    /// A release can arrive while a root epoch is between `invalidateForAuthorityReplacement` and
    /// its replacement registration. In that gap there is no record left to remove, so the release
    /// has to terminalize the epoch itself; otherwise the epoch keeps neither a tombstone nor its
    /// high-water generation and a delayed resolve reissues an authority that was already revoked.
    ///
    /// The native replacement scenario reaches this state through unload during recovery; this test
    /// isolates the capability-service invariant itself, without the store lifecycle around it.
    func testReleaseInsideAuthorityReplacementGapTerminalizesRootEpoch() async throws {
        let rootURL = try makeTemporaryRoot()
        let probe = WorkspaceCodemapLocalGitClassificationProbe.production
        guard case let .definitelyNonGit(proof) = await probe.resolve(rootURL) else {
            return XCTFail("A plain temporary directory must classify as definitely non-Git")
        }
        let service = makeService(probe: probe)
        let request = WorkspaceCodemapRootCapabilityRequest(
            rootID: UUID(),
            rootLifetimeID: UUID(),
            loadedRootURL: rootURL
        )
        addTeardownBlock { await service.release(rootEpoch: request.rootEpoch) }

        guard case let .eligible(capability) = await service.resolve(
            root: request,
            evidence: .filesystem(proof)
        ) else {
            return XCTFail("Expected an eligible filesystem Code Map capability")
        }
        let issuedGeneration = try XCTUnwrap(
            Self.filesystemAuthorityGeneration(capability.rootAuthority)
        )

        await service.invalidateForAuthorityReplacement(rootEpoch: request.rootEpoch)
        await service.release(rootEpoch: request.rootEpoch)

        let delayed = await service.resolve(root: request, evidence: .filesystem(proof))
        let delayedState = await service.state(for: request.rootEpoch)
        XCTAssertEqual(delayed, .terminalUnavailable(.releasedRootEpoch))
        XCTAssertEqual(delayedState, .terminalUnavailable(.releasedRootEpoch))
        if case let .eligible(resurrected) = delayed {
            XCTAssertNotEqual(
                Self.filesystemAuthorityGeneration(resurrected.rootAuthority),
                issuedGeneration,
                "A released epoch must never reissue the revoked authority generation"
            )
        }
    }

    /// Losing search permission on the loaded root makes the proof unobservable, which is not
    /// evidence that the binding or source mode changed. Revalidation must stay transient so the
    /// root is not revoked and its generation is not advanced, and restoring access must return the
    /// same authority rather than a replacement.
    ///
    /// The store scenarios cannot reach this either: they observe the engine's serving decision,
    /// not the typed distinction between a transient read failure and a binding change.
    func testLostRootSearchPermissionIsTransientRatherThanAuthorityChange() async throws {
        try XCTSkipIf(getuid() == 0, "Permission denial cannot be observed while running as root")
        let rootURL = try makeTemporaryRoot()
        let probe = WorkspaceCodemapLocalGitClassificationProbe.production
        guard case let .definitelyNonGit(proof) = await probe.resolve(rootURL) else {
            return XCTFail("A plain temporary directory must classify as definitely non-Git")
        }
        let service = makeService(probe: probe)
        let request = WorkspaceCodemapRootCapabilityRequest(
            rootID: UUID(),
            rootLifetimeID: UUID(),
            loadedRootURL: rootURL
        )
        addTeardownBlock { await service.release(rootEpoch: request.rootEpoch) }

        guard case let .eligible(capability) = await service.resolve(
            root: request,
            evidence: .filesystem(proof)
        ) else {
            return XCTFail("Expected an eligible filesystem Code Map capability")
        }
        let validated = await service.revalidateRootAuthority(capability: capability)
        XCTAssertEqual(validated, .current)

        XCTAssertEqual(chmod(rootURL.path, 0), 0)
        let denied = await service.revalidateRootAuthority(capability: capability)
        XCTAssertEqual(denied, .unavailable(.permissionFailure))

        XCTAssertEqual(chmod(rootURL.path, 0o755), 0)
        let restored = await service.revalidateRootAuthority(capability: capability)
        let restoredState = await service.state(for: request.rootEpoch)
        XCTAssertEqual(
            restored,
            .current,
            "Restored access on the same directory must refresh the proof, not advance authority"
        )
        XCTAssertEqual(restoredState, .eligible(capability))
    }

    func testOrdinaryHEADAndObjectsNamesDoNotMasqueradeAsBareGit() async throws {
        let rootURL = try makeTemporaryRoot()
        try "ordinary project notes\n".write(
            to: rootURL.appendingPathComponent("HEAD"),
            atomically: true,
            encoding: .utf8
        )
        try FileManager.default.createDirectory(
            at: rootURL.appendingPathComponent("objects"),
            withIntermediateDirectories: false
        )
        let probe = WorkspaceCodemapLocalGitClassificationProbe.production
        guard case .definitelyNonGit = await probe.resolve(rootURL) else {
            return XCTFail("Ordinary HEAD and objects names must not require Git preflight")
        }

        try "ref: refs/heads/main\n".write(
            to: rootURL.appendingPathComponent("HEAD"),
            atomically: true,
            encoding: .utf8
        )
        let bareClassification = await probe.resolve(rootURL)
        XCTAssertEqual(bareClassification, .requiresGitPreflight)

        try Data([0xFF, 0xFE, 0x00]).write(to: rootURL.appendingPathComponent("HEAD"))
        let undecodableClassification = await probe.resolve(rootURL)
        XCTAssertEqual(
            undecodableClassification,
            .requiresGitPreflight,
            "An undecodable HEAD beside objects/ must defer to Git preflight"
        )
    }

    private func makeService(
        probe: WorkspaceCodemapLocalGitClassificationProbe
    ) -> WorkspaceCodemapRootCapabilityService {
        WorkspaceCodemapRootCapabilityService(
            namespaceSalt: Data(repeating: 0x6C, count: GitBlobRepositoryNamespace.saltByteCount),
            localClassificationProbe: probe
        )
    }

    private func makeTemporaryRoot() throws -> URL {
        let sandbox = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "WorkspaceCodemapRootCapabilityServiceTests-\(UUID().uuidString)",
                isDirectory: true
            )
            .standardizedFileURL
        let rootURL = sandbox.appendingPathComponent("root", isDirectory: true)
        try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
        addTeardownBlock {
            chmod(rootURL.path, 0o755)
            try? FileManager.default.removeItem(at: sandbox)
        }
        return rootURL
    }

    private static func filesystemAuthorityGeneration(
        _ token: WorkspaceCodemapRootAuthorityToken
    ) -> UInt64? {
        guard case let .filesystem(_, authorityGeneration) = token else { return nil }
        return authorityGeneration
    }

    func testSourceAuthorityRejectsCandidateChangedAfterPostRepositoryCapture() async throws {
        let repository = try ReviewGitRepositoryFixture(name: #function)
        let relativePath = "Sources/Feature.swift"
        let rootURL = try repository.makeRepository(
            named: "root",
            files: [relativePath: "struct BeforeCapture {}\n"]
        )
        let sourceURL = rootURL.appendingPathComponent(relativePath)
        let pathCaptures = CodemapLockedValues<Int>()
        let service = WorkspaceCodemapRootCapabilityService(
            namespaceSalt: Data(repeating: 0x6C, count: GitBlobRepositoryNamespace.saltByteCount),
            hooks: WorkspaceCodemapRootCapabilityServiceHooks(
                afterSourcePathFingerprintCapture: {
                    let shouldChangeCandidate = pathCaptures.values.count == 1
                    pathCaptures.append(1)
                    if shouldChangeCandidate {
                        try? Data("struct AfterCapture {}\n".utf8).write(to: sourceURL, options: .atomic)
                    }
                }
            )
        )
        let request = WorkspaceCodemapRootCapabilityRequest(
            rootID: UUID(),
            rootLifetimeID: UUID(),
            loadedRootURL: rootURL
        )
        guard case let .eligible(capability) = await service.resolve(root: request) else {
            return XCTFail("Expected an eligible Git Code Map capability")
        }
        addTeardownBlock {
            await service.release(rootEpoch: request.rootEpoch)
            repository.cleanup()
        }

        let authority = await service.makeSourceAuthority(
            capability: capability,
            observedRootEpoch: request.rootEpoch,
            observedRootAuthority: capability.rootAuthority,
            candidateRootRelativePath: relativePath,
            observedPathGeneration: 1,
            currentPathGeneration: 1,
            observedIngressGeneration: 1,
            currentIngressGeneration: 1
        )

        XCTAssertEqual(try String(contentsOf: sourceURL, encoding: .utf8), "struct AfterCapture {}\n")
        XCTAssertNil(authority)
    }

    func testFileFaultProbeDoesNotFollowAReplacedParentDirectory() throws {
        let workspace = try StallWorkspace(name: #function)
        defer { workspace.cleanup() }
        let parent = workspace.url("Sources")
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        func probe() -> WorkspaceCodemapGraphIndexFileFault? {
            WorkspaceCodemapGraphIndexFileFault.observed(rootPath: workspace.rootURL.path, relativePath: "Sources/Absent.swift")
        }
        XCTAssertEqual(probe(), .missing)
        let moved = workspace.rootURL.deletingLastPathComponent().appendingPathComponent("outside")
        try FileManager.default.moveItem(at: parent, to: moved)
        try FileManager.default.createSymbolicLink(at: parent, withDestinationURL: moved)
        XCTAssertNil(probe(), "A link outside the root is not evidence that the file is missing")
        try FileManager.default.removeItem(at: parent)
        try workspace.write("A regular file", to: "Sources")
        XCTAssertEqual(probe(), .missing, "A file cannot contain the old directory's children")
    }

    /// Git places no limit on `packed-refs`; a repository with many refs must still be indexable.
    func testRepositoryWithPackedRefsLargerThanOneMebibyteIsEligible() async throws {
        let repository = try ReviewGitRepositoryFixture(name: #function)
        addTeardownBlock { repository.cleanup() }
        let rootURL = try repository.makeRepository(named: "root", files: ["A.swift": "struct A {}\n"])
        let head = try repository.runGit(["rev-parse", "HEAD"], at: rootURL)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let refs = (100_000 ..< 120_000).map { "\(head) refs/tags/tag-\($0)\n" }.joined()
        try ("# pack-refs with: peeled fully-peeled sorted \n" + refs).write(
            to: rootURL.appendingPathComponent(".git/packed-refs"),
            atomically: true,
            encoding: .utf8
        )
        XCTAssertGreaterThan(refs.utf8.count, 1024 * 1024)

        let (before, after) = try await repositoryAuthorities(for: rootURL) {
            // Same length and the same refs, so only the file's metadata can reveal the rewrite.
            let url = rootURL.appendingPathComponent(".git/packed-refs")
            try Data(contentsOf: url).write(to: url, options: .atomic)
        }
        XCTAssertNotEqual(before.metadataGeneration, after.metadataGeneration)
    }

    /// Dotfile managers commonly symlink the user's global attributes file.
    func testRepositoryWithSymlinkedAttributesFileIsEligible() async throws {
        let repository = try ReviewGitRepositoryFixture(name: #function)
        addTeardownBlock { repository.cleanup() }
        let rootURL = try repository.makeRepository(named: "root", files: ["A.swift": "struct A {}\n"])
        let target = repository.sandbox.appendingPathComponent("dotfiles-attributes")
        let link = repository.sandbox.appendingPathComponent("attributes-link")
        try "*.bin -text\n".write(to: target, atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        _ = try repository.runGit(["config", "core.attributesFile", link.path], at: rootURL)

        let (beforeEdit, afterEdit) = try await repositoryAuthorities(for: rootURL) {
            try "*.bin text\n".write(to: target, atomically: true, encoding: .utf8)
        }
        XCTAssertNotEqual(beforeEdit.attributeGeneration, afterEdit.attributeGeneration)

        // A second target with identical bytes: only the link itself changes.
        let otherTarget = repository.sandbox.appendingPathComponent("other-attributes")
        try FileManager.default.copyItem(at: target, to: otherTarget)
        let (beforeRetarget, afterRetarget) = try await repositoryAuthorities(for: rootURL) {
            try FileManager.default.removeItem(at: link)
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: otherTarget)
        }
        XCTAssertNotEqual(beforeRetarget.attributeGeneration, afterRetarget.attributeGeneration)
    }

    func testConfiguredAttributesResolveLinksBeforeParentComponents() async throws {
        let repository = try ReviewGitRepositoryFixture(name: #function)
        addTeardownBlock { repository.cleanup() }
        let root = try repository.makeRepository(named: "root", files: ["A.swift": "struct A {}\n"])
        let folder = repository.sandbox.appendingPathComponent("dotfiles")
        let child = folder.appendingPathComponent("subdirectory")
        try FileManager.default.createDirectory(at: child, withIntermediateDirectories: true)
        let link = repository.sandbox.appendingPathComponent("directory-link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: child)
        let actual = folder.appendingPathComponent("attributes")
        try "*.bin -text\n".write(to: actual, atomically: true, encoding: .utf8)
        _ = try repository.runGit(["config", "core.attributesFile", link.path + "/../attributes"], at: root)
        let (before, after) = try await repositoryAuthorities(for: root) {
            try "*.bin text\n".write(to: actual, atomically: true, encoding: .utf8)
        }
        XCTAssertNotEqual(before.attributeGeneration, after.attributeGeneration)
    }

    /// Resolves one Git root before and after `change`.
    private func repositoryAuthorities(
        for rootURL: URL,
        changing change: () throws -> Void
    ) async throws -> (
        before: WorkspaceCodemapRepositoryAuthorityToken,
        after: WorkspaceCodemapRepositoryAuthorityToken
    ) {
        let service = WorkspaceCodemapRootCapabilityService(
            namespaceSalt: Data(repeating: 0x6C, count: GitBlobRepositoryNamespace.saltByteCount)
        )
        let request = WorkspaceCodemapRootCapabilityRequest(
            rootID: UUID(),
            rootLifetimeID: UUID(),
            loadedRootURL: rootURL
        )
        addTeardownBlock { await service.release(rootEpoch: request.rootEpoch) }
        func authority(
            _ state: WorkspaceCodemapRootCapabilityState
        ) throws -> WorkspaceCodemapRepositoryAuthorityToken {
            guard case let .eligible(.git(capability)) = state else {
                XCTFail("Expected an eligible Git Code Map capability, got \(state)")
                throw CancellationError()
            }
            return capability.repositoryAuthority
        }
        let before = try await authority(service.resolve(root: request))
        try change()
        return try await (before, authority(service.reload(root: request)))
    }

    func testSourceAuthorityToleratesConcurrentSiblingChurnInSharedAncestorDirectory() async throws {
        let repository = try ReviewGitRepositoryFixture(name: #function)
        addTeardownBlock { repository.cleanup() }
        let candidateCount = 64
        var files: [String: String] = [:]
        for index in 0 ..< candidateCount {
            files["Live/File\(index).swift"] = "struct AncestorChurn\(index) {}\n"
        }
        let rootURL = try repository.makeRepository(named: "root", files: files)
        let siblingURL = rootURL.deletingLastPathComponent().appendingPathComponent("sibling.tmp")
        let captureStarted = AsyncStream<Void>.makeStream()
        let firstChurnFinished = AsyncStream<Void>.makeStream()
        let authorityRejections = CodemapLockedValues<String>()
        let service = WorkspaceCodemapRootCapabilityService(
            namespaceSalt: Data(repeating: 0x6C, count: GitBlobRepositoryNamespace.saltByteCount),
            hooks: WorkspaceCodemapRootCapabilityServiceHooks(
                afterFirstAuthorityCapture: {
                    // Require one sibling mutation during issuance before letting the walk resume.
                    captureStarted.continuation.finish()
                    var firstChurn = firstChurnFinished.stream.makeAsyncIterator()
                    _ = await firstChurn.next()
                },
                sourceAuthorityRejected: {
                    authorityRejections.append(String(describing: $0))
                }
            )
        )
        let request = WorkspaceCodemapRootCapabilityRequest(
            rootID: UUID(),
            rootLifetimeID: UUID(),
            loadedRootURL: rootURL
        )
        let churnTask = Task.detached(priority: .userInitiated) {
            defer { firstChurnFinished.continuation.finish() }
            var capture = captureStarted.stream.makeAsyncIterator()
            _ = await capture.next()

            let bytes = Data("x".utf8)
            var completedCount = 0
            while !Task.isCancelled {
                try bytes.write(to: siblingURL)
                try FileManager.default.removeItem(at: siblingURL)
                completedCount += 1
                if completedCount == 1 {
                    firstChurnFinished.continuation.finish()
                }
                await Task.yield()
            }
            return completedCount
        }
        addTeardownBlock {
            churnTask.cancel()
            captureStarted.continuation.finish()
            _ = await churnTask.result
            await service.release(rootEpoch: request.rootEpoch)
        }
        guard case let .eligible(capability) = await service.resolve(root: request),
              case let .git(gitCapability) = capability
        else {
            return XCTFail("Expected an eligible Git Code Map capability")
        }

        let candidates = (0 ..< candidateCount).map { index in
            WorkspaceCodemapSourceAuthorityRequest(
                candidateRootRelativePath: "Live/File\(index).swift",
                observedPathGeneration: 1,
                currentPathGeneration: 1,
                observedIngressGeneration: 1,
                currentIngressGeneration: 1
            )
        }
        for iteration in 0 ..< 4 {
            let authorities = await service.makeSourceAuthorities(
                capability: capability,
                observedRootEpoch: gitCapability.rootEpoch,
                observedRootAuthority: capability.rootAuthority,
                candidates: candidates
            )
            XCTAssertEqual(
                authorities.compactMap(\.self).count,
                candidateCount,
                "Iteration \(iteration) rejected source authority under ancestor sibling churn: \(authorityRejections.values)"
            )
        }
        churnTask.cancel()
        captureStarted.continuation.finish()
        let completedChurnCount = try await churnTask.value
        XCTAssertGreaterThan(completedChurnCount, 0, "Expected a sibling mutation during source authority issuance")
        XCTAssertTrue(authorityRejections.values.isEmpty)
    }
}
