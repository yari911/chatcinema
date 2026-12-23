import XCTest
@testable import NativeCore

final class InfuseLinkTests: XCTestCase {
    func testSubtitlePositionAndStrictEncoding() throws {
        let video = Video(
            id: "tg-1-2-3",
            title: "第 10 期（上）· 2026-12-17",
            mediaURL: URL(string: "http://cinema-edge.local:18880/api/v2/stream?id=tg-1-2-3")!,
            subtitleURL: URL(string: "http://cinema-edge.local:18880/api/v2/stream?id=tg-sub-4")!,
            positionSeconds: 125
        )
        let url = try InfuseLink.make(video)
        XCTAssertEqual(url.scheme, "infuse")
        XCTAssertEqual(url.host, "x-callback-url")
        XCTAssertEqual(url.path, "/play")
        let raw = url.absoluteString
        XCTAssertTrue(raw.contains("x-success=chatcinema%3A%2F%2Fx-callback-url%2FplaybackDidFinish"))
        XCTAssertTrue(raw.contains("x-error=chatcinema%3A%2F%2Fx-callback-url%2FplaybackDidFail"))
        XCTAssertTrue(raw.contains("position=125"))
        let parts = URLComponents(url: url, resolvingAgainstBaseURL: false)!.queryItems!
        XCTAssertEqual(parts.first { $0.name == "filename" }?.value, video.title)
        XCTAssertEqual(parts.first { $0.name == "url" }?.value, video.mediaURL.absoluteString)
        XCTAssertEqual(parts.first { $0.name == "sub" }?.value, video.subtitleURL!.absoluteString)
    }

    func testMultiSegmentPlaylistEmitsMultipleURLParams() throws {
        let v1 = Video(id: "s1", title: "第 10 期（上）· 2026-12-17",
                       mediaURL: URL(string: "http://cinema-edge.local:18880/api/v2/stream?id=tg-1")!, subtitleURL: nil)
        let v2 = Video(id: "s2", title: "第 10 期（上）· 2026-12-17",
                       mediaURL: URL(string: "http://cinema-edge.local:18880/api/v2/stream?id=tg-2")!, subtitleURL: nil)
        let url = try InfuseLink.makePlaylist([v1, v2], position: 42)
        let urls = URLComponents(url: url, resolvingAgainstBaseURL: false)!.queryItems!.filter { $0.name == "url" }.compactMap(\.value)
        XCTAssertEqual(urls, [v1.mediaURL.absoluteString, v2.mediaURL.absoluteString])
        XCTAssertTrue(url.absoluteString.contains("position=42"))
    }

    func testCredentialLoopbackAndTelegramPageUrlsAreRejected() {
        for source in [
            "https://" + UUID().uuidString + ":" + UUID().uuidString + "@" + "example.invalid/video",
            "https://t.me/fixture",
            "file:///tmp/video.mp4",
            "http://127.0.0.1:1234/media/ticket/video",
            "http://localhost:8080/video.mp4"
        ] {
            let video = Video(id: "fixture", title: "fixture.mp4", mediaURL: URL(string: source)!, subtitleURL: nil)
            XCTAssertThrowsError(try InfuseLink.make(video))
        }
    }

    func testCallbackParsingExtractsPositionAndSanitizesErrors() {
        let finishURL = URL(string: "chatcinema://x-callback-url/playbackDidFinish?url=http%3A%2F%2Fcinema-edge.local%3A18880%2Fapi%2Fv2%2Fstream%3Fid%3Dtg-9&position=312.5&duration=2634")!
        XCTAssertEqual(InfuseLink.parseCallback(finishURL),
                       .finished(streamID: "tg-9", positionSeconds: 312.5, durationSeconds: 2634))

        let failURL = URL(string: "chatcinema://x-callback-url/playbackDidFail?url=http%3A%2F%2Fcinema-edge.local%3A18880%2Fapi%2Fv2%2Fstream%3Fid%3Dtg-9&errorMessage=Cannot%20open%20http%3A%2F%2Fsecret.host%2Fx")!
        XCTAssertEqual(InfuseLink.parseCallback(failURL),
                       .failed(streamID: "tg-9", message: "Cannot open [媒体地址]"))

        let homeURL = URL(string: "chatcinema://home")!
        XCTAssertNil(InfuseLink.parseCallback(homeURL))
    }
}
