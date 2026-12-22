import XCTest
@testable import NativeCore

final class PresentationTests: XCTestCase {
    func testReleaseFilenameBecomesReadableWithoutInventingTranslation() {
        let raw = "One.Hundred.Years.of.Solitude.S02E08.1080p.WEB.h264-EDITH.mp4"
        let value = NativeMediaPresentation(title: raw)
        XCTAssertEqual(value.title, "One Hundred Years of Solitude")
        XCTAssertEqual(value.episode, "S02 · E08")
        XCTAssertEqual(value.detail, "S02 · E08  ·  1080p")
        XCTAssertEqual(value.originalTitle, raw)
    }
    func testChineseTitleAndYearAreRetained() {
        let value = NativeMediaPresentation(title: "地狱.大.状（2026）.S01E02.mp4")
        XCTAssertEqual(value.title, "地狱 大 状（2026）")
        XCTAssertEqual(value.detail, "S01 · E02")
    }
    func testSimpleChineseFilenameDoesNotGainFakeMetadata() {
        let value = NativeMediaPresentation(title: "夜王.mp4")
        XCTAssertEqual(value.title, "夜王")
        XCTAssertEqual(value.detail, "视频")
        XCTAssertNil(value.episode)
    }
    func testEpisodeNameAfterEpisodeNumberSurvives() {
        let value = NativeMediaPresentation(title: "Show.S01E02.The.Return.mkv")
        XCTAssertEqual(value.title, "Show The Return")
        XCTAssertEqual(value.episode, "S01 · E02")
    }
    func testLoneWebIsNotAssumedToBeTechnicalMetadata() {
        XCTAssertEqual(NativeMediaPresentation(title: "The.Web.mp4").title, "The Web")
        XCTAssertEqual(NativeMediaPresentation(title: "WEB.of.Lies.mp4").title, "WEB of Lies")
        XCTAssertEqual(NativeMediaPresentation(title: "HD.mp4").title, "HD")
    }
    func testResolutionEmbeddedInRealTitleIsNotRemoved() {
        let value = NativeMediaPresentation(title: "1080p谣言_另一种人生.mp4")
        XCTAssertEqual(value.title, "1080p谣言 另一种人生")
        XCTAssertEqual(value.detail, "视频")
    }
    func testUnicodeAndPunctuationArePreserved() {
        let value = NativeMediaPresentation(title: "旅行_🌊_東京：夏日！.MOV")
        XCTAssertEqual(value.title, "旅行 🌊 東京：夏日！")
        XCTAssertEqual(value.originalTitle, "旅行_🌊_東京：夏日！.MOV")
    }
    func testKnownTechnicalTailWithMixedCaseAndAudio() {
        let value = NativeMediaPresentation(title: "Film.Title.2160p.WEB-DL.H.265.DDP5.1-GROUP.MKV")
        XCTAssertEqual(value.title, "Film Title")
        XCTAssertEqual(value.detail, "2160p")
    }
    func testNonTechnicalTailAndUnknownExtensionAreNotDropped() {
        let value = NativeMediaPresentation(title: "Family.Web.of.Life.notes")
        XCTAssertEqual(value.title, "Family Web of Life notes")
        XCTAssertEqual(value.detail, "视频")
    }
    func testEmptyCleanedTitleFallsBackToOriginal() {
        XCTAssertEqual(NativeMediaPresentation(title: ".mp4").title, ".mp4")
        XCTAssertEqual(NativeMediaPresentation(title: "S01E01.1080p.WEB.h264.mp4").title,
                       "S01E01.1080p.WEB.h264.mp4")
    }

    func testSalonTimecodeStrippingBadgesAndSegmentGrouping() {
        let s1 = NativeVideoItem(
            chatID: 1, messageID: 10, fileID: 101, byteCount: 1000,
            title: "第 10 期 (上) 2026-12-17 00 00 00 000 00 43 54 299 4K 60fps seg1.mp4",
            mimeType: "video/mp4"
        )
        let s2 = NativeVideoItem(
            chatID: 1, messageID: 11, fileID: 102, byteCount: 1000,
            title: "第 10 期 (上) 2026-12-17 00 43 54 299 01 12 00 000 4K 60fps seg2.mp4",
            mimeType: "video/mp4"
        )
        let p1 = NativeMediaPresentation(title: s1.title)
        XCTAssertEqual(p1.title, "第 10 期（上）· 2026-12-17")
        XCTAssertEqual(p1.category, .salon)
        XCTAssertEqual(p1.segmentIndex, 1)
        XCTAssertEqual(p1.badges, ["4K", "60fps", "43:54", "seg1"])

        let grouped = NativeSegmentGrouper.group([s2, s1])
        XCTAssertEqual(grouped.count, 1)
        if case .collection(let group) = grouped[0] {
            XCTAssertEqual(group.segments.map(\.messageID), [10, 11])
            XCTAssertTrue(group.badges.contains("共 2 段"))
            XCTAssertTrue(group.badges.contains("4K"))
            XCTAssertTrue(group.badges.contains("60fps"))
        } else {
            XCTFail("Expected episode collection")
        }
    }

    func testCategoryClassificationAndPlaybackHistory() {
        let ai = NativeMediaPresentation(title: "nolan_parallax_in_folds_2K_master.mp4", durationSeconds: 15, width: 2048, height: 1152)
        XCTAssertEqual(ai.category, .aiVideo)
        XCTAssertEqual(ai.resolutionBadge, "2K")

        var store = NativePlaybackHistoryStore()
        store.recordFinish(itemID: "1:10", streamID: "tg-1-10-101", position: 120, duration: 600)
        XCTAssertEqual(store.resumeSeconds(for: "1:10"), 120)
        XCTAssertEqual(store.progressFraction(for: "1:10") ?? 0, 0.2, accuracy: 0.01)

        // Near EOF marks completed and resets resume to 0.
        store.recordFinish(itemID: "1:10", streamID: "tg-1-10-101", position: 598, duration: 600)
        XCTAssertEqual(store.resumeSeconds(for: "1:10"), 0)
        XCTAssertNil(store.progressFraction(for: "1:10"))
    }
}
