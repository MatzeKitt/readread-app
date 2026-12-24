import Foundation
import Sentry

/// Reports crashes to Rustrak, a self-hosted error tracker that takes the reports of Sentry's SDK.
///
/// This file is the same in all of our apps, so change it in all of them. What differs is in
/// `CrashReporterDSN.swift`.
///
/// Only crashes are reported, with as little about the user as possible. What a report contains is
/// disclosed in the README, so update that when changing the options below.
@MainActor
enum CrashReporter {
    /// The `UserDefaults` key of the setting that turns the reports off.
    nonisolated static let enabledKey = "sendsCrashReports"

    /// On unless the user turned it off.
    static var isEnabled: Bool {
        let defaults = UserDefaults.standard
        return defaults.object(forKey: enabledKey) == nil || defaults.bool(forKey: enabledKey)
    }

    private static var dsn: String? {
        #if DEBUG
        // A debug build reports nothing, unless it's given a DSN to try the reports out.
        ProcessInfo.processInfo.environment["CRASH_REPORTER_DSN"]
        #else
        projectDSN.isEmpty ? nil : projectDSN
        #endif
    }

    private static var observer: (any NSObjectProtocol)?

    /// Starts reporting, unless it's turned off, and follows the setting from then on. To be called
    /// first thing at launch, as crashes before that go unnoticed.
    static func start() {
        guard observer == nil, dsn != nil else { return }
        update()
        observer = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification,
            object: nil,
            queue: .main
        ) { _ in
            MainActor.assumeIsolated { update() }
        }
    }

    private static func update() {
        guard isEnabled != SentrySDK.isEnabled else { return }
        if isEnabled {
            SentrySDK.start(options: options())
        } else {
            SentrySDK.close()
        }
    }

    private static func options() -> Options {
        let options = Options()
        options.dsn = dsn
        options.sendDefaultPii = false
        options.beforeSend = prepare
        // Swizzling is what records network requests, touches and screens. It would also add
        // tracing headers to the requests the app sends to other servers.
        options.enableSwizzling = false
        options.enableNetworkBreadcrumbs = false
        options.enableCaptureFailedRequests = false
        options.enableAutoBreadcrumbTracking = false
        // Would send something at every launch, not only after a crash.
        options.enableAutoSessionTracking = false
        options.sendClientReports = false
        // Guesses rather than crashes: the app hung, or the system ended it.
        options.enableAppHangTracking = false
        options.enableWatchdogTerminationTracking = false
        return options
    }

    /// Drops reports that aren't about the app, and removes what would tie the reports of one device
    /// together: the random ID the SDK gives every installation, and the hash it makes of the
    /// device's own ID.
    ///
    /// Not isolated, as the SDK calls it on a background thread.
    private nonisolated static func prepare(_ event: Event) -> Event? {
        // A process the app started, like a command line tool, inherits the SDK's crash handler. When
        // it crashes, the SDK reports the app instead, but finds no crashed thread in it.
        if let threads = event.threads, !threads.isEmpty, !threads.contains(where: { $0.crashed == true }) {
            return nil
        }
        event.user = nil
        event.context?["app"]?["device_app_hash"] = nil
        return event
    }
}
