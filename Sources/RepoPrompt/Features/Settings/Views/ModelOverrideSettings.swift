//
//  ModelOverrideSettings.swift
//  RepoPrompt
//
//  Created by Eric Provencher on 2025-02-04.
//

import RepoPromptSettingsCore

/// The settings view observes the canonical store directly. Each binding edits
/// just its own model, including when another settings surface replaced a map.
extension GlobalSettingsStore {
    func diffOverride(for modelRaw: String) -> Bool? {
        modelDiffOverrides()[modelRaw]
    }

    func setDiffOverride(for modelRaw: String, value: Bool) {
        updateModelOverrides { settings in
            var values = settings.diffOverrides ?? [:]
            values[modelRaw] = value
            settings.diffOverrides = values
        }
    }

    func streamOverride(for modelRaw: String) -> Bool? {
        modelStreamOverrides()[modelRaw]
    }

    func setStreamOverride(for modelRaw: String, value: Bool) {
        updateModelOverrides { settings in
            var values = settings.streamOverrides ?? [:]
            values[modelRaw] = value
            settings.streamOverrides = values
        }
    }

    func temperatureOverride(for modelRaw: String) -> Double? {
        modelTemperatureOverrides()[modelRaw]
    }

    func setTemperatureOverride(for modelRaw: String, value: Double?) {
        updateModelOverrides { settings in
            var values = settings.temperatureOverrides ?? [:]
            values[modelRaw] = value
            settings.temperatureOverrides = values
        }
    }

    func responsesOverride(for modelRaw: String) -> Bool? {
        modelResponsesOverrides()[modelRaw]
    }

    func setResponsesOverride(for modelRaw: String, value: Bool) {
        updateModelOverrides { settings in
            var values = settings.responsesOverrides ?? [:]
            values[modelRaw] = value
            settings.responsesOverrides = values
        }
    }
}
