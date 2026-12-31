import XCTest
import UIKit
@testable import PocketVoice

/// Regression tests for the 2026-12-31 robustness Phase 2 verification of
/// the 2026-12-30 line-by-line audit (P0s + storage/TTS/queue P1s) against
/// main 43b1982. Each test pins a gap that PR #91/#92/#93 left open.
final class RobustnessPhase2Tests: XCTestCase {

    private func makeTempDir(prefix: String = "Phase2") throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: dir)
        }
        return dir
    }

    // MARK: - P0-1 residual: async book filename + url(for:) containment

    @MainActor
    func testAddBookAsyncStoresNonEmptyFilename() async throws {
        let dir = try makeTempDir(prefix: "BookAsyncName")
        let store = LibraryStore(libraryRoot: dir)
        let added = try await store.addBookAsync(
            title: "Async Book",
            sourceKind: .epub,
            chapters: [ImportedChapter(title: "Ch 1", text: "Hello async book.")],
            voice: PresetVoices.defaultVoice
        )
        XCTAssertFalse(added.clip.filename.isEmpty)
        XCTAssertEqual(added.clip.filename, "\(added.clip.id.uuidString).wav")
        XCTAssertNotEqual(store.url(for: added.clip).standardizedFileURL, dir.standardizedFileURL)
    }

    @MainActor
    func testURLForClipNeverEscapesLibraryRoot() throws {
        let dir = try makeTempDir(prefix: "URLContain")
        let store = LibraryStore(libraryRoot: dir)
        let clip = try XCTUnwrap(
            store.addOrFindText(text: "Containment check.", voice: PresetVoices.defaultVoice)?.clip
        )
        var crafted = clip
        for badName in ["", ".", "..", "../clips.json", "sub/dir.wav", "/etc/passwd"] {
            crafted.filename = badName
            let resolved = store.url(for: crafted).standardizedFileURL.path
            XCTAssertTrue(
                resolved.hasPrefix(dir.standardizedFileURL.path + "/"),
                "filename \(badName) escaped to \(resolved)"
            )
            XCTAssertNotEqual(resolved, dir.standardizedFileURL.path)
        }
        // Cover filenames are contained the same way.
        let cover = CoverArt.coverURL(filename: "../../clips.json", under: dir)
        XCTAssertTrue(cover.standardizedFileURL.path.hasPrefix(dir.standardizedFileURL.path + "/covers/"))
    }

    // MARK: - Storage P1 #7/#8: corrupt saves report failure, .bak preserved

    @MainActor
    func testCorruptCollectionsSaveReportsFailureAndRollsBack() throws {
        let dir = try makeTempDir(prefix: "CorruptCollections")
        let collectionsURL = dir.appendingPathComponent("collections.json")
        let corrupt = "{not valid collections json"
        try corrupt.write(to: collectionsURL, atomically: true, encoding: .utf8)

        let store = LibraryStore(libraryRoot: dir)
        let saved = store.saveCollection(name: "New Folder", icon: "folder.fill", rawDomains: "example.com")
        XCTAssertNil(saved, "save must not report success when collections failed to load")
        XCTAssertTrue(store.collections.isEmpty, "in-memory change must roll back")
        XCTAssertEqual(try String(contentsOf: collectionsURL, encoding: .utf8), corrupt)
        XCTAssertNotNil(store.errorMessage)
    }

    @MainActor
    func testCorruptQueueEnqueueReportsFailure() throws {
        let dir = try makeTempDir(prefix: "CorruptQueue")
        let queueURL = dir.appendingPathComponent("generation-queue.json")
        let corrupt = "{not valid queue json"
        try corrupt.write(to: queueURL, atomically: true, encoding: .utf8)
        try "{not valid bak".write(
            to: URL(fileURLWithPath: queueURL.path + ".bak"),
            atomically: true, encoding: .utf8
        )

        let queue = OfflineGenerationQueue(queueURL: queueURL)
        XCTAssertFalse(
            queue.enqueue(clipID: UUID(), chapterIndex: nil, title: "Nope", voice: PresetVoices.defaultVoice)
        )
        XCTAssertEqual(
            queue.enqueueBookChapters(
                clipID: UUID(), bookTitle: "Nope",
                chapters: [(index: 0, title: "Ch 1")],
                voice: PresetVoices.defaultVoice
            ),
            0
        )
        XCTAssertTrue(queue.jobs.isEmpty)
        XCTAssertEqual(try String(contentsOf: queueURL, encoding: .utf8), corrupt)
    }

    func testResilientSaveDoesNotOverwriteBackupWithCorruptPrimary() throws {
        let dir = try makeTempDir(prefix: "BakPreserve")
        let url = dir.appendingPathComponent("data.json")
        let bakURL = ResilientJSONStore.backupURL(for: url)
        try "[\"good\"]".write(to: bakURL, atomically: true, encoding: .utf8)
        try "{corrupt primary".write(to: url, atomically: true, encoding: .utf8)

        try ResilientJSONStore.save(["new"], to: url)
        XCTAssertEqual(try String(contentsOf: bakURL, encoding: .utf8), "[\"good\"]")
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "[\"new\"]")
    }

    // MARK: - Storage P1 #12: dedupe identity + sidecar edit guard

    @MainActor
    func testBookDedupeRequiresExactChapterText() throws {
        let dir = try makeTempDir(prefix: "DedupeExact")
        let store = LibraryStore(libraryRoot: dir)
        // Same title/kind/chapter titles/counts/preview length, different
        // body beyond the preview: metadata alone must not dedupe.
        let preview = String(repeating: "p", count: 1_000)
        let chaptersA = [ImportedChapter(title: "Ch 1", text: preview + "AAAA")]
        let chaptersB = [ImportedChapter(title: "Ch 1", text: preview + "BBBB")]
        let first = try store.addBook(
            title: "Same", sourceKind: .epub, chapters: chaptersA,
            voice: PresetVoices.defaultVoice
        )
        XCTAssertTrue(first.isNew)
        let second = try store.addBook(
            title: "Same", sourceKind: .epub, chapters: chaptersB,
            voice: PresetVoices.defaultVoice
        )
        XCTAssertTrue(second.isNew, "different chapter text must not be discarded as a duplicate")
        XCTAssertEqual(store.clips.count, 2)
        let again = try store.addBook(
            title: "Same", sourceKind: .epub, chapters: chaptersA,
            voice: PresetVoices.defaultVoice
        )
        XCTAssertFalse(again.isNew)
        XCTAssertEqual(again.clip.id, first.clip.id)
    }

    @MainActor
    func testUpdateTextRefusedWhenSidecarUnreadable() throws {
        let dir = try makeTempDir(prefix: "SidecarGuard")
        let store = LibraryStore(libraryRoot: dir)
        let longText = String(repeating: "Sidecar sentence. ", count: 200)
        let clip = try XCTUnwrap(
            store.addOrFindText(text: longText, voice: PresetVoices.defaultVoice)?.clip
        )
        // Corrupt the sidecar so a fresh store loads text="" as unreadable.
        let sidecar = AppDirectories.clipTextURL(for: clip.id, under: dir)
        try Data([0xFF, 0xFE, 0xFD]).write(to: sidecar)
        let reloaded = LibraryStore(libraryRoot: dir)
        XCTAssertFalse(reloaded.updateText(clipID: clip.id, text: "Replacement text."))
        XCTAssertTrue(FileManager.default.fileExists(atPath: sidecar.path),
                      "unreadable sidecar must not be deleted by an edit")
    }

    // MARK: - Queue P1 #10: state machine + BG completion gate

    @MainActor
    func testQueueStateMachineGuards() throws {
        let dir = try makeTempDir(prefix: "QueueStates")
        let queue = OfflineGenerationQueue(queueURL: dir.appendingPathComponent("q.json"))
        let clipID = UUID()
        XCTAssertTrue(queue.enqueue(clipID: clipID, chapterIndex: nil, title: "T", voice: PresetVoices.defaultVoice))
        let job = try XCTUnwrap(queue.jobs.first)
        queue.markCompleted(job.id) // pending -> completed shortcut is allowed
        XCTAssertEqual(queue.jobs.first?.status, .completed)
        queue.markRunning(job.id) // completed must not flip back to running
        XCTAssertEqual(queue.jobs.first?.status, .completed)
        queue.markFailedOrRetry(job.id, error: "x", retryable: true)
        XCTAssertEqual(queue.jobs.first?.status, .completed)
    }

    func testBGTaskCompletionGateCompletesOnce() {
        var completions: [Bool] = []
        let gate = BGTaskCompletionGate { completions.append($0) }
        XCTAssertTrue(gate.complete(success: false)) // expiration path
        XCTAssertFalse(gate.complete(success: true)) // drain finishing later
        XCTAssertEqual(completions, [false])
        XCTAssertTrue(gate.isCompleted)
    }

    // MARK: - iCloud restore empty-JSON + staged commit rollback

    func testIsEmptyJSONFile() throws {
        let dir = try makeTempDir(prefix: "EmptyJSON")
        for (name, contents, expected) in [
            ("a.json", "[]", true),
            ("b.json", "{}", true),
            ("c.json", "  \n", true),
            ("d.json", "[{\"id\":1}]", false),
        ] {
            let url = dir.appendingPathComponent(name)
            try contents.write(to: url, atomically: true, encoding: .utf8)
            XCTAssertEqual(ICloudBookSync.isEmptyJSONFile(at: url), expected, name)
        }
        XCTAssertTrue(ICloudBookSync.isEmptyJSONFile(at: dir.appendingPathComponent("missing.json")))
    }

    func testCommitStagedFileRollbackRestoresPrevious() throws {
        let dir = try makeTempDir(prefix: "CommitRollback")
        let destination = dir.appendingPathComponent("clip.wav")
        let staging = dir.appendingPathComponent(".staging.tmp")
        try Data("old-audio".utf8).write(to: destination)
        try Data("new-audio".utf8).write(to: staging)

        let backup = try LibraryStore.commitStagedFile(staging, to: destination)
        XCTAssertEqual(try String(contentsOf: destination, encoding: .utf8), "new-audio")
        LibraryStore.rollbackCommittedFile(destination: destination, backup: backup)
        XCTAssertEqual(try String(contentsOf: destination, encoding: .utf8), "old-audio")

        // No previous file: rollback removes the committed file entirely.
        let freshDest = dir.appendingPathComponent("fresh.wav")
        let freshStaging = dir.appendingPathComponent(".fresh.tmp")
        try Data("audio".utf8).write(to: freshStaging)
        let noBackup = try LibraryStore.commitStagedFile(freshStaging, to: freshDest)
        XCTAssertNil(noBackup)
        LibraryStore.rollbackCommittedFile(destination: freshDest, backup: noBackup)
        XCTAssertFalse(FileManager.default.fileExists(atPath: freshDest.path))
    }

    // MARK: - P0-4 residual: OCR CGImage pixel cap

    func testOCRServiceRejectsOversizedCGImage() async throws {
        // 7,000 x 7,000 = 49 MP > 40 MP cap. A 1-bit-ish grayscale context
        // keeps the fixture allocation small while dimensions are real.
        let width = 7_000
        let height = 7_000
        let colorSpace = CGColorSpaceCreateDeviceGray()
        let context = try XCTUnwrap(CGContext(
            data: nil, width: width, height: height,
            bitsPerComponent: 8, bytesPerRow: width,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        ))
        let image = try XCTUnwrap(context.makeImage())
        do {
            _ = try await OCRService.recognizeText(in: image)
            XCTFail("oversized image must be rejected before Vision runs")
        } catch OCRServiceError.unreadableImage {
            // Expected.
        }
    }

    // MARK: - Task C clone wizard logic (2026-12-31)

    func testCloneVoiceNameNormalization() {
        XCTAssertEqual(CloneWizardLogic.normalizedVoiceName("  Alex \n  Smith  "), "Alex Smith")
        XCTAssertEqual(CloneWizardLogic.normalizedVoiceName("   \n  "), "")
        XCTAssertEqual(CloneWizardLogic.normalizedVoiceName("A\u{0007}lex"), "Alex")
        XCTAssertEqual(
            CloneWizardLogic.normalizedVoiceName(String(repeating: "a", count: 100)).count,
            CloneWizardLogic.maxVoiceNameCharacters
        )
    }

    func testCloneWindowIdentityInvalidatesOnScrubOrResize() {
        let url = URL(fileURLWithPath: "/tmp/sample.wav")
        let identity = CloneWizardLogic.WindowIdentity(samplePath: url.path, start: 2, length: 10)
        XCTAssertTrue(identity.matches(sampleURL: url, start: 2, length: 10))
        XCTAssertFalse(identity.matches(sampleURL: url, start: 3, length: 10))
        XCTAssertFalse(identity.matches(sampleURL: url, start: 2, length: 5))
        XCTAssertFalse(identity.matches(
            sampleURL: URL(fileURLWithPath: "/tmp/other.wav"), start: 2, length: 10
        ))
        XCTAssertFalse(identity.matches(sampleURL: nil, start: 2, length: 10))
    }

    func testCloneTrimClampingAndWindowLength() {
        XCTAssertEqual(CloneWizardLogic.effectiveWindowDuration(target: 10, total: 4), 4)
        XCTAssertEqual(CloneWizardLogic.effectiveWindowDuration(target: 10, total: nil), 10)
        XCTAssertEqual(CloneWizardLogic.clampedTrimStart(99, total: 30, window: 10), 20)
        XCTAssertEqual(CloneWizardLogic.clampedTrimStart(-5, total: 30, window: 10), 0)
        XCTAssertEqual(CloneWizardLogic.clampedTrimStart(5, total: nil, window: 10), 0)
    }

    func testCloneImportExtensionSanitization() {
        XCTAssertEqual(CloneWizardLogic.sanitizedImportExtension("MP3"), "mp3")
        XCTAssertEqual(CloneWizardLogic.sanitizedImportExtension("mov"), "mov")
        // Unknown types are rejected, never relabelled ".mov".
        XCTAssertNil(CloneWizardLogic.sanitizedImportExtension("exe"))
        XCTAssertNil(CloneWizardLogic.sanitizedImportExtension(""))
        XCTAssertNil(CloneWizardLogic.sanitizedImportExtension("../../etc"))
        XCTAssertNil(CloneWizardLogic.sanitizedImportExtension("wav.exe"))
    }

    // MARK: - Matrix verify: clone precedence/invariants (2026-12-31)

    func testCloneNameStripsBidiAndZeroWidthSpoofing() {
        XCTAssertEqual(CloneWizardLogic.normalizedVoiceName("Al\u{202E}ex\u{200B}"), "Alex")
        XCTAssertEqual(CloneWizardLogic.normalizedVoiceName("\u{FEFF}Alex"), "Alex")
    }

    func testCloneWindowMathRejectsNonFinite() {
        XCTAssertEqual(CloneWizardLogic.effectiveWindowDuration(target: .nan, total: 30), 0)
        XCTAssertEqual(CloneWizardLogic.effectiveWindowDuration(target: 10, total: .infinity), 10)
        XCTAssertEqual(CloneWizardLogic.clampedTrimStart(.nan, total: 30, window: 10), 0)
        XCTAssertEqual(CloneWizardLogic.clampedTrimStart(5, total: .nan, window: 10), 0)
        XCTAssertEqual(CloneWizardLogic.clampedTrimStart(5, total: 30, window: .infinity), 0)
    }

    func testCloneQualityIdentityBindsFileFingerprintNotJustPath() {
        let url = URL(fileURLWithPath: "/tmp/sample.wav")
        let fp = CloneWizardLogic.SampleFingerprint(size: 100, modified: 42)
        let identity = CloneWizardLogic.WindowIdentity(
            samplePath: url.path, start: 0, length: 10, fingerprint: fp)
        XCTAssertTrue(identity.matches(sampleURL: url, start: 0, length: 10, fingerprint: fp))
        // Same path, replaced bytes: stale report must not pass.
        XCTAssertFalse(identity.matches(
            sampleURL: url, start: 0, length: 10,
            fingerprint: CloneWizardLogic.SampleFingerprint(size: 101, modified: 42)))
        XCTAssertFalse(identity.matches(sampleURL: url, start: 0, length: 10, fingerprint: nil))
    }

    func testClonePendingUploadDefersInsteadOfDroppingOrDiscarding() {
        XCTAssertEqual(
            CloneWizardLogic.pendingUploadDecision(hasSample: false, isRecording: false, isBusy: false),
            .openImporter)
        XCTAssertEqual(
            CloneWizardLogic.pendingUploadDecision(hasSample: true, isRecording: false, isBusy: false),
            .confirmDiscard)
        XCTAssertEqual(
            CloneWizardLogic.pendingUploadDecision(hasSample: true, isRecording: true, isBusy: false),
            .deferBusy)
        XCTAssertEqual(
            CloneWizardLogic.pendingUploadDecision(hasSample: false, isRecording: false, isBusy: true),
            .deferBusy)
    }

    func testCloneCopyCappedRefusesExistingDestinationAndSameFile() throws {
        let dir = try makeTempDir(prefix: "CloneCopyGuard")
        let source = dir.appendingPathComponent("source.bin")
        let existing = dir.appendingPathComponent("existing.bin")
        try Data(repeating: 0x41, count: 64).write(to: source)
        try Data(repeating: 0x42, count: 32).write(to: existing)
        XCTAssertThrowsError(
            try CloneWizardLogic.copyCapped(from: source, to: existing, maxBytes: 4_096))
        // Existing destination is untouched, not truncated-then-deleted.
        XCTAssertEqual(try Data(contentsOf: existing).count, 32)
        XCTAssertThrowsError(
            try CloneWizardLogic.copyCapped(from: source, to: source, maxBytes: 4_096))
        XCTAssertEqual(try Data(contentsOf: source).count, 64)
    }

    func testCloneCopyCappedHonoursCancellationAndRemovesPartial() throws {
        let dir = try makeTempDir(prefix: "CloneCopyCancel")
        let source = dir.appendingPathComponent("source.bin")
        let destination = dir.appendingPathComponent("dest.bin")
        try Data(repeating: 0x41, count: 2_048).write(to: source)
        let flag = CloneWizardLogic.CancellationFlag()
        flag.cancel()
        XCTAssertThrowsError(
            try CloneWizardLogic.copyCapped(
                from: source, to: destination, maxBytes: 4_096,
                isCancelled: { flag.isCancelled })
        ) { error in
            guard case CloneWizardLogic.CopyError.cancelled = error else {
                return XCTFail("expected cancelled, got \(error)")
            }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
    }

    func testCloneCopyCappedEnforcesLimitDuringCopy() throws {
        let dir = try makeTempDir(prefix: "CloneCopy")
        let source = dir.appendingPathComponent("source.bin")
        let destination = dir.appendingPathComponent("dest.bin")
        try Data(repeating: 0x41, count: 2_048).write(to: source)

        try CloneWizardLogic.copyCapped(from: source, to: destination, maxBytes: 4_096)
        XCTAssertEqual(try Data(contentsOf: destination).count, 2_048)

        let oversized = dir.appendingPathComponent("oversized.bin")
        XCTAssertThrowsError(
            try CloneWizardLogic.copyCapped(from: source, to: oversized, maxBytes: 1_024)
        ) { error in
            guard case CloneWizardLogic.CopyError.tooLarge = error else {
                return XCTFail("expected tooLarge, got \(error)")
            }
        }
        // Partial destination must not survive a rejected copy.
        XCTAssertFalse(FileManager.default.fileExists(atPath: oversized.path))
    }
}
