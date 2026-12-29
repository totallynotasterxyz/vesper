//
//  krw_bridge.m
//  Vesper RemoteCall compatibility bridge
//
//  Routes lara's ds_* kernel helper semantics through Vesper's serialized
//  TerminusBridge wrappers instead of importing a second kernel engine.
//

#import <Foundation/Foundation.h>
#import <mach/machine.h>
#import <sys/sysctl.h>
#import <unistd.h>
#import <string.h>
#import <stdio.h>

#import "krw_bridge.h"
#import "TerminusBridge.h"
#import "offsets.h"
#import "offsets_profile.h"
#import "utils.h"

// MARK: - Optional callbacks (kept for API compatibility; Vesper logs itself)

static ds_log_callback_t gDSLogCallback;
static ds_progress_callback_t gDSProgressCallback;
static ds_status_callback_t gDSStatusCallback;

void ds_set_log_callback(ds_log_callback_t callback) { gDSLogCallback = callback; }
void ds_set_progress_callback(ds_progress_callback_t callback) { gDSProgressCallback = callback; }
void ds_set_status_callback(ds_status_callback_t callback) { gDSStatusCallback = callback; }

// MARK: - Single-attempt primitives

static bool krw_read64_once(uint64_t address, uint64_t *out) {
    uint64_t value = 0;
    if (vesper_krw_read_bytes(address, &value, sizeof(value)) != 0) {
        return false;
    }
    if (out) *out = value;
    return true;
}

static bool krw_write64_once(uint64_t address, uint64_t value) {
    // lara's Terminus path maps kwrite64() to the exact qword write.
    return vesper_krw_write64_exact(address, value) == 0;
}

static bool krw_write64_checked_once(uint64_t address, uint64_t value) {
    if (!krw_write64_once(address, value)) return false;
    uint64_t back = 0;
    return krw_read64_once(address, &back) && back == value;
}

static bool krw_rmw64(uint64_t address, uint64_t mask, uint64_t value,
                      uint64_t *out) {
    uint64_t base = address & ~7ULL;
    uint64_t word = 0;
    if (!krw_read64_once(base, &word)) return false;
    size_t shift = (size_t)((address & 7ULL) * 8ULL);
    mask <<= shift;
    value <<= shift;
    word = (word & ~mask) | (value & mask);
    if (out) *out = word;
    return true;
}

static bool krw_write32_once(uint64_t address, uint32_t value) {
    uint64_t word = 0;
    if (!krw_rmw64(address, 0xffffffffULL, value, &word)) return false;
    return krw_write64_once(address & ~7ULL, word);
}

static bool krw_write16_once(uint64_t address, uint16_t value) {
    uint64_t word = 0;
    if (!krw_rmw64(address, 0xffffULL, value, &word)) return false;
    return krw_write64_once(address & ~7ULL, word);
}

static bool krw_write8_once(uint64_t address, uint8_t value) {
    uint64_t word = 0;
    if (!krw_rmw64(address, 0xffULL, value, &word)) return false;
    return krw_write64_once(address & ~7ULL, word);
}

// lara's kwrite_buf(): qword-composed writes, RMW for partial qwords.
static int krw_write_buf_composed(uint64_t address, const void *buffer,
                                  size_t size) {
    if (!buffer) return -1;
    const uint8_t *src = (const uint8_t *)buffer;
    while (size > 0) {
        uint64_t base = address & ~7ULL;
        size_t off = (size_t)(address & 7ULL);
        size_t n = 8 - off;
        if (n > size) n = size;
        uint64_t word = 0;
        if (off == 0 && n == 8) {
            memcpy(&word, src, 8);
        } else {
            if (!krw_read64_once(base, &word)) return -1;
            memcpy(((uint8_t *)&word) + off, src, n);
        }
        if (!krw_write64_once(base, word)) return -1;
        src += n;
        address += n;
        size -= n;
    }
    return 0;
}

// MARK: - Address / pointer helpers

static bool ds_is_arm64e(void) {
    static int cached = -1;
    if (cached < 0) cached = is_pac_supported() ? 1 : 0;
    return cached == 1;
}

#if defined(__arm64__) || defined(__aarch64__)
static uint64_t __attribute((naked)) vs_xpaci_instruction(uint64_t a) {
    __asm__(".long 0xDAC143E0"); // XPACI X0
    __asm__("ret");
}
#endif

static uint64_t ds_xpaci(uint64_t a) {
    if (!ds_is_arm64e()) return a;
    if (lara_profile_is_wide_va()) {
        // Wide VA: learn tag mode from the raw pointer, canonicalize the high
        // nibble and preserve the real MTE tag nibble in bits 59:56. Never
        // run XPACI on an already tagged pointer.
        lara_profile_note_raw_ptr(a);
        return lara_profile_preserve_ptr(a);
    }
    if ((a & 0xFFFFFF0000000000ULL) == 0xFFFFFF0000000000ULL) {
        return a;
    }
#if defined(__arm64__) || defined(__aarch64__)
    return vs_xpaci_instruction(a);
#else
    return a;
#endif
}

// MARK: - State / validity

bool ds_is_ready(void) {
    return vesper_kernel_ready() && vesper_remote_profile_is_applied();
}

bool ds_supports_kcall(void) {
    return false;
}

bool ds_isvalid(uint64_t value) {
    if (!value) return false;
    if (lara_profile_is_kptr(value)) return true;
    uint64_t preserved = lara_profile_preserve_ptr(value);
    if (preserved && lara_profile_is_kptr(preserved)) return true;
    uint64_t normalized = lara_profile_normalize_ptr(value);
    uint16_t top_bits = (uint16_t)((normalized >> 48) & 0xFFFF);
    if (top_bits == 0xFFFE && !lara_profile_is_wide_va()) return true;
    return false;
}

bool ds_is_mapped(uint64_t address) {
    if (!address) return false;
    uint8_t probe = 0;
    // A single validated byte read answers mapping without the retry delay of
    // ds_kread64_checked(); no current TaskRop caller depends on the old
    // conservative double-read behavior.
    return vesper_krw_read_bytes(address, &probe, 1) == 0;
}

uint64_t ds_get_kernel_base(void) {
    return vesper_kernel_base();
}

uint64_t ds_get_kernel_slide(void) {
    return vesper_kernel_slide();
}

uint64_t ds_get_pcbinfo(void) { return 0; }
uint64_t ds_get_rw_socket_pcb(void) { return 0; }

uint64_t ds_get_our_proc(void) {
    return procbypid(getpid());
}

uint64_t ds_get_our_task(void) {
    uint64_t proc = ds_get_our_proc();
    return proc ? proc_task(proc) : 0;
}

// MARK: - Reads / writes

bool ds_kread64_checked(uint64_t address, uint64_t *out) {
    uint64_t last = 0;
    for (int i = 0; i < 8; i++) {
        uint64_t a = 0, b = 0;
        if (krw_read64_once(address, &a)) {
            last = a;
            if (krw_read64_once(address, &b)) {
                if (a == b) {
                    if (out) *out = a;
                    return true;
                }
                last = b;
            }
        }
        usleep(500);
    }
    if (out) *out = last;
    return false;
}

uint64_t ds_kread64(uint64_t address) {
    uint64_t value = 0;
    (void)ds_kread64_checked(address, &value);
    return value;
}

uint32_t ds_kread32(uint64_t address) {
    uint64_t base = address & ~7ULL;
    uint64_t value = ds_kread64(base);
    return (uint32_t)(value >> ((address & 7ULL) * 8ULL));
}

uint16_t ds_kread16(uint64_t address) {
    uint64_t base = address & ~7ULL;
    uint64_t value = ds_kread64(base);
    return (uint16_t)(value >> ((address & 7ULL) * 8ULL));
}

uint8_t ds_kread8(uint64_t address) {
    uint64_t base = address & ~7ULL;
    uint64_t value = ds_kread64(base);
    return (uint8_t)(value >> ((address & 7ULL) * 8ULL));
}

bool ds_kwrite64_checked(uint64_t address, uint64_t value) {
    for (int i = 0; i < 6; i++) {
        if (krw_write64_checked_once(address, value)) return true;
        usleep(500);
    }
    return false;
}

bool ds_kwrite64_exact(uint64_t address, uint64_t value) {
    // Exact/no-readback store for TRO swaps, mutex handoff, thread options
    // and task_exc_guard.
    return krw_write64_once(address, value);
}

void ds_kwrite32_exact(uint64_t address, uint32_t value) {
    (void)vesper_krw_write32_exact(address, value);
}

void ds_kwrite64(uint64_t address, uint64_t value) {
    (void)ds_kwrite64_checked(address, value);
}

void ds_kwrite32(uint64_t address, uint32_t value) {
    for (int i = 0; i < 4; i++) {
        if (!krw_write32_once(address, value)) continue;
        uint64_t base = address & ~7ULL;
        uint64_t back = 0;
        if (!krw_read64_once(base, &back)) continue;
        uint32_t got = (uint32_t)(back >> ((address & 7ULL) * 8ULL));
        if (got == value) return;
    }
}

void ds_kwrite16(uint64_t address, uint16_t value) {
    for (int i = 0; i < 4; i++) {
        if (!krw_write16_once(address, value)) continue;
        uint64_t base = address & ~7ULL;
        uint64_t back = 0;
        if (!krw_read64_once(base, &back)) continue;
        uint16_t got = (uint16_t)(back >> ((address & 7ULL) * 8ULL));
        if (got == value) return;
    }
}

void ds_kwrite8(uint64_t address, uint8_t value) {
    for (int i = 0; i < 4; i++) {
        if (!krw_write8_once(address, value)) continue;
        uint64_t base = address & ~7ULL;
        uint64_t back = 0;
        if (!krw_read64_once(base, &back)) continue;
        uint8_t got = (uint8_t)(back >> ((address & 7ULL) * 8ULL));
        if (got == value) return;
    }
}

void ds_kread(uint64_t address, void *buffer, uint64_t size) {
    if (!buffer || !size) return;
    uint8_t *dst = (uint8_t *)buffer;
    while (size > 0) {
        uint64_t base = address & ~7ULL;
        uint64_t value = ds_kread64(base);
        size_t off = (size_t)(address & 7ULL);
        size_t n = 8 - off;
        if (n > size) n = (size_t)size;
        memcpy(dst, ((uint8_t *)&value) + off, n);
        dst += n;
        address += n;
        size -= n;
    }
}

void ds_kwrite(uint64_t address, void *buffer, uint64_t size) {
    if (!buffer || !size) return;
    (void)krw_write_buf_composed(address, buffer, (size_t)size);
}

void ds_kreadbuf(uint64_t addr, void *buf, uint64_t len) {
    ds_kread(addr, buf, len);
}

void ds_kwritebuf(uint64_t addr, const void *buf, uint64_t len) {
    if (!buf || !len) return;
    (void)krw_write_buf_composed(addr, buf, (size_t)len);
}

void ds_kwritezoneelement(uint64_t dst, const void *src, uint64_t len) {
    if (!src || len == 0) return;
    if (krw_write_buf_composed(dst, src, (size_t)len) != 0) {
        printf("(ds) ds_kwritezoneelement failed at 0x%llx len=0x%llx\n",
               (unsigned long long)dst, (unsigned long long)len);
    }
}

// MARK: - Pointer decoding

uint64_t ds_kreadptr(uint64_t va) {
    return ds_xpaci(ds_kread64(va));
}

uint64_t ds_kreadsmrptr(uint64_t va) {
    uint64_t value = ds_kreadptr(va);
    uint64_t bits = (smr_base << (62 - t1sz_boot));
    if ((value & bits) == 0) {
        return ((value & (0xFFFFFFFFFFFFC000ULL & ~bits)) | bits);
    }
    return (value & 0xFFFFFFFFFFFFFFE0ULL);
}

uint64_t ds_kallocarrdec(uint64_t ptr) {
    uint64_t shift = 64 - t1sz_boot - 1;
    uint64_t zone_mask = 1ULL << shift;
    if (ptr & zone_mask) {
        ptr &= ~0x1FULL;
    } else {
        ptr &= ~0x3FFFULL;
        ptr |= zone_mask;
    }
    return ptr;
}
