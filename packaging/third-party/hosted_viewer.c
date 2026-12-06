/*
 * amirror's private bridge to its packaged full-device scrcpy process.
 * The host passes a socketpair endpoint on FD 0. All words on the wire are
 * little-endian. The sender owns the frame until write completes.
 */
#include "hosted_viewer.h"

#include <errno.h>
#include <fcntl.h>
#include <math.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <unistd.h>

#include "events.h"
#include "screen.h"
#include "util/log.h"

enum sc_host_event {
    SC_HOST_KEY = 1,
    SC_HOST_MOUSE_BUTTON,
    SC_HOST_MOUSE_MOTION,
    SC_HOST_MOUSE_WHEEL,
    SC_HOST_FILE,
    SC_HOST_BLUR,
    SC_HOST_TEXT,
};

struct sc_host_packet {
    uint32_t kind;
    uint32_t a;
    uint32_t b;
    uint32_t c;
    uint32_t d;
    uint32_t e;
    uint32_t f;
    uint32_t payload_length;
    char text[];
};

struct sc_host_viewer {
    int socket;
    SDL_Thread *reader;
    SDL_Thread *writer;
    SDL_Mutex *lock;
    SDL_Condition *changed;
    bool stopping;
    SDL_Surface *latest;              // Protected by lock until claimed.
    SDL_Texture *target;              // scrcpy event/render thread only.
    int width;
    int height;
    uint32_t keys[SDL_SCANCODE_COUNT];
    uint32_t buttons;
    float mouse_x;
    float mouse_y;
};

// Owned by client startup until the viewer takes it on the main thread.
static int pending_socket = -1;

bool
sc_host_viewer_requested(void) {
    const char *mode = getenv("AMIRROR_HOST_VIEWER");
    return mode && !strcmp(mode, "1");
}

bool
sc_host_viewer_prepare(void) {
    // Keep the host connection private before any ADB subprocess starts.
    int socket = fcntl(STDIN_FILENO, F_DUPFD_CLOEXEC, STDERR_FILENO + 1);
    if (socket < 0) {
        return false;
    }
    int null = open("/dev/null", O_RDONLY | O_CLOEXEC);
    if (null < 0) {
        close(socket);
        return false;
    }
    int redirected = dup2(null, STDIN_FILENO);
    close(null);
    if (redirected < 0) {
        close(socket);
        return false;
    }
    pending_socket = socket;
    return true;
}

void
sc_host_viewer_close_pending(void) {
    if (pending_socket >= 0) {
        close(pending_socket);
        pending_socket = -1;
    }
}

static bool
host_read(int fd, void *data, size_t len) {
    unsigned char *p = data;
    while (len) {
        ssize_t n = recv(fd, p, len, 0);
        if (n < 0 && errno == EINTR) {
            continue;
        }
        if (n <= 0) {
            return false;
        }
        p += n;
        len -= n;
    }
    return true;
}

static bool
host_write(int fd, const void *data, size_t len) {
    const unsigned char *p = data;
    while (len) {
        ssize_t n = send(fd, p, len, 0);
        if (n < 0 && errno == EINTR) {
            continue;
        }
        if (n <= 0) {
            return false;
        }
        p += n;
        len -= n;
    }
    return true;
}

static int SDLCALL
host_read_input(void *data) {
    struct sc_host_viewer *host = data;
    struct sc_host_packet header;

    while (host_read(host->socket, &header, sizeof(header))) {
        uint32_t length = SDL_Swap32LE(header.payload_length);
        uint32_t kind = SDL_Swap32LE(header.kind);
        if (length > 16 * 1024 || (!!length != (kind == SC_HOST_FILE || kind == SC_HOST_TEXT))) {
            break;
        }

        struct sc_host_packet *packet = malloc(sizeof(header) + length + 1);
        if (!packet) {
            break;
        }
        *packet = header;
        if (!host_read(host->socket, packet->text, length)) {
            free(packet);
            break;
        }
        packet->text[length] = '\0';
        if (!sc_push_event_with_data(SC_EVENT_HOST_INPUT, packet)) {
            free(packet);
            break;
        }
    }

    // Closing the app or a broken socket still uses scrcpy's normal teardown,
    // including its recorder finalization and device settings restoration.
    SDL_LockMutex(host->lock);
    bool stopping = host->stopping;
    SDL_UnlockMutex(host->lock);
    if (!stopping) {
        sc_push_event(SDL_EVENT_QUIT);
    }
    return 0;
}

static bool
host_write_surface(int socket, const SDL_Surface *surface) {
    size_t row = (size_t) surface->w * 4;
    uint32_t header[] = {
        SDL_Swap32LE((uint32_t) surface->w),
        SDL_Swap32LE((uint32_t) surface->h),
        SDL_Swap32LE((uint32_t) (row * surface->h)),
        0,
    };

    if (!host_write(socket, header, sizeof(header))) {
        return false;
    }
    if (surface->pitch == (int) row) {
        return host_write(socket, surface->pixels, row * surface->h);
    }
    const unsigned char *pixels = surface->pixels;
    for (int y = 0; y < surface->h; ++y) {
        if (!host_write(socket, pixels + (size_t) surface->pitch * y, row)) {
            return false;
        }
    }
    return true;
}

static int SDLCALL
host_write_frames(void *data) {
    struct sc_host_viewer *host = data;
    while (true) {
        SDL_LockMutex(host->lock);
        while (!host->latest && !host->stopping) {
            SDL_WaitCondition(host->changed, host->lock);
        }
        SDL_Surface *frame = host->latest;
        host->latest = NULL;
        bool stopping = host->stopping;
        SDL_UnlockMutex(host->lock);
        bool ok = !stopping && host_write_surface(host->socket, frame);
        SDL_DestroySurface(frame);
        if (!ok) {
            shutdown(host->socket, SHUT_RDWR);
            return 0;
        }
    }
}

struct sc_host_viewer *
sc_host_viewer_create(void) {
    if (pending_socket < 0) {
        return NULL;
    }
    struct sc_host_viewer *host = calloc(1, sizeof(*host));
    if (!host) {
        return NULL;
    }
    host->socket = pending_socket;
    pending_socket = -1;

    const int enabled = 1;
    const struct timeval write_timeout = { .tv_sec = 3 };
    if (setsockopt(host->socket, SOL_SOCKET, SO_NOSIGPIPE, &enabled, sizeof(enabled))
            || setsockopt(host->socket, SOL_SOCKET, SO_SNDTIMEO, &write_timeout, sizeof(write_timeout))) {
        goto fail;
    }
    host->lock = SDL_CreateMutex();
    host->changed = SDL_CreateCondition();
    if (!host->lock || !host->changed) {
        goto fail;
    }
    host->writer = SDL_CreateThread(host_write_frames, "amirror-video", host);
    host->reader = SDL_CreateThread(host_read_input, "amirror-input", host);
    if (!host->writer || !host->reader) {
        goto fail;
    }
    return host;

fail:
    sc_host_viewer_destroy(host);
    return NULL;
}

void
sc_host_viewer_destroy(struct sc_host_viewer *host) {
    if (!host) {
        return;
    }
    if (host->lock) {
        SDL_LockMutex(host->lock);
        host->stopping = true;
        SDL_SignalCondition(host->changed);
        SDL_UnlockMutex(host->lock);
    }
    shutdown(host->socket, SHUT_RDWR);
    if (host->reader) {
        SDL_WaitThread(host->reader, NULL);
    }
    if (host->writer) {
        SDL_WaitThread(host->writer, NULL);
    }
    close(host->socket);
    SDL_DestroyTexture(host->target);
    SDL_DestroySurface(host->latest);
    SDL_DestroyCondition(host->changed);
    SDL_DestroyMutex(host->lock);
    free(host);

    SDL_Event event;
    while (sc_dequeue_event(SC_EVENT_HOST_INPUT, &event)) {
        free(event.user.data1);
    }
}

bool
sc_host_viewer_begin_frame(struct sc_host_viewer *host, SDL_Renderer *renderer,
                            int width, int height) {
    // Bound allocations on malformed or unsupported Android display sizes.
    if (width <= 0 || height <= 0 || width > 8192 || height > 8192
            || (uint64_t) width * height * 4 > 128 * 1024 * 1024) {
        return false;
    }
    if (!host->target || width != host->width || height != host->height) {
        SDL_DestroyTexture(host->target);
        host->target = SDL_CreateTexture(renderer, SDL_PIXELFORMAT_BGRA32,
                                         SDL_TEXTUREACCESS_TARGET, width, height);
        if (!host->target) {
            return false;
        }
        host->width = width;
        host->height = height;
    }
    return SDL_SetRenderTarget(renderer, host->target);
}

void
sc_host_viewer_frame(struct sc_host_viewer *host, SDL_Renderer *renderer) {
    SDL_Surface *frame = SDL_RenderReadPixels(renderer, NULL);
    SDL_SetRenderTarget(renderer, NULL);
    if (!frame) {
        return;
    }
    if (frame->format != SDL_PIXELFORMAT_BGRA32) {
        SDL_Surface *converted = SDL_ConvertSurface(frame, SDL_PIXELFORMAT_BGRA32);
        SDL_DestroySurface(frame);
        frame = converted;
        if (!frame) {
            return;
        }
    }

    SDL_LockMutex(host->lock);
    SDL_Surface *old = host->latest;
    host->latest = frame;
    SDL_SignalCondition(host->changed);
    SDL_UnlockMutex(host->lock);
    SDL_DestroySurface(old);
}

static float
host_float(uint32_t value) {
    float number;
    value = SDL_Swap32LE(value);
    memcpy(&number, &value, sizeof(number));
    return isfinite(number) ? number : 0;
}

static float
host_position(uint32_t value, float start, float size) {
    float fraction = host_float(value);
    return start + SDL_clamp(fraction, 0, 1) * SDL_max(size - 1, 0);
}

static void
host_release_input(struct sc_host_viewer *host, struct sc_screen *screen) {
    SDL_SetModState(SDL_KMOD_NONE);
    for (SDL_Scancode scan = 0; scan < SDL_SCANCODE_COUNT; ++scan) {
        if (host->keys[scan]) {
            SDL_Event event = { .key = {
                .type = SDL_EVENT_KEY_UP,
                .scancode = scan,
                .key = host->keys[scan],
            }};
            sc_input_manager_handle_event(&screen->im, &event);
            host->keys[scan] = 0;
        }
    }

    if (screen->rect.w && screen->rect.h) {
        for (uint8_t button = SDL_BUTTON_LEFT; button <= SDL_BUTTON_X2; ++button) {
            if (host->buttons & SDL_BUTTON_MASK(button)) {
                SDL_Event event = { .button = {
                    .type = SDL_EVENT_MOUSE_BUTTON_UP,
                    .button = button,
                    .x = host->mouse_x,
                    .y = host->mouse_y,
                }};
                sc_input_manager_handle_event(&screen->im, &event);
            }
        }
    }
    host->buttons = 0;
}

void
sc_host_viewer_receive(struct sc_host_viewer *host, void *data,
                      struct sc_screen *screen) {
    struct sc_host_packet *packet = data;
    if (!host || !screen->window_shown || screen->disconnected) {
        free(packet);
        return;
    }

    bool pointer_ready = screen->rect.w > 0 && screen->rect.h > 0;
    uint32_t a = SDL_Swap32LE(packet->a);
    uint32_t b = SDL_Swap32LE(packet->b);
    uint32_t c = SDL_Swap32LE(packet->c);
    uint32_t d = SDL_Swap32LE(packet->d);
    uint32_t e = SDL_Swap32LE(packet->e);
    uint32_t f = SDL_Swap32LE(packet->f);
    SDL_Event event = {0};
    switch (SDL_Swap32LE(packet->kind)) {
        case SC_HOST_KEY:
            if (a < SDL_SCANCODE_COUNT && c <= UINT16_MAX) {
                event.key = (SDL_KeyboardEvent) {
                    .type = d ? SDL_EVENT_KEY_DOWN : SDL_EVENT_KEY_UP,
                    .scancode = (SDL_Scancode) a,
                    .key = (SDL_Keycode) b,
                    .mod = (SDL_Keymod) c,
                    .down = d != 0,
                    .repeat = e != 0,
                };
                SDL_SetModState(event.key.mod);
                host->keys[a] = d ? b : 0;
            }
            break;
        case SC_HOST_MOUSE_BUTTON:
            if (pointer_ready && c >= SDL_BUTTON_LEFT && c <= SDL_BUTTON_X2) {
                host->mouse_x = host_position(packet->a, screen->rect.x, screen->rect.w);
                host->mouse_y = host_position(packet->b, screen->rect.y, screen->rect.h);
                host->buttons = d ? host->buttons | SDL_BUTTON_MASK(c)
                                  : host->buttons & ~SDL_BUTTON_MASK(c);
                event.button = (SDL_MouseButtonEvent) {
                    .type = d ? SDL_EVENT_MOUSE_BUTTON_DOWN : SDL_EVENT_MOUSE_BUTTON_UP,
                    .button = (uint8_t) c,
                    .down = d != 0,
                    .clicks = (uint8_t) SDL_min(e, UINT8_MAX),
                    .x = host->mouse_x,
                    .y = host->mouse_y,
                };
                SDL_SetModState((SDL_Keymod) f);
            }
            break;
        case SC_HOST_MOUSE_MOTION:
            if (pointer_ready) {
                host->mouse_x = host_position(packet->a, screen->rect.x, screen->rect.w);
                host->mouse_y = host_position(packet->b, screen->rect.y, screen->rect.h);
                event.motion = (SDL_MouseMotionEvent) {
                    .type = SDL_EVENT_MOUSE_MOTION,
                    .state = c,
                    .x = host->mouse_x,
                    .y = host->mouse_y,
                };
            }
            break;
        case SC_HOST_MOUSE_WHEEL:
            if (pointer_ready) {
                event.wheel = (SDL_MouseWheelEvent) {
                    .type = SDL_EVENT_MOUSE_WHEEL,
                    .mouse_x = host_position(packet->a, screen->rect.x, screen->rect.w),
                    .mouse_y = host_position(packet->b, screen->rect.y, screen->rect.h),
                    .x = host_float(packet->c),
                    .y = host_float(packet->d),
                };
            }
            break;
        case SC_HOST_FILE:
            event.drop.type = SDL_EVENT_DROP_FILE;
            event.drop.data = packet->text;
            break;
        case SC_HOST_TEXT:
            event.text.type = SDL_EVENT_TEXT_INPUT;
            event.text.text = packet->text;
            break;
        case SC_HOST_BLUR:
            host_release_input(host, screen);
            break;
    }
    if (event.type) {
        sc_input_manager_handle_event(&screen->im, &event);
    }
    free(packet);
}
