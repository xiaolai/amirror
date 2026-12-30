/*
 * Minimal native PipeWire RT playback hook for aMirror v2 Linux GNOME shell.
 * Pulls interleaved f32 stereo frames directly from core-rt via amirror_audio_read()
 * inside PipeWire's real-time process callback (zero glib::timeout_add* polling).
 */

#include <stdint.h>
#include <string.h>

extern uint32_t amirror_audio_read(uint64_t session_id, float *out_interleaved, uint32_t frames);

#if AMIRROR_HAVE_PIPEWIRE

#include <pipewire/pipewire.h>
#include <pthread.h>
#include <spa/param/audio/format-utils.h>
#include <spa/pod/builder.h>
#include <stdatomic.h>

typedef struct AmirrorPwState {
    pthread_mutex_t lock;
    struct pw_thread_loop *loop;
    struct pw_stream *stream;
    _Atomic uint64_t session_id;
    _Atomic int active;
    _Atomic int armed;
} AmirrorPwState;

static AmirrorPwState g_pw = {
    .lock = PTHREAD_MUTEX_INITIALIZER,
    .loop = NULL,
    .stream = NULL,
    .session_id = 0,
    .active = 0,
    .armed = 0,
};

static void on_state_changed(
    void *userdata,
    enum pw_stream_state old_state,
    enum pw_stream_state state,
    const char *error
) {
    (void)old_state;
    (void)error;
    AmirrorPwState *st = (AmirrorPwState *)userdata;
    if (state == PW_STREAM_STATE_STREAMING) {
        atomic_store_explicit(&st->active, 1, memory_order_release);
    } else if (state == PW_STREAM_STATE_PAUSED ||
               state == PW_STREAM_STATE_UNCONNECTED ||
               state == PW_STREAM_STATE_ERROR) {
        atomic_store_explicit(&st->active, 0, memory_order_release);
        if (state == PW_STREAM_STATE_UNCONNECTED || state == PW_STREAM_STATE_ERROR) {
            atomic_store_explicit(&st->armed, 0, memory_order_release);
        }
    }
}

static void on_process(void *userdata) {
    AmirrorPwState *st = (AmirrorPwState *)userdata;
    struct pw_buffer *b = pw_stream_dequeue_buffer(st->stream);
    if (!b) {
        return;
    }
    struct spa_buffer *buf = b->buffer;
    if (!buf || buf->n_datas == 0 || !buf->datas[0].chunk) {
        pw_stream_queue_buffer(st->stream, b);
        return;
    }
    float *dst = (float *)buf->datas[0].data;
    if (!dst) {
        pw_stream_queue_buffer(st->stream, b);
        return;
    }

    const uint32_t stride = sizeof(float) * 2;
    uint32_t n_frames = buf->datas[0].maxsize / stride;
    if (b->requested > 0 && b->requested < n_frames) {
        n_frames = (uint32_t)b->requested;
    }
    if (n_frames > 0) {
        const uint64_t sid = atomic_load_explicit(&st->session_id, memory_order_acquire);
        (void)amirror_audio_read(sid, dst, n_frames);
    }
    buf->datas[0].chunk->offset = 0;
    buf->datas[0].chunk->stride = (int32_t)stride;
    buf->datas[0].chunk->size = n_frames * stride;

    pw_stream_queue_buffer(st->stream, b);
}

static const struct pw_stream_events kStreamEvents = {
    PW_VERSION_STREAM_EVENTS,
    .state_changed = on_state_changed,
    .process = on_process,
};

static void teardown_locked(void) {
    atomic_store_explicit(&g_pw.active, 0, memory_order_release);
    atomic_store_explicit(&g_pw.armed, 0, memory_order_release);
    if (g_pw.loop) {
        pw_thread_loop_stop(g_pw.loop);
    }
    if (g_pw.stream) {
        pw_stream_destroy(g_pw.stream);
        g_pw.stream = NULL;
    }
    if (g_pw.loop) {
        pw_thread_loop_destroy(g_pw.loop);
        g_pw.loop = NULL;
    }
}

int32_t amirror_pw_audio_available(void) {
    return 1;
}

int32_t amirror_pw_audio_running(void) {
    return atomic_load_explicit(&g_pw.active, memory_order_acquire) ? 1 : 0;
}

int32_t amirror_pw_audio_start(uint64_t session_id) {
    pthread_mutex_lock(&g_pw.lock);
    atomic_store_explicit(&g_pw.session_id, session_id, memory_order_release);
    if (g_pw.loop && atomic_load_explicit(&g_pw.armed, memory_order_acquire)) {
        pthread_mutex_unlock(&g_pw.lock);
        return 0;
    }
    if (g_pw.loop || g_pw.stream) {
        teardown_locked();
    }

    pw_init(NULL, NULL);
    g_pw.loop = pw_thread_loop_new("amirror-audio", NULL);
    if (!g_pw.loop) {
        pthread_mutex_unlock(&g_pw.lock);
        return -1;
    }

    struct pw_properties *props = pw_properties_new(
        PW_KEY_MEDIA_TYPE, "Audio",
        PW_KEY_MEDIA_CATEGORY, "Playback",
        PW_KEY_MEDIA_ROLE, "Screen",
        PW_KEY_APP_NAME, "amirror",
        NULL
    );

    g_pw.stream = pw_stream_new_simple(
        pw_thread_loop_get_loop(g_pw.loop),
        "amirror-device-audio",
        props,
        &kStreamEvents,
        &g_pw
    );
    if (!g_pw.stream) {
        teardown_locked();
        pthread_mutex_unlock(&g_pw.lock);
        return -2;
    }

    uint8_t buffer[1024];
    struct spa_pod_builder pod = SPA_POD_BUILDER_INIT(buffer, sizeof(buffer));
    struct spa_audio_info_raw info = SPA_AUDIO_INFO_RAW_INIT(
        .format = SPA_AUDIO_FORMAT_F32,
        .channels = 2,
        .rate = 48000
    );
    const struct spa_pod *params[1];
    params[0] = spa_format_audio_raw_build(&pod, SPA_PARAM_EnumFormat, &info);

    atomic_store_explicit(&g_pw.armed, 1, memory_order_release);
    int rc = pw_stream_connect(
        g_pw.stream,
        PW_DIRECTION_OUTPUT,
        PW_ID_ANY,
        (enum pw_stream_flags)(PW_STREAM_FLAG_AUTOCONNECT | PW_STREAM_FLAG_MAP_BUFFERS | PW_STREAM_FLAG_RT_PROCESS),
        params,
        1
    );
    if (rc < 0) {
        teardown_locked();
        pthread_mutex_unlock(&g_pw.lock);
        return rc;
    }

    if (pw_thread_loop_start(g_pw.loop) < 0) {
        teardown_locked();
        pthread_mutex_unlock(&g_pw.lock);
        return -3;
    }

    pthread_mutex_unlock(&g_pw.lock);
    return 0;
}

void amirror_pw_audio_stop(void) {
    pthread_mutex_lock(&g_pw.lock);
    teardown_locked();
    pthread_mutex_unlock(&g_pw.lock);
}

#else

int32_t amirror_pw_audio_available(void) {
    return 0;
}

int32_t amirror_pw_audio_running(void) {
    return 0;
}

int32_t amirror_pw_audio_start(uint64_t session_id) {
    (void)session_id;
    return -1;
}

void amirror_pw_audio_stop(void) {}

#endif
