import AVFoundation
import XCTest
@testable import PocketVoice

final class AudioProcessingTests: XCTestCase {
    /// Area 6 / P1-4 quarantine, single signal everywhere: the 4 AVAsset
    /// codec tests below skip ONLY when the runner sets
    /// POCKETVOICE_HEADLESS_CODEC_SKIP=1 (Codemagic headless CoreAudio HAL
    /// errors 2003332927 / 268451843; Codemagic passes it as
    /// TEST_RUNNER_POCKETVOICE_HEADLESS_CODEC_SKIP=1). GitHub Actions and
    /// local Xcode do not set it, so the tests run there. Quarantined
    /// 2026-12-31 (audit Area 6, P1-4); review/remove by 2027-01-31 or
    /// when Codemagic runs them green. No skip-by-name list in CI YAML:
    /// renaming a test can no longer silently un-skip or break the skip.
    private func skipIfHeadlessCodecEnvironment() throws {
        try XCTSkipIf(
            ProcessInfo.processInfo.environment["POCKETVOICE_HEADLESS_CODEC_SKIP"] == "1",
            "Headless CoreAudio HAL quarantine (Area 6 P1-4, review by 2027-01-31)"
        )
    }

    private func makePCM16WAV(samples: [Int16], sampleRate: Int = 24_000) -> Data {
        let channels: UInt16 = 1
        let bitsPerSample: UInt16 = 16
        let byteRate = UInt32(sampleRate * Int(channels) * 2)
        let blockAlign = UInt16(channels * 2)
        let dataSize = UInt32(samples.count * 2)
        let riffSize = UInt32(36 + samples.count * 2)

        var data = Data(capacity: 44 + samples.count * 2)
        func appendU16(_ v: UInt16) {
            data.append(UInt8(v & 0xFF))
            data.append(UInt8((v >> 8) & 0xFF))
        }
        func appendU32(_ v: UInt32) {
            for shift in [0, 8, 16, 24] {
                data.append(UInt8((v >> shift) & 0xFF))
            }
        }
        data.append(Data("RIFF".utf8)); appendU32(riffSize)
        data.append(Data("WAVEfmt ".utf8)); appendU32(16); appendU16(1); appendU16(channels)
        appendU32(UInt32(sampleRate)); appendU32(byteRate)
        appendU16(blockAlign); appendU16(bitsPerSample)
        data.append(Data("data".utf8)); appendU32(dataSize)
        for s in samples {
            appendU16(UInt16(bitPattern: s))
        }
        return data
    }

    private func peakAmplitude(of wav: Data) -> Float {
        guard wav.count > 44 else { return 0 }
        var peak: Int = 0
        var i = 44
        while i + 1 < wav.count {
            let sample = Int16(bitPattern: UInt16(wav[i]) | (UInt16(wav[i + 1]) << 8))
            peak = max(peak, abs(Int(sample)))
            i += 2
        }
        return Float(peak) / 32_767.0
    }

    func testProcessedWAVTrimsSilenceAndNormalizesPeak() {
        let rate = 24_000
        let silence = [Int16](repeating: 0, count: rate / 2) // 0.5s each end
        let tone = (0..<(rate / 2)).map { idx -> Int16 in
            let s = sin(2.0 * Double.pi * 440.0 * Double(idx) / Double(rate))
            return Int16(s * 10_000.0)
        }
        let raw = makePCM16WAV(samples: silence + tone + silence, sampleRate: rate)
        let processed = AudioProcessing.processedWAV(raw, polish: .off)

        let rawDuration = WAVStitcher.duration(of: raw) ?? 0
        let processedDuration = WAVStitcher.duration(of: processed) ?? 0
        XCTAssertEqual(rawDuration, 1.5, accuracy: 0.01)
        // Trimmed 0.5s tone + 80 ms head + 80 ms tail ≈ 0.66s
        XCTAssertEqual(processedDuration, 0.66, accuracy: 0.03)
        // Gain is capped at +6 dB (2x) so a quiet take's hiss is not
        // amplified with the speech: this 10_000/32_767 ≈ 0.305-peak
        // tone lands at ≈0.61, not the -1 dBFS (0.891) target, which
        // would need ≈2.9x gain.
        XCTAssertEqual(peakAmplitude(of: processed), 0.61, accuracy: 0.02)

        // A louder take that reaches the target within the cap still
        // peak-normalises to -1 dBFS: 20_000/32_767 ≈ 0.61 peak needs
        // only ≈1.46x gain.
        let loudTone = (0..<(rate / 2)).map { idx -> Int16 in
            let s = sin(2.0 * Double.pi * 440.0 * Double(idx) / Double(rate))
            return Int16(s * 20_000.0)
        }
        let loudRaw = makePCM16WAV(samples: silence + loudTone + silence, sampleRate: rate)
        let loudProcessed = AudioProcessing.processedWAV(loudRaw, polish: .off)
        XCTAssertEqual(peakAmplitude(of: loudProcessed), 0.891, accuracy: 0.02)
    }

    func testProcessedWAVPassesThroughInvalidAndSilentData() {
        let garbage = Data("not-a-wav".utf8)
        XCTAssertEqual(AudioProcessing.processedWAV(garbage, polish: .natural), garbage)

        let silent = makePCM16WAV(samples: [Int16](repeating: 0, count: 4_800))
        XCTAssertEqual(AudioProcessing.processedWAV(silent, polish: .warm), silent)
    }

    func testWAVStitcherDurationAndConcatenation() throws {
        let a = makePCM16WAV(samples: [Int16](repeating: 500, count: 12_000), sampleRate: 24_000)
        let b = makePCM16WAV(samples: [Int16](repeating: 500, count: 24_000), sampleRate: 24_000)
        let stitched = try XCTUnwrap(WAVStitcher.stitch([a, b]))
        XCTAssertEqual(WAVStitcher.duration(of: stitched) ?? 0, 1.5, accuracy: 0.001)

        let tempURL = FileManager.default.temporaryDirectory.appendingPathComponent("test-\(UUID().uuidString).wav")
        try stitched.write(to: tempURL)
        defer { try? FileManager.default.removeItem(at: tempURL) }
        XCTAssertEqual(WAVStitcher.duration(ofFileAt: tempURL) ?? 0, 1.5, accuracy: 0.001)

        let mismatched = makePCM16WAV(samples: [Int16](repeating: 500, count: 8_000), sampleRate: 16_000)
        XCTAssertNil(WAVStitcher.stitch([a, mismatched]))
    }

    func testTextChunkerRespectsMaxLengthAndAbbreviations() {
        let word = "pocketvoice"
        let longSentence = Array(repeating: word, count: 60).joined(separator: " ") + "."
        let chunks = TextChunker.chunks(from: "Dr. Smith paused. \(longSentence)")
        XCTAssertGreaterThanOrEqual(chunks.count, 2)
        for chunk in chunks {
            XCTAssertLessThanOrEqual(chunk.count, TextChunker.maxChunkCharacters)
        }
        XCTAssertTrue(chunks.first?.contains("Dr. Smith paused.") ?? false)
    }

    @MainActor
    func testInferenceGateSerializesAndRespectsCancellation() async throws {
        let engine = TTSEngine()
        var order: [String] = []
        let firstStarted = expectation(description: "first started")
        var releaseFirst: CheckedContinuation<Void, Never>?

        let first = Task { @MainActor in
            try await engine.withInferenceGate {
                order.append("first-start")
                firstStarted.fulfill()
                await withCheckedContinuation { continuation in
                    releaseFirst = continuation
                }
                order.append("first-end")
                return 1
            }
        }

        await fulfillment(of: [firstStarted], timeout: 10.0)

        let second = Task { @MainActor in
            try await engine.withInferenceGate {
                order.append("second")
                return 2
            }
        }
        let third = Task { @MainActor in
            try await engine.withInferenceGate {
                order.append("third")
                return 3
            }
        }

        // Wait until both queued tasks are actually parked on the gate
        // (yield-counting raced under load: Area 6 P2-2). Poll the
        // observable count with a deadline instead; it includes the
        // current holder, so first+second+third == 3.
        let deadline = Date().addingTimeInterval(10)
        while engine.activeForegroundWaiters < 3, Date() < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(engine.activeForegroundWaiters, 3,
                       "second+third tasks never queued on the inference gate")
        second.cancel()
        releaseFirst?.resume()

        let firstValue = try await first.value
        let thirdValue = try await third.value
        XCTAssertEqual(firstValue, 1)
        XCTAssertEqual(thirdValue, 3)
        do {
            _ = try await second.value
            XCTFail("Expected cancelled task to throw CancellationError")
        } catch is CancellationError {
            // Expected
        }
        XCTAssertEqual(order, ["first-start", "first-end", "third"])
    }

    func testStallClockUsesMonotonicTime() {
        let clock = StallClock()
        let initial = clock.snapshot()
        XCTAssertFalse(initial.sawFrame)
        XCTAssertTrue(initial.idleSeconds.isFinite)
        XCTAssertGreaterThanOrEqual(initial.idleSeconds, 0)
        XCTAssertFalse(clock.wasTripped)

        clock.recordFrame()
        let afterFrame = clock.snapshot()
        XCTAssertTrue(afterFrame.sawFrame)
        XCTAssertTrue(afterFrame.idleSeconds.isFinite)
        XCTAssertGreaterThanOrEqual(afterFrame.idleSeconds, 0)

        clock.markTripped()
        XCTAssertTrue(clock.wasTripped)
    }

    @MainActor
    func testLiveReaderUnspeakableSentencesProduceSilence() {
        XCTAssertEqual(LiveReaderPlayer.silenceDurationIfUnspeakable(sentenceText: "[pause 2s]"), 2.0)
        XCTAssertEqual(LiveReaderPlayer.silenceDurationIfUnspeakable(sentenceText: "..."), 0.25)
        XCTAssertEqual(LiveReaderPlayer.silenceDurationIfUnspeakable(sentenceText: "***"), 0.25)
        XCTAssertNil(LiveReaderPlayer.silenceDurationIfUnspeakable(sentenceText: "Hello world."))
        XCTAssertNil(LiveReaderPlayer.silenceDurationIfUnspeakable(sentenceText: "$50"))
    }

    @MainActor
    func testLiveReaderPauseAndStopResetState() {
        let reader = LiveReaderPlayer()
        XCTAssertNil(reader.activeCacheDirectoryURL)
        reader.pause()
        XCTAssertFalse(reader.isPlaying)
        XCTAssertFalse(reader.isBuffering)
        reader.stop()
        XCTAssertNil(reader.activeCacheDirectoryURL)
        XCTAssertTrue(reader.sentences.isEmpty)
        XCTAssertFalse(reader.isPlaying)
        XCTAssertFalse(reader.isBuffering)
    }

    func testExportM4AWithTmpM4AStagingSuffix() async throws {
        try skipIfHeadlessCodecEnvironment()
        let rate = 24_000
        let tone = (0..<(rate / 2)).map { idx -> Int16 in
            let s = sin(2.0 * Double.pi * 440.0 * Double(idx) / Double(rate))
            return Int16(s * 10_000.0)
        }
        let wav = makePCM16WAV(samples: tone, sampleRate: rate)
        let dir = FileManager.default.temporaryDirectory
        let source = dir.appendingPathComponent("export-src-\(UUID().uuidString).wav")
        let destination = dir.appendingPathComponent(".\(UUID().uuidString).tmp.m4a")
        defer {
            try? FileManager.default.removeItem(at: source)
            try? FileManager.default.removeItem(at: destination)
        }
        try wav.write(to: source)
        try await AudioProcessing.exportM4A(from: source, to: destination)
        let attrs = try FileManager.default.attributesOfItem(atPath: destination.path)
        let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        XCTAssertGreaterThan(size, 0)
    }

    func testExportM4APreservesCloneDisclosureMetadata() async throws {
        try skipIfHeadlessCodecEnvironment()
        let rate = 24_000
        let tone = (0..<(rate / 2)).map { idx -> Int16 in
            let s = sin(2.0 * Double.pi * 440.0 * Double(idx) / Double(rate))
            return Int16(s * 10_000.0)
        }
        let wav = makePCM16WAV(samples: tone, sampleRate: rate)
        let dir = FileManager.default.temporaryDirectory
        let source = dir.appendingPathComponent("export-meta-src-\(UUID().uuidString).wav")
        let destination = dir.appendingPathComponent("export-meta-dst-\(UUID().uuidString).m4a")
        defer {
            try? FileManager.default.removeItem(at: source)
            try? FileManager.default.removeItem(at: destination)
        }
        try wav.write(to: source)
        try await AudioProcessing.exportM4A(from: source, to: destination, disclosureVoiceName: "My Clone")
        let asset = AVURLAsset(url: destination)
        let items = try await asset.load(.commonMetadata) + (try await asset.load(.metadata))
        var values: [String] = []
        for item in items {
            if let value = try? await item.load(.stringValue) {
                values.append(value)
            }
        }
        let combined = values.joined(separator: " ")
        XCTAssertTrue(combined.contains("Pocket Reader"), "Expected M4A metadata to contain Pocket Reader, got: \(combined)")
        XCTAssertTrue(combined.contains("My Clone"), "Expected M4A metadata to contain clone voice name, got: \(combined)")
    }

    func testCloneSafetyDisclosureUsesPocketReaderAndIsIdempotent() {
        let rate = 24_000
        let tone = (0..<(rate / 4)).map { idx -> Int16 in
            Int16(sin(2.0 * Double.pi * 440.0 * Double(idx) / Double(rate)) * 8_000.0)
        }
        let raw = makePCM16WAV(samples: tone, sampleRate: rate)
        let disclosed = CloneSafety.addingDisclosure(to: raw, voiceName: "My Clone")
        let disclosedText = String(bytes: disclosed, encoding: .isoLatin1) ?? ""
        XCTAssertTrue(disclosedText.contains("Pocket Reader"))
        XCTAssertTrue(disclosedText.contains("My Clone"))
        XCTAssertFalse(disclosedText.contains("PocketVoice"))
        XCTAssertEqual(CloneSafety.addingDisclosure(to: disclosed, voiceName: "My Clone"), disclosed)
    }

    func testCloneSafetyWaveformEnvelopeAndBestCleanWindow() throws {
        let rate = 24_000
        // 0–4 s silence, 4–8 s heavily clipped square wave, 8–18 s clean speech-level tone
        let silence = [Int16](repeating: 0, count: rate * 4)
        let clipped = (0..<(rate * 4)).map { idx -> Int16 in
            (idx / 24) % 2 == 0 ? Int16.max : Int16.min + 1
        }
        let clean = (0..<(rate * 10)).map { idx -> Int16 in
            let envelope = 0.75 + 0.25 * sin(2.0 * Double.pi * 3.0 * Double(idx) / Double(rate))
            let s = sin(2.0 * Double.pi * 220.0 * Double(idx) / Double(rate)) * envelope
            return Int16(s * 10_000.0)
        }
        let wav = makePCM16WAV(samples: silence + clipped + clean, sampleRate: rate)
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("clone-best-\(UUID().uuidString).wav")
        try wav.write(to: tempURL)
        defer { try? FileManager.default.removeItem(at: tempURL) }

        let envelope = CloneSafety.waveformEnvelope(url: tempURL, bins: 64)
        XCTAssertEqual(envelope.count, 64)

        let best = try XCTUnwrap(CloneSafety.bestCleanWindow(url: tempURL, windowSeconds: 10, stepSeconds: 0.5))
        XCTAssertGreaterThanOrEqual(best.startSeconds, 7.5)
        XCTAssertTrue(best.report.isUsable)
        XCTAssertLessThan(best.report.clippingFraction, 0.01)
    }

    func testCloneSafetyExtractMono24kWAVAndSliceWAV() async throws {
        try skipIfHeadlessCodecEnvironment()
        let sourceRate = 44_100
        let tone = (0..<(sourceRate * 12)).map { idx -> Int16 in
            Int16(sin(2.0 * Double.pi * 330.0 * Double(idx) / Double(sourceRate)) * 9_000.0)
        }
        let wav = makePCM16WAV(samples: tone, sampleRate: sourceRate)
        let dir = FileManager.default.temporaryDirectory
        let sourceURL = dir.appendingPathComponent("clone-src-\(UUID().uuidString).wav")
        let extractedURL = dir.appendingPathComponent("clone-ext-\(UUID().uuidString).wav")
        let slicedURL = dir.appendingPathComponent("clone-slice-\(UUID().uuidString).wav")
        defer {
            try? FileManager.default.removeItem(at: sourceURL)
            try? FileManager.default.removeItem(at: extractedURL)
            try? FileManager.default.removeItem(at: slicedURL)
        }
        try wav.write(to: sourceURL)

        let extractedDuration = try await CloneSafety.extractMono24kWAV(from: sourceURL, to: extractedURL)
        XCTAssertEqual(extractedDuration, 12.0, accuracy: 0.15)

        let slicedDuration = try CloneSafety.sliceWAV(
            sourceURL: extractedURL,
            destinationURL: slicedURL,
            startSeconds: 2.0,
            durationSeconds: 5.0
        )
        XCTAssertEqual(slicedDuration, 5.0, accuracy: 0.05)
        XCTAssertEqual(WAVStitcher.duration(ofFileAt: slicedURL) ?? 0, 5.0, accuracy: 0.05)
    }

    /// Chapter title extraction. AVFoundation chapter groups do NOT
    /// necessarily carry .commonIdentifierTitle items: WWDC 2014
    /// (session 505) states chapterMetadataGroups contain items with
    /// identifier QuickTimeUserDataChapter. Filtering only on
    /// .commonIdentifierTitle returned [] on CI for both tx3g and
    /// QuickTime-text chapter tracks while groups/locale/count were
    /// correct. Accept the chapter identifier, the common identifier,
    /// or the common key, and dump every item on failure.
    private func chapterTitles(
        from groups: [AVTimedMetadataGroup]
    ) async -> (titles: [String], diagnostics: String) {
        var titles: [String] = []
        var diagnostics: [String] = []
        for group in groups {
            var groupTitle: String?
            for item in group.items {
                let value = try? await item.load(.stringValue)
                diagnostics.append(
                    "identifier=\(item.identifier?.rawValue ?? "nil") "
                    + "commonKey=\(item.commonKey?.rawValue ?? "nil") "
                    + "value=\(value ?? "nil")")
                let isChapterTitle =
                    item.identifier == .quickTimeUserDataChapter
                    || item.identifier == .commonIdentifierTitle
                    || item.commonKey == .commonKeyTitle
                if isChapterTitle, let value, groupTitle == nil {
                    groupTitle = value
                }
            }
            if let groupTitle { titles.append(groupTitle) }
        }
        return (titles, diagnostics.joined(separator: "; "))
    }

    func testExportM4BCombinesChaptersAndMetadata() async throws {
        try skipIfHeadlessCodecEnvironment()
        let rate = 24_000
        let ch1Samples = (0..<rate).map { idx -> Int16 in
            Int16(sin(2.0 * Double.pi * 440.0 * Double(idx) / Double(rate)) * 8_000.0)
        }
        let ch2Samples = (0..<rate).map { idx -> Int16 in
            Int16(sin(2.0 * Double.pi * 554.0 * Double(idx) / Double(rate)) * 8_000.0)
        }
        // Dedicated subdirectory, never the shared temporaryDirectory
        // root (CI run 287: combined.m4b "doesn't exist" — root-level
        // files are exposed to tmp cleanup/other writers mid-export).
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("M4BExport-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let ch1URL = dir.appendingPathComponent("m4b-ch1.wav")
        let ch2URL = dir.appendingPathComponent("m4b-ch2.wav")
        let outURL = dir.appendingPathComponent("combined.m4b")
        try makePCM16WAV(samples: ch1Samples, sampleRate: rate).write(to: ch1URL)
        try makePCM16WAV(samples: ch2Samples, sampleRate: rate).write(to: ch2URL)

        try await AudioProcessing.exportM4B(
            chapters: [
                .init(title: "Chapter One", url: ch1URL),
                .init(title: "Chapter Two \u{2014} Caf\u{00E9}", url: ch2URL),
            ],
            title: "Test Audiobook",
            author: "Pocket Author",
            to: outURL
        )

        let dirContents = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        XCTAssertTrue(FileManager.default.fileExists(atPath: outURL.path),
                      "combined.m4b missing after export; dir contains: \(dirContents)")
        XCTAssertTrue(dirContents.allSatisfy { !$0.hasPrefix(".pocketvoice-m4b-") },
                      "staging directory leaked: \(dirContents)")
        let attrs = try FileManager.default.attributesOfItem(atPath: outURL.path)
        XCTAssertGreaterThan((attrs[.size] as? NSNumber)?.int64Value ?? 0, 0)

        let asset = AVURLAsset(url: outURL)
        let duration = try await asset.load(.duration)
        XCTAssertEqual(duration.seconds, 2.0, accuracy: 0.25)

        // Regression: .m4b is an MP4-family container carrying a chapter
        // text track. Writing with the audio-only .m4a file type made
        // the writer fail on that track, so combined.m4b never appeared.
        let header = try Data(contentsOf: outURL).prefix(12)
        XCTAssertEqual(String(decoding: header.dropFirst(4).prefix(4), as: UTF8.self), "ftyp",
                       "M4B must be an MP4-family container")
        let brand = String(decoding: header.dropFirst(8).prefix(4), as: UTF8.self)
        XCTAssertFalse(brand.hasPrefix("qt"), "M4B must not be a QuickTime movie, brand: \(brand)")
        let textTracks = try await asset.loadTracks(withMediaType: .text)
        XCTAssertEqual(textTracks.count, 1, "M4B must carry exactly one chapter text track")

        let common = try await asset.load(.commonMetadata)
        var values: [String] = []
        for item in common {
            if let v = try? await item.load(.stringValue) {
                values.append(v)
            }
        }
        let combined = values.joined(separator: " ")
        XCTAssertTrue(combined.contains("Test Audiobook"), "Expected title metadata, got: \(combined)")
        XCTAssertTrue(combined.contains("Pocket Author"), "Expected author metadata, got: \(combined)")

        // Unconditional (Area 6 P2-2): a conditional check passed with
        // zero chapters when no locale was reported.
        let locales = try await asset.load(.availableChapterLocales)
        let locale = try XCTUnwrap(locales.first, "M4B must report a chapter locale")
        XCTAssertTrue(locale.identifier.hasPrefix("en"),
                      "Chapter locale should be English, got \(locale.identifier)")
        let groups = try await asset.loadChapterMetadataGroups(bestMatchingPreferredLanguages: [locale.identifier])
        XCTAssertEqual(groups.count, 2)
        let (chapterTitles, diagnostics) = await chapterTitles(from: groups)
        XCTAssertEqual(chapterTitles, ["Chapter One", "Chapter Two \u{2014} Caf\u{00E9}"],
                       "Chapter items: \(diagnostics)")
    }

    /// Regression (CI run 287): destination parent chain does not exist
    /// yet — export must create it and publish combined.m4b there, with
    /// no staging directory left behind.
    func testExportM4BCreatesNestedDestinationDirectory() async throws {
        try skipIfHeadlessCodecEnvironment()
        let rate = 24_000
        let samples = (0..<rate).map { idx -> Int16 in
            Int16(sin(2.0 * Double.pi * 440.0 * Double(idx) / Double(rate)) * 8_000.0)
        }
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("M4BNested-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let chapterURL = dir.appendingPathComponent("chapter.wav")
        try makePCM16WAV(samples: samples, sampleRate: rate).write(to: chapterURL)
        let outURL = dir.appendingPathComponent("nested/deeper/combined.m4b")
        XCTAssertFalse(FileManager.default.fileExists(atPath: outURL.deletingLastPathComponent().path))

        try await AudioProcessing.exportM4B(
            chapters: [.init(title: "Only Chapter", url: chapterURL)],
            title: "Nested Audiobook",
            author: "Pocket Author",
            to: outURL
        )

        let parentContents = (try? FileManager.default.contentsOfDirectory(
            atPath: outURL.deletingLastPathComponent().path)) ?? []
        XCTAssertTrue(FileManager.default.fileExists(atPath: outURL.path),
                      "combined.m4b missing in nested destination; contains: \(parentContents)")
        XCTAssertTrue(parentContents.allSatisfy { !$0.hasPrefix(".pocketvoice-m4b-") },
                      "staging directory leaked: \(parentContents)")
        let attrs = try FileManager.default.attributesOfItem(atPath: outURL.path)
        XCTAssertGreaterThan((attrs[.size] as? NSNumber)?.int64Value ?? 0, 0)

        // Chapter track/locale must survive the nested-destination path
        // too (languageCode "eng" + extendedLanguageTag "en").
        let asset = AVURLAsset(url: outURL)
        let locales = try await asset.load(.availableChapterLocales)
        let locale = try XCTUnwrap(locales.first, "Nested M4B must report a chapter locale")
        XCTAssertTrue(locale.identifier.hasPrefix("en"),
                      "Chapter locale should be English, got \(locale.identifier)")
        let groups = try await asset.loadChapterMetadataGroups(bestMatchingPreferredLanguages: [locale.identifier])
        XCTAssertEqual(groups.count, 1)
        let (chapterTitles, diagnostics) = await chapterTitles(from: groups)
        XCTAssertEqual(chapterTitles, ["Only Chapter"],
                       "Chapter items: \(diagnostics)")
    }

    // MARK: - Clone capture / conditioning regressions (garbled raw preview, 2026-12-30)

    func testConditioningPeakNormalisesWithoutAmplifyingNoise() {
        // Quiet speech-like bursts (peak 0.05) with room noise between.
        var samples: [Float] = []
        for i in 0..<24_000 * 6 {
            let t = Double(i) / 24_000
            let inBurst = (i / 12_000) % 2 == 0
            samples.append(inBurst ? Float(0.05 * sin(2 * Double.pi * 220 * t)) : 0.004)
        }
        let conditioned = CloneSafety.conditionReferenceSamples(samples, sampleRate: 24_000)
        XCTAssertFalse(conditioned.isEmpty)
        let peak = conditioned.reduce(Float(0)) { max($0, abs($1)) }
        // Peak-normalised to -3 dBFS, gain capped at 4x: 0.05 peak -> <= 0.21,
        // never the old 12x RMS leveling that amplified room noise.
        XCTAssertLessThanOrEqual(peak, 0.708 + 0.001)
        XCTAssertLessThanOrEqual(peak, 0.05 * 4 + 0.02)
        // Internal pauses are preserved, not spliced out.
        XCTAssertGreaterThan(Double(conditioned.count) / 24_000, 5.0)
    }

    func testConditioningCapsAtTenSecondsAndBoundsPeak() {
        let samples = (0..<24_000 * 14).map { Float(0.9 * sin(2 * Double.pi * 180 * Double($0) / 24_000)) }
        let conditioned = CloneSafety.conditionReferenceSamples(samples, sampleRate: 24_000)
        XCTAssertLessThanOrEqual(conditioned.count, 24_000 * 10)
        XCTAssertLessThanOrEqual(conditioned.reduce(Float(0)) { max($0, abs($1)) }, 0.708 + 0.001)
    }

    func testQualityBlocksNoisyRoom() {
        // Speech barely above a loud noise floor: SNR block, not just a warning.
        var samples: [Float] = []
        for i in 0..<24_000 * 6 {
            let t = Double(i) / 24_000
            let inBurst = (i / 12_000) % 2 == 0
            samples.append(inBurst ? Float(0.2 * sin(2 * Double.pi * 220 * t)) : Float(0.08 * sin(2 * Double.pi * 90 * t)))
        }
        let report = CloneSafety.analyseSamples(samples, sampleRate: 24_000)
        XCTAssertEqual(report?.isUsable, false)
        XCTAssertTrue(report?.issues.contains { $0.contains("background noise") } ?? false)
    }

    func testSynthesisCacheKeyChangesWithReferenceSample() {
        let id = UUID()
        func voice(_ ref: String) -> VoiceProfile {
            VoiceProfile(id: id, name: "Clone", kind: .cloned, presetID: nil,
                         referenceFilename: ref, voiceDataFilename: "v.bin",
                         createdAt: Date(timeIntervalSince1970: 0))
        }
        let a = TTSEngine.synthesisCacheURL(text: "hello", voice: voice("a-reference.wav"),
                                            precision: .full, expressiveness: .natural, normalized: true)
        let b = TTSEngine.synthesisCacheURL(text: "hello", voice: voice("b-reference.wav"),
                                            precision: .full, expressiveness: .natural, normalized: true)
        XCTAssertNotEqual(a, b, "Replacing a clone sample must bust cached synthesis audio")
    }

    // MARK: - Clone clarity (noisy/unclear clone, 2027-01-01)

    func testConditioningExpanderAttenuatesPauseNoiseNotSpeech() {
        var samples: [Float] = []
        for i in 0..<24_000 * 6 {
            let t = Double(i) / 24_000
            let inBurst = (i / 12_000) % 2 == 0
            let amplitude: Double = inBurst ? 0.3 : 0.03
            let frequency: Double = inBurst ? 220 : 90
            samples.append(Float(amplitude * sin(2 * Double.pi * frequency * t)))
        }
        let conditioned = CloneSafety.conditionReferenceSamples(samples, sampleRate: 24_000)
        func rms(_ range: Range<Int>) -> Float {
            let slice = conditioned[range]
            return Float((slice.reduce(0.0) { $0 + Double($1 * $1) }
                          / Double(slice.count)).squareRoot())
        }
        // Pause block (0.6-0.9 s in) vs speech block (0.1-0.4 s).
        let pause = rms(14_400..<21_600)
        let speech = rms(2_400..<9_600)
        XCTAssertLessThan(pause, 0.03 * 0.45,
                          "Pause noise must be expanded down, got RMS \(pause)")
        XCTAssertGreaterThan(speech, 0.08, "Speech level must survive, got \(speech)")
    }

    func testConditioningRMSNormalisesHighCrestSpeech() {
        // Peak 0.9 transient, speech RMS ~0.035: peak-only gain left
        // this at -30 dBFS RMS at the encoder.
        var samples: [Float] = []
        for i in 0..<24_000 * 6 {
            let t = Double(i) / 24_000
            samples.append(Float(0.05 * sin(2 * Double.pi * 220 * t)))
        }
        samples[24_000] = 0.9
        let conditioned = CloneSafety.conditionReferenceSamples(samples, sampleRate: 24_000)
        let peak = conditioned.reduce(Float(0)) { max($0, abs($1)) }
        XCTAssertLessThanOrEqual(peak, 0.708 + 0.001)
        let body = conditioned[48_000..<72_000]
        let rms = Float((body.reduce(0.0) { $0 + Double($1 * $1) }
                         / Double(body.count)).squareRoot())
        XCTAssertGreaterThan(rms, 0.02, "Speech RMS too low after conditioning: \(rms)")
    }

    func testQualityWarnsAndBlocksOnSNR() {
        func report(noiseAmp: Float) -> CloneSafety.QualityReport? {
            var samples: [Float] = []
            for i in 0..<24_000 * 6 {
                let t = Double(i) / 24_000
                let inBurst = (i / 12_000) % 2 == 0
                // Explicit Double math: noiseAmp is Float, sin is Double;
                // Float * Double has no operator and fails typechecking.
                let amplitude: Double = inBurst ? 0.3 : Double(noiseAmp)
                let frequency: Double = inBurst ? 220 : 90
                let phase: Double = 2 * Double.pi * frequency * t
                samples.append(Float(amplitude * sin(phase)))
            }
            return CloneSafety.analyseSamples(samples, sampleRate: 24_000)
        }
        // ~10 dB SNR: blocked (was passed under the 9.5 dB floor).
        // Speech/noise amplitude ratio 0.3/0.09 ≈ 3.3 (10.4 dB),
        // below the 12 dB (4.0x) floor. (0.07 is 12.6 dB — warned,
        // not blocked.)
        XCTAssertEqual(report(noiseAmp: 0.09)?.isUsable, false)
        // ~15 dB SNR: usable but warned, never silently clean.
        // Ratio 0.3/0.05 = 6.0 (15.5 dB), below the 18 dB (8.0x)
        // warning line. (0.035 is 18.6 dB — no warning at all.)
        let warned = report(noiseAmp: 0.05)
        XCTAssertEqual(warned?.isUsable, true)
        XCTAssertTrue(warned?.issues.contains { $0.contains("Background noise") } ?? false)
    }

    func testDeEssAttenuatesHighFrequenciesOnly() {
        func tone(_ hz: Double) -> [Float] {
            (0..<24_000).map { Float(0.5 * sin(2 * Double.pi * hz * Double($0) / 24_000)) }
        }
        func rms(_ a: [Float]) -> Float {
            Float((a.dropFirst(2_400).reduce(0.0) { $0 + Double($1 * $1) }
                   / Double(a.count - 2_400)).squareRoot())
        }
        let hfIn = tone(9_000), lfIn = tone(300)
        let hfOut = AudioProcessing.deEssAndRumble(hfIn)
        let lfOut = AudioProcessing.deEssAndRumble(lfIn)
        XCTAssertLessThan(rms(hfOut), rms(hfIn) * 0.8, "9 kHz must be de-essed")
        XCTAssertGreaterThan(rms(lfOut), rms(lfIn) * 0.9, "300 Hz voice must pass")
    }
}
