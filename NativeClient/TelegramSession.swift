// Native tvOS integration source, NOT yet linked to TDLib or compiled.
// Kept outside Sources so an old catalog build cannot masquerade as a client.
import Foundation
import Combine

protocol TDJSONTransport: AnyObject {
    // The native TDLib adapter owns encoding, correlated replies and receive pump.
    // No implementation may send request/reply bodies to logs.
    func request(_ object: [String: Any]) async throws -> [String: Any]
    func close() async
}

enum TelegramClientFailure: Error {
    case notReady, invalidState, wrongChat, malformedReply, invalidConfiguration
}

@MainActor final class NativeTelegramSession: ObservableObject {
    enum State: Equatable {
        case disconnected, needsConfiguration, mayRequestQR, waitingForScan
        case needsPassword, ready, stopped, unsupported
    }
    @Published private(set) var state: State = .disconnected
    // Sensitive, ephemeral: view only, never persistence/logging/telemetry.
    @Published private(set) var qrLink: URL?
    private let transport: TDJSONTransport
    private var allowedChatID: Int64?
    private var qrRequestPending = false

    init(transport: TDJSONTransport) { self.transport = transport }

    func authorizationUpdate(_ update: [String: Any]) {
        guard update["@type"] as? String == "updateAuthorizationState",
              let value = update["authorization_state"] as? [String: Any],
              let kind = value["@type"] as? String else { return }
        qrLink = nil
        switch kind {
        case "authorizationStateWaitTdlibParameters": state = .needsConfiguration
        case "authorizationStateWaitPhoneNumber": state = .mayRequestQR
        case "authorizationStateWaitOtherDeviceConfirmation":
            guard let raw = value["link"] as? String, let url = URL(string: raw),
                  url.scheme == "tg", url.host == "login" else {
                state = .unsupported; return
            }
            qrLink = url; state = .waitingForScan
        case "authorizationStateWaitPassword": state = .needsPassword
        case "authorizationStateReady": state = .ready
        case "authorizationStateClosing", "authorizationStateClosed", "authorizationStateLoggingOut":
            state = .stopped; allowedChatID = nil
        default: state = .unsupported
        }
    }

    func configure(apiID: Int, apiHash: String, databaseDirectory: URL,
                   filesDirectory: URL, encryptionKeyBase64: String) async throws {
        guard state == .needsConfiguration else { throw TelegramClientFailure.invalidState }
        guard apiID > 0, apiHash.range(of: "^[a-fA-F0-9]{32}$", options: .regularExpression) != nil,
              databaseDirectory.isFileURL, filesDirectory.isFileURL,
              let key = Data(base64Encoded: encryptionKeyBase64), key.count == 32 else {
            throw TelegramClientFailure.invalidConfiguration
        }
        // API configuration and database key must come from local Keychain-backed
        // setup. Never bundle a personal API hash or transfer another app session.
        let response = try await transport.request([
            "@type": "setTdlibParameters", "use_test_dc": false,
            "database_directory": databaseDirectory.path,
            "files_directory": filesDirectory.path,
            "database_encryption_key": encryptionKeyBase64,
            "use_file_database": true, "use_chat_info_database": true,
            "use_message_database": false, "use_secret_chats": false,
            "api_id": apiID, "api_hash": apiHash,
            "system_language_code": "zh-Hans", "device_model": "Apple TV",
            "system_version": "", "application_version": "0.2.0"
        ])
        try checkOK(response)
    }

    func requestQR() async throws {
        guard state == .mayRequestQR, !qrRequestPending else {
            throw TelegramClientFailure.invalidState
        }
        qrRequestPending = true
        defer { qrRequestPending = false }
        try checkOK(await transport.request(["@type": "requestQrCodeAuthentication",
                                            "other_user_ids": [Int64]()]))
        // Only authorizationStateReady is login success. "ok" is not success.
        // TDLib updates rotate the link; do not invent or cache QR expiry.
    }

    func submitPassword(_ password: String) async throws {
        guard state == .needsPassword else { throw TelegramClientFailure.invalidState }
        try checkOK(await transport.request(["@type": "checkAuthenticationPassword",
                                            "password": password]))
    }

    // Call only after the person confirms the displayed chat identity on TV.
    func selectChat(_ chatID: Int64) throws {
        guard state == .ready, chatID != 0 else { throw TelegramClientFailure.notReady }
        guard allowedChatID == nil || allowedChatID == chatID else {
            throw TelegramClientFailure.wrongChat
        }
        allowedChatID = chatID
    }

    func historyPage(chatID: Int64, fromMessageID: Int64 = 0) async throws -> [[String: Any]] {
        guard state == .ready else { throw TelegramClientFailure.notReady }
        guard allowedChatID == chatID else { throw TelegramClientFailure.wrongChat }
        let reply = try await transport.request([
            "@type": "getChatHistory", "chat_id": chatID,
            "from_message_id": fromMessageID, "offset": 0,
            "limit": 100, "only_local": false
        ])
        guard reply["@type"] as? String == "messages",
              let messages = reply["messages"] as? [[String: Any]], messages.count <= 100,
              messages.allSatisfy({ ($0["chat_id"] as? NSNumber)?.int64Value == chatID }) else {
            throw TelegramClientFailure.malformedReply
        }
        return messages
    }

    func stop() async {
        qrLink = nil; allowedChatID = nil; state = .stopped
        await transport.close()
    }

    private func checkOK(_ reply: [String: Any]) throws {
        guard reply["@type"] as? String == "ok" else {
            // Error strings can include private data; expose a local generic status.
            throw TelegramClientFailure.malformedReply
        }
    }
}
