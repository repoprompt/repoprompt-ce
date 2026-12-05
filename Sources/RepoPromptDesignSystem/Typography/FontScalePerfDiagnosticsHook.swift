#if DEBUG
    import Foundation

    /// Debug-only hook installed by `RepoPromptApp` so `FontScalePreset` and `FontScaleManager`
    /// can emit font-scale performance diagnostics without depending on `Features/Diagnostics`.
    package enum FontScalePerfDiagnosticsHook {
        package struct Sink {
            package let increment: @Sendable (String, Int) -> Void
            package let recordHelper: @Sendable (String, FontScalePreset?) -> Void
            package let event: @Sendable (String, [String: String]) -> Void

            package init(
                increment: @escaping @Sendable (String, Int) -> Void,
                recordHelper: @escaping @Sendable (String, FontScalePreset?) -> Void,
                event: @escaping @Sendable (String, [String: String]) -> Void
            ) {
                self.increment = increment
                self.recordHelper = recordHelper
                self.event = event
            }
        }

        private static let lock = NSLock()
        private nonisolated(unsafe) static var sink: Sink?

        package static func install(_ sink: Sink?) {
            lock.lock()
            self.sink = sink
            lock.unlock()
        }

        static func increment(_ key: String, by amount: Int = 1) {
            lock.lock()
            let handler = sink?.increment
            lock.unlock()
            handler?(key, amount)
        }

        static func recordHelper(_ name: String, preset: FontScalePreset? = nil) {
            lock.lock()
            let handler = sink?.recordHelper
            lock.unlock()
            handler?(name, preset)
        }

        static func event(_ name: String, fields: [String: String] = [:]) {
            lock.lock()
            let handler = sink?.event
            lock.unlock()
            handler?(name, fields)
        }
    }
#endif
