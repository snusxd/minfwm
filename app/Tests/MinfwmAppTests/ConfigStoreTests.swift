import Foundation
import XCTest
@testable import MinfwmApp

@MainActor
final class ConfigStoreTests: XCTestCase {
    func testDefaults() {
        let cfg = MinfwmConfig()
        XCTAssertFalse(cfg.dragDesktopToPan)
        XCTAssertEqual(cfg.keybindSuper, ["Cmd", "Alt"])
        XCTAssertEqual(cfg.keybindPan, [["Super", "LMB"]])
        XCTAssertEqual(cfg.keybindCenterCameraToFocus, [["Super", "F"]])
        XCTAssertEqual(cfg.keybindCenterFocusToCamera, [["Super", "S"]])
        XCTAssertEqual(cfg.keybindTemporarilyFullscreen, [["Super", "Ctrl", "F"]])
        XCTAssertEqual(cfg.keybindDragEverywhere, [["Super", "Ctrl"]])
        XCTAssertEqual(cfg.keybindBookmarksAdd, [["Super"]])
        XCTAssertEqual(cfg.keybindBookmarksGoto, [["Super", "Shift"]])
    }

    func testParseSingleMultiEmptyAndMouseKeybinds() {
        let toml = """
        [camera]
        center-on-cmd-tab = false
        drag-desktop-to-pan = true

        [keybinds]
        super = ["Cmd", "Alt"]
        pan = [["Super", "LMB"], ["MMB"]]
        center-camera-to-focus = ["Super", "F"]
        center-focus-to-camera = []
        temporarily-fullscreen = [["Super", "Ctrl", "F"], ["Alt", "Return"]]
        drag-everywhere = ["Super", "Ctrl"]
        bookmarks-add = [["Super"]]
        bookmarks-goto = ["Super", "Shift"]
        """

        let parsed = ConfigStore.parseTOML(toml)
        XCTAssertFalse(parsed.centerOnCmdTab)
        XCTAssertTrue(parsed.dragDesktopToPan)
        XCTAssertEqual(parsed.keybindSuper, ["Cmd", "Alt"])
        XCTAssertEqual(parsed.keybindPan, [["Super", "LMB"], ["MMB"]])
        XCTAssertEqual(parsed.keybindCenterCameraToFocus, [["Super", "F"]])
        XCTAssertEqual(parsed.keybindCenterFocusToCamera, [])
        XCTAssertEqual(parsed.keybindTemporarilyFullscreen, [["Super", "Ctrl", "F"], ["Alt", "Return"]])
        XCTAssertEqual(parsed.keybindDragEverywhere, [["Super", "Ctrl"]])
        XCTAssertEqual(parsed.keybindBookmarksAdd, [["Super"]])
        XCTAssertEqual(parsed.keybindBookmarksGoto, [["Super", "Shift"]])
    }

    func testParseSingleMouseButtonPan() {
        let toml = """
        [keybinds]
        pan = ["MMB"]
        """
        let parsed = ConfigStore.parseTOML(toml)
        XCTAssertEqual(parsed.keybindPan, [["MMB"]])
    }

    func testFormatShortcutList() {
        XCTAssertEqual(ConfigStore.formatShortcutList([]), "[]")
        XCTAssertEqual(ConfigStore.formatShortcutList([["Super", "F"]]), "[\"Super\", \"F\"]")
        XCTAssertEqual(ConfigStore.formatShortcutList([["MMB"]]), "[\"MMB\"]")
        XCTAssertEqual(
            ConfigStore.formatShortcutList([["Super", "LMB"], ["MMB"]]),
            "[[\"Super\", \"LMB\"], [\"MMB\"]]"
        )
    }

    func testRoundTripSerializationWithoutExisting() {
        var cfg = MinfwmConfig()
        cfg.dragDesktopToPan = true
        cfg.keybindPan = [["Super", "LMB"], ["MMB"]]
        cfg.keybindCenterCameraToFocus = [["Super", "F"], ["Alt", "F"]]
        cfg.keybindCenterFocusToCamera = []
        cfg.keybindBookmarksAdd = [["Ctrl"]]

        let serialized = ConfigStore.serializeTOML(cfg)
        let reparsed = ConfigStore.parseTOML(serialized)
        XCTAssertEqual(reparsed, cfg)
    }

    func testSerializePreservesCommentsBlankLinesAndInsertsMissingKeys() {
        let original = """
        # Top-level user comment

        [camera]
        # Keep Cmd+Tab centering
        center-on-cmd-tab = true # inline camera comment
        mouse-movement-multiplier = 1.50
        trackpad-movement-multiplier = 1.00
        trackpad-invert-x = false
        trackpad-invert-y = false

        [keybinds]
        super = ["Cmd", "Alt"]
        center-camera-to-focus = ["Super", "F"] # focus keybind
        center-focus-to-camera = ["Super", "S"]
        temporarily-fullscreen = ["Super", "Ctrl", "F"]
        drag-everywhere = ["Super", "Ctrl"]
        bookmarks-add = ["Super"]
        bookmarks-goto = ["Super", "Shift"]
        """

        var cfg = ConfigStore.parseTOML(original)
        cfg.dragDesktopToPan = true
        cfg.keybindPan = [["Super", "LMB"], ["MMB"]]
        cfg.keybindCenterCameraToFocus = [["Super", "F"], ["Alt", "F"]]

        let updated = ConfigStore.serializeTOML(cfg, preserving: original)

        // Full-line and inline comments preserved
        XCTAssertTrue(updated.contains("# Top-level user comment"))
        XCTAssertTrue(updated.contains("# Keep Cmd+Tab centering"))
        XCTAssertTrue(updated.contains("center-on-cmd-tab = true # inline camera comment"))
        XCTAssertTrue(updated.contains("center-camera-to-focus = [[\"Super\", \"F\"], [\"Alt\", \"F\"]] # focus keybind"))

        // Missing keys inserted into their sections
        XCTAssertTrue(updated.contains("drag-desktop-to-pan = true"))
        XCTAssertTrue(updated.contains("pan = [[\"Super\", \"LMB\"], [\"MMB\"]]"))

        // Round-trip parses back identically
        XCTAssertEqual(ConfigStore.parseTOML(updated), cfg)
    }

    func testSerializeAppendsMissingSection() {
        let original = """
        [camera]
        center-on-cmd-tab = false
        """

        var cfg = ConfigStore.parseTOML(original)
        cfg.dragDesktopToPan = true
        cfg.keybindPan = [["MMB"]]

        let updated = ConfigStore.serializeTOML(cfg, preserving: original)
        XCTAssertTrue(updated.contains("[keybinds]"))
        XCTAssertTrue(updated.contains("pan = [\"MMB\"]"))
        XCTAssertEqual(ConfigStore.parseTOML(updated), cfg)
    }
}
