#include "WindowTrace.hpp"
#import "YabaiSA.hpp"
#include "../sa/SALoader.hpp"
#include "../sa/common.h"
#import <Foundation/Foundation.h>
#include "UniqueFd.hpp"
#include <chrono>
#include <cmath>
#include <charconv>
#include <cerrno>
#include <cstdlib>
#include <cstring>
#include <iostream>
#include <limits>
#include <poll.h>
#include <thread>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <unistd.h>

namespace minfwm {

namespace {

constexpr int kTimeoutMilliseconds = 100;

using Clock = std::chrono::steady_clock;
using Deadline = Clock::time_point;

void appendU16(std::vector<uint8_t>& packet, uint16_t value) {
    packet.push_back(static_cast<uint8_t>(value & 0xff));
    packet.push_back(static_cast<uint8_t>((value >> 8) & 0xff));
}

void appendU32(std::vector<uint8_t>& packet, uint32_t value) {
    for (unsigned shift = 0; shift < 32; shift += 8) {
        packet.push_back(static_cast<uint8_t>((value >> shift) & 0xff));
    }
}

void appendI32(std::vector<uint8_t>& packet, int value) {
    appendU32(packet, static_cast<uint32_t>(static_cast<int32_t>(value)));
}

std::vector<uint8_t> finishPacket(std::vector<uint8_t> body) {
    if (body.size() > std::numeric_limits<int16_t>::max()) return {};
    std::vector<uint8_t> packet;
    appendU16(packet, static_cast<uint16_t>(body.size()));
    packet.insert(packet.end(), body.begin(), body.end());
    return packet;
}

bool waitFor(int fd, short events, Deadline deadline) {
    pollfd descriptor{fd, events, 0};
    for (;;) {
        const auto remaining = std::chrono::duration_cast<std::chrono::milliseconds>(deadline - Clock::now());
        if (remaining.count() <= 0) return false;

        const int result = poll(&descriptor, 1, static_cast<int>(remaining.count()));
        if (result > 0) {
            if ((descriptor.revents & (POLLERR | POLLNVAL)) != 0) return false;
            if ((descriptor.revents & events) != 0) return true;
            if ((events & POLLIN) != 0 && (descriptor.revents & POLLHUP) != 0) return true;
            return false;
        }
        if (result < 0 && errno == EINTR) continue;
        return false;
    }
}

bool sendAll(int fd, const uint8_t* data, size_t size) {
    const Deadline deadline = Clock::now() + std::chrono::milliseconds(kTimeoutMilliseconds);
    size_t offset = 0;
    while (offset < size) {
        const ssize_t sent = send(fd, data + offset, size - offset, MSG_NOSIGNAL | MSG_DONTWAIT);
        if (sent > 0) {
            offset += static_cast<size_t>(sent);
            continue;
        }
        if (sent < 0 && errno == EINTR) continue;
        if (sent < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) &&
            waitFor(fd, POLLOUT, deadline)) {
            continue;
        }
        return false;
    }
    return true;
}

bool receiveExact(int fd, uint8_t* data, size_t size, Deadline deadline) {
    size_t offset = 0;
    while (offset < size) {
        if (!waitFor(fd, POLLIN, deadline)) return false;
        const ssize_t received = recv(fd, data + offset, size - offset, MSG_DONTWAIT);
        if (received > 0) {
            offset += static_cast<size_t>(received);
            continue;
        }
        if (received < 0 && errno == EINTR) continue;
        if (received < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) continue;
        return false;
    }
    return true;
}

enum class AckStatus {
    Ok,
    Nack,
    TransportError,
};

AckStatus receiveAckOrEof(int fd, bool explicitAck) {
    const Deadline deadline = Clock::now() + std::chrono::milliseconds(kTimeoutMilliseconds);
    for (;;) {
        if (!waitFor(fd, POLLIN, deadline)) return AckStatus::TransportError;

        uint8_t ack = 0;
        const ssize_t received = recv(fd, &ack, 1, MSG_DONTWAIT);
        if (received == 0) return explicitAck ? AckStatus::TransportError : AckStatus::Ok;
        if (received == 1) return ack == 0 ? AckStatus::Ok : AckStatus::Nack;
        if (received < 0 && (errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK)) {
            continue;
        }
        return AckStatus::TransportError;
    }
}

int connectTo(const std::string& path) {
    if (path.empty() || path.size() >= sizeof(sockaddr_un::sun_path)) return -1;
    const int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) return -1;

    sockaddr_un address{};
    address.sun_family = AF_UNIX;
    std::strncpy(address.sun_path, path.c_str(), sizeof(address.sun_path) - 1);
    if (connect(fd, reinterpret_cast<sockaddr*>(&address), sizeof(address)) != 0) {
        close(fd);
        return -1;
    }
    return fd;
}

bool parseVersion(const std::string& version) {
    // Accept the 1.0.x and 1.1.x minfwm-sa wire families, with three numeric components.
    const char* cursor = version.data();
    const char* end = cursor + version.size();
    for (int component = 0; component < 3; ++component) {
        unsigned value = 0;
        const auto parsed = std::from_chars(cursor, end, value);
        if (parsed.ec != std::errc{} || parsed.ptr == cursor) return false;
        if (component == 0 && value != 1) return false;
        if (component == 1 && value > 1) return false;
        if (component == 2) return parsed.ptr == end;
        if (parsed.ptr == end || *parsed.ptr != '.') return false;
        cursor = parsed.ptr + 1;
    }
    return false;
}

} // namespace

YabaiSA::YabaiSA(std::string socketPath) : m_socketPath(std::move(socketPath)) {
    if (m_socketPath.empty()) {
        m_socketPath = sa::defaultSocketPath();
    }
}

bool YabaiSA::isOwnedSocket() const {
    struct stat info{};
    if (lstat(m_socketPath.c_str(), &info) != 0) return false;
    if (!S_ISSOCK(info.st_mode) || info.st_uid != getuid()) return false;
    return (info.st_mode & 077) == 0;
}

std::vector<uint8_t> YabaiSA::encodeHandshakePacket() {
    return {0x01, 0x00, MINFWM_SA_OP_HANDSHAKE};
}

std::vector<uint8_t> YabaiSA::encodeMovePacket(uint32_t wid, int x, int y) {
    std::vector<uint8_t> body;
    body.reserve(1 + sizeof(wid) + sizeof(int32_t) * 2);
    body.push_back(MINFWM_SA_OP_WINDOW_MOVE);
    appendU32(body, wid);
    appendI32(body, x);
    appendI32(body, y);
    return finishPacket(std::move(body));
}

std::vector<uint8_t> YabaiSA::encodeFocusPacket(uint32_t wid) {
    if (!wid) return {};
    std::vector<uint8_t> body{MINFWM_SA_OP_WINDOW_FOCUS};
    appendU32(body, wid);
    return finishPacket(std::move(body));
}

std::vector<uint8_t> YabaiSA::encodeLayerPacket(uint32_t wid, int layer) {
    std::vector<uint8_t> body;
    body.reserve(1 + sizeof(wid) + sizeof(int32_t));
    body.push_back(MINFWM_SA_OP_WINDOW_LAYER);
    appendU32(body, wid);
    appendI32(body, layer);
    return finishPacket(std::move(body));
}

std::vector<uint8_t> YabaiSA::encodePinnedPacket(uint32_t wid, uint32_t ownerPid, bool pinned) {
    std::vector<uint8_t> body{MINFWM_SA_OP_PINNED_LEVEL};
    appendU32(body, wid);
    appendU32(body, ownerPid);
    body.push_back(pinned ? 1 : 0);
    return finishPacket(std::move(body));
}

bool YabaiSA::handshake() {
    m_persistentFd.reset();
    m_compatible = false;
    m_transformSupport = false;
    m_overviewSupport = false;
    m_nativeHandoffSupport = false;
    m_pinnedLevelSupport = false;
    m_windowFocusSupport = false;
    m_batchSupport = false;
    if (!isOwnedSocket()) return false;
    UniqueFd fd(connectTo(m_socketPath));
    if (!fd) return false;

    const std::vector<uint8_t> packet = encodeHandshakePacket();
    bool result = sendAll(fd.get(), packet.data(), packet.size());
    std::string version;
    uint8_t byte = 0;
    const Deadline deadline = Clock::now() + std::chrono::milliseconds(kTimeoutMilliseconds);
    if (result) {
        for (size_t i = 0; i < 64; ++i) {
            if (!receiveExact(fd.get(), &byte, 1, deadline)) {
                result = false;
                break;
            }
            if (byte == 0) break;
            version.push_back(static_cast<char>(byte));
        }
    }

    uint8_t attributes[sizeof(uint32_t)]{};
    if (result && (version.empty() || version.size() >= 64 ||
                   !receiveExact(fd.get(), attributes, sizeof(attributes), deadline))) {
        result = false;
    }

    if (result) {
        const uint32_t caps = static_cast<uint32_t>(attributes[0]) |
                              (static_cast<uint32_t>(attributes[1]) << 8) |
                              (static_cast<uint32_t>(attributes[2]) << 16) |
                              (static_cast<uint32_t>(attributes[3]) << 24);
        m_compatible = parseVersion(version);
        m_windowFocusSupport = m_compatible && (caps & MINFWM_SA_CAP_WINDOW_FOCUS) != 0;
        m_transformSupport = m_compatible &&
            (caps & MINFWM_SA_CAP_TRANSFORM) != 0 &&
            (caps & MINFWM_SA_CAP_LIFECYCLE_V2) != 0;
        m_overviewSupport = m_transformSupport && (caps & MINFWM_SA_CAP_OVERVIEW) != 0;
        m_nativeHandoffSupport = m_overviewSupport && (caps & MINFWM_SA_CAP_NATIVE_HANDOFF) != 0;
        m_pinnedLevelSupport = m_transformSupport && (caps & MINFWM_SA_CAP_PINNED_LEVELS) != 0;
        m_batchSupport = m_transformSupport && (caps & MINFWM_SA_CAP_BATCH) != 0;
    }
    return result && m_compatible;
}

bool YabaiSA::sendPacket(const std::vector<uint8_t>& packet, bool explicitAck) const {
    if (packet.size() < 3 || packet.size() > MINFWM_SA_SOCKET_BUFF_LEN) return false;
    for (int attempt = 0; attempt < 2; ++attempt) {
        bool reused = static_cast<bool>(m_persistentFd);
        if (reused) {
            pollfd pfd{m_persistentFd.get(), POLLIN, 0};
            if (poll(&pfd, 1, 0) > 0 &&
                (pfd.revents & (POLLIN | POLLHUP | POLLERR | POLLNVAL)) != 0) {
                m_persistentFd.reset();
                reused = false;
            }
        }
        if (!m_persistentFd) {
            if (!isOwnedSocket()) return false;
            m_persistentFd.reset(connectTo(m_socketPath));
            if (!m_persistentFd) return false;
        }

        if (!sendAll(m_persistentFd.get(), packet.data(), packet.size())) {
            m_persistentFd.reset();
            if (reused && attempt == 0) continue;
            return false;
        }

        const AckStatus status = receiveAckOrEof(m_persistentFd.get(), explicitAck);
        if (status == AckStatus::Ok) return true;
        if (status == AckStatus::Nack) return false;
        m_persistentFd.reset();
        if (reused && attempt == 0) continue;
        return false;
    }
    return false;
}

bool YabaiSA::moveWindow(uint32_t wid, int x, int y) const {
    return wid != 0 && m_compatible && sendPacket(encodeMovePacket(wid, x, y));
}

bool YabaiSA::focusWindow(uint32_t wid) const {
    return wid != 0 && m_windowFocusSupport && sendPacket(encodeFocusPacket(wid));
}

bool YabaiSA::setWindowLayer(uint32_t wid, int layer) const {
    return wid != 0 && m_compatible && sendPacket(encodeLayerPacket(wid, layer));
}

bool YabaiSA::setWindowPinned(uint32_t wid, bool pinned) const {
    return wid != 0 && m_pinnedLevelSupport &&
        sendPacket(encodePinnedPacket(wid, static_cast<uint32_t>(getpid()), pinned), true);
}

YabaiSABackend::YabaiSABackend(std::string socketPath, WindowPositionCheck check, bool experimentalNativeHandoff)
    : m_sa(std::move(socketPath)), m_checkPosition(std::move(check)), m_experimentalNativeHandoff(experimentalNativeHandoff) {}

std::vector<uint8_t> YabaiSA::encodeNativeNormalizationPacket(uint32_t wid, CGRect frame) {
    if (!wid || !std::isfinite(frame.origin.x) || !std::isfinite(frame.origin.y) ||
        !std::isfinite(frame.size.width) || !std::isfinite(frame.size.height) ||
        frame.size.width <= 0 || frame.size.height <= 0 || frame.size.width > 16000 || frame.size.height > 16000 ||
        std::abs(frame.origin.x) > 16000 || std::abs(frame.origin.y) > 16000) return {};
    std::vector<uint8_t> body{MINFWM_SA_OP_WINDOW_NORMALIZE};
    appendU32(body, wid);
    // Upstream PIP uses one quarter of the supplied width. Four native widths
    // therefore describe the unit-scale native frame in either toggle branch.
    for (float value : {static_cast<float>(frame.origin.x - frame.size.width * 3),
                       static_cast<float>(frame.origin.y), static_cast<float>(frame.size.width * 4),
                       static_cast<float>(frame.size.height)}) {
        uint32_t bits;
        std::memcpy(&bits, &value, sizeof(bits));
        appendU32(body, bits);
    }
    return finishPacket(std::move(body));
}

bool YabaiSA::normalizeNativeWindow(uint32_t wid, CGRect nativeFrame) const {
    const auto packet = encodeNativeNormalizationPacket(wid, nativeFrame);
    return supportsTransforms() && !packet.empty() && sendPacket(packet);
}

BackendResult YabaiSABackend::recoverNativePresentation(uint32_t wid, CGRect nativeFrame) {
    flushFrameBatch();
    if (m_transformOwners.contains(wid)) return {BackendCode::failed};
    const bool recovered = m_sa.normalizeNativeWindow(wid, nativeFrame) && m_checkPosition &&
        m_checkPosition(nullptr, wid, static_cast<int>(std::lround(nativeFrame.origin.x)), static_cast<int>(std::lround(nativeFrame.origin.y)));
    return {recovered ? BackendCode::ok : BackendCode::failed};
}

std::vector<uint8_t> YabaiSA::encodeNativeHandoffPacket(uint32_t wid, uint32_t owner, int x, int y) {
    std::vector<uint8_t> body{MINFWM_SA_OP_NATIVE_HANDOFF};
    appendU32(body, wid);
    appendU32(body, owner);
    appendI32(body, x);
    appendI32(body, y);
    return finishPacket(std::move(body));
}

bool YabaiSA::nativeHandoff(uint32_t wid, int x, int y) const {
    return wid && supportsNativeHandoff() &&
        sendPacket(encodeNativeHandoffPacket(wid, static_cast<uint32_t>(getpid()), x, y), true);
}

std::vector<uint8_t> YabaiSA::encodeOverviewPacket(uint32_t wid, uint32_t owner, int x, int y, uint32_t scale) {
    std::vector<uint8_t> body{MINFWM_SA_OP_OVERVIEW};
    appendU32(body, wid);
    appendU32(body, owner);
    appendI32(body, x);
    appendI32(body, y);
    appendU32(body, scale);
    return finishPacket(std::move(body));
}

bool YabaiSA::overviewWindow(uint32_t wid, int x, int y, uint32_t scale) const {
    return wid && supportsOverview() && scale >= 200 && scale <= 1000 &&
        sendPacket(encodeOverviewPacket(wid, static_cast<uint32_t>(getpid()), x, y, scale), true);
}

BackendResult YabaiSABackend::presentOverview(AXUIElementRef element, uint32_t wid, int x, int y, float scale) {
    return presentOverviewImpl(element, wid, x, y, scale, false);
}

BackendResult YabaiSABackend::presentOverviewPreservingTransform(AXUIElementRef element, uint32_t wid, int x, int y, float scale) {
    return presentOverviewImpl(element, wid, x, y, scale, true);
}

BackendResult YabaiSABackend::presentOverviewImpl(AXUIElementRef element, uint32_t wid, int x, int y, float scale, bool preserve) {
    if (!supportsOverview()) return {BackendCode::unsupported};
    if (!wid || x < -16000 || x > 16000 || y < -16000 || y > 16000 ||
        !std::isfinite(scale) || scale < 0.2f || scale > 1) return {BackendCode::failed};
    m_transformed.insert(wid); // A missing ACK can follow a successful server operation.
    m_transformOwners.insert(wid);
    const uint32_t scalePermille = static_cast<uint32_t>(std::lround(scale * 1000));
    if (m_inBatch) {
        m_batchEntries.push_back({wid, x, y, scalePermille});
        return {BackendCode::ok};
    }
    const bool ack = m_sa.overviewWindow(wid, x, y, scalePermille);
    const bool applied = preserve ? ack : (ack && m_checkPosition && m_checkPosition(element, wid, x, y));
    if (!applied && !preserve) (void)resetTransform(wid);
    return {applied ? BackendCode::ok : BackendCode::failed};
}

std::vector<uint8_t> YabaiSA::encodeTransformPacket(uint32_t wid, uint32_t ownerPid, int x, int y) {
    std::vector<uint8_t> body{MINFWM_SA_OP_TRANSFORM};
    appendU32(body, wid);
    appendU32(body, ownerPid);
    appendI32(body, x);
    appendI32(body, y);
    return finishPacket(std::move(body));
}

std::vector<uint8_t> YabaiSA::encodeTransformBatchPacket(uint32_t ownerPid,
                                                         const std::vector<TransformBatchEntry>& entries) {
    if (entries.size() > (MINFWM_SA_SOCKET_BUFF_LEN - 7) / 16) return {};
    std::vector<uint8_t> body;
    body.reserve(1 + 4 + 2 + entries.size() * 16);
    body.push_back(MINFWM_SA_OP_TRANSFORM_BATCH);
    appendU32(body, ownerPid);
    appendU16(body, static_cast<uint16_t>(entries.size()));
    for (const auto& entry : entries) {
        appendU32(body, entry.wid);
        appendI32(body, entry.x);
        appendI32(body, entry.y);
        appendU32(body, entry.scalePermille);
    }
    return finishPacket(std::move(body));
}

std::vector<uint8_t> YabaiSA::encodeResetTransformPacket(uint32_t wid, uint32_t ownerPid) {
    std::vector<uint8_t> body{MINFWM_SA_OP_RESET_TRANSFORM};
    appendU32(body, wid);
    appendU32(body, ownerPid);
    return finishPacket(std::move(body));
}

bool YabaiSA::transformWindow(uint32_t wid, int x, int y) const {
    return wid && supportsTransforms() &&
        sendPacket(encodeTransformPacket(wid, static_cast<uint32_t>(getpid()), x, y), true);
}

bool YabaiSA::transformBatch(const std::vector<TransformBatchEntry>& entries) const {
    if (!supportsBatch()) return false;
    if (entries.empty()) return true;
    constexpr size_t kMaxBatchEntries = (MINFWM_SA_SOCKET_BUFF_LEN - 7) / 16;
    const uint32_t ownerPid = static_cast<uint32_t>(getpid());
    for (size_t offset = 0; offset < entries.size(); offset += kMaxBatchEntries) {
        const size_t chunkSize = std::min(kMaxBatchEntries, entries.size() - offset);
        std::vector<TransformBatchEntry> chunk(entries.begin() + static_cast<std::ptrdiff_t>(offset),
                                               entries.begin() + static_cast<std::ptrdiff_t>(offset + chunkSize));
        const auto packet = encodeTransformBatchPacket(ownerPid, chunk);
        if (packet.empty() || !sendPacket(packet, true)) return false;
    }
    return true;
}

bool YabaiSA::resetTransform(uint32_t wid) const {
    return wid && supportsTransforms() &&
        sendPacket(encodeResetTransformPacket(wid, static_cast<uint32_t>(getpid())), true);
}

YabaiSABackend::~YabaiSABackend() {
    for (uint32_t wid : m_transformOwners) (void)m_sa.resetTransform(wid);
}

BackendResult YabaiSABackend::resetTransform(uint32_t wid) {
    flushFrameBatch();
    if (!m_transformOwners.contains(wid)) {
        m_transformed.erase(wid);
        return {BackendCode::ok};
    }
    const bool reset = m_sa.resetTransform(wid);
    traceWindow("sa.reset", wid, [&](auto& out) { out << " ack=" << reset; });
    if (!reset) return {BackendCode::failed};
    m_transformed.erase(wid);
    m_transformOwners.erase(wid);
    return {BackendCode::ok};
}

bool YabaiSABackend::initialize(bool allowAdministratorLoad) {
    const bool initiallyAvailable = m_sa.handshake();
    if (m_sa.supportsPinnedLevels()) return true;

    if (!allowAdministratorLoad) return initiallyAvailable;
    std::cout << "minfwm-sa: required capabilities missing; requesting administrator authorization to load SA"
              << std::endl;
    const auto loadResult = sa::requestAdministratorLoad();
    if (!loadResult.ok) {
        if (!loadResult.message.empty()) {
            std::cerr << "minfwm-sa: administrator load failed: " << loadResult.message << std::endl;
        }
        return initiallyAvailable;
    }
    for (int attempt = 0; attempt < 20; ++attempt) {
        if (m_sa.handshake() && m_sa.supportsPinnedLevels()) {
            std::cout << "minfwm-sa: scripting addition is ready" << std::endl;
            return true;
        }
        std::this_thread::sleep_for(std::chrono::milliseconds(250));
    }
    std::cerr << "minfwm-sa: load-sa finished, but required capabilities are still unavailable" << std::endl;
    return initiallyAvailable || m_sa.handshake();
}

void YabaiSABackend::beginFrameBatch() {
    if (!supportsBatch()) return;
    m_inBatch = true;
    m_batchEntries.clear();
    m_failedBatchWids.clear();
}

void YabaiSABackend::flushFrameBatch() {
    if (!m_inBatch || m_batchEntries.empty()) return;
    if (!m_sa.transformBatch(m_batchEntries)) {
        for (const auto& entry : m_batchEntries) {
            const bool ok = entry.scalePermille == 1000
                ? m_sa.transformWindow(entry.wid, entry.x, entry.y)
                : m_sa.overviewWindow(entry.wid, entry.x, entry.y, entry.scalePermille);
            if (!ok) {
                m_failedBatchWids.push_back(entry.wid);
            }
        }
    }
    m_batchEntries.clear();
}

void YabaiSABackend::endFrameBatch() {
    if (!m_inBatch) return;
    flushFrameBatch();
    m_inBatch = false;
}

std::vector<uint32_t> YabaiSABackend::consumeFailedBatchWids() {
    std::vector<uint32_t> failed;
    failed.swap(m_failedBatchWids);
    return failed;
}

BackendResult YabaiSABackend::move(AXUIElementRef element, uint32_t wid, int x, int y) {
    return move(element, wid, x, y, false);
}

BackendResult YabaiSABackend::move(AXUIElementRef element, uint32_t wid, int x, int y, bool preserveTransformOnFailure) {
    if (!available()) return {BackendCode::unavailable};
    if (usesTransforms()) {
        if (!wid || x < -16000 || x > 16000 || y < -16000 || y > 16000) return {BackendCode::failed};
        // Track before sending: a lost ACK may follow a successful transform.
        m_transformed.insert(wid);
        m_transformOwners.insert(wid);
        if (m_inBatch) {
            m_batchEntries.push_back({wid, x, y, 1000});
            return {BackendCode::ok};
        }
        traceWindow("sa.transform-request", wid, [&](auto& out) { out << " target=" << x << ',' << y << " preserve=" << (preserveTransformOnFailure ? 1 : 0); });
        const bool ack = m_sa.transformWindow(wid, x, y);
        const bool matched = ack && m_checkPosition && m_checkPosition(element, wid, x, y);
        const bool applied = ack && matched;
        const bool resetOnFailure = !preserveTransformOnFailure;
        traceWindow("sa.transform-result", wid, [&](auto& out) { out << " ack=" << ack << " checked=" << (ack && bool(m_checkPosition)) << " matched=" << matched << " reset_on_failure=" << (resetOnFailure ? 1 : 0); });
        if (!applied && resetOnFailure) (void)resetTransform(wid);
        return {applied ? BackendCode::ok : BackendCode::failed};
    }
    const bool moved = m_sa.moveWindow(wid, x, y) && m_checkPosition && m_checkPosition(element, wid, x, y);
    return {moved ? BackendCode::ok : BackendCode::failed};
}

BackendResult YabaiSABackend::movePreservingTransform(AXUIElementRef, uint32_t wid, int x, int y) {
    if (!available()) return {BackendCode::unavailable};
    if (!usesTransforms() || !wid) return {BackendCode::unsupported};
    if (x < -16000 || x > 16000 || y < -16000 || y > 16000) return {BackendCode::failed};
    m_transformed.insert(wid);
    m_transformOwners.insert(wid);
    if (m_inBatch) {
        m_batchEntries.push_back({wid, x, y, 1000});
        return {BackendCode::ok};
    }
    traceWindow("sa.transform-request", wid, [&](auto& out) { out << " target=" << x << ',' << y << " preserve=1"; });
    const bool ack = m_sa.transformWindow(wid, x, y);
    traceWindow("sa.transform-result", wid, [&](auto& out) { out << " ack=" << ack << " checked=0 matched=" << ack << " reset_on_failure=0"; });
    // A lost ACK may follow a successful operation. Retain ownership
    // and retry without exposing the app's independently clamped native frame.
    return {ack ? BackendCode::ok : BackendCode::failed};
}

BackendResult YabaiSABackend::focusWindow(uint32_t wid) {
    flushFrameBatch();
    return {m_sa.focusWindow(wid) ? BackendCode::ok : BackendCode::failed};
}

BackendResult YabaiSABackend::resize(AXUIElementRef, uint32_t, float, float) {
    return {BackendCode::unsupported};
}

BackendResult YabaiSABackend::moveNative(AXUIElementRef element, uint32_t wid, int x, int y) {
    flushFrameBatch();
    traceWindow("sa.native-request", wid, [&](auto& out) { out << " target=" << x << ',' << y << " transformed=" << hasTransform(wid) << " atomic=" << nativeMovePreservesLayer(); });
    if (!available() || !wid) return {BackendCode::unavailable};
    if (nativeMovePreservesLayer() && m_transformed.contains(wid)) {
        const bool handedOff = m_sa.nativeHandoff(wid, x, y) && m_checkPosition && m_checkPosition(element, wid, x, y);
        traceWindow("sa.handoff-result", wid, [&](auto& out) { out << " success=" << handedOff; });
        if (handedOff) m_transformed.erase(wid);
        else (void)resetTransform(wid);
        return {handedOff ? BackendCode::ok : BackendCode::failed};
    }
    // Move the native frame first. Resetting first would expose its old
    // position for one frame before moving the application under the pointer.
    const bool moved = m_sa.moveWindow(wid, x, y);
    const bool reset = nativeMovePreservesLayer() || resetTransform(wid).succeeded();
    const bool matched = moved && reset && m_checkPosition && m_checkPosition(element, wid, x, y);
    traceWindow("sa.native-result", wid, [&](auto& out) { out << " ack=" << moved << " reset=" << reset << " matched=" << matched; });
    return {matched ? BackendCode::ok : BackendCode::failed};
}

BackendResult YabaiSABackend::setLayer(AXUIElementRef, uint32_t wid, int layer) {
    if (!available()) return {BackendCode::unavailable};
    flushFrameBatch();
    return {m_sa.setWindowLayer(wid, layer) ? BackendCode::ok : BackendCode::failed};
}

BackendResult YabaiSABackend::setPinnedLayer(AXUIElementRef, uint32_t wid, bool alwaysOnTop) {
    if (!available()) return {BackendCode::unavailable};
    flushFrameBatch();
    return {m_sa.setWindowPinned(wid, alwaysOnTop) ? BackendCode::ok : BackendCode::failed};
}

BackendResult YabaiSABackend::setHidden(AXUIElementRef, uint32_t, bool) {
    return {BackendCode::unsupported};
}

BackendResult YabaiSABackend::restore(AXUIElementRef, uint32_t, int, int, float, float) {
    return {BackendCode::unsupported};
}

} // namespace minfwm
