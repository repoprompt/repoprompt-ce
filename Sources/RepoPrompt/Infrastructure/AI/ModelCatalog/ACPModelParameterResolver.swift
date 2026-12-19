import Foundation
import RepoPromptACPProviders
import RepoPromptAIContracts
import RepoPromptSettingsCore

/// Resolves advertised parameters for both the composer and MCP through the same live catalog.
enum ACPModelParameterResolver {
    static func resolve(
        providerID: ACPProviderID,
        selectedModelRaw: String,
        persistedSelections: [ACPModelParameterSelection],
        workspacePath: String? = nil,
        openCodeParameters: OpenCodeACPModelParameterSnapshot? = nil
    ) -> [ACPResolvedModelParameter] {
        guard let parameterSet = parameterSet(
            providerID: providerID,
            selectedModelRaw: selectedModelRaw,
            workspacePath: workspacePath,
            openCodeParameters: openCodeParameters
        ) else { return [] }
        return resolve(
            parameterSet: parameterSet,
            providerID: providerID,
            persistedSelections: providerID == .cursor
                ? effectiveSelections(providerID: providerID, selectedModelRaw: selectedModelRaw, persistedSelections: persistedSelections)
                : persistedSelections
        )
    }

    private static func resolve(
        parameterSet: ACPModelParameterSet,
        providerID: ACPProviderID,
        persistedSelections: [ACPModelParameterSelection]
    ) -> [ACPResolvedModelParameter] {
        parameterSet.parameters.sorted { $0.kind.sortOrder < $1.kind.sortOrder }.compactMap { definition in
            let definitionIdentity = ACPModelParameterIdentity(
                providerID: providerID,
                baseModelRaw: parameterSet.baseModelRaw,
                kind: definition.kind
            )
            let saved = persistedSelections.last { selection in
                selection.identity == definitionIdentity
            }
            // Show unsupported saved intent, not a default the next run will never use.
            let savedChoice = saved.flatMap { selection in
                definition.choice(matching: selection.valueRaw)
                    ?? (
                        providerID == .openCode || providerID == .cursor
                            ? ACPModelParameterChoice(rawValue: selection.valueRaw, displayName: selection.valueRaw)
                            : nil
                    )
            }
            guard let selectedChoice = savedChoice ?? definition.choice(matching: definition.currentValueRaw)
            else { return nil }
            return .init(
                baseModelRaw: parameterSet.baseModelRaw,
                definition: definition,
                selectedChoice: selectedChoice
            )
        }
    }

    static func cursorParameterSet(for modelRaw: String) -> ACPModelParameterSet? {
        parameterSet(providerID: .cursor, selectedModelRaw: modelRaw)
    }

    static func parameterSet(
        providerID: ACPProviderID,
        selectedModelRaw: String,
        workspacePath: String? = nil,
        openCodeParameters: OpenCodeACPModelParameterSnapshot? = nil
    ) -> ACPModelParameterSet? {
        switch providerID {
        case .cursor:
            if let snapshot = AgentModelCatalogRuntime.shared.acpRegistry.resolvedSnapshot(for: .cursor),
               snapshot.hasModelParameterMetadata
            {
                if let exact = snapshot.modelParameterSets.first(where: { $0.baseModelRaw == selectedModelRaw }) {
                    return exact
                }
                let identity = ACPModelParameterIdentity.canonicalBaseModelRaw(selectedModelRaw, providerID: .cursor)
                return snapshot.modelParameterSets.first {
                    ACPModelParameterIdentity.canonicalBaseModelRaw($0.baseModelRaw, providerID: .cursor) == identity
                }
            }
            // Legacy absence remains distinct from complete-empty metadata, but neither
            // can supply effort choices without an advertised runtime parameter set.
            return CursorAIModelCatalog.parameterSet(for: selectedModelRaw)
        case .openCode:
            return openCodeParameters?.parameterSet(workspacePath: workspacePath, modelRaw: selectedModelRaw)
        default:
            return nil
        }
    }

    static func effectiveSelections(
        providerID: ACPProviderID,
        selectedModelRaw: String,
        persistedSelections: [ACPModelParameterSelection]
    ) -> [ACPModelParameterSelection] {
        var selections = persistedSelections
        if providerID == .cursor,
           let specifier = try? CursorAIModelCatalog.ModelSpecifier(raw: selectedModelRaw),
           let encoded = try? specifier.selections(in: AgentModelCatalogRuntime.shared.acpRegistry.resolvedSnapshot(for: .cursor), ignoringUnavailable: true)
        {
            // A later explicit chip/session write supersedes the model-string's inherited pin.
            selections = ACPModelParameterSelection.normalized(encoded.map { ACPModelParameterSelection(providerID: .cursor, baseModelRaw: $0.baseModelRaw, kind: $0.kind, configID: $0.configID, valueRaw: $0.valueRaw) } + persistedSelections)
        }
        return ACPModelParameterSelection.selections(
            for: providerID,
            activeBaseModelRaw: selectedModelRaw,
            from: selections
        )
    }
}
