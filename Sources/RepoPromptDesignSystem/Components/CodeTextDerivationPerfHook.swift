#if DEBUG
    import Foundation

    /// Debug-only hook installed by `RepoPromptApp` so code-block components can emit text-derivation
    /// diagnostics without depending on `Features/Diagnostics`.
    package enum CodeTextDerivationPerfHook {
        package enum Source: String {
            case collapsibleCodeBlock
            case scrollableCodeHeight
        }

        package struct Record {
            package let source: Source
            package let startMS: Double
            package let text: String?
            package let lineCount: Int?
            package let previewLineCount: Int?
            package let displayedLineCount: Int?
            package let remainingLineCount: Int?
            package let needsCollapse: Bool?
            package let expanded: Bool?
            package let didSplitFullArray: Bool?

            package init(
                source: Source,
                startMS: Double,
                text: String? = nil,
                lineCount: Int? = nil,
                previewLineCount: Int? = nil,
                displayedLineCount: Int? = nil,
                remainingLineCount: Int? = nil,
                needsCollapse: Bool? = nil,
                expanded: Bool? = nil,
                didSplitFullArray: Bool? = nil
            ) {
                self.source = source
                self.startMS = startMS
                self.text = text
                self.lineCount = lineCount
                self.previewLineCount = previewLineCount
                self.displayedLineCount = displayedLineCount
                self.remainingLineCount = remainingLineCount
                self.needsCollapse = needsCollapse
                self.expanded = expanded
                self.didSplitFullArray = didSplitFullArray
            }
        }

        package struct Sink {
            package let start: @Sendable () -> Double?
            package let record: @Sendable (Record) -> Void

            package init(
                start: @escaping @Sendable () -> Double?,
                record: @escaping @Sendable (Record) -> Void
            ) {
                self.start = start
                self.record = record
            }
        }

        private static let lock = NSLock()
        private nonisolated(unsafe) static var sink: Sink?

        package static func install(_ sink: Sink?) {
            lock.lock()
            self.sink = sink
            lock.unlock()
        }

        static func start() -> Double? {
            lock.lock()
            let handler = sink?.start
            lock.unlock()
            return handler?()
        }

        static func record(
            source: Source,
            startMS: Double?,
            text: String? = nil,
            lineCount: Int? = nil,
            previewLineCount: Int? = nil,
            displayedLineCount: Int? = nil,
            remainingLineCount: Int? = nil,
            needsCollapse: Bool? = nil,
            expanded: Bool? = nil,
            didSplitFullArray: Bool? = nil
        ) {
            guard let startMS else { return }
            lock.lock()
            let handler = sink?.record
            lock.unlock()
            handler?(
                Record(
                    source: source,
                    startMS: startMS,
                    text: text,
                    lineCount: lineCount,
                    previewLineCount: previewLineCount,
                    displayedLineCount: displayedLineCount,
                    remainingLineCount: remainingLineCount,
                    needsCollapse: needsCollapse,
                    expanded: expanded,
                    didSplitFullArray: didSplitFullArray
                )
            )
        }
    }
#endif
