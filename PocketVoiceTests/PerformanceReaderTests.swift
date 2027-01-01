import XCTest
@testable import PocketVoice

/// Performance-area C (reader/player) equivalence tests.
///
/// Every optimisation here replaces a scan/computation with an
/// incremental or batched form; these tests pin the new form to
/// the old one's results so speed cannot change behaviour:
/// buffered-ahead run sums, ready/current-settings counters,
/// offline audio fractions, preload-token invalidation, and the
/// WAV codec's exact bytes/samples.
final class PerformanceReaderTests: XCTestCase {

    private func settings(voiceIndex: Int = 0) -> LiveReaderSettings {
        LiveReaderSettings(
            voice: PresetVoices.all[voiceIndex],
            secondVoice: PresetVoices.all[1],
            controls: VoiceControls(speed: 1.0, pitchSemitones: 0),
            expressiveness: .natural,
            dialogue: false
        )
    }

    /// Deterministic LCG so the randomised equivalence walks are
    /// reproducible in CI.
    private struct LCG {
        var state: UInt64
        mutating func next(_ bound: Int) -> Int {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return Int((state >> 33) % UInt64(bound))
        }
    }

    // MARK: - ReadySentenceIndex vs naive scans

    @MainActor
    func testReadyIndexMatchesNaiveScansUnderRandomMutations() {
        let count = 40
        var rng = LCG(state: 0x5EED)
        var index = LiveReaderPlayer.ReadySentenceIndex()
        // Naive model: the authoritative arrays the old scans read.
        var durations: [Double?] = Array(repeating: nil, count: count)
        var hasFile: [Bool] = Array(repeating: false, count: count)
        var versions: [Int?] = Array(repeating: nil, count: count)
        var settingsVersion = 0
        index.rebuild(
            count: count, states: [:], fileIndices: [],
            versions: [:], settingsVersion: 0)

        func assertEquivalent(_ step: Int) {
            let naiveReady = durations.compactMap { $0 }.count
            XCTAssertEqual(index.readyCount, naiveReady, "step \(step)")
            let naiveCurrent = (0..<count).filter {
                durations[$0] != nil && versions[$0] == settingsVersion
            }.count
            XCTAssertEqual(
                index.currentSettingsReadyCount, naiveCurrent,
                "step \(step)")
            for start in [0, 1, 7, 19, 39, 40] {
                for position in [0.0, 0.25, 3.0] {
                    var total = 0.0
                    var i = start
                    while i < count, let d = durations[i], hasFile[i] {
                        total += d
                        i += 1
                    }
                    let naive = max(0, total - position)
                    XCTAssertEqual(
                        index.bufferedSeconds(from: start, position: position),
                        naive, accuracy: 1e-9,
                        "step \(step) start \(start) position \(position)")
                }
            }
        }

        assertEquivalent(-1)
        for step in 0..<600 {
            let i = rng.next(count)
            switch rng.next(6) {
            case 0:
                let duration = [0.0, 0.5, 1.0, 2.25, 7.5][rng.next(5)]
                durations[i] = duration
                index.setState(.ready(duration: duration), for: i)
            case 1:
                durations[i] = nil
                let nonReady: [LiveReaderPlayer.SentenceState] =
                    [.pending, .generating, .failed]
                index.setState(nonReady[rng.next(3)], for: i)
            case 2:
                hasFile[i] = rng.next(2) == 0
                index.setHasFile(hasFile[i], for: i)
            case 3:
                let versionChoices: [Int?] = [nil, 0, 1, 2]
                versions[i] = versionChoices[rng.next(4)]
                index.setVersion(versions[i], for: i)
            case 4:
                settingsVersion = rng.next(3)
                index.setSettingsVersion(settingsVersion)
            default:
                // No-op repeat of the current state must not drift.
                if let duration = durations[i] {
                    index.setState(.ready(duration: duration), for: i)
                } else {
                    index.setState(.pending, for: i)
                }
            }
            assertEquivalent(step)
        }
    }

    @MainActor
    func testReadyIndexRebuildMatchesPointUpdates() {
        var states: [Int: LiveReaderPlayer.SentenceState] = [:]
        var files: Set<Int> = []
        var versions: [Int: Int] = [:]
        for i in 0..<10 where i % 2 == 0 {
            states[i] = .ready(duration: Double(i) + 0.5)
            versions[i] = i % 4 == 0 ? 3 : 2
            if i != 4 { files.insert(i) }
        }
        var rebuilt = LiveReaderPlayer.ReadySentenceIndex()
        rebuilt.rebuild(
            count: 10, states: states, fileIndices: files,
            versions: versions, settingsVersion: 3)
        XCTAssertEqual(rebuilt.readyCount, 5)
        XCTAssertEqual(rebuilt.currentSettingsReadyCount, 3)
        // Run from 0: sentence 0 ready+file (0.5), sentence 1 not
        // ready, so the run stops immediately.
        XCTAssertEqual(
            rebuilt.bufferedSeconds(from: 0, position: 0), 0.5,
            accuracy: 1e-9)
        // Sentence 4 is ready without a file: no buffer.
        XCTAssertEqual(rebuilt.bufferedSeconds(from: 4, position: 0), 0)
        XCTAssertEqual(rebuilt.bufferedSeconds(from: 10, position: 0), 0)
        XCTAssertEqual(rebuilt.bufferedSeconds(from: -1, position: 0), 0)
    }

    // MARK: - Player counters through real invalidation paths

    @MainActor
    func testPlayerCountersSurviveVoiceChangeAndSeek() {
        let player = LiveReaderPlayer()
        player.configureLiveSessionForTesting(
            text: "First sentence here. Second sentence here. Third sentence here.",
            settings: settings(), currentIndex: 0)
        let file = URL(fileURLWithPath: "/tmp/perf-reader-sentence.wav")
        for i in 0..<3 { player.setSentenceFileForTesting(index: i, url: file) }
        XCTAssertEqual(player.generatedCount, 3)
        XCTAssertTrue(player.allGenerated)
        XCTAssertTrue(player.allGeneratedWithCurrentSettings)
        // Three ready 1 s sentences with files, position 0.
        XCTAssertEqual(player.bufferedAheadSeconds, 3, accuracy: 1e-9)

        // Voice change: heard current sentence keeps old audio,
        // unplayed lookahead invalidates (unplayed-only invariant).
        player.applySettings(settings(voiceIndex: 1))
        XCTAssertEqual(player.generatedCount, 1)
        XCTAssertFalse(player.allGenerated)
        XCTAssertFalse(player.allGeneratedWithCurrentSettings)
        XCTAssertEqual(player.readyIndexForTesting.readyCount, 1)
        XCTAssertEqual(
            player.readyIndexForTesting.currentSettingsReadyCount, 0)
        XCTAssertEqual(player.bufferedAheadSeconds, 1, accuracy: 1e-9)

        // Seek into an invalidated sentence: no buffer there.
        player.seek(toSentence: 1, autoplay: false)
        XCTAssertEqual(player.bufferedAheadSeconds, 0, accuracy: 1e-9)
        XCTAssertEqual(player.generatedCount, 1)
    }

    @MainActor
    func testPlayerCountersSurvivePronunciationInvalidation() {
        let player = LiveReaderPlayer()
        player.configureLiveSessionForTesting(
            text: "First sentence here. Second sentence here. Third sentence here.",
            settings: settings(), currentIndex: 0)
        let file = URL(fileURLWithPath: "/tmp/perf-reader-sentence.wav")
        for i in 0..<3 { player.setSentenceFileForTesting(index: i, url: file) }
        let invalidated = player.invalidateUnplayedSentences(
            containingWords: ["Second"])
        XCTAssertEqual(invalidated, [1])
        XCTAssertEqual(player.generatedCount, 2)
        // Run stops at the invalidated sentence.
        XCTAssertEqual(player.bufferedAheadSeconds, 1, accuracy: 1e-9)
        XCTAssertFalse(player.allGeneratedWithCurrentSettings)
    }

    // MARK: - Preload token invalidation

    @MainActor
    func testPreloadTokenChangesOnSeekAndVoiceChange() {
        let player = LiveReaderPlayer()
        player.configureLiveSessionForTesting(
            text: "First sentence here. Second sentence here. Third sentence here.",
            settings: settings(), currentIndex: 0)
        let file = URL(fileURLWithPath: "/tmp/perf-reader-sentence.wav")
        player.setSentenceFileForTesting(index: 1, url: file)
        let before = player.preloadTokenForTesting(index: 1)
        XCTAssertNotNil(before)

        // Seek bumps the session token: a decode from before the
        // seek can never be used after it.
        player.seek(toSentence: 1, autoplay: false)
        let afterSeek = player.preloadTokenForTesting(index: 1)
        XCTAssertNotNil(afterSeek)
        XCTAssertNotEqual(before, afterSeek)

        // Voice change invalidates the unplayed sentence entirely:
        // no token, so no preload can be taken for it.
        player.applySettings(settings(voiceIndex: 1))
        XCTAssertNil(player.preloadTokenForTesting(index: 2))
    }

    func testPreloadTokenEqualityPinsEveryField() {
        let base = LiveReaderPlayer.PreloadedSentenceToken(
            sessionToken: 1, index: 2,
            fileURL: URL(fileURLWithPath: "/tmp/a.wav"),
            settingsVersion: 3, sentenceVersion: 3,
            sentenceGenerationToken: 4, readyDuration: 1.5)
        var variants: [LiveReaderPlayer.PreloadedSentenceToken] = []
        var v = base; v.sessionToken = 2; variants.append(v)
        v = base; v.index = 3; variants.append(v)
        v = base; v.fileURL = URL(fileURLWithPath: "/tmp/b.wav"); variants.append(v)
        v = base; v.settingsVersion = 4; variants.append(v)
        v = base; v.sentenceVersion = nil; variants.append(v)
        v = base; v.sentenceVersion = 2; variants.append(v)
        v = base; v.sentenceGenerationToken = 5; variants.append(v)
        v = base; v.readyDuration = 1.6; variants.append(v)
        for variant in variants {
            XCTAssertNotEqual(base, variant)
        }
        XCTAssertEqual(base, base)
    }

    // MARK: - Offline audio fractions: batch == per-sentence

    func testAudioFractionsBatchMatchesSingleForm() {
        func sentence(_ id: Int, _ text: String, _ paragraph: Int)
            -> LiveReaderPlayer.Sentence {
            LiveReaderPlayer.Sentence(
                id: id, text: text, paragraphIndex: paragraph,
                blockKind: .paragraph, estimatedDuration: 1)
        }
        let sentences = [
            sentence(0, "Alpha one.", 0),
            sentence(1, "Alpha two is longer.", 0),
            sentence(2, "Beta one.", 1),
            sentence(3, "Gamma has no timing.", 2),
            sentence(4, "Beta two.", 1),
            sentence(5, "", 3),
        ]
        let timingSets: [[ParagraphTiming]?] = [
            nil,
            [],
            [ParagraphTiming(paragraphIndex: 0, startFraction: 0.1, endFraction: 0.4),
             ParagraphTiming(paragraphIndex: 1, startFraction: 0.4, endFraction: 0.9),
             // Duplicate paragraph: first timing wins.
             ParagraphTiming(paragraphIndex: 1, startFraction: 0.0, endFraction: 1.0)],
            [ParagraphTiming(paragraphIndex: 3, startFraction: 0.9, endFraction: 1.0)],
        ]
        for timings in timingSets {
            let batch = LiveReaderPlayer.audioFractions(
                in: sentences, paragraphTimings: timings)
            XCTAssertEqual(batch.count, sentences.count)
            for i in sentences.indices {
                XCTAssertEqual(
                    batch[i],
                    LiveReaderPlayer.audioFraction(
                        forSentenceIndex: i, in: sentences,
                        paragraphTimings: timings),
                    "index \(i) timings \(String(describing: timings))")
            }
        }
        XCTAssertEqual(
            LiveReaderPlayer.audioFractions(in: [], paragraphTimings: nil), [])
    }

    // MARK: - WAV codec exactness (pointer-loop rewrite)

    func testEncodeWAVBytesAreExact() {
        // Peak 1.0 > 0.99, so gain is 0.99; values truncate
        // toward zero after scaling by 32_767.
        let data = VoiceAudioProcessor.encodeWAV(
            samples: [0, 0.5, -0.5, 1, -1, .nan, .infinity],
            sampleRate: 24_000)
        XCTAssertEqual(data.count, 44 + 7 * 2)
        XCTAssertEqual(String(decoding: data[0..<4], as: UTF8.self), "RIFF")
        XCTAssertEqual(String(decoding: data[36..<40], as: UTF8.self), "data")
        let pcm: [Int16] = (0..<7).map { i in
            let lo = UInt16(data[44 + i * 2])
            let hi = UInt16(data[44 + i * 2 + 1]) << 8
            return Int16(bitPattern: lo | hi)
        }
        XCTAssertEqual(pcm, [0, 16219, -16219, 32439, -32439, 0, 0])
    }

    func testDecodeWAVMonoAndStereoMixdown() {
        let encoded = VoiceAudioProcessor.encodeWAV(
            samples: [0.25, -0.25, 0], sampleRate: 24_000)
        let decoded = VoiceAudioProcessor.decodeWAV(encoded)
        XCTAssertEqual(decoded?.sampleRate, 24_000)
        XCTAssertEqual(decoded?.samples.count, 3)
        XCTAssertEqual(decoded?.samples[0] ?? 0, 0.25, accuracy: 0.001)
        XCTAssertEqual(decoded?.samples[1] ?? 0, -0.25, accuracy: 0.001)

        // Hand-built stereo WAV: frames (32767, -32767) and
        // (16384, 16384) mix down to 0 and 16384/32767.
        var wav = Data()
        func append32(_ value: UInt32) {
            var little = value.littleEndian
            withUnsafeBytes(of: &little) { wav.append(contentsOf: $0) }
        }
        func append16(_ value: UInt16) {
            var little = value.littleEndian
            withUnsafeBytes(of: &little) { wav.append(contentsOf: $0) }
        }
        wav.append(Data("RIFF".utf8)); append32(36 + 8)
        wav.append(Data("WAVEfmt ".utf8)); append32(16)
        append16(1); append16(2); append32(24_000); append32(24_000 * 4)
        append16(4); append16(16)
        wav.append(Data("data".utf8)); append32(8)
        for sample: Int16 in [32767, -32767, 16384, 16384] {
            append16(UInt16(bitPattern: sample))
        }
        let stereo = VoiceAudioProcessor.decodeWAV(wav)
        XCTAssertEqual(stereo?.samples.count, 2)
        XCTAssertEqual(stereo?.samples[0] ?? 1, 0, accuracy: 1e-6)
        XCTAssertEqual(
            stereo?.samples[1] ?? 0, Float(16384) / 32767, accuracy: 1e-6)
        XCTAssertNil(VoiceAudioProcessor.decodeWAV(Data([1, 2, 3])))
    }
}
