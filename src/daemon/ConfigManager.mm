#include "ConfigManager.hpp"

#import <Foundation/Foundation.h>

#include <toml.hpp>

#include <algorithm>
#include <cmath>
#include <fstream>
#include <iostream>
#include <limits>
#include <sstream>
#include <string>
#include <utility>

namespace {

using TomlTable = toml::table;
using TomlNode = toml::node;

const TomlTable* tableAt(const TomlTable& root, std::string_view name, std::string& error) {
    const TomlNode* node = root.get(name);
    if (!node) return nullptr;
    const TomlTable* table = node->as_table();
    if (!table) error = "[" + std::string(name) + "] must be a table";
    return table;
}

bool rejectUnknownKeys(const TomlTable& root, const std::vector<std::string_view>& allowedTables,
                       const std::vector<std::string_view>& legacyKeys, std::string& error) {
    for (const auto& [key, node] : root) {
        const bool isTable = std::find(allowedTables.begin(), allowedTables.end(), key) != allowedTables.end();
        const bool isLegacyKey = std::find(legacyKeys.begin(), legacyKeys.end(), key) != legacyKeys.end();
        if ((isTable && !node.is_table()) || (!isTable && !isLegacyKey)) {
            error = "unsupported key or table \"" + std::string(key) + "\"";
            return false;
        }
    }
    return true;
}

bool rejectUnknownKeys(const TomlTable& table, std::string_view section,
                       const std::vector<std::string_view>& allowedKeys, std::string& error) {
    for (const auto& [key, node] : table) {
        (void)node;
        if (std::find(allowedKeys.begin(), allowedKeys.end(), key) == allowedKeys.end()) {
            error = "unsupported key \"" + std::string(section) + "." + std::string(key) + "\"";
            return false;
        }
    }
    return true;
}

const TomlNode* get(const TomlTable& root, const TomlTable* table, std::string_view key,
                    std::string& error) {
    const TomlNode* nested = table ? table->get(key) : nullptr;
    const TomlNode* legacy = root.get(key);
    if (nested && legacy) {
        error = "option \"" + std::string(key) + "\" is defined both at the root and in its table";
        return nullptr;
    }
    return nested ? nested : legacy;
}

bool readBool(const TomlTable& root, const TomlTable* table, std::string_view key,
              bool& out, std::string& error) {
    const TomlNode* node = get(root, table, key, error);
    if (!error.empty()) return false;
    if (!node) return true;
    if (!node->is_boolean()) {
        error = std::string(key) + " must be a boolean";
        return false;
    }
    const auto value = node->value<bool>();
    if (!value) {
        error = std::string(key) + " must be a boolean";
        return false;
    }
    out = *value;
    return true;
}

bool readString(const TomlTable& root, const TomlTable* table, std::string_view key,
                std::string& out, std::string& error) {
    const TomlNode* node = get(root, table, key, error);
    if (!error.empty()) return false;
    if (!node) return true;
    const auto value = node->value<std::string>();
    if (!value) {
        error = std::string(key) + " must be a string";
        return false;
    }
    out = *value;
    return true;
}

bool readOverscan(const TomlTable& root, const TomlTable* table, float& out, std::string& error) {
    const TomlNode* node = get(root, table, "overscan-buffer-px", error);
    if (!error.empty()) return false;
    if (!node) return true;

    double value = 0.0;
    if (const auto floating = node->value<double>()) {
        value = *floating;
    } else if (const auto integer = node->value<std::int64_t>()) {
        value = static_cast<double>(*integer);
    } else {
        error = "overscan-buffer-px must be a number from 0 to 100000";
        return false;
    }

    if (!std::isfinite(value) || value < 0.0 || value > 100000.0) {
        error = "overscan-buffer-px must be a finite number from 0 to 100000";
        return false;
    }
    out = static_cast<float>(value);
    return true;
}

bool readMouseMovementMultiplier(const TomlTable& root, const TomlTable* table,
                                 float& out, std::string& error) {
    const TomlNode* node = get(root, table, "mouse-movement-multiplier", error);
    if (!error.empty()) return false;
    if (!node) return true;

    double value = 0.0;
    if (const auto floating = node->value<double>()) {
        value = *floating;
    } else if (const auto integer = node->value<std::int64_t>()) {
        value = static_cast<double>(*integer);
    } else {
        error = "mouse-movement-multiplier must be a finite non-negative number";
        return false;
    }

    if (!std::isfinite(value) || value < 0.0 || value > std::numeric_limits<float>::max()) {
        error = "mouse-movement-multiplier must be a finite non-negative number representable as float";
        return false;
    }
    out = static_cast<float>(value);
    return true;
}

bool readTrackpadMovementMultiplier(const TomlTable& root, const TomlTable* table,
                                    float& out, std::string& error) {
    const TomlNode* node = get(root, table, "trackpad-movement-multiplier", error);
    if (!error.empty()) return false;
    if (!node) return true;

    double value = 0.0;
    if (const auto floating = node->value<double>()) {
        value = *floating;
    } else if (const auto integer = node->value<std::int64_t>()) {
        value = static_cast<double>(*integer);
    } else {
        error = "trackpad-movement-multiplier must be a finite non-negative number";
        return false;
    }

    if (!std::isfinite(value) || value < 0.0 || value > std::numeric_limits<float>::max()) {
        error = "trackpad-movement-multiplier must be a finite non-negative number representable as float";
        return false;
    }
    out = static_cast<float>(value);
    return true;
}

bool readWhitelist(const TomlTable& root, const TomlTable* table,
                   std::vector<std::string>& out, std::string& error) {
    const TomlNode* node = get(root, table, "whitelist", error);
    if (!error.empty()) return false;
    if (!node) return true;
    const toml::array* values = node->as_array();
    if (!values) {
        error = "whitelist must be an array of non-empty strings";
        return false;
    }

    std::vector<std::string> parsed;
    parsed.reserve(values->size());
    for (const TomlNode& item : *values) {
        const auto value = item.value<std::string>();
        if (!value || value->empty()) {
            error = "whitelist must be an array of non-empty strings";
            return false;
        }
        parsed.push_back(*value);
    }
    out = std::move(parsed);
    return true;
}

bool readIgnoredDisplays(const TomlTable& root, const TomlTable* table,
                         std::vector<std::string>& out, std::string& error) {
    const TomlNode* node = get(root, table, "ignored-displays", error);
    if (!error.empty()) return false;
    if (!node) return true;
    const toml::array* values = node->as_array();
    if (!values) {
        error = "ignored-displays must be an array of non-empty display names";
        return false;
    }
    std::vector<std::string> parsed;
    parsed.reserve(values->size());
    for (const TomlNode& item : *values) {
        const auto value = item.value<std::string>();
        if (!value || value->empty() || std::find(parsed.begin(), parsed.end(), *value) != parsed.end()) {
            error = "ignored-displays must contain unique, non-empty display names";
            return false;
        }
        parsed.push_back(*value);
    }
    out = std::move(parsed);
    return true;
}

bool readSuperKey(const TomlTable* table, std::vector<std::string>& out, std::string& error) {
    if (!table) return true;
    const TomlNode* node = table->get("super");
    if (!node) return true;
    const toml::array* values = node->as_array();
    if (!values || values->empty()) {
        error = "keybinds.super must be a non-empty array of Cmd, Alt, Shift, or Ctrl strings";
        return false;
    }

    std::vector<std::string> parsed;
    parsed.reserve(values->size());
    for (const TomlNode& item : *values) {
        const auto value = item.value<std::string>();
        if (!value || (*value != "Cmd" && *value != "Alt" && *value != "Shift" && *value != "Ctrl") ||
            std::find(parsed.begin(), parsed.end(), *value) != parsed.end()) {
            error = "keybinds.super must contain unique Cmd, Alt, Shift, or Ctrl strings";
            return false;
        }
        parsed.push_back(*value);
    }
    out = std::move(parsed);
    return true;
}

enum class ShortcutKind {
    key,
    modifiers,
    mousePan,
};

bool isModifierToken(std::string_view token) {
    return token == "Super" || token == "Cmd" || token == "Alt" ||
           token == "Shift" || token == "Ctrl";
}

bool isMouseButtonToken(std::string_view token) {
    if (token == "LMB" || token == "RMB" || token == "MMB") return true;
    if (token.size() < 3 || token.substr(0, 2) != "MB") return false;
    const std::string_view digits = token.substr(2);
    if (digits[0] < '1' || digits[0] > '9') return false;
    int value = 0;
    for (char ch : digits) {
        if (ch < '0' || ch > '9') return false;
        value = value * 10 + (ch - '0');
        if (value > 32) return false;
    }
    return value >= 4 && value <= 32;
}

bool parseSingleShortcut(const toml::array& values, std::string_view name, ShortcutKind kind,
                         std::vector<std::string>& out, std::string& error) {
    const std::size_t minSize = kind == ShortcutKind::key ? 2 : 1;
    if (values.size() < minSize) {
        error = "keybinds." + std::string(name) + " shortcut is missing required tokens";
        return false;
    }

    std::vector<std::string> parsed;
    parsed.reserve(values.size());
    const std::size_t modEnd = kind == ShortcutKind::modifiers ? values.size() : values.size() - 1;
    for (std::size_t i = 0; i < modEnd; ++i) {
        const auto modifier = values[i].value<std::string>();
        if (!modifier || !isModifierToken(*modifier) ||
            std::find(parsed.begin(), parsed.end(), *modifier) != parsed.end()) {
            error = "keybinds." + std::string(name) +
                " must contain unique Super, Cmd, Alt, Shift, or Ctrl modifiers";
            return false;
        }
        parsed.push_back(*modifier);
    }

    if (kind == ShortcutKind::key) {
        const auto key = values[values.size() - 1].value<std::string>();
        if (!key || key->size() != 1 || (*key)[0] < 'A' || (*key)[0] > 'Z') {
            error = "keybinds." + std::string(name) + " must end with an uppercase A-Z key";
            return false;
        }
        parsed.push_back(*key);
    } else if (kind == ShortcutKind::mousePan) {
        const auto button = values[values.size() - 1].value<std::string>();
        if (!button || !isMouseButtonToken(*button)) {
            error = "keybinds." + std::string(name) +
                " must end with LMB, RMB, MMB, or MB4..MB32";
            return false;
        }
        parsed.push_back(*button);
    }

    out = std::move(parsed);
    return true;
}

bool readShortcutList(const TomlTable* table, std::string_view name, ShortcutKind kind,
                      std::vector<std::vector<std::string>>& out, std::string& error) {
    if (!table) return true;
    const TomlNode* node = table->get(name);
    if (!node) return true;
    const toml::array* values = node->as_array();
    if (!values) {
        error = "keybinds." + std::string(name) + " must be an array";
        return false;
    }
    if (values->empty()) {
        out.clear();
        return true;
    }

    const TomlNode& first = (*values)[0];
    if (first.is_string()) {
        for (const TomlNode& item : *values) {
            if (!item.is_string()) {
                error = "keybinds." + std::string(name) + " cannot mix strings and arrays";
                return false;
            }
        }
        std::vector<std::string> single;
        if (!parseSingleShortcut(*values, name, kind, single, error)) return false;
        out = {std::move(single)};
        return true;
    }

    if (first.is_array()) {
        std::vector<std::vector<std::string>> parsed;
        parsed.reserve(values->size());
        for (const TomlNode& item : *values) {
            const toml::array* sub = item.as_array();
            if (!sub) {
                error = "keybinds." + std::string(name) + " cannot mix arrays and non-arrays";
                return false;
            }
            std::vector<std::string> single;
            if (!parseSingleShortcut(*sub, name, kind, single, error)) return false;
            parsed.push_back(std::move(single));
        }
        out = std::move(parsed);
        return true;
    }

    error = "keybinds." + std::string(name) + " must be a shortcut array or list of shortcut arrays";
    return false;
}

unsigned bookmarkModifierMask(const std::vector<std::string>& modifiers,
                              const std::vector<std::string>& superModifiers) {
    unsigned mask = 0;
    const auto add = [&mask](const std::string& modifier) {
        if (modifier == "Cmd") mask |= 1u << 0;
        else if (modifier == "Alt") mask |= 1u << 1;
        else if (modifier == "Shift") mask |= 1u << 2;
        else if (modifier == "Ctrl") mask |= 1u << 3;
    };
    for (const std::string& modifier : modifiers) {
        if (modifier == "Super") {
            for (const std::string& superModifier : superModifiers) add(superModifier);
        } else {
            add(modifier);
        }
    }
    return mask;
}

bool readAnimationSpeed(const TomlTable* table, float& out, std::string& error) {
    if (!table) return true;
    const TomlNode* node = table->get("speed");
    if (!node) return true;

    double value = 0.0;
    if (const auto floating = node->value<double>()) {
        value = *floating;
    } else if (const auto integer = node->value<std::int64_t>()) {
        value = static_cast<double>(*integer);
    } else {
        error = "animations.speed must be a finite number from 0.1 to 10";
        return false;
    }
    if (!std::isfinite(value) || value < 0.1 || value > 10.0) {
        error = "animations.speed must be a finite number from 0.1 to 10";
        return false;
    }
    out = static_cast<float>(value);
    return true;
}

bool readSnapThreshold(const TomlTable* table, float& out, std::string& error) {
    if (!table) return true;
    const TomlNode* node = table->get("threshold");
    if (!node) return true;

    double value = 0.0;
    if (const auto floating = node->value<double>()) {
        value = *floating;
    } else if (const auto integer = node->value<std::int64_t>()) {
        value = static_cast<double>(*integer);
    } else {
        error = "snap.threshold must be a finite number from 0 to 1000";
        return false;
    }
    if (!std::isfinite(value) || value < 0.0 || value > 1000.0) {
        error = "snap.threshold must be a finite number from 0 to 1000";
        return false;
    }
    out = static_cast<float>(value);
    return true;
}

bool readSnapTuning(const TomlTable* table, std::string_view key,
                    std::string_view leading, std::string_view trailing,
                    minfwm::core::SnapTuning& out, std::string& error) {
    if (!table) return true;
    const TomlNode* node = table->get(key);
    if (!node) return true;
    const auto value = node->value<std::string>();
    if (value) {
        if (*value == "auto") out = minfwm::core::SnapTuning::automatic;
        else if (*value == leading) out = minfwm::core::SnapTuning::leading;
        else if (*value == "center") out = minfwm::core::SnapTuning::center;
        else if (*value == trailing) out = minfwm::core::SnapTuning::trailing;
        else {
            error = "snap." + std::string(key) + " has an unsupported value";
            return false;
        }
        return true;
    }
    error = "snap." + std::string(key) + " must be a string";
    return false;
}

bool readConfig(const TomlTable& root, minfwm::ConfigSnapshot& candidate, std::string& error) {
    if (!rejectUnknownKeys(root, {"window", "zoom", "camera", "snap", "display", "keybinds", "pins", "animations", "bookmarks"},
                           {"enable-window-shadows", "invert-zoom-scroll-direction", "zoomed-esc-center",
                            "center-on-cmd-tab", "mouse-movement-multiplier", "multi-display-mode", "overscan-buffer-px", "whitelist", "spawn-behavior",
                            "always-on-top", "ignored-displays"}, error)) return false;

    const TomlTable* window = tableAt(root, "window", error);
    const TomlTable* zoom = tableAt(root, "zoom", error);
    const TomlTable* camera = tableAt(root, "camera", error);
    const TomlTable* snap = tableAt(root, "snap", error);
    const TomlTable* display = tableAt(root, "display", error);
    const TomlTable* keybinds = tableAt(root, "keybinds", error);
    const TomlTable* pins = tableAt(root, "pins", error);
    const TomlTable* animations = tableAt(root, "animations", error);
    const TomlTable* bookmarks = tableAt(root, "bookmarks", error);
    if (!error.empty()) return false;

    if (window && !rejectUnknownKeys(*window, "window", {"enable-window-shadows", "overscan-buffer-px", "whitelist", "spawn-behavior"}, error)) return false;
    if (zoom && !rejectUnknownKeys(*zoom, "zoom", {"invert-zoom-scroll-direction", "track-invert-zoom-direction",
                                                     "zoomed-esc-center", "rewind-on-focus", "overview-previews"}, error)) return false;
    if (camera && !rejectUnknownKeys(*camera, "camera", {"center-on-cmd-tab", "drag-desktop-to-pan",
                                                           "mouse-movement-multiplier",
                                                           "trackpad-movement-multiplier", "trackpad-invert-x",
                                                           "trackpad-invert-y"}, error)) return false;
    if (snap && !rejectUnknownKeys(*snap, "snap", {"enable", "threshold",
                                                   "horizontal-tuning", "vertical-tuning"}, error)) return false;
    if (display && !rejectUnknownKeys(*display, "display", {"multi-display-mode", "ignored-displays"}, error)) return false;
    if (keybinds && !rejectUnknownKeys(*keybinds, "keybinds",
                                       {"super", "pan", "center-camera-to-focus", "center-focus-to-camera",
                                        "temporarily-fullscreen",
                                        "drag-everywhere", "bookmarks-add", "bookmarks-goto"}, error)) return false;
    if (pins && !rejectUnknownKeys(*pins, "pins", {"always-on-top"}, error)) return false;
    if (animations && !rejectUnknownKeys(*animations, "animations", {"enable", "speed"}, error)) return false;
    if (bookmarks && !rejectUnknownKeys(*bookmarks, "bookmarks", {"save-focus"}, error)) return false;

    if (!readBool(root, window, "enable-window-shadows", candidate.enableWindowShadows, error) ||
        !readBool(root, zoom, "invert-zoom-scroll-direction", candidate.invertZoomScrollDirection, error) ||
        !readBool(root, zoom, "track-invert-zoom-direction", candidate.trackInvertZoomDirection, error) ||
        !readBool(root, zoom, "rewind-on-focus", candidate.rewindOnFocus, error) ||
        !readBool(root, zoom, "overview-previews", candidate.overviewPreviews, error) ||
        !readBool(root, camera, "center-on-cmd-tab", candidate.centerOnCmdTab, error) ||
        !readBool(root, camera, "drag-desktop-to-pan", candidate.dragDesktopToPan, error) ||
        !readBool(root, snap, "enable", candidate.snapEnabled, error) ||
        !readSnapThreshold(snap, candidate.snapThreshold, error) ||
        !readSnapTuning(snap, "horizontal-tuning", "left", "right", candidate.snapHorizontalTuning, error) ||
        !readSnapTuning(snap, "vertical-tuning", "top", "bottom", candidate.snapVerticalTuning, error) ||
        !readString(root, zoom, "zoomed-esc-center", candidate.zoomedEscCenter, error) ||
        !readMouseMovementMultiplier(root, camera, candidate.mouseMovementMultiplier, error) ||
        !readTrackpadMovementMultiplier(root, camera, candidate.trackpadMovementMultiplier, error) ||
        !readBool(root, camera, "trackpad-invert-x", candidate.trackpadInvertX, error) ||
        !readBool(root, camera, "trackpad-invert-y", candidate.trackpadInvertY, error) ||
        !readString(root, display, "multi-display-mode", candidate.multiDisplayMode, error) ||
        !readIgnoredDisplays(root, display, candidate.ignoredDisplays, error) ||
        !readOverscan(root, window, candidate.overscanBufferPx, error) ||
        !readWhitelist(root, window, candidate.whitelist, error) ||
        !readString(root, window, "spawn-behavior", candidate.spawnBehavior, error) ||
        !readBool(root, pins, "always-on-top", candidate.pinsAlwaysOnTop, error) ||
        !readBool(root, bookmarks, "save-focus", candidate.bookmarksSaveFocus, error) ||
        !readBool(root, animations, "enable", candidate.animationsEnabled, error) ||
        !readAnimationSpeed(animations, candidate.animationSpeed, error) ||
        !readSuperKey(keybinds, candidate.superModifiers, error) ||
        !readShortcutList(keybinds, "pan", ShortcutKind::mousePan, candidate.panShortcuts, error) ||
        !readShortcutList(keybinds, "center-camera-to-focus", ShortcutKind::key, candidate.centerCameraToFocus, error) ||
        !readShortcutList(keybinds, "center-focus-to-camera", ShortcutKind::key, candidate.centerFocusToCamera, error) ||
        !readShortcutList(keybinds, "temporarily-fullscreen", ShortcutKind::key, candidate.temporarilyFullscreen, error) ||
        !readShortcutList(keybinds, "drag-everywhere", ShortcutKind::modifiers, candidate.dragEverywhereModifiers, error) ||
        !readShortcutList(keybinds, "bookmarks-add", ShortcutKind::modifiers, candidate.bookmarksAddModifiers, error) ||
        !readShortcutList(keybinds, "bookmarks-goto", ShortcutKind::modifiers, candidate.bookmarksGotoModifiers, error)) {
        return false;
    }

    for (const auto& addChord : candidate.bookmarksAddModifiers) {
        const unsigned addMask = bookmarkModifierMask(addChord, candidate.superModifiers);
        for (const auto& gotoChord : candidate.bookmarksGotoModifiers) {
            if (addMask == bookmarkModifierMask(gotoChord, candidate.superModifiers)) {
                error = "keybinds.bookmarks-add and keybinds.bookmarks-goto must resolve to different modifier chords";
                return false;
            }
        }
    }

    if (candidate.zoomedEscCenter != "screen" && candidate.zoomedEscCenter != "mouse" && candidate.zoomedEscCenter != "focus") {
        error = "zoomed-esc-center must be \"screen\", \"mouse\" or \"focus\"";
        return false;
    }
    if (candidate.multiDisplayMode != "isolated") {
        error = "multi-display-mode must be \"isolated\"";
        return false;
    }
    if (candidate.spawnBehavior != "center") {
        error = "spawn-behavior must be \"center\"";
        return false;
    }
    return true;
}

} // namespace

namespace minfwm {

bool ConfigManager::parseText(std::string_view text, ConfigSnapshot& out, std::string& error) {
    error.clear();
    try {
        const TomlTable root = toml::parse(text);
        ConfigSnapshot candidate;
        if (!readConfig(root, candidate, error)) return false;
        out = std::move(candidate);
        error.clear();
        return true;
    } catch (const toml::parse_error& parseError) {
        error = parseError.what();
        return false;
    }
}

ConfigSnapshot ConfigManager::snapshot() const {
    return m_snapshot;
}

bool ConfigManager::load(std::string* error) {
    NSString* home = NSHomeDirectory();
    NSString* path = [home stringByAppendingPathComponent:@".config/minfwm/minfwm.toml"];

    std::ifstream file([path UTF8String]);
    if (!file.is_open()) {
        const std::string message = "config file not found: " + std::string([path UTF8String]);
        if (error) *error = message;
        std::cerr << "ConfigManager: " << message << "; keeping current snapshot." << std::endl;
        return false;
    }

    std::stringstream buffer;
    buffer << file.rdbuf();
    ConfigSnapshot candidate;
    std::string parseError;
    if (!parseText(buffer.str(), candidate, parseError)) {
        if (error) *error = parseError;
        std::cerr << "ConfigManager: invalid config: " << parseError << "; keeping current snapshot." << std::endl;
        return false;
    }

    m_snapshot = std::move(candidate);
    std::cout << "ConfigManager: Loaded config from " << [path UTF8String] << std::endl;
    return true;
}

} // namespace minfwm
