// Google Chat for macOS
// Copyright (C) 2026 Bas Peters
//
// This program is free software: you can redistribute it and/or modify it under the terms of the
// GNU General Public License as published by the Free Software Foundation, either version 3 of the
// License, or (at your option) any later version.
//
// This program is distributed in the hope that it will be useful, but WITHOUT ANY WARRANTY; without
// even the implied warranty of MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE. See the GNU
// General Public License for more details.
//
// You should have received a copy of the GNU General Public License along with this program. If not,
// see <https://www.gnu.org/licenses/>.
//
// SPDX-License-Identifier: GPL-3.0-or-later

import AppKit

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let notifications = NotificationBridge()
    private var windowController: ChatWindowController?
    private var activity: NSObjectProtocol?
    private var wakeObservers: [NSObjectProtocol] = []
    private var lastWakeReload: Date?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.mainMenu = MainMenu.build()

        notifications.requestAuthorization()
        notifications.onActivate = { [weak self] in self?.showMainWindow() }

        let controller = ChatWindowController(notifications: notifications)
        windowController = controller
        controller.showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)

        // Without this, App Nap suspends the web view as soon as the window is hidden,
        // and no more messages (and therefore no notifications) come in.
        activity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiatedAllowingIdleSystemSleep],
            reason: "Google Chat keeps receiving messages in the background"
        )

        // A display wake posts its own notification, so observe both names.
        let center = NSWorkspace.shared.notificationCenter

        for name in [NSWorkspace.didWakeNotification, NSWorkspace.screensDidWakeNotification] {
            let observer = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.reloadAfterWake()
                }
            }

            wakeObservers.append(observer)
        }

        // Start the debounce window now, so a wake right after launch cannot race the initial
        // page load.
        lastWakeReload = Date()
    }

    deinit {
        for observer in wakeObservers {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showMainWindow()
        return true
    }

    /// The page sometimes stays white after the Mac wakes from sleep, and only a reload recovers it.
    private func reloadAfterWake() {
        let now = Date()

        // One wake can post both notifications, so ignore a second one shortly after.
        if let lastWakeReload, now.timeIntervalSince(lastWakeReload) < 5 {
            return
        }

        lastWakeReload = now
        Log.debug("Reloading after wake from sleep")
        windowController?.reloadPage(nil)
    }

    private func showMainWindow() {
        if let window = windowController?.window, window.isMiniaturized {
            window.deminiaturize(nil)
        }

        windowController?.showWindow(nil)
        windowController?.window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
}
