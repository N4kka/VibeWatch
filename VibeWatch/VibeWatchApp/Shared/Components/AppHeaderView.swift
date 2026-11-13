import SwiftUI

struct AppHeaderView: View {
    let onSearchTap: () -> Void
    let onProfileTap: () -> Void
    let avatarURL: String?

    @ObservedObject private var gamificationService = GamificationService.shared
    @ObservedObject private var inbox = NotificationInboxStore.shared
    @State private var showGamificationProgress = false

    var body: some View {
        HStack(spacing: 16) {
            HStack(spacing: 8) {
                Image("logo_56x56")
                    .font(.system(size: 24, weight: .bold))
                    .foregroundColor(.theme.accentOrange)

                Text("discovery.vibeWatch".localized)
                    .font(.system(size: 16, weight: .bold))
                    .foregroundColor(.theme.textPrimary)
                    .layoutPriority(1)
                    .minimumScaleFactor(0.8)
            }

            Spacer()

            HStack(spacing: 12) {
                Button(action: onSearchTap) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 18, weight: .medium))
                        .foregroundColor(.theme.textPrimary)
                        .frame(width: 40, height: 40)
                        .background(Color.white.opacity(0.1))
                        .clipShape(Circle())
                }

                Button { showGamificationProgress = true } label: {
                    HStack(spacing: 5) {
                        Text(String(format: "gamification.levelShort".localized, gamificationService.userState.currentLevel))
                            .foregroundColor(.theme.accentOrange)

                        Text("·")
                            .foregroundColor(.theme.textSecondary)

                        Text("\(gamificationService.userState.currentStreak)")
                            .foregroundColor(.theme.textSecondary)
                    }
                    .font(.system(size: 13, weight: .bold))
                    .padding(.horizontal, 12)
                    .frame(height: 40)
                    .background(Color.theme.accentOrange.opacity(0.1))
                    .clipShape(Capsule())
                    .overlay {
                        Capsule()
                            .stroke(Color.theme.accentOrange.opacity(0.55), lineWidth: 1)
                    }
                }
                .buttonStyle(.plain)
                .accessibilityLabel(
                    Text(
                        "\("gamification.level".localized) \(gamificationService.userState.currentLevel), "
                        + "\(gamificationService.userState.currentStreak) \("gamification.dayStreak".localized)"
                    )
                )

                Button(action: onProfileTap) {
                    avatar
                        .overlay(alignment: .topTrailing) {
                            if hasUnread {
                                Circle()
                                    .fill(Color.theme.accentOrange)
                                    .frame(width: 10, height: 10)
                                    .overlay(Circle().stroke(Color.theme.navigationBackground, lineWidth: 2))
                                    .offset(x: 2, y: -2)
                            }
                        }
                }
                .accessibilityLabel(Text("tab.profile".localized))
                .accessibilityValue(hasUnread ? Text("inbox.a11y.hasUnread".localized) : Text(""))
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
        .background {
            Color.theme.navigationBackground
                .ignoresSafeArea()
                .shadow(color: .black.opacity(0.1), radius: 10, y: 5)
        }
        .sheet(isPresented: $showGamificationProgress) {
            GamificationProgressView(gamificationService: gamificationService)
        }
    }

    private var hasUnread: Bool { (inbox.unreadCount ?? 0) > 0 }

    @ViewBuilder
    private var avatar: some View {
        if let avatarURL = avatarURL, let url = URL(string: avatarURL) {
            CachedAsyncImage(url: url, maxPixelSize: 120) { image in
                image
                    .resizable()
                    .scaledToFill()
                    .frame(width: 32, height: 32)
                    .clipShape(Circle())
            } placeholder: {
                Image(systemName: "person.circle.fill")
                    .font(.system(size: 32))
                    .foregroundColor(.theme.textSecondary)
            }
        } else {
            Image(systemName: "person.circle.fill")
                .font(.system(size: 32))
                .foregroundColor(.theme.textSecondary)
        }
    }
}

/// Il filtro appartiene alla modalità Scopri, non all'header globale. Vive accanto allo
/// switcher come nel design Claude e conserva il conteggio dei filtri attivi.
struct DiscoveryFilterButton: View {
    let activeFilterCount: Int
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "line.3.horizontal.decrease")
                .font(.system(size: 17, weight: .semibold))
                .foregroundColor(.theme.textPrimary)
                .frame(width: 40, height: 40)
                .background(Color.white.opacity(0.1))
                .clipShape(Circle())
                .overlay {
                    Circle()
                        .stroke(Color.white.opacity(0.14), lineWidth: 1)
                }
                .overlay(alignment: .topTrailing) {
                    if activeFilterCount > 0 {
                        Text("\(activeFilterCount)")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundColor(.white)
                            .frame(width: 18, height: 18)
                            .background(Color.theme.accentOrange)
                            .clipShape(Circle())
                            .offset(x: 4, y: -4)
                    }
                }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text("filters.title".localized))
    }
}
