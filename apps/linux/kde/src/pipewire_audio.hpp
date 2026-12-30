#pragma once

#include <atomic>
#include <cstdint>
#include <mutex>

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
    bool running() const { return streaming_.load(std::memory_order_acquire); }

private:
    void teardownLocked();

    mutable std::mutex lock_;
    std::atomic<bool> armed_{false};
    std::atomic<bool> streaming_{false};
    std::atomic<uint64_t> sessionId_{0};
    void* loop_ = nullptr;
    void* stream_ = nullptr;
};

}  // namespace amirror::kde
