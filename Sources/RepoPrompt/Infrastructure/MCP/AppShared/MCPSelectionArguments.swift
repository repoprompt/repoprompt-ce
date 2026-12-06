import Foundation
import MCP
import RepoPromptFoundation
import RepoPromptWorkspaceContext

/// Shared wire arguments for selection on both app route kinds.
enum MCPSelectionArguments {
    static let codeMapsGloballyDisabledMCPMessage = "Code Maps are globally disabled in Advanced Settings; codemap-only selection modes and get_code_structure are unavailable."

    struct Inputs {
        let paths: [String]
        let sliceInputs: [WorkspaceSelectionSliceInput]
        let sliceErrors: [String]
        let hadExplicitSliceSpec: Bool
    }

    private static func isLineRangeSuffix(_ suffix: Substring) -> Bool {
        guard let first = suffix.first, first == "L" || first == "l" else { return false }
        let remainder = suffix.dropFirst()
        guard !remainder.isEmpty else { return false }
        let sanitized = remainder.filter { !$0.isWhitespace }
        guard let firstDigit = sanitized.first, firstDigit.isNumber else { return false }
        let allowed = CharacterSet(charactersIn: "0123456789,-;")
        for scalar in sanitized.unicodeScalars where !allowed.contains(scalar) {
            return false
        }
        return true
    }

    static func parse(rawPaths: [String], slicesValue: Value?) -> Inputs {
        var sanitizedPaths: [String] = []
        var seenPaths = Set<String>()
        var sliceInputs: [WorkspaceSelectionSliceInput] = []
        var sliceErrors: [String] = []
        var hadExplicitSlices = false

        for raw in rawPaths {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            var pathComponent = trimmed
            var ranges: [LineRange] = []

            if let hashIndex = trimmed.lastIndex(of: "#") {
                let suffixStart = trimmed.index(after: hashIndex)
                if suffixStart < trimmed.endIndex {
                    let suffix = String(trimmed[suffixStart...])
                    if Self.isLineRangeSuffix(trimmed[suffixStart...]) {
                        hadExplicitSlices = true
                        let base = String(trimmed[..<hashIndex]).trimmingCharacters(in: .whitespacesAndNewlines)
                        if !base.isEmpty {
                            pathComponent = base
                        }
                        let payload = String(suffix.dropFirst())
                        let (parsed, invalidTokens) = Self.parseLineRangeTokens(from: payload)
                        ranges.append(contentsOf: parsed)
                        if !invalidTokens.isEmpty {
                            let messages = invalidTokens.map { "Invalid slice '\($0)' for path '\(trimmed)'" }
                            sliceErrors.append(contentsOf: messages)
                        }
                        guard !ranges.isEmpty else { continue }
                    }
                }
            }

            if !seenPaths.contains(pathComponent) {
                sanitizedPaths.append(pathComponent)
                seenPaths.insert(pathComponent)
            }

            if !ranges.isEmpty {
                sliceInputs.append(.init(path: pathComponent, ranges: ranges))
            }
        }

        if let slicesArray = slicesValue?.arrayValue {
            if !slicesArray.isEmpty {
                hadExplicitSlices = true
            }
            for entry in slicesArray {
                guard let obj = entry.objectValue else { continue }
                let rawPath = obj["path"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                guard !rawPath.isEmpty else { continue }

                var ranges: [LineRange] = []
                let previousErrorCount = sliceErrors.count
                var explicitRangeSpecified = false

                if let rangesArray = obj["ranges"]?.arrayValue {
                    explicitRangeSpecified = true
                    for value in rangesArray {
                        guard let rangeObj = value.objectValue else { continue }
                        let start1 = rangeObj["start_line"]?.intValue
                        let start2 = rangeObj["start_line"]?.stringValue.flatMap(Int.init)
                        let start3 = rangeObj["start"]?.intValue
                        let start4 = rangeObj["start"]?.stringValue.flatMap(Int.init)
                        let startValue = start1 ?? start2 ?? start3 ?? start4

                        let end1 = rangeObj["end_line"]?.intValue
                        let end2 = rangeObj["end_line"]?.stringValue.flatMap(Int.init)
                        let end3 = rangeObj["end"]?.intValue
                        let end4 = rangeObj["end"]?.stringValue.flatMap(Int.init)
                        let endValue = end1 ?? end2 ?? end3 ?? end4

                        guard let start = startValue, start > 0 else {
                            sliceErrors.append("Invalid slice range for path '\(rawPath)': missing or invalid start_line")
                            continue
                        }
                        let suppliedEnd = rangeObj["end_line"] != nil || rangeObj["end"] != nil
                        let end = endValue ?? start
                        guard !suppliedEnd || endValue != nil, end >= start else {
                            sliceErrors.append("Invalid slice range for path '\(rawPath)': invalid end_line")
                            continue
                        }
                        let rawDescription = rangeObj["description"]?.stringValue
                            ?? rangeObj["desc"]?.stringValue
                            ?? rangeObj["label"]?.stringValue
                        let trimmedDescription = rawDescription?.trimmingCharacters(in: .whitespacesAndNewlines)
                        let description = (trimmedDescription?.isEmpty == false) ? trimmedDescription : nil
                        ranges.append(LineRange(start: start, end: end, description: description))
                    }
                }

                if let linesString = obj["lines"]?.stringValue {
                    explicitRangeSpecified = true
                    let (parsed, invalidTokens) = Self.parseLineRangeTokens(from: linesString)
                    ranges.append(contentsOf: parsed)
                    if !invalidTokens.isEmpty {
                        let messages = invalidTokens.map { "Invalid slice '\($0)' for path '\(rawPath)'" }
                        sliceErrors.append(contentsOf: messages)
                    }
                }

                if explicitRangeSpecified, !ranges.isEmpty || sliceErrors.count == previousErrorCount {
                    sliceInputs.append(.init(path: rawPath, ranges: ranges))
                }
            }
        }

        return Inputs(
            paths: sanitizedPaths,
            sliceInputs: sliceInputs,
            sliceErrors: sliceErrors,
            hadExplicitSliceSpec: hadExplicitSlices || !sliceInputs.isEmpty
        )
    }

    private static func parseLineRangeTokens(from text: String) -> ([LineRange], [String]) {
        let compact = text
            .replacingOccurrences(of: "\n", with: "")
            .replacingOccurrences(of: "\r", with: "")
            .replacingOccurrences(of: "\t", with: "")
            .replacingOccurrences(of: " ", with: "")
        guard !compact.isEmpty else { return ([], []) }

        let rawTokens = compact.split { ",;".contains($0) }
        var ranges: [LineRange] = []
        var invalid: [String] = []

        for rawToken in rawTokens {
            var token = String(rawToken)
            if token.isEmpty { continue }
            if token.lowercased().hasPrefix("l") {
                token.removeFirst()
            }
            if token.isEmpty {
                invalid.append(String(rawToken))
                continue
            }

            if let dashIndex = token.firstIndex(of: "-") {
                let startPart = String(token[..<dashIndex])
                let endPart = String(token[token.index(after: dashIndex)...])
                if let start = Int(startPart), let end = Int(endPart), start > 0, end >= start {
                    ranges.append(LineRange(start: start, end: end))
                } else {
                    invalid.append(String(rawToken))
                }
            } else if let value = Int(token), value > 0 {
                ranges.append(LineRange(start: value, end: value))
            } else {
                invalid.append(String(rawToken))
            }
        }

        return (ranges, invalid)
    }
}

extension MCPSelectionArguments {
    /// Calculates the next physical selection. Callers own persistence and artifact fence checks.
    static func applying(
        op: String, mode: String, strict: Bool, to base: StoredSelection,
        inputs: Inputs, artifacts: MCPManageSelectionArtifactResolution?, lookup: WorkspaceLookupContext,
        service: WorkspaceSelectionMutationService,
        hint: ([String], String) async -> String
    ) async throws -> (selection: StoredSelection, invalid: [String]) {
        let ordinary = artifacts?.ordinaryPaths ?? inputs.paths
        let paths = lookup.translateInputPaths(ordinary)
        let slices = lookup.translateSliceInputs(artifacts?.ordinarySliceInputs ?? inputs.sliceInputs)
        let artifactPaths = artifacts?.absolutePaths ?? []
        var invalid = inputs.sliceErrors + (artifacts?.invalidDiagnostics ?? [])
        var unavailable: [String] = []
        var resolved = !artifactPaths.isEmpty
        var next = base
        let scope = lookup.rootScope
        guard ["full", "slices", "codemap_only"].contains(mode) else { throw MCPError.invalidParams("Unknown selection mode") }
        if mode == "codemap_only", !slices.isEmpty { throw MCPError.invalidParams("mode 'codemap_only' cannot be used with slices") }
        if strict, inputs.hadExplicitSliceSpec, inputs.sliceInputs.isEmpty, inputs.paths.isEmpty {
            throw MCPError.invalidParams(inputs.sliceErrors.first ?? "No valid slices parsed from provided specification")
        }
        switch op {
        case "get": return (base, invalid)
        case "clear":
            return (mode == "codemap_only" ? StoredSelection(selectedPaths: base.selectedPaths, slices: base.slices, codemapAutoEnabled: false) : StoredSelection(), invalid)
        case "preview", "set":
            let result = await service.buildManageSelectionSet(paths: paths, slices: slices, mode: mode, existing: base, hasFullFileArtifactInputs: !artifactPaths.isEmpty, rootScope: scope)
            next = result.selection
            invalid += result.invalidPaths
            unavailable = result.codemapUnavailable
            if op == "set", !invalid.isEmpty { throw MCPError.invalidParams("Invalid selection inputs: \(invalid.joined(separator: ", "))") }
            resolved = resolved || !next.isEmptyForSelectedFileTree
        case "add", "remove":
            guard !inputs.paths.isEmpty || !inputs.sliceInputs.isEmpty || !inputs.sliceErrors.isEmpty else { throw MCPError.invalidParams("paths or slices required for \(op)") }
            let slicePaths = Set(slices.map(\.path))
            let fullPaths = paths.filter { !slicePaths.contains($0) }
            if !fullPaths.isEmpty {
                if op == "add" {
                    let added = await service.addPaths(existing: next, paths: fullPaths, rawPaths: ordinary, mode: mode, rootScope: scope)
                    next = added.selection
                    invalid += added.invalidPaths
                    unavailable = added.codemapUnavailable
                    resolved = resolved || !added.resolvedMap.isEmpty || added.mutated
                } else {
                    let removed = await service.removePaths(existing: next, paths: fullPaths, rawPaths: ordinary, mode: mode, rootScope: scope)
                    next = removed.selection
                    invalid += removed.invalidPaths
                    resolved = resolved || !removed.resolvedMap.isEmpty || removed.mutated
                }
            }
            if !slices.isEmpty {
                let sliced = await service.mutateSlices(base: next, entries: slices, mode: op == "remove" ? .remove : .add, rootScope: scope)
                next = sliced.selection
                invalid += sliced.invalidPaths
                resolved = resolved || !sliced.resolvedMap.isEmpty || sliced.mutated
            }
        case "promote", "demote":
            guard !paths.isEmpty, slices.isEmpty else { throw MCPError.invalidParams("\(op) requires paths and does not support slices") }
            guard !ordinary.contains(where: { $0 == "_git_data" || $0.hasPrefix("_git_data/") }) else {
                throw MCPError.invalidParams("Git artifact aliases support add, remove, set, and preview in mode 'full' only.")
            }
            if op == "promote" {
                let result = await service.promotePaths(existing: base, paths: paths, rawPaths: ordinary, rootScope: scope)
                next = result.selection
                invalid += result.invalidPaths
                resolved = result.validCandidateCount > 0
            } else {
                let result = await service.demotePaths(existing: base, paths: paths, rawPaths: ordinary, rootScope: scope)
                next = result.selection
                invalid += result.invalidPaths
                unavailable = result.codemapUnavailable
                resolved = result.validCandidateCount > 0
            }
        default: throw MCPError.invalidParams("Unsupported op '\(op)' for manage_selection when tab context is active")
        }
        try Task.checkCancellation()
        if !resolved, (strict && op != "set") || op == "promote" || op == "demote" {
            let reason = (invalid + unavailable).joined(separator: "; ")
            let message = reason.isEmpty ? await hint(ordinary + slices.map(\.path), op) : reason
            throw MCPError.invalidParams(message)
        }
        if !artifactPaths.isEmpty {
            next = service.mutatePreResolvedFullFilePaths(base: next, absolutePaths: artifactPaths, mode: op == "remove" ? .remove : .add)
        }
        for issue in unavailable where !invalid.contains(issue) {
            invalid.append(issue)
        }
        return (next, invalid)
    }
}
