#include "WindowTrace.hpp"
#include "WindowManager.hpp"
#include "BookmarkFocus.hpp"
#include "CFRAII.hpp"
#include "ConfigManager.hpp"
#include "YabaiSA.hpp"
#include "../core/Visibility.hpp"
#include "../core/WindowOwnership.hpp"
#include "../core/WindowSpacePolicy.hpp"
#include "../core/OverviewPreviewPolicy.hpp"
#include "../core/OverviewZOrder.hpp"
#include "../core/WindowDrag.hpp"
#import <AppKit/AppKit.h>
#import <QuartzCore/QuartzCore.h>
#include <cmath>
#include <iostream>
#include <stdexcept>
#include <algorithm>
#include <cstdlib>
#include <limits>
#include <sys/stat.h>
#include <unistd.h>

namespace minfwm {

namespace {

bool readAXPoint(AXUIElementRef element, CGPoint& point) {
    CFRef<CFTypeRef> value;
    if (!element || AXUIElementCopyAttributeValue(element, kAXPositionAttribute, value.put()) != kAXErrorSuccess) {
        return false;
    }
    return value && CFGetTypeID(value.get()) == AXValueGetTypeID() &&
           AXValueGetType(static_cast<AXValueRef>(value.get())) == kAXValueTypeCGPoint &&
           AXValueGetValue(static_cast<AXValueRef>(value.get()), kAXValueTypeCGPoint, &point);
}

bool readAXSize(AXUIElementRef element, CGSize& size) {
    CFRef<CFTypeRef> value;
    if (!element || AXUIElementCopyAttributeValue(element, kAXSizeAttribute, value.put()) != kAXErrorSuccess) {
        return false;
    }
    return value && CFGetTypeID(value.get()) == AXValueGetTypeID() &&
           AXValueGetType(static_cast<AXValueRef>(value.get())) == kAXValueTypeCGSize &&
           AXValueGetValue(static_cast<AXValueRef>(value.get()), kAXValueTypeCGSize, &size);
}

bool traceWindowObserveEnabled() {
    static const bool enabled = [] {
        const auto* value = std::getenv("MINFWM_TRACE_WINDOW_OBSERVE");
        return value && *value && std::string_view(value) != "0";
    }();
    return enabled;
}

bool traceWindowInputEnabled() {
    static const bool enabled = std::getenv("MINFWM_TRACE_WINDOW_INPUT") != nullptr;
    return enabled;
}

bool traceOverviewEnabled() {
    static const bool enabled = std::getenv("MINFWM_TRACE_OVERVIEW") != nullptr;
    return enabled;
}

void traceWindowObservation(ClientWindow& window, const core::DisplayState& state, bool transformed, double now) {
    if (!windowTraceEnabled() || !traceWindowObserveEnabled() || now < window.traceObservationTime) return;
    window.traceObservationTime = now + 0.05;
    WindowTraceScope traceScope(window.traceGestureId);
    const auto native = readNativeWindowPresentation(window.wid());
    CGPoint axPoint{}; CGSize axSize{}; CGPoint serverPoint{};
    const bool axPositionOK = readAXPoint(window.ref(), axPoint);
    const bool axSizeOK = readAXSize(window.ref(), axSize);
    const bool serverOK = readWindowPosition(window.ref(), window.wid(), serverPoint);
    traceWindow("observe", window.wid(), [&](auto& out) {
        out << " ax_position_ok=" << axPositionOK << " ax_size_ok=" << axSizeOK << " ws_ok=" << serverOK
            << " ax=" << axPoint.x << ',' << axPoint.y << ',' << axSize.width << ',' << axSize.height
            << " ws=" << serverPoint.x << ',' << serverPoint.y << " native_ok=" << bool(native)
            << " tracked_transform=" << transformed
            << " cached=" << window.lastRenderedX << ',' << window.lastRenderedY << " native_preferred=" << window.preferNativePosition;
        traceRect(out, "model", window.virtualRect); traceRect(out, "projected", state.virtualToPhysical(window.virtualRect));
        if (native) out << " native=" << native->frame.origin.x << ',' << native->frame.origin.y
            << ',' << native->frame.size.width << ',' << native->frame.size.height
            << " transform=" << native->transform.a << ',' << native->transform.b << ',' << native->transform.c
            << ',' << native->transform.d << ',' << native->transform.tx << ',' << native->transform.ty;
    });
}

NSString* layoutSnapshotPath() {
    NSString* support = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support"];
    NSString* directory = [support stringByAppendingPathComponent:@"minfwm"];
    return [directory stringByAppendingPathComponent:@"layout.plist"];
}

bool numberValue(NSDictionary* dictionary, NSString* key, double& value) {
    id candidate = dictionary[key];
    if (![candidate isKindOfClass:[NSNumber class]]) return false;
    value = [candidate doubleValue];
    return std::isfinite(value);
}

bool isIgnoredDisplayName(NSString* name, const std::vector<std::string>& ignoredDisplays) {
    if (!name) return false;
    const char* value = name.UTF8String;
    if (!value) return false;
    return std::find(ignoredDisplays.begin(), ignoredDisplays.end(), value) != ignoredDisplays.end();
}

} // namespace

bool WindowManager::initialize(bool allowAdministratorLoad) {
    if (m_initialized) return true;
    traceWindow("session.start", 0, [&](auto& out) {
        out << " observe=" << (traceWindowObserveEnabled() ? "1" : "0")
            << " rect_order=x,y,w,h transform_order=a,b,c,d,tx,ty backend_codes=0:ok,1:unavailable,2:unsupported,3:failed";
    });

    std::cout << "WindowManager: Initializing public AX backend" << std::endl;
    ConfigManager::instance().load();
    m_activeSpaces = readActiveSpaceIds();
    const auto& ignoredDisplays = ConfigManager::instance().current().ignoredDisplays;
    m_displays.clear();
    m_ignoredDisplayIds.clear();
    m_connectedDisplayIds.clear();
    m_ignoredDisplayBounds.clear();
    const bool yabaiAvailable = m_yabaiBackend.initialize(allowAdministratorLoad);
    if (!yabaiAvailable || !m_yabaiBackend.usesTransforms() || !m_yabaiBackend.supportsPinnedLevels()) {
        std::cerr << "WindowManager: required minfwm Scripting Addition transform and pinned-level capabilities are unavailable"
                  << std::endl;
        return false;
    }

    for (NSScreen* screen in [NSScreen screens]) {
        NSDictionary* description = [screen deviceDescription];
        NSNumber* displayID = [description objectForKey:@"NSScreenNumber"];
        if (!displayID) continue;
        const int64_t id = [displayID longLongValue];
        m_connectedDisplayIds.insert(id);
        const float topOrigin = axTopOriginForScreen(screen);
        const NSRect frame = [screen frame];
        const core::Rect bounds{
            static_cast<float>(frame.origin.x),
            topOrigin,
            static_cast<float>(frame.size.width),
            static_cast<float>(frame.size.height),
        };
        if (isIgnoredDisplayName(screen.localizedName, ignoredDisplays)) {
            m_ignoredDisplayIds.insert(id);
            m_ignoredDisplayBounds.push_back(bounds);
            std::cout << "WindowManager: Ignoring display " << id << " ("
                      << screen.localizedName.UTF8String << ")" << std::endl;
            continue;
        }
        const NSRect usable = [screen visibleFrame];
        const core::Rect usableBounds{static_cast<float>(usable.origin.x),
            topOrigin + static_cast<float>(NSMaxY(frame) - NSMaxY(usable)),
            static_cast<float>(usable.size.width), static_cast<float>(usable.size.height)};
        m_displays.push_back(std::make_unique<Display>(
            id, bounds, WindowPool::yabaiWindowIdResolver(), usableBounds));
        std::cout << "WindowManager: Found display " << id << " ["
                  << frame.size.width << "x" << frame.size.height << "]" << std::endl;
    }

    if (m_displays.empty()) {
        std::cerr << "WindowManager: no displays available" << std::endl;
        return false;
    }

    restoreLayoutSnapshot();

    std::cout << "WindowManager: required Yabai SA backend enabled" << std::endl;
    std::cout << "WindowManager: absolute transforms enabled" << std::endl;
    std::cout << "WindowManager: pinned always-on-top enabled" << std::endl;
    m_initialized = true;
    requestFrame();
    return true;
}

void WindowManager::refreshDisplays() {
    if (!m_initialized) return;
    cancelOverviewSelection("displays-changed");
    // Drop canvases before adapting their physical coordinate systems. Parked
    // originals will resume through the ordinary rendering path below.
    m_overviewPreviews.reset();

    const auto& ignoredDisplays = ConfigManager::instance().current().ignoredDisplays;
    m_ignoredDisplayIds.clear();
    m_connectedDisplayIds.clear();
    m_ignoredDisplayBounds.clear();

    std::size_t added = 0;
    std::size_t updated = 0;
    for (NSScreen* screen in NSScreen.screens) {
        NSDictionary* description = [screen deviceDescription];
        NSNumber* displayID = description[@"NSScreenNumber"];
        if (!displayID) continue;
        const bool ignored = isIgnoredDisplayName(screen.localizedName, ignoredDisplays);

        const int64_t id = displayID.longLongValue;
        m_connectedDisplayIds.insert(id);
        const float topOrigin = axTopOriginForScreen(screen);
        const NSRect frame = screen.frame;
        const core::Rect bounds{static_cast<float>(frame.origin.x), topOrigin,
                                static_cast<float>(frame.size.width), static_cast<float>(frame.size.height)};
        if (ignored) {
            m_ignoredDisplayIds.insert(id);
            m_ignoredDisplayBounds.push_back(bounds);
        }
        const NSRect usable = screen.visibleFrame;
        const core::Rect usableBounds{
            static_cast<float>(usable.origin.x),
            topOrigin + static_cast<float>(NSMaxY(frame) - NSMaxY(usable)),
            static_cast<float>(usable.size.width), static_cast<float>(usable.size.height)};

        if (Display* display = displayById(id)) {
            if (display->updateScreen(bounds, usableBounds)) ++updated;
            continue;
        }
        if (ignored) continue;

        m_displays.push_back(std::make_unique<Display>(
            id, bounds, WindowPool::yabaiWindowIdResolver(), usableBounds));
        ++added;
        std::cout << "WindowManager: Added display " << id << " ["
                  << frame.size.width << "x" << frame.size.height << "]" << std::endl;
    }

    if (added || updated) {
        std::cout << "WindowManager: refreshed displays (added=" << added
                  << ", updated=" << updated << ")" << std::endl;
        updateWindows();
    }
    requestFrame();
}

void WindowManager::activeSpaceChanged() {
    if (!m_initialized) return;
    cancelOverviewSelection("space-changed");
    m_activeSpaces = readActiveSpaceIds();
    m_windowRefreshTime = 0;
    for (auto& display : m_displays) {
        for (const auto& window : display->windowPool().windows()) {
            if (!window || !window->ref()) continue;
            window->isFullScreen = isWindowFullScreen(window->ref());
            window->onActiveSpace = !window->wid() || isWindowOnActiveSpace(window->wid(), m_activeSpaces);
            if (!window->virtualCoordinatesInitialized || window->pinned) continue;
            m_renderer.invalidatePresentation(*window);
        }
    }
    updateWindows();
    requestFrame();
}

void WindowManager::refreshWindowSpaceState() {
    if (!m_initialized) return;
    m_activeSpaces = readActiveSpaceIds();
    for (auto& display : m_displays) {
        for (const auto& window : display->windowPool().windows()) {
            if (!window || !window->ref()) continue;
            window->isFullScreen = isWindowFullScreen(window->ref());
            window->onActiveSpace = !window->wid() || isWindowOnActiveSpace(window->wid(), m_activeSpaces);
        }
    }
    requestFrame();
}

Display& WindowManager::mainDisplay() {
    if (m_displays.empty()) {
        throw std::runtime_error("WindowManager: no display is initialized");
    }
    for (auto& display : m_displays) {
        if (!isIgnoredDisplay(display->id())) return *display;
    }
    return *m_displays.front();
}

Display* WindowManager::displayById(int64_t id) {
    for (auto& display : m_displays) {
        if (display->id() == id) return display.get();
    }
    return nullptr;
}

bool WindowManager::saveLayoutSnapshot(std::string& error) {
    if (!m_initialized) {
        error = "window manager is not initialized";
        return false;
    }
    if (m_nativeCommitPending) commitNativeInteraction();

    NSMutableArray* displays = [NSMutableArray arrayWithCapacity:m_displays.size()];
    NSMutableArray* windows = [NSMutableArray array];
    for (const auto& display : m_displays) {
        const core::Point camera = display->camera().position();
        if (!std::isfinite(camera.x) || !std::isfinite(camera.y)) continue;
        [displays addObject:@{@"id": @(display->id()), @"x": @(camera.x), @"y": @(camera.y)}];
        for (const auto& window : display->windowPool().windows()) {
            if (!window || !window->virtualCoordinatesInitialized || window->pid() <= 0 || window->wid() == 0) continue;
            const core::Rect rect = window->virtualRect;
            if (!std::isfinite(rect.x) || !std::isfinite(rect.y) ||
                !std::isfinite(rect.w) || !std::isfinite(rect.h) || rect.w <= 0 || rect.h <= 0) continue;
            [windows addObject:@{@"display": @(display->id()), @"pid": @(window->pid()),
                                 @"wid": @(window->wid()), @"x": @(rect.x), @"y": @(rect.y),
                                 @"w": @(rect.w), @"h": @(rect.h)}];
        }
    }

    NSDictionary* snapshot = @{@"version": @1, @"created": @([NSDate date].timeIntervalSince1970),
                               @"displays": displays, @"windows": windows};
    NSError* fileError = nil;
    NSString* path = layoutSnapshotPath();
    NSString* directory = [path stringByDeletingLastPathComponent];
    if (![[NSFileManager defaultManager] createDirectoryAtPath:directory
                                   withIntermediateDirectories:YES
                                                    attributes:@{NSFilePosixPermissions: @0700}
                                                         error:&fileError]) {
        const char* message = fileError.localizedDescription.UTF8String;
        error = message ? message : "could not create the layout snapshot directory";
        return false;
    }
    if (::chmod(directory.fileSystemRepresentation, S_IRWXU) != 0) {
        error = "could not secure the layout snapshot directory permissions";
        return false;
    }

    NSData* data = [NSPropertyListSerialization dataWithPropertyList:snapshot
                                                               format:NSPropertyListBinaryFormat_v1_0
                                                              options:0
                                                                error:&fileError];
    if (!data || ![data writeToFile:path options:NSDataWritingAtomic error:&fileError]) {
        const char* message = fileError.localizedDescription.UTF8String;
        error = message ? message : "could not write the layout snapshot";
        return false;
    }
    if (::chmod(path.fileSystemRepresentation, S_IRUSR | S_IWUSR) != 0) {
        error = "could not secure the layout snapshot file permissions";
        return false;
    }
    return true;
}

void WindowManager::restoreLayoutSnapshot() {
    NSString* path = layoutSnapshotPath();
    NSData* data = [NSData dataWithContentsOfFile:path];
    if (!data) return;

    id propertyList = [NSPropertyListSerialization propertyListWithData:data
                                                                 options:NSPropertyListImmutable
                                                                  format:nil
                                                                   error:nil];
    if (![propertyList isKindOfClass:[NSDictionary class]]) {
        std::cerr << "WindowManager: ignoring invalid layout snapshot" << std::endl;
        (void)[[NSFileManager defaultManager] removeItemAtPath:path error:nil];
        return;
    }

    NSDictionary* snapshot = (NSDictionary*)propertyList;
    double version = 0;
    double created = 0;
    if (!numberValue(snapshot, @"version", version) || version != 1 ||
        !numberValue(snapshot, @"created", created) ||
        std::abs([NSDate date].timeIntervalSince1970 - created) > 300.0) {
        std::cerr << "WindowManager: ignoring expired or unsupported layout snapshot" << std::endl;
        (void)[[NSFileManager defaultManager] removeItemAtPath:path error:nil];
        return;
    }

    id displayValues = snapshot[@"displays"];
    if ([displayValues isKindOfClass:[NSArray class]]) {
        for (id value in (NSArray*)displayValues) {
            if (![value isKindOfClass:[NSDictionary class]]) continue;
            NSDictionary* saved = (NSDictionary*)value;
            double displayId = 0, x = 0, y = 0;
            if (!numberValue(saved, @"id", displayId) || !numberValue(saved, @"x", x) ||
                !numberValue(saved, @"y", y) || displayId < 0 ||
                displayId >= std::ldexp(1.0, 63) || std::floor(displayId) != displayId ||
                std::abs(x) > std::numeric_limits<float>::max() ||
                std::abs(y) > std::numeric_limits<float>::max()) continue;
            if (Display* display = displayById(static_cast<int64_t>(displayId))) {
                (void)display->camera().setPosition(static_cast<float>(x), static_cast<float>(y));
            }
        }
    }

    id windowValues = snapshot[@"windows"];
    if ([windowValues isKindOfClass:[NSArray class]]) {
        for (id value in (NSArray*)windowValues) {
            if (![value isKindOfClass:[NSDictionary class]]) continue;
            NSDictionary* saved = (NSDictionary*)value;
            double displayId = 0, pid = 0, wid = 0, x = 0, y = 0, w = 0, h = 0;
            if (!numberValue(saved, @"display", displayId) || !numberValue(saved, @"pid", pid) ||
                !numberValue(saved, @"wid", wid) || !numberValue(saved, @"x", x) ||
                !numberValue(saved, @"y", y) || !numberValue(saved, @"w", w) ||
                !numberValue(saved, @"h", h) || displayId < 0 || pid <= 0 || wid <= 0 ||
                displayId >= std::ldexp(1.0, 63) || std::floor(displayId) != displayId ||
                pid > std::numeric_limits<pid_t>::max() || wid > std::numeric_limits<uint32_t>::max() ||
                std::floor(pid) != pid || std::floor(wid) != wid ||
                w <= 0 || h <= 0 || std::abs(x) > std::numeric_limits<float>::max() ||
                std::abs(y) > std::numeric_limits<float>::max() ||
                w > std::numeric_limits<float>::max() || h > std::numeric_limits<float>::max()) continue;
            const auto key = std::make_tuple(static_cast<int64_t>(displayId), static_cast<pid_t>(pid),
                                             static_cast<uint32_t>(wid));
            m_savedWindowLayouts[key] = SavedWindowLayout{
                core::Rect{static_cast<float>(x), static_cast<float>(y),
                           static_cast<float>(w), static_cast<float>(h)}};
        }
    }

    (void)[[NSFileManager defaultManager] removeItemAtPath:path error:nil];
    std::cout << "WindowManager: restored layout snapshot for " << m_savedWindowLayouts.size()
              << " windows" << std::endl;
}

void WindowManager::finishLayoutRestore() {
    m_savedWindowLayouts.clear();
}

Display& WindowManager::displayForPoint(core::Point point) {
    std::vector<core::DisplayGeometry> geometry;
    geometry.reserve(m_displays.size());
    for (const auto& display : m_displays) {
        if (!isIgnoredDisplay(display->id())) geometry.push_back(display->state().geometry());
    }
    if (const auto id = core::nearestDisplay(geometry, point)) {
        if (Display* display = displayById(*id)) return *display;
    }
    return mainDisplay();
}

bool WindowManager::isIgnoredDisplayAtPoint(core::Point point) const {
    for (const auto& bounds : m_ignoredDisplayBounds) {
        if (point.x >= bounds.x && point.x < bounds.right() &&
            point.y >= bounds.y && point.y < bounds.bottom()) {
            return true;
        }
    }
    return false;
}

bool WindowManager::isWindowOnIgnoredDisplay(AXUIElementRef window) const {
    CGPoint position{0.0, 0.0};
    CGSize size{0.0, 0.0};
    if (!readAXPoint(window, position) || !readAXSize(window, size)) return false;
    return isIgnoredDisplayAtPoint({static_cast<float>(position.x + size.width / 2.0),
                                    static_cast<float>(position.y + size.height / 2.0)});
}

void WindowManager::shutdown() {
    cancelOverviewSelection("shutdown");
    m_overviewPreviews.reset();
    if (!m_initialized) return;

    const auto config = ConfigManager::instance().snapshot();
    if (config.animationsEnabled) {
        struct ShutdownAnimation {
            std::shared_ptr<ClientWindow> window;
            float startX = 0.0f;
            float startY = 0.0f;
            float startScale = 1.0f;
            core::Rect targetRect{};
        };

        std::vector<ShutdownAnimation> animating;
        for (auto& display : m_displays) {
            const auto& state = display->state();
            for (const auto& window : display->windowPool().windows()) {
                if (!window || !window->ref() || !window->originalPhysicalRect) continue;
                if (m_hiddenApplications.contains(window->pid()) || window->applicationSuspended) continue;

                const core::Rect target = *window->originalPhysicalRect;
                float startX = target.x;
                float startY = target.y;
                float startScale = 1.0f;
                if (std::isfinite(window->lastRenderedX) && std::isfinite(window->lastRenderedY)) {
                    startX = window->lastRenderedX;
                    startY = window->lastRenderedY;
                    if (std::isfinite(window->lastRenderedScale) && window->lastRenderedScale > 0.01f) {
                        startScale = window->lastRenderedScale;
                    }
                } else {
                    const core::Rect projected = state.virtualToPhysical(window->virtualRect);
                    if (std::isfinite(projected.x) && std::isfinite(projected.y)) {
                        startX = projected.x;
                        startY = projected.y;
                    }
                    if (std::isfinite(state.scale()) && state.scale() > 0.01f) {
                        startScale = state.scale();
                    }
                }

                const float distance = std::hypot(target.x - startX, target.y - startY);
                if (distance > 1.0f || std::fabs(1.0f - startScale) > 0.005f) {
                    window->preferNativePosition = false;
                    animating.push_back(ShutdownAnimation{window, startX, startY, startScale, target});
                }
            }
        }

        if (!animating.empty()) {
            const double speed = std::max(0.1, static_cast<double>(config.animationSpeed));
            const double duration = std::clamp(0.24 / speed, 0.08, 0.6);
            const double startTime = CACurrentMediaTime();
            constexpr double frameStep = 1.0 / 120.0;

            while (true) {
                const double now = CACurrentMediaTime();
                const double progress = std::clamp((now - startTime) / duration, 0.0, 1.0);
                const float eased = 1.0f - std::pow(1.0f - static_cast<float>(progress), 3.0f);

                for (const auto& item : animating) {
                    const float x = item.startX + (item.targetRect.x - item.startX) * eased;
                    const float y = item.startY + (item.targetRect.y - item.startY) * eased;
                    const float scale = item.startScale + (1.0f - item.startScale) * eased;
                    const core::Rect rect{x, y, item.targetRect.w, item.targetRect.h};
                    if (std::fabs(scale - 1.0f) > 0.002f) {
                        (void)m_renderer.renderOverview(*item.window, rect, scale, now);
                    } else {
                        (void)m_renderer.render(*item.window, rect, now);
                    }
                }

                if (progress >= 1.0) break;
                CFRunLoopRunInMode(kCFRunLoopDefaultMode, frameStep, false);
            }
        }
    }

    for (auto& display : m_displays) {
        for (const auto& window : display->windowPool().windows()) {
            if (!window || !window->ref() || !window->originalPhysicalRect) continue;
            if (m_hiddenApplications.contains(window->pid()) || window->applicationSuspended) {
                (void)m_renderer.suspend(*window, CACurrentMediaTime());
                if (window->isLayerSet || window->pinnedLevelSet) {
                    (void)m_renderer.restoreLayer(*window);
                }
                continue;
            }
            if (!m_renderer.restore(*window, CACurrentMediaTime()).succeeded()) {
                std::cerr << "WindowManager: failed to restore window during shutdown (WID "
                          << window->wid() << ")" << std::endl;
            }
        }
    }
    m_isPanning = false;
    m_focusedWindow.reset();
    m_focusRefreshTime = 0;
    m_windowRefreshTime = 0;
    m_nativePointerHeld = false;
    m_nativeCommitPending = false;
    m_nativeCandidates.clear();
    m_draggedWindow.reset();
    m_dragStartVirtualRect.reset();
    m_nativeInteractions.clear();
    m_nativeWindow.reset();
    m_zoomRequest.reset();
    m_overviewExit.reset();
    m_overviewFocus.reset();
    m_lastFocusedWindow.reset();
    m_pendingBookmarkFocus.reset();
    m_pendingBookmarkFocusIndex = 0;
    m_temporaryFullscreenRequested = false;
    m_temporaryFullscreen.reset();
    m_zoomFrameTimes.clear();
    m_applicationNames.clear();
    m_hiddenApplications.clear();
    m_onscreenWindows.reset();
    m_overviewWindowOrders.clear();
    m_sessionWindowOrder.clear();
    m_overviewTrace = {};
    m_windowHitTestSnapshot.clear();
    m_savedWindowLayouts.clear();
    m_displays.clear();
    m_initialized = false;
}

NSScreen* WindowManager::screenForDisplay(int64_t displayId) const {
    for (NSScreen* screen in [NSScreen screens]) {
        NSNumber* number = [[screen deviceDescription] objectForKey:@"NSScreenNumber"];
        if (number && [number longLongValue] == displayId) return screen;
    }
    return nil;
}

bool WindowManager::isIgnoredDisplay(int64_t displayId) const {
    return m_ignoredDisplayIds.contains(displayId);
}

float WindowManager::axTopOriginForScreen(NSScreen* screen) const {
    NSScreen* primary = [[NSScreen screens] firstObject];
    if (!screen || !primary) return 0.0f;
    const NSRect primaryFrame = [primary frame];
    const NSRect frame = [screen frame];
    return static_cast<float>(primaryFrame.origin.y + primaryFrame.size.height -
                              frame.origin.y - frame.size.height);
}

Display& WindowManager::displayForWindow(AXUIElementRef window) {
    for (auto& display : m_displays) {
        if (display->windowPool().findWindowByAXRef(window)) return *display;
    }
    CGPoint position{0.0, 0.0};
    if (readAXPoint(window, position)) {
        return displayForPoint({static_cast<float>(position.x), static_cast<float>(position.y)});
    }
    return mainDisplay();
}

std::shared_ptr<ClientWindow> WindowManager::findWindow(AXUIElementRef element) const {
    for (auto& display : m_displays) {
        if (auto window = display->windowPool().findWindowByAXRef(element)) return window;
    }
    return nullptr;
}

bool WindowManager::toggleFocusedWindowPin() {
    if (m_temporaryFullscreen && !restoreTemporaryFullscreen()) return false;
    if (m_focusedWindow && isWindowOnIgnoredDisplay(m_focusedWindow.get())) return false;
    auto window = m_focusedWindow ? findWindow(m_focusedWindow.get()) : nullptr;
    if (!window) window = m_lastFocusedWindow.lock();
    if (!window || !window->virtualCoordinatesInitialized || !findWindow(window->ref())) return false;

    if (window->pinned) {
        window->pinned = false;
        window->pinnedAlwaysOnTop.reset();
        window->layerAttempted = false;
        if (window->isLayerSet || window->pinnedLevelSet) {
            (void)m_renderer.restoreLayer(*window);
        }
        window->lastRenderedX = std::numeric_limits<float>::quiet_NaN();
        window->lastRenderedY = std::numeric_limits<float>::quiet_NaN();
        if (AXUIElementPerformAction(window->ref(), kAXRaiseAction) != kAXErrorSuccess) {
            std::cerr << "WindowManager: could not raise unpinned window WID=" << window->wid() << std::endl;
        }
        std::cout << "WindowManager: unpinned window WID=" << window->wid() << std::endl;
        requestFrame();
        return true;
    }

    Display& display = displayForWindow(window->ref());
    const core::Rect physical = display.state().virtualToPhysical(window->virtualRect);
    window->preferNativePosition = core::frameFitsDisplay(physical, display.state().geometry().bounds) &&
        core::canUseNativePosition(physical, display.usableBounds());
    if (!m_renderer.releaseToNative(*window, physical, CACurrentMediaTime()).succeeded()) {
        std::cerr << "WindowManager: could not pin window WID=" << window->wid() << std::endl;
        return false;
    }
    window->pinned = true;
    window->pinnedAlwaysOnTop.reset();
    const auto config = ConfigManager::instance().snapshot();
    if (!m_renderer.setPinnedLayer(*window, config.pinsAlwaysOnTop).succeeded()) {
        window->pinLayerRetryTime = CACurrentMediaTime() + 1.0;
        std::cerr << "WindowManager: could not apply pinned window layer WID=" << window->wid() << std::endl;
    }
    if (AXUIElementPerformAction(window->ref(), kAXRaiseAction) != kAXErrorSuccess) {
        std::cerr << "WindowManager: could not raise pinned window WID=" << window->wid() << std::endl;
    }
    std::cout << "WindowManager: pinned window WID=" << window->wid() << std::endl;
    requestFrame();
    return true;
}

bool WindowManager::panCamera(Display& display, core::Point delta) {
    if (m_nativePointerHeld) return false;
    if (delta.x != 0 || delta.y != 0) m_temporaryFullscreenRequested = false;
    if ((delta.x != 0 || delta.y != 0) && m_temporaryFullscreen && !restoreTemporaryFullscreen()) return false;
    const bool moved = display.state().panCamera(delta);
    if (moved) requestFrame();
    return moved;
}

bool WindowManager::toggleTemporaryFullscreen() {
    // The event tap only queues intent; AX calls run in the frame loop.
    m_temporaryFullscreenRequested = true;
    m_focusRefreshTime = 0;
    requestFrame();
    return true;
}

bool WindowManager::applyTemporaryFullscreen() {
    if (m_focusedWindow && isWindowOnIgnoredDisplay(m_focusedWindow.get())) return false;
    auto window = m_focusedWindow ? findWindow(m_focusedWindow.get()) : nullptr;
    if (!window) window = m_lastFocusedWindow.lock();
    if (!window || !window->virtualCoordinatesInitialized || !window->wid() || window->pinned ||
        window->isHidden || window->isAXHidden || window->applicationSuspended ||
        overviewActive() || !findWindow(window->ref())) return false;

    if (m_temporaryFullscreen && m_temporaryFullscreen->window == window) {
        return restoreTemporaryFullscreen();
    }
    if (m_temporaryFullscreen && !restoreTemporaryFullscreen()) return false;

    Display& display = displayForWindow(window->ref());
    display.state().cancelCameraAnimation();
    const core::Rect originalRect = window->virtualRect;
    const double now = CACurrentMediaTime();
    const core::Rect physical = display.state().virtualToPhysical(originalRect);
    if (!m_renderer.releaseToNative(*window, physical, now).succeeded() ||
        !m_axBackend.maximize(window->ref()).succeeded()) {
        std::cerr << "WindowManager: system Fill unavailable or failed WID=" << window->wid() << std::endl;
        return false;
    }
    window->positionAnimation.reset();
    window->frameAnimation.reset();
    m_temporaryFullscreen = TemporaryFullscreen{window, originalRect};
    if (!m_renderer.setPinnedLayer(*window, true).succeeded()) {
        std::cerr << "WindowManager: temporary fullscreen layer will be retried WID=" << window->wid() << std::endl;
    }
    if (AXUIElementPerformAction(window->ref(), kAXRaiseAction) != kAXErrorSuccess) {
        std::cerr << "WindowManager: could not raise maximized window WID=" << window->wid() << std::endl;
    }
    return true;
}

bool WindowManager::restoreTemporaryFullscreen() {
    if (!m_temporaryFullscreen) return false;
    const auto saved = *m_temporaryFullscreen;
    if (!saved.window || !findWindow(saved.window->ref())) {
        m_temporaryFullscreen.reset();
        return false;
    }
    if (!m_renderer.setPinnedLayer(*saved.window, false).succeeded()) {
        std::cerr << "WindowManager: could not restore maximized window layer WID=" << saved.window->wid() << std::endl;
        return false;
    }
    saved.window->pinnedAlwaysOnTop.reset();
    saved.window->layerAttempted = false;
    saved.window->positionAnimation.reset();
    saved.window->frameAnimation = ClientWindow::FrameAnimation{
        saved.window->virtualRect, saved.originalRect, CACurrentMediaTime(), true};
    m_temporaryFullscreen.reset();
    return true;
}

void WindowManager::finishCameraPan(Display& display, bool snap) {
    auto& state = display.state();
    const ConfigSnapshot& config = ConfigManager::instance().current();
    if (!snap || state.overviewActive() || !config.snapEnabled) {
        state.cancelCameraPan();
        return;
    }
    std::vector<core::Rect> windows;
    for (const auto& window : display.windowPool().windows()) {
        if (!window || !window->virtualCoordinatesInitialized || window->pinned || window->isHidden ||
            window->applicationSuspended || window->needsGeometryRestore) continue;
        windows.push_back(window->virtualRect);
    }
    if (state.finishCameraPan(windows, config.snapThreshold / state.scale(),
                              config.snapHorizontalTuning, config.snapVerticalTuning) &&
        traceWindowInputEnabled()) {
        std::cout << "CAMERA_SNAP display=" << display.id() << " animated" << std::endl;
    }
    requestFrame();
}

void WindowManager::removeWindow(AXUIElementRef element) {
    if (auto window = findWindow(element)) {
        if (m_temporaryFullscreen && m_temporaryFullscreen->window == window) m_temporaryFullscreen.reset();
        (void)m_yabaiBackend.resetTransform(window->wid());
    }
    for (auto& display : m_displays) display->windowPool().removeWindow(element);
    requestFrame();
}

void WindowManager::removeWindowsForPid(pid_t pid) {
    m_applicationNames.erase(pid);
    m_hiddenApplications.erase(pid);
    for (auto& display : m_displays) {
        for (const auto& window : display->windowPool().windows()) {
            if (window->pid() == pid) (void)m_yabaiBackend.resetTransform(window->wid());
        }
    }
    for (auto& display : m_displays) display->windowPool().removeWindowsForPid(pid);
    requestFrame();
}

void WindowManager::adoptWindow(Display& display, const std::shared_ptr<ClientWindow>& window) {
    if (!window || window->virtualCoordinatesInitialized) return;
    window->isFullScreen = isWindowFullScreen(window->ref());
    if (window->isFullScreen) return;
    window->onActiveSpace = !window->wid() || isWindowOnActiveSpace(window->wid(), m_activeSpaces);
    if (!window->captureInitialGeometry()) return;
    // Newly created windows have native sizes even while the camera is zoomed.
    const auto origin = display.state().physicalToVirtual(core::Point{window->virtualRect.x, window->virtualRect.y});
    window->virtualRect.x = origin.x;
    window->virtualRect.y = origin.y;
    if (window->pid() > 0 && window->wid() != 0) {
        const auto key = std::make_tuple(display.id(), window->pid(), window->wid());
        if (const auto saved = m_savedWindowLayouts.find(key); saved != m_savedWindowLayouts.end()) {
            window->virtualRect = saved->second.rect;
            m_savedWindowLayouts.erase(saved);
        }
    }
    window->virtualCoordinatesInitialized = true;
    if (window->centerOnAdoption) {
        if (!window->isAuxiliaryWindow) centerWindow(window);
        window->centerOnAdoption = false;
    }
}

void WindowManager::setApplicationState(pid_t pid, std::string name, bool hidden) {
    m_applicationNames[pid] = std::move(name);
    if (hidden) {
        m_hiddenApplications.insert(pid);
    } else {
        m_hiddenApplications.erase(pid);
        m_activeSpaces = readActiveSpaceIds();
        for (auto& display : m_displays) {
            for (const auto& window : display->windowPool().windows()) {
                if (!window || window->pid() != pid || !window->ref()) continue;
                window->isFullScreen = isWindowFullScreen(window->ref());
                window->onActiveSpace = !window->wid() || isWindowOnActiveSpace(window->wid(), m_activeSpaces);
                m_renderer.invalidatePresentation(*window);
            }
        }
    }
    requestFrame();
}

void WindowManager::reconcileApplicationWindows(pid_t pid, const std::vector<AXUIElementRef>& liveWindows,
                                              const std::unordered_set<uint32_t>* liveSessionIds) {
    std::optional<std::unordered_set<uint32_t>> fetchedIds;
    if (!liveSessionIds) {
        fetchedIds = readSessionWindowIds();
        if (!fetchedIds) return; // A failed query is never evidence of destruction.
        liveSessionIds = &*fetchedIds;
    }
    for (auto& display : m_displays) {
        for (const auto& window : display->windowPool().removeUnlistedWindows(pid, liveWindows, liveSessionIds)) {
            (void)m_yabaiBackend.resetTransform(window->wid());
            std::erase(m_nativeCandidates, window);
            m_nativeInteractions.erase(window.get());
            m_nativeCommitPending = !m_nativeInteractions.empty();
            if (m_focusedWindow && CFEqual(m_focusedWindow.get(), window->ref())) m_focusedWindow.reset();
            std::cout << "WindowManager: removed closed AX window WID=" << window->wid() << std::endl;
        }
    }
    requestFrame();
}

bool WindowManager::isWhitelisted(const ClientWindow& window) const {
    const auto name = m_applicationNames.find(window.pid());
    if (name == m_applicationNames.end()) return false;
    for (const std::string& allowed : ConfigManager::instance().current().whitelist) {
        if (allowed == name->second) return true;
    }
    return false;
}

void WindowManager::refreshWindowSnapshot(double now) {
    m_windowRefreshTime = now + 0.25;
    m_activeSpaces = readActiveSpaceIds();
    if (auto visible = readOnscreenWindowSnapshot()) {
        std::unordered_set<uint32_t> ids;
        ids.reserve(visible->size());
        for (const auto& entry : *visible) ids.insert(entry.wid);
        m_onscreenWindows = std::move(ids);
        m_windowHitTestSnapshot = std::move(*visible);
    }
    const auto order = readFrontToBackWindowOrder();
    if (!order) return; // A failed query is never evidence of destruction.
    m_sessionWindowOrder = *order;
    std::unordered_set<uint32_t> liveIds;
    liveIds.reserve(m_sessionWindowOrder.size());
    for (const uint32_t wid : m_sessionWindowOrder) liveIds.insert(wid);
    for (auto& display : m_displays) {
        for (const auto& window : display->windowPool().removeMissingWindows(liveIds)) {
            (void)m_yabaiBackend.resetTransform(window->wid());
            std::erase(m_nativeCandidates, window);
            m_nativeInteractions.erase(window.get());
            m_nativeCommitPending = !m_nativeInteractions.empty();
            if (m_focusedWindow && CFEqual(m_focusedWindow.get(), window->ref())) m_focusedWindow.reset();
            std::cout << "WindowManager: removed missing window WID=" << window->wid() << std::endl;
        }
    }
}

bool WindowManager::updateNativeInteraction(const std::shared_ptr<ClientWindow>& window, double now) {
    const auto found = m_nativeInteractions.find(window.get());
    if (found == m_nativeInteractions.end()) return false;
    found->second.observationValid = false;
    Display* display = displayById(found->second.displayId);
    if (!display || display->windowPool().findWindowByWID(window->wid()) != window || window->pinned ||
        window->isHidden || window->applicationSuspended || m_hiddenApplications.contains(window->pid())) return true;
    WindowTraceScope scope(window->traceGestureId);
    if (window->ref()) traceWindowObservation(*window, display->state(), m_yabaiBackend.hasTransform(window->wid()), now);
    const auto presentation = m_readNativePresentation ? m_readNativePresentation(window->wid()) : std::nullopt;
    if (!presentation) {
        traceWindow("native.observe-failed", window->wid(), [](auto&) {});
        return true; // Never replace a failed read with a competing AX writer.
    }
    const core::Rect native{static_cast<float>(presentation->frame.origin.x), static_cast<float>(presentation->frame.origin.y),
        static_cast<float>(presentation->frame.size.width), static_cast<float>(presentation->frame.size.height)};
    if (!found->second.geometry) {
        found->second.geometry = core::NativeWindowInteraction::begin(native, found->second.canvas,
            found->second.visual, found->second.pointer, found->second.scale);
    }
    if (!found->second.geometry) return true;
    const auto adoptNativeFrame = [&]() -> bool {
        const auto adopted = display->state().physicalToVirtual(native);
        if (!std::isfinite(adopted.x) || !std::isfinite(adopted.y) ||
            !std::isfinite(adopted.w) || !std::isfinite(adopted.h) ||
            adopted.w <= 0 || adopted.h <= 0 ||
            !std::isfinite(adopted.right()) || !std::isfinite(adopted.bottom())) {
            return false;
        }
        window->virtualRect = adopted;
        return true;
    };
    const bool appKitTookOwnership = !found->second.nativeOwned &&
        !found->second.interceptedDrag &&
        display->state().scale() == 1 && m_yabaiBackend.hasTransform(window->wid()) &&
        isNativeIdentityPresentation(*presentation) &&
        (found->second.dragged || !nativePresentationMatches(*presentation, found->second.visual, found->second.scale));
    if (appKitTookOwnership) {
        const auto observed = found->second.geometry->observe(native, found->second.currentPointer, found->second.dragged);
        const bool movedAboveUsable = observed &&
            found->second.geometry->kind() == core::NativeWindowInteraction::Kind::move &&
            !core::canUseNativePosition(display->state().virtualToPhysical(*observed), display->usableBounds());
        if (movedAboveUsable) {
            found->second.interceptedDrag = true;
            window->virtualRect = *observed;
        } else {
            found->second.nativeMoved = found->second.geometry->kind() == core::NativeWindowInteraction::Kind::move;
            (void)m_yabaiBackend.resetTransform(window->wid());
            found->second.nativeOwned = true;
            if (!adoptNativeFrame()) return true;
            traceWindow("native.handoff-appkit", window->wid(), [&](auto& out) {
                traceRect(out, "native", native);
                traceRect(out, "model", window->virtualRect);
            });
        }
    } else if (found->second.nativeOwned) {
        const auto observed = found->second.geometry->observe(native, found->second.currentPointer, found->second.dragged);
        if (found->second.geometry->kind() == core::NativeWindowInteraction::Kind::move) {
            found->second.nativeMoved = true;
        }
        if (observed && found->second.geometry->kind() == core::NativeWindowInteraction::Kind::move &&
            !core::canUseNativePosition(display->state().virtualToPhysical(*observed), display->usableBounds())) {
            found->second.nativeOwned = false;
            found->second.interceptedDrag = true;
            window->virtualRect = *observed;
        } else {
            if (!adoptNativeFrame()) return true;
        }
    } else {
        if (found->second.interceptedDrag) found->second.geometry->latchMove();
        const auto model = found->second.geometry->observe(native, found->second.currentPointer, found->second.dragged);
        if (!model) return true;
        traceWindow("native.reconcile", window->wid(), [&](auto& out) {
            out << " kind=" << static_cast<int>(found->second.geometry->kind()) << " pointer=" << found->second.currentPointer.x << ',' << found->second.currentPointer.y;
            traceRect(out, "native", native); traceRect(out, "before", window->virtualRect); traceRect(out, "after", *model);
            const auto matrix = presentation->transform;
            out << " transform=" << matrix.a << ',' << matrix.b << ',' << matrix.c << ',' << matrix.d << ',' << matrix.tx << ',' << matrix.ty;
        });
        window->virtualRect = *model;
        if (!core::canUseNativePosition(display->state().virtualToPhysical(*model), display->usableBounds()) &&
            found->second.dragged &&
            found->second.geometry->kind() == core::NativeWindowInteraction::Kind::move) {
            found->second.interceptedDrag = true;
        }
    }
    if (found->second.nativeOwned && display->state().scale() == 1) {
        // Single-owner rule: once AppKit resets the transform and takes ownership,
        // never re-apply SLSSetWindowTransform during the gesture or on commit.
        found->second.observationValid = true;
        return true;
    }
    const auto physical = display->state().virtualToPhysical(window->virtualRect);
    if (!found->second.completeAt.has_value() && display->state().scale() == 1 && !found->second.interceptedDrag) {
        const bool originMatches = std::abs(physical.x - found->second.visual.x) <= 0.5f &&
            std::abs(physical.y - found->second.visual.y) <= 0.5f;
        const bool needsOriginUpdate = !originMatches &&
            found->second.geometry->kind() == core::NativeWindowInteraction::Kind::resize &&
            m_yabaiBackend.hasTransform(window->wid());
        if (!needsOriginUpdate) {
            found->second.observationValid = true;
            return true;
        }
    }
    const bool matches = nativePresentationMatches(*presentation, physical, display->state().scale());
    found->second.observationValid = m_renderer.presentNativeInteraction(
        *window, physical, display->state().scale(), matches, now).succeeded();
    return true;
}

void WindowManager::requestFrame() {
    m_frameDirtyCount = std::max(m_frameDirtyCount, std::max(2, static_cast<int>(m_displays.size()) + 1));
    if (m_frameWakeCallback) m_frameWakeCallback();
}

bool WindowManager::isAnimating() const {
    if (!m_cameraAnimatingDisplays.empty() || !m_zoomAnimatingDisplays.empty() || overviewReturning()) {
        return true;
    }
    for (const auto& display : m_displays) {
        for (const auto& window : display->windowPool().windows()) {
            if (window && (window->positionAnimation.has_value() || window->frameAnimation.has_value())) {
                return true;
            }
        }
    }
    return false;
}

bool WindowManager::needsFrame() const {
    if (m_frameDirtyCount > 0 || m_isPanning || m_draggedWindow != nullptr ||
        m_nativePointerHeld || m_nativeCommitPending ||
        m_zoomRequest.has_value() || m_overviewExit.has_value() ||
        m_overviewSelection.has_value() || m_temporaryFullscreenRequested ||
        isAnimating()) {
        return true;
    }
    for (const auto& display : m_displays) {
        if (display->state().overviewActive()) return true;
        for (const auto& window : display->windowPool().windows()) {
            if (!window || !window->virtualCoordinatesInitialized || window->applicationSuspended) continue;
            if (window->positionNeedsVerification) return true;
        }
    }
    return false;
}

void WindowManager::updateWindows(int64_t displayId) {
    if (!m_initialized || m_displays.empty()) return;
    const double now = CACurrentMediaTime();
    if (m_nativeCommitPending) commitNativeInteraction();
    const auto* zoomDisplay = m_zoomRequest ? displayById(m_zoomRequest->displayId) : nullptr;
    const bool enteringOverview = zoomDisplay && !zoomDisplay->state().overviewActive();
    const bool deferExpensiveQueries =
        m_isPanning || isAnimating() || (overviewActive() && !enteringOverview);
    if (enteringOverview || (!deferExpensiveQueries && now >= m_windowRefreshTime)) {
        refreshWindowSnapshot(now);
    }
    if (enteringOverview) {
        // Freeze the initial stacking order: parking removes originals from the
        // on-screen list, but must not reorder their cached thumbnails.
        m_overviewWindowOrders[zoomDisplay->id()] = m_sessionWindowOrder;
    }
    if (m_zoomRequest) {
        if (auto* display = displayById(m_zoomRequest->displayId)) {
            display->state().requestZoom(m_zoomRequest->delta, m_zoomRequest->anchor);
            if (traceWindowInputEnabled()) {
                std::cout << "ZOOM display=" << display->id() << " delta=" << m_zoomRequest->delta
                          << " active=" << display->state().overviewActive() << std::endl;
            }
        }
        m_zoomRequest.reset();
    }
    if (m_overviewExit) applyOverviewExit();
    // Focus queries cross into another process; they must not run on every
    // presentation frame (especially on high-refresh-rate displays).
    bool focusChanged = false;
    if (enteringOverview || (!deferExpensiveQueries && now >= m_focusRefreshTime)) {
        m_focusRefreshTime = now + 0.25;
        CFRef<AXUIElementRef> previousFocus = m_focusedWindow
            ? CFRef<AXUIElementRef>::retain(m_focusedWindow.get())
            : CFRef<AXUIElementRef>{};
        CFRef<AXUIElementRef> systemWide = CFRef<AXUIElementRef>::adopt(AXUIElementCreateSystemWide());
        CFRef<CFTypeRef> focusedApplication;
        CFRef<CFTypeRef> focusedValue;
        m_focusedWindow.reset();
        if (systemWide && AXUIElementCopyAttributeValue(systemWide.get(), kAXFocusedApplicationAttribute,
                                                        focusedApplication.put()) == kAXErrorSuccess &&
            focusedApplication && CFGetTypeID(focusedApplication.get()) == AXUIElementGetTypeID() &&
            AXUIElementCopyAttributeValue(static_cast<AXUIElementRef>(focusedApplication.get()),
                                         kAXFocusedWindowAttribute, focusedValue.put()) == kAXErrorSuccess &&
            focusedValue && CFGetTypeID(focusedValue.get()) == AXUIElementGetTypeID()) {
            m_focusedWindow = CFRef<AXUIElementRef>::retain(static_cast<AXUIElementRef>(focusedValue.get()));
            if (!overviewActive()) {
                if (auto focused = findWindow(m_focusedWindow.get()); focused && focused->virtualCoordinatesInitialized && focused->wid()) {
                    m_lastFocusedWindow = focused;
                }
            }
        }
        if (previousFocus && m_focusedWindow) {
            focusChanged = !CFEqual(previousFocus.get(), m_focusedWindow.get());
        } else {
            focusChanged = static_cast<bool>(previousFocus) != static_cast<bool>(m_focusedWindow);
        }
    }
    if (auto focused = m_focusedWindow ? findWindow(m_focusedWindow.get()) : nullptr;
        focused && focused->wid()) {
        core::promoteFocusedWindow(m_sessionWindowOrder, focused->wid());
        if (enteringOverview || focusChanged) {
            for (const auto& display : m_displays) {
                if ((enteringOverview && zoomDisplay && display->id() == zoomDisplay->id()) ||
                    (focusChanged && display->state().overviewActive())) {
                    core::promoteFocusedWindow(m_overviewWindowOrders[display->id()], focused->wid());
                }
            }
        }
    }

    if (m_temporaryFullscreenRequested) {
        m_temporaryFullscreenRequested = false;
        (void)applyTemporaryFullscreen();
    }
    const ConfigSnapshot& config = ConfigManager::instance().current();
    // A selection is one presentation attempt, never a focus retry loop. The
    // request holds weak ownership so closed windows cannot survive in a queue.
    auto selectionWindow = m_overviewSelection ? m_overviewSelection->window.lock() : nullptr;
    Display* selectionDisplay = m_overviewSelection ? displayById(m_overviewSelection->displayId) : nullptr;
    if (m_overviewSelection && (!selectionWindow || !selectionDisplay ||
        !config.overviewPreviews || config.rewindOnFocus || overviewReturning() ||
        !selectionDisplay->state().overviewActive() || isIgnoredDisplay(selectionDisplay->id()) ||
        now >= m_overviewSelection->expires || !selectionWindow->ref() || selectionWindow->pinned ||
        selectionWindow->isAXHidden || selectionWindow->applicationSuspended ||
        !selectionWindow->virtualCoordinatesInitialized || m_hiddenApplications.contains(selectionWindow->pid()) ||
        selectionDisplay->windowPool().findWindowByWID(m_overviewSelection->wid) != selectionWindow)) {
        cancelOverviewSelection("unavailable");
        selectionWindow.reset();
    }
    const bool processSelection = selectionWindow && (!displayId || displayId == selectionDisplay->id());
    bool selectionPresented = false;
    float selectionScale = 0;
    const core::VisibilityPolicy visibility(config.overscanBufferPx);
    const bool traceOverview = traceOverviewEnabled();
    std::size_t liveOverviewUpdates = 0;
    std::size_t previewFrames = 0;
    bool renderedOverview = false;

    core::Rect desktopBounds = m_displays.front()->state().geometry().bounds;
    for (const auto& display : m_displays) {
        const core::Rect bounds = display->state().geometry().bounds;
        const float left = std::min(desktopBounds.x, bounds.x);
        const float top = std::min(desktopBounds.y, bounds.y);
        const float right = std::max(desktopBounds.right(), bounds.right());
        const float bottom = std::max(desktopBounds.bottom(), bounds.bottom());
        desktopBounds = {left, top, right - left, bottom - top};
    }
    // Yabai moves a transformed window in global desktop coordinates. Park
    // windows beyond the complete desktop so a culled window cannot appear
    // on a neighbouring monitor whose physical coordinates overlap its canvas.
    const core::Point parkingPosition{desktopBounds.right() + 64.0f, desktopBounds.bottom() + 64.0f};
    const auto pendingBookmarkFocus = m_pendingBookmarkFocus.lock();
    std::shared_ptr<ClientWindow> presentedBookmarkFocus;

    for (auto& display : m_displays) {
        if (displayId && display->id() != displayId) continue;
        if (isIgnoredDisplay(display->id())) {
            (void)m_overviewPreviews.beginDisplay(display->id(), display->state().geometry().bounds,
                1, false, config.rewindOnFocus, now, m_overviewWindowOrders[display->id()]);
            m_overviewPreviews.endDisplay(display->id());
            // A reload can make an already managed display native. Release
            // every visible window before this canvas stops rendering it.
            const auto windows = display->windowPool().windows();
            const core::Rect usable = display->usableBounds();
            for (const auto& window : windows) {
                if (!window || !window->virtualCoordinatesInitialized ||
                    m_hiddenApplications.contains(window->pid())) continue;
                core::Rect physical = display->state().virtualToPhysical(window->virtualRect);
                physical.x = std::clamp(physical.x, usable.x, std::max(usable.x, usable.right() - physical.w));
                physical.y = std::clamp(physical.y, usable.y, std::max(usable.y, usable.bottom() - physical.h));
                (void)releaseWindowToIgnoredDisplay(window, physical);
            }
            continue;
        }
        double& previousFrame = m_zoomFrameTimes[display->id()];
        const double dt = previousFrame ? std::clamp(now - previousFrame, 0.0, 0.1) : 0.0;
        const core::Point cameraBefore = display->state().camera().position();
        const float scaleBefore = display->state().scale();
        display->state().advanceZoom(dt, config.animationSpeed, config.animationsEnabled);
        previousFrame = now;
        if (dt > 0.0) {
            const core::Point cameraAfter = display->state().camera().position();
            if (cameraAfter.x != cameraBefore.x || cameraAfter.y != cameraBefore.y) {
                m_cameraAnimatingDisplays.insert(display->id());
            } else {
                m_cameraAnimatingDisplays.erase(display->id());
            }
            const float scaleAfter = display->state().scale();
            if (std::abs(scaleAfter - scaleBefore) > 0.0001f || display->state().returning()) {
                m_zoomAnimatingDisplays.insert(display->id());
            } else {
                m_zoomAnimatingDisplays.erase(display->id());
            }
        }
        const core::DisplayState& state = display->state();
        const bool previewMode = m_overviewPreviews.beginDisplay(display->id(), state.geometry().bounds,
            state.scale(), config.overviewPreviews && m_connectedDisplayIds.contains(display->id()),
            config.rewindOnFocus, now, m_overviewWindowOrders[display->id()]);
        if (processSelection && display.get() == selectionDisplay && !previewMode) {
            cancelOverviewSelection("previews-unavailable");
            selectionWindow.reset();
        }
        renderedOverview = renderedOverview || state.overviewActive();
        bool overviewFailed = false;
        if (state.overviewActive() && m_overviewWindowOrders[display->id()].empty()) {
            m_overviewWindowOrders[display->id()] = m_sessionWindowOrder;
        }
        const auto& activeOrder = state.overviewActive() ? m_overviewWindowOrders[display->id()] : m_sessionWindowOrder;
        const auto& poolWindows = display->windowPool().windows();
        std::vector<uint32_t> poolWids;
        poolWids.reserve(poolWindows.size());
        for (const auto& candidate : poolWindows) poolWids.push_back(candidate ? candidate->wid() : 0);
        bool raiseRemainingLayers = false;
        m_yabaiBackend.beginFrameBatch();
        for (const std::size_t windowIndex : core::backToFrontIndices(poolWids, activeOrder)) {
            const auto& window = poolWindows[windowIndex];
            if (!window || !window->ref()) continue;
            const auto spaceAction = core::classifyWindowSpace(
                window->isFullScreen, !window->wid() || window->onActiveSpace);
            if (!core::shouldRenderOnSpace(spaceAction)) continue;
            if (updateNativeInteraction(window, now)) continue;
            if (window->pinned) {
                if ((focusChanged || !window->pinnedAlwaysOnTop ||
                     *window->pinnedAlwaysOnTop != config.pinsAlwaysOnTop) &&
                    now >= window->pinLayerRetryTime) {
                    if (!m_renderer.setPinnedLayer(*window, config.pinsAlwaysOnTop).succeeded()) {
                        window->pinLayerRetryTime = now + 1.0;
                    }
                }
                if (window == pendingBookmarkFocus &&
                    bookmarkFocusReadiness(true, false, window->isHidden, window->isAXHidden,
                                           window->applicationSuspended) == BookmarkFocusReadiness::ready) {
                    presentedBookmarkFocus = window;
                }
                continue;
            }
            if (m_hiddenApplications.contains(window->pid())) {
                if (window == pendingBookmarkFocus) {
                    if (traceWindowInputEnabled()) {
                        std::cout << "BOOKMARK focus-skip index=" << m_pendingBookmarkFocusIndex
                                  << " wid=" << window->wid() << " reason=application-hidden" << std::endl;
                    }
                    m_pendingBookmarkFocus.reset();
                    m_pendingBookmarkFocusIndex = 0;
                }
                if (!window->applicationSuspended) (void)m_renderer.suspend(*window, now);
                continue;
            }
            adoptWindow(*display, window);
            if (!window->virtualCoordinatesInitialized) continue;
            if (m_temporaryFullscreen && m_temporaryFullscreen->window == window) {
                // Keep the real WindowServer level above managed and native windows.
                // Reassert after native Fill or app activation changes window ordering.
                if (now >= m_temporaryFullscreen->layerRefreshTime) {
                    m_temporaryFullscreen->layerRefreshTime = now + 0.25;
                    if (!m_renderer.setPinnedLayer(*window, true).succeeded()) {
                        std::cerr << "WindowManager: could not maintain maximized window layer WID=" << window->wid() << std::endl;
                    }
                    if (AXUIElementPerformAction(window->ref(), kAXRaiseAction) != kAXErrorSuccess) {
                        std::cerr << "WindowManager: could not raise maximized window WID=" << window->wid() << std::endl;
                    }
                }
                // Native Fill owns the animation and frame until navigation restores it.
                CGPoint position{};
                CGSize size{};
                if (readAXPoint(window->ref(), position) && readAXSize(window->ref(), size)) {
                    (void)m_renderer.acceptNativeGeometry(*window,
                        {static_cast<float>(position.x), static_cast<float>(position.y),
                         static_cast<float>(size.width), static_cast<float>(size.height)}, state);
                }
                continue;
            }
            advanceWindowAnimation(*window, now, config.animationSpeed, config.animationsEnabled);
            const core::Rect physical = state.virtualToPhysical(window->virtualRect);
            const core::Rect displayBounds = state.geometry().bounds;
            const bool fullyOutsideDisplay = physical.right() <= displayBounds.x ||
                physical.x >= displayBounds.right() || physical.bottom() <= displayBounds.y ||
                physical.y >= displayBounds.bottom();
            const bool beingDragged = window == m_draggedWindow;
            if (beingDragged || (window->traceGestureId && now - window->lastProgrammaticMoveTime < 1)) {
                traceWindowObservation(*window, state, m_yabaiBackend.hasTransform(window->wid()), now);
            }
            if (fullyOutsideDisplay && !beingDragged) {
                (void)m_renderer.hide(*window, physical, displayBounds, now, parkingPosition);
                continue;
            }
            if (window->isAuxiliaryWindow && !window->isHidden && m_onscreenWindows &&
                !m_onscreenWindows->contains(window->wid())) {
                if (!window->applicationSuspended) (void)m_renderer.suspend(*window, now);
                continue;
            }
            if (!window->nativePresentationChecked && m_yabaiBackend.usesTransforms() && window->wid() &&
                m_onscreenWindows && m_onscreenWindows->contains(window->wid())) {
                window->nativePresentationChecked = true;
                if (!m_yabaiBackend.hasTransform(window->wid())) {
                    const auto native = readNativeWindowPresentation(window->wid());
                    if (native && needsNativePresentationRecovery(*native)) {
                        const bool recovered = m_yabaiBackend.recoverNativePresentation(window->wid(), native->frame).succeeded();
                        std::cout << "WindowManager: native presentation recovery WID=" << window->wid()
                                  << " result=" << (recovered ? "ok" : "failed") << std::endl;
                    }
                }
            }
            if (state.overviewActive()) {
                if (!window->wid()) continue;
                const bool focused = m_focusedWindow && CFEqual(window->ref(), m_focusedWindow.get());
                const bool previewEligible = previewMode && m_focusedWindow && window != m_overviewFocus &&
                    window != selectionWindow &&
                    core::overviewPreviewEligible({focused, isWhitelisted(*window), window->pinned,
                                                   beingDragged, window->isAuxiliaryWindow});
                if (previewEligible && m_overviewPreviews.ready(window, now) &&
                    m_renderer.parkForPreview(*window, parkingPosition, now).succeeded()) {
                    m_overviewPreviews.show(display->id(), window, physical);
                    ++previewFrames;
                    continue;
                }
                const float renderedScale = std::round(state.scale() * 1000) / 1000;
                if (window->isHidden || window->needsGeometryRestore ||
                    window->lastRenderedX != std::round(physical.x) ||
                    window->lastRenderedY != std::round(physical.y) ||
                    window->lastRenderedScale != renderedScale) ++liveOverviewUpdates;
                const bool wasLayerSet = window->isLayerSet;
                const auto overview = m_renderer.renderOverview(*window, physical, state.scale(), now);
                if (overview.succeeded() && !window->isHidden && !window->isAXHidden) {
                    if (raiseRemainingLayers && wasLayerSet) {
                        m_renderer.reassertLayer(*window);
                    } else if (!wasLayerSet && window->isLayerSet) {
                        raiseRemainingLayers = true;
                    }
                }
                if (window == selectionWindow) {
                    selectionScale = state.scale();
                    selectionPresented = overview.succeeded() && !window->isHidden && !window->isAXHidden &&
                        !window->applicationSuspended;
                    // Failed selection must not focus a parked original or
                    // reset the camera. Ordinary presentation can recover on
                    // a later frame, but this request has no automatic retry.
                    if (!selectionPresented) continue;
                }
                if (!overview.succeeded()) {
                    std::cerr << "WindowManager: overview failed WID=" << window->wid()
                              << " PID=" << window->pid() << " scale=" << state.scale()
                              << " code=" << static_cast<int>(overview.code) << std::endl;
                    overviewFailed = true;
                    break;
                }
                continue;
            }
            const bool focused = (m_focusedWindow && CFEqual(window->ref(), m_focusedWindow.get())) ||
                window == pendingBookmarkFocus;
            window->preferNativePosition = !beingDragged && core::shouldPreferNativePosition(
                physical, displayBounds, display->usableBounds());
            const bool protectedWindow = focused || isWhitelisted(*window);
            const bool shouldRender = beingDragged || protectedWindow ||
                visibility.shouldRender(window->virtualRect, state.viewport(), focused);

            if (!shouldRender) {
                (void)m_renderer.hide(*window, physical, displayBounds, now, parkingPosition);
                continue;
            }
            const bool wasLayerSet = window->isLayerSet;
            const BackendResult rendered = m_renderer.render(*window, physical, now);
            if (rendered.succeeded() && !window->isHidden && !window->isAXHidden) {
                if (raiseRemainingLayers && wasLayerSet) {
                    m_renderer.reassertLayer(*window);
                } else if (!wasLayerSet && window->isLayerSet) {
                    raiseRemainingLayers = true;
                }
            }
            if (window == pendingBookmarkFocus && rendered.succeeded() &&
                bookmarkFocusReadiness(true, false, window->isHidden, window->isAXHidden,
                                       window->applicationSuspended) == BookmarkFocusReadiness::ready) {
                presentedBookmarkFocus = window;
            }
        }
        if (overviewFailed) {
            std::cerr << "WindowManager: overview unavailable for a window; returning to native scale" << std::endl;
            display->state().resetZoom({state.geometry().bounds.x + state.geometry().bounds.w / 2,
                                        state.geometry().bounds.y + state.geometry().bounds.h / 2});
            (void)m_overviewPreviews.beginDisplay(display->id(), state.geometry().bounds, 1,
                false, config.rewindOnFocus, now, m_overviewWindowOrders[display->id()]);
            // Restore every already-scaled window in the same frame. The
            // ordinary renderer retains the transform/AX failure fallback.
            for (const auto& window : display->windowPool().windows()) {
                if (!window || !window->ref() || !window->virtualCoordinatesInitialized) continue;
                if (window->pinned) continue;
                if (window->applicationSuspended) continue;
                const auto physical = state.virtualToPhysical(window->virtualRect);
                const auto bounds = state.geometry().bounds;
                if (physical.right() <= bounds.x || physical.x >= bounds.right() ||
                    physical.bottom() <= bounds.y || physical.y >= bounds.bottom()) {
                    (void)m_renderer.hide(*window, physical, bounds, now, parkingPosition);
                    continue;
                }
                window->preferNativePosition = core::shouldPreferNativePosition(
                    physical, bounds, display->usableBounds());
                (void)m_renderer.render(*window, physical, now);
            }
        }
        m_yabaiBackend.endFrameBatch();
        const auto failedBatchWids = m_yabaiBackend.consumeFailedBatchWids();
        if (!failedBatchWids.empty()) {
            for (const uint32_t failedWid : failedBatchWids) {
                if (auto failedWindow = display->windowPool().findWindowByWID(failedWid)) {
                    m_renderer.invalidatePresentation(*failedWindow);
                }
            }
            requestFrame();
        }
        m_overviewPreviews.finishDisplay(display->id());
    }
    if (processSelection && m_overviewSelection) {
        if (selectionPresented && selectionWindow && selectionDisplay->state().overviewActive() &&
            !selectionDisplay->state().returning() && selectionDisplay->state().scale() == selectionScale &&
            !selectionWindow->isHidden && !selectionWindow->isAXHidden &&
            !selectionWindow->applicationSuspended && !m_hiddenApplications.contains(selectionWindow->pid())) {
            CFRef<AXUIElementRef> application = CFRef<AXUIElementRef>::adopt(
                AXUIElementCreateApplication(selectionWindow->pid()));
            NSRunningApplication* runningApplication =
                [NSRunningApplication runningApplicationWithProcessIdentifier:selectionWindow->pid()];
            const bool applicationActivated = [runningApplication activateWithOptions:0];
            const bool yabaiRequestSent = m_yabaiBackend.focusWindow(selectionWindow->wid()).succeeded();
            const bool accessibilityRequestAccepted = focusBookmarkWindow(application.get(), selectionWindow->ref());
            if (yabaiRequestSent || accessibilityRequestAccepted) {
                m_focusedWindow = CFRef<AXUIElementRef>::retain(selectionWindow->ref());
                m_lastFocusedWindow = selectionWindow;
                m_focusRefreshTime = now + 0.25;
                core::promoteFocusedWindow(m_sessionWindowOrder, selectionWindow->wid());
                core::promoteFocusedWindow(m_overviewWindowOrders[selectionDisplay->id()], selectionWindow->wid());
                std::cout << "OverviewPreview: selection-focused WID=" << selectionWindow->wid()
                          << " scale=" << selectionScale << " rewind=false scale-preserved=true"
                          << " app-activated=" << applicationActivated
                          << " yabai-sent=" << yabaiRequestSent
                          << " ax-accepted=" << accessibilityRequestAccepted << std::endl;
                m_overviewSelection.reset();
            } else {
                cancelOverviewSelection("focus-failed");
            }
        } else {
            cancelOverviewSelection("presentation-failed");
        }
    }
    if (m_overviewFocus && !overviewActive()) {
        const auto selected = std::exchange(m_overviewFocus, {});
        // Focus only after all presentation transforms have returned to 100%.
        NSRunningApplication* app = [NSRunningApplication runningApplicationWithProcessIdentifier:selected->pid()];
        [app activateWithOptions:NSApplicationActivateIgnoringOtherApps];
        if (AXUIElementPerformAction(selected->ref(), kAXRaiseAction) != kAXErrorSuccess) {
            std::cerr << "WindowManager: failed to raise overview selection" << std::endl;
        }
    }
    if (presentedBookmarkFocus && m_pendingBookmarkFocus.lock() == presentedBookmarkFocus) {
        const int index = m_pendingBookmarkFocusIndex;
        CFRef<AXUIElementRef> application = CFRef<AXUIElementRef>::adopt(
            AXUIElementCreateApplication(presentedBookmarkFocus->pid()));
        NSRunningApplication* runningApplication =
            [NSRunningApplication runningApplicationWithProcessIdentifier:presentedBookmarkFocus->pid()];
        [runningApplication activateWithOptions:NSApplicationActivateIgnoringOtherApps];
        const bool yabaiRequestSent = m_yabaiBackend.focusWindow(presentedBookmarkFocus->wid()).succeeded();
        const bool accessibilityRequestAccepted =
            focusBookmarkWindow(application.get(), presentedBookmarkFocus->ref());
        if (traceWindowInputEnabled()) {
            std::cout << "BOOKMARK focus index=" << index << " wid=" << presentedBookmarkFocus->wid()
                      << " yabai-sent=" << yabaiRequestSent
                      << " ax-accepted=" << accessibilityRequestAccepted << std::endl;
        }
        if (yabaiRequestSent || accessibilityRequestAccepted) {
            m_focusedWindow = CFRef<AXUIElementRef>::retain(presentedBookmarkFocus->ref());
        } else {
            std::cerr << "WindowManager: failed to focus presented bookmark window WID="
                      << presentedBookmarkFocus->wid() << std::endl;
        }
        m_pendingBookmarkFocus.reset();
        m_pendingBookmarkFocusIndex = 0;
    }
    if (traceOverview && renderedOverview) {
        auto& trace = m_overviewTrace;
        if (!trace.since) trace.since = now;
        const double seconds = CACurrentMediaTime() - now;
        trace.totalSeconds += seconds;
        trace.maxSeconds = std::max(trace.maxSeconds, seconds);
        trace.liveUpdates += liveOverviewUpdates;
        trace.previewFrames += previewFrames;
        ++trace.frames;
        if (now - trace.since >= 1) {
            const auto stats = m_overviewPreviews.stats();
            std::cout << "OVERVIEW frames=" << trace.frames
                      << " update-avg-ms=" << 1000 * trace.totalSeconds / trace.frames
                      << " update-max-ms=" << 1000 * trace.maxSeconds
                      << " live-updates=" << trace.liveUpdates
                      << " preview-draws=" << trace.previewFrames
                      << " images=" << stats.imageCount << " image-bytes=" << stats.imageBytes
                      << " captures=" << stats.captureCount << " capture-failures=" << stats.captureFailures
                      << std::endl;
            trace = {};
        }
    } else if (!renderedOverview) {
        m_overviewTrace = {};
    }
    if (m_frameDirtyCount > 0) --m_frameDirtyCount;
    if (!needsFrame()) m_zoomFrameTimes.clear();
}

void WindowManager::centerWindow(std::shared_ptr<ClientWindow> window) {
    if (!window || !window->virtualCoordinatesInitialized) return;
    Display& display = displayForWindow(window->ref());
    const core::Point target = core::windowOriginToCenterInUsableBounds(
        {window->virtualRect.w, window->virtualRect.h}, display.camera().position(),
        display.state().scale(), display.state().geometry().bounds, display.usableBounds());
    window->positionAnimation = ClientWindow::PositionAnimation{
        {window->virtualRect.x, window->virtualRect.y},
        target,
        CACurrentMediaTime()};
}

void WindowManager::advanceWindowAnimation(ClientWindow& window, double now, float speed, bool enabled) {
    if (window.frameAnimation) {
        const auto transition = *window.frameAnimation;
        const double duration = 0.36 / std::clamp(static_cast<double>(speed), 0.1, 10.0);
        const double t = enabled ? std::clamp((now - transition.startTime) / duration, 0.0, 1.0) : 1.0;
        const auto ease = [](double phase) {
            phase = std::clamp(phase, 0.0, 1.0);
            return phase * phase * phase * (10 + phase * (-15 + phase * 6));
        };
        const double horizontalProgress = ease(transition.verticalEdgesFirst ? t * 2 : t);
        const double verticalProgress = ease(transition.verticalEdgesFirst ? t * 2 - 1 : t);
        const auto interpolate = [](float from, float target, double progress) {
            return static_cast<float>(from + (target - from) * progress);
        };
        // Vertical edges (left/right) settle before horizontal edges (top/bottom).
        window.virtualRect = {interpolate(transition.from.x, transition.target.x, horizontalProgress),
                              interpolate(transition.from.y, transition.target.y, verticalProgress),
                              interpolate(transition.from.w, transition.target.w, horizontalProgress),
                              interpolate(transition.from.h, transition.target.h, verticalProgress)};
        // The ordinary renderer owns AX/SA failures and retries the final size.
        window.needsGeometryRestore = true;
        window.lastProgrammaticMoveTime = now;
        if (t == 1) {
            window.virtualRect = transition.target;
            window.frameAnimation.reset();
        }
        return;
    }
    if (!window.positionAnimation) return;
    auto& transition = *window.positionAnimation;
    if (!enabled) {
        window.virtualRect.x = transition.target.x;
        window.virtualRect.y = transition.target.y;
        window.lastProgrammaticMoveTime = now;
        window.positionAnimation.reset();
        return;
    }
    const double duration = 0.36 / std::clamp(static_cast<double>(speed), 0.1, 10.0);
    const double t = std::clamp((now - transition.startTime) / duration, 0.0, 1.0);
    const double progress = t * t * t * (10 + t * (-15 + t * 6));
    window.virtualRect.x = static_cast<float>(
        transition.from.x + (transition.target.x - transition.from.x) * progress);
    window.virtualRect.y = static_cast<float>(
        transition.from.y + (transition.target.y - transition.from.y) * progress);
    window.lastProgrammaticMoveTime = now;
    if (t == 1) {
        window.virtualRect.x = transition.target.x;
        window.virtualRect.y = transition.target.y;
        window.positionAnimation.reset();
    }
}

void WindowManager::centerCameraOnWindow(AXUIElementRef element) {
    m_focusedWindow = CFRef<AXUIElementRef>::retain(element);
    const auto window = findWindow(element);
    if (m_temporaryFullscreen && m_temporaryFullscreen->window == window) return;
    if (!overviewActive() && window && window->virtualCoordinatesInitialized && window->wid()) m_lastFocusedWindow = window;
    if (overviewActive() || m_nativePointerHeld || m_nativeCommitPending || m_isPanning || CACurrentMediaTime() < m_nativeCommitTime + 0.25) return;
    if (!window || !window->virtualCoordinatesInitialized) return;
    for (auto& display : m_displays) {
        if (!display->windowPool().findWindowByAXRef(element)) continue;
        display->state().animateCameraTo(core::cameraTargetToCenterRect(
            window->virtualRect, display->state().geometry().bounds, display->usableBounds()));
        requestFrame();
        return;
    }
}

void WindowManager::centerCameraToFocusedWindow() {
    if (m_focusedWindow && isWindowOnIgnoredDisplay(m_focusedWindow.get())) return;
    auto focused = m_focusedWindow ? findWindow(m_focusedWindow.get()) : nullptr;
    if (!focused) focused = m_lastFocusedWindow.lock();
    if (!focused) { requestFrame(); return; }

    if (m_temporaryFullscreen && m_temporaryFullscreen->window == focused) return;
    if (m_nativePointerHeld || m_nativeCommitPending || m_isPanning ||
        CACurrentMediaTime() < m_nativeCommitTime + 0.25) return;

    for (auto& display : m_displays) {
        if (display->windowPool().findWindowByAXRef(focused->ref()) != focused) continue;
        if (!focused->virtualCoordinatesInitialized) return;

        if (display->state().overviewActive()) {
            const core::Rect bounds = display->state().geometry().bounds;
            const core::Point target = core::cameraTargetToCenterRect(
                focused->virtualRect, bounds, display->usableBounds());
            m_focusedWindow = CFRef<AXUIElementRef>::retain(focused->ref());
            if (!display->state().beginReturn(target)) {
                display->state().resetZoom({bounds.x + bounds.w / 2.0f,
                                            bounds.y + bounds.h / 2.0f});
                display->state().animateCameraTo(target);
            }
            requestFrame();
            return;
        }

        centerCameraOnWindow(focused->ref());
        return;
    }
}

void WindowManager::centerFocusedWindowToCamera() {
    if (m_nativePointerHeld || m_nativeCommitPending || m_isPanning || overviewActive()) return;
    if (m_focusedWindow && isWindowOnIgnoredDisplay(m_focusedWindow.get())) return;
    auto window = m_focusedWindow ? findWindow(m_focusedWindow.get()) : nullptr;
    if (!window) window = m_lastFocusedWindow.lock();
    if (!window || !window->virtualCoordinatesInitialized || !findWindow(window->ref())) return;
    Display& display = displayForWindow(window->ref());
    centerWindow(window);
    updateWindows(display.id());
    requestFrame();
}

void WindowManager::saveBookmark(Display& display, int index) {
    const auto config = ConfigManager::instance().snapshot();
    std::shared_ptr<ClientWindow> focused;
    if (config.bookmarksSaveFocus) {
        // The presentation loop refreshes AX focus periodically. Query again
        // on the save key so a focus change just before the key press is not
        // lost behind that cache interval.
        CFRef<AXUIElementRef> systemWide = CFRef<AXUIElementRef>::adopt(AXUIElementCreateSystemWide());
        CFRef<CFTypeRef> focusedApplication;
        CFRef<CFTypeRef> focusedValue;
        const bool queriedFocus = systemWide &&
            AXUIElementCopyAttributeValue(systemWide.get(), kAXFocusedApplicationAttribute,
                                          focusedApplication.put()) == kAXErrorSuccess &&
            focusedApplication && CFGetTypeID(focusedApplication.get()) == AXUIElementGetTypeID() &&
            AXUIElementCopyAttributeValue(static_cast<AXUIElementRef>(focusedApplication.get()),
                                          kAXFocusedWindowAttribute, focusedValue.put()) == kAXErrorSuccess &&
            focusedValue && CFGetTypeID(focusedValue.get()) == AXUIElementGetTypeID();
        if (queriedFocus) {
            m_focusedWindow = CFRef<AXUIElementRef>::retain(static_cast<AXUIElementRef>(focusedValue.get()));
            focused = findWindow(m_focusedWindow.get());
            if (focused && focused->virtualCoordinatesInitialized && focused->wid()) {
                m_lastFocusedWindow = focused;
            }
        } else {
            if (m_focusedWindow) focused = findWindow(m_focusedWindow.get());
            if (!focused) focused = m_lastFocusedWindow.lock();
        }
    }
    if (std::getenv("MINFWM_TRACE_WINDOW_INPUT")) {
        std::cout << "BOOKMARK save index=" << index << " display=" << display.id()
                  << " save-focus=" << config.bookmarksSaveFocus
                  << " focused-wid=" << (focused ? focused->wid() : 0) << std::endl;
    }
    display.saveBookmark(index, std::move(focused), config.bookmarksSaveFocus);
}

void WindowManager::loadBookmark(Display& display, int index) {
    m_pendingBookmarkFocus.reset();
    m_pendingBookmarkFocusIndex = 0;
    auto focused = display.loadBookmark(index);
    if (std::getenv("MINFWM_TRACE_WINDOW_INPUT")) {
        std::cout << "BOOKMARK load index=" << index << " display=" << display.id()
                  << " focused-wid=" << (focused ? focused->wid() : 0) << std::endl;
    }
    if (!focused) { requestFrame(); return; }

    const bool managed = findWindow(focused->ref()) == focused;
    const bool applicationHidden = m_hiddenApplications.contains(focused->pid());
    const auto readiness = bookmarkFocusReadiness(managed, applicationHidden, focused->isHidden,
                                                  focused->isAXHidden, focused->applicationSuspended);
    if (readiness == BookmarkFocusReadiness::unavailable) {
        if (std::getenv("MINFWM_TRACE_WINDOW_INPUT")) {
            std::cout << "BOOKMARK focus-skip index=" << index << " wid=" << focused->wid()
                      << " managed=" << managed << " application-hidden=" << applicationHidden << std::endl;
        }
        return;
    }
    m_pendingBookmarkFocus = focused;
    m_pendingBookmarkFocusIndex = index;
    if (traceWindowInputEnabled()) {
        std::cout << "BOOKMARK focus-pending index=" << index << " wid=" << focused->wid()
                  << " window-hidden=" << focused->isHidden << " ax-hidden=" << focused->isAXHidden
                  << " application-suspended=" << focused->applicationSuspended << std::endl;
    }
    requestFrame();
}

bool WindowManager::moveWindowToDisplay(const std::shared_ptr<ClientWindow>& window, Display& target,
                                        core::Rect physical) {
    if (!window || !window->ref()) return false;
    Display* source = nullptr;
    for (auto& display : m_displays) {
        if (display->windowPool().findWindowByAXRef(window->ref()) == window) {
            source = display.get();
            break;
        }
    }
    if (!source) return false;
    if (source == &target) return m_renderer.acceptNativeGeometry(*window, physical, target.state());
    if (target.windowPool().findWindowByAXRef(window->ref()) ||
        (window->wid() != 0 && target.windowPool().findWindowByWID(window->wid()))) return false;
    if (!target.windowPool().addExistingWindow(window)) return false;
    if (!m_renderer.acceptNativeGeometry(*window, physical, target.state())) {
        target.windowPool().removeWindow(window->ref());
        return false;
    }
    source->windowPool().removeWindow(window->ref());
    std::cout << "WindowManager: moved window WID=" << window->wid()
              << " to display " << target.id() << std::endl;
    return true;
}

bool WindowManager::releaseWindowToIgnoredDisplay(const std::shared_ptr<ClientWindow>& window,
                                                   core::Rect physical) {
    if (!window || !window->ref()) return false;
    Display* source = nullptr;
    for (auto& display : m_displays) {
        if (display->windowPool().findWindowByAXRef(window->ref()) == window) {
            source = display.get();
            break;
        }
    }
    if (!source) return false;
    if (!m_renderer.releaseToNative(*window, physical, CACurrentMediaTime()).succeeded()) {
        window->lastRenderedX = std::numeric_limits<float>::quiet_NaN();
        window->lastRenderedY = std::numeric_limits<float>::quiet_NaN();
        return false;
    }
    source->windowPool().removeWindow(window->ref());
    std::cout << "WindowManager: released window WID=" << window->wid()
              << " to ignored display" << std::endl;
    return true;
}

void WindowManager::syncPhysicalToVirtual(AXUIElementRef element) {
    const auto window = findWindow(element);
    WindowTraceScope traceScope(window ? window->traceGestureId : 0);
    traceWindow("ax.sync", window ? window->wid() : 0, [&](auto& out) {
        out << " managed=" << (window && window == m_draggedWindow)
            << " native_held=" << m_nativePointerHeld << " native_commit=" << m_nativeCommitPending
            << " hidden=" << (window && window->isHidden) << " verify=" << (window && window->positionNeedsVerification)
            << " rejected=" << (window && bool(window->rejectedPosition)) << " panning=" << m_isPanning
            << " programmatic_age=" << (window ? CACurrentMediaTime() - window->lastProgrammaticMoveTime : 0);
    });
    if (overviewActive()) {
        traceWindow("ax.skip", window ? window->wid() : 0, [](auto& out) { out << " reason=overview"; });
        return; // Presentation scaling is never a native model resize.
    }
    if (window && window == m_draggedWindow) {
        traceWindow("ax.skip", window->wid(), [](auto& out) { out << " reason=managed-owner"; });
        return;
    }
    if (m_nativePointerHeld || m_nativeCommitPending || (window && m_nativeInteractions.contains(window.get()))) {
        traceWindow("ax.defer", window ? window->wid() : 0, [](auto& out) { out << " reason=native-owner"; });
        return;
    }
    if (isWindowOnIgnoredDisplay(element) && !window) return;
    if (element) {
        const bool fullScreen = isWindowFullScreen(element);
        const bool onActive = !window || !window->wid() || isWindowOnActiveSpace(window->wid(), m_activeSpaces);
        if (window) {
            window->isFullScreen = fullScreen;
            window->onActiveSpace = onActive;
        }
        const auto spaceAction = core::classifyWindowSpace(fullScreen, onActive);
        if (!core::shouldSyncPhysicalToVirtual(spaceAction)) {
            traceWindow("ax.skip", window ? window->wid() : 0, [](auto& out) { out << " reason=space-or-fullscreen"; });
            return;
        }
    }
    if (!window || window->isHidden || window->needsGeometryRestore || window->positionNeedsVerification ||
        window->rejectedPosition || m_isPanning || window->positionAnimation || window->frameAnimation) {
        traceWindow("ax.skip", window ? window->wid() : 0, [&](auto& out) {
            out << " reason=guard restore=" << (window && window->needsGeometryRestore)
                << " position_animation=" << (window && bool(window->positionAnimation))
                << " frame_animation=" << (window && bool(window->frameAnimation));
        });
        return;
    }
    if (CACurrentMediaTime() - window->lastProgrammaticMoveTime < 0.25) {
        traceWindow("ax.skip", window->wid(), [](auto& out) { out << " reason=programmatic-grace"; });
        return;
    }

    for (auto& display : m_displays) {
        if (!display->windowPool().findWindowByAXRef(element)) continue;
        if (!window->virtualCoordinatesInitialized) {
            adoptWindow(*display, window);
            return;
        }
        CGPoint position{0.0, 0.0};
        if (!readWindowPosition(element, m_yabaiBackend.usesTransforms() ? window->wid() : 0, position)) return;
        CGSize size{0.0, 0.0};
        core::Rect physical{static_cast<float>(position.x), static_cast<float>(position.y), window->virtualRect.w, window->virtualRect.h};
        if (readAXSize(element, size) && std::isfinite(size.width) && std::isfinite(size.height) &&
            size.width > 0 && size.height > 0) {
            physical.w = static_cast<float>(size.width);
            physical.h = static_cast<float>(size.height);
        }
        bool transformed = m_yabaiBackend.hasTransform(window->wid());
        if (transformed) {
            if (const auto native = m_readNativePresentation ? m_readNativePresentation(window->wid()) : std::nullopt;
                native && isNativeIdentityPresentation(*native)) {
                (void)m_yabaiBackend.resetTransform(window->wid());
                transformed = false;
                physical.x = static_cast<float>(native->frame.origin.x);
                physical.y = static_cast<float>(native->frame.origin.y);
            }
        }
        (void)m_renderer.acceptApplicationGeometry(*window, physical, display->state(), transformed);
        requestFrame();
        return;
    }
}


bool WindowManager::requestOverviewZoom(core::Point pointer, float delta) {
    if (!m_initialized || !m_yabaiBackend.supportsOverview() || m_nativePointerHeld || overviewReturning() ||
        !std::isfinite(delta) || !std::isfinite(pointer.x) || !std::isfinite(pointer.y) ||
        isIgnoredDisplayAtPoint(pointer)) return false;
    m_temporaryFullscreenRequested = false;
    if (m_temporaryFullscreen && !restoreTemporaryFullscreen()) return false;
    if (ConfigManager::instance().snapshot().invertZoomScrollDirection) delta = -delta;
    const auto id = displayForPoint(pointer).id();
    if (m_zoomRequest && m_zoomRequest->displayId == id) delta += m_zoomRequest->delta;
    m_zoomRequest = ZoomRequest{id, pointer, std::clamp(delta, -1000.0f, 1000.0f)};
    flushNativeInteractionForPan();
    requestFrame();
    return true;
}

bool WindowManager::overviewActive() const {
    if (m_zoomRequest || m_overviewExit) return true;
    for (const auto& display : m_displays) {
        if (display->state().overviewActive()) return true;
        for (const auto& window : display->windowPool().windows()) {
            if (window && window->overviewPresented) return true;
        }
    }
    return false;
}

bool WindowManager::overviewReturning() const {
    for (const auto& display : m_displays) if (display->state().returning()) return true;
    return false;
}

void WindowManager::exitOverview(core::Point pointer, bool selectWindow) {
    cancelOverviewSelection("overview-exit");
    if (overviewActive() && !overviewReturning()) m_overviewExit = OverviewExit{pointer, selectWindow};
    requestFrame();
}

bool WindowManager::selectOverviewPreview(core::Point pointer) {
    if (!m_initialized || !overviewActive() || overviewReturning() || m_nativePointerHeld ||
        isIgnoredDisplayAtPoint(pointer)) return false;
    const auto config = ConfigManager::instance().snapshot();
    if (config.rewindOnFocus || !config.overviewPreviews) return false;
    auto selected = m_overviewPreviews.hitTest(pointer);
    if (!selected || windowAtPoint(pointer, true) != selected) return false;
    cancelOverviewSelection("superseded");
    auto& display = displayForPoint(pointer);
    m_overviewSelection = OverviewSelection{selected, display.id(), selected->wid(), CACurrentMediaTime() + 1};
    // A just-finished native drag commits before this selection is rendered.
    // Consume the selecting click, including its drag/up tail. Rendering and
    // cross-process focus operations run only in updateWindows, never the tap.
    requestFrame();
    return true;
}

void WindowManager::cancelOverviewSelection(const char* reason) {
    if (!m_overviewSelection) return;
    const auto* display = displayById(m_overviewSelection->displayId);
    std::cout << "OverviewPreview: selection-cancelled WID=" << m_overviewSelection->wid
              << " scale=" << (display ? display->state().scale() : 0)
              << " reason=" << reason << std::endl;
    m_overviewSelection.reset();
}

std::shared_ptr<ClientWindow> WindowManager::windowAtPoint(core::Point pointer, bool verifyPreview) const {
    auto windows = CFRef<CFArrayRef>::adopt(CGWindowListCopyWindowInfo(kCGWindowListOptionOnScreenOnly, kCGNullWindowID));
    for (CFIndex i = 0; windows && i < CFArrayGetCount(windows.get()); ++i) {
        auto info = static_cast<CFDictionaryRef>(CFArrayGetValueAtIndex(windows.get(), i));
        if (!info || CFGetTypeID(info) != CFDictionaryGetTypeID()) continue;
        auto number = static_cast<CFNumberRef>(CFDictionaryGetValue(info, kCGWindowNumber));
        auto bounds = static_cast<CFDictionaryRef>(CFDictionaryGetValue(info, kCGWindowBounds));
        uint32_t wid = 0;
        CGRect frame{};
        if (!number || CFGetTypeID(number) != CFNumberGetTypeID() ||
            !CFNumberGetValue(number, kCGWindowIDCFNumberType, &wid) || !bounds ||
            CFGetTypeID(bounds) != CFDictionaryGetTypeID() || !CGRectMakeWithDictionaryRepresentation(bounds, &frame) ||
            !CGRectContainsPoint(frame, CGPointMake(pointer.x, pointer.y))) continue;
        if (verifyPreview) {
            auto alpha = static_cast<CFNumberRef>(CFDictionaryGetValue(info, kCGWindowAlpha));
            float opacity = 1;
            if (alpha && CFGetTypeID(alpha) == CFNumberGetTypeID() &&
                CFNumberGetValue(alpha, kCFNumberFloatType, &opacity) && opacity <= 0) continue;
        }
        if (m_overviewPreviews.ownsCanvasWindow(wid)) {
            if (auto preview = m_overviewPreviews.hitTest(pointer); preview &&
                !m_hiddenApplications.contains(preview->pid()) && findWindow(preview->ref()) == preview) return preview;
            continue;
        }
        if (verifyPreview) {
            auto owner = static_cast<CFNumberRef>(CFDictionaryGetValue(info, kCGWindowOwnerPID));
            pid_t pid = 0;
            if (owner && CFGetTypeID(owner) == CFNumberGetTypeID() &&
                CFNumberGetValue(owner, kCFNumberIntType, &pid) && pid == getpid()) continue;
        }
        for (const auto& display : m_displays) {
            if (auto window = display->windowPool().findWindowByWID(wid)) return window;
        }
        // A foreign unmanaged window above the canvas occludes its thumbnails.
        // Preserve legacy hit testing for native and drag-everywhere callers.
        if (verifyPreview) return {};
    }
    return {};
}

void WindowManager::applyOverviewExit() {
    const auto request = *std::exchange(m_overviewExit, {});
    const auto mode = ConfigManager::instance().snapshot().zoomedEscCenter;
    m_overviewFocus = request.selectWindow ? windowAtPoint(request.pointer) : nullptr;
    if (!request.selectWindow && mode == "focus") {
        if (auto focused = m_lastFocusedWindow.lock(); focused && focused->virtualCoordinatesInitialized &&
            !focused->applicationSuspended && !m_hiddenApplications.contains(focused->pid()) && findWindow(focused->ref())) {
            m_overviewFocus = focused;
        }
    }
    m_zoomRequest.reset();
    for (auto& display : m_displays) {
        const auto bounds = display->state().geometry().bounds;
        std::optional<core::Point> target;
        std::optional<core::Point> anchor;
        if (m_overviewFocus && display->windowPool().findWindowByWID(m_overviewFocus->wid())) {
            target = core::cameraTargetToCenterRect(
                m_overviewFocus->virtualRect, bounds, display->usableBounds());
        }
        if (!request.selectWindow && mode == "mouse" && displayForPoint(request.pointer).id() == display->id()) anchor = request.pointer;
        if ((display->state().overviewActive() || target) && !display->state().beginReturn(target, anchor)) {
            display->state().resetZoom({bounds.x + bounds.w / 2, bounds.y + bounds.h / 2});
        }
    }
}

bool WindowManager::isPointInManagedWindowHalo(core::Point pointer) const {
    if (!std::isfinite(pointer.x) || !std::isfinite(pointer.y)) return false;
    const core::Rect probe{pointer.x, pointer.y, .01f, .01f};
    for (const auto& display : m_displays) {
        const float margin = 12 * display->state().scale();
        for (const auto& window : display->windowPool().windows()) {
            if (!window || !window->virtualCoordinatesInitialized || window->pinned ||
                window->isHidden || window->isAXHidden || window->applicationSuspended) continue;
            if (display->state().virtualToPhysical(window->virtualRect).expanded(margin).intersects(probe)) {
                return true;
            }
        }
    }
    return false;
}

void WindowManager::beginNativeInteraction(core::Point pointer, uint32_t eventWindow) {
    // Completed transactions on other windows keep their own final pointer.
    // A new DOWN cannot make an old completion follow the new gesture.
    if (m_nativePointerHeld) endNativeInteraction();
    m_nativeWindow.reset();
    m_nativePointer = pointer;

    Display* matchedDisplay = nullptr;
    std::shared_ptr<ClientWindow> matchedWindow;
    const core::Rect probe{pointer.x, pointer.y, .01f, .01f};
    auto findFrontmostAtPointer = [&](Display& display, uint32_t stopAtWid) -> std::shared_ptr<ClientWindow> {
        const auto& poolWindows = display.windowPool().windows();
        std::vector<uint32_t> poolWids;
        poolWids.reserve(poolWindows.size());
        for (const auto& candidate : poolWindows) poolWids.push_back(candidate ? candidate->wid() : 0);
        const auto order = core::backToFrontIndices(poolWids, m_sessionWindowOrder);
        for (auto it = order.rbegin(); it != order.rend(); ++it) {
            const auto& candidate = poolWindows[*it];
            if (!candidate) continue;
            if (stopAtWid != 0 && candidate->wid() == stopAtWid) break;
            if (!candidate->virtualCoordinatesInitialized || candidate->pinned ||
                candidate->isHidden || candidate->isAXHidden || candidate->applicationSuspended) continue;
            const auto visual = display.state().virtualToPhysical(candidate->virtualRect);
            if (visual.expanded(12 * display.state().scale()).intersects(probe)) return candidate;
        }
        return nullptr;
    };
    if (eventWindow != 0) {
        for (const auto& display : m_displays) {
            if (const auto candidate = display->windowPool().findWindowByWID(eventWindow)) {
                if (candidate->virtualCoordinatesInitialized) {
                    matchedDisplay = display.get();
                    if (!m_sessionWindowOrder.empty()) {
                        if (const auto frontmost = findFrontmostAtPointer(*display, eventWindow)) {
                            matchedWindow = frontmost;
                        } else {
                            matchedWindow = candidate;
                        }
                    } else {
                        matchedWindow = candidate;
                    }
                }
                break;
            }
        }
    } else {
        for (const auto& display : m_displays) {
            if (const auto frontmost = findFrontmostAtPointer(*display, 0)) {
                matchedDisplay = display.get();
                matchedWindow = frontmost;
                break;
            }
        }
    }
    if (!matchedDisplay || !matchedWindow) return;
    m_nativePointerHeld = true;
    m_nativeCommitPending = true;
    m_nativeCommitTime = 0;

    auto visual = matchedDisplay->state().virtualToPhysical(matchedWindow->virtualRect);
    matchedWindow->traceGestureId = windowTraceGesture;
    traceWindow("native.begin", matchedWindow->wid(), [&](auto& out) {
        out << " app_pid=" << matchedWindow->pid() << " pointer=" << pointer.x << ',' << pointer.y
            << " scale=" << matchedDisplay->state().scale();
        traceRect(out, "model", matchedWindow->virtualRect); traceRect(out, "visual", visual);
    });
    if (!matchedWindow->pinned && !matchedWindow->isHidden &&
        !matchedWindow->isAXHidden && !matchedWindow->applicationSuspended) {
        // Query only the selected WID's native frame/transform. No AX
        // call, window-list scan or chrome discovery runs in the tap.
        auto native = m_readNativePresentation ? m_readNativePresentation(matchedWindow->wid()) : std::nullopt;
        std::optional<core::NativeWindowInteraction> geometry;
        const auto previous = m_nativeInteractions.find(matchedWindow.get());
        if (native && previous != m_nativeInteractions.end()) {
            const core::Rect actual{static_cast<float>(native->frame.origin.x), static_cast<float>(native->frame.origin.y),
                static_cast<float>(native->frame.size.width), static_cast<float>(native->frame.size.height)};
            if (previous->second.nativeOwned) {
                const auto adopted = matchedDisplay->state().physicalToVirtual(actual);
                if (std::isfinite(adopted.x) && std::isfinite(adopted.y) &&
                    std::isfinite(adopted.w) && std::isfinite(adopted.h) && adopted.w > 0 && adopted.h > 0) {
                    matchedWindow->virtualRect = adopted;
                    visual = matchedDisplay->state().virtualToPhysical(adopted);
                }
            } else if (previous->second.geometry) {
                if (const auto final = previous->second.geometry->observe(actual, previous->second.currentPointer, previous->second.dragged)) {
                    matchedWindow->virtualRect = *final;
                    visual = matchedDisplay->state().virtualToPhysical(*final);
                }
            }
        }
        if (matchedDisplay->state().scale() == 1 && m_yabaiBackend.usesTransforms() &&
            m_yabaiBackend.hasTransform(matchedWindow->wid()) &&
            core::canUseNativePosition(visual, matchedDisplay->usableBounds())) {
            const int targetX = static_cast<int>(std::lround(visual.x));
            const int targetY = static_cast<int>(std::lround(visual.y));
            (void)m_yabaiBackend.moveNative(matchedWindow->ref(), matchedWindow->wid(), targetX, targetY);
            matchedWindow->lastRenderedX = std::numeric_limits<float>::quiet_NaN();
            matchedWindow->lastRenderedY = std::numeric_limits<float>::quiet_NaN();
            matchedWindow->lastRenderedScale = 1;
            matchedWindow->overviewPresented = false;
            matchedWindow->lastProgrammaticMoveTime = CACurrentMediaTime();
            native = m_readNativePresentation ? m_readNativePresentation(matchedWindow->wid()) : std::nullopt;
        }
        if (native) geometry = core::NativeWindowInteraction::begin(
            {static_cast<float>(native->frame.origin.x), static_cast<float>(native->frame.origin.y),
             static_cast<float>(native->frame.size.width), static_cast<float>(native->frame.size.height)},
            matchedWindow->virtualRect, visual, pointer, matchedDisplay->state().scale());
        matchedDisplay->state().freezePresentation();
        m_zoomRequest.reset();
        matchedWindow->positionAnimation.reset(); matchedWindow->frameAnimation.reset();
        m_nativeInteractions.insert_or_assign(matchedWindow.get(), NativeInteraction{geometry, matchedDisplay->id(),
            matchedWindow->virtualRect, visual, pointer, matchedDisplay->state().scale(), pointer, matchedDisplay->camera().position()});
        m_nativeWindow = matchedWindow;
        if (std::find(m_nativeCandidates.begin(), m_nativeCandidates.end(), matchedWindow) == m_nativeCandidates.end()) {
            m_nativeCandidates.push_back(matchedWindow);
        }
    }
}

bool WindowManager::noteNativeDrag(core::Point pointer) {
    if (!m_nativePointerHeld || !std::isfinite(pointer.x) || !std::isfinite(pointer.y)) return false;
    m_nativePointer = pointer;
    bool suppress = false;
    if (const auto window = m_nativeWindow.lock()) {
        const auto found = m_nativeInteractions.find(window.get());
        if (found != m_nativeInteractions.end()) {
            found->second.currentPointer = pointer;
            found->second.dragged = true;
            if (!found->second.interceptedDrag) {
                if (Display* display = displayById(found->second.displayId);
                    display && m_readNativePresentation) {
                    const auto currentPhysical = display->state().virtualToPhysical(window->virtualRect);
                    const bool canUseNative = core::canUseNativePosition(currentPhysical, display->usableBounds());
                    if (!canUseNative) {
                        if (const auto presentation = m_readNativePresentation(window->wid())) {
                            const core::Rect native{
                                static_cast<float>(presentation->frame.origin.x),
                                static_cast<float>(presentation->frame.origin.y),
                                static_cast<float>(presentation->frame.size.width),
                                static_cast<float>(presentation->frame.size.height)};
                            if (!found->second.geometry) {
                                found->second.geometry = core::NativeWindowInteraction::begin(
                                    native, found->second.canvas, found->second.visual,
                                    found->second.pointer, found->second.scale);
                            }
                            if (found->second.geometry) {
                                const auto model = found->second.geometry->observe(native, pointer, true);
                                const bool appKitResetTransform = m_yabaiBackend.hasTransform(window->wid()) &&
                                    isNativeIdentityPresentation(*presentation);
                                const bool sameSize = std::abs(native.w - found->second.visual.w) <= 0.5f &&
                                    std::abs(native.h - found->second.visual.h) <= 0.5f;
                                if (found->second.geometry->kind() == core::NativeWindowInteraction::Kind::move ||
                                    (appKitResetTransform && sameSize)) {
                                    found->second.geometry->latchMove();
                                    found->second.nativeOwned = false;
                                    found->second.interceptedDrag = true;
                                    if (model) window->virtualRect = *model;
                                    else {
                                        window->virtualRect.x = found->second.canvas.x + (pointer.x - found->second.pointer.x) / found->second.scale;
                                        window->virtualRect.y = found->second.canvas.y + (pointer.y - found->second.pointer.y) / found->second.scale;
                                    }
                                    if (m_yabaiBackend.usesTransforms()) {
                                        const auto physical = display->state().virtualToPhysical(window->virtualRect);
                                        const bool matches = nativePresentationMatches(*presentation, physical, display->state().scale());
                                        (void)m_renderer.presentNativeInteraction(*window, physical, display->state().scale(), matches, CACurrentMediaTime());
                                    }
                                }
                            }
                        }
                    }
                }
            }
            suppress = found->second.interceptedDrag;
        }
    }
    requestFrame();
    return suppress;
}

void WindowManager::endNativeInteraction(std::optional<core::Point> pointer) {
    if (pointer && std::isfinite(pointer->x) && std::isfinite(pointer->y)) m_nativePointer = *pointer;
    if (!m_nativePointerHeld) return;
    m_nativePointerHeld = false;
    m_nativeCommitTime = CACurrentMediaTime() + .05;
    if (const auto window = m_nativeWindow.lock()) {
        const auto found = m_nativeInteractions.find(window.get());
        if (found != m_nativeInteractions.end()) { found->second.currentPointer = m_nativePointer; found->second.completeAt = m_nativeCommitTime; }
    }
    requestFrame();
}

void WindowManager::flushNativeInteractionForPan() {
    endNativeInteraction();
    m_nativePointerHeld = false;
    m_nativeCommitTime = 0;
    if (const auto window = m_nativeWindow.lock()) {
        const auto found = m_nativeInteractions.find(window.get());
        if (found != m_nativeInteractions.end()) found->second.completeAt = 0;
    }
    m_nativeWindow.reset();
}

void WindowManager::retireNativeInteraction(const std::shared_ptr<ClientWindow>& window) {
    if (!window || !m_nativeInteractions.contains(window.get())) return;
    // Reconcile once before a new explicit owner takes the current model.
    updateNativeInteraction(window, CACurrentMediaTime());
    m_nativeInteractions.erase(window.get());
    std::erase(m_nativeCandidates, window);
    if (m_nativeWindow.lock() == window) { m_nativeWindow.reset(); m_nativePointerHeld = false; }
    m_nativeCommitPending = !m_nativeInteractions.empty();
}

bool WindowManager::beginDragEverywhere(core::Point pointer) {
    if (!m_initialized || overviewReturning() || isIgnoredDisplayAtPoint(pointer)) return false;
    auto window = windowAtPoint(pointer);
    const bool previewHit = window && m_overviewPreviews.hitTest(pointer) == window;
    if (!window || !window->virtualCoordinatesInitialized || window->pinned || (window->isHidden && !previewHit) ||
        window->applicationSuspended || window->needsGeometryRestore) return false;
    retireNativeInteraction(window);
    window->traceGestureId = windowTraceGesture;
    traceWindow("gesture.capture", window->wid(), [](auto& out) { out << " owner=drag-everywhere"; });
    m_draggedWindow = std::move(window);
    m_draggedWindowDisplayId = displayForWindow(m_draggedWindow->ref()).id();
    m_dragEverywhereMoved = false;
    m_dragStartVirtualRect = m_draggedWindow->virtualRect;
    const core::Rect physical = displayForWindow(m_draggedWindow->ref()).state().virtualToPhysical(m_draggedWindow->virtualRect);
    CGPoint visualOrigin{physical.x, physical.y};
    // A preview's original is parked off-screen; its visible origin comes from
    // the model, never from the original's current WindowServer coordinates.
    if (!previewHit) (void)readWindowPosition(m_draggedWindow->ref(), m_draggedWindow->wid(), visualOrigin);
    m_dragPointerOffset = {pointer.x - static_cast<float>(visualOrigin.x),
                           pointer.y - static_cast<float>(visualOrigin.y)};
    m_draggedWindow->positionAnimation.reset();
    requestFrame();
    return true;
}

void WindowManager::dragWindowTo(core::Point pointer) {
    if (!m_draggedWindow || !std::isfinite(pointer.x) || !std::isfinite(pointer.y)) return;
    Display* display = displayById(m_draggedWindowDisplayId);
    if (!display) return;
    WindowTraceScope traceScope(m_draggedWindow->traceGestureId);
    const auto virtualPoint = core::draggedVirtualOrigin(display->state(), pointer, m_dragPointerOffset);
    if (!std::isfinite(virtualPoint.x) || !std::isfinite(virtualPoint.y)) return;
    if (virtualPoint.x != m_draggedWindow->virtualRect.x ||
        virtualPoint.y != m_draggedWindow->virtualRect.y) m_dragEverywhereMoved = true;
    traceWindow("gesture.update-everywhere", m_draggedWindow->wid(), [&](auto& out) {
        out << " pointer=" << pointer.x << ',' << pointer.y << " origin=" << virtualPoint.x << ',' << virtualPoint.y;
        traceRect(out, "before", m_draggedWindow->virtualRect);
    });
    m_draggedWindow->virtualRect.x = virtualPoint.x;
    m_draggedWindow->virtualRect.y = virtualPoint.y;
    requestFrame();
}

bool WindowManager::endDragEverywhere(core::Point pointer) {
    WindowTraceScope traceScope(m_draggedWindow ? m_draggedWindow->traceGestureId : 0);
    traceWindow("gesture.end", m_draggedWindow ? m_draggedWindow->wid() : 0, [&](auto& out) { out << " pointer=" << pointer.x << ',' << pointer.y << " moved=" << m_dragEverywhereMoved; });
    if (m_draggedWindow && m_dragEverywhereMoved) {
        if (Display* source = displayById(m_draggedWindowDisplayId)) {
            const core::Rect physical = source->state().virtualToPhysical(m_draggedWindow->virtualRect);
            const core::Point center{physical.x + physical.w / 2.0f,
                                     physical.y + physical.h / 2.0f};
            bool transferred = false;
            bool requestedTransfer = false;
            if (isIgnoredDisplayAtPoint(center)) {
                requestedTransfer = true;
                transferred = releaseWindowToIgnoredDisplay(m_draggedWindow, physical);
            } else {
                Display& target = displayForPoint(pointer);
                requestedTransfer = &target != source;
                transferred = requestedTransfer && moveWindowToDisplay(m_draggedWindow, target, physical);
            }
            if (transferred) {
                // Drag-everywhere updates virtual geometry before the native
                // frame is guaranteed to reach its final position.
                m_draggedWindow->lastRenderedX = std::numeric_limits<float>::quiet_NaN();
                m_draggedWindow->lastRenderedY = std::numeric_limits<float>::quiet_NaN();
            } else if (requestedTransfer && m_dragStartVirtualRect) {
                // The native handoff failed; keep the managed model on its
                // original canvas instead of parking it beyond the desktop.
                m_draggedWindow->virtualRect = *m_dragStartVirtualRect;
            }
        }
    }
    const bool moved = m_dragEverywhereMoved;
    m_draggedWindow.reset();
    m_draggedWindowDisplayId = 0;
    m_dragEverywhereMoved = false;
    m_dragStartVirtualRect.reset();
    requestFrame();
    return moved;
}

void WindowManager::cancelDragEverywhere() {
    WindowTraceScope traceScope(m_draggedWindow ? m_draggedWindow->traceGestureId : 0);
    traceWindow("gesture.cancel", m_draggedWindow ? m_draggedWindow->wid() : 0, [](auto&) {});
    if (m_draggedWindow && m_dragStartVirtualRect) {
        m_draggedWindow->virtualRect = *m_dragStartVirtualRect;
    }
    m_draggedWindow.reset();
    m_draggedWindowDisplayId = 0;
    m_dragEverywhereMoved = false;
    m_dragStartVirtualRect.reset();
    requestFrame();
}

void WindowManager::commitNativeInteraction() {
    const double now = CACurrentMediaTime();
    const auto candidates = m_nativeCandidates;
    for (const auto& window : candidates) {
        if (!window) continue;
        const auto session = m_nativeInteractions.find(window.get());
        if (session == m_nativeInteractions.end() || !session->second.completeAt || now < *session->second.completeAt) continue;
        updateNativeInteraction(window, now);
        Display* source = displayById(session->second.displayId);
        const bool managed = source && source->windowPool().findWindowByWID(window->wid()) == window;
        if (managed && !session->second.observationValid && now < *session->second.completeAt + .5) continue;
        if (managed && session->second.observationValid) {
            const auto physical = source->state().virtualToPhysical(window->virtualRect);
            const core::Point center{physical.x + physical.w / 2, physical.y + physical.h / 2};
            const bool cameraUnchanged = std::abs(source->camera().x() - session->second.camera.x) <= .01f &&
                std::abs(source->camera().y() - session->second.camera.y) <= .01f;
            const bool moved = session->second.nativeOwned
                ? session->second.nativeMoved
                : (session->second.geometry && session->second.geometry->kind() == core::NativeWindowInteraction::Kind::move);
            if (moved && session->second.dragged) {
                if (isIgnoredDisplayAtPoint(center)) {
                    if (core::shouldReleaseToIgnoredDisplay(true, cameraUnchanged, session->second.visual, physical, true))
                        (void)releaseWindowToIgnoredDisplay(window, physical);
                } else {
                    Display& target = displayForPoint(center);
                    if (core::shouldTransferWindow(true, cameraUnchanged, session->second.visual, physical, source->id(), target.id()))
                        (void)moveWindowToDisplay(window, target, physical);
                }
            }
            window->needsGeometryRestore = false;
            if (session->second.nativeOwned) {
                window->lastRenderedX = static_cast<float>(std::lround(physical.x));
                window->lastRenderedY = static_cast<float>(std::lround(physical.y));
                window->lastRenderedScale = 1;
                window->overviewPresented = false;
                window->positionNeedsVerification = false;
                window->nativeHandoffAttempted = true;
            }
        }
        if (managed) {
            window->lastProgrammaticMoveTime = now;
        }
        WindowTraceScope scope(window->traceGestureId);
        traceWindow("native.commit-result", window->wid(), [&](auto& out) {
            out << " observed=" << session->second.observationValid << " managed=" << managed;
            traceRect(out, "model", window->virtualRect);
        });
        m_nativeInteractions.erase(session);
        std::erase(m_nativeCandidates, window);
    }
    m_nativeCommitPending = !m_nativeInteractions.empty();
}

} // namespace minfwm
