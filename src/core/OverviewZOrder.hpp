#pragma once

#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <limits>
#include <unordered_map>
#include <unordered_set>
#include <vector>

namespace minfwm::core {

/// Builds a deduplicated front-to-back window ID list.
/// If `focusedWid` is non-zero, it is placed at index 0 (frontmost), followed by
/// `liveFrontToBack` in order, then any remaining IDs from `previousFrontToBack`.
[[nodiscard]] inline std::vector<uint32_t> mergeFrontToBackOrder(
    const std::vector<uint32_t>& liveFrontToBack,
    const std::vector<uint32_t>& previousFrontToBack = {},
    uint32_t focusedWid = 0) {
    std::vector<uint32_t> merged;
    merged.reserve((focusedWid ? 1 : 0) + liveFrontToBack.size() + previousFrontToBack.size());
    std::unordered_set<uint32_t> seen;
    seen.reserve(merged.capacity());

    const auto append = [&](uint32_t wid) {
        if (wid != 0 && seen.insert(wid).second) {
            merged.push_back(wid);
        }
    };

    append(focusedWid);
    for (uint32_t wid : liveFrontToBack) append(wid);
    for (uint32_t wid : previousFrontToBack) append(wid);
    return merged;
}

/// Promotes `focusedWid` to index 0 (frontmost) of `frontToBack`, preserving
/// the relative order of all other windows.
inline void promoteFocusedWindow(std::vector<uint32_t>& frontToBack, uint32_t focusedWid) {
    if (focusedWid == 0) return;
    auto it = std::find(frontToBack.begin(), frontToBack.end(), focusedWid);
    if (it == frontToBack.begin()) return;
    if (it == frontToBack.end()) {
        frontToBack.insert(frontToBack.begin(), focusedWid);
        return;
    }
    std::rotate(frontToBack.begin(), it, std::next(it));
}

/// Returns the Core Animation `zPosition` / hit-test rank for `wid` given a
/// front-to-back ordering (index 0 = frontmost = 0.0, backmost = -(N-1)).
/// Appends unknown non-zero IDs to the back of `frontToBack` so every window
/// has a distinct, stable rank behind known windows.
[[nodiscard]] inline double assignOverviewZOrder(std::vector<uint32_t>& frontToBack, uint32_t wid) {
    if (wid == 0) return -static_cast<double>(frontToBack.size());
    auto it = std::find(frontToBack.begin(), frontToBack.end(), wid);
    if (it == frontToBack.end()) {
        frontToBack.push_back(wid);
        it = std::prev(frontToBack.end());
    }
    return -static_cast<double>(std::distance(frontToBack.begin(), it));
}

/// Returns indices into `windowIds` ordered back-to-front according to `frontToBack`
/// (backmost window first, frontmost window last).
/// Windows not present in `frontToBack` are treated as backmost, preserving
/// their relative order in `windowIds`.
[[nodiscard]] inline std::vector<std::size_t> backToFrontIndices(
    const std::vector<uint32_t>& windowIds,
    const std::vector<uint32_t>& frontToBack) {
    std::unordered_map<uint32_t, std::size_t> rank;
    rank.reserve(frontToBack.size());
    for (std::size_t i = 0; i < frontToBack.size(); ++i) {
        rank.try_emplace(frontToBack[i], i);
    }

    std::vector<std::size_t> indices(windowIds.size());
    for (std::size_t i = 0; i < windowIds.size(); ++i) indices[i] = i;

    const auto rankOf = [&](uint32_t wid) -> std::size_t {
        if (wid == 0) return std::numeric_limits<std::size_t>::max();
        const auto found = rank.find(wid);
        return found != rank.end() ? found->second : std::numeric_limits<std::size_t>::max();
    };

    std::stable_sort(indices.begin(), indices.end(), [&](std::size_t lhs, std::size_t rhs) {
        // Larger front-to-back index means further back -> drawn/promoted first.
        return rankOf(windowIds[lhs]) > rankOf(windowIds[rhs]);
    });
    return indices;
}

} // namespace minfwm::core
