import RepoPromptDomainRuntime
import SwiftUI

extension ChangeType {
    var color: Color {
        switch self {
        case .add: .green
        case .modify: .yellow
        case .remove: .red
        }
    }
}
