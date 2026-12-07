import Foundation

/// Scalar-only proof that the creation interval was continuously observed.
/// Creation contents come from final Git/index/status authority and exact
/// include-copy inventory; post-cut mutations replay from `endEventID`.
package struct GitWorktreeCreationWitnessCoverage: Equatable {
    package static let maximumLifetime: Duration = .seconds(60)

    package let startedAtUptimeNanoseconds: UInt64
    package let endedAtUptimeNanoseconds: UInt64
    package let startEventID: UInt64
    package let endEventID: UInt64
    package let stableWatchRootAvailableBeforeMutation: Bool
    package let destinationWasAbsentBeforeMutation: Bool
    package let destinationWasStrictDescendant: Bool
    package let stableWatchRootUnchangedAfterInitialization: Bool
    package let streamCreationSucceeded: Bool
    package let streamStartedBeforeMutation: Bool
    package let activationFlushCompleted: Bool
    package let activationCallbackBarrierCompleted: Bool
    package let streamEndedAfterInitialization: Bool
    package let endingFlushCompleted: Bool
    package let endingCallbackBarrierCompleted: Bool
    package let startAcceptedCallbackWatermark: UInt64
    package let endAcceptedCallbackWatermark: UInt64
    package let acceptedCallbackCount: Int
    package let acceptedEventCount: Int
    package let acceptedDestinationEventCount: Int
    package let acceptedNonDestinationEventCount: Int
    package let mustScanSubDirs: Bool
    package let rootChanged: Bool
    package let userDropped: Bool
    package let kernelDropped: Bool
    package let eventIDsWrapped: Bool
    package let eventIDRegressed: Bool
    package let lifetimeExceeded: Bool
    package let hadGap: Bool
    package let hadDrop: Bool
    package let overflowed: Bool

    package var provesCreationInterval: Bool {
        stableWatchRootAvailableBeforeMutation
            && destinationWasAbsentBeforeMutation
            && destinationWasStrictDescendant
            && stableWatchRootUnchangedAfterInitialization
            && streamCreationSucceeded
            && streamStartedBeforeMutation
            && activationFlushCompleted
            && activationCallbackBarrierCompleted
            && streamEndedAfterInitialization
            && endingFlushCompleted
            && endingCallbackBarrierCompleted
            && startEventID > 0
            && endEventID > 0
            && startEventID != UInt64.max
            && endEventID != UInt64.max
            && endAcceptedCallbackWatermark >= startAcceptedCallbackWatermark
            && !mustScanSubDirs
            && !rootChanged
            && !userDropped
            && !kernelDropped
            && !eventIDsWrapped
            && !eventIDRegressed
            && !lifetimeExceeded
            && !hadGap
            && !hadDrop
            && !overflowed
            && endedAtUptimeNanoseconds >= startedAtUptimeNanoseconds
            && endEventID >= startEventID
    }

    package init(
        startedAtUptimeNanoseconds: UInt64,
        endedAtUptimeNanoseconds: UInt64,
        startEventID: UInt64,
        endEventID: UInt64,
        stableWatchRootAvailableBeforeMutation: Bool,
        destinationWasAbsentBeforeMutation: Bool,
        destinationWasStrictDescendant: Bool,
        stableWatchRootUnchangedAfterInitialization: Bool,
        streamCreationSucceeded: Bool,
        streamStartedBeforeMutation: Bool,
        activationFlushCompleted: Bool,
        activationCallbackBarrierCompleted: Bool,
        streamEndedAfterInitialization: Bool,
        endingFlushCompleted: Bool,
        endingCallbackBarrierCompleted: Bool,
        startAcceptedCallbackWatermark: UInt64,
        endAcceptedCallbackWatermark: UInt64,
        acceptedCallbackCount: Int,
        acceptedEventCount: Int,
        acceptedDestinationEventCount: Int,
        acceptedNonDestinationEventCount: Int,
        mustScanSubDirs: Bool,
        rootChanged: Bool,
        userDropped: Bool,
        kernelDropped: Bool,
        eventIDsWrapped: Bool,
        eventIDRegressed: Bool,
        lifetimeExceeded: Bool,
        hadGap: Bool,
        hadDrop: Bool,
        overflowed: Bool
    ) {
        self.startedAtUptimeNanoseconds = startedAtUptimeNanoseconds
        self.endedAtUptimeNanoseconds = endedAtUptimeNanoseconds
        self.startEventID = startEventID
        self.endEventID = endEventID
        self.stableWatchRootAvailableBeforeMutation = stableWatchRootAvailableBeforeMutation
        self.destinationWasAbsentBeforeMutation = destinationWasAbsentBeforeMutation
        self.destinationWasStrictDescendant = destinationWasStrictDescendant
        self.stableWatchRootUnchangedAfterInitialization = stableWatchRootUnchangedAfterInitialization
        self.streamCreationSucceeded = streamCreationSucceeded
        self.streamStartedBeforeMutation = streamStartedBeforeMutation
        self.activationFlushCompleted = activationFlushCompleted
        self.activationCallbackBarrierCompleted = activationCallbackBarrierCompleted
        self.streamEndedAfterInitialization = streamEndedAfterInitialization
        self.endingFlushCompleted = endingFlushCompleted
        self.endingCallbackBarrierCompleted = endingCallbackBarrierCompleted
        self.startAcceptedCallbackWatermark = startAcceptedCallbackWatermark
        self.endAcceptedCallbackWatermark = endAcceptedCallbackWatermark
        self.acceptedCallbackCount = acceptedCallbackCount
        self.acceptedEventCount = acceptedEventCount
        self.acceptedDestinationEventCount = acceptedDestinationEventCount
        self.acceptedNonDestinationEventCount = acceptedNonDestinationEventCount
        self.mustScanSubDirs = mustScanSubDirs
        self.rootChanged = rootChanged
        self.userDropped = userDropped
        self.kernelDropped = kernelDropped
        self.eventIDsWrapped = eventIDsWrapped
        self.eventIDRegressed = eventIDRegressed
        self.lifetimeExceeded = lifetimeExceeded
        self.hadGap = hadGap
        self.hadDrop = hadDrop
        self.overflowed = overflowed
    }
}
