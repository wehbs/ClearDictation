import Foundation
import os

public final class DictationSettingsStore: @unchecked Sendable {
    public static let shared = DictationSettingsStore()

    private enum StorageKey {
        static let config = "clearDictation.config.v1"
        static let history = "clearDictation.history.v1"
        static let heldDictation = "clearDictation.heldDictation.v1"
    }

    private static let maxHistoryItems = 100

    private let defaults: UserDefaults
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()
    private let lock = OSAllocatedUnfairLock()

    public init(suiteName: String? = ClearDictationConstants.appGroupID) {
        if let suiteName, let suiteDefaults = UserDefaults(suiteName: suiteName) {
            self.defaults = suiteDefaults
        } else {
            self.defaults = .standard
        }
    }

    public func loadConfig() -> DictationConfig {
        lock.withLock {
            guard let data = defaults.data(forKey: StorageKey.config),
                  let decoded = try? decoder.decode(DictationConfig.self, from: data)
            else {
                return .default
            }
            return decoded
        }
    }

    public func saveConfig(_ config: DictationConfig) {
        lock.withLock {
            if let data = try? encoder.encode(config) {
                defaults.set(data, forKey: StorageKey.config)
            }
        }
    }

    public func loadHistory() -> [DictationHistoryItem] {
        lock.withLock {
            loadHistoryUnlocked()
        }
    }

    public func appendHistory(_ item: DictationHistoryItem) {
        lock.withLock {
            var items = loadHistoryUnlocked()
            items.insert(item, at: 0)
            if items.count > Self.maxHistoryItems {
                items = Array(items.prefix(Self.maxHistoryItems))
            }
            if let data = try? encoder.encode(items) {
                defaults.set(data, forKey: StorageKey.history)
            }
        }
    }

    public func deleteHistoryItem(id: UUID) {
        lock.withLock {
            var items = loadHistoryUnlocked()
            let previousCount = items.count
            items.removeAll { $0.id == id }
            guard items.count != previousCount else { return }
            if let data = try? encoder.encode(items) {
                defaults.set(data, forKey: StorageKey.history)
            }
        }
    }

    public func clearHistory() {
        lock.withLock {
            defaults.removeObject(forKey: StorageKey.history)
        }
    }

    public func loadHeldDictation() -> HeldDictation? {
        lock.withLock {
            guard let data = defaults.data(forKey: StorageKey.heldDictation),
                  let decoded = try? decoder.decode(HeldDictation.self, from: data)
            else {
                return nil
            }
            return decoded
        }
    }

    @discardableResult
    public func saveHeldDictation(_ text: String) -> HeldDictation {
        lock.withLock {
            let held = HeldDictation(id: UUID(), text: text, createdAt: Date())
            if let data = try? encoder.encode(held) {
                defaults.set(data, forKey: StorageKey.heldDictation)
            }
            return held
        }
    }

    public func clearHeldDictation() {
        lock.withLock {
            defaults.removeObject(forKey: StorageKey.heldDictation)
        }
    }

    // MARK: - Private

    private func loadHistoryUnlocked() -> [DictationHistoryItem] {
        guard let data = defaults.data(forKey: StorageKey.history),
              let decoded = try? decoder.decode([DictationHistoryItem].self, from: data)
        else {
            return []
        }
        return decoded
    }
}
