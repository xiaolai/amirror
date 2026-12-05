#include "WindowFocus.h"
#include <ApplicationServices/ApplicationServices.h>

void bringMirrorWindowForward(pid_t pid) {
    ProcessSerialNumber psn;
    // The PID identifies the individual SDL viewer, even with multiple identical apps.
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    if (GetProcessForPID(pid, &psn) == noErr) {
        SetFrontProcessWithOptions(&psn, kSetFrontProcessFrontWindowOnly);
    }
#pragma clang diagnostic pop
}
