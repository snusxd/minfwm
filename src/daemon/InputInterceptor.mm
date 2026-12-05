#include "WindowTrace.hpp"
#import "InputInterceptor.hpp"
#import "WindowManager.hpp"
#import "ConfigManager.hpp"
#import <AppKit/AppKit.h>
#import <QuartzCore/QuartzCore.h>
#import <dispatch/dispatch.h>
#import <iostream>
#include <cmath>
#include <algorithm>
#include <dlfcn.h>
#include <limits>
#include <unistd.h>

namespace {


CGEventFlags flagForModifier(const std::string& modifier) {
    if (modifier == "Cmd") return kCGEventFlagMaskCommand;
    if (modifier == "Alt") return kCGEventFlagMaskAlternate;
    if (modifier == "Shift") return kCGEventFlagMaskShift;
    if (modifier == "Ctrl") return kCGEventFlagMaskControl;
    return 0;
}

bool superHeld(CGEventFlags flags, const std::vector<std::string>& modifiers) {
    return std::all_of(modifiers.begin(), modifiers.end(), [flags](const std::string& modifier) {
        const CGEventFlags requiredFlag = flagForModifier(modifier);
        return requiredFlag != 0 && (flags & requiredFlag) != 0;
    });
}

bool hasUnconfiguredPinModifier(CGEventFlags flags, const std::vector<std::string>& modifiers) {
    return ((flags & kCGEventFlagMaskShift) &&
            std::find(modifiers.begin(), modifiers.end(), "Shift") == modifiers.end()) ||
           ((flags & kCGEventFlagMaskControl) &&
            std::find(modifiers.begin(), modifiers.end(), "Ctrl") == modifiers.end());
}

CGEventFlags flagsForModifiers(const std::vector<std::string>& modifiers,
                               const std::vector<std::string>& superModifiers) {
    CGEventFlags flags = 0;
    for (const std::string& modifier : modifiers) {
        if (modifier == "Super") {
            for (const std::string& superModifier : superModifiers) {
                flags |= flagForModifier(superModifier);
            }
        } else {
            flags |= flagForModifier(modifier);
        }
    }
    return flags;
}

constexpr CGEventFlags kModifierMask = kCGEventFlagMaskCommand | kCGEventFlagMaskAlternate |
    kCGEventFlagMaskShift | kCGEventFlagMaskControl;

bool matchesModifierChord(CGEventFlags eventFlags, const std::vector<std::string>& modifiers,
                          const std::vector<std::string>& superModifiers) {
    return (eventFlags & kModifierMask) == flagsForModifiers(modifiers, superModifiers);
}

bool matchesAnyModifierChord(CGEventFlags eventFlags,
                             const std::vector<std::vector<std::string>>& chords,
                             const std::vector<std::string>& superModifiers) {
    return std::any_of(chords.begin(), chords.end(), [&](const std::vector<std::string>& chord) {
        return matchesModifierChord(eventFlags, chord, superModifiers);
    });
}

std::string mouseButtonToken(int64_t button) {
    if (button == 0) return "LMB";
    if (button == 1) return "RMB";
    if (button == 2) return "MMB";
    if (button >= 3 && button < 32) return "MB" + std::to_string(button + 1);
    return {};
}

bool matchPanShortcut(int64_t button, CGEventFlags eventFlags,
                      const std::vector<std::vector<std::string>>& shortcuts,
                      const std::vector<std::string>& superModifiers,
                      std::vector<std::string>& matchedModifiers) {
    const std::string token = mouseButtonToken(button);
    if (token.empty()) return false;
    for (const auto& shortcut : shortcuts) {
        if (shortcut.empty() || shortcut.back() != token) continue;
        std::vector<std::string> mods(shortcut.begin(), shortcut.end() - 1);
        if (matchesModifierChord(eventFlags, mods, superModifiers)) {
            matchedModifiers = std::move(mods);
            return true;
        }
    }
    return false;
}

int64_t keyCodeForShortcut(const std::vector<std::string>& shortcut) {
    if (shortcut.size() < 2 || shortcut.back().size() != 1 ||
        shortcut.back()[0] < 'A' || shortcut.back()[0] > 'Z') return -1;
    static constexpr int64_t keyCodes[] = {
        0, 11, 8, 2, 14, 3, 5, 4, 34, 38, 40, 37, 46,
        45, 31, 35, 12, 15, 1, 17, 32, 9, 13, 7, 16, 6,
    };
    return keyCodes[shortcut.back()[0] - 'A'];
}

bool matchesKeyShortcut(int64_t keycode, CGEventFlags eventFlags,
                        const std::vector<std::vector<std::string>>& shortcuts,
                        const std::vector<std::string>& superModifiers) {
    for (const auto& shortcut : shortcuts) {
        if (shortcut.size() < 2 || keycode != keyCodeForShortcut(shortcut)) continue;
        const std::vector<std::string> mods(shortcut.begin(), shortcut.end() - 1);
        if (matchesModifierChord(eventFlags, mods, superModifiers)) return true;
    }
    return false;
}

bool isDesktopWallpaperAtPoint(CGPoint location) {
    auto windows = minfwm::CFRef<CFArrayRef>::adopt(
        CGWindowListCopyWindowInfo(kCGWindowListOptionOnScreenOnly, kCGNullWindowID));
    if (!minfwm::isDesktopWallpaperWindowList(
            windows.get(), location, getpid(), CGWindowLevelForKey(kCGDesktopIconWindowLevelKey))) {
        return false;
    }

    auto systemWide = minfwm::CFRef<AXUIElementRef>::adopt(AXUIElementCreateSystemWide());
    if (!systemWide) return false;

    minfwm::CFRef<AXUIElementRef> element;
    if (AXUIElementCopyElementAtPosition(systemWide.get(),
                                         static_cast<float>(location.x),
                                         static_cast<float>(location.y),
                                         element.put()) != kAXErrorSuccess || !element) {
        return false;
    }

    minfwm::CFRef<CFTypeRef> role;
    if (AXUIElementCopyAttributeValue(element.get(), kAXRoleAttribute, role.put()) != kAXErrorSuccess ||
        !role || CFGetTypeID(role.get()) != CFStringGetTypeID()) {
        return false;
    }
    const auto roleStr = static_cast<CFStringRef>(role.get());
    minfwm::CFRef<CFTypeRef> subrole;
    CFStringRef subroleStr = nullptr;
    if (CFStringCompare(roleStr, CFSTR("AXGroup"), 0) == kCFCompareEqualTo &&
        AXUIElementCopyAttributeValue(element.get(), kAXSubroleAttribute, subrole.put()) == kAXErrorSuccess &&
        subrole && CFGetTypeID(subrole.get()) == CFStringGetTypeID()) {
        subroleStr = static_cast<CFStringRef>(subrole.get());
    }
    return minfwm::isDesktopWallpaperAXRole(roleStr, subroleStr);
}

bool setCursorHidingInBackground(bool enabled) {
    using ConnectionId = int32_t;
    using MainConnectionIdFunction = ConnectionId (*)();
    using SetConnectionPropertyFunction = int32_t (*)(ConnectionId, ConnectionId, CFStringRef, CFTypeRef);

    static auto mainConnection = reinterpret_cast<MainConnectionIdFunction>(
        dlsym(RTLD_DEFAULT, "CGSMainConnectionID"));
    static auto setProperty = reinterpret_cast<SetConnectionPropertyFunction>(
        dlsym(RTLD_DEFAULT, "CGSSetConnectionProperty"));
    if (!mainConnection || !setProperty) return false;

    const ConnectionId connection = mainConnection();
    return setProperty(connection, connection, CFSTR("SetsCursorInBackground"),
                       enabled ? kCFBooleanTrue : kCFBooleanFalse) == 0;
}

} // namespace

namespace minfwm {

bool isDesktopWallpaperWindowList(CFArrayRef windows, CGPoint location, pid_t selfPid, int desktopIconLayer) {
    if (!windows) return false;
    const CFIndex count = CFArrayGetCount(windows);
    for (CFIndex i = 0; i < count; ++i) {
        const auto info = static_cast<CFDictionaryRef>(CFArrayGetValueAtIndex(windows, i));
        if (!info || CFGetTypeID(info) != CFDictionaryGetTypeID()) continue;

        int64_t ownerPid = 0;
        const auto pidVal = static_cast<CFNumberRef>(CFDictionaryGetValue(info, kCGWindowOwnerPID));
        if (pidVal && CFGetTypeID(pidVal) == CFNumberGetTypeID() &&
            CFNumberGetValue(pidVal, kCFNumberSInt64Type, &ownerPid) && ownerPid == selfPid) {
            continue;
        }

        double alpha = 1.0;
        const auto alphaVal = static_cast<CFNumberRef>(CFDictionaryGetValue(info, kCGWindowAlpha));
        if (alphaVal && CFGetTypeID(alphaVal) == CFNumberGetTypeID() &&
            CFNumberGetValue(alphaVal, kCFNumberDoubleType, &alpha) && alpha <= 0.0) {
            continue;
        }

        const auto boundsDict = static_cast<CFDictionaryRef>(CFDictionaryGetValue(info, kCGWindowBounds));
        CGRect bounds{};
        if (!boundsDict || CFGetTypeID(boundsDict) != CFDictionaryGetTypeID() ||
            !CGRectMakeWithDictionaryRepresentation(boundsDict, &bounds) ||
            !CGRectContainsPoint(bounds, location)) {
            continue;
        }

        int layer = 0;
        const auto layerVal = static_cast<CFNumberRef>(CFDictionaryGetValue(info, kCGWindowLayer));
        if (layerVal && CFGetTypeID(layerVal) == CFNumberGetTypeID() &&
            CFNumberGetValue(layerVal, kCFNumberIntType, &layer) && layer > desktopIconLayer) {
            return false;
        }
    }
    return true;
}

bool isDesktopWallpaperAXRole(CFStringRef role, CFStringRef subrole) {
    if (!role) return false;
    if (CFStringCompare(role, CFSTR("AXGroup"), 0) == kCFCompareEqualTo) {
        return subrole != nullptr &&
               CFStringCompare(subrole, CFSTR("AXDesktop"), 0) == kCFCompareEqualTo;
    }
    return CFStringCompare(role, CFSTR("AXScrollArea"), 0) == kCFCompareEqualTo ||
           CFStringCompare(role, CFSTR("AXWindow"), 0) == kCFCompareEqualTo ||
           CFStringCompare(role, CFSTR("AXApplication"), 0) == kCFCompareEqualTo;
}

InputInterceptor::InputInterceptor() : m_eventTap(NULL), m_runLoopSource(NULL) {}

InputInterceptor::~InputInterceptor() {
    stop();
}

bool InputInterceptor::start() {
    if (m_eventTap) return true;
    std::cout << "InputInterceptor: Starting..." << std::endl;
    NSApplication* application = [NSApplication sharedApplication];
    [application setActivationPolicy:NSApplicationActivationPolicyAccessory];

    // We now listen to Down, Up, and Drag to fully own the gesture
    CGEventMask eventMask = (1 << kCGEventMouseMoved) |
                            (1 << kCGEventLeftMouseDown) |
                            (1 << kCGEventLeftMouseUp) |
                            (1 << kCGEventLeftMouseDragged) |
                            (1 << kCGEventFlagsChanged) |
                            (1 << kCGEventKeyDown) |
                            (1 << kCGEventKeyUp) |
                            (1 << kCGEventRightMouseDown) | (1 << kCGEventRightMouseUp) |
                            (1 << kCGEventRightMouseDragged) |
                            (1 << kCGEventOtherMouseDown) | (1 << kCGEventOtherMouseUp) |
                            (1 << kCGEventOtherMouseDragged);

    m_eventTap = CFRef<CFMachPortRef>::adopt(CGEventTapCreate(
        kCGSessionEventTap, kCGHeadInsertEventTap, kCGEventTapOptionDefault, eventMask, eventTapCallback, this));

    if (!m_eventTap) {
        std::cerr << "InputInterceptor: Failed to create event tap" << std::endl;
        return false;
    }

    m_runLoopSource = CFRef<CFRunLoopSourceRef>::adopt(
        CFMachPortCreateRunLoopSource(kCFAllocatorDefault, m_eventTap.get(), 0));
    if (!m_runLoopSource) {
        std::cerr << "InputInterceptor: Failed to create event tap run-loop source" << std::endl;
        m_eventTap.reset();
        return false;
    }
    CFRunLoopAddSource(CFRunLoopGetCurrent(), m_runLoopSource.get(), kCFRunLoopCommonModes);
    CGEventTapEnable(m_eventTap.get(), true);
    // Mouse utilities can consume wheel events at HID and replace them with
    // gestures before the session tap. Capture only scrolling ahead of them;
    // ordinary scrolling still passes unchanged to the user's mouse utility.
    m_scrollEventTap = CFRef<CFMachPortRef>::adopt(CGEventTapCreate(kCGHIDEventTap,
        kCGHeadInsertEventTap, kCGEventTapOptionDefault, CGEventMaskBit(kCGEventScrollWheel), scrollTapCallback, this));
    if (!m_scrollEventTap) {
        m_scrollEventTap = CFRef<CFMachPortRef>::adopt(CGEventTapCreate(kCGAnnotatedSessionEventTap,
            kCGHeadInsertEventTap, kCGEventTapOptionDefault, CGEventMaskBit(kCGEventScrollWheel), scrollTapCallback, this));
    }
    if (m_scrollEventTap) {
        m_scrollRunLoopSource = CFRef<CFRunLoopSourceRef>::adopt(CFMachPortCreateRunLoopSource(kCFAllocatorDefault, m_scrollEventTap.get(), 0));
        if (m_scrollRunLoopSource) {
            CFRunLoopAddSource(CFRunLoopGetCurrent(), m_scrollRunLoopSource.get(), kCFRunLoopCommonModes);
            CGEventTapEnable(m_scrollEventTap.get(), true);
        } else {
            m_scrollEventTap.reset();
        }
    }
    if (!m_scrollEventTap) std::cerr << "InputInterceptor: scroll interception unavailable" << std::endl;

    m_cursorAlive = std::make_shared<std::atomic_bool>(true);
    m_cursorUpdatePending.store(false, std::memory_order_release);
    m_trackpadCallbackEnabled = std::make_shared<std::atomic_bool>(true);
    const auto callbackEnabled = m_trackpadCallbackEnabled;
    m_trackpadInput.start([this, callbackEnabled](bool active, core::Point delta, float zoomDelta, double timestamp) {
        if (!callbackEnabled->load(std::memory_order_acquire)) return;
        m_trackpadTouchActive.store(active, std::memory_order_release);
        handleTrackpadPan(active, delta, zoomDelta, timestamp);
    });
    return true;
}

void InputInterceptor::stop() {
    WindowManager::instance().endNativeInteraction();
    if (m_cursorAlive) {
        m_cursorAlive->store(false, std::memory_order_release);
        m_cursorAlive.reset();
    }
    m_cursorUpdatePending.store(false, std::memory_order_release);
    if (m_trackpadCallbackEnabled) {
        m_trackpadCallbackEnabled->store(false, std::memory_order_release);
        m_trackpadCallbackEnabled.reset();
    }
    m_trackpadInput.stop();
    m_trackpadTouchActive.store(false, std::memory_order_release);
    m_trackpadScrollCaptured = false;
    finishTrackpadPan(false);
    if (m_trackpadDragEverywhereActive || m_dragEverywhereActive) {
        WindowManager::instance().cancelDragEverywhere();
    }
    m_dragEverywhereActive = false;
    m_trackpadDragEverywhereActive = false;
    m_trackpadDragPointer = {};
    m_trackpadZoomGestureActive = false;
    if (m_mousePanDisplayId) {
        if (Display* display = WindowManager::instance().displayById(*m_mousePanDisplayId)) {
            WindowManager::instance().finishCameraPan(*display, false);
        }
        m_mousePanDisplayId.reset();
    }
    m_panGesture.reset();
    m_activePanButton.reset();
    m_activePanModifiers.clear();
    m_panIsDesktopDrag = false;
    m_pendingDesktopDownEvent.reset();
    applyCursorUpdate(false, false, CGPointZero);
    if (m_cursorOverlay) {
        [m_cursorOverlay close];
        [m_cursorOverlay release];
        m_cursorOverlay = nil;
        m_cursorImageView = nil;
    }
    m_overviewButtons = 0;
    m_overviewKeys.reset();
    m_zoomScrollCaptured = false;
    WindowManager::instance().setPanning(false);
    if (m_scrollEventTap) {
        CGEventTapEnable(m_scrollEventTap.get(), false);
        if (m_scrollRunLoopSource) {
            CFRunLoopRemoveSource(CFRunLoopGetCurrent(), m_scrollRunLoopSource.get(), kCFRunLoopCommonModes);
            m_scrollRunLoopSource.reset();
        }
        m_scrollEventTap.reset();
    }
    if (m_eventTap) {
        CGEventTapEnable(m_eventTap.get(), false);
        if (m_runLoopSource) {
            CFRunLoopRemoveSource(CFRunLoopGetCurrent(), m_runLoopSource.get(), kCFRunLoopCommonModes);
            m_runLoopSource.reset();
        }
        m_eventTap.reset();
    }
}

void InputInterceptor::handleTrackpadPan(bool active, core::Point delta, float zoomDelta, double timestamp) {
    auto& wm = WindowManager::instance();
    const double eventTime = (timestamp > 0.0 && std::isfinite(timestamp)) ? timestamp : CACurrentMediaTime();
    if (!active) {
        if (m_trackpadDragEverywhereActive) {
            wm.endDragEverywhere(m_trackpadDragPointer);
            m_trackpadDragEverywhereActive = false;
            m_trackpadDragPointer = {};
            return;
        }
        if (m_trackpadZoomGestureActive) {
            m_trackpadZoomGestureActive = false;
            return;
        }
        if (!m_trackpadGestureActive) return;
        m_trackpadGestureActive = false;
        const double idle = std::max(0.0, eventTime - m_trackpadLastMovementTime);
        constexpr double kDeceleration = 5.0;
        const float idleDecay = static_cast<float>(std::exp(-kDeceleration * idle));
        m_trackpadPanVelocity.x *= idleDecay;
        m_trackpadPanVelocity.y *= idleDecay;
        if (std::hypot(m_trackpadPanVelocity.x, m_trackpadPanVelocity.y) < 12.0f) {
            finishTrackpadPan();
            return;
        }
        m_trackpadMomentumLastTick = CACurrentMediaTime();
        m_trackpadMomentumTimer = [[NSTimer timerWithTimeInterval:1.0 / 60.0 repeats:YES block:^(NSTimer*) {
            advanceTrackpadMomentum();
        }] retain];
        [[NSRunLoop mainRunLoop] addTimer:m_trackpadMomentumTimer forMode:NSRunLoopCommonModes];
        return;
    }

    if (zoomDelta != 0.0f) {
        if (!m_trackpadZoomGestureActive) finishTrackpadPan(false);
        m_trackpadZoomGestureActive = true;
        CGEventRef pointerEvent = CGEventCreate(nullptr);
        const CGPoint location = pointerEvent ? CGEventGetLocation(pointerEvent) : CGPointZero;
        if (pointerEvent) CFRelease(pointerEvent);
        const bool invert = ConfigManager::instance().snapshot().trackInvertZoomDirection;
        (void)wm.requestOverviewZoom({static_cast<float>(location.x), static_cast<float>(location.y)},
                                     invert ? -zoomDelta : zoomDelta);
        return;
    }
    if (m_trackpadZoomGestureActive) return;
    // The first contact of a new gesture has no delta. Stop old inertia now,
    // before its next timer tick can move the camera under the user's fingers.
    if (m_trackpadMomentumTimer && delta.x == 0.0f && delta.y == 0.0f) {
        finishTrackpadPan(false);
    }
    if (delta.x == 0.0f && delta.y == 0.0f) return;

    const bool startingGesture = !m_trackpadGestureActive && !m_trackpadDragEverywhereActive;
    if (startingGesture && m_trackpadMomentumTimer) finishTrackpadPan(false);

    if (startingGesture) {
        const ConfigSnapshot& config = ConfigManager::instance().current();
        const CGEventFlags currentFlags = CGEventSourceFlagsState(kCGEventSourceStateCombinedSessionState);
        if (matchesAnyModifierChord(currentFlags, config.dragEverywhereModifiers, config.superModifiers)) {
            CGEventRef pointerEvent = CGEventCreate(nullptr);
            const CGPoint location = pointerEvent ? CGEventGetLocation(pointerEvent) : CGPointZero;
            if (pointerEvent) CFRelease(pointerEvent);
            m_trackpadDragPointer = {static_cast<float>(location.x), static_cast<float>(location.y)};
            if (wm.beginDragEverywhere(m_trackpadDragPointer)) {
                m_trackpadDragEverywhereActive = true;
            }
        }
    }

    if (m_trackpadDragEverywhereActive) {
        const CGEventFlags currentFlags = CGEventSourceFlagsState(kCGEventSourceStateCombinedSessionState);
        const ConfigSnapshot& config = ConfigManager::instance().current();
        if (matchesAnyModifierChord(currentFlags, config.dragEverywhereModifiers, config.superModifiers)) {
            m_trackpadDragPointer.x += delta.x;
            m_trackpadDragPointer.y += delta.y;
            wm.dragWindowTo(m_trackpadDragPointer);
        }
        return;
    }

    if (!m_trackpadGestureActive) {
        if (m_trackpadMomentumTimer) {
            [m_trackpadMomentumTimer invalidate];
            [m_trackpadMomentumTimer release];
            m_trackpadMomentumTimer = nil;
        }
        m_trackpadPanDisplayId.reset();
        m_trackpadPanVelocity = {};
        m_trackpadGestureActive = true;
        m_trackpadLastEventTime = eventTime;
        m_trackpadLastMovementTime = eventTime;
    }

    if (!m_trackpadPanDisplayId) {
        CGEventRef pointerEvent = CGEventCreate(nullptr);
        const CGPoint pointer = pointerEvent ? CGEventGetLocation(pointerEvent) : CGPointZero;
        if (pointerEvent) CFRelease(pointerEvent);
        if (wm.isIgnoredDisplayAtPoint({static_cast<float>(pointer.x), static_cast<float>(pointer.y)})) return;
        m_trackpadPanDisplayId = wm.displayForPoint(
            {static_cast<float>(pointer.x), static_cast<float>(pointer.y)}).id();
        wm.setPanning(true);
    }

    const double elapsed = eventTime - m_trackpadLastEventTime;
    m_trackpadLastEventTime = eventTime;
    if (delta.x == 0.0f && delta.y == 0.0f) return;
    if (elapsed > 0.001 && elapsed < 0.1) {
        const float instantX = static_cast<float>(delta.x / elapsed);
        const float instantY = static_cast<float>(delta.y / elapsed);
        m_trackpadPanVelocity.x = instantX * 0.35f + m_trackpadPanVelocity.x * 0.65f;
        m_trackpadPanVelocity.y = instantY * 0.35f + m_trackpadPanVelocity.y * 0.65f;
    }
    m_trackpadLastMovementTime = eventTime;
    applyTrackpadPanDelta(delta);
}

void InputInterceptor::applyTrackpadPanDelta(core::Point delta) {
    if (!m_trackpadPanDisplayId || (delta.x == 0.0f && delta.y == 0.0f)) return;
    auto& wm = WindowManager::instance();
    if (wm.overviewReturning()) return;
    if (Display* display = wm.displayById(*m_trackpadPanDisplayId)) {
        const ConfigSnapshot& config = ConfigManager::instance().current();
        const float deltaX = config.trackpadInvertX ? -delta.x : delta.x;
        const float deltaY = config.trackpadInvertY ? -delta.y : delta.y;
        wm.panCamera(*display, {deltaX * config.trackpadMovementMultiplier / display->state().scale(),
                                deltaY * config.trackpadMovementMultiplier / display->state().scale()});
    }
}

void InputInterceptor::advanceTrackpadMomentum() {
    const double now = CACurrentMediaTime();
    const double elapsed = std::clamp(now - m_trackpadMomentumLastTick, 0.0, 0.05);
    m_trackpadMomentumLastTick = now;
    if (elapsed <= 0.0) return;

    applyTrackpadPanDelta({static_cast<float>(m_trackpadPanVelocity.x * elapsed),
                           static_cast<float>(m_trackpadPanVelocity.y * elapsed)});
    constexpr double kDeceleration = 5.0;
    const float decay = static_cast<float>(std::exp(-kDeceleration * elapsed));
    m_trackpadPanVelocity.x *= decay;
    m_trackpadPanVelocity.y *= decay;
    if (std::hypot(m_trackpadPanVelocity.x, m_trackpadPanVelocity.y) < 12.0f) finishTrackpadPan();
}

void InputInterceptor::finishTrackpadPan(bool snap) {
    if (m_trackpadMomentumTimer) {
        [m_trackpadMomentumTimer invalidate];
        [m_trackpadMomentumTimer release];
        m_trackpadMomentumTimer = nil;
    }
    if (m_trackpadPanDisplayId) {
        if (Display* display = WindowManager::instance().displayById(*m_trackpadPanDisplayId)) {
            WindowManager::instance().finishCameraPan(*display, snap);
        }
    }
    m_trackpadGestureActive = false;
    m_trackpadPanDisplayId.reset();
    m_trackpadPanVelocity = {};
    WindowManager::instance().setPanning(false);
}

void InputInterceptor::updateCursor(bool superHeld, bool dragging, CGPoint pointer) {
    m_pendingCursorSuperHeld = superHeld;
    m_pendingCursorDragging = dragging;
    m_pendingCursorPointer = pointer;
    const auto cursorAlive = m_cursorAlive;
    if (!cursorAlive || m_cursorUpdatePending.exchange(true, std::memory_order_acq_rel)) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!cursorAlive->load(std::memory_order_acquire)) return;
        m_cursorUpdatePending.store(false, std::memory_order_release);
        applyCursorUpdate(m_pendingCursorSuperHeld, m_pendingCursorDragging, m_pendingCursorPointer);
    });
}

void InputInterceptor::applyCursorUpdate(bool superHeld, bool dragging, CGPoint pointer) {
    const bool ignoredDisplay = superHeld && WindowManager::instance().isIgnoredDisplayAtPoint(
        {static_cast<float>(pointer.x), static_cast<float>(pointer.y)});
    if (!superHeld || ignoredDisplay) {
        if (m_cursorOverlay) [m_cursorOverlay orderOut:nil];
        if (m_systemCursorHidden) {
            CGDisplayShowCursor(kCGDirectMainDisplay);
            m_systemCursorHidden = false;
        }
        if (m_backgroundCursorHidingEnabled) {
            (void)setCursorHidingInBackground(false);
            m_backgroundCursorHidingEnabled = false;
        }
        if (!superHeld) m_cursorUnavailableForHold = false;
        m_closedHandCursorActive = false;
        return;
    }
    if (m_cursorUnavailableForHold) return;

    if (!m_cursorOverlay) {
        m_cursorOverlay = [[NSPanel alloc] initWithContentRect:NSMakeRect(0, 0, 32, 32)
            styleMask:NSWindowStyleMaskBorderless backing:NSBackingStoreBuffered defer:NO];
        [m_cursorOverlay setOpaque:NO];
        [m_cursorOverlay setBackgroundColor:[NSColor clearColor]];
        [m_cursorOverlay setHasShadow:NO];
        [m_cursorOverlay setIgnoresMouseEvents:YES];
        [m_cursorOverlay setHidesOnDeactivate:NO];
        [m_cursorOverlay setReleasedWhenClosed:NO];
        [m_cursorOverlay setLevel:CGWindowLevelForKey(kCGPopUpMenuWindowLevelKey)];
        [m_cursorOverlay setCollectionBehavior:NSWindowCollectionBehaviorCanJoinAllSpaces |
            NSWindowCollectionBehaviorFullScreenAuxiliary];

        m_cursorImageView = [[NSImageView alloc] initWithFrame:NSMakeRect(0, 0, 32, 32)];
        [m_cursorImageView setImageScaling:NSImageScaleNone];
        [m_cursorOverlay setContentView:m_cursorImageView];
        [m_cursorImageView release];

    }

    if (!m_systemCursorHidden) {
        if (!setCursorHidingInBackground(true)) {
            std::cerr << "InputInterceptor: background cursor hiding unavailable; hand cursor overlay disabled" << std::endl;
            m_cursorUnavailableForHold = true;
            return;
        }
        m_backgroundCursorHidingEnabled = true;
        const CGError hideResult = CGDisplayHideCursor(kCGDirectMainDisplay);
        if (hideResult != kCGErrorSuccess) {
            std::cerr << "InputInterceptor: failed to hide system cursor (error " << hideResult << ")" << std::endl;
            (void)setCursorHidingInBackground(false);
            m_backgroundCursorHidingEnabled = false;
            m_cursorUnavailableForHold = true;
            return;
        }
        m_systemCursorHidden = true;
    }

    if (dragging != m_closedHandCursorActive || ![m_cursorImageView image]) {
        NSCursor* cursor = dragging ? [NSCursor closedHandCursor] : [NSCursor openHandCursor];
        NSImage* image = [cursor image];
        [m_cursorImageView setImage:image];
        const NSSize imageSize = [image size];
        if (imageSize.width > 0 && imageSize.height > 0) {
            [m_cursorOverlay setContentSize:imageSize];
            [m_cursorImageView setFrame:NSMakeRect(0, 0, imageSize.width, imageSize.height)];
        }
        m_closedHandCursorActive = dragging;
    }

    NSScreen* mainScreen = nil;
    const CGDirectDisplayID mainDisplay = CGMainDisplayID();
    for (NSScreen* screen in [NSScreen screens]) {
        NSNumber* displayNumber = [[screen deviceDescription] objectForKey:@"NSScreenNumber"];
        if (displayNumber && [displayNumber unsignedIntValue] == mainDisplay) {
            mainScreen = screen;
            break;
        }
    }
    if (!mainScreen) mainScreen = [NSScreen mainScreen];

    const CGRect quartzMainBounds = CGDisplayBounds(mainDisplay);
    const NSRect cocoaMainFrame = [mainScreen frame];
    const NSPoint cocoaPointer = NSMakePoint(
        cocoaMainFrame.origin.x + pointer.x - quartzMainBounds.origin.x,
        NSMaxY(cocoaMainFrame) - (pointer.y - quartzMainBounds.origin.y));
    NSCursor* cursor = m_closedHandCursorActive ? [NSCursor closedHandCursor] : [NSCursor openHandCursor];
    const NSPoint hotSpot = [cursor hotSpot];
    const NSSize imageSize = [[cursor image] size];
    [m_cursorOverlay setFrameOrigin:NSMakePoint(
        cocoaPointer.x - hotSpot.x,
        cocoaPointer.y - imageSize.height + hotSpot.y)];
    [m_cursorOverlay orderFrontRegardless];
}

CGEventRef InputInterceptor::scrollTapCallback(CGEventTapProxy proxy, CGEventType type, CGEventRef event, void* refcon) {
    auto* interceptor = static_cast<InputInterceptor*>(refcon);
    if (!interceptor) return event;
    if (type == kCGEventTapDisabledByTimeout || type == kCGEventTapDisabledByUserInput) {
        traceWindow("input.tap-disabled", 0, [&](auto& out) { out << " type=" << type; });
        interceptor->m_zoomScrollCaptured = false;
        interceptor->m_trackpadScrollCaptured = false;
        WindowManager::instance().exitOverview({}, false);
        if (interceptor->m_scrollEventTap) CGEventTapEnable(interceptor->m_scrollEventTap.get(), true);
        return event;
    }
    return eventTapCallback(proxy, type, event, refcon);
}

CGEventRef InputInterceptor::eventTapCallback(CGEventTapProxy proxy, CGEventType type, CGEventRef event, void* refcon) {
    auto* interceptor = static_cast<InputInterceptor*>(refcon);
    if (!interceptor) return event;
    if (type == kCGEventTapDisabledByTimeout || type == kCGEventTapDisabledByUserInput) {
        traceWindow("input.tap-disabled", 0, [&](auto& out) { out << " type=" << type; });
        if (interceptor->m_mousePanDisplayId) {
            if (Display* display = WindowManager::instance().displayById(*interceptor->m_mousePanDisplayId)) {
                WindowManager::instance().finishCameraPan(*display, false);
            }
            interceptor->m_mousePanDisplayId.reset();
        }
        interceptor->m_panGesture.reset();
        interceptor->m_activePanButton.reset();
        interceptor->m_activePanModifiers.clear();
        interceptor->m_panIsDesktopDrag = false;
        interceptor->m_pendingDesktopDownEvent.reset();
        interceptor->updateCursor(false, false, CGPointZero);
        WindowManager::instance().setPanning(false);
        WindowManager::instance().endNativeInteraction();
        WindowManager::instance().cancelDragEverywhere();
        interceptor->m_dragEverywhereActive = false;
        interceptor->m_trackpadDragEverywhereActive = false;
        interceptor->m_trackpadDragPointer = {};
        const CGPoint pointer = event ? CGEventGetLocation(event) : CGPointZero;
        WindowManager::instance().exitOverview({static_cast<float>(pointer.x), static_cast<float>(pointer.y)}, false);
        if (interceptor->m_eventTap) {
            std::cerr << "InputInterceptor: event tap disabled; re-enabling" << std::endl;
            CGEventTapEnable(interceptor->m_eventTap.get(), true);
        }
        return event;
    }
    if (!event) return event;
    if (type == kCGEventLeftMouseDown) beginWindowTraceGesture();
    if (type == kCGEventLeftMouseDown || type == kCGEventLeftMouseDragged || type == kCGEventLeftMouseUp ||
        type == kCGEventFlagsChanged) {
        traceWindow("input.received", 0, [&](auto& out) {
            const auto point = CGEventGetLocation(event);
            out << " type=" << type << " event_ns=" << CGEventGetTimestamp(event)
                << " pointer=" << point.x << ',' << point.y << " flags=" << CGEventGetFlags(event)
                << " clicks=" << CGEventGetIntegerValueField(event, kCGMouseEventClickState)
                << " drag_everywhere=" << interceptor->m_dragEverywhereActive
                << " native_pending=" << WindowManager::instance().nativeInteractionPending();
        });
    }

    auto& wm = WindowManager::instance();
    const ConfigSnapshot& config = ConfigManager::instance().current();
    const bool rewindOnFocus = config.rewindOnFocus;
    const bool mouseDown = type == kCGEventLeftMouseDown || type == kCGEventRightMouseDown || type == kCGEventOtherMouseDown;
    const bool mouseUp = type == kCGEventLeftMouseUp || type == kCGEventRightMouseUp || type == kCGEventOtherMouseUp;
    const bool mouseDrag = type == kCGEventLeftMouseDragged || type == kCGEventRightMouseDragged || type == kCGEventOtherMouseDragged;
    const bool usesSuperKey = type == kCGEventScrollWheel || mouseDown || mouseUp || mouseDrag ||
        type == kCGEventMouseMoved || type == kCGEventFlagsChanged || type == kCGEventKeyDown;
    const std::vector<std::string>& superModifiers = config.superModifiers;
    const CGEventFlags currentFlags = CGEventGetFlags(event);
    const bool zoomModifiers = usesSuperKey && superHeld(currentFlags, superModifiers);
    const CGPoint location = CGEventGetLocation(event);
    const core::Point pointer{static_cast<float>(location.x), static_cast<float>(location.y)};

    if (type == kCGEventScrollWheel) {
        const auto phase = CGEventGetIntegerValueField(event, kCGScrollWheelEventScrollPhase);
        const auto momentum = CGEventGetIntegerValueField(event, kCGScrollWheelEventMomentumPhase);
        if (interceptor->m_trackpadTouchActive.load(std::memory_order_acquire)) {
            interceptor->m_trackpadScrollCaptured = true;
            return nullptr;
        }
        if (interceptor->m_trackpadScrollCaptured) {
            if (momentum != 0) {
                if (momentum == kCGMomentumScrollPhaseEnd) interceptor->m_trackpadScrollCaptured = false;
                return nullptr;
            }
            if (phase == kCGScrollPhaseBegan || phase == 0) {
                interceptor->m_trackpadScrollCaptured = false;
            } else {
                return nullptr;
            }
        }
        const bool continuous = CGEventGetIntegerValueField(event, kCGScrollWheelEventIsContinuous) != 0;
        const float delta = continuous ? CGEventGetDoubleValueField(event, kCGScrollWheelEventPointDeltaAxis1) :
            CGEventGetDoubleValueField(event, kCGScrollWheelEventDeltaAxis1) * 8;
        const bool requested = zoomModifiers && wm.requestOverviewZoom(pointer, delta);
        if (std::getenv("MINFWM_TRACE_WINDOW_INPUT")) {
            std::cout << "SCROLL delta=" << delta << " continuous=" << continuous << " modifiers=" << zoomModifiers
                      << " requested=" << requested << " phase=" << phase << " momentum=" << momentum << std::endl;
        }
        if (requested) {
            interceptor->m_zoomScrollCaptured = phase != 0 || momentum != 0;
            return nullptr;
        }
        // Consume the tail of a trackpad gesture even if modifiers are released
        // before momentum ends; it must not scroll the underlying application.
        if (interceptor->m_zoomScrollCaptured) {
            if (phase == kCGScrollPhaseEnded || phase == kCGScrollPhaseCancelled ||
                momentum == kCGMomentumScrollPhaseEnd || (phase == 0 && momentum == 0)) interceptor->m_zoomScrollCaptured = false;
            return nullptr;
        }
        if (wm.overviewActive() && rewindOnFocus) return nullptr;
    }
    if (type == kCGEventKeyUp || type == kCGEventKeyDown) {
        const auto code = CGEventGetIntegerValueField(event, kCGKeyboardEventKeycode);
        if (code >= 0 && code < 256) {
            if (interceptor->m_overviewKeys.test(code)) {
                if (type == kCGEventKeyUp) interceptor->m_overviewKeys.reset(code);
                return nullptr;
            }
            if (wm.overviewActive() && rewindOnFocus) {
                if (type == kCGEventKeyDown) {
                    interceptor->m_overviewKeys.set(code);
                    if (code == 53) wm.exitOverview(pointer, false);
                }
                return nullptr;
            }
        }
    }
    if (type == kCGEventLeftMouseDown &&
        matchesAnyModifierChord(currentFlags, config.dragEverywhereModifiers, superModifiers) &&
        wm.beginDragEverywhere(pointer)) {
        interceptor->m_dragEverywhereActive = true;
        interceptor->updateCursor(zoomModifiers, true, location);
        return nullptr;
    }
    if (interceptor->m_dragEverywhereActive) {
        if (type == kCGEventLeftMouseDragged) {
            if (matchesAnyModifierChord(currentFlags, config.dragEverywhereModifiers, superModifiers)) {
                wm.dragWindowTo(pointer);
            }
            interceptor->updateCursor(zoomModifiers, zoomModifiers &&
                matchesAnyModifierChord(currentFlags, config.dragEverywhereModifiers, superModifiers), location);
            return nullptr;
        }
        if (type == kCGEventLeftMouseUp) {
            wm.endDragEverywhere(pointer);
            interceptor->m_dragEverywhereActive = false;
            interceptor->updateCursor(zoomModifiers, false, location);
            return nullptr;
        }
    }

    const int64_t mouseButton = (mouseDown || mouseUp || mouseDrag)
        ? CGEventGetIntegerValueField(event, kCGMouseEventButtonNumber) : -1;

    if (interceptor->m_pendingDesktopDownEvent && mouseButton == 0 && (mouseDrag || mouseUp)) {
        if (mouseDrag) {
            const double dx = location.x - interceptor->m_pendingDesktopDragOrigin.x;
            const double dy = location.y - interceptor->m_pendingDesktopDragOrigin.y;
            if (std::hypot(dx, dy) < 4.0) return nullptr;

            interceptor->m_pendingDesktopDownEvent.reset();
            interceptor->m_activePanButton = 0;
            interceptor->m_activePanModifiers.clear();
            interceptor->m_panIsDesktopDrag = true;
            interceptor->m_panGesture.handle(core::PanEvent::mouseDown, true,
                                             interceptor->m_pendingDesktopDragDisplayId);
            const core::Point totalDelta{static_cast<float>(dx), static_cast<float>(dy)};
            const core::PanUpdate update = interceptor->m_panGesture.handle(
                core::PanEvent::mouseDragged, true, 0, totalDelta);
            if (interceptor->m_panGesture.isPanning()) interceptor->m_mousePanDisplayId = update.displayId;
            wm.flushNativeInteractionForPan();
            wm.setPanning(interceptor->m_panGesture.isPanning());
            interceptor->updateCursor(true, true, location);
            if (!wm.overviewReturning() && update.displayId && (update.delta.x != 0 || update.delta.y != 0)) {
                if (Display* display = wm.displayById(*update.displayId)) {
                    const float multiplier = config.mouseMovementMultiplier;
                    wm.panCamera(*display, {update.delta.x * multiplier / display->state().scale(),
                                            update.delta.y * multiplier / display->state().scale()});
                }
            }
            return nullptr;
        }
        CFRef<CGEventRef> downEvent = std::move(interceptor->m_pendingDesktopDownEvent);
        interceptor->m_pendingDesktopDownEvent.reset();
        if (downEvent) CGEventTapPostEvent(proxy, downEvent.get());
        return event;
    }

    const bool activePanEvent = (mouseDrag || mouseUp) && interceptor->m_activePanButton.has_value() &&
        mouseButton == *interceptor->m_activePanButton;
    bool startingShortcutPan = false;
    std::vector<std::string> matchedPanModifiers;
    if (mouseDown && !interceptor->m_activePanButton.has_value()) {
        if (matchPanShortcut(mouseButton, currentFlags, config.panShortcuts, superModifiers, matchedPanModifiers)) {
            startingShortcutPan = true;
        } else if (mouseButton == 0 && config.dragDesktopToPan && !wm.overviewActive() &&
                   (currentFlags & kModifierMask) == 0 &&
                   !wm.isIgnoredDisplayAtPoint(pointer) &&
                   !wm.isPointInManagedWindowHalo(pointer) &&
                   isDesktopWallpaperAtPoint(location)) {
            interceptor->m_pendingDesktopDownEvent = CFRef<CGEventRef>::adopt(CGEventCreateCopy(event));
            interceptor->m_pendingDesktopDragOrigin = location;
            interceptor->m_pendingDesktopDragDisplayId = wm.displayForPoint(pointer).id();
            return nullptr;
        }
    }

    if ((mouseDown || mouseUp || mouseDrag) && !activePanEvent && !startingShortcutPan) {
        const uint64_t mask = mouseButton >= 0 && mouseButton < 64 ? uint64_t{1} << mouseButton : 0;
        if (interceptor->m_overviewButtons & mask) {
            if (mouseUp) interceptor->m_overviewButtons &= ~mask;
            return nullptr;
        }
        const bool overviewClick = mouseDown && !(zoomModifiers && type == kCGEventLeftMouseDown);
        const bool secondaryButton = type == kCGEventRightMouseDown || type == kCGEventRightMouseUp ||
            type == kCGEventRightMouseDragged || type == kCGEventOtherMouseDown ||
            type == kCGEventOtherMouseUp || type == kCGEventOtherMouseDragged;
        if (!rewindOnFocus && overviewClick && wm.selectOverviewPreview(pointer)) {
            interceptor->m_overviewButtons |= mask;
            return nullptr;
        }
        if (wm.overviewActive() && rewindOnFocus && (overviewClick || secondaryButton)) {
            if (mouseDown) {
                interceptor->m_overviewButtons |= mask;
                if (type == kCGEventLeftMouseDown) wm.exitOverview(pointer, true);
            }
            return nullptr;
        }
    }

    if (startingShortcutPan || activePanEvent || type == kCGEventFlagsChanged) {
        bool modifiersHeld = zoomModifiers;
        if (startingShortcutPan) {
            interceptor->m_activePanButton = mouseButton;
            interceptor->m_activePanModifiers = std::move(matchedPanModifiers);
            interceptor->m_panIsDesktopDrag = false;
            modifiersHeld = true;
        } else if (interceptor->m_activePanButton.has_value()) {
            if (interceptor->m_panIsDesktopDrag || interceptor->m_activePanModifiers.empty()) {
                modifiersHeld = true;
            } else {
                modifiersHeld = matchesModifierChord(currentFlags, interceptor->m_activePanModifiers, superModifiers);
            }
        }

        const bool handlePanState = startingShortcutPan || activePanEvent ||
            (type == kCGEventFlagsChanged && interceptor->m_activePanButton.has_value() &&
             !interceptor->m_panIsDesktopDrag && !interceptor->m_activePanModifiers.empty());

        bool consumed = false;
        if (handlePanState) {
            const core::PanEvent panEvent = mouseDown ? core::PanEvent::mouseDown :
                mouseUp ? core::PanEvent::mouseUp :
                mouseDrag ? core::PanEvent::mouseDragged : core::PanEvent::modifiersChanged;
            int64_t displayId = 0;
            if (mouseDown && modifiersHeld && !wm.isIgnoredDisplayAtPoint(pointer)) {
                displayId = wm.displayForPoint(pointer).id();
            }
            core::Point delta;
            if (mouseDrag) {
                delta = {static_cast<float>(CGEventGetIntegerValueField(event, kCGMouseEventDeltaX)),
                         static_cast<float>(CGEventGetIntegerValueField(event, kCGMouseEventDeltaY))};
            }
            const bool wasPanning = interceptor->m_panGesture.isPanning();
            const core::PanUpdate update = interceptor->m_panGesture.handle(panEvent, modifiersHeld, displayId, delta);
            if (interceptor->m_panGesture.isPanning()) interceptor->m_mousePanDisplayId = update.displayId;
            if (wasPanning && !interceptor->m_panGesture.isPanning()) {
                if (interceptor->m_mousePanDisplayId) {
                    if (Display* display = wm.displayById(*interceptor->m_mousePanDisplayId)) {
                        wm.finishCameraPan(*display);
                    }
                }
                interceptor->m_mousePanDisplayId.reset();
            }
            if (mouseUp) {
                interceptor->m_activePanButton.reset();
                interceptor->m_activePanModifiers.clear();
                interceptor->m_panIsDesktopDrag = false;
            }
            wm.setPanning(interceptor->m_panGesture.isPanning());
            if (!wm.overviewReturning() && update.displayId && (update.delta.x != 0 || update.delta.y != 0)) {
                if (Display* display = wm.displayById(*update.displayId)) {
                    const float multiplier = config.mouseMovementMultiplier;
                    wm.panCamera(*display, {update.delta.x * multiplier / display->state().scale(),
                                            update.delta.y * multiplier / display->state().scale()});
                }
            }
            consumed = update.consume;
        }

        if (type == kCGEventLeftMouseDown) {
            if (consumed) wm.flushNativeInteractionForPan();
            else {
                const auto target = CGEventGetIntegerValueField(event, kCGMouseEventWindowUnderMousePointerThatCanHandleThisEvent);
                wm.beginNativeInteraction(pointer,
                    target > 0 && target <= std::numeric_limits<uint32_t>::max() ? static_cast<uint32_t>(target) : 0);
            }
        } else if (type == kCGEventLeftMouseDragged) {
            if (consumed) wm.flushNativeInteractionForPan();
            else if (wm.noteNativeDrag(pointer)) consumed = true;
        } else if (type == kCGEventLeftMouseUp && !consumed) {
            wm.endNativeInteraction(pointer);
        }

        const bool cursorActive = zoomModifiers || interceptor->m_panGesture.isPanning();
        const bool draggingCursor = mouseDrag ? interceptor->m_panGesture.isPanning() :
            (!mouseDown && !mouseUp && interceptor->m_closedHandCursorActive && interceptor->m_panGesture.isPanning());
        interceptor->updateCursor(cursorActive, draggingCursor, location);

        if (consumed || (wm.overviewActive() && rewindOnFocus && type != kCGEventFlagsChanged)) return nullptr;
    } else if (type == kCGEventLeftMouseDown) {
        const auto target = CGEventGetIntegerValueField(event, kCGMouseEventWindowUnderMousePointerThatCanHandleThisEvent);
        wm.beginNativeInteraction(pointer,
            target > 0 && target <= std::numeric_limits<uint32_t>::max() ? static_cast<uint32_t>(target) : 0);
    } else if (type == kCGEventLeftMouseDragged) {
        if (wm.noteNativeDrag(pointer)) return nullptr;
    } else if (type == kCGEventLeftMouseUp) {
        wm.endNativeInteraction(pointer);
    }

    if (type == kCGEventMouseMoved) {
        interceptor->updateCursor(zoomModifiers,
            interceptor->m_closedHandCursorActive && interceptor->m_panGesture.isPanning(), location);
    }

    if (type == kCGEventKeyDown) {
        CGEventFlags flags = CGEventGetFlags(event);
        int64_t keycode = CGEventGetIntegerValueField(event, kCGKeyboardEventKeycode);
        const bool repeating = CGEventGetIntegerValueField(event, kCGKeyboardEventAutorepeat) != 0;

        if (matchesKeyShortcut(keycode, flags, config.temporarilyFullscreen, superModifiers)) {
            if (!repeating) (void)wm.toggleTemporaryFullscreen();
            return nullptr;
        }

        if (!repeating && matchesKeyShortcut(keycode, flags, config.centerCameraToFocus, superModifiers)) {
            wm.centerCameraToFocusedWindow();
            return nullptr;
        }
        if (!repeating && matchesKeyShortcut(keycode, flags, config.centerFocusToCamera, superModifiers)) {
            wm.centerFocusedWindowToCamera();
            return nullptr;
        }

        if (keycode == 35 && superHeld(flags, superModifiers) &&
            !hasUnconfiguredPinModifier(flags, superModifiers)) {
            if (!repeating) (void)wm.toggleFocusedWindowPin();
            return nullptr;
        }

        int index = -1;
        if (keycode >= 18 && keycode <= 21) index = keycode - 17; // 1-4
        else if (keycode == 23) index = 5;
        else if (keycode == 22) index = 6;
        else if (keycode == 26) index = 7;
        else if (keycode == 28) index = 8;
        else if (keycode == 25) index = 9;

        if (index != -1 && matchesAnyModifierChord(flags, config.bookmarksAddModifiers, superModifiers)) {
            if (wm.isIgnoredDisplayAtPoint(pointer)) return event;
            Display& display = wm.displayForPoint(pointer);
            wm.saveBookmark(display, index);
            return nullptr;
        }
        if (index != -1 && matchesAnyModifierChord(flags, config.bookmarksGotoModifiers, superModifiers)) {
            if (wm.isIgnoredDisplayAtPoint(pointer)) return event;
            Display& display = wm.displayForPoint(pointer);
            wm.loadBookmark(display, index);
            return NULL;
        }
    }

    return event;
}

} // namespace minfwm
