import Foundation

/// Approved routine auto-wake throttle durations. Unsupported values round up to the next option;
/// the largest option is capped rather than rejected.
package enum AgentSessionLinkRoutineWakeInterval {
    package static let optionsSeconds = [60, 180, 300, 600, 900, 1800, 3600, 10800]
    package static let defaultSeconds = 300
    package static let maximumSeconds = 10800

    package static func pickerSeconds(enabled: Bool, seconds: Int) -> Int {
        enabled ? normalized(seconds) : 0
    }

    package static func pickerSelection(_ seconds: Int, retaining currentSeconds: Int) -> (enabled: Bool, seconds: Int) {
        seconds == 0 ? (false, normalized(currentSeconds)) : (true, normalized(seconds))
    }

    package static func normalized(_ seconds: Int) -> Int {
        for option in optionsSeconds where option >= seconds {
            return option
        }
        return maximumSeconds
    }
}

/// Approved periodic-idle durations. Unsupported values round up to the next option, capped at 24 hours.
package enum AgentSessionLinkPeriodicWakeInterval {
    package static let optionsSeconds = [600, 1800, 3600, 7200, 10800, 21600, 43200, 86400]
    package static let defaultSeconds = 1800
    package static let maximumSeconds = 86400

    package static func normalized(_ seconds: Int) -> Int {
        for option in optionsSeconds where option >= seconds {
            return option
        }
        return maximumSeconds
    }
}
