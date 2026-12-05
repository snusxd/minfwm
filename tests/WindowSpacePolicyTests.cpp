#include "WindowSpacePolicy.hpp"

#include <iostream>

namespace {

int failures = 0;

void expect(bool condition, const char* message) {
    if (!condition) {
        std::cerr << "FAIL: " << message << '\n';
        ++failures;
    }
}

} // namespace

int main() {
    using namespace minfwm::core;

    expect(shouldKeepUnlistedWindow(42, true, true),
           "unlisted window still present in session IDs (off-Space) is kept");
    expect(!shouldKeepUnlistedWindow(42, true, false),
           "unlisted window absent from session IDs is evicted");
    expect(shouldKeepUnlistedWindow(42, false, false),
           "failed session ID query never evicts a known WID");
    expect(!shouldKeepUnlistedWindow(0, true, true),
           "zero-WID unlisted window cannot be matched to session IDs");

    expect(classifyWindowSpace(true, true) == WindowSpaceAction::skipFullscreen,
           "fullscreen window on active space is skipped as fullscreen");
    expect(classifyWindowSpace(true, false) == WindowSpaceAction::skipFullscreen,
           "fullscreen window on inactive space is skipped as fullscreen");
    expect(classifyWindowSpace(false, false) == WindowSpaceAction::skipInactiveSpace,
           "non-fullscreen window on inactive space is skipped");
    expect(classifyWindowSpace(false, true) == WindowSpaceAction::manage,
           "normal window on active space is managed");

    expect(shouldSyncPhysicalToVirtual(WindowSpaceAction::manage),
           "managed window syncs physical geometry");
    expect(!shouldSyncPhysicalToVirtual(WindowSpaceAction::skipFullscreen),
           "fullscreen window does not overwrite virtualRect");
    expect(!shouldSyncPhysicalToVirtual(WindowSpaceAction::skipInactiveSpace),
           "inactive-space window does not overwrite virtualRect");

    expect(shouldRenderOnSpace(WindowSpaceAction::manage),
           "managed window is rendered");
    expect(!shouldRenderOnSpace(WindowSpaceAction::skipFullscreen),
           "fullscreen window is not rendered/hidden/suspended");
    expect(!shouldRenderOnSpace(WindowSpaceAction::skipInactiveSpace),
           "inactive-space window is not rendered/hidden/suspended");

    return failures == 0 ? 0 : 1;
}
