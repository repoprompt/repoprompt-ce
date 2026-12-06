import SwiftUI

package struct PresetPersistenceErrorAlertHost: View {
    package let message: String
    @Binding package var isPresented: Bool

    package init(message: String, isPresented: Binding<Bool>) {
        self.message = message
        _isPresented = isPresented
    }

    package var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .alert("Preset Save Failed", isPresented: $isPresented) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(message)
            }
    }
}
