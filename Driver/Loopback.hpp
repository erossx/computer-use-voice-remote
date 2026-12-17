#pragma once

#include <array>
#include <atomic>
#include <cmath>
#include <cstdint>
#include <cstring>
#include <limits>

namespace skydive {

// A time-addressed buffer, not a FIFO: missing or overwritten times are silence.
// All storage is allocated before IO. Readers never consume another reader's data.
class Loopback final {
public:
    static constexpr uint32_t capacity = 32768;
    // A separate HAL capture client may pull its cycle before the matching
    // output callback. Present a fixed, reported 85.3 ms delay at 48 kHz.
    static constexpr uint32_t inputDelay = 4096;
    static constexpr uint32_t maximumFrames = 16384;
    static_assert(std::atomic<uint64_t>::is_always_lock_free,
                  "The audio path requires lock-free 64-bit atomics");

    static bool frameTime(double time, uint32_t frames, uint64_t &frame) noexcept {
        // Keep the conversion well inside both double's integer precision and uint64_t.
        if (!std::isfinite(time) || time < 0 || time > 0x1p52 - frames ||
            frames > maximumFrames || std::floor(time) != time) return false;
        frame = static_cast<uint64_t>(time);
        return true;
    }

    uint64_t epoch() const noexcept { return epoch_.load(); }
    void invalidate() noexcept { epoch_.fetch_add(1); }

    bool write(uint64_t first, uint32_t frames, const float *source,
               uint64_t epoch) noexcept {
        if (!source || frames > maximumFrames) return false;
        // The HAL supplies one mixed output writer. If a host overlaps callbacks,
        // fail silent rather than wait or allow two writers to corrupt a slot.
        if (writing_.test_and_set(std::memory_order_acquire)) return false;
        for (uint32_t i = 0; i < frames; ++i) {
            Slot &slot = slots_[(first + i) % capacity];
            uint64_t bits;
            std::memcpy(&bits, source + 2 * i, sizeof(bits));
            slot.sequence.fetch_add(1); // odd: unpublished
            slot.audio.store(bits);
            slot.frame.store(first + i);
            slot.epoch.store(epoch);
            slot.sequence.fetch_add(1); // even: published
        }
        writing_.clear(std::memory_order_release);
        return true;
    }

    void read(uint64_t first, uint32_t frames, float *destination,
              uint64_t epoch) const noexcept {
        if (!destination || frames > maximumFrames) return;
        std::memset(destination, 0, size_t(frames) * 2 * sizeof(float));
        for (uint32_t i = 0; i < frames; ++i) {
            const Slot &slot = slots_[(first + i) % capacity];
            const auto before = slot.sequence.load();
            if ((before & 1) || before == 0) continue;
            const auto storedFrame = slot.frame.load();
            const auto storedEpoch = slot.epoch.load();
            const auto bits = slot.audio.load();
            const auto after = slot.sequence.load();
            // Sequentially consistent atomics make both checks and the payload
            // one ordered snapshot. No non-atomic data races or retry loops.
            if (before == after && storedFrame == first + i && storedEpoch == epoch)
                std::memcpy(destination + 2 * i, &bits, sizeof(bits));
        }
        // A stop/restart during this callback invalidates the entire snapshot.
        if (epoch != epoch_.load())
            std::memset(destination, 0, size_t(frames) * 2 * sizeof(float));
    }

private:
    struct Slot {
        std::atomic<uint64_t> sequence{0};
        std::atomic<uint64_t> frame{0};
        std::atomic<uint64_t> epoch{0};
        std::atomic<uint64_t> audio{0};
    };
    std::array<Slot, capacity> slots_{};
    std::atomic<uint64_t> epoch_{1};
    std::atomic_flag writing_ = ATOMIC_FLAG_INIT;
};

} // namespace skydive
