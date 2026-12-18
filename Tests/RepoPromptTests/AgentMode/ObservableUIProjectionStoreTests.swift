import AppKit
import Foundation
import Observation
import os
import RepoPromptAgentRuntime
@testable import RepoPromptApp
import RepoPromptDesignSystem
import RepoPromptSettingsCore
import SwiftUI
import XCTest

private struct TimestampEnvironmentProbeView: View {
    @Environment(\.showDatesInMessageTimestamps) private var showDates
    let onRender: (Bool) -> Void

    var body: some View {
        let _ = onRender(showDates)
        Text(showDates ? "dates" : "time")
    }
}

@MainActor
final class ObservableUIProjectionStoreTests: XCTestCase {
    func testAgentContextDrawerPresentationAndTitleClusterStoresAreEqualityGuardedObservable() {
        let drawer = AgentContextDrawerPresentationStore()
        let drawerChanges = OSAllocatedUnfairLock(initialState: 0)
        withObservationTracking {
            _ = drawer.isPresented
        } onChange: {
            drawerChanges.withLock { $0 += 1 }
        }

        drawer.close()
        XCTAssertEqual(drawerChanges.withLock { $0 }, 0, "Redundant close() must not invalidate presentation observers")
        drawer.present()
        XCTAssertEqual(drawerChanges.withLock { $0 }, 1)

        let titleCluster = AgentChatTitleClusterModel(title: "Initial")
        let titleChanges = OSAllocatedUnfairLock(initialState: 0)
        withObservationTracking {
            _ = titleCluster.state
        } onChange: {
            titleChanges.withLock { $0 += 1 }
        }

        titleCluster.update(title: "Initial", showsChatOptions: false)
        XCTAssertEqual(titleChanges.withLock { $0 }, 0)
        titleCluster.update(title: "Renamed", showsChatOptions: true)
        XCTAssertEqual(titleChanges.withLock { $0 }, 1)
    }

    func testAgentRuntimeMetricsAndRunningTranscriptStoresNotifyViaObservation() {
        let metricsStore = AgentRuntimeMetricsUIStore()
        let revisionChanges = OSAllocatedUnfairLock(initialState: 0)
        withObservationTracking {
            _ = metricsStore.revision
        } onChange: {
            revisionChanges.withLock { $0 += 1 }
        }

        metricsStore.update(
            transcriptSnapshot: AgentTranscriptAnalyticsSnapshot(),
            codexUsage: nil,
            liveSelectedFileCount: 3,
            selectedAgent: .codexExec,
            selectedModelRaw: "gpt-5.1-codex"
        )
        XCTAssertEqual(revisionChanges.withLock { $0 }, 1)

        let transcriptStore = AgentRunningSessionTranscriptStore()
        let transcriptChanges = OSAllocatedUnfairLock(initialState: 0)
        withObservationTracking {
            _ = transcriptStore.transcript
        } onChange: {
            transcriptChanges.withLock { $0 += 1 }
        }

        transcriptStore.transcript = nil
        XCTAssertEqual(transcriptChanges.withLock { $0 }, 1)
    }

    func testMessageTimestampEnvironmentIgnoresUnrelatedGlobalSettingsChanges() {
        let settings = GlobalSettingsStore.shared
        let priorShowDates = settings.showDatesInMessageTimestamps()
        let priorTooltips = settings.showTooltips()
        settings.setShowDatesInMessageTimestamps(false, commit: false)
        defer {
            settings.setShowDatesInMessageTimestamps(priorShowDates, commit: false)
            settings.setShowTooltips(priorTooltips, commit: false)
        }

        var renders: [Bool] = []
        let rootView = TimestampEnvironmentProbeView { showDates in
            renders.append(showDates)
        }
        .messageTimestampEnvironment()

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 200, height: 80),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: rootView)
        window.layoutIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        defer {
            window.contentView = nil
            window.close()
        }

        let baselineCount = renders.count
        XCTAssertGreaterThan(baselineCount, 0)
        XCTAssertEqual(renders.last, false)

        for i in 0 ..< 6 {
            settings.setShowTooltips(i.isMultiple(of: 2), commit: false)
        }
        window.layoutIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertEqual(
            renders.count,
            baselineCount,
            "Unrelated GlobalSettingsStore updates must not re-evaluate MessageTimestampEnvironment consumers"
        )

        settings.setShowDatesInMessageTimestamps(true, commit: false)
        window.layoutIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertEqual(renders.last, true)
    }
}
