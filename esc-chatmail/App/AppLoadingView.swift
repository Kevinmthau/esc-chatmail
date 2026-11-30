//
//  AppLoadingView.swift
//  esc-chatmail
//

import SwiftUI

/// Loading view shown during app initialization.
/// Displayed while Core Data loads and fresh install cleanup completes, and
/// in place of the spinner when the store could not be opened.
struct AppLoadingView: View {
    @ObservedObject private var model: AppLoadingModel
    @State private var isConfirmingMailboxReset = false

    @MainActor
    init(model: AppLoadingModel? = nil) {
        _model = ObservedObject(wrappedValue: model ?? .shared)
    }

    /// The confirmation the notice on screen asks for.
    private var resetConfirmation: AppLoadingPolicy.MailboxResetConfirmation {
        model.storeLoadFailure?.resetConfirmation ?? AppLoadingPolicy.mailboxResetConfirmation
    }

    var body: some View {
        VStack(spacing: 20) {
            Image(systemName: "envelope.fill")
                .font(.system(size: 60))
                .foregroundColor(.blue)

            Text("MushMail")
                .font(.title)
                .fontWeight(.bold)

            if let failure = model.storeLoadFailure {
                VStack(spacing: 12) {
                    Text(failure.title)
                        .font(.headline)
                    Text(failure.message)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                    Button("Try Again") {
                        model.retry()
                    }
                    .buttonStyle(.borderedProminent)
                    if failure.offersMailboxReset {
                        Button("Reset Mailbox…", role: .destructive) {
                            isConfirmingMailboxReset = true
                        }
                    }
                }
                .padding(.horizontal, 32)
            } else if model.isUpdatingStore {
                VStack(spacing: 12) {
                    ProgressView()
                    Text("Updating your mailbox…")
                        .font(.headline)
                    Text("This version of MushMail is updating the mail it keeps on this device. Keep MushMail open until it finishes.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .padding(.horizontal, 32)
            } else {
                ProgressView()
            }
        }
        .alert(
            resetConfirmation.title,
            isPresented: $isConfirmingMailboxReset
        ) {
            Button(resetConfirmation.confirmButtonTitle, role: .destructive) {
                model.resetMailbox()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(resetConfirmation.message)
        }
    }
}

#Preview {
    AppLoadingView()
}
