//
//  ModelOverrideSettings.swift
//  RepoPrompt
//
//  Created by Eric Provencher on 2025-02-04.
//

import Combine
import Foundation
import os
import RepoPromptSettingsCore

/// This singleton stores per-model override values (diff editing and streaming)
/// in the JSON-backed global settings store. Background readers consult a lock-protected
/// snapshot so AI model helpers never block or deadlock on `DispatchQueue.main.sync`.
final class ModelOverridesSettings: ObservableObject, @unchecked Sendable {
    static let shared = ModelOverridesSettings()

    private struct OverrideSnapshot: Equatable {
        var diff: [String: Bool]
        var stream: [String: Bool]
        var temperature: [String: Double]
        var responses: [String: Bool]
        var hasLocalMutation = false

        static let empty = OverrideSnapshot(diff: [:], stream: [:], temperature: [:], responses: [:])
    }

    private let snapshotLock: OSAllocatedUnfairLock<OverrideSnapshot>
    private var isApplyingStoreLoad = false

    @Published var diffOverrides: [String: Bool] {
        didSet { handlePublishedMutation() }
    }

    @Published var streamOverrides: [String: Bool] {
        didSet { handlePublishedMutation() }
    }

    @Published var temperatureOverrides: [String: Double] {
        didSet { handlePublishedMutation() }
    }

    // NEW: Per-model Responses-API route override
    @Published var responsesOverrides: [String: Bool] {
        didSet { handlePublishedMutation() }
    }

    private init() {
        let initialSnapshot: OverrideSnapshot
        let needsAsyncHydration: Bool
        if Thread.isMainThread {
            initialSnapshot = Self.loadFromGlobalStoreOnMainActor()
            needsAsyncHydration = false
        } else {
            initialSnapshot = .empty
            needsAsyncHydration = true
        }
        snapshotLock = OSAllocatedUnfairLock(initialState: initialSnapshot)
        isApplyingStoreLoad = true
        diffOverrides = initialSnapshot.diff
        streamOverrides = initialSnapshot.stream
        temperatureOverrides = initialSnapshot.temperature
        responsesOverrides = initialSnapshot.responses
        isApplyingStoreLoad = false

        if needsAsyncHydration {
            Task { @MainActor [weak self] in
                self?.hydrateFromGlobalStoreIfUnmodified()
            }
        }
    }

    func diffOverride(for modelRaw: String) -> Bool? {
        snapshotLock.withLock { $0.diff[modelRaw] }
    }

    func setDiffOverride(for modelRaw: String, value: Bool) {
        if Thread.isMainThread {
            diffOverrides[modelRaw] = value
        } else {
            let updated = snapshotLock.withLock { state -> OverrideSnapshot in
                state.diff[modelRaw] = value
                state.hasLocalMutation = true
                return state
            }
            applySnapshotOnMain(updated)
        }
    }

    func streamOverride(for modelRaw: String) -> Bool? {
        snapshotLock.withLock { $0.stream[modelRaw] }
    }

    func setStreamOverride(for modelRaw: String, value: Bool) {
        if Thread.isMainThread {
            streamOverrides[modelRaw] = value
        } else {
            let updated = snapshotLock.withLock { state -> OverrideSnapshot in
                state.stream[modelRaw] = value
                state.hasLocalMutation = true
                return state
            }
            applySnapshotOnMain(updated)
        }
    }

    func temperatureOverride(for modelRaw: String) -> Double? {
        snapshotLock.withLock { $0.temperature[modelRaw] }
    }

    /// Pass nil to remove the override
    func setTemperatureOverride(for modelRaw: String, value: Double?) {
        if Thread.isMainThread {
            if let v = value {
                temperatureOverrides[modelRaw] = v
            } else {
                temperatureOverrides.removeValue(forKey: modelRaw)
            }
        } else {
            let updated = snapshotLock.withLock { state -> OverrideSnapshot in
                if let v = value {
                    state.temperature[modelRaw] = v
                } else {
                    state.temperature.removeValue(forKey: modelRaw)
                }
                state.hasLocalMutation = true
                return state
            }
            applySnapshotOnMain(updated)
        }
    }

    // MARK: - Responses-API helpers

    func responsesOverride(for modelRaw: String) -> Bool? {
        snapshotLock.withLock { $0.responses[modelRaw] }
    }

    func setResponsesOverride(for modelRaw: String, value: Bool) {
        if Thread.isMainThread {
            responsesOverrides[modelRaw] = value
        } else {
            let updated = snapshotLock.withLock { state -> OverrideSnapshot in
                state.responses[modelRaw] = value
                state.hasLocalMutation = true
                return state
            }
            applySnapshotOnMain(updated)
        }
    }

    private func handlePublishedMutation() {
        guard !isApplyingStoreLoad else { return }
        let snapshot = OverrideSnapshot(
            diff: diffOverrides,
            stream: streamOverrides,
            temperature: temperatureOverrides,
            responses: responsesOverrides,
            hasLocalMutation: true
        )
        snapshotLock.withLock { $0 = snapshot }
        Self.persist(snapshot)
    }

    private func applySnapshotOnMain(_ snapshot: OverrideSnapshot) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            let latest = snapshotLock.withLock { $0 }
            isApplyingStoreLoad = true
            diffOverrides = latest.diff
            streamOverrides = latest.stream
            temperatureOverrides = latest.temperature
            responsesOverrides = latest.responses
            isApplyingStoreLoad = false
            Self.persist(latest)
        }
    }

    @MainActor
    private func hydrateFromGlobalStoreIfUnmodified() {
        let shouldHydrate = snapshotLock.withLock { !$0.hasLocalMutation }
        guard shouldHydrate else { return }
        let loaded = Self.loadFromGlobalStoreOnMainActor()
        let applied = snapshotLock.withLock { state -> Bool in
            guard !state.hasLocalMutation else { return false }
            state = loaded
            return true
        }
        guard applied else { return }
        isApplyingStoreLoad = true
        diffOverrides = loaded.diff
        streamOverrides = loaded.stream
        temperatureOverrides = loaded.temperature
        responsesOverrides = loaded.responses
        isApplyingStoreLoad = false
    }

    private static func loadFromGlobalStoreOnMainActor() -> OverrideSnapshot {
        MainActor.assumeIsolated {
            OverrideSnapshot(
                diff: GlobalSettingsStore.shared.modelDiffOverrides(),
                stream: GlobalSettingsStore.shared.modelStreamOverrides(),
                temperature: GlobalSettingsStore.shared.modelTemperatureOverrides(),
                responses: GlobalSettingsStore.shared.modelResponsesOverrides()
            )
        }
    }

    private static func persist(_ snapshot: OverrideSnapshot) {
        let persistOnMain: @MainActor @Sendable () -> Void = {
            GlobalSettingsStore.shared.updateModelOverrides({ settings in
                settings.diffOverrides = snapshot.diff
                settings.streamOverrides = snapshot.stream
                settings.temperatureOverrides = snapshot.temperature
                settings.responsesOverrides = snapshot.responses
            }, commit: true)
        }

        if Thread.isMainThread {
            MainActor.assumeIsolated { persistOnMain() }
        } else {
            Task { @MainActor in
                persistOnMain()
            }
        }
    }
}
