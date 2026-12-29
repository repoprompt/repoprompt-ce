#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ACTION="${1:-}"

if [[ -z "$ACTION" || "$ACTION" == "--help" || "$ACTION" == "-h" ]]; then
    cat <<'EOF'
Usage: ./Scripts/swift_style.sh <format|format-check|lint> [--changed-range <base..head>]

Subcommands:
  format        Format first-party Swift files with SwiftFormat.
  format-check  Check first-party Swift files for formatting drift.
  lint          Run format-check, then SwiftLint in strict mode.

Options:
  --changed-range <base..head>
                Restrict format-check/lint to changed Swift files in the git
                range (automatically falls back to full-repo scope when style
                configuration files change).

Install missing tools with:
  make install-format-tools
EOF
    [[ -z "$ACTION" ]] && exit 2 || exit 0
fi
shift || true
CHANGED_RANGE=""
while (( $# > 0 )); do
    case "$1" in
        --changed-range)
            (( $# >= 2 )) || { echo "ERROR: --changed-range requires a git range" >&2; exit 2; }
            CHANGED_RANGE="$2"
            shift 2
            ;;
        *)
            echo "ERROR: Unexpected arguments: $*" >&2
            exit 2
            ;;
    esac
done
if [[ -n "$CHANGED_RANGE" && "$ACTION" == "format" ]]; then
    echo "ERROR: --changed-range is only supported for format-check and lint" >&2
    exit 2
fi

STYLE_PATHS=(
    "Package.swift"
    "Sources/RepoPrompt"
    "Sources/RepoPromptDesignSystem"
    "Tests/RepoPromptDesignSystemTests"
    "Sources/RepoPromptSettingsUI"
    "Tests/RepoPromptSettingsUITests"
    "Sources/RepoPromptExecutable"
    "Sources/RepoPromptMCP"
    "Sources/RepoPromptMCPCore"
    "Sources/RepoPromptMCPServer"
    "Tests/RepoPromptMCPServerTests"
    "Sources/RepoPromptMCPToolOutput"
    "Tests/RepoPromptMCPToolOutputTests"
    "Sources/RepoPromptShared"
    "Sources/RepoPromptCodeMapCore/Public"
    "Sources/RepoPromptRegexCore/Public"
    "Sources/RepoPromptFileSystem"
    "Sources/RepoPromptVCS"
    "Sources/RepoPromptPersistence"
    "Sources/RepoPromptSettingsCore"
    "Sources/RepoPromptWorkspaceContext"
    "Tests/RepoPromptWorkspaceContextTests"
    "Tests/RepoPromptWorkspaceContextTestSupport"
    "Sources/RepoPromptProviderQuota"
    "Sources/RepoPromptAIContracts"
    "Sources/RepoPromptACPProviders"
    "Sources/RepoPromptAgentProviderContracts"
    "Sources/RepoPromptAgentRuntime"
    "Sources/RepoPromptClaudeProvider"
    "Sources/RepoPromptHTTPProviders"
    "Sources/RepoPromptCodexProvider"
    "Tests/RepoPromptFileSystemTests"
    "Tests/RepoPromptVCSTests"
    "Tests/RepoPromptPersistenceTests"
    "Tests/RepoPromptSettingsCoreTests"
    "Tests/RepoPromptProviderQuotaTests"
    "Tests/RepoPromptSentryTests"
    "Tests/RepoPromptAIContractsTests"
    "Tests/RepoPromptACPProvidersTests"
    "Tests/RepoPromptAgentProviderContractsTests"
    "Tests/RepoPromptAgentRuntimeTests"
    "Tests/RepoPromptClaudeProviderTests"
    "Tests/RepoPromptHTTPProvidersTests"
    "Tests/RepoPromptCodexProviderTests"
    "Tests/RepoPromptTests"
    "Tests/RepoPromptCodeMapPublicAPITests"
    "Tests/RepoPromptRegexPublicAPITests"
    "Tests/RepoPromptMCPCoreTests"
    "Tests/RepoPromptTestSupport"
    "Packages/RepoPromptAgentProviders/Package.swift"
    "Packages/RepoPromptAgentProviders/Sources"
    "Packages/RepoPromptAgentProviders/Tests"
)

EXCLUDED_SWIFT_PREFIXES=(
    "Sources/RepoPrompt/ThirdParty/SwiftPCRE2/"
    "Packages/RepoPromptAgentProviders/.build/"
)

EXCLUDED_SWIFT_FILES=(
    "Sources/RepoPromptShared/Workflows/WorkflowPromptSharedFragments.swift"
    "Sources/RepoPromptShared/Workflows/WorkflowPrompt+Build.swift"
    "Sources/RepoPromptShared/Workflows/WorkflowPrompt+DeepPlan.swift"
    "Sources/RepoPromptShared/Workflows/WorkflowPrompt+Investigate.swift"
    "Sources/RepoPromptShared/Workflows/WorkflowPrompt+Optimize.swift"
    "Sources/RepoPromptShared/Workflows/WorkflowPrompt+OracleExport.swift"
    "Sources/RepoPromptShared/Workflows/WorkflowPrompt+Orchestrate.swift"
    "Sources/RepoPromptShared/Workflows/WorkflowPrompt+Refactor.swift"
    "Sources/RepoPromptShared/Workflows/WorkflowPrompt+Reminder.swift"
    "Sources/RepoPromptShared/Workflows/WorkflowPrompt+Review.swift"
)

fail(){ echo "ERROR: $*" >&2; exit 1; }

ensure_tool(){
    command -v "$1" >/dev/null 2>&1 || fail "Missing required tool: $1. Run 'make install-format-tools'."
}

run(){
    printf '+ '
    printf '%q ' "$@"
    printf '\n'
    "$@"
}

should_include_swift_file(){
    local file="$1"
    local excluded prefix
    for prefix in "${EXCLUDED_SWIFT_PREFIXES[@]}"; do
        [[ "$file" == "$prefix"* ]] && return 1
    done
    for excluded in "${EXCLUDED_SWIFT_FILES[@]}"; do
        [[ "$file" == "$excluded" ]] && return 1
    done
    return 0
}

STYLE_CONFIG_FILES=(
    ".swiftformat"
    ".swiftlint.yml"
    "Scripts/swift_style.sh"
    "Scripts/install_format_tools.sh"
)

in_style_paths(){
    local file="$1"
    local path
    for path in "${STYLE_PATHS[@]}"; do
        if [[ "$file" == "$path" || "$file" == "$path/"* ]]; then
            return 0
        fi
    done
    return 1
}

is_style_config_file(){
    local file="$1"
    local cfg
    for cfg in "${STYLE_CONFIG_FILES[@]}"; do
        [[ "$file" == "$cfg" ]] && return 0
    done
    return 1
}

SWIFT_FILES=()
SWIFT_FILES_COLLECTED=0
CHANGED_SCOPE_ACTIVE=0
collect_swift_files(){
    local path full file
    SWIFT_FILES=()
    CHANGED_SCOPE_ACTIVE=0

    if [[ -n "$CHANGED_RANGE" ]]; then
        git -C "$ROOT_DIR" diff --no-renames --name-only "$CHANGED_RANGE" -- >/dev/null
        local changed_all=()
        while IFS= read -r -d '' file; do
            [[ -n "$file" ]] && changed_all+=("$file")
        done < <(git -C "$ROOT_DIR" diff --no-renames --name-only -z "$CHANGED_RANGE" --)

        local force_full=0
        for file in "${changed_all[@]+"${changed_all[@]}"}"; do
            if is_style_config_file "$file"; then
                force_full=1
                break
            fi
        done

        if (( force_full == 0 )); then
            CHANGED_SCOPE_ACTIVE=1
            for file in "${changed_all[@]+"${changed_all[@]}"}"; do
                if [[ "$file" == *.swift && -f "$ROOT_DIR/$file" ]] && in_style_paths "$file" && should_include_swift_file "$file"; then
                    SWIFT_FILES+=("$file")
                fi
            done
            SWIFT_FILES_COLLECTED=1
            return 0
        fi
        echo "Style configuration changed in $CHANGED_RANGE; running full-repo style check."
    fi

    for path in "${STYLE_PATHS[@]}"; do
        full="$ROOT_DIR/$path"
        if [[ -f "$full" ]]; then
            if [[ "$path" == *.swift ]] && should_include_swift_file "$path"; then
                SWIFT_FILES+=("$path")
            fi
        elif [[ -d "$full" ]]; then
            while IFS= read -r file; do
                file="${file#"$ROOT_DIR/"}"
                if should_include_swift_file "$file"; then
                    SWIFT_FILES+=("$file")
                fi
            done < <(find "$full" -type f -name '*.swift' -print | LC_ALL=C sort)
        else
            fail "Configured Swift style path does not exist: $path"
        fi
    done
    SWIFT_FILES_COLLECTED=1
}

ensure_swift_files_collected(){
    if (( SWIFT_FILES_COLLECTED == 0 )); then
        collect_swift_files
    fi
}

run_swiftformat(){
    local mode="$1"
    local swiftformat_bin

    ensure_swift_files_collected
    if (( CHANGED_SCOPE_ACTIVE == 1 && ${#SWIFT_FILES[@]} == 0 )); then
        echo "No changed Swift files in style scope; skipping SwiftFormat."
        return 0
    fi
    if (( ${#SWIFT_FILES[@]} == 0 )); then
        fail "No Swift files found in configured style scope."
    fi

    swiftformat_bin="$("$ROOT_DIR/Scripts/install_format_tools.sh" resolve-swiftformat)" || exit

    local args=(--config "$ROOT_DIR/.swiftformat")
    if [[ "${SWIFTFORMAT_NO_CACHE:-0}" != "1" && "${GITHUB_ACTIONS:-}" != "true" ]]; then
        local cache_path="$ROOT_DIR/.build/format-tools/swiftformat.cache"
        mkdir -p "$(dirname "$cache_path")" 2>/dev/null || true
        args+=(--cache "$cache_path")
    fi
    if [[ "$mode" == "check" ]]; then
        args+=(--lint)
    fi
    if [[ "${GITHUB_ACTIONS:-}" == "true" ]]; then
        args+=(--reporter github-actions-log)
    fi

    cd "$ROOT_DIR"
    run "$swiftformat_bin" "${args[@]}" "${SWIFT_FILES[@]}"
}

run_swiftlint(){
    ensure_swift_files_collected
    if (( CHANGED_SCOPE_ACTIVE == 1 && ${#SWIFT_FILES[@]} == 0 )); then
        echo "No changed Swift files in style scope; skipping SwiftLint."
        return 0
    fi

    ensure_tool swiftlint

    local args=(lint --strict --config "$ROOT_DIR/.swiftlint.yml" --quiet --force-exclude)
    if [[ "${GITHUB_ACTIONS:-}" == "true" ]]; then
        args+=(--reporter github-actions-logging)
    fi

    cd "$ROOT_DIR"
    if (( CHANGED_SCOPE_ACTIVE == 1 )); then
        run swiftlint "${args[@]}" -- "${SWIFT_FILES[@]}"
    else
        # Full-repo lint lets SwiftLint discover files from .swiftlint.yml instead of
        # paying the large environment/script-input overhead for every Swift file.
        run swiftlint "${args[@]}"
    fi
}

case "$ACTION" in
    format) run_swiftformat format ;;
    format-check) run_swiftformat check ;;
    lint)
        run_swiftformat check
        run_swiftlint
        ;;
    *)
        echo "ERROR: Unknown subcommand: $ACTION" >&2
        echo "Usage: ./Scripts/swift_style.sh <format|format-check|lint>" >&2
        exit 2
        ;;
esac
