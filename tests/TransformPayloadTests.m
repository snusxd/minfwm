// Exercise the actual payload parser/state machine with fake WindowServer calls.
#import <Foundation/Foundation.h>
#include <CoreGraphics/CoreGraphics.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <unistd.h>
#include <limits.h>
#include <stdio.h>
#include <string.h>

static CGAffineTransform current;
static int current_level = 0, current_sublevel = 0, transform_calls = 0, failures = 0;
static bool fail_transform = false;
static bool fail_level = false;
static CGRect native_frame = {{100, 200}, {640, 480}};
static int SLSMainConnectionID(void) { return 1; }
static CGError SLSGetWindowOwner(int cid, uint32_t wid, int *owner) { *owner = 2; return kCGErrorSuccess; }
static CGError SLSGetWindowTransform(int cid, uint32_t wid, CGAffineTransform *transform) {
    *transform = current; return kCGErrorSuccess;
}
static CGError SLSGetWindowBounds(int cid, uint32_t wid, CGRect *frame) { *frame = native_frame; return kCGErrorSuccess; }
static CGError SLSSetWindowTransform(int cid, uint32_t wid, CGAffineTransform transform) {
    ++transform_calls;
    if (fail_transform) return kCGErrorFailure;
    current = transform; return kCGErrorSuccess;
}
static CGError SLSSetWindowSubLevel(int cid, uint32_t wid, int level) {
    if (fail_level) return kCGErrorFailure;
    current_sublevel = level; return kCGErrorSuccess;
}
static CGError SLSGetWindowSubLevel(int cid, uint32_t wid, int *level) {
    *level = current_sublevel; return kCGErrorSuccess;
}
static CGError SLSSetWindowLevel(int cid, uint32_t wid, int level) {
    if (fail_level) return kCGErrorFailure;
    current_level = level; return kCGErrorSuccess;
}
static CGError SLSGetWindowLevel(int cid, uint32_t wid, int *level) {
    *level = current_level; return kCGErrorSuccess;
}
static bool updates_disabled = false, fail_disable = false, fail_move = false;
static int disable_calls = 0, enable_calls = 0;
static bool fail_first_enable = false;
static bool native_move_blocked = true;
static CGError SLSDisableUpdate(int cid) {
    ++disable_calls;
    if (fail_disable) return kCGErrorFailure;
    updates_disabled = true;
    return kCGErrorSuccess;
}
static CGError SLSReenableUpdate(int cid) {
    ++enable_calls;
    if (fail_first_enable) { fail_first_enable = false; return kCGErrorFailure; }
    updates_disabled = false;
    return kCGErrorSuccess;
}
static OSStatus SLSMoveWindowWithGroup(int cid, uint32_t wid, CGPoint* point) {
    native_move_blocked = native_move_blocked && updates_disabled;
    if (fail_move) return kCGErrorFailure;
    native_frame.origin = *point;
    return kCGErrorSuccess;
}
// On macOS 27 the symbol is a bare ret and does not define a return value.
static CGError SLSReassociateWindowsSpacesByGeometry(int cid, CFArrayRef windows) { return 1457819; }
static CFArrayRef fakeWindowInfo(CGWindowListOption options, CGWindowID wid) {
    CFNumberRef level = CFNumberCreate(NULL, kCFNumberIntType, &current_level);
    const void *keys[] = {kCGWindowLayer}, *values[] = {level};
    CFDictionaryRef info = CFDictionaryCreate(NULL, keys, values, 1,
        &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    const void *items[] = {info};
    CFArrayRef array = CFArrayCreate(NULL, items, 1, &kCFTypeArrayCallBacks);
    CFRelease(level); CFRelease(info);
    return array;
}
#define CGWindowListCopyWindowInfo fakeWindowInfo
#define MINFWM_SA_TESTS_MOCK_SKYLIGHT
#include "../src/sa/minfwm_transform.m"
#undef MINFWM_SA_TESTS_MOCK_SKYLIGHT
#undef CGWindowListCopyWindowInfo

static void expect(bool value, const char *message) {
    if (!value) { fprintf(stderr, "FAIL: %s\n", message); ++failures; }
}
static int scaledRequest(uint8_t op, uint32_t owner, int x, int y, int length, uint32_t scale) {
    int pair[2];
    if (socketpair(AF_UNIX, SOCK_STREAM, 0, pair) != 0) return -1;
    char message[21] = {op}; uint32_t wid = 42;
    memcpy(message + 1, &wid, 4); memcpy(message + 5, &owner, 4);
    memcpy(message + 9, &x, 4); memcpy(message + 13, &y, 4);
    memcpy(message + 17, &scale, 4);
    bool handled = minfwm_handle_transform(pair[0], message, length);
    uint8_t ack = 2;
    if (handled && read(pair[1], &ack, 1) != 1) ack = 2;
    close(pair[0]); close(pair[1]);
    return handled ? ack : -1;
}
static int batchRequest(uint32_t owner, uint16_t count, const uint32_t *wids,
                        const int32_t *xs, const int32_t *ys, const uint32_t *scales, int override_len) {
    int pair[2];
    if (socketpair(AF_UNIX, SOCK_STREAM, 0, pair) != 0) return -1;
    char message[512] = {0x19};
    memcpy(message + 1, &owner, 4);
    memcpy(message + 5, &count, 2);
    for (uint16_t i = 0; i < count; ++i) {
        char *rec = message + 7 + (size_t)i * 16;
        memcpy(rec, &wids[i], 4);
        memcpy(rec + 4, &xs[i], 4);
        memcpy(rec + 8, &ys[i], 4);
        memcpy(rec + 12, &scales[i], 4);
    }
    int length = override_len >= 0 ? override_len : (7 + (int)count * 16);
    bool handled = minfwm_handle_transform(pair[0], message, length);
    uint8_t ack = 2;
    if (handled && read(pair[1], &ack, 1) != 1) ack = 2;
    close(pair[0]); close(pair[1]);
    return handled ? ack : -1;
}
static int request(uint8_t op, uint32_t owner, int x, int y, int length) {
    return scaledRequest(op, owner, x, y, length, 1000);
}
int main(void) {
    @autoreleasepool {
        current = CGAffineTransformMakeTranslation(-100, -200);
        uint32_t owner = (uint32_t)getpid();
        expect(request(0x14, owner, 100, -120, 16) == 1 && transform_calls == 0, "truncated command does not mutate state");
        expect(request(0x14, owner + 1, 100, -120, 17) == 1, "owner must match socket peer PID");
        expect(request(0x14, owner, 100, -16001, 17) == 1, "unsupported native coordinates are rejected");
        expect(request(0x14, owner, 100, -120, 17) == 0 && current.ty == 120, "translation applies without toggling");
        current_sublevel = 101;
        expect(request(0x14, owner, -300, -200, 17) == 0 && current.tx == 300 && current.ty == 200, "second target is absolute");
        expect(request(0x15, owner, 0, 0, 9) == 0 && current.tx == -100 && current.ty == -200 && current_sublevel == 0,
               "reset restores the native baseline and captured level");
        int count = transform_calls;
        expect(request(0x15, owner, 0, 0, 9) == 0 && transform_calls == count, "reset is idempotent");
        expect(request(0x14, owner, 100, -120, 17) == 0, "watchdog fixture applies");
        minfwm_transforms[0].start_sec++; // Model PID reuse/death without touching a real window.
        minfwm_reap_transforms();
        expect(current.ty == -200 && !minfwm_transforms[0].wid, "watchdog restores stale owner identity");
        current = CGAffineTransformMakeScale(2, 2);
        expect(request(0x14, owner, 100, -120, 17) == 1, "preexisting scaled window is not taken over");
        current = CGAffineTransformMakeTranslation(-50, -75);
        count = transform_calls;
        expect(request(0x14, owner, 100, -120, 17) == 1 && transform_calls == count && !minfwm_transforms[0].wid,
               "preexisting foreign translation is not taken over or changed");
        current = CGAffineTransformMakeTranslation(-100, -200);
        fail_transform = true;
        expect(request(0x14, owner, 100, -120, 17) == 1, "WindowServer failure is explicitly acknowledged");
        expect(minfwm_transforms[0].wid == 42, "failed operations retain a recovery snapshot");
        fail_transform = false;
        expect(request(0x15, owner, 0, 0, 9) == 0, "failed operation can subsequently be cleaned up");
        expect(request(0x14, owner, 100, -120, 17) == 0, "native-drag fixture applies");
        native_frame.origin = CGPointMake(418, 364);
        expect(request(0x15, owner, 0, 0, 9) == 0 && current.tx == -418 && current.ty == -364,
               "reset normalizes the current native frame after a user drag, not the stale snapshot");
        expect(request(0x14, owner, 100, -120, 17) == 0, "partial recovery fixture applies");
        fail_level = true;
        expect(request(0x15, owner, 0, 0, 9) == 1, "failed layer restore retains cleanup state");
        int recovered_calls = transform_calls;
        native_frame.origin = CGPointMake(500, 500);
        current = CGAffineTransformMakeTranslation(-500, -500); // Native drag after transform cleanup.
        expect(request(0x15, owner, 0, 0, 9) == 1 && transform_calls == recovered_calls && current.tx == -500,
               "layer retries must never replay an already-restored transform during native dragging");
        fail_level = false;
        expect(request(0x15, owner, 0, 0, 9) == 0, "layer-only retry completes cleanup");
        count = transform_calls;
        expect(scaledRequest(0x16, owner, 400, -100, 20, 500) == 1 && transform_calls == count,
               "truncated overview is rejected without mutation");
        expect(scaledRequest(0x16, owner, 400, -100, 21, 199) == 1 &&
               scaledRequest(0x16, owner, 400, -100, 21, 1001) == 1 && transform_calls == count,
               "overview scale is bounded before a recovery entry is acquired");
        expect(scaledRequest(0x16, owner + 1, 400, -100, 21, 500) == 1, "overview checks peer ownership");
        expect(scaledRequest(0x16, owner, 400, -100, 21, 500) == 0 &&
               current.a == 2 && current.d == 2 && current.tx == -800 && current.ty == 200,
               "overview uses inverse WindowServer scale and translation");
        native_frame.origin = CGPointMake(700, 600);
        expect(request(0x15, owner, 0, 0, 9) == 0 && current.a == 1 && current.d == 1 && current.tx == -700 && current.ty == -600,
               "overview cleanup restores unit scale at the current native frame");
        expect(scaledRequest(0x16, owner, 400, -100, 21, 500) == 0, "atomic handoff fixture applies");
        current_sublevel = 101;
        expect(request(0x17, owner, 450, 250, 16) == 1 && disable_calls == 0, "truncated handoff never blocks display updates");
        expect(request(0x17, owner + 1, 450, 250, 17) == 1 && disable_calls == 0, "handoff checks peer ownership before blocking updates");
        expect(request(0x17, owner, 450, 250, 17) == 0 && current.a == 1 && current.tx == -450 && current.ty == -250,
               "atomic handoff moves the native frame and normalizes presentation");
        expect(native_move_blocked && disable_calls == 1 && enable_calls == 1 && !updates_disabled && current_sublevel == 101,
               "handoff holds presentation updates through geometry changes and preserves the layer");
        expect(minfwm_transforms[0].wid == 42 && minfwm_transforms[0].transform_restored,
               "native handoff retains layer ownership without an active transform");
        expect(request(0x15, owner, 0, 0, 9) == 0 && current_sublevel == 0, "final cleanup releases preserved native layer ownership");
        expect(request(0x17, owner, 450, 250, 17) == 1, "native handoff never takes over an unowned window");
        expect(scaledRequest(0x16, owner, 400, -100, 21, 500) == 0, "failed handoff fixture applies");
        fail_move = true;
        expect(request(0x17, owner, 500, 300, 17) == 1 && !updates_disabled && enable_calls == 2,
               "failed native move always reenables display updates");
        fail_move = false;
        fail_disable = true;
        expect(request(0x17, owner, 500, 300, 17) == 1 && !updates_disabled && enable_calls == 2,
               "failed update suspension never moves the native frame");
        fail_disable = false;
        fail_transform = true;
        expect(request(0x17, owner, 500, 300, 17) == 1 && !updates_disabled && enable_calls == 3,
               "failed presentation normalization always reenables updates and retains recovery state");
        fail_transform = false;
        expect(request(0x15, owner, 0, 0, 9) == 0, "failed handoff remains recoverable");
        expect(scaledRequest(0x16, owner, 400, -100, 21, 500) == 0, "reenable retry fixture applies");
        fail_first_enable = true;
        expect(request(0x17, owner, 500, 300, 17) == 1 && !updates_disabled && enable_calls == 5,
               "reenable failure is reported and retried without leaving presentation suspended");
        expect(request(0x15, owner, 0, 0, 9) == 0, "reenable retry retains cleanup ownership");
        expect(scaledRequest(0x16, owner, 400, -100, 21, 250) == 0, "scaled crash fixture applies");
        minfwm_transforms[0].start_sec++;
        // Reap interval is monotonic; force the earlier test's owner check through the entry helper.
        expect(minfwm_restore_entry(&minfwm_transforms[0], false) && current.a == 1 && !minfwm_transforms[0].wid,
               "scaled owner recovery uses the same idempotent cleanup");

        // Batch transform tests (0x19)
        native_frame.origin = CGPointMake(100, 200);
        current = CGAffineTransformMakeTranslation(-100, -200);
        {
            int pair[2];
            expect(socketpair(AF_UNIX, SOCK_STREAM, 0, pair) == 0, "socketpair for wid 43 pre-own");
            char msg[17] = {0x14};
            uint32_t w43 = 43;
            int32_t px = 50, py = 60;
            memcpy(msg + 1, &w43, 4);
            memcpy(msg + 5, &owner, 4);
            memcpy(msg + 9, &px, 4);
            memcpy(msg + 13, &py, 4);
            uint8_t ack = 2;
            expect(minfwm_handle_transform(pair[0], msg, 17) && read(pair[1], &ack, 1) == 1 && ack == 0,
                   "pre-own wid 43 for batch test");
            close(pair[0]); close(pair[1]);
        }
        current = CGAffineTransformMakeTranslation(-100, -200);
        int base_disable = disable_calls, base_enable = enable_calls, base_transforms = transform_calls;
        const uint32_t batch_wids[2] = {42, 43};
        const int32_t batch_xs[2] = {100, 400};
        const int32_t batch_ys[2] = {-120, -100};
        const uint32_t batch_scales[2] = {1000, 500};
        expect(batchRequest(owner, 2, batch_wids, batch_xs, batch_ys, batch_scales, 6) == 1 &&
               disable_calls == base_disable, "truncated batch header never suspends updates");
        expect(batchRequest(owner, 2, batch_wids, batch_xs, batch_ys, batch_scales, 7 + 16) == 1 &&
               disable_calls == base_disable, "batch length mismatch never suspends updates");
        expect(batchRequest(owner + 1, 2, batch_wids, batch_xs, batch_ys, batch_scales, -1) == 1 &&
               disable_calls == base_disable, "batch checks peer ownership before suspending updates");
        const uint32_t bad_scales[2] = {1000, 199};
        expect(batchRequest(owner, 2, batch_wids, batch_xs, batch_ys, bad_scales, -1) == 1 &&
               disable_calls == base_disable, "batch validates all scales before suspending updates");
        expect(batchRequest(owner, 2, batch_wids, batch_xs, batch_ys, batch_scales, -1) == 0 &&
               disable_calls == base_disable + 1 && enable_calls == base_enable + 1 &&
               !updates_disabled && transform_calls == base_transforms + 2 &&
               current.a == 2 && current.d == 2 && current.tx == -800 && current.ty == 200,
               "batch applies multiple window transforms under a single SLSDisableUpdate/SLSReenableUpdate bracket");

        fail_transform = true;
        expect(batchRequest(owner, 2, batch_wids, batch_xs, batch_ys, batch_scales, -1) == 1 &&
               disable_calls == base_disable + 2 && enable_calls == base_enable + 2 && !updates_disabled,
               "failed batch transform always reenables presentation updates");
        fail_transform = false;

        fail_disable = true;
        expect(batchRequest(owner, 2, batch_wids, batch_xs, batch_ys, batch_scales, -1) == 1 &&
               enable_calls == base_enable + 2 && !updates_disabled,
               "failed SLSDisableUpdate aborts batch without leaving updates disabled");
        fail_disable = false;

        expect(request(0x15, owner, 0, 0, 9) == 0, "batch cleanup resets wid 42");
        {
            int pair[2];
            expect(socketpair(AF_UNIX, SOCK_STREAM, 0, pair) == 0, "socketpair for wid 43 reset");
            char msg[9] = {0x15};
            uint32_t w43 = 43;
            memcpy(msg + 1, &w43, 4);
            memcpy(msg + 5, &owner, 4);
            uint8_t ack = 2;
            expect(minfwm_handle_transform(pair[0], msg, 9) && read(pair[1], &ack, 1) == 1 && ack == 0,
                   "batch cleanup resets wid 43");
            close(pair[0]); close(pair[1]);
        }
        expect(minfwm_transform_hwm == 0, "high-water mark compacts to zero after all entries are cleared");

        // Sublevel restoration must restore original sublevel (0), not window level (101).
        current = CGAffineTransformMakeTranslation(-100, -200);
        current_level = 101;
        current_sublevel = 0;
        expect(request(0x14, owner, 100, 120, 17) == 0, "transform succeeds when window level is elevated");
        current_sublevel = 10;
        expect(request(0x15, owner, 0, 0, 9) == 0 && current_sublevel == 0 && current_level == 101,
               "reset restores original sublevel without copying elevated window level into sublevel");

        // Sub-pixel identity transform tolerance (<= 0.5 tx/ty, <= 0.001 a/b/c/d) accepts transform creation,
        // while larger offset (> 0.5) is still rejected.
        current = CGAffineTransformMake(1.0005, 0.0004, -0.0004, 0.9995, -native_frame.origin.x + 0.25, -native_frame.origin.y - 0.25);
        expect(request(0x14, owner, 100, -120, 17) == 0,
               "sub-pixel identity transform within tolerance allows transform creation");
        expect(request(0x15, owner, 0, 0, 9) == 0, "cleanup sub-pixel transform entry");
        current = CGAffineTransformMakeTranslation(-native_frame.origin.x + 2.0, -native_frame.origin.y);
        expect(request(0x14, owner, 100, -120, 17) == 1,
               "transform outside identity tolerance is still rejected");

    }
    return failures ? 1 : 0;
}
