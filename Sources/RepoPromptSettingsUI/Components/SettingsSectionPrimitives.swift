import RepoPromptDesignSystem
import SwiftUI

package enum AppearanceMode: String, CaseIterable, Identifiable {
    case system = "System"
    case light = "Light"
    case dark = "Dark"

    package var id: String {
        rawValue
    }
}

package struct SettingSection<Content: View>: View {
    package let title: String
    package let description: String
    @ViewBuilder package let content: Content
    @Environment(\.repoPromptFontScalePreset) private var fontPreset

    package init(
        title: String,
        description: String,
        @ViewBuilder content: () -> Content
    ) {
        self.title = title
        self.description = description
        self.content = content()
    }

    package var body: some View {
        VStack(alignment: .leading, spacing: fontPreset.scaledClamped(10, max: 15)) {
            VStack(alignment: .leading, spacing: fontPreset.scaledClamped(2, max: 5)) {
                Text(title)
                    .font(fontPreset.swiftUIFont(sizeAtNormal: 16, weight: .semibold))
                Text(description)
                    .font(fontPreset.swiftUIFont(sizeAtNormal: 12))
                    .foregroundColor(.secondary)
            }
            content
        }
    }
}

package struct SettingToggle: View {
    package let title: String
    package let description: String
    @Binding package var isOn: Bool
    package var onChange: ((Bool, Bool) -> Void)?
    @Environment(\.repoPromptFontScalePreset) private var fontPreset

    package init(
        title: String,
        description: String,
        isOn: Binding<Bool>,
        onChange: ((Bool, Bool) -> Void)? = nil
    ) {
        self.title = title
        self.description = description
        _isOn = isOn
        self.onChange = onChange
    }

    package var body: some View {
        VStack(alignment: .leading, spacing: fontPreset.scaledClamped(2, max: 5)) {
            Toggle(title, isOn: $isOn)
                .font(fontPreset.swiftUIFont(sizeAtNormal: 13))
                .onChange(of: isOn, onChange ?? { _, _ in })
            Text(description)
                .font(fontPreset.swiftUIFont(sizeAtNormal: 11))
                .foregroundColor(.secondary)
                .padding(.leading, fontPreset.scaledClamped(20, max: 28))
        }
    }
}
