// Vesper RemoteCall minimal offsets globals (populated only from a verified signed profile).
#import <Foundation/Foundation.h>
#include <sys/sysctl.h>
#include <mach/machine.h>
#include <string.h>
#include <stdio.h>
#include "offsets.h"
#include "offsets_profile.h"

uint32_t off_arm_kernel_saved_state_sp = 0;
uint32_t off_filedesc_fd_cdir = 0;
uint32_t off_filedesc_fd_ofiles = 0;
uint32_t off_fileglob_fg_data = 0;
uint32_t off_fileglob_fg_flag = 0;
uint32_t off_fileproc_fp_glob = 0;
uint32_t off_ipc_entry_ie_object = 0;
uint32_t off_ipc_port_ip_kobject = 0;
uint32_t off_ipc_space_is_table = 0;
uint32_t off_label_l_perpolicy_amfi = 0;
uint32_t off_label_l_perpolicy_sandbox = 0;
uint32_t off_namecache_nc_child_tqe_next = 0;
uint32_t off_namecache_nc_dvp = 0;
uint32_t off_namecache_nc_name = 0;
uint32_t off_namecache_nc_vp = 0;
uint32_t off_proc_p_fd = 0;
uint32_t off_proc_p_flag = 0;
uint32_t off_proc_p_list_le_next = 0;
uint32_t off_proc_p_list_le_prev = 0;
uint32_t off_proc_p_name = 0;
uint32_t off_proc_p_pid = 0;
uint32_t off_proc_p_proc_ro = 0;
uint32_t off_proc_p_textvp = 0;
uint32_t off_proc_ro_p_ucred = 0;
uint32_t off_proc_ro_pr_task = 0;
uint32_t off_task_itk_space = 0;
uint32_t off_task_map = 0;
uint32_t off_task_task_exc_guard = 0;
uint32_t off_task_threads_next = 0;
uint32_t off_thread_ast = 0;
uint32_t off_thread_ctid = 0;
uint32_t off_thread_guard_exc_info_code = 0;
uint32_t off_thread_mach_exc_info_code = 0;
uint32_t off_thread_mach_exc_info_exception_type = 0;
uint32_t off_thread_mach_exc_info_os_reason = 0;
uint32_t off_thread_machine_contextdata = 0;
uint32_t off_thread_machine_jop_pid = 0;
uint32_t off_thread_machine_kstackptr = 0;
uint32_t off_thread_machine_rop_pid = 0;
uint32_t off_thread_machine_upcb = 0;
uint32_t off_thread_mutex_lck_mtx_data = 0;
uint32_t off_thread_options = 0;
uint32_t off_thread_ro_tro_proc = 0;
uint32_t off_thread_ro_tro_task = 0;
uint32_t off_thread_t_tro = 0;
uint32_t off_thread_task_threads_next = 0;
uint32_t off_ucred_cr_label = 0;
uint32_t off_vm_map_entry_links_next = 0;
uint32_t off_vm_map_entry_vme_alias = 0;
uint32_t off_vm_map_entry_vme_object_or_delta = 0;
uint32_t off_vm_map_hdr = 0;
uint32_t off_vm_map_header_links_next = 0;
uint32_t off_vm_map_header_nentries = 0;
uint32_t off_vm_named_entry_backing_copy = 0;
uint32_t off_vm_named_entry_size = 0;
uint32_t off_vm_object_ref_count = 0;
uint32_t off_vm_object_vo_un1_vou_size = 0;
uint32_t off_vnode_v_data = 0;
uint32_t off_vnode_v_flag = 0;
uint32_t off_vnode_v_iocount = 0;
uint32_t off_vnode_v_mount = 0;
uint32_t off_vnode_v_name = 0;
uint32_t off_vnode_v_ncchildren_tqh_first = 0;
uint32_t off_vnode_v_nclinks_lh_first = 0;
uint32_t off_vnode_v_parent = 0;
uint32_t off_vnode_v_usecount = 0;
uint32_t off_vnode_v_writecount = 0;
uint32_t sizeof_ipc_entry = 0;

uint64_t smr_base = 0;
uint64_t t1sz_boot = 0;
uint64_t VM_MIN_KERNEL_ADDRESS = 0;
uint64_t VM_MAX_KERNEL_ADDRESS = 0;
uint64_t pac_mask = 0;

static bool gVesperProfileApplied = false;

cpu_subtype_t get_hw_cpufamily(void) {
    cpu_subtype_t cpuFamily = 0;
    size_t cpuFamilySize = sizeof(cpuFamily);
    sysctlbyname("hw.cpufamily", &cpuFamily, &cpuFamilySize, NULL, 0);
    return cpuFamily;
}

bool is_pac_supported(void) {
    cpu_subtype_t cpusubtype = 0;
    size_t sz = sizeof(cpusubtype);
    if (sysctlbyname("hw.cpusubtype", &cpusubtype, &sz, NULL, 0) != 0) return false;
    return cpusubtype == CPU_SUBTYPE_ARM64E;
}

static void refresh_pac_mask(void) {
    if (t1sz_boot == 0 || t1sz_boot >= 64) {
        pac_mask = 0;
        return;
    }
    pac_mask = ~((1ULL << (64 - t1sz_boot)) - 1ULL);
}

static void reset_offsets_globals(void) {
    off_arm_kernel_saved_state_sp = 0;
    off_filedesc_fd_cdir = 0;
    off_filedesc_fd_ofiles = 0;
    off_fileglob_fg_data = 0;
    off_fileglob_fg_flag = 0;
    off_fileproc_fp_glob = 0;
    off_ipc_entry_ie_object = 0;
    off_ipc_port_ip_kobject = 0;
    off_ipc_space_is_table = 0;
    off_label_l_perpolicy_amfi = 0;
    off_label_l_perpolicy_sandbox = 0;
    off_namecache_nc_child_tqe_next = 0;
    off_namecache_nc_dvp = 0;
    off_namecache_nc_name = 0;
    off_namecache_nc_vp = 0;
    off_proc_p_fd = 0;
    off_proc_p_flag = 0;
    off_proc_p_list_le_next = 0;
    off_proc_p_list_le_prev = 0;
    off_proc_p_name = 0;
    off_proc_p_pid = 0;
    off_proc_p_proc_ro = 0;
    off_proc_p_textvp = 0;
    off_proc_ro_p_ucred = 0;
    off_proc_ro_pr_task = 0;
    off_task_itk_space = 0;
    off_task_map = 0;
    off_task_task_exc_guard = 0;
    off_task_threads_next = 0;
    off_thread_ast = 0;
    off_thread_ctid = 0;
    off_thread_guard_exc_info_code = 0;
    off_thread_mach_exc_info_code = 0;
    off_thread_mach_exc_info_exception_type = 0;
    off_thread_mach_exc_info_os_reason = 0;
    off_thread_machine_contextdata = 0;
    off_thread_machine_jop_pid = 0;
    off_thread_machine_kstackptr = 0;
    off_thread_machine_rop_pid = 0;
    off_thread_machine_upcb = 0;
    off_thread_mutex_lck_mtx_data = 0;
    off_thread_options = 0;
    off_thread_ro_tro_proc = 0;
    off_thread_ro_tro_task = 0;
    off_thread_t_tro = 0;
    off_thread_task_threads_next = 0;
    off_ucred_cr_label = 0;
    off_vm_map_entry_links_next = 0;
    off_vm_map_entry_vme_alias = 0;
    off_vm_map_entry_vme_object_or_delta = 0;
    off_vm_map_hdr = 0;
    off_vm_map_header_links_next = 0;
    off_vm_map_header_nentries = 0;
    off_vm_named_entry_backing_copy = 0;
    off_vm_named_entry_size = 0;
    off_vm_object_ref_count = 0;
    off_vm_object_vo_un1_vou_size = 0;
    off_vnode_v_data = 0;
    off_vnode_v_flag = 0;
    off_vnode_v_iocount = 0;
    off_vnode_v_mount = 0;
    off_vnode_v_name = 0;
    off_vnode_v_ncchildren_tqh_first = 0;
    off_vnode_v_nclinks_lh_first = 0;
    off_vnode_v_parent = 0;
    off_vnode_v_usecount = 0;
    off_vnode_v_writecount = 0;
    sizeof_ipc_entry = 0;
    smr_base = 0;
    t1sz_boot = 0;
    VM_MIN_KERNEL_ADDRESS = 0;
    VM_MAX_KERNEL_ADDRESS = 0;
    pac_mask = 0;
}

void offsets_init(void) {
    (void)vesper_remote_profile_apply(NULL, 0);
}

// Called by RemoteCallSession after the cached signed profile has been fetched
// and verified by the Swift updater. Fail closed: the profile must be ready,
// structurally valid, and carry a complete RemoteCall block.
bool vesper_remote_profile_apply(char *err, size_t errsz) {
    gVesperProfileApplied = false;
    reset_offsets_globals();
    lara_profile_clear_runtime_state();
    if (!lara_profile_init(NULL, NULL)) {
        if (err && errsz) {
            const char *inv = lara_profile_invariants_error();
            snprintf(err, errsz, "%s", inv ? inv : "signed profile missing or invalid");
        }
        lara_profile_clear_runtime_state();
        reset_offsets_globals();
        return false;
    }
    if (!lara_profile_ready() || !gProfileExtra.remote_call_valid) {
        if (err && errsz) snprintf(err, errsz, "profile has no RemoteCall block");
        goto fail;
    }
    if (!gProfileExtra.va_layout_valid || gProfileExtra.va_kernel_range_count == 0 ||
        !gProfileExtra.va_mask || !gProfileExtra.va_sign_bit ||
        !gProfileExtra.va_sign_extend_mask) {
        if (err && errsz) snprintf(err, errsz, "profile VA layout is incomplete");
        goto fail;
    }
    for (uint32_t i = 0; i < gProfileExtra.va_kernel_range_count; i++) {
        if (!gProfileExtra.va_kernel_lo[i] ||
            gProfileExtra.va_kernel_lo[i] >= gProfileExtra.va_kernel_hi[i]) {
            if (err && errsz) snprintf(err, errsz, "profile VA ranges are invalid");
            goto fail;
        }
    }
    // Structural invariants already require every remote_call field to be
    // nonzero, but re-check the fields TaskRop and the process walk consume.
    // On iPhone18,3/24A446 four lara_offsets are legitimately zero:
    // off_ipc_entry_ie_object, off_proc_p_list_le_next, off_vm_map_hdr and
    // off_vm_map_header_links_next. They are kept out of the nonzero gate.
    if (!gProfileExtra.rc_thread_machine_flags || !gProfileExtra.rc_thread_options ||
        !gProfileExtra.rc_thread_machine_CpuDatap ||
        !gProfileExtra.rc_task_exc_guard || !gProfileExtra.rc_task_itk_space ||
        !gProfileExtra.rc_task_map || !gProfileExtra.rc_task_proc_ro ||
        !gProfileExtra.rc_cpu_pending_ast ||
        !off_arm_kernel_saved_state_sp ||
        !off_ipc_port_ip_kobject || !off_ipc_space_is_table ||
        !off_proc_p_name || !off_proc_p_pid ||
        !off_proc_p_proc_ro || !off_proc_ro_pr_task ||
        !off_task_itk_space || !off_task_map || !off_task_task_exc_guard ||
        !off_task_threads_next || !off_thread_ast || !off_thread_ctid ||
        !off_thread_guard_exc_info_code || !off_thread_mach_exc_info_code ||
        !off_thread_mach_exc_info_exception_type ||
        !off_thread_mach_exc_info_os_reason ||
        !off_thread_machine_contextdata || !off_thread_machine_jop_pid ||
        !off_thread_machine_kstackptr || !off_thread_machine_rop_pid ||
        !off_thread_machine_upcb || !off_thread_mutex_lck_mtx_data ||
        !off_thread_options || !off_thread_ro_tro_proc ||
        !off_thread_ro_tro_task || !off_thread_t_tro ||
        !off_thread_task_threads_next || !off_vm_map_entry_links_next ||
        !off_vm_map_entry_vme_alias || !off_vm_map_entry_vme_object_or_delta ||
        !off_vm_map_header_nentries || !off_vm_object_ref_count ||
        !off_vm_object_vo_un1_vou_size || !sizeof_ipc_entry ||
        !gProfileExtra.allproc || !gProfileExtra.kernproc) {
        if (err && errsz) snprintf(err, errsz, "profile RemoteCall offsets are incomplete");
        goto fail;
    }
    uint32_t bits = lara_profile_va_bits();
    if (bits != 42 && bits != 39) {
        if (err && errsz) snprintf(err, errsz, "unsupported kernel VA width %u", bits);
        goto fail;
    }
    if (gProfileExtra.va_mask != ((1ULL << bits) - 1ULL) ||
        gProfileExtra.va_sign_bit != (1ULL << (bits - 1))) {
        if (err && errsz) snprintf(err, errsz, "profile VA layout mismatch");
        goto fail;
    }
    smr_base = 2;
    t1sz_boot = 64 - bits;
    if (bits == 42) {
        VM_MIN_KERNEL_ADDRESS = 0xfffffe0000000000ULL;
        VM_MAX_KERNEL_ADDRESS = 0xfffffe8000000000ULL;
    } else {
        VM_MIN_KERNEL_ADDRESS = 0xffffffdc00000000ULL;
        VM_MAX_KERNEL_ADDRESS = 0xfffffff000000000ULL;
    }
    refresh_pac_mask();
    gVesperProfileApplied = true;
    return true;

fail:
    lara_profile_clear_runtime_state();
    reset_offsets_globals();
    gVesperProfileApplied = false;
    return false;
}

bool vesper_remote_profile_is_applied(void) {
    return gVesperProfileApplied && lara_profile_ready() &&
           gProfileExtra.remote_call_valid && gProfileExtra.va_layout_valid;
}

void vesper_remote_clear_profile_state(void) {
    gVesperProfileApplied = false;
    reset_offsets_globals();
    lara_profile_clear_runtime_state();
}
