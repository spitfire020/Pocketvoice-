import CryptoKit
import XCTest
@testable import PocketVoice

/// Snappy-performance area A (TTS/cache): parity tests for the
/// fingerprint memo, synthesis-cache index, ensured-directory memo
/// and batched live-reader invalidation. Every optimisation here
/// must be output-identical: golden cache-key bytes, invalidation
/// on app-owned and external writes (including same-size/
/// same-mtime replacement), and identical manifest final state.
///
/// Note: `PerformanceCacheTests` already exists as a class in
/// FormattersAndModelsTests.swift, so this file's class is named
/// `TTSCachePerformanceTests` to avoid a duplicate-symbol clash.
final class TTSCachePerformanceTests: XCTestCase {

    private func makeTempDir(_ prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    /// Minimal valid 24 kHz mono PCM16 WAV.
    private func makeWAV(sampleCount: Int = 2_400) -> Data {
        var data = Data()
        func append32(_ value: UInt32) {
            var little = value.littleEndian
            withUnsafeBytes(of: &little) { data.append(contentsOf: $0) }
        }
        func append16(_ value: UInt16) {
            var little = value.littleEndian
            withUnsafeBytes(of: &little) { data.append(contentsOf: $0) }
        }
        let dataBytes = UInt32(sampleCount * 2)
        data.append(contentsOf: Array("RIFF".utf8))
        append32(36 + dataBytes)
        data.append(contentsOf: Array("WAVE".utf8))
        data.append(contentsOf: Array("fmt ".utf8))
        append32(16)
        append16(1)          // PCM
        append16(1)          // mono
        append32(24_000)     // sample rate
        append32(48_000)     // byte rate
        append16(2)          // block align
        append16(16)         // bits per sample
        data.append(contentsOf: Array("data".utf8))
        append32(dataBytes)
        data.append(Data(count: Int(dataBytes)))
        return data
    }

    // MARK: - Golden cache keys (byte identity)

    func testGoldenKeyMaterialCacheURL() {
        // SHA-256("short-v1|abc.wav"), pinned: the short-render
        // namespace and digest format must never drift, or every
        // previously saved sentence is orphaned.
        XCTAssertEqual(
            TTSEngine.synthesisCacheURL(forKeyMaterial: "short-v1|abc.wav")
                .lastPathComponent,
            "64a7c1c440a98a23581eca1465fc1b5820e94c645d702a6b05fbd7ffe3b8fd14.wav")
        // SHA-256("mixed-v1|abc.wav|a>b").
        XCTAssertEqual(
            TTSEngine.synthesisCacheURL(forKeyMaterial: "mixed-v1|abc.wav|a>b")
                .lastPathComponent,
            "8e961d1580ff6ae9a84d0ae3d9b60b0ce1e5fc12c0d0cc5862c72cd5961a2a2d.wav")
    }

    func testGoldenSynthesisCacheURLMaterial() {
        let voice = VoiceProfile(
            id: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!,
            name: "Alba", kind: .preset, presetID: "alba")
        let url = TTSEngine.synthesisCacheURL(
            text: "hello", voice: voice, precision: .full,
            expressiveness: .natural, normalized: true)
        // Rebuild the expected key material exactly as specified:
        // model tag | precision | compat | paragraph pause |
        // expressiveness | temperature | normalised flag + spoken
        // settings tag | voice key | text. The spoken tag and
        // prosody gap are read live because they depend on the
        // test host's saved settings; everything else is pinned.
        let gap = ReaderProsodySettings.preferred.paragraphGapSeconds
        let material = "pocket-tts-fluid-0.18.8-v3|fp16|compat=false"
            + "|pause=\(gap)|natural|t0.30|n1"
            + "\(TTSEngine.spokenTextSettingsTag())|alba|hello"
        let expected = SHA256.hash(data: Data(material.utf8))
            .map { String(format: "%02x", $0) }.joined() + ".wav"
        XCTAssertEqual(url.lastPathComponent, expected)
        // Repeated construction (memoised fingerprints) is stable.
        XCTAssertEqual(
            TTSEngine.synthesisCacheURL(
                text: "hello", voice: voice, precision: .full,
                expressiveness: .natural, normalized: true),
            url)
    }

    func testGoldenVoiceFingerprintPreset() {
        let voice = VoiceProfile(
            id: UUID(), name: "Alba", kind: .preset, presetID: "alba")
        XCTAssertEqual(TTSEngine.voiceFingerprintKey(for: voice), "alba")
    }

    func testGoldenTextHash() {
        XCTAssertEqual(
            GenerationStorage.textHash("hello"),
            "2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824")
        XCTAssertEqual(
            GenerationStorage.textHash(""),
            "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
    }

    // MARK: - Fingerprint memo invalidation

    func testMemoServesCachedValueUntilFileChanges() throws {
        let dir = try makeTempDir("MemoBasic")
        let file = dir.appendingPathComponent("sample.bin")
        try Data("aaaa".utf8).write(to: file)
        var computations = 0
        func value() -> String {
            FileFingerprintMemo.shared.stringValue(
                for: file, purpose: "testMemoBasic"
            ) {
                computations += 1
                let data = (try? Data(contentsOf: file)) ?? Data()
                return SHA256.hash(data: data).prefix(8)
                    .map { String(format: "%02x", $0) }.joined()
            }
        }
        let first = value()
        XCTAssertEqual(value(), first)
        XCTAssertEqual(computations, 1, "second call must hit the memo")

        // App-owned write + explicit invalidation.
        try Data("bbbb".utf8).write(to: file)
        TTSEngine.invalidateFileFingerprintMemo(for: file)
        XCTAssertNotEqual(value(), first)
        XCTAssertEqual(computations, 2)
    }

    func testMemoDetectsSameSizeSameMtimeReplacement() throws {
        let dir = try makeTempDir("MemoSameSizeSameMtime")
        let file = dir.appendingPathComponent("sample.bin")
        try Data("aaaa".utf8).write(to: file)
        let originalMtime = try XCTUnwrap(
            FileManager.default.attributesOfItem(atPath: file.path)[.modificationDate]
                as? Date)
        var computations = 0
        func value() -> String {
            FileFingerprintMemo.shared.stringValue(
                for: file, purpose: "testMemoSameSize"
            ) {
                computations += 1
                let data = (try? Data(contentsOf: file)) ?? Data()
                return SHA256.hash(data: data).prefix(8)
                    .map { String(format: "%02x", $0) }.joined()
            }
        }
        let first = value()
        XCTAssertEqual(value(), first)
        XCTAssertEqual(computations, 1)

        // External replacement: same size, mtime restored. Size+
        // mtime signature validation would serve the stale value;
        // inode/ctime in the signature must force a re-hash.
        try Data("zzzz".utf8).write(to: file)
        try FileManager.default.setAttributes(
            [.modificationDate: originalMtime], ofItemAtPath: file.path)
        let replaced = value()
        XCTAssertNotEqual(
            replaced, first,
            "same-size/same-mtime replacement must not serve stale fingerprint")
        XCTAssertEqual(computations, 2)
        // And the new value is itself memoised.
        XCTAssertEqual(value(), replaced)
        XCTAssertEqual(computations, 2)
    }

    func testFileStatSignatureChangesOnSameSizeSameMtimeRewrite() throws {
        let dir = try makeTempDir("Signature")
        let file = dir.appendingPathComponent("sample.bin")
        try Data("aaaa".utf8).write(to: file)
        let before = try XCTUnwrap(FileStatSignature.of(file))
        let mtime = try XCTUnwrap(
            FileManager.default.attributesOfItem(atPath: file.path)[.modificationDate]
                as? Date)
        try Data("zzzz".utf8).write(to: file)
        try FileManager.default.setAttributes(
            [.modificationDate: mtime], ofItemAtPath: file.path)
        let after = try XCTUnwrap(FileStatSignature.of(file))
        XCTAssertEqual(before.size, after.size)
        XCTAssertNotEqual(before, after)
        XCTAssertNil(FileStatSignature.of(dir.appendingPathComponent("missing.bin")))
    }

    // MARK: - Scoped settings tag (memoised decoded files)

    func testScopedSettingsTagInvalidatesOnSameSizeReplacement() throws {
        let dir = try makeTempDir("ScopedTag")
        let pronURL = dir.appendingPathComponent("pronunciations.json")
        let tuningsURL = dir.appendingPathComponent("voice_tunings.json")
        let suite = "TTSCachePerformanceTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }

        func writePron(spoken: String) throws {
            let entries = [PronunciationEntry(word: "Pocket", spoken: spoken)]
            try JSONEncoder().encode(entries).write(to: pronURL)
        }
        func tag(text: String) -> String {
            TTSEngine.generationSettingsTag(
                voiceKeys: ["alba"], text: text, defaults: defaults,
                pronunciationsURL: pronURL, tuningsURL: tuningsURL)
        }

        try writePron(spoken: "Pok-it")
        let mtime = try XCTUnwrap(
            FileManager.default.attributesOfItem(atPath: pronURL.path)[.modificationDate]
                as? Date)
        let first = tag(text: "Pocket reader")
        XCTAssertEqual(tag(text: "Pocket reader"), first, "memoised tag is stable")
        XCTAssertTrue(first.hasPrefix(TTSEngine.scopedSettingsTagPrefix))
        XCTAssertTrue(first.contains("pron[pocket=Pok-it]"))

        // Same-length spoken replacement, mtime restored: the
        // memoised decoded entries must not be served stale.
        try writePron(spoken: "Pok-et")
        try FileManager.default.setAttributes(
            [.modificationDate: mtime], ofItemAtPath: pronURL.path)
        let replaced = tag(text: "Pocket reader")
        XCTAssertNotEqual(replaced, first)
        XCTAssertTrue(replaced.contains("pron[pocket=Pok-et]"))

        // A word absent from the text never enters the tag, so
        // editing it leaves the tag unchanged (scoped identity).
        XCTAssertEqual(tag(text: "unrelated words"), tag(text: "unrelated words"))
        XCTAssertTrue(tag(text: "unrelated words").contains("pron[]"))
    }

    func testScopedSettingsTagUndecodableFallback() throws {
        let dir = try makeTempDir("ScopedTagUndecodable")
        let pronURL = dir.appendingPathComponent("pronunciations.json")
        let tuningsURL = dir.appendingPathComponent("voice_tunings.json")
        let suite = "TTSCachePerformanceTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }

        try Data("not json at all".utf8).write(to: pronURL)
        let first = TTSEngine.generationSettingsTag(
            voiceKeys: ["alba"], text: "hello", defaults: defaults,
            pronunciationsURL: pronURL, tuningsURL: tuningsURL)
        XCTAssertTrue(first.contains("pronFile="))
        XCTAssertEqual(
            TTSEngine.generationSettingsTag(
                voiceKeys: ["alba"], text: "hello", defaults: defaults,
                pronunciationsURL: pronURL, tuningsURL: tuningsURL),
            first)

        // Same-size undecodable replacement still changes the tag.
        try Data("not json at alL".utf8).write(to: pronURL)
        XCTAssertNotEqual(
            TTSEngine.generationSettingsTag(
                voiceKeys: ["alba"], text: "hello", defaults: defaults,
                pronunciationsURL: pronURL, tuningsURL: tuningsURL),
            first)
    }

    // MARK: - Ensured directories

    func testEnsuredDirectoryRecreatesAfterDeletion() throws {
        let dir = try makeTempDir("Ensured")
        let sub = dir.appendingPathComponent("cache", isDirectory: true)
        try EnsuredDirectories.shared.ensure(sub, excludeFromBackup: true)
        XCTAssertTrue(FileManager.default.fileExists(atPath: sub.path))
        try EnsuredDirectories.shared.ensure(sub, excludeFromBackup: true)

        // Deleted behind the memo's back (Clear Cache): the next
        // ensure must recreate it, not trust the memo.
        try FileManager.default.removeItem(at: sub)
        try EnsuredDirectories.shared.ensure(sub, excludeFromBackup: true)
        XCTAssertTrue(FileManager.default.fileExists(atPath: sub.path))

        try FileManager.default.removeItem(at: sub)
        EnsuredDirectories.shared.ensureBestEffort(sub, excludeFromBackup: false)
        XCTAssertTrue(FileManager.default.fileExists(atPath: sub.path))
    }

    // MARK: - Synthesis cache store/adopt/prune parity

    func testStoreAndAdoptRoundTrip() throws {
        let dir = try makeTempDir("StoreAdopt")
        let cacheURL = dir.appendingPathComponent("entry.wav")
        let wav = makeWAV()
        XCTAssertTrue(
            TTSEngine.storeInSynthesisCache(wavData: wav, cacheURL: cacheURL))
        XCTAssertTrue(TTSEngine.adoptAndValidateCachedWAV(at: cacheURL))
        XCTAssertEqual(try Data(contentsOf: cacheURL), wav)

        // Invalid data is refused and leaves no entry behind.
        let badURL = dir.appendingPathComponent("bad-entry-tts-cache-perf.wav")
        XCTAssertFalse(
            TTSEngine.storeInSynthesisCache(
                wavData: Data("nope".utf8), cacheURL: badURL))
        XCTAssertFalse(FileManager.default.fileExists(atPath: badURL.path))
        XCTAssertFalse(TTSEngine.adoptAndValidateCachedWAV(at: badURL))
    }

    func testPruneStandaloneDirectoryParity() throws {
        let dir = try makeTempDir("Prune")
        let fm = FileManager.default
        func writeEntry(_ name: String, ageSeconds: TimeInterval) throws -> URL {
            let url = dir.appendingPathComponent(name)
            try makeWAV(sampleCount: 12_000).write(to: url)  // ~24 KB
            try fm.setAttributes(
                [.modificationDate: Date().addingTimeInterval(-ageSeconds)],
                ofItemAtPath: url.path)
            return url
        }
        let oldest = try writeEntry("oldest.wav", ageSeconds: 300)
        let middle = try writeEntry("middle.wav", ageSeconds: 200)
        let newest = try writeEntry("newest.wav", ageSeconds: 100)
        // Orphan timings sidecar with no WAV.
        let orphan = dir.appendingPathComponent("gone.timings.json")
        try Data("[]".utf8).write(to: orphan)

        // Cap fits roughly one entry; oldest evicted first,
        // protected middle and newest survive, orphan removed.
        TTSEngine.pruneSynthesisCache(
            in: dir, maxBytes: 30_000, excluding: [middle])
        XCTAssertFalse(fm.fileExists(atPath: oldest.path))
        XCTAssertTrue(fm.fileExists(atPath: middle.path))
        XCTAssertTrue(fm.fileExists(atPath: newest.path))
        XCTAssertFalse(fm.fileExists(atPath: orphan.path))
    }

    // MARK: - Batched live-reader invalidation

    func testRemoveSentencesBatchMatchesLoopSemantics() throws {
        let root = try makeTempDir("BatchRemove")
        let store = LiveReaderDiskStore(root: root)
        let identity = "clip-batch"
        let hash = GenerationStorage.textHash("chapter")
        _ = try store.prepare(
            identity: identity, textHash: hash, sentenceCount: 5,
            settingsFingerprint: "fp1")
        let wav = Data(count: 44 + 48_000)
        for index in 0..<5 {
            _ = try store.saveSentence(
                identity: identity, index: index, wavData: wav,
                sampleCount: 24_000, duration: 1.0, voiceKey: "alba",
                expectedTextHash: hash, expectedSentenceCount: 5,
                expectedFingerprint: "fp1")
        }

        store.removeSentences(
            identity: identity, indexes: [1, 3, 3],
            settingsFingerprint: "fp2")

        let manifest = try XCTUnwrap(store.loadValidManifest(
            identity: identity, textHash: hash, sentenceCount: 5,
            settingsFingerprint: "fp2"))
        XCTAssertEqual(manifest.sentences.map(\.index), [0, 2, 4])
        let fm = FileManager.default
        XCTAssertFalse(fm.fileExists(
            atPath: store.sentenceURL(identity: identity, index: 1).path))
        XCTAssertFalse(fm.fileExists(
            atPath: store.sentenceURL(identity: identity, index: 3).path))
        XCTAssertTrue(fm.fileExists(
            atPath: store.sentenceURL(identity: identity, index: 0).path))

        // Single removal still works through the batch path, and
        // removing an absent index is a no-op for content.
        store.removeSentence(identity: identity, index: 0)
        store.removeSentence(identity: identity, index: 0)
        let after = try XCTUnwrap(store.loadValidManifest(
            identity: identity, textHash: hash, sentenceCount: 5,
            settingsFingerprint: "fp2"))
        XCTAssertEqual(after.sentences.map(\.index), [2, 4])

        // Fingerprint update to the same value keeps the manifest.
        store.updateSettingsFingerprint(identity: identity, fingerprint: "fp2")
        XCTAssertNotNil(store.loadValidManifest(
            identity: identity, textHash: hash, sentenceCount: 5,
            settingsFingerprint: "fp2"))
    }

    func testSaveSentenceOverwriteKeepsManifestSorted() throws {
        let root = try makeTempDir("SaveSorted")
        let store = LiveReaderDiskStore(root: root)
        let identity = "clip-sorted"
        let hash = GenerationStorage.textHash("chapter")
        _ = try store.prepare(
            identity: identity, textHash: hash, sentenceCount: 4,
            settingsFingerprint: nil)
        let wav = Data(count: 44 + 48_000)
        // Out-of-order saves plus an overwrite (hard-link backup
        // path) must keep records sorted by index.
        for index in [2, 0, 3, 1, 2] {
            _ = try store.saveSentence(
                identity: identity, index: index, wavData: wav,
                sampleCount: 24_000, duration: 1.0, voiceKey: "alba",
                expectedTextHash: hash, expectedSentenceCount: 4)
        }
        let manifest = try XCTUnwrap(store.loadValidManifest(
            identity: identity, textHash: hash, sentenceCount: 4))
        XCTAssertEqual(manifest.sentences.map(\.index), [0, 1, 2, 3])
    }

    func testCompletedPrefixCountWithDuplicatesAndGap() {
        func record(_ index: Int) -> GenerationChunkRecord {
            GenerationChunkRecord(
                index: index, sampleCount: 10, peak: 0.5,
                voiceKey: "alba", filename: "\(index).f32")
        }
        let manifest = GenerationCheckpointManifest(
            identity: "x", textHash: "h", chunkTotal: 5,
            chunks: [record(0), record(1), record(1), record(3)])
        XCTAssertEqual(manifest.completedPrefixCount, 2)
    }
}
