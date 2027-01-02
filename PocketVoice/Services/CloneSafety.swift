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
        else if rms < 0.015 { issues.append("✕ Too quiet overall — move closer (20–30 cm) and speak up.") }
        else if rms < 0.03 { issues.append("⚠ Low level — background noise may affect the clone.") }
        if silenceFrac > 0.75 { issues.append("✕ Mostly silence — speak continuously through the script.") }
        else if silenceFrac > 0.6 { issues.append("⚠ Mostly silence — speak continuously through the script.") }
        // SNR estimate: quietest-decile block RMS (noise floor) vs loudest-decile
        // (speech). A noisy room clones garbled even at good peak level, so block
        // rather than warn when speech barely rises above the floor.
        let blockSize = max(1, Int(sampleRate * 0.02))
        var blockRMS: [Float] = []
        var idx = 0
        while idx < count {
            let end = min(count, idx + blockSize)
            var sumSq: Double = 0
            for i in idx..<end { let v = samples[i].isFinite ? Double(samples[i]) : 0; sumSq += v * v }
            blockRMS.append(Float((sumSq / Double(max(1, end - idx))).squareRoot()))
            idx = end
        }
        if blockRMS.count >= 20 {
            let sorted = blockRMS.sorted()
            let speech = sorted[min(sorted.count - 1, sorted.count * 9 / 10)]
            // Only blocks clearly below speech level are pauses where a noise
            // floor can be measured. A continuous clean recording has no such
            // blocks: its quietest decile is still speech, and treating it as
            // "noise" false-blocked clean samples (bestCleanWindow regression).
            let pauseBlocks = blockRMS.filter { $0 < speech * 0.5 }.sorted()
            if speech > 0, pauseBlocks.count >= max(5, blockRMS.count / 20) {
                let noise = pauseBlocks[pauseBlocks.count / 2]
                // 12 dB SNR floor (was 9.5 dB): a 12-15 dB room passed
                // as clean and cloned hissy/unclear. Warn below 18 dB.
                if noise > 0.002, speech / noise < 4.0 {
                    issues.append("✕ Too much background noise — record in a quieter room, phone 20–30 cm away.")
                } else if noise > 0.002, speech / noise < 8.0 {
                    issues.append("⚠ Background noise may make the clone unclear — a quieter room clones better.")
                }
            }
        }
        return QualityReport(duration: duration, peak: peak, rms: rms,
                             clippingFraction: clipFrac, silenceFraction: silenceFrac, issues: issues)
    }

    /// Analyses first 10 s: duration, clipping, silence, level/noise.
    static func analyse(url: URL) -> QualityReport? {
        analyseWindow(url: url, startSeconds: 0, durationSeconds: 10)
    }

    /// Analyses a `[startSeconds, startSeconds + durationSeconds]` window of an audio file.
    /// Channels are mixed to mono by signed averaging — the exact signal
    /// the encoder receives — not max-absolute-channel peaks, which let
    /// out-of-phase/one-sided stereo pass quality then cancel to garble.
    static func analyseWindow(
        url: URL,
        startSeconds: TimeInterval,
        durationSeconds: TimeInterval = 10
    ) -> QualityReport? {
        guard let file = try? AVAudioFile(forReading: url) else { return nil }
        let format = file.processingFormat
        let channelCount = Int(format.channelCount)
        let sampleRate = format.sampleRate
        guard file.length > 0, sampleRate > 0, sampleRate.isFinite,
              (1...8).contains(channelCount) else {
            return nil
        }
        let clampedStart = max(0, min(Double(file.length), startSeconds * sampleRate))
        let startFrame = AVAudioFramePosition(clampedStart)
        let available = max(0, file.length - startFrame)
        // durationSeconds <= 0 means the default window, never the whole
        // file; the window is hard-capped so analysis stays bounded.
        let effectiveDuration = durationSeconds > 0 ? min(durationSeconds, 30) : 10
        let desiredFrames = AVAudioFramePosition(effectiveDuration * sampleRate)
        let framesToRead = min(available, desiredFrames)
        guard framesToRead > 0 else { return nil }
        file.framePosition = startFrame
        var mono: [Float] = []
        mono.reserveCapacity(Int(min(framesToRead, 30 * 48_000)))
        var remaining = framesToRead
        let chunkCapacity: AVAudioFrameCount = 16_384
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: chunkCapacity) else {
            return nil
        }
        while remaining > 0 {
            let chunk = AVAudioFrameCount(min(Int64(chunkCapacity), remaining))
            guard (try? file.read(into: buffer, frameCount: chunk)) != nil,
                  let channels = buffer.floatChannelData else { break }
            let count = Int(buffer.frameLength)
            guard count > 0 else { break }
            for i in 0..<count {
                var sum: Float = 0
                for ch in 0..<channelCount {
                    let sample = channels[ch][i]
                    if sample.isFinite { sum += sample }
                }
                mono.append(sum / Float(channelCount))
            }
            remaining -= Int64(count)
        }
        guard !mono.isEmpty else { return nil }
        return analyseSamples(mono, sampleRate: sampleRate)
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
                // Signed mono mixdown (encoder signal), not channel peaks.
                var mixed: Float = 0
                for ch in 0..<channelCount {
                    let sample = channels[ch][i]
                    if sample.isFinite { mixed += sample }
                }
                let p = abs(mixed / Float(channelCount))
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
        var candidates: [(start: TimeInterval, score: Double)] = []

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
                // Noise estimate from per-block RMS so a loud noisy
                // window cannot outscore a clean one, then block.
                let windowBlockRMS = (startBlock..<endBlock).compactMap { b -> Float? in
                    guard blockCounts[b] > 0 else { return nil }
                    return Float((blockSumSq[b] / Double(blockCounts[b])).squareRoot())
                }.sorted()
                if windowBlockRMS.count >= 20 {
                    let speech = windowBlockRMS[min(windowBlockRMS.count - 1, windowBlockRMS.count * 9 / 10)]
                    // Sorted: the median must be a level, not whichever
                    // block happened to sit mid-window in time order.
                    let pauseBlocks = windowBlockRMS.filter { $0 < speech * 0.5 }.sorted()
                    if speech > 0, pauseBlocks.count >= max(5, windowBlockRMS.count / 20) {
                        let noise = pauseBlocks[pauseBlocks.count / 2]
                        if noise > 0.002, speech / noise < 4.0 {
                            issues.append("✕ Too much background noise — record in a quieter room, phone 20–30 cm away.")
                        } else if noise > 0.002, speech / noise < 8.0 {
                            issues.append("⚠ Background noise may make the clone unclear — a quieter room clones better.")
                        }
                    }
                }
                let approx = QualityReport(
                    duration: effectiveWindow,
                    peak: peak,
                    rms: rms,
                    clippingFraction: clipFrac,
                    silenceFraction: silenceFrac,
                    issues: issues
                )
                candidates.append((start: min(candidateStart, maxStart), score: score(approx)))
            }
            candidateStart += step
        }

        // Exactly evaluate the top few approximate candidates and keep
        // the best exact score (usable first via score's bonus).
        let topStarts = candidates.sorted { $0.score > $1.score }
            .prefix(3).map(\.start)
        var best: TrimCandidate?
        for start in topStarts {
            guard let exactReport = analyseWindow(
                url: url, startSeconds: start, durationSeconds: effectiveWindow
            ) else { continue }
            let candidate = TrimCandidate(
                startSeconds: start,
                durationSeconds: exactReport.duration,
                report: exactReport,
                score: score(exactReport)
            )
            if best == nil || candidate.score > (best?.score ?? -Double.infinity) {
                best = candidate
            }
        }
        return best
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

        guard !AudioProcessing.isSameFile(sourceURL, destinationURL) else {
            throw ExtractionError.readerFailed("Extraction destination must be different from the source file.")
        }
        let targetRate = 24_000
        // Hard cap regardless of caller: only the best ≤10 s window is
        // ever used, so decoding hours of audio is pure disk/memory risk.
        let cappedDuration = min(max(1, maxDurationSeconds), 600)
        let maxSamples = max(1, Int(cappedDuration * Double(targetRate)))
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

        // Stage beside the destination and replace only on success:
        // cancellation/failure leaves no partial destination, and the
        // source is never destroyed before extraction succeeds.
        let stagingURL = destinationURL.deletingLastPathComponent()
            .appendingPathComponent(".extract-\(UUID().uuidString).tmp.wav")
        guard FileManager.default.createFile(atPath: stagingURL.path, contents: nil),
              let handle = try? FileHandle(forWritingTo: stagingURL) else {
            reader.cancelReading()
            throw ExtractionError.writeFailed
        }
        var extractionSucceeded = false
        defer {
            try? handle.close()
            if !extractionSucceeded {
                try? FileManager.default.removeItem(at: stagingURL)
            }
        }

        // Reserve canonical 44-byte RIFF/WAVE header; patched with final byte sizes below.
        try handle.write(contentsOf: makePCM16WAVHeader(sampleRate: targetRate, dataByteCount: 0))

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
                throw ExtractionError.readerFailed("Buffer copy error (\(status)).")
            }
            try handle.write(contentsOf: chunk)
            totalBytes += alignedBytes
        }

        if reader.status == .failed {
            throw ExtractionError.readerFailed(reader.error?.localizedDescription ?? "Extraction failed.")
        }
        guard totalBytes > 0 else {
            throw ExtractionError.emptyAudio
        }

        try handle.seek(toOffset: 0)
        try handle.write(contentsOf: makePCM16WAVHeader(sampleRate: targetRate, dataByteCount: UInt32(totalBytes)))
        try handle.close()
        if FileManager.default.fileExists(atPath: destinationURL.path) {
            _ = try FileManager.default.replaceItemAt(destinationURL, withItemAt: stagingURL)
        } else {
            try FileManager.default.moveItem(at: stagingURL, to: destinationURL)
        }
        extractionSucceeded = true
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
        // Atomic write replaces the destination only on success.
        try pcm.write(to: destinationURL, options: .atomic)
        return Double(frameCount) / sampleRate
    }

    /// Conditions mono float samples for PocketTTS Mimi voice cloning:
    /// DC removal, 80 Hz high-pass rumble filter, head/tail silence trimming (preserving ≥3 s when available),
    /// 10 s cap, peak normalise to -3 dBFS (gain capped 4x), and 15 ms edge fades.
    /// No pause compaction, RMS leveling or limiting — see step 5.
    static func conditionReferenceSamples(_ rawSamples: [Float], sampleRate: Double) -> [Float] {
        guard !rawSamples.isEmpty, sampleRate > 0, sampleRate.isFinite else { return [] }

        // 1. Sanitize non-finite samples and remove DC offset.
        var samples = [Float](repeating: 0, count: rawSamples.count)
        var sum: Double = 0
        for i in rawSamples.indices {
            let v = rawSamples[i].isFinite ? rawSamples[i] : 0
            samples[i] = v
            sum += Double(v)
        }
        let mean = Float(sum / Double(samples.count))
        for i in samples.indices {
            samples[i] -= mean
        }

        // 2. 1-pole high-pass filter at 80 Hz to remove rumble and handling thumps.
        let rc = Float(1.0 / (2.0 * Double.pi * 80.0))
        let dt = Float(1.0 / sampleRate)
        let alpha = rc / (rc + dt)
        var prevX: Float = 0
        var prevY: Float = 0
        for i in samples.indices {
            let x = samples[i]
            let y = alpha * (prevY + x - prevX)
            prevX = x
            prevY = y
            samples[i] = y
        }

        // 3. Per-block RMS (20 ms blocks) for speech activity detection.
        let blockSize = max(1, Int(sampleRate * 0.02))
        let blockCount = (samples.count + blockSize - 1) / blockSize
        var blockRMS = [Float](repeating: 0, count: blockCount)
        var peakBlockRMS: Float = 0
        var totalSumSq: Double = 0
        for b in 0..<blockCount {
            let start = b * blockSize
            let end = min(samples.count, start + blockSize)
            var bSumSq: Double = 0
            for i in start..<end {
                let v = Double(samples[i])
                bSumSq += v * v
            }
            totalSumSq += bSumSq
            let rms = Float((bSumSq / Double(max(1, end - start))).squareRoot())
            blockRMS[b] = rms
            if rms > peakBlockRMS { peakBlockRMS = rms }
        }
        let overallRMS = Float((totalSumSq / Double(samples.count)).squareRoot())
        let activeGate = peakBlockRMS * 0.2
        var activeSumSq: Double = 0
        var activeCount = 0
        for b in 0..<blockCount where blockRMS[b] >= activeGate && peakBlockRMS > 0 {
            let r = Double(blockRMS[b])
            activeSumSq += r * r
            activeCount += 1
        }
        let initialActiveRMS = activeCount > 0 ? Float((activeSumSq / Double(activeCount)).squareRoot()) : overallRMS
        let silenceThreshold = max(0.004, initialActiveRMS * 0.12)

        // 4. Trim leading & trailing silence, keeping a 60 ms (3-block) margin and ≥3.0 s when available.
        let firstActive = blockRMS.firstIndex(where: { $0 >= silenceThreshold }) ?? 0
        let lastActive = blockRMS.lastIndex(where: { $0 >= silenceThreshold }) ?? (blockCount - 1)
        let trimStartBlock = max(0, firstActive - 3)
        let trimEndBlock = min(blockCount - 1, lastActive + 3)
        var trimStartIdx = trimStartBlock * blockSize
        var trimEndIdx = min(samples.count, (trimEndBlock + 1) * blockSize)
        if trimEndIdx <= trimStartIdx {
            trimStartIdx = 0
            trimEndIdx = samples.count
        }
        let minSamples = Int(sampleRate * 3.0)
        if samples.count >= minSamples && (trimEndIdx - trimStartIdx) < minSamples {
            let deficit = minSamples - (trimEndIdx - trimStartIdx)
            let addLeft = min(trimStartIdx, deficit / 2)
            let addRight = min(samples.count - trimEndIdx, deficit - addLeft)
            trimStartIdx -= addLeft
            trimEndIdx += addRight
            if (trimEndIdx - trimStartIdx) < minSamples {
                let remaining = minSamples - (trimEndIdx - trimStartIdx)
                trimStartIdx = max(0, trimStartIdx - remaining)
            }
        }

        // 5. Keep the trimmed window as recorded. Internal pauses are NOT
        // compacted/spliced: PR #89's pause compaction + -18 dBFS leveling
        // (up to 12x gain) + soft-knee limiting amplified room noise and
        // squashed peaks, producing garbled clones the user could not hear
        // in preview. Conditioning is now head/tail trim + peak normalise.
        var compacted = Array(samples[trimStartIdx..<trimEndIdx])
        guard !compacted.isEmpty else { return [] }

        // 6. Cap to Mimi encoder's 10 s (240,000 samples @ 24 kHz) window.
        let maxSamples = max(1, Int(sampleRate * 10.0))
        if compacted.count > maxSamples {
            compacted = Array(compacted[0..<maxSamples])
        }

        // 7. Downward-expander on pause noise (no splicing): blocks at
        // the measured noise floor are attenuated ~14 dB with smoothed
        // per-block gain, speech blocks untouched. Internal pauses
        // full of room noise were fed to the encoder verbatim and the
        // clone reproduced that noise in every sentence.
        do {
            let sortedRMS = blockRMS.sorted()
            let speechRMS = sortedRMS[min(sortedRMS.count - 1, sortedRMS.count * 9 / 10)]
            let pauseRMS = blockRMS.filter { $0 < speechRMS * 0.5 }.sorted()
            if speechRMS > 0, pauseRMS.count >= 5 {
                let noiseRMS = pauseRMS[pauseRMS.count / 2]
                if noiseRMS > 0.0015 {
                    var gains = [Float](repeating: 1, count: blockCount)
                    for b in 0..<blockCount {
                        // Full gain at >= 4x floor, 0.2 at/below floor,
                        // smoothstep between (no hard gate chatter).
                        let ratio = blockRMS[b] / noiseRMS
                        let t = max(0, min(1, (ratio - 1) / 3))
                        gains[b] = 0.2 + 0.8 * t * t * (3 - 2 * t)
                    }
                    // Smooth gain across neighbouring blocks (attack/
                    // release) so transitions cannot click.
                    for _ in 0..<2 {
                        var smoothed = gains
                        for b in 0..<blockCount {
                            let prev = gains[max(0, b - 1)]
                            let next = gains[min(blockCount - 1, b + 1)]
                            smoothed[b] = (prev + 2 * gains[b] + next) / 4
                        }
                        gains = smoothed
                    }
                    for i in compacted.indices {
                        let b = min(blockCount - 1, (trimStartIdx + i) / blockSize)
                        compacted[i] *= gains[b]
                    }
                }
            }
        }

        // 8. Active-speech RMS normalise to -20 dBFS (0.10), gain
        // capped at 3x, peak ceiling -3 dBFS. Peak-only gain let one
        // transient set the level (speech RMS as low as -30 dBFS at
        // the encoder) and amplified quiet noisy captures up to 12 dB.
        do {
            let sortedRMS = blockRMS.sorted()
            let speechRMS = sortedRMS[min(sortedRMS.count - 1, sortedRMS.count * 9 / 10)]
            let activeBlocks = blockRMS.filter { $0 >= speechRMS * 0.5 }
            let activeRMS: Float = activeBlocks.isEmpty ? overallRMS
                : Float((activeBlocks.reduce(0.0) { $0 + Double($1 * $1) }
                         / Double(activeBlocks.count)).squareRoot())
            let peak = compacted.reduce(Float(0)) { max($0, abs($1)) }
            if activeRMS > 1e-4, peak > 1e-4 {
                let gain = min(3.0, min(0.10 / activeRMS, 0.708 / peak))
                if gain > 0 {
                    for i in compacted.indices {
                        compacted[i] = max(-0.99, min(0.99, compacted[i] * gain))
                    }
                }
            }
        }

        // 9. 15 ms raised-cosine boundary fades to prevent onset/offset clicks.
        let boundaryFade = min(compacted.count / 4, max(1, Int(sampleRate * 0.015)))
        for i in 0..<boundaryFade {
            let g = Float(0.5 - 0.5 * cos(Double.pi * Double(i) / Double(boundaryFade)))
            compacted[i] *= g
            compacted[compacted.count - 1 - i] *= g
        }
        return compacted
    }

    /// Reads `[startSeconds, startSeconds + durationSeconds]` from `sourceURL`, mixes to mono,
    /// resamples to 24 kHz with AVAudioConverter Mastering quality when needed, applies
    /// `conditionReferenceSamples`, and writes a clean 24 kHz mono 16-bit LE PCM WAV.
    static func prepareReferenceWAV(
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
        guard let sourceBuffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: framesToRead) else {
            throw ExtractionError.emptyAudio
        }
        try file.read(into: sourceBuffer, frameCount: framesToRead)
        guard let srcChannels = sourceBuffer.floatChannelData, sourceBuffer.frameLength > 0 else {
            throw ExtractionError.emptyAudio
        }

        let srcCount = Int(sourceBuffer.frameLength)
        let targetRate: Double = 24_000
        var mixedMono = [Float](repeating: 0, count: srcCount)
        for i in 0..<srcCount {
            var sum: Float = 0
            for ch in 0..<channelCount {
                let s = srcChannels[ch][i]
                if s.isFinite { sum += s }
            }
            mixedMono[i] = sum / Float(channelCount)
        }

        let monoSamples: [Float]
        if abs(sampleRate - targetRate) > 1 {
            guard let monoSrcFormat = AVAudioFormat(
                commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false
            ),
                  let monoDstFormat = AVAudioFormat(
                commonFormat: .pcmFormatFloat32, sampleRate: targetRate, channels: 1, interleaved: false
            ),
                  let converter = AVAudioConverter(from: monoSrcFormat, to: monoDstFormat) else {
                throw ExtractionError.readerFailed("Could not initialize mastering resampler.")
            }
            converter.sampleRateConverterAlgorithm = AVSampleRateConverterAlgorithm_Mastering
            converter.sampleRateConverterQuality = AVAudioQuality.max.rawValue

            let estimatedOut = max(1, Int((Double(srcCount) * targetRate / sampleRate).rounded(.up)) + 1024)
            var resampled: [Float] = []
            resampled.reserveCapacity(estimatedOut)

            let outChunkCapacity: AVAudioFrameCount = 8_192
            guard let dstChunk = AVAudioPCMBuffer(pcmFormat: monoDstFormat, frameCapacity: outChunkCapacity) else {
                throw ExtractionError.emptyAudio
            }

            var readOffset = 0
            var loops = 0
            let maxLoops = max(64, (srcCount / 256) + 64)
            while loops < maxLoops {
                loops += 1
                dstChunk.frameLength = 0
                var convError: NSError?
                let status = converter.convert(to: dstChunk, error: &convError) { inNumPackets, outStatus in
                    if readOffset >= mixedMono.count {
                        outStatus.pointee = .endOfStream
                        return nil
                    }
                    let count = min(mixedMono.count - readOffset, max(1, Int(inNumPackets)))
                    guard let inChunk = AVAudioPCMBuffer(
                        pcmFormat: monoSrcFormat,
                        frameCapacity: AVAudioFrameCount(count)
                    ),
                          let inData = inChunk.floatChannelData else {
                        outStatus.pointee = .noDataNow
                        return nil
                    }
                    inChunk.frameLength = AVAudioFrameCount(count)
                    mixedMono.withUnsafeBufferPointer { srcPtr in
                        if let base = srcPtr.baseAddress {
                            inData[0].update(from: base + readOffset, count: count)
                        }
                    }
                    readOffset += count
                    outStatus.pointee = .haveData
                    return inChunk
                }
                if status == .error, let convError {
                    throw ExtractionError.readerFailed(convError.localizedDescription)
                }
                if dstChunk.frameLength > 0, let dstData = dstChunk.floatChannelData {
                    resampled.append(
                        contentsOf: UnsafeBufferPointer(start: dstData[0], count: Int(dstChunk.frameLength))
                    )
                }
                if status == .endOfStream
                    || (status == .inputRanDry && readOffset >= mixedMono.count && dstChunk.frameLength == 0) {
                    break
                }
            }
            guard !resampled.isEmpty else { throw ExtractionError.emptyAudio }
            monoSamples = resampled
        } else {
            monoSamples = mixedMono
        }

        let conditioned = conditionReferenceSamples(monoSamples, sampleRate: targetRate)
        guard !conditioned.isEmpty else { throw ExtractionError.emptyAudio }

        let frameCount = conditioned.count
        var pcm = Data(capacity: 44 + frameCount * 2)
        pcm.append(makePCM16WAVHeader(sampleRate: 24_000, dataByteCount: UInt32(frameCount * 2)))
        var payload = [UInt8](repeating: 0, count: frameCount * 2)
        for i in 0..<frameCount {
            let clamped = max(-1.0, min(1.0, conditioned[i]))
            let intSample = UInt16(bitPattern: Int16((clamped * 32_767.0).rounded()))
            payload[i * 2] = UInt8(intSample & 0xFF)
            payload[i * 2 + 1] = UInt8(intSample >> 8)
        }
        pcm.append(contentsOf: payload)
        // Atomic write replaces the destination only on success.
        try pcm.write(to: destinationURL, options: .atomic)
        return Double(frameCount) / targetRate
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


    /// Designed-voice DSP variant: varispeed pitch/pace shift (formants move
    /// with pitch) plus a one-pole warmth/brightness blend, peak-normalised
    /// to -3 dBFS and capped at the encoder's 10 s window. Input must be
    /// PCM16 WAV (engine output is 24 kHz mono; stereo is mixed down).
    /// Returns nil on malformed/empty input rather than trapping.
    static func designedVariantWAV(from wav: Data, recipe: DesignedVoiceRecipe) -> Data? {
        let data = wav.startIndex == 0 ? wav : Data(wav)
        guard data.count >= 44,
              data[0..<4] == Data("RIFF".utf8), data[8..<12] == Data("WAVE".utf8)
        else { return nil }
        func u16(_ o: Int) -> Int { Int(data[o]) | Int(data[o + 1]) << 8 }
        func u32(_ o: Int) -> Int {
            Int(data[o]) | Int(data[o + 1]) << 8 | Int(data[o + 2]) << 16 | Int(data[o + 3]) << 24
        }
        var channels = 1, sampleRate = 24_000, bits = 16
        var pcmStart: Int?, pcmCount = 0
        var offset = 12
        while offset + 8 <= data.count {
            let id = String(bytes: data[offset..<offset + 4], encoding: .ascii) ?? ""
            let size = u32(offset + 4)
            guard size >= 0, offset + 8 + size <= data.count else { return nil }
            if id == "fmt ", size >= 16 {
                channels = max(1, u16(offset + 10))
                sampleRate = max(1, u32(offset + 12))
                bits = u16(offset + 22)
            } else if id == "data" {
                pcmStart = offset + 8
                pcmCount = min(size, data.count - (offset + 8))
                break
            }
            offset += 8 + size + (size % 2)
        }
        guard bits == 16, (1...8).contains(channels),
              (8_000...192_000).contains(sampleRate),
              let start = pcmStart, pcmCount >= channels * 2 else { return nil }
        // Only the encoder's 10 s window (plus varispeed headroom) is
        // ever used; never decode a whole long file into RAM.
        let frames = min(pcmCount / (channels * 2), sampleRate * 12)
        guard frames > sampleRate / 2 else { return nil } // need > 0.5 s
        var mono = [Float](repeating: 0, count: frames)
        for i in 0..<frames {
            var sum: Float = 0
            for ch in 0..<channels {
                let o = start + (i * channels + ch) * 2
                sum += Float(Int16(bitPattern: UInt16(data[o]) | UInt16(data[o + 1]) << 8)) / 32_768
            }
            mono[i] = sum / Float(channels)
        }
        // Varispeed: step > 1 raises pitch and shortens; pace divides step.
        // NaN recipe values survive min/max clamping and trap on Int
        // conversion; sanitise finite first.
        let pitch = recipe.pitchSemitones.isFinite
            ? min(4.0, max(-4.0, recipe.pitchSemitones)) : 0
        let pace = recipe.paceFactor.isFinite
            ? min(1.15, max(0.85, recipe.paceFactor)) : 1
        let step = pow(2.0, pitch / 12.0) / pace
        let outCount = min(sampleRate * 10, max(1, Int(Double(frames) / step)))
        var out = [Float](repeating: 0, count: outCount)
        for i in 0..<outCount {
            let pos = Double(i) * step
            let lo = min(frames - 1, Int(pos))
            let hi = min(frames - 1, lo + 1)
            let frac = Float(pos - Double(lo))
            out[i] = mono[lo] * (1 - frac) + mono[hi] * frac
        }
        // Warmth/brightness: blend with one-pole low-pass (dark) or its
        // complementary high-pass residue (bright).
        let brightness = Float(recipe.brightness.isFinite
            ? min(1.0, max(-1.0, recipe.brightness)) : 0)
        if abs(brightness) > 0.01 {
            let alpha: Float = 0.18
            var lp: Float = 0
            for i in out.indices {
                lp += alpha * (out[i] - lp)
                out[i] = brightness < 0
                    ? out[i] * (1 + brightness * 0.7) + lp * (-brightness * 0.7)
                    : out[i] + (out[i] - lp) * brightness * 0.6
            }
        }
        let peak = out.reduce(Float(0)) { max($0, abs($1)) }
        guard peak > 1e-4 else { return nil }
        let gain = min(4.0, 0.708 / peak)
        var pcm = Data(capacity: 44 + outCount * 2)
        pcm.append(makePCM16WAVHeader(sampleRate: sampleRate, dataByteCount: UInt32(outCount * 2)))
        var payload = [UInt8](repeating: 0, count: outCount * 2)
        for i in 0..<outCount {
            let v = max(-0.99, min(0.99, out[i] * gain))
            let s16 = UInt16(bitPattern: Int16((v * 32_767).rounded()))
            payload[i * 2] = UInt8(s16 & 0xFF); payload[i * 2 + 1] = UInt8(s16 >> 8)
        }
        pcm.append(contentsOf: payload)
        return pcm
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
                // Only an existing *synthetic* disclosure dedupes; any
                // other LIST/INFO must not suppress provenance.
                let chunkText = String(
                    decoding: data[offset + 8..<offset + 8 + size], as: UTF8.self)
                if chunkText.contains("Synthetic audio generated") {
                    return wav
                }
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

    /// Appends a RIFF `LIST/INFO` synthetic-voice disclosure chunk to a WAV file
    /// in place using constant memory (used for cloned WAVs exceeding the 25 MB
    /// in-memory polish threshold).
    static func addingDisclosure(toFileAt url: URL, voiceName: String) {
        guard let handle = try? FileHandle(forUpdating: url) else { return }
        defer { try? handle.close() }
        guard let header = try? handle.read(upToCount: 12),
              header.count == 12,
              header[0..<4] == Data("RIFF".utf8),
              header[8..<12] == Data("WAVE".utf8),
              let endOffset = try? handle.seekToEnd(),
              endOffset >= 44
        else { return }
        // Dedupe: scan head/tail for an existing synthetic disclosure.
        let marker = Data("Synthetic audio generated".utf8)
        let scanCount: UInt64 = 65_536
        if let head = try? handle.read(upToCount: Int(min(scanCount, endOffset))),
           head.range(of: marker) != nil {
            return
        }
        if endOffset > scanCount,
           (try? handle.seek(toOffset: endOffset - scanCount)) != nil,
           let tail = try? handle.read(upToCount: Int(scanCount)),
           tail.range(of: marker) != nil {
            return
        }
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

        // Pad odd file lengths to preserve RIFF even-byte chunk alignment.
        let padByte: Data = (endOffset % 2 == 1) ? Data([0]) : Data()
        let newTotal = endOffset + UInt64(padByte.count) + UInt64(list.count)
        guard newTotal >= 8, let riffSizeU32 = UInt32(exactly: newTotal - 8) else { return }
        do {
            try handle.seek(toOffset: endOffset)
            if !padByte.isEmpty { try handle.write(contentsOf: padByte) }
            try handle.write(contentsOf: list)
            try handle.seek(toOffset: 4)
            var riffSize = riffSizeU32.littleEndian
            try handle.write(contentsOf: withUnsafeBytes(of: &riffSize) { Data($0) })
        } catch {
            // Roll back a partial append so the file is truly untouched
            // (LIST chunk without updated RIFF size corrupts strict
            // parsers).
            try? handle.truncate(atOffset: endOffset)
        }
    }
}
