#pragma once

#include <stdint.h>

#define MINFWM_SA_VERSION "1.1.0"
#define MINFWM_SA_BUNDLE_ID "com.minfwm.sa"
#define MINFWM_SA_BUNDLE_PATH "/Library/ScriptingAdditions/minfwm.osax"
#define MINFWM_SA_LOADER_REL_PATH "Contents/MacOS/loader"
#define MINFWM_SA_PAYLOAD_REL_PATH "Contents/Resources/payload.bundle/Contents/MacOS/payload"
#define MINFWM_SA_SOCKET_FMT "/tmp/minfwm-sa_%s.socket"
#define MINFWM_SA_SOCKET_BUFF_LEN 0x1000

// Capability flags advertised in the 4-byte handshake attribute mask.
#define MINFWM_SA_CAP_WINDOW_FOCUS   0x0020u
#define MINFWM_SA_CAP_TRANSFORM      0x0080u
#define MINFWM_SA_CAP_LIFECYCLE_V2   0x0100u
#define MINFWM_SA_CAP_OVERVIEW       0x0200u
#define MINFWM_SA_CAP_NATIVE_HANDOFF 0x0400u
#define MINFWM_SA_CAP_PINNED_LEVELS  0x0800u
#define MINFWM_SA_CAP_BATCH          0x1000u
#define MINFWM_SA_CAP_ALL            0x1FA0u

// Wire opcodes (2-byte LE length prefix + 1-byte opcode + LE payload).
#define MINFWM_SA_OP_HANDSHAKE        0x01
#define MINFWM_SA_OP_WINDOW_MOVE      0x06
#define MINFWM_SA_OP_WINDOW_LAYER     0x09
#define MINFWM_SA_OP_WINDOW_FOCUS     0x0c
#define MINFWM_SA_OP_WINDOW_NORMALIZE 0x0d
#define MINFWM_SA_OP_TRANSFORM        0x14
#define MINFWM_SA_OP_RESET_TRANSFORM  0x15
#define MINFWM_SA_OP_OVERVIEW         0x16
#define MINFWM_SA_OP_NATIVE_HANDOFF   0x17
#define MINFWM_SA_OP_PINNED_LEVEL     0x18
#define MINFWM_SA_OP_TRANSFORM_BATCH  0x19

#ifdef __cplusplus
extern "C" {
#endif

struct minfwm_sa_loader_args {
    uint64_t pthread_create_from_mach_thread_addr;
    uint64_t dlopen_addr;
    uint64_t pthread_entry_addr;
    char payload_path[1024];
};

#ifdef __cplusplus
}
#endif
