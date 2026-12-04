import Foundation

/// Redacted, registration-owned Settings content. Neither views nor this value can read a secret.
package struct DecisionServiceSettingsPresentation: Equatable {
    package enum NoticeEmphasis: Equatable {
        case information
        case warning
    }

    package struct Notice: Equatable, Identifiable {
        package let id: String
        package let text: String
        package let emphasis: NoticeEmphasis

        package init(
            id: String,
            text: String,
            emphasis: NoticeEmphasis
        ) {
            self.id = id
            self.text = text
            self.emphasis = emphasis
        }
    }

    package enum DisclosureCategory: Equatable {
        case privacy
        case pricing
        case technical
    }

    package struct DisclosureSection: Equatable, Identifiable {
        package let id: String
        package let category: DisclosureCategory
        package let title: String
        package let paragraphs: [String]

        package init(
            id: String,
            category: DisclosureCategory,
            title: String,
            paragraphs: [String]
        ) {
            self.id = id
            self.category = category
            self.title = title
            self.paragraphs = paragraphs
        }
    }

    package enum ProductStatus: Equatable {
        case beta
        case preview
        case deprecated
    }

    package struct Capability: Equatable, Identifiable {
        package let id: String
        package let title: String

        package init(
            id: String,
            title: String
        ) {
            self.id = id
            self.title = title
        }
    }

    package struct Link: Equatable, Identifiable {
        package let title: String
        package let url: URL
        package let disclosureID: String?

        package init(title: String, url: URL, disclosureID: String? = nil) {
            self.title = title
            self.url = url
            self.disclosureID = disclosureID
        }

        package var id: URL {
            url
        }
    }

    package let title: String
    package let summary: String
    package let notices: [Notice]
    package let disclosures: [DisclosureSection]
    package let productStatus: ProductStatus?
    package let capabilities: [Capability]
    package let secretFieldLabel: String?
    package let supportedCredentialActions: [DecisionServiceSettingsCredentialActionKind]
    package let links: [Link]

    package func links(for disclosure: DisclosureSection, isLastDisclosure: Bool) -> [Link] {
        let assigned = links.filter { $0.disclosureID == disclosure.id }
        guard isLastDisclosure else { return assigned }

        let fallback = links.filter { link in
            guard let disclosureID = link.disclosureID else { return true }
            return !disclosures.contains { $0.id == disclosureID }
        }
        return assigned + fallback
    }

    package init(
        title: String,
        summary: String,
        notices: [Notice],
        disclosures: [DisclosureSection],
        productStatus: ProductStatus?,
        capabilities: [Capability],
        secretFieldLabel: String?,
        supportedCredentialActions: [DecisionServiceSettingsCredentialActionKind],
        links: [Link]
    ) {
        self.title = title
        self.summary = summary
        self.notices = notices
        self.disclosures = disclosures
        self.productStatus = productStatus
        self.capabilities = capabilities
        self.secretFieldLabel = secretFieldLabel
        self.supportedCredentialActions = supportedCredentialActions
        self.links = links
    }
}

package enum DecisionServiceSettingsCredentialActionKind: Equatable {
    case validateAndSaveSecret
    case revalidateStoredSecret
    case removeStoredSecret
}

package enum DecisionServiceSettingsAction {
    case validateAndSaveSecret(String)
    case revalidateStoredSecret
    case removeStoredSecret

    package var kind: DecisionServiceSettingsCredentialActionKind {
        switch self {
        case .validateAndSaveSecret: .validateAndSaveSecret
        case .revalidateStoredSecret: .revalidateStoredSecret
        case .removeStoredSecret: .removeStoredSecret
        }
    }
}

package enum DecisionServiceSettingsActionResult: Equatable {
    case succeeded(String)
    case missingSecret(String)
    case superseded(String)
    case failed(String)
}
