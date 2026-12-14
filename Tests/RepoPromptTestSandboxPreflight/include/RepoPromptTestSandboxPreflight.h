#ifndef REPOPROMPT_TEST_SANDBOX_PREFLIGHT_H
#define REPOPROMPT_TEST_SANDBOX_PREFLIGHT_H

#include <stdbool.h>

bool rp_test_sandbox_preflight_passed(void);

/// Compare a caller's unretained standard defaults instance with the verified test suite.
bool rp_test_is_isolated_defaults(const void *defaults);

#endif
