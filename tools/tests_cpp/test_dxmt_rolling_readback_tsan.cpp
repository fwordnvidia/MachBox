// Deterministic host C++/TSan test for DXMT v0.8.1 3-slot rolling shadow readback harvesting.
// Simulates 300 consecutive P5R-style frames (2,073,600 B, CopyResource -> Map(READ), GPU completion
// lagging 1 frame behind) and verifies:
//   - Frame 1 cold start performs 1 sync wait.
//   - Frames 2..300 advance shadow_slot_seq_ monotonically with 0 sync fallbacks.
//   - Concurrent GPU retirement harvest thread + Map..Unmap pin has 0 data races under TSan.
#include <algorithm>
#include <atomic>
#include <cassert>
#include <chrono>
#include <condition_variable>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <memory>
#include <mutex>
#include <queue>
#include <thread>
#include <vector>

namespace {

constexpr uint64_t kFrameBytes = 960u * 540u * 4u; // 2,073,600 B
constexpr uint64_t kMaxAsyncReadbackBytes = 4194304u;
constexpr uint64_t kMaxAsyncReadbackSeqLag = 16u;
constexpr uint32_t kShadowSlotCount = 3u;
constexpr uint32_t kPendingHarvestCount = 3u;

struct FakeBuf {
    std::vector<uint8_t> data;
    explicit FakeBuf(uint64_t n) : data(static_cast<size_t>(n), 0) {}
    void* mappedMemory() { return data.data(); }
};

class RollingStagingModel {
public:
    explicit RollingStagingModel(uint64_t len) : length_(len) {
        pool_.push_back(std::make_shared<FakeBuf>(len));
        immediate_name_ = 0;
    }

    void markTracked() { readback_tracked_.store(true, std::memory_order_release); }
    bool isReadbackTracked() const { return readback_tracked_.load(std::memory_order_acquire); }

    uint64_t allocate(uint64_t coherent_seq_id) {
        if (readback_tracked_.load(std::memory_order_acquire)) {
            harvestCompleted(coherent_seq_id);
        }
        std::lock_guard<std::mutex> lock(mu_);
        if (!fifo_.empty() && fifo_.front().will_free_at <= coherent_seq_id &&
            fifo_.front().id != harvesting_buf_idx_) {
            uint64_t id = fifo_.front().id;
            fifo_.pop();
            return id;
        }
        pool_.push_back(std::make_shared<FakeBuf>(length_));
        return pool_.size() - 1;
    }

    void updateImmediateName(uint64_t current_seq_id, uint64_t next_id) {
        std::lock_guard<std::mutex> lock(mu_);
        fifo_.push({immediate_name_, current_seq_id});
        immediate_name_ = next_id;
        cpu_coherent_after_ = 0;
    }

    bool shouldRotate(uint64_t coherent_seq_id) {
        if (!readback_tracked_.load(std::memory_order_acquire)) return false;
        std::lock_guard<std::mutex> lock(mu_);
        if (cpu_coherent_after_ <= coherent_seq_id) return false;
        if (pool_.size() < kPendingHarvestCount) return true;
        return !fifo_.empty() && fifo_.front().will_free_at <= coherent_seq_id &&
               fifo_.front().id != harvesting_buf_idx_;
    }

    void useCopyDestination(uint64_t seq_id) {
        std::lock_guard<std::mutex> lock(mu_);
        cpu_coherent_after_ = std::max(seq_id, cpu_coherent_after_);
    }

    void recordPending(uint64_t buf_idx, uint64_t ready_after_seq) {
        std::lock_guard<std::mutex> lock(mu_);
        uint32_t target = kPendingHarvestCount;
        for (uint32_t i = 0; i < kPendingHarvestCount; i++) {
            if (pending_[i].valid && pending_[i].buf_idx == buf_idx && pending_[i].ready_after_seq <= ready_after_seq) {
                target = i;
                break;
            }
            if (!pending_[i].valid && target == kPendingHarvestCount) target = i;
        }
        if (target == kPendingHarvestCount) {
            target = cursor_ % kPendingHarvestCount;
            cursor_ = (cursor_ + 1u) % kPendingHarvestCount;
        }
        pending_[target] = {buf_idx, pool_[buf_idx], length_, ready_after_seq, true};
    }

    // Write simulated GPU output into buffer `buf_idx` BEFORE signaling completion.
    std::shared_ptr<FakeBuf> buf(uint64_t idx) {
        std::lock_guard<std::mutex> lock(mu_);
        return pool_[idx];
    }

    uint64_t immediateName() {
        std::lock_guard<std::mutex> lock(mu_);
        return immediate_name_;
    }

    uint64_t readableAfter() {
        std::lock_guard<std::mutex> lock(mu_);
        return cpu_coherent_after_;
    }

    bool harvestCompleted(uint64_t coherent_seq_id) {
        std::shared_ptr<FakeBuf> src;
        uint64_t copy_len = 0, copy_seq = 0;
        int32_t write_slot = -1;
        uint8_t* dst = nullptr;
        {
            std::lock_guard<std::mutex> lock(mu_);
            if (writing_slot_ >= 0) return false;
            int32_t best = -1;
            uint64_t best_seq = latest_seq_;
            for (uint32_t i = 0; i < kPendingHarvestCount; i++) {
                auto& e = pending_[i];
                if (!e.valid || e.ready_after_seq > coherent_seq_id) continue;
                if (e.alloc && e.byte_length == length_ && e.ready_after_seq > best_seq) {
                    best_seq = e.ready_after_seq;
                    best = static_cast<int32_t>(i);
                }
            }
            if (best < 0) return false;
            const int32_t active = valid_.load(std::memory_order_acquire)
                ? static_cast<int32_t>(active_slot_.load(std::memory_order_acquire))
                : -1;
            for (uint32_t s = 0; s < kShadowSlotCount; s++) {
                if (static_cast<int32_t>(s) != active &&
                    static_cast<int32_t>(s) != mapped_slot_ &&
                    static_cast<int32_t>(s) != writing_slot_) {
                    write_slot = static_cast<int32_t>(s);
                    break;
                }
            }
            if (write_slot < 0) return false;
            if (!slots_[write_slot]) slots_[write_slot] = std::make_unique<uint8_t[]>(kMaxAsyncReadbackBytes);
            src = pending_[best].alloc;
            copy_len = pending_[best].byte_length;
            copy_seq = pending_[best].ready_after_seq;
            dst = slots_[write_slot].get();
            writing_slot_ = write_slot;
            harvesting_buf_idx_ = pending_[best].buf_idx;
            for (uint32_t i = 0; i < kPendingHarvestCount; i++) {
                if (pending_[i].valid && pending_[i].ready_after_seq <= copy_seq) {
                    pending_[i].alloc.reset();
                    pending_[i].valid = false;
                }
            }
        }
        std::memcpy(dst, src->mappedMemory(), static_cast<size_t>(copy_len));
        {
            std::lock_guard<std::mutex> lock(mu_);
            if (copy_seq > latest_seq_) {
                slot_len_[write_slot] = copy_len;
                slot_seq_[write_slot] = copy_seq;
                latest_seq_ = copy_seq;
                active_slot_.store(static_cast<uint32_t>(write_slot), std::memory_order_release);
                valid_.store(true, std::memory_order_release);
            }
            harvesting_buf_idx_ = ~0ull;
            writing_slot_ = -1;
        }
        harvested_.fetch_add(1, std::memory_order_relaxed);
        return true;
    }

    void saveSnapshot(uint64_t completed_seq) {
        markTracked();
        std::shared_ptr<FakeBuf> src;
        int32_t write_slot = -1;
        uint8_t* dst = nullptr;
        {
            std::lock_guard<std::mutex> lock(mu_);
            if (writing_slot_ >= 0) return;
            const int32_t active = valid_.load(std::memory_order_acquire)
                ? static_cast<int32_t>(active_slot_.load(std::memory_order_acquire))
                : -1;
            for (uint32_t s = 0; s < kShadowSlotCount; s++) {
                if (static_cast<int32_t>(s) != active &&
                    static_cast<int32_t>(s) != mapped_slot_ &&
                    static_cast<int32_t>(s) != writing_slot_) {
                    write_slot = static_cast<int32_t>(s);
                    break;
                }
            }
            if (write_slot < 0) return;
            if (!slots_[write_slot]) slots_[write_slot] = std::make_unique<uint8_t[]>(kMaxAsyncReadbackBytes);
            src = pool_[immediate_name_];
            dst = slots_[write_slot].get();
            writing_slot_ = write_slot;
        }
        std::memcpy(dst, src->mappedMemory(), static_cast<size_t>(length_));
        {
            std::lock_guard<std::mutex> lock(mu_);
            slot_len_[write_slot] = length_;
            slot_seq_[write_slot] = completed_seq;
            if (completed_seq >= latest_seq_) latest_seq_ = completed_seq;
            active_slot_.store(static_cast<uint32_t>(write_slot), std::memory_order_release);
            valid_.store(true, std::memory_order_release);
            writing_slot_ = -1;
        }
    }

    bool tryGetShadow(uint64_t current_seq_id, uint64_t coherent_seq_id, uint8_t** out_ptr, uint64_t* out_seq) {
        harvestCompleted(coherent_seq_id);
        std::lock_guard<std::mutex> lock(mu_);
        if (!valid_.load(std::memory_order_acquire)) return false;
        uint32_t s = active_slot_.load(std::memory_order_acquire);
        if (s >= kShadowSlotCount || !slots_[s] || slot_len_[s] != length_) return false;
        uint64_t seq = slot_seq_[s];
        if (seq > coherent_seq_id) return false;
        if (current_seq_id > seq && (current_seq_id - seq) > kMaxAsyncReadbackSeqLag) return false;
        mapped_slot_ = static_cast<int32_t>(s);
        *out_ptr = slots_[s].get();
        if (out_seq) *out_seq = seq;
        return true;
    }

    void unmap() {
        std::lock_guard<std::mutex> lock(mu_);
        mapped_slot_ = -1;
    }

    uint64_t poolCount() {
        std::lock_guard<std::mutex> lock(mu_);
        return pool_.size();
    }

    uint64_t harvestedCount() const { return harvested_.load(std::memory_order_relaxed); }

private:
    struct QueueEntry { uint64_t id; uint64_t will_free_at; };
    struct Pending { uint64_t buf_idx = 0; std::shared_ptr<FakeBuf> alloc; uint64_t byte_length = 0; uint64_t ready_after_seq = 0; bool valid = false; };

    uint64_t length_;
    std::mutex mu_;
    std::vector<std::shared_ptr<FakeBuf>> pool_;
    std::queue<QueueEntry> fifo_;
    uint64_t immediate_name_ = 0;
    uint64_t cpu_coherent_after_ = 0;

    std::unique_ptr<uint8_t[]> slots_[kShadowSlotCount];
    uint64_t slot_len_[kShadowSlotCount] = {0, 0, 0};
    uint64_t slot_seq_[kShadowSlotCount] = {0, 0, 0};
    std::atomic<uint32_t> active_slot_{0};
    std::atomic<bool> valid_{false};
    int32_t mapped_slot_ = -1;
    int32_t writing_slot_ = -1;
    uint64_t harvesting_buf_idx_ = ~0ull;
    uint64_t latest_seq_ = 0;
    Pending pending_[kPendingHarvestCount];
    uint32_t cursor_ = 0;
    std::atomic<bool> readback_tracked_{false};
    std::atomic<uint64_t> harvested_{0};
};

} // namespace

int main() {
    RollingStagingModel staging(kFrameBytes);
    std::atomic<uint64_t> coherent_seq{0};
    std::atomic<uint64_t> gpu_harvest_events{0};

    constexpr int kFrames = 300;
    constexpr uint64_t kSeqPerFrame = 8; // Mirrors P5R advancing ~8 cmdbuf seqs/frame

    int sync_waits = 0;
    int shadow_hits = 0;
    uint64_t last_seen_seq = 0;
    uint64_t prev_pending_seq = 0;
    uint64_t prev_pending_buf = 0;
    uint8_t prev_pending_tag = 0;

    for (int f = 1; f <= kFrames; f++) {
        uint64_t cur_seq = static_cast<uint64_t>(f) * kSeqPerFrame;
        uint64_t coh = coherent_seq.load(std::memory_order_acquire);

        // CopyResource (Write to staging)
        if (staging.shouldRotate(coh)) {
            uint64_t next = staging.allocate(coh);
            staging.updateImmediateName(cur_seq, next);
        }
        staging.useCopyDestination(cur_seq);
        uint64_t dst_buf = staging.immediateName();
        if (staging.isReadbackTracked()) {
            staging.recordPending(dst_buf, cur_seq);
        }

        // Map(D3D11_MAP_READ)
        uint8_t* ptr = nullptr;
        uint64_t seen_seq = 0;
        if (coh >= staging.readableAfter()) {
            staging.saveSnapshot(coh);
            ptr = static_cast<uint8_t*>(staging.buf(dst_buf)->mappedMemory());
            seen_seq = coh;
        } else if (staging.tryGetShadow(cur_seq, coh, &ptr, &seen_seq)) {
            shadow_hits++;
            assert(ptr != nullptr);
            assert(seen_seq >= last_seen_seq);
            assert(seen_seq > 0);
            if (f >= 4) {
                assert(seen_seq > last_seen_seq); // STRICT frame-by-frame rolling advance!
            }
            // Verify zero torn/stale pixel tag
            uint8_t expected_tag = static_cast<uint8_t>((seen_seq / kSeqPerFrame) & 0xFFu);
            assert(ptr[0] == expected_tag && ptr[kFrameBytes - 1] == expected_tag);
            last_seen_seq = seen_seq;
        } else {
            // Cold-start sync wait (must happen ONLY on Frame 1!)
            sync_waits++;
            auto b = staging.buf(dst_buf);
            std::memset(b->mappedMemory(), static_cast<int>(f & 0xFF), 1);
            reinterpret_cast<uint8_t*>(b->mappedMemory())[kFrameBytes - 1] = static_cast<uint8_t>(f & 0xFF);
            coherent_seq.store(cur_seq, std::memory_order_release);
            staging.saveSnapshot(cur_seq);
            last_seen_seq = cur_seq;
        }
        staging.unmap();

        // Simulate GPU finishing the frame N-1 copy asynchronously on the retirement thread
        // (half a frame later, AFTER Map(READ) returned for frame N!).
        if (prev_pending_seq > 0) {
            uint64_t finish_seq = prev_pending_seq;
            uint64_t finish_buf = prev_pending_buf;
            uint8_t finish_tag = prev_pending_tag;
            std::thread gpu_retire([&] {
                auto b = staging.buf(finish_buf);
                auto* bytes = static_cast<uint8_t*>(b->mappedMemory());
                bytes[0] = finish_tag;
                bytes[kFrameBytes - 1] = finish_tag;
                coherent_seq.store(finish_seq, std::memory_order_release);
                if (staging.harvestCompleted(finish_seq)) {
                    gpu_harvest_events.fetch_add(1, std::memory_order_relaxed);
                }
            });
            // Concurrently read the active shadow slot while the GPU retirement thread harvests!
            uint8_t* conc_ptr = nullptr;
            uint64_t conc_seq = 0;
            if (staging.tryGetShadow(cur_seq, coherent_seq.load(std::memory_order_acquire), &conc_ptr, &conc_seq)) {
                volatile uint8_t sample = conc_ptr[0];
                (void)sample;
                staging.unmap();
            }
            gpu_retire.join();
        }
        if (f >= 2) {
            prev_pending_seq = cur_seq;
            prev_pending_buf = dst_buf;
            prev_pending_tag = static_cast<uint8_t>(f & 0xFF);
        }
    }

    assert(sync_waits == 1); // Frame 1 cold start ONLY!
    assert(shadow_hits == kFrames - 1);
    assert(staging.poolCount() <= 3); // Bounded fixed pool, zero runaway growth!
    assert(gpu_harvest_events.load() >= 1);

    std::printf(
        "DXMT_ROLLING_READBACK_TSAN_PASSED frames=%d sync_waits=%d shadow_hits=%d harvested=%llu pool=%llu last_seq=%llu\n",
        kFrames, sync_waits, shadow_hits,
        static_cast<unsigned long long>(staging.harvestedCount()),
        static_cast<unsigned long long>(staging.poolCount()),
        static_cast<unsigned long long>(last_seen_seq));

    // Scenario 2: P5R exact deferred-context cadence (ExecuteCommandList hooking):
    // 2 staging resources alternating, 3 cmdbufs/frame, ready_after_seq = recording_seq - 6,
    // Map(READ) 3-4x/frame, background GPU retirement thread advancing coherent_seq_id.
    {
        RollingStagingModel s2[2] = {RollingStagingModel(kFrameBytes), RollingStagingModel(kFrameBytes)};
        std::atomic<uint64_t> coh2{0};
        struct WorkItem { int idx; uint64_t seq; uint64_t buf; uint8_t tag; };
        std::mutex q_mu;
        std::condition_variable q_cv;
        std::queue<WorkItem> gpu_q;
        uint64_t retired_seq = 0;
        bool stop_gpu = false;
        std::atomic<uint64_t> bg_harvest{0};

        std::thread gpu_thread([&] {
            while (true) {
                WorkItem w{};
                {
                    std::unique_lock<std::mutex> lk(q_mu);
                    q_cv.wait(lk, [&] { return !gpu_q.empty() || stop_gpu; });
                    if (gpu_q.empty() && stop_gpu) break;
                    w = gpu_q.front();
                    gpu_q.pop();
                }
                auto b = s2[w.idx].buf(w.buf);
                auto* bytes = static_cast<uint8_t*>(b->mappedMemory());
                bytes[0] = w.tag;
                bytes[kFrameBytes - 1] = w.tag;
                // GPU completion fence (coh2) advances after copy bytes are visible so
                // harvestCompleted() always satisfies the DXMT invariant slot_seq <= coh2;
                // retired_seq advances strictly AFTER harvestCompleted() finishes.
                {
                    uint64_t prev = coh2.load(std::memory_order_relaxed);
                    while (w.seq > prev && !coh2.compare_exchange_weak(prev, w.seq, std::memory_order_release)) {}
                }
                if (s2[w.idx].harvestCompleted(w.seq)) {
                    bg_harvest.fetch_add(1, std::memory_order_relaxed);
                }
                {
                    std::lock_guard<std::mutex> lk(q_mu);
                    if (w.seq > retired_seq) retired_seq = w.seq;
                }
                q_cv.notify_all();
            }
        });

        constexpr int kP5RFrames = 320;
        constexpr uint64_t kCmdsPerFrame = 3;
        int sync_waits2 = 0;
        int shadow_hits2 = 0;
        uint64_t last_seen2[2] = {0, 0};

        for (int f = 1; f <= kP5RFrames; f++) {
            int idx = f & 1; // Alternating 2 staging resources
            uint64_t copy_seq = static_cast<uint64_t>(f) * kCmdsPerFrame;
            uint64_t rec_seq = copy_seq + 6; // Mirrors P5R: recording - ready == 6

            // Wait until frame f-1's GPU harvest batch has retired before submitting frame f
            // (exact 1-frame-behind deterministic model; frame f itself still runs concurrently
            // on gpu_thread against tryGetShadow below).
            if (f >= 2) {
                std::unique_lock<std::mutex> lk(q_mu);
                q_cv.wait(lk, [&] { return retired_seq >= copy_seq - kCmdsPerFrame; });
            }
            uint64_t c = coh2.load(std::memory_order_acquire);

            // ExecuteCommandList TrackCopyDestinationStaging
            if (s2[idx].isReadbackTracked()) {
                s2[idx].harvestCompleted(c);
                if (s2[idx].shouldRotate(c)) {
                    uint64_t next = s2[idx].allocate(c);
                    s2[idx].updateImmediateName(copy_seq, next);
                }
            }
            s2[idx].useCopyDestination(copy_seq);
            uint64_t dst_buf = s2[idx].immediateName();
            if (s2[idx].isReadbackTracked()) {
                s2[idx].recordPending(dst_buf, copy_seq);
            }
            {
                std::lock_guard<std::mutex> lk(q_mu);
                gpu_q.push({idx, copy_seq, dst_buf, static_cast<uint8_t>(f & 0xFF)});
            }
            q_cv.notify_one();

            c = coh2.load(std::memory_order_acquire);

            // 3-4 Map(READ) calls per frame matching P5R's `3.00 avoided` cadence
            int maps = (f % 2 == 0) ? 4 : 3;
            for (int m = 0; m < maps; m++) {
                uint8_t* ptr = nullptr;
                uint64_t seen = 0;
                c = coh2.load(std::memory_order_acquire);
                if (c >= s2[idx].readableAfter()) {
                    s2[idx].saveSnapshot(c);
                    last_seen2[idx] = std::max(last_seen2[idx], c);
                } else if (s2[idx].tryGetShadow(rec_seq, c, &ptr, &seen)) {
                    shadow_hits2++;
                    assert(ptr != nullptr);
                    assert(seen >= last_seen2[idx]);
                    last_seen2[idx] = seen;
                } else if ((c = coh2.load(std::memory_order_acquire)) >= s2[idx].readableAfter()) {
                    // gpu_thread completed copy_seq & published active_slot_ between the two loads above
                    s2[idx].saveSnapshot(c);
                    last_seen2[idx] = std::max(last_seen2[idx], c);
                } else {
                    sync_waits2++;
                    {
                        std::unique_lock<std::mutex> lk(q_mu);
                        q_cv.wait(lk, [&] { return retired_seq >= copy_seq; });
                    }
                    c = coh2.load(std::memory_order_acquire);
                    s2[idx].saveSnapshot(copy_seq);
                    last_seen2[idx] = copy_seq;
                }
                s2[idx].unmap();
            }
        }

        // Drain GPU queue
        {
            std::unique_lock<std::mutex> lk(q_mu);
            q_cv.wait(lk, [&] { return gpu_q.empty() && retired_seq >= static_cast<uint64_t>(kP5RFrames) * kCmdsPerFrame; });
            stop_gpu = true;
        }
        q_cv.notify_all();
        gpu_thread.join();

        uint64_t total_harvested2 = s2[0].harvestedCount() + s2[1].harvestedCount();
        assert(sync_waits2 <= 2); // Cold start only (1 per alternating staging resource)!
        assert(total_harvested2 >= 290);
        assert(s2[0].poolCount() <= 3 && s2[1].poolCount() <= 3);
        std::printf(
            "DXMT_P5R_DEFERRED_TSAN_PASSED frames=%d sync_waits=%d shadow_hits=%d harvested=%llu bg_harvest=%llu pools=%llu/%llu\n",
            kP5RFrames, sync_waits2, shadow_hits2,
            static_cast<unsigned long long>(total_harvested2),
            static_cast<unsigned long long>(bg_harvest.load()),
            static_cast<unsigned long long>(s2[0].poolCount()),
            static_cast<unsigned long long>(s2[1].poolCount()));
    }
    return 0;
}
