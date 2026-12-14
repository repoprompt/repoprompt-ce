#include "RepoPromptTestSandboxPreflight.h"

#include <stdio.h>
#include <sysexits.h>
#include <unistd.h>

extern bool rp_test_install_defaults(void);
static bool gPreflightPassed = false;

bool rp_test_sandbox_preflight_passed(void) {
    return gPreflightPassed;
}

// Discovery also loads the bundle and can run code before XCTest setUp.
__attribute__((constructor))
static void rp_test_sandbox_preflight(void) {
    if (!rp_test_install_defaults()) {
        fputs("RepoPromptTests refused to start: cannot isolate standard preferences.\n", stderr);
        _exit(EX_CONFIG);
    }
    gPreflightPassed = true;
}
