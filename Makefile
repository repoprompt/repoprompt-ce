.PHONY: ci-workflow-selftest check-fast help doctor setup install-format-tools format-tools-status format format-check lint install-debug-cli uninstall-debug-cli debug-cli-status codex-acquire codex-status codex-update-candidate resolve build run test guardrails codex-schema-check conductor-selftest new-module ci-app-test-runner-selftest release-selftest release-sync-cli-version release-preflight release-artifact install-local-production xcode xcode-open xcode-generate xcode-check xcode-validate xcode-clean dev-status dev-build dev-swift-build dev-run dev-launch-existing dev-codex-schema-check dev-test dev-provider-test dev-smoke dev-smoke-launch dev-format dev-format-check dev-lint dev-format-tools-status dev-check-format-tools dev-install-format-tools dev-release-preflight dev-release-artifact dev-install-local-production dev-stop-app dev-daemon-stop clean dev-fresh-profile

PRODUCT ?= all
CODEX_ARCH ?= all

help:
	@printf '%s\n' 'Usage: make <target>'
	@printf '\n%s\n' 'Common targets:'
	@printf '  %-30s %s\n' 'doctor' 'Verify local Swift/Xcode setup and diagnostics'
	@printf '  %-30s %s\n' 'setup' 'Install format tools, run doctor, and resolve packages'
	@printf '  %-30s %s\n' 'build' 'Build and package the debug app'
	@printf '  %-30s %s\n' 'run' 'Build, package, and launch the debug app'
	@printf '  %-30s %s\n' 'test' 'Run the Swift test suite'
	@printf '  %-30s %s\n' 'check-fast' 'Local whitespace, guardrails and CI harness checks; no Swift build or app launch'
	@printf '  %-30s %s\n' 'guardrails' 'Run source layout and repository guardrails'
	@printf '  %-30s %s\n' 'codex-schema-check' 'Validate bounded app-server assumptions against generated Codex schemas'
	@printf '  %-30s %s\n' 'clean' 'Remove .build'
	@printf '\n%s\n' 'Coordinated developer daemon targets:'
	@printf '  %-30s %s\n' 'dev-status' 'Show conductor daemon status'
	@printf '  %-30s %s\n' 'dev-build' 'Coordinated debug app package build'
	@printf '  %-30s %s\n' 'dev-swift-build' 'Coordinated Swift build; override with PRODUCT=name'
	@printf '  %-30s %s\n' 'dev-run' 'Coordinated debug app build and launch'
	@printf '  %-30s %s\n' 'dev-launch-existing' 'Reuse packaged debug app and profile from this checkout'
	@printf '  %-30s %s\n' 'dev-fresh-profile' 'Reuse packaged debug app; explicitly import production profile'
	@printf '  %-30s %s\n' 'dev-codex-schema-check' 'Coordinated Codex app-server schema validation'
	@printf '  %-30s %s\n' 'dev-test' 'Coordinated test run; set MODULE=Tests target or FILTER=suite'
	@printf '  %-30s %s\n' 'dev-provider-test' 'Run provider package tests; override with FILTER=name'
	@printf '  %-30s %s\n' 'dev-smoke' 'Run non-disruptive live debug app smoke checks'
	@printf '  %-30s %s\n' 'dev-smoke-launch' 'Launch debug app, then run smoke checks'
	@printf '  %-30s %s\n' 'dev-stop-app' 'Stop the coordinated debug app'
	@printf '  %-30s %s\n' 'dev-daemon-stop' 'Stop the conductor daemon'
	@printf '\n%s\n' 'Style targets:'
	@printf '  %-30s %s\n' 'format' 'Format Swift files directly'
	@printf '  %-30s %s\n' 'format-check' 'Check Swift formatting directly'
	@printf '  %-30s %s\n' 'lint' 'Run direct format-check and SwiftLint'
	@printf '  %-30s %s\n' 'dev-format' 'Coordinated Swift formatting'
	@printf '  %-30s %s\n' 'dev-format-check' 'Coordinated Swift formatting check'
	@printf '  %-30s %s\n' 'dev-lint' 'Coordinated format-check and SwiftLint'
	@printf '  %-30s %s\n' 'install-format-tools' 'Install SwiftFormat and SwiftLint'
	@printf '  %-30s %s\n' 'format-tools-status' 'Show direct format tool status'
	@printf '  %-30s %s\n' 'dev-install-format-tools' 'Coordinated format tool install'
	@printf '  %-30s %s\n' 'dev-format-tools-status' 'Show coordinated format tool status'
	@printf '  %-30s %s\n' 'dev-check-format-tools' 'Check coordinated format tool availability'
	@printf '\n%s\n' 'Debug CLI targets:'
	@printf '  %-30s %s\n' 'install-debug-cli' 'Build and install the CE debug CLI'
	@printf '  %-30s %s\n' 'uninstall-debug-cli' 'Uninstall the CE debug CLI'
	@printf '  %-30s %s\n' 'debug-cli-status' 'Show CE debug CLI status'
	@printf '  %-30s %s\n' 'codex-acquire' 'Acquire and verify pinned Codex package(s); override with CODEX_ARCH=host|arm64|x86_64'
	@printf '  %-30s %s\n' 'codex-status' 'Verify cached pinned Codex packages without network access'
	@printf '  %-30s %s\n' 'codex-update-candidate' 'Prepare review-only stable Codex update evidence; set one CODEX_CANDIDATE selector'
	@printf '\n%s\n' 'Xcode workspace targets:'
	@printf '  %-30s %s\n' 'xcode' 'Generate and open the disposable Xcode workspace'
	@printf '  %-30s %s\n' 'xcode-generate' 'Generate the disposable Xcode workspace'
	@printf '  %-30s %s\n' 'xcode-check' 'Check generated Xcode workspace state'
	@printf '  %-30s %s\n' 'xcode-validate' 'Full Xcode workspace validation, including xcodebuild -list'
	@printf '  %-30s %s\n' 'xcode-clean' 'Remove generated Xcode workspace metadata'
	@printf '\n%s\n' 'Release targets:'
	@printf '  %-30s %s\n' 'release-preflight' 'Run release preflight directly'
	@printf '  %-30s %s\n' 'release-artifact' 'Build release artifact directly'
	@printf '  %-30s %s\n' 'install-local-production' 'Install a local production app'
	@printf '  %-30s %s\n' 'dev-release-preflight' 'Coordinated release preflight'
	@printf '  %-30s %s\n' 'dev-release-artifact' 'Coordinated release artifact build'
	@printf '  %-30s %s\n' 'dev-install-local-production' 'Coordinated local production install'
	@printf '\n%s\n' 'Internal/test targets:'
	@printf '  %-30s %s\n' 'resolve' 'Resolve Swift packages'
	@printf '  %-30s %s\n' 'conductor-selftest' 'Run conductor/tooling self-tests'
	@printf '  %-30s %s\n' 'new-module' 'Print module scaffolding checklist; set NAME= and FAMILY='
	@printf '  %-30s %s\n' 'ci-app-test-runner-selftest' 'Run hosted CI app-test runner self-tests'
	@printf '  %-30s %s\n' 'release-selftest' 'Run release tooling self-tests'
	@printf '  %-30s %s\n' 'release-sync-cli-version' 'Sync CLI version for release tooling'

doctor:
	./Scripts/doctor.sh

setup:
	./Scripts/install_format_tools.sh install
	./Scripts/doctor.sh
	swift package resolve

install-format-tools:
	./Scripts/install_format_tools.sh install

format-tools-status:
	./Scripts/install_format_tools.sh status

format:
	./Scripts/swift_style.sh format

format-check:
	./Scripts/swift_style.sh format-check

lint:
	./Scripts/swift_style.sh lint

install-debug-cli:
	./Scripts/install_debug_cli.sh install --build

uninstall-debug-cli:
	./Scripts/install_debug_cli.sh uninstall

debug-cli-status:
	./Scripts/install_debug_cli.sh status

codex-acquire:
	python3 Scripts/codex_runtime_artifact.py acquire --arch $(CODEX_ARCH) --cache-root "$${REPOPROMPT_CODEX_CACHE_ROOT:-.build/codex-runtime}"

codex-status:
	python3 Scripts/codex_runtime_artifact.py status --cache-root "$${REPOPROMPT_CODEX_CACHE_ROOT:-.build/codex-runtime}"

codex-update-candidate:
	@set --; count=0; \
	if [ -n "$(CODEX_CANDIDATE_VERSION)" ]; then count=$$((count + 1)); set -- "$$@" --version "$(CODEX_CANDIDATE_VERSION)"; fi; \
	if [ -n "$(CODEX_CANDIDATE_TAG)" ]; then count=$$((count + 1)); set -- "$$@" --tag "$(CODEX_CANDIDATE_TAG)"; fi; \
	if [ "$(CODEX_CANDIDATE_LATEST)" = "1" ]; then count=$$((count + 1)); set -- "$$@" --latest-stable; fi; \
	if [ "$$count" -ne 1 ]; then \
		echo "Set exactly one of CODEX_CANDIDATE_VERSION=X.Y.Z, CODEX_CANDIDATE_TAG=rust-vX.Y.Z, or CODEX_CANDIDATE_LATEST=1" >&2; \
		exit 1; \
	fi; \
	python3 Scripts/codex_update_candidate.py "$$@"

resolve:
	swift package resolve

build:
	./Scripts/package_app.sh debug

run:
	./Scripts/run.sh

test:
	swift test

# Deliberately serial even under make -j: fail before starting the next phase.
# This is an iteration check, not a replacement for preflight or full CI.
check-fast:
	git diff --check
	git diff --cached --check
	$(MAKE) guardrails
	$(MAKE) ci-app-test-runner-selftest
	@printf '%s\n' 'Fast checks passed. Swift lint/tests/builds, secret scans and release qualification were NOT run.'

guardrails:
	./Scripts/guardrails.sh

codex-schema-check:
	python3 Scripts/check_codex_app_server_schema.py

new-module:
	python3 Scripts/modularization_new_module.py --name "$(NAME)" --family "$(FAMILY)"

.PHONY: conductor-portable-selftest release-portable-selftest ci-macos-selftest
conductor-selftest:
	$(MAKE) conductor-portable-selftest
	python3 Scripts/test_local_production_installer.py

conductor-portable-selftest:
	$(MAKE) ci-app-test-runner-selftest
	python3 Scripts/test_codex_app_server_schema.py
	python3 Scripts/test_debug_app_process.py
	python3 Scripts/test_conductor_diagnostics.py
	python3 Scripts/test_contribution_preflight.py
	python3 Scripts/test_modularization_metrics.py
	python3 Scripts/test_modularization_t0.py
	python3 Scripts/test_source_layout_resource_guard.py
	python3 Scripts/test_modularization_index_graph.py
	python3 Scripts/test_conductor_job_timings.py
	python3 Scripts/test_conductor_job_phases.py
	python3 Scripts/test_conductor_cache_retry.py
	python3 Scripts/test_conductor_storage_retention.py
	python3 Scripts/test_conductor_heavy_admission.py
	python3 Scripts/test_security_inventory.py

.PHONY: ci-portable-selftest
ci-portable-selftest:
	$(MAKE) conductor-portable-selftest
	$(MAKE) release-portable-selftest

ci-macos-selftest:
	python3 Scripts/test_ci_app_test_runner.py
	python3 Scripts/test_local_production_installer.py
	python3 -B Scripts/test_tip_history.py
	python3 Scripts/test_tip_history_seed.py ArchiveTests.test_real_ditto_and_codesign_reject_unsigned_fixture_without_running_it
	python3 Scripts/test_modularization_index_graph.py LibraryBindingTests

ci-workflow-selftest:
	python3 Scripts/test_ci_admission.py
	python3 Scripts/test_ci_build_cache_mtimes.py
	python3 Scripts/test_ci_cache_prune.py
	python3 Scripts/test_ci_recovery.py
	python3 Scripts/test_ci_job_diagnostics.py
	python3 Scripts/test_modularization_tooling.py
	python3 Scripts/test_fast_check.py

ci-app-test-runner-selftest:
	$(MAKE) ci-workflow-selftest
	python3 Scripts/test_ci_app_test_runner.py
	python3 Scripts/test_ci_test_coverage.py
	python3 Scripts/test_ci_resolve_packages.py

release-selftest:
	$(MAKE) release-portable-selftest
	python3 -B Scripts/test_tip_history.py

release-portable-selftest:
	python3 Scripts/test_tip_ci_selection.py
	python3 Scripts/test_ci_release_cache.py
	python3 -B Scripts/test_tip_history_admission.py
	python3 -B Scripts/test_tip_history_seed.py
	python3 -B Scripts/test_tip_release_history_hooks.py
	python3 -B Scripts/tip_history.py lint-fragments --root .
	python3 Scripts/test_release_tooling.py
	python3 -B Scripts/test_identity_rollout_capabilities.py
	python3 Scripts/test_macos_runtime_symbols.py
	python3 Scripts/test_macos_compatibility.py
	python3 Scripts/test_publish_tip_release.py
	python3 Scripts/test_codex_runtime_artifact.py
	python3 Scripts/test_codex_update_candidate.py
	python3 Scripts/test_codex_update_workflow.py
	./Scripts/test_release_split_metadata_root.sh

release-sync-cli-version:
	./Scripts/release.sh sync-cli-version

release-preflight:
	./Scripts/release.sh preflight

release-artifact:
	./Scripts/release.sh artifact

install-local-production:
	./Scripts/install_local_production.sh

xcode: xcode-open

xcode-open: xcode-generate
	open "$$(python3 Scripts/generate_xcode_workspace.py print-path)"

xcode-generate:
	python3 Scripts/generate_xcode_workspace.py generate

xcode-check:
	python3 Scripts/generate_xcode_workspace.py check

xcode-validate: xcode-generate
	python3 Scripts/generate_xcode_workspace.py validate --xcodebuild-list

xcode-clean:
	rm -rf .build/xcode .build/xcode-custom

dev-status:
	./conductor status

dev-build:
	./conductor build

dev-swift-build:
	./conductor swift-build --product $(PRODUCT)

dev-run:
	./conductor run

dev-launch-existing:
	./conductor app launch-existing --require-current

dev-fresh-profile:
	./conductor app launch-existing --require-current -- --fresh-profile

dev-codex-schema-check:
	./conductor codex-schema-check

dev-test:
	python3 Scripts/modularization_dev_test.py$(if $(MODULE), --module '$(MODULE)')$(if $(FILTER), --filter '$(FILTER)')$(if $(TEST_PRODUCT), --test-product '$(TEST_PRODUCT)')

dev-provider-test:
	./conductor provider-test$(if $(TEST_PRODUCT), --test-product $(TEST_PRODUCT))$(if $(FILTER), --filter $(FILTER))

dev-smoke:
	./conductor smoke

dev-smoke-launch:
	./conductor smoke --launch

dev-format:
	./conductor format

dev-format-check:
	./conductor format-check

dev-lint:
	./conductor lint

dev-format-tools-status:
	./conductor format-tools-status

dev-check-format-tools:
	./conductor check-format-tools

dev-install-format-tools:
	./conductor install-format-tools

dev-release-preflight:
	./conductor release preflight

dev-release-artifact:
	./conductor release artifact

dev-install-local-production:
	./conductor release local-install

dev-stop-app:
	./conductor app stop

dev-daemon-stop:
	./conductor daemon stop

clean:
	rm -rf .build
