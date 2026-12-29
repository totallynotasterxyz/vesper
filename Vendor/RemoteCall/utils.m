//
//  utils.m
//  Vesper RemoteCall compatibility layer
//
//  Process/IPC/thread helpers consumed by the ported TaskRop RemoteCall
//  implementation. Uses the signed profile's allproc/kernproc addresses with
//  Vesper's Terminus slide instead of lara's ksym/socket/NSUserDefaults paths.
//

#import "utils.h"
#import "krw_bridge.h"
#import "offsets.h"
#import "offsets_profile.h"

#import <Foundation/Foundation.h>
#import <mach/mach.h>
#import <mach-o/dyld.h>
#import <stdio.h>
#import <stdarg.h>
#import <unistd.h>
#import <string.h>
#import <sys/types.h>
#import <sys/sysctl.h>
#import <sys/param.h>
#import <stdint.h>
#import <stdbool.h>
#import <stdlib.h>

#define TASK_EXC_GUARD_MP_DELIVER   0x10
#define TASK_EXC_GUARD_MP_CORPSE    0x40
#define TASK_EXC_GUARD_MP_FATAL     0x80

#ifndef PROC_PIDPATHINFO_MAXSIZE
#define PROC_PIDPATHINFO_MAXSIZE (4 * PATH_MAX)
#endif

uint32_t PROC_PID_OFFSET;
uint32_t PROC_UID_OFFSET = 0;
uint32_t PROC_GID_OFFSET = 0;
uint32_t PROC_PREV_OFFSET;
uint32_t PROC_PFLAG_OFFSET;
uint32_t TASK_TNEXT_OFFSET;
uint32_t THREAD_MUPCB_OFFSET;

static void ensure_offsets(void) {
    init_offsets();
}

void init_offsets(void) {
    uint32_t pid = off_proc_p_pid;
    uint32_t prev = off_proc_p_list_le_prev;
    uint32_t pflag = off_proc_p_flag;
    uint32_t tnext = off_task_threads_next;
    uint32_t upcb = off_thread_machine_upcb;
    bool changed = (PROC_PID_OFFSET != pid || PROC_PREV_OFFSET != prev ||
                    PROC_PFLAG_OFFSET != pflag || TASK_TNEXT_OFFSET != tnext ||
                    THREAD_MUPCB_OFFSET != upcb);
    PROC_PID_OFFSET = pid;
    PROC_PREV_OFFSET = prev;
    PROC_PFLAG_OFFSET = pflag;
    TASK_TNEXT_OFFSET = tnext;
    THREAD_MUPCB_OFFSET = upcb;
    if (changed) {
        printf("(utils) profile offsets: pid=0x%x next=0x%x upcb=0x%x pflag=0x%x\n",
               PROC_PID_OFFSET, off_proc_p_list_le_next, THREAD_MUPCB_OFFSET,
               PROC_PFLAG_OFFSET);
    }
}

static inline uint32_t proc_name_offset(void) {
    return off_proc_p_name;
}

static inline uint32_t proc_next_offset(void) {
    return off_proc_p_list_le_next;
}

static bool is_kptr(uint64_t p) {
    return lara_profile_is_kptr(p);
}

// Match lara/libkrw wide-VA pointer handling: preserve the low-nibble MTE tag
// and never run XPACI on an already tagged pointer.
static inline uint64_t retag_ptr(uint64_t raw) {
    lara_profile_note_raw_ptr(raw);
    return lara_profile_preserve_ptr(raw);
}

#define S(x) (retag_ptr((uint64_t)(x)))

// Follow unsigned pointer fields on wide VA using the profile's logical
// low-nibble MTE tag form (bits 63:60 canonical 0xf, tag bits 59:56).
static inline uint64_t list_next_ptr(uint64_t raw, int *ok) {
    uint64_t p = retag_ptr(raw);
    if (ok) *ok = (lara_profile_is_logical_kptr(p) && is_kptr(p)) ? 1 : 0;
    return p;
}

static bool kread64_retry(uint64_t addr, uint64_t *out, int tries) {
    for (int t = 0; t < tries; t++) {
        if (ds_kread64_checked(addr, out)) return true;
        if (t + 1 < tries) usleep(50000);
    }
    return false;
}

// Profile extra_db_offsets allproc/kernproc are unslid kernel VAs.
static uint64_t kernprocaddress(void) {
    uint64_t base = gProfileExtra.kernproc;
    if (!base) return 0;
    return base + ds_get_kernel_slide();
}

static uint64_t allprocaddress(void) {
    uint64_t base = gProfileExtra.allproc;
    if (!base) return 0;
    return base + ds_get_kernel_slide();
}

static uint64_t kernproc_head(void) {
    uint64_t kernprocaddr = kernprocaddress();
    if (!is_kptr(kernprocaddr)) return 0;

    uint64_t kernproc = S(ds_kread64(kernprocaddr));
    if (!is_kptr(kernproc)) return 0;
    return kernproc;
}

static uint64_t allproc_head(void) {
    uint64_t allprocaddr = allprocaddress();
    if (!is_kptr(allprocaddr)) return 0;

    uint64_t allproc = S(ds_kread64(allprocaddr));
    if (!is_kptr(allproc)) return 0;
    return allproc;
}

bool islcruntime(void) {
    static int cached_result = -1;
    if (cached_result != -1) {
        return cached_result == 1;
    }

    NSString *appInfoPath = [[NSBundle mainBundle] pathForResource:@"LCAppInfo" ofType:@"plist"];
    cached_result = appInfoPath != nil ? 1 : 0;
    return cached_result == 1;
}

uint64_t procbypid(pid_t targetpid) {
    ensure_offsets();
    if (!ds_is_ready()) {
        printf("(utils) kernel R/W not ready\n");
        return 0;
    }

    static pid_t cached_self_pid = -1;
    static uint64_t cached_self_proc = 0;
    static uint64_t cached_launchd_proc = 0;
    if (targetpid == 1 && is_kptr(cached_launchd_proc)) {
        return cached_launchd_proc;
    }
    if (targetpid == cached_self_pid && is_kptr(cached_self_proc)) {
        return cached_self_proc;
    }

    uint64_t heads[2] = { allproc_head(), kernproc_head() };
    for (size_t head_index = 0; head_index < 2; head_index++) {
        uint64_t proc = heads[head_index];
        for (int iter = 0; is_kptr(proc) && iter < 1024; iter++) {
            uint32_t curPid = ds_kread32(proc + off_proc_p_pid);
            if (curPid == (uint32_t)targetpid) {
                if (targetpid == 1) {
                    cached_launchd_proc = proc;
                } else if (targetpid == getpid()) {
                    cached_self_pid = targetpid;
                    cached_self_proc = proc;
                }
                return proc;
            }

            uint64_t raw_next = 0;
            if (!kread64_retry(proc + off_proc_p_list_le_next, &raw_next, 3)) break;
            int ok_next = 0;
            uint64_t next = list_next_ptr(raw_next, &ok_next);
            if (!ok_next || !is_kptr(next) || next == proc) break;
            proc = next;
        }
    }

    return 0;
}

uint64_t ourproc(void) {
    // Vesper has no rw-socket handle; the profile process list is the only
    // lookup path. LiveContainer guest lookups may fail gracefully.
    return procbypid(getpid());
}

uint64_t taskbyproc(uint64_t procaddr) {
    if (!is_kptr(procaddr)) return 0;
    uint64_t raw_ro = 0;
    if (!kread64_retry(procaddr + off_proc_p_proc_ro, &raw_ro, 3)) return 0;
    uint64_t p_proc_ro = S(raw_ro);
    if (!is_kptr(p_proc_ro)) return 0;
    uint64_t raw_task = 0;
    if (!kread64_retry(p_proc_ro + off_proc_ro_pr_task, &raw_task, 3)) return 0;
    return S(raw_task);
}

// Returns 1 match, 0 mismatch, -1 transient read failure.
static int proc_name_matches_fast(uint64_t proc, const char *name) {
    if (!is_kptr(proc) || !name) return 0;
    size_t nlen = strlen(name);
    if (nlen == 0 || nlen > 32) return 0;
    uint64_t nameAddr = proc + off_proc_p_name;
    uint64_t qaddr = nameAddr & ~7ULL;
    size_t qoff = (size_t)(nameAddr & 7ULL);
    size_t matched = 0;
    bool terminated = false;
    for (int qi = 0; qi < 5 && matched <= nlen && !terminated; qi++) {
        uint64_t q = 0;
        if (!ds_kread64_checked(qaddr + (uint64_t)qi * 8ULL, &q)) return -1;
        const uint8_t *bytes = (const uint8_t *)&q;
        size_t start = (qi == 0) ? qoff : 0;
        for (size_t i = start; i < 8; i++) {
            uint8_t c = bytes[i];
            if (matched < nlen) {
                if (c != (uint8_t)name[matched]) return 0;
                matched++;
            } else {
                terminated = (c == 0);
                break;
            }
        }
    }
    return (matched == nlen && terminated) ? 1 : 0;
}

uint64_t procbyname(const char *name) {
    ensure_offsets();
    if (!name || strlen(name) == 0) {
        printf("(utils) invalid process name\n");
        return 0;
    }

    if (!ds_is_ready()) {
        printf("(utils) kernel R/W not ready\n");
        return 0;
    }

    uint64_t proc = 0;
    for (int t = 0; t < 3 && !is_kptr(proc); t++) {
        proc = allproc_head();
        if (!is_kptr(proc)) proc = kernproc_head();
        if (!is_kptr(proc)) usleep(50000);
    }
    if (!is_kptr(proc)) return 0;

    for (int iter = 0; is_kptr(proc) && iter < 1024; iter++) {
        int match = -1;
        for (int t = 0; t < 3 && match < 0; t++) {
            match = proc_name_matches_fast(proc, name);
            if (match < 0) usleep(50000);
        }
        if (match == 1) return proc;
        uint64_t raw_next = 0;
        if (!kread64_retry(proc + off_proc_p_list_le_next, &raw_next, 3)) break;
        int ok_next = 0;
        uint64_t next = list_next_ptr(raw_next, &ok_next);
        if (!ok_next || !is_kptr(next) || next == proc) break;
        proc = next;
    }
    return 0;
}

proc_entry_t *proclist(const char *search, int *out_count) {
    ensure_offsets();
    if (!out_count) return NULL;
    if (!ds_is_ready()) {
        *out_count = 0;
        return NULL;
    }

    bool list_all = (!search || strlen(search) == 0);

    uint64_t currentproc = allproc_head();
    if (!is_kptr(currentproc)) currentproc = kernproc_head();
    if (!is_kptr(currentproc)) {
        *out_count = 0;
        return NULL;
    }

    int capacity = 2048;
    proc_entry_t *results = malloc(sizeof(proc_entry_t) * capacity);
    if (!results) {
        *out_count = 0;
        return NULL;
    }

    int iter = 0;
    int matches = 0;
    while (currentproc && iter < 2000) {
        if (!is_kptr(currentproc)) break;

        char name[33] = {0};
        ds_kread(currentproc + proc_name_offset(), name, 32);
        name[32] = '\0';

        bool match = list_all || (strcasestr(name, search) != NULL);
        if (match) {
            if (matches >= capacity) break;
            results[matches].pid = ds_kread32(currentproc + PROC_PID_OFFSET);
            results[matches].uid = ds_kread32(currentproc + PROC_UID_OFFSET);
            results[matches].gid = ds_kread32(currentproc + PROC_GID_OFFSET);
            results[matches].kaddr = currentproc;
            strncpy(results[matches].name, name, sizeof(results[matches].name) - 1);
            results[matches].name[sizeof(results[matches].name) - 1] = '\0';
            matches++;
        }

        uint64_t raw_next = 0;
        if (!kread64_retry(currentproc + proc_next_offset(), &raw_next, 3)) break;
        int ok_next = 0;
        uint64_t next = list_next_ptr(raw_next, &ok_next);
        if (!ok_next || !is_kptr(next) || next == currentproc) break;
        currentproc = next;
        iter++;
    }

    *out_count = matches;
    return results;
}

void free_proclist(proc_entry_t *list) {
    if (list) free(list);
}

uint64_t ipc_entry_lookup(uint64_t space, mach_port_name_t name) {
    uint64_t table = ds_kreadsmrptr(space + off_ipc_space_is_table);

    if (!is_pac_supported()) {
        table |= 0xFFFFFF8000000000ULL;
        table = ds_kallocarrdec(table);
    }

    return (table + (sizeof_ipc_entry * (name >> 8)));
}

uint64_t task_get_ipc_port_table_entry(uint64_t task, mach_port_t port) {
    uint64_t itk_space = ds_kreadptr(task + off_task_itk_space);
    return ipc_entry_lookup(itk_space, port);
}

uint64_t task_get_ipc_port_object(uint64_t task, mach_port_t port) {
    return ds_kreadptr(task_get_ipc_port_table_entry(task, port) + off_ipc_entry_ie_object);
}

uint64_t task_get_ipc_port_kobject(uint64_t task, mach_port_t port) {
    return ds_kreadptr(task_get_ipc_port_object(task, port) + off_ipc_port_ip_kobject);
}

uint64_t task_get_vm_map(uint64_t task_ptr) {
    return ds_kreadptr(task_ptr + off_task_map);
}

int disable_excguard_kill(uint64_t task) {
    uint32_t excGuard = ds_kread32(task + off_task_task_exc_guard);
    excGuard &= ~(TASK_EXC_GUARD_MP_CORPSE | TASK_EXC_GUARD_MP_FATAL);
    excGuard |= TASK_EXC_GUARD_MP_DELIVER;
    ds_kwrite32(task + off_task_task_exc_guard, excGuard);
    return 0;
}

uint64_t thread_get_t_tro(uint64_t thread) {
    return ds_kread64(thread + off_thread_t_tro);
}

uint64_t thread_get_task(uint64_t thread) {
    uint64_t tro = thread_get_t_tro(thread);
    return ds_kread64(tro + off_thread_ro_tro_task);
}

uint16_t thread_get_options(uint64_t thread) {
    return ds_kread16(thread + off_thread_options);
}

void thread_set_options(uint64_t thread, uint16_t options) {
    ds_kwrite16(thread + off_thread_options, options);
}

void thread_set_mutex(uint64_t thread, uint32_t ctid) {
    ds_kwrite32(thread + off_thread_mutex_lck_mtx_data, ctid);
}

uint32_t thread_get_mutex(uint64_t thread) {
    return ds_kread32(thread + off_thread_mutex_lck_mtx_data);
}

bool thread_get_kstackptr_checked(uint64_t thread, uint64_t *out) {
    uint64_t raw = 0;
    if (!ds_kread64_checked(thread + off_thread_machine_kstackptr, &raw)) {
        if (out) *out = 0;
        return false;
    }
    uint64_t v = retag_ptr(raw);
    if (out) *out = v;
    return true;
}

uint64_t thread_get_kstackptr(uint64_t thread) {
    uint64_t v = 0;
    (void)thread_get_kstackptr_checked(thread, &v);
    return v;
}

uint64_t thread_get_jop_pid(uint64_t thread) {
    return ds_kread64(thread + off_thread_machine_jop_pid);
}

uint64_t thread_get_rop_pid(uint64_t thread) {
    return ds_kread64(thread + off_thread_machine_rop_pid);
}

uint64_t proc_task(uint64_t proc) {
    return taskbyproc(proc);
}

uint64_t proc_find_by_name(const char *name) {
    return procbyname(name);
}

static uint64_t gSelfProc = 0;
static uint64_t gSelfTask = 0;

uint64_t proc_self(void) {
    if (!gSelfProc) {
        uint64_t p = ds_get_our_proc();
        if (p) gSelfProc = p;
        else gSelfProc = ourproc();
    }
    return gSelfProc;
}

uint64_t task_self(void) {
    if (!gSelfTask) {
        uint64_t t = ds_get_our_task();
        if (t) gSelfTask = t;
        else {
            uint64_t proc = proc_self();
            if (!proc) return 0;
            gSelfTask = proc_task(proc);
        }
    }
    return gSelfTask;
}

// MARK: - libproc replacements (no -lproc dependency)

int proc_name(int pid, void *buffer, uint32_t buffersize) {
    if (!buffer || buffersize == 0) return 0;
    int mib[4] = { CTL_KERN, KERN_PROC, KERN_PROC_PID, pid };
    struct kinfo_proc info;
    memset(&info, 0, sizeof(info));
    size_t size = sizeof(info);
    if (sysctl(mib, 4, &info, &size, NULL, 0) != 0) return 0;
    char name[MAXCOMLEN + 1];
    memcpy(name, info.kp_proc.p_comm, sizeof(name));
    name[sizeof(name) - 1] = '\0';
    size_t len = strnlen(name, sizeof(name));
    if (len == 0) return 0;
    if (len + 1 > buffersize) len = (size_t)buffersize - 1;
    memcpy(buffer, name, len);
    ((char *)buffer)[len] = '\0';
    return (int)len;
}

int proc_pidpath(int pid, void *buffer, uint32_t buffersize) {
    if (!buffer || buffersize == 0) return 0;
    if (pid != getpid()) return 0;
    char path[PROC_PIDPATHINFO_MAXSIZE];
    uint32_t len = sizeof(path);
    if (_NSGetExecutablePath(path, &len) != 0) return 0;
    size_t plen = strlen(path);
    if (plen + 1 > buffersize) return 0;
    memcpy(buffer, path, plen + 1);
    return (int)plen;
}
