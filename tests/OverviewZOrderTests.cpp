#include "OverviewZOrder.hpp"

#include <iostream>
#include <vector>

namespace {

int failures = 0;

void expect(bool condition, const char* message) {
    if (!condition) {
        std::cerr << "FAIL: " << message << '\n';
        ++failures;
    }
}

void initialStartupOrderTests() {
    // WindowPool discovery order (e.g. runningApplications PID order) differs from
    // WindowServer front-to-back order (index 0 = frontmost, last = backmost).
    const std::vector<uint32_t> poolWids{101, 102, 103, 104};
    const std::vector<uint32_t> windowServerFrontToBack{103, 101, 104, 102};

    const auto order = minfwm::core::backToFrontIndices(poolWids, windowServerFrontToBack);
    std::vector<uint32_t> visited;
    visited.reserve(order.size());
    for (const std::size_t idx : order) visited.push_back(poolWids[idx]);

    // Back-to-front must visit 102 (backmost), then 104, then 101, then 103 (frontmost).
    expect(visited == std::vector<uint32_t>({102, 104, 101, 103}),
           "backToFrontIndices iterates backmost-to-frontmost regardless of pool order");
}

void mergeAndFocusUpdateTests() {
    const std::vector<uint32_t> live{20, 10, 30, 20, 0};
    const std::vector<uint32_t> previous{40, 10, 50};

    // Focused window 30 should be promoted to index 0, followed by remaining live
    // windows in order, then previous/offscreen windows not in live.
    const auto merged = minfwm::core::mergeFrontToBackOrder(live, previous, 30);
    expect(merged == std::vector<uint32_t>({30, 20, 10, 40, 50}),
           "mergeFrontToBackOrder puts focused window first and deduplicates");

    auto mutableOrder = merged;
    minfwm::core::promoteFocusedWindow(mutableOrder, 10);
    expect(mutableOrder == std::vector<uint32_t>({10, 30, 20, 40, 50}),
           "promoteFocusedWindow moves newly focused window to front while preserving others");

    minfwm::core::promoteFocusedWindow(mutableOrder, 99);
    expect(mutableOrder == std::vector<uint32_t>({99, 10, 30, 20, 40, 50}),
           "promoteFocusedWindow inserts unseen focused window at front");
}

void zOrderAndTieTests() {
    std::vector<uint32_t> frontToBack{300, 200, 100};
    const double zFront = minfwm::core::assignOverviewZOrder(frontToBack, 300);
    const double zMid = minfwm::core::assignOverviewZOrder(frontToBack, 200);
    const double zBack = minfwm::core::assignOverviewZOrder(frontToBack, 100);
    const double zUnknown1 = minfwm::core::assignOverviewZOrder(frontToBack, 400);
    const double zUnknown2 = minfwm::core::assignOverviewZOrder(frontToBack, 500);

    expect(zFront == 0.0 && zMid == -1.0 && zBack == -2.0,
           "front-to-back order maps to descending Core Animation zPosition");
    expect(zFront > zMid && zMid > zBack && zBack > zUnknown1 && zUnknown1 > zUnknown2,
           "unknown windows append strictly behind known windows without ties");

    // Ties: windows absent from frontToBack must be drawn before known windows,
    // preserving their relative pool order.
    const std::vector<uint32_t> poolWids{1, 2, 3, 4};
    const std::vector<uint32_t> partialFrontToBack{2};
    const auto indices = minfwm::core::backToFrontIndices(poolWids, partialFrontToBack);
    std::vector<uint32_t> visited;
    for (const std::size_t idx : indices) visited.push_back(poolWids[idx]);
    expect(visited == std::vector<uint32_t>({1, 3, 4, 2}),
           "unknown windows precede known front windows in stable pool order");
}

} // namespace

int main() {
    initialStartupOrderTests();
    mergeAndFocusUpdateTests();
    zOrderAndTieTests();
    if (failures == 0) {
        std::cout << "PASS: OverviewZOrderTests" << std::endl;
    }
    return failures ? 1 : 0;
}
