import XCTest
@testable import NativeCore

private final class FailingHiddenDefaults: UserDefaults {
    var failAcknowledgment = false
    init(suite: String) { super.init(suiteName: suite)! }
    override func synchronize() -> Bool { failAcknowledgment ? false : super.synchronize() }
}

final class HiddenVideoTests: XCTestCase {
    private var suite: String!
    private var defaults: UserDefaults!
    override func setUp() {
        super.setUp()
        suite = "ChatCinema.HiddenVideoTests." + UUID().uuidString
        defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
    }
    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
        defaults = nil; suite = nil
        super.tearDown()
    }
    private func item(chat: Int64 = -7, message: Int64 = 1, file: Int32 = 9, title: String = "private-fixture.mp4") -> NativeVideoItem {
        NativeVideoItem(chatID: chat, messageID: message, fileID: file, byteCount: 1000, title: title, mimeType: "video/mp4")
    }
    func testHiddenIdentifierSurvivesReconstructionAndOnlyIdentifiersAreStored() throws {
        try NativeHiddenVideos(defaults: defaults).hide(item())
        let fresh = NativeHiddenVideos(defaults: UserDefaults(suiteName: suite)!)
        XCTAssertTrue(fresh.contains(item()))
        let data = try XCTUnwrap(defaults.data(forKey: NativeHiddenVideos.storageKey))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(Set(object.keys), Set(["version", "identifiers"]))
        let rows = try XCTUnwrap(object["identifiers"] as? [[String: Any]])
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(Set(rows[0].keys), Set(["chatID", "messageID"]))
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("private-fixture"))
    }
    func testRepeatedHideIsIdempotentAndDifferentChatStaysVisible() throws {
        let store = NativeHiddenVideos(defaults: defaults)
        try store.hide(item()); let first = defaults.data(forKey: NativeHiddenVideos.storageKey)
        try store.hide(item())
        XCTAssertEqual(defaults.data(forKey: NativeHiddenVideos.storageKey), first)
        XCTAssertEqual(store.count(chatID: -7), 1)
        XCTAssertFalse(store.contains(item(chat: -8)))
        XCTAssertEqual(store.visible([item(), item(chat: -8), item(message: 2)]).map(\.id), ["-8:1", "-7:2"])
    }
    func testEditsAndDisappearanceDoNotResurrectHiddenMessage() throws {
        let store = NativeHiddenVideos(defaults: defaults); try store.hide(item())
        XCTAssertTrue(store.visible([]).isEmpty)
        let edited = item(file: 42, title: "edited-name.mp4")
        XCTAssertTrue(store.contains(edited))
        XCTAssertTrue(store.visible([edited]).isEmpty)
        XCTAssertFalse(store.contains(item(message: 2, file: 42, title: "edited-name.mp4")))
    }
    func testRestoreOnlyAffectsSpecifiedChatAndCreatesNoMediaState() throws {
        let store = NativeHiddenVideos(defaults: defaults)
        try store.hide(item()); try store.hide(item(chat: -8))
        try store.restore(chatID: -7)
        XCTAssertFalse(store.contains(item()))
        XCTAssertTrue(store.contains(item(chat: -8)))
        XCTAssertEqual(store.count(chatID: -7), 0)
        XCTAssertEqual(store.count(chatID: -8), 1)
        try store.restore(chatID: -7)
        XCTAssertEqual(store.count(chatID: -8), 1)
    }
    func testDifferentStoreInstancesReadLatestStateBeforeMutating() throws {
        let first = NativeHiddenVideos(defaults: defaults), second = NativeHiddenVideos(defaults: defaults)
        try first.hide(item(message: 1)); try second.hide(item(message: 2))
        XCTAssertTrue(first.contains(item(message: 2)))
        XCTAssertEqual(second.count(chatID: -7), 2)
    }
    func testCorruptStorageIsPreservedAndMutationsFailExplicitly() throws {
        let broken = Data("{not-json".utf8)
        defaults.set(broken, forKey: NativeHiddenVideos.storageKey)
        let store = NativeHiddenVideos(defaults: defaults)
        XCTAssertEqual(store.storageIssue, .corruptStorage)
        XCTAssertEqual(store.visible([item()]).count, 1)
        XCTAssertThrowsError(try store.hide(item())) { XCTAssertEqual($0 as? NativeHiddenVideoError, .corruptStorage) }
        XCTAssertThrowsError(try store.restore(chatID: -7)) { XCTAssertEqual($0 as? NativeHiddenVideoError, .corruptStorage) }
        XCTAssertEqual(defaults.data(forKey: NativeHiddenVideos.storageKey), broken)
    }
    func testWrongVersionWrongTypeAndInvalidIdentifiersAreNotSilentlyReset() throws {
        let values: [Any] = ["wrong-type", Data(#"{"version":2,"identifiers":[]}"#.utf8),
                             Data(#"{"version":1,"identifiers":[{"chatID":0,"messageID":1}]}"#.utf8)]
        for value in values {
            defaults.set(value, forKey: NativeHiddenVideos.storageKey)
            let store = NativeHiddenVideos(defaults: defaults)
            XCTAssertEqual(store.storageIssue, .corruptStorage)
            XCTAssertThrowsError(try store.hide(item()))
        }
    }
    func testCapacityNeverEvictsPreviousHiddenIdentifiers() throws {
        let rows = (1...NativeHiddenVideos.maximumEntries).map { ["chatID": -7, "messageID": $0] }
        let full = try JSONSerialization.data(withJSONObject: ["version": 1, "identifiers": rows])
        defaults.set(full, forKey: NativeHiddenVideos.storageKey)
        let store = NativeHiddenVideos(defaults: defaults)
        try store.hide(item(message: 1)) // Duplicate stays legal at capacity.
        XCTAssertThrowsError(try store.hide(item(message: Int64(NativeHiddenVideos.maximumEntries + 1)))) {
            XCTAssertEqual($0 as? NativeHiddenVideoError, .storageFull)
        }
        XCTAssertEqual(defaults.data(forKey: NativeHiddenVideos.storageKey), full)
        XCTAssertTrue(store.contains(item(message: 1)))
        XCTAssertEqual(store.count(chatID: -7), NativeHiddenVideos.maximumEntries)
    }
    func testFailedWriteAcknowledgmentDoesNotReportSuccessAndRollsBack() throws {
        let failing = FailingHiddenDefaults(suite: suite)
        let store = NativeHiddenVideos(defaults: failing); try store.hide(item(message: 1))
        failing.failAcknowledgment = true
        XCTAssertThrowsError(try store.hide(item(message: 2))) { XCTAssertEqual($0 as? NativeHiddenVideoError, .persistenceFailed) }
        XCTAssertFalse(store.contains(item(message: 2)))
        XCTAssertTrue(store.contains(item(message: 1)))
        failing.failAcknowledgment = false
    }
    func testInvalidNewIdentifiersNeverWritePreferences() {
        let store = NativeHiddenVideos(defaults: defaults)
        XCTAssertThrowsError(try store.hide(item(chat: 0))) { XCTAssertEqual($0 as? NativeHiddenVideoError, .invalidIdentifier) }
        XCTAssertThrowsError(try store.hide(item(message: 0))) { XCTAssertEqual($0 as? NativeHiddenVideoError, .invalidIdentifier) }
        XCTAssertNil(defaults.object(forKey: NativeHiddenVideos.storageKey))
    }
}
