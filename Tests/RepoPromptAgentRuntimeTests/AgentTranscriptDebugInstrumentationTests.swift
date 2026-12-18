#if DEBUG
    import Foundation
    @testable import RepoPromptAgentRuntime
    import RepoPromptAIContracts
    import XCTest

    final class AgentTranscriptDebugInstrumentationTests: XCTestCase {
        override func tearDown() {
            AgentTranscriptDebugInstrumentation.reset()
            super.tearDown()
        }

        func testRequestedProjectionIdentityMetricsPreserveDigestsAndDrift() throws {
            let rows = [AgentChatItem.user("request", sequenceIndex: 0), .assistant("answer", sequenceIndex: 1)]
            let transcript = AgentTranscriptIO.buildTranscript(from: rows, terminalState: .completed)
            let first = AgentSessionTranscriptBuilder.buildTranscriptPresentation(
                from: transcript, sourceItems: rows, selectedAgent: .claudeCode, previousPerformanceSnapshot: .empty
            )
            var previous = first.baseProjection
            previous.workingRows[0] = previous.workingRows[0].replacingID(UUID())
            let block = try XCTUnwrap(previous.workingBlocks.first)
            previous.workingBlocks[0] = .init(
                id: "prior-block-identity", kind: block.kind, turnID: block.turnID, spanID: block.spanID,
                retentionTier: block.retentionTier, rows: block.rows, isArchived: block.isArchived,
                primaryAnchor: block.primaryAnchor, anchorActivityID: block.anchorActivityID,
                activityIDs: block.activityIDs, clusterSummary: block.clusterSummary, groupedHistory: block.groupedHistory,
                collapsedHistoryRange: block.collapsedHistoryRange, defaultPresentation: block.defaultPresentation
            )
            final class IdentitySink: AgentTranscriptDebugEventSink {
                var observedEvents: AgentTranscriptDebugEventKind {
                    .projectionIdentity
                }

                var received: [AgentTranscriptProjectionIdentityMetrics] = []
                func handleProjectionIdentity(_ metrics: AgentTranscriptProjectionIdentityMetrics) {
                    received.append(metrics)
                }
            }
            let sink = IdentitySink()
            AgentTranscriptDebugInstrumentation.configure(sink)
            let next = AgentSessionTranscriptBuilder.buildTranscriptPresentation(
                from: transcript, sourceItems: rows, selectedAgent: .claudeCode, previousPerformanceSnapshot: .empty,
                previousBaseProjection: previous
            )
            let previousRows = previous.archivedRows + previous.workingRows
            let newRows = next.baseProjection.archivedRows + next.baseProjection.workingRows
            let previousBlocks = previous.archivedBlocks + previous.workingBlocks
            let newBlocks = next.baseProjection.archivedBlocks + next.baseProjection.workingBlocks
            XCTAssertEqual(sink.received, [.init(
                previousRowCount: previousRows.count, newRowCount: newRows.count,
                previousBlockCount: previousBlocks.count, newBlockCount: newBlocks.count,
                rowSemanticDigest: AgentTranscriptDebugInstrumentation.itemSemanticSignature(newRows),
                previousRowSemanticDigest: AgentTranscriptDebugInstrumentation.itemSemanticSignature(previousRows),
                rowIdentityDigest: AgentTranscriptDebugInstrumentation.itemIdentitySignature(newRows),
                previousRowIdentityDigest: AgentTranscriptDebugInstrumentation.itemIdentitySignature(previousRows),
                blockSemanticDigest: AgentTranscriptDebugInstrumentation.blockSemanticSignature(newBlocks),
                previousBlockSemanticDigest: AgentTranscriptDebugInstrumentation.blockSemanticSignature(previousBlocks),
                blockIdentityDigest: AgentTranscriptDebugInstrumentation.blockIdentitySignature(newBlocks),
                previousBlockIdentityDigest: AgentTranscriptDebugInstrumentation.blockIdentitySignature(previousBlocks),
                rowIdentityDrift: true, blockIdentityDrift: true
            )])
            XCTAssertEqual(next.baseProjection, first.baseProjection)
        }

        func testSinkCanReadInstrumentationWhileFilteringAndOnRelease() {
            final class Recorder {
                var itemCounts: [Int] = []
                var duplicates: [Bool] = []
                var enabledOnRelease: [Bool] = []
            }

            final class Sink: AgentTranscriptDebugEventSink {
                let recorder: Recorder

                init(_ recorder: Recorder) {
                    self.recorder = recorder
                }

                var observedEvents: AgentTranscriptDebugEventKind {
                    AgentTranscriptDebugInstrumentation.isEnabled ? [.workingSourceItems, .refreshAttempt] : []
                }

                func handleWorkingSourceItems(_ metrics: AgentTranscriptWorkingSourceItemsMetrics) {
                    recorder.itemCounts.append(metrics.itemCount)
                }

                func handleRefreshAttempt(_ metrics: AgentTranscriptRefreshAttemptMetrics) {
                    recorder.duplicates.append(metrics.isConsecutiveDuplicateInput)
                }

                deinit {
                    recorder.enabledOnRelease.append(AgentTranscriptDebugInstrumentation.isEnabled)
                }
            }

            let recorder = Recorder()
            let tabID = UUID()
            AgentTranscriptDebugInstrumentation.configure(Sink(recorder))
            AgentTranscriptDebugInstrumentation.emitWorkingSourceItems(
                .init(transcriptTurnCount: 1, fullTurnCount: 1, itemCount: 3, durationMS: 0)
            )
            func refresh() {
                AgentTranscriptDebugInstrumentation.emitRefreshAttempt(
                    tabID: tabID, reason: "test", sourceItemsRevision: 1, itemCount: 3, nextSequenceIndex: 3,
                    runState: "running", selectedAgent: "claudeCode", projectionProtection: "none",
                    pendingMutationSummary: "none", incrementalPath: "full", inputSignature: "same"
                )
            }
            refresh()
            refresh()
            AgentTranscriptDebugInstrumentation.configure(Sink(recorder))
            refresh()
            AgentTranscriptDebugInstrumentation.reset()
            XCTAssertEqual(recorder.itemCounts, [3])
            XCTAssertEqual(recorder.duplicates, [false, true, false])
            XCTAssertEqual(recorder.enabledOnRelease, [true, false])
        }

        func testMetricsRemainLazyUntilAHandlerIsConfigured() {
            var evaluationCount = 0

            func metrics() -> AgentTranscriptWorkingSourceItemsMetrics {
                evaluationCount += 1
                return .init(transcriptTurnCount: 1, fullTurnCount: 1, itemCount: 1, durationMS: 0)
            }

            final class EmptySink: AgentTranscriptDebugEventSink {}
            final class WorkingSink: AgentTranscriptDebugEventSink {
                var observedEvents: AgentTranscriptDebugEventKind {
                    .workingSourceItems
                }
            }

            AgentTranscriptDebugInstrumentation.emitWorkingSourceItems(metrics())
            AgentTranscriptDebugInstrumentation.configure(EmptySink())
            AgentTranscriptDebugInstrumentation.emitWorkingSourceItems(metrics())
            XCTAssertEqual(evaluationCount, 0)

            AgentTranscriptDebugInstrumentation.configure(WorkingSink())
            AgentTranscriptDebugInstrumentation.emitWorkingSourceItems(metrics())
            XCTAssertEqual(evaluationCount, 1)
        }
    }
#endif
