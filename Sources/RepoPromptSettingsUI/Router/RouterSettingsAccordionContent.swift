import SwiftUI

/// Presents Router Settings disclosure content with native SwiftUI transitions.
package struct RouterSettingsAccordionContent<Content: View>: View {
    package let isExpanded: Bool
    private let content: () -> Content

    package init(
        isExpanded: Bool,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.isExpanded = isExpanded
        self.content = content
    }

    package var body: some View {
        Group {
            if isExpanded {
                content()
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
    }
}
