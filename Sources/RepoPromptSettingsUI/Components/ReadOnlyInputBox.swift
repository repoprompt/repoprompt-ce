import SwiftUI

package struct ReadOnlyInputBox: View {
    package let text: String
    package let placeholder: String
    package var minHeight: CGFloat = 30
    package var multiline: Bool = false

    package init(
        text: String,
        placeholder: String,
        minHeight: CGFloat = 30,
        multiline: Bool = false
    ) {
        self.text = text
        self.placeholder = placeholder
        self.minHeight = minHeight
        self.multiline = multiline
    }

    private var displayText: String {
        text.isEmpty ? placeholder : text
    }

    private var foregroundColor: Color {
        text.isEmpty ? .secondary : .primary
    }

    package var body: some View {
        ZStack(alignment: .topLeading) {
            RoundedRectangle(cornerRadius: 6)
                .fill(Color(NSColor.controlBackgroundColor))

            RoundedRectangle(cornerRadius: 6)
                .stroke(Color(NSColor.separatorColor).opacity(0.5), lineWidth: 0.5)

            Text(displayText)
                .foregroundColor(foregroundColor)
                .lineLimit(multiline ? nil : 1)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .textSelection(.enabled)
        }
        .frame(minHeight: minHeight, alignment: .topLeading)
    }
}
