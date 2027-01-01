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
        XCTAssertEqual(decoded.isCompleted, false)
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
        // Poll across 6x the debounce window (Area 6 P2-2): a single
        // fixed sleep could pass before a resurrected save landed.
        for _ in 0..<12 {
            try await Task.sleep(nanoseconds: 25_000_000)
            XCTAssertNil(store.load(), "cleared draft must not be resurrected by a queued save")
        }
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

final class SprintBReaderTests: XCTestCase {
    func testSearchMatchesCountOffsetsAndWrap() {
        let sentences = [
            "PocketVoice reads aloud.",
            "Offline pocketvoice, always pocketvoice.",
            "Nothing here.",
        ]
        let matches = ReaderSearch.matches(query: "pocketvoice", sentences: sentences)
        XCTAssertEqual(matches.count, 3)
        XCTAssertEqual(matches.map(\.sentenceIndex), [0, 1, 1])
        XCTAssertEqual(matches[0].startOffset, 0)
        XCTAssertEqual(matches[0].endOffset, 11)
        XCTAssertTrue(ReaderSearch.matches(query: "  ", sentences: sentences).isEmpty)
        XCTAssertTrue(ReaderSearch.matches(query: "absent", sentences: sentences).isEmpty)

        XCTAssertEqual(ReaderSearch.steppedIndex(current: nil, count: 3, forward: true), 0)
        XCTAssertEqual(ReaderSearch.steppedIndex(current: nil, count: 3, forward: false), 2)
        XCTAssertEqual(ReaderSearch.steppedIndex(current: 2, count: 3, forward: true), 0)
        XCTAssertEqual(ReaderSearch.steppedIndex(current: 0, count: 3, forward: false), 2)
        XCTAssertNil(ReaderSearch.steppedIndex(current: nil, count: 0, forward: true))
    }

    func testChapterDetectionMapsToSentences() {
        let text = """
        # Introduction
        Hello world. This is the start.

        Chapter 2: Deeper Dive
        We go deeper now. More detail follows.

        THE LONG ROAD HOME
        The final stretch begins.
        """
        let sentences = [
            "Introduction", "Hello world.", "This is the start.",
            "Chapter 2: Deeper Dive", "We go deeper now.", "More detail follows.",
            "THE LONG ROAD HOME", "The final stretch begins.",
        ]
        let chapters = ReaderContents.chapters(text: text, sentences: sentences)
        XCTAssertEqual(chapters.map(\.title),
                       ["Introduction", "Chapter 2: Deeper Dive", "THE LONG ROAD HOME"])
        XCTAssertEqual(chapters.map(\.sentenceIndex), [0, 3, 6])
        XCTAssertEqual(ReaderContents.nextChapterStart(after: 1, chapters: chapters), 3)
        XCTAssertEqual(ReaderContents.nextChapterStart(after: 3, chapters: chapters), 6)
        XCTAssertNil(ReaderContents.nextChapterStart(after: 7, chapters: chapters))

        // Body lines are not headings.
        XCTAssertNil(ReaderContents.headingTitle(in: "This is an ordinary sentence."))
        XCTAssertNil(ReaderContents.headingTitle(in: "She said chapter and verse about it."))
        XCTAssertEqual(ReaderContents.headingTitle(in: "## Methods"), "Methods")
        XCTAssertEqual(ReaderContents.headingTitle(in: "3. Arrival"), "3. Arrival")
        XCTAssertNil(ReaderContents.headingTitle(in: "3. This numbered sentence ends here."))
    }

    func testAppearancePersistenceAndClamping() {
        var appearance = ReaderAppearance()
        appearance.fontSize = 99
        appearance.lineSpacingFactor = 0.5
        appearance.fontDesign = .sans
        appearance.theme = .sepia
        appearance.highlightMode = .sentence
        appearance.dimPlayedSentences = false

        let restored = ReaderAppearance(rawValue: appearance.rawValue)
        XCTAssertEqual(restored?.fontSize, 30)
        XCTAssertEqual(restored?.lineSpacingFactor, 1.1)
        XCTAssertEqual(restored?.fontDesign, .sans)
        XCTAssertEqual(restored?.theme, .sepia)
        XCTAssertEqual(restored?.highlightMode, .sentence)
        XCTAssertEqual(restored?.dimPlayedSentences, false)
        XCTAssertNil(ReaderAppearance(rawValue: "not json"))
        XCTAssertEqual(ReaderAppearance().lineSpacing(forRenderedSize: 20), 7.6, accuracy: 0.001)
    }

    @MainActor
    func testBookmarkStoreTogglePersistAndDocumentID() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ReaderBookmarkTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("reader-bookmarks.json")

        let docA = ReaderBookmarkStore.documentID(title: "Doc", text: "One. Two. Three.")
        let docB = ReaderBookmarkStore.documentID(title: "Doc", text: "One. Two. Changed.")
        XCTAssertNotEqual(docA, docB)
        XCTAssertEqual(docA, ReaderBookmarkStore.documentID(title: "Doc", text: "One. Two. Three."))

        let store = ReaderBookmarkStore(fileURL: file)
        XCTAssertTrue(store.toggle(documentID: docA, sentenceIndex: 2, snippet: "Three."))
        XCTAssertTrue(store.toggle(documentID: docA, sentenceIndex: 0, snippet: "One."))
        XCTAssertEqual(store.bookmarks(for: docA).map(\.sentenceIndex), [0, 2])
        XCTAssertTrue(store.isBookmarked(documentID: docA, sentenceIndex: 2))
        XCTAssertFalse(store.toggle(documentID: docA, sentenceIndex: 2, snippet: "Three."))

        // A fresh store over the same file sees the persisted bookmark.
        let reloaded = ReaderBookmarkStore(fileURL: file)
        XCTAssertEqual(reloaded.bookmarks(for: docA).map(\.sentenceIndex), [0])
        XCTAssertEqual(reloaded.bookmarks(for: docA).first?.snippet, "One.")
        XCTAssertTrue(reloaded.bookmarks(for: docB).isEmpty)
    }

    func testPronunciationInvalidationIsSelectiveAndUnplayedOnly() {
        let sentences = [
            "Siobhan arrived early.",      // played (index 0)
            "The reader is here now.",     // current (index 1)
            "Siobhan smiled at the crowd.",// unplayed, contains word
            "Siobhans are many.",          // unplayed, different word
            "Then SIOBHAN left.",          // unplayed, case-insensitive
        ]
        let affected = ReaderPronunciation.unplayedIndices(
            containingAnyOf: ["Siobhan"], sentences: sentences, currentIndex: 1)
        XCTAssertEqual(affected, [2, 4])
        XCTAssertTrue(ReaderPronunciation.unplayedIndices(
            containingAnyOf: [], sentences: sentences, currentIndex: 1).isEmpty)
        XCTAssertTrue(ReaderPronunciation.sentence("A well-known name.", containsWord: "well-known"))
        XCTAssertFalse(ReaderPronunciation.sentence("Namesake.", containsWord: "name"))
    }

    func testSleepFadeVolume() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        XCTAssertEqual(ReaderSleepFade.volume(endsAt: nil, now: now), 1)
        XCTAssertEqual(
            ReaderSleepFade.volume(endsAt: now.addingTimeInterval(600), now: now), 1)
        XCTAssertEqual(
            ReaderSleepFade.volume(endsAt: now.addingTimeInterval(30), now: now), 1)
        XCTAssertEqual(
            ReaderSleepFade.volume(endsAt: now.addingTimeInterval(15), now: now),
            0.5, accuracy: 0.001)
        XCTAssertEqual(ReaderSleepFade.volume(endsAt: now, now: now), 0)
        XCTAssertEqual(
            ReaderSleepFade.volume(endsAt: now.addingTimeInterval(-5), now: now), 0)
    }

    func testLibraryClipCompletedRoundTrips() throws {
        let clip = LibraryClip(
            id: UUID(),
            text: "Short finished clip.",
            voiceName: "Alba",
            voicePresetID: "alba",
            filename: "done.wav",
            createdAt: Date(timeIntervalSince1970: 1_700_000_000),
            durationSeconds: 3.0,
            lastPosition: 0,
            isCompleted: true
        )
        let data = try JSONEncoder().encode(clip)
        let decoded = try JSONDecoder().decode(LibraryClip.self, from: data)
        XCTAssertTrue(decoded.isCompleted)
    }

    func testSentenceTimingHandlesDuplicateParagraphTimingsWithoutCrashing() {
        let text = "First paragraph.\n\nSecond paragraph."
        let timings = [
            ParagraphTiming(paragraphIndex: 0, startFraction: 0.0, endFraction: 0.3),
            ParagraphTiming(paragraphIndex: 0, startFraction: 0.0, endFraction: 0.6),
            ParagraphTiming(paragraphIndex: 1, startFraction: 0.6, endFraction: 1.0),
        ]
        let spans = SentenceTiming.spans(for: text, paragraphTimings: timings)
        XCTAssertEqual(spans.count, 2)
        XCTAssertEqual(spans[0].end, 0.6, accuracy: 0.0001)
        XCTAssertEqual(spans[1].start, 0.6, accuracy: 0.0001)
    }

    @MainActor
    func testTranscriptHighlightGroupParagraphsPreservesOrder() {
        let spans = [
            SentenceSpan(id: 0, text: "A.", start: 0.0, end: 0.25, paragraphIndex: 0),
            SentenceSpan(id: 1, text: "B.", start: 0.25, end: 0.5, paragraphIndex: 0),
            SentenceSpan(id: 2, text: "C.", start: 0.5, end: 0.75, paragraphIndex: 1),
            SentenceSpan(id: 3, text: "D.", start: 0.75, end: 1.0, paragraphIndex: 2),
        ]
        let grouped = TranscriptHighlightView.groupParagraphs(spans)
        XCTAssertEqual(grouped.count, 3)
        XCTAssertEqual(grouped[0].map(\.id), [0, 1])
        XCTAssertEqual(grouped[1].map(\.id), [2])
        XCTAssertEqual(grouped[2].map(\.id), [3])
    }

    func testReaderContentsRejectsBareKeywordsAndHandlesRepeatedTitles() {
        XCTAssertNil(ReaderContents.headingTitle(in: "Chapter"))
        XCTAssertNil(ReaderContents.headingTitle(in: "Book"))
        XCTAssertNil(ReaderContents.headingTitle(in: "Book one of the great novels is a long sentence about reading."))
        XCTAssertEqual(ReaderContents.headingTitle(in: "Chapter 2: Arrival"), "Chapter 2: Arrival")

        let text = """
        # Interlude
        First pause.

        # Interlude
        Second pause.
        """
        let sentences = ["Interlude", "First pause.", "Interlude", "Second pause."]
        let chapters = ReaderContents.chapters(text: text, sentences: sentences)
        XCTAssertEqual(chapters.count, 2)
        XCTAssertEqual(chapters.map(\.sentenceIndex), [0, 2])
    }

    @MainActor
    func testBookmarkStoreRecoverFromCorruptFile() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("BookmarkRecover-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("reader-bookmarks.json")
        try Data("{not valid json".utf8).write(to: file)

        let store = ReaderBookmarkStore(fileURL: file)
        XCTAssertTrue(store.hasLoadError)
        store.recoverFromCorruptFile()
        XCTAssertFalse(store.hasLoadError)
        XCTAssertNil(store.errorMessage)
        XCTAssertTrue(store.toggle(documentID: "doc", sentenceIndex: 1, snippet: "Saved."))
        let reloaded = ReaderBookmarkStore(fileURL: file)
        XCTAssertFalse(reloaded.hasLoadError)
        XCTAssertEqual(reloaded.bookmarks(for: "doc").count, 1)
    }

    @MainActor
    func testPhraseStoreClampsLength() {
        let store = PhraseStore()
        let before = store.phrases
        let longText = String(repeating: "a", count: PhraseStore.maxCharacters + 50)
        let longCat = String(repeating: "c", count: PhraseStore.maxCategoryCharacters + 20)
        store.add(text: longText, category: longCat)
        if let added = store.phrases.last {
            XCTAssertEqual(added.text.count, PhraseStore.maxCharacters)
            XCTAssertEqual(added.category.count, PhraseStore.maxCategoryCharacters)
            store.delete(added)
        } else {
            XCTFail("Expected phrase to be added")
        }
        XCTAssertEqual(store.phrases.count, before.count)
    }

    @MainActor
    func testAppStateRecordListeningSecondsUpdatesReactiveStats() {
        let defaults = UserDefaults.standard
        let oldDays = defaults.object(forKey: "listeningDays")
        let oldSeconds = defaults.object(forKey: "listeningSecondsByDay")
        defer {
            if let oldDays { defaults.set(oldDays, forKey: "listeningDays") } else { defaults.removeObject(forKey: "listeningDays") }
            if let oldSeconds { defaults.set(oldSeconds, forKey: "listeningSecondsByDay") } else { defaults.removeObject(forKey: "listeningSecondsByDay") }
        }
        defaults.removeObject(forKey: "listeningDays")
        defaults.removeObject(forKey: "listeningSecondsByDay")

        let state = AppState()
        let day = Date(timeIntervalSince1970: 1_766_000_000)
        let key = AppState.dayKey(for: day)
        XCTAssertEqual(state.totalListeningMinutes, 0, accuracy: 0.001)
        XCTAssertFalse(state.listeningDays.contains(key))

        state.recordListeningSeconds(600, on: day)
        state.recordListeningSeconds(-5, on: day)
        state.recordListeningSeconds(.nan, on: day)
        state.recordListeningSeconds(.infinity, on: day)

        XCTAssertTrue(state.listeningDays.contains(key))
        XCTAssertEqual(state.listeningMinutes(onDayKey: key), 10.0, accuracy: 0.001)
        XCTAssertEqual(state.totalListeningMinutes, 10.0, accuracy: 0.001)

        // Upper clamp (4 hours = 14,400 seconds = 240 min).
        state.recordListeningSeconds(50_000, on: day)
        XCTAssertEqual(state.listeningMinutes(onDayKey: key), 250.0, accuracy: 0.001)
    }

    func testLibraryClipCollectionIDCodableAndLegacyDecode() throws {
        let colID = UUID()
        let clip = LibraryClip(
            id: UUID(),
            text: "Test article",
            voiceName: "Alba",
            filename: "a.wav",
            createdAt: Date(timeIntervalSince1970: 1_700_000_000),
            collectionID: colID
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = try decoder.decode(LibraryClip.self, from: encoder.encode(clip))
        XCTAssertEqual(decoded.collectionID, colID)

        // Legacy JSON missing collectionID should decode cleanly with nil.
        let legacyJSON = """
        {"id":"\(UUID().uuidString)","text":"Old","voiceName":"Alba","filename":"b.wav","createdAt":"2026-01-01T00:00:00Z"}
        """
        let legacy = try decoder.decode(LibraryClip.self, from: Data(legacyJSON.utf8))
        XCTAssertNil(legacy.collectionID)
    }

    @MainActor
    func testLibraryStoreDomainNormalizationAndMatching() {
        XCTAssertEqual(LibraryStore.normalizeDomain("https://www.Substack.com/p/hello"), "substack.com")
        XCTAssertEqual(LibraryStore.normalizeDomain("www.NYTimes.com/2026/news"), "nytimes.com")

        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("library-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = LibraryStore(libraryRoot: root)
        let created = store.saveCollection(name: "Essays Test", icon: "newspaper.fill", rawDomains: "www.paulgraham.com, substack.com")
        defer { if let created { store.deleteCollection(created) } }
        XCTAssertEqual(store.matchingCollectionID(forSourceURL: "https://newsletter.substack.com/p/1"), created?.id)
        XCTAssertEqual(store.matchingCollectionID(forSourceURL: "https://paulgraham.com/read.html"), created?.id)
        XCTAssertNil(store.matchingCollectionID(forSourceURL: "https://example.org/other"))
    }

    @MainActor
    func testVoiceStorePerVoicePronunciationsWordBoundary() {
        let voicesDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("voices-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: voicesDir) }
        let store = VoiceStore(voicesDirectory: voicesDir)
        let voice = PresetVoices.defaultVoice
        let key = VoiceStore.favouriteKey(for: voice)
        let original = store.tuning(for: voice)
        defer { store.setTuning(original, for: voice) }

        var tuned = original
        tuned.pronunciations = [PronunciationEntry(word: "Kyutai", spoken: "Q-tie")]
        store.setTuning(tuned, for: voice)

        XCTAssertEqual(
            store.applyVoicePronunciations(to: "Kyutai builds models; kyutai-like is fine.", voiceKey: key),
            "Q-tie builds models; Q-tie-like is fine."
        )
        XCTAssertEqual(
            store.applyVoicePronunciations(to: "MyKyutai stays untouched.", voiceKey: key),
            "MyKyutai stays untouched."
        )
    }

    func testSleepFadeSpeedMultiplierAndEffectiveRate() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        XCTAssertEqual(ReaderSleepFade.speedMultiplier(endsAt: nil, now: now), 1.0, accuracy: 0.001)
        XCTAssertEqual(
            ReaderSleepFade.speedMultiplier(endsAt: now.addingTimeInterval(120), now: now),
            1.0, accuracy: 0.001
        )
        XCTAssertEqual(
            ReaderSleepFade.speedMultiplier(endsAt: now.addingTimeInterval(60), now: now),
            1.0, accuracy: 0.001
        )
        XCTAssertEqual(
            ReaderSleepFade.speedMultiplier(endsAt: now.addingTimeInterval(30), now: now),
            0.925, accuracy: 0.001
        )
        XCTAssertEqual(
            ReaderSleepFade.speedMultiplier(endsAt: now, now: now),
            0.85, accuracy: 0.001
        )
        XCTAssertEqual(
            ReaderSleepFade.speedMultiplier(endsAt: now, now: now, enabled: false),
            1.0, accuracy: 0.001
        )
        // Floors ramped rate at 0.75x without speeding up slower rates.
        XCTAssertEqual(
            ReaderSleepFade.effectiveRate(baseRate: 1.0, endsAt: now, now: now),
            0.85, accuracy: 0.001
        )
        XCTAssertEqual(
            ReaderSleepFade.effectiveRate(baseRate: 0.8, endsAt: now, now: now),
            0.75, accuracy: 0.001
        )
        XCTAssertEqual(
            ReaderSleepFade.effectiveRate(baseRate: 0.6, endsAt: now, now: now),
            0.6, accuracy: 0.001
        )
    }

    func testReaderProsodySettingsPresetsAndPauseFrames() {
        XCTAssertEqual(ReaderProsodySettings.natural.paragraphPauseFrames, 4)
        XCTAssertEqual(ReaderProsodySettings.tight.paragraphPauseFrames, 3)
        XCTAssertEqual(ReaderProsodySettings.relaxed.paragraphPauseFrames, 8)
        XCTAssertEqual(ReaderProsodySettings.natural.preset, .natural)
        XCTAssertEqual(ReaderProsodySettings.tight.preset, .tight)
        XCTAssertEqual(ReaderProsodySettings.relaxed.preset, .relaxed)

        let custom = ReaderProsodySettings(
            sentenceGapSeconds: 0.25,
            paragraphGapSeconds: 0.48,
            chapterGapSeconds: 1.25
        )
        XCTAssertEqual(custom.preset, .custom)
        XCTAssertEqual(custom.paragraphPauseFrames, 6)

        let clamped = ReaderProsodySettings(
            sentenceGapSeconds: 5.0,
            paragraphGapSeconds: 0.01,
            chapterGapSeconds: 9.0
        )
        XCTAssertEqual(clamped.sentenceGapSeconds, 0.8, accuracy: 0.001)
        XCTAssertEqual(clamped.paragraphGapSeconds, 0.15, accuracy: 0.001)
        XCTAssertEqual(clamped.chapterGapSeconds, 2.5, accuracy: 0.001)
    }

    func testLibraryCollectionLegacyDecodeAndVoicePrecedence() throws {
        let legacyJSON = """
        {"id":"11111111-1111-1111-1111-111111111111","name":"News","icon":"newspaper.fill","autoAddDomains":["example.com"],"createdAt":"2026-01-01T00:00:00Z"}
        """
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = try decoder.decode(LibraryCollection.self, from: Data(legacyJSON.utf8))
        XCTAssertEqual(decoded.name, "News")
        XCTAssertNil(decoded.preferredVoicePresetID)
        XCTAssertNil(decoded.preferredVoiceID)
        XCTAssertNil(decoded.preferredRate)

        let presets = PresetVoices.all
        guard presets.count >= 2 else {
            XCTFail("Expected at least 2 preset voices")
            return
        }
        let voiceA = presets[0]
        let voiceB = presets[1]
        let collection = LibraryCollection(
            name: "Essays",
            preferredVoicePresetID: voiceB.presetID,
            preferredVoiceName: voiceB.name,
            preferredRate: 1.5
        )

        // Imported clip without explicit override inherits collection defaults.
        let inherited = LibraryClip(
            id: UUID(),
            text: "Essay text",
            voiceName: voiceA.name,
            voicePresetID: voiceA.presetID,
            filename: "essay.wav",
            createdAt: Date(),
            isDownloaded: false,
            collectionID: collection.id,
            hasCustomVoice: false
        )
        XCTAssertEqual(
            LibraryVoiceResolver.resolveVoice(
                for: inherited,
                collection: collection,
                presetVoices: presets,
                clonedVoices: []
            ).voice.presetID,
            voiceB.presetID
        )
        XCTAssertEqual(
            LibraryVoiceResolver.resolveRate(for: inherited, collection: collection),
            1.5, accuracy: 0.001
        )

        // Explicit clip override wins over collection default.
        let overridden = LibraryClip(
            id: UUID(),
            text: "Essay text",
            voiceName: voiceA.name,
            voicePresetID: voiceA.presetID,
            filename: "essay2.wav",
            createdAt: Date(),
            isDownloaded: false,
            preferredRate: 1.25,
            collectionID: collection.id,
            hasCustomVoice: true
        )
        XCTAssertEqual(
            LibraryVoiceResolver.resolveVoice(
                for: overridden,
                collection: collection,
                presetVoices: presets,
                clonedVoices: []
            ).voice.presetID,
            voiceA.presetID
        )
        XCTAssertEqual(
            LibraryVoiceResolver.resolveRate(for: overridden, collection: collection),
            1.25, accuracy: 0.001
        )
    }

    func testUpdatedVoiceToneDescriptions() {
        XCTAssertEqual(PresetVoices.tone(for: .preset(id: "alba", name: "Alba")), "Lower-pitched · Brisk")
        XCTAssertEqual(PresetVoices.tone(for: .preset(id: "anna", name: "Anna")), "Warm · Measured")
        XCTAssertEqual(PresetVoices.tone(for: .preset(id: "charles", name: "Charles")), "Very deep · Brisk")
        XCTAssertEqual(PresetVoices.tone(for: .preset(id: "jane", name: "Jane")), "Bright · Lively")
        XCTAssertEqual(PresetVoices.tone(for: .preset(id: "marius", name: "Marius")), "Baritone · Energetic")
        XCTAssertEqual(PresetVoices.tone(for: .preset(id: "paul", name: "Paul")), "Warm baritone · Steady")
    }

    func testSpeechLanguageMetadataAndClipLanguageCompat() throws {
        XCTAssertEqual(SpeechLanguage.allCases.count, 6)
        XCTAssertEqual(Set(SpeechLanguage.allCases.map(\.rawValue)).count, 6)
        XCTAssertTrue(SpeechLanguage.french.is24Layer)
        XCTAssertEqual(SpeechLanguage.french.approximateMB, 1963)
        XCTAssertEqual(SpeechLanguage.french.sizeLabel, "~1.96 GB")
        XCTAssertEqual(SpeechLanguage.spanish.approximateMB, 558)
        XCTAssertEqual(SpeechLanguage.spanish.sizeLabel, "~558 MB")
        XCTAssertFalse(SpeechLanguage.german.is24Layer)

        let legacyJSON = """
        {"id":"22222222-2222-2222-2222-222222222222","text":"Hello","voiceName":"Alba","filename":"a.wav","createdAt":"2026-01-01T00:00:00Z"}
        """
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let legacy = try decoder.decode(LibraryClip.self, from: Data(legacyJSON.utf8))
        XCTAssertNil(legacy.preferredLanguageRaw)

        let clip = LibraryClip(
            id: UUID(),
            text: "Hola mundo",
            voiceName: "Alba",
            filename: "es.wav",
            createdAt: Date(),
            preferredLanguageRaw: SpeechLanguage.spanish.rawValue
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let roundTripped = try decoder.decode(LibraryClip.self, from: encoder.encode(clip))
        XCTAssertEqual(roundTripped.preferredLanguageRaw, "es")
    }

    func testGenerationThermalPolicyCooldownPauseAndWatchdog() {
        XCTAssertEqual(GenerationThermalPolicy.cooldownSeconds(for: .nominal, lowPowerMode: false), 0.0, accuracy: 0.001)
        XCTAssertEqual(GenerationThermalPolicy.cooldownSeconds(for: .nominal, lowPowerMode: true), 0.15, accuracy: 0.001)
        XCTAssertEqual(GenerationThermalPolicy.cooldownSeconds(for: .fair, lowPowerMode: false), 0.25, accuracy: 0.001)
        XCTAssertEqual(GenerationThermalPolicy.cooldownSeconds(for: .fair, lowPowerMode: true), 0.5, accuracy: 0.001)
        XCTAssertEqual(GenerationThermalPolicy.cooldownSeconds(for: .serious, lowPowerMode: false), 2.0, accuracy: 0.001)
        XCTAssertEqual(GenerationThermalPolicy.cooldownSeconds(for: .serious, lowPowerMode: true), 3.0, accuracy: 0.001)
        XCTAssertFalse(GenerationThermalPolicy.shouldPause(for: .nominal))
        XCTAssertFalse(GenerationThermalPolicy.shouldPause(for: .fair))
        XCTAssertFalse(GenerationThermalPolicy.shouldPause(for: .serious))
        XCTAssertTrue(GenerationThermalPolicy.shouldPause(for: .critical))

        XCTAssertEqual(GenerationThermalPolicy.watchdogTimeoutSeconds(estimatedAudioSeconds: 1.0), 45.0, accuracy: 0.001)
        XCTAssertEqual(GenerationThermalPolicy.watchdogTimeoutSeconds(estimatedAudioSeconds: 10.0), 80.0, accuracy: 0.001)
        XCTAssertEqual(GenerationThermalPolicy.watchdogTimeoutSeconds(estimatedAudioSeconds: 60.0), 180.0, accuracy: 0.001)
        XCTAssertEqual(GenerationThermalPolicy.watchdogTimeoutSeconds(estimatedAudioSeconds: .nan), 45.0, accuracy: 0.001)
    }

    @MainActor
    func testGenerationGuardKeepAwakeRefCount() {
        let suiteName = "GenerationGuardTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let guardObj = GenerationGuard()
        var states: [Bool] = []
        guardObj.applyIdleTimerDisabled = { states.append($0) }

        guardObj.acquireKeepAwake(reason: "batch", defaults: defaults)
        guardObj.acquireKeepAwake(reason: "batch", defaults: defaults)
        XCTAssertEqual(guardObj.activeReasonCount, 2)
        XCTAssertTrue(guardObj.isKeepAwakeActive)

        guardObj.acquireKeepAwake(reason: "chapter", defaults: defaults)
        XCTAssertEqual(guardObj.activeReasonCount, 3)

        guardObj.releaseKeepAwake(reason: "batch")
        XCTAssertTrue(guardObj.isKeepAwakeActive)

        guardObj.releaseKeepAwake(reason: "chapter")
        XCTAssertTrue(guardObj.isKeepAwakeActive)
        guardObj.releaseKeepAwake(reason: "batch")
        XCTAssertFalse(guardObj.isKeepAwakeActive)
        XCTAssertEqual(states, [true, false])

        guardObj.acquireKeepAwake(reason: "temp", defaults: defaults)
        guardObj.releaseAllKeepAwake()
        XCTAssertFalse(guardObj.isKeepAwakeActive)
        XCTAssertEqual(guardObj.activeReasonCount, 0)
    }

    @MainActor
    func testOfflineQueuePersistenceDedupeRecoveryAndRetryCeiling() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("QueueTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let queueURL = dir.appendingPathComponent("generation-queue.json")
        let clipID = UUID()
        let voice = PresetVoices.defaultVoice

        let q1 = OfflineGenerationQueue(queueURL: queueURL)
        XCTAssertTrue(q1.enqueue(clipID: clipID, chapterIndex: 0, title: "Ch 1", voice: voice, languageRaw: "en"))
        XCTAssertFalse(q1.enqueue(clipID: clipID, chapterIndex: 0, title: "Ch 1 dup", voice: voice, languageRaw: "en"))
        XCTAssertEqual(q1.pendingCount, 1)

        let jobID = try XCTUnwrap(q1.nextPendingJob()?.id)
        q1.markRunning(jobID)
        XCTAssertEqual(q1.runningJob?.id, jobID)
        XCTAssertEqual(q1.runningJob?.attempts, 1)

        // Reload simulates unexpected termination: .running recovers to .pending without burning an attempt.
        let q2 = OfflineGenerationQueue(queueURL: queueURL)
        XCTAssertNil(q2.runningJob)
        XCTAssertEqual(q2.pendingCount, 1)
        XCTAssertEqual(q2.jobs.first?.attempts, 0)

        // Retry ceiling transitions to .failed after maxAttempts.
        for attempt in 1...GenerationQueuePolicy.maxAttempts {
            let next = try XCTUnwrap(q2.nextPendingJob())
            q2.markRunning(next.id)
            q2.markFailedOrRetry(next.id, error: "err \(attempt)", retryable: true)
        }
        XCTAssertEqual(q2.pendingCount, 0)
        XCTAssertEqual(q2.failedCount, 1)
        XCTAssertEqual(q2.jobs.first?.status, .failed)
        XCTAssertEqual(q2.jobs.first?.lastError, "err \(GenerationQueuePolicy.maxAttempts)")

        q2.clearFailed()
        XCTAssertTrue(q2.jobs.isEmpty)
    }

    func testBackgroundTaskSchedulingGate() {
        XCTAssertFalse(GenerationQueuePolicy.shouldScheduleBackgroundTask(pendingCount: 0, isModelCached: true))
        XCTAssertFalse(GenerationQueuePolicy.shouldScheduleBackgroundTask(pendingCount: 2, isModelCached: false))
        XCTAssertTrue(GenerationQueuePolicy.shouldScheduleBackgroundTask(pendingCount: 2, isModelCached: true))
    }

    @MainActor
    func testResilientJSONStoreRecoversCorruptPrimaryFromBackup() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ResilientStoreTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let url = dir.appendingPathComponent("clips.json")
        let clip = LibraryClip(
            id: UUID(),
            text: "Hello backup",
            voiceName: "Alba",
            voicePresetID: "alba",
            filename: "sample.m4a",
            createdAt: Date(timeIntervalSince1970: 1_700_000_000),
            isDownloaded: false
        )
        // First save writes primary; second save creates rolling .bak from first valid primary.
        try ResilientJSONStore.save([clip], to: url)
        try ResilientJSONStore.save([clip], to: url)
        XCTAssertTrue(FileManager.default.fileExists(atPath: ResilientJSONStore.backupURL(for: url).path))

        // Corrupt primary JSON.
        try Data("{corrupt-json".utf8).write(to: url, options: .atomic)

        let store = LibraryStore(libraryRoot: dir)
        XCTAssertEqual(store.clips.count, 1)
        XCTAssertEqual(store.clips.first?.text, "Hello backup")
        XCTAssertNotNil(store.recoveryNotice)
        let files = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        XCTAssertTrue(files.contains(where: { $0.contains(".corrupt-") }))
    }

    @MainActor
    func testVoiceStoreRecoversCorruptPrimaryFromBackup() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("VoiceRecoveryTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let url = dir.appendingPathComponent("voices.json")
        let voice = VoiceProfile(
            id: UUID(),
            name: "Clone Test",
            kind: .cloned,
            referenceFilename: "clone.wav",
            voiceDataFilename: "clone.bin",
            createdAt: Date(timeIntervalSince1970: 1_700_000_000)
        )
        try ResilientJSONStore.save([voice], to: url, prettyPrinted: true)
        try ResilientJSONStore.save([voice], to: url, prettyPrinted: true)
        try Data("not valid json".utf8).write(to: url, options: .atomic)

        let store = VoiceStore(voicesDirectory: dir)
        XCTAssertEqual(store.clonedVoices.count, 1)
        XCTAssertEqual(store.clonedVoices.first?.name, "Clone Test")
        XCTAssertNotNil(store.recoveryNotice)
    }

    @MainActor
    func testExternalClipTextMigrationHydrationAndCleanup() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ExternalTextTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let longText = String(repeating: "Long article sentence for sidecar storage. ", count: 80) // > 2000 chars
        XCTAssertGreaterThan(longText.count, LibraryStore.externalTextThreshold)
        let clipID = UUID()
        let legacyJSON = """
        [{
          "id": "\(clipID.uuidString)",
          "text": "\(longText)",
          "voiceName": "Alba",
          "voicePresetID": "alba",
          "filename": "\(clipID.uuidString).m4a",
          "createdAt": "2025-01-01T00:00:00Z",
          "isDownloaded": false
        }]
        """
        let clipsURL = dir.appendingPathComponent("clips.json")
        try Data(legacyJSON.utf8).write(to: clipsURL, options: .atomic)

        // Legacy decode migrates long text to sidecar and omits inline text in clips.json.
        let store1 = LibraryStore(libraryRoot: dir)
        XCTAssertEqual(store1.clips.count, 1)
        XCTAssertEqual(store1.clips[0].text, longText)
        let sidecar = AppDirectories.clipTextURL(for: clipID, under: dir)
        XCTAssertTrue(FileManager.default.fileExists(atPath: sidecar.path))
        XCTAssertEqual(try String(contentsOf: sidecar, encoding: .utf8), longText)

        let rawOnDisk = try Data(contentsOf: clipsURL)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let persistedDTOs = try decoder.decode([LibraryClip].self, from: rawOnDisk)
        XCTAssertTrue(persistedDTOs[0].hasExternalText)
        XCTAssertEqual(persistedDTOs[0].text, "")

        // Reload hydrates full text transparently.
        let store2 = LibraryStore(libraryRoot: dir)
        XCTAssertEqual(store2.clips.first?.text, longText)

        // Delete removes sidecar cleanly.
        let clipToDelete = try XCTUnwrap(store2.clips.first)
        store2.delete(clipToDelete)
        XCTAssertFalse(FileManager.default.fileExists(atPath: sidecar.path))
    }

    func testEstimatedRequiredBytesBounds() {
        XCTAssertEqual(GenerationStorage.estimatedRequiredBytes(characterCount: -100), 50_000_000)
        XCTAssertEqual(GenerationStorage.estimatedRequiredBytes(characterCount: 0), 50_000_000)
        XCTAssertEqual(GenerationStorage.estimatedRequiredBytes(characterCount: 10_000), 170_000_000)
        XCTAssertEqual(
            GenerationStorage.estimatedRequiredBytes(characterCount: 1_000_000_000),
            50_000_000 + 50_000_000 * 12_000
        )
    }

    func testNetworkSecurityBlocksBypassHostsAndAllowsPublic() {
        XCTAssertTrue(NetworkSecurity.isBlockedHost("localhost."))
        XCTAssertTrue(NetworkSecurity.isBlockedHost("[::1%lo0]"))
        XCTAssertTrue(NetworkSecurity.isBlockedHost("100.64.0.1"))
        XCTAssertTrue(NetworkSecurity.isBlockedHost("192.168.1.1"))
        XCTAssertTrue(NetworkSecurity.isBlockedHost("127.0.0.1"))
        XCTAssertTrue(NetworkSecurity.isBlockedHost("foo.internal."))
        XCTAssertFalse(NetworkSecurity.isBlockedHost("example.com"))
        XCTAssertEqual(
            FeedImporter.isBlockedHost("100.64.0.1"),
            NetworkSecurity.isBlockedHost("100.64.0.1")
        )
        XCTAssertEqual(
            ArticleExtractor.isBlockedHost("[::1%lo0]"),
            NetworkSecurity.isBlockedHost("[::1%lo0]")
        )
    }

    func testSaveChunkPreservesPassedTextHashWhenManifestMissing() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("CheckpointHashTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = GenerationCheckpointStore(root: dir)
        let identity = "clip-hash-test"
        let expectedHash = GenerationStorage.textHash("Hello world")

        _ = try store.saveChunk(
            identity: identity,
            index: 0,
            samples: [Float](repeating: 0.1, count: 120),
            peak: 0.1,
            voiceKey: "alba",
            textHash: expectedHash,
            chunkTotal: 3
        )

        let manifest = try XCTUnwrap(
            store.loadValidManifest(identity: identity, textHash: expectedHash, chunkTotal: 3)
        )
        XCTAssertEqual(manifest.textHash, expectedHash)
        XCTAssertEqual(manifest.chunkTotal, 3)
        XCTAssertEqual(manifest.chunks.count, 1)
    }

    @MainActor
    func testLibraryStoreCountsBookChapterAudioBytes() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("BookAudioBytesTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let store = LibraryStore(libraryRoot: dir)
        let added = try store.addBook(
            title: "Test Book",
            sourceKind: .epub,
            chapters: [ImportedChapter(title: "Ch 1", text: "Chapter one text.")],
            voice: PresetVoices.defaultVoice
        )
        let clipID = added.clip.id
        let wavURL = dir.appendingPathComponent("src.wav")
        let wavData = VoiceAudioProcessor.encodeWAV(samples: [Float](repeating: 0.1, count: 2_400), sampleRate: 24_000)
        try wavData.write(to: wavURL)

        let saved = try store.saveChapterAudio(wavFileURL: wavURL, clipID: clipID, chapterIndex: 0)
        let expectedSize = Int64(wavData.count)
        XCTAssertTrue(FileManager.default.fileExists(atPath: saved.path))
        XCTAssertEqual(store.fileSize(of: added.clip), expectedSize)
        XCTAssertEqual(store.downloadedBytes, expectedSize)

        let reloaded = LibraryStore(libraryRoot: dir)
        let reloadedBook = try XCTUnwrap(reloaded.clips.first(where: { $0.id == clipID }))
        XCTAssertEqual(reloaded.fileSize(of: reloadedBook), expectedSize)
        XCTAssertEqual(reloaded.downloadedBytes, expectedSize)

        reloaded.delete(reloadedBook)
        XCTAssertEqual(reloaded.downloadedBytes, 0)
    }

    @MainActor
    func testOfflineQueueRetryRotationAndBackoff() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("QueueRotateTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let queue = OfflineGenerationQueue(queueURL: dir.appendingPathComponent("generation-queue.json"))
        let clipID = UUID()
        let voice = PresetVoices.defaultVoice

        XCTAssertTrue(queue.enqueue(clipID: clipID, chapterIndex: 0, title: "Ch 1", voice: voice))
        XCTAssertTrue(queue.enqueue(clipID: clipID, chapterIndex: 1, title: "Ch 2", voice: voice))

        let first = try XCTUnwrap(queue.nextPendingJob(respectBackoff: true))
        XCTAssertEqual(first.chapterIndex, 0)
        queue.markRunning(first.id)
        queue.markFailedOrRetry(first.id, error: "transient", retryable: true, backoffSeconds: 60)

        let second = try XCTUnwrap(queue.nextPendingJob(respectBackoff: true))
        XCTAssertEqual(second.chapterIndex, 1, "Healthy chapter should run before rotated failing chapter")
        XCTAssertEqual(queue.jobs.last?.id, first.id)
        XCTAssertNotNil(queue.jobs.last?.nextAttemptAt)
    }

    @MainActor
    func testVoiceStoreTuningsRecoverFromBackup() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("TuningsRecoverTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let url = dir.appendingPathComponent("voice_tunings.json")
        let initial: [String: VoiceStudioTuning] = [
            "alba": VoiceStudioTuning(pace: 1.25, stylePresetRaw: "warm", pronunciations: [])
        ]
        try ResilientJSONStore.save(initial, to: url, prettyPrinted: true)
        try ResilientJSONStore.save(initial, to: url, prettyPrinted: true)
        try Data("{corrupt".utf8).write(to: url, options: .atomic)

        let store = VoiceStore(voicesDirectory: dir)
        XCTAssertEqual(store.tunings["alba"]?.pace, 1.25)
        XCTAssertNotNil(store.recoveryNotice)
    }

    @MainActor
    func testPronunciationStoreRecoversFromBackupAndCachesRegex() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("PronRecoverTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let url = dir.appendingPathComponent("pronunciations.json")
        let seed = [PronunciationEntry(word: "Kyutai", spoken: "Q-tie")]
        try ResilientJSONStore.save(seed, to: url, prettyPrinted: true)
        try ResilientJSONStore.save(seed, to: url, prettyPrinted: true)
        try Data("not-json".utf8).write(to: url, options: .atomic)

        let store = PronunciationStore(fileURL: url)
        XCTAssertEqual(store.entries.count, 1)
        XCTAssertNotNil(store.recoveryNotice)
        XCTAssertEqual(store.apply(to: "Kyutai builds models."), "Q-tie builds models.")
        store.add(word: "Alba", spoken: "AHL-bah")
        XCTAssertEqual(store.apply(to: "Alba and Kyutai."), "AHL-bah and Q-tie.")
    }

    @MainActor
    func testLibraryStoreAddUsesCustomRoot() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("CustomRootTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let wavURL = dir.appendingPathComponent("src.wav")
        try VoiceAudioProcessor.encodeWAV(samples: [Float](repeating: 0.1, count: 1_200), sampleRate: 24_000)
            .write(to: wavURL)

        let store = LibraryStore(libraryRoot: dir)
        let clip = try store.add(wavFileURL: wavURL, text: "Custom root test", voiceName: "Alba", voicePresetID: "alba")
        XCTAssertTrue(FileManager.default.fileExists(atPath: dir.appendingPathComponent(clip.filename).path))
        XCTAssertEqual(store.url(for: clip).deletingLastPathComponent().standardizedFileURL, dir.standardizedFileURL)
    }
}


final class ModelFailureRecoveryTests: XCTestCase {
    func testCoreMLProgramErrorIsModelLevel() {
        let error = NSError(
            domain: "com.apple.CoreML",
            code: 3,
            userInfo: [NSLocalizedDescriptionKey: "Unable to compute the asynchronous prediction using ML Program. It can be an invalid input data or broken/unsupported model."]
        )
        XCTAssertTrue(ModelLevelFailure.isModelLevel(error))
    }

    func testUnderlyingCoreMLErrorIsModelLevel() {
        let underlying = NSError(domain: "com.apple.CoreML", code: 1, userInfo: nil)
        let wrapped = NSError(
            domain: "PocketVoice",
            code: 9,
            userInfo: [NSUnderlyingErrorKey: underlying]
        )
        XCTAssertTrue(ModelLevelFailure.isModelLevel(wrapped))
    }

    func testOrdinaryErrorsAreNotModelLevel() {
        XCTAssertFalse(ModelLevelFailure.isModelLevel(
            NSError(domain: NSURLErrorDomain, code: NSURLErrorNotConnectedToInternet, userInfo: nil)
        ))
        XCTAssertFalse(ModelLevelFailure.isModelLevel(TTSEngine.EngineError.emptyText))
    }

    func testDiagnosticIncludesDomainAndCode() {
        let error = NSError(domain: "com.apple.CoreML", code: 42, userInfo: [NSLocalizedDescriptionKey: "boom"])
        let diagnostic = ModelLevelFailure.diagnosticDescription(for: error)
        XCTAssertTrue(diagnostic.contains("com.apple.CoreML"))
        XCTAssertTrue(diagnostic.contains("42"))
        XCTAssertTrue(diagnostic.contains("boom"))
    }

    func testRecoveryStagesEscalateThenPause() {
        XCTAssertEqual(
            ModelRecoveryPolicy.stage(forConsecutiveFailures: 1, compatibilityAlreadyOn: false, alreadyCompact: false),
            .recreateManager
        )
        XCTAssertEqual(
            ModelRecoveryPolicy.stage(forConsecutiveFailures: 2, compatibilityAlreadyOn: false, alreadyCompact: false),
            .compatibilityComputeUnits
        )
        XCTAssertEqual(
            ModelRecoveryPolicy.stage(forConsecutiveFailures: 3, compatibilityAlreadyOn: true, alreadyCompact: false),
            .compactInt8
        )
        XCTAssertEqual(
            ModelRecoveryPolicy.stage(forConsecutiveFailures: 4, compatibilityAlreadyOn: true, alreadyCompact: true),
            .pauseQueue
        )
    }

    func testRecoverySkipsStagesAlreadyActive() {
        XCTAssertEqual(
            ModelRecoveryPolicy.stage(forConsecutiveFailures: 2, compatibilityAlreadyOn: true, alreadyCompact: false),
            .compactInt8
        )
        XCTAssertEqual(
            ModelRecoveryPolicy.stage(forConsecutiveFailures: 2, compatibilityAlreadyOn: true, alreadyCompact: true),
            .pauseQueue
        )
    }

    @MainActor
    func testYieldedJobDoesNotConsumeAttemptOrFail() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ModelFailureQueueTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let queue = OfflineGenerationQueue(queueURL: dir.appendingPathComponent("generation-queue.json"))
        let voice = PresetVoices.all[0]
        XCTAssertTrue(queue.enqueue(clipID: UUID(), chapterIndex: 0, title: "Ch 1", voice: voice))
        let job = try XCTUnwrap(queue.nextPendingJob())
        queue.markRunning(job.id)
        // Circuit-breaker path: yield instead of markFailedOrRetry.
        queue.yieldRunningJobToPending(job.id)
        let yielded = try XCTUnwrap(queue.jobs.first)
        XCTAssertEqual(yielded.status, .pending)
        XCTAssertEqual(yielded.attempts, 0)
        XCTAssertEqual(queue.failedCount, 0)
    }
}

/// Performance workstream: allocation-free word counting and the
/// reader's cached derived-progress values must match the previous
/// straightforward computations exactly.
final class PerformanceCacheTests: XCTestCase {
    func testWordCounterMatchesSplitCount() {
        let samples = [
            "",
            "   \n\t  ",
            "one",
            "  one  two\nthree\tfour  ",
            "Hello, world! It's a test-case.\n\nNew paragraph here.",
            String(repeating: "word ", count: 5_000),
        ]
        for sample in samples {
            XCTAssertEqual(
                TextWordCounter.count(in: sample),
                sample.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).count,
                "mismatch for sample prefix: \(sample.prefix(30))")
        }
        XCTAssertEqual(TextWordCounter.count(in: ["a b", "", "c\nd e"]), 5)
    }

    @MainActor
    func testReaderDerivedProgressCacheMatchesDirectComputation() {
        let reader = LiveReaderPlayer()
        let settings = LiveReaderSettings(
            voice: PresetVoices.all[0],
            secondVoice: PresetVoices.all[1],
            controls: VoiceControls(speed: 1.0, pitchSemitones: 0),
            expressiveness: .natural,
            dialogue: false
        )
        reader.configureOfflineSessionForTesting(
            text: "First sentence here. Second sentence follows. Third one ends it. Fourth for luck.",
            settings: settings,
            currentIndex: 2
        )
        // configureOfflineSessionForTesting marks every sentence ready
        // with a 1-second duration.
        XCTAssertEqual(reader.sentences.count, 4)
        XCTAssertEqual(reader.totalDuration, 4, accuracy: 0.0001)
        XCTAssertEqual(reader.elapsedDuration, 2, accuracy: 0.0001)
        XCTAssertEqual(reader.generatedCount, 4)
        XCTAssertEqual(reader.generatedFraction, 1, accuracy: 0.0001)
        XCTAssertEqual(reader.playedFraction, 0.5, accuracy: 0.0001)
        // Repeated reads (cache hits) stay identical.
        XCTAssertEqual(reader.totalDuration, 4, accuracy: 0.0001)
        XCTAssertEqual(reader.elapsedDuration, 2, accuracy: 0.0001)
        // Binary-search sentence lookup over prefix sums.
        XCTAssertEqual(reader.sentenceIndex(forFraction: 0), 0)
        XCTAssertEqual(reader.sentenceIndex(forFraction: 0.24), 0)
        XCTAssertEqual(reader.sentenceIndex(forFraction: 0.25), 1)
        XCTAssertEqual(reader.sentenceIndex(forFraction: 0.99), 3)
        XCTAssertEqual(reader.sentenceIndex(forFraction: 1), 3)
    }
}

final class DesignedVoicesTests: XCTestCase {
    func testCatalogueLicenceCleanAndUnique() {
        XCTAssertEqual(DesignedVoices.all.count, 8)
        XCTAssertEqual(Set(DesignedVoices.all.map(\.id)).count, 8)
        XCTAssertEqual(Set(DesignedVoices.all.map(\.name)).count, 8)
        for recipe in DesignedVoices.all {
            XCTAssertTrue(recipe.isLicenceClean, recipe.id)
            XCTAssertFalse(PresetVoices.excludedIDs.contains(recipe.seedPresetID))
            XCTAssertNotNil(recipe.seedVoice)
            XCTAssertTrue((-4.0...4.0).contains(recipe.pitchSemitones))
            XCTAssertTrue((0.85...1.15).contains(recipe.paceFactor))
        }
    }

    func testRecipeCacheKeyChangesWithParameters() {
        var a = DesignedVoices.all[0]
        let key = a.cacheKey
        a.pitchSemitones += 1
        XCTAssertNotEqual(a.cacheKey, key)
    }

    func testDesignedProfileRoundTripsAndOldJSONDecodes() throws {
        let recipe = DesignedVoices.all[0]
        let voice = VoiceProfile(
            id: UUID(), name: recipe.name, kind: .cloned, presetID: nil,
            referenceFilename: "r.wav", voiceDataFilename: "v.bin",
            createdAt: Date(), designedRecipe: recipe)
        let decoded = try JSONDecoder().decode(
            VoiceProfile.self, from: JSONEncoder().encode(voice))
        XCTAssertEqual(decoded.designedRecipe, recipe)
        XCTAssertTrue(decoded.isDesigned)
        // voices.json from before designed voices has no designedRecipe key.
        let old = #"{"id":"\#(UUID().uuidString)","name":"Old","kind":"cloned","createdAt":0}"#
        let oldVoice = try JSONDecoder().decode(VoiceProfile.self, from: Data(old.utf8))
        XCTAssertNil(oldVoice.designedRecipe)
    }

    func testDSPVariantShiftsDurationAndRejectsGarbage() {
        // 2 s 220 Hz sine, 24 kHz mono PCM16.
        let rate = 24_000, frames = rate * 2
        var wav = Data()
        func u32(_ v: UInt32) { var x = v.littleEndian; withUnsafeBytes(of: &x) { wav.append(contentsOf: $0) } }
        func u16(_ v: UInt16) { var x = v.littleEndian; withUnsafeBytes(of: &x) { wav.append(contentsOf: $0) } }
        wav.append(Data("RIFF".utf8)); u32(UInt32(36 + frames * 2)); wav.append(Data("WAVEfmt ".utf8))
        u32(16); u16(1); u16(1); u32(UInt32(rate)); u32(UInt32(rate * 2)); u16(2); u16(16)
        wav.append(Data("data".utf8)); u32(UInt32(frames * 2))
        for i in 0..<frames {
            let v = Int16(0.5 * 32_767 * sin(2 * Double.pi * 220 * Double(i) / Double(rate)))
            u16(UInt16(bitPattern: v))
        }
        // Pitch is clamped to +/-4 semitones by design (subtle designed
        // voices, catalogue bounds tested separately), so +12 must behave
        // as +4: duration = 2 s / 2^(4/12).
        var up = DesignedVoices.all[0]; up.pitchSemitones = 12; up.paceFactor = 1; up.brightness = 0
        let shifted = CloneSafety.designedVariantWAV(from: wav, recipe: up)
        XCTAssertNotNil(shifted)
        let expectedFrames = Int(Double(frames) / pow(2.0, 4.0 / 12.0))
        XCTAssertEqual(shifted?.count ?? 0, 44 + expectedFrames * 2, accuracy: 8)
        XCTAssertNil(CloneSafety.designedVariantWAV(from: Data([0, 1, 2]), recipe: up))
        XCTAssertNil(CloneSafety.designedVariantWAV(from: Data(), recipe: up))
    }

    func testDesignedVoicesArePermanentBundledPresets() {
        // Like the default voices: in PresetVoices.all, selectable
        // directly, bundled preview, no clone files, no save step.
        let designed = PresetVoices.all.filter { $0.isDesigned }
        XCTAssertEqual(designed.count, 8)
        for voice in designed {
            XCTAssertEqual(voice.kind, .preset, voice.name)
            XCTAssertFalse(voice.isCloned, voice.name)
            XCTAssertTrue(voice.usesCloneConditioning, voice.name)
            XCTAssertNil(voice.referenceFilename, voice.name)
            XCTAssertNil(voice.voiceDataFilename, voice.name)
            let presetID = try? XCTUnwrap(voice.presetID)
            XCTAssertTrue(presetID?.hasPrefix("designed-") ?? false, voice.name)
            XCTAssertTrue(
                PresetVoices.bundledPreviewIDs.contains(presetID ?? ""),
                "Designed voice \(voice.name) must ship a bundled preview")
            XCTAssertNotNil(
                PresetVoices.bundledPreviewURL(for: voice),
                "Missing bundled preview/reference for \(voice.name)")
            XCTAssertNotNil(
                PresetVoices.bundledDesignedReferenceURL(for: voice),
                "Missing bundled reference for \(voice.name)")
            XCTAssertEqual(
                PresetVoices.licences[presetID ?? ""],
                voice.designedRecipe?.licence, voice.name)
        }
        // Deterministic identity across rebuilds/launches.
        XCTAssertEqual(
            DesignedVoices.presetProfiles.map(\.id),
            DesignedVoices.presetProfiles.map(\.id))
        XCTAssertEqual(
            Set(DesignedVoices.presetProfiles.map(\.id)).count, 8)
        // Fingerprint is recipe-stable, not per-launch UUID based.
        let a = TTSEngine.voiceFingerprintKey(for: designed[0])
        let b = TTSEngine.voiceFingerprintKey(
            for: DesignedVoices.presetProfiles[0])
        XCTAssertEqual(a, b)
    }

    func testSynthesisCacheKeyIncludesRecipe() {
        let recipe = DesignedVoices.all[0]
        let id = UUID()
        func voice(_ r: DesignedVoiceRecipe?) -> VoiceProfile {
            VoiceProfile(id: id, name: "Rowan", kind: .cloned, presetID: nil,
                         referenceFilename: "r.wav", voiceDataFilename: "v.bin",
                         createdAt: Date(), designedRecipe: r)
        }
        let a = TTSEngine.synthesisCacheURL(
            text: "hi", voice: voice(recipe), precision: .full,
            expressiveness: .natural, normalized: true)
        var changed = recipe; changed.brightness = 0.9
        let b = TTSEngine.synthesisCacheURL(
            text: "hi", voice: voice(changed), precision: .full,
            expressiveness: .natural, normalized: true)
        XCTAssertNotEqual(a, b)
    }
}
