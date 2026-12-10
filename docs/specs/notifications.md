# Notifications

Status: implemented in 1.0.0, verified working on 2026-10-30. Throttling added in 1.5.0.

## Behaviour

- Every notification Google Chat creates is shown in the macOS Notification Center, with the sender's
  avatar as attachment and the default sound (unless the page asks for a silent notification).
- A burst of messages in one conversation alerts once. Later messages are summarised in the same
  notification, and a global ceiling limits how many notifications appear per minute (see Throttling).
- Notifications with the same `tag` replace each other.
- Notifications are grouped per conversation (one stack per direct message or space) when the user's
  "Group notifications" setting for the app is "Automatic".
- Notifications are also shown while the app is in the foreground (Chat itself decides whether to notify).
- Clicking a notification brings the app to the front, shows the window if it was hidden, and opens the
  conversation the notification belongs to.

## Acceptance criteria

- With the window hidden (Cmd+W), an incoming message produces a macOS notification.
- Clicking it shows the window with that conversation open, both for direct messages and for spaces.
- Chat's own "enable notifications" prompt does not appear: the page sees permission `granted`.

## Implementation

`NotificationShim` (JavaScript, all frames, document start, Google hosts only) replaces:

- `window.Notification` with `NativeNotification` (`permission` is always `granted`,
  `requestPermission()` resolves `granted`);
- `navigator.permissions.query({ name: 'notifications' })` to report `granted`;
- `ServiceWorkerRegistration.prototype.showNotification` / `getNotifications`.

Each notification is posted to the `gchatNotification` handler with `id`, `title`, `body`, `tag`,
`icon` (absolute URL), `silent`, `source` (`page` or `serviceWorker`), `thread` (`<kind>/<id>` of the
conversation, empty when not found), `kind`, `group` and `target` (the conversation URL).
`NotificationBridge` shows it with `UNUserNotificationCenter`:

- request identifier `coalesce:<key>`, where the key is the conversation (`thread`), the tag or the
  shim's id (see Throttling); with `NotificationThrottleWindowSeconds` set to 0 every message is a
  conversation of its own and the identifier is the per-message one of 1.4.0, `tag:<tag>` or the shim
  id;
- `threadIdentifier` is `thread`, falling back to the tag. The tag alone does not group anything, because
  Chat makes it unique per message (see below);
- `kind`, `group` and `target` are stored in the notification's `userInfo`, so a click still knows which
  conversation to open after the page was reloaded or the app was restarted;
- the avatar is only downloaded when it is an `https` URL on `google.com`, `googleusercontent.com` or
  `gstatic.com` (or a subdomain of those); the app would otherwise fetch a URL chosen by the page.
  Redirects are re-checked against the same hosts and a redirect elsewhere is refused, so an allowed URL
  cannot hand the download to another host. A rejected avatar leaves the notification without an
  attachment. The download (3 s timeout) and PNG
  conversion run on a background executor, because Notification Center does not accept WebP. The
  converted image is cached by URL (max 32). The PNG is written to a private folder in the temp
  directory; files in that folder older than an hour are removed when the next avatar is prepared. The
  file cannot be deleted right away: Notification Center moves it into its own store when the request is
  validated, and only failed attempts stay behind;
- the frame that created the notification is remembered (last 200) for the click.

The notification and unread shims return early unless the page host is `google.com` or a `*.google.com`
subdomain. Chat embeds frames from other origins (feedback, contacts hovercard, account cookie
rotation), and those frames must not be able to post notifications to the app.

### Message validation

`NotificationBridge` accepts `show` and `close` messages only from frames whose security origin host is
`google.com` or a `*.google.com` subdomain. A message from any other origin is dropped before the payload
is parsed; with `VerboseLogging` the rejected host is logged, never the payload.

Values are validated before they are used:

- `kind` must be `dm` or `space`;
- `group` must be 1 to 200 characters of ASCII letters, digits, `-` or `_`;
- `title` is capped at 300 characters and `body` at 1000 (the shim sends Chat's own strings);
- `thread` is capped at 200 characters.

`kind`, `group` and `target` are stored in `userInfo` only when `kind` and `group` are valid and `target`
is an internal URL, because a click uses those values as a target. Invalid values are dropped: the
notification is still shown, only without a conversation to open.

### Throttling

A busy conversation would otherwise alert once per message. `NotificationBridge` coalesces per
conversation and keeps a global ceiling on deliveries.

**Key and identifier.** The key is `thread` (`<kind>/<id>`, the conversation), else the `tag`, else the
shim's message id. The request identifier is chosen once, when a conversation starts: `coalesce:<key>`
while the window is greater than 0, so a new window replaces that conversation's earlier notification
instead of stacking a second one, and the per-message identifier of 1.4.0 (`tag:<tag>` when there is a
tag, otherwise the shim id) when the window is 0, so notifications stack again. With a window of 0 the
key is `message/<shim id>` instead of `thread` or the tag, so every message is a conversation of its
own, with its own state, identifier, presentation and deferral: nothing is coalesced, and a close
reaches only that one message. The prefix cannot collide with the `dm/<id>` and `space/<id>` values
Chat produces. Messages with neither `thread` nor `tag` keep a key of their own and are never
coalesced. `thread` is empty when the shim did not recognise Chat's data shape (see "Observed Chat
behaviour"); those conversations fall back to the tag, which Chat makes unique per message, so they are
not coalesced and only the global budget applies.

**Sliding window.** The first message of a window is delivered as usual: title, body, avatar, sound
(unless the page asked for a silent notification), `userInfo` and `threadIdentifier`. Every message
that arrives within `NotificationThrottleWindowSeconds` of the previous message of that conversation is
not delivered: a counter grows and the window starts again at that message (sliding). When the window
closes, one silent update is applied: the same request is added again with the same identifier, title,
avatar, `userInfo` and `threadIdentifier`, with `sound` set to `nil` and the body replaced by the
localized summary, `+%d new message` or `+%d new messages` (English key, Dutch translation in
`Support/nl.lproj/Localizable.strings`, singular for 1). The number is cumulative for the window: it
counts every message that arrived after the one the notification shows, including the messages folded
into a notification that was waiting for budget room, and it is never reset while the window lives. A
click keeps using the first message's shim id, which the update leaves unchanged.

Re-adding a request re-presents it, so the summary update is a second alert per burst (without a
sound). A conversation that presented nothing new since the notification was last shown is not
updated: a window that closes without further messages, and a notification that already showed a
summary, are left alone. The count is cumulative for the whole window, so "left alone" only means
there is nothing new to report: a message that arrives after a summary was delivered, while the window
is still open, is added to the same count, and the window closes again with the larger cumulative
summary (`+3 new messages` after an earlier `+2 new messages`, never a smaller number). That includes
the summary of a deferred conversation, which counts the messages it folded in while it waited. Only a
message that arrives after the window has closed starts a new window, which counts from 0 and shows
that message's own body.

**Global budget.** At most `NotificationThrottleMaxPerMinute` deliveries happen in any rolling 60
seconds, across all conversations. A delivery is a new notification for a conversation window; the
silent summary update of an already delivered notification is not counted. A conversation that does
not fit is **deferred, not dropped**: its key is queued once (latest content, counter kept) and the app
retries when the oldest counted delivery leaves the window, at that moment plus 100 ms. While a
conversation is deferred, new messages of that conversation merge into the queued notification instead
of opening a new window; with a window of 0 there is no shared conversation, so every message is
deferred on its own. When it finally delivers it shows the summary body, counting every message of the
window including those that arrived while it waited, if messages were coalesced in the meantime,
otherwise the message content, and it still respects `silent` and the avatar. A retry that finds the
budget still full reschedules, so every deferred conversation is delivered eventually, oldest first.

**Closing.** A `close` message carries only the shim id and the tag, no `thread`. The bridge remembers
the last 200 ids with their conversation key, the same bound the frame map uses. A close for a known id
cancels that conversation's window and retry, removes its state, forgets its ids and removes the
delivered notification under the identifier actually used: `coalesce:<key>` while the window
coalesces, the closing message's own `tag:<tag>` or shim id when it is 0. Because a window of 0 keys
every message separately, such a close resolves to that one message and cannot remove another message's
state or notification.

A close for an id the map no longer has still cancels a conversation that is waiting for budget room: a
queued conversation remembers the shim id of every message it folded in, so the 200-entry bound of the
map does not apply to it, and an id can be evicted before its close arrives. The queued notification
must not be delivered for a message Chat already closed. The scan only looks at queued conversations,
so it can never cancel one that was already delivered. That set lives only while the conversation
waits: it is cleared when the conversation is delivered, and it goes away with the conversation when
that is closed.

A close for an id that neither the map nor a queued conversation has keeps the old behaviour: it
removes `tag:<tag>` when a tag exists, otherwise the shim's id. That includes a close for a
conversation that was pruned (more than 10 idle minutes after its last message): with a window above 0
the delivered notification was under `coalesce:<key>`, so the removal misses it and the coalesced
notification can remain in Notification Center (see "Known limitations").

**Tunables.** Read at use time, so a change applies to the next message without a relaunch:

| Key | Type | Default | Range | 0 means |
| --- | --- | --- | --- | --- |
| `NotificationThrottleWindowSeconds` | Double | 10 | 0 to 3600 | no coalescing, every message keeps its own notification |
| `NotificationThrottleMaxPerMinute` | Int | 10 | 0 to 1000 | unlimited |

`UserDefaults.integer(forKey:)` and `double(forKey:)` also return 0 for a key that does not exist, so
the bridge checks `object(forKey:) != nil` to tell "unset" (use the default) from an explicit 0
(disable the limit).

A window of 0 disables the sliding window completely: every message becomes a conversation of its own,
keyed `message/<shim id>`, so nothing is coalesced, replaced or summarised and notifications stack per
message under the legacy identifier of 1.4.0, `tag:<tag>` when the message has a tag and the shim id
otherwise. The global budget still applies, per message: a delivery it defers waits on its own, with no
other message folded into it, and is delivered when room frees. Setting
`NotificationThrottleMaxPerMinute` to 0 as well disables the budget, which leaves nothing throttled.

**Lifecycle.** Everything runs on the main actor. The timers are `Task`s that sleep and are cancelled
when they are no longer needed; each one carries the conversation's generation and does nothing when
the state has moved on, so a cancelled or stale timer can neither apply an update nor deliver twice. A
cancelled sleep ends in an error that is ignored, because the generation check is the real guard. A
presentation counter stops a slow avatar download from adding an older notification over a newer one of
the same conversation; with a window of 0 the conversations are per message, so a download can only
ever add its own message's notification, never suppress it or another one. On every `show`,
conversations that have been idle for 10 minutes and have nothing open or queued are dropped, together
with their ids, so the dictionaries cannot grow without bound. A `close` that arrives after that falls
back to the tag and no longer finds the conversation, which can leave the coalesced notification in
Notification Center (see "Known limitations").

The `Notification coalesced: key=<key> count=<n>`, `Notification coalesced while deferred: ...`,
`Notification deferred: key=<key> retryIn=<s>`, `Notification retry postponed: queued=<n>
retryIn=<s>` and `Notification window closed: key=<key> count=<n>` lines are written with
`VerboseLogging` only, like the other notification lines. `<n>` is the cumulative number of messages
of the window, the same number the summary shows.

### Logging

The `Notification ...`, `Notification click ...` and `Opening conversation ...` lines contain message
ids, conversation ids and notification data, so they are only written when the `VerboseLogging` default
is `true`:

```sh
defaults write nl.baspeters.googlechat VerboseLogging -bool YES
```

The setting is read when a line is written; `defaults` changes are picked up after a relaunch.
Authorization failures and `Showing notification failed` are errors and are always logged.

### Click handling

1. `NotificationBridge` evaluates `window.__gchatNotificationClicked(id)` in the originating frame (falls
   back to the main frame). The shim fires the notification's `click` event and returns
   `{ found, source, hasHandler, kind, group, target }`.
2. If the page has no click handler, or the notification came from the service worker path, the app
   opens the conversation itself: first `window.__gchatOpenGroup(kind, id)`, which clicks the sidebar
   element `[data-group-id="<kind>/<id>"]`; if that element is not found, it loads `target`
   (`<origin><prefix>/app/chat/<id>`).
3. When the shim no longer knows the notification (`found` is false after a reload, or evaluating the
   script fails because the app was just launched), the values stored in `userInfo` replace the shim
   result, so step 2 still opens the right conversation.

## Observed Chat behaviour (2026-10-30)

- Chat uses the **service worker path** (`source = serviceWorker`), so nobody listens to the click event.
- `notification.data` is a **JSON string**, not an object, and contains no URL. Structure for a direct message (real ids replaced by placeholders):
  ```json
  ["<messageId>/<userId>",[[null,null,null,[null,"<messageId>",[null,null,["<dmId>"]]]],"<messageId>"]]
  ```
  The conversation is identified by a GroupId: `[null, null, ["<dmId>"]]` for a direct message,
  `[["<spaceId>"]]` for a space (space shape inferred from the protobuf layout, not yet observed).
- The `tag` has the form `<messageId>/<userId>`, so it is unique per message and useless for grouping.
- Grouping per conversation relies on the same GroupId. For spaces the shape is still unverified; if it
  differs, space notifications log `thread=` (empty) and are not grouped.
- Which of the two click paths (sidebar or URL) actually opened the conversation was not logged. If
  clicks stop working, check the `Opening conversation ... through the sidebar` log line first.

## Known limitations

- Notification actions (reply from the notification) are not supported (`maxActions` is 0).
- A `close` that arrives for a conversation pruned after 10 idle minutes falls back to `tag:<tag>` or
  the shim id. With a window above 0 the delivered notification was under `coalesce:<key>`, so the
  removal misses it and the coalesced notification can remain in Notification Center. Late closes are
  not resolved through a list of delivered notifications; the fallback is accepted instead.
- Requiring `isMainFrame` for `gchatNotification` messages is a possible follow-up, but it is not
  applied. Chat may post notifications from a subframe, so it must be verified with a live message
  before that check is added.
- If Chat changes the data format, the conversation is not found: the notification still appears, but
  clicking it only brings the app to the front. The page data is not forwarded to the app, so inspect it
  in the page with `findGroup` instead.
