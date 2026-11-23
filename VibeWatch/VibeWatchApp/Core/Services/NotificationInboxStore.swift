import Combine
import Foundation
import UIKit

/// The account's notification inbox on this device.
///
/// The server owns content and revisions; this store mirrors generic metadata in SQLite, applies
/// read/dismiss/settings changes immediately through durable pending operations, and replays
/// them when the network allows. Social presentation (names, avatars, comment text) is hydrated
/// online into memory only and cleared on background, connectivity loss and logout.
@MainActor
final class NotificationInboxStore: ObservableObject {
    static let shared = NotificationInboxStore()

    enum Phase: Equatable {
        case idle
        case loading
        case loaded
        case failed
        /// The backend does not expose the inbox yet: retryable, never an empty inbox.
        case unavailable
    }

    /// Listed items: visible, not dismissed, not expired, with pending operations applied.
    @Published private(set) var items: [NotificationInboxItem] = []
    /// `nil` while unknown: a failed first fetch must not look like a confirmed zero.
    @Published private(set) var unreadCount: Int?
    @Published private(set) var phase: Phase = .idle
    /// Cached content is on screen but the latest refresh failed.
    @Published private(set) var refreshFailed = false
    @Published private(set) var settings: NotificationInboxSettings?
    @Published private(set) var socialCards: [UUID: NotificationInboxSocialCard] = [:]
    @Published private(set) var hydrationFailed: Set<UUID> = []
    @Published private(set) var presentationRevision = 0
    /// Title posters keyed `"type:id"`, from the device's own catalog copies.
    @Published private(set) var posterPaths: [String: String] = [:]

    private static let pageSize = 100
    private static let maxPagesPerRefresh = 30
    private static let operationBatch = 100
    private static let hydrationBatch = 50
    private static let retention: TimeInterval = 90 * 24 * 60 * 60

    private let remote: NotificationInboxRemote
    private let local: NotificationInboxLocalStore
    private let currentUserId: @MainActor () -> String?
    private let now: () -> Date
    private let canHydrate: @MainActor () -> Bool

    /// Account-wide read watermark from the server; items at or below it are read.
    @Published private(set) var readThrough: Int64 = 0

    private var mirror: [NotificationInboxItem] = []
    /// Cards shown until a refresh's revalidation replaces or removes them.
    private var staleCards: Set<UUID> = []
    /// Title keys already looked up locally, found or not.
    private var posterKeysLookedUp: Set<String> = []
    private var snapshotRevision: Int64 = 0
    /// Bumped at logout so late responses cannot populate another account.
    private var generation = 0
    private var activatedUserId: String?
    private var refreshTask: Task<Void, Never>?
    private var isReplaying = false
    private var observers: [AnyCancellable] = []

    init(remote: NotificationInboxRemote? = nil,
         local: NotificationInboxLocalStore? = nil,
         currentUserId: @escaping @MainActor () -> String? = { SupabaseService.shared.currentUser?.id.lowercased() },
         now: @escaping () -> Date = Date.init,
         canHydrate: @escaping @MainActor () -> Bool = {
             NetworkMonitor.shared.isConnected && UIApplication.shared.applicationState == .active
         }) {
        self.remote = remote ?? LiveNotificationInboxRemote()
        self.local = local ?? NotificationInboxLocalStore()
        self.currentUserId = currentUserId
        self.now = now
        self.canHydrate = canHydrate

        NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)
            .sink { [weak self] _ in self?.clearSocialPresentation() }
            .store(in: &observers)
        NetworkMonitor.shared.$isConnected
            .removeDuplicates()
            .filter { !$0 }
            .sink { [weak self] _ in self?.clearSocialPresentation() }
            .store(in: &observers)
    }

    // MARK: - Lifecycle

    /// Launch, sign-in and foreground: the cached copy first, then the server. The first call per
    /// account activates the inbox, which is what makes earlier history read.
    func start() async {
        guard let userId = currentUserId() else { return }
        await reloadFromLocal(userId: userId, generation: generation)
        await refresh()
    }

    /// Coalesces overlapping triggers into the refresh already in flight.
    func refresh() async {
        if let refreshTask {
            await refreshTask.value
            return
        }
        let task = Task { await performRefresh() }
        refreshTask = task
        await task.value
        refreshTask = nil
    }

    /// Logout: forget everything account-specific and invalidate requests in flight.
    func reset() {
        generation += 1
        refreshTask?.cancel()
        refreshTask = nil
        activatedUserId = nil
        mirror = []
        readThrough = 0
        snapshotRevision = 0
        items = []
        unreadCount = nil
        phase = .idle
        refreshFailed = false
        settings = nil
        posterPaths = [:]
        posterKeysLookedUp = []
        clearSocialPresentation()
    }

    func clearSocialPresentation() {
        presentationRevision += 1
        socialCards = [:]
        staleCards = []
        hydrationFailed = []
    }

    /// Moderation may have changed since the cards were fetched: refetch them, but keep showing
    /// them until the answer arrives so the list does not flash generic text.
    private func revalidateSocialPresentation() {
        presentationRevision += 1
        staleCards = Set(socialCards.keys)
    }

    // MARK: - User actions

    /// A deliberate open reads exactly the revision the person saw.
    func acknowledge(_ item: NotificationInboxItem) async {
        await acknowledge(itemId: item.id, revision: item.attentionRevision)
    }

    /// A tapped single push reads only the revision it represented, never later activity.
    func acknowledge(itemId: UUID, revision: Int64) async {
        await perform([.acknowledge(itemId: itemId, revision: revision)])
    }

    /// `true` once the dismissal is durable on the device; the caller confirms only then.
    @discardableResult
    func dismiss(_ item: NotificationInboxItem) async -> Bool {
        await perform([.dismiss(itemId: item.id)])
    }

    /// Online: a server snapshot that also covers rows never loaded here. Offline: only what this
    /// device has synchronized, replayed later as individual acknowledgements.
    @discardableResult
    func markAllRead() async -> Bool {
        guard let userId = currentUserId() else { return false }
        let gen = generation
        if NetworkMonitor.shared.isConnected {
            do {
                let state = try await remote.markAllRead(through: snapshotRevision)
                guard gen == generation else { return false }
                try local.saveState(state, userId: userId)
                await reloadFromLocal(userId: userId, generation: gen)
                return true
            } catch {
                Logger.warning("[NotificationInbox] Online mark-all failed, kept local: \(error.localizedDescription)")
            }
        }
        let date = now()
        let unread = mirror.filter { !$0.isExpired(now: date) && $0.isUnread(readThrough: readThrough) }
        return await perform(unread.map { .acknowledge(itemId: $0.id, revision: $0.attentionRevision) })
    }

    func setContinueWatchingReminder(_ enabled: Bool) async {
        await perform([.settings(continueWatching: enabled, streakReminder: nil)])
    }

    func setStreakReminder(_ enabled: Bool) async {
        await perform([.settings(continueWatching: nil, streakReminder: enabled)])
    }

    /// Fetches social presentation for the given items, online, in bounded batches.
    func hydrate(_ ids: [UUID]) async {
        guard canHydrate(), currentUserId() != nil, !Task.isCancelled else { return }
        let gen = generation
        let presentation = presentationRevision
        let socialIds = Set(mirror.filter { $0.kind?.isSocial == true }.map(\.id))
        let needed = ids.filter { socialIds.contains($0) && (socialCards[$0] == nil || staleCards.contains($0)) }
        for start in stride(from: 0, to: needed.count, by: Self.hydrationBatch) {
            guard presentation == presentationRevision, canHydrate(), !Task.isCancelled else { return }
            let chunk = Array(needed[start..<min(start + Self.hydrationBatch, needed.count)])
            do {
                let cards = try await remote.hydrate(chunk)
                guard gen == generation, presentation == presentationRevision,
                      canHydrate(), !Task.isCancelled else { return }
                // A requested id missing from the answer is no longer eligible for a card.
                let fresh = Dictionary(cards.map { ($0.id, $0) }) { _, last in last }
                for id in chunk { socialCards[id] = fresh[id] }
                staleCards.subtract(chunk)
                hydrationFailed.subtract(chunk)
            } catch {
                guard gen == generation, presentation == presentationRevision,
                      canHydrate(), !Task.isCancelled else { return }
                hydrationFailed.formUnion(chunk)
            }
        }
    }

    func item(id: UUID) -> NotificationInboxItem? {
        mirror.first { $0.id == id }
    }

    // MARK: - Pending operations

    @discardableResult
    private func perform(_ operations: [NotificationInboxPendingOperation]) async -> Bool {
        guard let userId = currentUserId(), !operations.isEmpty else { return false }
        let gen = generation
        do {
            try local.enqueue(operations, userId: userId, now: now())
        } catch {
            Logger.error("[NotificationInbox] Pending change not stored: \(error.localizedDescription)")
            return false
        }
        await reloadFromLocal(userId: userId, generation: gen)
        Task { await replayPending() }
        return true
    }

    /// Replays durable operations in batches. Network problems leave them queued; a request the
    /// server rejects on its merits is dropped and reported once.
    func replayPending() async {
        guard !isReplaying, let userId = currentUserId() else { return }
        isReplaying = true
        defer { isReplaying = false }
        let gen = generation

        let pending = await local.pending(userId: userId)
        var rejected = false
        var stateChanged = false

        func send(_ batch: [NotificationInboxLocalStore.Pending],
                  _ call: () async throws -> NotificationInboxState) async -> Bool {
            do {
                let state = try await call()
                guard gen == generation else { return false }
                try local.complete(batch, state: state, userId: userId)
                stateChanged = true
                return true
            } catch {
                guard gen == generation else { return false }
                if LiveNotificationInboxRemote.isPermanentRejection(error) {
                    local.remove(batch.map(\.opId))
                    rejected = true
                    return true
                }
                return false
            }
        }

        let settings = pending.filter { if case .settings = $0.operation { return true }; return false }
        for op in settings {
            guard case .settings(let continueWatching, let streak) = op.operation else { continue }
            guard await send([op], {
                try await remote.updateSettings(continueWatching: continueWatching, streakReminder: streak)
            }) else { return await finishReplay(userId: userId, gen: gen, changed: stateChanged) }
        }

        let dismissals = pending.filter { if case .dismiss = $0.operation { return true }; return false }
        for start in stride(from: 0, to: dismissals.count, by: Self.operationBatch) {
            let batch = Array(dismissals[start..<min(start + Self.operationBatch, dismissals.count)])
            let ids = batch.compactMap { op -> UUID? in
                if case .dismiss(let id) = op.operation { return id }
                return nil
            }
            guard await send(batch, { try await remote.dismiss(ids) }) else {
                return await finishReplay(userId: userId, gen: gen, changed: stateChanged)
            }
        }

        let acks = pending.filter { if case .acknowledge = $0.operation { return true }; return false }
        for start in stride(from: 0, to: acks.count, by: Self.operationBatch) {
            let batch = Array(acks[start..<min(start + Self.operationBatch, acks.count)])
            let entries = batch.compactMap { op -> (id: UUID, revision: Int64)? in
                if case .acknowledge(let id, let revision) = op.operation { return (id, revision) }
                return nil
            }
            guard await send(batch, { try await remote.acknowledge(entries) }) else {
                return await finishReplay(userId: userId, gen: gen, changed: stateChanged)
            }
        }

        if rejected {
            ToastCenter.shared.show(error: "inbox.error.changeRejected".localized)
        }
        await finishReplay(userId: userId, gen: gen, changed: stateChanged || rejected)
    }

    private func finishReplay(userId: String, gen: Int, changed: Bool) async {
        guard changed, gen == generation else { return }
        await reloadFromLocal(userId: userId, generation: gen)
    }

    // MARK: - Refresh

    private func performRefresh() async {
        guard let userId = currentUserId() else { return }
        let gen = generation
        defer { if gen == generation { revalidateSocialPresentation() } }
        if phase != .loaded { phase = .loading }

        await replayPending()

        do {
            if activatedUserId != userId {
                let state = try await remote.activate(timezone: TimeZone.current.identifier)
                guard gen == generation else { return }
                try local.saveState(state, userId: userId)
                activatedUserId = userId
            }

            var meta = await local.meta(userId: userId)
            if let syncedAt = meta?.syncedAt, now().timeIntervalSince(syncedAt) > Self.retention {
                try local.resetItems(userId: userId)
                meta = await local.meta(userId: userId)
            }

            var cursor = (revision: meta?.cursorRevision ?? 0, id: meta?.cursorId)
            var didReset = false
            for _ in 0..<Self.maxPagesPerRefresh {
                let page = try await remote.sync(afterRevision: cursor.revision, afterId: cursor.id,
                                                 limit: Self.pageSize)
                guard gen == generation else { return }
                if page.reset && !didReset {
                    didReset = true
                    try local.resetItems(userId: userId)
                    cursor = (0, nil)
                    continue
                }
                try local.apply(page, userId: userId, syncedAt: now())
                if let last = page.items.last { cursor = (last.revision, last.id) }
                if !page.hasMore { break }
            }

            local.purgeExpired(userId: userId, now: now())
            await reloadFromLocal(userId: userId, generation: gen)
            refreshFailed = false
            phase = .loaded
        } catch {
            guard gen == generation else { return }
            Logger.warning("[NotificationInbox] Refresh failed: \(error.localizedDescription)")
            refreshFailed = true
            if case SupabaseError.httpError(404, _) = error, mirror.isEmpty {
                phase = .unavailable
            } else {
                phase = mirror.isEmpty && unreadCount == nil ? .failed : .loaded
            }
        }
    }

    private func reloadFromLocal(userId: String, generation gen: Int) async {
        let stored = await local.items(userId: userId)
        let meta = await local.meta(userId: userId)
        let pending = await local.pending(userId: userId)
        guard gen == generation, currentUserId() == userId else { return }

        var overlaid = Dictionary(uniqueKeysWithValues: stored.map { ($0.id, $0) })
        var pendingSettings = (continueWatching: Bool?.none, streakReminder: Bool?.none)
        for op in pending {
            switch op.operation {
            case .acknowledge(let id, let revision):
                if var item = overlaid[id] {
                    item.ackedRevision = max(item.ackedRevision, min(revision, item.attentionRevision))
                    overlaid[id] = item
                }
            case .dismiss(let id):
                overlaid[id]?.dismissed = true
            case .settings(let continueWatching, let streak):
                pendingSettings = (continueWatching ?? pendingSettings.continueWatching,
                                   streak ?? pendingSettings.streakReminder)
            }
        }

        let date = now()
        mirror = Array(overlaid.values)
        readThrough = meta?.state.readThrough ?? 0
        snapshotRevision = meta?.state.revision ?? 0
        items = mirror.filter { $0.isListed(now: date) }
        let unseen = items.filter {
            $0.kind?.isSocial == false && $0.posterKey.map { !posterKeysLookedUp.contains($0) } == true
        }
        if !unseen.isEmpty {
            let posters = await local.posterPaths(for: unseen)
            guard gen == generation else { return }
            posterKeysLookedUp.formUnion(unseen.compactMap(\.posterKey))
            posterPaths.merge(posters) { _, new in new }
        }
        let localUnread = mirror.filter {
            !$0.isExpired(now: date) && $0.isUnread(readThrough: readThrough)
        }.count
        if let meta {
            let countedAt = meta.state.serverTime ?? meta.syncedAt ?? date
            let mirroredUnread = stored.filter {
                !$0.isExpired(now: countedAt) && $0.isUnread(readThrough: readThrough)
            }.count
            unreadCount = max(0, meta.state.unreadCount + localUnread - mirroredUnread)
        } else {
            unreadCount = nil
        }
        if let base = meta?.state.settings {
            settings = NotificationInboxSettings(
                continueWatching: pendingSettings.continueWatching ?? base.continueWatching,
                streakReminder: pendingSettings.streakReminder ?? base.streakReminder)
        } else {
            settings = nil
        }
        if phase == .idle, meta != nil { phase = .loaded }
    }
}
