import SwiftUI
import UIKit

/// The account's notification inbox, inside the own-profile navigation.
///
/// Opening or scrolling never marks anything read: only a tap on an item, or Mark all as read.
/// Swipe deletes from the inbox only; the underlying event and title subscriptions stay.
struct NotificationInboxView: View {
    let onSignIn: () -> Void

    @EnvironmentObject private var appState: AppState
    @ObservedObject private var store = NotificationInboxStore.shared
    @ObservedObject private var network = NetworkMonitor.shared
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    @State private var mediaTarget: InboxMediaTarget?
    @State private var followerTarget: InboxFollowerTarget?
    @State private var importTarget: InboxImportTarget?
    @State private var showGamification = false
    @State private var visibleSocialIds: Set<UUID> = []
    @State private var confirmsClearAll = false
    @State private var now = Date()

    private static let refreshInterval: Duration = .seconds(60)

    var body: some View {
        ZStack {
            Color.theme.background.ignoresSafeArea()
            content
        }
        .navigationTitle("inbox.title".localized)
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(true)
        .toolbar {
            ToolbarItem(placement: .navigationBarLeading) {
                BackCircleButton { dismiss() }
            }
            if showsMarkAll && !dynamicTypeSize.isAccessibilitySize {
                ToolbarItem(placement: .navigationBarTrailing) { markAllButton.buttonStyle(.plain) }
            }
        }
        .task {
            guard appState.isAuthenticated else { return }
            await store.refresh()
            now = Date()
            // Count refresh while the inbox is on screen, online and the app is active.
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.refreshInterval)
                guard !Task.isCancelled, scenePhase == .active, network.isConnected else { continue }
                await store.refresh()
                now = Date()
            }
        }
        .task(id: InboxHydrationRequest(
            ids: visibleSocialIds, revision: store.presentationRevision,
            available: network.isConnected && scenePhase == .active)) {
            guard network.isConnected, scenePhase == .active, !visibleSocialIds.isEmpty else { return }
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            await store.hydrate(Array(visibleSocialIds))
        }
        .navigationDestination(item: $mediaTarget) { target in
            if target.type == "movie" {
                MovieDetailView(movieId: target.id)
            } else {
                TVShowDetailView(tvShowId: target.id)
            }
        }
        .navigationDestination(item: $followerTarget) { target in
            PublicProfileView(userId: target.id)
        }
        .sheet(isPresented: $showGamification) {
            GamificationProgressView(gamificationService: GamificationService.shared)
        }
        .sheet(item: $importTarget) { target in
            ImportView(resultJobId: target.jobId)
        }
    }

    // MARK: - States

    @ViewBuilder
    private var content: some View {
        if !appState.isAuthenticated {
            message(icon: "bell", title: "inbox.signIn.title", body: "inbox.signIn.message",
                    action: ("inbox.signIn.button", onSignIn))
        } else if store.items.isEmpty {
            switch store.phase {
            case .idle, .loading:
                skeleton
            case .failed:
                message(icon: "wifi.exclamationmark", title: "inbox.loadFailed", body: nil,
                        action: ("common.retry", { Task { await store.refresh() } }))
            case .unavailable:
                message(icon: "bell.slash", title: "inbox.unavailable", body: nil,
                        action: ("common.retry", { Task { await store.refresh() } }))
            case .loaded:
                message(icon: "bell", title: "inbox.empty.title", body: "inbox.empty.message", action: nil)
                    .refreshable { await store.refresh() }
            }
        } else {
            list
        }
    }

    private var list: some View {
        List {
            if store.refreshFailed {
                Text("inbox.refreshFailed".localized)
                    .font(.footnote)
                    .foregroundColor(.theme.textSecondary)
                    .inboxRow()
            }
            if showsMarkAll && dynamicTypeSize.isAccessibilitySize {
                markAllButton.buttonStyle(.plain).toolbarGlass().inboxRow()
            }
            HStack {
                Spacer()
                Button(role: .destructive) { confirmsClearAll = true } label: {
                    Text("inbox.clearAll".localized)
                        .font(.subheadline.weight(.semibold))
                        .foregroundColor(.red)
                        .frame(minHeight: 44)
                        .toolbarGlass()
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
            }
            .inboxRow()
            ForEach(NotificationInboxSection.group(store.items, now: now, calendar: .current), id: \.section) { group in
                Section {
                    ForEach(group.items) { item in
                        row(item)
                    }
                } header: {
                    Text(group.section.titleKey.localized.uppercased(with: LocalizationManager.shared.appLocale))
                        .font(.footnote.weight(.semibold))
                        .foregroundColor(.theme.textSecondary)
                        .accessibilityAddTraits(.isHeader)
                }
            }
            VStack(spacing: 4) {
                Text("inbox.swipeHint".localized)
                Text("inbox.retention".localized)
            }
            .font(.footnote)
            .foregroundColor(.theme.textSecondary)
            .frame(maxWidth: .infinity)
            .multilineTextAlignment(.center)
            .padding(.vertical, 12)
            .inboxRow()
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .refreshable {
            await store.refresh()
            now = Date()
        }
        .confirmationDialog("inbox.clearAll.title".localized, isPresented: $confirmsClearAll,
                            titleVisibility: .visible) {
            Button("inbox.clearAll".localized, role: .destructive) { clearAll() }
            Button("common.cancel".localized, role: .cancel) {}
        } message: {
            Text("inbox.clearAll.message".localized)
        }
    }

    private func row(_ item: NotificationInboxItem) -> some View {
        let isUnread = item.isUnread(readThrough: store.readThrough)
        return Button { open(item) } label: {
            NotificationInboxRow(
                item: item,
                card: store.socialCards[item.id],
                posterPath: item.mediaKey.flatMap { store.posterPaths[$0] },
                title: item.mediaKey.flatMap { store.localizedTitles[$0] },
                isUnread: isUnread,
                now: now)
        }
        .buttonStyle(.plain)
        .inboxRow()
        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
            Button(role: .destructive) { remove(item) } label: {
                Label("common.delete".localized, systemImage: "trash")
            }
        }
        .swipeActions(edge: .leading, allowsFullSwipe: true) {
            Button {
                Task {
                    if isUnread { await store.acknowledge(item) } else { await store.markUnread(item) }
                }
            } label: {
                Label(isUnread ? "inbox.markRead".localized : "inbox.markUnread".localized,
                      systemImage: isUnread ? "envelope.open" : "envelope.badge")
            }
            .tint(.theme.accentOrange)
        }
        .onAppear { if item.kind?.isSocial == true { visibleSocialIds.insert(item.id) } }
        .onDisappear { visibleSocialIds.remove(item.id) }
    }

    private var skeleton: some View {
        VStack(spacing: 10) {
            ForEach(0..<4, id: \.self) { _ in
                HStack(spacing: 12) {
                    Circle().frame(width: 44, height: 44)
                    VStack(alignment: .leading, spacing: 8) {
                        RoundedRectangle(cornerRadius: 4).frame(height: 12)
                        RoundedRectangle(cornerRadius: 4).frame(width: 120, height: 10)
                    }
                }
                .foregroundColor(Color.white.opacity(0.08))
                .padding(14)
                .background(RoundedRectangle(cornerRadius: 20, style: .continuous).fill(Color.theme.cardBackground))
            }
            Spacer()
        }
        .padding(.horizontal, 16)
        .padding(.top, 12)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text("inbox.loading".localized))
    }

    private func message(icon: String, title: String, body: String?,
                         action: (key: String, run: () -> Void)?) -> some View {
        ScrollView {
            VStack(spacing: 12) {
                Image(systemName: icon)
                    .font(.system(size: 40))
                    .foregroundColor(.theme.textSecondary.opacity(0.6))
                    .accessibilityHidden(true)
                Text(title.localized)
                    .font(.headline)
                    .foregroundColor(.theme.textPrimary)
                    .multilineTextAlignment(.center)
                if let body {
                    Text(body.localized)
                        .font(.subheadline)
                        .foregroundColor(.theme.textSecondary)
                        .multilineTextAlignment(.center)
                }
                if let action {
                    Button(action.key.localized, action: action.run)
                        .font(.subheadline.weight(.semibold))
                        .foregroundColor(.theme.accentOrange)
                        .frame(minHeight: 44)
                }
            }
            .padding(.horizontal, 32)
            .padding(.top, 80)
            .frame(maxWidth: .infinity)
        }
    }

    private var markAllButton: some View {
        Button {
            let count = store.unreadCount ?? 0
            let online = network.isConnected
            Task {
                guard await store.markAllRead() else { return }
                AnalyticsService.shared.track(.notificationInboxMarkedAllRead(unreadCount: count, online: online))
                UIAccessibility.post(notification: .announcement, argument: "inbox.markedAllRead".localized)
            }
        } label: {
            Text("inbox.markAllRead".localized)
                .font(.subheadline.weight(.semibold))
                .foregroundColor(.theme.accentOrange)
                .frame(minHeight: 44)
        }
    }

    private var showsMarkAll: Bool { (store.unreadCount ?? 0) > 0 }

    // MARK: - Actions

    /// The acknowledgement is deliberate: a target that later fails to open does not undo it.
    private func open(_ item: NotificationInboxItem) {
        Task { await store.acknowledge(item) }
        AnalyticsService.shared.track(.notificationInboxItemOpened(
            notificationType: item.kindRawValue, source: "inbox"))

        switch NotificationInboxDestination.of(item) {
        case .media(let type, let id):
            mediaTarget = InboxMediaTarget(type: type, id: id)
            report(item, "opened")
        case .post(let activityId, let commentId):
            AppNavigationManager.shared.openPost(ActivityLinkTarget(activityId: activityId, commentId: commentId))
            report(item, "opened")
        case .follower(let itemId):
            if let actor = store.socialCards[itemId]?.actor {
                followerTarget = InboxFollowerTarget(id: actor.id)
                report(item, "opened")
            } else if store.socialCards[itemId] != nil {
                ToastCenter.shared.show(error: "inbox.follower.unavailable".localized)
                report(item, "unavailable")
            } else {
                ToastCenter.shared.show(error: "inbox.openFailed".localized)
                report(item, "failed")
            }
        case .gamification:
            showGamification = true
            report(item, "opened")
        case .importResult(let jobId):
            importTarget = InboxImportTarget(jobId: jobId)
            report(item, "opened")
        case .none:
            if item.kind == .newFollower {
                ToastCenter.shared.show(error: "inbox.newFollower.legacyDetail".localized)
            }
            report(item, "unavailable")
        }
    }

    private func report(_ item: NotificationInboxItem, _ result: String) {
        AnalyticsService.shared.track(.notificationInboxNavigationResult(
            notificationType: item.kindRawValue, result: result))
    }

    private func clearAll() {
        Task {
            if await store.clearAll() {
                ToastCenter.shared.show(success: "inbox.clearedAll".localized)
            } else {
                ToastCenter.shared.show(error: "inbox.error.clearFailed".localized)
            }
        }
    }

    private func remove(_ item: NotificationInboxItem) {
        Task {
            if await store.dismiss(item) {
                ToastCenter.shared.show(success: "inbox.dismissed".localized)
                AnalyticsService.shared.track(.notificationInboxItemDismissed(notificationType: item.kindRawValue))
            } else {
                ToastCenter.shared.show(error: "inbox.error.dismissFailed".localized)
            }
        }
    }
}

// MARK: - Targets

private struct InboxHydrationRequest: Equatable {
    let ids: Set<UUID>
    let revision: Int
    let available: Bool
}

private struct InboxMediaTarget: Identifiable, Hashable {
    let type: String
    let id: Int
}

private struct InboxFollowerTarget: Identifiable, Hashable {
    let id: UUID
}

private struct InboxImportTarget: Identifiable {
    let jobId: UUID?
    var id: String { jobId?.uuidString ?? "overview" }
}

private extension View {
    /// The glass the system draws around toolbar buttons, for the same buttons inside the list.
    /// Before iOS 26 the toolbar draws none, so neither does this.
    @ViewBuilder
    func toolbarGlass() -> some View {
        let capsule = padding(.horizontal, 16)
        if #available(iOS 26.0, *) {
            capsule.glassEffect(.regular.interactive(), in: .capsule)
        } else {
            capsule
        }
    }

    /// Transparent native rows: the card draws itself, the List keeps swipe and VoiceOver actions.
    func inboxRow() -> some View {
        listRowBackground(Color.clear)
            .listRowSeparator(.hidden)
            .listRowInsets(EdgeInsets(top: 5, leading: 16, bottom: 5, trailing: 16))
    }
}
