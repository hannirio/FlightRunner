import AppKit
import Combine
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var bridge: EngineBridge!
    private var appearance: AppearanceSettings!
    private var settingsRouter = SettingsRouter()
    private var cardController: DesktopCardWindowController!
    private var menuBarController: MenuBarController!
    private var settingsWindow: NSWindow?
    private var cancellables = Set<AnyCancellable>()

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Single-instance guard: avoid stacking duplicate desktop cards if launched from another copy
        if let bundleId = Bundle.main.bundleIdentifier {
            let others = NSRunningApplication.runningApplications(withBundleIdentifier: bundleId)
                .filter { $0.processIdentifier != ProcessInfo.processInfo.processIdentifier }
            if let existing = others.first {
                existing.activate(options: [])
                NSApp.terminate(nil)
                return
            }
        }

        NSApp.setActivationPolicy(.accessory)
        migrateLegacyPreferencesIfNeeded()

        bridge = EngineBridge()
        appearance = AppearanceSettings()
        cardController = DesktopCardWindowController(
            bridge: bridge,
            appearance: appearance
        ) { [weak self] in
            self?.openSettingsWindow(tab: nil)
        }
        menuBarController = MenuBarController(
            bridge: bridge,
            appearance: appearance,
            cardController: cardController
        ) { [weak self] tab in
            self?.openSettingsWindow(tab: tab)
        }

        appearance.$themeMode
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self else { return }
                self.settingsWindow?.appearance = self.appearance.themeMode.nsAppearance
            }
            .store(in: &cancellables)

        cardController.showCard()
    }

    func openSettingsWindow(tab: SettingsTab? = nil) {
        if let tab {
            settingsRouter.selectedTab = tab
        }

        if let existing = settingsWindow {
            existing.appearance = appearance.themeMode.nsAppearance
            existing.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let rootView = SettingsView(
            bridge: bridge,
            appearance: appearance,
            router: settingsRouter,
            onResetSize: { [weak self] in
                self?.cardController.resetToDefaultSize()
                self?.cardController.showCard()
            },
            onResetPosition: { [weak self] in
                self?.cardController.resetToTopRight()
                self?.cardController.showCard()
            }
        )
        let hosting = NSHostingController(rootView: rootView)
        let win = NSWindow(contentViewController: hosting)
        win.title = "FlightRunner · 设置"
        win.styleMask = [.titled, .closable, .miniaturizable]
        win.appearance = appearance.themeMode.nsAppearance
        win.isReleasedWhenClosed = false
        win.center()
        win.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        self.settingsWindow = win
    }

    /// One-time seamless migration of window/appearance preferences from the legacy `com.local.flightwidget` domain.
    private func migrateLegacyPreferencesIfNeeded() {
        let std = UserDefaults.standard
        let migratedFlag = "FlightRunner.MigratedFromFlightWidget"
        guard !std.bool(forKey: migratedFlag) else { return }

        let keyMap: [(old: String, new: String)] = [
            ("FlightWidget.Appearance.ThemeMode", "FlightRunner.Appearance.ThemeMode"),
            ("FlightWidget.Appearance.MaterialStyle", "FlightRunner.Appearance.MaterialStyle"),
            ("FlightWidget.Appearance.BackgroundOpacity", "FlightRunner.Appearance.BackgroundOpacity"),
            ("FlightWidget.Appearance.WindowOpacity", "FlightRunner.Appearance.WindowOpacity"),
            ("FlightWidget.Appearance.IdleDimmingEnabled", "FlightRunner.Appearance.IdleDimmingEnabled"),
            ("FlightWidget.Appearance.IdleOpacity", "FlightRunner.Appearance.IdleOpacity"),
            ("FlightWidget.Appearance.Density", "FlightRunner.Appearance.Density"),
            ("FlightWidget.Appearance.CornerStyle", "FlightRunner.Appearance.CornerStyle"),
            ("FlightWidget.Appearance.IsLocked", "FlightRunner.Appearance.IsLocked"),
            ("FlightWidget.Window.CustomWidth2Col", "FlightRunner.Window.CustomWidth2Col"),
            ("FlightWidget.Window.CustomWidth3Col", "FlightRunner.Window.CustomWidth3Col"),
            ("FlightWidget.Window.CustomHeight", "FlightRunner.Window.CustomHeight"),
            ("FlightWidget.CardOriginX", "FlightRunner.CardOriginX"),
            ("FlightWidget.CardOriginY", "FlightRunner.CardOriginY"),
            ("FlightWidget.PinnedOnTop", "FlightRunner.PinnedOnTop"),
        ]

        let legacyDomain = UserDefaults(suiteName: "com.local.flightwidget")
        for pair in keyMap {
            if std.object(forKey: pair.new) == nil {
                if let val = legacyDomain?.object(forKey: pair.old) ?? std.object(forKey: pair.old) {
                    std.set(val, forKey: pair.new)
                }
            }
        }
        std.set(true, forKey: migratedFlag)
    }
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.run()
}
