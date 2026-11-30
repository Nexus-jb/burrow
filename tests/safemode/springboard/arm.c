// SPDX-License-Identifier: Apache-2.0
//
// burrow-springboard-crash: posts the notification that makes an armed
// BurrowSpringBoardProbe crash SpringBoard (see probe_tweak.c). "sudo
// burrow-tests springboard" arms the tweak and runs it.

#include <notify.h>
#include <stdio.h>

int main(void) {
    uint32_t status = notify_post("com.nexusjb.burrow-tests.crash-springboard");
    if (status != NOTIFY_STATUS_OK) {
        fprintf(stderr, "burrow-springboard-crash: the notification could not be posted (%u)\n", status);
        return 1;
    }
    return 0;
}
