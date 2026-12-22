// Local catalogue visibility only. Contains no Telegram calls or file deletion.
import Foundation

enum NativeHiddenVideoError: Error, Equatable {
    case storageFull, corruptStorage, persistenceFailed, invalidIdentifier
}

final class NativeHiddenVideos {
    static let maximumEntries = 2_000
    static let storageKey = "ChatCinema.hiddenVideoIdentifiers.v1"
    private static let maximumStoredBytes = 262_144
    private static let lock = NSLock()
    private let defaults: UserDefaults
    private var lastIssue: NativeHiddenVideoError?

    private struct Identifier: Codable, Hashable {
        let chatID: Int64
        let messageID: Int64
        var valid: Bool {
            chatID != 0 && chatID >= -9_007_199_254_740_991 && chatID <= 9_007_199_254_740_991 &&
                messageID > 0 && messageID <= 9_007_199_254_740_991
        }
    }
    private struct Storage: Codable {
        let version: Int
        let identifiers: [Identifier]
    }

    init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    // Display callers can surface this instead of treating corrupt storage as
    // a confirmed empty hidden list. Corrupt data is retained for recovery.
    var storageIssue: NativeHiddenVideoError? {
        withLock { _ = displayIdentifiers(); return lastIssue }
    }

    func hide(_ item: NativeVideoItem) throws {
        try withLock {
            do {
                let key = Identifier(chatID: item.chatID, messageID: item.messageID)
                guard key.valid else { throw NativeHiddenVideoError.invalidIdentifier }
                var identifiers = try load()
                if identifiers.contains(key) { lastIssue = nil; return }
                guard identifiers.count < Self.maximumEntries else { throw NativeHiddenVideoError.storageFull }
                identifiers.insert(key)
                try save(identifiers)
                lastIssue = nil
            } catch { lastIssue = error as? NativeHiddenVideoError; throw error }
        }
    }

    func contains(_ item: NativeVideoItem) -> Bool {
        withLock {
            displayIdentifiers()?.contains(Identifier(chatID: item.chatID, messageID: item.messageID)) ?? false
        }
    }

    func visible(_ items: [NativeVideoItem]) -> [NativeVideoItem] {
        withLock {
            guard let identifiers = displayIdentifiers() else { return items }
            return items.filter { !identifiers.contains(Identifier(chatID: $0.chatID, messageID: $0.messageID)) }
        }
    }

    func count(chatID: Int64) -> Int {
        withLock { displayIdentifiers()?.filter { $0.chatID == chatID }.count ?? 0 }
    }

    func restore(chatID: Int64) throws {
        try withLock {
            do {
                guard chatID != 0, chatID >= -9_007_199_254_740_991,
                      chatID <= 9_007_199_254_740_991 else { throw NativeHiddenVideoError.invalidIdentifier }
                let identifiers = try load()
                let remaining = identifiers.filter { $0.chatID != chatID }
                if remaining.count != identifiers.count { try save(remaining) }
                lastIssue = nil
            } catch { lastIssue = error as? NativeHiddenVideoError; throw error }
        }
    }

    private func displayIdentifiers() -> Set<Identifier>? {
        do { let identifiers = try load(); lastIssue = nil; return identifiers }
        catch { lastIssue = error as? NativeHiddenVideoError ?? .corruptStorage; return nil }
    }

    private func load() throws -> Set<Identifier> {
        guard let object = defaults.object(forKey: Self.storageKey) else { return [] }
        guard let data = object as? Data, data.count <= Self.maximumStoredBytes,
              let stored = try? JSONDecoder().decode(Storage.self, from: data), stored.version == 1,
              stored.identifiers.count <= Self.maximumEntries,
              stored.identifiers.allSatisfy(\.valid) else { throw NativeHiddenVideoError.corruptStorage }
        return Set(stored.identifiers)
    }

    private func save(_ identifiers: Set<Identifier>) throws {
        let ordered = identifiers.sorted {
            $0.chatID == $1.chatID ? $0.messageID < $1.messageID : $0.chatID < $1.chatID
        }
        let data: Data
        do { data = try JSONEncoder().encode(Storage(version: 1, identifiers: ordered)) }
        catch { throw NativeHiddenVideoError.persistenceFailed }
        guard data.count <= Self.maximumStoredBytes else { throw NativeHiddenVideoError.storageFull }
        let previous = defaults.object(forKey: Self.storageKey)
        defaults.set(data, forKey: Self.storageKey)
        // This explicit user action is infrequent. Require the preferences write
        // acknowledgment and exact readback before reporting successful hiding.
        guard defaults.synchronize(), defaults.data(forKey: Self.storageKey) == data else {
            if let previous { defaults.set(previous, forKey: Self.storageKey) }
            else { defaults.removeObject(forKey: Self.storageKey) }
            _ = defaults.synchronize()
            throw NativeHiddenVideoError.persistenceFailed
        }
    }

    private func withLock<T>(_ operation: () throws -> T) rethrows -> T {
        Self.lock.lock(); defer { Self.lock.unlock() }
        return try operation()
    }
}
