import AVFoundation
import Foundation
import UIKit
import XCTest
@testable import PocketVoice

/// Coverage for the matrix's uncovered / top-gap features:
/// voice-picker filters (#36), AirPlay (#47), share clip / quote
/// card (#52), Live Activity (#56), widget timeline, Shortcuts
/// intents, notifications, listening modes, streak day boundaries,
/// licence-table completeness, and language-pack / compatibility /
/// auto-play settings logic. Device-only remainders (real AirPlay
/// routing, ActivityKit lifecycle, notification delivery, widget
/// rendering) are documented in the PR notes, not faked here.
final class UncoveredFeaturesTests: XCTestCase {

    // MARK: - Helpers

    private func cloneVoice(name: String = "Mine") -> VoiceProfile {
        VoiceProfile(
            id: UUID(), name: name, kind: .cloned, presetID: nil,
            referenceFilename: "ref.wav", voiceDataFilename: "voice.bin",
            createdAt: Date(timeIntervalSince1970: 1_700_000_000))
    }

    private func clip(
        completed: Bool = false, collectionID: UUID? = nil
    ) -> LibraryClip {
        var clip = LibraryClip(
            id: UUID(), text: "Body", voiceName: "Alba",
            filename: "clip.wav",
            createdAt: Date(timeIntervalSince1970: 1_700_000_000),
            collectionID: collectionID)
        clip.isCompleted = completed
        return clip
    }

    private func ids(_ voices: [VoiceProfile]) -> [String] {
        voices.compactMap(\.presetID)
    }

    // MARK: - #36 Voice picker: tone / search / favourites filtering

    func testVoicePickerToneFiltersCoverCatalogueIncludingDesigned() {
        let all = PresetVoices.all
        func filtered(_ tone: VoicePickerGrid.ToneFilter) -> [VoiceProfile] {
            VoicePickerFilter.filtered(
                all, query: "", toneFilter: tone,
                favouritesOnly: false, isFavourite: { _ in false })
        }
        XCTAssertEqual(filtered(.all).count, 30)
        XCTAssertEqual(filtered(.calm).count, 10)
        XCTAssertEqual(filtered(.deep).count, 10)
        XCTAssertEqual(filtered(.warm).count, 6)
        XCTAssertEqual(filtered(.bright).count, 14)
        // Designed voices are presets, never clones.
        XCTAssertTrue(filtered(.cloned).isEmpty)
        XCTAssertTrue(filtered(.favourites).isEmpty)
        // Every designed voice is reachable from a tone filter, not
        // only from All/Favourites (Serene/Gentle/Youthful/Bold
        // previously matched no tone chip).
        let toneReachable = Set(
            [VoicePickerGrid.ToneFilter.calm, .deep, .warm, .bright]
                .flatMap { ids(filtered($0)) })
        for voice in all where voice.isDesigned {
            XCTAssertTrue(
                toneReachable.contains(voice.presetID ?? ""),
                "\(voice.name) must match a tone filter")
        }
        XCTAssertTrue(ids(filtered(.calm)).contains("designed-serene-guide"))
        XCTAssertTrue(ids(filtered(.calm)).contains("designed-gentle-poet"))
        XCTAssertTrue(ids(filtered(.bright)).contains("designed-youthful-spark"))
        XCTAssertTrue(ids(filtered(.deep)).contains("designed-bold-adventurer"))
    }

    func testVoicePickerClonedAndFavouritesFilters() {
        let mine = cloneVoice()
        let voices = [mine] + PresetVoices.all
        let cloned = VoicePickerFilter.filtered(
            voices, query: "", toneFilter: .cloned,
            favouritesOnly: false, isFavourite: { _ in false })
        XCTAssertEqual(cloned.map(\.id), [mine.id])

        let favouriteIDs: Set<String> = ["alba", "designed-warm-storyteller"]
        let favourites = VoicePickerFilter.filtered(
            voices, query: "", toneFilter: .favourites,
            favouritesOnly: false,
            isFavourite: { favouriteIDs.contains($0.presetID ?? "") })
        XCTAssertEqual(
            Set(ids(favourites)), favouriteIDs)
        // favouritesOnly composes with a tone filter (AND, not OR).
        let warmFavourites = VoicePickerFilter.filtered(
            voices, query: "", toneFilter: .warm,
            favouritesOnly: true,
            isFavourite: { favouriteIDs.contains($0.presetID ?? "") })
        XCTAssertEqual(ids(warmFavourites), ["designed-warm-storyteller"])
    }

    func testVoicePickerSearchFields() {
        let all = PresetVoices.all
        func search(_ query: String) -> [VoiceProfile] {
            VoicePickerFilter.filtered(
                all, query: query, toneFilter: .all,
                favouritesOnly: false, isFavourite: { _ in false })
        }
        XCTAssertEqual(search("").count, 30)
        XCTAssertEqual(search("   ").count, 30)
        XCTAssertEqual(search("designed").count, 8)
        XCTAssertEqual(ids(search("rowan")), ["designed-warm-storyteller"])
        XCTAssertEqual(ids(search("ROWAN")), ["designed-warm-storyteller"])
        // Seed name finds both the seed preset and its designed voice.
        XCTAssertEqual(
            Set(ids(search("caro davy"))),
            ["caro_davy", "designed-warm-storyteller"])
        // Licence search.
        XCTAssertEqual(search("CC0").count, 11)
        XCTAssertEqual(search("preset narrator").count, 22)
        XCTAssertTrue(search("cloned").isEmpty)
        XCTAssertTrue(search("no-such-voice-xyz").isEmpty)
        // Search composes with tone filter.
        let calmDesigned = VoicePickerFilter.filtered(
            all, query: "designed", toneFilter: .calm,
            favouritesOnly: false, isFavourite: { _ in false })
        XCTAssertEqual(
            Set(ids(calmDesigned)),
            ["designed-calm-historian", "designed-serene-guide",
             "designed-gentle-poet"])
    }

    @MainActor
    func testFavouriteTogglePersistsAcrossStoreInstances() throws {
        let defaults = UserDefaults.standard
        let key = "favouriteVoiceKeys"
        let previous = defaults.object(forKey: key)
        defer {
            if let previous { defaults.set(previous, forKey: key) }
            else { defaults.removeObject(forKey: key) }
        }
        defaults.removeObject(forKey: key)
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("fav-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = VoiceStore(voicesDirectory: dir)
        let alba = PresetVoices.defaultVoice
        let designed = try XCTUnwrap(PresetVoices.all.first { $0.isDesigned })
        let mine = cloneVoice()
        XCTAssertFalse(store.isFavourite(alba))
        store.toggleFavourite(alba)
        store.toggleFavourite(designed)
        store.toggleFavourite(mine)
        XCTAssertTrue(store.isFavourite(alba))
        XCTAssertTrue(store.isFavourite(designed))
        XCTAssertTrue(store.isFavourite(mine))
        XCTAssertEqual(
            Set(store.favouriteVoices.compactMap(\.presetID)),
            [alba.presetID ?? "", designed.presetID ?? ""])

        // A fresh store (next launch) reads the persisted keys;
        // presets are rebuilt, so identity is by presetID.
        let relaunched = VoiceStore(voicesDirectory: dir)
        XCTAssertTrue(relaunched.isFavourite(alba))
        XCTAssertTrue(relaunched.isFavourite(designed))
        relaunched.toggleFavourite(alba)
        XCTAssertFalse(relaunched.isFavourite(alba))
        XCTAssertTrue(relaunched.isFavourite(designed))
        // Toggling twice restores the original state.
        relaunched.toggleFavourite(alba)
        XCTAssertTrue(relaunched.isFavourite(alba))
    }

    func testVoicePickerTwoTapPreviewThenSelect() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        // First tap: nothing armed/playing -> preview.
        XCTAssertEqual(
            VoicePickerTapDecision.decide(
                armedKey: nil, armedAt: nil, key: "k1",
                synthesizingKey: nil, playingKey: nil, now: now),
            .preview)
        // Second tap while armed fresh -> select.
        XCTAssertEqual(
            VoicePickerTapDecision.decide(
                armedKey: "k1", armedAt: now.addingTimeInterval(-3),
                key: "k1", synthesizingKey: nil, playingKey: nil, now: now),
            .select)
        // Arm expired (10s boundary is exclusive) -> preview again,
        // never select a voice not just heard.
        XCTAssertEqual(
            VoicePickerTapDecision.decide(
                armedKey: "k1", armedAt: now.addingTimeInterval(-10),
                key: "k1", synthesizingKey: nil, playingKey: nil, now: now),
            .preview)
        XCTAssertEqual(
            VoicePickerTapDecision.decide(
                armedKey: "k1", armedAt: now.addingTimeInterval(-60),
                key: "k1", synthesizingKey: nil, playingKey: nil, now: now),
            .preview)
        // Future arm timestamp (clock change) is not fresh.
        XCTAssertEqual(
            VoicePickerTapDecision.decide(
                armedKey: "k1", armedAt: now.addingTimeInterval(5),
                key: "k1", synthesizingKey: nil, playingKey: nil, now: now),
            .preview)
        // Different voice armed -> preview the tapped voice.
        XCTAssertEqual(
            VoicePickerTapDecision.decide(
                armedKey: "k2", armedAt: now, key: "k1",
                synthesizingKey: nil, playingKey: nil, now: now),
            .preview)
        // Preview synthesising or audible for this voice -> select.
        XCTAssertEqual(
            VoicePickerTapDecision.decide(
                armedKey: nil, armedAt: nil, key: "k1",
                synthesizingKey: "k1", playingKey: nil, now: now),
            .select)
        XCTAssertEqual(
            VoicePickerTapDecision.decide(
                armedKey: nil, armedAt: nil, key: "k1",
                synthesizingKey: nil, playingKey: "k1", now: now),
            .select)
        XCTAssertFalse(VoicePickerGrid.isArmedFresh(armedAt: nil, now: now))
        XCTAssertTrue(
            VoicePickerGrid.isArmedFresh(
                armedAt: now.addingTimeInterval(-9.9), now: now))
    }

    // MARK: - Licence-table completeness (mandatory)

    func testLicenceTableCompletenessAndExcludedVoicesCannotReenter() {
        let all = PresetVoices.all
        XCTAssertEqual(all.count, 30)
        XCTAssertEqual(PresetVoices.upstream.count, 22)
        XCTAssertEqual(DesignedVoices.all.count, 8)
        let presetIDs = all.compactMap(\.presetID)
        XCTAssertEqual(presetIDs.count, all.count, "every preset has an ID")
        XCTAssertEqual(Set(presetIDs).count, presetIDs.count, "IDs unique")
        // Every preset has a licence entry, and there are no orphan
        // licence entries for voices that do not ship.
        XCTAssertEqual(Set(PresetVoices.licences.keys), Set(presetIDs))
        for (id, licence) in PresetVoices.licences {
            XCTAssertTrue(
                licence == "CC0" || licence == "CC BY 4.0",
                "\(id) licence \(licence) is not commercially clear")
        }
        // Excluded voices are absent from the catalogue, the licence
        // table, bundled previews, and designed-voice seeds.
        let excluded: Set<String> = [
            "cosette", "jean", "daan", "juergen", "rafael",
        ]
        XCTAssertEqual(PresetVoices.excludedIDs, excluded)
        XCTAssertTrue(Set(presetIDs).isDisjoint(with: excluded))
        XCTAssertTrue(Set(PresetVoices.licences.keys).isDisjoint(with: excluded))
        XCTAssertTrue(PresetVoices.bundledPreviewIDs.isDisjoint(with: excluded))
        for recipe in DesignedVoices.all {
            XCTAssertFalse(excluded.contains(recipe.seedPresetID), recipe.name)
            XCTAssertTrue(recipe.isLicenceClean, recipe.name)
            XCTAssertEqual(
                PresetVoices.licences[recipe.seedPresetID], recipe.licence,
                recipe.name)
            XCTAssertEqual(
                PresetVoices.licences["designed-\(recipe.id)"], recipe.licence,
                recipe.name)
        }
        // Bundled previews cover exactly the shipped catalogue.
        XCTAssertEqual(PresetVoices.bundledPreviewIDs, Set(presetIDs))
        XCTAssertEqual(PresetVoices.defaultVoice.presetID, "alba")
    }

    // MARK: - #47 AirPlay route classification

    func testAirPlayClassificationDistinguishesExternalOutputs() {
        XCTAssertEqual(
            AudioRouteClassification.classify(portType: .builtInSpeaker),
            .builtIn)
        XCTAssertEqual(
            AudioRouteClassification.classify(portType: .builtInReceiver),
            .builtIn)
        XCTAssertEqual(
            AudioRouteClassification.classify(portType: .airPlay), .airPlay)
        // Headphones/Bluetooth/CarPlay are external, not AirPlay:
        // they must not light the AirPlay control.
        for port: AVAudioSession.Port in [
            .headphones, .bluetoothA2DP, .bluetoothHFP, .carAudio,
            .usbAudio, .HDMI, .lineOut,
        ] {
            XCTAssertEqual(
                AudioRouteClassification.classify(portType: port), .external,
                "\(port.rawValue)")
        }
        XCTAssertEqual(AudioRouteClassification.dominant([]), .builtIn)
        XCTAssertEqual(
            AudioRouteClassification.dominant([.builtIn, .external]),
            .external)
        XCTAssertEqual(
            AudioRouteClassification.dominant([.external, .airPlay]),
            .airPlay)
        XCTAssertTrue(AudioRouteClassification.airPlay.isAirPlay)
        XCTAssertTrue(AudioRouteClassification.airPlay.isExternal)
        XCTAssertFalse(AudioRouteClassification.external.isAirPlay)
        XCTAssertFalse(AudioRouteClassification.builtIn.isExternal)
        XCTAssertEqual(
            AudioRouteClassification.airPlay.airPlayAccessibilityLabel,
            "AirPlay, connected")
        XCTAssertEqual(
            AudioRouteClassification.external.airPlayAccessibilityLabel,
            "AirPlay")
        XCTAssertEqual(
            AudioRouteClassification.builtIn.airPlayAccessibilityLabel,
            "AirPlay")
    }

    @MainActor
    func testAudioRouteMonitorStateIsConsistent() {
        let monitor = AudioRouteMonitor()
        monitor.refresh()
        XCTAssertEqual(
            monitor.isAirPlayActive,
            monitor.routeClassification == .airPlay)
        XCTAssertEqual(
            monitor.isExternalOutputActive,
            monitor.routeClassification.isExternal)
        if monitor.routeClassification == .builtIn {
            XCTAssertNil(monitor.routeName)
        }
        let button = AirPlayButton(accentColor: .systemOrange)
        XCTAssertEqual(button.accentColor, .systemOrange)
    }

    // MARK: - #52 Share clip / quote card

    func testQuoteShareCardModel() {
        XCTAssertNil(QuoteShareCard(sentence: "", title: "Book"))
        XCTAssertNil(QuoteShareCard(sentence: "  \n\t ", title: "Book"))
        let card = QuoteShareCard(
            sentence: "  Hello\n  brave   world. ", title: " My  Book ")
        XCTAssertEqual(card?.sentence, "Hello brave world.")
        XCTAssertEqual(card?.title, "My Book")
        XCTAssertEqual(card?.initial, "M")
        XCTAssertEqual(
            card?.shareText,
            "\u{201C}Hello brave world.\u{201D}\n— My Book, via Pocket Reader")
        // Blank title: no dangling attribution, initial falls back.
        let untitled = QuoteShareCard(sentence: "Hi.", title: "   ")
        XCTAssertEqual(untitled?.title, "")
        XCTAssertEqual(untitled?.initial, "P")
        XCTAssertEqual(
            untitled?.shareText,
            "\u{201C}Hi.\u{201D}\n— via Pocket Reader")
        // Long sentences are capped with a visible ellipsis.
        let long = QuoteShareCard(
            sentence: String(repeating: "a", count: 5_000), title: "T")
        XCTAssertEqual(
            long?.sentence.count, QuoteShareCard.maxSentenceCharacters + 1)
        XCTAssertTrue(long?.sentence.hasSuffix("…") ?? false)
    }

    func testQuoteSharePositionCaptionClamps() {
        XCTAssertEqual(
            QuoteShareCard.positionCaption(
                currentIndex: 2, sentenceCount: 12, voiceName: "Alba"),
            "Sentence 3 of 12 · Alba")
        XCTAssertEqual(
            QuoteShareCard.positionCaption(
                currentIndex: -1, sentenceCount: 12, voiceName: "Alba"),
            "Sentence 1 of 12 · Alba")
        XCTAssertEqual(
            QuoteShareCard.positionCaption(
                currentIndex: 99, sentenceCount: 12, voiceName: "Alba"),
            "Sentence 12 of 12 · Alba")
        XCTAssertEqual(
            QuoteShareCard.positionCaption(
                currentIndex: 0, sentenceCount: 0, voiceName: "Alba"),
            "Alba")
    }

    func testSentenceShareSelectionBounds() {
        XCTAssertTrue(SentenceShareSelection.isShareable(
            index: 0, sentenceCount: 3, isReady: true, fileExists: true))
        XCTAssertTrue(SentenceShareSelection.isShareable(
            index: 2, sentenceCount: 3, isReady: true, fileExists: true))
        // Out of range, not ready (stale file), or file evicted.
        XCTAssertFalse(SentenceShareSelection.isShareable(
            index: 3, sentenceCount: 3, isReady: true, fileExists: true))
        XCTAssertFalse(SentenceShareSelection.isShareable(
            index: -1, sentenceCount: 3, isReady: true, fileExists: true))
        XCTAssertFalse(SentenceShareSelection.isShareable(
            index: 0, sentenceCount: 0, isReady: true, fileExists: true))
        XCTAssertFalse(SentenceShareSelection.isShareable(
            index: 1, sentenceCount: 3, isReady: false, fileExists: true))
        XCTAssertFalse(SentenceShareSelection.isShareable(
            index: 1, sentenceCount: 3, isReady: true, fileExists: false))
    }

    // MARK: - #56 Live Activity logic + intents

    func testLiveActivityContentStateSanitisation() {
        XCTAssertNil(LiveActivityLogic.contentState(
            title: nil, isPlaying: true, elapsed: 0, duration: 10,
            clipKey: "k"))
        XCTAssertNil(LiveActivityLogic.contentState(
            title: "   ", isPlaying: true, elapsed: 0, duration: 10,
            clipKey: "k"))
        XCTAssertNil(LiveActivityLogic.contentState(
            title: "Book", isPlaying: true, elapsed: 0, duration: 10,
            clipKey: "  "))
        let state = LiveActivityLogic.contentState(
            title: "  Book  ", isPlaying: true, elapsed: 999,
            duration: 60, clipKey: "clip-1", subtitle: " ",
            chapterTitle: "Chapter 2")
        XCTAssertEqual(state?.title, "Book")
        XCTAssertEqual(state?.elapsed, 60)
        XCTAssertEqual(state?.duration, 60)
        XCTAssertNil(state?.subtitle)
        XCTAssertEqual(state?.chapterTitle, "Chapter 2")
        let nan = LiveActivityLogic.contentState(
            title: "Book", isPlaying: false, elapsed: .nan,
            duration: .infinity, clipKey: "k")
        XCTAssertEqual(nan?.elapsed, 0)
        XCTAssertEqual(nan?.duration, 0)
        XCTAssertEqual(nan?.progressFraction, 0)
        XCTAssertNil(nan?.progressInterval())
    }

    func testLiveActivityStaleDateAndDisplayedProgress() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        // Playing with 40s left: stale at expected end.
        XCTAssertEqual(
            LiveActivityLogic.staleDate(
                isPlaying: true, elapsed: 20, duration: 60, now: now),
            now.addingTimeInterval(40))
        // Paused / finished / unknown: 15-minute bound.
        for (playing, elapsed, duration) in [
            (false, 20.0, 60.0), (true, 60.0, 60.0), (true, 0.0, 0.0),
            (true, Double.nan, Double.nan),
        ] {
            XCTAssertEqual(
                LiveActivityLogic.staleDate(
                    isPlaying: playing, elapsed: elapsed,
                    duration: duration, now: now),
                now.addingTimeInterval(15 * 60))
        }
        let state = NowPlayingAttributes.ContentState(
            title: "Book", isPlaying: true, elapsed: 20, duration: 60,
            clipKey: "k")
        XCTAssertEqual(
            LiveActivityLogic.displayedElapsed(state: state, isStale: false),
            20)
        XCTAssertEqual(
            LiveActivityLogic.displayedElapsed(state: state, isStale: true),
            60)
        XCTAssertTrue(
            LiveActivityLogic.effectivelyPlaying(state: state, isStale: false))
        XCTAssertFalse(
            LiveActivityLogic.effectivelyPlaying(state: state, isStale: true))
        let interval = state.progressInterval(now: now)
        XCTAssertEqual(interval?.lowerBound, now.addingTimeInterval(-20))
        XCTAssertEqual(interval?.upperBound, now.addingTimeInterval(40))
    }

    func testLiveActivityIntentsPostNotificationsWithoutOpeningApp() async throws {
        XCTAssertFalse(TogglePlaybackIntent.openAppWhenRun)
        XCTAssertFalse(SkipBackwardIntent.openAppWhenRun)
        let toggle = expectation(description: "toggle posted")
        let skip = expectation(description: "skip posted")
        let toggleObserver = NotificationCenter.default.addObserver(
            forName: .pocketVoiceTogglePlayback, object: nil, queue: nil
        ) { _ in toggle.fulfill() }
        let skipObserver = NotificationCenter.default.addObserver(
            forName: .pocketVoiceSkipBackward, object: nil, queue: nil
        ) { _ in skip.fulfill() }
        defer {
            NotificationCenter.default.removeObserver(toggleObserver)
            NotificationCenter.default.removeObserver(skipObserver)
        }
        _ = try await TogglePlaybackIntent().perform()
        _ = try await SkipBackwardIntent().perform()
        await fulfillment(of: [toggle, skip], timeout: 2)
    }

    @MainActor
    func testNowPlayingActivityBlankTitleEndsInsteadOfShowingBlank() throws {
        // The logic gate itself: blank title / blank clip key can
        // never build a Live Activity content state.
        XCTAssertNil(LiveActivityLogic.contentState(
            title: "   ", isPlaying: true, elapsed: 0, duration: 60,
            clipKey: "k"))
        XCTAssertNil(LiveActivityLogic.contentState(
            title: "Book", isPlaying: true, elapsed: 0, duration: 60,
            clipKey: nil))
        let activity = NowPlayingActivity()
        activity.update(
            title: "   ", isPlaying: true, elapsed: 0, duration: 60,
            clipKey: "k")
        activity.update(
            title: nil, isPlaying: false, elapsed: .nan, duration: .nan,
            clipKey: nil)
        activity.end()
        activity.end() // idempotent
        // Widget snapshot must not carry a blank title either
        // (only observable when the App Group is provisioned).
        if let defaults = AppGroupResolver.defaults {
            XCTAssertNil(defaults.string(forKey: "widgetNowPlayingTitle"))
            XCTAssertFalse(defaults.bool(forKey: "widgetNowPlayingIsPlaying"))
        }
    }

    // MARK: - Widget timeline / snapshot

    func testWidgetSnapshotSanitisation() {
        XCTAssertNil(WidgetSnapshotLogic.cappedText(nil))
        XCTAssertNil(WidgetSnapshotLogic.cappedText("   "))
        XCTAssertEqual(WidgetSnapshotLogic.cappedText("  Book "), "Book")
        XCTAssertEqual(
            WidgetSnapshotLogic.cappedText(
                String(repeating: "x", count: 500))?.count, 200)
        XCTAssertEqual(
            WidgetSnapshotLogic.cappedUpNext(
                [" A ", "", "A", "B", "C", "D"]),
            ["A", "B", "C"])
        XCTAssertEqual(WidgetSnapshotLogic.safeProgress(.nan), 0)
        XCTAssertEqual(WidgetSnapshotLogic.safeProgress(-1), 0)
        XCTAssertEqual(WidgetSnapshotLogic.safeProgress(2), 1)
        XCTAssertEqual(WidgetSnapshotLogic.safeProgress(0.5), 0.5)
        XCTAssertEqual(WidgetSnapshotLogic.progressBucket(0), 0)
        XCTAssertEqual(WidgetSnapshotLogic.progressBucket(0.5), 10)
        XCTAssertEqual(WidgetSnapshotLogic.progressBucket(1), 20)
        XCTAssertEqual(WidgetSnapshotLogic.kind, "PocketVoiceNowPlaying")
        XCTAssertEqual(
            WidgetSnapshotLogic.continueURL?.absoluteString,
            "pocketvoice://continue")
        XCTAssertEqual(
            WidgetSnapshotLogic.tabURL("library")?.absoluteString,
            "pocketvoice://tab/library")
    }

    func testWidgetStalePlayingAndTimelinePlan() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        XCTAssertFalse(WidgetSnapshotLogic.resolvedIsPlaying(
            rawIsPlaying: false, updatedAt: now, now: now))
        XCTAssertFalse(WidgetSnapshotLogic.resolvedIsPlaying(
            rawIsPlaying: true, updatedAt: nil, now: now))
        XCTAssertTrue(WidgetSnapshotLogic.resolvedIsPlaying(
            rawIsPlaying: true, updatedAt: now, now: now))
        XCTAssertTrue(WidgetSnapshotLogic.resolvedIsPlaying(
            rawIsPlaying: true,
            updatedAt: now.addingTimeInterval(-15 * 60), now: now))
        XCTAssertFalse(WidgetSnapshotLogic.resolvedIsPlaying(
            rawIsPlaying: true,
            updatedAt: now.addingTimeInterval(-15 * 60 - 1), now: now))
        // Small future skew is proof of life; large is not.
        XCTAssertTrue(WidgetSnapshotLogic.resolvedIsPlaying(
            rawIsPlaying: true,
            updatedAt: now.addingTimeInterval(60), now: now))
        XCTAssertFalse(WidgetSnapshotLogic.resolvedIsPlaying(
            rawIsPlaying: true,
            updatedAt: now.addingTimeInterval(61), now: now))

        let playing = WidgetSnapshotLogic.timelinePlan(
            isPlaying: true, updatedAt: now, now: now)
        XCTAssertEqual(playing.staleEntryDate, now.addingTimeInterval(15 * 60))
        XCTAssertEqual(playing.refreshDate, now.addingTimeInterval(60))
        let paused = WidgetSnapshotLogic.timelinePlan(
            isPlaying: false, updatedAt: now, now: now)
        XCTAssertNil(paused.staleEntryDate)
        XCTAssertEqual(paused.refreshDate, now.addingTimeInterval(3_600))
    }

    func testWidgetShouldReloadOnlyOnMeaningfulChange() {
        func reload(progress: Double, title: String? = "Book") -> Bool {
            WidgetSnapshotLogic.shouldReload(
                title: title, subtitle: nil, chapter: nil, upNext: [],
                isPlaying: true, progress: progress,
                lastTitle: "Book", lastSubtitle: nil, lastChapter: nil,
                lastUpNext: [], lastIsPlaying: true, lastProgressBucket: 10)
        }
        XCTAssertFalse(reload(progress: 0.51)) // same 5% bucket
        XCTAssertTrue(reload(progress: 0.60)) // bucket moved
        XCTAssertTrue(reload(progress: 0.5, title: "Other"))
        XCTAssertTrue(reload(progress: 0.5, title: nil))
    }

    // MARK: - Shortcuts intents

    func testPlatformIntentPayloadSanitisation() {
        XCTAssertNil(PlatformIntentPayload(
            text: "   ", url: nil, title: nil, sourceURL: nil))
        XCTAssertNil(PlatformIntentPayload(
            text: nil, url: "file:///etc/passwd", title: nil,
            sourceURL: nil))
        XCTAssertNil(PlatformIntentPayload(
            text: nil, url: "javascript:alert(1)", title: nil,
            sourceURL: nil))
        XCTAssertNil(PlatformIntentPayload(
            text: nil, url: nil, title: "Title only", sourceURL: nil))
        // Text wins over URL; credentials/sensitive query stripped.
        let text = PlatformIntentPayload(
            text: "Read me", url: "https://example.com/a",
            title: "Line one\nLine two",
            sourceURL: "https://user:pass@example.com/a?token=secret&x=1")
        XCTAssertEqual(text?.text, "Read me")
        XCTAssertNil(text?.url)
        XCTAssertEqual(text?.title, "Line one Line two")
        XCTAssertEqual(text?.sourceURL, "https://example.com/a?x=1")
        let url = PlatformIntentPayload(
            text: nil, url: "https://example.com/article",
            title: nil, sourceURL: nil)
        XCTAssertNil(url?.text)
        XCTAssertEqual(url?.url, "https://example.com/article")
    }

    func testPlatformIntentStoreWritesAndPreservesOnInvalid() throws {
        let suite = "pv117-intent-test-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        XCTAssertTrue(PlatformIntentInbox.store(
            text: nil, url: "https://example.com/a", title: nil,
            sourceURL: nil, defaults: defaults))
        XCTAssertEqual(
            defaults.string(forKey: "pendingShareExtractURL"),
            "https://example.com/a")
        // Blank text must not delete the pending URL request.
        XCTAssertFalse(PlatformIntentInbox.store(
            text: "   ", url: nil, title: nil, sourceURL: nil,
            defaults: defaults))
        XCTAssertEqual(
            defaults.string(forKey: "pendingShareExtractURL"),
            "https://example.com/a")
        XCTAssertNil(defaults.string(forKey: "pendingShareSpeakText"))
        // Valid text replaces the URL slot and queues a record.
        XCTAssertTrue(PlatformIntentInbox.store(
            text: "Speak this", url: nil, title: "T",
            sourceURL: nil, defaults: defaults))
        XCTAssertEqual(
            defaults.string(forKey: "pendingShareSpeakText"), "Speak this")
        XCTAssertNil(defaults.string(forKey: "pendingShareExtractURL"))
        let queued = SharedInboxQueue.load(from: defaults)
        XCTAssertEqual(queued.count, 2)
        XCTAssertEqual(queued.last?.text, "Speak this")
    }

    func testShortcutsProviderRegistersThreeIntents() {
        XCTAssertEqual(PocketVoiceShortcuts.appShortcuts.count, 3)
        XCTAssertTrue(SpeakTextIntent.openAppWhenRun)
        XCTAssertTrue(ReadURLIntent.openAppWhenRun)
        XCTAssertTrue(ContinueListeningIntent.openAppWhenRun)
    }

    // MARK: - Notifications

    func testCompletionNotificationPolicy() {
        // Only success while backgrounded notifies.
        XCTAssertNil(CompletionNotificationPolicy.plan(
            title: "Book", success: false, key: "k", isAppActive: false))
        XCTAssertNil(CompletionNotificationPolicy.plan(
            title: "Book", success: true, key: "k", isAppActive: true))
        let plan = CompletionNotificationPolicy.plan(
            title: "  My\nBook  ", success: true, key: "job-1",
            isAppActive: false)
        XCTAssertEqual(plan?.title, "Pocket Reader")
        XCTAssertEqual(
            plan?.body, "\u{201C}My Book\u{201D} is ready to play.")
        // Blank title falls back; long titles cap.
        XCTAssertEqual(
            CompletionNotificationPolicy.plan(
                title: " ", success: true, key: "k",
                isAppActive: false)?.body,
            "\u{201C}Speech\u{201D} is ready to play.")
        let long = CompletionNotificationPolicy.plan(
            title: String(repeating: "x", count: 500), success: true,
            key: "k", isAppActive: false)
        XCTAssertEqual(
            long?.body.count,
            CompletionNotificationPolicy.maxTitleCharacters
                + "\u{201C}\u{201D} is ready to play.".count)
        // Stable identifier per key+title (replace, not stack);
        // different job or title differs.
        XCTAssertEqual(
            CompletionNotificationPolicy.identifier(key: "k", title: "Book"),
            CompletionNotificationPolicy.identifier(key: "k", title: "Book"))
        XCTAssertNotEqual(
            CompletionNotificationPolicy.identifier(key: "k", title: "Book"),
            CompletionNotificationPolicy.identifier(key: "k", title: "Other"))
        XCTAssertNotEqual(
            CompletionNotificationPolicy.identifier(key: "a", title: "Book"),
            CompletionNotificationPolicy.identifier(key: "b", title: "Book"))
    }

    func testNotificationPermissionActions() {
        XCTAssertEqual(
            CompletionNotificationPolicy.permissionAction(for: .notDetermined),
            .prompt)
        XCTAssertEqual(
            CompletionNotificationPolicy.permissionAction(for: .denied),
            .openSettings)
        XCTAssertEqual(
            CompletionNotificationPolicy.permissionAction(for: .enabled),
            .none)
        XCTAssertEqual(NotificationPermissionState.enabled.settingsValue, "On")
        XCTAssertEqual(NotificationPermissionState.denied.settingsValue, "Off")
        XCTAssertEqual(
            NotificationPermissionState.notDetermined.settingsValue, "Not set")
    }

    // MARK: - Listening modes Focus / Flow / Sleep

    func testListeningModeTransitions() {
        for mode in ListeningMode.allCases {
            let same = ListeningModeTransition.plan(from: mode, to: mode)
            XCTAssertFalse(same.cancelsSleepTimer)
            XCTAssertTrue(same.followsPlayback)
            XCTAssertTrue(same.dimsPlayedSentences)
        }
        // Leaving Sleep cancels its timer; entering arms 15 minutes.
        XCTAssertTrue(
            ListeningModeTransition.plan(from: .sleep, to: .focus)
                .cancelsSleepTimer)
        XCTAssertTrue(
            ListeningModeTransition.plan(from: .sleep, to: .flow)
                .cancelsSleepTimer)
        XCTAssertEqual(
            ListeningModeTransition.plan(from: .focus, to: .sleep)
                .sleepTimerMinutes, 15)
        XCTAssertNil(
            ListeningModeTransition.plan(from: .sleep, to: .flow)
                .sleepTimerMinutes)
        // Highlight / chrome per mode.
        XCTAssertTrue(
            ListeningModeTransition.plan(from: .flow, to: .focus)
                .usesWordHighlight)
        XCTAssertFalse(
            ListeningModeTransition.plan(from: .focus, to: .flow)
                .usesWordHighlight)
        XCTAssertTrue(
            ListeningModeTransition.plan(from: .flow, to: .focus)
                .showsChromeImmediately)
        XCTAssertTrue(
            ListeningModeTransition.plan(from: .focus, to: .sleep)
                .fadesChromeWhilePlaying)
        // Corrupt persisted values resolve to Focus.
        XCTAssertEqual(
            ListeningModeTransition.resolvedMode(rawValue: "sleep"), .sleep)
        XCTAssertEqual(
            ListeningModeTransition.resolvedMode(rawValue: "bogus"), .focus)
        XCTAssertEqual(
            ListeningModeTransition.resolvedMode(rawValue: nil), .focus)
        XCTAssertEqual(ListeningMode.focus.suggestedRate, 1.0)
        XCTAssertEqual(ListeningMode.flow.suggestedRate, 1.25)
        XCTAssertEqual(ListeningMode.sleep.suggestedRate, 0.9)
    }

    func testListeningModeCoachedRateClamps() {
        XCTAssertEqual(
            ListeningMode.focus.coachedRate(averageSentenceCharacters: nil),
            1.0, accuracy: 0.001)
        XCTAssertEqual(
            ListeningMode.focus.coachedRate(averageSentenceCharacters: .nan),
            1.0, accuracy: 0.001)
        XCTAssertEqual(
            ListeningMode.focus.coachedRate(averageSentenceCharacters: 200),
            0.85, accuracy: 0.001)
        XCTAssertEqual(
            ListeningMode.focus.coachedRate(averageSentenceCharacters: 131),
            0.95, accuracy: 0.001)
        XCTAssertEqual(
            ListeningMode.focus.coachedRate(averageSentenceCharacters: 100),
            1.0, accuracy: 0.001)
        XCTAssertEqual(
            ListeningMode.focus.coachedRate(averageSentenceCharacters: 69),
            1.1, accuracy: 0.001)
        XCTAssertEqual(
            ListeningMode.flow.coachedRate(averageSentenceCharacters: 200),
            1.1, accuracy: 0.001)
        XCTAssertEqual(
            ListeningMode.sleep.coachedRate(averageSentenceCharacters: 69),
            1.0, accuracy: 0.001)
    }

    // MARK: - Streak day boundaries

    func testStreakDayKeyTimeZones() throws {
        // 2027-01-01 00:30 UTC is already Jan 1 in Kolkata and
        // still Dec 31 in New York: the streak day is local.
        let instant = Date(timeIntervalSince1970: 1_798_763_400)
        let kolkata = try XCTUnwrap(TimeZone(identifier: "Asia/Kolkata"))
        let newYork = try XCTUnwrap(TimeZone(identifier: "America/New_York"))
        XCTAssertEqual(
            ListeningStreakLogic.dayKey(for: instant, timeZone: kolkata),
            "2027-01-01")
        XCTAssertEqual(
            ListeningStreakLogic.dayKey(for: instant, timeZone: newYork),
            "2026-12-31")
    }

    func testStreakCountingAcrossDSTAndMissedDays() throws {
        let newYork = try XCTUnwrap(TimeZone(identifier: "America/New_York"))
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = newYork
        // US spring-forward 2026-03-08 (23-hour day).
        let march9 = try XCTUnwrap(calendar.date(from: DateComponents(
            year: 2026, month: 3, day: 9, hour: 12)))
        let days: Set<String> = [
            "2026-03-06", "2026-03-07", "2026-03-08", "2026-03-09",
        ]
        XCTAssertEqual(
            ListeningStreakLogic.currentStreak(
                days: days, now: march9, timeZone: newYork), 4)
        // Not yet listened today: streak through yesterday survives.
        XCTAssertEqual(
            ListeningStreakLogic.currentStreak(
                days: days.subtracting(["2026-03-09"]),
                now: march9, timeZone: newYork), 3)
        // A missed full day breaks it.
        XCTAssertEqual(
            ListeningStreakLogic.currentStreak(
                days: ["2026-03-06", "2026-03-07"],
                now: march9, timeZone: newYork), 0)
        XCTAssertEqual(
            ListeningStreakLogic.currentStreak(
                days: [], now: march9, timeZone: newYork), 0)
        // Fall-back (25-hour day) 2026-11-01.
        let november2 = try XCTUnwrap(calendar.date(from: DateComponents(
            year: 2026, month: 11, day: 2, hour: 12)))
        XCTAssertEqual(
            ListeningStreakLogic.currentStreak(
                days: ["2026-10-31", "2026-11-01", "2026-11-02"],
                now: november2, timeZone: newYork), 3)
    }

    func testStreakStoreSanitisation() {
        XCTAssertTrue(ListeningStreakLogic.isValidDayKey("2027-01-01"))
        XCTAssertFalse(ListeningStreakLogic.isValidDayKey("2027-02-30"))
        XCTAssertFalse(ListeningStreakLogic.isValidDayKey("2027-13-01"))
        XCTAssertFalse(ListeningStreakLogic.isValidDayKey("not-a-day"))
        XCTAssertFalse(ListeningStreakLogic.isValidDayKey("2027-1-1"))
        let sanitized = ListeningStreakLogic.sanitizedDays(
            ["2027-01-01", "2999-01-01", "garbage", "2026-12-31"],
            todayKey: "2027-01-01")
        XCTAssertEqual(sanitized, ["2027-01-01", "2026-12-31"])
        let seconds = ListeningStreakLogic.sanitizedSecondsByDay(
            ["2027-01-01": 600, "2026-12-31": .nan, "2999-01-01": 60,
             "2026-12-30": 999_999, "2026-12-29": -5],
            todayKey: "2027-01-01")
        XCTAssertEqual(seconds, ["2027-01-01": 600, "2026-12-30": 86_400])
        XCTAssertNil(ListeningStreakLogic.creditedSeconds(0))
        XCTAssertNil(ListeningStreakLogic.creditedSeconds(-1))
        XCTAssertNil(ListeningStreakLogic.creditedSeconds(.infinity))
        XCTAssertEqual(ListeningStreakLogic.creditedSeconds(600), 600)
        XCTAssertEqual(
            ListeningStreakLogic.creditedSeconds(50_000), 14_400)
    }

    @MainActor
    func testAppStateStreakIgnoresCorruptAndFutureStoredDays() {
        let defaults = UserDefaults.standard
        let oldDays = defaults.object(forKey: "listeningDays")
        let oldSeconds = defaults.object(forKey: "listeningSecondsByDay")
        defer {
            if let oldDays { defaults.set(oldDays, forKey: "listeningDays") }
            else { defaults.removeObject(forKey: "listeningDays") }
            if let oldSeconds {
                defaults.set(oldSeconds, forKey: "listeningSecondsByDay")
            } else {
                defaults.removeObject(forKey: "listeningSecondsByDay")
            }
        }
        let today = AppState.dayKey()
        // Calendar day, not -86_400s: DST days are 23/25h and a
        // fixed offset can land on the same local day.
        let yesterday = AppState.dayKey(
            for: Calendar.current.date(
                byAdding: .day, value: -1, to: Date()) ?? Date())
        defaults.set(
            [today, yesterday, "2999-01-01", "garbage"],
            forKey: "listeningDays")
        defaults.set(
            [today: 600.0, "2999-01-01": 600.0],
            forKey: "listeningSecondsByDay")
        let state = AppState()
        XCTAssertEqual(state.currentStreakDays, 2)
        XCTAssertFalse(state.listeningDays.contains("2999-01-01"))
        XCTAssertEqual(state.totalListeningMinutes, 10, accuracy: 0.001)
    }

    // MARK: - Language packs / compatibility / auto-play

    func testLanguagePackRowPolicy() {
        let downloaded: Set<SpeechLanguage> = [.english, .french]
        let active = LanguagePackPolicy.rowState(
            language: .english, active: .english,
            downloaded: downloaded, isBusy: false)
        XCTAssertTrue(active.isActive)
        XCTAssertFalse(active.showsUse)
        XCTAssertFalse(active.showsDownload)
        XCTAssertFalse(active.showsDelete) // English never deletable
        let french = LanguagePackPolicy.rowState(
            language: .french, active: .english,
            downloaded: downloaded, isBusy: false)
        XCTAssertTrue(french.showsUse)
        XCTAssertTrue(french.showsDelete)
        let german = LanguagePackPolicy.rowState(
            language: .german, active: .english,
            downloaded: downloaded, isBusy: false)
        XCTAssertTrue(german.showsDownload)
        XCTAssertFalse(german.showsDelete)
        // Active non-English pack cannot be deleted under the engine.
        let activeFrench = LanguagePackPolicy.rowState(
            language: .french, active: .french,
            downloaded: downloaded, isBusy: false)
        XCTAssertFalse(activeFrench.showsDelete)
        // Busy engine disables mutations.
        XCTAssertFalse(LanguagePackPolicy.rowState(
            language: .french, active: .english,
            downloaded: downloaded, isBusy: true).mutationsEnabled)
        XCTAssertEqual(
            LanguagePackPolicy.summary(
                active: .english, downloaded: downloaded),
            "English · 2/6")
    }

    func testSpeechLanguageDecodeFallbackAndLabels() throws {
        let decoder = JSONDecoder()
        XCTAssertEqual(
            try decoder.decode(
                SpeechLanguage.self, from: Data("\"fr\"".utf8)), .french)
        XCTAssertEqual(
            try decoder.decode(
                SpeechLanguage.self, from: Data("\"xx\"".utf8)), .english)
        XCTAssertEqual(SpeechLanguage.allCases.count, 6)
        for language in SpeechLanguage.allCases {
            XCTAssertFalse(language.displayName.isEmpty)
            XCTAssertFalse(language.nativeName.isEmpty)
            XCTAssertEqual(language.codeBadge, language.rawValue.uppercased())
            XCTAssertTrue(language.approximateMB > 0)
            XCTAssertTrue(language.sizeLabel.hasPrefix("~"))
        }
    }

    func testModelPackLogicCompatibilityAndCompleteness() {
        // Background CPU wins over compatibility mode.
        XCTAssertEqual(
            ModelPackLogic.computeChoice(
                backgroundCPUMode: true, compatibilityMode: true),
            .cpuOnly)
        XCTAssertEqual(
            ModelPackLogic.computeChoice(
                backgroundCPUMode: true, compatibilityMode: false),
            .cpuOnly)
        XCTAssertEqual(
            ModelPackLogic.computeChoice(
                backgroundCPUMode: false, compatibilityMode: true),
            .avoidNeuralEngine)
        XCTAssertEqual(
            ModelPackLogic.computeChoice(
                backgroundCPUMode: false, compatibilityMode: false),
            .standard)
        // Cache keys: English legacy key, others suffixed, all unique.
        XCTAssertEqual(
            ModelPackLogic.cacheRootKey(
                precisionRawValue: "fp16", language: .english),
            "cachedModelRoot_fp16")
        XCTAssertEqual(
            ModelPackLogic.cacheRootKey(
                precisionRawValue: "int8", language: .french),
            "cachedModelRoot_int8_fr")
        var keys = Set<String>()
        for precision in ["int8", "fp16"] {
            for language in SpeechLanguage.allCases {
                keys.insert(ModelPackLogic.cacheRootKey(
                    precisionRawValue: precision, language: language))
            }
        }
        XCTAssertEqual(keys.count, 12)
        XCTAssertEqual(
            ModelPackLogic.markerFilename(precisionRawValue: "int8"),
            "flowlm_stepv2.mlmodelc")
        XCTAssertEqual(
            ModelPackLogic.markerFilename(precisionRawValue: "fp16"),
            "flowlm_step.mlmodelc")
        // Completeness boundaries.
        XCTAssertFalse(ModelPackLogic.isPackComplete(
            markerExists: false, fileCount: 100, totalBytes: 900_000_000))
        XCTAssertFalse(ModelPackLogic.isPackComplete(
            markerExists: true, fileCount: 2, totalBytes: 900_000_000))
        XCTAssertFalse(ModelPackLogic.isPackComplete(
            markerExists: true, fileCount: 3, totalBytes: 199_999_999))
        XCTAssertTrue(ModelPackLogic.isPackComplete(
            markerExists: true, fileCount: 3, totalBytes: 200_000_000))
        // Storage preflight: unknown free space does not block.
        XCTAssertTrue(ModelPackLogic.hasSufficientStorage(
            freeBytes: nil, approximateMB: 767))
        XCTAssertFalse(ModelPackLogic.hasSufficientStorage(
            freeBytes: 100_000_000, approximateMB: 767))
        XCTAssertTrue(ModelPackLogic.hasSufficientStorage(
            freeBytes: 967_000_000, approximateMB: 767))
        // Pack-deletion path guard rejects outside paths.
        XCTAssertFalse(TTSEngine.isSafeModelPackPath("/etc/passwd"))
        XCTAssertFalse(TTSEngine.isSafeModelPackPath("relative/pocket-tts"))
    }

    func testAutoAdvancePolicySelection() {
        let collection = UUID()
        let finished = clip(collectionID: collection)
        let otherCollection = clip(collectionID: UUID())
        let sameCollection = clip(collectionID: collection)
        let completed = clip(completed: true, collectionID: collection)
        let clips = [finished, completed, otherCollection, sameCollection]
        // Disabled: never advance.
        XCTAssertNil(AutoAdvancePolicy.nextClip(
            clips: clips, finishedClipID: finished.id,
            convertingIDs: [], enabled: false))
        // Prefers unfinished same-collection clip.
        XCTAssertEqual(
            AutoAdvancePolicy.nextClip(
                clips: clips, finishedClipID: finished.id,
                convertingIDs: [], enabled: true)?.id,
            sameCollection.id)
        // Converting clips are skipped.
        XCTAssertEqual(
            AutoAdvancePolicy.nextClip(
                clips: clips, finishedClipID: finished.id,
                convertingIDs: [sameCollection.id], enabled: true)?.id,
            otherCollection.id)
        // No finished clip: first unfinished.
        XCTAssertEqual(
            AutoAdvancePolicy.nextClip(
                clips: clips, finishedClipID: nil,
                convertingIDs: [], enabled: true)?.id,
            finished.id)
        // Everything completed / empty: nil.
        XCTAssertNil(AutoAdvancePolicy.nextClip(
            clips: [completed], finishedClipID: nil,
            convertingIDs: [], enabled: true))
        XCTAssertNil(AutoAdvancePolicy.nextClip(
            clips: [], finishedClipID: nil,
            convertingIDs: [], enabled: true))
    }
}
