import ClearDictationKit
import SwiftUI

struct ChatGPTAccountSection: View {
    private static let usageURL = URL(string: "https://chatgpt.com/settings/usage")!

    let viewModel: AppViewModel
    @ScaledMetric(relativeTo: .headline) private var buttonLogoSize: CGFloat = 20
    @ScaledMetric(relativeTo: .headline) private var headerLogoSize: CGFloat = 18
    @State private var activity: String?
    @State private var message: String?
    @State private var signingIn: Task<Void, Never>?
    @State private var confirmSignOut = false
    @State private var showPlanConfirmation = false
    @State private var savedAccounts: [ChatGPTSignIn.Account] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            let status = viewModel.chatGPTStatus
            if let account = status.account {
                HStack(spacing: 8) {
                    Image("ChatGPTLogo")
                        .resizable()
                        .scaledToFit()
                        .frame(width: headerLogoSize, height: headerLogoSize)
                        .accessibilityHidden(true)
                    Text(viewModel.config.isCleanupEnabled && status.issue == nil
                         ? "ChatGPT connected"
                         : "ChatGPT account")
                }
                .font(.headline)
                Text(account).foregroundStyle(AppTheme.textMuted)
                Text("GPT-6.2 Sol · Standard")
                    .font(.subheadline)
                if let issue = status.issue {
                    Text(issue == .usageLimit
                         ? "ChatGPT usage limit reached."
                         : "Sign out and reconnect to ChatGPT.")
                        .foregroundStyle(AppTheme.warning)
                        .fixedSize(horizontal: false, vertical: true)
                    if issue == .usageLimit {
                        Link(destination: Self.usageURL) {
                            Text("Manage usage")
                                .font(.headline)
                                .frame(maxWidth: .infinity, minHeight: 36)
                                .foregroundStyle(.black)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.white)
                        Button("Resume Cleanup") {
                            do { try ChatGPTSessionStore.shared.resumeUsage() }
                            catch { message = "Couldn’t resume cleanup. Please try again." }
                            viewModel.refreshChatGPTStatus()
                        }
                    }
                }
                if !viewModel.config.isCleanupEnabled {
                    Text("Turn on AI Cleanup to use ChatGPT.").foregroundStyle(AppTheme.textMuted)
                }
                if status.issue != .usageLimit {
                    Link("Manage usage", destination: Self.usageURL)
                        .underline()
                }
                Button("Sign Out", role: .destructive) { confirmSignOut = true }
                    .foregroundStyle(AppTheme.danger)
            } else {
                Text("GPT-6.2 Sol · Standard").font(.headline)
                Text("OpenAI receives your transcript, nearby text, writing preferences, dictionary and snippets. Audio stays on your iPhone.")
                    .foregroundStyle(AppTheme.textMuted)
                    .fixedSize(horizontal: false, vertical: true)
                Text("Uses your ChatGPT plan or credits.")
                    .foregroundStyle(AppTheme.textMuted)
                    .fixedSize(horizontal: false, vertical: true)
                Button(action: continueWithChatGPT) {
                    HStack(spacing: 8) {
                        Image("ChatGPTLogo")
                            .resizable()
                            .scaledToFit()
                            .frame(width: buttonLogoSize, height: buttonLogoSize)
                            .accessibilityHidden(true)
                        Text("Continue with ChatGPT")
                    }
                    .font(.headline)
                    .frame(maxWidth: .infinity, minHeight: 36)
                    .foregroundStyle(.black)
                }
                .buttonStyle(.borderedProminent)
                .tint(.white)
                if let recent = savedAccounts.first {
                    let others = Array(savedAccounts.dropFirst())
                    VStack(spacing: 2) {
                        if let email = recent.email {
                            Text("Reconnects \(Text(verbatim: email))")
                                .font(.footnote)
                                .foregroundStyle(AppTheme.textMuted)
                                .multilineTextAlignment(.center)
                        }
                        if others.isEmpty {
                            Button {
                                connect(.another)
                            } label: {
                                Text("Use Another Account")
                                    .underline()
                                    .frame(maxWidth: .infinity, minHeight: 36)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .foregroundStyle(AppTheme.textBase)
                        } else {
                            Menu {
                                ForEach(others) { account in
                                    Button {
                                        connect(.saved(account))
                                    } label: {
                                        Text(verbatim: ChatGPTSignIn.label(for: account, in: savedAccounts))
                                    }
                                }
                                Button("Sign in with a new account") { connect(.another) }
                            } label: {
                                Text("Use Another Account")
                                    .underline()
                                    .frame(maxWidth: .infinity, minHeight: 36)
                                    .contentShape(Rectangle())
                            }
                            .foregroundStyle(AppTheme.textBase)
                        }
                    }
                    .frame(maxWidth: .infinity)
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
            refreshSavedAccounts()
        }
        .onDisappear { signingIn?.cancel() }
        .sheet(isPresented: $showPlanConfirmation) {
            ChatGPTPlanWelcomeSheet()
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        }
        .confirmationDialog("Sign out of ChatGPT?", isPresented: $confirmSignOut, titleVisibility: .visible) {
            Button("Sign Out", role: .destructive) { signOut() }
        } message: {
            Text("This turns off ChatGPT cleanup on this iPhone.")
        }
    }

    private func refreshSavedAccounts() {
        savedAccounts = (try? ChatGPTSignIn.savedAccounts()) ?? []
    }

    private func continueWithChatGPT() {
        message = nil
        do {
            savedAccounts = try ChatGPTSignIn.savedAccounts()
            if let recent = savedAccounts.first {
                connect(.saved(recent))
            } else {
                connect(.first)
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
                refreshSavedAccounts()
                if ChatGPTSignIn.consumeFirstPlanConfirmation() {
                    showPlanConfirmation = true
                }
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
            defer {
                activity = nil
                viewModel.refreshChatGPTStatus()
                refreshSavedAccounts()
            }
            do {
                let confirmed = try await ChatGPTSessionStore.shared.signOut()
                if viewModel.config.provider == .chatGPT { viewModel.setCleanupEnabled(false) }
                if !confirmed {
                    message = "Signed out locally. Disconnect Clear Dictation in ChatGPT settings to finish."
                }
            } catch {
                message = "Couldn’t sign out. Please try again."
            }
        }
    }
}

private struct ChatGPTPlanWelcomeSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ScaledMetric(relativeTo: .title2) private var logoSize: CGFloat = 44

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                Image("ChatGPTLogo")
                    .resizable()
                    .scaledToFit()
                    .frame(width: logoSize, height: logoSize)
                    .foregroundStyle(AppTheme.textBase)
                    .padding(.top, 20)
                    .accessibilityHidden(true)

                Text("ChatGPT Connected")
                    .font(.title2.weight(.semibold))
                    .foregroundStyle(AppTheme.textBase)
                    .multilineTextAlignment(.center)

                Text("Manage usage in ChatGPT settings.")
                    .font(.subheadline)
                    .foregroundStyle(AppTheme.textMuted)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)

                Button {
                    dismiss()
                } label: {
                    Text("Got it")
                        .font(.headline)
                        .frame(maxWidth: .infinity, minHeight: 40)
                        .foregroundStyle(.black)
                }
                .buttonStyle(.borderedProminent)
                .tint(.white)
                .padding(.top, 8)
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 20)
        }
        .scrollBounceBehavior(.basedOnSize)
        .background(AppTheme.bgBase)
    }
}
