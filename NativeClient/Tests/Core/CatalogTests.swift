import XCTest
@testable import NativeCore

private final class ScriptTransport: TDJSONTransport {
    var pages: [[[String: Any]]] = []
    var requests: [[String: Any]] = []
    var closed = false
    func request(_ object: [String: Any]) async throws -> [String: Any] {
        requests.append(object)
        guard object["@type"] as? String == "getChatHistory", !pages.isEmpty else {
            throw TelegramClientFailure.notReady
        }
        return ["@type": "messages", "messages": pages.removeFirst()]
    }
    func close() async { closed = true }
}

@MainActor final class CatalogTests: XCTestCase {
    private let chat: Int64 = -100123
    private func ready(_ transport: ScriptTransport) throws -> NativeTelegramSession {
        let session = NativeTelegramSession(transport: transport)
        session.authorizationUpdate(["@type": "updateAuthorizationState", "authorization_state": ["@type": "authorizationStateReady"]])
        try session.selectChat(chat)
        return session
    }
    private func message(_ id: Int64, video: Bool = true, otherChat: Bool = false) -> [String: Any] {
        let content: [String: Any] = video ? ["@type": "messageVideo", "video": [
            "file_name": "fixture.mp4", "mime_type": "video/mp4",
            "video": ["id": id, "size": 4096, "local": ["can_be_downloaded": true]]
        ]] : ["@type": "messageText", "text": ["text": "synthetic"]]
        return ["id": id, "chat_id": otherChat ? chat-1 : chat, "content": content]
    }
    func testInclusivePageAnchorIsDeduplicated() async throws {
        let t = ScriptTransport(); t.pages = [[message(4), message(3)], [message(3), message(2)], []]
        let c = NativeVideoCatalog(session: try ready(t))
        let items = try await c.refresh(chatID: chat)
        XCTAssertEqual(items.map(\.messageID), [4, 3, 2])
        XCTAssertEqual(t.requests.count, 3)
        XCTAssertTrue(t.requests.allSatisfy { ($0["chat_id"] as? Int64) == chat })
    }
    func testRepeatedAnchorTerminatesWithoutRetryLoop() async throws {
        let t = ScriptTransport(); t.pages = [[message(2)], [message(2)]]
        let c = NativeVideoCatalog(session: try ready(t))
        let result = try await c.refresh(chatID: chat)
        XCTAssertEqual(result.count, 1)
        XCTAssertEqual(t.requests.count, 2)
    }
    func testVideoLimitStopsAtOneHundredWithoutDownloading() async throws {
        let t = ScriptTransport(); t.pages = [(1...100).reversed().map { message(Int64($0)) }]
        let c = NativeVideoCatalog(session: try ready(t))
        let result = try await c.refresh(chatID: chat)
        XCTAssertEqual(result.count, 100)
        XCTAssertEqual(t.requests.count, 1)
        XCTAssertEqual(t.requests[0]["@type"] as? String, "getChatHistory")
    }
    func testNonVideoHistoryStopsAtThousandMessages() async throws {
        let t = ScriptTransport()
        t.pages = (0..<10).map { page in (0..<100).map { message(Int64(2000-page*100-$0), video: false) } }
        let c = NativeVideoCatalog(session: try ready(t))
        let result = try await c.refresh(chatID: chat)
        XCTAssertTrue(result.isEmpty)
        XCTAssertEqual(t.requests.count, 10)
    }
    func testForeignChatReplyIsRejectedAndOldCatalogNotOverwritten() async throws {
        let t = ScriptTransport(); t.pages = [[message(3)], [], [message(2, otherChat: true)]]
        let c = NativeVideoCatalog(session: try ready(t))
        _ = try await c.refresh(chatID: chat)
        do { _ = try await c.refresh(chatID: chat); XCTFail("Foreign chat accepted") }
        catch TelegramClientFailure.malformedReply { }
        XCTAssertEqual(c.items.map(\.messageID), [3])
    }
    func testWrongSelectedChatDoesNotIssueAnyRequest() async throws {
        let t = ScriptTransport(); let c = NativeVideoCatalog(session: try ready(t))
        do { _ = try await c.refresh(chatID: chat-1); XCTFail("Wrong chat accepted") }
        catch TelegramClientFailure.wrongChat { }
        XCTAssertTrue(t.requests.isEmpty)
    }
    func testIncrementalNewDuplicateEditAndDeleteWithoutHistoryRequests() async throws {
        let t = ScriptTransport(); t.pages = [[message(4), message(3)], []]
        let c = NativeVideoCatalog(session: try ready(t)); _ = try await c.refresh(chatID: chat)
        let reads = t.requests.count
        XCTAssertTrue(c.apply(["@type": "updateNewMessage", "message": message(5)], chatID: chat))
        XCTAssertFalse(c.apply(["@type": "updateNewMessage", "message": message(5)], chatID: chat))
        XCTAssertEqual(c.items.map(\.messageID), [5, 4, 3])
        let text: [String: Any] = ["@type": "messageText", "text": ["text": "removed video"]]
        XCTAssertTrue(c.apply(["@type": "updateMessageContent", "chat_id": chat, "message_id": 4, "new_content": text], chatID: chat))
        XCTAssertEqual(c.items.map(\.messageID), [5, 3])
        XCTAssertFalse(c.apply(["@type": "updateDeleteMessages", "chat_id": chat, "message_ids": [5], "from_cache": true], chatID: chat))
        XCTAssertTrue(c.apply(["@type": "updateDeleteMessages", "chat_id": chat, "message_ids": [5], "from_cache": false], chatID: chat))
        XCTAssertEqual(c.items.map(\.messageID), [3]); XCTAssertEqual(t.requests.count, reads)
    }
    func testIncrementalForeignMessagesCannotEnterCatalog() async throws {
        let t = ScriptTransport(); t.pages = [[message(3)], []]
        let c = NativeVideoCatalog(session: try ready(t)); _ = try await c.refresh(chatID: chat)
        XCTAssertFalse(c.apply(["@type": "updateNewMessage", "message": message(9, otherChat: true)], chatID: chat))
        XCTAssertEqual(c.items.map(\.messageID), [3])
    }

}
