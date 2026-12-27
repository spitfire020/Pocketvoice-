import AVFoundation
import CoreMedia
import Foundation

/// Guided-clone safety: sample quality checks, consent phrase, and
/// synthetic-audio disclosure metadata for exported WAV files.
enum CloneSafety {
    static let consentPhrase = "I confirm this is my own voice, or I have clear permission to clone it, and I understand audio made with it is synthetic."

    struct QualityReport: Equatable {
        var duration: TimeInterval
        var peak: Float
        var rms: Float
        var clippingFraction: Double
        var silenceFraction: Double
        var issues: [String]
        var isUsable: Bool { issues.filter { $0.hasPrefix("✕") }.isEmpty }
        var summary: String {
            issues.isEmpty ? "✓ Clean sample — good length, level and quiet background." : issues.joined(separator: "\n")
        }
    }

    struct TrimCandidate: Equatable {
        var startSeconds: TimeInterval
        var durationSeconds: TimeInterval
        var report: QualityReport
        var score: Double
    }

    enum ExtractionError: LocalizedError {
        case noAudioTrack
        case readerFailed(String)
        case emptyAudio
        case writeFailed

        var errorDescription: String? {
            switch self {
            case .noAudioTrack:
                return "No audio track was found in that file."
            case .readerFailed(let message):
                return "Could not read audio from that file: \(message)"
            case .emptyAudio:
                return "That file didn't contain any usable audio samples."
            case .writeFailed:
                return "Could not save the extracted audio file."
            }
        }
    }

    /// Evaluates mono magnitude/peak samples for duration, clipping, level, and silence.
    static func analyseSamples(_ samples: [Float], sampleRate: Double) -> QualityReport? {
        let count = samples.count
        guard count > 0, sampleRate > 0, sampleRate.isFinite else { return nil }
        var peak: Float = 0, sumSq: Double = 0, clipped = 0, silent = 0
        for s in samples {
            let mag = s.isFinite ? abs(s) : 0
            if mag > peak { peak = mag }
            sumSq += Double(mag * mag)
            if mag >= 0.99 { clipped += 1 }
            if mag < 0.01 { silent += 1 }
        }
        let rms = Float((sumSq / Double(count)).squareRoot())
        let duration = Double(count) / sampleRate
        let clipFrac = Double(clipped) / Double(count)
        let silenceFrac = Double(silent) / Double(count)
        var issues: [String] = []
        if duration < 3 { issues.append("✕ Too short — record at least 5 seconds.") }
        else if duration < 5 { issues.append("⚠ Short — 5–10 seconds clones better.") }
        if clipFrac > 0.01 { issues.append("✕ Clipping detected — move phone further away / speak softer.") }
        if peak < 0.08 { issues.append("✕ Too quiet — move closer (20–30 cm) and speak up.") }
        else if rms < 0.03 { issues.append("⚠ Low level — background noise may affect the clone.") }
        if silenceFrac > 0.6 { issues.append("⚠ Mostly silence — speak continuously through the script.") }
        return QualityReport(duration: duration, peak: peak, rms: rms,
                             clippingFraction: clipFrac, silenceFraction: silenceFrac, issues: issues)
    }

    /// Analyses first 10 s: duration, clipping, silence, level/noise.
    static func analyse(url: URL) -> QualityReport? {
        analyseWindow(url: url, startSeconds: 0, durationSeconds: 10)
    }

    /// Analyses a `[startSeconds, startSeconds + durationSeconds]` window of an audio file.
    static func analyseWindow(
        url: URL,
        startSeconds: TimeInterval,
        durationSeconds: TimeInterval = 10
    ) -> QualityReport? {
        guard let file = try? AVAudioFile(forReading: url) else { return nil }
        let format = file.processingFormat
        let channelCount = Int(format.channelCount)
        let sampleRate = format.sampleRate
        guard file.length > 0, sampleRate > 0, sampleRate.isFinite, channelCount > 0 else {
            return nil
        }
        let clampedStart = max(0, min(Double(file.length), startSeconds * sampleRate))
        let startFrame = AVAudioFramePosition(clampedStart)
        let available = max(0, file.length - startFrame)
        let desiredFrames = AVAudioFramePosition(max(0, durationSeconds) * sampleRate)
        let framesToRead = AVAudioFrameCount(min(available, desiredFrames > 0 ? desiredFrames : available))
        guard framesToRead > 0 else { return nil }
        file.framePosition = startFrame
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: framesToRead),
              (try? file.read(into: buffer, frameCount: framesToRead)) != nil,
              let channels = buffer.floatChannelData else { return nil }
        let count = Int(buffer.frameLength)
        guard count > 0 else { return nil }
        var framePeaks = [Float](repeating: 0, count: count)
        for i in 0..<count {
            var framePeak: Float = 0
            for ch in 0..<channelCount {
                let s = channels[ch][i]
                guard s.isFinite else { continue }
                framePeak = max(framePeak, abs(s))
            }
            framePeaks[i] = framePeak
        }
        return analyseSamples(framePeaks, sampleRate: sampleRate)
    }

    /// Computes a normalized peak-amplitude envelope (`0.08...1.0`) across `bins` buckets.
    static func waveformEnvelope(url: URL, bins: Int = 64) -> [Float] {
        let bucketCount = max(1, bins)
        let fallback = [Float](repeating: 0.12, count: bucketCount)
        guard let file = try? AVAudioFile(forReading: url) else { return fallback }
        let format = file.processingFormat
        let channelCount = Int(format.channelCount)
        let totalFrames = Int(file.length)
        guard totalFrames > 0, channelCount > 0 else { return fallback }

        let chunkCapacity: AVAudioFrameCount = 16_384
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: chunkCapacity) else {
            return fallback
        }
        var rawBins = [Float](repeating: 0, count: bucketCount)
        var framesSeen = 0
        file.framePosition = 0
        while framesSeen < totalFrames {
            let remaining = AVAudioFrameCount(min(Int(chunkCapacity), totalFrames - framesSeen))
            guard (try? file.read(into: buffer, frameCount: remaining)) != nil,
                  let channels = buffer.floatChannelData else { break }
            let n = Int(buffer.frameLength)
            guard n > 0 else { break }
            for i in 0..<n {
                var p: Float = 0
                for ch in 0..<channelCount {
                    let s = channels[ch][i]
                    if s.isFinite { p = max(p, abs(s)) }
                }
                let binIdx = min(bucketCount - 1, ((framesSeen + i) * bucketCount) / totalFrames)
                if p > rawBins[binIdx] { rawBins[binIdx] = p }
            }
            framesSeen += n
        }
        let maxPeak = rawBins.max() ?? 0
        guard maxPeak > 0.0001 else { return fallback }
        return rawBins.map { max(0.08, min(1.0, $0 / maxPeak)) }
    }

    /// Slides a window across the file and returns the cleanest stretch for cloning.
    static func bestCleanWindow(
        url: URL,
        windowSeconds: TimeInterval = 10,
        stepSeconds: TimeInterval = 0.5
    ) -> TrimCandidate? {
        guard let file = try? AVAudioFile(forReading: url) else { return nil }
        let format = file.processingFormat
        let sampleRate = format.sampleRate
        let channelCount = Int(format.channelCount)
        let totalFrames = Int(file.length)
        guard totalFrames > 0, sampleRate > 0, sampleRate.isFinite, channelCount > 0 else { return nil }

        let totalDuration = Double(totalFrames) / sampleRate
        let effectiveWindow = max(0.5, min(windowSeconds, totalDuration))
        let step = max(0.25, stepSeconds)

        if totalDuration <= windowSeconds + 0.01 {
            guard let report = analyseWindow(url: url, startSeconds: 0, durationSeconds: totalDuration) else {
                return nil
            }
            return TrimCandidate(startSeconds: 0, durationSeconds: totalDuration, report: report, score: score(report))
        }

        // Pre-aggregate per-block stats (100 ms blocks) so even long recordings scan in milliseconds.
        let blockFrames = max(1, Int(sampleRate * 0.1))
        let blockCount = (totalFrames + blockFrames - 1) / blockFrames
        var blockPeaks = [Float](repeating: 0, count: blockCount)
        var blockSumSq = [Double](repeating: 0, count: blockCount)
        var blockClipped = [Int](repeating: 0, count: blockCount)
        var blockSilent = [Int](repeating: 0, count: blockCount)
        var blockCounts = [Int](repeating: 0, count: blockCount)

        let chunkCapacity: AVAudioFrameCount = 16_384
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: chunkCapacity) else { return nil }
        file.framePosition = 0
        var frameOffset = 0
        while frameOffset < totalFrames {
            let remaining = AVAudioFrameCount(min(Int(chunkCapacity), totalFrames - frameOffset))
            guard (try? file.read(into: buffer, frameCount: remaining)) != nil,
                  let channels = buffer.floatChannelData else { break }
            let n = Int(buffer.frameLength)
            guard n > 0 else { break }
            for i in 0..<n {
                var p: Float = 0
                for ch in 0..<channelCount {
                    let s = channels[ch][i]
                    if s.isFinite { p = max(p, abs(s)) }
                }
                let b = min(blockCount - 1, (frameOffset + i) / blockFrames)
                if p > blockPeaks[b] { blockPeaks[b] = p }
                blockSumSq[b] += Double(p * p)
                if p >= 0.99 { blockClipped[b] += 1 }
                if p < 0.01 { blockSilent[b] += 1 }
                blockCounts[b] += 1
            }
            frameOffset += n
        }

        let blockDuration = Double(blockFrames) / sampleRate
        let maxStart = max(0, totalDuration - effectiveWindow)
        var bestStart: TimeInterval = 0
        var bestApproxScore = -Double.infinity

        var candidateStart: TimeInterval = 0
        while candidateStart <= maxStart + 0.001 {
            let startBlock = min(blockCount - 1, max(0, Int((candidateStart / blockDuration).rounded(.down))))
            let endBlock = min(blockCount, max(startBlock + 1, Int(((candidateStart + effectiveWindow) / blockDuration).rounded(.up))))
            var peak: Float = 0
            var sumSq = 0.0
            var clipped = 0
            var silent = 0
            var count = 0
            for b in startBlock..<endBlock {
                if blockPeaks[b] > peak { peak = blockPeaks[b] }
                sumSq += blockSumSq[b]
                clipped += blockClipped[b]
                silent += blockSilent[b]
                count += blockCounts[b]
            }
            if count > 0 {
                let rms = Float((sumSq / Double(count)).squareRoot())
                let clipFrac = Double(clipped) / Double(count)
                let silenceFrac = Double(silent) / Double(count)
                var issues: [String] = []
                if effectiveWindow < 3 { issues.append("✕ Too short — record at least 5 seconds.") }
                else if effectiveWindow < 5 { issues.append("⚠ Short — 5–10 seconds clones better.") }
                if clipFrac > 0.01 { issues.append("✕ Clipping detected — move phone further away / speak softer.") }
                if peak < 0.08 { issues.append("✕ Too quiet — move closer (20–30 cm) and speak up.") }
                else if rms < 0.03 { issues.append("⚠ Low level — background noise may affect the clone.") }
                if silenceFrac > 0.6 { issues.append("⚠ Mostly silence — speak continuously through the script.") }
                let approx = QualityReport(
                    duration: effectiveWindow,
                    peak: peak,
                    rms: rms,
                    clippingFraction: clipFrac,
                    silenceFraction: silenceFrac,
                    issues: issues
                )
                let s = score(approx)
                if s > bestApproxScore {
                    bestApproxScore = s
                    bestStart = min(candidateStart, maxStart)
                }
            }
            candidateStart += step
        }

        let clampedBest = min(bestStart, maxStart)
        guard let exactReport = analyseWindow(url: url, startSeconds: clampedBest, durationSeconds: effectiveWindow) else {
            return nil
        }
        return TrimCandidate(
            startSeconds: clampedBest,
            durationSeconds: exactReport.duration,
            report: exactReport,
            score: score(exactReport)
        )
    }

    private static func score(_ report: QualityReport) -> Double {
        let usableBonus = report.isUsable ? 100.0 : 0.0
        let speechPresence = (1.0 - report.silenceFraction) * 40.0
        let rmsBonus = min(Double(report.rms) / 0.15, 1.0) * 25.0
        let clipPenalty = report.clippingFraction * 500.0
        let issuePenalty = Double(report.issues.count) * 12.0
        return usableBonus + speechPresence + rmsBonus - clipPenalty - issuePenalty
    }

    /// Extracts audio from an audio or video URL into a 24 kHz mono 16-bit LE PCM WAV
    /// WITHOUT peak gain normalization, preserving clipping characteristics for quality analysis.
    static func extractMono24kWAV(
        from sourceURL: URL,
        to destinationURL: URL,
        maxDurationSeconds: TimeInterval = 600
    ) async throws -> TimeInterval {
        let asset = AVURLAsset(url: sourceURL)
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        guard !tracks.isEmpty else { throw ExtractionError.noAudioTrack }

        let targetRate = 24_000
        let maxSamples = max(1, Int(maxDurationSeconds * Double(targetRate)))
        let outputSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: targetRate,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false
        ]

        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderAudioMixOutput(audioTracks: tracks, audioSettings: outputSettings)
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else {
            throw ExtractionError.readerFailed("Could not configure audio extraction.")
        }
        reader.add(output)
        guard reader.startReading() else {
            throw ExtractionError.readerFailed(reader.error?.localizedDescription ?? "Unknown error.")
        }

        try? FileManager.default.removeItem(at: destinationURL)
        guard FileManager.default.createFile(atPath: destinationURL.path, contents: nil),
              let handle = try? FileHandle(forWritingTo: destinationURL) else {
            reader.cancelReading()
            throw ExtractionError.writeFailed
        }
        defer { try? handle.close() }

        // Reserve canonical 44-byte RIFF/WAVE header; patched with final byte sizes below.
        handle.write(makePCM16WAVHeader(sampleRate: targetRate, dataByteCount: 0))

        var totalBytes = 0
        let maxBytes = maxSamples * 2
        while reader.status == .reading && totalBytes < maxBytes {
            try Task.checkCancellation()
            guard let sampleBuffer = output.copyNextSampleBuffer() else { break }
            guard let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else { continue }
            let length = CMBlockBufferGetDataLength(blockBuffer)
            guard length > 0 else { continue }
            let bytesToCopy = min(length, maxBytes - totalBytes)
            // Keep even byte alignment for 16-bit PCM frames.
            let alignedBytes = bytesToCopy - (bytesToCopy % 2)
            guard alignedBytes > 0 else { continue }
            var chunk = Data(count: alignedBytes)
            let status = chunk.withUnsafeMutableBytes { rawBuffer -> OSStatus in
                guard let baseAddress = rawBuffer.baseAddress else { return -1 }
                return CMBlockBufferCopyDataBytes(
                    blockBuffer,
                    atOffset: 0,
                    dataLength: alignedBytes,
                    destination: baseAddress
                )
            }
            guard status == kCMBlockBufferNoErr else {
                reader.cancelReading()
                try? FileManager.default.removeItem(at: destinationURL)
                throw ExtractionError.readerFailed("Buffer copy error (\(status)).")
            }
            handle.write(chunk)
            totalBytes += alignedBytes
        }

        if reader.status == .failed {
            try? FileManager.default.removeItem(at: destinationURL)
            throw ExtractionError.readerFailed(reader.error?.localizedDescription ?? "Extraction failed.")
        }
        guard totalBytes > 0 else {
            try? FileManager.default.removeItem(at: destinationURL)
            throw ExtractionError.emptyAudio
        }

        try handle.seek(toOffset: 0)
        handle.write(makePCM16WAVHeader(sampleRate: targetRate, dataByteCount: UInt32(totalBytes)))
        return Double(totalBytes / 2) / Double(targetRate)
    }

    /// Slices `[startSeconds, startSeconds + durationSeconds]` from an audio file
    /// into a 24 kHz (or source-rate) mono 16-bit PCM WAV without gain normalization.
    static func sliceWAV(
        sourceURL: URL,
        destinationURL: URL,
        startSeconds: TimeInterval,
        durationSeconds: TimeInterval
    ) throws -> TimeInterval {
        let file = try AVAudioFile(forReading: sourceURL)
        let format = file.processingFormat
        let sampleRate = format.sampleRate
        let channelCount = Int(format.channelCount)
        guard file.length > 0, sampleRate > 0, sampleRate.isFinite, channelCount > 0 else {
            throw ExtractionError.emptyAudio
        }
        let startFrame = AVAudioFramePosition(max(0, min(Double(file.length), startSeconds * sampleRate)))
        let available = max(0, file.length - startFrame)
        let desired = AVAudioFramePosition(max(0.1, durationSeconds) * sampleRate)
        let framesToRead = AVAudioFrameCount(min(available, desired))
        guard framesToRead > 0 else { throw ExtractionError.emptyAudio }

        file.framePosition = startFrame
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: framesToRead) else {
            throw ExtractionError.emptyAudio
        }
        try file.read(into: buffer, frameCount: framesToRead)
        guard let channels = buffer.floatChannelData, buffer.frameLength > 0 else {
            throw ExtractionError.emptyAudio
        }

        let frameCount = Int(buffer.frameLength)
        let intRate = max(1, Int(sampleRate.rounded()))
        var pcm = Data(capacity: 44 + frameCount * 2)
        pcm.append(makePCM16WAVHeader(sampleRate: intRate, dataByteCount: UInt32(frameCount * 2)))
        var payload = [UInt8](repeating: 0, count: frameCount * 2)
        for i in 0..<frameCount {
            var mixed: Float = 0
            for ch in 0..<channelCount {
                let s = channels[ch][i]
                if s.isFinite { mixed += s }
            }
            mixed /= Float(channelCount)
            let clamped = max(-1.0, min(1.0, mixed))
            let intSample = UInt16(bitPattern: Int16(clamped * 32_767.0))
            payload[i * 2] = UInt8(intSample & 0xFF)
            payload[i * 2 + 1] = UInt8(intSample >> 8)
        }
        pcm.append(contentsOf: payload)
        try? FileManager.default.removeItem(at: destinationURL)
        try pcm.write(to: destinationURL, options: .atomic)
        return Double(frameCount) / sampleRate
    }

    private static func makePCM16WAVHeader(sampleRate: Int, dataByteCount: UInt32) -> Data {
        var data = Data(capacity: 44)
        func append32(_ value: UInt32) {
            var little = value.littleEndian
            withUnsafeBytes(of: &little) { data.append(contentsOf: $0) }
        }
        func append16(_ value: UInt16) {
            var little = value.littleEndian
            withUnsafeBytes(of: &little) { data.append(contentsOf: $0) }
        }
        data.append(Data("RIFF".utf8))
        append32(36 &+ dataByteCount)
        data.append(Data("WAVEfmt ".utf8))
        append32(16)
        append16(1) // PCM
        append16(1) // Mono
        append32(UInt32(sampleRate))
        append32(UInt32(sampleRate * 2))
        append16(2) // Block align
        append16(16) // Bits per sample
        data.append(Data("data".utf8))
        append32(dataByteCount)
        return data
    }

    /// Returns WAV data with a LIST/INFO chunk disclosing synthetic origin
    /// (ICMT comment + ISFT software). Non-WAV data returned unchanged.
    static func addingDisclosure(to wav: Data, voiceName: String) -> Data {
        let data = wav.startIndex == 0 ? wav : Data(wav)
        guard data.count >= 44, data[0..<4] == Data("RIFF".utf8), data[8..<12] == Data("WAVE".utf8) else { return wav }
        func subchunk(_ id: String, _ text: String) -> Data {
            var payload = Data(text.utf8); payload.append(0)
            if payload.count % 2 == 1 { payload.append(0) }
            var out = Data(id.utf8)
            var size = UInt32(payload.count).littleEndian
            withUnsafeBytes(of: &size) { out.append(contentsOf: $0) }
            out.append(payload); return out
        }
        var info = Data("INFO".utf8)
        info.append(subchunk("ICMT", "Synthetic audio generated on-device by Pocket Reader with cloned voice '\(voiceName)'. Not a real recording."))
        info.append(subchunk("ISFT", "Pocket Reader"))
        var list = Data("LIST".utf8)
        var listSize = UInt32(info.count).littleEndian
        withUnsafeBytes(of: &listSize) { list.append(contentsOf: $0) }
        list.append(info)
        // Insert before the data chunk.
        var offset = 12, insertAt: Int?
        while offset + 8 <= data.count {
            let id = String(bytes: data[offset..<offset+4], encoding: .ascii) ?? ""
            let sizeU32 = UInt32(data[offset + 4])
                | (UInt32(data[offset + 5]) << 8)
                | (UInt32(data[offset + 6]) << 16)
                | (UInt32(data[offset + 7]) << 24)
            let size = Int(sizeU32)
            guard offset + 8 + size <= data.count else { break }
            if id == "LIST", size >= 4,
               data[offset + 8..<offset + 12] == Data("INFO".utf8) {
                return wav
            }
            if id == "data" { insertAt = offset; break }
            let nextOffset = offset + 8 + size + (size % 2)
            guard nextOffset > offset else { break }
            offset = nextOffset
        }
        guard let insertAt, let riffSizeU32 = UInt32(exactly: data.count + list.count - 8) else { return wav }
        var out = Data(data[0..<insertAt]); out.append(list); out.append(data[insertAt...])
        var riffSize = riffSizeU32.littleEndian
        withUnsafeBytes(of: &riffSize) { out.replaceSubrange(4..<8, with: $0) }
        return out
    }
}
