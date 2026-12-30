#include "pipewire_audio.hpp"

#include "amirror_media.h"

#if AMIRROR_HAVE_PIPEWIRE
#include <pipewire/pipewire.h>
#include <spa/param/audio/format-utils.h>
#include <spa/pod/builder.h>

namespace amirror::kde {

namespace {

struct StreamContext {
    std::atomic<uint64_t> sessionId{0};
    std::atomic<bool>* armed = nullptr;
    std::atomic<bool>* streaming = nullptr;
    pw_stream* stream = nullptr;
};

StreamContext g_streamCtx;

void onStateChanged(
    void* userdata,
    enum pw_stream_state,
    enum pw_stream_state state,
    const char*
) {
    auto* ctx = static_cast<StreamContext*>(userdata);
    if (!ctx) {
        return;
    }
    if (state == PW_STREAM_STATE_STREAMING) {
        if (ctx->streaming) {
            ctx->streaming->store(true, std::memory_order_release);
        }
    } else if (state == PW_STREAM_STATE_PAUSED ||
               state == PW_STREAM_STATE_UNCONNECTED ||
               state == PW_STREAM_STATE_ERROR) {
        if (ctx->streaming) {
            ctx->streaming->store(false, std::memory_order_release);
        }
        if ((state == PW_STREAM_STATE_UNCONNECTED || state == PW_STREAM_STATE_ERROR) && ctx->armed) {
            ctx->armed->store(false, std::memory_order_release);
        }
    }
}

void onProcess(void* userdata) {
    auto* ctx = static_cast<StreamContext*>(userdata);
    if (!ctx || !ctx->stream) {
        return;
    }
    pw_buffer* b = pw_stream_dequeue_buffer(ctx->stream);
    if (!b) {
        return;
    }
    spa_buffer* buf = b->buffer;
    if (!buf || buf->n_datas == 0 || !buf->datas[0].chunk) {
        pw_stream_queue_buffer(ctx->stream, b);
        return;
    }
    auto* dst = static_cast<float*>(buf->datas[0].data);
    if (!dst) {
        pw_stream_queue_buffer(ctx->stream, b);
        return;
    }

    constexpr uint32_t kStride = sizeof(float) * 2;
    uint32_t nFrames = buf->datas[0].maxsize / kStride;
    if (b->requested > 0 && b->requested < nFrames) {
        nFrames = static_cast<uint32_t>(b->requested);
    }
    if (nFrames > 0) {
        const uint64_t sid = ctx->sessionId.load(std::memory_order_acquire);
        (void)amirror_audio_read(sid, dst, nFrames);
    }
    buf->datas[0].chunk->offset = 0;
    buf->datas[0].chunk->stride = static_cast<int32_t>(kStride);
    buf->datas[0].chunk->size = nFrames * kStride;
    pw_stream_queue_buffer(ctx->stream, b);
}

constexpr pw_stream_events kStreamEvents = {
    PW_VERSION_STREAM_EVENTS,
    nullptr,  // destroy
    onStateChanged,
    nullptr,  // control_info
    nullptr,  // io_changed
    nullptr,  // param_changed
    nullptr,  // add_buffer
    nullptr,  // remove_buffer
    onProcess,
};

}  // namespace

PipeWireAudioHook::~PipeWireAudioHook() {
    stop();
}

bool PipeWireAudioHook::available() {
    return true;
}

void PipeWireAudioHook::teardownLocked() {
    streaming_.store(false, std::memory_order_release);
    armed_.store(false, std::memory_order_release);
    auto* loop = static_cast<pw_thread_loop*>(loop_);
    auto* stream = static_cast<pw_stream*>(stream_);
    if (loop) {
        pw_thread_loop_stop(loop);
    }
    if (stream) {
        pw_stream_destroy(stream);
    }
    if (loop) {
        pw_thread_loop_destroy(loop);
    }
    g_streamCtx.stream = nullptr;
    g_streamCtx.armed = nullptr;
    g_streamCtx.streaming = nullptr;
    loop_ = nullptr;
    stream_ = nullptr;
}

int32_t PipeWireAudioHook::start(uint64_t sessionId) {
    std::lock_guard<std::mutex> guard(lock_);
    sessionId_.store(sessionId, std::memory_order_release);
    g_streamCtx.sessionId.store(sessionId, std::memory_order_release);

    if (loop_ && armed_.load(std::memory_order_acquire)) {
        return 0;
    }
    if (loop_ || stream_) {
        teardownLocked();
    }

    pw_init(nullptr, nullptr);
    auto* loop = pw_thread_loop_new("amirror-qt-audio", nullptr);
    if (!loop) {
        return -1;
    }

    pw_properties* props = pw_properties_new(
        PW_KEY_MEDIA_TYPE, "Audio",
        PW_KEY_MEDIA_CATEGORY, "Playback",
        PW_KEY_MEDIA_ROLE, "Screen",
        PW_KEY_APP_NAME, "amirror-qt",
        nullptr
    );

    g_streamCtx.armed = &armed_;
    g_streamCtx.streaming = &streaming_;
    auto* stream = pw_stream_new_simple(
        pw_thread_loop_get_loop(loop),
        "amirror-qt-device-audio",
        props,
        &kStreamEvents,
        &g_streamCtx
    );
    if (!stream) {
        pw_thread_loop_destroy(loop);
        g_streamCtx.armed = nullptr;
        g_streamCtx.streaming = nullptr;
        return -2;
    }
    loop_ = loop;
    stream_ = stream;
    g_streamCtx.stream = stream;

    uint8_t buffer[1024];
    spa_pod_builder pod = SPA_POD_BUILDER_INIT(buffer, sizeof(buffer));
    spa_audio_info_raw info = {};
    info.format = SPA_AUDIO_FORMAT_F32;
    info.channels = 2;
    info.rate = 48000;
    const spa_pod* params[1] = {
        spa_format_audio_raw_build(&pod, SPA_PARAM_EnumFormat, &info)
    };

    armed_.store(true, std::memory_order_release);
    const int rc = pw_stream_connect(
        stream,
        PW_DIRECTION_OUTPUT,
        PW_ID_ANY,
        static_cast<pw_stream_flags>(
            PW_STREAM_FLAG_AUTOCONNECT | PW_STREAM_FLAG_MAP_BUFFERS | PW_STREAM_FLAG_RT_PROCESS
        ),
        params,
        1
    );
    if (rc < 0) {
        teardownLocked();
        return rc;
    }

    if (pw_thread_loop_start(loop) < 0) {
        teardownLocked();
        return -3;
    }

    return 0;
}

void PipeWireAudioHook::stop() {
    std::lock_guard<std::mutex> guard(lock_);
    teardownLocked();
}

}  // namespace amirror::kde

#else

namespace amirror::kde {

PipeWireAudioHook::~PipeWireAudioHook() = default;
bool PipeWireAudioHook::available() { return false; }
void PipeWireAudioHook::teardownLocked() {}
int32_t PipeWireAudioHook::start(uint64_t) { return -1; }
void PipeWireAudioHook::stop() {}

}  // namespace amirror::kde

#endif
