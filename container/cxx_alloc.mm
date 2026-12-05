// Host C++ global allocator bridge for guest engines (e.g. UnityPlayer) that export custom
// operator new/delete while dynamically loading plugins (GameAssembly) paired with libc++.1.dylib.
// Exporting strong system-malloc operators from the main executable ensures libc++ and guest
// plugins share one heap, while forwarding non-malloc_size pointers to any registered guest delete.
#include <atomic>
#include <malloc/malloc.h>
#include <new>
#include <stdlib.h>

typedef void (*MCGuestDeleteFn)(void *);
static std::atomic<MCGuestDeleteFn> gGuestDelete;
static std::atomic<MCGuestDeleteFn> gGuestDeleteArray;

#define MC_EXPORT __attribute__((visibility("default")))

extern "C" MC_EXPORT
void MCRegisterGuestCxxDelete(MCGuestDeleteFn delFn, MCGuestDeleteFn delArrFn) {
    gGuestDelete.store(delFn, std::memory_order_release);
    gGuestDeleteArray.store(delArrFn ? delArrFn : delFn, std::memory_order_release);
}

static inline void *MCAllocAligned(std::size_t size, std::size_t align) noexcept {
    if (align < sizeof(void *)) align = sizeof(void *);
    if (size == 0) size = 1;
    void *p = nullptr;
    if (posix_memalign(&p, align, size) != 0) return nullptr;
    return p;
}

static inline void MCFreeImpl(void *p, bool isArray) noexcept {
    if (!p) return;
    if (malloc_size(p) > 0) {
        free(p);
        return;
    }
    MCGuestDeleteFn fn = isArray
        ? gGuestDeleteArray.load(std::memory_order_acquire)
        : gGuestDelete.load(std::memory_order_acquire);
    if (fn) {
        fn(p);
        return;
    }
    free(p);
}

MC_EXPORT void *operator new(std::size_t size) {
    void *p = malloc(size ? size : 1);
    if (!p) throw std::bad_alloc();
    return p;
}

MC_EXPORT void *operator new(std::size_t size, const std::nothrow_t &) noexcept {
    return malloc(size ? size : 1);
}

MC_EXPORT void *operator new(std::size_t size, std::align_val_t align) {
    void *p = MCAllocAligned(size, static_cast<std::size_t>(align));
    if (!p) throw std::bad_alloc();
    return p;
}

MC_EXPORT void *operator new(std::size_t size, std::align_val_t align, const std::nothrow_t &) noexcept {
    return MCAllocAligned(size, static_cast<std::size_t>(align));
}

MC_EXPORT void *operator new[](std::size_t size) {
    return ::operator new(size);
}

MC_EXPORT void *operator new[](std::size_t size, const std::nothrow_t &) noexcept {
    return malloc(size ? size : 1);
}

MC_EXPORT void *operator new[](std::size_t size, std::align_val_t align) {
    return ::operator new(size, align);
}

MC_EXPORT void *operator new[](std::size_t size, std::align_val_t align, const std::nothrow_t &) noexcept {
    return MCAllocAligned(size, static_cast<std::size_t>(align));
}

MC_EXPORT void operator delete(void *p) noexcept {
    MCFreeImpl(p, false);
}

MC_EXPORT void operator delete(void *p, std::size_t) noexcept {
    MCFreeImpl(p, false);
}

MC_EXPORT void operator delete(void *p, const std::nothrow_t &) noexcept {
    MCFreeImpl(p, false);
}

MC_EXPORT void operator delete(void *p, std::align_val_t) noexcept {
    MCFreeImpl(p, false);
}

MC_EXPORT void operator delete(void *p, std::size_t, std::align_val_t) noexcept {
    MCFreeImpl(p, false);
}

MC_EXPORT void operator delete(void *p, std::align_val_t, const std::nothrow_t &) noexcept {
    MCFreeImpl(p, false);
}

MC_EXPORT void operator delete[](void *p) noexcept {
    MCFreeImpl(p, true);
}

MC_EXPORT void operator delete[](void *p, std::size_t) noexcept {
    MCFreeImpl(p, true);
}

MC_EXPORT void operator delete[](void *p, const std::nothrow_t &) noexcept {
    MCFreeImpl(p, true);
}

MC_EXPORT void operator delete[](void *p, std::align_val_t) noexcept {
    MCFreeImpl(p, true);
}

MC_EXPORT void operator delete[](void *p, std::size_t, std::align_val_t) noexcept {
    MCFreeImpl(p, true);
}

MC_EXPORT void operator delete[](void *p, std::align_val_t, const std::nothrow_t &) noexcept {
    MCFreeImpl(p, true);
}
