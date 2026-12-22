import XCTest
@testable import NativeCore

private final class ThumbnailFixtureTransport: TDJSONTransport {
    func request(_ object: [String: Any]) async throws -> [String: Any] {
        XCTFail("Catalog image extraction must not download or request anything")
        throw TelegramClientFailure.notReady
    }
    func close() async { }
}

@MainActor final class ThumbnailCatalogTests: XCTestCase {
    private let jpeg = Data([0xff, 0xd8, 0xff, 0xe0, 0x00, 0x10, 0xff, 0xd9])
    private func catalog() -> NativeVideoCatalog {
        NativeVideoCatalog(session: NativeTelegramSession(transport: ThumbnailFixtureTransport()))
    }
    private func file(_ id: Int = 17, size: Int = 12_000, downloadable: Bool = true, completed: Bool = false) -> [String: Any] {
        ["id": id, "size": size, "local": ["can_be_downloaded": downloadable, "is_downloading_completed": completed]]
    }
    private func thumbnail(_ id: Int = 17, size: Int = 12_000, format: String = "thumbnailFormatJpeg",
                           width: Int = 640, downloadable: Bool = true, completed: Bool = false) -> [String: Any] {
        ["format": ["@type": format], "width": width, "height": 360,
         "file": file(id, size: size, downloadable: downloadable, completed: completed)]
    }
    private func mini(_ bytes: Data? = nil, width: Int = 40) -> [String: Any] {
        ["width": width, "height": 24, "data": (bytes ?? jpeg).base64EncodedString()]
    }
    private func message(_ id: Int = 1, chat: Int = -7, image: [String: Any]? = nil,
                         inline: [String: Any]? = nil, cover: [String: Any]? = nil,
                         document: Bool = false, hidden: Bool = false) -> [String: Any] {
        let key = document ? "document" : "video"
        var media: [String: Any] = ["file_name": "fixture.mp4", "mime_type": "video/mp4", key: file(99, size: 1_000_000)]
        media["thumbnail"] = image; media["minithumbnail"] = inline
        var content: [String: Any] = ["@type": document ? "messageDocument" : "messageVideo", key: media, "has_spoiler": hidden]
        content["cover"] = cover
        return ["id": id, "chat_id": chat, "content": content]
    }
    private func add(_ message: [String: Any], to catalog: NativeVideoCatalog) {
        XCTAssertTrue(catalog.apply(["@type": "updateNewMessage", "message": message], chatID: -7))
    }
    func testJPEGAndInlineImageComeFromEachCorrespondingMessage() {
        let c = catalog()
        add(message(1, image: thumbnail(17), inline: mini()), to: c)
        add(message(2, image: thumbnail(18)), to: c)
        XCTAssertEqual(c.items.map { $0.thumbnail?.fileID }, [18, 17])
        XCTAssertEqual(c.items[1].minithumbnail, jpeg)
        XCTAssertNil(c.items[0].minithumbnail)
        XCTAssertEqual(c.items[1].fileID, 99)
    }
    func testVideoDocumentUsesItsOwnJPEGThumbnail() {
        let c = catalog(); add(message(image: thumbnail(21), inline: mini(), document: true), to: c)
        XCTAssertEqual(c.items.first?.thumbnail?.fileID, 21)
        XCTAssertEqual(c.items.first?.minithumbnail, jpeg)
    }
    func testCoverPhotoIsPreferredAndLargestBoundedJPEGSizeWins() {
        let c = catalog()
        let cover: [String: Any] = ["sizes": [
            ["width": 160, "height": 90, "photo": file(31, size: 4000)],
            ["width": 1280, "height": 720, "photo": file(32, size: 200_000)],
            ["width": 1920, "height": 1080, "photo": file(33, size: 600_000)]
        ], "minithumbnail": mini()]
        add(message(image: thumbnail(17), cover: cover), to: c)
        XCTAssertEqual(c.items.first?.thumbnail, NativeThumbnail(fileID: 32, byteCount: 200_000, width: 1280, height: 720))
        XCTAssertEqual(c.items.first?.minithumbnail, jpeg)
    }
    func testUnusableCoverFallsBackToVideoImage() {
        let c = catalog()
        let cover: [String: Any] = ["sizes": [["width": 2049, "height": 1000, "photo": file(31)]]]
        add(message(image: thumbnail(17), cover: cover), to: c)
        XCTAssertEqual(c.items.first?.thumbnail?.fileID, 17)
    }
    func testUnsupportedLargeOrInvalidImagesDoNotRemoveVideo() {
        let bad = [thumbnail(format: "thumbnailFormatMpeg4"), thumbnail(format: "thumbnailFormatPng"),
                   thumbnail(size: 524_289), thumbnail(size: 0), thumbnail(width: 2049), thumbnail(width: 0)]
        for image in bad {
            let c = catalog(); add(message(image: image), to: c)
            XCTAssertEqual(c.items.count, 1)
            XCTAssertNil(c.items.first?.thumbnail)
        }
    }
    func testDownloadabilityRequiredUnlessAlreadyComplete() {
        let c = catalog(); add(message(image: thumbnail(downloadable: false)), to: c)
        XCTAssertNil(c.items.first?.thumbnail)
        let complete = catalog(); add(message(image: thumbnail(downloadable: false, completed: true)), to: complete)
        XCTAssertNotNil(complete.items.first?.thumbnail)
    }
    func testInlineJPEGSizeDimensionsAndStrictBase64AreChecked() {
        var oversized = Data([0xff, 0xd8, 0xff]); oversized.append(Data(repeating: 0, count: 16_382))
        var invalidBase64 = mini(); invalidBase64["data"] = jpeg.base64EncodedString() + "\n"
        let bad = [mini(Data([0x89, 0x50, 0x4e, 0x47])), mini(oversized), mini(width: 101), invalidBase64]
        for inline in bad {
            let c = catalog(); add(message(inline: inline), to: c)
            XCTAssertNil(c.items.first?.minithumbnail)
            XCTAssertEqual(c.items.count, 1)
        }
    }
    func testMissingOrSpoilerImageKeepsPlayableVideoWithoutExposingPreview() {
        let c = catalog(); add(message(), to: c)
        XCTAssertNil(c.items.first?.thumbnail); XCTAssertNil(c.items.first?.minithumbnail)
        let hidden = catalog(); add(message(image: thumbnail(), inline: mini(), hidden: true), to: hidden)
        XCTAssertEqual(hidden.items.count, 1)
        XCTAssertNil(hidden.items.first?.thumbnail); XCTAssertNil(hidden.items.first?.minithumbnail)
    }
    func testEditedCoverUpdatesSameItemAndForeignChatCannotReplaceIt() {
        let c = catalog(); add(message(image: thumbnail(17)), to: c)
        let updated = message(image: thumbnail(18))
        XCTAssertTrue(c.apply(["@type": "updateMessageContent", "chat_id": -7, "message_id": 1,
                               "new_content": updated["content"]!], chatID: -7))
        XCTAssertEqual(c.items.count, 1); XCTAssertEqual(c.items.first?.thumbnail?.fileID, 18)
        XCTAssertFalse(c.apply(["@type": "updateNewMessage", "message": message(chat: -8, image: thumbnail(19))], chatID: -7))
        XCTAssertFalse(c.apply(["@type": "updateMessageContent", "chat_id": -8, "message_id": 1,
                                "new_content": message(image: thumbnail(19))["content"]!], chatID: -7))
        XCTAssertEqual(c.items.first?.thumbnail?.fileID, 18)
    }
}
