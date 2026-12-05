#include <stdlib.h>
#include <string.h>

extern void ADBMirrorScheduleChrome(void);

// The host opts in only for its own packaged scrcpy process.
__attribute__((constructor))
static void loadMirrorChrome(void) {
    const char *enabled = getenv("ADB_MIRROR_CHROME");
    if (!enabled || strcmp(enabled, "1")) return;
    unsetenv("DYLD_INSERT_LIBRARIES");
    unsetenv("ADB_MIRROR_CHROME");
    ADBMirrorScheduleChrome();
}

// The bundled client statically links SDL 3. Its public event ABI is stable, but
// we build the chrome without requiring SDL headers or a separate SDL library.
#include <dlfcn.h>
#include <stdbool.h>
#include <stdint.h>

typedef union {
    struct {
        uint32_t type, reserved;
        uint64_t timestamp;
        uint32_t window_id, keyboard_id, scancode, key;
        uint16_t modifiers, raw;
        bool down, repeat;
    } keyboard;
    uint8_t padding[128];
} MirrorSDLEvent;

bool ADBMirrorSetScreenPower(bool on) {
    typedef bool (*PushEvent)(MirrorSDLEvent *);
    PushEvent push = (PushEvent)dlsym(RTLD_MAIN_ONLY, "SDL_PushEvent");
    if (!push) return false;

    // Default scrcpy shortcut: left Command + O. Shift requests screen on.
    // Each packaged client has exactly one viewer and its own controller.
    enum { keyDown = 0x300, keyUp, keyO = 0x6f, scanO = 18, leftCommand = 0x0400, leftShift = 1 };
    MirrorSDLEvent event = {0};
    event.keyboard.type = keyDown;
    event.keyboard.key = keyO;
    event.keyboard.scancode = scanO;
    event.keyboard.modifiers = leftCommand | (on ? leftShift : 0);
    event.keyboard.down = true;
    if (!push(&event)) return false;
    event.keyboard.type = keyUp;
    event.keyboard.down = false;
    push(&event);
    return true;
}
