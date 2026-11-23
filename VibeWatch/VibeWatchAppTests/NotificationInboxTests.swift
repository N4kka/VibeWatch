import XCTest
@testable import VibeWatchApp

// MARK: - Fixtures

private func makeItem(
    id: UUID = UUID(), kind: String = "new_release", revision: Int64, attention: Int64? = nil,
    acked: Int64 = 0, dismissed: Bool = false, visible: Bool = true, legacy: Bool = false,
    attentionAt: Date = Date(), expiresAt: Date = Date().addingTimeInterval(86_400),
    activityId: UUID? = nil, commentId: UUID? = nil, mediaType: String? = "movie", mediaId: Int? = 42,
    importJobId: UUID? = nil, params: [String: String] = ["title": "Dune"]
) -> NotificationInboxItem {
    NotificationInboxItem(
        id: id, kindRawValue: kind, activityId: activityId, commentId: commentId,
        mediaType: mediaType, mediaId: mediaId, importJobId: importJobId,
        templateKey: kind, templateParams: params, legacy: legacy,
        createdAt: attentionAt, expiresAt: expiresAt, revision: revision,
        attentionRevision: attention ?? revision, attentionAt: attentionAt,
        ackedRevision: acked, dismissed: dismissed, visible: visible)
}

private func state(revision: Int64, readThrough: Int64 = 0,
                   unreadCount: Int = 0,
                   settings: NotificationInboxSettings? = .init(continueWatching: true, streakReminder: false)
) -> NotificationInboxState {
    NotificationInboxState(revision: revision, readThrough: readThrough, unreadCount: unreadCount, settings: settings)
}

@MainActor
private final class FakeRemote: NotificationInboxRemote {
    var pages: [NotificationInboxPage] = []
    var offline = false
    var rejectAcknowledgements = false
    var serverState = state(revision: 0)
    var serverItems: [UUID: NotificationInboxItem] = [:]
    var hydrationHandler: (([UUID]) async throws -> [NotificationInboxSocialCard])?
    private(set) var hydrationCalls = 0
    private(set) var syncCursors: [(Int64, UUID?)] = []
    private(set) var acknowledged: [[(id: UUID, revision: Int64)]] = []
    private(set) var dismissed: [[UUID]] = []
    private(set) var markedUnread: [[UUID]] = []
    private(set) var markAllThrough: [Int64] = []
    private(set) var settingsCalls: [(Bool?, Bool?)] = []

    private func check() throws { if offline { throw URLError(.notConnectedToInternet) } }

    func activate(timezone: String) async throws -> NotificationInboxState {
        try check()
        return serverState
    }

    func sync(afterRevision: Int64, afterId: UUID?, limit: Int) async throws -> NotificationInboxPage {
        try check()
        syncCursors.append((afterRevision, afterId))
        guard !pages.isEmpty else {
            return NotificationInboxPage(state: serverState, items: [], hasMore: false, reset: false)
        }
        let page = pages.removeFirst()
        serverState = page.state
        for item in page.items { serverItems[item.id] = item }
        return page
    }

    func acknowledge(_ items: [(id: UUID, revision: Int64)]) async throws -> NotificationInboxState {
        try check()
        if rejectAcknowledgements { throw SupabaseError.httpError(statusCode: 400, body: "invalid_batch") }
        acknowledged.append(items)
        for entry in items {
            if var item = serverItems[entry.id] {
                item.ackedRevision = max(item.ackedRevision, entry.revision)
                serverItems[entry.id] = item
            }
        }
        updateStateAfterMutation()
        return serverState
    }

    func dismiss(_ ids: [UUID]) async throws -> NotificationInboxState {
        try check()
        dismissed.append(ids)
        for id in ids { serverItems[id]?.dismissed = true }
        updateStateAfterMutation()
        return serverState
    }

    func markUnread(_ ids: [UUID]) async throws -> NotificationInboxState {
        try check()
        markedUnread.append(ids)
        let revision = serverState.revision + 1
        for id in ids { serverItems[id]?.attentionRevision = revision }
        let readThrough = serverState.readThrough
        serverState = state(
            revision: revision, readThrough: readThrough,
            unreadCount: serverItems.values.filter { $0.isUnread(readThrough: readThrough) }.count,
            settings: serverState.settings)
        return serverState
    }

    func markAllRead(through revision: Int64) async throws -> NotificationInboxState {
        try check()
        markAllThrough.append(revision)
        let readThrough = max(serverState.readThrough, revision)
        serverState = state(
            revision: serverState.revision, readThrough: readThrough,
            unreadCount: serverItems.values.filter { $0.isUnread(readThrough: readThrough) }.count)
        return serverState
    }

    func updateSettings(continueWatching: Bool?, streakReminder: Bool?) async throws -> NotificationInboxState {
        try check()
        settingsCalls.append((continueWatching, streakReminder))
        serverState = state(
            revision: serverState.revision, readThrough: serverState.readThrough,
            unreadCount: serverState.unreadCount,
            settings: .init(continueWatching: continueWatching ?? serverState.settings?.continueWatching ?? true,
                            streakReminder: streakReminder ?? serverState.settings?.streakReminder ?? false))
        return serverState
    }

    func hydrate(_ ids: [UUID]) async throws -> [NotificationInboxSocialCard] {
        try check()
        hydrationCalls += 1
        return try await hydrationHandler?(ids) ?? []
    }

    private func updateStateAfterMutation() {
        serverState = state(
            revision: serverState.revision + 1, readThrough: serverState.readThrough,
            unreadCount: serverItems.values.filter {
                !$0.isExpired(now: Date()) && $0.isUnread(readThrough: serverState.readThrough)
            }.count,
            settings: serverState.settings)
    }
}

// MARK: - Rules

final class NotificationInboxRulesTests: XCTestCase {

    func testUnreadComparesTheAttentionRevisionWithItemAndAccountReads() {
        XCTAssertTrue(makeItem(revision: 5).isUnread(readThrough: 4))
        XCTAssertFalse(makeItem(revision: 5).isUnread(readThrough: 5), "account snapshot covers it")
        XCTAssertFalse(makeItem(revision: 5, acked: 5).isUnread(readThrough: 0), "the item was read")
        XCTAssertTrue(makeItem(revision: 7, attention: 7, acked: 5).isUnread(readThrough: 0),
                      "a later attention revision is unread again")
        XCTAssertFalse(makeItem(revision: 5, dismissed: true).isUnread(readThrough: 0), "dismissal wins")
        XCTAssertFalse(makeItem(kind: "activity_liked", revision: 5, visible: false).isUnread(readThrough: 0),
                       "a zero-member group is invisible")
        XCTAssertFalse(makeItem(revision: 5, expiresAt: Date().addingTimeInterval(-1)).isListed(now: Date()))
    }

    func testSectionsFollowLocalCalendarDaysAndHideEmptyOnes() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "Europe/Rome"))
        // The night after the 2026 autumn DST change: a fixed 24h window would misplace "6 days ago".
        let now = try XCTUnwrap(calendar.date(
            from: DateComponents(year: 2026, month: 10, day: 31, hour: 0, minute: 30)))
        let today = makeItem(revision: 1, attentionAt: now.addingTimeInterval(-60))
        let sixDays = makeItem(revision: 2, attentionAt: try XCTUnwrap(
            calendar.date(byAdding: .day, value: -6, to: calendar.startOfDay(for: now))))
        let earlier = makeItem(revision: 3, attentionAt: now.addingTimeInterval(-8 * 86_400))

        let groups = NotificationInboxSection.group([earlier, sixDays, today], now: now, calendar: calendar)
        XCTAssertEqual(groups.map(\.section), [.today, .lastSevenDays, .earlier])
        XCTAssertEqual(groups.map { $0.items.map(\.id) }, [[today.id], [sixDays.id], [earlier.id]])

        let onlyEarlier = NotificationInboxSection.group([earlier], now: now, calendar: calendar)
        XCTAssertEqual(onlyEarlier.map(\.section), [.earlier], "empty sections are hidden")
    }

    func testSameMomentOrdersDeterministically() {
        let date = Date()
        let older = makeItem(revision: 1, attentionAt: date)
        let newer = makeItem(revision: 2, attentionAt: date)
        func order(_ items: [NotificationInboxItem]) -> [UUID]? {
            NotificationInboxSection.group(items, now: date, calendar: .current).first?.items.map(\.id)
        }
        let first = order([newer, older])
        let second = order([older, newer])
        XCTAssertEqual(first, second)
    }

    func testEveryKindHasItsDestination() {
        let post = UUID(), comment = UUID(), job = UUID()
        XCTAssertEqual(NotificationInboxDestination.of(makeItem(kind: "new_release", revision: 1)),
                       .media(type: "movie", id: 42))
        XCTAssertEqual(NotificationInboxDestination.of(makeItem(kind: "new_availability", revision: 1)),
                       .media(type: "movie", id: 42))
        XCTAssertEqual(NotificationInboxDestination.of(makeItem(kind: "episode_aired", revision: 1, mediaType: "tv")),
                       .media(type: "tv", id: 42))
        XCTAssertEqual(NotificationInboxDestination.of(
            makeItem(kind: "continue_watching", revision: 1, mediaType: "tv")),
                       .media(type: "tv", id: 42))
        XCTAssertEqual(NotificationInboxDestination.of(makeItem(kind: "streak_reminder", revision: 1)), .gamification)
        XCTAssertEqual(NotificationInboxDestination.of(makeItem(kind: "import_done", revision: 1, importJobId: job)),
                       .importResult(jobId: job))
        XCTAssertEqual(NotificationInboxDestination.of(makeItem(kind: "import_done", revision: 1)),
                       .importResult(jobId: nil), "historical imports open the overview")
        XCTAssertEqual(NotificationInboxDestination.of(makeItem(kind: "activity_liked", revision: 1, activityId: post)),
                       .post(activityId: post, commentId: nil))
        XCTAssertEqual(NotificationInboxDestination.of(makeItem(
            kind: "activity_commented", revision: 1, activityId: post, commentId: comment)),
                       .post(activityId: post, commentId: comment))
        let follower = makeItem(kind: "new_follower", revision: 1)
        XCTAssertEqual(NotificationInboxDestination.of(follower), .follower(itemId: follower.id))
        XCTAssertEqual(NotificationInboxDestination.of(
            makeItem(kind: "new_follower", revision: 1, legacy: true)), .none,
                       "a legacy follower has no identity to open")
        XCTAssertEqual(NotificationInboxDestination.of(makeItem(kind: "something_new", revision: 1)), .none)
        XCTAssertEqual(NotificationInboxDestination.of(makeItem(kind: "new_release", revision: 1, mediaType: "person")),
                       .none, "a malformed media type does not guess")
    }

    func testPushPayloads() {
        let item = UUID()
        let single = NotificationInboxPushTarget(userInfo: [
            "inbox_version": "1", "inbox_item_id": item.uuidString.lowercased(), "inbox_revision": "12",
            "notification_type": "activity_liked", "thread_id": "social:x"])
        XCTAssertEqual(single?.itemId, item)
        XCTAssertEqual(single?.revision, 12)
        XCTAssertEqual(single?.opensInbox, false)

        let digest = NotificationInboxPushTarget(userInfo: [
            "inbox_version": "1", "destination": "inbox", "notification_type": "activity_liked", "thread_id": "digest"])
        XCTAssertEqual(digest?.opensInbox, true)
        XCTAssertNil(digest?.itemId, "a digest never names one of its rows")

        let legacyDigest = NotificationInboxPushTarget(userInfo: [
            "notification_type": "new_release", "thread_id": "digest", "notification_id": "x"])
        XCTAssertEqual(legacyDigest?.opensInbox, true, "a legacy digest is recognised by its thread")

        XCTAssertNil(NotificationInboxPushTarget(userInfo: ["media_id": "550", "media_type": "movie"]),
                     "a legacy single keeps the old route")
    }
}

// MARK: - Copy

@MainActor
final class NotificationInboxCopyTests: XCTestCase {

    func testTokenLikeNamesStayLiteralAndCannotReplaceEachOther() {
        let first = "\u{E000}0\u{E001} **name** \u{E000}1\u{E001}"
        let second = "\u{E000}0\u{E001} [second](https://example.com)"
        let text = NotificationInboxCopy.format("inbox.liked.two", first, second)
        let plain = String(text.characters)
        XCTAssertTrue(plain.contains(first))
        XCTAssertTrue(plain.contains(second))
        XCTAssertNil(text.runs.first { $0.link != nil })
    }

    func testNamesCannotInjectFormatting() {
        let name = "**evil** [link](https://x)"
        let text = NotificationInboxCopy.format("inbox.newFollower", name)
        XCTAssertTrue(String(text.characters).contains(name), "the name is shown verbatim")
        XCTAssertNil(text.runs.first { $0.link != nil }, "a name cannot create a link")
        let nameRun = text.runs.first { String(text[$0.range].characters) == name }
        XCTAssertEqual(nameRun?.inlinePresentationIntent, .stronglyEmphasized, "and keeps the template's emphasis")
    }

    func testTitleInTheAppLanguageReplacesTheProducersName() {
        let release = makeItem(revision: 1, params: ["title": "Dune"])
        XCTAssertEqual(String(NotificationInboxCopy.message(item: release, card: nil, title: "Duna").characters),
                       String(NotificationInboxCopy.format("inbox.newRelease", "Duna").characters))
        XCTAssertEqual(String(NotificationInboxCopy.message(item: release, card: nil).characters),
                       String(NotificationInboxCopy.format("inbox.newRelease", "Dune").characters),
                       "without a localized title the producer's name stays")
        let episode = makeItem(kind: "episode_aired", revision: 2, mediaType: "tv",
                               params: ["show": "The Office", "episode": "S01E02"])
        XCTAssertEqual(String(NotificationInboxCopy.message(item: episode, card: nil, title: "L'ufficio").characters),
                       String(NotificationInboxCopy.format("inbox.episodeAired", "L'ufficio", "S01E02").characters))
    }

    func testOfflineSocialCardsStayGeneric() {
        let liked = makeItem(kind: "activity_liked", revision: 1, activityId: UUID())
        let commented = makeItem(kind: "activity_commented", revision: 2, activityId: UUID(), commentId: UUID())
        XCTAssertEqual(String(NotificationInboxCopy.message(item: liked, card: nil).characters),
                       String(NotificationInboxCopy.format("inbox.liked.generic").characters))
        XCTAssertEqual(String(NotificationInboxCopy.message(item: commented, card: nil).characters),
                       String(NotificationInboxCopy.format("inbox.commented.generic").characters))
        XCTAssertNil(NotificationInboxCopy.commentPreview(item: commented, card: nil))
    }

    func testLikeGroupsCountDistinctMembers() {
        let liked = makeItem(kind: "activity_liked", revision: 1, activityId: UUID())
        let anna = NotificationInboxSocialCard.Person(id: UUID(), username: "anna", displayName: "Anna", avatarURL: nil)
        func card(_ count: Int, _ members: [NotificationInboxSocialCard.Person]) -> NotificationInboxSocialCard {
            NotificationInboxSocialCard(id: liked.id, available: true, post: nil, actor: nil, commentText: nil,
                                        commentParentId: nil, memberCount: count, members: members)
        }
        XCTAssertEqual(String(NotificationInboxCopy.message(item: liked, card: card(3, [anna])).characters),
                       String(NotificationInboxCopy.format("inbox.liked.manyOther", "Anna", 2).characters))
        XCTAssertEqual(String(NotificationInboxCopy.message(item: liked, card: card(2, [])).characters),
                       String(NotificationInboxCopy.format("inbox.liked.anonymous.other", 2).characters),
                       "private likers are counted, not named")
    }
}

// MARK: - Store

@MainActor
final class NotificationInboxStoreTests: XCTestCase {

    private var dbPath: String!
    private var sqlite: SQLiteService!
    private var local: NotificationInboxLocalStore!
    private var remote: FakeRemote!
    private var userId: String? = "user-a"
    private var presentationAvailable = true
    private var clock = Date()

    override func setUp() async throws {
        try await super.setUp()
        dbPath = NSTemporaryDirectory() + "vibewatch_inbox_\(UUID().uuidString).sqlite"
        sqlite = SQLiteService(dbPath: dbPath)
        local = NotificationInboxLocalStore(sqlite: sqlite)
        remote = FakeRemote()
        userId = "user-a"
        presentationAvailable = true
        clock = Date()
    }

    override func tearDown() async throws {
        local = nil
        sqlite = nil
        try? FileManager.default.removeItem(atPath: dbPath)
        try? FileManager.default.removeItem(atPath: dbPath + "-wal")
        try? FileManager.default.removeItem(atPath: dbPath + "-shm")
        try await super.tearDown()
    }

    private func makeStore(titles: LocalizedTitleStore? = nil) -> NotificationInboxStore {
        NotificationInboxStore(
            remote: remote, local: local, currentUserId: { [unowned self] in self.userId },
            now: { [unowned self] in self.clock },
            canHydrate: { [unowned self] in self.presentationAvailable },
            titles: titles ?? titleStore(remoteTitle: nil))
    }

    private func titleStore(remoteTitle: String?) -> LocalizedTitleStore {
        LocalizedTitleStore(sqlite: sqlite, language: { "it" },
                            fetchRemote: { _, _ in remoteTitle }, fetchSeason: { _, _ in nil })
    }

    private func page(_ items: [NotificationInboxItem], revision: Int64, readThrough: Int64 = 0,
                      unreadCount: Int? = nil, hasMore: Bool = false, reset: Bool = false) -> NotificationInboxPage {
        let count = unreadCount ?? items.filter {
            !$0.isExpired(now: clock) && $0.isUnread(readThrough: readThrough)
        }.count
        return NotificationInboxPage(
            state: state(revision: revision, readThrough: readThrough, unreadCount: count),
            items: items, hasMore: hasMore, reset: reset)
    }

    private func settle(_ store: NotificationInboxStore) async {
        for _ in 0..<50 {
            await store.replayPending()
            if await local.pending(userId: "user-a").isEmpty {
                // A successful replay reloads SQLite after removing the last pending operation.
                await Task.yield()
                await store.start()
                return
            }
            await Task.yield()
        }
    }

    func testRefreshPagesThroughTheCursorAndCountsUnread() async {
        let first = makeItem(revision: 1), second = makeItem(revision: 2), third = makeItem(revision: 3)
        remote.pages = [page([first, second], revision: 3, unreadCount: 3, hasMore: true),
                        page([third], revision: 3, unreadCount: 3)]
        let store = makeStore()

        await store.refresh()

        XCTAssertEqual(store.items.count, 3)
        XCTAssertEqual(store.unreadCount, 3)
        XCTAssertEqual(remote.syncCursors.last?.0, 2)
        XCTAssertEqual(remote.syncCursors.last?.1, second.id, "the keyset cursor carries the id tie-breaker")
    }

    func testUnknownCountStaysUnknownWhenTheFirstFetchFails() async {
        remote.offline = true
        let store = makeStore()
        await store.start()
        XCTAssertNil(store.unreadCount, "a failed first fetch is not a confirmed zero")
        XCTAssertEqual(store.phase, .failed)
    }

    func testOfflineReadSurvivesRestartAndALaterRevisionStaysUnread() async {
        let item = makeItem(revision: 4)
        remote.pages = [page([item], revision: 4)]
        let store = makeStore()
        await store.refresh()

        remote.offline = true
        await store.acknowledge(item)
        XCTAssertEqual(store.unreadCount, 0, "the read applies immediately offline")

        let restarted = makeStore()
        await restarted.start()
        XCTAssertEqual(restarted.unreadCount, 0, "the pending read survives a restart")

        // Back online: the server already has a newer like on the same group.
        remote.offline = false
        let updated = makeItem(id: item.id, revision: 9, attention: 9)
        remote.pages = [page([updated], revision: 9)]
        await restarted.refresh()
        await settle(restarted)
        XCTAssertEqual(remote.acknowledged.flatMap { $0 }.map(\.revision), [4], "only the observed revision")
        XCTAssertEqual(restarted.unreadCount, 1, "the later revision stays unread")
    }

    func testOnlineMarkAllClaimsOnlyTheSynchronizedSnapshot() async {
        remote.pages = [page([makeItem(revision: 6), makeItem(revision: 7)], revision: 7)]
        let store = makeStore()
        await store.refresh()
        remote.serverState = state(revision: 11)

        await store.markAllRead()

        XCTAssertEqual(remote.markAllThrough, [7], "never the newer server revision the device has not seen")
        XCTAssertEqual(store.unreadCount, 0)
    }

    func testOfflineMarkAllAcknowledgesSynchronizedItemsInBoundedBatches() async {
        let items = (1...150).map { makeItem(revision: Int64($0)) }
        remote.pages = [page(Array(items[0..<100]), revision: 150, unreadCount: 150, hasMore: true),
                        page(Array(items[100...]), revision: 150, unreadCount: 150)]
        let store = makeStore()
        await store.refresh()

        remote.offline = true
        await store.markAllRead()
        XCTAssertEqual(store.unreadCount, 0)
        XCTAssertTrue(remote.markAllThrough.isEmpty, "no generic mark-all is sent on reconnect")

        remote.offline = false
        await settle(store)
        XCTAssertEqual(remote.acknowledged.map(\.count), [100, 50])
        XCTAssertEqual(Set(remote.acknowledged.flatMap { $0 }.map(\.id)), Set(items.map(\.id)))
        XCTAssertEqual(store.unreadCount, 0, "successful replay must not undo the local reads")
        XCTAssertTrue(store.items.allSatisfy { !$0.isUnread(readThrough: store.readThrough) })
    }

    func testMarkUnreadShowsTheDotOfflineAndKeepsItAfterReplay() async {
        let item = makeItem(revision: 3)
        remote.pages = [page([item], revision: 3, readThrough: 3)]
        let store = makeStore()
        await store.refresh()
        XCTAssertEqual(store.unreadCount, 0, "history read through the watermark")

        remote.offline = true
        await store.markUnread(item)
        XCTAssertEqual(store.unreadCount, 1, "the dot appears at once, offline")
        XCTAssertEqual(store.items.first?.isUnread(readThrough: store.readThrough), true)

        remote.offline = false
        await settle(store)
        XCTAssertEqual(remote.markedUnread, [[item.id]])
        XCTAssertEqual(store.items.first?.isUnread(readThrough: store.readThrough), true,
                       "the server's revision keeps it unread once the pending change is gone")
        XCTAssertEqual(store.unreadCount, 1)
    }

    func testAReadAfterMarkUnreadReplacesIt() async {
        let item = makeItem(revision: 3)
        remote.pages = [page([item], revision: 3, readThrough: 3)]
        let store = makeStore()
        await store.refresh()

        remote.offline = true
        await store.markUnread(item)
        guard let shown = store.items.first else { return XCTFail("the item is listed") }
        await store.acknowledge(shown)
        XCTAssertEqual(store.unreadCount, 0)

        remote.offline = false
        await settle(store)
        XCTAssertTrue(remote.markedUnread.isEmpty, "only the latest intent reaches the server")
        XCTAssertEqual(store.unreadCount, 0)
    }

    func testOnlineMarkAllWinsOverAnEarlierPendingMarkUnread() async {
        let item = makeItem(revision: 3)
        remote.pages = [page([item], revision: 3, readThrough: 3)]
        let store = makeStore()
        await store.refresh()
        remote.offline = true
        await store.markUnread(item)
        let restarted = makeStore()
        await restarted.start()
        XCTAssertEqual(restarted.unreadCount, 1, "the mark-unread waits durably")

        remote.offline = false
        await restarted.markAllRead()
        XCTAssertEqual(restarted.unreadCount, 0)
        await settle(restarted)
        XCTAssertTrue(remote.markedUnread.isEmpty)
        XCTAssertEqual(restarted.unreadCount, 0)
    }

    func testClearAllDismissesEverySynchronizedItemIncludingHiddenGroups() async {
        let shown = makeItem(revision: 1)
        let hidden = makeItem(kind: "activity_liked", revision: 2, visible: false, activityId: UUID())
        remote.pages = [page([shown, hidden], revision: 2)]
        let store = makeStore()
        await store.refresh()
        XCTAssertEqual(store.items.map(\.id), [shown.id])

        let cleared = await store.clearAll()
        XCTAssertTrue(cleared)
        XCTAssertTrue(store.items.isEmpty)
        await settle(store)
        XCTAssertEqual(Set(remote.dismissed.flatMap { $0 }), [shown.id, hidden.id])
        XCTAssertTrue(store.items.isEmpty)
    }

    func testTitlesFollowTheAppLanguageFromTheSharedCache() async {
        let titles = titleStore(remoteTitle: "Duna")
        _ = await titles.title(mediaType: "movie", tmdbId: 42)
        remote.pages = [page([makeItem(revision: 1)], revision: 1)]
        let store = makeStore(titles: titles)
        await store.refresh()
        XCTAssertEqual(store.localizedTitles["movie:42"], "Duna")
    }

    func testDismissalIsDurableAndWinsOverServerState() async {
        let item = makeItem(revision: 3)
        remote.pages = [page([item], revision: 3)]
        let store = makeStore()
        await store.refresh()

        remote.offline = true
        let stored = await store.dismiss(item)
        XCTAssertTrue(stored)
        XCTAssertTrue(store.items.isEmpty)

        // Another device's read arrives before the dismissal reaches the server.
        try? local.apply(page([makeItem(id: item.id, revision: 5, acked: 3)], revision: 5),
                         userId: "user-a", syncedAt: Date())
        remote.serverState = state(revision: 5)
        let restarted = makeStore()
        await restarted.start()
        XCTAssertTrue(restarted.items.isEmpty, "the pending dismissal still wins after a restart")

        remote.offline = false
        await settle(restarted)
        XCTAssertEqual(remote.dismissed, [[item.id]])
        XCTAssertTrue(restarted.items.isEmpty, "successful replay must not restore the dismissed card")
    }

    func testExpiredItemsAreNeitherListedNorCounted() async {
        remote.pages = [page([makeItem(revision: 1, expiresAt: Date().addingTimeInterval(-5)),
                              makeItem(revision: 2)], revision: 2)]
        let store = makeStore()
        await store.refresh()
        XCTAssertEqual(store.items.count, 1)
        XCTAssertEqual(store.unreadCount, 1)
    }

    func testAnotherAccountNeverSeesThePreviousOne() async {
        remote.pages = [page([makeItem(revision: 1)], revision: 1)]
        let store = makeStore()
        await store.refresh()
        XCTAssertEqual(store.items.count, 1)

        store.reset()
        userId = "user-b"
        remote.serverState = state(revision: 0)
        remote.serverItems = [:]
        remote.pages = [page([], revision: 0)]
        await store.start()
        XCTAssertTrue(store.items.isEmpty)
        XCTAssertEqual(store.unreadCount, 0)
    }

    func testPendingSettingEditsMergeAndOverlay() async {
        remote.pages = [page([], revision: 0)]
        let store = makeStore()
        await store.refresh()

        remote.offline = true
        await store.setStreakReminder(true)
        await store.setContinueWatchingReminder(false)
        XCTAssertEqual(store.settings, NotificationInboxSettings(continueWatching: false, streakReminder: true))
        let pending = await local.pending(userId: "user-a")
        XCTAssertEqual(pending.map(\.operation), [.settings(continueWatching: false, streakReminder: true)])

        remote.offline = false
        await settle(store)
        XCTAssertEqual(remote.settingsCalls.count, 1)
        XCTAssertEqual(remote.settingsCalls.first?.0, false)
        XCTAssertEqual(remote.settingsCalls.first?.1, true)
    }

    func testRejectedChangeIsDroppedInsteadOfBlockingTheQueue() async {
        let item = makeItem(revision: 2)
        remote.pages = [page([item], revision: 2)]
        let store = makeStore()
        await store.refresh()
        remote.rejectAcknowledgements = true

        await store.acknowledge(item)
        await settle(store)

        let pending = await local.pending(userId: "user-a")
        XCTAssertTrue(pending.isEmpty)
    }

    func testServerResetTriggersAFullResync() async {
        remote.pages = [page([makeItem(revision: 5)], revision: 5)]
        let store = makeStore()
        await store.refresh()

        let fresh = makeItem(revision: 1)
        remote.pages = [page([], revision: 1, reset: true), page([fresh], revision: 1)]
        await store.refresh()

        XCTAssertEqual(remote.syncCursors.suffix(2).map(\.0), [5, 0])
        XCTAssertEqual(store.items.map(\.id), [fresh.id], "items of the previous account state are gone")
    }
}

// MARK: - Persistence and presentation

extension NotificationInboxStoreTests {

    func testSuccessfulReplayPersistsReadsAndDismissalsWithoutAnotherRefresh() async throws {
        let read = makeItem(revision: 1), dismissed = makeItem(revision: 2)
        remote.pages = [page([read, dismissed], revision: 2)]
        let store = makeStore()
        await store.refresh()
        try local.enqueue([.acknowledge(itemId: read.id, revision: 1), .dismiss(itemId: dismissed.id)],
                          userId: "user-a")

        await store.replayPending()

        XCTAssertEqual(store.items.map(\.id), [read.id])
        XCTAssertFalse(try XCTUnwrap(store.items.first).isUnread(readThrough: 0))
        XCTAssertEqual(store.unreadCount, 0)
        let pending = await local.pending(userId: "user-a")
        XCTAssertTrue(pending.isEmpty)
        remote.offline = true
        let restarted = makeStore()
        await restarted.start()
        XCTAssertEqual(restarted.items.map(\.id), [read.id])
        XCTAssertEqual(restarted.unreadCount, 0)
    }

    func testCompletionRollsBackIfRemovingThePendingOperationFails() async throws {
        let item = makeItem(revision: 1)
        try local.apply(page([item], revision: 1), userId: "user-a", syncedAt: clock)
        try local.enqueue([.acknowledge(itemId: item.id, revision: 1)], userId: "user-a")
        let pending = await local.pending(userId: "user-a")
        XCTAssertTrue(sqlite.execute("""
            CREATE TRIGGER fail_pending_delete BEFORE DELETE ON notification_inbox_pending
            BEGIN SELECT RAISE(ABORT, 'disk failure'); END;
        """))

        XCTAssertThrowsError(try local.complete(pending, state: state(revision: 2), userId: "user-a"))

        let rows = await local.items(userId: "user-a")
        let retained = await local.pending(userId: "user-a")
        XCTAssertEqual(rows.first?.ackedRevision, 0)
        XCTAssertEqual(retained, pending, "item state and pending removal must commit together")
    }

    func testMigrationFrom18PreservesTheInboxAndPendingOperations() async throws {
        let item = makeItem(revision: 1)
        try local.apply(page([item], revision: 1), userId: "user-a", syncedAt: clock)
        try local.enqueue([.dismiss(itemId: item.id)], userId: "user-a")
        XCTAssertTrue(sqlite.execute("ALTER TABLE notification_inbox_state DROP COLUMN counted_at"))
        XCTAssertTrue(sqlite.execute("""
            UPDATE app_metadata SET value_text = '18' WHERE key_name = 'personalization_migration_version'
        """))

        sqlite.runPersonalizationMigrations()

        let items = await local.items(userId: "user-a")
        let pending = await local.pending(userId: "user-a")
        let meta = await local.meta(userId: "user-a")
        XCTAssertEqual(items.map(\.id), [item.id])
        XCTAssertEqual(pending.map(\.operation), [.dismiss(itemId: item.id)])
        XCTAssertEqual(meta?.state.unreadCount, 1)
        try local.saveState(state(revision: 2), userId: "user-a")
        let updated = await local.meta(userId: "user-a")
        XCTAssertNotNil(updated?.state.serverTime)
    }

    func testLatePageCannotUndoCompletedOperationsOrAdvanceTheirCursor() async throws {
        let read = makeItem(revision: 1), dismissed = makeItem(revision: 2)
        let stale = page([read, dismissed], revision: 2)
        try local.apply(stale, userId: "user-a", syncedAt: clock)
        try local.enqueue([.acknowledge(itemId: read.id, revision: 1), .dismiss(itemId: dismissed.id)],
                          userId: "user-a")
        let pending = await local.pending(userId: "user-a")
        try local.complete(pending, state: state(revision: 4), userId: "user-a")
        let meta = await local.meta(userId: "user-a")
        XCTAssertEqual(meta?.cursorRevision, 2, "an operation response is not a downloaded page")

        try local.apply(stale, userId: "user-a", syncedAt: clock)
        let rows = await local.items(userId: "user-a")
        XCTAssertEqual(rows.first { $0.id == read.id }?.ackedRevision, 1)
        XCTAssertEqual(rows.first { $0.id == dismissed.id }?.dismissed, true)
        let latest = await local.meta(userId: "user-a")
        XCTAssertEqual(latest?.state.unreadCount, 0)
        XCTAssertEqual(latest?.state.revision, 4)

        let updated = makeItem(id: read.id, revision: 5, attention: 5)
        try local.apply(page([updated], revision: 5), userId: "user-a", syncedAt: clock)
        let newerRows = await local.items(userId: "user-a")
        XCTAssertTrue(try XCTUnwrap(newerRows.first { $0.id == read.id }).isUnread(readThrough: 0))
    }

    func testCountAndMarkAllIncludeUnloadedItemsButPreserveLaterArrivals() async throws {
        let all = (1...3001).map { makeItem(revision: Int64($0)) }
        remote.serverItems = Dictionary(uniqueKeysWithValues: all.map { ($0.id, $0) })
        remote.pages = stride(from: 0, to: all.count, by: 100).map { offset in
            page(Array(all[offset..<min(offset + 100, all.count)]),
                 revision: 3001, unreadCount: 3001, hasMore: offset + 100 < all.count)
        }
        let store = makeStore()
        await store.refresh()
        XCTAssertEqual(store.items.count, 3000)
        XCTAssertEqual(store.unreadCount, 3001)

        remote.offline = true
        await store.acknowledge(all[0])
        await store.acknowledge(all[0])
        XCTAssertEqual(store.unreadCount, 3000, "duplicate pending reads subtract only once")
        let restarted = makeStore()
        await restarted.start()
        XCTAssertEqual(restarted.unreadCount, 3000, "the server count and local overlay survive restart")

        remote.offline = false
        let arrival = makeItem(revision: 3002)
        remote.serverItems[arrival.id] = arrival
        remote.serverState = state(revision: 3002, unreadCount: 3002)
        let marked = await restarted.markAllRead()
        XCTAssertTrue(marked)
        XCTAssertEqual(remote.markAllThrough, [3001], "use the observed server snapshot, not the page cursor")
        XCTAssertEqual(restarted.unreadCount, 1, "the later arrival stays unread even though it is not loaded")
        await restarted.replayPending()
    }

    func testOfflineExpiryAdjustsTheServerCountOnlyOnce() async {
        let item = makeItem(revision: 1, expiresAt: clock.addingTimeInterval(60))
        remote.pages = [page([item], revision: 1, unreadCount: 2)]
        let store = makeStore()
        await store.refresh()
        remote.offline = true
        clock = clock.addingTimeInterval(120)
        await store.start()
        XCTAssertTrue(store.items.isEmpty)
        XCTAssertEqual(store.unreadCount, 1, "only the known expired item is removed from the account count")
        await store.start()
        XCTAssertEqual(store.unreadCount, 1)
    }

    func testHydrationDropsAResponseAfterPresentationWasCleared() async {
        let item = makeItem(kind: "activity_commented", revision: 1)
        remote.pages = [page([item], revision: 1)]
        let store = makeStore()
        await store.refresh()
        let started = expectation(description: "hydration started")
        var response: CheckedContinuation<[NotificationInboxSocialCard], Never>?
        remote.hydrationHandler = { _ in
            await withCheckedContinuation {
                response = $0
                started.fulfill()
            }
        }
        let request = Task { await store.hydrate([item.id]) }
        await fulfillment(of: [started], timeout: 2)
        let revision = store.presentationRevision
        store.clearSocialPresentation()
        XCTAssertGreaterThan(store.presentationRevision, revision)
        response?.resume(returning: [socialCard(item.id, preview: "private preview")])
        await request.value
        XCTAssertTrue(store.socialCards.isEmpty)
        XCTAssertTrue(store.hydrationFailed.isEmpty)
    }

    func testHydrationRequiresPresentationAvailabilityBeforeAndAfterTheRequest() async {
        let item = makeItem(kind: "activity_commented", revision: 1)
        remote.pages = [page([item], revision: 1)]
        let store = makeStore()
        await store.refresh()
        presentationAvailable = false
        await store.hydrate([item.id])
        XCTAssertEqual(remote.hydrationCalls, 0)

        presentationAvailable = true
        remote.hydrationHandler = { [unowned self] _ in
            self.presentationAvailable = false
            return [self.socialCard(item.id, preview: "private preview")]
        }
        await store.hydrate([item.id])
        XCTAssertEqual(remote.hydrationCalls, 1)
        XCTAssertTrue(store.socialCards.isEmpty)
    }

    func testRefreshRevalidatesUnchangedSocialRowsAndRemovesModeratedPreview() async {
        let item = makeItem(kind: "activity_commented", revision: 1)
        remote.pages = [page([item], revision: 1)]
        let store = makeStore()
        await store.refresh()
        remote.hydrationHandler = { [unowned self] _ in [self.socialCard(item.id, preview: "comment")] }
        await store.hydrate([item.id])
        XCTAssertEqual(store.socialCards[item.id]?.commentText, "comment")

        let revision = store.presentationRevision
        await store.refresh()
        XCTAssertGreaterThan(store.presentationRevision, revision, "the view must rerun hydration for the same ids")
        XCTAssertEqual(store.socialCards[item.id]?.commentText, "comment", "the card stays until it is revalidated")
        remote.hydrationHandler = { [unowned self] _ in [self.socialCard(item.id, preview: nil)] }
        await store.hydrate([item.id])
        XCTAssertEqual(remote.hydrationCalls, 2)
        XCTAssertEqual(store.socialCards[item.id]?.available, false)
        XCTAssertNil(store.socialCards[item.id]?.commentText)

        await store.hydrate([item.id])
        XCTAssertEqual(remote.hydrationCalls, 2, "a revalidated card is not fetched again")
    }

    func testRevalidationRemovesACardTheServerNoLongerReturns() async {
        let item = makeItem(kind: "activity_commented", revision: 1)
        remote.pages = [page([item], revision: 1)]
        let store = makeStore()
        await store.refresh()
        remote.hydrationHandler = { [unowned self] _ in [self.socialCard(item.id, preview: "comment")] }
        await store.hydrate([item.id])

        await store.refresh()
        remote.hydrationHandler = { _ in [] }
        await store.hydrate([item.id])
        XCTAssertNil(store.socialCards[item.id])
    }

    private func socialCard(_ id: UUID, preview: String?) -> NotificationInboxSocialCard {
        NotificationInboxSocialCard(id: id, available: preview != nil, post: nil, actor: nil,
                                    commentText: preview, commentParentId: nil, memberCount: nil, members: [])
    }
}

final class ActivityCommentPaginationTests: XCTestCase {
    func testDistantReplyDoesNotSkipInterveningCommentsOrAdvanceForPendingRows() {
        let activity = UUID(), author = UUID()
        func comment(_ number: Int, pending: Bool = false) -> ActivityComment {
            ActivityComment(id: UUID(), activityId: activity, userId: author, username: nil,
                            displayName: nil, avatarUrl: nil, parentId: nil, content: "\(number)",
                            isDeleted: false, createdAt: Date(timeIntervalSince1970: Double(number)),
                            likeCount: 0, likedByMe: false, isPending: pending)
        }
        let all = (1...120).map { comment($0) }
        var comments = [all[0], all[99]]
        var pagination = ActivityCommentPagination()
        pagination.merge(Array(all[..<50]), into: &comments, limit: 50)
        XCTAssertEqual(pagination.cursor?.1, all[49].id)
        XCTAssertTrue(pagination.hasMore)
        pagination.merge(Array(all[50..<100]), into: &comments, limit: 50)
        XCTAssertEqual(comments.map(\.id), all[..<100].map(\.id), "the targeted reply is not duplicated")
        let pending = comment(1000, pending: true)
        pagination.merge(Array(all[100...]) + [pending], into: &comments, limit: 50)
        XCTAssertEqual(comments.map(\.id), all.map(\.id) + [pending.id])
        XCTAssertEqual(pagination.cursor?.1, all[119].id)
        XCTAssertFalse(pagination.hasMore)
    }
}

// MARK: - Navigation

@MainActor
final class NotificationInboxNavigationTests: XCTestCase {

    override func tearDown() async throws {
        let navigation = AppNavigationManager.shared
        navigation.isOwnProfilePresented = false
        navigation.ownProfileDidDismiss()
        navigation.clearActivityLinkTarget()
        navigation.isGamificationProgressPresented = false
        try await super.tearDown()
    }

    func testAnyPushTargetWaitsForTheOwnProfileToClose() {
        let navigation = AppNavigationManager.shared
        navigation.presentOwnProfile(openingInbox: true)

        navigation.afterOwnProfile { navigation.isGamificationProgressPresented = true }
        XCTAssertFalse(navigation.isOwnProfilePresented)
        XCTAssertFalse(navigation.isGamificationProgressPresented, "nothing is presented over a closing sheet")

        navigation.ownProfileDidDismiss()
        XCTAssertTrue(navigation.isGamificationProgressPresented)

        navigation.isGamificationProgressPresented = false
        navigation.afterOwnProfile { navigation.isGamificationProgressPresented = true }
        XCTAssertTrue(navigation.isGamificationProgressPresented, "without the profile it presents at once")
    }

    func testAPostWaitsForTheOwnProfileToCloseThenOpensInSocial() {
        let navigation = AppNavigationManager.shared
        navigation.presentOwnProfile()
        let target = ActivityLinkTarget(activityId: UUID(), commentId: UUID())

        navigation.openPost(target)
        XCTAssertFalse(navigation.isOwnProfilePresented)
        XCTAssertNil(navigation.activityLinkTarget, "nothing is presented over a closing sheet")

        let social = expectation(forNotification: .navigateToSocialTab, object: nil)
        navigation.ownProfileDidDismiss()
        wait(for: [social], timeout: 1)
        XCTAssertEqual(navigation.activityLinkTarget, target)
        XCTAssertEqual(navigation.activityLinkTarget?.commentId, target.commentId)
    }

    func testDigestOpensTheInboxWithoutReadingAnything() async {
        let navigation = AppNavigationManager.shared
        navigation.handle(userInfo: ["thread_id": "digest", "notification_type": "activity_liked",
                                     "notification_id": UUID().uuidString])
        for _ in 0..<20 where !navigation.isOwnProfilePresented { await Task.yield() }
        XCTAssertTrue(navigation.isOwnProfilePresented)
        XCTAssertTrue(navigation.opensInboxInProfile)
    }
}
