import XCTest
@testable import PocketVoice

final class FormattersAndModelsTests: XCTestCase {
    func testTimeFormatter() {
        XCTAssertEqual(PocketFormatters.time(0), "0:00")
        XCTAssertEqual(PocketFormatters.time(59.4), "0:59")
        XCTAssertEqual(PocketFormatters.time(65), "1:05")
        XCTAssertEqual(PocketFormatters.time(3661), "1:01:01")
        XCTAssertEqual(PocketFormatters.time(.nan), "0:00")
        XCTAssertEqual(PocketFormatters.time(-12), "0:00")
    }

    func testSpeedFormatterPreservesQuarterSteps() {
        XCTAssertEqual(PocketFormatters.speed(1.0), "1×")
        XCTAssertEqual(PocketFormatters.speed(1.25), "1.25×")
        XCTAssertEqual(PocketFormatters.speed(1.5), "1.5×")
        XCTAssertEqual(PocketFormatters.speed(1.75), "1.75×")
        XCTAssertEqual(PocketFormatters.speed(2.0), "2×")
        XCTAssertEqual(PocketFormatters.speed(0.5), "0.5×")
        XCTAssertEqual(PocketFormatters.speed(.nan), "1×")
    }

    func testEtaAndElapsedFormatters() {
        XCTAssertEqual(PocketFormatters.eta(0.4), "Almost done")
        XCTAssertEqual(PocketFormatters.eta(12), "About 12s left")
        XCTAssertEqual(PocketFormatters.eta(60), "About 1m left")
        XCTAssertEqual(PocketFormatters.eta(125), "About 2m 5s left")
        XCTAssertEqual(PocketFormatters.eta(.infinity), "Estimating time…")

        XCTAssertEqual(PocketFormatters.elapsed(0), "0s")
        XCTAssertEqual(PocketFormatters.elapsed(42.9), "42s")
        XCTAssertEqual(PocketFormatters.elapsed(65), "1m 05s")
        XCTAssertEqual(PocketFormatters.elapsed(-3), "0s")
    }

    func testCleanDomainStripsWWW() {
        XCTAssertEqual(PocketFormatters.cleanDomain(from: "https://www.example.com/article"), "example.com")
        XCTAssertEqual(PocketFormatters.cleanDomain(from: "https://docs.swift.org/guide"), "docs.swift.org")
        XCTAssertNil(PocketFormatters.cleanDomain(from: nil))
        XCTAssertNil(PocketFormatters.cleanDomain(from: "not a url"))
    }

    func testLegacyLibraryClipJSONDecodesWithDefaults() throws {
        let clipID = UUID()
        let json = """
        {
          "id": "\(clipID.uuidString)",
          "text": "Legacy saved clip text.",
          "voiceName": "Alba",
          "filename": "\(clipID.uuidString).wav",
          "createdAt": 0
        }
        """.data(using: .utf8)!

        let decoded = try JSONDecoder().decode(LibraryClip.self, from: json)
        XCTAssertEqual(decoded.id, clipID)
        XCTAssertEqual(decoded.isFavourite, false)
        XCTAssertEqual(decoded.isDownloaded, true)
        XCTAssertEqual(decoded.lastPosition, 0)
        XCTAssertNil(decoded.preferredRate)
        XCTAssertTrue(decoded.bookmarks.isEmpty)
        XCTAssertNil(decoded.paragraphTimings)
    }

    func testLibraryClipRoundTripsBookmarksAndParagraphTimings() throws {
        let original = LibraryClip(
            id: UUID(),
            text: "First.\n\nSecond.",
            voiceName: "Alba",
            voicePresetID: "alba",
            filename: "sample.wav",
            createdAt: Date(timeIntervalSince1970: 1_700_000_000),
            sourceTitle: "Morning Note",
            preferredRate: 1.25,
            paragraphTimings: [
                ParagraphTiming(paragraphIndex: 0, startFraction: 0.0, endFraction: 0.4),
                ParagraphTiming(paragraphIndex: 1, startFraction: 0.4, endFraction: 1.0),
            ]
        )
        var withBookmark = original
        let bookmarkTime = Date(timeIntervalSince1970: 1_700_000_000)
        withBookmark.bookmarks = [ClipBookmark(positionSeconds: 3.5, label: "Key point", createdAt: bookmarkTime)]

        let data = try JSONEncoder().encode(withBookmark)
        let decoded = try JSONDecoder().decode(LibraryClip.self, from: data)
        XCTAssertEqual(decoded.id, withBookmark.id)
        XCTAssertEqual(decoded.preferredRate, 1.25)
        XCTAssertEqual(decoded.paragraphTimings, withBookmark.paragraphTimings)
        XCTAssertEqual(decoded.bookmarks.count, 1)
        XCTAssertEqual(decoded.bookmarks[0].label, "Key point")
        XCTAssertEqual(decoded.bookmarks[0].positionSeconds, 3.5, accuracy: 0.0001)
        XCTAssertEqual(decoded.displayTitle, "Morning Note")
    }

    func testDocumentNavigationChaptersAndSearch() {
        let doc = """
        # Introduction
        Hello world from PocketVoice offline speech.

        Chapter 2: Deeper Dive
        We discuss offline synthesis and pocketvoice playback speed.
        """
        let chapters = DocumentNavigation.chapters(in: doc)
        XCTAssertEqual(chapters.count, 2)
        XCTAssertEqual(chapters[0].title, "Introduction")
        XCTAssertEqual(chapters[0].fraction, 0, accuracy: 0.0001)
        XCTAssertEqual(chapters[1].title, "Chapter 2: Deeper Dive")
        XCTAssertGreaterThan(chapters[1].fraction, 0.2)

        XCTAssertTrue(DocumentNavigation.search("a", in: doc).isEmpty)
        let hits = DocumentNavigation.search("pocketvoice", in: doc)
        XCTAssertEqual(hits.count, 2)
        XCTAssertLessThan(hits[0].fraction, hits[1].fraction)
    }
}

final class SprintAReliabilityTests: XCTestCase {
    func testAppGroupCandidatesPreferALTAppGroupsThenLiteral() {
        XCTAssertEqual(
            AppGroupResolver.candidateIDs(infoDictionary: [
                "ALTAppGroups": ["group.TEAMID.com.vignesh.pocketvoice", "  ", "group.TEAMID.com.vignesh.pocketvoice"]
            ]),
            ["group.TEAMID.com.vignesh.pocketvoice", "group.com.vignesh.pocketvoice"]
        )
        XCTAssertEqual(
            AppGroupResolver.candidateIDs(infoDictionary: nil),
            ["group.com.vignesh.pocketvoice"]
        )
        XCTAssertEqual(
            AppGroupResolver.candidateIDs(infoDictionary: ["ALTAppGroups": "not-an-array"]),
            ["group.com.vignesh.pocketvoice"]
        )
    }

    @MainActor
    func testSpeakDraftStoreRoundTripClearAndEmptyDeletes() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("draft-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = SpeakDraftStore(directory: dir, debounceSeconds: 0.05)
        XCTAssertNil(store.load())

        let draft = SpeakDraft(
            text: "Hello draft", urlText: "",
            importedTitle: "Title", importedSourceURL: "https://example.com",
            updatedAt: Date(timeIntervalSince1970: 1_700_000_000))
        store.flush(draft)
        XCTAssertEqual(store.load(), draft)

        store.clear()
        XCTAssertNil(store.load())

        store.flush(draft)
        store.flush(SpeakDraft(text: "  ", urlText: "", importedTitle: nil,
                                importedSourceURL: nil, updatedAt: Date()))
        XCTAssertNil(store.load(), "empty draft deletes the file")
    }

    @MainActor
    func testSpeakDraftStoreClearCancelsPendingSave() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("draft-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = SpeakDraftStore(directory: dir, debounceSeconds: 0.05)
        store.scheduleSave(SpeakDraft(
            text: "About to clear", urlText: "", importedTitle: nil,
            importedSourceURL: nil, updatedAt: Date()))
        store.clear()
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertNil(store.load(), "cleared draft must not be resurrected by a queued save")
    }

    func testPlayableFileValidation() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("queue-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        XCTAssertFalse(AudioPlayer.isPlayableFile(dir.appendingPathComponent("missing.wav")))

        let empty = dir.appendingPathComponent("empty.wav")
        try Data().write(to: empty)
        XCTAssertFalse(AudioPlayer.isPlayableFile(empty))

        let garbage = dir.appendingPathComponent("garbage.wav")
        try Data("not audio at all, definitely not a wav file".utf8).write(to: garbage)
        XCTAssertFalse(AudioPlayer.isPlayableFile(garbage))

        let valid = dir.appendingPathComponent("valid.wav")
        try VoiceAudioProcessor.encodeWAV(
            samples: [Float](repeating: 0.1, count: 24_000), sampleRate: 24_000
        ).write(to: valid)
        XCTAssertTrue(AudioPlayer.isPlayableFile(valid))
    }

    @MainActor
    func testLiveReaderGenerationWindowIsBounded() {
        XCTAssertEqual(
            LiveReaderPlayer.generationWindow(currentIndex: 0, sentenceCount: 500),
            0..<8)
        XCTAssertEqual(
            LiveReaderPlayer.generationWindow(currentIndex: 100, sentenceCount: 500),
            100..<108)
        XCTAssertEqual(
            LiveReaderPlayer.generationWindow(currentIndex: 498, sentenceCount: 500),
            498..<500)
        XCTAssertEqual(
            LiveReaderPlayer.generationWindow(currentIndex: 0, sentenceCount: 3),
            0..<3)
        XCTAssertEqual(
            LiveReaderPlayer.generationWindow(currentIndex: 0, sentenceCount: 0),
            0..<0)
    }
}
