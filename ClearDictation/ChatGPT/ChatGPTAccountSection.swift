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
                         ? "Using ChatGPT plan"
                         : "ChatGPT account")
                }
                .font(.headline)
                Text(account).foregroundStyle(AppTheme.textMuted)
                Text("GPT-6.2 Sol · Standard")
                    .font(.subheadline)
                if let issue = status.issue {
                    Text(issue == .usageLimit
                         ? "Usage limit reached. Review your plan or app limit in ChatGPT settings, then resume when allowance is available."
                         : "Sign out and reconnect to restore ChatGPT cleanup.")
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
                if status.issue != .usageLimit {
                    Link("Manage usage", destination: Self.usageURL)
                        .underline()
                }
                Button("Sign Out", role: .destructive) { confirmSignOut = true }
                    .foregroundStyle(AppTheme.danger)
            } else {
                Text("GPT-6.2 Sol · Standard").font(.headline)
                Text("Continue to let the keyboard send your transcript, nearby text, style, instructions, dictionary and snippets to OpenAI for cleanup. This uses your ChatGPT plan or credits. Audio stays on your iPhone.")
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
                                Text("Use a different ChatGPT account")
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
                                Text("Use a different ChatGPT account")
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
            Text("This turns off ChatGPT cleanup on this iPhone. Your OpenAI API key stays unchanged.")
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
                    message = "Signed out on this iPhone. Disconnect Clear Dictation in ChatGPT settings to confirm revocation."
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

                Text("You’re using your ChatGPT plan")
                    .font(.title2.weight(.semibold))
                    .foregroundStyle(AppTheme.textBase)
                    .multilineTextAlignment(.center)

                Text("Voice cleanup in Clear Dictation now uses your ChatGPT plan or credits. Audio stays on your iPhone, and you can review or limit app usage anytime in ChatGPT settings.")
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
