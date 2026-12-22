#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

./Scripts/source_layout_guardrails.sh
./Scripts/contributor_allowlist_guardrails.sh
./Scripts/swiftpm_notice_guardrails.sh
./Scripts/codex_vendor_guardrails.sh
./Scripts/headless_runtime_guardrails.sh
python3 Scripts/overseer_authorization_guardrails.py
./Scripts/xcframework_declared_paths_guardrails.sh
python3 Scripts/modularization_metrics.py check
python3 Scripts/test_modularization_metrics.py
python3 Scripts/core_module_purity_guardrails.py check
python3 Scripts/test_core_module_purity_guardrails.py
python3 Scripts/app_shell_reactivity_guardrails.py check
python3 Scripts/test_app_shell_reactivity_guardrails.py
python3 Scripts/modularization_modules.py
