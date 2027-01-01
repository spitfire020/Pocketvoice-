import XCTest
@testable import PocketVoice

/// Regression tests for the PR #117 Area 1 line-by-line review fixes.
@MainActor
final class Area1LineByLineFixTests: XCTestCase {

    private func makeTempDir(_ prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    // F9: textEditedAt must survive encode/decode, or every relaunch
    // reset the legacy-adoption proof to nil (= allowed).
    func testTextEditedAtRoundTrips() throws {
        let edited = Date(timeIntervalSince1970: 1_767_225_600)
        let clip = LibraryClip(
            id: UUID(), text: "Edited text.", voiceName: "Alba",
            filename: "clip.wav", createdAt: Date(timeIntervalSince1970: 0),
            isDownloaded: false, textEditedAt: edited)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = try decoder.decode(
            LibraryClip.self, from: encoder.encode(clip))
        XCTAssertEqual(decoded.textEditedAt, edited)
    }

    func testDisplayTitleSkipsWhitespaceOnlyTitle() {
        let clip = LibraryClip(
            id: UUID(), text: "Real preview text.", voiceName: "Alba",
            filename: "clip.wav", createdAt: Date(),
            sourceTitle: "  Source Title  ", title: "   ",
            isDownloaded: false)
        XCTAssertEqual(clip.displayTitle, "Source Title")
    }

    // Non-positive split limit must not spin forever.
    func testSplitOversizedChapterNonPositiveLimit() {
        for limit in [0, -1, Int.min] {
            let parts = DocumentImporter.splitOversizedChapter(
                title: "Chapter", text: "Some readable text.",
                sourceRef: nil, limit: limit)
            XCTAssertEqual(parts.count, 1)
            XCTAssertEqual(parts.first?.text, "Some readable text.")
        }
    }

    // Credential query variants must not persist in stored URLs.
    func testSanitizedStoredURLStripsCredentialVariants() throws {
        let raw = "https://example.com/a?accessToken=1&authToken=2"
            + "&refresh_token=3&client_secret=4&jwt=5&x-api-key=6"
            + "&private_key=7&page=2"
        let cleaned = try XCTUnwrap(
            ClipboardSharePayload.sanitizedStoredURLString(raw))
        XCTAssertTrue(cleaned.contains("page=2"), cleaned)
        for secret in ["accessToken", "authToken", "refresh_token",
                       "client_secret", "jwt", "x-api-key", "private_key"] {
            XCTAssertFalse(cleaned.contains(secret), cleaned)
        }
    }

    func testAudioContentHashEmptyAndStable() throws {
        let dir = try makeTempDir("AudioHash")
        let empty = dir.appendingPathComponent("empty.wav")
        try Data().write(to: empty)
        XCTAssertNil(LibraryStore.audioContentHash(at: empty))

        let file = dir.appendingPathComponent("audio.wav")
        try Data(repeating: 0x2A, count: 200_000).write(to: file)
        let first = try XCTUnwrap(LibraryStore.audioContentHash(at: file))
        XCTAssertEqual(first, LibraryStore.audioContentHash(at: file))

        var mutated = try Data(contentsOf: file)
        mutated[mutated.count - 1] = 0x2B
        try mutated.write(to: file)
        XCTAssertNotEqual(first, LibraryStore.audioContentHash(at: file))
    }

    // Empty chapter audio must be refused, not stamped as saved.
    @MainActor
    func testSaveChapterAudioRejectsEmptyFile() throws {
        let dir = try makeTempDir("EmptyChapterAudio")
        let store = LibraryStore(libraryRoot: dir)
        let (clip, _) = try store.addBook(
            title: "Book", sourceKind: .epub,
            chapters: [ImportedChapter(title: "One", text: "Chapter text.")],
            voice: PresetVoices.defaultVoice)
        let empty = dir.appendingPathComponent("empty.wav")
        try Data().write(to: empty)
        XCTAssertThrowsError(try store.saveChapterAudio(
            wavFileURL: empty, clipID: clip.id, chapterIndex: 0,
            voice: PresetVoices.defaultVoice, expectedText: "Chapter text."))
        XCTAssertNil(store.savedChapterAudioURL(
            clipID: clip.id, chapterIndex: 0))
    }

    // The 501st pronunciation must be refused openly, not saved and
    // then silently dropped by load-time sanitisation.
    @MainActor
    func testPronunciationStoreEnforcesCapOnAdd() throws {
        let dir = try makeTempDir("PronunciationCap")
        let url = dir.appendingPathComponent("pronunciations.json")
        let seed = (0..<PronunciationStore.maxEntries).map {
            PronunciationEntry(word: "word\($0)", spoken: "spoken\($0)")
        }
        try JSONEncoder().encode(seed).write(to: url)
        let store = PronunciationStore(fileURL: url)
        XCTAssertEqual(store.entries.count, PronunciationStore.maxEntries)
        store.add(word: "overflow", spoken: "overflow")
        XCTAssertEqual(store.entries.count, PronunciationStore.maxEntries)
        XCTAssertFalse(store.entries.contains { $0.word == "overflow" })
        XCTAssertNotNil(store.errorMessage)
        // Replacing an existing word still works at the cap.
        store.add(word: "word0", spoken: "replaced")
        XCTAssertEqual(
            store.entries.first { $0.word == "word0" }?.spoken, "replaced")
    }
}
