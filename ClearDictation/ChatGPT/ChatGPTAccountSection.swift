import ClearDictationKit
import SwiftUI

struct ChatGPTAccountSection: View {
    let viewModel: AppViewModel
    @State private var activity: String?
    @State private var message: String?
    @State private var signingIn: Task<Void, Never>?
    @State private var confirmSignOut = false
    @State private var savedAccounts: [ChatGPTSignIn.Account] = []
    @State private var choosingAccount = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            let status = viewModel.chatGPTStatus
            if let account = status.account {
                Label("ChatGPT account", systemImage: "person.crop.circle")
                    .font(.headline)
                Text(account).foregroundStyle(AppTheme.textMuted)
                Text("GPT-6.2 Sol · Standard")
                    .font(.subheadline)
                if let issue = status.issue {
                    Text(issue == .usageLimit
                         ? "Plan limit reached. Check your usage and resume when your allowance is available."
                         : "Sign out and reconnect to restore ChatGPT cleanup.")
                        .foregroundStyle(AppTheme.warning)
                    if issue == .usageLimit {
                        Button("Resume ChatGPT Cleanup") {
                            do { try ChatGPTSessionStore.shared.resumeUsage() }
                            catch { message = "Couldn’t resume cleanup. Please try again." }
                            viewModel.refreshChatGPTStatus()
                        }
                    }
                }
                if !viewModel.config.isCleanupEnabled {
                    Text("Turn on AI Cleanup to use ChatGPT.").foregroundStyle(AppTheme.textMuted)
                }
                Link("Manage usage", destination: URL(string: "https://chatgpt.com/settings/usage")!)
                    .underline()
                Button("Sign Out", role: .destructive) { confirmSignOut = true }
                    .foregroundStyle(AppTheme.danger)
            } else {
                Text("GPT-6.2 Sol · Standard").font(.headline)
                Text("Continue to let the keyboard send your transcript, nearby text, style, instructions, dictionary and snippets to OpenAI for cleanup. This uses your ChatGPT plan or credits. Audio stays on your iPhone.")
                    .foregroundStyle(AppTheme.textMuted)
                    .fixedSize(horizontal: false, vertical: true)
                Button(action: continueWithChatGPT) {
                    Text("Continue with ChatGPT")
                        .font(.headline)
                        .frame(maxWidth: .infinity, minHeight: 36)
                        .foregroundStyle(.black)
                }
                .buttonStyle(.borderedProminent)
                .tint(.white)
                .confirmationDialog("Choose an account", isPresented: $choosingAccount, titleVisibility: .visible) {
                    ForEach(savedAccounts) { account in
                        Button {
                            connect(.saved(account))
                        } label: {
                            Text(verbatim: ChatGPTSignIn.label(for: account, in: savedAccounts))
                        }
                    }
                    Button("Use Another Account") { connect(.another) }
                    Button("Cancel", role: .cancel) {}
                }
            }
            if let activity {
                HStack { ProgressView(); Text(activity) }
            }
            if let message {
                Text(message).foregroundStyle(AppTheme.warning)
            }
        }
        .font(.subheadline)
        .padding(16)
        .disabled(activity != nil)
        .onAppear {
            viewModel.refreshChatGPTStatus()
            if viewModel.chatGPTStatus.account != nil {
                // Capture an older build’s account label before sign-out clears the session.
                _ = try? ChatGPTSignIn.savedAccounts()
            }
        }
        .onDisappear { signingIn?.cancel() }
        .confirmationDialog("Sign out of ChatGPT?", isPresented: $confirmSignOut, titleVisibility: .visible) {
            Button("Sign Out", role: .destructive) { signOut() }
        } message: {
            Text("This turns off ChatGPT cleanup. Your account stays in the picker for next time. Your OpenAI API key stays unchanged.")
        }
    }

    private func continueWithChatGPT() {
        message = nil
        do {
            savedAccounts = try ChatGPTSignIn.savedAccounts()
            if savedAccounts.isEmpty {
                connect(.first)
            } else {
                choosingAccount = true
            }
        } catch {
            message = "Couldn’t load saved ChatGPT accounts. Please try again."
        }
    }

    private func connect(_ choice: ChatGPTSignIn.Choice) {
        activity = "Connecting to ChatGPT…"
        message = nil
        signingIn = Task {
            defer { activity = nil; signingIn = nil }
            do {
                try await ChatGPTSignIn.connect(choice)
                viewModel.refreshChatGPTStatus()
            } catch is CancellationError {
                return
            } catch let error as ChatGPTSignInError {
                message = error.message
            } catch is SharedKeychainError {
                message = "Couldn’t save your ChatGPT session in Keychain."
            } catch {
                message = "Couldn’t connect to ChatGPT. Check your connection and try again."
            }
        }
    }

    private func signOut() {
        activity = "Signing out…"
        message = nil
        Task {
            defer { activity = nil; viewModel.refreshChatGPTStatus() }
            do {
                let confirmed = try await ChatGPTSessionStore.shared.signOut()
                if viewModel.config.provider == .chatGPT { viewModel.setCleanupEnabled(false) }
                if !confirmed {
                    message = "Signed out on this iPhone. Disconnect Clear Dictation in ChatGPT settings to confirm revocation."
                }
            } catch {
                message = "Couldn’t sign out. Please try again."
            }
        }
    }
}
