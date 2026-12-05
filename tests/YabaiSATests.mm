#import <Foundation/Foundation.h>

#include "YabaiSA.hpp"
#include "WindowRenderer.hpp"
#include "../src/sa/common.h"

#include <atomic>
#include <cerrno>
#include <chrono>
#include <cstring>
#include <iostream>
#include <limits>
#include <poll.h>
#include <thread>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <unistd.h>
#include <vector>
#include <mutex>

namespace {

int failures = 0;

void expect(bool condition, const char* message) {
    if (!condition) {
        std::cerr << "FAIL: " << message << '\n';
        ++failures;
    }
}

void expect(const std::vector<std::uint8_t>& actual,
            std::initializer_list<std::uint8_t> expected,
            const char* message) {
    if (actual != std::vector<std::uint8_t>(expected)) {
        std::cerr << "FAIL: " << message << '\n';
        ++failures;
    }
}

bool readExact(int fd, void* buffer, size_t length) {
    auto* bytes = static_cast<std::uint8_t*>(buffer);
    size_t offset = 0;
    while (offset < length) {
        const ssize_t received = ::read(fd, bytes + offset, length - offset);
        if (received > 0) {
            offset += static_cast<size_t>(received);
            continue;
        }
        if (received < 0 && errno == EINTR) continue;
        return false;
    }
    return true;
}

bool writeAll(int fd, const void* buffer, size_t length) {
    const auto* bytes = static_cast<const std::uint8_t*>(buffer);
    size_t offset = 0;
    while (offset < length) {
        const ssize_t written = ::write(fd, bytes + offset, length - offset);
        if (written > 0) {
            offset += static_cast<size_t>(written);
            continue;
        }
        if (written < 0 && errno == EINTR) continue;
        return false;
    }
    return true;
}

class FakeSAServer final {
public:
    FakeSAServer(bool invalidAck, bool delayAck, uint32_t attributes = MINFWM_SA_CAP_WINDOW_FOCUS,
                 bool eofAck = false, std::string version = MINFWM_SA_VERSION, bool truncated = false,
                 int commands = 1, bool persistent = false, int dropAfter = 0, int failAtCommand = 0) {
        char pathTemplate[] = "/tmp/minfwm-sa-test-XXXXXX";
        const int placeholder = ::mkstemp(pathTemplate);
        if (placeholder == -1) return;
        ::close(placeholder);
        ::unlink(pathTemplate);
        m_path = pathTemplate;

        m_listenFd = ::socket(AF_UNIX, SOCK_STREAM, 0);
        if (m_listenFd == -1) return;

        sockaddr_un address{};
        address.sun_family = AF_UNIX;
        std::strncpy(address.sun_path, m_path.c_str(), sizeof(address.sun_path) - 1);
        if (::bind(m_listenFd, reinterpret_cast<sockaddr*>(&address), sizeof(address)) == -1 ||
            ::chmod(m_path.c_str(), S_IRUSR | S_IWUSR) == -1 ||
            ::listen(m_listenFd, 2) == -1) {
            ::close(m_listenFd);
            m_listenFd = -1;
            ::unlink(m_path.c_str());
            return;
        }

        m_worker = std::thread([this, invalidAck, delayAck, attributes, eofAck, version, truncated, commands, persistent, dropAfter, failAtCommand] {
            int handshakeFd = ::accept(m_listenFd, nullptr, nullptr);
            if (handshakeFd == -1) return;
            ++m_connections;

            std::uint8_t handshakeRequest[3]{};
            const bool requestReceived = readExact(handshakeFd, handshakeRequest, sizeof(handshakeRequest));
            std::vector<uint8_t> response(version.begin(), version.end());
            response.push_back(0);
            for (unsigned shift = 0; shift < 32; shift += 8) {
                response.push_back(static_cast<uint8_t>(attributes >> shift));
            }
            if (truncated) response.pop_back();
            if (requestReceived) writeAll(handshakeFd, response.data(), response.size());
            ::close(handshakeFd);

            // A rejected handshake must not leave a test blocked in accept().
            int commandFd = -1;
            int cmdsOnConn = 0;
            for (int command = 0; command < commands; ++command) {
                if (commandFd == -1) {
                    pollfd listener{m_listenFd, POLLIN, 0};
                    if (::poll(&listener, 1, 500) <= 0) return;
                    commandFd = ::accept(m_listenFd, nullptr, nullptr);
                    if (commandFd == -1) return;
                    ++m_connections;
                    cmdsOnConn = 0;
                }
                std::uint8_t lengthBytes[2]{};
                if (!readExact(commandFd, lengthBytes, sizeof(lengthBytes))) {
                    ::close(commandFd);
                    commandFd = -1;
                    continue;
                }
                const size_t payloadLength = static_cast<size_t>(lengthBytes[0]) |
                                             (static_cast<size_t>(lengthBytes[1]) << 8U);
                std::vector<std::uint8_t> payload(payloadLength);
                if (!payload.empty()) readExact(commandFd, payload.data(), payload.size());
                if (!payload.empty()) {
                    std::lock_guard lock(m_commandsMutex);
                    m_opcodes.push_back(payload[0]);
                }
                if (delayAck) {
                    std::this_thread::sleep_for(std::chrono::milliseconds(250));
                } else if (!eofAck) {
                    const bool failThis = invalidAck || (failAtCommand > 0 && command + 1 == failAtCommand);
                    const std::uint8_t ack = failThis ? 1 : 0;
                    writeAll(commandFd, &ack, sizeof(ack));
                }
                ++cmdsOnConn;
                if (!persistent || (dropAfter > 0 && cmdsOnConn >= dropAfter)) {
                    ::close(commandFd);
                    commandFd = -1;
                }
            }
            if (commandFd != -1) ::close(commandFd);
        });
    }

    ~FakeSAServer() {
        if (m_worker.joinable()) m_worker.join();
        if (m_listenFd != -1) ::close(m_listenFd);
        if (!m_path.empty()) ::unlink(m_path.c_str());
    }

    FakeSAServer(const FakeSAServer&) = delete;
    FakeSAServer& operator=(const FakeSAServer&) = delete;

    [[nodiscard]] bool ready() const { return m_listenFd != -1; }
    [[nodiscard]] const std::string& path() const { return m_path; }
    int connections() const { return m_connections.load(); }
    std::vector<uint8_t> opcodes() {
        std::lock_guard lock(m_commandsMutex);
        return m_opcodes;
    }

private:
    int m_listenFd = -1;
    std::string m_path;
    std::thread m_worker;
    std::mutex m_commandsMutex;
    std::vector<uint8_t> m_opcodes;
    std::atomic<int> m_connections{0};
};

void testMovementWithoutFocusCapability() {
    {
        FakeSAServer server(false, false, 0, true);
        minfwm::YabaiSA sa(server.path());
        const bool ready = sa.handshake();
        expect(ready, "SA movement does not require the SET_WINDOW focus flag");
        if (ready) expect(sa.moveWindow(42, -100, -200), "zero-flag SA accepts negative coordinates and EOF");
    }
    {
        FakeSAServer server(false, false, 0, true);
        minfwm::YabaiSA sa(server.path());
        const bool ready = sa.handshake();
        expect(ready, "SA layering does not require the SET_WINDOW focus flag");
        if (ready) expect(sa.setWindowLayer(42, 11), "zero-flag SA can send layer commands");
    }
    for (const std::string version : {"3.0.0", "2.1.29", "1.invalid", "1.", "1.0.0garbage"}) {
        FakeSAServer server(false, false, MINFWM_SA_CAP_WINDOW_FOCUS, false, version);
        minfwm::YabaiSA sa(server.path());
        expect(!sa.handshake() && !sa.compatible(), "unknown or malformed versions remain unavailable");
    }
    FakeSAServer truncated(false, false, 0, false, MINFWM_SA_VERSION, true);
    minfwm::YabaiSA sa(truncated.path());
    expect(!sa.handshake() && !sa.compatible(), "zero flags do not bypass validation of truncated handshakes");
}

void testWindowFocusCapability() {
    {
        FakeSAServer server(false, false, MINFWM_SA_CAP_WINDOW_FOCUS, false, MINFWM_SA_VERSION, false, 1);
        minfwm::YabaiSA sa(server.path());
        expect(sa.handshake() && sa.supportsWindowFocus(),
               "SET_WINDOW handshake capability enables native window focus");
        expect(sa.focusWindow(0x12345678), "native focus command is sent for a nonzero WID");
        expect(server.opcodes() == std::vector<uint8_t>{MINFWM_SA_OP_WINDOW_FOCUS},
               "native focus uses the SA window-focus opcode");
    }
    {
        FakeSAServer server(false, false, 0, true, MINFWM_SA_VERSION, false, 0);
        minfwm::YabaiSA sa(server.path());
        expect(sa.handshake() && !sa.supportsWindowFocus() && !sa.focusWindow(42),
               "native window focus is rejected when SET_WINDOW is unavailable");
    }
}

class FallbackBackend final : public minfwm::WindowBackend {
public:
    int moveCalls = 0;
    bool resizeSupported = false;
    minfwm::BackendResult move(AXUIElementRef, uint32_t, int x, int y) override {
        ++moveCalls;
        return {x == 100 && y == -200 ? minfwm::BackendCode::ok : minfwm::BackendCode::failed};
    }
    minfwm::BackendResult resize(AXUIElementRef, uint32_t, float, float) override {
        return {resizeSupported ? minfwm::BackendCode::ok : minfwm::BackendCode::unsupported};
    }
    minfwm::BackendResult setLayer(AXUIElementRef, uint32_t, int) override {
        return {minfwm::BackendCode::unsupported};
    }
    minfwm::BackendResult setHidden(AXUIElementRef, uint32_t, bool) override {
        return {minfwm::BackendCode::unsupported};
    }
};

void testVerifiedMoveAndFallback() {
    for (const bool actualPositionMatches : {false, true}) {
        FakeSAServer server(false, false, 0, true);
        int checks = 0;
        minfwm::YabaiSABackend sa(server.path(), [&](AXUIElementRef, uint32_t wid, int x, int y) {
            ++checks;
            expect(wid == 42 && x == 100 && y == -200, "verification uses the commanded WID and negative target");
            return actualPositionMatches;
        });
        expect(sa.initialize(), "zero-flag handshake enables verified backend");
        FallbackBackend ax;
        minfwm::WindowRenderer renderer(ax, sa);
        minfwm::ClientWindow window(nullptr, 42);
        window.originalPhysicalRect = minfwm::core::Rect{100, 100, 640, 480};
        window.layerAttempted = true;
        expect(renderer.render(window, {100, -200, 640, 480}, 1).succeeded(), "verified move or AX fallback succeeds");
        expect(checks == 1, "EOF is followed by actual-position verification");
        expect(ax.moveCalls == (actualPositionMatches ? 0 : 1), "unapplied SA command reaches AX fallback");
    }
    FakeSAServer server(true, false, 0);
    int checks = 0;
    minfwm::YabaiSABackend sa(server.path(), [&](AXUIElementRef, uint32_t, int, int) {
        ++checks;
        return true;
    });
    expect(sa.initialize(), "invalid-ACK backend handshakes first");
    expect(!sa.move(nullptr, 42, 100, -200).succeeded() && checks == 0,
           "position readback cannot turn an invalid ACK into success");

    expect(minfwm::windowPositionMatches({-100, -200}, -100, -200), "negative origins match without clamping");
    expect(minfwm::windowPositionMatches({100.25, -199.75}, 100, -200), "subpoint rounding is tolerated");
    expect(!minfwm::windowPositionMatches({100, 25}, 100, -200), "menu-bar-clamped position is rejected");
    expect(!minfwm::windowPositionMatches({100, -199}, 100, -200), "one-point displacement is rejected");
    expect(!minfwm::windowPositionMatches({std::numeric_limits<double>::quiet_NaN(), -200}, 100, -200),
           "non-finite positions are rejected");
}

void testInvalidAckAndTimeout() {
    {
        FakeSAServer server(true, false);
        expect(server.ready(), "invalid-ACK fake server starts");
        if (server.ready()) {
            minfwm::YabaiSA sa(server.path());
            const bool handshaken = sa.handshake();
            expect(handshaken, "fake handshake enables SA backend");
            if (handshaken) expect(!sa.moveWindow(42, 100, 200), "invalid ACK rejects SA move");
        }
    }

    {
        FakeSAServer server(false, true);
        expect(server.ready(), "timeout fake server starts");
        if (server.ready()) {
            minfwm::YabaiSA sa(server.path());
            const bool handshaken = sa.handshake();
            expect(handshaken, "timeout fake handshake enables SA backend");
            if (handshaken) expect(!sa.moveWindow(42, 100, 200), "SA timeout rejects move");
        }
    }
}

void testAbsoluteTransforms() {
    {
        FakeSAServer server(false, false, 0x780);
        minfwm::YabaiSA sa(server.path());
        expect(sa.handshake() && sa.normalizeNativeWindow(42, CGRectMake(100, 200, 640, 480)),
               "startup normalization uses the existing unit-scale PIP command");
        expect(server.opcodes() == std::vector<uint8_t>{0x0d}, "normalization does not require another payload revision");
        expect(minfwm::YabaiSA::encodeNativeNormalizationPacket(42, CGRectMake(100, 200, 640, 480)),
               {21, 0, 0x0d, 42, 0, 0, 0, 0, 128, 227, 196, 0, 0, 72, 67, 0, 0, 32, 69, 0, 0, 240, 67},
               "normalization packet targets the native frame with unit presentation scale");
        expect(minfwm::YabaiSA::encodeNativeNormalizationPacket(0, CGRectMake(100, 200, 640, 480)).empty() &&
               minfwm::YabaiSA::encodeNativeNormalizationPacket(42, CGRectMake(100, 200, 0, 480)).empty(),
               "invalid native normalization geometry is never sent");
    }
    {
        FakeSAServer server(false, false, 0x780, false, MINFWM_SA_VERSION, false, 3);
        minfwm::YabaiSABackend sa(server.path(), [](AXUIElementRef, uint32_t, int, int) { return true; }, true);
        expect(sa.initialize() && sa.presentOverview(nullptr, 42, 200, 100, 0.5f).succeeded(), "experimental handoff begins in overview");
        expect(sa.moveNative(nullptr, 42, 450, 200).succeeded() && !sa.hasTransform(42), "experimental handoff clears active presentation");
        expect(server.opcodes() == std::vector<uint8_t>{0x16, 0x17} && sa.nativeMovePreservesLayer(),
               "isolated fixture can explicitly select atomic handoff");
        expect(sa.resetTransform(42).succeeded() && server.opcodes() == std::vector<uint8_t>{0x16, 0x17, 0x15},
               "experimental handoff retains cleanup ownership until final reset");
    }
    {
        FakeSAServer server(false, false, 0x780, false, MINFWM_SA_VERSION, false, 3);
        minfwm::YabaiSABackend sa(server.path(), [](AXUIElementRef, uint32_t, int, int) { return true; });
        expect(sa.initialize() && sa.presentOverview(nullptr, 42, 200, 100, 0.5f).succeeded(), "compatible handoff begins in overview");
        expect(sa.moveNative(nullptr, 42, 450, 200).succeeded() && !sa.hasTransform(42), "overview handoff returns native input geometry");
        expect(server.opcodes() == std::vector<uint8_t>{0x16, 0x06, 0x15} && !sa.nativeMovePreservesLayer(),
               "installed atomic capability must not automatically enable the regressed native path");
        expect(sa.resetTransform(42).succeeded() && server.opcodes() == std::vector<uint8_t>{0x16, 0x06, 0x15},
               "compatible handoff releases ownership and final cleanup is idempotent");
    }

    {
        FakeSAServer server(false, false, 0x180, false, MINFWM_SA_VERSION, false, 3);
        minfwm::YabaiSABackend sa(server.path(), [](AXUIElementRef, uint32_t, int, int) { return true; });
        expect(sa.initialize() && sa.move(nullptr, 42, 100, -120).succeeded(), "native handoff starts with a transformed window");
        expect(sa.moveNative(nullptr, 42, 450, 200).succeeded() && !sa.hasTransform(42),
               "native handoff clears tracked presentation state");
        expect(server.opcodes() == std::vector<uint8_t>{0x14, 0x06, 0x15},
               "native frame moves before the presentation transform resets");
    }
    {
        FakeSAServer server(false, false, 0x80, false, MINFWM_SA_VERSION);
        minfwm::YabaiSA sa(server.path());
        expect(sa.handshake() && !sa.supportsTransforms(), "stale cleanup payload cannot enable transforms");
    }

    {
        FakeSAServer server(false, false, 0x180, true, MINFWM_SA_VERSION, false, 2);
        int checkCalls = 0;
        minfwm::YabaiSABackend sa(server.path(), [&](AXUIElementRef, uint32_t, int, int) {
            ++checkCalls;
            return true;
        });
        expect(sa.initialize(), "native interaction initializes transform backend");
        expect(!sa.movePreservingTransform(nullptr, 42, -200, 100).succeeded() && sa.hasTransform(42),
               "uncertain interactive presentation retains transform ownership");
        expect(server.opcodes() == std::vector<uint8_t>{0x14} && checkCalls == 0,
               "interactive ACK failure sends no reset and skips readback");
        (void)sa.resetTransform(42);
    }

    {
        FakeSAServer server(false, false, 0x180, false, MINFWM_SA_VERSION, false, 3, true);
        int checkCalls = 0;
        minfwm::YabaiSABackend sa(server.path(), [&](AXUIElementRef, uint32_t, int, int) {
            ++checkCalls;
            return false;
        });
        expect(sa.initialize(), "hot preserving path initializes transform backend");
        expect(sa.movePreservingTransform(nullptr, 42, -200, 100).succeeded() && checkCalls == 0,
               "hot movePreservingTransform skips synchronous readback when SA ACK succeeds");
        expect(sa.resetTransform(42).succeeded() && server.opcodes() == std::vector<uint8_t>{0x14, 0x15},
               "preserved interactive transform is still explicitly cleanable");
    }

    {
        FakeSAServer server(false, false, 0x180, false, MINFWM_SA_VERSION, false, 3, true, 0, 2);
        bool matches = true;
        minfwm::YabaiSABackend sa(server.path(), [&](AXUIElementRef, uint32_t, int, int) { return matches; });
        expect(sa.initialize(), "delayed presentation verification initializes SA backend");
        FallbackBackend ax;
        ax.resizeSupported = true;
        minfwm::ClientWindow window(nullptr, 42);
        window.originalPhysicalRect = minfwm::core::Rect{100, 100, 640, 480};
        window.virtualRect = {100, -200, 700, 500};
        window.layerAttempted = true;
        minfwm::WindowRenderer renderer(ax, sa,
            [&](AXUIElementRef, uint32_t, int, int) { return matches; });
        expect(renderer.render(window, window.virtualRect, 1).succeeded(), "presentation initially succeeds before delayed correction");
        matches = false;
        expect(!renderer.render(window, window.virtualRect, 1.3).succeeded() && sa.hasTransform(42),
               "failed delayed presentation recovery retains active presentation transform");
        expect(server.opcodes() == std::vector<uint8_t>{0x14, 0x14},
               "delayed mismatch recovery never sends a native-baseline reset");
        expect(sa.resetTransform(42).succeeded(), "delayed failed recovery remains cleanable");
    }

    {
        FakeSAServer server(false, false, 0x380, false, MINFWM_SA_VERSION, false, 3, true);
        int checkCalls = 0;
        minfwm::YabaiSABackend sa(server.path(), [&](AXUIElementRef, uint32_t, int, int) {
            ++checkCalls;
            return false;
        });
        expect(sa.initialize(), "scaled native interaction initializes overview backend");
        expect(sa.presentOverviewPreservingTransform(nullptr, 42, -200, 100, .5f).succeeded() && checkCalls == 0,
               "hot presentOverviewPreservingTransform skips synchronous readback when SA ACK succeeds");
        expect(sa.resetTransform(42).succeeded() && server.opcodes() == std::vector<uint8_t>{0x16, 0x15},
               "retained scaled presentation remains explicitly cleanable");
    }

    {
        FakeSAServer server(false, false, 0x380, true, MINFWM_SA_VERSION, false, 2);
        minfwm::YabaiSABackend sa(server.path(), [](AXUIElementRef, uint32_t, int, int) { return true; });
        expect(sa.initialize(), "scaled native interaction handles absent ACK");
        expect(!sa.presentOverviewPreservingTransform(nullptr, 42, -200, 100, .5f).succeeded() && sa.hasTransform(42),
               "missing scaled ACK retains uncertain transform ownership");
        expect(server.opcodes() == std::vector<uint8_t>{0x16}, "missing scaled ACK never sends an implicit reset");
        (void)sa.resetTransform(42);
    }

    for (const auto version : {"1.0.0", "1.0.1", "1.1.0", "1.2.0", "2.0.0"}) {
        FakeSAServer server(false, false, 0x180, false, version);
        minfwm::YabaiSA sa(server.path());
        const bool expected = std::string(version).rfind("1.0.", 0) == 0 ||
                              std::string(version).rfind("1.1.", 0) == 0;
        expect(sa.handshake() == expected && sa.supportsTransforms() == expected,
               "1.0.x and 1.1.x handshake versions are accepted and newer families rejected");
        if (expected) expect(sa.transformWindow(42, -100, -120), "absolute translation accepts an explicit zero ACK");
        else expect(!sa.transformWindow(42, 0, 0), "mismatched version never receives extension commands");
    }
    {
        FakeSAServer server(false, false, 0, false, MINFWM_SA_VERSION);
        minfwm::YabaiSA sa(server.path());
        expect(sa.handshake() && !sa.supportsTransforms(), "version alone cannot enable transforms");
    }
    {
        FakeSAServer server(false, false, 0x180, true, MINFWM_SA_VERSION);
        minfwm::YabaiSA sa(server.path());
        expect(sa.handshake() && !sa.transformWindow(42, 0, -120), "EOF cannot acknowledge an absolute transform");
    }
    {
        FakeSAServer server(false, false, 0x180, false, MINFWM_SA_VERSION, false, 3);
        minfwm::YabaiSABackend sa(server.path(), [](AXUIElementRef, uint32_t, int, int) { return true; });
        expect(sa.initialize() && sa.usesTransforms(), "backend selects translation instead of physical movement");
        expect(sa.move(nullptr, 42, 10, -120).succeeded(), "first absolute target applies");
        expect(sa.move(nullptr, 42, 20, -130).succeeded(), "second target does not toggle off the transform");
        expect(sa.resetTransform(42).succeeded() && sa.resetTransform(42).succeeded(), "reset is idempotent without a duplicate packet");
    }
    {
        FakeSAServer server(false, false, 0x180, false, MINFWM_SA_VERSION, false, 2);
        minfwm::YabaiSABackend sa(server.path(), [](AXUIElementRef, uint32_t, int, int) { return false; });
        expect(sa.initialize(), "failed readback test enables transform backend");
        FallbackBackend ax;
        minfwm::WindowRenderer renderer(ax, sa);
        minfwm::ClientWindow window(nullptr, 42);
        window.originalPhysicalRect = minfwm::core::Rect{100, 100, 640, 480};
        window.layerAttempted = true;
        expect(!renderer.render(window, {100, -200, 640, 480}, 1).succeeded() &&
               ax.moveCalls == 0 && sa.hasTransform(42),
               "failed above-bar transform readback preserves transform without AX move or snap-back");
    }
}

void testPersistentSocketAndReconnect() {
    {
        FakeSAServer server(false, false, MINFWM_SA_CAP_ALL, false, MINFWM_SA_VERSION, false, 3, true);
        minfwm::YabaiSA sa(server.path());
        expect(sa.handshake(), "persistent socket handshake succeeds");
        expect(sa.transformWindow(42, 100, -200), "first persistent transform succeeds");
        expect(sa.overviewWindow(43, 300, -100, 500), "second persistent overview succeeds");
        expect(sa.resetTransform(42), "third persistent reset succeeds");
        expect(server.connections() == 2, "all three commands reuse a single persistent socket connection");
        expect(server.opcodes() == std::vector<uint8_t>{0x14, 0x16, 0x15},
               "persistent socket delivers all opcodes in order");
    }
    {
        FakeSAServer server(false, false, MINFWM_SA_CAP_ALL, false, MINFWM_SA_VERSION, false, 2, true, 1);
        minfwm::YabaiSA sa(server.path());
        expect(sa.handshake(), "reconnect test handshake succeeds");
        expect(sa.transformWindow(42, 100, -200), "initial command before server drop succeeds");
        std::this_thread::sleep_for(std::chrono::milliseconds(20));
        expect(sa.transformWindow(42, 120, -220), "client automatically reconnects after server drops persistent socket");
        expect(server.connections() == 3, "reconnect opens a fresh command connection after drop");
    }
}

void testFrameBatch() {
    expect(minfwm::YabaiSA::encodeTransformBatchPacket(
               123, {{42, -100, -120, 1000}, {43, 400, -100, 500}}),
           {39, 0, MINFWM_SA_OP_TRANSFORM_BATCH,
            123, 0, 0, 0,
            2, 0,
            42, 0, 0, 0, 0x9c, 0xff, 0xff, 0xff, 0x88, 0xff, 0xff, 0xff, 0xe8, 3, 0, 0,
            43, 0, 0, 0, 0x90, 1, 0, 0, 0x9c, 0xff, 0xff, 0xff, 0xf4, 1, 0, 0},
           "batch transform packet encodes owner, count, and entries");

    {
        FakeSAServer server(false, false, MINFWM_SA_CAP_ALL, false, MINFWM_SA_VERSION, false, 3, true);
        int checkCalls = 0;
        minfwm::YabaiSABackend sa(server.path(), [&](AXUIElementRef, uint32_t, int, int) {
            ++checkCalls;
            return true;
        });
        expect(sa.initialize() && sa.supportsBatch(), "MINFWM_SA_CAP_ALL enables frame batching");
        sa.beginFrameBatch();
        expect(sa.movePreservingTransform(nullptr, 42, -100, -120).succeeded(), "batch queues movePreservingTransform");
        expect(sa.presentOverviewPreservingTransform(nullptr, 43, 400, -100, 0.5f).succeeded(),
               "batch queues presentOverviewPreservingTransform");
        sa.endFrameBatch();
        expect(server.opcodes() == std::vector<uint8_t>{MINFWM_SA_OP_TRANSFORM_BATCH} && checkCalls == 0,
               "endFrameBatch flushes a single TRANSFORM_BATCH packet without synchronous readback");
        expect(sa.hasTransform(42) && sa.hasTransform(43), "batched windows are tracked as transformed");
        expect(sa.resetTransform(42).succeeded() && sa.resetTransform(43).succeeded(),
               "batched windows remain individually cleanable");
    }

    {
        FakeSAServer server(false, false, MINFWM_SA_CAP_ALL, false, MINFWM_SA_VERSION, false, 5, true);
        minfwm::YabaiSABackend sa(server.path(), [](AXUIElementRef, uint32_t, int, int) { return true; });
        expect(sa.initialize() && sa.supportsBatch(), "mid-batch ordering test enables batching");
        sa.beginFrameBatch();
        expect(sa.movePreservingTransform(nullptr, 42, -100, -120).succeeded(), "mid-batch queues first transform");
        expect(sa.setLayer(nullptr, 42, 11).succeeded(), "mid-batch setLayer succeeds");
        expect(sa.movePreservingTransform(nullptr, 43, 200, -100).succeeded(), "batch remains open after mid-batch flush");
        expect(sa.resetTransform(42).succeeded(), "mid-batch resetTransform succeeds");
        sa.endFrameBatch();
        expect(server.opcodes() == std::vector<uint8_t>{
                   MINFWM_SA_OP_TRANSFORM_BATCH,
                   MINFWM_SA_OP_WINDOW_LAYER,
                   MINFWM_SA_OP_TRANSFORM_BATCH,
                   MINFWM_SA_OP_RESET_TRANSFORM},
               "mid-batch non-batched ops flush pending batch before executing and keep batch mode active");
        expect(sa.resetTransform(43).succeeded(), "remaining batched window is cleanable");
    }

    {
        FakeSAServer server(false, false, 0x780, false, MINFWM_SA_VERSION, false, 4, true);
        minfwm::YabaiSABackend sa(server.path(), [](AXUIElementRef, uint32_t, int, int) { return true; });
        expect(sa.initialize() && !sa.supportsBatch(), "0x780 without CAP_BATCH disables batching");
        sa.beginFrameBatch();
        expect(sa.movePreservingTransform(nullptr, 42, -100, -120).succeeded(),
               "beginFrameBatch falls back to single packet when unsupported");
        expect(sa.presentOverviewPreservingTransform(nullptr, 43, 400, -100, 0.5f).succeeded(),
               "overview falls back to single packet when batching is unsupported");
        sa.endFrameBatch();
        expect(server.opcodes() == std::vector<uint8_t>{0x14, 0x16},
               "fallback sends individual transform and overview opcodes");
        expect(sa.resetTransform(42).succeeded() && sa.resetTransform(43).succeeded(),
               "fallback cleanup succeeds");
    }

    {
        FakeSAServer server(false, false, MINFWM_SA_CAP_ALL, false, MINFWM_SA_VERSION, false, 3, true);
        minfwm::YabaiSABackend sa(server.path(), [](AXUIElementRef, uint32_t, int, int) { return true; });
        expect(sa.initialize() && sa.supportsBatch(), "out-of-range batch test enables batching");
        sa.beginFrameBatch();
        expect(!sa.move(nullptr, 100, -15000, 16079).succeeded(),
               "out-of-range coordinate is rejected immediately before batching");
        expect(!sa.hasTransform(100), "rejected out-of-range window is not marked transformed");
        expect(sa.move(nullptr, 42, 100, 120).succeeded(), "valid window in same batch succeeds");
        sa.endFrameBatch();
        expect(sa.consumeFailedBatchWids().empty(), "valid window does not fail because of earlier rejected window");
        expect(server.opcodes() == std::vector<uint8_t>{MINFWM_SA_OP_TRANSFORM_BATCH} && sa.hasTransform(42),
               "batch still flushes valid window");
        expect(sa.resetTransform(42).succeeded(), "valid window cleanup succeeds");
    }

    {
        // Command 1 is TRANSFORM_BATCH (NACKed via failAtCommand=1), commands 2 and 3 are individual
        // fallback 0x14 transforms (42 succeeds, 43 NACKed via failAtCommand=3).
        FakeSAServer server(false, false, MINFWM_SA_CAP_ALL, false, MINFWM_SA_VERSION, false, 3, true, 0, 1);
        minfwm::YabaiSABackend sa(server.path(), [](AXUIElementRef, uint32_t, int, int) { return true; });
        expect(sa.initialize() && sa.supportsBatch(), "batch fallback test enables batching");
        sa.beginFrameBatch();
        expect(sa.movePreservingTransform(nullptr, 42, 100, 120).succeeded(), "queues first window");
        expect(sa.movePreservingTransform(nullptr, 43, 200, 120).succeeded(), "queues second window");
        sa.endFrameBatch();
        expect(server.opcodes() == std::vector<uint8_t>{
                   MINFWM_SA_OP_TRANSFORM_BATCH,
                   MINFWM_SA_OP_TRANSFORM,
                   MINFWM_SA_OP_TRANSFORM},
               "failed batch falls back to individual transforms for every queued window");
        expect(sa.consumeFailedBatchWids().empty(), "when all individual fallbacks succeed, no failed WIDs remain");
    }

    {
        // When both batch and individual fallbacks NACK (invalidAck=true), every failed WID is reported.
        FakeSAServer server(true, false, MINFWM_SA_CAP_ALL, false, MINFWM_SA_VERSION, false, 3, true);
        minfwm::YabaiSABackend sa(server.path(), [](AXUIElementRef, uint32_t, int, int) { return true; });
        expect(sa.initialize() && sa.supportsBatch(), "failed fallback reporting test enables batching");
        sa.beginFrameBatch();
        expect(sa.movePreservingTransform(nullptr, 42, 100, 120).succeeded(), "queues wid 42");
        expect(sa.movePreservingTransform(nullptr, 43, 200, 120).succeeded(), "queues wid 43");
        sa.endFrameBatch();
        expect(sa.consumeFailedBatchWids() == std::vector<uint32_t>{42, 43},
               "failed fallback WIDs are reported for presentation invalidation");
        expect(sa.consumeFailedBatchWids().empty(), "consumeFailedBatchWids clears reported WIDs");
    }
}

} // namespace

int main() {
    @autoreleasepool {
        expect(minfwm::YabaiSA::encodeMovePacket(0x12345678, 100, -20),
               {0x0d, 0x00, 0x06, 0x78, 0x56, 0x34, 0x12,
                0x64, 0x00, 0x00, 0x00, 0xec, 0xff, 0xff, 0xff},
               "move packet uses opcode 0x06 and int32 coordinates");
        expect(minfwm::YabaiSA::encodeLayerPacket(0x12345678, 11),
               {0x09, 0x00, 0x09, 0x78, 0x56, 0x34, 0x12,
                0x0b, 0x00, 0x00, 0x00},
               "layer packet uses opcode 0x09");
        expect(minfwm::YabaiSA::encodeLayerPacket(0x12345678, kCGNormalWindowLevelKey),
               {0x09, 0x00, 0x09, 0x78, 0x56, 0x34, 0x12,
                0x04, 0x00, 0x00, 0x00},
               "normal layer restoration sends the normal-level key rather than the base-level key");
        expect(minfwm::YabaiSA::encodeFocusPacket(0x12345678),
               {0x05, 0x00, 0x0c, 0x78, 0x56, 0x34, 0x12},
               "focus packet contains the Yabai focus opcode and little-endian WID");
        expect(minfwm::YabaiSA::encodeFocusPacket(0).empty(),
               "focus packet rejects a zero WID");
        expect(minfwm::YabaiSA::encodeHandshakePacket(), {0x01, 0x00, 0x01},
               "handshake packet uses current SA framing");
        expect(minfwm::YabaiSA::encodeTransformPacket(42, 123, -100, -120),
               {17, 0, 0x14, 42, 0, 0, 0, 123, 0, 0, 0,
                0x9c, 0xff, 0xff, 0xff, 0x88, 0xff, 0xff, 0xff},
               "absolute transform packet carries window, owner and signed coordinates");
        expect(minfwm::YabaiSA::encodeResetTransformPacket(42, 123),
               {9, 0, 0x15, 42, 0, 0, 0, 123, 0, 0, 0},
               "transform reset carries the owner and is a separate operation");
        expect(minfwm::YabaiSA::encodeOverviewPacket(42, 123, -100, -120, 500),
               {21, 0, 0x16, 42, 0, 0, 0, 123, 0, 0, 0,
                0x9c, 0xff, 0xff, 0xff, 0x88, 0xff, 0xff, 0xff, 0xf4, 1, 0, 0},
               "overview packet adds a bounded integer scale to absolute coordinates");
        for (uint32_t flags : {0x180u, 0x200u, 0x380u}) {
            FakeSAServer server(false, false, flags, false, MINFWM_SA_VERSION, false, flags == 0x380 ? 2 : 0);
            minfwm::YabaiSABackend backend(server.path(), [](AXUIElementRef, uint32_t, int, int) { return true; });
            expect(backend.initialize() && backend.supportsOverview() == (flags == 0x380),
                   "overview requires both lifecycle flags and the new scale capability");
            expect(backend.presentOverview(nullptr, 42, -100, -120, 0.5f).succeeded() == (flags == 0x380),
                   "old payloads never receive scale commands");
            if (flags == 0x380) expect(backend.resetTransform(42).succeeded(), "scaled window uses existing lifecycle cleanup");
        }
        {
            FakeSAServer server(false, false, 0x380, true);
            minfwm::YabaiSA sa(server.path());
            expect(sa.handshake() && !sa.overviewWindow(42, 0, 0, 500), "scaled presentation requires explicit ACK, never EOF");
        }
        expect(minfwm::YabaiSA::encodeNativeHandoffPacket(42, 123, -100, -120),
               {17, 0, 0x17, 42, 0, 0, 0, 123, 0, 0, 0,
                0x9c, 0xff, 0xff, 0xff, 0x88, 0xff, 0xff, 0xff},
               "native handoff packet carries peer ownership and signed physical coordinates");
        for (uint32_t flags : {0x400u, 0x380u, 0x780u}) {
            FakeSAServer server(false, false, flags, false, MINFWM_SA_VERSION, false, 0);
            minfwm::YabaiSA sa(server.path());
            expect(sa.handshake() && sa.supportsNativeHandoff() == (flags == 0x780),
                   "atomic native handoff requires every prior lifecycle and overview capability");
        }
        {
            FakeSAServer server(false, false, MINFWM_SA_CAP_ALL, false, MINFWM_SA_VERSION, false, 1);
            minfwm::YabaiSA sa(server.path());
            expect(sa.handshake() && sa.supportsPinnedLevels() && sa.setWindowPinned(42, true),
                   "MINFWM_SA_CAP_ALL enables pinned levels");
        }
        testInvalidAckAndTimeout();
        testMovementWithoutFocusCapability();
        testWindowFocusCapability();
        testVerifiedMoveAndFallback();
        testAbsoluteTransforms();
        testPersistentSocketAndReconnect();
        testFrameBatch();
    }
    return failures == 0 ? 0 : 1;
}
