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
import UserNotifications
import WebKit

/// Receives notifications from the shim, shows them in the macOS Notification Center
/// and sends a click back to the frame that created the notification.
@MainActor
final class NotificationBridge: NSObject, WKScriptMessageHandler {
    static let messageName = "gchatNotification"

    weak var webView: WKWebView?
    var onActivate: (() -> Void)?

    private let center = UNUserNotificationCenter.current()
    private var frames: [String: WKFrameInfo] = [:]
    private var frameOrder: [String] = []

    /// The open notification per conversation, keyed by `thread`, the tag or the shim id. With a
    /// window of 0 every message is a conversation of its own.
    private var conversations: [String: Conversation] = [:]
    /// The shim id of every message mapped to its conversation: a `close` message carries no `thread`.
    /// Bounded like `frames`, oldest first.
    private var jsIdConversations: [String: String] = [:]
    private var jsIdOrder: [String] = []
    /// Moments of the deliveries that count against the rolling minute.
    private var deliveries: [ContinuousClock.Instant] = []
    /// Conversations waiting for room in the budget, oldest first, one entry per conversation.
    private var deferred: [String] = []
    private var retryTask: Task<Void, Never>?
    /// Counts presentations so a slow avatar download cannot add an older notification over a newer one.
    private var presentationCount = 0

    override init() {
        super.init()
        center.delegate = self
    }

    func requestAuthorization() {
        center.requestAuthorization(options: [.alert, .sound, .badge]) { _, error in
            if let error {
                NSLog("%@", "Notification authorization failed: \(error.localizedDescription)")
            }
        }
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard Self.isGoogleOrigin(message.frameInfo) else {
            Log.debug("Notification rejected from \(message.frameInfo.securityOrigin.host)")
            return
        }

        guard
            let payload = message.body as? [String: Any],
            let type = payload["type"] as? String,
            let id = payload["id"] as? String
        else {
            return
        }

        let tag = payload["tag"] as? String ?? ""
        let thread = Self.limited(payload["thread"] as? String, to: Self.maximumThreadLength)

        switch type {
        case "show":
            Log.debug("Notification \(id): source=\(payload["source"] ?? "") tag=\(tag) thread=\(thread)")
            remember(frame: message.frameInfo, for: id)
            show(Message(jsId: id, tag: tag, thread: thread, payload: payload))
        case "close":
            let legacyIdentifier = Self.identifier(id: id, tag: tag)

            if let key = jsIdConversations[id] ?? queuedConversation(closing: id) {
                closeConversation(key, closing: legacyIdentifier)
            } else {
                center.removeDeliveredNotifications(withIdentifiers: [legacyIdentifier])
            }
        default:
            break
        }
    }

    /// The shim runs in every frame. Chat embeds frames from other origins, and a script message is
    /// delivered whatever frame posted it, so the frame's origin decides whether the payload is used.
    private static func isGoogleOrigin(_ frame: WKFrameInfo) -> Bool {
        LinkPolicy.isGoogleHost(frame.securityOrigin.host)
    }

    private static let maximumTitleLength = 300
    private static let maximumBodyLength = 1000
    private static let maximumThreadLength = 200
    private static let maximumGroupLength = 200

    private static func limited(_ value: String?, to maximum: Int, fallback: String = "") -> String {
        guard let value, !value.isEmpty else {
            return fallback
        }

        return String(value.prefix(maximum))
    }

    /// A GroupId as Chat produces it. Anything else is not used as a click target.
    private static func isValidGroup(_ value: String) -> Bool {
        guard !value.isEmpty, value.count <= maximumGroupLength else {
            return false
        }

        return value.allSatisfy { character in
            character.isASCII && (character.isLetter || character.isNumber || character == "-" || character == "_")
        }
    }

    /// A tag replaces an earlier notification with the same tag, as in the browser.
    private static func identifier(id: String, tag: String) -> String {
        tag.isEmpty ? id : "tag:\(tag)"
    }

    private func remember(frame: WKFrameInfo, for id: String) {
        frames[id] = frame
        frameOrder.append(id)

        if frameOrder.count > 200 {
            frames.removeValue(forKey: frameOrder.removeFirst())
        }
    }

    /// One incoming notification, validated and capped once so the delivered notification and its
    /// summary update use the same values.
    @MainActor
    private struct Message {
        let jsId: String
        let title: String
        let body: String
        let tag: String
        let thread: String
        let kind: String
        let group: String
        let target: URL?
        let icon: URL?
        let silent: Bool

        init(jsId: String, tag: String, thread: String, payload: [String: Any]) {
            self.jsId = jsId
            self.tag = tag
            self.thread = thread
            title = NotificationBridge.limited(
                payload["title"] as? String,
                to: NotificationBridge.maximumTitleLength,
                fallback: "Google Chat"
            )
            body = NotificationBridge.limited(payload["body"] as? String, to: NotificationBridge.maximumBodyLength)
            silent = (payload["silent"] as? Bool) == true
            icon = (payload["icon"] as? String).flatMap(URL.init(string:))

            // Values that fail validation are left out: a click uses them as a target.
            let kind = payload["kind"] as? String ?? ""
            let group = payload["group"] as? String ?? ""
            let hasConversation = (kind == "dm" || kind == "space") && NotificationBridge.isValidGroup(group)
            self.kind = hasConversation ? kind : ""
            self.group = hasConversation ? group : ""
            target = hasConversation
                ? (payload["target"] as? String)
                    .flatMap(URL.init(string:))
                    .flatMap { LinkPolicy.isInternal($0) ? $0 : nil }
                : nil
        }
    }

    /// One conversation's notification. The first message of a window is delivered, messages that
    /// follow within the window are only counted, and when the window closes the delivered
    /// notification is updated once with a summary.
    @MainActor
    private final class Conversation {
        let key: String
        /// The request the conversation is presented under. Chosen once, when the conversation
        /// starts: `coalesce:<key>` while the window coalesces, the per-message identifier of 1.4.0
        /// when it does not, so messages stack again.
        let identifier: String
        /// The shim id of the first message. A click goes through it, so it does not change when the
        /// notification is replaced by a summary.
        let clickId: String
        /// The shim ids of every message folded into a conversation that waits for budget room.
        /// `jsIdConversations` keeps only the last 200 ids while `deferred` has no such bound, so the
        /// id of a message whose conversation is still queued can be evicted before its `close`
        /// arrives. The queue remembers its own ids so that close can still cancel it. Cleared when
        /// the conversation is delivered, so the memory is bounded by the backlog the queue itself
        /// represents; a close drops the conversation, and the set with it.
        var foldedIds: Set<String> = []
        var message: Message
        /// Messages that arrived after the one the notification shows, over the whole window. Never
        /// reset while the window lives: it is the number the summary reports.
        var total = 0
        /// Messages that arrived since the last presentation, so a window that closed after a
        /// summary was already shown does not present it a second time.
        var pending = 0
        var delivered = false
        var queued = false
        var lastMessageAt = ContinuousClock.Instant.now
        /// Guards the timers: a task only acts on the state it was scheduled for.
        var generation = 0
        /// The last presentation this conversation started, see `presentationCount` on the bridge.
        var presentation = 0
        var windowTask: Task<Void, Never>?

        init(key: String, message: Message, window: Double) {
            self.key = key
            identifier = NotificationBridge.requestIdentifier(for: key, message: message, window: window)
            clickId = message.jsId
            self.message = message
            foldedIds = [message.jsId]
        }
    }

    /// Tunables are read at use time, so a change applies without a relaunch. A value of 0 disables
    /// the limit. `double(forKey:)` and `integer(forKey:)` also return 0 for a missing key, so the
    /// presence of the key decides between "unset" and an explicit 0.
    private static var throttleWindowSeconds: Double {
        let defaults = UserDefaults.standard
        guard defaults.object(forKey: "NotificationThrottleWindowSeconds") != nil else {
            return 10
        }

        return min(max(defaults.double(forKey: "NotificationThrottleWindowSeconds"), 0), 3600)
    }

    private static var throttleMaxPerMinute: Int {
        let defaults = UserDefaults.standard
        guard defaults.object(forKey: "NotificationThrottleMaxPerMinute") != nil else {
            return 10
        }

        return min(max(defaults.integer(forKey: "NotificationThrottleMaxPerMinute"), 0), 1000)
    }

    private static let idleTimeout: Duration = .seconds(600)
    private static let maximumJsIds = 200

    /// One request per conversation, so a new window replaces the earlier notification instead of
    /// stacking a second one.
    private static func identifier(for key: String) -> String {
        "coalesce:\(key)"
    }

    /// The identifier a conversation is presented under. With a window of 0 nothing coalesces: every
    /// message gets the identifier of 1.4.0 (`tag:<tag>`, else the shim id), so notifications stack.
    private static func requestIdentifier(for key: String, message: Message, window: Double) -> String {
        guard window > 0 else {
            return identifier(id: message.jsId, tag: message.tag)
        }

        return identifier(for: key)
    }

    /// Chat's tag is unique per message, so the conversation (`dm/<id>` or `space/<id>`) is the key.
    /// Without a conversation the tag still replaces earlier notifications with that tag. Without
    /// both, every message gets its own key: nothing is coalesced, only the budget applies.
    ///
    /// A window of 0 turns every message into its own conversation, whatever `thread` says, so each
    /// keeps its own state, identifier, presentation token and deferral; the prefix cannot collide
    /// with the `dm/<id>` and `space/<id>` values Chat produces.
    private static func conversationKey(for message: Message, window: Double) -> String {
        guard window > 0 else {
            return "message/\(message.jsId)"
        }

        if !message.thread.isEmpty {
            return message.thread
        }

        if !message.tag.isEmpty {
            return message.tag
        }

        return message.jsId
    }

    /// `count` is the number of messages that arrived after the one the notification shows, over the
    /// whole window including the messages a deferred delivery folded in.
    private static func summary(count: Int) -> String {
        let key = count == 1 ? "+%d new message" : "+%d new messages"
        return String(format: NSLocalizedString(key, comment: "Notification body"), count)
    }

    private static func seconds(_ duration: Duration) -> String {
        let parts = duration.components
        let value = Double(parts.seconds) + Double(parts.attoseconds) / 1e18
        return String(format: "%.1f", value)
    }

    private func show(_ message: Message) {
        let window = Self.throttleWindowSeconds
        let key = Self.conversationKey(for: message, window: window)
        let now = ContinuousClock.Instant.now

        // Prune before remembering: pruning a stale conversation drops its ids, so remembering this
        // message's id first would let the prune delete the id it just stored.
        prune(now: now)
        remember(jsId: message.jsId, for: key)

        if let conversation = conversations[key] {
            let elapsed = conversation.lastMessageAt.duration(to: now)

            // A deferred conversation keeps collecting its messages, whatever the window says.
            if conversation.queued || (window > 0 && elapsed < .seconds(window)) {
                conversation.total += 1
                conversation.pending += 1
                conversation.lastMessageAt = now
                conversation.generation += 1

                if conversation.queued {
                    conversation.message = message
                    conversation.foldedIds.insert(message.jsId)
                    Log.debug("Notification coalesced while deferred: key=\(key) count=\(conversation.total)")
                } else {
                    Log.debug("Notification coalesced: key=\(key) count=\(conversation.total)")
                    scheduleWindow(for: conversation)
                }

                return
            }

            conversation.windowTask?.cancel()
        }

        let conversation = Conversation(key: key, message: message, window: window)
        conversations[key] = conversation
        deliver(conversation)
    }

    /// Opens a new window: its first message is delivered, unless the rolling budget is exhausted, in
    /// which case the conversation waits for room instead of being dropped.
    private func deliver(_ conversation: Conversation) {
        if let delay = deliveryDelay() {
            if !conversation.queued {
                conversation.queued = true
                deferred.append(conversation.key)
            }

            scheduleRetry(after: delay)
            Log.debug("Notification deferred: key=\(conversation.key) retryIn=\(Self.seconds(delay))")
            return
        }

        if Self.throttleMaxPerMinute > 0 {
            deliveries.append(.now)
        }

        conversation.queued = false
        conversation.delivered = true
        conversation.foldedIds.removeAll()

        // A conversation that was waiting for room shows what it collected while it waited.
        let body = conversation.total > 0 ? Self.summary(count: conversation.total) : conversation.message.body
        conversation.lastMessageAt = .now
        conversation.generation += 1

        present(conversation, body: body, playsSound: !conversation.message.silent)
        scheduleWindow(for: conversation)
    }

    /// `nil` when a delivery fits in the rolling minute, otherwise how long to wait for the oldest
    /// counted delivery to leave it. A maximum of 0 disables the budget.
    private func deliveryDelay() -> Duration? {
        let maximum = Self.throttleMaxPerMinute
        guard maximum > 0 else {
            return nil
        }

        let now = ContinuousClock.Instant.now
        let window: Duration = .seconds(60)
        deliveries.removeAll { $0.advanced(by: window) <= now }

        guard let oldest = deliveries.first, deliveries.count >= maximum else {
            return nil
        }

        let wait = now.duration(to: oldest.advanced(by: window))
        return max(wait, .zero) + .milliseconds(100)
    }

    private func scheduleWindow(for conversation: Conversation) {
        conversation.windowTask?.cancel()
        conversation.windowTask = nil

        let window = Self.throttleWindowSeconds
        guard window > 0 else {
            return
        }

        let key = conversation.key
        let generation = conversation.generation
        conversation.windowTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(window))
            guard !Task.isCancelled else {
                return
            }

            self?.closeWindow(key: key, generation: generation)
        }
    }

    /// Everything that arrived after the last presentation is summarised in one silent update of the
    /// same notification. Re-adding the request re-presents it, which is a second alert per burst, so
    /// a window that closed after a presentation with nothing new does not present again.
    private func closeWindow(key: String, generation: Int) {
        guard let conversation = conversations[key], conversation.generation == generation else {
            return
        }

        conversation.windowTask = nil

        guard conversation.delivered, conversation.pending > 0 else {
            return
        }

        let count = conversation.total
        Log.debug("Notification window closed: key=\(key) count=\(count)")
        present(conversation, body: Self.summary(count: count), playsSound: false)
    }

    private func scheduleRetry(after delay: Duration) {
        guard retryTask == nil else {
            return
        }

        retryTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else {
                return
            }

            self?.retryDeferred()
        }
    }

    /// Delivers what the budget now allows, oldest deferral first, and reschedules while it is full.
    private func retryDeferred() {
        retryTask = nil

        while let key = deferred.first {
            if let delay = deliveryDelay() {
                Log.debug("Notification retry postponed: queued=\(deferred.count) retryIn=\(Self.seconds(delay))")
                scheduleRetry(after: delay)
                return
            }

            deferred.removeFirst()

            guard let conversation = conversations[key] else {
                continue
            }

            conversation.queued = false
            deliver(conversation)
        }
    }

    /// Chat closes the notification it created, which ends the conversation's window and removes the
    /// notification under the identifier the app actually used.
    private func closeConversation(_ key: String, closing closingIdentifier: String) {
        let conversation = conversations.removeValue(forKey: key)
        conversation?.windowTask?.cancel()
        forgetConversation(key)

        if let index = deferred.firstIndex(of: key) {
            deferred.remove(at: index)

            if deferred.isEmpty {
                retryTask?.cancel()
                retryTask = nil
            }
        }

        // The conversation's own request while it coalesces. With a window of 0 every message is its
        // own conversation, so its key is unique and the closing message's identifier is the one to
        // remove. A conversation that was pruned before its close arrived leaves the stored
        // identifier unknown, hence both candidates; removing an identifier that was never used does
        // nothing.
        var identifiers: Set<String> = [closingIdentifier, Self.identifier(for: key)]

        if let conversation, conversation.identifier == Self.identifier(for: key) {
            identifiers = [conversation.identifier]
        }

        center.removeDeliveredNotifications(withIdentifiers: Array(identifiers))
    }

    /// A close for an id the map no longer knows may still belong to a queued conversation: the map
    /// keeps the last 200 ids, while `deferred` has no such bound, so the id of a conversation that
    /// is waiting for room can be evicted before its close arrives. Without this the queued
    /// notification would be delivered later for a message Chat already closed. Only a queued entry
    /// is a candidate, so this can never cancel a conversation that was already delivered.
    private func queuedConversation(closing id: String) -> String? {
        for key in deferred {
            guard let conversation = conversations[key], conversation.queued else {
                continue
            }

            if conversation.clickId == id || conversation.message.jsId == id || conversation.foldedIds.contains(id) {
                return key
            }
        }

        return nil
    }

    /// Drops conversations that have been idle for a while and have nothing pending, so the
    /// dictionaries stay bounded. Their ids are dropped as well: a `close` that arrives after that
    /// falls back to the tag and no longer finds the conversation.
    private func prune(now: ContinuousClock.Instant) {
        guard !conversations.isEmpty else {
            return
        }

        let stale = conversations.values
            .filter { !$0.queued && $0.windowTask == nil && $0.lastMessageAt.duration(to: now) > Self.idleTimeout }
            .map(\.key)

        for key in stale {
            conversations.removeValue(forKey: key)
            forgetConversation(key)
        }
    }

    private func remember(jsId: String, for key: String) {
        if jsIdConversations[jsId] == nil {
            jsIdOrder.append(jsId)
        }

        jsIdConversations[jsId] = key

        while jsIdOrder.count > Self.maximumJsIds {
            jsIdConversations.removeValue(forKey: jsIdOrder.removeFirst())
        }
    }

    private func forgetConversation(_ key: String) {
        let ids = jsIdConversations.filter { $0.value == key }.map(\.key)

        for id in ids {
            jsIdConversations.removeValue(forKey: id)
        }

        jsIdOrder.removeAll { ids.contains($0) }
    }

    /// Builds the content the notification is presented with. `body` and `playsSound` differ for the
    /// summary update, which keeps the title, avatar and userInfo of the delivered message.
    private func content(for message: Message, jsId: String, body: String, playsSound: Bool) -> UNMutableNotificationContent {
        let content = UNMutableNotificationContent()
        content.title = message.title
        content.body = body

        // Kept in userInfo so a click still knows which conversation to open after the page was
        // reloaded or the app was restarted, when the shim no longer has the notification instance.
        content.userInfo = [
            "jsId": jsId,
            "kind": message.kind,
            "group": message.group,
            "target": message.target?.absoluteString ?? "",
        ]

        if !message.thread.isEmpty {
            content.threadIdentifier = message.thread
        } else if !message.tag.isEmpty {
            content.threadIdentifier = message.tag
        }

        if playsSound {
            content.sound = .default
        }

        return content
    }

    private func present(_ conversation: Conversation, body: String, playsSound: Bool) {
        presentationCount += 1
        // The body covers everything that arrived up to now.
        conversation.pending = 0

        let token = presentationCount
        conversation.presentation = token
        let key = conversation.key
        let requestIdentifier = conversation.identifier
        let message = conversation.message
        let content = content(for: message, jsId: conversation.clickId, body: body, playsSound: playsSound)
        let center = self.center

        Task { [weak self] in
            if let icon = message.icon, let attachment = await Self.attachment(for: icon) {
                content.attachments = [attachment]
            }

            // A later presentation (the summary update, or a new window) replaces this one, and a
            // `close` in the meantime removed the conversation: neither may be undone by this add.
            guard let self, self.conversations[key]?.presentation == token else {
                return
            }

            let request = UNNotificationRequest(identifier: requestIdentifier, content: content, trigger: nil)

            do {
                try await center.add(request)
            } catch {
                NSLog("%@", "Showing notification failed: \(error.localizedDescription)")
            }
        }
    }

    private static let iconCache: NSCache<NSString, NSData> = {
        let cache = NSCache<NSString, NSData>()
        cache.countLimit = 32
        return cache
    }()

    /// Notification Center moves the attachment into its own store when the request is validated, so
    /// the file has to stay in place until then. Anything left behind is removed after an hour.
    private nonisolated static var iconFolder: URL {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("GoogleChatNotificationIcons", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    private nonisolated static func removeOldIcons(in folder: URL) {
        let cutoff = Date().addingTimeInterval(-3600)

        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: folder,
            includingPropertiesForKeys: [.contentModificationDateKey]
        ) else {
            return
        }

        for entry in entries {
            let modified = (try? entry.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            if let modified, modified < cutoff {
                try? FileManager.default.removeItem(at: entry)
            }
        }
    }

    /// Avatars come from Google's image hosts, so only those are fetched.
    private nonisolated static func isAllowedIconURL(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https", let host = url.host?.lowercased() else {
            return false
        }

        return ["google.com", "googleusercontent.com", "gstatic.com"]
            .contains { host == $0 || host.hasSuffix("." + $0) }
    }

    /// Rejects a redirect that leaves the allowed image hosts, so an allowed URL cannot hand the
    /// download to a host the allowlist excludes.
    private final class IconRedirectGuard: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        nonisolated func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping (URLRequest?) -> Void
        ) {
            let allowed = request.url.map(NotificationBridge.isAllowedIconURL) ?? false
            completionHandler(allowed ? request : nil)
        }
    }

    private nonisolated static let iconSession = URLSession(
        configuration: .ephemeral,
        delegate: IconRedirectGuard(),
        delegateQueue: nil
    )

    /// Downloads the avatar and converts it to PNG, because Notification Center does not accept WebP.
    private static func attachment(for url: URL) async -> UNNotificationAttachment? {
        guard isAllowedIconURL(url) else {
            Log.debug("Notification icon rejected: \(url.host ?? "")")
            return nil
        }

        let key = url.absoluteString as NSString
        let png: Data

        if let cached = iconCache.object(forKey: key) {
            png = cached as Data
        } else if let converted = await Self.pngData(for: url) {
            iconCache.setObject(converted as NSData, forKey: key, cost: converted.count)
            png = converted
        } else {
            return nil
        }

        let folder = Self.iconFolder
        Self.removeOldIcons(in: folder)

        let file = folder
            .appendingPathComponent(UUID().uuidString)
            .appendingPathExtension("png")

        do {
            try png.write(to: file)
            return try UNNotificationAttachment(identifier: "icon", url: file)
        } catch {
            try? FileManager.default.removeItem(at: file)
            return nil
        }
    }

    /// Runs off the main actor: a nonisolated async function does not inherit the caller's actor.
    /// Chat reuses the same avatar for many messages, so the result is cached by URL.
    private nonisolated static func pngData(for url: URL) async -> Data? {
        var request = URLRequest(url: url, timeoutInterval: 3)
        request.setValue(LinkPolicy.userAgent, forHTTPHeaderField: "User-Agent")

        guard
            let (data, _) = try? await Self.iconSession.data(for: request),
            let image = NSImage(data: data),
            let tiff = image.tiffRepresentation,
            let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:])
        else {
            return nil
        }

        return png
    }

    private struct ClickTarget: Sendable {
        var kind = ""
        var group = ""
        var target: URL?

        init(userInfo: [AnyHashable: Any]) {
            kind = userInfo["kind"] as? String ?? ""
            group = userInfo["group"] as? String ?? ""
            target = (userInfo["target"] as? String).flatMap(URL.init(string:))
        }

        init(kind: String, group: String, target: URL?) {
            self.kind = kind
            self.group = group
            self.target = target
        }

        var isComplete: Bool { !kind.isEmpty && !group.isEmpty }
    }

    private func handleClick(jsId: String?, stored: ClickTarget) {
        onActivate?()

        guard let jsId, let webView else {
            openConversation(stored)
            return
        }

        guard
            let data = try? JSONSerialization.data(withJSONObject: [jsId]),
            let argument = String(data: data, encoding: .utf8)
        else {
            return
        }

        let script = "window.__gchatNotificationClicked && window.__gchatNotificationClicked(...\(argument))"
        let frame = frames[jsId]

        webView.evaluateJavaScript(script, in: frame, in: .page) { [weak self] result in
            switch result {
            case .success(let value):
                self?.handleClickResult(value, stored: stored)
            case .failure(let error):
                Log.debug("Notification click \(jsId) failed in frame: \(error.localizedDescription)")
                guard frame != nil else {
                    self?.openConversation(stored)
                    return
                }

                webView.evaluateJavaScript(script, in: nil, in: .page) { [weak self] result in
                    switch result {
                    case .success(let value):
                        self?.handleClickResult(value, stored: stored)
                    case .failure(let error):
                        Log.debug("Notification click \(jsId) failed in main frame: \(error.localizedDescription)")
                        self?.openConversation(stored)
                    }
                }
            }
        }
    }

    /// When the page does nothing with the click (nobody listens to service worker notifications, or
    /// the page no longer knows the notification), the app opens the conversation itself: through the
    /// sidebar first, otherwise by loading its URL.
    private func handleClickResult(_ value: Any, stored: ClickTarget) {
        let result = value as? [String: Any] ?? [:]
        Log.debug("Notification click: \(result)")

        let hasHandler = result["hasHandler"] as? Bool ?? false
        let fromServiceWorker = result["source"] as? String == "serviceWorker"

        guard !hasHandler || fromServiceWorker else {
            return
        }

        var target = stored
        if
            let kind = result["kind"] as? String, !kind.isEmpty,
            let group = result["group"] as? String, !group.isEmpty
        {
            target = ClickTarget(
                kind: kind,
                group: group,
                target: (result["target"] as? String).flatMap(URL.init(string:)) ?? stored.target
            )
        }

        openConversation(target)
    }

    private func openConversation(_ target: ClickTarget) {
        guard let webView else {
            return
        }

        guard target.isComplete else {
            if let url = target.target, LinkPolicy.isInternal(url) {
                webView.load(URLRequest(url: url))
            }
            return
        }

        guard
            let arguments = try? JSONSerialization.data(withJSONObject: [target.kind, target.group]),
            let argumentList = String(data: arguments, encoding: .utf8)
        else {
            return
        }

        let script = "window.__gchatOpenGroup ? window.__gchatOpenGroup(...\(argumentList)) : 'missing'"

        webView.evaluateJavaScript(script, in: nil, in: .page) { [weak webView] outcome in
            let opened = (try? outcome.get()) as? String == "clicked"
            Log.debug("Opening conversation \(target.kind)/\(target.group) through the sidebar: \(opened ? "succeeded" : "not found")")

            if !opened, let url = target.target, LinkPolicy.isInternal(url) {
                webView?.load(URLRequest(url: url))
            }
        }
    }
}

extension NotificationBridge: UNUserNotificationCenterDelegate {
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.banner, .list, .sound]
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse
    ) async {
        let userInfo = response.notification.request.content.userInfo
        let stored = ClickTarget(userInfo: userInfo)
        let jsId = userInfo["jsId"] as? String

        await MainActor.run {
            handleClick(jsId: jsId, stored: stored)
        }
    }
}
