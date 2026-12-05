#pragma once
#include <errno.h>
#include <sys/mman.h>
#include <stddef.h>
#include <stdint.h>

// Preferred base of the 4 GiB guest address space; must equal RT_MEM_BASE in rt.h (host.c asserts
// it). Generated code built with -DRT_FIXED_MEM addresses guest memory relative to this constant
// instead of reloading the MEM pointer, so a host built with -DFNV_REQUIRE_FIXED_MEM must get
// exactly this address or refuse to start. Host sources always use the MEM pointer themselves.
#define FNV_GUEST_FIXED_BASE 0x300000000000ULL

static inline uint8_t *fnv_reserve_guest(void) {
    const size_t size = (size_t)1 << 32;
    void *want = (void *)FNV_GUEST_FIXED_BASE;
    // A hint, not MAP_FIXED: an existing mapping at that address is never replaced.
    void *p = mmap(want, size, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
#ifdef FNV_REQUIRE_FIXED_MEM
    if (p != want) {
        if (p != MAP_FAILED) munmap(p, size);
        errno = EADDRINUSE;
        return MAP_FAILED;
    }
#endif
    return p;
}
