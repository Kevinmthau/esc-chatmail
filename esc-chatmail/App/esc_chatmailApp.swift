//
//  esc_chatmailApp.swift
//  esc-chatmail
//
//  Created by Kevin Thau on 9/1/25.
//

import SwiftUI
import GoogleSignIn

private let appStartTime = Date()

private func logStartupTiming(_ message: String) {
    let elapsed = Date().timeIntervalSince(appStartTime)
    Log.diagnostic(.startup, level: .info, "STARTUP[\(String(format: "%.3f", elapsed))s]: \(message)", category: .general)
}

@main
struct esc_chatmailApp: App {
    @StateObject private var dependencies = Dependencies.shared
    @Environment(\.scenePhase) var scenePhase
    #if os(iOS)
    @UIApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    #elseif os(macOS)
    @NSApplicationDelegateAdaptor(MacAppDelegate.self) var appDelegate
    #endif

    @State private var isInitialized = false

    private var isRunningUnitTests: Bool {
        RuntimeEnvironment.isRunningUnitTests
    }

    init() {
        // First, before anything below touches the disk: a Mac unit-test host
        // that is unsandboxed, or was not started by Mac.xctestplan, exits
        // here (`MacUnitTestHostPolicy`). `MacUnitTestHostPolicyTests` pins
        // this position from the source text.
        #if os(macOS)
        MacUnitTestHostGuard.exitUnlessPermitted()
        #endif

        // Second, before anything touches the disk: one process at a time in this container.
        // A second one brings the first forward and exits (`MacSingleInstanceGuard`).
        // `MacSingleInstanceGuardSourceTests` pins this position from the source text.
        #if os(macOS)
        MacSingleInstanceGuard.takeLockOrExit()
        #endif

        logStartupTiming("App init started")

        // When hosting unit tests, load the shared Core Data stack now —
        // synchronously, before XCTest starts executing tests. Some tests
        // construct services whose initializers default to
        // `coreDataStack: .shared`; the first such touch would otherwise
        // lazily load the model and store mid-suite, re-registering global
        // entity↔class mappings concurrently with running tests.
        if isRunningUnitTests {
            _ = CoreDataStack.shared.persistentContainer
            logStartupTiming("Unit test host — shared Core Data stack preloaded")
        }

        configureGoogleSignIn()
        logStartupTiming("GoogleSignIn configured")

        configureBackgroundTasks()
        logStartupTiming("BackgroundTasks configured")

        // Setup attachment directories
        AttachmentPaths.setupDirectories()
        logStartupTiming("Directories setup")

        // The private-network rule list every email web view loads with. It compiles in a few
        // milliseconds, and a web view made before it is ready waits for it rather than loading
        // without it (`EmailWebContentNetworkRules`), so it starts here, ahead of the first one.
        EmailWebContentNetworkRules.shared.prepare()
        if isRunningUnitTests {
            // The unit-test host waits for it (bounded), so no test sees a load deferred for a
            // compile still in flight: tests load web views synchronously and expect them ready.
            // `App.init` runs before the application's run loop starts (`UIApplicationMain` on
            // iOS, `NSApplicationMain` on the Mac), so nothing else is on the main queue yet and
            // this only lets the compile's callback in.
            let deadline = Date(timeIntervalSinceNow: 5)
            while !EmailWebContentNetworkRules.shared.permitsLoading, Date() < deadline {
                RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.01))
            }
            logStartupTiming("Unit test host — email web content network rules \(EmailWebContentNetworkRules.shared.state)")
        }

        // Before any restore can publish or drop a session, background launches
        // included. Not in the unit-test host, whose tests must not write the
        // host app's real defaults.
        if !isRunningUnitTests {
            SettingsAppAccountPublisher.shared.start(observing: AuthSession.shared)
            #if os(iOS)
            // MetricKit's crash, hang and exit payloads, kept on the device for Share
            // Diagnostics. Its file work is on a utility queue and never awaited.
            MetricKitDiagnosticsRecorder.shared.start()
            // Four in-memory caches (`BackgroundMemoryTrim`) emptied each time the app enters
            // the background, so a suspended process and a background task's wake in it start
            // without what they held; a parse or a preview decode under way then still stores
            // its result. Starting it creates none of the caches.
            BackgroundMemoryTrimmer.shared.start()
            #endif
            #if os(macOS)
            // The file of an image pasted into a reply is removed when its import ends. One
            // whose import never ran, because its chat was closed first, goes here, where no
            // import can be reading it.
            PastedImageFile.removeAll()
            #endif
        }

        // NOTE: Fresh install check and auth restoration moved to initializeApp()
        // to properly await async operations before showing ContentView
        logStartupTiming("App init complete")
    }
    
    var body: some Scene {
        #if os(macOS)
        // One window, not a window group. `ChatReplyComposerDirectory` lets only
        // the newest composer write a conversation's draft, so two windows on
        // one chat would fight over it; a `Window` scene cannot be opened twice.
        //
        // Closing it quits the app. That is the decided behavior (2026-11-11),
        // not a side effect to fix: the app does not keep running and syncing
        // with its window closed, as Mail does. SwiftUI quits an app whose one
        // `Window` closes, but not while the Settings window below is open, so
        // `MacAppDelegate` also quits when this window closes
        // (`MacMainWindowPolicy`). Quitting goes through that delegate either
        // way, which holds it for a send in flight. A `WindowGroup` here would
        // leave the app running with no window, unless the delegate also
        // returned true from
        // `applicationShouldTerminateAfterLastWindowClosed(_:)`
        // (`docs/mac-app-plan.md`, "Closing the window").
        Window("MushMail", id: MacMainWindowPolicy.windowID) {
            rootContent
                // Room for the sidebar's narrowest width beside a readable chat.
                .frame(minWidth: 700, minHeight: 480)
        }
        .defaultSize(width: 900, height: 860)
        .commands {
            // Sign Out… in the app menu, under the Settings… item the scene
            // below adds. The Settings window has the same command as a button.
            SignOutCommands()
            MailboxCommands()
        }

        // The app menu's Settings… (Command-Comma): the account, Sign Out… and
        // the version, where iOS has its page in the Settings app.
        Settings {
            settingsContent
        }
        #else
        WindowGroup {
            rootContent
        }
        #endif
    }

    #if os(macOS)
    /// The Settings window's content. Nothing to act on until `initializeApp()`
    /// has finished, as for the mailbox window: before that the session is the
    /// unrestored placeholder, and a sign-out asked for then would start an
    /// auth transition ahead of the fresh-install check and the launch restore.
    /// The unit-test host never initializes, so it never mounts the view.
    @ViewBuilder
    private var settingsContent: some View {
        if isInitialized {
            MacSettingsView(authSession: dependencies.authSession)
        } else {
            ProgressView()
                .controlSize(.small)
                .frame(width: MacSettingsPolicy.windowWidth, height: 120)
        }
    }
    #endif

    /// The window's content on both platforms: the loading view until
    /// `initializeApp()` finishes, then `ContentView`.
    private var rootContent: some View {
        Group {
            if isInitialized {
                ContentView()
                    .environment(\.managedObjectContext, dependencies.viewContext)
                    .environmentObject(dependencies)
                    .environmentObject(dependencies.authSession) // backward compatibility
                    .onOpenURL { url in
                        GIDSignIn.sharedInstance.handle(url)
                    }
                    .onChange(of: dependencies.authSession.isAuthenticated) { _, isAuthenticated in
                        handleAuthStateChange(isAuthenticated)
                    }
                    .onChange(of: dependencies.authSession.requiresReauthentication) { _, isRequired in
                        handleReauthenticationRequirementChange(isRequired)
                    }
            } else {
                AppLoadingView()
                    .task {
                        logStartupTiming("AppLoadingView.task started")
                        await initializeApp()
                    }
            }
        }
        // Attached to the container, not ContentView: a scene-phase change
        // during cold-start initialization (AppLoadingView showing) must
        // still reach the handler. Attached inside `isInitialized`, a
        // backgrounding during init was dropped entirely — no background
        // task was armed for that session, and `onChange` never delivers
        // the current phase retroactively when ContentView later appears.
        .onChange(of: scenePhase) { oldPhase, newPhase in
            handleScenePhaseChange(newPhase)
        }
    }

    private func initializeApp() async {
        logStartupTiming("initializeApp() started")
        // An interval for Instruments, and a warning line where the launch went over its
        // budget, which a Release build otherwise has no trace of (`SyncRunDurationPolicy`;
        // architecture review 2026-11, observability-errors#5). Judged on every exit.
        let launchInterval = AppSignposts.begin("InitializeApp")
        let launchStartedAt = CFAbsoluteTimeGetCurrent()
        defer {
            AppSignposts.end(launchInterval)
            let duration = CFAbsoluteTimeGetCurrent() - launchStartedAt
            if SyncRunDurationPolicy.isOverBudget(duration, budget: .launch) {
                Log.warning(
                    "Launch initialization took \(unredacted: SyncTimingRecorder.formatDuration(duration))\(unredacted: SyncRunDurationPolicy.overBudgetSuffix(.launch))",
                    category: .general
                )
            }
        }

        // Unit tests run hosted inside this process. Keep the app idle so its
        // startup machinery (fresh-install handling, Core Data store load,
        // CacheCoordinator's global save observer, maintenance scheduling,
        // auth restore, sync, ContentView's fetch requests) never runs
        // concurrently with the test suite. CacheCoordinator in particular
        // reacts to *every* NSManagedObjectContextDidSave in the process —
        // including saves of per-test in-memory stacks — scheduling async
        // Core Data work on test contexts that races the tests themselves.
        if isRunningUnitTests {
            logStartupTiming("Unit test host detected — app initialization skipped")
            return
        }

        // 1. Fresh-install cleanup and store loading are single-flight because
        // a cold BGTask launch may request the same prerequisites concurrently.
        guard await AppStartupBootstrap.shared.preparePersistenceUntilReady() else {
            logStartupTiming("Persistence bootstrap stopped before readiness")
            return
        }
        // The tombstone sweep and CacheCoordinator's start are inside that single
        // flight (`AppStartupBootstrap`'s process-services operation), so a cold
        // background launch, which never reaches here, has them too.
        logStartupTiming("Fresh-install, Core Data and process-services bootstrap complete")

        // Made now, before the restore and the first sync: its `.syncCompleted` re-arm
        // subscribes as it is made (`MailboxLaunchPassService`).
        _ = dependencies.mailboxLaunchPasses

        // Maintenance scheduling is fire-and-forget: the pending-request fetch
        // is an unbounded, uncancellable XPC round-trip (getPendingTaskRequests
        // has no timeout) and nothing downstream consumes its result, so it
        // must not gate auth restore or the first frame — a wedged scheduler
        // daemon would otherwise pin the app on AppLoadingView forever.
        // Launch-handler registration already happened in App.init().
        Task { @MainActor in
            await DatabaseMaintenanceService.shared.scheduleMaintenanceTasks()
            logStartupTiming("Database maintenance scheduled")
        }

        // 2. Restore auth session (after cleanup complete). A cold background
        // launch may already own this single-flight phase, in which case the UI
        // joins it instead of starting a second account transition.
        guard await AppStartupBootstrap.shared.restoreAuthenticationIfNeeded() else {
            logStartupTiming("Auth bootstrap failed")
            return
        }
        logStartupTiming("Auth restored")

        if reconcileAbandonedOptimisticSendsIfAuthenticated() {
            logStartupTiming("Abandoned optimistic sends reconciled")
        }

        // Start app-scoped foreground sync as soon as auth is available.
        // Scene callbacks may not fire during cold-start when already active.
        // If the user backgrounded the app while initialization was still
        // running, the `.background` transition may have fired before auth was
        // restored (arming nothing); arm the background tasks now instead —
        // starting foreground sync here would leave it running with no
        // matching stop, and the session would otherwise end with nothing
        // armed. Gated on canAccessMailbox (not isAuthenticated): revoked
        // credentials must start no sync work in either direction, matching
        // the reauthentication flow's contract. The Mac always starts the
        // session here: it has no BGTasks, and the session runs until quit.
        //
        // `scenePhase` cannot be consulted here: this method runs inside
        // AppLoadingView's `.task` closure, which captured the App-struct
        // copy from the launch render — `@Environment` stores its resolved
        // value inline, so that copy's `scenePhase` stays frozen at its
        // launch-time value. Ask UIKit for the live state instead.
        performSyncAction(
            AppLifecyclePolicy.syncActionAfterInitialization(
                platform: .current,
                isApplicationInBackground: isApplicationInBackground,
                canAccessMailbox: dependencies.authSession.canAccessMailbox
            ),
            reason: "appInitialized"
        )

        #if os(macOS)
        // Started only now, so an event can never start the session before
        // the startup order above is satisfied — the same reason the iOS
        // `.active` handler waits for `isInitialized`.
        MacSystemLifecycleObserver.shared.start { event in
            handleSystemEvent(event)
        }
        #endif

        // 4. Ready to show main UI
        isInitialized = true
        // A held account (the restore above could not reach Google) is retried
        // from here on: on Try Again, on the path's return, on foregrounding.
        // Only now, so no retry can run ahead of the launch's own restore.
        dependencies.launchRestoreRetryCoordinator.start(isInBackground: isApplicationInBackground)
        await dependencies.telemetryClient.record(
            TelemetryEvent(
                name: .appLaunch,
                attributes: [.outcome: "initialized"]
            )
        )
        logStartupTiming("initializeApp() complete")

        // 5. Prewarm WebKit after UI becomes available to avoid launch-path contention.
        Task { @MainActor in
            guard await Task.sleepUnlessCancelled(nanoseconds: 2_000_000_000) else { return }
            AppPrewarmer.prewarmWebKitIfNeeded()
            logStartupTiming("WebKit prewarm triggered (post-init)")
        }
    }

    private func configureGoogleSignIn() {
        GIDSignIn.sharedInstance.configuration = GIDConfiguration(
            clientID: GoogleConfig.clientId
        )
        // The launch restore's deadline: AppAuth's token requests time out
        // instead of holding the auth-transition gate on a stalled link.
        GoogleAuthTransport.install()
    }
    
    private func configureBackgroundTasks() {
        #if os(iOS)
        BackgroundSyncManager.shared.registerBackgroundTasks()
        // The mailbox-wide launch passes' power-only processing task: registered here, before
        // anything can submit it, which only `MailboxLaunchPassService` does once a session
        // has started the passes.
        _ = LaunchRepairBackgroundTask.shared
        #endif
        // Constructing the singleton registers the three maintenance launch
        // handlers. BGTaskScheduler only delivers a task whose handler was
        // registered before the end of app launch, and a cold BGTask launch is
        // the normal delivery path for an eligible maintenance request — so
        // registration must not wait for initializeApp() to touch the service
        // lazily after the first frame. On the Mac this only records the jobs;
        // `scheduleMaintenanceTasks()` starts their activities.
        _ = DatabaseMaintenanceService.shared
    }

    /// UIKit's live application state, for the reason `initializeApp()`
    /// gives. The Mac has no such state and counts as in the foreground.
    private var isApplicationInBackground: Bool {
        #if os(iOS)
        UIApplication.shared.applicationState == .background
        #else
        false
        #endif
    }
    
    private func handleScenePhaseChange(_ newPhase: ScenePhase) {
        // The scene-phase observer sits outside the `isInitialized` gate, so it
        // can fire in the unit-test host; keep the app's machinery idle there
        // for the same reasons `initializeApp()` no-ops (touching the shared
        // Dependencies graph mid-suite races the tests).
        if isRunningUnitTests { return }

        // `.background` (iOS): stop foreground sync, then arm the background
        // tasks (`armBackgroundTasksForSceneBackground()` below). On the Mac a
        // hidden, minimized or closed window changes nothing: the app keeps
        // running, and so does the session.
        //
        // `.active`: foreground sync is now app-scoped (independent of the
        // conversation list lifecycle). Also process pending actions and
        // duplicate cleanup. Gated on `isInitialized`: with the observer
        // attached outside the gate, a pre-init activation could start
        // foreground sync before the bootstrap has started CacheCoordinator and
        // restored auth (a cold background launch's bootstrap can own both) —
        // init's completion starts sync itself once the startup order is
        // satisfied.
        let reason = newPhase == .background ? "sceneBackground" : "sceneActive"
        performSyncAction(
            AppLifecyclePolicy.syncAction(
                forScenePhase: newPhase,
                platform: .current,
                isInitialized: isInitialized,
                canAccessMailbox: dependencies.authSession.canAccessMailbox
            ),
            reason: reason
        )
        // Ignored until `initializeApp()` has started the coordinator.
        dependencies.launchRestoreRetryCoordinator.handle(
            LaunchRestoreRetryPolicy.response(toScenePhase: newPhase, platform: .current)
        )
    }

    /// Mac only: activation, system sleep and wake
    /// (`MacSystemLifecycleObserver`). The session pauses for sleep and starts
    /// again, syncing at once, on wake and on activation.
    private func handleSystemEvent(_ event: AppLifecyclePolicy.SystemEvent) {
        let reason: String
        switch event {
        case .applicationDidBecomeActive:
            reason = "applicationDidBecomeActive"
        case .systemWillSleep:
            reason = "systemWillSleep"
        case .systemDidWake:
            reason = "systemDidWake"
        }
        performSyncAction(
            AppLifecyclePolicy.syncAction(
                forSystemEvent: event,
                canAccessMailbox: dependencies.authSession.canAccessMailbox
            ),
            reason: reason
        )
        dependencies.launchRestoreRetryCoordinator.handle(
            LaunchRestoreRetryPolicy.response(toSystemEvent: event)
        )
    }

    private func performSyncAction(_ action: AppLifecyclePolicy.SyncAction, reason: String) {
        switch action {
        case .none:
            break
        case .startForegroundSync:
            startForegroundSyncSession(
                reason: reason,
                triggerImmediateSync: true,
                processPendingActionsIfStarted: true
            )
        case .stopForegroundSync:
            dependencies.foregroundSyncCoordinator.stop(reason: reason)
        case .stopForegroundSyncAndArmBackgroundTasks:
            dependencies.foregroundSyncCoordinator.stop(reason: reason)
            armBackgroundTasksForSceneBackground()
        case .armBackgroundTasks:
            armBackgroundTasksForSceneBackground()
        }
    }

    /// iOS only; `AppLifecyclePolicy` never asks the Mac to arm, since it has
    /// no BGTasks.
    private func armBackgroundTasksForSceneBackground() {
        #if os(iOS)
        // Arming policy (auth gate, guarded submits, the background
        // assertion covering the async pending checks) lives in the
        // manager so it stays testable — unconditional scheduling here
        // once postponed the processing task indefinitely, because a
        // re-submit with a pending identifier REPLACES the pending
        // request. The manager's gate is canAccessMailbox, so revoked
        // credentials arm nothing.
        dependencies.backgroundSyncManager.armBackgroundTasksForSceneBackground()
        #endif
    }

    private func handleAuthStateChange(_ isAuthenticated: Bool) {
        if isAuthenticated,
           dependencies.authSession.canAccessMailbox,
           AppLifecyclePolicy.allowsForegroundSyncStartOnAuthChange(platform: .current, scenePhase: scenePhase) {
            reconcileAbandonedOptimisticSendsIfAuthenticated()
            startForegroundSyncSession(
                reason: "authBecameAuthenticated",
                triggerImmediateSync: true,
                processPendingActionsIfStarted: true
            )
        } else if isAuthenticated,
                  dependencies.authSession.canAccessMailbox,
                  AppLifecyclePolicy.armsBackgroundTasksOnAuthChange(
                      platform: .current,
                      isApplicationInBackground: isApplicationInBackground
                  ) {
            // A held account's restore that finished after the app went to the
            // background: the scene's background arm ran while nobody was signed
            // in and armed nothing, so nothing else would before the next launch.
            armBackgroundTasksForSceneBackground()
        } else if !isAuthenticated {
            dependencies.foregroundSyncCoordinator.stop(reason: "authBecameUnauthenticated")
            dependencies.mailboxLaunchPasses.cancel()
        }
    }

    private func handleReauthenticationRequirementChange(_ isRequired: Bool) {
        if isRequired {
            dependencies.foregroundSyncCoordinator.stop(reason: "reauthenticationRequired")
            // Stopped as they were started, with the session.
            dependencies.mailboxLaunchPasses.cancel()
        } else if dependencies.authSession.canAccessMailbox,
                  AppLifecyclePolicy.allowsForegroundSyncStartOnAuthChange(platform: .current, scenePhase: scenePhase) {
            reconcileAbandonedOptimisticSendsIfAuthenticated()
            startForegroundSyncSession(
                reason: "reauthenticationCompleted",
                triggerImmediateSync: true,
                processPendingActionsIfStarted: true
            )
        }
    }

    @discardableResult
    private func reconcileAbandonedOptimisticSendsIfAuthenticated() -> Bool {
        guard dependencies.authSession.canAccessMailbox else { return false }
        return dependencies.makeSendService().reconcileAbandonedOptimisticSendMutations()
    }

    private func startForegroundSyncSession(
        reason: String,
        triggerImmediateSync: Bool,
        processPendingActionsIfStarted: Bool
    ) {
        let startedSession = dependencies.foregroundSyncCoordinator.start(
            reason: reason,
            triggerImmediateSync: triggerImmediateSync
        )
        if startedSession {
            // The mailbox-wide launch passes, once the session can reach the mailbox.
            dependencies.mailboxLaunchPasses.start()
        }

        guard processPendingActionsIfStarted, startedSession else {
            return
        }

        Task {
            let hadPendingActions = await dependencies.pendingActionsManager.pendingActionCount() > 0
            await dependencies.pendingActionsManager.processAllPendingActions()
            if hadPendingActions {
                await MainActor.run {
                    dependencies.foregroundSyncCoordinator.triggerSyncAfterCurrent(
                        reason: "\(reason)PostPendingActions",
                        force: true
                    )
                }
            }
        }
    }
}

#if os(iOS)
/// The iOS app delegate. The Mac one is `MacAppDelegate`.
class AppDelegate: NSObject, UIApplicationDelegate {
    func applicationWillTerminate(_ application: UIApplication) {
        // This is called when the app is about to terminate
        // Only clear memory cache, but preserve user session
        // Full cleanup only happens on fresh install detection
        Task {
            await AttachmentCacheActor.shared.clearCache(level: .moderate)
        }
    }
}
#endif
