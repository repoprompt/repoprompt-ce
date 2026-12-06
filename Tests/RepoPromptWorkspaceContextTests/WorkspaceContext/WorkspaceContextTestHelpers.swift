import Foundation
@testable import RepoPromptWorkspaceContext
@testable import RepoPromptWorkspaceContextTestSupport
import XCTest

extension XCTestCase {
    func makeTestDirectory(
        name: String = #function,
        namespace: String = "RepoPromptWorkspaceContextTests",
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(namespace, isDirectory: true)
            .appendingPathComponent("\(Self.sanitizedFixtureName(name))-\(UUID().uuidString)", isDirectory: true)
            .standardizedFileURL
        do {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        } catch {
            XCTFail("create test directory \(url.path): \(error)", file: file, line: line)
            throw error
        }
        addTeardownBlock {
            try? FileManager.default.removeItem(at: url)
        }
        return url
    }

    private static func sanitizedFixtureName(_ name: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_."))
        let scalars = name.unicodeScalars.map { allowed.contains($0) ? Character($0) : "-" }
        let sanitized = String(scalars).trimmingCharacters(in: CharacterSet(charactersIn: "-_."))
        return sanitized.isEmpty ? "Fixture" : sanitized
    }
}

#if DEBUG
    extension WorkspaceFileContextStore {
        init(
            searchLaneConfiguration: StoreBackedWorkspaceSearchLane.Configuration = .production,
            debugNowNanoseconds: @escaping @Sendable () -> UInt64 = { DispatchTime.now().uptimeNanoseconds },
            unloadTerminationPolicy: WorkspaceRootUnloadTerminationPolicy = .production,
            enableCatalogShardShadowValidation: Bool = true,
            pathSearchCompactionPolicyForTesting: WorkspacePathSearchCompactionPolicy = .production,
            codeMapsGloballyDisabled: Bool = true,
            codemapGraphIndexBuildLaunchPolicyForTesting: CodemapGraphIndexBuildLaunchPolicyForTesting = .disabled
        ) {
            self.init(
                host: WorkspaceFileContextStoreTestSupport.makeNonGitHost(),
                searchLaneConfiguration: searchLaneConfiguration,
                debugNowNanoseconds: debugNowNanoseconds,
                unloadTerminationPolicy: unloadTerminationPolicy,
                enableCatalogShardShadowValidation: enableCatalogShardShadowValidation,
                pathSearchCompactionPolicyForTesting: pathSearchCompactionPolicyForTesting,
                codemapRuntimeProvider: {
                    throw WorkspaceFileContextStoreTestSupportError.codemapRuntimeDisabledInNonGitTestHost
                },
                codemapGitEligibilityProbe: WorkspaceFileContextStoreTestSupport.makeNonGitEligibilityProbe(),
                codeMapsGloballyDisabled: codeMapsGloballyDisabled,
                codemapGraphIndexBuildLaunchPolicyForTesting: codemapGraphIndexBuildLaunchPolicyForTesting
            )
        }
    }
#endif
