import SwiftUI

/// The app's dependencies hold the session, but only the session publishes these changes.
struct AuthSessionTransitionObservers: ViewModifier {
    @ObservedObject var authSession: AuthSession
    let onAuthenticationChange: (Bool) -> Void
    let onReauthenticationRequirementChange: (Bool) -> Void

    func body(content: Content) -> some View {
        content
            .onChange(of: authSession.isAuthenticated) { _, isAuthenticated in
                onAuthenticationChange(isAuthenticated)
            }
            .onChange(of: authSession.requiresReauthentication) { _, isRequired in
                onReauthenticationRequirementChange(isRequired)
            }
    }
}
