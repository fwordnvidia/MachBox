// Unit tests for libSystem_Overflow.m: verifies unlinked MAP_SHARED file-backed overflow
// keeps dirty pages out of phys_footprint while preserving read/write, mprotect, and munmap.
#include "../shim/overrides/libSystem_Overflow.m"
#include <assert.h>
#include <mach/mach.h>
#include <stdio.h>
#include <string.h>

static uint64_t currentFootprintMB(void) {
    task_vm_info_data_t vmi;
    mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
    kern_return_t kr = task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&vmi, &count);
    assert(kr == KERN_SUCCESS);
    return vmi.phys_footprint >> 20;
}

static void touchPages(volatile uint8_t *p, size_t len, uint8_t seed) {
    for (size_t i = 0; i < len; i += 16384) {
        p[i] = (uint8_t)(seed ^ (i >> 14));
    }
}

static void verifyPages(const volatile uint8_t *p, size_t len, uint8_t seed) {
    for (size_t i = 0; i < len; i += 16384) {
        assert(p[i] == (uint8_t)(seed ^ (i >> 14)));
    }
}

int main(void) {
    @autoreleasepool {
        const size_t size = 128ULL << 20; // 128 MiB (4 x 32 MiB chunks)

        // 1. Baseline anonymous mapping: dirty pages count toward phys_footprint.
        unsetenv("SHIM_OVERFLOW_FORCE");
        uint64_t beforeAnon = currentFootprintMB();
        void *anon = ShimOverflowMmap(NULL, size, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0, mmap);
        assert(anon == NULL); // not forced on macOS
        anon = mmap(NULL, size, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
        assert(anon != MAP_FAILED);
        touchPages((volatile uint8_t *)anon, size, 0x5A);
        uint64_t afterAnon = currentFootprintMB();
        uint64_t deltaAnon = afterAnon > beforeAnon ? afterAnon - beforeAnon : 0;
        assert(deltaAnon >= 96);
        assert(munmap(anon, size) == 0);

        // 2. Overflow unlinked MAP_SHARED mapping: dirty pages stay out of phys_footprint.
        setenv("SHIM_OVERFLOW_FORCE", "1", 1);
        uint64_t beforeOv = currentFootprintMB();
        void *ov = ShimOverflowMmap(NULL, size, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0, mmap);
        assert(ov != NULL && ov != MAP_FAILED);
        touchPages((volatile uint8_t *)ov, size, 0xA5);
        verifyPages((const volatile uint8_t *)ov, size, 0xA5);
        uint64_t afterOv = currentFootprintMB();
        uint64_t deltaOv = afterOv > beforeOv ? afterOv - beforeOv : 0;
        assert(deltaOv < 32);

        // 3. mprotect transitions + partial & full munmap.
        assert(mprotect(ov, size, PROT_READ) == 0);
        verifyPages((const volatile uint8_t *)ov, size, 0xA5);
        assert(mprotect(ov, size, PROT_READ | PROT_WRITE) == 0);

        // Middle punch-hole unmap (32 MiB chunk in the middle), then prefix + suffix.
        assert(munmap((char *)ov + (32ULL << 20), 32ULL << 20) == 0);
        verifyPages((const volatile uint8_t *)ov, 32ULL << 20, 0xA5);
        assert(munmap(ov, 32ULL << 20) == 0);
        assert(munmap((char *)ov + (64ULL << 20), 64ULL << 20) == 0);

        pthread_mutex_lock(&gOverflowMu);
        size_t remaining = gEntryCount;
        pthread_mutex_unlock(&gOverflowMu);
        assert(remaining == 0);

        printf("PASS: anon_delta=%lluMB overflow_delta=%lluMB remaining_entries=%zu\n",
               (unsigned long long)deltaAnon, (unsigned long long)deltaOv, remaining);
    }
    return 0;
}
