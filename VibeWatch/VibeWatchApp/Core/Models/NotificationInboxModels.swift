import Foundation

/// The nine notification types the inbox knows. Unknown kinds still render as a generic card.
enum NotificationInboxKind: String, CaseIterable {
    case newAvailability = "new_availability"
    case newRelease = "new_release"
    case episodeAired = "episode_aired"
    case continueWatching = "continue_watching"
    case streakReminder = "streak_reminder"
    case importDone = "import_done"
    case newFollower = "new_follower"
    case activityLiked = "activity_liked"
    case activityCommented = "activity_commented"

    var isSocial: Bool {
        self == .newFollower || self == .activityLiked || self == .activityCommented
    }
}

/// Generic inbox metadata: the only inbox data that is ever persisted on the device. Social
/// identity and comment text live in `NotificationInboxSocialCard`, in memory only.
struct NotificationInboxItem: Identifiable, Equatable {
    let id: UUID
    let kindRawValue: String
    let activityId: UUID?
    let commentId: UUID?
    let mediaType: String?
    let mediaId: Int?
    let importJobId: UUID?
    let templateKey: String?
    let templateParams: [String: String]
    let legacy: Bool
    let createdAt: Date
    let expiresAt: Date
    let revision: Int64
    var attentionRevision: Int64
    let attentionAt: Date
    var ackedRevision: Int64
    var dismissed: Bool
    let visible: Bool

    var kind: NotificationInboxKind? { NotificationInboxKind(rawValue: kindRawValue) }

    /// The title's key in `NotificationInboxStore.posterPaths` and `localizedTitles`.
    var mediaKey: String? { mediaType.flatMap { type in mediaId.map { "\(type):\($0)" } } }

    func isExpired(now: Date) -> Bool { expiresAt <= now }

    func isUnread(readThrough: Int64) -> Bool {
        visible && !dismissed && attentionRevision > max(ackedRevision, readThrough)
    }

    func isListed(now: Date) -> Bool { visible && !dismissed && !isExpired(now: now) }
}

struct NotificationInboxSettings: Equatable {
    var continueWatching: Bool
    var streakReminder: Bool
}

/// Account-wide inbox state as last confirmed by the server.
struct NotificationInboxState: Equatable {
    let revision: Int64
    let readThrough: Int64
    let unreadCount: Int
    let settings: NotificationInboxSettings?
    var serverTime: Date?
}

/// One sync page.
struct NotificationInboxPage {
    let state: NotificationInboxState
    let items: [NotificationInboxItem]
    let hasMore: Bool
    let reset: Bool
}

/// Online-only presentation of a social card, already filtered by the server's visibility gates.
struct NotificationInboxSocialCard: Equatable {
    struct Person: Equatable {
        let id: UUID
        let username: String?
        let displayName: String?
        let avatarURL: String?

        var name: String {
            if let displayName, !displayName.isEmpty { return displayName }
            return username.map { "@\($0)" } ?? ""
        }
    }

    struct Post: Equatable {
        let mediaType: String?
        let tmdbId: Int?
        let title: String?
        let posterPath: String?
    }

    let id: UUID
    let available: Bool
    let post: Post?
    let actor: Person?
    let commentText: String?
    let commentParentId: UUID?
    let memberCount: Int?
    let members: [Person]
}

/// A durable, idempotent operation waiting to reach the server.
enum NotificationInboxPendingOperation: Equatable {
    case acknowledge(itemId: UUID, revision: Int64)
    case dismiss(itemId: UUID)
    case markUnread(itemId: UUID)
    case settings(continueWatching: Bool?, streakReminder: Bool?)
}

/// Where an inbox item leads.
enum NotificationInboxDestination: Equatable {
    case media(type: String, id: Int)
    case post(activityId: UUID, commentId: UUID?)
    case follower(itemId: UUID)
    case gamification
    case importResult(jobId: UUID?)
    case none

    static func of(_ item: NotificationInboxItem) -> NotificationInboxDestination {
        switch item.kind {
        case .newAvailability, .newRelease, .episodeAired, .continueWatching:
            guard let mediaId = item.mediaId,
                  let type = item.mediaType, type == "movie" || type == "tv" else { return .none }
            return .media(type: type, id: mediaId)
        case .activityLiked, .activityCommented:
            guard let activityId = item.activityId else { return .none }
            return .post(activityId: activityId, commentId: item.commentId)
        case .newFollower:
            return item.legacy ? .none : .follower(itemId: item.id)
        case .streakReminder:
            return .gamification
        case .importDone:
            return .importResult(jobId: item.importJobId)
        case nil:
            return .none
        }
    }
}

/// Today / last 7 days / earlier, by last attention, in the device calendar.
enum NotificationInboxSection: Int, CaseIterable, Identifiable {
    case today, lastSevenDays, earlier

    var id: Int { rawValue }

    var titleKey: String {
        switch self {
        case .today: return "inbox.section.today"
        case .lastSevenDays: return "inbox.section.lastSevenDays"
        case .earlier: return "inbox.section.earlier"
        }
    }

    static func of(_ date: Date, now: Date, calendar: Calendar) -> NotificationInboxSection {
        let startOfToday = calendar.startOfDay(for: now)
        if date >= startOfToday { return .today }
        if let weekStart = calendar.date(byAdding: .day, value: -6, to: startOfToday), date >= weekStart {
            return .lastSevenDays
        }
        return .earlier
    }

    /// Non-empty sections only, newest first, ties broken by id so ordering is deterministic.
    static func group(_ items: [NotificationInboxItem], now: Date,
                      calendar: Calendar) -> [(section: NotificationInboxSection, items: [NotificationInboxItem])] {
        let sorted = items.sorted {
            $0.attentionAt != $1.attentionAt ? $0.attentionAt > $1.attentionAt
                                             : $0.id.uuidString < $1.id.uuidString
        }
        let grouped = Dictionary(grouping: sorted) { of($0.attentionAt, now: now, calendar: calendar) }
        return allCases.compactMap { section in
            grouped[section].map { (section, $0) }
        }
    }
}

/// What a tapped push says about the inbox. Older servers send none of these keys.
struct NotificationInboxPushTarget: Equatable {
    let opensInbox: Bool
    let itemId: UUID?
    let revision: Int64?

    init?(userInfo: [AnyHashable: Any]) {
        let isDigest = (userInfo["thread_id"] as? String) == "digest"
            || (userInfo["destination"] as? String) == "inbox"
        let itemId = (userInfo["inbox_item_id"] as? String).flatMap(UUID.init(uuidString:))
        let revision = (userInfo["inbox_revision"] as? String).flatMap(Int64.init)
            ?? (userInfo["inbox_revision"] as? NSNumber)?.int64Value
        guard isDigest || itemId != nil else { return nil }
        self.opensInbox = isDigest
        self.itemId = isDigest ? nil : itemId
        self.revision = isDigest ? nil : revision
    }
}

/// Timestamps from Postgres carry microseconds; ISO8601DateFormatter only reads milliseconds.
enum NotificationInboxDates {
    private static let fractional: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()
    private static let plain = ISO8601DateFormatter()

    static func parse(_ value: Any?) -> Date? {
        guard let text = value as? String else { return nil }
        if let date = fractional.date(from: text) ?? plain.date(from: text) { return date }
        let trimmed = text.replacingOccurrences(
            of: #"(\.\d{3})\d+"#, with: "$1", options: .regularExpression)
        return fractional.date(from: trimmed)
    }

    static func string(_ date: Date) -> String { fractional.string(from: date) }
}

extension NotificationInboxItem {
    /// From a sync row (`notification_inbox_sync`). Social rows never carry template text.
    init?(json: [String: Any]) {
        guard let id = (json["id"] as? String).flatMap(UUID.init(uuidString:)),
              let kind = json["kind"] as? String,
              let createdAt = NotificationInboxDates.parse(json["created_at"]),
              let expiresAt = NotificationInboxDates.parse(json["expires_at"]),
              let attentionAt = NotificationInboxDates.parse(json["attention_at"]),
              let revision = (json["revision"] as? NSNumber)?.int64Value,
              let attention = (json["attention_revision"] as? NSNumber)?.int64Value else { return nil }
        self.id = id
        self.kindRawValue = kind
        self.activityId = (json["activity_id"] as? String).flatMap(UUID.init(uuidString:))
        self.commentId = (json["comment_id"] as? String).flatMap(UUID.init(uuidString:))
        self.mediaType = json["media_type"] as? String
        self.mediaId = (json["media_id"] as? NSNumber)?.intValue
        self.importJobId = (json["import_job_id"] as? String).flatMap(UUID.init(uuidString:))
        let social = NotificationInboxKind(rawValue: kind)?.isSocial ?? false
        self.templateKey = social ? nil : json["template_key"] as? String
        self.templateParams = social ? [:] : Self.stringParams(json["template_params"])
        self.legacy = json["legacy"] as? Bool ?? false
        self.createdAt = createdAt
        self.expiresAt = expiresAt
        self.revision = revision
        self.attentionRevision = attention
        self.attentionAt = attentionAt
        self.ackedRevision = (json["acked_revision"] as? NSNumber)?.int64Value ?? 0
        self.dismissed = json["dismissed"] as? Bool ?? false
        self.visible = json["visible"] as? Bool ?? true
    }

    static func stringParams(_ raw: Any?) -> [String: String] {
        guard let object = raw as? [String: Any] else { return [:] }
        return object.reduce(into: [:]) { result, entry in
            switch entry.value {
            case let text as String: result[entry.key] = text
            case let number as NSNumber: result[entry.key] = number.stringValue
            default: break
            }
        }
    }
}

extension NotificationInboxState {
    init?(json: [String: Any]) {
        guard let revision = (json["revision"] as? NSNumber)?.int64Value,
              let readThrough = (json["read_through"] as? NSNumber)?.int64Value else { return nil }
        self.revision = revision
        self.readThrough = readThrough
        self.unreadCount = (json["unread_count"] as? NSNumber)?.intValue ?? 0
        self.serverTime = NotificationInboxDates.parse(json["server_time"])
        if let settings = json["settings"] as? [String: Any],
           let continueWatching = settings["continue_watching"] as? Bool,
           let streak = settings["streak_reminder"] as? Bool {
            self.settings = NotificationInboxSettings(continueWatching: continueWatching, streakReminder: streak)
        } else {
            self.settings = nil
        }
    }
}

extension NotificationInboxSocialCard {
    init?(json: [String: Any]) {
        guard let id = (json["id"] as? String).flatMap(UUID.init(uuidString:)) else { return nil }
        func person(_ raw: Any?) -> Person? {
            guard let object = raw as? [String: Any],
                  let id = (object["id"] as? String).flatMap(UUID.init(uuidString:)) else { return nil }
            return Person(id: id, username: object["username"] as? String,
                          displayName: object["display_name"] as? String,
                          avatarURL: object["avatar_url"] as? String)
        }
        self.id = id
        self.available = json["available"] as? Bool ?? false
        if let activity = json["activity"] as? [String: Any] {
            self.post = Post(mediaType: activity["media_type"] as? String,
                             tmdbId: (activity["tmdb_id"] as? NSNumber)?.intValue,
                             title: activity["title"] as? String,
                             posterPath: activity["poster_path"] as? String)
        } else {
            self.post = nil
        }
        self.actor = person(json["actor"])
        let comment = json["comment"] as? [String: Any]
        self.commentText = comment?["content"] as? String
        self.commentParentId = (comment?["parent_id"] as? String).flatMap(UUID.init(uuidString:))
        self.memberCount = (json["member_count"] as? NSNumber)?.intValue
        self.members = (json["members"] as? [Any] ?? []).compactMap(person)
    }
}
