import AVFoundation
import CoreMedia
import Foundation

/// Optional mastering preset applied when saving/polishing generated speech.
enum VoicePolishPreset: String, CaseIterable, Identifiable {
    case off
    case natural
    case warm

    var id: String { rawValue }
    var title: String {
        switch self {
        case .off: return "Off"
        case .natural: return "Natural"
        case .warm: return "Warm"
        }
    }
    static var preferred: VoicePolishPreset {
        get { VoicePolishPreset(rawValue: UserDefaults.standard.string(forKey: "voicePolishPreset") ?? "") ?? .natural }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: "voicePolishPreset") }
    }
}

/// Post-processing for generated speech: silence trimming, optional broadcast
/// warmth/leveling polish, loudness normalisation, and M4A/AAC export.
enum AudioProcessing {
    /// True when two URLs name the same file, including via symlink or
    /// hardlink (standardized-path comparison misses both).
    static func isSameFile(_ lhs: URL, _ rhs: URL) -> Bool {
        if lhs.standardizedFileURL.resolvingSymlinksInPath()
            == rhs.standardizedFileURL.resolvingSymlinksInPath() {
            return true
        }
        let lhsID = (try? lhs.resourceValues(forKeys: [.fileResourceIdentifierKey]))?
            .fileResourceIdentifier
        let rhsID = (try? rhs.resourceValues(forKeys: [.fileResourceIdentifierKey]))?
            .fileResourceIdentifier
        if let lhsID, let rhsID {
            return lhsID.isEqual(rhsID)
        }
        return false
    }

    /// Trims leading/trailing silence, applies optional voice polish DSP, and
    /// peak-normalises to -1 dBFS. Handles 16-bit PCM WAV; others pass through.
    static func processedWAV(_ wavData: Data, polish: VoicePolishPreset = VoicePolishPreset.preferred) -> Data {
        // Whole-file copies multiply peak memory; very large WAVs pass
        // through unpolished rather than risking jetsam.
        guard wavData.count <= 100_000_000,
              let parsed = parsePCM16(wavData) else { return wavData }
        let rawSamples = parsed.samples
        // Relative silence threshold: an absolute -40 dBFS gate cut
        // quiet speech entirely.
        let peakSample = rawSamples.reduce(0) { max($0, abs(Int($1))) }
        let threshold = Int16(min(328, max(16, peakSample / 100)))
        var lo = 0, hi = rawSamples.count
        while lo < hi, abs(Int(rawSamples[lo])) <= Int(threshold) { lo += 1 }
        while hi > lo, abs(Int(rawSamples[hi - 1])) <= Int(threshold) { hi -= 1 }
        guard lo < hi else { return wavData }

        // Keep up to 80 ms of the *original* head/tail silence so
        // words are not clipped. Adding fresh pad silence instead
        // lengthened every processed sentence by ~160 ms, which
        // compounds into audible extra gaps between sentences.
        let pad = min(parsed.sampleRate * 80 / 1000, 4096)
        lo = max(0, lo - pad)
        hi = min(rawSamples.count, hi + pad)
        let trimmedCount = hi - lo
        var floats = [Float](repeating: 0, count: trimmedCount)
        for i in 0..<trimmedCount {
            floats[i] = Float(rawSamples[lo + i]) / 32_767.0
        }

        if polish != .off && parsed.sampleRate > 0 {
            applyHighPass(&floats, sampleRate: Float(parsed.sampleRate), cutoffHz: 75)
            if polish == .warm {
                applyLowShelf(&floats, sampleRate: Float(parsed.sampleRate), freqHz: 180, gainDB: 1.5)
                applyPeakingEQ(&floats, sampleRate: Float(parsed.sampleRate), freqHz: 3000, q: 1.0, gainDB: 1.0)
            }
            applySoftLeveler(&floats, sampleRate: Float(parsed.sampleRate))
        }

        // Gentle 8 ms fade-in / fade-out at clip boundaries.
        let fade = min(floats.count / 4, max(0, parsed.sampleRate * 8 / 1000))
        if fade > 0 {
            for i in 0..<fade {
                let g = Float(0.5 - 0.5 * cos(Double.pi * Double(i) / Double(fade)))
                floats[i] *= g
                floats[floats.count - 1 - i] *= g
            }
        }

        var peak: Float = 0
        for s in floats where s.isFinite {
            let mag = abs(s)
            if mag > peak { peak = mag }
        }
        let target: Float = 0.891 // -1 dBFS
        // Cap +6 dB (was +12 dB): peak-normalising a quiet take
        // amplified its hiss/artefacts with the speech.
        let gain: Float = peak > 0 ? min(target / peak, 2.0) : 1.0

        var samples = [Int16](repeating: 0, count: floats.count)
        for i in floats.indices {
            let v = floats[i].isFinite ? floats[i] * gain : 0
            samples[i] = Int16(max(-32_768, min(32_767, (v * 32_767.0).rounded())))
        }
        return makeWAV(samples: samples, sampleRate: parsed.sampleRate, channels: parsed.channels)
    }

    /// Parity with FluidAudio's short-path post-processing (80 Hz
    /// rumble high-pass + -3 dB high shelf at 6 kHz de-ess). The
    /// streaming/long path has no upstream de-ess, so paragraph
    /// samples were raw Mimi output: harsh/noisy vs the preview.
    static func deEssAndRumble(_ samples: [Float], sampleRate: Float = 24_000) -> [Float] {
        guard sampleRate > 0, !samples.isEmpty else { return samples }
        var x = samples.map { $0.isFinite ? $0 : 0 }
        applyHighPass(&x, sampleRate: sampleRate, cutoffHz: 80)
        applyHighShelf(&x, sampleRate: sampleRate, freqHz: 6_000, gainDB: -3)
        return x
    }

    private static func applyHighShelf(_ x: inout [Float], sampleRate: Float, freqHz: Float, gainDB: Float) {
        let a = powf(10, gainDB / 40)
        let w0 = 2 * Float.pi * freqHz / sampleRate
        let cosW = cosf(w0)
        let alpha = sinf(w0) / 2 * sqrtf(2)
        let twoSqrtAAlpha = 2 * sqrtf(a) * alpha
        let b0 = a * ((a + 1) + (a - 1) * cosW + twoSqrtAAlpha)
        let b1 = -2 * a * ((a - 1) + (a + 1) * cosW)
        let b2 = a * ((a + 1) + (a - 1) * cosW - twoSqrtAAlpha)
        let a0 = (a + 1) - (a - 1) * cosW + twoSqrtAAlpha
        let a1 = 2 * ((a - 1) - (a + 1) * cosW)
        let a2 = (a + 1) - (a - 1) * cosW - twoSqrtAAlpha
        applyBiquad(&x, b0: b0 / a0, b1: b1 / a0, b2: b2 / a0, a1: a1 / a0, a2: a2 / a0)
    }

    private static func applyHighPass(_ x: inout [Float], sampleRate: Float, cutoffHz: Float) {
        let rc = 1.0 / (2.0 * Float.pi * cutoffHz)
        let dt = 1.0 / sampleRate
        let alpha = rc / (rc + dt)
        var prevX: Float = 0
        var prevY: Float = 0
        for i in x.indices {
            let cur = x[i]
            let y = alpha * (prevY + cur - prevX)
            prevX = cur
            prevY = y
            x[i] = y
        }
    }

    private static func applyLowShelf(_ x: inout [Float], sampleRate: Float, freqHz: Float, gainDB: Float) {
        let a = powf(10, gainDB / 40)
        let w0 = 2 * Float.pi * freqHz / sampleRate
        let cosW = cosf(w0)
        let alpha = sinf(w0) / 2 * sqrtf(2)
        let twoSqrtAAlpha = 2 * sqrtf(a) * alpha
        let b0 = a * ((a + 1) - (a - 1) * cosW + twoSqrtAAlpha)
        let b1 = 2 * a * ((a - 1) - (a + 1) * cosW)
        let b2 = a * ((a + 1) - (a - 1) * cosW - twoSqrtAAlpha)
        let a0 = (a + 1) + (a - 1) * cosW + twoSqrtAAlpha
        let a1 = -2 * ((a - 1) + (a + 1) * cosW)
        let a2 = (a + 1) + (a - 1) * cosW - twoSqrtAAlpha
        applyBiquad(&x, b0: b0 / a0, b1: b1 / a0, b2: b2 / a0, a1: a1 / a0, a2: a2 / a0)
    }

    private static func applyPeakingEQ(_ x: inout [Float], sampleRate: Float, freqHz: Float, q: Float, gainDB: Float) {
        let a = powf(10, gainDB / 40)
        let w0 = 2 * Float.pi * freqHz / sampleRate
        let cosW = cosf(w0)
        let alpha = sinf(w0) / (2 * q)
        let b0 = 1 + alpha * a
        let b1 = -2 * cosW
        let b2 = 1 - alpha * a
        let a0 = 1 + alpha / a
        let a1 = -2 * cosW
        let a2 = 1 - alpha / a
        applyBiquad(&x, b0: b0 / a0, b1: b1 / a0, b2: b2 / a0, a1: a1 / a0, a2: a2 / a0)
    }

    private static func applyBiquad(_ x: inout [Float], b0: Float, b1: Float, b2: Float, a1: Float, a2: Float) {
        var z1: Float = 0, z2: Float = 0
        for i in x.indices {
            let input = x[i]
            let output = b0 * input + z1
            z1 = b1 * input - a1 * output + z2
            z2 = b2 * input - a2 * output
            x[i] = output
        }
    }

    /// Gentle 2:1 soft-knee leveler so quieter trailing phrases match main speech level.
    private static func applySoftLeveler(_ x: inout [Float], sampleRate: Float) {
        let threshold: Float = 0.125 // ~ -18 dBFS
        let attack = expf(-1.0 / (sampleRate * 0.015))
        let release = expf(-1.0 / (sampleRate * 0.180))
        var env: Float = 0
        for i in x.indices {
            let mag = abs(x[i])
            env = mag > env ? attack * env + (1 - attack) * mag : release * env + (1 - release) * mag
            if env > threshold {
                let ratio = env / threshold
                let compressed = powf(ratio, -0.5)
                x[i] *= compressed
            }
        }
    }

    /// Exports any AVFoundation-readable audio file as M4A/AAC.
    /// When `disclosureVoiceName` is provided, writes synthetic-voice disclosure
    /// metadata into the M4A container so provenance survives WAV-to-M4A export.
    static func exportM4A(
        from source: URL,
        to destination: URL,
        disclosureVoiceName: String? = nil
    ) async throws {
        guard !isSameFile(source, destination) else {
            throw NSError(domain: "PocketVoice", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: "Export destination must be different from the source file."])
        }
        let asset = AVURLAsset(url: source)
        guard let session = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetAppleM4A) else {
            throw NSError(domain: "PocketVoice", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "M4A export is not available for this file."])
        }
        // Disclosure is unconditional (as in exportM4B): all
        // Pocket Reader audio is synthetic, and an export without
        // a clone name must not lose provenance.
        let description = AVMutableMetadataItem()
        description.identifier = .commonIdentifierDescription
        if let voiceName = disclosureVoiceName?.trimmingCharacters(in: .whitespacesAndNewlines),
           !voiceName.isEmpty {
            description.value = "Synthetic speech generated by Pocket Reader using cloned voice '\(voiceName)'" as NSString
        } else {
            description.value = "Synthetic speech generated by Pocket Reader" as NSString
        }
        description.dataType = kCMMetadataBaseDataType_UTF8 as String
        let software = AVMutableMetadataItem()
        software.identifier = .iTunesMetadataEncodingTool
        software.value = "Pocket Reader" as NSString
        software.dataType = kCMMetadataBaseDataType_UTF8 as String
        session.metadata = [description, software]
        // Stage in an owned subdirectory, not as a hidden file in
        // the destination parent: hidden staging in the shared
        // temporary root can vanish before publish (see exportM4B).
        let destinationParent = destination.deletingLastPathComponent()
        try FileManager.default.createDirectory(
            at: destinationParent, withIntermediateDirectories: true)
        let stagingDirectory = destinationParent
            .appendingPathComponent(".pocketvoice-m4a-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: stagingDirectory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: stagingDirectory) }
        let staging = stagingDirectory.appendingPathComponent("staging.m4a")
        try await session.export(to: staging, as: .m4a)
        // A cancellation landing during export must not publish.
        try Task.checkCancellation()
        let fm = FileManager.default
        if fm.fileExists(atPath: destination.path) {
            _ = try fm.replaceItemAt(destination, withItemAt: staging)
        } else {
            try fm.moveItem(at: staging, to: destination)
        }
    }

    struct AudioChapterInput: Sendable {
        var title: String
        var url: URL
    }

    /// Concatenates one or more chapter audio files into a single `.m4b` audiobook
    /// container with embedded QuickTime chapter markers, title, author, and optional artwork.
    static func exportM4B(
        chapters: [AudioChapterInput],
        title: String,
        author: String? = nil,
        artworkData: Data? = nil,
        disclosureVoiceName: String? = nil,
        to destination: URL
    ) async throws {
        guard !chapters.isEmpty else {
            throw NSError(
                domain: "PocketVoice",
                code: 10,
                userInfo: [NSLocalizedDescriptionKey: "No offline chapters available to export."]
            )
        }
        let composition = AVMutableComposition()
        guard let compTrack = composition.addMutableTrack(
            withMediaType: .audio,
            preferredTrackID: kCMPersistentTrackID_Invalid
        ) else {
            throw NSError(
                domain: "PocketVoice",
                code: 11,
                userInfo: [NSLocalizedDescriptionKey: "Could not create audiobook composition track."]
            )
        }

        var cursor = CMTime.zero
        var chapterRanges: [(title: String, start: CMTime, duration: CMTime)] = []
        for chapter in chapters {
            let asset = AVURLAsset(url: chapter.url)
            let tracks = try await asset.loadTracks(withMediaType: .audio)
            // Never silently skip a chapter and report success.
            guard let sourceTrack = tracks.first else {
                throw NSError(
                    domain: "PocketVoice",
                    code: 20,
                    userInfo: [NSLocalizedDescriptionKey: "Chapter \"\(chapter.title)\" has no readable audio track; audiobook export cancelled."]
                )
            }
            let duration = try await asset.load(.duration)
            guard duration.isNumeric && duration > .zero else {
                throw NSError(
                    domain: "PocketVoice",
                    code: 21,
                    userInfo: [NSLocalizedDescriptionKey: "Chapter \"\(chapter.title)\" has no readable duration; audiobook export cancelled."]
                )
            }
            let range = CMTimeRange(start: .zero, duration: duration)
            try compTrack.insertTimeRange(range, of: sourceTrack, at: cursor)
            let cleanTitle = chapter.title.trimmingCharacters(in: .whitespacesAndNewlines)
            chapterRanges.append((
                title: cleanTitle.isEmpty ? "Chapter \(chapterRanges.count + 1)" : cleanTitle,
                start: cursor,
                duration: duration
            ))
            cursor = CMTimeAdd(cursor, duration)
        }

        guard !chapterRanges.isEmpty else {
            throw NSError(
                domain: "PocketVoice",
                code: 12,
                userInfo: [NSLocalizedDescriptionKey: "No readable audio tracks were found for export."]
            )
        }

        guard !chapters.contains(where: { isSameFile($0.url, destination) }) else {
            throw NSError(
                domain: "PocketVoice",
                code: 17,
                userInfo: [NSLocalizedDescriptionKey: "Export destination must be different from the input chapter files."]
            )
        }

        // Destination/staging root (CI run 287: the combined .m4b
        // "doesn't exist" after export): never stage as a hidden file
        // directly in the destination's parent. Callers pass a
        // destination in the shared temporaryDirectory root, where a
        // hidden staging file can vanish between finishWriting and the
        // move (tmp-root cleanup / other writers), surfacing only as a
        // bare NSCocoa "file doesn't exist" with no paths. Stage inside
        // a dedicated, owned subdirectory of the destination parent
        // (same volume, so the final move/replace stays atomic), with a
        // plain non-hidden filename, and always remove that directory.
        let destinationParent = destination.deletingLastPathComponent()
        try FileManager.default.createDirectory(
            at: destinationParent,
            withIntermediateDirectories: true
        )
        let stagingDirectory = destinationParent
            .appendingPathComponent(".pocketvoice-m4b-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: stagingDirectory,
            withIntermediateDirectories: false
        )
        defer { try? FileManager.default.removeItem(at: stagingDirectory) }
        let staging = stagingDirectory.appendingPathComponent("staging.mp4")

        let reader = try AVAssetReader(asset: composition)
        let readerSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: 24_000,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ]
        let readerOutput = AVAssetReaderTrackOutput(track: compTrack, outputSettings: readerSettings)
        readerOutput.alwaysCopiesSampleData = false
        guard reader.canAdd(readerOutput) else {
            throw NSError(
                domain: "PocketVoice",
                code: 13,
                userInfo: [NSLocalizedDescriptionKey: "Could not read chapter audio for audiobook export."]
            )
        }
        reader.add(readerOutput)

        // Container is MPEG-4 (.mp4 staging), published under the
        // .m4b name. The writer writes AUDIO ONLY (plus container
        // metadata: title/author/disclosure/artwork in ilst). The
        // chapter track is injected afterwards by patching MP4
        // atoms (injectChapterTrack below): AVFoundation fully
        // supports *reading* chapter marks but offers no authoring
        // route -- a .text AVAssetWriterInput with a chapterList
        // association completes yet the association/samples are
        // not carried into the file, so readback reported
        // chapters == [] (CI 2027-01-01, FigExport -12785), and
        // earlier variants failed in the writer itself
        // (TextDescBridge -12712). Do not re-add a text writer
        // input or flip the staging container to chase this.
        let writer = try AVAssetWriter(outputURL: staging, fileType: .mp4)
        let outputSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 24_000,
            AVNumberOfChannelsKey: 1,
            AVEncoderBitRateKey: 64_000,
        ]
        let audioInput = AVAssetWriterInput(mediaType: .audio, outputSettings: outputSettings)
        audioInput.languageCode = "eng"
        audioInput.extendedLanguageTag = "en"
        audioInput.expectsMediaDataInRealTime = false
        guard writer.canAdd(audioInput) else {
            throw NSError(
                domain: "PocketVoice",
                code: 14,
                userInfo: [NSLocalizedDescriptionKey: "Could not configure AAC encoder for audiobook export."]
            )
        }
        writer.add(audioInput)

        // Common container metadata (title, author, encoding tool, optional cover).
        var containerMeta: [AVMetadataItem] = []
        // Chapter/container language, in the three forms AVFoundation
        // uses in three different places — do not conflate them:
        //  * metadata items: Locale + BCP 47 extendedLanguageTag ("en")
        //  * the chapter *track*: BOTH forms are required.
        //    languageCode is ISO 639-2/T ("eng"; "en" there throws an
        //    NSException) and writes the mdhd packed language, while
        //    extendedLanguageTag is BCP 47 ("en") and writes the elng
        //    atom AVFoundation derives availableChapterLocales from.
        //    Setting only languageCode left availableChapterLocales
        //    empty, so the chapters were undiscoverable even when the
        //    file was written (CI testExportM4B...).
        let metadataLocale = Locale(identifier: "en")
        let titleItem = AVMutableMetadataItem()
        titleItem.locale = metadataLocale
        titleItem.extendedLanguageTag = "en"
        titleItem.identifier = .commonIdentifierTitle
        titleItem.value = title as NSString
        titleItem.dataType = kCMMetadataBaseDataType_UTF8 as String
        containerMeta.append(titleItem)

        if let author = author?.trimmingCharacters(in: .whitespacesAndNewlines), !author.isEmpty {
            // iTunes key space, not common: with the .mp4 staging
            // container the writer silently drops a
            // commonIdentifierArtist item (title/description survive,
            // author does not — CI main c3f0e98, commonMetadata read
            // back "Test Audiobook Synthetic speech..." with no
            // author). iTunesMetadataArtist writes ilst ©ART, which
            // commonMetadata maps back to the common artist.
            let artistItem = AVMutableMetadataItem()
            artistItem.identifier = .iTunesMetadataArtist
            artistItem.value = author as NSString
            artistItem.dataType = kCMMetadataBaseDataType_UTF8 as String
            containerMeta.append(artistItem)
        }

        let software = AVMutableMetadataItem()
        software.identifier = .iTunesMetadataEncodingTool
        software.value = "Pocket Reader" as NSString
        software.dataType = kCMMetadataBaseDataType_UTF8 as String
        containerMeta.append(software)

        // Synthetic-voice disclosure, like M4A: cloned-voice audiobooks
        // must not lose provenance. All Pocket Reader audio is synthetic,
        // so disclosure is unconditional; the clone name is included
        // when the caller provides it.
        let disclosure = AVMutableMetadataItem()
        disclosure.identifier = .commonIdentifierDescription
        if let voiceName = disclosureVoiceName?.trimmingCharacters(in: .whitespacesAndNewlines),
           !voiceName.isEmpty {
            disclosure.value = "Synthetic speech generated by Pocket Reader using cloned voice '\(voiceName)'" as NSString
        } else {
            disclosure.value = "Synthetic speech generated by Pocket Reader" as NSString
        }
        disclosure.dataType = kCMMetadataBaseDataType_UTF8 as String
        containerMeta.append(disclosure)

        if let artworkData, !artworkData.isEmpty {
            let artItem = AVMutableMetadataItem()
            artItem.identifier = .commonIdentifierArtwork
            artItem.value = artworkData as NSData
            let isPNG = artworkData.starts(with: [0x89, 0x50, 0x4E, 0x47])
            artItem.dataType = (isPNG ? kCMMetadataBaseDataType_PNG : kCMMetadataBaseDataType_JPEG) as String
            containerMeta.append(artItem)
        }
        writer.metadata = containerMeta

        // No chapter writer input here (see container comment
        // above): chapters are atom-injected after finishWriting.

        guard writer.startWriting() else {
            if FileManager.default.fileExists(atPath: staging.path) {
                try? FileManager.default.removeItem(at: staging)
            }
            throw writer.error ?? NSError(
                domain: "PocketVoice",
                code: 15,
                userInfo: [NSLocalizedDescriptionKey: "Could not start audiobook writer."]
            )
        }
        guard reader.startReading() else {
            // cancelWriting deletes the staging file itself; a second
            // removeItem here is the double-remove that surfaced as
            // '"staging.mp4" couldn't be removed' on CI.
            if writer.status == .writing { writer.cancelWriting() }
            if FileManager.default.fileExists(atPath: staging.path) {
                try? FileManager.default.removeItem(at: staging)
            }
            throw reader.error ?? NSError(
                domain: "PocketVoice",
                code: 16,
                userInfo: [NSLocalizedDescriptionKey: "Could not start reading audiobook chapters."]
            )
        }
        writer.startSession(atSourceTime: .zero)

        var exportCompleted = false
        defer {
            if !exportCompleted {
                // Single-owner, idempotent cleanup: cancelWriting
                // deletes staging, and after a publish move staging no
                // longer exists at this path. Cancelling a completed/
                // failed/cancelled writer (or removing staging again)
                // re-attempts that removal and overwrites writer.error
                // with the ENOENT removal error, masking the real one.
                if writer.status == .writing { writer.cancelWriting() }
                reader.cancelReading()
                if FileManager.default.fileExists(atPath: staging.path) {
                    try? FileManager.default.removeItem(at: staging)
                }
            }
        }


        final class TransferState: @unchecked Sendable {
            private let lock = NSLock()
            private var didResume = false
            private var cancelled = false
            private var continuation: CheckedContinuation<Void, Error>?

            var isCancelled: Bool {
                lock.lock()
                let value = cancelled
                lock.unlock()
                return value
            }

            func cancel() {
                lock.lock()
                cancelled = true
                lock.unlock()
            }

            func attach(_ continuation: CheckedContinuation<Void, Error>) {
                lock.lock()
                if didResume {
                    lock.unlock()
                    continuation.resume(throwing: CancellationError())
                    return
                }
                self.continuation = continuation
                lock.unlock()
            }

            func finish(_ result: Result<Void, Error>) {
                lock.lock()
                guard !didResume else {
                    lock.unlock()
                    return
                }
                didResume = true
                let cont = continuation
                continuation = nil
                lock.unlock()
                cont?.resume(with: result)
            }
        }

        let transferQueue = DispatchQueue(label: "com.pocketvoice.m4b-export")
        let transferState = TransferState()
        do {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    transferState.attach(continuation)
                    if Task.isCancelled || transferState.isCancelled {
                        transferState.cancel()
                        transferQueue.async {
                            audioInput.markAsFinished()
                            reader.cancelReading()
                            if writer.status == .writing { writer.cancelWriting() }
                            transferState.finish(.failure(CancellationError()))
                        }
                        return
                    }
                    audioInput.requestMediaDataWhenReady(on: transferQueue) {
                        while audioInput.isReadyForMoreMediaData {
                            if transferState.isCancelled {
                                audioInput.markAsFinished()
                                reader.cancelReading()
                                if writer.status == .writing { writer.cancelWriting() }
                                transferState.finish(.failure(CancellationError()))
                                return
                            }
                            if let sampleBuffer = readerOutput.copyNextSampleBuffer() {
                                if !audioInput.append(sampleBuffer) {
                                    reader.cancelReading()
                                    transferState.finish(.failure(writer.error ?? NSError(
                                        domain: "PocketVoice",
                                        code: 17,
                                        userInfo: [NSLocalizedDescriptionKey: "Failed while encoding audiobook audio."]
                                    )))
                                    return
                                }
                            } else {
                                audioInput.markAsFinished()
                                if reader.status == .failed {
                                    transferState.finish(.failure(reader.error ?? NSError(
                                        domain: "PocketVoice",
                                        code: 18,
                                        userInfo: [NSLocalizedDescriptionKey: "Failed while reading audiobook chapters."]
                                    )))
                                } else {
                                    transferState.finish(.success(()))
                                }
                                return
                            }
                        }
                    }
                }
            } onCancel: {
                transferState.cancel()
                transferQueue.async {
                    audioInput.markAsFinished()
                    reader.cancelReading()
                    if writer.status == .writing { writer.cancelWriting() }
                    transferState.finish(.failure(CancellationError()))
                }
            }
            try Task.checkCancellation()
            await writer.finishWriting()
            // finishWriting is not cancellation-responsive; honour a
            // cancellation that landed during it instead of committing.
            try Task.checkCancellation()
            guard writer.status == .completed else {
                throw NSError(
                    domain: "PocketVoice",
                    code: 19,
                    userInfo: [NSLocalizedDescriptionKey:
                        "Audiobook export did not complete cleanly (writer status: \(writer.status.rawValue), staging exists: \(FileManager.default.fileExists(atPath: staging.path))): \(writer.error?.localizedDescription ?? "no writer error")"]
                )
            }
            let fm = FileManager.default
            let stagingSize = (try? fm.attributesOfItem(atPath: staging.path)[.size] as? NSNumber)?.int64Value ?? 0
            guard stagingSize > 0 else {
                throw NSError(
                    domain: "PocketVoice",
                    code: 25,
                    userInfo: [NSLocalizedDescriptionKey: "Audiobook export produced no file."]
                )
            }
            // Atom-inject the chapter track (QuickTime text trak +
            // tref/chap from the audio track + Nero chpl) into the
            // finished audio-only staging file, preserving the
            // writer's ilst metadata (title/author/disclosure).
            let patched = stagingDirectory.appendingPathComponent("patched.m4b")
            try Self.injectChapterTrack(
                from: staging, to: patched,
                chapters: chapterRanges.map {
                    (title: $0.title,
                     startMs: Int(($0.start.seconds * 1000).rounded()),
                     endMs: Int((($0.start + $0.duration).seconds * 1000).rounded()))
                })
            try fm.removeItem(at: staging)
            try fm.moveItem(at: patched, to: staging)
            do {
                if fm.fileExists(atPath: destination.path) {
                    _ = try fm.replaceItemAt(destination, withItemAt: staging)
                } else {
                    try fm.moveItem(at: staging, to: destination)
                }
            } catch {
                // Name both paths: a bare "file doesn't exist" here is
                // undiagnosable (CI run 287).
                throw NSError(
                    domain: "PocketVoice",
                    code: 27,
                    userInfo: [NSLocalizedDescriptionKey:
                        "Audiobook export could not publish \(destination.path) from staging \(staging.path) (staging exists: \(fm.fileExists(atPath: staging.path))): \(error.localizedDescription)"]
                )
            }
            // Staging has been moved/replaced onto the destination:
            // from here cleanup must never cancel the writer or remove
            // the staging path again (double-remove after move).
            exportCompleted = true
            // Never report success without the destination on disk.
            let destinationSize = (try? fm.attributesOfItem(atPath: destination.path)[.size] as? NSNumber)?.int64Value ?? 0
            guard destinationSize > 0 else {
                throw NSError(
                    domain: "PocketVoice",
                    code: 26,
                    userInfo: [NSLocalizedDescriptionKey:
                        "Audiobook export finished but destination \(destination.path) is missing or empty."]
                )
            }
        } catch {
            if writer.status == .writing { writer.cancelWriting() }
            reader.cancelReading()
            if FileManager.default.fileExists(atPath: staging.path) {
                try? FileManager.default.removeItem(at: staging)
            }
            throw error
        }
    }

    // MARK: - M4B chapter atom injection

    /// AVFoundation reads MP4 chapter marks but cannot author them:
    /// a `.text` writer input + `chapterList` association is dropped
    /// from the finished file (readback `chapters == []`). So the
    /// chapter track is muxed in afterwards at the atom level,
    /// mirroring Apple-authored ("golden") chapter files:
    /// a QuickTime `text` trak (1000 Hz, language eng/elng en) referenced
    /// from the audio trak via `tref/chap`, plus a Nero `chpl` list
    /// for non-Apple players. The writer's `moov` (including `ilst`
    /// title/author/disclosure/artwork) is preserved; only chunk
    /// offsets are shifted for the rebuilt `ftyp`+`mdat`+`moov`
    /// layout. Audio payload is stream-copied, never loaded whole.
    private static func injectChapterTrack(
        from source: URL,
        to destination: URL,
        chapters rawChapters: [(title: String, startMs: Int, endMs: Int)]
    ) throws {
        func fail(_ message: String) -> NSError {
            NSError(domain: "PocketVoice", code: 28,
                    userInfo: [NSLocalizedDescriptionKey: message])
        }
        guard !rawChapters.isEmpty else { throw fail("No chapters to embed in audiobook export.") }
        let baseMs = rawChapters[0].startMs
        let chapters = rawChapters.map {
            (title: $0.title, startMs: max(0, $0.startMs - baseMs),
             endMs: max(0, $0.endMs - baseMs))
        }
        let totalMs = max(chapters.last!.endMs, chapters.last!.startMs + 1)

        // -- byte helpers -------------------------------------------------
        func be16(_ v: UInt16) -> [UInt8] { [UInt8(v >> 8), UInt8(v & 0xFF)] }
        func be32(_ v: UInt32) -> [UInt8] {
            [UInt8(v >> 24), UInt8((v >> 16) & 0xFF), UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF)]
        }
        func be64(_ v: UInt64) -> [UInt8] { be32(UInt32(v >> 32)) + be32(UInt32(v & 0xFFFF_FFFF)) }
        func readBE32(_ b: [UInt8], _ o: Int) -> UInt32 {
            (UInt32(b[o]) << 24) | (UInt32(b[o + 1]) << 16) | (UInt32(b[o + 2]) << 8) | UInt32(b[o + 3])
        }
        func readBE64(_ b: [UInt8], _ o: Int) -> UInt64 {
            (UInt64(readBE32(b, o)) << 32) | UInt64(readBE32(b, o + 4))
        }
        func box(_ type: String, _ payload: [UInt8]) -> [UInt8] {
            be32(UInt32(payload.count + 8)) + Array(type.utf8) + payload
        }
        func fullBox(_ type: String, _ version: UInt8, _ flags: UInt32, _ payload: [UInt8]) -> [UInt8] {
            box(type, [version, UInt8((flags >> 16) & 0xFF), UInt8((flags >> 8) & 0xFF),
                       UInt8(flags & 0xFF)] + payload)
        }
        func truncatedUTF8(_ title: String, maxBytes: Int) -> [UInt8] {
            var bytes = Array(title.utf8.prefix(maxBytes))
            while !bytes.isEmpty, String(bytes: bytes, encoding: .utf8) == nil {
                bytes.removeLast()
            }
            return bytes
        }
        struct BoxInfo { let type: String; let offset: Int; let size: Int; let headerSize: Int }
        func parseBoxes(_ b: [UInt8], from: Int, to: Int) -> [BoxInfo] {
            var out: [BoxInfo] = []
            var i = from
            while i + 8 <= to {
                var size = Int(readBE32(b, i))
                var header = 8
                if size == 1 {
                    guard i + 16 <= to else { break }
                    let large = readBE64(b, i + 8)
                    guard large <= UInt64(to - i) else { break }
                    size = Int(large); header = 16
                } else if size == 0 {
                    size = to - i
                }
                guard size >= header, i + size <= to else { break }
                out.append(BoxInfo(type: String(decoding: b[(i + 4)..<(i + 8)], as: UTF8.self),
                                   offset: i, size: size, headerSize: header))
                i += size
            }
            return out
        }
        func children(_ b: [UInt8], _ parent: BoxInfo) -> [BoxInfo] {
            parseBoxes(b, from: parent.offset + parent.headerSize, to: parent.offset + parent.size)
        }

        // -- locate top-level boxes in the writer output ------------------
        let reader = try FileHandle(forReadingFrom: source)
        defer { try? reader.close() }
        let fileSize = try reader.seekToEnd()
        struct TopBox { let type: String; let offset: UInt64; let size: UInt64; let headerSize: UInt64 }
        var top: [TopBox] = []
        var cursor: UInt64 = 0
        while cursor + 8 <= fileSize {
            try reader.seek(toOffset: cursor)
            guard let head = try reader.read(upToCount: 16), head.count >= 8 else { break }
            let headBytes = [UInt8](head)
            var size = UInt64(readBE32(headBytes, 0))
            var header: UInt64 = 8
            if size == 1 {
                guard head.count >= 16 else { break }
                size = readBE64(headBytes, 8); header = 16
            } else if size == 0 {
                size = fileSize - cursor
            }
            guard size >= header, cursor + size <= fileSize else { break }
            top.append(TopBox(type: String(decoding: headBytes[4..<8], as: UTF8.self),
                              offset: cursor, size: size, headerSize: header))
            cursor += size
        }
        guard let ftyp = top.first(where: { $0.type == "ftyp" }),
              let moovBox = top.first(where: { $0.type == "moov" }),
              let mdat = top.first(where: { $0.type == "mdat" }) else {
            throw fail("Audiobook export staging file is missing ftyp/moov/mdat; cannot embed chapters.")
        }
        guard moovBox.size <= 512 * 1024 * 1024 else {
            throw fail("Audiobook export metadata is unexpectedly large; cannot embed chapters.")
        }
        try reader.seek(toOffset: moovBox.offset)
        guard let moovData = try reader.read(upToCount: Int(moovBox.size)),
              moovData.count == Int(moovBox.size) else {
            throw fail("Could not read audiobook export metadata to embed chapters.")
        }
        var moov = [UInt8](moovData)

        // -- chapter samples + rebuilt layout -----------------------------
        // QuickTime text sample: 16-bit length + UTF-8 title + `encd`
        // atom (value 0x100 = UTF-8), the form Apple's own chapter
        // tracks and ffmpeg's muxer write. Without `encd` plain
        // QuickTime text is Mac Roman.
        let samples: [[UInt8]] = chapters.map { chapter in
            let title = truncatedUTF8(chapter.title, maxBytes: 65_535)
            return be16(UInt16(title.count)) + title
                + be32(12) + Array("encd".utf8) + be32(0x100)
        }
        let samplesSize = samples.reduce(0) { $0 + $1.count }
        let mdatPayloadSize = mdat.size - mdat.headerSize
        let mdatHeaderSize: UInt64 =
            (mdatPayloadSize + UInt64(samplesSize) + 8 > UInt64(UInt32.max)) ? 16 : 8
        // Audio chunk offsets shift by the mdat payload's move.
        let delta = Int64(ftyp.size + mdatHeaderSize) - Int64(mdat.offset + mdat.headerSize)
        var chapterOffsets: [UInt64] = []
        var nextOffset = ftyp.size + mdatHeaderSize + mdatPayloadSize
        for sample in samples {
            chapterOffsets.append(nextOffset)
            nextOffset += UInt64(sample.count)
        }

        // -- patch moov ----------------------------------------------------
        let moovChildren = parseBoxes(moov, from: 8, to: moov.count)
        guard let mvhd = moovChildren.first(where: { $0.type == "mvhd" }) else {
            throw fail("Audiobook export metadata has no mvhd; cannot embed chapters.")
        }
        let mvhdVersion = moov[mvhd.offset + 8]
        let movieTimescale: UInt32
        let nextTrackIDOffset: Int
        if mvhdVersion == 1 {
            movieTimescale = readBE32(moov, mvhd.offset + 28)
            nextTrackIDOffset = mvhd.offset + 8 + 4 + 8 + 8 + 4 + 8 + 4 + 2 + 2 + 8 + 36 + 24
        } else {
            movieTimescale = readBE32(moov, mvhd.offset + 20)
            nextTrackIDOffset = mvhd.offset + 8 + 4 + 4 + 4 + 4 + 4 + 4 + 2 + 2 + 8 + 36 + 24
        }
        let traks = moovChildren.filter { $0.type == "trak" }
        var maxTrackID: UInt32 = 0
        var audioTrakOffset: Int?
        for trak in traks {
            let trakChildren = children(moov, trak)
            if let tkhd = trakChildren.first(where: { $0.type == "tkhd" }) {
                let idOffset = tkhd.offset + (moov[tkhd.offset + 8] == 1 ? 28 : 20)
                maxTrackID = max(maxTrackID, readBE32(moov, idOffset))
            }
            guard let mdia = trakChildren.first(where: { $0.type == "mdia" }) else { continue }
            let mdiaChildren = children(moov, mdia)
            if let hdlr = mdiaChildren.first(where: { $0.type == "hdlr" }),
               String(decoding: moov[(hdlr.offset + 16)..<(hdlr.offset + 20)], as: UTF8.self) == "soun" {
                audioTrakOffset = trak.offset
            }
            // Shift existing chunk offsets for the rebuilt layout.
            guard let minf = mdiaChildren.first(where: { $0.type == "minf" }),
                  let stbl = children(moov, minf).first(where: { $0.type == "stbl" }) else { continue }
            for table in children(moov, stbl) where table.type == "stco" || table.type == "co64" {
                let count = Int(readBE32(moov, table.offset + 12))
                for index in 0..<count {
                    guard table.offset + 16 + (table.type == "stco" ? 4 : 8) * (index + 1) <= moov.count else {
                        throw fail("Audiobook chunk table is truncated while embedding chapters.")
                    }
                    if table.type == "stco" {
                        let p = table.offset + 16 + 4 * index
                        let shifted = Int64(readBE32(moov, p)) + delta
                        guard shifted >= 0, shifted <= Int64(UInt32.max) else {
                            throw fail("Audiobook chunk offset out of range while embedding chapters.")
                        }
                        moov.replaceSubrange(p..<(p + 4), with: be32(UInt32(shifted)))
                    } else {
                        let p = table.offset + 16 + 8 * index
                        let shifted = Int64(readBE64(moov, p)) + delta
                        guard shifted >= 0 else {
                            throw fail("Audiobook chunk offset out of range while embedding chapters.")
                        }
                        moov.replaceSubrange(p..<(p + 8), with: be64(UInt64(shifted)))
                    }
                }
            }
        }
        guard let audioOffset = audioTrakOffset ?? traks.first?.offset else {
            throw fail("Audiobook export has no audio track to attach chapters to.")
        }
        let chapterTrackID = maxTrackID + 1
        let currentNext = readBE32(moov, nextTrackIDOffset)
        moov.replaceSubrange(nextTrackIDOffset..<(nextTrackIDOffset + 4),
                             with: be32(max(currentNext, chapterTrackID + 1)))

        // Chapter trak, QuickTime text layout (1000 Hz), mirroring
        // the atom structure ffmpeg/Apple chapter tracks carry.
        // NOT tx3g: a tx3g sample entry made AVFoundation report
        // the chapter groups and locale correctly but with no title
        // items (CI main c3f0e98: groups 2/1, titles []), because
        // chapter titles are read from a QuickTime `text` track.
        let durationMovie = UInt32(min(
            Int64(UInt32.max),
            (Int64(totalMs) * Int64(max(movieTimescale, 1)) + 500) / 1000))
        // tkhd flags 2 = in-movie, not enabled: chapter tracks are
        // disabled tracks (ffmpeg/Apple golden files).
        let tkhd = fullBox("tkhd", 0, 2,
            be32(0) + be32(0) + be32(chapterTrackID) + be32(0) + be32(durationMovie)
            + [UInt8](repeating: 0, count: 8)
            + be16(0) + be16(0) + be16(0) + be16(0) // layer, alternateGroup, volume, reserved
            + be32(0x0001_0000) + be32(0) + be32(0) + be32(0) + be32(0x0001_0000)
            + be32(0) + be32(0) + be32(0) + be32(0x4000_0000)
            + be32(0) + be32(0)) // width, height
        let packedLanguage: UInt16 =
            (UInt16(UInt8(ascii: "e") - 0x60) << 10)
            | (UInt16(UInt8(ascii: "n") - 0x60) << 5)
            | UInt16(UInt8(ascii: "g") - 0x60)
        let mdhd = fullBox("mdhd", 0, 0,
            be32(0) + be32(0) + be32(1000) + be32(UInt32(totalMs))
            + be16(packedLanguage) + be16(0))
        let hdlr = fullBox("hdlr", 0, 0,
            be32(0) + Array("text".utf8) + [UInt8](repeating: 0, count: 12)
            + Array("Chapter Titles".utf8) + [0])
        let elng = fullBox("elng", 0, 0, Array("en".utf8) + [0])
        // gmhd (gmin + text media info), the minf header a
        // QuickTime text track carries — not nmhd. Payload mirrors
        // ffmpeg's chapter-track gmhd byte for byte.
        let gmhd = box("gmhd",
            box("gmin", be32(0) + be16(0x40) + be16(0x8000) + be16(0x8000) + be16(0x8000)
                + be16(0) + be16(0))
            + box("text",
                  // identity matrix
                  be32(0x0001_0000) + be32(0) + be32(0)
                  + be32(0) + be32(0x0001_0000) + be32(0)
                  + be32(0) + be32(0) + be32(0x4000_0000)))
        let dinf = box("dinf", fullBox("dref", 0, 0,
            be32(1) + fullBox("url ", 0, 1, [])))
        // QuickTime `text` sample description, mirroring ffmpeg's
        // chapter track: reserved + dataReferenceIndex,
        // displayFlags 1 (dfDontDisplay — chapter titles are not
        // rendered), justification, background colour, default
        // text box, font number 1, then an ftab naming font 1.
        let ftab = box("ftab", be16(1) + be16(1) + [0])
        let textEntry = box("text",
            [UInt8](repeating: 0, count: 6) + be16(1) // reserved, dataReferenceIndex
            + be32(1) // displayFlags: dfDontDisplay
            + be32(0) // textJustification
            + [UInt8](repeating: 0, count: 6) // background colour
            + [UInt8](repeating: 0, count: 8) // default text box
            + be16(1) + be16(0) // font number, font face
            + [UInt8](repeating: 0, count: 4) // reserved
            + ftab)
        let stsd = fullBox("stsd", 0, 0, be32(1) + textEntry)
        var sttsPayload = be32(UInt32(chapters.count))
        for index in chapters.indices {
            let end = index + 1 < chapters.count ? chapters[index + 1].startMs : chapters[index].endMs
            sttsPayload += be32(1) + be32(UInt32(max(1, end - chapters[index].startMs)))
        }
        let stts = fullBox("stts", 0, 0, sttsPayload)
        let stsc = fullBox("stsc", 0, 0, be32(1) + be32(1) + be32(1) + be32(1))
        var stszPayload = be32(0) + be32(UInt32(samples.count))
        for sample in samples { stszPayload += be32(UInt32(sample.count)) }
        let stsz = fullBox("stsz", 0, 0, stszPayload)
        let chunkTable: [UInt8]
        if let last = chapterOffsets.last, last > UInt64(UInt32.max) {
            var payload = be32(UInt32(chapterOffsets.count))
            for offset in chapterOffsets { payload += be64(offset) }
            chunkTable = fullBox("co64", 0, 0, payload)
        } else {
            var payload = be32(UInt32(chapterOffsets.count))
            for offset in chapterOffsets { payload += be32(UInt32(offset)) }
            chunkTable = fullBox("stco", 0, 0, payload)
        }
        let stbl = box("stbl", stsd + stts + stsc + stsz + chunkTable)
        let chapterTrak = box("trak",
            tkhd + box("mdia", mdhd + hdlr + elng + box("minf", gmhd + dinf + stbl)))

        // Nero chpl for non-Apple players (AVFoundation ignores it).
        var chplPayload = be32(0) + [UInt8(min(chapters.count, 255))]
        for chapter in chapters.prefix(255) {
            let title = truncatedUTF8(chapter.title, maxBytes: 255)
            chplPayload += be64(UInt64(chapter.startMs) * 10_000) + [UInt8(title.count)] + title
        }
        let chpl = fullBox("chpl", 1, 0, chplPayload)

        // Rebuild moov: tref/chap on the audio trak, chapter trak
        // before udta, chpl inside udta; everything else verbatim.
        var moovPayload: [UInt8] = []
        var insertedChapterTrak = false
        for child in moovChildren {
            var raw = Array(moov[child.offset..<(child.offset + child.size)])
            if child.type == "trak", child.offset == audioOffset {
                let trakChildren = parseBoxes(raw, from: 8, to: raw.count)
                var parts: [UInt8] = []
                for trakChild in trakChildren {
                    let childRaw = Array(raw[trakChild.offset..<(trakChild.offset + trakChild.size)])
                    if trakChild.type == "tref" {
                        let kept = parseBoxes(childRaw, from: 8, to: childRaw.count)
                            .filter { $0.type != "chap" }
                            .flatMap { Array(childRaw[$0.offset..<($0.offset + $0.size)]) }
                        parts += box("tref", kept + box("chap", be32(chapterTrackID)))
                    } else {
                        parts += childRaw
                        if trakChild.type == "tkhd",
                           !trakChildren.contains(where: { $0.type == "tref" }) {
                            parts += box("tref", box("chap", be32(chapterTrackID)))
                        }
                    }
                }
                raw = box("trak", parts)
            }
            if child.type == "udta" {
                let kept = parseBoxes(raw, from: 8, to: raw.count)
                    .filter { $0.type != "chpl" }
                    .flatMap { Array(raw[$0.offset..<($0.offset + $0.size)]) }
                moovPayload += chapterTrak
                insertedChapterTrak = true
                raw = box("udta", kept + chpl)
            }
            moovPayload += raw
        }
        if !insertedChapterTrak {
            moovPayload += chapterTrak + box("udta", chpl)
        }
        let patchedMoov = box("moov", moovPayload)

        // -- write rebuilt file: ftyp, mdat (+samples), moov, rest -------
        FileManager.default.createFile(atPath: destination.path, contents: nil)
        let writer = try FileHandle(forWritingTo: destination)
        defer { try? writer.close() }
        func copyRange(offset: UInt64, length: UInt64) throws {
            try reader.seek(toOffset: offset)
            var remaining = length
            while remaining > 0 {
                let chunk = Int(min(remaining, 1 << 20))
                guard let data = try reader.read(upToCount: chunk), !data.isEmpty else {
                    throw fail("Audiobook export staging file ended early while embedding chapters.")
                }
                try writer.write(contentsOf: data)
                remaining -= UInt64(data.count)
            }
        }
        try copyRange(offset: ftyp.offset, length: ftyp.size)
        if mdatHeaderSize == 16 {
            try writer.write(contentsOf: Data(
                be32(1) + Array("mdat".utf8)
                + be64(mdatPayloadSize + UInt64(samplesSize) + 16)))
        } else {
            try writer.write(contentsOf: Data(
                be32(UInt32(mdatPayloadSize + UInt64(samplesSize) + 8)) + Array("mdat".utf8)))
        }
        try copyRange(offset: mdat.offset + mdat.headerSize, length: mdatPayloadSize)
        for sample in samples { try writer.write(contentsOf: Data(sample)) }
        try writer.write(contentsOf: Data(patchedMoov))
        for other in top where !["ftyp", "mdat", "moov", "free", "wide"].contains(other.type) {
            try copyRange(offset: other.offset, length: other.size)
        }
        try writer.synchronize()
    }

    // MARK: - WAV helpers

    private struct Parsed { var samples: [Int16]; var sampleRate: Int; var channels: Int }

    private static func parsePCM16(_ raw: Data) -> Parsed? {
        let data = raw.startIndex == 0 ? raw : Data(raw)
        guard data.count >= 44,
              data[0..<4] == Data("RIFF".utf8),
              data[8..<12] == Data("WAVE".utf8) else { return nil }
        var channels = 0, sampleRate = 0, bits = 0, format = 0
        var pcm: Data?
        var offset = 12
        func u16(_ o: Int) -> Int { Int(data[o]) | Int(data[o + 1]) << 8 }
        func u32(_ o: Int) -> Int { Int(data[o]) | Int(data[o + 1]) << 8 | Int(data[o + 2]) << 16 | Int(data[o + 3]) << 24 }
        while offset + 8 <= data.count {
            let id = String(decoding: data[offset..<offset + 4], as: UTF8.self)
            let size = u32(offset + 4)
            let start = offset + 8
            guard size >= 0, start + size <= data.count else { break }
            if id == "fmt " && size >= 16 {
                format = u16(start); channels = u16(start + 2)
                sampleRate = u32(start + 4); bits = u16(start + 14)
            } else if id == "data" {
                pcm = data.subdata(in: start..<start + size)
            }
            if format != 0 && pcm != nil { break }
            let nextOffset = start + size + (size % 2)
            guard nextOffset > offset else { break }
            offset = nextOffset
        }
        guard format == 1, bits == 16, (1...2).contains(channels),
              (8_000...192_000).contains(sampleRate), let pcm else { return nil }
        // Stereo mixes down to mono instead of passing through unpolished.
        let frameCount = pcm.count / (2 * channels)
        var samples: [Int16] = []
        samples.reserveCapacity(frameCount)
        for frame in 0..<frameCount {
            var sum = 0
            for channel in 0..<channels {
                let i = (frame * channels + channel) * 2
                sum += Int(Int16(bitPattern: UInt16(pcm[i]) | UInt16(pcm[i + 1]) << 8))
            }
            samples.append(Int16(clamping: sum / channels))
        }
        return Parsed(samples: samples, sampleRate: sampleRate, channels: 1)
    }

    private static func makeWAV(samples: [Int16], sampleRate: Int, channels: Int) -> Data {
        guard sampleRate > 0, channels > 0,
              let riffSize = UInt32(exactly: 36 + samples.count * 2),
              let dataSize = UInt32(exactly: samples.count * 2),
              let rate32 = UInt32(exactly: sampleRate),
              let byteRate = UInt32(exactly: sampleRate * channels * 2),
              let channels16 = UInt16(exactly: channels),
              let blockAlign = UInt16(exactly: channels * 2) else {
            return Data()
        }
        var pcm = Data(capacity: samples.count * 2)
        for s in samples {
            let v = UInt16(bitPattern: s)
            pcm.append(UInt8(v & 0xFF)); pcm.append(UInt8(v >> 8))
        }
        var data = Data(capacity: 44 + pcm.count)
        func u32(_ v: UInt32) { for i in 0..<4 { data.append(UInt8((v >> (8 * i)) & 0xFF)) } }
        func u16(_ v: UInt16) { data.append(UInt8(v & 0xFF)); data.append(UInt8(v >> 8)) }
        data.append(Data("RIFF".utf8)); u32(riffSize)
        data.append(Data("WAVEfmt ".utf8)); u32(16); u16(1); u16(channels16)
        u32(rate32); u32(byteRate)
        u16(blockAlign); u16(16)
        data.append(Data("data".utf8)); u32(dataSize); data.append(pcm)
        return data
    }
}
