import Foundation
import RepoPromptDomainRuntime

extension AppDomainRuntimeComposition {
    @MainActor
    struct WeakRouteResources {
        weak var owner: MCPHostRouteResources?
    }

    enum IndependentRouteLookup {
        case unregistered
        case unavailable
        case available(MCPHostRouteResources)
    }

    @MainActor
    func recordRouteResources(_ owner: MCPHostRouteResources, in runtime: MCPDomainRuntime) {
        guard owner.identity.kind == .independent, let descriptor = owner.descriptor else { return }
        let key = ObjectIdentifier(runtime)
        if let existing = independentRouteOwners[key]?[descriptor.windowID]?.owner,
           let generation = existing.descriptor?.generation, generation > descriptor.generation { return }
        if let previous = independentRouteOwners[key]?[descriptor.windowID]?.owner, previous !== owner {
            previous.runRouteBindings.withdrawStartupCatalog()
        }
        independentRouteOwners[key, default: [:]][descriptor.windowID] = .init(owner: owner)
    }

    @MainActor
    func forgetRouteResources(_ owner: MCPHostRouteResources, in runtime: MCPDomainRuntime) {
        let key = ObjectIdentifier(runtime)
        guard independentRouteOwners[key]?[owner.identity.routeID]?.owner === owner else { return }
        owner.runRouteBindings.withdrawStartupCatalog()
        independentRouteOwners[key]?.removeValue(forKey: owner.identity.routeID)
        if independentRouteOwners[key]?.isEmpty == true { independentRouteOwners.removeValue(forKey: key) }
    }

    /// The synchronous owner fence used when checking a previously registered provider route.
    @MainActor
    func hasRecordedRouteResources(_ owner: MCPHostRouteResources, in runtime: MCPDomainRuntime) -> Bool {
        independentRouteOwners[ObjectIdentifier(runtime)]?[owner.identity.routeID]?.owner === owner
    }

    @MainActor
    func liveIndependentRouteOwners() async -> [MCPHostRouteResources] {
        let runtime = runtime
        let key = ObjectIdentifier(runtime)
        guard let entries = independentRouteOwners[key] else { return [] }
        for (id, entry) in entries where entry.owner == nil {
            independentRouteOwners[key]?.removeValue(forKey: id)
        }
        guard let remaining = independentRouteOwners[key], !remaining.isEmpty else {
            independentRouteOwners.removeValue(forKey: key)
            return []
        }
        let descriptors = await runtime.routingCoordinator.windowDescriptors(for: Array(remaining.keys))
        return descriptors.compactMap { descriptor in
            guard !descriptor.isClosing, let owner = independentRouteOwners[key]?[descriptor.windowID]?.owner,
                  !owner.isClosing, owner.descriptor?.generation == descriptor.generation else { return nil }
            return owner
        }
    }

    /// Resolve only an independently registered route. No window, writer, catalog or admission
    /// is manufactured by this index, and a stale owner cannot win against the domain generation.
    @MainActor
    func independentRouteResources(
        routeID: Int,
        in suppliedRuntime: MCPDomainRuntime? = nil
    ) async -> IndependentRouteLookup {
        let runtime = suppliedRuntime ?? runtime
        let key = ObjectIdentifier(runtime)
        guard let entry = independentRouteOwners[key]?[routeID] else { return .unregistered }
        guard entry.owner != nil else {
            independentRouteOwners[key]?.removeValue(forKey: routeID)
            if independentRouteOwners[key]?.isEmpty == true { independentRouteOwners.removeValue(forKey: key) }
            return .unavailable
        }
        let currentDescriptor = await runtime.routingCoordinator.windowDescriptor(windowID: routeID)
        guard let owner = independentRouteOwners[key]?[routeID]?.owner,
              !owner.isClosing,
              let descriptor = owner.descriptor,
              let currentDescriptor, currentDescriptor.generation == descriptor.generation, !currentDescriptor.isClosing
        else { return .unavailable }
        return .available(owner)
    }
}
