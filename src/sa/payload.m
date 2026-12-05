// Derived from Yabai's osax/payload.m (MIT License, Copyright (c) 2019 Åsmund Vikane).
// Injected into Dock to provide WindowServer presentation transforms, pinned levels,
// and focus control for minfwm without Dock binary pattern scanning.

#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>
#include <ApplicationServices/ApplicationServices.h>
#include <dlfcn.h>
#include <errno.h>
#include <poll.h>
#include <pthread.h>
#include <pwd.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <unistd.h>

#include "common.h"

static int (*p_SLSMainConnectionID)(void) = NULL;
static CGError (*p_SLSGetConnectionPSN)(int cid, ProcessSerialNumber *psn) = NULL;
static CGError (*p_SLSGetWindowOwner)(int cid, uint32_t wid, int *owner) = NULL;
static CGError (*p_SLSGetWindowBounds)(int cid, uint32_t wid, CGRect *frame) = NULL;
static CGError (*p_SLSGetWindowTransform)(int cid, uint32_t wid, CGAffineTransform *transform) = NULL;
static CGError (*p_SLSSetWindowTransform)(int cid, uint32_t wid, CGAffineTransform transform) = NULL;
static CGError (*p_SLSSetWindowLevel)(int cid, uint32_t wid, int level) = NULL;
static CGError (*p_SLSGetWindowLevel)(int cid, uint32_t wid, int *level) = NULL;
static CGError (*p_SLSSetWindowSubLevel)(int cid, uint32_t wid, int level) = NULL;
static CGError (*p_SLSGetWindowSubLevel)(int cid, uint32_t wid, int *level) = NULL;
static OSStatus (*p_SLSMoveWindowWithGroup)(int cid, uint32_t wid, CGPoint *point) = NULL;
static CGError (*p_SLSDisableUpdate)(int cid) = NULL;
static CGError (*p_SLSReenableUpdate)(int cid) = NULL;
static CGError (*p_SLSReassociateWindowsSpacesByGeometry)(int cid, CFArrayRef windows) = NULL;
static CGError (*p_SLPSSetFrontProcessWithOptions)(ProcessSerialNumber *psn, uint32_t wid, uint32_t mode) = NULL;
static CGError (*p_SLPSPostEventRecordTo)(ProcessSerialNumber *psn, uint8_t *bytes) = NULL;

static int SLSMainConnectionID(void) { return p_SLSMainConnectionID ? p_SLSMainConnectionID() : 0; }
static CGError SLSGetWindowOwner(int cid, uint32_t wid, int *owner) {
    return p_SLSGetWindowOwner ? p_SLSGetWindowOwner(cid, wid, owner) : kCGErrorFailure;
}
static CGError SLSGetWindowBounds(int cid, uint32_t wid, CGRect *frame) {
    return p_SLSGetWindowBounds ? p_SLSGetWindowBounds(cid, wid, frame) : kCGErrorFailure;
}
static CGError SLSGetWindowTransform(int cid, uint32_t wid, CGAffineTransform *transform) {
    return p_SLSGetWindowTransform ? p_SLSGetWindowTransform(cid, wid, transform) : kCGErrorFailure;
}
static CGError SLSSetWindowTransform(int cid, uint32_t wid, CGAffineTransform transform) {
    return p_SLSSetWindowTransform ? p_SLSSetWindowTransform(cid, wid, transform) : kCGErrorFailure;
}
static CGError SLSSetWindowLevel(int cid, uint32_t wid, int level) {
    return p_SLSSetWindowLevel ? p_SLSSetWindowLevel(cid, wid, level) : kCGErrorFailure;
}
static CGError SLSGetWindowLevel(int cid, uint32_t wid, int *level) {
    return p_SLSGetWindowLevel ? p_SLSGetWindowLevel(cid, wid, level) : kCGErrorFailure;
}
static CGError SLSSetWindowSubLevel(int cid, uint32_t wid, int level) {
    return p_SLSSetWindowSubLevel ? p_SLSSetWindowSubLevel(cid, wid, level) : kCGErrorFailure;
}
static CGError SLSGetWindowSubLevel(int cid, uint32_t wid, int *level) {
    return p_SLSGetWindowSubLevel ? p_SLSGetWindowSubLevel(cid, wid, level) : kCGErrorFailure;
}
static OSStatus SLSMoveWindowWithGroup(int cid, uint32_t wid, CGPoint *point) {
    return p_SLSMoveWindowWithGroup ? p_SLSMoveWindowWithGroup(cid, wid, point) : kCGErrorFailure;
}
static CGError SLSDisableUpdate(int cid) {
    return p_SLSDisableUpdate ? p_SLSDisableUpdate(cid) : kCGErrorFailure;
}
static CGError SLSReenableUpdate(int cid) {
    return p_SLSReenableUpdate ? p_SLSReenableUpdate(cid) : kCGErrorFailure;
}
static CGError SLSReassociateWindowsSpacesByGeometry(int cid, CFArrayRef windows) {
    return p_SLSReassociateWindowsSpacesByGeometry ? p_SLSReassociateWindowsSpacesByGeometry(cid, windows) : kCGErrorSuccess;
}

#define MINFWM_SA_TESTS_MOCK_SKYLIGHT
#include "minfwm_transform.m"
#undef MINFWM_SA_TESTS_MOCK_SKYLIGHT

static int daemon_sockfd = -1;
static pthread_t daemon_thread;

static bool resolve_skylight(void)
{
    void *sky = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY);
    if (!sky) return false;

    p_SLSMainConnectionID = dlsym(sky, "SLSMainConnectionID");
    p_SLSGetConnectionPSN = dlsym(sky, "SLSGetConnectionPSN");
    p_SLSGetWindowOwner = dlsym(sky, "SLSGetWindowOwner");
    p_SLSGetWindowBounds = dlsym(sky, "SLSGetWindowBounds");
    p_SLSGetWindowTransform = dlsym(sky, "SLSGetWindowTransform");
    p_SLSSetWindowTransform = dlsym(sky, "SLSSetWindowTransform");
    p_SLSSetWindowLevel = dlsym(sky, "SLSSetWindowLevel");
    p_SLSGetWindowLevel = dlsym(sky, "SLSGetWindowLevel");
    p_SLSSetWindowSubLevel = dlsym(sky, "SLSSetWindowSubLevel");
    p_SLSGetWindowSubLevel = dlsym(sky, "SLSGetWindowSubLevel");
    p_SLSMoveWindowWithGroup = dlsym(sky, "SLSMoveWindowWithGroup");
    p_SLSDisableUpdate = dlsym(sky, "SLSDisableUpdate");
    p_SLSReenableUpdate = dlsym(sky, "SLSReenableUpdate");
    p_SLSReassociateWindowsSpacesByGeometry = dlsym(sky, "SLSReassociateWindowsSpacesByGeometry");
    p_SLPSSetFrontProcessWithOptions = dlsym(sky, "_SLPSSetFrontProcessWithOptions");
    p_SLPSPostEventRecordTo = dlsym(sky, "SLPSPostEventRecordTo");

    return p_SLSMainConnectionID && p_SLSGetConnectionPSN && p_SLSGetWindowOwner &&
           p_SLSGetWindowBounds && p_SLSGetWindowTransform && p_SLSSetWindowTransform &&
           p_SLSSetWindowLevel && p_SLSGetWindowLevel && p_SLSSetWindowSubLevel &&
           p_SLSMoveWindowWithGroup && p_SLSDisableUpdate && p_SLSReenableUpdate &&
           p_SLPSSetFrontProcessWithOptions && p_SLPSPostEventRecordTo;
}

static bool send_all_bytes(int sockfd, const void *data, size_t size)
{
    const uint8_t *bytes = (const uint8_t *)data;
    size_t offset = 0;
    while (offset < size) {
        ssize_t sent = send(sockfd, bytes + offset, size - offset, MSG_NOSIGNAL);
        if (sent > 0) {
            offset += (size_t)sent;
            continue;
        }
        if (sent < 0 && errno == EINTR) continue;
        return false;
    }
    return true;
}

static void do_handshake(int sockfd)
{
    uint32_t attrib = MINFWM_SA_CAP_ALL;
    char buffer[64];
    size_t version_len = strlen(MINFWM_SA_VERSION) + 1;
    if (version_len + sizeof(attrib) > sizeof(buffer)) return;
    memcpy(buffer, MINFWM_SA_VERSION, version_len);
    memcpy(buffer + version_len, &attrib, sizeof(attrib));
    (void)send_all_bytes(sockfd, buffer, version_len + sizeof(attrib));
}

static void handle_message(int sockfd, const char *message, int length)
{
    if (length < 1) return;
    uint8_t op = (uint8_t)message[0];
    uint8_t ack = 1;

    switch (op) {
        case MINFWM_SA_OP_HANDSHAKE: {
            do_handshake(sockfd);
            return;
        }
        case MINFWM_SA_OP_WINDOW_MOVE: {
            if (length != 13) break;
            uint32_t wid = 0;
            int32_t x = 0, y = 0;
            memcpy(&wid, message + 1, 4);
            memcpy(&x, message + 5, 4);
            memcpy(&y, message + 9, 4);
            CGPoint pt = CGPointMake(x, y);
            ack = SLSMoveWindowWithGroup(SLSMainConnectionID(), wid, &pt) == kCGErrorSuccess ? 0 : 1;
            break;
        }
        case MINFWM_SA_OP_WINDOW_LAYER: {
            if (length != 9) break;
            uint32_t wid = 0;
            int32_t layer = 0;
            memcpy(&wid, message + 1, 4);
            memcpy(&layer, message + 5, 4);
            ack = SLSSetWindowSubLevel(SLSMainConnectionID(), wid, layer) == kCGErrorSuccess ? 0 : 1;
            break;
        }
        case MINFWM_SA_OP_WINDOW_FOCUS: {
            if (length != 5) break;
            uint32_t wid = 0;
            memcpy(&wid, message + 1, 4);
            int cid = SLSMainConnectionID();
            int window_connection = 0;
            ProcessSerialNumber window_psn = {0, kNoProcess};
            if (wid != 0 &&
                SLSGetWindowOwner(cid, wid, &window_connection) == kCGErrorSuccess &&
                p_SLSGetConnectionPSN(window_connection, &window_psn) == kCGErrorSuccess &&
                p_SLPSSetFrontProcessWithOptions(&window_psn, wid, 0x200 /* kCPSUserGenerated */) == kCGErrorSuccess) {
                uint8_t key_event[0xf8] = {0};
                key_event[0x04] = 0xf8;
                key_event[0x3a] = 0x10;
                memcpy(key_event + 0x3c, &wid, sizeof(uint32_t));
                memset(key_event + 0x20, 0xff, 0x10);

                key_event[0x08] = 0x01;
                CGError e1 = p_SLPSPostEventRecordTo(&window_psn, key_event);
                key_event[0x08] = 0x02;
                CGError e2 = p_SLPSPostEventRecordTo(&window_psn, key_event);
                ack = (e1 == kCGErrorSuccess && e2 == kCGErrorSuccess) ? 0 : 1;
            }
            break;
        }
        case MINFWM_SA_OP_WINDOW_NORMALIZE: {
            if (length < 5) break;
            uint32_t wid = 0;
            memcpy(&wid, message + 1, 4);
            int cid = SLSMainConnectionID();
            CGRect native_frame;
            if (wid != 0 &&
                SLSGetWindowBounds(cid, wid, &native_frame) == kCGErrorSuccess &&
                isfinite(native_frame.origin.x) && isfinite(native_frame.origin.y) &&
                SLSSetWindowTransform(cid, wid,
                    CGAffineTransformMakeTranslation(-native_frame.origin.x, -native_frame.origin.y)) == kCGErrorSuccess) {
                ack = 0;
            }
            break;
        }
        default:
            break;
    }

    (void)send(sockfd, &ack, 1, MSG_NOSIGNAL);
}

static int read_message(int sockfd, char *message)
{
    uint16_t bytes_to_read = 0;
    size_t header_read = 0;
    while (header_read < sizeof(bytes_to_read)) {
        ssize_t n = recv(sockfd, ((uint8_t *)&bytes_to_read) + header_read,
                         sizeof(bytes_to_read) - header_read, 0);
        if (n > 0) {
            header_read += (size_t)n;
            continue;
        }
        if (n < 0 && errno == EINTR) continue;
        return 0;
    }

    if (bytes_to_read == 0 || bytes_to_read > MINFWM_SA_SOCKET_BUFF_LEN) {
        return 0;
    }

    int bytes_read = 0;
    while (bytes_read < (int)bytes_to_read) {
        ssize_t n = recv(sockfd, message + bytes_read, (size_t)((int)bytes_to_read - bytes_read), 0);
        if (n > 0) {
            bytes_read += (int)n;
            continue;
        }
        if (n < 0 && errno == EINTR) continue;
        return 0;
    }
    return bytes_read;
}

#define MAX_SA_CLIENTS 8

static void *handle_connection(void *unused)
{
    (void)unused;
    struct {
        int fd;
        pid_t peer;
    } clients[MAX_SA_CLIENTS];
    nfds_t client_count = 0;
    char message[MINFWM_SA_SOCKET_BUFF_LEN];

    for (;;) {
        minfwm_reap_transforms();

        struct pollfd pfds[1 + MAX_SA_CLIENTS];
        pfds[0].fd = daemon_sockfd;
        pfds[0].events = POLLIN;
        pfds[0].revents = 0;
        for (nfds_t i = 0; i < client_count; ++i) {
            pfds[1 + i].fd = clients[i].fd;
            pfds[1 + i].events = POLLIN;
            pfds[1 + i].revents = 0;
        }

        int ready = poll(pfds, 1 + client_count, 250);
        if (ready <= 0) continue;

        for (nfds_t i = 0; i < client_count; ) {
            short revents = pfds[1 + i].revents;
            if ((revents & (POLLIN | POLLHUP | POLLERR | POLLNVAL)) == 0) {
                ++i;
                continue;
            }

            bool keep_open = false;
            if ((revents & POLLIN) != 0 && (revents & (POLLERR | POLLNVAL)) == 0) {
                int length = read_message(clients[i].fd, message);
                if (length > 0) {
                    if (!minfwm_handle_transform_with_peer(clients[i].fd, clients[i].peer, message, length)) {
                        handle_message(clients[i].fd, message, length);
                    }
                    keep_open = true;
                }
            }

            if (keep_open) {
                ++i;
                continue;
            }

            shutdown(clients[i].fd, SHUT_RDWR);
            close(clients[i].fd);
            if (i + 1 < client_count) {
                clients[i] = clients[client_count - 1];
                pfds[1 + i] = pfds[client_count];
            }
            --client_count;
        }

        if ((pfds[0].revents & POLLIN) != 0) {
            int sockfd = accept(daemon_sockfd, NULL, 0);
            if (sockfd == -1) continue;

            if (client_count >= MAX_SA_CLIENTS) {
                close(sockfd);
                continue;
            }

            struct timeval timeout = {0, 250000};
            setsockopt(sockfd, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof(timeout));
            setsockopt(sockfd, SOL_SOCKET, SO_SNDTIMEO, &timeout, sizeof(timeout));

            pid_t peer = 0;
            socklen_t peer_size = sizeof(peer);
            if (getsockopt(sockfd, SOL_LOCAL, LOCAL_PEERPID, &peer, &peer_size) != 0 || peer <= 0) {
                close(sockfd);
                continue;
            }

            clients[client_count].fd = sockfd;
            clients[client_count].peer = peer;
            ++client_count;
        }
    }
    return NULL;
}

static bool start_socket_server(void)
{
    const char *user = getenv("USER");
    if (!user || !*user) {
        struct passwd *pw = getpwuid(getuid());
        if (pw) user = pw->pw_name;
    }
    if (!user || !*user) return false;

    struct sockaddr_un socket_address = {0};
    socket_address.sun_family = AF_UNIX;
    int written = snprintf(socket_address.sun_path, sizeof(socket_address.sun_path),
                           MINFWM_SA_SOCKET_FMT, user);
    if (written <= 0 || (size_t)written >= sizeof(socket_address.sun_path)) return false;

    unlink(socket_address.sun_path);
    daemon_sockfd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (daemon_sockfd == -1) return false;

    mode_t old_mask = umask(0077);
    int bound = bind(daemon_sockfd, (struct sockaddr *)&socket_address, sizeof(socket_address));
    umask(old_mask);
    if (bound != 0) {
        close(daemon_sockfd);
        daemon_sockfd = -1;
        return false;
    }
    chmod(socket_address.sun_path, S_IRUSR | S_IWUSR);

    if (listen(daemon_sockfd, 16) != 0) {
        close(daemon_sockfd);
        daemon_sockfd = -1;
        return false;
    }

    pthread_attr_t attr;
    pthread_attr_init(&attr);
    pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED);
    int err = pthread_create(&daemon_thread, &attr, handle_connection, NULL);
    pthread_attr_destroy(&attr);
    if (err != 0) {
        close(daemon_sockfd);
        daemon_sockfd = -1;
        return false;
    }

    return true;
}

__attribute__((constructor))
static void load_payload(void)
{
    if (!resolve_skylight()) {
        NSLog(@"minfwm-sa: failed to resolve SkyLight symbols");
        return;
    }
    if (!start_socket_server()) {
        NSLog(@"minfwm-sa: failed to start scripting addition socket server");
        return;
    }
    NSLog(@"minfwm-sa: loaded payload v%s", MINFWM_SA_VERSION);
}
