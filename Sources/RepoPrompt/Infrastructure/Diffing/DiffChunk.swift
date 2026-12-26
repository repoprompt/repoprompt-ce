import RepoPromptDomainRuntime
import SwiftUI

package extension DiffLine {
    var backgroundColor: Color {
        switch type {
        case .addition: Color.green.opacity(0.1)
        case .removal: Color.red.opacity(0.1)
        case .context: Color.clear
        }
    }
}
