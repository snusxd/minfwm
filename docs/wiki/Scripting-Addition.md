# Scripting Addition Integration (`minfwm-sa`)

`minfwm` includes a built-in **Scripting Addition (`minfwm-sa`)** to manage windows beyond the standard macOS screen boundaries.

---

## Why Is This Needed?

By default, macOS WindowServer strictly confines application windows to the usable screen area:
- Windows cannot normally be positioned above the top menu bar or far outside the visible screen.
- macOS Accessibility APIs alone cannot smoothly translate or scale windows for aerial canvas overviews.

The `minfwm-sa` Scripting Addition (v1.1.0) injects lightweight code into macOS WindowServer/Dock. `minfwm` uses its transform and batch-transform support to move and scale windows beyond normal screen bounds and its pinned-level support to keep pinned and temporarily maximized windows above other windows. The daemon checks capabilities during startup and exits if the loaded addition is unavailable or incompatible.

---

## Prerequisites: Disabling SIP

Because macOS protects system processes, loading any Scripting Addition requires disabling System Integrity Protection (SIP):

1. Shut down your Mac.
2. Boot into macOS Recovery (hold the Power button on Apple Silicon, or `Cmd + R` on Intel Macs).
3. Open **Utilities → Terminal** from the menu bar.
4. Run the following command:
   ```sh
   csrutil disable
   ```
   *(Or configure minimal SIP flags as required for Scripting Addition injection into Dock).*
5. Restart your Mac.

---

## Installing and Loading the Scripting Addition

`minfwm` embeds the Scripting Addition payload directly in the `minfwm` binary, installs it to `/Library/ScriptingAdditions/minfwm.osax`, and communicates over `/tmp/minfwm-sa_<user>.socket`.

1. Stop `minfwm` if it is currently running:
   ```sh
   minfwm stop
   ```

2. Install and load the Scripting Addition:
   ```sh
   minfwm load-sa
   ```
   (Or run `sudo minfwm load-sa` from a terminal.)

   > [!NOTE]
   > Loading the Scripting Addition will briefly restart the macOS Dock. This is normal.

   If the daemon reports that transform or pinned-level support is unavailable, re-run `minfwm load-sa` after updating `minfwm`.

3. Start `minfwm`:
   ```sh
   minfwm start
   ```

To ensure `minfwm-sa` is loaded automatically after reboots, configure `sudoers` / `launchd` to run `minfwm load-sa` at boot, or let `minfwm` prompt for administrator authorization when starting.

---

## Uninstallation / Reverting

If you wish to remove the Scripting Addition:

```sh
minfwm stop
sudo rm -rf /Library/ScriptingAdditions/minfwm.osax
killall Dock
```

---

## Notes & Known Limitations

- **Dock Restarts**: Loading or updating the Scripting Addition restarts the Dock process.
- **System Dialogs**: Certain native macOS sheets and alert dialogs are bound to their parent applications and follow standard macOS positioning.
- **Overview Zoom**: Overview zoom scales down windows visually. Clicking any window returns to 1:1 scale and centers the view.
- **Temporary Fullscreen**: The shortcut uses the target application's native Fill action and requires macOS 15+ plus an app that exposes that command. It is separate from the SA transforms; camera pan or zoom restores the saved window frame.
