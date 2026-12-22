import MastodonAPI
import ReadReadModel
import SwiftData
import SwiftUI

/// Who liked and boosted the reader's own posts, newest first.
///
/// Opening the list is seeing it: everything in it is marked seen as it appears, which is what
/// empties the sidebar count and the badge. What was new stays marked as new for as long as the
/// list is open, so the reader can still tell which rows they came for.
struct NotificationsListView: View {

    @Binding var selectedItemID: String?

    /// Narrows the list by who acted and what the post said. There is no fold here for a narrowed
    /// list to move, so it simply narrows — the same as Read Later.
    let searchQuery: SearchQuery?

    let moveFocus: (FocusedColumn) -> Void

    @Environment(\.modelContext) private var modelContext
    @Environment(AppServices.self) private var services: AppServices?
    @Environment(SettingsModel.self) private var settings
    @Environment(ProfileViewerModel.self) private var profiles: ProfileViewerModel?
    @Environment(\.openURL) private var openURL

    @Query(sort: \InteractionNotification.sortKeyRaw, order: .reverse)
    private var notifications: [InteractionNotification]

    @Query(sort: \AccountRecord.createdAt) private var accounts: [AccountRecord]

    /// The rows that were unseen when they appeared here. See the type's own notes.
    @State private var newIDs: Set<String> = []

    private var mastodonAccounts: [AccountRecord] {
        accounts.filter { $0.isEnabled && $0.kind == .mastodon }
    }

    /// What the list shows: enabled accounts only, like every other list, narrowed by the search.
    private var shown: [InteractionNotification] {
        let enabled = Set(mastodonAccounts.map(\.id))
        let visible = notifications.filter { enabled.contains($0.accountID) }
        guard let searchQuery else { return visible }
        return visible.filter { notification in
            let haystack = SearchText.fold(
                [notification.actorName, notification.actorHandle, notification.statusText]
                    .joined(separator: " ")
            )
            return searchQuery.terms.allSatisfy(haystack.contains)
        }
    }

    var body: some View {
        let rows = shown
        // Which account a row belongs to is only worth saying when there is more than one.
        let accountNames: [UUID: String] = mastodonAccounts.count > 1
            ? Dictionary(mastodonAccounts.map { ($0.id, $0.displayName) }, uniquingKeysWith: { first, _ in first })
            : [:]

        List(selection: $selectedItemID) {
            ForEach(rows) { notification in
                NotificationRow(
                    notification: notification,
                    accountName: accountNames[notification.accountID],
                    isNew: newIDs.contains(notification.id),
                    openProfile: profiles.map { profiles in { showProfile(of: notification, in: profiles) } },
                    headingScale: settings.reading.listHeadingScale,
                    bodyScale: settings.reading.listBodyScale,
                    lineHeight: settings.reading.contentLineHeight
                )
                .tag(notification.id)
                // The same marking as the timeline, for the same reason. See `SelectionMarker`.
                .listRowBackground(SelectionMarker(isSelected: selectedItemID == notification.id))
                .rowContextMenu { menu(for: notification) }
            }
        }
        .plainListSelection()
        // Marked seen on arrival, and again whenever a refresh brings more in while the list is
        // open — those are being looked at too.
        .task(id: notifications.map(\.id)) {
            markSeen()
        }
        .overlay {
            if rows.isEmpty, searchQuery != nil {
                ContentUnavailableView.search
            } else if rows.isEmpty {
                ContentUnavailableView(
                    "No Notifications",
                    systemImage: "bell",
                    description: Text("When someone likes or boosts one of your posts, it appears here.")
                )
            }
        }
        .navigationTitle("Notifications")
        // The whole of this column's toolbar, as in the other lists. See the note in
        // `TimelineView.body` for why each list declares its own.
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                RefreshToolbarButton()
            }
        }
        // The same column hand-off as the other lists, so the arrow keys behave the same way.
        .activatesColumn(.timeline, onSelecting: selectedItemID, moveFocus: moveFocus)
        .onKeyPress(.leftArrow) {
            moveFocus(.sidebar)
            return .handled
        }
        .onKeyPress(.rightArrow) {
            moveFocus(.detail)
            return .handled
        }
    }

    @ViewBuilder
    private func menu(for notification: InteractionNotification) -> some View {
        if let profiles {
            Button("Show Profile", systemImage: "person.crop.circle") {
                showProfile(of: notification, in: profiles)
            }
        }
        if let url = notification.statusURL {
            Divider()
            Button("Open in Browser", systemImage: "safari") { openURL(url) }
            Button("Copy Link", systemImage: "link") { LinkActions.copy(url) }
        }
    }

    /// Opens the profile of whoever liked or boosted, through the account the notification came
    /// to — the actor's id is that instance's.
    private func showProfile(of notification: InteractionNotification, in profiles: ProfileViewerModel) {
        profiles.open(
            ProfileReference(
                id: notification.actorID,
                name: notification.actorName,
                handle: notification.actorHandle,
                avatarURLString: notification.actorAvatarURLString
            ),
            as: notification.accountID
        )
    }

    /// Marks everything seen, and remembers what was not.
    private func markSeen() {
        guard let unseen = try? InteractionNotifications.markSeen(in: modelContext), !unseen.isEmpty else {
            return
        }
        newIDs.formUnion(unseen)
        do {
            try modelContext.save()
        } catch {
            modelContext.rollback()
            return
        }
        services?.notificationsSeen()
    }
}

/// One like or boost: who, what they did, when, and the post it was done to.
struct NotificationRow: View {

    let notification: InteractionNotification

    /// The reader's account the post belongs to, when there is more than one to tell apart.
    var accountName: String?

    var isNew = false

    /// Opens the actor's profile, from a click on their avatar. Nil where there are no profiles to
    /// open, which leaves the avatar a plain picture.
    var openProfile: (() -> Void)?

    var headingScale: TextScale = .standard
    var bodyScale: TextScale = .standard
    var lineHeight: Double = ReadingSettings.defaultLineHeight

    private var symbol: String {
        switch notification.kind {
        case .favourite: "star.fill"
        case .reblog: "arrow.2.squarepath"
        }
    }

    /// The colours Mastodon's own apps give the two, so the kind reads before the words do.
    private var tint: Color {
        switch notification.kind {
        case .favourite: .orange
        case .reblog: .green
        }
    }

    private var action: LocalizedStringKey {
        switch notification.kind {
        case .favourite: "liked your post"
        case .reblog: "boosted your post"
        }
    }

    /// The actor's picture, with the kind of notification pinned to its corner.
    private var avatar: some View {
        SourceIcon(
            urlString: notification.actorAvatarURLString,
            fallbackSystemImage: "person.crop.circle",
            size: 36
        )
        // Rounded rather than square, like an avatar in the timeline.
        .clipShape(.rect(cornerRadius: 8))
        .overlay(alignment: .bottomTrailing) {
            Image(systemName: symbol)
                .font(.system(size: 9, weight: .bold))
                .foregroundStyle(.white)
                .frame(width: 18, height: 18)
                .background(tint, in: .circle)
                .offset(x: 5, y: 5)
                .accessibilityHidden(true)
        }
        .contentShape(.rect)
    }

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            if let openProfile {
                Button(action: openProfile) {
                    avatar
                }
                // Borderless, so on iOS only the avatar opens the profile and a tap anywhere else
                // still selects the row; a default-styled button takes the whole row's tap.
                .buttonStyle(.borderless)
                .help("Show Profile")
                .accessibilityLabel(Text("Show Profile"))
            } else {
                avatar
            }

            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    (Text(notification.actorName).fontWeight(.semibold) + Text(verbatim: " ") + Text(action))
                        .scaledFont(.subheadline, scale: headingScale)
                        .lineLimit(2)

                    Spacer(minLength: 4)

                    RelativeTimestamp(date: notification.createdAt)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .layoutPriority(1)

                    if isNew {
                        Circle()
                            .fill(.tint)
                            .frame(width: 8, height: 8)
                            .accessibilityLabel("New")
                    }
                }

                if !notification.statusText.isEmpty {
                    Text(notification.statusText)
                        .scaledFont(.subheadline, scale: bodyScale, lineHeight: lineHeight)
                        .foregroundStyle(.secondary)
                        .lineLimit(3)
                }

                if let accountName {
                    Text(accountName)
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }
            }
        }
        // Matching a timeline row's.
        .padding(.vertical, 6)
        .accessibilityElement(children: .combine)
        // Combined into one element, the avatar's button is not reliably reachable on its own, so
        // the same thing is offered as an action on the row.
        .accessibilityActions {
            if let openProfile {
                Button("Show Profile", action: openProfile)
            }
        }
    }
}

/// The post a like or boost was for, when the cache does not hold it.
///
/// Drawn from the copy the notification brought with it. The usual case for anything older than
/// the history window, since a like often arrives on a post written long before it.
struct NotificationPostView: View {

    let notification: InteractionNotification

    @Environment(ProfileViewerModel.self) private var profiles: ProfileViewerModel?

    private var status: RenderableStatus? {
        notification.statusPayload
            .flatMap { try? JSONDecoder.mastodon.decode(MastodonStatus.self, from: $0) }
            .map { RenderableStatus($0) }
    }

    var body: some View {
        if let status {
            ScrollView {
                StatusCard(status: status, emphasis: .focused)
                    .padding(20)
                    .frame(maxWidth: 640, alignment: .leading)
                    .frame(maxWidth: .infinity)
                    .environment(\.openProfile, profiles.map { profiles in
                        OpenProfileAction { profiles.open($0, as: notification.accountID) }
                    })
            }
        } else {
            ContentUnavailableView(
                "Post Unavailable",
                systemImage: "text.bubble",
                description: Text(notification.statusText)
            )
        }
    }
}
