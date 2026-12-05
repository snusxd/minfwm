#pragma once

#import <AppKit/AppKit.h>
#include <memory>
#include <vector>
#include <map>
#include <set>
#include <tuple>
#include <unordered_map>
#include <unordered_set>
#include "Camera.hpp"
#include "WindowPool.hpp"
#include "../core/DisplayState.hpp"
#include "../core/NativeWindowInteraction.hpp"
#include "AXBackend.hpp"
#include "YabaiSA.hpp"
#include "WindowRenderer.hpp"
#include "OverviewPreview.hpp"

namespace minfwm {

class Display {
public:
    Display(int64_t displayId, core::Rect bounds, WindowPool::WindowIdResolver windowIdResolver = nullptr,
            std::optional<core::Rect> usableBounds = {})
        : m_id(displayId), m_state(core::DisplayGeometry{displayId, bounds}), m_usableBounds(usableBounds.value_or(bounds)) {
        m_windowPool = std::make_unique<WindowPool>(windowIdResolver);
    }

    int64_t id() const { return m_id; }
    Camera& camera() { return m_state.camera(); }
    const core::DisplayState& state() const { return m_state; }
    core::DisplayState& state() { return m_state; }
    WindowPool& windowPool() { return *m_windowPool; }
    core::Rect usableBounds() const { return m_usableBounds; }

    void saveBookmark(int index, std::shared_ptr<ClientWindow> focusedWindow, bool saveFocus) {
        m_state.saveBookmark(index);
        if (saveFocus && focusedWindow) m_bookmarkFocus[index] = focusedWindow;
        else m_bookmarkFocus.erase(index);
    }

    bool updateScreen(core::Rect bounds, core::Rect usableBounds) {
        if (!m_state.updateGeometry(core::DisplayGeometry{m_id, bounds})) return false;
        m_usableBounds = usableBounds;
        return true;
    }

    std::shared_ptr<ClientWindow> loadBookmark(int index) {
        if (!m_state.loadBookmark(index)) return {};
        const auto bookmark = m_bookmarkFocus.find(index);
        return bookmark == m_bookmarkFocus.end() ? std::shared_ptr<ClientWindow>{} : bookmark->second.lock();
    }

private:
    int64_t m_id;
    core::DisplayState m_state;
    std::unique_ptr<WindowPool> m_windowPool;
    core::Rect m_usableBounds;
    std::map<int, std::weak_ptr<ClientWindow>> m_bookmarkFocus;
};

class WindowManager {
public:
    static WindowManager& instance() {
        static WindowManager instance;
        return instance;
    }

    bool initialize(bool allowAdministratorLoad = true);
    void refreshDisplays();
    void activeSpaceChanged();
    void refreshWindowSpaceState();
    void shutdown();
    bool saveLayoutSnapshot(std::string& error);
    void finishLayoutRestore();
    
    // Get display for a window or camera
    Display& mainDisplay();
    Display& displayForPoint(core::Point point);
    bool isIgnoredDisplayAtPoint(core::Point point) const;
    bool isWindowOnIgnoredDisplay(AXUIElementRef window) const;
    Display* displayById(int64_t id);
    Display& displayForWindow(AXUIElementRef window);
    
    void updateWindows(int64_t displayId = 0);
    void adoptWindow(Display& display, const std::shared_ptr<ClientWindow>& window);
    void centerWindow(std::shared_ptr<ClientWindow> window);
    void advanceWindowAnimation(ClientWindow& window, double now, float speed = 1.0f,
                                bool enabled = true);
    bool toggleFocusedWindowPin();
    bool toggleTemporaryFullscreen();
    bool panCamera(Display& display, core::Point delta);
    void finishCameraPan(Display& display, bool snap = true);
    void centerCameraToFocusedWindow();
    void centerFocusedWindowToCamera();
    void saveBookmark(Display& display, int index);
    void loadBookmark(Display& display, int index);
    void centerCameraOnWindow(AXUIElementRef element);
    void syncPhysicalToVirtual(AXUIElementRef element);
    void beginNativeInteraction(core::Point pointer, uint32_t eventWindow = 0);
    bool noteNativeDrag(core::Point pointer);
    void endNativeInteraction(std::optional<core::Point> pointer = std::nullopt);
    void flushNativeInteractionForPan();
    bool isPointInManagedWindowHalo(core::Point pointer) const;
    bool beginDragEverywhere(core::Point pointer);
    void dragWindowTo(core::Point pointer);
    bool endDragEverywhere(core::Point pointer);
    void cancelDragEverywhere();
    bool requestOverviewZoom(core::Point pointer, float delta);
    bool overviewActive() const;
    bool overviewReturning() const;
    void exitOverview(core::Point pointer, bool selectWindow);
    bool selectOverviewPreview(core::Point pointer);

    // Helpers to find window across pools
    std::shared_ptr<ClientWindow> findWindow(AXUIElementRef element) const;
    void removeWindow(AXUIElementRef element);
    void removeWindowsForPid(pid_t pid);
    void setApplicationState(pid_t pid, std::string name, bool hidden);
    void reconcileApplicationWindows(pid_t pid, const std::vector<AXUIElementRef>& liveWindows,
                                     const std::unordered_set<uint32_t>* liveSessionIds = nullptr);

    bool isPanning() const { return m_isPanning; }
    bool nativeInteractionPending() const { return m_nativePointerHeld || m_nativeCommitPending; }
    void setPanning(bool panning) { m_isPanning = panning; requestFrame(); }
    using FrameWakeCallback = std::function<void()>;
    void setFrameWakeCallback(FrameWakeCallback callback) { m_frameWakeCallback = std::move(callback); }
    void requestFrame();
    [[nodiscard]] bool needsFrame() const;
    [[nodiscard]] bool isAnimating() const;

private:
    friend struct WindowInteractionTestAccess;
    WindowManager() = default;

    NSScreen* screenForDisplay(int64_t displayId) const;
    bool isIgnoredDisplay(int64_t displayId) const;
    float axTopOriginForScreen(NSScreen* screen) const;
    bool isWhitelisted(const ClientWindow& window) const;
    void commitNativeInteraction();
    void refreshWindowSnapshot(double now);
    void retireNativeInteraction(const std::shared_ptr<ClientWindow>& window);
    bool updateNativeInteraction(const std::shared_ptr<ClientWindow>& window, double now);
    bool moveWindowToDisplay(const std::shared_ptr<ClientWindow>& window, Display& target,
                             core::Rect physical);
    bool releaseWindowToIgnoredDisplay(const std::shared_ptr<ClientWindow>& window,
                                       core::Rect physical);
    std::shared_ptr<ClientWindow> windowAtPoint(core::Point pointer, bool verifyPreview = false) const;
    void cancelOverviewSelection(const char* reason);
    void applyOverviewExit();
    void restoreLayoutSnapshot();
    bool restoreTemporaryFullscreen();
    bool applyTemporaryFullscreen();

    std::vector<std::unique_ptr<Display>> m_displays;
    bool m_isPanning = false;
    bool m_initialized = false;
    CFRef<AXUIElementRef> m_focusedWindow;
    double m_focusRefreshTime = 0;
    double m_windowRefreshTime = 0;
    bool m_nativePointerHeld = false;
    bool m_nativeCommitPending = false;
    double m_nativeCommitTime = 0;
    std::vector<std::shared_ptr<ClientWindow>> m_nativeCandidates;
    struct NativeInteraction {
        std::optional<core::NativeWindowInteraction> geometry;
        int64_t displayId;
        core::Rect canvas, visual;
        core::Point pointer;
        float scale;
        core::Point currentPointer;
        core::Point camera;
        bool dragged = false;
        bool nativeOwned = false;
        bool nativeMoved = false;
        bool interceptedDrag = false;
        std::optional<double> completeAt;
        bool observationValid = false;
    };
    std::weak_ptr<ClientWindow> m_nativeWindow;
    std::map<const ClientWindow*, NativeInteraction> m_nativeInteractions;
    core::Point m_nativePointer{};
    using NativePresentationRead = std::function<std::optional<NativeWindowPresentation>(uint32_t)>;
    NativePresentationRead m_readNativePresentation = readNativeWindowPresentation;
    std::shared_ptr<ClientWindow> m_draggedWindow;
    int64_t m_draggedWindowDisplayId = 0;
    bool m_dragEverywhereMoved = false;
    std::optional<core::Rect> m_dragStartVirtualRect;
    core::Point m_dragPointerOffset{};
    struct ZoomRequest { int64_t displayId; core::Point anchor; float delta; };
    std::optional<ZoomRequest> m_zoomRequest;
    struct TemporaryFullscreen {
        std::shared_ptr<ClientWindow> window;
        core::Rect originalRect;
        double layerRefreshTime = 0;
    };
    std::optional<TemporaryFullscreen> m_temporaryFullscreen;
    bool m_temporaryFullscreenRequested = false;
    struct OverviewExit { core::Point pointer; bool selectWindow; };
    std::optional<OverviewExit> m_overviewExit;
    std::map<int64_t, double> m_zoomFrameTimes;
    std::shared_ptr<ClientWindow> m_overviewFocus;
    struct OverviewSelection {
        std::weak_ptr<ClientWindow> window;
        int64_t displayId;
        uint32_t wid;
        double expires;
    };
    std::optional<OverviewSelection> m_overviewSelection;
    std::weak_ptr<ClientWindow> m_lastFocusedWindow;
    std::weak_ptr<ClientWindow> m_pendingBookmarkFocus;
    int m_pendingBookmarkFocusIndex = 0;
    std::map<pid_t, std::string> m_applicationNames;
    std::set<pid_t> m_hiddenApplications;
    std::optional<std::unordered_set<uint32_t>> m_onscreenWindows;
    std::unordered_set<uint64_t> m_activeSpaces;
    std::map<int64_t, std::vector<uint32_t>> m_overviewWindowOrders;
    std::vector<uint32_t> m_sessionWindowOrder;
    OverviewPreview m_overviewPreviews;
    struct OverviewTrace {
        double since = 0;
        double totalSeconds = 0;
        double maxSeconds = 0;
        std::size_t frames = 0;
        std::size_t liveUpdates = 0;
        std::size_t previewFrames = 0;
    };
    OverviewTrace m_overviewTrace;
    std::vector<OnscreenWindowSnapshotEntry> m_windowHitTestSnapshot;
    struct SavedWindowLayout {
        core::Rect rect;
    };
    std::map<std::tuple<int64_t, pid_t, uint32_t>, SavedWindowLayout> m_savedWindowLayouts;
    AXBackend m_axBackend;
    YabaiSABackend m_yabaiBackend;
    WindowRenderer m_renderer{m_axBackend, m_yabaiBackend};
    FrameWakeCallback m_frameWakeCallback;
    int m_frameDirtyCount = 0;
    std::unordered_set<int64_t> m_cameraAnimatingDisplays;
    std::unordered_set<int64_t> m_zoomAnimatingDisplays;
    std::unordered_map<int64_t, float> m_lastDisplayScales;
    std::unordered_set<int64_t> m_ignoredDisplayIds;
    std::unordered_set<int64_t> m_connectedDisplayIds;
    std::vector<core::Rect> m_ignoredDisplayBounds;
};

} // namespace minfwm
