import Foundation

// MARK: - Remote

/// The inbox RPCs. Every call is owner-scoped on the server; nothing here writes tables directly.
@MainActor
protocol NotificationInboxRemote {
    func activate(timezone: String) async throws -> NotificationInboxState
    func sync(afterRevision: Int64, afterId: UUID?, limit: Int) async throws -> NotificationInboxPage
    func acknowledge(_ items: [(id: UUID, revision: Int64)]) async throws -> NotificationInboxState
    func dismiss(_ ids: [UUID]) async throws -> NotificationInboxState
    func markUnread(_ ids: [UUID]) async throws -> NotificationInboxState
    func markAllRead(through revision: Int64) async throws -> NotificationInboxState
    func updateSettings(continueWatching: Bool?, streakReminder: Bool?) async throws -> NotificationInboxState
    func hydrate(_ ids: [UUID]) async throws -> [NotificationInboxSocialCard]
}

enum NotificationInboxRemoteError: Error {
    case unexpectedResponse
}

extension NotificationInboxRemote {
    /// A request the server refused on its merits, as opposed to a network or availability
    /// problem that a later retry can fix.
    static func isPermanentRejection(_ error: Error) -> Bool {
        if case SupabaseError.httpError(let status, _) = error { return status == 400 || status == 422 }
        return error is NotificationInboxRemoteError
    }
}

@MainActor
final class LiveNotificationInboxRemote: NotificationInboxRemote {
    private let supabase: SupabaseService

    init(supabase: SupabaseService? = nil) {
        self.supabase = supabase ?? .shared
    }

    func activate(timezone: String) async throws -> NotificationInboxState {
        try await state("notification_inbox_activate", ["p_timezone": timezone])
    }

    func sync(afterRevision: Int64, afterId: UUID?, limit: Int) async throws -> NotificationInboxPage {
        var payload: [String: Any] = ["p_after_revision": afterRevision, "p_limit": limit]
        if let afterId { payload["p_after_id"] = afterId.uuidString.lowercased() }
        let json = try await object("notification_inbox_sync", payload)
        guard let state = NotificationInboxState(json: json) else {
            throw NotificationInboxRemoteError.unexpectedResponse
        }
        let rows = json["items"] as? [[String: Any]] ?? []
        return NotificationInboxPage(
            state: state,
            items: rows.compactMap(NotificationInboxItem.init(json:)),
            hasMore: json["has_more"] as? Bool ?? false,
            reset: json["reset"] as? Bool ?? false)
    }

    func acknowledge(_ items: [(id: UUID, revision: Int64)]) async throws -> NotificationInboxState {
        let batch = items.map { ["id": $0.id.uuidString.lowercased(), "revision": $0.revision] as [String: Any] }
        return try await state("notification_inbox_acknowledge", ["p_items": batch])
    }

    func dismiss(_ ids: [UUID]) async throws -> NotificationInboxState {
        try await state("notification_inbox_dismiss", ["p_ids": ids.map { $0.uuidString.lowercased() }])
    }

    func markUnread(_ ids: [UUID]) async throws -> NotificationInboxState {
        try await state("notification_inbox_mark_unread", ["p_ids": ids.map { $0.uuidString.lowercased() }])
    }

    func markAllRead(through revision: Int64) async throws -> NotificationInboxState {
        try await state("notification_inbox_mark_all_read", ["p_through_revision": revision])
    }

    func updateSettings(continueWatching: Bool?, streakReminder: Bool?) async throws -> NotificationInboxState {
        var payload: [String: Any] = [:]
        if let continueWatching { payload["p_continue_watching"] = continueWatching }
        if let streakReminder { payload["p_streak_reminder"] = streakReminder }
        return try await state("notification_inbox_update_settings", payload)
    }

    func hydrate(_ ids: [UUID]) async throws -> [NotificationInboxSocialCard] {
        let data = try await supabase.callRPC(
            function: "notification_inbox_hydrate", payload: ["p_ids": ids.map { $0.uuidString.lowercased() }])
        guard let rows = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] else {
            throw NotificationInboxRemoteError.unexpectedResponse
        }
        return rows.compactMap(NotificationInboxSocialCard.init(json:))
    }

    private func object(_ function: String, _ payload: [String: Any]) async throws -> [String: Any] {
        let data = try await supabase.callRPC(function: function, payload: payload)
        guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw NotificationInboxRemoteError.unexpectedResponse
        }
        return json
    }

    private func state(_ function: String, _ payload: [String: Any]) async throws -> NotificationInboxState {
        guard let state = NotificationInboxState(json: try await object(function, payload)) else {
            throw NotificationInboxRemoteError.unexpectedResponse
        }
        return state
    }
}

// MARK: - Local persistence

/// The device copy: generic metadata, the sync cursor and durable pending operations, all keyed
/// by account. Social identity and comment text never reach these tables.
@MainActor
final class NotificationInboxLocalStore {
    struct Meta: Equatable {
        var state: NotificationInboxState
        var cursorRevision: Int64
        var cursorId: UUID?
        var syncedAt: Date?
    }

    struct Pending: Equatable {
        let opId: String
        let operation: NotificationInboxPendingOperation
    }

    private let sqlite: SQLiteService

    init(sqlite: SQLiteService? = nil) {
        self.sqlite = sqlite ?? .shared
    }

    func items(userId: String) async -> [NotificationInboxItem] {
        let rows = (try? await sqlite.queryRaw(
            "SELECT * FROM notification_inbox_items WHERE user_id = ?", parameters: [userId])) ?? []
        return rows.compactMap(Self.item(from:))
    }

    func meta(userId: String) async -> Meta? {
        guard let row = try? await sqlite.queryRaw(
            "SELECT * FROM notification_inbox_state WHERE user_id = ?", parameters: [userId]).first,
              let revision = Self.int64(row["revision"]),
              let readThrough = Self.int64(row["read_through"]) else { return nil }
        var settings: NotificationInboxSettings?
        if let cw = Self.int64(row["continue_watching"]), let streak = Self.int64(row["streak_reminder"]) {
            settings = NotificationInboxSettings(continueWatching: cw != 0, streakReminder: streak != 0)
        }
        return Meta(
            state: NotificationInboxState(
                revision: revision, readThrough: readThrough,
                unreadCount: Int(Self.int64(row["unread_count"]) ?? 0), settings: settings,
                serverTime: NotificationInboxDates.parse(row["counted_at"])),
            cursorRevision: Self.int64(row["cursor_revision"]) ?? 0,
            cursorId: (row["cursor_id"] as? String).flatMap(UUID.init(uuidString:)),
            syncedAt: NotificationInboxDates.parse(row["synced_at"]))
    }

    /// One page and the cursor that follows it, in a single transaction.
    func apply(_ page: NotificationInboxPage, userId: String, syncedAt: Date) throws {
        try sqlite.transaction { tx in
            for item in page.items {
                try tx.execute("""
                    INSERT INTO notification_inbox_items (
                        id, user_id, kind, activity_id, comment_id, media_type, media_id, import_job_id,
                        template_key, template_params, legacy, created_at, expires_at, revision,
                        attention_revision, attention_at, acked_revision, dismissed, visible
                    ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    ON CONFLICT(id) DO UPDATE SET
                        revision = excluded.revision,
                        attention_revision = excluded.attention_revision,
                        attention_at = excluded.attention_at,
                        acked_revision = MAX(notification_inbox_items.acked_revision, excluded.acked_revision),
                        dismissed = MAX(notification_inbox_items.dismissed, excluded.dismissed),
                        visible = excluded.visible
                    WHERE notification_inbox_items.user_id = excluded.user_id
                      AND excluded.revision >= notification_inbox_items.revision
                """, parameters: Self.row(item, userId: userId))
            }
            try Self.writeState(tx, userId: userId, state: page.state)
            let last = page.items.last
            try tx.execute("""
                UPDATE notification_inbox_state
                   SET cursor_revision = COALESCE(?, cursor_revision),
                       cursor_id = CASE WHEN ? IS NULL THEN cursor_id ELSE ? END, synced_at = ?
                 WHERE user_id = ?
            """, parameters: [
                last?.revision ?? NSNull(), last?.revision ?? NSNull(),
                last?.id.uuidString.lowercased() ?? NSNull(), NotificationInboxDates.string(syncedAt), userId
            ])
        }
    }

    func saveState(_ state: NotificationInboxState, userId: String) throws {
        try sqlite.transaction { tx in
            try Self.writeState(tx, userId: userId, state: state)
        }
    }

    func complete(_ batch: [Pending], state: NotificationInboxState, userId: String) throws {
        try sqlite.transaction { tx in
            for pending in batch {
                switch pending.operation {
                case .acknowledge(let id, let revision):
                    try tx.execute("""
                        UPDATE notification_inbox_items
                           SET acked_revision = MAX(acked_revision, MIN(?, attention_revision))
                         WHERE user_id = ? AND id = ?
                    """, parameters: [revision, userId, id.uuidString.lowercased()])
                case .dismiss(let id):
                    try tx.execute("""
                        UPDATE notification_inbox_items SET dismissed = 1 WHERE user_id = ? AND id = ?
                    """, parameters: [userId, id.uuidString.lowercased()])
                case .markUnread(let id):
                    // The server gave the item the account revision it returned.
                    try tx.execute("""
                        UPDATE notification_inbox_items SET attention_revision = MAX(attention_revision, ?)
                         WHERE user_id = ? AND id = ? AND dismissed = 0
                    """, parameters: [state.revision, userId, id.uuidString.lowercased()])
                case .settings:
                    break
                }
                try tx.execute("DELETE FROM notification_inbox_pending WHERE user_id = ? AND op_id = ?",
                               parameters: [userId, pending.opId])
            }
            try Self.writeState(tx, userId: userId, state: state)
        }
    }

    /// A bounded full resync: forget the items and the cursor, keep pending operations.
    func resetItems(userId: String) throws {
        try sqlite.transaction { tx in
            try tx.execute("DELETE FROM notification_inbox_items WHERE user_id = ?", parameters: [userId])
            try tx.execute("""
                UPDATE notification_inbox_state
                   SET revision = 0, read_through = 0, unread_count = 0, counted_at = NULL,
                       cursor_revision = 0, cursor_id = NULL
                 WHERE user_id = ?
            """, parameters: [userId])
        }
    }

    /// Poster paths for title updates from what the device already holds (saved list items and
    /// the tracking mirror), keyed `"type:id"`. Catalog data only, so it is fine offline.
    func posterPaths(for items: [NotificationInboxItem]) async -> [String: String] {
        var result: [String: String] = [:]
        for item in items {
            guard let type = item.mediaType, let id = item.mediaId, let key = item.mediaKey,
                  result[key] == nil else { continue }
            let rows = (try? await sqlite.queryRaw("""
                SELECT poster_path AS path FROM list_items
                 WHERE media_id = ? AND media_type = ? AND poster_path IS NOT NULL AND poster_path <> ''
                UNION ALL
                SELECT show_poster_path AS path FROM tv_tracking
                 WHERE ? = 'tv' AND tmdb_show_id = ? AND show_poster_path IS NOT NULL
                LIMIT 1
            """, parameters: [id, type, type, id])) ?? []
            if let path = rows.first?["path"] as? String { result[key] = path }
        }
        return result
    }

    func purgeExpired(userId: String, now: Date) {
        _ = sqlite.execute("DELETE FROM notification_inbox_items WHERE user_id = ? AND expires_at <= ?",
                           parameters: [userId, NotificationInboxDates.string(now)])
    }

    func pending(userId: String) async -> [Pending] {
        let rows = (try? await sqlite.queryRaw("""
            SELECT op_id, op_type, item_id, revision, continue_watching, streak_reminder
            FROM notification_inbox_pending WHERE user_id = ? ORDER BY created_at ASC, op_id ASC
        """, parameters: [userId])) ?? []
        return rows.compactMap { row in
            guard let opId = row["op_id"] as? String, let type = row["op_type"] as? String else { return nil }
            let itemId = (row["item_id"] as? String).flatMap(UUID.init(uuidString:))
            let operation: NotificationInboxPendingOperation
            switch type {
            case "acknowledge":
                guard let itemId, let revision = Self.int64(row["revision"]) else { return nil }
                operation = .acknowledge(itemId: itemId, revision: revision)
            case "dismiss":
                guard let itemId else { return nil }
                operation = .dismiss(itemId: itemId)
            case "mark_unread":
                guard let itemId else { return nil }
                operation = .markUnread(itemId: itemId)
            case "settings":
                operation = .settings(continueWatching: Self.int64(row["continue_watching"]).map { $0 != 0 },
                                      streakReminder: Self.int64(row["streak_reminder"]).map { $0 != 0 })
            default:
                return nil
            }
            return Pending(opId: opId, operation: operation)
        }
    }

    /// Persists every operation or none. A settings edit replaces any earlier pending edit,
    /// keeping fields it does not change. A read and a mark-unread of the same item cancel each
    /// other, so only the latest intent replays and their order never matters.
    func enqueue(_ operations: [NotificationInboxPendingOperation], userId: String, now: Date = Date()) throws {
        let createdAt = NotificationInboxDates.string(now)
        try sqlite.transaction { tx in
            func cancel(_ type: String, item: UUID) throws {
                try tx.execute("""
                    DELETE FROM notification_inbox_pending WHERE user_id = ? AND op_type = ? AND item_id = ?
                """, parameters: [userId, type, item.uuidString.lowercased()])
            }
            for operation in operations {
                var values: [Any] = [UUID().uuidString.lowercased(), userId]
                switch operation {
                case .acknowledge(let itemId, let revision):
                    try cancel("mark_unread", item: itemId)
                    values += ["acknowledge", itemId.uuidString.lowercased(), revision, NSNull(), NSNull()]
                case .dismiss(let itemId):
                    values += ["dismiss", itemId.uuidString.lowercased(), NSNull(), NSNull(), NSNull()]
                case .markUnread(let itemId):
                    try cancel("acknowledge", item: itemId)
                    values += ["mark_unread", itemId.uuidString.lowercased(), NSNull(), NSNull(), NSNull()]
                case .settings(let continueWatching, let streak):
                    let opId = UUID().uuidString.lowercased()
                    // At most one pending settings row exists: it absorbs the fields this edit omits.
                    func pendingValue(_ column: String) -> String {
                        "(SELECT \(column) FROM notification_inbox_pending WHERE user_id = ? AND op_type = 'settings')"
                    }
                    try tx.execute("""
                        INSERT INTO notification_inbox_pending (
                            op_id, user_id, op_type, continue_watching, streak_reminder, created_at)
                        VALUES (?, ?, 'settings',
                                COALESCE(?, \(pendingValue("continue_watching"))),
                                COALESCE(?, \(pendingValue("streak_reminder"))), ?)
                    """, parameters: [
                        opId, userId,
                        continueWatching.map { $0 ? 1 : 0 } ?? NSNull(), userId,
                        streak.map { $0 ? 1 : 0 } ?? NSNull(), userId,
                        createdAt
                    ])
                    try tx.execute("""
                        DELETE FROM notification_inbox_pending
                        WHERE user_id = ? AND op_type = 'settings' AND op_id <> ?
                    """, parameters: [userId, opId])
                    continue
                }
                values += [createdAt]
                try tx.execute("""
                    INSERT INTO notification_inbox_pending (
                        op_id, user_id, op_type, item_id, revision, continue_watching, streak_reminder, created_at)
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?)
                """, parameters: values)
            }
        }
    }

    func remove(_ opIds: [String]) {
        for opId in opIds {
            _ = sqlite.execute("DELETE FROM notification_inbox_pending WHERE op_id = ?", parameters: [opId])
        }
    }

    // MARK: - Mapping

    private static func writeState(_ tx: SQLiteTransaction, userId: String, state: NotificationInboxState) throws {
        try tx.execute("""
            INSERT INTO notification_inbox_state (
                user_id, revision, read_through, unread_count, continue_watching, streak_reminder,
                counted_at
            ) VALUES (?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(user_id) DO UPDATE SET
                revision = excluded.revision,
                read_through = excluded.read_through,
                unread_count = excluded.unread_count,
                continue_watching = COALESCE(excluded.continue_watching, continue_watching),
                streak_reminder = COALESCE(excluded.streak_reminder, streak_reminder),
                counted_at = excluded.counted_at
            WHERE (excluded.revision, excluded.read_through, excluded.counted_at) >=
                  (revision, read_through, COALESCE(counted_at, ''))
        """, parameters: [
            userId, state.revision, state.readThrough, state.unreadCount,
            state.settings.map { $0.continueWatching ? 1 : 0 } ?? NSNull(),
            state.settings.map { $0.streakReminder ? 1 : 0 } ?? NSNull(),
            NotificationInboxDates.string(state.serverTime ?? Date())
        ])
    }

    private static func row(_ item: NotificationInboxItem, userId: String) -> [Any] {
        let params = (try? JSONSerialization.data(withJSONObject: item.templateParams))
            .flatMap { String(data: $0, encoding: .utf8) }
        return [
            item.id.uuidString.lowercased(), userId, item.kindRawValue,
            item.activityId?.uuidString.lowercased() ?? NSNull(),
            item.commentId?.uuidString.lowercased() ?? NSNull(),
            item.mediaType ?? NSNull(), item.mediaId ?? NSNull(),
            item.importJobId?.uuidString.lowercased() ?? NSNull(),
            item.templateKey ?? NSNull(), params ?? NSNull(),
            item.legacy ? 1 : 0,
            NotificationInboxDates.string(item.createdAt), NotificationInboxDates.string(item.expiresAt),
            item.revision, item.attentionRevision, NotificationInboxDates.string(item.attentionAt),
            item.ackedRevision, item.dismissed ? 1 : 0, item.visible ? 1 : 0
        ]
    }

    private static func item(from row: [String: Any]) -> NotificationInboxItem? {
        guard let id = (row["id"] as? String).flatMap(UUID.init(uuidString:)),
              let kind = row["kind"] as? String,
              let createdAt = NotificationInboxDates.parse(row["created_at"]),
              let expiresAt = NotificationInboxDates.parse(row["expires_at"]),
              let attentionAt = NotificationInboxDates.parse(row["attention_at"]),
              let revision = int64(row["revision"]),
              let attention = int64(row["attention_revision"]) else { return nil }
        let params = (row["template_params"] as? String)
            .flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) }
        return NotificationInboxItem(
            id: id, kindRawValue: kind,
            activityId: (row["activity_id"] as? String).flatMap(UUID.init(uuidString:)),
            commentId: (row["comment_id"] as? String).flatMap(UUID.init(uuidString:)),
            mediaType: row["media_type"] as? String,
            mediaId: int64(row["media_id"]).map(Int.init),
            importJobId: (row["import_job_id"] as? String).flatMap(UUID.init(uuidString:)),
            templateKey: row["template_key"] as? String,
            templateParams: NotificationInboxItem.stringParams(params),
            legacy: int64(row["legacy"]) == 1,
            createdAt: createdAt, expiresAt: expiresAt,
            revision: revision, attentionRevision: attention, attentionAt: attentionAt,
            ackedRevision: int64(row["acked_revision"]) ?? 0,
            dismissed: int64(row["dismissed"]) == 1,
            visible: int64(row["visible"]) != 0)
    }

    private static func int64(_ value: Any?) -> Int64? {
        switch value {
        case let number as Int64: return number
        case let number as Int: return Int64(number)
        case let number as NSNumber: return number.int64Value
        default: return nil
        }
    }
}
