import SwiftUI

/// A sign-in and a reconnect both open the mailbox. Observe access directly so either
/// transition delivers recovery once, independently of when the scene becomes active.
struct AuthSessionTransitionObservers: ViewModifier {
    @ObservedObject var authSession: AuthSession
    let scenePhase: ScenePhase
    let isApplicationInBackground: () -> Bool
    let reconcileAbandonedSends: () -> Void
    let performRecoverySyncAction: (AppLifecyclePolicy.SyncAction) -> Void
    let onMailboxAccessLost: () -> Void

    func body(content: Content) -> some View {
        content.onChange(of: authSession.canAccessMailbox) { _, canAccess in
            if canAccess {
                // Activation starts sync but does not recover the mailbox again.
                reconcileAbandonedSends()
                performRecoverySyncAction(recoverySyncAction)
            } else {
                onMailboxAccessLost()
            }
        }
    }

    private var recoverySyncAction: AppLifecyclePolicy.SyncAction {
        if AppLifecyclePolicy.armsBackgroundTasksOnAuthChange(
            platform: .current, isApplicationInBackground: isApplicationInBackground()
        ) {
            return .armBackgroundTasks
        }
        if AppLifecyclePolicy.allowsForegroundSyncStartOnAuthChange(platform: .current, scenePhase: scenePhase) {
            return .startForegroundSync
        }
        return .none
    }
}
