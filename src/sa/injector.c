// Derived from Yabai's sa.m (MIT License, Copyright (c) 2019 Åsmund Vikane).
// Standalone arm64e/x86_64 injector helper executed by `minfwm load-sa` so Dock
// injection runs under the arm64e ABI using thread_create_running (avoiding
// thread_set_state, which triggers EXC_GUARD GUARD_TYPE_MACH_PORT on macOS).

#include "common.h"
#include "sa_loader_embedded.h"

#include <dlfcn.h>
#include <mach/mach.h>
#include <mach/mach_vm.h>
#if defined(__arm64e__)
#include <ptrauth.h>
#endif
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

static uint64_t strip_fn_ptr(void *ptr)
{
#if defined(__arm64e__)
    return (uint64_t)ptrauth_strip(ptr, ptrauth_key_function_pointer);
#else
    return (uint64_t)ptr;
#endif
}

int main(int argc, char **argv)
{
    if (argc < 2) {
        fprintf(stderr, "usage: %s <dock_pid> [payload_path]\n", argv[0]);
        return 2;
    }

    char *end = NULL;
    long parsed_pid = strtol(argv[1], &end, 10);
    if (!argv[1][0] || (end && *end != '\0') || parsed_pid <= 0) {
        fprintf(stderr, "invalid Dock pid: %s\n", argv[1]);
        return 2;
    }
    pid_t dock_pid = (pid_t)parsed_pid;

    const char *payload_path = (argc >= 3 && argv[2][0])
        ? argv[2]
        : MINFWM_SA_BUNDLE_PATH "/" MINFWM_SA_PAYLOAD_REL_PATH;

    void *pthread_create_addr = dlsym(RTLD_DEFAULT, "pthread_create_from_mach_thread");
    void *dlopen_addr = dlsym(RTLD_DEFAULT, "dlopen");
    if (!pthread_create_addr || !dlopen_addr) {
        fprintf(stderr, "failed to resolve dyld/pthread injection symbols\n");
        return 1;
    }

    mach_port_t task = MACH_PORT_NULL;
    kern_return_t kr = task_for_pid(mach_task_self(), dock_pid, &task);
    if (kr != KERN_SUCCESS || task == MACH_PORT_NULL) {
        fprintf(stderr, "task_for_pid(Dock=%d) failed: %d (%s); ensure SIP is disabled for SA injection\n",
                dock_pid, kr, mach_error_string(kr));
        return 1;
    }

    mach_vm_address_t remote_code = 0;
    mach_vm_address_t remote_args = 0;
    mach_vm_address_t remote_stack = 0;
    const mach_vm_size_t code_size =
        minfwm_sa_loader_bytes_len > vm_page_size ? minfwm_sa_loader_bytes_len : vm_page_size;
    const mach_vm_size_t args_size =
        sizeof(struct minfwm_sa_loader_args) > vm_page_size
            ? sizeof(struct minfwm_sa_loader_args)
            : vm_page_size;
    const mach_vm_size_t stack_size = 16384;

    if ((kr = mach_vm_allocate(task, &remote_code, code_size, VM_FLAGS_ANYWHERE)) != KERN_SUCCESS ||
        (kr = mach_vm_allocate(task, &remote_args, args_size, VM_FLAGS_ANYWHERE)) != KERN_SUCCESS ||
        (kr = mach_vm_allocate(task, &remote_stack, stack_size, VM_FLAGS_ANYWHERE)) != KERN_SUCCESS) {
        mach_port_deallocate(mach_task_self(), task);
        fprintf(stderr, "mach_vm_allocate in Dock failed: %d (%s)\n", kr, mach_error_string(kr));
        return 1;
    }

    struct minfwm_sa_loader_args args;
    memset(&args, 0, sizeof(args));
    args.pthread_create_from_mach_thread_addr = strip_fn_ptr(pthread_create_addr);
    args.dlopen_addr = strip_fn_ptr(dlopen_addr);
    args.pthread_entry_addr = (uint64_t)remote_code + minfwm_sa_pthread_entry_offset;
    strncpy(args.payload_path, payload_path, sizeof(args.payload_path) - 1);

    if ((kr = mach_vm_write(task, remote_code, (vm_offset_t)minfwm_sa_loader_bytes,
                            (mach_msg_type_number_t)minfwm_sa_loader_bytes_len)) != KERN_SUCCESS ||
        (kr = mach_vm_write(task, remote_args, (vm_offset_t)&args, sizeof(args))) != KERN_SUCCESS) {
        mach_port_deallocate(mach_task_self(), task);
        fprintf(stderr, "mach_vm_write to Dock failed: %d (%s)\n", kr, mach_error_string(kr));
        return 1;
    }

    if ((kr = mach_vm_protect(task, remote_code, code_size, FALSE, VM_PROT_READ | VM_PROT_EXECUTE)) != KERN_SUCCESS ||
        (kr = mach_vm_protect(task, remote_args, args_size, FALSE, VM_PROT_READ | VM_PROT_WRITE)) != KERN_SUCCESS) {
        mach_port_deallocate(mach_task_self(), task);
        fprintf(stderr, "mach_vm_protect in Dock failed: %d (%s)\n", kr, mach_error_string(kr));
        return 1;
    }

    thread_act_t thread = MACH_PORT_NULL;
#if defined(__aarch64__) || defined(__arm64__)
    arm_thread_state64_t state;
    memset(&state, 0, sizeof(state));
#if defined(__arm64e__)
    void *remote_pc = ptrauth_sign_unauthenticated(
        (void *)(uintptr_t)remote_code, ptrauth_key_function_pointer, 0);
#else
    void *remote_pc = (void *)(uintptr_t)remote_code;
#endif
    __darwin_arm_thread_state64_set_pc_fptr(state, remote_pc);
    __darwin_arm_thread_state64_set_sp(state, (void *)(remote_stack + stack_size - 16));
    state.__x[0] = (uint64_t)remote_args;

    // On arm64e, thread_create_running requires a kernel-signed thread state;
    // convert from our process-signed state using a temporary remote thread.
    thread_act_t conv_thread = MACH_PORT_NULL;
    kr = thread_create(task, &conv_thread);
    if (kr != KERN_SUCCESS || conv_thread == MACH_PORT_NULL) {
        mach_port_deallocate(mach_task_self(), task);
        fprintf(stderr, "thread_create in Dock failed: %d (%s)\n", kr, mach_error_string(kr));
        return 1;
    }

    arm_thread_state64_t converted_state;
    memset(&converted_state, 0, sizeof(converted_state));
    mach_msg_type_number_t converted_count = ARM_THREAD_STATE64_COUNT;
    kr = thread_convert_thread_state(conv_thread,
                                     THREAD_CONVERT_THREAD_STATE_FROM_SELF,
                                     ARM_THREAD_STATE64,
                                     (thread_state_t)&state,
                                     ARM_THREAD_STATE64_COUNT,
                                     (thread_state_t)&converted_state,
                                     &converted_count);
    thread_terminate(conv_thread);
    mach_port_deallocate(mach_task_self(), conv_thread);
    if (kr != KERN_SUCCESS) {
        mach_port_deallocate(mach_task_self(), task);
        fprintf(stderr, "thread_convert_thread_state in Dock failed: %d (%s)\n", kr, mach_error_string(kr));
        return 1;
    }

    kr = thread_create_running(task, ARM_THREAD_STATE64,
                               (thread_state_t)&converted_state,
                               converted_count, &thread);
#elif defined(__x86_64__)
    x86_thread_state64_t state;
    memset(&state, 0, sizeof(state));
    state.__rip = (uint64_t)remote_code;
    state.__rsp = (uint64_t)(remote_stack + stack_size - 8);
    state.__rdi = (uint64_t)remote_args;
    kr = thread_create_running(task, x86_THREAD_STATE64,
                               (thread_state_t)&state,
                               x86_THREAD_STATE64_COUNT, &thread);
#else
    mach_port_deallocate(mach_task_self(), task);
    fprintf(stderr, "unsupported architecture\n");
    return 1;
#endif

    if (kr != KERN_SUCCESS) {
        if (thread != MACH_PORT_NULL) mach_port_deallocate(mach_task_self(), thread);
        mach_port_deallocate(mach_task_self(), task);
        fprintf(stderr, "thread_create_running in Dock failed: %d (%s)\n", kr, mach_error_string(kr));
        return 1;
    }

    int ready = 0;
    usleep(10000);
    for (int attempt = 0; attempt < 25; ++attempt) {
#if defined(__aarch64__) || defined(__arm64__)
        arm_thread_state64_t poll_state;
        memset(&poll_state, 0, sizeof(poll_state));
        mach_msg_type_number_t poll_count = ARM_THREAD_STATE64_COUNT;
        kern_return_t get_kr = thread_get_state(thread, ARM_THREAD_STATE64,
                                                (thread_state_t)&poll_state, &poll_count);
        if (get_kr == KERN_SUCCESS && poll_state.__x[0] == 0x6d696e66) {
            ready = 1;
            break;
        }
#elif defined(__x86_64__)
        x86_thread_state64_t poll_state;
        memset(&poll_state, 0, sizeof(poll_state));
        mach_msg_type_number_t poll_count = x86_THREAD_STATE64_COUNT;
        kern_return_t get_kr = thread_get_state(thread, x86_THREAD_STATE64,
                                                (thread_state_t)&poll_state, &poll_count);
        if (get_kr == KERN_SUCCESS && poll_state.__rax == 0x6d696e66) {
            ready = 1;
            break;
        }
#endif
        usleep(20000);
    }

    thread_terminate(thread);
    mach_port_deallocate(mach_task_self(), thread);
    mach_port_deallocate(mach_task_self(), task);

    if (!ready) {
        fprintf(stderr, "injected loader thread in Dock did not reach sentinel state\n");
        return 1;
    }
    return 0;
}
