import Foundation

/// Saved registrations identify accounts for reauthorization. Only the active
/// session carries tokens, and signing out removes those independently.
public struct ChatGPTAccounts: Sendable {
    public struct Account: Codable, Identifiable, Equatable, Sendable {
        public let id: String // Issued client ID, distinct even for workspaces with the same email.
        public let subjectHash: String
        public var email: String?
    }

    private let keychain: SharedKeychain

    public init(host: String) {
        keychain = SharedKeychain(service: ClearDictationConstants.keychainService, account: "chatgpt.accounts.\(host)")
    }

    public func saved() throws -> [Account] {
        guard let value = try keychain.readValue() else { return [] }
        return try JSONDecoder().decode([Account].self, from: Data(value.utf8))
    }

    @MainActor
    public func remember(clientID: String, subjectHash: String, email: String?) throws {
        guard !clientID.isEmpty, !subjectHash.isEmpty else { throw OpenAIClientError.chatGPT(.signIn) }
        var accounts = try saved()
        let address = email?.trimmingCharacters(in: .whitespacesAndNewlines)
        let label = address?.isEmpty == false ? address : nil
        if let index = accounts.firstIndex(where: { $0.id == clientID }) {
            guard accounts[index].subjectHash == subjectHash else { throw OpenAIClientError.chatGPT(.signIn) }
            var account = accounts[index]
            if let label { account.email = label }
            if index == 0, account.email == accounts[0].email { return }
            accounts.remove(at: index)
            accounts.insert(account, at: 0)
        } else {
            accounts.insert(Account(id: clientID, subjectHash: subjectHash, email: label), at: 0)
        }
        try keychain.saveValue(String(decoding: JSONEncoder().encode(accounts), as: UTF8.self))
    }
}
