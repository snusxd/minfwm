// Derived from minfwm's Yabai SA integration (Yabai is MIT licensed,
// Copyright (c) 2019 Åsmund Vikane; see src/sa/LICENSE.txt).
// Included by src/sa/payload.m and tests/TransformPayloadTests.m.
// All state belongs to the SA socket thread.
#include <libproc.h>
#include <signal.h>
#include <time.h>
#include <sys/proc_info.h>
#include <math.h>
#include <limits.h>
#include <stdio.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/un.h>

#ifndef MINFWM_SA_TESTS_MOCK_SKYLIGHT
extern CGError SLSDisableUpdate(int cid);
extern CGError SLSReenableUpdate(int cid);
extern CGError SLSSetWindowLevel(int cid, uint32_t wid, int level);
extern CGError SLSGetWindowLevel(int cid, uint32_t wid, int *level);
extern CGError SLSGetWindowSubLevel(int cid, uint32_t wid, int *level);
#endif

struct minfwm_transform_entry {
    uint32_t wid;
    pid_t owner;
    uint64_t start_sec, start_usec;
    bool transform_restored;
    bool has_transform;
    bool pinned;
    int original_level;
    int original_window_level;
};
static struct minfwm_transform_entry minfwm_transforms[4096];
static size_t minfwm_transform_hwm = 0;

static void minfwm_compact_hwm(void)
{
    while (minfwm_transform_hwm > 0 && minfwm_transforms[minfwm_transform_hwm - 1].wid == 0) {
        --minfwm_transform_hwm;
    }
}

static void minfwm_commit_entry(struct minfwm_transform_entry *entry)
{
    size_t idx = (size_t)(entry - minfwm_transforms);
    if (idx + 1 > minfwm_transform_hwm) {
        minfwm_transform_hwm = idx + 1;
    }
}

static void minfwm_clear_entry(struct minfwm_transform_entry *entry)
{
    entry->wid = 0;
    minfwm_compact_hwm();
}

static void minfwm_find_or_free_entry(uint32_t wid,
                                       struct minfwm_transform_entry **entry_out,
                                       struct minfwm_transform_entry **free_out)
{
    struct minfwm_transform_entry *entry = NULL;
    struct minfwm_transform_entry *free_entry = NULL;
    for (size_t i = 0; i < minfwm_transform_hwm; ++i) {
        if (minfwm_transforms[i].wid == wid) entry = &minfwm_transforms[i];
        if (!minfwm_transforms[i].wid && !free_entry) free_entry = &minfwm_transforms[i];
    }
    if (!free_entry && minfwm_transform_hwm < 4096) {
        free_entry = &minfwm_transforms[minfwm_transform_hwm];
    }
    *entry_out = entry;
    *free_out = free_entry;
}

static bool minfwm_process_identity(pid_t pid, uint64_t *sec, uint64_t *usec)
{
    struct proc_bsdinfo info = {0};
    if (proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, sizeof(info)) != sizeof(info)) return false;
    *sec = info.pbi_start_tvsec;
    *usec = info.pbi_start_tvusec;
    return true;
}

static bool minfwm_get_window_level(uint32_t wid, int *level)
{
    return SLSGetWindowLevel(SLSMainConnectionID(), wid, level) == kCGErrorSuccess;
}

static bool minfwm_get_window_sublevel(uint32_t wid, int *level)
{
    return SLSGetWindowSubLevel(SLSMainConnectionID(), wid, level) == kCGErrorSuccess;
}

static bool minfwm_restore_entry(struct minfwm_transform_entry *entry, bool process_exit)
{
    int cid = SLSMainConnectionID(), window_owner = 0;
    if (SLSGetWindowOwner(cid, entry->wid, &window_owner) != kCGErrorSuccess) {
        minfwm_clear_entry(entry); // Destroyed windows need no restoration.
        return true;
    }
    if (entry->has_transform && !entry->transform_restored) {
        // A native drag/resize can change the frame while its presentation is
        // transformed. Replaying the first translation leaves a persistent
        // offset that survives daemon/Dock exit and breaks native dragging.
        CGRect native_frame;
        if (SLSGetWindowBounds(cid, entry->wid, &native_frame) != kCGErrorSuccess ||
            !isfinite(native_frame.origin.x) || !isfinite(native_frame.origin.y)) return false;
        if (SLSSetWindowTransform(cid, entry->wid,
                CGAffineTransformMakeTranslation(-native_frame.origin.x, -native_frame.origin.y)) != kCGErrorSuccess) return false;
        entry->transform_restored = true;
    }
    // Layer cleanup must not reapply a transform on every watchdog retry.
    bool restored = true;
    if (entry->has_transform) {
        restored = (SLSSetWindowSubLevel(cid, entry->wid, entry->original_level) == kCGErrorSuccess) && restored;
        if (restored) entry->has_transform = false;
    }
    if (process_exit && entry->pinned) {
        restored = (SLSSetWindowLevel(cid, entry->wid, entry->original_window_level) == kCGErrorSuccess) && restored;
        if (restored) entry->pinned = false;
    }
    if (restored && !entry->has_transform && !entry->pinned) minfwm_clear_entry(entry);
    return restored;
}

static void minfwm_reap_transforms(void)
{
    static double last_check = 0;
    struct timespec now;
    if (clock_gettime(CLOCK_MONOTONIC, &now) != 0) return;
    double time = now.tv_sec + now.tv_nsec / 1e9;
    if (time - last_check < 0.25) return;
    last_check = time;

    struct {
        pid_t pid;
        bool valid;
        uint64_t sec;
        uint64_t usec;
    } pid_cache[32];
    size_t cache_count = 0;

    size_t limit = minfwm_transform_hwm;
    for (size_t i = 0; i < limit; ++i) {
        struct minfwm_transform_entry *entry = &minfwm_transforms[i];
        if (!entry->wid) continue;

        bool valid = false;
        uint64_t sec = 0, usec = 0;
        bool cached = false;
        for (size_t c = 0; c < cache_count; ++c) {
            if (pid_cache[c].pid == entry->owner) {
                valid = pid_cache[c].valid;
                sec = pid_cache[c].sec;
                usec = pid_cache[c].usec;
                cached = true;
                break;
            }
        }
        if (!cached) {
            valid = minfwm_process_identity(entry->owner, &sec, &usec);
            if (cache_count < 32) {
                pid_cache[cache_count].pid = entry->owner;
                pid_cache[cache_count].valid = valid;
                pid_cache[cache_count].sec = sec;
                pid_cache[cache_count].usec = usec;
                ++cache_count;
            }
        }
        if (!valid || sec != entry->start_sec || usec != entry->start_usec) {
            (void)minfwm_restore_entry(entry, true); // Retry on the next watchdog pass if it fails.
        }
    }
}

static bool minfwm_transform_near_identity(CGAffineTransform actual, CGRect native_frame)
{
    return fabs(actual.a - 1.0) <= 0.001 &&
           fabs(actual.b) <= 0.001 &&
           fabs(actual.c) <= 0.001 &&
           fabs(actual.d - 1.0) <= 0.001 &&
           fabs(actual.tx + native_frame.origin.x) <= 0.5 &&
           fabs(actual.ty + native_frame.origin.y) <= 0.5;
}

static bool minfwm_apply_window_transform(int cid, uint32_t wid, pid_t peer,
                                          uint64_t sec, uint64_t usec,
                                          int32_t x, int32_t y, uint32_t scale)
{
    struct minfwm_transform_entry *entry = NULL, *free_entry = NULL;
    minfwm_find_or_free_entry(wid, &entry, &free_entry);
    if (entry && entry->owner != peer) return false;
    if (!entry) {
        if (!free_entry) return false;
        CGAffineTransform original;
        CGRect native_frame;
        if (SLSGetWindowTransform(cid, wid, &original) != kCGErrorSuccess ||
            SLSGetWindowBounds(cid, wid, &native_frame) != kCGErrorSuccess ||
            !minfwm_transform_near_identity(original, native_frame)) return false;
        int sublevel = 0;
        (void)minfwm_get_window_sublevel(wid, &sublevel);
        int window_level = 0;
        (void)minfwm_get_window_level(wid, &window_level);
        entry = free_entry;
        *entry = (struct minfwm_transform_entry){wid, peer, sec, usec, false, true, false, sublevel, window_level};
        minfwm_commit_entry(entry);
    }
    entry->has_transform = true;
    entry->transform_restored = false;
    // WindowServer expects the inverse presentation transform: native local
    // coordinates = (screen coordinates - presentation origin) / scale.
    CGFloat inverse = 1000.0 / scale;
    CGAffineTransform transform = CGAffineTransformMake(inverse, 0, 0, inverse, -x * inverse, -y * inverse);
    return SLSSetWindowTransform(cid, wid, transform) == kCGErrorSuccess;
}

static bool minfwm_handle_transform_with_peer(int sockfd, pid_t peer, const char *message, int length)
{
    if (length < 1 || ((uint8_t)message[0] != 0x14 && (uint8_t)message[0] != 0x15 &&
        (uint8_t)message[0] != 0x16 && (uint8_t)message[0] != 0x17 &&
        (uint8_t)message[0] != 0x18 && (uint8_t)message[0] != 0x19)) return false;
    uint8_t ack = 1;
    uint8_t op = (uint8_t)message[0];
    if (peer <= 0) goto respond;

    if (op == 0x19) {
        if (length < 7) goto respond;
        uint32_t owner = 0;
        uint16_t count = 0;
        memcpy(&owner, message + 1, 4);
        memcpy(&count, message + 5, 2);
        if (owner > INT_MAX || (uint32_t)peer != owner || length != 7 + (int)count * 16) goto respond;
        if (count == 0) {
            ack = 0;
            goto respond;
        }
        for (uint16_t i = 0; i < count; ++i) {
            const char *rec = message + 7 + (size_t)i * 16;
            uint32_t wid = 0, scale = 0;
            int32_t x = 0, y = 0;
            memcpy(&wid, rec, 4);
            memcpy(&x, rec + 4, 4);
            memcpy(&y, rec + 8, 4);
            memcpy(&scale, rec + 12, 4);
            if (!wid || x < -16000 || x > 16000 || y < -16000 || y > 16000 ||
                scale < 200 || scale > 1000) goto respond;
        }
        uint64_t sec = 0, usec = 0;
        if (!minfwm_process_identity(peer, &sec, &usec)) goto respond;
        int cid = SLSMainConnectionID();
        if (SLSDisableUpdate(cid) != kCGErrorSuccess) goto respond;
        bool all_ok = true;
        for (uint16_t i = 0; i < count; ++i) {
            const char *rec = message + 7 + (size_t)i * 16;
            uint32_t wid = 0, scale = 0;
            int32_t x = 0, y = 0;
            memcpy(&wid, rec, 4);
            memcpy(&x, rec + 4, 4);
            memcpy(&y, rec + 8, 4);
            memcpy(&scale, rec + 12, 4);
            if (!minfwm_apply_window_transform(cid, wid, peer, sec, usec, x, y, scale)) {
                all_ok = false;
            }
        }
        bool enabled = SLSReenableUpdate(cid) == kCGErrorSuccess;
        if (!enabled && SLSReenableUpdate(cid) != kCGErrorSuccess) {
            fprintf(stderr, "minfwm: failed to resume WindowServer presentation updates\n");
        }
        ack = (all_ok && enabled) ? 0 : 1;
        goto respond;
    }

    bool pin_command = op == 0x18;
    bool overview = op == 0x16;
    bool native = op == 0x17;
    bool apply = op != 0x15;
    if (length != (pin_command ? 10 : overview ? 21 : apply ? 17 : 9)) goto respond;
    uint32_t wid, owner;
    memcpy(&wid, message + 1, 4);
    memcpy(&owner, message + 5, 4);
    if (!wid || owner > INT_MAX || (uint32_t)peer != owner) goto respond;
    struct minfwm_transform_entry *entry = NULL, *free_entry = NULL;
    minfwm_find_or_free_entry(wid, &entry, &free_entry);
    if (entry && entry->owner != peer) goto respond;
    if (pin_command) {
        if (message[9] > 1) goto respond;
        bool pin = message[9] == 1;
        bool created_entry = false;
        int original_window_level = 0;
        if (pin && (!entry || !entry->pinned) && !minfwm_get_window_level(wid, &original_window_level)) goto respond;
        if (pin && !entry) {
            if (!free_entry) goto respond;
            uint64_t sec = 0, usec = 0;
            if (!minfwm_process_identity(peer, &sec, &usec)) goto respond;
            entry = free_entry;
            *entry = (struct minfwm_transform_entry){0};
            entry->wid = wid;
            entry->owner = peer;
            entry->start_sec = sec;
            entry->start_usec = usec;
            entry->transform_restored = true;
            entry->original_window_level = original_window_level;
            minfwm_commit_entry(entry);
            created_entry = true;
        }
        if (!entry) { ack = 0; goto respond; }
        int cid = SLSMainConnectionID();
        if (pin) {
            ack = SLSSetWindowLevel(cid, wid, CGWindowLevelForKey(kCGPopUpMenuWindowLevelKey)) == kCGErrorSuccess ? 0 : 1;
            if (!ack) {
                if (!entry->pinned) entry->original_window_level = original_window_level;
                entry->pinned = true;
            } else if (created_entry) {
                minfwm_clear_entry(entry);
            }
        } else {
            ack = !entry->pinned || SLSSetWindowLevel(cid, wid, entry->original_window_level) == kCGErrorSuccess ? 0 : 1;
            if (!ack) {
                entry->pinned = false;
                if (!entry->has_transform) minfwm_clear_entry(entry);
            }
        }
        goto respond;
    }
    if (!apply) {
        ack = !entry || minfwm_restore_entry(entry, false) ? 0 : 1;
        goto respond;
    }
    int32_t x, y;
    memcpy(&x, message + 9, 4);
    memcpy(&y, message + 13, 4);
    // WindowServer's documented native coordinate range.
    if (x < -16000 || x > 16000 || y < -16000 || y > 16000) goto respond;
    if (native) {
        // Only a window already owned by this peer can be handed back.
        if (!entry) goto respond;
        int cid = SLSMainConnectionID();
        if (SLSDisableUpdate(cid) != kCGErrorSuccess) goto respond;
        entry->transform_restored = false;
        CGPoint point = CGPointMake(x, y);
        bool moved = SLSMoveWindowWithGroup(cid, wid, &point) == kCGErrorSuccess;
        CFNumberRef number = CFNumberCreate(NULL, kCFNumberSInt32Type, &wid);
        CFArrayRef windows = number ? CFArrayCreate(NULL, (const void **)&number, 1, &kCFTypeArrayCallBacks) : NULL;
        bool associated = moved && windows;
        // macOS 27 implements this legacy hook as a bare ret: it defines no
        // status. Keep the older-OS side effect, but never interpret its return
        // register as CGError. Move/transform status and client readback decide
        // whether the native handoff succeeded.
        if (associated) (void)SLSReassociateWindowsSpacesByGeometry(cid, windows);
        if (windows) CFRelease(windows);
        if (number) CFRelease(number);
        CGRect frame;
        bool normalized = moved && SLSGetWindowBounds(cid, wid, &frame) == kCGErrorSuccess &&
            isfinite(frame.origin.x) && isfinite(frame.origin.y) &&
            SLSSetWindowTransform(cid, wid, CGAffineTransformMakeTranslation(-frame.origin.x, -frame.origin.y)) == kCGErrorSuccess;
        if (normalized) entry->transform_restored = true;
        // No failure path may leave WindowServer presentation suspended.
        bool enabled = SLSReenableUpdate(cid) == kCGErrorSuccess;
        if (!enabled && SLSReenableUpdate(cid) != kCGErrorSuccess) {
            fprintf(stderr, "minfwm: failed to resume WindowServer presentation updates\n");
        }
        // Keep the captured level until final reset/process-death cleanup.
        ack = moved && associated && normalized && enabled ? 0 : 1;
        goto respond;
    }
    uint32_t scale = 1000;
    if (overview) memcpy(&scale, message + 17, 4);
    if (scale < 200 || scale > 1000) goto respond;
    uint64_t sec = 0, usec = 0;
    if (!entry && !minfwm_process_identity(peer, &sec, &usec)) goto respond;
    ack = minfwm_apply_window_transform(SLSMainConnectionID(), wid, peer, sec, usec, x, y, scale) ? 0 : 1;
respond:
    (void)send(sockfd, &ack, 1, MSG_NOSIGNAL);
    return true;
}

static bool minfwm_handle_transform(int sockfd, const char *message, int length)
{
    if (length < 1 || ((uint8_t)message[0] != 0x14 && (uint8_t)message[0] != 0x15 &&
        (uint8_t)message[0] != 0x16 && (uint8_t)message[0] != 0x17 &&
        (uint8_t)message[0] != 0x18 && (uint8_t)message[0] != 0x19)) return false;
    pid_t peer = 0;
    socklen_t peer_size = sizeof(peer);
    if (getsockopt(sockfd, SOL_LOCAL, LOCAL_PEERPID, &peer, &peer_size) != 0) peer = 0;
    return minfwm_handle_transform_with_peer(sockfd, peer, message, length);
}
