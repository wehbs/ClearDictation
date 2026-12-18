import SwiftUI

struct ChatGPTTrialPage: View {
    @State private var trial = TrialState()

    var body: some View {
        PlainPageScaffold(title: "Test ChatGPT Cleanup") {
            PlainSectionHeader(title: "GPT-6.2 Sol · Low reasoning")
            PlainCard {
                Text(ChatGPTTrial.sample).padding(16)
            }
            Text("Sign in to test Standard, Fast and Ultrafast. Each sends this sample and the same editing instructions to OpenAI once. Faster speeds may use more of your ChatGPT allowance or credits.")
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
            if !trial.results.isEmpty {
                BenchmarkResults(results: trial.results)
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
            Text("Your API key and keyboard settings stay untouched. Sign-in tokens are discarded after the comparison.")
                .font(.footnote)
                .foregroundStyle(AppTheme.textMuted)
        }
        .onDisappear { trial.cancel() }
    }
}

struct SpeedResult: Identifiable {
    let speed: ChatGPTTrial.Speed
    let outcome: Result<ChatGPTTrial.Measurement, TrialFailure>
    var id: ChatGPTTrial.Speed { speed }

    var summary: String {
        switch outcome {
        case .success(let value):
            "\(speed.name) · Served: \(value.servedName)\n\(value.timing)\n\(value.text)"
        case .failure(let failure):
            "\(speed.name) · \(failure.message)"
        }
    }
}

private struct BenchmarkResults: View {
    let results: [SpeedResult]
    @State private var copied = false

    var body: some View {
        HStack {
            PlainSectionHeader(title: "Results")
            Spacer()
            Button {
                UIPasteboard.general.string = (["GPT-6.2 Sol · Low reasoning"] + results.map(\.summary)).joined(separator: "\n\n")
                copied = true
            } label: {
                Label(copied ? "Copied" : "Copy Results", systemImage: copied ? "checkmark" : "doc.on.doc")
                    .font(.subheadline)
                    .frame(minHeight: 44)
            }
            .onChange(of: results.count) { copied = false }
        }
        PlainCard {
            ForEach(results) { result in
                VStack(alignment: .leading, spacing: 6) {
                    HStack(alignment: .firstTextBaseline) {
                        Text(result.speed.name).font(.headline)
                        Spacer()
                        if case .success(let value) = result.outcome {
                            Text("Served: \(value.servedName)")
                                .font(.subheadline)
                                .foregroundStyle(AppTheme.textMuted)
                        }
                    }
                    switch result.outcome {
                    case .success(let value):
                        Text(value.timing).font(.subheadline.monospacedDigit())
                        Text(value.text).font(.footnote).foregroundStyle(AppTheme.textMuted)
                    case .failure(let failure):
                        Text(failure.message).font(.subheadline).foregroundStyle(AppTheme.warning)
                    }
                }
                .padding(16)
                .overlay(alignment: .top) {
                    if result.id != results.first?.id { PlainDivider() }
                }
            }
        }
        PlainSectionFooter(text: "Served shows the tier OpenAI reported. Timing starts when the request leaves the app and excludes sign-in.")
    }
}

@MainActor @Observable
final class TrialState {
    var step = ""
    var running = false
    var results: [SpeedResult] = []
    var error: String?
    var models: [ChatGPTTrial.Model] = []
    private var task: Task<Void, Never>?

    func start() {
        guard !running else { return }
        running = true
        results = []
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
            guard models.contains(where: { $0.slug == ChatGPTTrial.model }) else {
                throw TrialFailure("GPT-6.2 Sol is unavailable for this account.")
            }
            try await compare { speed in try await client.clean(tokens, speed: speed) }
        } catch {
            _ = await client.end(tokens, clientID: grant.clientID)
            throw error
        }
        step = "Ending test session…"
        if !(await client.end(tokens, clientID: grant.clientID)) {
            error = "Couldn’t confirm sign-out. Disconnect Clear Dictation in ChatGPT settings."
        }
    }

    // Use one session, with no retries or fallback to the user’s API key.
    func compare(clean: (ChatGPTTrial.Speed) async throws -> ChatGPTTrial.Measurement) async throws {
        for speed in ChatGPTTrial.Speed.allCases {
            try Task.checkCancellation()
            step = "Testing \(speed.name)…"
            let outcome: Result<ChatGPTTrial.Measurement, TrialFailure>
            do {
                outcome = .success(try await clean(speed))
            } catch is CancellationError {
                throw CancellationError()
            } catch let failure as TrialFailure {
                outcome = .failure(failure)
            } catch let problem as URLError {
                outcome = .failure(TrialFailure("Network error \(problem.code.rawValue)."))
            } catch {
                outcome = .failure(TrialFailure("Unexpected response from OpenAI."))
            }
            try Task.checkCancellation()
            results.append(SpeedResult(speed: speed, outcome: outcome))
        }
    }
}
