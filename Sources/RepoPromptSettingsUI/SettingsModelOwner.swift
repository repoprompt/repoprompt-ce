import Observation

/// Keep this owner in SwiftUI State. Rebuilding a pane can discard a new
/// owner without reading settings or subscribing to notifications. The first
/// read creates the model and releases the factory's captured view.
@MainActor
package final class SettingsModelOwner<Model: AnyObject & Observable> {
    private enum Storage {
        case pending(@MainActor () -> Model)
        case loaded(Model)
    }

    private var storage: Storage

    package init(_ makeModel: @escaping @MainActor () -> Model) {
        storage = .pending(makeModel)
    }

    package var model: Model {
        switch storage {
        case let .loaded(model):
            return model
        case let .pending(makeModel):
            let model = makeModel()
            storage = .loaded(model)
            return model
        }
    }
}
