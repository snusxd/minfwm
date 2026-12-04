// Derived from Yabai's osax/loader.m (MIT License, Copyright (c) 2019 Åsmund Vikane).
// Compiled as raw position-independent code (__TEXT,__text) and injected into Dock.
// Must NOT reference external symbols or string literals; all addresses come from args.
#include "common.h"
#include <stddef.h>
#include <stdint.h>

#if defined(__arm64e__)
#include <ptrauth.h>
#define SIGN_FN(ptr) ptrauth_sign_unauthenticated((void *)(uintptr_t)(ptr), ptrauth_key_function_pointer, 0)
#else
#define SIGN_FN(ptr) ((void *)(uintptr_t)(ptr))
#endif

typedef int (*pthread_create_from_mach_thread_fn)(void **thread, const void *attr, void *(*start_routine)(void *), void *arg);
typedef void *(*dlopen_fn)(const char *path, int mode);

typedef void *(*pthread_start_fn)(void *);

// Entry point MUST be the first function in __TEXT,__text (offset 0).
void loader_entry(struct minfwm_sa_loader_args *args)
{
    pthread_create_from_mach_thread_fn create_fn =
        (pthread_create_from_mach_thread_fn)SIGN_FN(args->pthread_create_from_mach_thread_addr);
    pthread_start_fn entry_fn =
        (pthread_start_fn)SIGN_FN(args->pthread_entry_addr);

    void *thread = NULL;
    create_fn(&thread, NULL, entry_fn, args);

    // Raw Mach threads have no pthread TSD (TPIDRRO_EL0 == 0), so calling
    // thread_terminate(mach_thread_self()) here crashes in mig_get_reply_port().
    // Signal completion via x0/rax and spin until the external injector terminates us.
#if defined(__aarch64__) || defined(__arm64__)
    __asm__ volatile(
        "movz x0, #0x6e66\n"
        "movk x0, #0x6d69, lsl #16\n"
        "1:\n"
        "b 1b\n"
        ::: "x0");
#elif defined(__x86_64__)
    __asm__ volatile(
        "movq $0x6d696e66, %%rax\n"
        "1:\n"
        "jmp 1b\n"
        ::: "rax");
#endif
}

void *pthread_entry(void *arg)
{
    struct minfwm_sa_loader_args *args = (struct minfwm_sa_loader_args *)arg;
    dlopen_fn open_fn = (dlopen_fn)SIGN_FN(args->dlopen_addr);
    open_fn(args->payload_path, 2 /* RTLD_NOW */);
    return NULL;
}
