import XCTest
@testable import NativeCore

final class UpdateSubtitleTests: XCTestCase {
    func testUpdatesAreRestrictedToConfirmedChat() {
        XCTAssertTrue(NativeCatalogUpdate.affects(["@type": "updateNewMessage", "message": ["chat_id": -7]], chatID: -7))
        XCTAssertFalse(NativeCatalogUpdate.affects(["@type": "updateNewMessage", "message": ["chat_id": -8]], chatID: -7))
        XCTAssertTrue(NativeCatalogUpdate.affects(["@type": "updateMessageContent", "chat_id": -7], chatID: -7))
        XCTAssertTrue(NativeCatalogUpdate.affects(["@type": "updateDeleteMessages", "chat_id": -7], chatID: -7))
        XCTAssertFalse(NativeCatalogUpdate.affects(["@type": "updateFile", "chat_id": -7], chatID: -7))
        XCTAssertFalse(NativeCatalogUpdate.affects(["@type": "updateNewMessage"], chatID: -7))
    }
    func testSubtitleContentRequiresUtf8AndCorrectFormat() {
        XCTAssertTrue(NativeCatalogUpdate.validSubtitle(Data("1\n00:00:01,000 --> 00:00:02,000\n中文字幕".utf8), extension: "srt"))
        XCTAssertTrue(NativeCatalogUpdate.validSubtitle(Data("[Script Info]\n[Events]\nDialogue: 0,0:00:01.00,0:00:02.00,Default,,0,0,0,,中文字幕".utf8), extension: "ass"))
        XCTAssertFalse(NativeCatalogUpdate.validSubtitle(Data([0xff, 0xfe, 0x80]), extension: "srt"))
        XCTAssertFalse(NativeCatalogUpdate.validSubtitle(Data("not a subtitle".utf8), extension: "srt"))
        XCTAssertFalse(NativeCatalogUpdate.validSubtitle(Data(repeating: 65, count: 2_097_153), extension: "ass"))
    }
}

@MainActor final class SubtitleCatalogTests: XCTestCase {
    private func document(name: String = "episode.zh.srt", chat: Int = -7, size: Int = 120) -> [String: Any] {
        ["chat_id": chat, "id": 9, "content": ["@type": "messageDocument", "document": ["file_name": name,
          "mime_type": "application/octet-stream", "document": ["id": 12, "size": size, "local": ["can_be_downloaded": true]]]]]
    }
    func testDocumentDetectionDoesNotTrustMimeAndRejectsForeignOrUnsafeFiles() {
        XCTAssertNotNil(NativeVideoCatalog.subtitle(document(), chatID: -7))
        XCTAssertNotNil(NativeVideoCatalog.subtitle(document(name: "episode.ASS"), chatID: -7))
        XCTAssertNil(NativeVideoCatalog.subtitle(document(chat: -8), chatID: -7))
        XCTAssertNil(NativeVideoCatalog.subtitle(document(name: "../episode.srt"), chatID: -7))
        XCTAssertNil(NativeVideoCatalog.subtitle(document(name: "x\nsrt.srt"), chatID: -7))
        XCTAssertNil(NativeVideoCatalog.subtitle(document(size: 2_097_153), chatID: -7))
        XCTAssertNil(NativeVideoCatalog.subtitle(document(name: "episode.zip"), chatID: -7))
    }
    func testMatchingKeepsAmbiguousChoicesAndExcludesOtherEpisodes() {
        let video = NativeVideoItem(chatID: -7, messageID: 1, fileID: 1, byteCount: 100, title: "episode.mp4", mimeType: "video/mp4")
        let same = NativeVideoCatalog.subtitle(document(), chatID: -7)!
        let another = NativeVideoCatalog.subtitle(document(name: "episode2.srt"), chatID: -7)!
        let exact = NativeVideoCatalog.subtitle(document(name: "episode.ass"), chatID: -7)!
        let matched = NativeVideoCatalog.matchingSubtitles(for: video, among: [same, another, exact])
        XCTAssertEqual(matched.map(\.title), ["episode.zh.srt", "episode.ass"])
    }
}
