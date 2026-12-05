import AppKit
import Combine
import Foundation
import ServiceManagement

struct MinfwmConfig: Equatable {
    // [window]
    var enableWindowShadows: Bool = false
    var overscanBufferPx: Int = 500
    var whitelist: [String] = ["Terminal", "Music"]
    var spawnBehavior: String = "center"

    // [zoom]
    var invertZoomScrollDirection: Bool = false
    var trackInvertZoomDirection: Bool = false
    var rewindOnFocus: Bool = true
    var overviewPreviews: Bool = true
    var zoomedEscCenter: String = "screen"

    // [camera]
    var centerOnCmdTab: Bool = true
    var dragDesktopToPan: Bool = false
    var mouseMovementMultiplier: Double = 1.0
    var trackpadMovementMultiplier: Double = 1.0
    var trackpadInvertX: Bool = false
    var trackpadInvertY: Bool = false

    // [snap]
    var snapEnable: Bool = true
    var snapThreshold: Int = 32
    var snapVerticalTuning: String = "auto"
    var snapHorizontalTuning: String = "auto"

    // [display]
    var multiDisplayMode: String = "isolated"
    var ignoredDisplays: [String] = []

    // [bookmarks]
    var bookmarksSaveFocus: Bool = true

    // [pins]
    var pinsAlwaysOnTop: Bool = true

    // [animations]
    var animationsEnable: Bool = true
    var animationsSpeed: Double = 1.0

    // [keybinds]
    var keybindSuper: [String] = ["Cmd", "Alt"]
    var keybindPan: [[String]] = [["Super", "LMB"]]
    var keybindCenterCameraToFocus: [[String]] = [["Super", "F"]]
    var keybindCenterFocusToCamera: [[String]] = [["Super", "S"]]
    var keybindTemporarilyFullscreen: [[String]] = [["Super", "Ctrl", "F"]]
    var keybindDragEverywhere: [[String]] = [["Super", "Ctrl"]]
    var keybindBookmarksAdd: [[String]] = [["Super"]]
    var keybindBookmarksGoto: [[String]] = [["Super", "Shift"]]
}

@MainActor
final class ConfigStore: ObservableObject {
    @Published var config = MinfwmConfig()
    @Published private(set) var isServiceRunning = false
    @Published private(set) var launchAtLogin = false
    @Published private(set) var statusMessage: String? = nil

    private var serviceProcess: Process?
    private var rawConfigText: String? = nil
    private var serviceStatusGeneration: UInt64 = 0

    var configURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/minfwm/minfwm.toml")
    }

    init() {
        load()
        refreshServiceStatus()
        refreshLaunchAtLoginStatus()
    }

    func load() {
        guard let text = try? String(contentsOf: configURL, encoding: .utf8) else {
            return
        }
        rawConfigText = text
        config = Self.parseTOML(text)
    }

    func saveAndReload() {
        do {
            let dir = configURL.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let toml = Self.serializeTOML(config, preserving: rawConfigText)
            try toml.write(to: configURL, atomically: true, encoding: .utf8)
            rawConfigText = toml
            if isServiceRunning {
                reloadService()
            }
        } catch {
            statusMessage = "Failed to save config: \(error.localizedDescription)"
        }
    }

    func toggleService() {
        if isServiceRunning {
            stopService()
        } else {
            startService()
        }
    }

    func startService() {
        guard let binary = findMinfwmBinary() else {
            statusMessage = "minfwm binary not found"
            return
        }

        let proc = Process()
        proc.executableURL = binary
        proc.arguments = ["service"]
        proc.standardOutput = Pipe()
        proc.standardError = Pipe()
        proc.terminationHandler = { [weak self] _ in
            Task { @MainActor in
                self?.serviceStatusGeneration &+= 1
                self?.isServiceRunning = false
                self?.serviceProcess = nil
            }
        }

        do {
            try proc.run()
            serviceStatusGeneration &+= 1
            serviceProcess = proc
            isServiceRunning = true
            statusMessage = nil
        } catch {
            statusMessage = "Could not start service: \(error.localizedDescription)"
        }
    }

    func stopService() {
        serviceStatusGeneration &+= 1
        if let proc = serviceProcess, proc.isRunning {
            proc.terminate()
            serviceProcess = nil
            isServiceRunning = false
            return
        }
        isServiceRunning = false
        Task.detached(priority: .userInitiated) {
            let pkill = Process()
            pkill.executableURL = URL(fileURLWithPath: "/usr/bin/pkill")
            pkill.arguments = ["-f", "minfwm (service|daemon)"]
            try? pkill.run()
            pkill.waitUntilExit()
        }
    }

    func reloadService() {
        guard let binary = findMinfwmBinary() else { return }
        let proc = Process()
        proc.executableURL = binary
        proc.arguments = ["reload"]
        try? proc.run()
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            statusMessage = nil
        } catch {
            statusMessage = "Could not update launch at login: \(error.localizedDescription)"
        }
        refreshLaunchAtLoginStatus()
    }

    func refreshLaunchAtLoginStatus() {
        launchAtLogin = (SMAppService.mainApp.status == .enabled)
    }

    func refreshServiceStatus() {
        refreshLaunchAtLoginStatus()
        if let proc = serviceProcess, proc.isRunning {
            isServiceRunning = true
            return
        }
        serviceStatusGeneration &+= 1
        let generation = serviceStatusGeneration
        Task.detached(priority: .utility) { [weak self] in
            let running = Self.isExternalServiceRunning()
            await MainActor.run { [weak self] in
                guard let self, self.serviceStatusGeneration == generation else { return }
                if let proc = self.serviceProcess, proc.isRunning {
                    self.isServiceRunning = true
                } else {
                    self.isServiceRunning = running
                }
            }
        }
    }

    private nonisolated static func isExternalServiceRunning() -> Bool {
        let pgrep = Process()
        pgrep.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        pgrep.arguments = ["-f", "minfwm (service|daemon)"]
        try? pgrep.run()
        pgrep.waitUntilExit()
        return pgrep.terminationStatus == 0
    }

    private func findMinfwmBinary() -> URL? {
        let candidates: [URL] = [
            Bundle.main.bundleURL.deletingLastPathComponent().appendingPathComponent("minfwm"),
            Bundle.main.resourceURL?.appendingPathComponent("minfwm"),
            URL(fileURLWithPath: "/usr/local/bin/minfwm"),
            URL(fileURLWithPath: "/opt/homebrew/bin/minfwm"),
        ].compactMap { $0 }

        return candidates.first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    // MARK: - Lightweight TOML Parser / Serializer

    static func parseTOML(_ content: String) -> MinfwmConfig {
        var cfg = MinfwmConfig()
        var currentSection = ""

        for rawLine in content.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") { continue }

            if line.hasPrefix("[") && line.hasSuffix("]") {
                currentSection = String(line.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces)
                continue
            }

            guard let eq = line.firstIndex(of: "=") else { continue }
            let key = line[..<eq].trimmingCharacters(in: .whitespaces)
            let rawValue = String(line[line.index(after: eq)...])
            let value = stripInlineComment(rawValue).trimmingCharacters(in: .whitespaces)

            switch (currentSection, key) {
            case ("window", "enable-window-shadows"): cfg.enableWindowShadows = parseBool(value, cfg.enableWindowShadows)
            case ("window", "overscan-buffer-px"): cfg.overscanBufferPx = Int(value) ?? cfg.overscanBufferPx
            case ("window", "whitelist"): cfg.whitelist = parseStringArray(value)
            case ("window", "spawn-behavior"): cfg.spawnBehavior = parseString(value)

            case ("zoom", "invert-zoom-scroll-direction"): cfg.invertZoomScrollDirection = parseBool(value, cfg.invertZoomScrollDirection)
            case ("zoom", "track-invert-zoom-direction"): cfg.trackInvertZoomDirection = parseBool(value, cfg.trackInvertZoomDirection)
            case ("zoom", "rewind-on-focus"): cfg.rewindOnFocus = parseBool(value, cfg.rewindOnFocus)
            case ("zoom", "overview-previews"): cfg.overviewPreviews = parseBool(value, cfg.overviewPreviews)
            case ("zoom", "zoomed-esc-center"): cfg.zoomedEscCenter = parseString(value)

            case ("camera", "center-on-cmd-tab"): cfg.centerOnCmdTab = parseBool(value, cfg.centerOnCmdTab)
            case ("camera", "drag-desktop-to-pan"): cfg.dragDesktopToPan = parseBool(value, cfg.dragDesktopToPan)
            case ("camera", "mouse-movement-multiplier"): cfg.mouseMovementMultiplier = Double(value) ?? cfg.mouseMovementMultiplier
            case ("camera", "trackpad-movement-multiplier"): cfg.trackpadMovementMultiplier = Double(value) ?? cfg.trackpadMovementMultiplier
            case ("camera", "trackpad-invert-x"): cfg.trackpadInvertX = parseBool(value, cfg.trackpadInvertX)
            case ("camera", "trackpad-invert-y"): cfg.trackpadInvertY = parseBool(value, cfg.trackpadInvertY)

            case ("snap", "enable"): cfg.snapEnable = parseBool(value, cfg.snapEnable)
            case ("snap", "threshold"): cfg.snapThreshold = Int(value) ?? cfg.snapThreshold
            case ("snap", "vertical-tuning"): cfg.snapVerticalTuning = parseString(value)
            case ("snap", "horizontal-tuning"): cfg.snapHorizontalTuning = parseString(value)

            case ("display", "multi-display-mode"): cfg.multiDisplayMode = parseString(value)
            case ("display", "ignored-displays"): cfg.ignoredDisplays = parseStringArray(value)

            case ("bookmarks", "save-focus"): cfg.bookmarksSaveFocus = parseBool(value, cfg.bookmarksSaveFocus)
            case ("pins", "always-on-top"): cfg.pinsAlwaysOnTop = parseBool(value, cfg.pinsAlwaysOnTop)

            case ("animations", "enable"): cfg.animationsEnable = parseBool(value, cfg.animationsEnable)
            case ("animations", "speed"): cfg.animationsSpeed = Double(value) ?? cfg.animationsSpeed

            case ("keybinds", "super"): cfg.keybindSuper = parseStringArray(value)
            case ("keybinds", "pan"): cfg.keybindPan = parseShortcutList(value)
            case ("keybinds", "center-camera-to-focus"): cfg.keybindCenterCameraToFocus = parseShortcutList(value)
            case ("keybinds", "center-focus-to-camera"): cfg.keybindCenterFocusToCamera = parseShortcutList(value)
            case ("keybinds", "temporarily-fullscreen"): cfg.keybindTemporarilyFullscreen = parseShortcutList(value)
            case ("keybinds", "drag-everywhere"): cfg.keybindDragEverywhere = parseShortcutList(value)
            case ("keybinds", "bookmarks-add"): cfg.keybindBookmarksAdd = parseShortcutList(value)
            case ("keybinds", "bookmarks-goto"): cfg.keybindBookmarksGoto = parseShortcutList(value)
            default: break
            }
        }
        return cfg
    }

    static func serializeTOML(_ c: MinfwmConfig, preserving existing: String? = nil) -> String {
        let sections = sectionsAndEntries(for: c)
        guard let existing, !existing.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return sections.map { section in
                let header = "[\(section.name)]"
                let body = section.entries.map { "\($0.key) = \($0.value)" }.joined(separator: "\n")
                return "\(header)\n\(body)"
            }.joined(separator: "\n\n") + "\n"
        }

        // Build lookup: section -> [key: value] and ordered keys per section
        var entryValues: [String: [String: String]] = [:]
        var sectionOrder: [String: [String]] = [:]
        for sec in sections {
            var map: [String: String] = [:]
            var keys: [String] = []
            for entry in sec.entries {
                map[entry.key] = entry.value
                keys.append(entry.key)
            }
            entryValues[sec.name] = map
            sectionOrder[sec.name] = keys
        }

        var writtenKeys: [String: Set<String>] = [:]
        var seenSections: Set<String> = []
        var outputLines: [String] = []

        let inputLines = existing.components(separatedBy: "\n")
        let hadTrailingNewline = existing.hasSuffix("\n")
        let linesToProcess = hadTrailingNewline ? Array(inputLines.dropLast()) : inputLines

        var currentSection = ""
        // Index in outputLines right after the last key=value (or section header) in currentSection
        var sectionInsertIndex: Int? = nil

        func flushMissingKeys(for section: String) {
            guard !section.isEmpty,
                  let orderedKeys = sectionOrder[section],
                  let values = entryValues[section]
            else { return }

            let alreadyWritten = writtenKeys[section] ?? []
            let missing = orderedKeys.filter { !alreadyWritten.contains($0) }
            guard !missing.isEmpty else { return }

            let linesToInsert = missing.compactMap { key -> String? in
                guard let val = values[key] else { return nil }
                return "\(key) = \(val)"
            }
            let idx = sectionInsertIndex ?? outputLines.count
            outputLines.insert(contentsOf: linesToInsert, at: idx)
            for key in missing {
                writtenKeys[section, default: []].insert(key)
            }
        }

        for rawLine in linesToProcess {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)

            if trimmed.hasPrefix("[") && trimmed.hasSuffix("]") {
                flushMissingKeys(for: currentSection)
                currentSection = String(trimmed.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces)
                seenSections.insert(currentSection)
                outputLines.append(rawLine)
                sectionInsertIndex = outputLines.count
                continue
            }

            if !trimmed.isEmpty && !trimmed.hasPrefix("#"),
               let eq = rawLine.firstIndex(of: "=") {
                let keyPart = rawLine[..<eq]
                let key = keyPart.trimmingCharacters(in: .whitespaces)
                let leadingSpaces = String(keyPart.prefix(while: { $0.isWhitespace }))

                if let newValue = entryValues[currentSection]?[key] {
                    let afterEq = String(rawLine[rawLine.index(after: eq)...])
                    let inlineComment = extractInlineComment(afterEq)
                    let updated = "\(leadingSpaces)\(key) = \(newValue)\(inlineComment)"
                    outputLines.append(updated)
                    writtenKeys[currentSection, default: []].insert(key)
                    sectionInsertIndex = outputLines.count
                    continue
                }
            }

            outputLines.append(rawLine)
            // Keep sectionInsertIndex at the last non-blank, non-comment content line if we haven't seen keys,
            // or if it's a key=value line not in our map.
            if !trimmed.isEmpty && !trimmed.hasPrefix("#") {
                sectionInsertIndex = outputLines.count
            }
        }

        flushMissingKeys(for: currentSection)

        // Append any completely missing sections at the end
        for sec in sections where !seenSections.contains(sec.name) {
            if let last = outputLines.last, !last.trimmingCharacters(in: .whitespaces).isEmpty {
                outputLines.append("")
            }
            outputLines.append("[\(sec.name)]")
            for entry in sec.entries {
                outputLines.append("\(entry.key) = \(entry.value)")
            }
        }

        return outputLines.joined(separator: "\n") + (hadTrailingNewline ? "\n" : "")
    }

    private static func sectionsAndEntries(for c: MinfwmConfig) -> [(name: String, entries: [(key: String, value: String)])] {
        [
            ("window", [
                ("enable-window-shadows", "\(c.enableWindowShadows)"),
                ("overscan-buffer-px", "\(c.overscanBufferPx)"),
                ("whitelist", formatArray(c.whitelist)),
                ("spawn-behavior", "\"\(c.spawnBehavior)\""),
            ]),
            ("zoom", [
                ("invert-zoom-scroll-direction", "\(c.invertZoomScrollDirection)"),
                ("track-invert-zoom-direction", "\(c.trackInvertZoomDirection)"),
                ("rewind-on-focus", "\(c.rewindOnFocus)"),
                ("overview-previews", "\(c.overviewPreviews)"),
                ("zoomed-esc-center", "\"\(c.zoomedEscCenter)\""),
            ]),
            ("camera", [
                ("center-on-cmd-tab", "\(c.centerOnCmdTab)"),
                ("drag-desktop-to-pan", "\(c.dragDesktopToPan)"),
                ("mouse-movement-multiplier", String(format: "%.2f", c.mouseMovementMultiplier)),
                ("trackpad-movement-multiplier", String(format: "%.2f", c.trackpadMovementMultiplier)),
                ("trackpad-invert-x", "\(c.trackpadInvertX)"),
                ("trackpad-invert-y", "\(c.trackpadInvertY)"),
            ]),
            ("snap", [
                ("enable", "\(c.snapEnable)"),
                ("threshold", "\(c.snapThreshold)"),
                ("vertical-tuning", "\"\(c.snapVerticalTuning)\""),
                ("horizontal-tuning", "\"\(c.snapHorizontalTuning)\""),
            ]),
            ("display", [
                ("multi-display-mode", "\"\(c.multiDisplayMode)\""),
                ("ignored-displays", formatArray(c.ignoredDisplays)),
            ]),
            ("bookmarks", [
                ("save-focus", "\(c.bookmarksSaveFocus)"),
            ]),
            ("pins", [
                ("always-on-top", "\(c.pinsAlwaysOnTop)"),
            ]),
            ("animations", [
                ("enable", "\(c.animationsEnable)"),
                ("speed", String(format: "%.2f", c.animationsSpeed)),
            ]),
            ("keybinds", [
                ("super", formatArray(c.keybindSuper)),
                ("pan", formatShortcutList(c.keybindPan)),
                ("center-camera-to-focus", formatShortcutList(c.keybindCenterCameraToFocus)),
                ("center-focus-to-camera", formatShortcutList(c.keybindCenterFocusToCamera)),
                ("temporarily-fullscreen", formatShortcutList(c.keybindTemporarilyFullscreen)),
                ("drag-everywhere", formatShortcutList(c.keybindDragEverywhere)),
                ("bookmarks-add", formatShortcutList(c.keybindBookmarksAdd)),
                ("bookmarks-goto", formatShortcutList(c.keybindBookmarksGoto)),
            ]),
        ]
    }

    private static func stripInlineComment(_ s: String) -> String {
        guard let hashIdx = inlineCommentStart(in: s) else { return s }
        return String(s[..<hashIdx])
    }

    private static func extractInlineComment(_ s: String) -> String {
        guard let hashIdx = inlineCommentStart(in: s) else { return "" }
        let beforeHash = s[..<hashIdx]
        let trailingSpaces = String(beforeHash.reversed().prefix(while: { $0.isWhitespace }).reversed())
        let prefix = trailingSpaces.isEmpty ? " " : trailingSpaces
        return prefix + String(s[hashIdx...])
    }

    private static func inlineCommentStart(in s: String) -> String.Index? {
        var inDoubleQuote = false
        var inSingleQuote = false
        var escaped = false
        for idx in s.indices {
            let ch = s[idx]
            if escaped {
                escaped = false
                continue
            }
            if ch == "\\" && inDoubleQuote {
                escaped = true
                continue
            }
            if ch == "\"" && !inSingleQuote {
                inDoubleQuote.toggle()
            } else if ch == "'" && !inDoubleQuote {
                inSingleQuote.toggle()
            } else if ch == "#" && !inDoubleQuote && !inSingleQuote {
                return idx
            }
        }
        return nil
    }

    private static func parseBool(_ s: String, _ fallback: Bool) -> Bool {
        if s == "true" { return true }
        if s == "false" { return false }
        return fallback
    }

    private static func parseString(_ s: String) -> String {
        s.trimmingCharacters(in: CharacterSet(charactersIn: "\"' "))
    }

    private static func parseStringArray(_ s: String) -> [String] {
        let trimmed = s.trimmingCharacters(in: .whitespaces)
        guard trimmed.hasPrefix("[") && trimmed.hasSuffix("]") else {
            return []
        }
        let inner = String(trimmed.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces)
        if inner.isEmpty { return [] }
        return inner.split(separator: ",").map {
            $0.trimmingCharacters(in: CharacterSet(charactersIn: "\"' "))
        }.filter { !$0.isEmpty }
    }

    static func parseShortcutList(_ s: String) -> [[String]] {
        let trimmed = s.trimmingCharacters(in: .whitespaces)
        guard trimmed.hasPrefix("[") && trimmed.hasSuffix("]") else {
            return []
        }
        let inner = String(trimmed.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces)
        if inner.isEmpty { return [] }

        if inner.hasPrefix("[") {
            var result: [[String]] = []
            var inDoubleQuote = false
            var inSingleQuote = false
            var escaped = false
            var groupStart: String.Index? = nil

            for idx in inner.indices {
                let ch = inner[idx]
                if escaped {
                    escaped = false
                    continue
                }
                if ch == "\\" && inDoubleQuote {
                    escaped = true
                    continue
                }
                if ch == "\"" && !inSingleQuote {
                    inDoubleQuote.toggle()
                } else if ch == "'" && !inDoubleQuote {
                    inSingleQuote.toggle()
                } else if !inDoubleQuote && !inSingleQuote {
                    if ch == "[" && groupStart == nil {
                        groupStart = idx
                    } else if ch == "]", let start = groupStart {
                        let group = String(inner[start...idx])
                        let parsed = parseStringArray(group)
                        if !parsed.isEmpty {
                            result.append(parsed)
                        }
                        groupStart = nil
                    }
                }
            }
            return result
        }

        let single = parseStringArray(trimmed)
        return single.isEmpty ? [] : [single]
    }

    private static func formatArray(_ items: [String]) -> String {
        "[" + items.map { "\"\($0)\"" }.joined(separator: ", ") + "]"
    }

    static func formatShortcutList(_ shortcuts: [[String]]) -> String {
        if shortcuts.isEmpty {
            return "[]"
        }
        if shortcuts.count == 1 {
            return formatArray(shortcuts[0])
        }
        return "[" + shortcuts.map { formatArray($0) }.joined(separator: ", ") + "]"
    }
}
