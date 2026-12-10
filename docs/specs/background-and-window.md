# Background activity and window behaviour

Status: implemented in 1.0.0, verified working on 2026-10-30. Wake-from-sleep reload added in 1.5.0.

## Behaviour

- Closing the window (Cmd+W or the close button) only hides it. The app keeps running and keeps
  receiving messages and notifications. Cmd+Q quits.
- Clicking the Dock icon, or a notification, shows the window again, also when it was minimized.
- Window size and position, and the zoom level (Cmd+= / Cmd+- / Cmd+0, 50% to 300%), are remembered.
- If the web content process crashes, the page reloads.

## Implementation

- `ChatWindowController.windowShouldClose` calls `orderOut` and returns `false`.
- `applicationShouldTerminateAfterLastWindowClosed` returns `false`;
  `applicationShouldHandleReopen` shows the window. `AppDelegate.showMainWindow` deminiaturizes the
  window first, because `makeKeyAndOrderFront` does not restore a minimized window.
- `AppDelegate` starts a `ProcessInfo` activity (`.userInitiatedAllowingIdleSystemSleep`) for the app's
  lifetime, which disables App Nap but allows the Mac to sleep.
- WebKit's page-visibility process suppression is disabled through a private preference
  ([ADR 0004](../adr/0004-keep-web-view-active-in-background.md)).
- Window frame autosave name `MainWindow`; zoom in `UserDefaults` key `pageZoom`.

## Wake from sleep

On the macOS 27.3 beta (build 26C5056a) the window sometimes stayed white after the Mac woke from
sleep, and it stayed white until the app was relaunched. The white screen could not be reproduced on
the release OS.

The app therefore reloads the page after wake from sleep. It also reloads after a display-only wake
(`NSWorkspace.screensDidWakeNotification`) and when the window is hidden, because waking does not
depend on the window being visible. The two wake notifications are debounced to at most one reload
per 5 seconds.

Known side effect: the reload commits a navigation, and `webView(_:didCommit:)` calls
`unread.reset()`, so the Dock badge is briefly cleared until the unread shim re-reports (about
1 second). This is accepted.

`AppDelegate` observes `NSWorkspace.shared.notificationCenter` for both wake notifications and calls
`ChatWindowController.reloadPage(nil)`. With the `VerboseLogging` default on, the reload is
diagnosed through the `Log.debug` line "Reloading after wake from sleep".

## Web Inspector

The Web Inspector is off by default: with it enabled, Safari can attach to the web view and read the
signed-in session. Set the `WebInspectorEnabled` default to `true` to turn it on, then relaunch:

```sh
defaults write nl.baspeters.googlechat WebInspectorEnabled -bool YES
```

Chat's page then appears under Safari > Develop. Remove the default (or set it to `NO`) to turn the
inspector off again.

## Menu

App, Edit, View and Window menus are built in code (`MainMenu`). The Edit menu is required: without it,
copy and paste do not work in the web view. View has Reload (Cmd+R), Go to Start (Cmd+Shift+H),
Back/Forward (Cmd+[ / Cmd+]), zoom, and full screen (Ctrl+Cmd+F).
