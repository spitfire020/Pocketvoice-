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

        // Keep 80 ms of head/tail room so words are not clipped.
        let pad = min(parsed.sampleRate * 80 / 1000, 4096)
        let trimmedCount = hi - lo
        var floats = [Float](repeating: 0, count: pad + trimmedCount + pad)
        for i in 0..<trimmedCount {
            floats[pad + i] = Float(rawSamples[lo + i]) / 32_767.0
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
        let gain: Float = peak > 0 ? min(target / peak, 4.0) : 1.0

        var samples = [Int16](repeating: 0, count: floats.count)
        for i in floats.indices {
            let v = floats[i].isFinite ? floats[i] * gain : 0
            samples[i] = Int16(max(-32_768, min(32_767, (v * 32_767.0).rounded())))
        }
        return makeWAV(samples: samples, sampleRate: parsed.sampleRate, channels: parsed.channels)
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
        if let voiceName = disclosureVoiceName?.trimmingCharacters(in: .whitespacesAndNewlines),
           !voiceName.isEmpty {
            let description = AVMutableMetadataItem()
            description.identifier = .commonIdentifierDescription
            description.value = "Synthetic speech generated by Pocket Reader using cloned voice '\(voiceName)'" as NSString
            description.dataType = kCMMetadataBaseDataType_UTF8 as String

            let software = AVMutableMetadataItem()
            software.identifier = .iTunesMetadataEncodingTool
            software.value = "Pocket Reader" as NSString
            software.dataType = kCMMetadataBaseDataType_UTF8 as String

            session.metadata = [description, software]
        }
        let staging = destination.deletingLastPathComponent()
            .appendingPathComponent(".\(UUID().uuidString).export.m4a")
        defer { try? FileManager.default.removeItem(at: staging) }
        try await session.export(to: staging, as: .m4a)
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
        // .m4b name: an .m4b audiobook is AAC + a QuickTime chapter
        // text track referenced from the audio track (tref/chap).
        // History, do not re-litigate: writing this pair with the
        // audio-only M4A file type completes (once the chapter track
        // carries a real QT text sample description, below) but the
        // chapter association is not carried into the file, so
        // readback reports no chapter locales / zero chapters
        // (CI 2027-01-01, FigExport err=-12785 in the log). The
        // earlier MPEG-4 attempts failed for a different reason --
        // the bare text format description (TextDescBridge -12712)
        // -- and the masking staging-removal ENOENT hid that. With
        // the real sample description the MPEG-4 writer is the
        // container that preserves tref/chap. Do not switch the
        // staging writer back to the audio-only file type.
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
            let artistItem = AVMutableMetadataItem()
            artistItem.locale = metadataLocale
            artistItem.extendedLanguageTag = "en"
            artistItem.identifier = .commonIdentifierArtist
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

        // M4B chapters are a QuickTime TEXT track referenced via
        // chapterList, not timed metadata (mebx). Timed-metadata input
        // made the writer fail/delete staging on CI simulator.
        // The format description must carry a real QuickTime text
        // sample description. A bare CMFormatDescriptionCreate
        // (mediaType/subType, no extensions) has no text sample
        // description for the writer to bridge into the container:
        // CI 2026-12-31 logged "TextDescBridge signalled err=-12712"
        // and the writer failed (status 3, code 19) on every M4B
        // export. Build the 60-byte big-endian 'text' sample
        // description (QTFF Text Sample Description) and create the
        // description from it, the documented route for chapter
        // text tracks.
        let textSampleDescription: [UInt8] = [
            0x00, 0x00, 0x00, 0x3C, // size: 60 bytes
            0x74, 0x65, 0x78, 0x74, // type: 'text'
            0x00, 0x00, 0x00, 0x00, 0x00, 0x00, // reserved
            0x00, 0x01, // data reference index
            0x00, 0x00, 0x00, 0x01, // display flags
            0x00, 0x00, 0x00, 0x01, // text justification
            0x00, 0x00, 0x00, 0x00, 0x00, 0x00, // background colour
            0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, // default text box
            0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, // reserved
            0x00, 0x00, // font number
            0x00, 0x00, // font face
            0x00, // reserved
            0x00, 0x00, // reserved
            0x00, 0x00, 0x00, 0x00, 0x00, 0x00, // foreground colour
            0x00, // null-terminated font name
        ]
        var chapterFormatDesc: CMTextFormatDescription?
        let fmtStatus = textSampleDescription.withUnsafeBufferPointer { buffer in
            CMTextFormatDescriptionCreateFromBigEndianTextDescriptionData(
                allocator: kCFAllocatorDefault,
                bigEndianTextDescriptionData: buffer.baseAddress!,
                size: buffer.count,
                flavor: nil,
                mediaType: kCMMediaType_Text,
                formatDescriptionOut: &chapterFormatDesc
            )
        }
        guard fmtStatus == noErr, let formatDesc = chapterFormatDesc else {
            throw NSError(domain: "PocketVoice", code: 20, userInfo: [NSLocalizedDescriptionKey: "Could not describe chapter text track."])
        }
        let metadataInput = AVAssetWriterInput(mediaType: .text, outputSettings: nil, sourceFormatHint: formatDesc)
        metadataInput.languageCode = "eng"
        metadataInput.extendedLanguageTag = "en"
        metadataInput.expectsMediaDataInRealTime = false
        metadataInput.marksOutputTrackAsEnabled = false
        metadataInput.mediaDataLocation = .beforeMainMediaDataNotInterleaved
        guard writer.canAdd(metadataInput) else {
            throw NSError(domain: "PocketVoice", code: 21, userInfo: [NSLocalizedDescriptionKey: "Could not add chapter track to audiobook export."])
        }
        writer.add(metadataInput)
        let assocType = AVAssetTrack.AssociationType.chapterList.rawValue
        guard audioInput.canAddTrackAssociation(withTrackOf: metadataInput, type: assocType) else {
            throw NSError(domain: "PocketVoice", code: 22, userInfo: [NSLocalizedDescriptionKey: "Could not link chapter track to audiobook audio."])
        }
        audioInput.addTrackAssociation(withTrackOf: metadataInput, type: assocType)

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

        for entry in chapterRanges {
            try Task.checkCancellation()
            let deadline = Date().addingTimeInterval(10)
            while !metadataInput.isReadyForMoreMediaData {
                guard writer.status != .failed, Date() < deadline else {
                    throw writer.error ?? NSError(domain: "PocketVoice", code: 23, userInfo: [NSLocalizedDescriptionKey: "Chapter track was not ready during audiobook export."])
                }
                try await Task.sleep(nanoseconds: 5_000_000)
                try Task.checkCancellation()
            }
            // QuickTime text sample: UInt16 BE length + UTF-8 bytes +
            // 'encd' text-encoding modifier atom. Without encd the
            // bytes are read as MacRoman, garbling non-ASCII chapter
            // titles. Title is capped so length + encd fits the sample.
            let titleBytes = Array(entry.title.utf8.prefix(65_535 - 12))
            var payload = Data()
            payload.append(UInt8((titleBytes.count >> 8) & 0xFF))
            payload.append(UInt8(titleBytes.count & 0xFF))
            payload.append(contentsOf: titleBytes)
            // encd atom: size 12, type 'encd', encoding kCFStringEncodingUTF8.
            payload.append(contentsOf: [0x00, 0x00, 0x00, 0x0C] as [UInt8])
            payload.append(contentsOf: Array("encd".utf8))
            payload.append(contentsOf: [0x08, 0x00, 0x01, 0x00] as [UInt8])
            var blockBuffer: CMBlockBuffer?
            var status = CMBlockBufferCreateWithMemoryBlock(
                allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: payload.count,
                blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0,
                dataLength: payload.count, flags: 0, blockBufferOut: &blockBuffer)
            guard status == noErr, let blockBuffer else {
                throw NSError(domain: "PocketVoice", code: 24, userInfo: [NSLocalizedDescriptionKey: "Could not allocate chapter marker."])
            }
            status = payload.withUnsafeBytes { raw in
                CMBlockBufferReplaceDataBytes(with: raw.baseAddress!, blockBuffer: blockBuffer, offsetIntoDestination: 0, dataLength: payload.count)
            }
            guard status == noErr else {
                throw NSError(domain: "PocketVoice", code: 24, userInfo: [NSLocalizedDescriptionKey: "Could not write chapter marker bytes."])
            }
            var timing = CMSampleTimingInfo(duration: entry.duration, presentationTimeStamp: entry.start, decodeTimeStamp: .invalid)
            var sampleSize = payload.count
            var sampleBuffer: CMSampleBuffer?
            status = CMSampleBufferCreateReady(
                allocator: kCFAllocatorDefault, dataBuffer: blockBuffer, formatDescription: formatDesc,
                sampleCount: 1, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
                sampleSizeEntryCount: 1, sampleSizeArray: &sampleSize, sampleBufferOut: &sampleBuffer)
            guard status == noErr, let sampleBuffer, metadataInput.append(sampleBuffer) else {
                throw writer.error ?? NSError(domain: "PocketVoice", code: 24, userInfo: [NSLocalizedDescriptionKey: "Could not write chapter markers during audiobook export."])
            }
        }
        metadataInput.markAsFinished()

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
            // metadataInput was already marked finished after the
            // chapter loop above; marking an input finished twice is
            // not part of the writer contract.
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
