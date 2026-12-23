import RepoPromptDesignSystem
import SwiftUI

// MARK: - Recommendation Toolbar Button View

/// Toolbar button that opens the recommendation wizard popover.
@MainActor
struct RecommendationToolbarButtonView: View {
    let viewModel: RecommendationWizardViewModel
    @Binding var showPopover: Bool

    var body: some View {
        Button(action: {
            if !showPopover {
                viewModel.refresh()
            }
            showPopover.toggle()
        }) {
            Label("Setup Wizard", systemImage: "lightbulb")
                .labelStyle(.iconOnly)
                .imageScale(.medium)
                .foregroundColor(viewModel.hasActiveRecommendations ? .yellow : .secondary)
        }
        .hoverTooltip("Setup Wizard", .bottom)
        .popover(isPresented: $showPopover, attachmentAnchor: .rect(.bounds), arrowEdge: .bottom) {
            RecommendationWizardPopoverView(
                viewModel: viewModel,
                onDismiss: {
                    if viewModel.currentStep == .summary || !viewModel.hasActiveRecommendations {
                        viewModel.markCompleted()
                    }
                    showPopover = false
                }
            )
            .frame(width: 480)
        }
    }
}

// MARK: - Preview

#if DEBUG
    struct RecommendationToolbarButtonView_Previews: PreviewProvider {
        static var previews: some View {
            Text("RecommendationToolbarButtonView")
                .padding()
        }
    }
#endif
