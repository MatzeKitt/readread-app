import ReadReadModel
import SwiftData
import SwiftUI

/// What the window shows while there is no account to read from: on first start, and again after
/// the last account has been removed.
///
/// An overlay over the shell rather than a screen in its place. The three columns underneath are
/// built and running the whole time, so the first account's items arrive in a timeline that is
/// already there, and the overlay only has to fade out.
///
/// It offers the same three ways in that the Accounts settings do, because those are the only ones
/// there are, and on iOS the settings are a sheet behind a button the overlay covers.
struct OnboardingOverlay: View {

    @Query private var accounts: [AccountRecord]

    @State private var sheet: OnboardingSheet?

    private enum OnboardingSheet: String, Identifiable {
        case freshRSS
        case mastodon
        case sync

        var id: String { rawValue }
    }

    var body: some View {
        // The sheets hang off this container rather than off the card, and the container stays
        // when the card goes. A sign-in inserts its account before it dismisses, which empties the
        // condition below while the sheet is still up — presented from the card, it would be torn
        // down mid-dismissal. The sync sheet in particular stays open after its accounts arrive, so
        // the reader can see the endpoint answered.
        ZStack {
            if accounts.isEmpty {
                OnboardingCard { sheet = $0 }
                    .transition(.opacity)
            }
        }
        .animation(.default, value: accounts.isEmpty)
        .sheet(item: $sheet) { sheet in
            switch sheet {
            case .freshRSS: FreshRSSSignInView()
            case .mastodon: MastodonSignInView()
            case .sync: OnboardingSyncSheet()
            }
        }
    }

    /// The card itself, over a material that covers the empty shell.
    private struct OnboardingCard: View {

        let open: (OnboardingSheet) -> Void

        var body: some View {
            GeometryReader { proxy in
                // Scrolls only when it has to: in landscape on a small iPhone, or at the largest
                // text sizes, the card is taller than the window.
                ScrollView {
                    content
                        .frame(maxWidth: 420)
                        .padding(32)
                        .frame(maxWidth: .infinity, minHeight: proxy.size.height)
                }
                .scrollBounceBehavior(.basedOnSize)
            }
            .background(.regularMaterial)
            // Keeps VoiceOver on the card. Without it, swiping past the last button walks into the
            // empty sidebar and timeline behind the material.
            .accessibilityAddTraits(.isModal)
        }

        private var content: some View {
            VStack(spacing: 24) {
                VStack(spacing: 12) {
                    AppIconImage()

                    Text("Welcome to ReadRead")
                        .font(.largeTitle.bold())
                        .multilineTextAlignment(.center)
                        // Wraps instead of truncating. The minimum height the card is centred
                        // with is proposed to its contents, and a title that long in German was
                        // given one line of it and cut off.
                        .fixedSize(horizontal: false, vertical: true)

                    Text("Your FreshRSS feeds and Mastodon timelines in one place. Add an account to start reading.")
                        .font(.body)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                }

                VStack(spacing: 12) {
                    Button { open(.freshRSS) } label: {
                        Label("Add FreshRSS Server", systemImage: "server.rack")
                            .frame(maxWidth: .infinity)
                    }

                    Button { open(.mastodon) } label: {
                        Label("Add Mastodon Account", systemImage: "bubble.left.and.bubble.right")
                            .frame(maxWidth: .infinity)
                    }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)

                Divider()

                VStack(spacing: 8) {
                    Text("Already using ReadRead on another device?")
                        .font(.headline)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)

                    Text("Set up sync with iCloud or your own server and your account list follows. Passwords and access tokens stay on the device they were entered on, so you sign in to each account again here, under Settings › Accounts.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)

                    Button("Set Up Sync…") { open(.sync) }
                        .controlSize(.large)
                        .padding(.top, 4)
                }
            }
        }
    }
}

/// The app's own icon, at the top of the onboarding card.
///
/// An image in the app's asset catalog rather than the installed icon read back at runtime. iOS only
/// puts a 120-pixel rendering of the icon in the bundle, which is soft at this size on any display,
/// and an Icon Composer icon is not reachable by name at all. The artwork is `Design/AppIcon`'s,
/// cut to the rounded square iOS gives the icon on the home screen, on the Mac as well, so the
/// card looks the same on both.
private struct AppIconImage: View {

    /// Scaled with the text around it, so the largest text sizes do not leave it looking small.
    @ScaledMetric(relativeTo: .largeTitle) private var size: CGFloat = 96

    var body: some View {
        Image("ReadReadIcon", bundle: .main)
            .resizable()
            .interpolation(.high)
            .frame(width: size, height: size)
            // The proportion iOS uses for its icon shape.
            .clipShape(RoundedRectangle(cornerRadius: size * 0.2237, style: .continuous))
            .shadow(color: .black.opacity(0.15), radius: 8, y: 4)
            // Decoration: the title under it already says which app this is.
            .accessibilityHidden(true)
    }
}

/// The sync settings, on their own, for a device that has no account yet.
///
/// The same section the Accounts settings show, so there is one place that saves and tests the
/// endpoint. Only Done, no Cancel: every field saves as it is submitted, which is how the section
/// behaves in the settings as well.
private struct OnboardingSyncSheet: View {

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        #if os(macOS)
        VStack(spacing: 0) {
            Text("Set Up Sync")
                .font(.headline)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 20)
                .padding(.top, 20)

            form

            HStack {
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
            .padding(20)
        }
        .frame(width: 460, height: 420)
        #else
        // A navigation bar on iOS, for the reason `SignInSheet` gives.
        NavigationStack {
            form
                .navigationTitle("Set Up Sync")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { dismiss() }
                    }
                }
        }
        #endif
    }

    private var form: some View {
        Form {
            SyncEndpointSection()
        }
        .formStyle(.grouped)
    }
}
