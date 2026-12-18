import ClearDictationKit
import SwiftUI

struct ChatGPTTrialPage: View {
    @State private var trial = TrialState()

    var body: some View {
        PlainPageScaffold(title: "Test ChatGPT Cleanup") {
            PlainSectionHeader(title: "Sample transcript")
            PlainCard {
                Text(ChatGPTTrial.sample).padding(16)
            }
            Text("Sign in to send this sample and Clear Dictation’s editing instructions to OpenAI once using your ChatGPT plan. Your recordings, dictionary, API key and keyboard settings stay untouched.")
                .font(.subheadline)
                .foregroundStyle(AppTheme.textMuted)
                .fixedSize(horizontal: false, vertical: true)
            if trial.running {
                HStack(spacing: 12) {
                    ProgressView()
                    Text(trial.step)
                }
                .padding(.vertical, 10)
            } else {
                Button {
                    trial.start()
                } label: {
                    Text("Continue with ChatGPT")
                        .font(.headline)
                        .frame(maxWidth: .infinity, minHeight: 36)
                        .foregroundStyle(.black)
                }
                .buttonStyle(.borderedProminent)
                .tint(.white)
            }
            if let result = trial.output {
                PlainSectionHeader(title: "Cleaned text")
                PlainCard { Text(result).padding(16) }
                Text(trial.timing).font(.footnote.monospacedDigit()).foregroundStyle(AppTheme.textMuted)
            }
            if let error = trial.error {
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(.subheadline)
                    .foregroundStyle(AppTheme.warning)
            }
            if !trial.models.isEmpty {
                PlainCard {
                    DisclosureGroup("Available models (\(trial.models.count))") {
                        ForEach(trial.models, id: \.slug) { model in
                            Text(model.display_name).frame(maxWidth: .infinity, alignment: .leading).padding(.top, 6)
                        }
                    }.padding(16)
                }
            }
            Link("Manage usage in ChatGPT", destination: URL(string: "https://chatgpt.com/settings/usage")!)
                .underline()
            Text("This test uses your plan allowance or available credits. The app discards sign-in tokens after each test.")
                .font(.footnote)
                .foregroundStyle(AppTheme.textMuted)
        }
        .onDisappear { trial.cancel() }
    }
}

@MainActor @Observable
private final class TrialState {
    var step = ""
    var running = false
    var output: String?
    var timing = ""
    var error: String?
    var models: [ChatGPTTrial.Model] = []
    private var task: Task<Void, Never>?

    func start() {
        guard !running else { return }
        running = true
        output = nil
        error = nil
        models = []
        step = "Opening ChatGPT…"
        task = Task {
            defer { running = false; task = nil }
            do { try await run() }
            catch is CancellationError { self.error = "Test canceled." }
            catch let failure as TrialFailure { self.error = "\(step) \(failure.message)" }
            catch let problem as URLError { self.error = "\(step) Network error \(problem.code.rawValue)." }
            catch { self.error = "\(step) Unexpected response. Please try again." }
        }
    }

    func cancel() { task?.cancel() }

    private func run() async throws {
        guard let window = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
            .first(where: { $0.activationState == .foregroundActive })?.keyWindow else {
            throw TrialFailure("No active window for sign-in.")
        }
        let defaults = UserDefaults.standard
        let host = defaults.string(forKey: "trial.host") ?? "urn:uuid:\(UUID().uuidString.lowercased())"
        defaults.set(host, forKey: "trial.host")
        let previous = defaults.dictionary(forKey: "trial.registration") as? [String: String]
        let auth = ChatGPTAuthorization(clientID: previous?["client"], host: host)
        let client = ChatGPTTrial()
        step = "Waiting for ChatGPT…"
        let grant = try await ChatGPTBrowser(window: window).signIn(auth)
        step = "Exchanging the sign-in code…"
        let tokens = try await client.exchange(grant, verifier: auth.verifier)
        do {
            step = "Verifying your account…"
            let subject = try await client.verify(tokens, clientID: grant.clientID, nonce: auth.nonce)
            guard previous == nil || previous?["subject"] == subject else { throw ChatGPTIdentity.invalid }
            defaults.set(["subject": subject, "client": grant.clientID], forKey: "trial.registration")
            step = "Checking available models…"
            models = try await client.models(tokens)
            try Task.checkCancellation()
            let model = models.first { $0.slug == OpenAIResponsesClient.fastCleanupModel } ?? models[0]
            step = "Cleaning with \(model.display_name)…"
            let start = ContinuousClock.now
            let text = try await client.clean(tokens, model: model.slug)
            let elapsed = start.duration(to: .now).components
            timing = "\(model.slug) · \(elapsed.seconds * 1000 + elapsed.attoseconds / 1_000_000_000_000_000) ms"
            output = text
        } catch {
            _ = await client.end(tokens, clientID: grant.clientID)
            throw error
        }
        step = "Ending test session…"
        if !(await client.end(tokens, clientID: grant.clientID)) {
            error = "Couldn’t confirm sign-out. Disconnect Clear Dictation in ChatGPT settings."
        }
    }
}
