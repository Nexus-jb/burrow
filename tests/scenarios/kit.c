// SPDX-License-Identifier: Apache-2.0
//
// libScenarioKit.dylib: the library of the scenario tweak ScenarioKit,
// which its package installs outside the tweak directory, as some tweaks
// keep their code in a library of their own (see docs/scenarios.md).

#include <string.h>

__attribute__((visibility("default"), noinline, disable_tail_calls)) unsigned long scenario_kit_measure(const char *text);

unsigned long scenario_kit_measure(const char *text) {
    // A bug in the library: it measures text it was not given.
    return strlen(text) + 1;
}
