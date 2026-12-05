#pragma once

#include <cstdint>

namespace minfwm::core {

enum class WindowSpaceAction {
    manage,
    skipFullscreen,
    skipInactiveSpace,
};

/// Returns true when a window omitted from an AX list should stay in the pool.
[[nodiscard]] constexpr bool shouldKeepUnlistedWindow(std::uint32_t wid,
                                                      bool hasLiveSessionIds,
                                                      bool inSessionIds) noexcept {
    if (wid == 0) return false;
    return !hasLiveSessionIds || inSessionIds;
}

/// Classifies whether a window should be managed on the current Space.
[[nodiscard]] constexpr WindowSpaceAction classifyWindowSpace(bool isFullScreen,
                                                              bool isOnActiveSpace) noexcept {
    if (isFullScreen) return WindowSpaceAction::skipFullscreen;
    if (!isOnActiveSpace) return WindowSpaceAction::skipInactiveSpace;
    return WindowSpaceAction::manage;
}

/// Returns true when AX move/resize notifications should update virtualRect.
[[nodiscard]] constexpr bool shouldSyncPhysicalToVirtual(WindowSpaceAction action) noexcept {
    return action == WindowSpaceAction::manage;
}

/// Returns true when updateWindows should render, hide, or suspend the window.
[[nodiscard]] constexpr bool shouldRenderOnSpace(WindowSpaceAction action) noexcept {
    return action == WindowSpaceAction::manage;
}

} // namespace minfwm::core
