#pragma once

#include <string>
#include <vector>
#include <string_view>
#include "../core/Geometry.hpp"

namespace minfwm {

struct ConfigSnapshot {
    bool enableWindowShadows = false;
    bool invertZoomScrollDirection = false;
    bool trackInvertZoomDirection = false;
    bool rewindOnFocus = true;
    bool overviewPreviews = true;
    bool centerOnCmdTab = true;
    bool dragDesktopToPan = false;
    bool animationsEnabled = true;
    bool snapEnabled = true;
    float snapThreshold = 32.0f;
    core::SnapTuning snapHorizontalTuning = core::SnapTuning::automatic;
    core::SnapTuning snapVerticalTuning = core::SnapTuning::automatic;
    float animationSpeed = 1.0f;
    std::string zoomedEscCenter = "screen";
    std::string multiDisplayMode = "isolated";
    std::vector<std::string> ignoredDisplays;
    float mouseMovementMultiplier = 1.0f;
    float trackpadMovementMultiplier = 1.0f;
    bool trackpadInvertX = false;
    bool trackpadInvertY = false;
    float overscanBufferPx = 500.0f;
    std::vector<std::string> whitelist = {"Terminal", "Music"};
    std::string spawnBehavior = "center";
    bool pinsAlwaysOnTop = true;
    std::vector<std::string> superModifiers = {"Cmd", "Alt"};
    std::vector<std::vector<std::string>> panShortcuts = {{"Super", "LMB"}};
    std::vector<std::vector<std::string>> centerCameraToFocus = {{"Super", "F"}};
    std::vector<std::vector<std::string>> centerFocusToCamera = {{"Super", "S"}};
    std::vector<std::vector<std::string>> temporarilyFullscreen = {{"Super", "Ctrl", "F"}};
    std::vector<std::vector<std::string>> dragEverywhereModifiers = {{"Super", "Ctrl"}};
    std::vector<std::vector<std::string>> bookmarksAddModifiers = {{"Super"}};
    std::vector<std::vector<std::string>> bookmarksGotoModifiers = {{"Super", "Shift"}};
    bool bookmarksSaveFocus = true;
};

class ConfigManager {
public:
    static ConfigManager& instance() {
        static ConfigManager instance;
        return instance;
    }

    bool load(std::string* error = nullptr);
    ConfigSnapshot snapshot() const;
    const ConfigSnapshot& current() const noexcept { return m_snapshot; }

    static bool parseText(std::string_view text, ConfigSnapshot& out, std::string& error);

private:
    ConfigManager() = default;

    ConfigSnapshot m_snapshot;
};

} // namespace minfwm
