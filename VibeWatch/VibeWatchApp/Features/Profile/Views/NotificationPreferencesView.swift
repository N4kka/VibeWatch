import SwiftUI

struct NotificationPreferencesView: View {
    @Environment(\.dismiss) private var dismiss
    @StateObject private var notificationService = NotificationService.shared
    @ObservedObject private var inbox = NotificationInboxStore.shared
    @State private var preferences: NotificationPreferences = NotificationPreferencesStore.load()

    var body: some View {
        Form {
            permissionStatusSection

            // Reminders feed the inbox too, so they stay reachable without push permission.
            remindersSection

            if notificationService.notificationsEnabled {
                notificationTypesSection
                dailyLimitSection
                socialNotificationsSection
                quietHoursSection
            }

            // Email is a channel of its own: it works whether or not push is authorised, so it
            // stays visible even when the permission section is asking for the prompt.
            emailSection
        }
        .navigationTitle("notifications.title".localized)
        .navigationBarTitleDisplayMode(.inline)
        // Come AnalyticsDashboardView: sheet dal profilo, push da Impostazioni — la porta
        // dev'esserci in entrambi i casi.
        .navigationBarHidden(false)
        .navigationBarBackButtonHidden(true)
        .toolbar {
            ToolbarItem(placement: .navigationBarLeading) {
                BackCircleButton { dismiss() }
            }
        }
        .task {
            await notificationService.refreshAuthorizationStatus()
            await inbox.refresh()
        }
    }

    // MARK: - Sections

    private var permissionStatusSection: some View {
        Section {
            if notificationService.notificationsEnabled {
                HStack {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundColor(.green)
                    Text("notifications.enabled".localized)
                        .font(.subheadline)
                }
            } else {
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Image(systemName: "bell.slash.fill")
                            .foregroundColor(.orange)
                        Text("notifications.disabled".localized)
                            .font(.subheadline)
                            .fontWeight(.semibold)
                    }

                    Text("notifications.enableDescription".localized)
                        .font(.caption)
                        .foregroundColor(.secondary)

                    Button {
                        Task { _ = await notificationService.enableNotifications() }
                    } label: {
                        HStack {
                            Image(systemName: "bell.badge")
                            Text("notifications.enableButton".localized)
                        }
                        .frame(maxWidth: .infinity)
                        .padding()
                        .background(Color.accentColor)
                        .foregroundColor(.white)
                        .cornerRadius(10)
                    }
                }
                .padding(.vertical, 4)
            }
        } header: {
            Text("notifications.status".localized)
        }
    }

    private var notificationTypesSection: some View {
        Section {
            NotificationToggleRow(
                icon: "play.square.stack",
                title: "notifications.newAvailability".localized,
                subtitle: "notifications.newAvailabilityDesc".localized,
                isOn: binding(for: \.enableNewAvailability)
            )

            NotificationToggleRow(
                icon: "sparkles",
                title: "notifications.newRelease".localized,
                subtitle: "notifications.newReleaseDesc".localized,
                isOn: binding(for: \.enableNewRelease)
            )

            NotificationToggleRow(
                icon: "tv",
                title: "notifications.episodeAired".localized,
                subtitle: "notifications.episodeAiredDesc".localized,
                isOn: binding(for: \.enableEpisodeAired)
            )
        } header: {
            Text("notifications.types".localized)
        } footer: {
            Text("notifications.typesFooter".localized)
                .font(.caption)
        }
    }

    /// The account's authoritative inbox reminder choices. Each edit mirrors its push switch on
    /// the server; until the server state is known the toggles stay disabled rather than guess.
    private var remindersSection: some View {
        Section {
            NotificationToggleRow(
                icon: "arrow.counterclockwise.circle",
                title: "notifications.continueWatching".localized,
                subtitle: "notifications.continueWatchingDesc".localized,
                isOn: Binding(
                    get: { inbox.settings?.continueWatching ?? false },
                    set: { value in Task { await inbox.setContinueWatchingReminder(value) } }
                )
            )
            .disabled(inbox.settings == nil)

            NotificationToggleRow(
                icon: "flame",
                title: "notifications.streakReminder".localized,
                subtitle: "notifications.streakReminderDesc".localized,
                isOn: Binding(
                    get: { inbox.settings?.streakReminder ?? false },
                    set: { value in Task { await inbox.setStreakReminder(value) } }
                )
            )
            .disabled(inbox.settings == nil)
        } header: {
            Text("notifications.reminders".localized)
        } footer: {
            Text("notifications.remindersFooter".localized)
                .font(.caption)
        }
    }

    // Il tetto giornaliero non è più una costante del server: tre preset, dove "Essential" è il
    // comportamento storico (2 al giorno, il resto raccolto in un digest) e "Everything" toglie
    // del tutto il digest, così ogni notifica conserva il proprio deep link.
    private var dailyLimitSection: some View {
        Section {
            Picker(selection: Binding(
                get: { preferences.dailyCap },
                set: { preferences.dailyCap = $0; persist() }
            )) {
                ForEach(DailyNotificationCap.allCases, id: \.self) { cap in
                    Text(cap.titleKey.localized).tag(cap)
                }
            } label: {
                EmptyView()
            }
            .pickerStyle(.segmented)
        } header: {
            Text("notifications.dailyLimit".localized)
        } footer: {
            Text(preferences.dailyCap.footerKey.localized)
                .font(.caption)
        }
    }

    private var emailSection: some View {
        Section {
            NotificationToggleRow(
                icon: "envelope",
                title: "notifications.emailDigest".localized,
                subtitle: "notifications.emailDigestDesc".localized,
                isOn: binding(for: \.enableEmailDigest)
            )

            NotificationToggleRow(
                icon: "calendar",
                title: "notifications.weeklyRecap".localized,
                subtitle: "notifications.weeklyRecapDesc".localized,
                isOn: binding(for: \.enableWeeklyRecap)
            )
        } header: {
            Text("notifications.email".localized)
        } footer: {
            Text("notifications.emailFooter".localized)
                .font(.caption)
        }
    }

    // Social feed M2: gli interruttori delle notifiche sociali. Stessa strada delle altre
    // preferenze — binding ottimistico su UserDefaults + upsert su Supabase in persist() —
    // così il backend (process-notifications) le rispetta senza un percorso nuovo da testare.
    private var socialNotificationsSection: some View {
        Section {
            NotificationToggleRow(
                icon: "person.badge.plus",
                title: "notifications.newFollower".localized,
                subtitle: "notifications.newFollowerDesc".localized,
                isOn: binding(for: \.enableNewFollower)
            )

            NotificationToggleRow(
                icon: "heart",
                title: "notifications.activityLiked".localized,
                subtitle: "notifications.activityLikedDesc".localized,
                isOn: binding(for: \.enableActivityLiked)
            )

            NotificationToggleRow(
                icon: "bubble.left",
                title: "notifications.activityCommented".localized,
                subtitle: "notifications.activityCommentedDesc".localized,
                isOn: binding(for: \.enableActivityCommented)
            )
        } header: {
            Text("notifications.social".localized)
        } footer: {
            Text("notifications.socialFooter".localized)
                .font(.caption)
        }
    }

    private var quietHoursSection: some View {
        Section {
            Picker("notifications.startTime".localized, selection: Binding(
                get: { preferences.quietHoursStart },
                set: { preferences.quietHoursStart = $0; persist() }
            )) {
                ForEach(0..<24) { hour in
                    Text(formatHour(hour)).tag(hour)
                }
            }

            Picker("notifications.endTime".localized, selection: Binding(
                get: { preferences.quietHoursEnd },
                set: { preferences.quietHoursEnd = $0; persist() }
            )) {
                ForEach(0..<24) { hour in
                    Text(formatHour(hour)).tag(hour)
                }
            }
        } header: {
            Text("notifications.quietHours".localized)
        } footer: {
            Text("notifications.quietHoursDesc".localized)
                .font(.caption)
        }
    }

    // MARK: - Helpers

    private func binding(for keyPath: WritableKeyPath<NotificationPreferences, Bool>) -> Binding<Bool> {
        Binding(
            get: { preferences[keyPath: keyPath] },
            set: { preferences[keyPath: keyPath] = $0; persist() }
        )
    }

    private func persist() {
        NotificationPreferencesStore.save(preferences)
        Task {
            await NotificationService.shared.syncPreferencesToSupabase(preferences)
        }
    }

    private func formatHour(_ hour: Int) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "h a"
        let date = Calendar.current.date(bySettingHour: hour, minute: 0, second: 0, of: Date())!
        return formatter.string(from: date)
    }

}

// MARK: - Notification Toggle Row

struct NotificationToggleRow: View {
    let icon: String
    let title: String
    let subtitle: String
    @Binding var isOn: Bool

    var body: some View {
        Toggle(isOn: $isOn) {
            HStack(spacing: 12) {
                Image(systemName: icon)
                    .font(.title2)
                    .foregroundColor(.accentColor)
                    .frame(width: 30)

                VStack(alignment: .leading, spacing: 4) {
                    Text(title)
                        .font(.subheadline)
                        .fontWeight(.medium)

                    Text(subtitle)
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .toggleStyle(SwitchToggleStyle(tint: .accentColor))
    }
}

// MARK: - Preview

#Preview {
    NavigationView {
        NotificationPreferencesView()
    }
}
