#pragma once

#include <cstdint>

namespace amirror::kde {

class PipeWireAudioHook {
public:
    PipeWireAudioHook() = default;
    ~PipeWireAudioHook();

    PipeWireAudioHook(const PipeWireAudioHook&) = delete;
    PipeWireAudioHook& operator=(const PipeWireAudioHook&) = delete;

    static bool available();
    int32_t start(uint64_t sessionId);
    void stop();
    bool running() const { return running_; }

private:
    bool running_ = false;
    uint64_t sessionId_ = 0;
    void* loop_ = nullptr;
    void* stream_ = nullptr;
};

}  // namespace amirror::kde
