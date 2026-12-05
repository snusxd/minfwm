#import "TrackpadInput.hpp"

#import <CoreGraphics/CoreGraphics.h>
#import <CoreFoundation/CoreFoundation.h>
#import <dispatch/dispatch.h>

#include <dlfcn.h>
#include <cmath>
#include <iostream>
#include <mutex>
#include <utility>

namespace minfwm {

namespace {

using MTDeviceRef = void*;

struct MTPoint {
    float x;
    float y;
};

struct MTVector {
    MTPoint position;
    MTPoint velocity;
};

struct MTTouch {
    int32_t frame;
    double timestamp;
    int32_t pathIndex;
    int32_t state;
    int32_t fingerId;
    int32_t handId;
    MTVector normalized;
    float zTotal;
    int32_t field9;
    float angle;
    float majorAxis;
    float minorAxis;
    MTVector absolute;
    int32_t field14;
    int32_t field15;
    float zDensity;
};

using ContactCallback = void (*)(MTDeviceRef, MTTouch*, size_t, double, size_t, void*);
using CreateDeviceList = CFArrayRef (*)();
using RegisterCallback = void (*)(MTDeviceRef, ContactCallback, void*);
using UnregisterCallback = void (*)(MTDeviceRef, ContactCallback);
using StartDevice = int32_t (*)(MTDeviceRef, int32_t);
using StopDevice = int32_t (*)(MTDeviceRef);
using GetSensorDimensions = int32_t (*)(MTDeviceRef, int*, int*);

constexpr int32_t kTouchMake = 3;
constexpr int32_t kTouching = 4;

} // namespace

struct TrackpadInput::Impl {
    struct SharedState {
        std::mutex mutex;
        bool running = false;
        Handler handler;
        bool active = false;
        size_t fingerCount = 0;
        bool pinching = false;
        MTPoint previousCentroid{};
        float previousRadius = 0.0f;
        float pinchStartRadius = 0.0f;
        bool flushScheduled = false;
        bool hasPendingActive = false;
        bool pendingDeactivate = false;
        core::Point pendingPan{};
        float pendingZoom = 0.0f;
        double pendingTimestamp = 0.0;
    };

    void* library = nullptr;
    CFArrayRef devices = nullptr;
    MTDeviceRef device = nullptr;
    RegisterCallback registerCallback = nullptr;
    UnregisterCallback unregisterCallback = nullptr;
    StopDevice stopDevice = nullptr;
    bool registered = false;
    std::shared_ptr<SharedState> state = std::make_shared<SharedState>();

    static void scheduleFlushLocked(const std::shared_ptr<SharedState>& shared) {
        if (shared->flushScheduled || (!shared->hasPendingActive && !shared->pendingDeactivate)) return;
        shared->flushScheduled = true;
        std::weak_ptr<SharedState> weakState = shared;
        dispatch_async(dispatch_get_main_queue(), ^{
            auto lockedState = weakState.lock();
            if (!lockedState) return;
            Handler handlerCopy;
            bool hasActive = false;
            bool deactivate = false;
            core::Point pan{};
            float zoom = 0.0f;
            double timestamp = 0.0;
            {
                std::lock_guard<std::mutex> lock(lockedState->mutex);
                lockedState->flushScheduled = false;
                if (!lockedState->running || !lockedState->handler) return;
                handlerCopy = lockedState->handler;
                hasActive = lockedState->hasPendingActive;
                deactivate = lockedState->pendingDeactivate;
                pan = lockedState->pendingPan;
                zoom = lockedState->pendingZoom;
                timestamp = lockedState->pendingTimestamp;
                lockedState->hasPendingActive = false;
                lockedState->pendingDeactivate = false;
                lockedState->pendingPan = {};
                lockedState->pendingZoom = 0.0f;
            }
            if (hasActive) handlerCopy(true, pan, zoom, timestamp);
            if (deactivate) handlerCopy(false, {}, 0.0f, timestamp);
        });
    }

    static void onContacts(MTDeviceRef, MTTouch* touches, size_t count, double frameTimestamp, size_t, void* context) {
        auto* self = static_cast<Impl*>(context);
        if (!self || !self->state) return;
        std::lock_guard<std::mutex> lock(self->state->mutex);
        auto& s = *self->state;
        if (!s.running || !s.handler) return;

        MTPoint centroid{};
        size_t activeCount = 0;
        double latestTimestamp = frameTimestamp;
        for (size_t index = 0; index < count; ++index) {
            const MTTouch& touch = touches[index];
            if (touch.state != kTouchMake && touch.state != kTouching) continue;
            centroid.x += touch.normalized.position.x;
            centroid.y += touch.normalized.position.y;
            if (touch.timestamp > 0.0 && std::isfinite(touch.timestamp)) {
                latestTimestamp = touch.timestamp;
            }
            ++activeCount;
        }

        if (activeCount != 3 && activeCount != 4) {
            if (s.active) {
                s.active = false;
                s.fingerCount = 0;
                s.pinching = false;
                s.pendingDeactivate = true;
                s.pendingTimestamp = latestTimestamp;
                scheduleFlushLocked(self->state);
            }
            return;
        }

        if (s.active && s.fingerCount != activeCount) {
            s.active = false;
            s.fingerCount = 0;
            s.pinching = false;
            s.pendingDeactivate = true;
            s.pendingTimestamp = latestTimestamp;
        }

        centroid.x /= static_cast<float>(activeCount);
        centroid.y /= static_cast<float>(activeCount);
        float squaredRadius = 0.0f;
        for (size_t index = 0; index < count; ++index) {
            const MTTouch& touch = touches[index];
            if (touch.state != kTouchMake && touch.state != kTouching) continue;
            const float dx = touch.normalized.position.x - centroid.x;
            const float dy = touch.normalized.position.y - centroid.y;
            squaredRadius += dx * dx + dy * dy;
        }
        const float radius = std::sqrt(squaredRadius / static_cast<float>(activeCount));
        if (!s.active) {
            s.active = true;
            s.fingerCount = activeCount;
            s.pinching = false;
            s.previousCentroid = centroid;
            s.previousRadius = radius;
            s.pinchStartRadius = radius;
            s.hasPendingActive = true;
            s.pendingTimestamp = latestTimestamp;
            scheduleFlushLocked(self->state);
            return;
        }

        const MTPoint previous = s.previousCentroid;
        s.previousCentroid = centroid;
        const float previousRadius = s.previousRadius;
        s.previousRadius = radius;
        if (s.fingerCount == 3) {
            const CGRect displayBounds = CGDisplayBounds(CGMainDisplayID());
            const core::Point delta{
                (centroid.x - previous.x) * static_cast<float>(displayBounds.size.width),
                (previous.y - centroid.y) * static_cast<float>(displayBounds.size.height),
            };
            if (delta.x != 0.0f || delta.y != 0.0f) {
                s.hasPendingActive = true;
                s.pendingPan.x += delta.x;
                s.pendingPan.y += delta.y;
                s.pendingTimestamp = latestTimestamp;
                scheduleFlushLocked(self->state);
            }
            return;
        }

        constexpr float kPinchActivationThreshold = 0.10f;
        constexpr float kZoomNoiseFloor = 0.001f;
        constexpr float kZoomSensitivity = 0.015f;
        bool pinchJustStarted = false;
        if (!s.pinching && s.pinchStartRadius > 0.0f && radius > 0.0f &&
            std::abs(radius / s.pinchStartRadius - 1.0f) >= kPinchActivationThreshold) {
            s.pinching = true;
            pinchJustStarted = true;
        }

        if (s.pinching) {
            float zoomDelta = 0.0f;
            if (previousRadius > 0.0f && radius > 0.0f) {
                const float logScale = pinchJustStarted ? std::log(radius / s.pinchStartRadius) :
                    std::log(radius / previousRadius);
                if (std::abs(logScale) >= kZoomNoiseFloor) zoomDelta = logScale / kZoomSensitivity;
            }
            s.hasPendingActive = true;
            s.pendingZoom += zoomDelta;
            s.pendingTimestamp = latestTimestamp;
            scheduleFlushLocked(self->state);
        }
    }
};

TrackpadInput::TrackpadInput() : m_impl(std::make_unique<Impl>()) {}

TrackpadInput::~TrackpadInput() {
    stop();
}

bool TrackpadInput::start(Handler handler) {
    if (!m_impl || m_impl->device) return m_impl && m_impl->device;
    {
        std::lock_guard<std::mutex> lock(m_impl->state->mutex);
        m_impl->state->handler = std::move(handler);
        m_impl->state->running = true;
    }
    m_impl->library = dlopen(
        "/System/Library/PrivateFrameworks/MultitouchSupport.framework/MultitouchSupport", RTLD_NOW | RTLD_LOCAL);
    if (!m_impl->library) {
        std::cerr << "TrackpadInput: MultitouchSupport unavailable; three-finger gestures disabled" << std::endl;
        return false;
    }

    const auto createDeviceList = reinterpret_cast<CreateDeviceList>(dlsym(m_impl->library, "MTDeviceCreateList"));
    m_impl->registerCallback = reinterpret_cast<RegisterCallback>(
        dlsym(m_impl->library, "MTRegisterContactFrameCallbackWithRefcon"));
    m_impl->unregisterCallback = reinterpret_cast<UnregisterCallback>(
        dlsym(m_impl->library, "MTUnregisterContactFrameCallback"));
    const auto startDevice = reinterpret_cast<StartDevice>(dlsym(m_impl->library, "MTDeviceStart"));
    m_impl->stopDevice = reinterpret_cast<StopDevice>(dlsym(m_impl->library, "MTDeviceStop"));
    const auto getSensorDimensions = reinterpret_cast<GetSensorDimensions>(
        dlsym(m_impl->library, "MTDeviceGetSensorSurfaceDimensions"));
    if (!createDeviceList || !m_impl->registerCallback || !m_impl->unregisterCallback ||
        !startDevice || !m_impl->stopDevice) {
        std::cerr << "TrackpadInput: required MultitouchSupport symbols unavailable" << std::endl;
        stop();
        return false;
    }

    m_impl->devices = createDeviceList();
    if (!m_impl->devices) {
        std::cerr << "TrackpadInput: no multitouch devices found" << std::endl;
        stop();
        return false;
    }

    const CFIndex deviceCount = CFArrayGetCount(m_impl->devices);
    for (CFIndex index = 0; index < deviceCount; ++index) {
        auto candidate = const_cast<void*>(CFArrayGetValueAtIndex(m_impl->devices, index));
        if (!candidate) continue;
        if (getSensorDimensions) {
            int width = 0;
            int height = 0;
            if (getSensorDimensions(candidate, &width, &height) != 0 || width < 10 || height < 10) continue;
        }
        m_impl->device = candidate;
        break;
    }

    if (!m_impl->device) {
        std::cerr << "TrackpadInput: no trackpad device found" << std::endl;
        stop();
        return false;
    }

    m_impl->registerCallback(m_impl->device, Impl::onContacts, m_impl.get());
    m_impl->registered = true;
    if (startDevice(m_impl->device, 0) != 0) {
        std::cerr << "TrackpadInput: failed to start multitouch device" << std::endl;
        stop();
        return false;
    }
    std::cout << "TrackpadInput: listening for three-finger pan and four-finger pinch" << std::endl;
    return true;
}

void TrackpadInput::stop() {
    if (!m_impl) return;
    if (m_impl->state) {
        std::lock_guard<std::mutex> lock(m_impl->state->mutex);
        m_impl->state->running = false;
        m_impl->state->handler = {};
        m_impl->state->active = false;
        m_impl->state->fingerCount = 0;
        m_impl->state->pinching = false;
        m_impl->state->hasPendingActive = false;
        m_impl->state->pendingDeactivate = false;
        m_impl->state->pendingPan = {};
        m_impl->state->pendingZoom = 0.0f;
    }
    if (m_impl->device && m_impl->stopDevice) (void)m_impl->stopDevice(m_impl->device);
    if (m_impl->device && m_impl->registered && m_impl->unregisterCallback) {
        m_impl->unregisterCallback(m_impl->device, Impl::onContacts);
        m_impl->registered = false;
    }
    m_impl->device = nullptr;
    if (m_impl->devices) {
        CFRelease(m_impl->devices);
        m_impl->devices = nullptr;
    }
    if (m_impl->library) {
        dlclose(m_impl->library);
        m_impl->library = nullptr;
    }
}

} // namespace minfwm
