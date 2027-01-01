#if DEBUG
    import AppKit
    import Combine
    import Darwin
    @testable import RepoPromptApp
    import RepoPromptCodexProvider
    @testable import RepoPromptDesignSystem
    import RepoPromptSettingsCore
    import SwiftUI
    import XCTest

    /// Opt-in production-host diagnostic, not a latency assertion or a replacement transcript view.
    @MainActor
    final class AgentTranscriptTailInvalidationDiagnostics: XCTestCase {
        @MainActor
        private final class NativeWitness {
            weak var view: CodeBlockTextView?
            let rowID: UUID
            init(_ view: CodeBlockTextView, rowID: UUID) {
                self.view = view
                self.rowID = rowID
            }
        }

        @MainActor
        private final class Recorder {
            var blocks: [String: Int] = [:]
            var bodies: [UUID: Int] = [:]
            var latestBody: [UUID: String] = [:]
            var footers: [UUID: String] = [:]
            var natives: [ObjectIdentifier: NativeWitness] = [:]
            var counts: [UUID: [String: Int]] = [:]
            var serial = 0

            func receive(_ event: AgentTranscriptTailRenderProbe.Event) {
                switch event {
                case let .block(id): blocks[id, default: 0] += 1
                case let .body(id, text):
                    bodies[id, default: 0] += 1
                    latestBody[id] = text
                case let .footer(id?, text):
                    footers[id] = text
                case .footer(nil, _): return
                case let .native(boundary, scope, view):
                    let key = ObjectIdentifier(view)
                    if let scope, natives[key]?.view !== view {
                        natives[key] = NativeWitness(view, rowID: scope)
                    }
                    guard let witness = natives[key], witness.view === view else { return }
                    counts[witness.rowID, default: [:]][boundary.rawValue, default: 0] += 1
                }
                serial += 1
            }

            var measuredRowCount: Int {
                counts.count(where: { ($0.value["size"] ?? 0) > 0 })
            }

            func attached(_ id: UUID, window: NSWindow) -> [CodeBlockTextView] {
                natives.values.compactMap { $0.rowID == id && $0.view?.window === window ? $0.view : nil }
            }
        }

        private final class CountingHost: NSHostingView<AnyView> {
            var layouts = 0
            override func layout() {
                layouts += 1
                super.layout()
            }
        }

        @MainActor
        private struct Fixture {
            let state: WindowState
            let tabID: UUID
            let host: CountingHost
            let window: NSWindow
            let source: [AgentChatItem]
            let recorder: Recorder
            let store: AgentTranscriptUIStore
        }

        private enum Refused: Error { case providerLaunch }

        private var ownedStates: [WindowState] = []

        override func tearDown() async throws {
            AgentTranscriptTailRenderProbe.sink = nil
            for state in ownedStates {
                await state.tearDown()
            }
            ownedStates = []
            try await super.tearDown()
        }

        private struct GateFailure: Error, CustomStringConvertible {
            let description: String
        }

        func testDisclosureChoiceSurvivesRecreatedRow() {
            let store = AgentTranscriptUIStore()
            let workspaceID = UUID()
            let tabID = UUID()
            let itemID = UUID()
            let control = "CollapsibleAssistantTranscriptContent"
            var firstLocalValue = false
            let first = AgentTranscriptDisclosureScope(store: store, workspaceID: workspaceID, tabID: tabID, itemID: itemID)
            let firstBinding = first.binding(for: control, fallback: Binding(get: { firstLocalValue }, set: { firstLocalValue = $0 }))
            XCTAssertFalse(firstBinding.wrappedValue)
            XCTAssertFalse(first.hasChoice(for: control))
            firstBinding.wrappedValue = true

            // A newly mounted row starts with a fresh local default, but reads the existing choice.
            let recreated = AgentTranscriptDisclosureScope(store: store, workspaceID: workspaceID, tabID: tabID, itemID: itemID)
            XCTAssertTrue(recreated.binding(for: control, fallback: .constant(false)).wrappedValue)
            XCTAssertFalse(recreated.binding(for: "CodePreview", fallback: .constant(false)).wrappedValue)
            let otherTab = AgentTranscriptDisclosureScope(store: store, workspaceID: workspaceID, tabID: UUID(), itemID: itemID)
            XCTAssertFalse(otherTab.binding(for: control, fallback: .constant(false)).wrappedValue)
            recreated.binding(for: control, fallback: .constant(true)).wrappedValue = false
            XCTAssertFalse(first.binding(for: control, fallback: .constant(true)).wrappedValue)
        }

        func testRemovingSessionClearsOnlyItsDisclosureChoices() {
            let vm = AgentModeViewModel(testWindowID: -995, codexControllerFactory: { _, _, _, _, _, _ in
                preconditionFailure("This test never starts a provider")
            })
            let removedTab = UUID()
            let retainedTab = UUID()
            _ = vm.session(for: removedTab)
            _ = vm.session(for: retainedTab)
            let item = UUID()
            let removed = AgentTranscriptDisclosureScope(store: vm.ui.transcript, workspaceID: nil, tabID: removedTab, itemID: item)
            let retained = AgentTranscriptDisclosureScope(store: vm.ui.transcript, workspaceID: nil, tabID: retainedTab, itemID: item)
            removed.binding(for: "reply", fallback: .constant(false)).wrappedValue = true
            retained.binding(for: "reply", fallback: .constant(false)).wrappedValue = true

            vm.test_removeSession(tabID: removedTab)

            XCTAssertFalse(removed.hasChoice(for: "reply"))
            vm.removeRuntimeSession(tabID: retainedTab, preservingDisclosures: true)
            XCTAssertTrue(retained.binding(for: "reply", fallback: .constant(false)).wrappedValue)
        }

        func testAutomaticExpansionOnRecreationCannotReplaceExplicitCollapse() {
            let store = AgentTranscriptUIStore()
            let tab = UUID()
            let item = UUID()
            let first = AgentTranscriptDisclosureScope(store: store, workspaceID: nil, tabID: tab, itemID: item)
            let control = "ContextBuilderCallCard"
            var localExpansion = false
            let fallback = Binding(get: { localExpansion }, set: { localExpansion = $0 })
            first.binding(for: control, fallback: fallback, recordsChoice: false).wrappedValue = true
            XCTAssertTrue(localExpansion)
            XCTAssertFalse(first.hasChoice(for: control))
            first.binding(for: control, fallback: fallback).wrappedValue = false

            let recreated = AgentTranscriptDisclosureScope(store: store, workspaceID: nil, tabID: tab, itemID: item)
            var remountedExpansion = false
            let remounted = Binding(get: { remountedExpansion }, set: { remountedExpansion = $0 })
            let automatic = recreated.binding(for: control, fallback: remounted, recordsChoice: false)
            automatic.wrappedValue = true
            XCTAssertFalse(automatic.wrappedValue)
            XCTAssertFalse(remountedExpansion)
            XCTAssertTrue(recreated.hasChoice(for: control))
        }

        func testTranscriptWidthTracksTheNativeScrollerAcrossResizes() {
            let scroll = NSScrollView()
            scroll.borderType = .noBorder
            scroll.hasVerticalScroller = true
            scroll.autohidesScrollers = false
            for style in [NSScroller.Style.legacy, .overlay] {
                scroll.scrollerStyle = style
                for width in [1000, 600, 1200] {
                    let size = CGSize(width: width, height: 650)
                    scroll.setFrameSize(size)
                    scroll.tile()
                    let limit = AgentModeChatDetailView.transcriptWidthLimit(for: size, style: style)
                    XCTAssertEqual(min(limit, size.width), scroll.contentSize.width, accuracy: 0.5)
                }
            }
        }

        func testLoadingPaneDoesNotRenderTheIncomingTranscriptBeforeItsOwnScrollViewMounts() async throws {
            try await verifyLoadingPane(history: [.user("Show the reply")])
        }

        func testLoadingPaneKeepsHistoryLazyWhenTheLastReplyIsLarge() async throws {
            try await verifyLoadingPane(history: Array(Self.items(turns: 60).dropLast()))
        }

        func testReturningToLargeReplyKeepsNativeTailThroughCompletion() async throws {
            let history = (0 ..< 299).map { index in
                AgentChatItem(
                    id: Self.id(index), timestamp: Date(timeIntervalSince1970: 1_800_000_000 + Double(index)),
                    kind: index.isMultiple(of: 2) ? .user : .assistant, text: "Short row \(index)", sequenceIndex: index
                )
            }
            try await verifyLoadingPane(history: history, finishLargeReply: true)
        }

        private func verifyLoadingPane(history: [AgentChatItem], finishLargeReply: Bool = false) async throws {
            let row = AgentChatItem.assistant(
                String(repeating: "A single streaming paragraph. ", count: finishLargeReply ? 12800 : 640) + "MOUNTMARK-\(history.count)",
                sequenceIndex: history.count, isStreaming: true
            )
            let recorder = Recorder()
            var widths: [CGFloat] = []
            AgentTranscriptTailRenderProbe.sink = { event in
                recorder.receive(event)
                if case let .native(.ensureLayout, _, view) = event,
                   recorder.natives[ObjectIdentifier(view)]?.rowID == row.id,
                   let width = view.textContainer?.containerSize.width
                {
                    widths.append(width)
                }
            }
            let fixture = try await makeFixture(
                turns: history.count(where: { $0.kind == .user }), recorder: recorder, mount: .uncompressed, sourceItems: history + [row]
            )
            defer {
                fixture.window.contentView = nil
                fixture.window.close()
            }

            // Keep the destination and its binding fixed. Stage the two publications separately
            // so the loading scroll view really exists when the reader supplies the first rows.
            let ready = fixture.store.snapshot
            var loading = ready
            loading.presentationRevision = ready.presentationRevision - 1
            loading.presentation = .init(tabID: fixture.tabID, revision: loading.presentationRevision, bindingsHydrated: false)
            loading.isHydrated = false
            loading.panePresentation = .restoring
            fixture.store.update(loading)
            fixture.window.contentView = fixture.host
            await Self.runLoopTurn()
            fixture.host.layoutSubtreeIfNeeded()
            XCTAssertGreaterThan(fixture.host.layouts, 0)
            XCTAssertNil(recorder.counts[row.id]?["make"])

            fixture.store.update(ready)
            try await wait(fixture, seconds: 5, gate: "new reader's native reply") {
                recorder.attached(row.id, window: fixture.window).contains { view in
                    view.enclosingScrollView != nil && view.string.contains("MOUNTMARK")
                }
            }
            await Self.runLoopTurn()
            fixture.host.layoutSubtreeIfNeeded()
            XCTAssertEqual(recorder.attached(row.id, window: fixture.window).count, 1)
            // The legacy scroll view can remount during hydration to repair the initial reveal.
            if #available(macOS 15.0, *) {
                XCTAssertEqual(recorder.counts[row.id]?["make"], 1)
                XCTAssertEqual(recorder.counts[row.id]?["replacement"], 1)
            }
            // This long row requires scrolling. A provisional full-width layout before
            // the scroller appears would measure the whole response a second time.
            let native = try XCTUnwrap(recorder.attached(row.id, window: fixture.window).first)
            let scroll = try XCTUnwrap(native.enclosingScrollView)
            XCTAssertGreaterThan(native.bounds.height, scroll.contentSize.height)
            XCTAssertFalse(widths.isEmpty)
            XCTAssertLessThanOrEqual(recorder.bodies.count, 10)
            XCTAssertLessThanOrEqual(recorder.measuredRowCount, 10)
            for width in widths {
                XCTAssertEqual(width, native.bounds.width, accuracy: 0.5, "Unexpected intermediate layout \(widths)")
            }

            guard finishLargeReply else { return }
            // Every prefix row is a single line. Even allowing a viewport per row, the
            // estimate must never extrapolate the final reply's height to the prefix.
            let ceiling = native.bounds.height + CGFloat(history.count + 1) * scroll.contentSize.height
            let document = try XCTUnwrap(scroll.documentView)
            XCTAssertLessThan(document.bounds.height, ceiling)

            let range = NSRange(location: native.string.utf16.count - 16, length: 6)
            native.setSelectedRange(range)
            let bodiesBeforeCompletion = try XCTUnwrap(recorder.bodies[row.id])
            var finished = row
            finished.isStreaming = false
            let vm = fixture.state.agentModeViewModel
            let session = vm.session(for: fixture.tabID)
            session.runState = .completed
            publishSourceItem(finished, in: fixture)
            fixture.store.update(revealSnapshot(from: ready, source: history + [finished]))
            // The text is unchanged. Wait for the row to consume the terminal publication
            // before accepting the marker and selection from its native text view.
            await Self.runLoopTurn()
            try await wait(fixture, seconds: 5, gate: "terminal reply still visible") {
                let attached = recorder.attached(row.id, window: fixture.window)
                guard vm.ui.runInteraction.snapshot.runState == .completed,
                      (recorder.bodies[row.id] ?? 0) > bodiesBeforeCompletion,
                      attached.count == 1, let reply = attached.first,
                      let currentScroll = reply.enclosingScrollView,
                      let viewport = RevealViewport(scrollView: currentScroll, window: fixture.window)
                else { return false }
                return abs(viewport.bottomGap) <= 31 && !reply.visibleRect.isEmpty && reply.string.contains("MOUNTMARK")
            }
            let completed = try XCTUnwrap(recorder.attached(row.id, window: fixture.window).first)
            let completedDocument = try XCTUnwrap(completed.enclosingScrollView?.documentView)
            XCTAssertLessThan(completedDocument.bounds.height, ceiling)
            if #available(macOS 15.0, *) {
                XCTAssertTrue(completed === native)
                XCTAssertTrue(completed.enclosingScrollView === scroll)
                XCTAssertEqual(completed.selectedRange(), range)
                XCTAssertEqual(recorder.counts[row.id]?["make"], 1)
            }
            XCTAssertLessThanOrEqual(recorder.bodies.count, 10)
        }

        func testRevealWorkDoesNotGrowWithHistory() async throws {
            let history = Self.items(turns: 60)
            let tail = Array(history.suffix(history.count / 10))
            // Use the same Markdown, IDs and ordering at the live end of both histories. Measure
            // the long history first so warmed Markdown from the short sample cannot help it.
            let long = try await countRevealWork(turns: 60, source: history)
            let short = try await countRevealWork(turns: 6, source: tail)
            XCTAssertGreaterThanOrEqual(long.rows, short.rows * 8, "The long fixture must expose its history to the renderer")
            XCTAssertEqual(long.viewport.width, short.viewport.width, accuracy: 0.5)
            XCTAssertEqual(long.viewport.height, short.viewport.height, accuracy: 0.5)
            // The short history is small enough for exact layout, which builds every row. The long one
            // must stay lazy and build only what is near the viewport.
            XCTAssertTrue(TranscriptRowStackPolicy.usesExactLayout(rowCount: short.rows))
            XCTAssertFalse(TranscriptRowStackPolicy.usesExactLayout(rowCount: long.rows))
            XCTAssertGreaterThan(short.built, long.built)
            XCTAssertGreaterThan(short.measured, long.measured)
            XCTAssertLessThanOrEqual(long.built, 10)
            XCTAssertLessThanOrEqual(long.measured, 10)
        }

        /// Reproduce a settled, tool-heavy transcript, including stored summaries, expandable
        /// results and a specialized route. Keep the window hidden and dispatch through AppKit.
        private static func collapsedToolResult(_ index: Int) -> AgentChatItem {
            let read = index.isMultiple(of: 4)
            let name = read ? "read_file" : "list_files"
            let title = read ? "Read File" : "List Files"
            let subtitle = read ? "Fixture\(index).swift • Lines 1-20 of 80" : "Fixture directory \(index) • 12 entries"
            let raw = index % 4 == 1 ? """
            {"status":"success","summary":"\(subtitle)","entries":["File.swift","Model.swift","View.swift"]}
            """ : """
            {"summary_only":true,"status":"success","summary_text":"\(subtitle)","render_summary":{"schema_version":1,"tool_name":"\(name)","title":"\(title)","subtitle":"\(subtitle)","status":"success"}}
            """
            return AgentChatItem(
                id: id(index), timestamp: Date(timeIntervalSince1970: 1_800_000_000 + Double(index)),
                kind: .toolResult, text: raw, toolName: name, toolInvocationID: id(index + 500),
                toolArgsJSON: #"{"path":"Sources/Fixture\#(index)"}"#, toolResultJSON: raw,
                toolIsError: false, sequenceIndex: index
            )
        }

        func testCollapsedToolCardScrollTraversal() async throws {
            try XCTSkipUnless(ProcessInfo.processInfo.environment["RPCE_RUN_SCALE_TESTS"] == "1")
            let source = (0 ..< 240).map { Self.collapsedToolResult($0) }
            let tail = AgentChatItem(
                id: Self.id(source.count), timestamp: Date(timeIntervalSince1970: 1_800_000_240),
                kind: .assistant, text: "Finished listing fixture directories.", sequenceIndex: source.count
            )
            let recorder = Recorder()
            var headers: [Date: Int] = [:]
            let oldSink = AgentTranscriptTailRenderProbe.sink
            let oldHeader = ToolCardHeaderProbe.sink
            AgentTranscriptTailRenderProbe.sink = { recorder.receive($0) }
            ToolCardHeaderProbe.sink = { date in
                if let date { headers[date, default: 0] += 1 }
            }
            defer {
                AgentTranscriptTailRenderProbe.sink = oldSink
                ToolCardHeaderProbe.sink = oldHeader
            }
            let fixture = try await makeFixture(
                turns: 1, recorder: recorder, mount: .uncompressed, sourceItems: source + [tail], isRunning: false
            )
            defer {
                fixture.window.contentView = nil
                fixture.window.close()
            }
            XCTAssertEqual(fixture.store.snapshot.renderEntries?.entries.count(where: { $0.item?.kind == .toolResult }), source.count)
            let started = ProcessInfo.processInfo.systemUptime
            fixture.window.contentView = fixture.host
            // AppKit may replace its first clip during the initial layout. Wait
            // for the current tail and clip to agree before moving the document.
            await Self.runLoopTurn()
            try await wait(fixture, seconds: 15, gate: "mounted idle transcript tail") {
                recorder.attached(tail.id, window: fixture.window).contains { $0.enclosingScrollView != nil }
            }
            var transcriptScrollView: NSScrollView?
            var observedBottom: RevealViewport?
            var stableSince = ProcessInfo.processInfo.systemUptime
            let diagnostic = {
                "tailViews=\(recorder.attached(tail.id, window: fixture.window).count) " +
                    "lastViewport=\(String(describing: observedBottom)) bottomGap=\(String(describing: observedBottom?.bottomGap))"
            }
            try await wait(fixture, seconds: 15, gate: "initial bottom anchor", diagnostics: diagnostic) {
                guard let view = recorder.attached(tail.id, window: fixture.window).first(where: { !$0.visibleRect.isEmpty }),
                      let scroll = view.enclosingScrollView,
                      let viewport = RevealViewport(scrollView: scroll, window: fixture.window)
                else {
                    observedBottom = nil
                    return false
                }
                if viewport != observedBottom {
                    observedBottom = viewport
                    stableSince = ProcessInfo.processInfo.systemUptime
                }
                guard abs(viewport.bottomGap) <= 32 else { return false }
                transcriptScrollView = scroll
                return ProcessInfo.processInfo.systemUptime - stableSince >= 0.4
            }
            let scrollView = try XCTUnwrap(transcriptScrollView)
            let mountMS = (ProcessInfo.processInfo.systemUptime - started) * 1000
            let viewport = try XCTUnwrap(RevealViewport(scrollView: scrollView, window: fixture.window))
            let document = try XCTUnwrap(scrollView.documentView)
            let clip = scrollView.contentView
            let awayFromBottom: CGFloat = document.isFlipped ? -1 : 1
            let bytes = try JSONEncoder().encode(source).count
            let mounted = headers.count
            let began = ProcessInfo.processInfo.systemUptime
            var latencies: [Double] = []
            var threadMS: [Double] = []
            var distance: CGFloat = 0
            func traverse(_ laps: Int) async throws {
                for _ in 0 ..< laps {
                    for direction in [awayFromBottom, -awayFromBottom] {
                        let startY = clip.bounds.minY
                        for _ in 0 ..< source.count {
                            let origin = clip.bounds.origin
                            let minY = document.bounds.minY
                            let maxY = max(minY, document.bounds.maxY - clip.bounds.height)
                            let targetY = min(max(origin.y + direction * floor(clip.bounds.height / 2), minY), maxY)
                            guard abs(targetY - origin.y) > 1 else { break }
                            let stepStarted = ProcessInfo.processInfo.systemUptime
                            let cpu = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
                            clip.scroll(to: NSPoint(x: origin.x, y: targetY))
                            scrollView.reflectScrolledClipView(clip)
                            await withCheckedContinuation { continuation in
                                CFRunLoopPerformBlock(CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue) {
                                    continuation.resume()
                                }
                                CFRunLoopWakeUp(CFRunLoopGetMain())
                            }
                            fixture.host.layoutSubtreeIfNeeded()
                            threadMS.append(Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - cpu) / 1_000_000)
                            latencies.append((ProcessInfo.processInfo.systemUptime - stepStarted) * 1000)
                        }
                        let displacement = (clip.bounds.minY - startY) * direction
                        distance += displacement
                        XCTAssertGreaterThan(displacement, viewport.viewportSize.height * 4)
                        let final = try XCTUnwrap(RevealViewport(scrollView: scrollView, window: fixture.window))
                        let edge = direction > 0 ? final.documentBounds.maxY - final.visible.maxY : final.visible.minY - final.documentBounds.minY
                        XCTAssertLessThanOrEqual(abs(edge), 2)
                        XCTAssertEqual(fixture.state.agentModeViewModel.ui.runInteraction.snapshot.runState, .completed)
                    }
                }
            }
            try await traverse(2)
            let elapsed = ProcessInfo.processInfo.systemUptime - began
            XCTAssertFalse(fixture.window.isVisible)
            XCTAssertEqual(source.count(where: { recorder.bodies[$0.id] != nil }), source.count)
            XCTAssertEqual(source.count(where: { headers[$0.timestamp] != nil }), source.count)
            let ordered = latencies.sorted()
            let cpu = threadMS.sorted()
            let worst = try XCTUnwrap(cpu.last)
            // Catch multi-second layout loops without turning machine load or
            // descheduling into a wall-clock performance gate.
            XCTAssertLessThan(worst, 1000, "One scroll step consumed a full second on the main thread")
            print("COLLAPSED_TOOL_SCROLL rows=\(source.count) bytes=\(bytes) viewport=\(viewport.viewportSize) steps=\(ordered.count) distance=\(distance) mountMS=\(mountMS) mounted=\(mounted) elapsed=\(elapsed) headers=\(headers.count)/\(headers.values.reduce(0, +)) bodies=\(recorder.bodies.values.reduce(0, +)) p50MS=\(ordered[ordered.count / 2]) p95MS=\(ordered[ordered.count * 95 / 100]) maxMS=\(ordered.last ?? 0) threadMS=\(cpu.reduce(0, +)) p50CPU=\(cpu[cpu.count / 2]) p95CPU=\(cpu[cpu.count * 95 / 100]) maxCPU=\(worst) cache=\(ToolCardProjectionCache.shared.metricsSnapshot())")
        }

        /// Issue #2105 reproduces with a few hundred retained tool results but only a few dozen
        /// visible entries. Resize the same settled view before scrolling across dissimilar rows.
        func testScrollingSettledTranscriptKeepsDocumentHeightConstant() async throws {
            let source = Self.transcriptItems()
            let recorder = Recorder()
            AgentTranscriptTailRenderProbe.sink = { recorder.receive($0) }
            let fixture = try await makeFixture(
                turns: Self.toolCounts.count, recorder: recorder, mount: .restored,
                viewportHeight: 860, sourceItems: source, isRunning: false
            )
            let window = fixture.window
            defer {
                window.contentView = nil
                window.close()
            }
            let snapshot = fixture.store.snapshot
            let entries = try XCTUnwrap(snapshot.renderEntries?.entries.count)
            XCTAssertTrue(TranscriptRowStackPolicy.usesExactLayout(rowCount: entries))
            let toolResults = fixture.state.agentModeViewModel.activeSession?.transcript.allActivities.filter { $0.itemKind == .toolResult } ?? []
            XCTAssertEqual(toolResults.count, 278)
            XCTAssertEqual(Set(toolResults.compactMap { $0.toolExecution?.toolName }), Set(Self.toolNames))
            XCTAssertTrue(toolResults.allSatisfy { $0.toolExecution?.resultJSON?.contains("summary_only") == true })
            XCTAssertGreaterThanOrEqual(snapshot.presentation.visibleBlocks.count(where: { $0.kind == .standaloneTool }), 8)

            let last = try XCTUnwrap(source.last?.id)
            window.contentView = fixture.host
            var sizes: [CGFloat] = []
            var transcript: NSScrollView?
            for width: CGFloat in [1250, 840, 1250] {
                window.setContentSize(NSSize(width: width, height: 860))
                var previous: RevealViewport?
                var lastChange = ProcessInfo.processInfo.systemUptime
                try await wait(fixture, seconds: 15, gate: "settled mixed transcript at \(width)") {
                    guard let scroll = recorder.attached(last, window: window).first?.enclosingScrollView,
                          let viewport = RevealViewport(scrollView: scroll, window: window) else { return false }
                    let now = ProcessInfo.processInfo.systemUptime
                    if viewport != previous {
                        previous = viewport
                        lastChange = now
                    }
                    if sizes.isEmpty, abs(viewport.bottomGap) > 32 { return false }
                    transcript = scroll
                    return now - lastChange >= 0.5
                }
                let scrollView = try XCTUnwrap(transcript)
                let viewport = try XCTUnwrap(previous)
                let height = viewport.documentBounds.height
                XCTAssertGreaterThan(height, viewport.viewportSize.height * 3)
                sizes.append(height)
                try await traverseMixedRows(scrollView, height: height, entries: entries)
            }
            XCTAssertGreaterThan(sizes[1], sizes[0], "Narrower text must wrap onto additional lines")
            XCTAssertEqual(sizes[2], sizes[0], accuracy: 1, "Returning to the original width must restore the document height")
        }

        private func traverseMixedRows(_ scrollView: NSScrollView, height: CGFloat, entries: Int) async throws {
            let document = try XCTUnwrap(scrollView.documentView)
            let isFlipped = document.isFlipped
            var heights = height ... height
            var worstStep: UInt64 = 0
            var steps = 0
            for delta in [60, -60] {
                let towardMin = (delta > 0) == isFlipped
                func gap() -> CGFloat {
                    let visible = scrollView.documentVisibleRect
                    return towardMin ? visible.minY - document.bounds.minY : document.bounds.maxY - visible.maxY
                }
                let initial = gap()
                try sendWheel(0, phase: .began, to: scrollView)
                while gap() > 1, steps < 2000 {
                    let start = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
                    try sendWheel(delta, phase: .changed, to: scrollView)
                    await Self.runLoopTurn()
                    worstStep = max(worstStep, clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - start)
                    // Give AppKit idle time to prefetch between wheel events.
                    try await Task.sleep(for: .milliseconds(4))
                    let updated = document.bounds.height
                    heights = min(heights.lowerBound, updated) ... max(heights.upperBound, updated)
                    steps += 1
                }
                try sendWheel(0, phase: .ended, to: scrollView)
                await Self.runLoopTurn()
                XCTAssertLessThanOrEqual(abs(gap()), 1, "The wheel gesture did not reach its edge")
                XCTAssertGreaterThan(initial - gap(), scrollView.contentSize.height, "The transcript must actually move")
            }
            print("TRANSCRIPT_SCROLL entries=\(entries) width=\(scrollView.contentSize.width) heights=\(heights) steps=\(steps) worstCPUms=\(Double(worstStep) / 1_000_000)")
            XCTAssertLessThan(steps, 2000)
            XCTAssertEqual(heights.lowerBound, height, accuracy: 1)
            XCTAssertEqual(heights.upperBound, height, accuracy: 1)
            XCTAssertLessThan(worstStep, 1_000_000_000, "One wheel event consumed a second of main-thread CPU")
        }

        func testGrowingPastExactLayoutLimitKeepsSelectedRowMounted() async throws {
            let limit = TranscriptRowStackPolicy.exactLayoutRowLimit
            let selected = limit - 1
            let source = (0 ... limit).map { index in
                AgentChatItem(
                    id: Self.id(index), timestamp: Date(timeIntervalSince1970: 1_800_000_000 + Double(index)),
                    kind: .user, text: index == selected ? Self.rich(index) : "Row \(index)", sequenceIndex: index
                )
            }
            let recorder = Recorder()
            AgentTranscriptTailRenderProbe.sink = { recorder.receive($0) }
            let fixture = try await makeFixture(
                turns: 1, recorder: recorder, mount: .uncompressed, sourceItems: Array(source.prefix(limit)), isRunning: false
            )
            defer {
                fixture.window.contentView = nil
                fixture.window.close()
            }
            let collapsed = revealSnapshot(from: fixture.store.snapshot, source: Array(source.prefix(limit)), expanded: false)
            fixture.store.update(collapsed)
            fixture.window.contentView = fixture.host
            let id = source[selected].id
            XCTAssertEqual(fixture.store.snapshot.renderEntries?.entries.count, limit)
            // Select in the visible tail after the native scroll has finished
            // revealing it. A measured offscreen text view can still be recycled.
            var stable = 0
            try await wait(fixture, seconds: 15, gate: "visible selection witness") {
                guard self.hasRichWitness(id, in: fixture),
                      let view = recorder.attached(id, window: fixture.window).first,
                      let scroll = view.enclosingScrollView,
                      let viewport = RevealViewport(scrollView: scroll, window: fixture.window),
                      viewport.bottomGap <= 31, !view.visibleRect.isEmpty
                else {
                    stable = 0
                    return false
                }
                stable += 1
                return stable >= 3
            }
            let view = try XCTUnwrap(recorder.attached(id, window: fixture.window).first)
            let range = NSRange(location: 1, length: 4)
            view.setSelectedRange(range)
            let next = revealSnapshot(from: collapsed, source: source, expanded: false)
            XCTAssertEqual(next.renderEntries?.entries.count, limit + 1)
            fixture.store.update(next)
            let last = try XCTUnwrap(source.last?.id)
            try await wait(fixture, seconds: 15, gate: "mounted overflow row") {
                recorder.bodies[last] != nil
            }
            XCTAssertTrue(recorder.attached(id, window: fixture.window).contains { $0 === view })
            XCTAssertEqual(view.selectedRange(), range)

            let older = AgentChatItem(
                id: Self.id(limit + 5), timestamp: Date(timeIntervalSince1970: 1_799_999_999),
                kind: .user, text: "Older request", sequenceIndex: 0
            )
            var earlier = [older] + source
            earlier[earlier.count - 1].text = "History visible"
            let revealed = revealSnapshot(from: next, source: earlier, expanded: true)
            fixture.store.update(revealed)
            try await wait(fixture, seconds: 15, gate: "prepended history without remount") {
                recorder.latestBody[last] == "History visible"
            }
            XCTAssertTrue(recorder.attached(id, window: fixture.window).contains { $0 === view })
            XCTAssertEqual(view.selectedRange(), range)
        }

        private static let toolNames = ["read_file", "apply_edits", "file_search", "bash", "agent_explore", "get_file_tree", "file_actions"]
        /// Tool results per turn. The final turn's newest results stay presented as standalone cards.
        private static let toolCounts = [75, 27, 90, 36, 19, 7, 24]

        private func sendWheel(_ deltaY: Int, phase: CGScrollPhase, to scrollView: NSScrollView) throws {
            let event = try XCTUnwrap(CGEvent(
                scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: Int32(deltaY), wheel2: 0, wheel3: 0
            ))
            event.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
            event.setIntegerValueField(.scrollWheelEventScrollPhase, value: Int64(phase.rawValue))
            try scrollView.scrollWheel(with: XCTUnwrap(NSEvent(cgEvent: event)))
        }

        private static func runLoopTurn() async {
            await withCheckedContinuation { continuation in
                CFRunLoopPerformBlock(CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue) {
                    continuation.resume()
                }
                CFRunLoopWakeUp(CFRunLoopGetMain())
            }
        }

        /// Long requests and answers around runs of collapsed tool results, as a restored session has them.
        private static func transcriptItems() -> [AgentChatItem] {
            var items: [AgentChatItem] = []
            func append(_ kind: AgentChatItemKind, _ text: String, tool: String? = nil) {
                let index = items.count
                items.append(AgentChatItem(
                    id: id(index), timestamp: Date(timeIntervalSince1970: 1_800_000_000 + Double(index)), kind: kind, text: text,
                    toolName: tool, toolInvocationID: tool.map { _ in id(100_000 + index) },
                    toolResultJSON: tool.map { summaryJSON(tool: $0, index: index) },
                    toolIsError: tool.map { _ in false }, sequenceIndex: index
                ))
            }
            for (turn, toolCount) in toolCounts.enumerated() {
                append(.user, paragraphs([7, 2, 4, 3, 1, 1, 2][turn]))
                append(.assistant, "Reading the synthetic sources first.")
                for tool in 0 ..< toolCount {
                    if tool > 0, tool % 25 == 0 { append(.assistant, "Checked another group of synthetic files.") }
                    append(.toolResult, "", tool: toolNames[(turn + tool) % toolNames.count])
                }
                append(.assistant, paragraphs([14, 9, 12, 8, 5, 4, 10][turn]))
            }
            return items
        }

        private static func paragraphs(_ count: Int) -> String {
            (0 ..< count).map { index in
                "Synthetic paragraph \(index). " + String(repeating: "The placement of this row depends on its height. ", count: 3 + index * 5 % 9)
            }.joined(separator: "\n\n")
        }

        private static func summaryJSON(tool: String, index: Int) -> String {
            """
            {"status":"success","summary_only":true,"render_summary":{"schema_version":1,"tool_name":"\(tool)","title":"Synthetic \(tool)","subtitle":"Synthetic\(index).swift","status":"success"}}
            """
        }

        private struct RevealViewport: Equatable {
            let clipViewID: ObjectIdentifier
            let documentID: ObjectIdentifier
            let visible: NSRect
            let documentBounds: NSRect
            let viewportSize: NSSize
            let isFlipped: Bool

            var bottomGap: CGFloat {
                isFlipped ? documentBounds.maxY - visible.maxY : visible.minY - documentBounds.minY
            }

            @MainActor
            init?(scrollView: NSScrollView, window: NSWindow) {
                let clip = scrollView.contentView
                guard clip.window === window, let document = scrollView.documentView,
                      document.window === window else { return nil }
                let visible = scrollView.documentVisibleRect
                guard !visible.isEmpty else { return nil }
                clipViewID = ObjectIdentifier(clip)
                documentID = ObjectIdentifier(document)
                self.visible = visible
                documentBounds = document.bounds
                viewportSize = clip.bounds.size
                isFlipped = document.isFlipped
            }
        }

        private struct RevealProgress: Equatable {
            let viewport: RevealViewport
            let hostLayouts: Int
            let renderEvents: Int
        }

        private func revealSnapshot(
            from initial: AgentTranscriptUISnapshot,
            source: [AgentChatItem],
            expanded: Bool = true
        ) -> AgentTranscriptUISnapshot {
            var snapshot = initial
            // Supply an intentionally uncompressed presentation. The production retention policy
            // can otherwise reduce 300 source messages to 64 rows before the host sees them.
            let blocks = source.map { item in
                AgentTranscriptRenderBlock(
                    id: item.id.uuidString, kind: item.kind == .user ? .request : .standaloneAssistant,
                    turnID: item.id, retentionTier: .full, rows: [item], isArchived: false
                )
            }
            let presentation = snapshot.presentation
            snapshot.presentationRevision += 1
            snapshot.presentation = .init(
                tabID: presentation.tabID, revision: presentation.revision + 1,
                visibleBlocks: blocks, workingBlocks: blocks,
                visibleRows: source, workingRows: source,
                isTranscriptWindowExpanded: expanded, bindingsHydrated: presentation.bindingsHydrated,
                hydratedPersistentBinding: presentation.hydratedPersistentBinding,
                hydratedBindingTransitionGeneration: presentation.hydratedBindingTransitionGeneration,
                metadata: presentation.metadata
            )
            snapshot.renderEntries = .init(
                blocks: blocks,
                recentAssistantItemIDs: presentation.metadata.recentAssistantItemIDs
            )
            return snapshot
        }

        private func countRevealWork(
            turns: Int, source: [AgentChatItem]
        ) async throws -> (rows: Int, built: Int, measured: Int, viewport: NSSize) {
            let recorder = Recorder()
            AgentTranscriptTailRenderProbe.sink = { recorder.receive($0) }
            defer { AgentTranscriptTailRenderProbe.sink = nil }
            let fixture = try await makeFixture(turns: turns, recorder: recorder, mount: .uncompressed, sourceItems: source)
            defer {
                fixture.window.contentView = nil
                fixture.window.close()
            }
            let last = try XCTUnwrap(fixture.source.last?.id)
            XCTAssertNil(recorder.bodies[last])
            XCTAssertEqual(fixture.store.snapshot.presentation.visibleRows.map(\.id), source.map(\.id))
            let hiddenBodies = recorder.bodies.count
            let hiddenMeasurements = recorder.measuredRowCount
            recorder.bodies = [:]
            recorder.counts = [:]
            // Measure both histories at the window's final size from the first layout.
            // Intrinsic sizing can change the lazy stack's estimates after the tail appears.
            fixture.window.contentView = fixture.host
            // Let AppKit commit the mount before the readiness probes drive layout.
            await withCheckedContinuation { continuation in
                CFRunLoopPerformBlock(CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue) {
                    continuation.resume()
                }
                CFRunLoopWakeUp(CFRunLoopGetMain())
            }
            var lastProgressAt = ProcessInfo.processInfo.systemUptime
            var tailWasAttached = false
            var witnessedScrollView: NSScrollView?
            var lastViewport: RevealViewport?
            var lastTailFrame: NSRect?
            let diagnostics = {
                let quietAgeMS = Int((ProcessInfo.processInfo.systemUptime - lastProgressAt) * 1000)
                return [
                    "turns=\(turns)",
                    "tailBodyObserved=\(recorder.bodies[last] != nil)",
                    "tailWasAttached=\(tailWasAttached)",
                    "tailWasVisible=\(witnessedScrollView != nil)",
                    "tailFrameInClipAtReveal=\(lastTailFrame.map { NSStringFromRect($0) } ?? "n/a")",
                    "visible=\(lastViewport.map { NSStringFromRect($0.visible) } ?? "n/a")",
                    "document=\(lastViewport.map { NSStringFromRect($0.documentBounds) } ?? "n/a")",
                    "bottomGap=\(lastViewport.map { String(describing: $0.bottomGap) } ?? "n/a")",
                    "hostLayouts=\(fixture.host.layouts)",
                    "renderEvents=\(recorder.serial)",
                    "built=\(recorder.bodies.count)",
                    "measured=\(recorder.measuredRowCount)",
                    "quietAgeMS=\(witnessedScrollView != nil ? String(quietAgeMS) : "n/a")"
                ].joined(separator: " ")
            }
            try await wait(fixture, seconds: 8, gate: "revealed tail", diagnostics: diagnostics) {
                let tailViews = recorder.attached(last, window: fixture.window)
                tailWasAttached = tailWasAttached || !tailViews.isEmpty
                guard recorder.bodies[last] != nil else { return false }
                for tailView in tailViews {
                    guard let scrollView = tailView.enclosingScrollView,
                          let viewport = RevealViewport(scrollView: scrollView, window: fixture.window)
                    else { continue }
                    let clip = scrollView.contentView
                    let tailFrame = clip.convert(tailView.bounds, from: tailView)
                    lastViewport = viewport
                    lastTailFrame = tailFrame
                    if !clip.bounds.intersection(tailFrame).isEmpty {
                        witnessedScrollView = scrollView
                        return true
                    }
                }
                return false
            }
            let scrollView = try XCTUnwrap(witnessedScrollView)

            // The native document includes the bottom clearance. Its edge should align with the clip.
            let document = try XCTUnwrap(scrollView.documentView as? AppKitTranscriptDocumentView)
            let pixel = 1 / fixture.window.backingScaleFactor
            var previousProgress: RevealProgress?
            try await wait(fixture, seconds: 8, gate: "settled reveal work", diagnostics: diagnostics) {
                let now = ProcessInfo.processInfo.systemUptime
                let viewport = RevealViewport(scrollView: scrollView, window: fixture.window)
                lastViewport = viewport
                guard let viewport, scrollView.documentView === document,
                      document.followState.isFollowingLiveBottom, abs(viewport.bottomGap) <= pixel
                else {
                    previousProgress = nil
                    lastProgressAt = now
                    return false
                }
                let progress = RevealProgress(
                    viewport: viewport, hostLayouts: fixture.host.layouts, renderEvents: recorder.serial
                )
                // Keep all counts since mount, including repeated work while layout converges.
                if progress != previousProgress {
                    previousProgress = progress
                    lastProgressAt = now
                }
                // Include the 300 ms restore deadline and the programmatic settle pass.
                return now - lastProgressAt >= 0.4
            }
            let viewport = try XCTUnwrap(previousProgress).viewport.viewportSize
            let rows = try XCTUnwrap(fixture.store.snapshot.renderEntries?.entries.count)
            let built = recorder.bodies.count
            let measured = recorder.measuredRowCount
            let sizes = recorder.counts.values.reduce(0) { $0 + ($1["size"] ?? 0) }
            let bodyCalls = recorder.bodies.values.reduce(0, +)
            print("TRANSCRIPT_REVEAL turns=\(turns) rows=\(rows) hiddenBuilt=\(hiddenBodies) hiddenMeasured=\(hiddenMeasurements) built=\(built) measured=\(measured) bodyCalls=\(bodyCalls) sizeCalls=\(sizes)")
            return (rows, built, measured, viewport)
        }

        func testRowBoundaryKeepsNativeIdentitySelectionAndDeliversChangedInputs() async throws {
            let oldAutoStart = GlobalSettingsStore.shared.mcpAutoStart()
            GlobalSettingsStore.shared.setMCPAutoStart(false, commit: false)
            defer { GlobalSettingsStore.shared.setMCPAutoStart(oldAutoStart, commit: false)
                AgentTranscriptTailRenderProbe.sink = nil
            }
            let recorder = Recorder()
            AgentTranscriptTailRenderProbe.sink = { recorder.receive($0) }
            let fixture = try await makeFixture(turns: 10, recorder: recorder, viewportHeight: 2600)
            defer { fixture.window.contentView = nil
                fixture.window.close()
            }
            let userID = fixture.source[45].id
            let openerID = fixture.source[46].id
            let tailID = fixture.source[49].id
            try await wait(fixture, seconds: 60, gate: "selection witness") { self.hasRichWitness(userID, in: fixture) }
            try await calibrateNativeUpdate(fixture, rowID: userID)
            var warmTail = try XCTUnwrap(fixture.store.snapshot.presentation.visibleRows.first { $0.id == tailID })
            warmTail.text += " SELECTION_WARMUP"
            var warm = replacing(warmTail, in: fixture.store.snapshot)
            warm.runtimeFooterByItemID[tailID] = .init(itemID: tailID, anchorDate: warmTail.timestamp, completedDate: nil, statusText: "Warm-up status")
            fixture.store.update(warm)
            try await wait(fixture, seconds: 5, gate: "selection tail warm-up") {
                recorder.footers[tailID] == "Warm-up status" && recorder.attached(tailID, window: fixture.window).contains { $0.string.contains("SELECTION_WARMUP") }
            }
            var lastSerial = recorder.serial
            var quietSince = ProcessInfo.processInfo.systemUptime
            try await wait(fixture, seconds: 5, gate: "selection setup quiet window") {
                if lastSerial != recorder.serial {
                    lastSerial = recorder.serial
                    quietSince = ProcessInfo.processInfo.systemUptime
                }
                return ProcessInfo.processInfo.systemUptime - quietSince >= 0.22
            }
            let view = try XCTUnwrap(recorder.attached(userID, window: fixture.window).first)
            let selection = NSRange(location: 8, length: 12)
            view.setSelectedRange(selection)
            let originalStorage = view.attributedString()
            var tail = try XCTUnwrap(fixture.store.snapshot.presentation.visibleRows.first { $0.id == tailID })
            tail.text += " SELECTION_TAIL"
            var next = replacing(tail, in: fixture.store.snapshot)
            next.runtimeFooterByItemID[tailID] = .init(itemID: tailID, anchorDate: tail.timestamp, completedDate: nil, statusText: "Selection status")
            recorder.bodies = [:]
            recorder.counts = [:]
            fixture.store.update(next)
            try await wait(fixture, seconds: 5, gate: "tail text and status") {
                recorder.footers[tailID] == "Selection status" && recorder.attached(tailID, window: fixture.window).contains { $0.string.contains("SELECTION_TAIL") }
            }
            XCTAssertTrue(recorder.attached(userID, window: fixture.window).contains { $0 === view })
            XCTAssertEqual(view.selectedRange(), selection)
            XCTAssertTrue(view.attributedString().isEqual(to: originalStorage))
            XCTAssertTrue(recorder.bodies.allSatisfy { $0.key == tailID || $0.value == 0 }, "Non-tail calls: \(recorder.bodies.filter { $0.key != tailID })")
            XCTAssertEqual(recorder.counts[userID]?["update", default: 0] ?? 0, 0)
            var user = try XCTUnwrap(next.presentation.visibleRows.first { $0.id == userID })
            user.text += " CHANGED_USER_INPUT"
            next = replacing(user, in: next)
            fixture.store.update(next)
            try await wait(fixture, seconds: 5, gate: "changed stable user input") {
                recorder.attached(userID, window: fixture.window).contains { $0.string.contains("CHANGED_USER_INPUT") }
            }
            XCTAssertGreaterThan(recorder.bodies[userID, default: 0], 0)
            next.presentationRevision += 1
            next.runtimeFooterByItemID[openerID] = .init(itemID: openerID, anchorDate: user.timestamp, completedDate: nil, statusText: "Changed stable footer")
            fixture.store.update(next)
            try await wait(fixture, seconds: 5, gate: "changed stable footer") { recorder.footers[openerID] == "Changed stable footer" }
            XCTAssertGreaterThan(recorder.bodies[openerID, default: 0], 0)
        }

        func testRowBoundaryAccountsForPayloadActionsAndOpaqueLoginCallbacks() async throws {
            let oldAutoStart = GlobalSettingsStore.shared.mcpAutoStart()
            GlobalSettingsStore.shared.setMCPAutoStart(false, commit: false)
            defer { GlobalSettingsStore.shared.setMCPAutoStart(oldAutoStart, commit: false) }
            let fixture = try await makeFixture(turns: 10, recorder: Recorder())
            defer { fixture.window.contentView = nil
                fixture.window.close()
            }
            let vm = fixture.state.agentModeViewModel
            func row(item: AgentChatItem, run: AgentRunInteractionUISnapshot, payload: String? = nil, revision: Int = 0) -> AgentTranscriptRow {
                AgentTranscriptRow(
                    inputs: .init(
                        item: item, isMostRecentEditBubble: false, windowID: fixture.state.windowID,
                        workspaceID: fixture.state.workspaceManager.activeWorkspaceID, tabID: fixture.tabID,
                        suppressAskUserTranscriptUI: false, activeContextBuilderCallID: nil, activeContextBuilderResultID: nil,
                        rawToolResultPayload: payload, rawToolResultPayloadRenderRevision: revision, cancelRunID: run.activeRunID,
                        handoffDefaults: AgentRowHandoffDefaults(from: run), runtimeFooter: nil, autoExpandEnabled: true,
                        liveBashExecution: nil, approvalVisible: false
                    ),
                    agentModeVM: vm,
                    promptManager: fixture.state.promptManager,
                    contextBuilderAgentVM: fixture.state.contextBuilderAgentViewModel,
                    codexManagedLoginAction: nil
                )
            }
            let item = fixture.source[0]
            var run = vm.ui.runInteraction.snapshot
            run.canForkCurrentSession = true
            let original = row(item: item, run: run)
            XCTAssertEqual(original, row(item: item, run: run))
            var statusChangedRun = run
            statusChangedRun.runningStatusText = "Streaming status update…"
            XCTAssertEqual(original, row(item: item, run: statusChangedRun), "Streaming status updates must not break row equality")
            XCTAssertNotEqual(original, row(item: item, run: run, payload: "new raw result", revision: 1))
            XCTAssertNotEqual(original, row(item: fixture.source[5], run: run))
            var changedRun = run
            changedRun.selectedModelRaw = "changed-model"
            XCTAssertNotEqual(original, row(item: item, run: changedRun))
            XCTAssertEqual(row(item: item, run: changedRun).handoffConfig?.defaultModelRaw, "changed-model")
            let config = try XCTUnwrap(original.handoffConfig)
            XCTAssertEqual(config.itemID, item.id)
            XCTAssertEqual(config.windowID, fixture.state.windowID)
            let payload = await config.buildPayloadForClipboard()
            XCTAssertTrue(payload.contains("Turn 0 rich request"))
            XCTAssertFalse(payload.contains("Turn 1 rich request"), "The handoff callback must retain the exact row cutoff")
            let opaque = AgentTranscriptRow(
                inputs: original.inputs,
                agentModeVM: vm,
                promptManager: fixture.state.promptManager,
                contextBuilderAgentVM: fixture.state.contextBuilderAgentViewModel,
                codexManagedLoginAction: .init(ownerID: ObjectIdentifier(vm), browser: { _ in throw Refused.providerLaunch }, deviceCode: { _ in throw Refused.providerLaunch })
            )
            XCTAssertEqual(opaque, opaque, "Action identity must be reflexive")
            var callbackInvocations = 0
            let newAction = CodexManagedLoginAction(
                ownerID: ObjectIdentifier(vm),
                revision: 1,
                browser: { _ in callbackInvocations += 1
                    return true
                },
                deviceCode: { _ in false }
            )
            let replaced = AgentTranscriptRow(
                inputs: original.inputs,
                agentModeVM: vm,
                promptManager: fixture.state.promptManager,
                contextBuilderAgentVM: fixture.state.contextBuilderAgentViewModel,
                codexManagedLoginAction: newAction
            )
            XCTAssertNotEqual(opaque, replaced)
            let authenticated = try await XCTUnwrap(replaced.codexManagedLoginAction).browser { _ in }
            XCTAssertTrue(authenticated)
            XCTAssertEqual(callbackInvocations, 1)
        }

        func testRowBoundaryIsolatesSettledErrorsAndUnrelatedBashUpdates() async throws {
            let oldAutoStart = GlobalSettingsStore.shared.mcpAutoStart()
            GlobalSettingsStore.shared.setMCPAutoStart(false, commit: false)
            defer { GlobalSettingsStore.shared.setMCPAutoStart(oldAutoStart, commit: false)
                AgentTranscriptTailRenderProbe.sink = nil
            }
            let recorder = Recorder()
            AgentTranscriptTailRenderProbe.sink = { recorder.receive($0) }
            // Seed the live session itself. Otherwise an asynchronous publication can replace
            // the synthetic errors and Bash row with the original history during the probe.
            var source = Self.items(turns: 10)
            source[46].kind = .error
            source[46].text = "Ordinary settled error"
            source[47].kind = .error
            source[47].text = CodexManagedAuthRecoveryClassifier.manualLoginGuidanceMessage
            source[48].toolName = "bash"
            source[48].toolArgsJSON = "{}"
            source[48].toolResultJSON = "{\"output\":\"initial\",\"isRunning\":true}"
            // The Bash card reads the live execution from its environment. SwiftUI
            // can update that child without rebuilding the enclosing message bubble.
            let bashID = source[48].id
            var renderedOutput: String?
            let previousProbe = BashResultCard.outputProbe
            BashResultCard.outputProbe = { id, output in
                if id == bashID { renderedOutput = output }
            }
            defer { BashResultCard.outputProbe = previousProbe }
            let fixture = try await makeFixture(turns: 10, recorder: recorder, viewportHeight: 2600, sourceItems: source)
            defer { fixture.window.contentView = nil
                fixture.window.close()
            }
            let userID = fixture.source[45].id
            let tailID = fixture.source[49].id
            let ordinaryID = fixture.source[46].id
            let loginID = fixture.source[47].id
            try await wait(fixture, seconds: 60, gate: "rich native witness") { self.hasRichWitness(userID, in: fixture) }
            try await wait(fixture, seconds: 5, gate: "settled error and bash bodies") {
                recorder.latestBody[ordinaryID] == "Ordinary settled error" && recorder.latestBody[loginID] == CodexManagedAuthRecoveryClassifier.manualLoginGuidanceMessage
                    && recorder.bodies[bashID, default: 0] > 0 && renderedOutput == "initial"
            }
            // A properly bound delayed save must not allocate another identity or replace
            // settled presentation rows. Exercise the same debounce path that exposed the
            // old duplicate-identity fixture, rather than relying on its scheduling timing.
            let vm = fixture.state.agentModeViewModel
            let session = vm.session(for: fixture.tabID)
            let binding = try XCTUnwrap(session.currentRestorationBindingToken)
            let beforeSave = fixture.store.snapshot
            session.isDirty = true
            vm.persistenceRuntime.scheduleSave(for: session)
            let save = try XCTUnwrap(session.saveDebounceTask)
            await save.value
            XCTAssertFalse(session.isDirty, "The scheduled save must actually complete")
            XCTAssertEqual(session.currentRestorationBindingToken, binding)
            XCTAssertEqual(fixture.store.snapshot, beforeSave, "Saving an existing binding must not republish settled rows")
            var serial = recorder.serial
            var quietSince = ProcessInfo.processInfo.systemUptime
            try await wait(fixture, seconds: 5, gate: "error fixture quiet window") {
                if serial != recorder.serial { serial = recorder.serial
                    quietSince = ProcessInfo.processInfo.systemUptime
                }
                return ProcessInfo.processInfo.systemUptime - quietSince >= 0.22
            }
            let next = fixture.store.snapshot
            let bash = try XCTUnwrap(next.presentation.visibleRows.first { $0.id == bashID })
            XCTAssertEqual(next.presentation.visibleRows.first { $0.id == ordinaryID }?.text, source[46].text)
            XCTAssertEqual(next.presentation.visibleRows.first { $0.id == loginID }?.text, source[47].text)
            // A projected conclusion is non-streaming. Editing it and copying it back
            // into the source would make the next delta start a different row.
            let tailIndex = try XCTUnwrap(session.items.firstIndex { $0.id == tailID })
            let tail = session.items[tailIndex]
            XCTAssertTrue(tail.isStreaming)
            let expectedText = tail.text + " BASH_AND_ERROR_TAIL"
            // Use the same owner for both changes. Updating the UI store alone lets a
            // pending view-model publication overwrite the probe before SwiftUI draws.
            session.setBashLiveExecution(.init(
                executionKey: "synthetic-bash",
                transcriptItemID: bashID,
                toolName: "bash",
                invocationID: bash.toolInvocationID,
                fallbackSignature: "synthetic",
                processID: nil,
                command: "printf synthetic",
                statusWord: "running",
                exitCode: nil,
                output: "updated output",
                isSummaryOnly: false,
                lastSignalAt: tail.timestamp
            ))
            recorder.bodies = [:]
            recorder.counts = [:]
            XCTAssertTrue(session.appendAssistantText(" BASH_AND_ERROR_TAIL", at: tailIndex))
            vm.refreshDerivedTranscriptState(for: session, reason: .liveMutation, publishActivePresentation: false)
            vm.updateBindingsFromSession(session)
            try await wait(fixture, seconds: 5, gate: "tail and Bash refresh", diagnostics: {
                let current = fixture.store.snapshot
                let live = current.activeBashLiveExecutionByItemID[bashID]?.executionKey
                return "tail rendered=\(recorder.latestBody[tailID] == expectedText), live=\(live ?? "none"), Bash output=\(renderedOutput ?? "none")"
            }) {
                recorder.latestBody[tailID] == expectedText && renderedOutput == "updated output"
                    && fixture.store.snapshot.activeBashLiveExecutionByItemID[bashID]?.output == "updated output"
            }
            XCTAssertEqual(recorder.bodies[ordinaryID, default: 0], 0)
            XCTAssertEqual(recorder.bodies[loginID, default: 0], 0)
            XCTAssertEqual(recorder.bodies[userID, default: 0], 0)
            XCTAssertEqual(recorder.counts[userID]?["update", default: 0] ?? 0, 0)

            // Exercise the normal source mutation, coalescer and VM publication path too.
            vm.streamRuntime.enqueueAssistantDelta(" NORMAL_VM_DELTA", session: session)
            vm.streamRuntime.flushPendingAssistantDelta(session)
            try await wait(fixture, seconds: 5, gate: "normal VM delta reaches attached native storage") {
                recorder.attached(tailID, window: fixture.window).contains { $0.string.contains("NORMAL_VM_DELTA") }
            }
            XCTAssertEqual(session.items.last?.id, tailID)
            XCTAssertEqual(session.items.last?.text, expectedText + " NORMAL_VM_DELTA")
        }

        private enum Workload: String {
            case richConclusion, shortNarration
            var projectedStreaming: Bool {
                self == .shortNarration
            }
        }

        private func hasRichWitness(_ id: UUID, in fixture: Fixture) -> Bool {
            fixture.recorder.bodies[id, default: 0] > 0 && fixture.recorder.attached(id, window: fixture.window).contains { view in
                view.string.contains("CODEMARK") && view.string.contains("TABLEMARK")
                    && view.lastMeasuredSize.width > 1 && view.lastMeasuredSize.height > 1 && containsTable(view)
            }
        }

        private func calibrateNativeUpdate(_ fixture: Fixture, rowID: UUID) async throws {
            let base = fixture.store.snapshot
            var changed = try XCTUnwrap(base.presentation.visibleRows.first { $0.id == rowID })
            changed.text = changed.text.replacingOccurrences(of: "CODEMARK", with: "CALIBRATED")
            let before = fixture.recorder.counts[rowID]?["update", default: 0] ?? 0
            var publications = 0
            let subscription = fixture.store.observeSnapshotsForTesting(emitCurrent: false) { _ in publications += 1 }
            defer { subscription.cancel() }
            publishSourceItem(changed, in: fixture)
            try await wait(fixture, seconds: 5, gate: "native positive control update and attached storage") {
                (fixture.recorder.counts[rowID]?["update", default: 0] ?? 0) > before
                    && fixture.recorder.attached(rowID, window: fixture.window).contains { $0.string.contains("CALIBRATED") && !$0.string.contains("CODEMARK") }
            }
            guard publications == 1 else { throw GateFailure(description: "control publications=\(publications), expected 1") }
            let original = try XCTUnwrap(base.presentation.visibleRows.first { $0.id == rowID })
            publishSourceItem(original, in: fixture)
            try await wait(fixture, seconds: 5, gate: "native positive control restoration") {
                self.hasRichWitness(rowID, in: fixture) && fixture.recorder.attached(rowID, window: fixture.window).allSatisfy { !$0.string.contains("CALIBRATED") }
            }
            guard publications == 2 else { throw GateFailure(description: "control restore publications=\(publications), expected 2") }
            print("TAIL_NATIVE_CONTROL passed updates=\((fixture.recorder.counts[rowID]?["update", default: 0] ?? 0) - before) publications=\(publications)")
        }

        private func publishSourceItem(_ item: AgentChatItem, in fixture: Fixture) {
            let vm = fixture.state.agentModeViewModel
            let session = vm.session(for: fixture.tabID)
            guard let index = session.items.firstIndex(where: { $0.id == item.id }) else { return }
            session.mutateItem(at: index) { $0 = item }
            vm.refreshDerivedTranscriptState(for: session, reason: .liveMutation)
            vm.updateBindingsFromSession(session)
        }

        /// Derive coherent variants from one production-built presentation, preserving every block identity.
        private func replacing(_ item: AgentChatItem, in base: AgentTranscriptUISnapshot) -> AgentTranscriptUISnapshot {
            func rows(_ rows: [AgentChatItem]) -> [AgentChatItem] {
                rows.map { $0.id == item.id ? item : $0 }
            }
            func blocks(_ input: [AgentTranscriptRenderBlock]) -> [AgentTranscriptRenderBlock] {
                input.map { block in
                    let grouped = block.groupedHistory.map { history in
                        AgentTranscriptGroupedHistory(summary: history.summary, sections: history.sections.map { section in
                            AgentTranscriptGroupedSection(id: section.id, kind: section.kind, title: section.title, icon: section.icon, childBlocks: blocks(section.childBlocks), clusterSummary: section.clusterSummary)
                        })
                    }
                    return AgentTranscriptRenderBlock(
                        id: block.id, kind: block.kind, turnID: block.turnID, spanID: block.spanID,
                        retentionTier: block.retentionTier, rows: rows(block.rows), isArchived: block.isArchived,
                        primaryAnchor: block.primaryAnchor, anchorActivityID: block.anchorActivityID, activityIDs: block.activityIDs,
                        clusterSummary: block.clusterSummary, groupedHistory: grouped, collapsedHistoryRange: block.collapsedHistoryRange,
                        defaultPresentation: block.defaultPresentation
                    )
                }
            }
            let p = base.presentation
            var result = base
            result.presentationRevision += 1
            result.presentation = AgentTranscriptPresentationSnapshot(
                tabID: p.tabID, revision: p.revision + 1,
                visibleBlocks: blocks(p.visibleBlocks), workingBlocks: blocks(p.workingBlocks),
                visibleRows: rows(p.visibleRows), workingRows: rows(p.workingRows),
                rowAnchorIndex: p.rowAnchorIndex, anchorBlockIndex: p.anchorBlockIndex, archivedHistoryState: p.archivedHistoryState,
                isCompressedHistoryRevealed: p.isCompressedHistoryRevealed, isTranscriptWindowExpanded: p.isTranscriptWindowExpanded,
                isWindowCappedWhileActive: p.isWindowCappedWhileActive, bindingsHydrated: p.bindingsHydrated,
                hydratedPersistentBinding: p.hydratedPersistentBinding, hydratedBindingTransitionGeneration: p.hydratedBindingTransitionGeneration,
                performanceSnapshot: p.performanceSnapshot, metadata: p.metadata, rawToolResultPayloadRenderRevisionByItemID: p.rawToolResultPayloadRenderRevisionByItemID
            )
            result.archivedBlocks = blocks(base.archivedBlocks)
            return result
        }

        private func containsTable(_ view: CodeBlockTextView) -> Bool {
            guard let storage = view.textStorage else { return false }
            var found = false
            storage.enumerateAttribute(.paragraphStyle, in: NSRange(location: 0, length: storage.length)) { value, _, _ in
                if let style = value as? NSParagraphStyle, style.textBlocks.contains(where: { $0 is NSTextTableBlock }) { found = true }
            }
            return found
        }

        private func wait(
            _ fixture: Fixture,
            seconds: Double,
            gate: String,
            diagnostics: (() -> String)? = nil,
            until ready: () -> Bool
        ) async throws {
            let deadline = ProcessInfo.processInfo.systemUptime + seconds
            while true {
                fixture.host.layoutSubtreeIfNeeded()
                if ready() { return }
                // Check readiness once after a scheduler delay crosses the deadline.
                guard ProcessInfo.processInfo.systemUptime < deadline else { break }
                // A scheduler/coalescer servicing interval, never a substitute for the readiness oracle.
                try await Task.sleep(for: .milliseconds(20))
            }
            let failure = diagnostics.map { "\(gate) (\($0()))" } ?? gate
            XCTFail("Transcript fixture did not reach: \(failure)")
            throw GateFailure(description: failure)
        }

        private enum Mount { case sidebar, uncompressed, restored }

        private func makeFixture(
            turns: Int, recorder: Recorder, workload: Workload = .richConclusion,
            mount: Mount = .sidebar, viewportHeight: CGFloat = 800, sourceItems: [AgentChatItem]? = nil, isRunning: Bool = true
        ) async throws -> Fixture {
            _ = NSApplication.shared
            let state = WindowState(
                agentModeViewModelFactory: { windowID, prompt, manager, server in
                    let vm = AgentModeViewModel(
                        testWindowID: windowID,
                        codexControllerFactory: { _, _, _, _, _, _ in
                            if !isRunning { XCTFail("Browsing the transcript invoked codexControllerFactory") }
                            return LifecycleNoopCodexController(recorder: LifecycleRecorder())
                        },
                        claudeControllerFactory: { _, _, _, _ in
                            if !isRunning { XCTFail("Browsing the transcript invoked claudeControllerFactory") }
                            return MonitorFakeNativeController()
                        },
                        headlessProviderFactory: { _, _ in
                            if !isRunning { XCTFail("Browsing the transcript invoked headlessProviderFactory") }
                            return AgentSessionLinkCapturingHeadlessProvider(failuresRemaining: 1)
                        },
                        acpProviderFactory: { _, _ in
                            if !isRunning { XCTFail("Browsing the transcript invoked acpProviderFactory") }
                            throw Refused.providerLaunch
                        },
                        acpControllerFactory: { _, _ in
                            if !isRunning { XCTFail("Browsing the transcript invoked acpControllerFactory") }
                            throw Refused.providerLaunch
                        },
                        connectionPolicyInstaller: { _, _, _, _, _, _, _, _, _, _, _, _, _ in },
                        mcpRunRoutingCleaner: { _, _, _ in },
                        mcpServerEnabler: { false },
                        testMCPServer: server,
                        testWorkspaceFileContextStore: prompt.workspaceFileContextStore
                    )
                    vm.promptManager = prompt
                    vm.workspaceManager = manager
                    return vm
                },
                contextBuilderProviderFactory: { _, _, _, _ in
                    if !isRunning { XCTFail("Browsing the transcript invoked contextBuilderProviderFactory") }
                    return AgentSessionLinkCapturingHeadlessProvider(failuresRemaining: 1)
                }
            )
            ownedStates.append(state)
            await state.workspaceManager.awaitInitialized()
            // Windows from an earlier fixture may still own a retiring writer during drain.
            // Transcript item IDs stay deterministic, but every fixture needs its own session.
            let sessionID = UUID()
            let tab = ComposeTabState(name: "Synthetic transcript baseline", activeAgentSessionID: sessionID)
            let workspace = WorkspaceModel(name: "Transcript baseline", repoPaths: [], ephemeralFlag: true, composeTabs: [tab], activeComposeTabID: tab.id)
            state.workspaceManager.workspaces = [workspace]
            let switched = await state.workspaceManager.switchWorkspace(to: workspace, saveState: false, reason: "transcriptTailDiagnostic")
            guard switched == .switched else { throw GateFailure(description: "workspace activation") }
            state.promptManager.loadComposeTabsFromWorkspace(workspace)
            let vm = state.agentModeViewModel
            await vm.handleWorkspaceSwitch(workspace)
            vm.test_setCurrentTabIDOverride(tab.id)
            _ = await vm.ensureSessionReady(tabID: tab.id)
            let session = vm.session(for: tab.id)
            let installed = try XCTUnwrap(vm.test_installPersistentSessionBinding(sessionID: sessionID, on: session, updateWorkspaceMetadata: true))
            XCTAssertEqual(installed.sessionID, sessionID)
            XCTAssertEqual(session.activeAgentSessionID, sessionID)
            session.hasLoadedPersistedState = true
            session.recordRestorationAuthoritative(.persistedPayloadApplied)
            session.markCurrentBindingHydrated()
            // Every mount hosts the chat detail, either directly or inside the sidebar
            // layout. The offscreen window bypasses the normal mode-change callback.
            vm.isAgentModeActive = true
            session.isTranscriptWindowExpanded = mount != .restored
            var source = sourceItems ?? Self.items(turns: turns)
            if workload == .shortNarration {
                let index = source.count - 1
                source[index].text = "Checking "
                source[index].sequenceIndex += 1
                source.insert(AgentChatItem(
                    id: Self.id(90001),
                    timestamp: source[index].timestamp,
                    kind: .assistant,
                    text: "A settled substantive answer.",
                    sequenceIndex: source[index].sequenceIndex - 1
                ), at: index)
            }
            session.runState = isRunning ? .running : .completed
            session.items = source
            session.nextSequenceIndex = (source.last?.sequenceIndex ?? -1) + 1
            vm.refreshDerivedTranscriptState(for: session, reason: mount == .restored ? .manualRefresh : .liveMutation)
            vm.updateBindingsFromSession(session)
            guard vm.ui.runInteraction.snapshot.runState == (isRunning ? .running : .completed) else {
                throw GateFailure(description: "fixture did not publish the expected run state")
            }

            let login = CodexManagedLoginAction(
                ownerID: ObjectIdentifier(vm),
                browser: { _ in throw Refused.providerLaunch }, deviceCode: { _ in throw Refused.providerLaunch }
            )
            let store = mount == .uncompressed ? AgentTranscriptUIStore() : vm.ui.transcript
            let parent: AnyView
            if mount != .sidebar {
                // Publish once, before constructing the view. A retained-history snapshot followed
                // by a full replacement gives the lazy stack two different initial scroll targets.
                let initial = vm.ui.transcript.snapshot
                guard initial.isHydrated, initial.currentTabID == tab.id,
                      initial.presentation.tabID == tab.id, initial.panePresentation == .transcript
                else {
                    throw GateFailure(description: "reveal requires a hydrated transcript for the selected tab")
                }
                if mount == .uncompressed {
                    store.update(revealSnapshot(from: initial, source: source))
                }
                parent = AnyView(AgentModeChatDetailView(
                    agentModeVM: vm, transcriptUI: store, runInteractionUI: vm.ui.runInteraction,
                    statusPillsUI: vm.ui.statusPills, openContextDrawerFiles: {},
                    contextBuilderAgentVM: state.contextBuilderAgentViewModel, isContextBuilderQuestionPresented: false,
                    oracleViewModel: state.oracleViewModel, promptManager: state.promptManager,
                    workspaceSearchService: state.workspaceSearchService, selectionCoordinator: state.selectionCoordinator,
                    stressHarness: nil, runtimeVM: vm.ui.runtimeMetrics.runtimeVM, windowID: state.windowID,
                    currentTabID: tab.id, codexManagedLoginAction: login
                ))
            } else {
                parent = AnyView(AgentModeDetailWithSidebarView(
                    agentModeVM: vm, runtimeVM: vm.ui.runtimeMetrics.runtimeVM, statusPillsUI: vm.ui.statusPills,
                    contextBuilderAgentVM: state.contextBuilderAgentViewModel, oracleViewModel: state.oracleViewModel,
                    promptManager: state.promptManager, workspaceSearchService: state.workspaceSearchService,
                    selectionCoordinator: state.selectionCoordinator, stressHarness: nil, windowID: state.windowID,
                    currentTabID: tab.id, codexManagedLoginAction: login
                ))
            }
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: viewportHeight), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            let host = CountingHost(rootView: AnyView(parent.environment(\.agentWindowIsFocused, false)))
            host.sizingOptions = []
            host.frame = window.contentLayoutRect
            host.autoresizingMask = [.width, .height]
            if mount == .sidebar {
                window.contentView = host
                // Never order the window, activate the app, reassign rootView, or force drawing.
                host.layoutSubtreeIfNeeded()
            }
            return Fixture(state: state, tabID: tab.id, host: host, window: window, source: source, recorder: recorder, store: store)
        }

        private static func id(_ value: Int) -> UUID {
            UUID(uuidString: String(format: "00000000-0000-0000-0000-%012d", value + 1))!
        }

        private static func rich(_ turn: Int) -> String {
            let code = (0 ..< 48).map { "let code\($0) = \(turn * 100 + $0) // CODEMARK" }.joined(separator: "\n")
            let table = (0 ..< 12).map { "| TABLEMARK\($0) | \(turn) | value\($0) |" }.joined(separator: "\n")
            return "Turn \(turn) rich request\n\n```swift\n\(code)\n```\n\n| Marker | Turn | Value |\n| --- | --- | --- |\n\(table)\n\n"
        }

        private static func items(turns: Int) -> [AgentChatItem] {
            (0 ..< turns).flatMap { turn -> [AgentChatItem] in
                let start = turn * 5
                let date = Date(timeIntervalSince1970: 1_800_000_000 + Double(turn * 60))
                return [
                    AgentChatItem(id: id(start), timestamp: date, kind: .user, text: rich(turn), sequenceIndex: start),
                    AgentChatItem(id: id(start + 1), timestamp: date, kind: .assistant, text: "Settled opener \(turn)", sequenceIndex: start + 1),
                    AgentChatItem(id: id(start + 2), timestamp: date, kind: .toolCall, text: "", toolName: "read_file", toolInvocationID: id(10000 + turn), toolArgsJSON: "{\"path\":\"Synthetic.swift\"}", sequenceIndex: start + 2),
                    AgentChatItem(id: id(start + 3), timestamp: date, kind: .toolResult, text: "Synthetic result", toolName: "read_file", toolInvocationID: id(10000 + turn), toolResultJSON: "{\"content\":\"Synthetic result\"}", toolIsError: false, sequenceIndex: start + 3),
                    AgentChatItem(id: id(start + 4), timestamp: date, kind: .assistant, text: turn == turns - 1 ? rich(turn) + "Open streaming paragraph " : "Settled conclusion \(turn)", sequenceIndex: start + 4, isStreaming: turn == turns - 1)
                ]
            }
        }
    }
#endif
