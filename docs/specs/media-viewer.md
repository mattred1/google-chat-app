# Media viewer

Status: implemented, unreleased; manual verification in the running app pending.

## Problem

Clicking an image in Google Chat opens Chat's own in-page media viewer, but the viewer renders with no
close (X) button and the Escape key does nothing. The only way out is Back: Cmd+[ in the app, and
Cmd+Left as reported by the reporter, which Chat's page handles itself.

The viewer is part of the page, not a separate native window:

- the native window title changes to the image name and its dimensions (for example
  `download 4,032x3,024 pixels`), through `titleObservation`;
- the bottom bar with file details (for example `6.4 MB ZIP archive ...`) is Chat's own viewer info bar.

Only images were tested. Videos and GIFs are unknown.

## Observed Google Chat behaviour

Confirmed by the person who reported the bug:

- Clicking an image opens a viewer inside the page.
- The window title becomes the image name and dimensions (for example `download 4,032x3,024 pixels`).
- Chat's viewer info bar is visible at the bottom (for example `6.4 MB ZIP archive ...`).
- No close (X) button is visible.
- Escape does nothing.
- Back (Cmd+[) leaves the viewer, and the reporter also left it with Cmd+Left, which the page
  itself appears to handle.

Not captured yet, still to be collected with the Web Inspector while the viewer is open (see
[background and window](background-and-window.md) for how to enable the inspector):

- `document.fullscreenEnabled` (pending);
- `document.fullscreenElement` (pending);
- whether a close-button element exists in the DOM, and why it is not visible or not clickable
  (pending);
- whether Escape reaches the page at all, for example through a `keydown` listener (pending).

No values are recorded here until they have been observed.

Likely cause, not yet confirmed: the app previously set `isElementFullscreenEnabled` to `true`. If
Chat's viewer calls `requestFullscreen()`, WebKit presents only that element and offers no browser
chrome or exit control. Chat's own header with the close button is then either outside the fullscreen
element or hidden by its fullscreen styling, while the bottom info bar stays visible because it is
part of the fullscreen element. The Inspector measurements above are what distinguish this from a
broken in-page viewer.

## Behaviour

- Opening an image shows it in Chat's viewer with a visible close control.
- Escape closes the viewer.
- Back (Cmd+[) still leaves the viewer.
- Fullscreen video playback keeps working. This is a regression check and is still to be verified,
  because video fullscreen on macOS uses the same WebKit preference.
- Other element fullscreen uses inside Chat were not tested (for example a Meet call embedded in
  Chat). The app's own native window fullscreen (Ctrl+Cmd+F, `collectionBehavior`/`toggleFullScreen`)
  is a different mechanism and is unaffected.

## Implementation

- `WKPreferences.isElementFullscreenEnabled` is now explicitly `false`; the app previously set it to
  `true`. Element fullscreen is therefore unavailable to the page, so Chat keeps its in-page viewer
  instead of asking WebKit to present the image alone. This is the single switch for the behaviour:
  setting it back to `true` restores the previous code path. The change has not yet been verified in
  the running app.
- To check this path later, re-run the Inspector measurements above, because the app does not log
  element fullscreen.

## Known limitations

- Videos and GIFs were not tested.
- If turning element fullscreen off breaks fullscreen video, the untested fallback is to re-enable the
  preference and close the viewer with a native Escape handler (a local `NSEvent` monitor, because the
  web view consumes Escape first) that calls `document.exitFullscreen()`. Whether Chat then shows its
  in-page viewer with the close button has not been tried, so the fallback is still to be decided
  after verification.
