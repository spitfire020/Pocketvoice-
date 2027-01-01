import XCTest
@testable import PocketVoice

/// Snappy-performance area B (Library/Stores/launch/search) parity
/// tests: validation memoisation hit/invalidation, clip-ID index
/// parity, clips-revision bumps, and search/offline-ready pure
/// parity. Every assertion is about identical results; timing is
/// measured by the perf harness, never asserted here.
@MainActor
final class PerformanceLibraryTests: XCTestCase {

    private func makeTempDir(_ prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    private var alba: VoiceProfile { PresetVoices.all[0] }
    private var anna: VoiceProfile { PresetVoices.all[1] }

    private func dummyAudio(in dir: URL, bytes: Int = 2_048) throws -> URL {
        let url = dir.appendingPathComponent("dummy-\(UUID().uuidString).wav")
        try Data(repeating: 0x2A, count: bytes).write(to: url)
        return url
    }

    private func makeDownloadedClip(
        in dir: URL
    ) throws -> (LibraryStore, LibraryClip) {
        let store = LibraryStore(libraryRoot: dir)
        let added = try XCTUnwrap(store.addOrFindText(
            text: "A clip worth validating repeatedly.", voice: alba)?.clip)
        XCTAssertTrue(try store.restoreDownload(
            added, wavFileURL: try dummyAudio(in: dir),
            voice: anna, expectedText: added.text))
        return (store, try XCTUnwrap(store.clip(withID: added.id)))
    }

    // Repeated validation of an unchanged clip is memoised: one
    // cache entry per distinct assertion set, identical results.
    func testClipValidationMemoHitAndAssertionSeparation() throws {
        let dir = try makeTempDir("PerfClipMemo")
        let (store, stored) = try makeDownloadedClip(in: dir)

        XCTAssertTrue(store.isClipAudioDownloaded(stored, expectedVoice: anna))
        XCTAssertEqual(store.validationCacheCountForTesting, 1)
        XCTAssertTrue(store.isClipAudioDownloaded(stored, expectedVoice: anna))
        XCTAssertNotNil(store.validatedClipAudioURL(for: stored, expectedVoice: anna))
        XCTAssertEqual(store.validationCacheCountForTesting, 1,
                       "unchanged inputs must hit the memo")

        // Wrong voice is a different assertion set and still fails.
        XCTAssertFalse(store.isClipAudioDownloaded(stored, expectedVoice: alba))
        XCTAssertFalse(store.isClipAudioDownloaded(stored, expectedVoice: alba))
        XCTAssertEqual(store.validationCacheCountForTesting, 2)

        // Existence (Bool-only) is keyed separately from strict.
        XCTAssertTrue(store.hasDownloadedClipAudioForExistence(stored))
        XCTAssertTrue(store.hasDownloadedClipAudioForExistence(stored))
        XCTAssertEqual(store.validationCacheCountForTesting, 3)

        // Explicit expected-text gates bypass the memo entirely.
        XCTAssertTrue(store.isClipAudioDownloaded(
            stored, expectedVoice: anna, expectedText: stored.text))
        XCTAssertFalse(store.isClipAudioDownloaded(
            stored, expectedVoice: anna, expectedText: "Different pinned text."))
        XCTAssertEqual(store.validationCacheCountForTesting, 3)
    }

    // Narrator change and text edit invalidate memoised results;
    // delete semantics are unchanged (no resurrection via cache).
    func testClipValidationMemoInvalidation() throws {
        let dir = try makeTempDir("PerfClipMemoInvalidate")
        let (store, stored) = try makeDownloadedClip(in: dir)
        XCTAssertTrue(store.hasDownloadedClipAudioForExistence(stored))
        XCTAssertTrue(store.hasDownloadedClipAudioForExistence(stored))

        store.setPreferredVoice(clipID: stored.id, voice: alba)
        let changed = try XCTUnwrap(store.clip(withID: stored.id))
        XCTAssertFalse(store.isClipAudioDownloaded(changed),
                       "recorded narrator change must revalidate")
        XCTAssertTrue(store.hasSavedAudioFiles(for: changed),
                      "stale audio remains deletable")

        XCTAssertTrue(store.updateText(clipID: stored.id, text: "Edited clip text."))
        let edited = try XCTUnwrap(store.clip(withID: stored.id))
        XCTAssertFalse(store.hasDownloadedClipAudioForExistence(edited))
        XCTAssertNil(store.validatedClipAudioURL(for: edited))

        XCTAssertTrue(store.delete(edited))
        XCTAssertNil(store.clip(withID: stored.id))
        XCTAssertFalse(store.hasDownloadedClipAudioForExistence(edited),
                       "deleted clip must not validate from cache")
    }

    // A pronunciation write bumps the generation-settings epoch,
    // forcing revalidation (same result for an unrelated word).
    func testValidationMemoEpochInvalidation() throws {
        let dir = try makeTempDir("PerfEpoch")
        let (store, stored) = try makeDownloadedClip(in: dir)
        XCTAssertTrue(store.isClipAudioDownloaded(stored, expectedVoice: anna))
        let countBefore = store.validationCacheCountForTesting
        let epochBefore = store.validationEpoch

        let pronunciations = PronunciationStore(
            fileURL: dir.appendingPathComponent("pronunciations.json"))
        pronunciations.add(word: "zzqx", spoken: "zee zee cue ex")
        XCTAssertGreaterThan(store.validationEpoch, epochBefore)

        XCTAssertTrue(store.isClipAudioDownloaded(stored, expectedVoice: anna),
                      "unrelated pronunciation must not invalidate the download")
        XCTAssertGreaterThan(store.validationCacheCountForTesting, countBefore,
                             "epoch change must miss the old memo entry")
    }

    // Chapter validation memo: hit on repeat, miss + nil after an
    // external chapter-text edit or an audio resize.
    func testChapterValidationMemoAndInvalidation() throws {
        let dir = try makeTempDir("PerfChapterMemo")
        let store = LibraryStore(libraryRoot: dir)
        let (clip, _) = try store.addBook(
            title: "Memo Book", sourceKind: .epub,
            chapters: [
                ImportedChapter(title: "One", text: "Chapter one text for memoising."),
                ImportedChapter(title: "Two", text: "Chapter two text for memoising."),
            ],
            voice: alba)
        let text = try store.chapterText(clipID: clip.id, chapterIndex: 0)
        let saved = try store.saveChapterAudio(
            wavFileURL: try dummyAudio(in: dir), clipID: clip.id,
            chapterIndex: 0, voice: alba, expectedText: text)

        XCTAssertNotNil(store.savedChapterAudioURL(clipID: clip.id, chapterIndex: 0))
        let count = store.validationCacheCountForTesting
        XCTAssertNotNil(store.savedChapterAudioURL(clipID: clip.id, chapterIndex: 0))
        XCTAssertTrue(store.hasDownloadedChapterAudioForExistence(
            clipID: clip.id, chapterIndex: 0))
        XCTAssertEqual(store.validationCacheCountForTesting, count + 1,
                       "strict repeat hits; existence is a separate entry")
        XCTAssertNil(store.savedChapterAudioURL(
            clipID: clip.id, chapterIndex: 0, expectedVoice: anna),
            "wrong voice still fails through the memo")

        let textURL = AppDirectories.chapterTextURL(
            clipID: clip.id, index: 0, under: dir)
        try Data("Edited chapter text, different length.".utf8).write(to: textURL)
        XCTAssertNil(store.savedChapterAudioURL(clipID: clip.id, chapterIndex: 0),
                     "stale-text audio must not be served from cache")

        // Restore text, then resize the audio: signature change
        // must revalidate and fail, never serve the memoised URL.
        try Data(text.utf8).write(to: textURL)
        XCTAssertNotNil(store.savedChapterAudioURL(clipID: clip.id, chapterIndex: 0))
        let handle = try FileHandle(forWritingTo: saved)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data([0x00]))
        try handle.close()
        XCTAssertNil(store.savedChapterAudioURL(clipID: clip.id, chapterIndex: 0),
                     "size-changed audio must not validate from cache")
    }

    // Legacy adoption is never memoised under the pre-stamp
    // signature: existence does not stamp, strict stamps once,
    // and later strict calls validate against the sidecar.
    func testLegacyAdoptionNotMemoisedPreStamp() throws {
        let dir = try makeTempDir("PerfLegacyMemo")
        let store = LibraryStore(libraryRoot: dir)
        let (clip, _) = try store.addBook(
            title: "Legacy Book", sourceKind: .epub,
            chapters: [ImportedChapter(title: "One", text: "Legacy chapter text.")],
            voice: alba)
        let audioURL = AppDirectories.chapterAudioURL(
            clipID: clip.id, index: 0, ext: "m4a", under: dir)
        try FileManager.default.createDirectory(
            at: audioURL.deletingLastPathComponent(),
            withIntermediateDirectories: true)
        try Data(repeating: 0x11, count: 1_024).write(to: audioURL)
        let sidecar = AppDirectories.chapterAudioFingerprintURL(
            clipID: clip.id, index: 0, under: dir)

        XCTAssertTrue(store.hasDownloadedChapterAudioForExistence(
            clipID: clip.id, chapterIndex: 0))
        XCTAssertTrue(store.hasDownloadedChapterAudioForExistence(
            clipID: clip.id, chapterIndex: 0))
        XCTAssertFalse(FileManager.default.fileExists(atPath: sidecar.path),
                       "existence must not certify legacy audio")
        XCTAssertNotNil(store.savedChapterAudioURL(clipID: clip.id, chapterIndex: 0))
        XCTAssertTrue(FileManager.default.fileExists(atPath: sidecar.path),
                      "strict path adopts and stamps")
        XCTAssertNotNil(store.savedChapterAudioURL(clipID: clip.id, chapterIndex: 0))
        XCTAssertNil(store.savedChapterAudioURL(
            clipID: clip.id, chapterIndex: 0, expectedVoice: anna),
            "adopted audio must not validate for another voice")
    }

    // Clip-ID index returns exactly the first-match linear scan
    // result across inserts, renames, progress and deletion.
    func testClipIndexParity() throws {
        let dir = try makeTempDir("PerfIndex")
        let store = LibraryStore(libraryRoot: dir)
        var ids: [UUID] = []
        for index in 0..<12 {
            let added = try XCTUnwrap(store.addOrFindText(
                text: "Indexed clip number \(index).", voice: alba)?.clip)
            ids.append(added.id)
        }
        func assertParity() {
            for id in ids + [UUID()] {
                XCTAssertEqual(store.clip(withID: id),
                               store.clips.first(where: { $0.id == id }))
            }
            XCTAssertNil(store.clip(withID: nil))
        }
        assertParity()

        let target = try XCTUnwrap(store.clip(withID: ids[5]))
        store.rename(target, to: "Renamed indexed clip")
        XCTAssertEqual(store.clip(withID: ids[5])?.title, "Renamed indexed clip")
        assertParity()

        store.updatePosition(clipID: ids[5], position: 42)
        XCTAssertEqual(store.clip(withID: ids[5])?.lastPosition, 42)
        assertParity()

        let removed = try XCTUnwrap(store.clip(withID: ids[0]))
        XCTAssertTrue(store.delete(removed))
        XCTAssertNil(store.clip(withID: ids[0]))
        assertParity()
    }

    // Every clips mutation moves the revision views cache on;
    // structural mutations also move the structure revision.
    func testClipsRevisionBumps() throws {
        let dir = try makeTempDir("PerfRevision")
        let store = LibraryStore(libraryRoot: dir)
        let revision0 = store.clipsRevision
        let structure0 = store.clipsStructureRevision

        let added = try XCTUnwrap(store.addOrFindText(
            text: "Revision clip.", voice: alba)?.clip)
        XCTAssertGreaterThan(store.clipsRevision, revision0)
        XCTAssertGreaterThan(store.clipsStructureRevision, structure0)

        let revision1 = store.clipsRevision
        let structure1 = store.clipsStructureRevision
        store.rename(added, to: "Revision clip renamed")
        XCTAssertGreaterThan(store.clipsRevision, revision1)
        XCTAssertEqual(store.clipsStructureRevision, structure1,
                       "field edits are not structural")

        let revision2 = store.clipsRevision
        store.updatePosition(clipID: added.id, position: 10)
        XCTAssertGreaterThan(store.clipsRevision, revision2)
    }

    // Metadata search parity: title/source/author/voice/chapter
    // titles match case-insensitively; body text does not (that
    // is the explicit off-main body search).
    func testMetadataSearchParity() {
        let book = LibraryClip(
            id: UUID(), text: "Preview only", voiceName: "Alba",
            filename: "book.wav", createdAt: Date(),
            sourceTitle: "The Source Title", title: "Custom Title",
            chapters: [BookChapter(index: 0, title: "Chapter Alpha",
                                   characterCount: 10)],
            author: "Jane Author")
        XCTAssertTrue(LibraryView.matchesMetadataSearch(book, query: "custom"))
        XCTAssertTrue(LibraryView.matchesMetadataSearch(book, query: "SOURCE"))
        XCTAssertTrue(LibraryView.matchesMetadataSearch(book, query: "jane"))
        XCTAssertTrue(LibraryView.matchesMetadataSearch(book, query: "alba"))
        XCTAssertTrue(LibraryView.matchesMetadataSearch(book, query: "alpha"))
        XCTAssertFalse(LibraryView.matchesMetadataSearch(book, query: "preview"))
        XCTAssertFalse(LibraryView.matchesMetadataSearch(book, query: "absent"))
    }

    // Offline-ready formula parity (book = every relevant chapter
    // saved; clip = fingerprint-validated download flag).
    func testOfflineReadyParity() {
        XCTAssertTrue(LibraryView.isOfflineReady(
            isBook: false, isDownloaded: true,
            relevantChapters: 0, missingChapters: 0, savedChapters: 0))
        XCTAssertFalse(LibraryView.isOfflineReady(
            isBook: false, isDownloaded: false,
            relevantChapters: 0, missingChapters: 0, savedChapters: 0))
        XCTAssertTrue(LibraryView.isOfflineReady(
            isBook: true, isDownloaded: false,
            relevantChapters: 3, missingChapters: 0, savedChapters: 3))
        XCTAssertFalse(LibraryView.isOfflineReady(
            isBook: true, isDownloaded: true,
            relevantChapters: 3, missingChapters: 1, savedChapters: 2))
        XCTAssertFalse(LibraryView.isOfflineReady(
            isBook: true, isDownloaded: true,
            relevantChapters: 0, missingChapters: 0, savedChapters: 0))
    }
}
