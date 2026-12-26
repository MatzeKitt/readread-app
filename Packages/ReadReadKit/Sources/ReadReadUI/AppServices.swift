import Foundation
import MastodonAPI
import Observation
import ReadReadModel
import ReadReadSupport
import ReadReadSync
import SwiftData
import SwiftUI

#if os(macOS)
import AppKit
#else
import UIKit
import UserNotifications
#endif

/// Owns the long-lived machinery and connects it to the app's lifecycle.
///
/// Everything below this — the clients, the planners, the coordinators — was built and tested
/// without an app around it. This is the single place that starts it, hands it the settings, and
/// stops it, so there is one answer to "what is running and why" rather than lifecycle scattered
/// through views.
///
/// `@Observable` only for what the UI needs to show: whether a refresh is in flight, what the last
/// one did, and what failed. The work itself happens on actors.
@MainActor
@Observable
public final class AppServices {

    /// Whether a refresh of each kind is running, so the toolbar can show progress.
    public private(set) var refreshingKinds: Set<RefreshKind> = []

    /// What the last completed refresh did.
    public private(set) var lastReport: RefreshReport?

    /// Human-readable failures from the last refresh. Never carries a credential.
    public private(set) var failures: [String] = []

    /// Why the last Like or Boost did not happen, for the window to put in front of the reader.
    ///
    /// Published from here rather than held by the menu that started the action, because a context
    /// menu is gone by the time the request comes back — an alert attached to a menu item has no
    /// place in the view hierarchy left to present from. `RootView` owns the alert; this is what
    /// raises it. Set back to nil when the reader dismisses it.
    ///
    /// Kept separate from ``failures``, which is refresh reporting shown quietly on the accounts
    /// screen. This one is the direct answer to something the reader just asked for, so it
    /// interrupts.
    public var lastActionFailure: String?

    /// The replies sent since launch, for the reading pane to show below the post they answer.
    private(set) var sentReplies = SentReplies()

    public var isRefreshing: Bool { !refreshingKinds.isEmpty }

    /// Whether this session has heard what the *other* devices think the reading position is.
    ///
    /// ## The race this closes
    ///
    /// Opening a scope reads the position straight out of the local store, and the launch pull is
    /// still in flight while it does. So a device that has not been used for a day restores to its
    /// own stale position — the reader is looking at a place they left yesterday — and the first
    /// settled scroll from there is written with a fresh timestamp. `EffectivePosition.reduce`
    /// takes the most recent row, so that scroll outranks the position arriving seconds later from
    /// the device that was actually used in between, and the other device then adopts it back.
    ///
    /// Every other guard in this area — the restore's, the adoption's, the seeding gate — covers a
    /// position the *app* derived. None of them covered the reader, because nothing knew whether
    /// this device had heard from the others yet. This is that missing fact.
    ///
    /// While it is `false`, the timeline neither opens at a position nor publishes one; both resume
    /// the moment it flips. It is deliberately not a promise that the pull *succeeded* — see
    /// ``armPositionMerge()`` for why it has to open either way.
    public private(set) var arePositionsMerged = false

    /// How many merge sessions this launch has begun: one at start, and one for each activation
    /// that re-arms the gate.
    ///
    /// Observable, and meant to be used as a task's identity rather than read for its value. "Have
    /// the positions been merged" and "have they been merged *again*" are different questions, and
    /// only the second one can re-run the work that was done at launch.
    public private(set) var positionMergeGeneration = 0

    /// The longest the timeline will wait for the pull before carrying on without it.
    ///
    /// A bound rather than a guess at how long a sync takes. Offline, signed out, or pointed at a
    /// server that has gone away, the pull never completes — and a device that never restores and
    /// never records a position is far worse than one that occasionally reports without having
    /// heard. Long enough to cover an ordinary round trip on a slow connection, short enough not to
    /// read as the app having hung on launch.
    private static let positionMergeTimeout = Duration.seconds(4)

    /// When the last pull of this session finished, so a brief absence does not re-close the gate.
    ///
    /// The Mac posts an occlusion change whenever the window is covered and uncovered, which during
    /// ordinary use is often. Re-arming on each of those would suppress publication for a few
    /// seconds at a time all day, for a device whose knowledge of the other's position is seconds
    /// old. See ``armPositionMerge()``.
    @ObservationIgnored private var lastPositionMergeAt: Date?

    /// Waiters parked in ``waitForPositionMerge()``. Resumed together, exactly once.
    @ObservationIgnored private var positionMergeWaiters: [CheckedContinuation<Void, Never>] = []

    /// Opens the gate when the pull takes too long. Cancelled when the pull gets there first.
    @ObservationIgnored private var positionMergeTimer: Task<Void, Never>?

    @ObservationIgnored public let container: ModelContainer
    @ObservationIgnored public let endpoint: SyncEndpoint

    @ObservationIgnored private let settings: SettingsModel
    @ObservationIgnored private let engine: RefreshEngine

    /// The debounced local-change push. See ``syncSoon()``.
    @ObservationIgnored private var pendingPush: Task<Void, Never>?
    @ObservationIgnored private let coordinator: RefreshCoordinator
    @ObservationIgnored private let reachability = NetworkReachability()

    /// Writes settled reading positions on a context of its own. See ``PositionWriter``.
    @ObservationIgnored private let positions: PositionWriter

    /// Started once. Guarded because `.task` on a view can run again after a scene change, and
    /// starting the coordinator twice would double every timer.
    @ObservationIgnored private var hasStarted = false

    /// Whether the engine has been told what to do. Tracked separately from `hasStarted` because a
    /// background launch configures the engine without starting any timers. See
    /// ``performBackgroundRefresh()``.
    @ObservationIgnored private var hasConfiguredEngine = false

    @ObservationIgnored private var lifecycleObservers: [any NSObjectProtocol] = []

    /// The tail of the lifecycle chain, which is what keeps pause and resume in order.
    ///
    /// Every lifecycle notification used to spawn its own `Task`, and independent tasks have no
    /// ordering between them: the pause queued as the app was backgrounded could run *after* the
    /// resume queued when it came back, leaving a foreground app with no timers. Notifications
    /// themselves arrive in order on the main thread, so chaining each transition onto the previous
    /// one is enough to make the coordinator see them in the order they happened.
    @ObservationIgnored private var lifecycleTail: Task<Void, Never>?

    public init(container: ModelContainer, settings: SettingsModel) {
        self.container = container
        self.settings = settings
        endpoint = SyncEndpoint()

        let badge = BadgePublisher { count in
            await BadgeSetter.set(count)
        }
        let engine = RefreshEngine(container: container, badge: badge)
        self.engine = engine
        positions = PositionWriter(modelContainer: container)

        coordinator = RefreshCoordinator(
            settings: settings.refresh,
            isLowPowerMode: ProcessInfo.processInfo.isLowPowerModeEnabled,
            operation: engine.operation()
        )
    }

    // MARK: - Lifecycle

    public func start() async {
        guard !hasStarted else { return }
        hasStarted = true

        // Before the engine is configured, and well before the coordinator's first run: arming
        // after the pull could complete is the same race in miniature.
        armPositionMerge()

        await configureEngine()

        // Settings are edited on the main actor and consumed by an actor, so the bridge is a
        // closure rather than the coordinator observing anything.
        settings.onRefreshSettingsChanged = { [coordinator, engine] updated in
            // `@MainActor` on the task, not merely `Task {}`. The closure is `@Sendable`, so a
            // bare task runs on the global executor — and `BackgroundRefresh.schedule` holds the
            // scheduled macOS activity in a `nonisolated(unsafe)` static that every other caller
            // touches from the main actor. Re-scheduling from a settings write is the one call
            // that would have arrived from somewhere else.
            Task { @MainActor in
                await coordinator.update(settings: updated)
                await engine.setBadgeScope(updated.badgeScope)
                await engine.setBadgeIncludesNotifications(updated.badgeIncludesNotifications)
                await engine.republishBadge()
                await engine.setHistoryWindowDays(updated.historyWindowDays)
                // The cadence the background request was queued against has just changed, so the
                // queued request is measuring the old one.
                BackgroundRefresh.schedule(after: updated.backgroundRefreshSeconds, trigger: .settingsChanged)
            }
        }

        await reachability.start { [coordinator] in
            // A refresh that failed while offline is worth retrying the moment the network is back,
            // rather than waiting out a backoff that was measuring a problem which has gone away.
            await coordinator.refreshAll(trigger: .networkRestored)
        }

        observeLifecycle()

        // Queued at launch as well as on the way out, so a first-ever launch that is never
        // backgrounded cleanly still has a request pending.
        BackgroundRefresh.schedule(after: settings.refresh.backgroundRefreshSeconds, trigger: .launch)

        await coordinator.start()
    }

    /// Tells the engine what to refresh and where to report it.
    ///
    /// Separate from ``start()`` so a background launch can use it. When the system wakes the app
    /// for a `BGAppRefreshTask` there may be no window and no view tree at all, so the `.task` that
    /// calls `start()` never runs — and an engine that has not read its sync configuration cannot
    /// reach the endpoint, which would have made background refresh fail every single time in
    /// exactly the case it exists for.
    private func configureEngine() async {
        guard !hasConfiguredEngine else { return }
        hasConfiguredEngine = true

        await engine.setBadgeScope(settings.refresh.badgeScope)
        await engine.setBadgeIncludesNotifications(settings.refresh.badgeIncludesNotifications)
        await engine.setHistoryWindowDays(settings.refresh.historyWindowDays)
        await engine.setActivityHandler { [weak self] kind, isRunning in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if isRunning {
                    refreshingKinds.insert(kind)
                } else {
                    refreshingKinds.remove(kind)
                    // A finished sync run is what "this device has heard from the others" means.
                    // Taken on the way out whatever the outcome, because the engine reports the end
                    // of a run that threw exactly as it reports one that worked — and a device that
                    // cannot reach the server must still be able to read. See `arePositionsMerged`.
                    if kind == .syncState { markPositionsMerged() }
                }
            }
        }
        await engine.setReportHandler { [weak self] report in
            Task { @MainActor [weak self] in
                self?.record(report)
            }
        }
        await engine.reloadSyncConfiguration()
    }

    // MARK: - Knowing where the other devices are

    /// Closes the position gate until this session has pulled, or has given up trying.
    ///
    /// Called on launch and when the app is activated after being away. Activation counts because
    /// the harm is not specific to a cold start: a phone that has been in a pocket while the Mac
    /// was read comes back holding a position that is just as stale as a launch's, and the reader's
    /// first scroll from it is just as authoritative.
    ///
    /// A recent merge is left alone, which is what keeps this from being a nuisance on the Mac:
    /// `didChangeOcclusionState` fires whenever the window is covered or uncovered, and re-closing
    /// the gate for a device whose knowledge is seconds old would suppress real reports all day to
    /// re-answer a question already answered. The window used is the sync interval itself — inside
    /// it, another pull would tell this device nothing it was not about to be told anyway.
    func armPositionMerge() {
        if let lastPositionMergeAt,
           let interval = settings.refresh.interval(for: .syncState, isLowPower: false),
           Date.now.timeIntervalSince(lastPositionMergeAt) < TimeInterval(interval.components.seconds) {
            return
        }

        // Nothing is going to run, so nothing is going to open this. `refreshAll` only runs the
        // kinds that are switched on, and a reader who has turned position sync off must not be
        // left unable to record a position at all.
        guard settings.refresh.isEnabled(.syncState) else {
            markPositionsMerged()
            return
        }

        arePositionsMerged = false
        // Stepped whenever a genuinely new merge begins, which is what lets a view re-run at each
        // activation what it ran at launch. The flag alone cannot serve: it ends every session at
        // `true`, so a view keyed on it sees the same value before and after being away, and the
        // one place that matters — the restore — never ran a second time. See
        // `TimelineRestoreTrigger`.
        positionMergeGeneration += 1
        positionMergeTimer?.cancel()
        positionMergeTimer = Task { [weak self] in
            try? await Task.sleep(for: Self.positionMergeTimeout)
            guard !Task.isCancelled else { return }
            self?.markPositionsMerged()
        }
    }

    /// Opens the gate and releases whoever is waiting on it.
    ///
    /// Idempotent: the timeout and the pull race each other by design, and both call this.
    private func markPositionsMerged() {
        positionMergeTimer?.cancel()
        positionMergeTimer = nil
        lastPositionMergeAt = .now

        // Resumed before the flag is read by anyone else, and cleared first so a waiter that parks
        // itself again from inside its own continuation cannot be resumed twice.
        let waiters = positionMergeWaiters
        positionMergeWaiters = []
        for waiter in waiters { waiter.resume() }

        guard !arePositionsMerged else { return }
        arePositionsMerged = true
    }

    /// Waits until this session has heard the other devices' positions.
    ///
    /// Returns immediately once the gate is open, so the timeline's retries do not each pay for it.
    /// There is no cancellation handling because there is no case where this waits for ever:
    /// ``armPositionMerge()`` always schedules the timeout that opens it.
    public func waitForPositionMerge() async {
        guard !arePositionsMerged else { return }
        await withCheckedContinuation { continuation in
            positionMergeWaiters.append(continuation)
        }
    }

    /// Runs one refresh on behalf of a `BGAppRefreshTask`, and queues the next one.
    ///
    /// Re-queueing at the end is not housekeeping, it is the whole mechanism: a background task
    /// that does not submit its successor runs exactly once and then never again, which is
    /// indistinguishable from background refresh not working.
    ///
    /// The trigger matters too — `RefreshEngine` gives a `.backgroundTask` run the short ingest
    /// budget, so a large backlog stops cleanly at a section boundary and the next run resumes
    /// from the same cursor rather than the run being killed mid-page.
    public func performBackgroundRefresh() async {
        // Recorded and re-queued *before* the work, and that ordering is the fix rather than
        // tidiness.
        //
        // The system gives a `BGAppRefreshTask` a few tens of seconds and then expires it, which
        // cancels the task running this. Anything after the `await` below is then not reached — so
        // with the re-submit at the end, the first run that took too long was also the last one
        // that ever happened, and background refresh stopped for good with no way to tell from the
        // outside. Queued first, the successor survives the run being cut off, which is exactly
        // the case where continuing matters most: an interrupted ingest has a cursor waiting.
        //
        // The cost is that `earliestBeginDate` is measured from the start of the run rather than
        // its end — half a minute against a fifteen-minute cadence.
        let start = Date.now
        #if os(iOS)
        // Whether the window was ever built says whether this is a cold background launch or a
        // wake of a suspended app — the two fail in different ways.
        let launch = hasStarted ? "suspended app" : "cold launch"
        BackgroundRefresh.recordRun(at: start, detail: "\(launch) · \(BackgroundRefresh.systemState())")
        #else
        BackgroundRefresh.recordRun(at: start)
        #endif
        BackgroundRefresh.schedule(after: settings.refresh.backgroundRefreshSeconds, trigger: .backgroundRun)

        await configureEngine()
        await coordinator.refreshAll(trigger: .backgroundTask)

        // Only reached when the system did not take the time back first — and when it did, the
        // task was cancelled rather than killed, so this still runs and says so.
        BackgroundRefresh.recordRunEnded(startedAt: start, expired: Task.isCancelled)
    }

    /// What background refresh has actually been doing, for the settings screen.
    public var backgroundRefreshDiagnostics: BackgroundRefresh.Diagnostics {
        BackgroundRefresh.diagnostics
    }

    /// Submits the background request again, on the reader's say-so.
    ///
    /// For the settings screen's retry button: after Background App Refresh has been switched on,
    /// or to find out whether a refusal was a one-off.
    public func retryBackgroundRefresh() {
        BackgroundRefresh.schedule(after: settings.refresh.backgroundRefreshSeconds, trigger: .retry)
    }

    /// What the automatic cadences have been doing, for the settings screen.
    ///
    /// The macOS half of the same question `backgroundRefreshDiagnostics` answers on iOS: there is
    /// no `BGTaskScheduler` on the Mac, so the timers in `RefreshCoordinator` are the whole
    /// mechanism and the coordinator is the only thing that knows their state.
    public func refreshDiagnostics() async -> RefreshCoordinator.Diagnostics {
        await coordinator.diagnostics()
    }

    public func stop() async {
        lifecycleTail?.cancel()
        lifecycleTail = nil

        // Nothing is going to pull once this has stopped, so anyone parked in
        // `waitForPositionMerge()` would be parked for ever. Released rather than resolved: the
        // state is put back the way `start()` expects to find it, so a restart re-arms the gate
        // instead of inheriting a merge that never happened.
        positionMergeTimer?.cancel()
        positionMergeTimer = nil
        lastPositionMergeAt = nil
        arePositionsMerged = false
        let waiters = positionMergeWaiters
        positionMergeWaiters = []
        for waiter in waiters { waiter.resume() }
        await coordinator.stop()
        await reachability.stop()
        for observer in lifecycleObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        lifecycleObservers = []
        hasStarted = false
    }

    /// Refreshes everything now, for ⌘R and pull-to-refresh.
    public func refreshNow() async {
        await coordinator.refreshAll(trigger: .manual)
    }

    /// Pushes and pulls sync state now, without touching the feeds.
    ///
    /// Used after a local edit: a position or a saved item should reach the other devices in
    /// seconds, and re-walking the feeds to achieve that would be absurd.
    /// Brings the app icon badge in line with a reading position that has just settled.
    ///
    /// Fire-and-forget from the caller's point of view: the timeline commits its fold on a
    /// debounce and must not wait on an actor hop to finish drawing.
    public func positionSettled() {
        Task { [engine] in await engine.republishBadge() }
        syncSoon()
    }

    /// Brings the app icon badge in line with likes and boosts that have just been looked at.
    ///
    /// No sync: whether a notification has been seen is this device's own business. See
    /// `InteractionNotification`.
    public func notificationsSeen() {
        Task { [engine] in await engine.republishBadge() }
    }

    /// Writes a settled reading position, off the main actor.
    ///
    /// Here rather than in the timeline because the writer needs the container, and because what
    /// follows a successful write — the badge, the debounced push — is this type's business
    /// anyway. See ``PositionWriter`` for why it cannot simply be wrapped in a `Task` at the call
    /// site: a `ModelContext` is not `Sendable`, and the main one belongs to the main actor.
    ///
    /// - Returns: Whether anything was written. `false` means the item had left the store, and the
    ///   caller should not record the position as reported.
    @discardableResult
    public func commitPosition(scope: ScopeID, itemID: String, settledAt: Date = .now) async -> Bool {
        let deviceID = DeviceIdentity.current.id
        guard await positions.write(scope: scope, itemID: itemID, deviceID: deviceID, updatedAt: settledAt) else {
            return false
        }
        positionSettled()
        return true
    }

    /// Pushes local changes after a short delay, collapsing a burst into one request.
    ///
    /// The plan called for this and nothing was ever wired to it: `syncNow()` existed with no
    /// callers, so every local change — a position, a saved item, a filter — waited for the next
    /// thirty-second tick, and a change made just after a tick took the better part of a minute to
    /// reach the other device *plus* however long until that device polled. Two devices could sit
    /// a minute apart and look as though nothing was syncing at all.
    ///
    /// Two seconds, and debounced, because the callers are things a reader does repeatedly:
    /// scrolling settles a fold every second and a half, and pushing on each one would turn
    /// reading into a request per second.
    public func syncSoon() {
        pendingPush?.cancel()
        pendingPush = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled, let self else { return }
            await coordinator.refresh(.syncState, trigger: .localChange)
        }
    }

    public func syncNow() async {
        await coordinator.refresh(.syncState, trigger: .localChange)
    }

    /// Sends what is queued **before the app goes away**.
    ///
    /// ## The gap this closes
    ///
    /// A settled fold is written to the store and queued for sync in one transaction, and the push
    /// itself goes through ``syncSoon()`` — a two-second debounce, which is right for a reader who
    /// is scrolling and wrong for one who is leaving. On the Mac the process is gone well before
    /// those two seconds are up; on iOS it is suspended, which amounts to the same thing. The
    /// record then sits in the outbox until this device is next launched, and in the meantime the
    /// other device can be read for a whole session with no idea where this one stopped.
    ///
    /// Ordering still came out right — a row keeps the `updatedAt` it was written with, so a
    /// late-arriving old position does not outrank a newer one — so what this buys is timeliness,
    /// which is the whole point of syncing a reading position at all.
    ///
    /// ## Why the two platforms do it differently
    ///
    /// iOS hands out time for exactly this through `beginBackgroundTask`, so the push runs as an
    /// ordinary asynchronous task and the app suspends when it is done. Being asynchronous also
    /// settles the ordering for free: every synchronous observer of the same notification — the
    /// timeline's flush among them — has finished before this reads the outbox.
    ///
    /// The Mac gets its time earlier, by asking AppKit to hold the quit — see
    /// ``prepareToQuit(then:)``. By `willTerminate` it is too late for anything asynchronous.
    #if os(iOS)
    public func syncBeforeLeaving() {
        // The debounce is about to become irrelevant, and letting it fire mid-shutdown would start
        // a second push against the records this one is clearing.
        pendingPush?.cancel()
        pendingPush = nil
        pushWhileSuspending()
    }
    #endif

    #if os(macOS)
    /// Posted synchronously on the main thread once quitting has been asked for, before the last
    /// push starts. The timeline writes the session's final fold from it, so the push finds that
    /// record already in the outbox.
    public static let willQuitNotification = Notification.Name("ReadReadWillQuit")

    /// The longest the Mac will hold up quitting for a push.
    ///
    /// Long enough for one request on a slow connection, short enough that quitting never reads as
    /// the app having hung.
    private static let quitPushLimit: Duration = .seconds(2)

    /// Hands AppKit its answer to the pending quit, once. Nil while no quit is pending.
    @ObservationIgnored private var quitReply: (@MainActor () -> Void)?

    /// The Mac half of `syncBeforeLeaving()`: sends what is queued, then lets the app quit.
    ///
    /// Reached from `applicationShouldTerminate` answering `.terminateLater` — see
    /// ``QuitDelegate``. That is AppKit's own way of delaying termination for asynchronous work,
    /// and the main thread keeps running its loop while it waits.
    ///
    /// This used to run from `willTerminate`, where nothing asynchronous survives, so it blocked
    /// the main thread on a semaphore until the push signalled it. A semaphore has no owner, so the
    /// system could not lend the push the main thread's priority: a user-interactive thread stood
    /// waiting on default-priority work for up to two seconds, which is the priority inversion the
    /// hang checker reports.
    ///
    /// - Parameter reply: Called on the main actor once the push has finished or the cap has
    ///   passed, whichever comes first. Whatever has not gone out by then stays queued for the next
    ///   launch, which is exactly where it would have been without any of this.
    func prepareToQuit(then reply: @escaping @MainActor () -> Void) {
        // AppKit does not ask again while an answer is pending, but a second push against the same
        // outbox would be the result if it ever did.
        guard quitReply == nil else { return }
        quitReply = reply

        // Letting the debounce fire mid-shutdown would start a second push against the records
        // this one is clearing.
        pendingPush?.cancel()
        pendingPush = nil

        // Synchronous, so the final fold is saved and queued before the push reads the outbox.
        NotificationCenter.default.post(name: Self.willQuitNotification, object: nil)

        // Both hold `self` strongly on purpose: a reply lost to a released owner is an app that
        // never quits. The services live as long as the app anyway.
        Task { [engine] in
            await engine.pushPendingChanges()
            self.finishQuitting()
        }
        Task {
            try? await Task.sleep(for: Self.quitPushLimit)
            self.finishQuitting()
        }
    }

    private func finishQuitting() {
        guard let reply = quitReply else { return }
        quitReply = nil
        reply()
    }
    #endif

    #if os(iOS)
    /// The system's promise of a little time after the app leaves the screen, spent on one push.
    @ObservationIgnored private var backgroundPushTask: UIBackgroundTaskIdentifier = .invalid

    private func pushWhileSuspending() {
        // Never two at once: a second begin would leak the first, and the system ends the app for
        // an expired task it was never given back.
        endBackgroundPush()

        backgroundPushTask = UIApplication.shared.beginBackgroundTask(withName: "Sync push") { [weak self] in
            // Documented as arriving on the main thread. Guarded anyway, because
            // `MainActor.assumeIsolated` off it is not an error but a crash — and the cost of
            // being wrong is the app being killed for holding a task it never ended.
            guard Thread.isMainThread else { return }
            MainActor.assumeIsolated { self?.endBackgroundPush() }
        }
        guard backgroundPushTask != .invalid else { return }

        Task { [weak self] in
            await self?.engine.pushPendingChanges()
            self?.endBackgroundPush()
        }
    }

    private func endBackgroundPush() {
        guard backgroundPushTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundPushTask)
        backgroundPushTask = .invalid
    }
    #endif

    /// Re-reads the endpoint after it has been edited, and syncs against it.
    public func syncEndpointChanged() async {
        await engine.reloadSyncConfiguration()
        await coordinator.refresh(.syncState, trigger: .manual)
    }

    /// Refreshes after an account is added or removed.
    public func accountsChanged() async {
        await coordinator.refreshAll(trigger: .manual)
    }

    // MARK: - Refreshing the opened post

    /// When each post was last fetched again for the reading pane.
    @ObservationIgnored private var openedPostRefreshes: [String: Date] = [:]

    /// How long a post fetched for the reading pane counts as current.
    ///
    /// Going back and forth between two posts would otherwise ask for each again every time, and
    /// every request counts against the account's rate limit, which the refresh needs too.
    private static let openedPostRefreshInterval: TimeInterval = 60

    /// Fetches the post being read again, so its counts, Like state, poll and text are current.
    ///
    /// Never reports a failure: the post on screen is still the post, only as of when it arrived,
    /// which is what it showed before this existed. See `StatusRefresh`.
    public func refreshOpenedPost(_ itemID: String, now: Date = .now) async {
        if let last = openedPostRefreshes[itemID], now.timeIntervalSince(last) < Self.openedPostRefreshInterval {
            return
        }
        openedPostRefreshes[itemID] = now
        _ = try? await StatusRefresh(container: container).refresh(itemID: itemID)
    }

    // MARK: - Writing to Mastodon

    /// Favourites or boosts a post, as one of the reader's accounts.
    ///
    /// The only path in the app that writes to somebody else's server, and it is reached only from
    /// a menu the reader opened on a post they were looking at. It is not on a timer, it is not
    /// part of a refresh, and nothing calls it speculatively.
    ///
    /// - Parameter account: The account to act as. Usually the one the post arrived in; the menu
    ///   offers the others when there are any, which is what the resolve step in
    ///   `StatusInteractions` exists for.
    /// - Returns: A sentence to show when it failed, or nil on success. A `Failure` never reaches
    ///   the UI as itself — see ``describe(_:)``.
    @discardableResult
    public func favouriteOrBoost(
        _ action: StatusInteractions.Action,
        on item: CachedItem,
        as account: StatusInteractions.Actor
    ) async -> String? {
        // The *displayed* status's id, which is what the server has to be given: a boost's own id
        // names the act of boosting. Decoded here rather than kept as a column because this runs
        // once per deliberate click, not once per row — which is the line the denormalised columns
        // on `CachedItem` are drawn along.
        guard
            item.kind == .status,
            let payload = item.mastodonPayload,
            let status = try? JSONDecoder.mastodon.decode(MastodonStatus.self, from: payload)
        else {
            return Self.describe(StatusInteractions.Failure.notAStatus)
        }

        let statusID = status.displayStatus.id.rawValue
        let statusURL = item.url
        let isOwningAccount = item.accountID == account.id

        do {
            let outcome = try await StatusInteractions().perform(
                action,
                statusID: statusID,
                statusURL: statusURL,
                as: account,
                isOwningAccount: isOwningAccount
            )
            StatusInteractions.apply(outcome, to: item)
            lastActionFailure = nil
            // Saved here rather than left to the next refresh: the row has just been redrawn from
            // these values, and losing them to a crash would leave a post the reader watched turn
            // into a Like showing Like again.
            try? modelContext.save()
            return nil
        } catch let failure as StatusInteractions.Failure {
            return report(failure)
        } catch {
            return report(.failed)
        }
    }

    /// Posts a reply to a Mastodon post, as one of the reader's accounts.
    ///
    /// Takes the parent's *displayed* id and URL from the row for the same reason
    /// ``favouriteOrBoost(_:on:as:)`` does: a boost's own id names the act of boosting, and the
    /// URL is the only name for a post that two instances agree on.
    ///
    /// On success the parent's reply count goes up by one locally. Not a guess — the instance has
    /// just accepted the reply, so one more reply is exactly what is true — and the alternative is a
    /// row that says "3 replies" directly after the reader wrote the fourth.
    ///
    /// The reply itself is kept in ``sentReplies``, which puts it below the post in the reading pane.
    ///
    /// - Returns: A sentence to show when it failed, or nil on success.
    @discardableResult
    public func reply(
        _ reply: StatusInteractions.Reply,
        to item: CachedItem,
        as account: StatusInteractions.Actor
    ) async -> String? {
        guard
            item.kind == .status,
            let payload = item.mastodonPayload,
            let status = try? JSONDecoder.mastodon.decode(MastodonStatus.self, from: payload)
        else {
            return Self.describe(StatusInteractions.Failure.notAStatus)
        }

        do {
            let sent = try await StatusInteractions().reply(
                reply,
                toStatusID: status.displayStatus.id.rawValue,
                statusURL: item.url,
                as: account,
                isOwningAccount: item.accountID == account.id
            )
            sentReplies.record(SentReply(accountID: account.id, status: RenderableStatus(sent)), to: item.id)
            item.replyCount += 1
            // So a refresh requested before the reply cannot take the one back.
            item.interactedAt = .now
            lastActionFailure = nil
            try? modelContext.save()
            return nil
        } catch let failure as StatusInteractions.Failure {
            return report(failure)
        } catch {
            return report(.failed)
        }
    }

    /// Fetches one of the reader's own posts as it stands on the instance, for the edit sheet.
    ///
    /// A failure is handed back rather than raised at the window: the sheet is already open, and
    /// says so in place of the fields it could not fill.
    ///
    /// - Returns: The post, or a sentence saying why it cannot be edited.
    public func editablePost(
        statusID: String,
        statusURL: URL?,
        as account: StatusInteractions.Actor,
        isOwningAccount: Bool
    ) async -> Result<StatusInteractions.EditablePost, EditFailure> {
        do {
            return .success(try await StatusInteractions().editablePost(
                statusID: statusID,
                statusURL: statusURL,
                as: account,
                isOwningAccount: isOwningAccount
            ))
        } catch let failure as StatusInteractions.Failure {
            return .failure(EditFailure(message: Self.describe(failure)))
        } catch {
            return .failure(EditFailure(message: Self.describe(.failed)))
        }
    }

    /// Why a post could not be opened for editing, as a sentence.
    public struct EditFailure: Error, Equatable {
        public let message: String
    }

    /// Saves an edit to one of the reader's own posts, then fetches the post again so its row
    /// shows the new text.
    ///
    /// The row is not written from the edit itself. Fetching it again goes through the same path
    /// as a refresh — filter rules, the plain text for search, the edited date — so an edited post
    /// is stored exactly as it would be if it had arrived that way.
    ///
    /// - Returns: A sentence to show when it failed, or nil on success.
    @discardableResult
    public func edit(
        _ edit: StatusInteractions.Edit,
        of post: StatusInteractions.EditablePost,
        item: CachedItem,
        as account: StatusInteractions.Actor
    ) async -> String? {
        do {
            try await StatusInteractions().edit(edit, of: post, as: account)
        } catch let failure as StatusInteractions.Failure {
            return report(failure)
        } catch {
            return report(.failed)
        }

        lastActionFailure = nil
        // The edit itself has been saved; a row that stays as it was until the next refresh is
        // not worth an alert.
        let itemID = item.id
        openedPostRefreshes[itemID] = .now
        _ = try? await StatusRefresh(container: container).refresh(itemID: itemID)
        return nil
    }

    /// Deletes one of the reader's own posts, then removes it from every list here.
    ///
    /// The instance goes first, as for a mute: a post that is still public must not look deleted.
    ///
    /// - Parameter willRemove: Called with the ids of the rows about to go, so that whatever shows
    ///   one of them can let go of it first.
    /// - Returns: A sentence to show when it failed, or nil on success.
    @discardableResult
    public func deletePost(
        _ post: PostToDelete,
        willRemove: (Set<String>) -> Void
    ) async -> String? {
        let statusID: String
        do {
            statusID = try await StatusInteractions().delete(
                statusID: post.statusID,
                statusURL: post.statusURL,
                as: post.author,
                isOwningAccount: post.isOwningAccount
            )
        } catch let failure as StatusInteractions.Failure {
            return report(failure)
        } catch {
            return report(.failed)
        }

        lastActionFailure = nil
        if let url = post.statusURL { sentReplies.remove(url: url) }

        if let rows = try? PostDeletion.rows(
            itemID: post.itemID,
            duplicateKey: post.duplicateKey,
            authorAccountID: post.author.id,
            statusID: statusID,
            in: modelContext
        ) {
            willRemove(rows.ids)
            PostDeletion.remove(rows, in: modelContext)
            try? modelContext.save()
        }
        return nil
    }

    /// One of the reader's own posts, as plain values: its row may be gone by the time the instance
    /// has answered.
    public struct PostToDelete: Sendable, Equatable {

        /// The row the reader acted on.
        public var itemID: String

        /// See ``CachedItem/duplicateKey``.
        public var duplicateKey: String?

        /// The **displayed** status's id, on the instance of the account the post arrived in.
        public var statusID: String
        public var statusURL: URL?

        /// The account that wrote it, which is the only one that can delete it.
        public var author: StatusInteractions.Actor

        /// Whether the author is also the account the post arrived in, so `statusID` is theirs.
        public var isOwningAccount: Bool
    }

    /// Mutes a post's author, and clears what they have already put in the timeline.
    ///
    /// Two halves that have to be read together. The instance stops delivering their posts, which
    /// only affects what arrives *next*; and the rows already fetched are deleted, which is what
    /// makes the action mean what the menu item says. See ``AuthorMute``.
    ///
    /// Always as the account the post arrived in — see ``StatusInteractions/mute(authorAccountID:as:)``
    /// for why muting is not an action other accounts can take on your behalf. The caller does not
    /// get to choose, which is why there is no `as:` here.
    ///
    /// The server half goes first. A local sweep that ran before it would leave the reader looking
    /// at an empty space while the instance carried on sending, and a failed mute would have taken
    /// their posts away without silencing anyone.
    ///
    /// - Returns: A sentence to show when it failed, or nil on success.
    @discardableResult
    public func muteAuthor(of item: CachedItem) async -> String? {
        guard
            item.kind == .status,
            let payload = item.mastodonPayload,
            let status = try? JSONDecoder.mastodon.decode(MastodonStatus.self, from: payload)
        else {
            return Self.describe(StatusInteractions.Failure.notAStatus)
        }

        // The *displayed* status's author: the person whose words these are. On a boost that is the
        // original poster rather than whoever boosted it in, which matches the name the row shows.
        let author = status.displayStatus.account
        let owningAccountID = item.accountID

        guard let record = account(withID: owningAccountID) else {
            return report(.noAuthorToMute)
        }
        let actor = StatusInteractions.Actor(
            id: record.id,
            displayName: record.displayName,
            serverURLString: record.serverURLString
        )

        do {
            try await StatusInteractions().mute(authorAccountID: author.id, as: actor)
        } catch let failure as StatusInteractions.Failure {
            return report(failure)
        } catch {
            return report(.failed)
        }

        // Only after the instance agreed. The handle comes from the payload that was just decoded,
        // which is the same `acct` the rows were written from — see `AuthorMute.normalised(_:)` for
        // why an exact match is what is wanted here.
        _ = try? AuthorMute.removeItems(
            byAuthorHandle: author.acct,
            accountID: owningAccountID,
            in: modelContext
        )
        lastActionFailure = nil
        try? modelContext.save()
        return nil
    }

    // MARK: - Reply subscriptions

    /// What looking up a post to subscribe to came to.
    public enum ReplyTargetResolution: Sendable, Equatable {
        case resolved(ReplySubscriptionEditing.Target)

        /// A sentence for the sheet to show. Never carries the underlying error, for the reason
        /// ``describe(_:)`` gives.
        case failed(String)
    }

    /// Finds the post behind a link, as the account that is to follow it knows the post.
    ///
    /// Through the account's own instance, with `resolve` — the same step that lets a second
    /// account act on a post. A link can name a post on any server, and the conversation has to be
    /// asked for by the id this instance files it under.
    public func resolveReplyTarget(_ urlString: String, accountID: UUID) async -> ReplyTargetResolution {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard
            let url = URL(string: trimmed),
            let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http",
            url.host() != nil
        else {
            return .failed(String(localized: "That is not a link to a post."))
        }

        guard let account = account(withID: accountID) else {
            return .failed(String(localized: "That account is no longer set up."))
        }

        let client: MastodonClient
        do {
            guard case .mastodon(_, let connected) = try AccountConnections().connect(account) else {
                return .failed(String(localized: "Replies can only be followed with a Mastodon account."))
            }
            client = connected
        } catch {
            return .failed(String(localized: "\(account.displayName) is signed out. Sign in again to follow replies with it."))
        }

        do {
            guard let status = try await client.resolveStatus(url: url) else {
                return .failed(String(localized: "\(account.displayName)'s server cannot find a post at that address."))
            }
            // The displayed status, as everywhere a post is acted on: a link to a boost is a link
            // to the post it carries, and the boost itself has no replies.
            let post = status.displayStatus
            return .resolved(ReplySubscriptionEditing.Target(
                accountID: account.id,
                statusID: post.id.rawValue,
                statusURLString: post.url ?? post.uri
            ))
        } catch MastodonError.tokenRevoked {
            return .failed(String(localized: "\(account.displayName) is no longer authorised. Sign in to it again."))
        } catch {
            return .failed(String(localized: "Could not reach \(account.displayName)'s server."))
        }
    }

    /// Lets the rest of the app catch up with a subscription that was just made, changed or removed.
    ///
    /// The record goes out on the debounced push like any other local change. The Mastodon refresh
    /// is what fills a new subscription's list now rather than at the next tick, which for a post
    /// the reader is looking at would read as the subscription not having worked.
    public func replySubscriptionsChanged() {
        syncSoon()
        Task { [coordinator] in
            await coordinator.refresh(.mastodonFeeds, trigger: .manual)
        }
    }

    /// Says that a row cannot be acted on, in the same words every other such failure uses.
    ///
    /// For the two actions that open something before they do anything — the reply composer and the
    /// mute confirmation. Both need the row's stored payload to decode, and when it does not there
    /// is nothing to open; without this the menu item would simply do nothing at all, which is
    /// indistinguishable from the app being broken.
    public func reportUnusableStatus() {
        report(.notAStatus)
    }

    /// One of the reader's accounts, by id.
    private func account(withID id: UUID) -> AccountRecord? {
        var descriptor = FetchDescriptor<AccountRecord>(predicate: #Predicate { $0.id == id })
        descriptor.fetchLimit = 1
        return try? modelContext.fetch(descriptor).first
    }

    /// Publishes a failure and hands the same sentence back to the caller.
    ///
    /// Both, deliberately: the property is what raises the alert, and the return value is what
    /// makes this testable without a window.
    @discardableResult
    private func report(_ failure: StatusInteractions.Failure) -> String {
        let message = Self.describe(failure)
        lastActionFailure = message
        return message
    }

    /// The main-actor context this class writes through.
    ///
    /// Its own, rather than a view's `@Environment(\.modelContext)`: this is called from a menu
    /// action, and the row being mutated belongs to whichever context fetched it. `mainContext` is
    /// the one every view's environment context *is* on this platform, so a save here is the same
    /// save a view would have made.
    private var modelContext: ModelContext { container.mainContext }

    /// Turns a failure into a sentence, case by case.
    ///
    /// Never interpolates the error. A `MastodonError` or an `HTTPError` can carry the request that
    /// produced it, and that request's `Authorization` header is the account's access token — so
    /// printing one would put a credential on screen. Each case decides what it may contribute,
    /// and the account's display name is the most any of them says.
    private static func describe(_ failure: StatusInteractions.Failure) -> String {
        switch failure {
        case .notAStatus:
            String(localized: "That only works on Mastodon posts.")
        case .missingCredential(let account):
            String(localized: "\(account) is signed out. Sign in again to act as it.")
        case .invalidServerURL(let account):
            String(localized: "\(account) has no usable server address.")
        case .writeNotAuthorized(let account):
            // The case a reader hits first after each of these features ships, so it says what to
            // do rather than what went wrong: the token was granted before the app asked for the
            // scope the action needs, and only signing in again can widen it. It names the button
            // in so many words — there is a Reauthorise on the account's row in Settings, and a
            // message that only says "sign in again" sends people to Add Account instead.
            String(localized: "\(account) has not allowed this yet. Use Reauthorise on its row in Settings to grant it.")
        case .tokenRevoked(let account):
            String(localized: "\(account) is no longer authorised. Sign in to it again.")
        case .notFoundOnInstance(let account):
            String(localized: "\(account)'s server cannot find this post.")
        case .rejected(let account):
            // The instance said what was wrong with it, in the response body, and that body is
            // deliberately not repeated here — see `StatusInteractions.Failure`. Length is what it
            // is nearly always, so length is what this names.
            String(localized: "\(account)'s server would not accept that. It may be too long.")
        case .noAuthorToMute:
            String(localized: "This post does not say enough about its author to mute them.")
        case .pollNotEditable:
            String(localized: "Posts with a poll cannot be edited here.")
        case .failed:
            String(localized: "That did not work. The server may be unreachable.")
        }
    }

    // MARK: - Reporting

    private func record(_ report: RefreshReport) {
        lastReport = report
        failures = report.failures

        // The background-refresh diary is written where a *scheduled* wake happens — the
        // registered `BGTaskScheduler` handler on iOS, the activity block on macOS — and not from
        // here. This used to record any feed cadence that ran while the Mac was not frontmost, which counted
        // something real but not the same something the iOS figure counts. See
        // ``BackgroundRefresh/recordRun(at:)``.
    }

    // MARK: - Platform lifecycle

    private func observeLifecycle() {
        #if os(macOS)
        // The Mac keeps this app open for days, so the two things that matter are: stop polling
        // when the window is not visible, and catch up immediately after the machine wakes.
        add(NSApplication.didChangeOcclusionStateNotification) { [weak self] in
            guard let self else { return }
            let isVisible = NSApp.occlusionState.contains(.visible)
            let pauseWhenHidden = settings.refresh.pauseWhenHidden
            // A window coming back after a long time hidden is an activation, and the position
            // behind it is as stale as a launch's. Declines to re-close the gate after a short
            // absence — see `armPositionMerge()`.
            if isVisible { armPositionMerge() }
            enqueueLifecycle { [coordinator] in
                if isVisible {
                    await coordinator.resume(trigger: .activated)
                } else if pauseWhenHidden {
                    await coordinator.pause()
                }
            }
        }

        // The Mac's own background refresh, and the answer to it not working at all.
        //
        // The occlusion pause above is right — polling behind a hidden window is battery spent on
        // nobody — but on its own it meant a Mac with the window covered refreshed *nothing* until
        // somebody brought it back to the front. The system's own scheduler covers that window,
        // which is the same division of labour iOS has: the app's timers while it is on screen,
        // the OS while it is not. See ``BackgroundRefresh``.
        //
        // `refreshDue` rather than `resume`, deliberately: resuming would restart the timers and
        // clear the pause, so the first background wake would undo the very pause it exists to
        // work around.
        //
        // Registered here rather than scheduled here: ``start()`` submits the request a few lines
        // after calling this, and both platforms go through that one call site.
        BackgroundRefresh.setOperation { [coordinator] in
            await coordinator.refreshDue(trigger: .backgroundTask)
        }

        // Found by the app delegate from here rather than handed to it by the app: SwiftUI builds
        // the delegate itself, and this is the one place both are known to exist.
        QuitDelegate.services = self

        add(NSWorkspace.didWakeNotification, center: NSWorkspace.shared.notificationCenter) { [weak self] in
            guard let self else { return }
            // Not chained: this is a whole feed walk, not a state transition, and putting it in
            // the lifecycle chain would make the next pause wait minutes for it.
            Task { [coordinator] in
                await coordinator.refreshAll(trigger: .systemWake)
            }
        }
        #endif

        #if os(iOS)
        // The iOS half of the same job, and it was simply missing — there was a `#if os(macOS)`
        // block and nothing else, so on a phone the timers started once at launch and were never
        // touched again.
        //
        // That is not a small omission on iOS, because the system *suspends* the process. A
        // sleeping timer task does not fire while suspended and does not fire on resume either: it
        // resumes its `Task.sleep` against a clock that has since moved on, so a phone that has
        // been in a pocket for an hour comes back and waits out the remainder of a thirty-second
        // sleep before it thinks to check anything. The visible symptom is a device that syncs
        // once when you launch it and then appears never to poll again — which is exactly what a
        // server log showed: one request from the phone against dozens from the Mac.
        add(UIApplication.didBecomeActiveNotification) { [weak self] in
            guard let self else { return }
            // The phone is the device this matters most on: the process is suspended while the
            // other device is read, so what is on screen when it comes back can be a day old.
            armPositionMerge()

            // Asked again only while the last request stands declined. The usual way out of a
            // refusal is a trip to Settings and back, and without this the settings screen went
            // on reporting it until the app next left the screen. An accepted request is left
            // alone: re-submitting would push its start date back on every activation.
            if let refusal = BackgroundRefresh.diagnostics.refusal, refusal != .cadencesOff {
                BackgroundRefresh.schedule(after: settings.refresh.backgroundRefreshSeconds, trigger: .activated)
            }

            enqueueLifecycle { [coordinator] in
                // `resume` rather than `refreshAll`: it restarts the timers *and* runs whatever was
                // missed, so the phone catches up on the way in rather than on the next tick.
                await coordinator.resume(trigger: .activated)
            }
        }

        // The switch in Settings, flipped while the app was running or suspended. Logged because
        // it is the one input to the scheduler that nothing else in the log would show changing.
        add(UIApplication.backgroundRefreshStatusDidChangeNotification) { [weak self] in
            guard let self else { return }
            BackgroundRefresh.log(.statusChanged, detail: BackgroundRefresh.systemState())
            BackgroundRefresh.schedule(after: settings.refresh.backgroundRefreshSeconds, trigger: .statusChanged)
        }

        add(UIApplication.didEnterBackgroundNotification) { [weak self] in
            guard let self else { return }
            // Asked for here because this is the moment the answer is known: the app is leaving,
            // so whatever the timers would have done next has to be done by the system instead.
            BackgroundRefresh.schedule(after: settings.refresh.backgroundRefreshSeconds, trigger: .enteredBackground)

            // The last fold of the session is written by the timeline from this same notification,
            // and the debounce that would have pushed it does not survive being suspended. This
            // runs asynchronously, so the flush — a synchronous observer of the same notification
            // — has already queued that record by the time the outbox is read.
            syncBeforeLeaving()
            enqueueLifecycle { [coordinator] in
                // Paused rather than left running: the work would not complete anyway once the
                // process is suspended, and a half-finished ingest is the thing the two-cursor
                // scheme exists to make survivable rather than something to invite.
                //
                // `honouringPreference: false`, because "pause when hidden" is a macOS choice
                // about polling behind a hidden window. Here the process is about to be suspended
                // either way, and skipping the pause only means `resume` declines to catch up —
                // which is precisely how a phone ended up refreshing once per launch and never
                // again.
                await coordinator.pause(honouringPreference: false)
            }
        }
        #endif

        add(processInfoPowerStateNotification) { [weak self] in
            guard let self else { return }
            let isLowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
            Task { [coordinator] in
                await coordinator.setLowPowerMode(isLowPower)
            }
        }
    }

    private var processInfoPowerStateNotification: Notification.Name {
        NSNotification.Name.NSProcessInfoPowerStateDidChange
    }

    /// Runs one lifecycle transition after the previous one has finished.
    ///
    /// Ordering only, not exclusion: the coordinator is an actor and already serialises its own
    /// state. What this adds is that pause-then-resume reaches it in that order — see
    /// ``lifecycleTail``.
    private func enqueueLifecycle(_ work: @escaping @Sendable () async -> Void) {
        let previous = lifecycleTail
        lifecycleTail = Task { @MainActor in
            await previous?.value
            await work()
        }
    }

    private func add(
        _ name: Notification.Name,
        center: NotificationCenter = .default,
        handler: @escaping @MainActor () -> Void
    ) {
        lifecycleObservers.append(center.addObserver(forName: name, object: nil, queue: nil) { _ in
            // Hopped onto the main actor rather than asserted into it.
            //
            // `addObserver(forName:object:queue:using:)` with `queue: .main` does *not* guarantee
            // the block runs on the main thread's dispatch queue — `OperationQueue.main` can run
            // it synchronously on whichever thread posted the notification. `MainActor
            // .assumeIsolated` then trips a libdispatch queue assertion and kills the process:
            //
            //     BUG IN CLIENT OF LIBDISPATCH: Assertion failed:
            //     Block was not expected to execute on queue [com.apple.main-thread]
            //
            // Which is what happened on macOS the moment a Mastodon sign-in came back from the
            // browser — the auth sheet closing posts an occlusion change from a background thread.
            // The hop costs a turn of the run loop and cannot be wrong.
            Task { @MainActor in handler() }
        })
    }
}

/// Writes the app icon badge.
///
/// Wrapped so `BadgePublisher` — which is where the *policy* about when a badge may be written
/// lives — has no platform code in it, and so the app can be built for a target that has no badge
/// without that policy needing a conditional.
enum BadgeSetter {

    static func set(_ count: Int) async {
        #if os(macOS)
        await MainActor.run {
            NSApp.dockTile.badgeLabel = count > 0 ? String(count) : nil
        }
        #else
        // Asked for the first time there is actually a number to show.
        //
        // `setBadgeCount` is silently ignored on iOS without authorisation, and nothing had ever
        // requested it — so the badge could not appear on a phone however well refreshing worked,
        // which is most of what "nothing happens unless I open the app" looks like from the home
        // screen. The plan called for this at first run; on reflection this is the better moment,
        // because a prompt that arrives with a count behind it can be answered on the merits,
        // where one on a first launch with no accounts yet is a prompt about nothing. A denial is
        // effectively permanent — only Settings can undo it — so when it is asked matters.
        if count > 0 {
            await requestBadgeAuthorizationIfNeeded()
        }
        try? await UNUserNotificationCenter.current().setBadgeCount(count)
        #endif
    }

    #if !os(macOS)
    /// Requests badge authorisation, once, and only while it has never been answered.
    ///
    /// `.badge` alone: this app sends no notifications and plays no sounds, and asking for
    /// permissions it will never use is how an app gets refused the one it needs.
    private static func requestBadgeAuthorizationIfNeeded() async {
        let center = UNUserNotificationCenter.current()
        guard await center.notificationSettings().authorizationStatus == .notDetermined else { return }
        _ = try? await center.requestAuthorization(options: [.badge])
    }
    #endif
}
