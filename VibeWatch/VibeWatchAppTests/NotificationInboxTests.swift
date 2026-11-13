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
                   settings: NotificationInboxSettings? = .init(continueWatching: true, streakReminder: false)
) -> NotificationInboxState {
    NotificationInboxState(revision: revision, readThrough: readThrough, unreadCount: 0, settings: settings)
}

@MainActor
private final class FakeRemote: NotificationInboxRemote {
    var pages: [NotificationInboxPage] = []
    var offline = false
    var rejectAcknowledgements = false
    var serverState = state(revision: 0)
    private(set) var syncCursors: [(Int64, UUID?)] = []
    private(set) var acknowledged: [[(id: UUID, revision: Int64)]] = []
    private(set) var dismissed: [[UUID]] = []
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
        return pages.isEmpty
            ? NotificationInboxPage(state: serverState, items: [], hasMore: false, reset: false)
            : pages.removeFirst()
    }

    func acknowledge(_ items: [(id: UUID, revision: Int64)]) async throws -> NotificationInboxState {
        try check()
        if rejectAcknowledgements { throw SupabaseError.httpError(statusCode: 400, body: "invalid_batch") }
        acknowledged.append(items)
        return serverState
    }

    func dismiss(_ ids: [UUID]) async throws -> NotificationInboxState {
        try check()
        dismissed.append(ids)
        return serverState
    }

    func markAllRead(through revision: Int64) async throws -> NotificationInboxState {
        try check()
        markAllThrough.append(revision)
        return state(revision: serverState.revision, readThrough: revision)
    }

    func updateSettings(continueWatching: Bool?, streakReminder: Bool?) async throws -> NotificationInboxState {
        try check()
        settingsCalls.append((continueWatching, streakReminder))
        return serverState
    }

    func hydrate(_ ids: [UUID]) async throws -> [NotificationInboxSocialCard] {
        try check()
        return []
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

    func testNamesCannotInjectFormatting() {
        let name = "**evil** [link](https://x)"
        let text = NotificationInboxCopy.format("inbox.newFollower", name)
        XCTAssertTrue(String(text.characters).contains(name), "the name is shown verbatim")
        XCTAssertNil(text.runs.first { $0.link != nil }, "a name cannot create a link")
        let nameRun = text.runs.first { String(text[$0.range].characters) == name }
        XCTAssertEqual(nameRun?.inlinePresentationIntent, .stronglyEmphasized, "and keeps the template's emphasis")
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

    override func setUp() async throws {
        try await super.setUp()
        dbPath = NSTemporaryDirectory() + "vibewatch_inbox_\(UUID().uuidString).sqlite"
        sqlite = SQLiteService(dbPath: dbPath)
        local = NotificationInboxLocalStore(sqlite: sqlite)
        remote = FakeRemote()
        userId = "user-a"
    }

    override func tearDown() async throws {
        sqlite = nil
        try? FileManager.default.removeItem(atPath: dbPath)
        try await super.tearDown()
    }

    private func makeStore() -> NotificationInboxStore {
        NotificationInboxStore(remote: remote, local: local, currentUserId: { [unowned self] in self.userId })
    }

    private func page(_ items: [NotificationInboxItem], revision: Int64, readThrough: Int64 = 0,
                      hasMore: Bool = false, reset: Bool = false) -> NotificationInboxPage {
        NotificationInboxPage(state: state(revision: revision, readThrough: readThrough),
                              items: items, hasMore: hasMore, reset: reset)
    }

    private func settle(_ store: NotificationInboxStore) async {
        for _ in 0..<50 {
            await store.replayPending()
            if await local.pending(userId: "user-a").isEmpty { return }
            await Task.yield()
        }
    }

    func testRefreshPagesThroughTheCursorAndCountsUnread() async {
        let first = makeItem(revision: 1), second = makeItem(revision: 2), third = makeItem(revision: 3)
        remote.pages = [page([first, second], revision: 3, hasMore: true), page([third], revision: 3)]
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
        remote.pages = [page(Array(items[0..<100]), revision: 150, hasMore: true),
                        page(Array(items[100...]), revision: 150)]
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
        let restarted = makeStore()
        await restarted.start()
        XCTAssertTrue(restarted.items.isEmpty, "the pending dismissal still wins after a restart")

        remote.offline = false
        await settle(restarted)
        XCTAssertEqual(remote.dismissed, [[item.id]])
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

// MARK: - Navigation

@MainActor
final class NotificationInboxNavigationTests: XCTestCase {

    override func tearDown() async throws {
        let navigation = AppNavigationManager.shared
        navigation.isOwnProfilePresented = false
        navigation.ownProfileDidDismiss()
        navigation.clearActivityLinkTarget()
        try await super.tearDown()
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
