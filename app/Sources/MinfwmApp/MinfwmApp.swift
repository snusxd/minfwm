import AppKit
import SwiftUI

@main
struct MinfwmApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var monitor = PermissionsMonitor()
    @StateObject private var configStore: ConfigStore
    @StateObject private var updateManager: UpdateManager
    @Environment(\.openWindow) private var openWindow
    @State private var isServiceTransitioning = false

    init() {
        let store = ConfigStore()
        _configStore = StateObject(wrappedValue: store)
        let manager = UpdateManager(onBeforeInstall: { [weak store] in
            store?.stopService()
        })
        _updateManager = StateObject(wrappedValue: manager)
        Task { @MainActor in
            manager.startAutomaticChecksIfEnabled()
        }
    }

    var body: some Scene {
        Window("minfWM", id: "onboarding") {
            OnboardingView(monitor: monitor) {
                UserDefaults.standard.set(true, forKey: "hasCompletedOnboarding")
                NSApplication.shared.windows
                    .first(where: { $0.identifier?.rawValue == "onboarding" || $0.title == "minfWM" })?
                    .close()
                NSApplication.shared.activate(ignoringOtherApps: true)
                openWindow(id: "settings")
            }
            .onAppear {
                if let window = NSApplication.shared.windows.first(where: {
                    $0.identifier?.rawValue == "onboarding" || $0.title == "minfWM"
                }) {
                    window.level = .floating
                    window.isMovableByWindowBackground = true
                }
            }
        }
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentSize)
        .defaultPosition(.center)

        Window("minfWM Settings", id: "settings") {
            SettingsView(store: configStore, monitor: monitor, updateManager: updateManager) {
                NSApplication.shared.activate(ignoringOtherApps: true)
                openWindow(id: "onboarding")
            }
        }
        .defaultSize(width: 860, height: 580)
        .defaultPosition(.center)

        MenuBarExtra {
            Menu {
                Button("Start") {
                    configStore.startService()
                }
                .disabled(configStore.isServiceRunning || isServiceTransitioning)

                Button("Stop") {
                    configStore.stopService()
                }
                .disabled(!configStore.isServiceRunning || isServiceTransitioning)

                Button("Restart") {
                    restartService()
                }
                .disabled(!configStore.isServiceRunning || isServiceTransitioning)
            } label: {
                Label {
                    Text("Service")
                } icon: {
                    Image(nsImage: Self.statusDotImage(color: serviceDotColor))
                }
            }

            if case .available(let release) = updateManager.state {
                Button {
                    updateManager.promptForUpdateConfirmation(release)
                } label: {
                    Label {
                        Text("Update available")
                    } icon: {
                        Image(nsImage: Self.statusDotImage(color: .systemBlue))
                    }
                }
            }

            Divider()

            Button("Settings") {
                NSApplication.shared.activate(ignoringOtherApps: true)
                openWindow(id: "settings")
            }
            .keyboardShortcut(",")

            Button("Quit") {
                NSApplication.shared.terminate(nil)
            }
            .keyboardShortcut("q")
        } label: {
            Image(nsImage: Self.menuBarIcon())
                .accessibilityLabel("minfWM")
        }
    }

    private var serviceDotColor: NSColor {
        if isServiceTransitioning {
            return .systemOrange
        }
        return configStore.isServiceRunning ? .systemGreen : .systemRed
    }

    private func restartService() {
        isServiceTransitioning = true
        configStore.stopService()
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(250))
            configStore.startService()
            isServiceTransitioning = false
        }
    }

    private static func statusDotImage(color: NSColor) -> NSImage {
        let size = NSSize(width: 10, height: 10)
        let image = NSImage(size: size, flipped: false) { rect in
            let dotRect = NSRect(x: 1, y: 1, width: 8, height: 8)
            color.setFill()
            NSBezierPath(ovalIn: dotRect).fill()
            return true
        }
        image.isTemplate = false
        return image
    }

    private static func menuBarIcon() -> NSImage {
        let size = NSSize(width: 18, height: 18)
        let image = NSImage(size: size, flipped: true) { _ in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }

            // Geometry derived from assets/minfwm.icon/Assets/{viewport,windows-fill,windows-outline}.svg
            let scale: CGFloat = 16.0 / 656.0
            let ox: CGFloat = 1.0 - 184.0 * scale
            let oy: CGFloat = (18.0 - 456.0 * scale) / 2.0 - 284.0 * scale

            func mapRect(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat) -> CGRect {
                CGRect(x: ox + x * scale, y: oy + y * scale, width: w * scale, height: h * scale)
            }

            let viewportRect = mapRect(286, 284, 554, 456)
            let viewportRadius = 76 * scale
            let viewportPath = CGPath(roundedRect: viewportRect, cornerWidth: viewportRadius, cornerHeight: viewportRadius, transform: nil)

            let topLeftWindow = mapRect(184, 346, 242, 162)
            let bottomLeftWindow = mapRect(228, 544, 220, 142)
            let rightWindow = mapRect(484, 372, 194, 284)

            let winRadius = 34 * scale
            let rightRadius = 38 * scale

            let topLeftPath = CGPath(roundedRect: topLeftWindow, cornerWidth: winRadius, cornerHeight: winRadius, transform: nil)
            let bottomLeftPath = CGPath(roundedRect: bottomLeftWindow, cornerWidth: winRadius, cornerHeight: winRadius, transform: nil)
            let rightPath = CGPath(roundedRect: rightWindow, cornerWidth: rightRadius, cornerHeight: rightRadius, transform: nil)

            ctx.setFillColor(NSColor.labelColor.cgColor)
            ctx.setStrokeColor(NSColor.labelColor.cgColor)

            // 1. Filled windows clipped inside the viewport
            ctx.saveGState()
            ctx.addPath(viewportPath)
            ctx.clip()
            ctx.addPath(topLeftPath)
            ctx.addPath(bottomLeftPath)
            ctx.addPath(rightPath)
            ctx.fillPath()
            ctx.restoreGState()

            // 2. Outlined windows outside the viewport (left of x = 286)
            ctx.saveGState()
            ctx.clip(to: CGRect(x: 0, y: 0, width: viewportRect.minX, height: size.height))
            ctx.setLineWidth(1.0)
            ctx.addPath(topLeftPath)
            ctx.addPath(bottomLeftPath)
            ctx.strokePath()
            ctx.restoreGState()

            // 3. Viewport frame outline
            ctx.setLineWidth(1.2)
            ctx.addPath(viewportPath)
            ctx.strokePath()

            return true
        }
        image.isTemplate = true
        return image
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApplication.shared.setActivationPolicy(.regular)
        NSApplication.shared.activate(ignoringOtherApps: true)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }
}
