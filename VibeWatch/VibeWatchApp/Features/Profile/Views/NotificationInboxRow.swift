import SwiftUI
import UIKit

/// One inbox card. Title updates show their poster on the left; social cards show the actor on
/// the left and, when there is room, the post's poster on the right. Without an online social
/// presentation a social card shows only its generic event.
struct NotificationInboxRow: View {
    let item: NotificationInboxItem
    let card: NotificationInboxSocialCard?
    let posterPath: String?
    let title: String?
    let isUnread: Bool
    let now: Date

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private var isSocial: Bool { item.kind?.isSocial == true }
    private var showsSecondaryArtwork: Bool { !dynamicTypeSize.isAccessibilitySize }

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            leadingArtwork

            VStack(alignment: .leading, spacing: 4) {
                Text(NotificationInboxCopy.message(item: item, card: card, title: title))
                    .font(.body)
                    .foregroundColor(.theme.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)

                if let preview = NotificationInboxCopy.commentPreview(item: item, card: card) {
                    Text(preview)
                        .font(.subheadline)
                        .foregroundColor(.theme.textSecondary)
                        .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 2)
                }

                Text(NotificationInboxCopy.relativeDate(item.attentionAt, now: now))
                    .font(.caption)
                    .foregroundColor(.theme.textSecondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if isSocial, showsSecondaryArtwork, let path = card?.post?.posterPath {
                Poster(path: path)
            }

            if isUnread {
                Circle()
                    .fill(Color.theme.accentOrange)
                    .frame(width: 8, height: 8)
                    .padding(.top, 6)
            }
        }
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .fill(Color.theme.cardBackground))
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .stroke(isUnread ? Color.theme.accentOrange.opacity(0.35) : Color.theme.separator, lineWidth: 1))
        .contentShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(accessibilityText))
        .accessibilityAddTraits(.isButton)
    }

    @ViewBuilder
    private var leadingArtwork: some View {
        if isSocial {
            InboxAvatar(person: card?.actor ?? card?.members.first, kind: item.kind)
                .frame(width: 44, height: 44)
                .overlay(alignment: .bottomTrailing) { EventEmblem(kind: item.kind).offset(x: 4, y: 4) }
        } else if let path = posterPath {
            Poster(path: path)
                .overlay(alignment: .bottomTrailing) { EventEmblem(kind: item.kind).offset(x: 4, y: 4) }
        } else {
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(Color.white.opacity(0.06))
                .frame(width: 44, height: 66)
                .overlay(Image(systemName: "film").foregroundColor(.theme.textSecondary))
                .overlay(alignment: .bottomTrailing) { EventEmblem(kind: item.kind).offset(x: 4, y: 4) }
        }
    }

    private var accessibilityText: String {
        var parts: [String] = []
        if isUnread { parts.append("inbox.a11y.unread".localized) }
        parts.append(String(NotificationInboxCopy.message(item: item, card: card, title: title).characters))
        if let preview = NotificationInboxCopy.commentPreview(item: item, card: card) { parts.append(preview) }
        parts.append(NotificationInboxCopy.relativeDate(item.attentionAt, now: now))
        return parts.joined(separator: ", ")
    }
}

// MARK: - Copy

/// Inbox text in the app language from structured parameters. Templates mark names and titles
/// with Markdown emphasis; parameters never go through the Markdown parser.
@MainActor
enum NotificationInboxCopy {
    /// `title` is the title's name in the app language, when known; the producer wrote English.
    static func message(item: NotificationInboxItem, card: NotificationInboxSocialCard?,
                        title localizedTitle: String? = nil) -> AttributedString {
        var params = item.templateParams
        if let localizedTitle, !localizedTitle.isEmpty {
            for key in ["title", "show"] where params[key] != nil { params[key] = localizedTitle }
        }
        switch item.kind {
        case .newRelease:
            guard let title = params["title"], !title.isEmpty else { return format("inbox.generic") }
            return format("inbox.newRelease", title)
        case .newAvailability:
            guard let title = params["title"], !title.isEmpty else { return format("inbox.generic") }
            let provider = params["provider"] ?? ""
            let more = Int(params["count"] ?? "") ?? 0
            return more > 0
                ? format("inbox.newAvailabilityMore", title, provider, more)
                : format("inbox.newAvailability", title, provider)
        case .episodeAired:
            guard let show = params["show"], !show.isEmpty else { return format("inbox.generic") }
            if let episode = params["episode"], !episode.isEmpty {
                return format("inbox.episodeAired", show, episode)
            }
            return format("inbox.episodeAiredGeneric", show)
        case .continueWatching:
            guard let show = params["show"], !show.isEmpty else { return format("inbox.generic") }
            return format("inbox.continueWatching", show)
        case .streakReminder:
            let days = Int(params["days"] ?? "") ?? 0
            return days == 1 ? format("inbox.streak.one") : format("inbox.streak.other", days)
        case .importDone:
            let episodes = Int(params["episodes"] ?? "") ?? 0
            let shows = Int(params["shows"] ?? "") ?? 0
            let pending = Int(params["pending"] ?? "") ?? 0
            return pending > 0
                ? format("inbox.importDonePending", episodes, shows, pending)
                : format("inbox.importDone", episodes, shows)
        case .newFollower, .activityLiked, .activityCommented:
            return social(item: item, card: card)
        case nil:
            return format("inbox.generic")
        }
    }

    /// Without an online card a social item says only what kind of interaction it was.
    private static func social(item: NotificationInboxItem, card: NotificationInboxSocialCard?) -> AttributedString {
        switch item.kind {
        case .newFollower:
            if item.legacy { return format("inbox.newFollower.legacy") }
            guard let actor = card?.actor else { return format("inbox.newFollower.generic") }
            return format("inbox.newFollower", actor.name)
        case .activityLiked:
            guard let card, card.available else {
                return card == nil ? format("inbox.liked.generic") : format("inbox.post.unavailable")
            }
            return likes(card)
        default:
            guard let card else { return format("inbox.commented.generic") }
            guard card.available else {
                return format(card.post == nil ? "inbox.post.unavailable" : "inbox.comment.unavailable")
            }
            if let actor = card.actor { return format("inbox.commented", actor.name) }
            return format("inbox.commented.anonymous")
        }
    }

    static func commentPreview(item: NotificationInboxItem, card: NotificationInboxSocialCard?) -> String? {
        guard item.kind == .activityCommented, card?.available == true,
              let text = card?.commentText, !text.isEmpty else { return nil }
        return "“\(text)”"
    }

    static func relativeDate(_ date: Date, now: Date) -> String {
        let formatter = RelativeDateTimeFormatter()
        formatter.locale = LocalizationManager.shared.appLocale
        formatter.unitsStyle = .short
        return formatter.localizedString(for: date, relativeTo: now)
    }

    private static func likes(_ card: NotificationInboxSocialCard) -> AttributedString {
        let count = card.memberCount ?? card.members.count
        guard let first = card.members.first else {
            return count <= 1 ? format("inbox.liked.anonymous.one") : format("inbox.liked.anonymous.other", count)
        }
        if count <= 1 { return format("inbox.liked.one", first.name) }
        if count == 2, card.members.count == 2 { return format("inbox.liked.two", first.name, card.members[1].name) }
        let others = count - 1
        return others == 1
            ? format("inbox.liked.manyOne", first.name)
            : format("inbox.liked.manyOther", first.name, others)
    }

    /// Only the trusted template is parsed as Markdown. String arguments enter as opaque tokens
    /// and are swapped back as plain text inside the parsed runs, keeping the run's emphasis.
    static func format(_ key: String, _ arguments: CVarArg...) -> AttributedString {
        var texts: [String] = []
        let tokens: [CVarArg] = arguments.map { argument in
            guard let text = argument as? String else { return argument }
            texts.append(text)
            return token(texts.count - 1)
        }
        let template = String(format: key.localized, locale: LocalizationManager.shared.appLocale, arguments: tokens)
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        var remaining = (try? AttributedString(markdown: template, options: options)) ?? AttributedString(template)
        var result = AttributedString()
        // Search only the template; inserted text may itself contain any of our tokens.
        while let match = texts.indices.compactMap({ index in
            remaining.range(of: token(index)).map { (index: index, range: $0) }
        }).min(by: { $0.range.lowerBound < $1.range.lowerBound }) {
            result.append(AttributedString(remaining[..<match.range.lowerBound]))
            let attributes = remaining[match.range].runs.first?.attributes ?? AttributeContainer()
            result.append(AttributedString(texts[match.index], attributes: attributes))
            remaining = AttributedString(remaining[match.range.upperBound...])
        }
        result.append(remaining)
        return result
    }

    private static func token(_ index: Int) -> String { "\u{E000}\(index)\u{E001}" }
}

// MARK: - Artwork

private struct Poster: View {
    let path: String

    var body: some View {
        CachedAsyncImage(url: URL(string: "https://image.tmdb.org/t/p/w185\(path)"), maxPixelSize: 160) { image in
            image.resizable().scaledToFill()
        } placeholder: {
            Color.white.opacity(0.06)
        }
        .frame(width: 44, height: 66)
        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        .accessibilityHidden(true)
    }
}

private struct EventEmblem: View {
    let kind: NotificationInboxKind?

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: 9, weight: .bold))
            .foregroundColor(.white)
            .frame(width: 18, height: 18)
            .background(Circle().fill(color))
            .overlay(Circle().stroke(Color.theme.cardBackground, lineWidth: 2))
            .accessibilityHidden(true)
    }

    private var symbol: String {
        switch kind {
        case .activityLiked: return "heart.fill"
        case .activityCommented: return "bubble.left.fill"
        case .newFollower: return "plus"
        case .newRelease, .newAvailability, .episodeAired, .continueWatching: return "play.fill"
        case .streakReminder: return "flame.fill"
        case .importDone: return "tray.and.arrow.down.fill"
        case nil: return "bell.fill"
        }
    }

    private var color: Color {
        switch kind {
        case .activityLiked: return .pink
        case .activityCommented: return .blue
        case .newFollower: return .green
        case .importDone: return .teal
        case nil: return .gray
        default: return .theme.accentOrange
        }
    }
}

/// Another person's avatar, held by the view only: social identity never enters any shared cache.
private struct InboxAvatar: View {
    let person: NotificationInboxSocialCard.Person?
    let kind: NotificationInboxKind?

    @State private var image: UIImage?

    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        return URLSession(configuration: configuration)
    }()

    var body: some View {
        ZStack {
            Circle().fill(Color.theme.accentOrange.opacity(0.2))
            if let image {
                Image(uiImage: image).resizable().scaledToFill()
            } else if let initial = person?.name.trimmingCharacters(in: CharacterSet(charactersIn: "@")).first {
                Text(String(initial).uppercased())
                    .font(.system(size: 17, weight: .bold))
                    .foregroundColor(.theme.accentOrange)
            } else {
                Image(systemName: kind == .newFollower ? "person.fill" : "person.2.fill")
                    .font(.system(size: 17))
                    .foregroundColor(.theme.accentOrange)
            }
        }
        .clipShape(Circle())
        .accessibilityHidden(true)
        .task(id: person?.avatarURL) { await load() }
    }

    private func load() async {
        image = nil
        guard let raw = person?.avatarURL, let url = URL(string: raw) else { return }
        guard let (data, _) = try? await Self.session.data(from: url),
              !Task.isCancelled, let loaded = UIImage(data: data) else { return }
        image = loaded
    }
}
