import CryptoKit
import Foundation

/// Immutable bundled annotations. A snapshot can describe an admitted model but cannot
/// authorize an execution target. Its identity is derived from bundled content.
package struct RoutingModelProfileSnapshot {
    package let resolver: RoutingModelProfileResolver
    package let digest: String

    package var identity: String {
        "bundled:\(digest):\(resolver.profileVersion)"
    }

    package static let bundled: RoutingModelProfileSnapshot = {
        let bytes = BundledRoutingProfiles.data
        return .init(resolver: .bundled, digest: digest(bytes))
    }()

    package static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    package init(
        resolver: RoutingModelProfileResolver,
        digest: String
    ) {
        self.resolver = resolver
        self.digest = digest
    }
}
