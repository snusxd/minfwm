#pragma once

#include <cstdint>
#include <optional>
#include <span>

namespace minfwm::core {

struct Point {
    float x = 0.0f;
    float y = 0.0f;
};

struct Size {
    float width = 0.0f;
    float height = 0.0f;
};

struct Rect {
    float x = 0.0f;
    float y = 0.0f;
    float w = 0.0f;
    float h = 0.0f;

    [[nodiscard]] constexpr float left() const noexcept { return x; }
    [[nodiscard]] constexpr float top() const noexcept { return y; }
    [[nodiscard]] constexpr float right() const noexcept { return x + w; }
    [[nodiscard]] constexpr float bottom() const noexcept { return y + h; }

    [[nodiscard]] Rect expanded(float amount) const noexcept;
    [[nodiscard]] Rect translated(Point delta) const noexcept;
    [[nodiscard]] bool intersects(const Rect& other) const noexcept;
};

struct DisplayGeometry {
    std::int64_t id = 0;
    Rect bounds;
};

[[nodiscard]] bool canUseNativePosition(Rect frame, Rect usableBounds) noexcept;

// Returns the camera position (at scale = 1) that centers `rect` within
// `usableBounds` on a display with `bounds`, clamping `y` so windows taller
// than `usableBounds` do not extend above `usableBounds.y`.
[[nodiscard]] Point cameraTargetToCenterRect(Rect rect, Rect bounds, Rect usableBounds) noexcept;

// Returns the virtual top-left origin that centers a window of `windowSize`
// within `usableBounds` for a display at `camera` and `scale`, clamping `y`
// so windows taller than `usableBounds` do not extend above `usableBounds.y`.
[[nodiscard]] Point windowOriginToCenterInUsableBounds(
    Size windowSize, Point camera, float scale, Rect bounds, Rect usableBounds) noexcept;

enum class SnapTuning { automatic, leading, center, trailing };

// Snaps a panning camera viewport to the edges of a nearby near-fullscreen window.
[[nodiscard]] Rect snapViewportToNearFullscreenWindow(Rect previousViewport, Rect viewport,
                                                       Rect window, float edgeThreshold,
                                                       SnapTuning horizontal = SnapTuning::automatic,
                                                       SnapTuning vertical = SnapTuning::automatic) noexcept;

[[nodiscard]] std::optional<std::int64_t> nearestDisplay(
    std::span<const DisplayGeometry> displays, Point point) noexcept;

} // namespace minfwm::core

namespace minfwm {

// Compatibility alias for the existing Objective-C++ adapter surface.
using VirtualRect = core::Rect;

} // namespace minfwm
