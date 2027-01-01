import AVFoundation
import Foundation

/// Generation-time voice controls and speech markup.
///
/// Markup understood in the Speak editor:
/// - `[pause 1s]`, `[pause 500ms]`, `[pause 2]` — silence between segments.
/// - `**emphasised words**` — spoken slightly slower, higher and louder.
/// - Dialogue mode: lines labelled `Name: text` (or `A:` / `B:`) alternate
///   between the selected voice and a second voice; unlabelled paragraphs
///   alternate too.
///
/// Speed/pitch are applied as post-processing on the generated samples
/// (Pocket TTS itself exposes no rate/pitch parameters): speed resamples,
/// pitch resamples then time-stretches back to the original duration.
struct VoiceControls: Equatable {
    /// 0.5...2.0, 1 = normal.
    var speed: Double = 1
    /// -6...6 semitones, 0 = normal.
    var pitchSemitones: Double = 0

    var isDefault: Bool { speed == 1 && pitchSemitones == 0 }
}

enum SpeechSegment: Equatable {
    case speech(text: String, voiceIndex: Int, emphasised: Bool)
    case pause(seconds: Double)
}

enum SpeechMarkup {
    private static let pauseRegex = try? NSRegularExpression(
        pattern: #"\[pause(?:\s+(\d+(?:\.\d+)?)\s*(ms|s)?)?\]"#,
        options: [.caseInsensitive]
    )
    private static let emphasisRegex = try? NSRegularExpression(pattern: #"\*\*[^*\n]+\*\*"#)

    /// True when the text uses pause/emphasis markup.
    static func containsMarkup(_ text: String) -> Bool {
        let range = NSRange(text.startIndex..., in: text)
        if let pauseRegex, pauseRegex.firstMatch(in: text, range: range) != nil {
            return true
        }
        if let emphasisRegex, emphasisRegex.firstMatch(in: text, range: range) != nil {
            return true
        }
        return false
    }

    /// Splits text into speech/pause segments. In dialogue mode, labelled
    /// lines keep their speaker (first distinct label = voice 0, second =
    /// voice 1, further labels cycle) and unlabelled paragraphs alternate.
    static func parse(_ text: String, dialogue: Bool) -> [SpeechSegment] {
        var segments: [SpeechSegment] = []
        var labelVoices: [String: Int] = [:]
        var nextVoice = 0
        var paragraphVoice = 0

        func voice(forLabel label: String) -> Int {
            if let existing = labelVoices[label] { return existing }
            let assigned = nextVoice % 2
            labelVoices[label] = assigned
            nextVoice += 1
            return assigned
        }

        let normalizedText = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let blocks: [String]
        if dialogue {
            let lines = normalizedText.components(separatedBy: "\n")
            let hasLabels = lines.contains { splitLabel($0.trimmingCharacters(in: .whitespaces)) != nil }
            blocks = hasLabels
                ? lines
                : normalizedText.components(separatedBy: "\n\n")
        } else {
            blocks = [normalizedText]
        }

        for block in blocks {
            var line = block.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty else { continue }
            var voiceIndex = 0
            if dialogue {
                if let labelled = splitLabel(line) {
                    voiceIndex = voice(forLabel: labelled.label.lowercased())
                    paragraphVoice = 1 - voiceIndex
                    line = labelled.text
                } else {
                    voiceIndex = paragraphVoice
                    paragraphVoice = 1 - paragraphVoice
                }
            }
            appendMarkupSegments(line, voiceIndex: voiceIndex, into: &segments)
        }
        return Self.clampingTotalPause(segments)
    }

    /// Total `[pause]` silence budget for one parse. Per-tag caps alone let
    /// imported text with thousands of tags allocate/write unbounded
    /// silence (jetsam / disk fill); the budget scales with actual speech
    /// and is hard-capped, so pause-only markup stays tiny.
    static func maxTotalPauseSeconds(speechCharacterCount: Int) -> Double {
        min(600, max(30, Double(max(0, speechCharacterCount)) / 20.0))
    }

    static func clampingTotalPause(_ segments: [SpeechSegment]) -> [SpeechSegment] {
        let speechChars = segments.reduce(0) { sum, segment in
            if case .speech(let text, _, _) = segment { return sum + text.count }
            return sum
        }
        var remaining = maxTotalPauseSeconds(speechCharacterCount: speechChars)
        return segments.compactMap { segment in
            guard case .pause(let seconds) = segment else { return segment }
            let allowed = min(seconds, remaining)
            remaining -= allowed
            return allowed > 0.001 ? .pause(seconds: allowed) : nil
        }
    }

    /// "Alba: hello" / "A: hello" → label + remainder. Labels are short and
    /// contain no sentence punctuation, URLs, or numeric-only timestamps.
    private static func splitLabel(_ line: String) -> (label: String, text: String)? {
        guard let colon = line.firstIndex(of: ":") else { return nil }
        let label = String(line[..<colon]).trimmingCharacters(in: .whitespaces)
        let rest = String(line[line.index(after: colon)...])
            .trimmingCharacters(in: .whitespaces)
        let lowerLabel = label.lowercased()
        let nonSpeakerPrefixes = ["chapter", "part", "section", "appendix", "figure", "table", "example", "warning", "caution", "note", "ps", "p.s", "http", "https", "ftp", "mailto"]
        guard !label.isEmpty, label.count <= 24, !rest.isEmpty,
              !rest.hasPrefix("//"),
              !nonSpeakerPrefixes.contains(where: { lowerLabel == $0 || lowerLabel.hasPrefix($0 + " ") }),
              label.first?.isUppercase == true,
              label.rangeOfCharacter(from: .letters) != nil,
              label.rangeOfCharacter(from: CharacterSet(charactersIn: ".!?;,()[]{}\"'/")) == nil,
              label.split(separator: " ").count <= 3
        else { return nil }
        return (label, rest)
    }

    private static func appendMarkupSegments(
        _ line: String,
        voiceIndex: Int,
        into segments: inout [SpeechSegment]
    ) {
        var emphasised = false
        guard let pauseRegex else {
            appendEmphasisSegments(line, voiceIndex: voiceIndex, emphasised: &emphasised, into: &segments)
            return
        }
        let nsRange = NSRange(line.startIndex..., in: line)
        let matches = pauseRegex.matches(in: line, range: nsRange)
        var cursor = line.startIndex
        for match in matches {
            guard let fullRange = Range(match.range, in: line) else { continue }
            appendEmphasisSegments(String(line[cursor..<fullRange.lowerBound]), voiceIndex: voiceIndex, emphasised: &emphasised, into: &segments)
            let number = Range(match.range(at: 1), in: line).flatMap { Double(line[$0]) } ?? 1
            let unit = Range(match.range(at: 2), in: line).map { line[$0].lowercased() } ?? "s"
            let seconds = unit == "ms" ? number / 1000 : number
            segments.append(.pause(seconds: min(max(seconds, 0.1), 10)))
            cursor = fullRange.upperBound
        }
        appendEmphasisSegments(String(line[cursor...]), voiceIndex: voiceIndex, emphasised: &emphasised, into: &segments)
    }

    private static func appendEmphasisSegments(
        _ text: String,
        voiceIndex: Int,
        emphasised: inout Bool,
        into segments: inout [SpeechSegment]
    ) {
        var rest = Substring(text)
        while let marker = rest.range(of: "**") {
            appendSpeech(String(rest[..<marker.lowerBound]), voiceIndex: voiceIndex, emphasised: emphasised, into: &segments)
            emphasised.toggle()
            rest = rest[marker.upperBound...]
        }
        appendSpeech(String(rest), voiceIndex: voiceIndex, emphasised: emphasised, into: &segments)
    }

    private static func appendSpeech(
        _ text: String,
        voiceIndex: Int,
        emphasised: Bool,
        into segments: inout [SpeechSegment]
    ) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        segments.append(.speech(text: trimmed, voiceIndex: voiceIndex, emphasised: emphasised))
    }
}

/// Minimal 16-bit mono WAV codec + sample processing for voice controls.
enum VoiceAudioProcessor {
    static func decodeWAV(_ rawData: Data) -> (samples: [Float], sampleRate: Int)? {
        let data = rawData.startIndex == 0 ? rawData : Data(rawData)
        guard data.count >= 44,
              String(decoding: data[0..<4], as: UTF8.self) == "RIFF",
              String(decoding: data[8..<12], as: UTF8.self) == "WAVE"
        else { return nil }
        var offset = 12
        var audioFormat = 0
        var sampleRate = 0
        var channels = 0
        var bitsPerSample = 0
        var pcmRange: Range<Int>?
        while offset + 8 <= data.count {
            let chunkID = String(decoding: data[offset..<(offset + 4)], as: UTF8.self)
            let chunkSizeU32 = readUInt32(data, at: offset + 4)
            let body = offset + 8
            let chunkSize = Int(chunkSizeU32)
            guard body + chunkSize <= data.count else { break }
            if chunkID == "fmt ", chunkSize >= 16 {
                audioFormat = Int(readUInt16(data, at: body))
                channels = Int(readUInt16(data, at: body + 2))
                sampleRate = Int(readUInt32(data, at: body + 4))
                bitsPerSample = Int(readUInt16(data, at: body + 14))
            } else if chunkID == "data" {
                pcmRange = body..<(body + chunkSize)
            }
            let nextOffset = body + chunkSize + (chunkSize % 2)
            guard nextOffset > offset else { break }
            offset = nextOffset
        }
        guard audioFormat == 1, bitsPerSample == 16,
              (1...8).contains(channels), (8_000...192_000).contains(sampleRate),
              let pcmRange else {
            return nil
        }
        let frameCount = pcmRange.count / (2 * channels)
        // Pointer loop over the validated PCM range: the previous
        // per-sample Data subscripting (bounds + bridging checks
        // per byte) ran on every sentence decode. Arithmetic is
        // identical, sample for sample: little-endian Int16,
        // / 32_767, channels summed in order then divided — mono
        // reader WAVs (the hot path) included.
        var samples = [Float](repeating: 0, count: frameCount)
        let channelCount = channels
        let pcmStart = pcmRange.lowerBound
        data.withUnsafeBytes { raw in
            samples.withUnsafeMutableBufferPointer { out in
                guard let outBase = out.baseAddress else { return }
                for frame in 0..<frameCount {
                    // Mix all channels down; left-only decoding
                    // silently lost the right channel of stereo
                    // controlled/reader input.
                    var sum: Float = 0
                    let frameStart = pcmStart + frame * channelCount * 2
                    for channel in 0..<channelCount {
                        let bits = raw.loadUnaligned(
                            fromByteOffset: frameStart + channel * 2,
                            as: UInt16.self)
                        sum += Float(Int16(bitPattern: UInt16(littleEndian: bits)))
                            / 32_767
                    }
                    outBase[frame] = sum / Float(channelCount)
                }
            }
        }
        return (samples, sampleRate)
    }

    static func encodeWAV(samples: [Float], sampleRate: Int) -> Data {
        var peak: Float = 0
        for sample in samples where sample.isFinite {
            let magnitude = abs(sample)
            if magnitude > peak { peak = magnitude }
        }
        let gain: Float = peak > 0.99 ? 0.99 / peak : 1
        let dataBytes = samples.count * 2
        guard sampleRate > 0,
              let riffSize = UInt32(exactly: 36 + dataBytes),
              let dataSize = UInt32(exactly: dataBytes),
              let rate32 = UInt32(exactly: sampleRate),
              let byteRate = UInt32(exactly: sampleRate * 2) else {
            return Data()
        }
        var data = Data(capacity: 44 + dataBytes)
        func append32(_ value: UInt32) {
            var little = value.littleEndian
            withUnsafeBytes(of: &little) { data.append(contentsOf: $0) }
        }
        func append16(_ value: UInt16) {
            var little = value.littleEndian
            withUnsafeBytes(of: &little) { data.append(contentsOf: $0) }
        }
        data.append(Data("RIFF".utf8))
        append32(riffSize)
        data.append(Data("WAVEfmt ".utf8))
        append32(16)
        append16(1)
        append16(1)
        append32(rate32)
        append32(byteRate)
        append16(2)
        append16(16)
        data.append(Data("data".utf8))
        append32(dataSize)
        var pcm = [UInt8](repeating: 0, count: dataBytes)
        // Pointer loop, byte-identical output: same gain, clamp,
        // truncation toward zero, and little-endian byte order.
        samples.withUnsafeBufferPointer { source in
            pcm.withUnsafeMutableBufferPointer { out in
                guard let sourceBase = source.baseAddress,
                      let outBase = out.baseAddress else { return }
                for i in 0..<source.count {
                    let sample = sourceBase[i]
                    let scaled = sample.isFinite
                        ? max(-1, min(1, sample * gain)) : 0
                    let value = UInt16(bitPattern: Int16(scaled * 32_767))
                    outBase[i * 2] = UInt8(value & 0xFF)
                    outBase[i * 2 + 1] = UInt8(value >> 8)
                }
            }
        }
        data.append(contentsOf: pcm)
        return data
    }

    /// Applies pitch-preserving speed and formant-friendly pitch shifting via
    /// AVAudioEngine offline rendering + AVAudioUnitTimePitch, falling back to
    /// pure-Swift OLA/resampling if offline setup fails.
    static func apply(_ controls: VoiceControls, to samples: [Float], sampleRate: Int = 24_000) -> [Float] {
        var controls = controls
        controls.speed = controls.speed.isFinite ? min(2.0, max(0.5, controls.speed)) : 1
        controls.pitchSemitones = controls.pitchSemitones.isFinite ? min(6, max(-6, controls.pitchSemitones)) : 0
        guard !controls.isDefault, !samples.isEmpty else { return samples }
        if sampleRate > 0, let rendered = renderTimePitch(samples: samples, sampleRate: sampleRate, controls: controls) {
            return rendered
        }
        var result = samples
        if controls.pitchSemitones != 0 {
            result = pitchShift(result, semitones: controls.pitchSemitones)
        }
        if controls.speed != 1 {
            result = resample(result, factor: controls.speed)
        }
        return result
    }

    static func applyBoundaryFades(_ samples: inout [Float], sampleRate: Int, milliseconds: Int = 12) {
        let fade = min(samples.count / 4, max(0, sampleRate * milliseconds / 1000))
        guard fade > 0 else { return }
        for i in 0..<fade {
            let g = Float(0.5 - 0.5 * cos(Double.pi * Double(i) / Double(fade)))
            samples[i] *= g
            samples[samples.count - 1 - i] *= g
        }
    }

    private static func renderTimePitch(samples: [Float], sampleRate: Int, controls: VoiceControls) -> [Float]? {
        let rate = max(0.5, min(2.0, Float(controls.speed)))
        let pitchCents = max(-600, min(600, Float(controls.pitchSemitones * 100.0)))
        guard let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: Double(sampleRate),
            channels: 1,
            interleaved: false
        ) else { return nil }
        let inputCount = AVAudioFrameCount(samples.count)
        guard inputCount > 0,
              let inputBuffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: inputCount),
              let inputChannel = inputBuffer.floatChannelData?[0] else { return nil }
        inputBuffer.frameLength = inputCount
        for i in 0..<samples.count {
            let s = samples[i]
            inputChannel[i] = s.isFinite ? s : 0
        }

        let engine = AVAudioEngine()
        let player = AVAudioPlayerNode()
        let timePitch = AVAudioUnitTimePitch()
        timePitch.rate = rate
        timePitch.pitch = pitchCents
        timePitch.overlap = 8.0

        engine.attach(player)
        engine.attach(timePitch)
        engine.connect(player, to: timePitch, format: format)
        engine.connect(timePitch, to: engine.mainMixerNode, format: format)

        let maxBlock: AVAudioFrameCount = 4096
        do {
            try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: maxBlock)
            try engine.start()
        } catch {
            return nil
        }
        defer {
            player.stop()
            engine.stop()
        }

        player.scheduleBuffer(inputBuffer, at: nil, options: .interrupts, completionHandler: nil)
        player.play()

        let expectedOutput = max(1, Int((Double(samples.count) / Double(rate)).rounded()))
        guard let renderBuffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: maxBlock) else {
            return nil
        }
        var output: [Float] = []
        output.reserveCapacity(expectedOutput)
        var renderedFrames = 0
        let maxTotalFrames = expectedOutput + sampleRate // allow slight filter tail safety bound

        while renderedFrames < expectedOutput && renderedFrames < maxTotalFrames {
            let remaining = AVAudioFrameCount(min(Int(maxBlock), expectedOutput - renderedFrames))
            do {
                let status = try engine.renderOffline(remaining, to: renderBuffer)
                if status == .error { return nil }
                if status == .success || status == .insufficientDataFromInputNode {
                    let count = Int(renderBuffer.frameLength)
                    if count == 0 { break }
                    if let ch = renderBuffer.floatChannelData?[0] {
                        for i in 0..<count {
                            output.append(ch[i])
                        }
                    }
                    renderedFrames += count
                } else {
                    break
                }
            } catch {
                return nil
            }
        }
        return output.isEmpty ? nil : output
    }

    /// factor > 1 = shorter/faster (and higher pitched).
    static func resample(_ samples: [Float], factor: Double) -> [Float] {
        guard factor.isFinite, factor > 0, samples.count > 1 else { return samples }
        let factor = min(4.0, max(0.25, factor))
        let outputCount = max(1, Int(Double(samples.count) / factor))
        var output: [Float] = []
        output.reserveCapacity(outputCount)
        for index in 0..<outputCount {
            let position = Double(index) * factor
            let lower = min(Int(position), samples.count - 1)
            let upper = min(lower + 1, samples.count - 1)
            let fraction = Float(position - Double(lower))
            output.append(samples[lower] * (1 - fraction) + samples[upper] * fraction)
        }
        return output
    }

    /// Pitch shift keeping duration: resample by the pitch ratio, then
    /// overlap-add time-stretch back. Fallback when offline AVAudioEngine fails.
    static func pitchShift(_ samples: [Float], semitones: Double) -> [Float] {
        guard semitones.isFinite else { return samples }
        let ratio = pow(2.0, min(12, max(-12, semitones)) / 12.0)
        guard ratio != 1, samples.count > 2048 else {
            return samples
        }
        let shifted = resample(samples, factor: ratio)
        guard shifted.count > 1024 else { return samples }
        return timeStretch(shifted, factor: ratio)
    }

    /// factor > 1 = longer output.
    static func timeStretch(_ samples: [Float], factor: Double) -> [Float] {
        guard factor.isFinite, factor > 0, samples.count > 1024 else { return samples }
        let factor = min(4.0, max(0.25, factor))
        let window = samples.count > 2048 ? 1024 : 512
        let synthesisHop = window / 4
        let analysisHop = Double(synthesisHop) / factor
        let padded = samples + [Float](repeating: 0, count: window)
        let targetLength = max(1, Int(Double(samples.count) * factor))
        let outputCount = targetLength + window
        var output = [Float](repeating: 0, count: outputCount)
        var weights = [Float](repeating: 0, count: outputCount)
        var analysisPosition = 0.0
        var synthesisPosition = 0
        while synthesisPosition + window <= outputCount {
            let start = Int(analysisPosition)
            guard start + window <= padded.count else { break }
            for index in 0..<window {
                let phase = Double(index) / Double(window)
                let envelope = Float(0.5 - 0.5 * cos(2 * Double.pi * phase))
                output[synthesisPosition + index] += padded[start + index] * envelope
                weights[synthesisPosition + index] += envelope
            }
            analysisPosition += analysisHop
            synthesisPosition += synthesisHop
        }
        for index in 0..<min(targetLength, output.count) where weights[index] > 0.001 {
            output[index] /= weights[index]
        }
        return Array(output.prefix(targetLength))
    }

    private static func readUInt16(_ data: Data, at offset: Int) -> UInt16 {
        UInt16(data[offset]) | (UInt16(data[offset + 1]) << 8)
    }

    private static func readUInt32(_ data: Data, at offset: Int) -> UInt32 {
        UInt32(data[offset])
            | (UInt32(data[offset + 1]) << 8)
            | (UInt32(data[offset + 2]) << 16)
            | (UInt32(data[offset + 3]) << 24)
    }
}

extension TTSEngine {
    /// Synthesises markup/dialogue segments with two voices and voice
    /// controls, running decoding, AVAudioUnitTimePitch rendering, and
    /// disk appends off MainActor while reporting live ETA progress.
    func synthesizeControlled(
        text: String,
        voices: [VoiceProfile],
        controls: VoiceControls,
        dialogue: Bool,
        progress: @escaping (Int, Int) -> Void,
        onDetailedProgress: ((GenerationProgress) -> Void)? = nil
    ) async throws -> (url: URL, fromCache: Bool) {
        // Durable read-through cache for the assembled render.
        // Segments were already cached individually, but the final
        // controlled/dialogue WAV (speed/pitch/pauses applied) was
        // temp-only and deleted by callers, so replaying the same
        // Speak text regenerated and re-rendered everything. Key:
        // raw text (markup included), every voice fingerprint in
        // order, controls, dialogue mode, precision/language/
        // expressiveness/compatibility, pronunciation/tunings, and
        // model version.
        let voiceKeys = voices.map { Self.voiceFingerprintKey(for: $0) }
        let controlledCacheURL = Self.synthesisCacheURL(forKeyMaterial:
            "controlled-v1|\(Self.modelVersionTag)|\(language.rawValue)|\(precision.rawValue)|compat=\(useCompatibilityComputeUnits)|exp=\(expressiveness.rawValue)|dialogue=\(dialogue)|speed=\(controls.speed)|pitch=\(controls.pitchSemitones)\(Self.spokenTextSettingsTag())|voices=\(voiceKeys.joined(separator: ">"))|\(text)")
        if Self.adoptAndValidateCachedWAV(at: controlledCacheURL) {
            progress(1, 1)
            onDetailedProgress?(GenerationProgress(
                fraction: 1, chunkDone: 1, chunkTotal: 1,
                generatedAudioSeconds: 0, estimatedTotalAudioSeconds: 0,
                elapsedSeconds: 0, etaSeconds: 0, speedRTFx: nil
            ))
            return (controlledCacheURL, true)
        }
        let segments = SpeechMarkup.parse(text, dialogue: dialogue)
        let speechCount = segments.filter {
            if case .speech = $0 { return true }
            return false
        }.count
        guard speechCount > 0, !voices.isEmpty else {
            throw EngineError.emptyText
        }
        // Duration/storage preflight: pause silence is budget-capped in
        // SpeechMarkup.parse, and the estimated output must fit on disk
        // before synthesis starts writing it.
        let totalPauseSeconds = segments.reduce(0.0) { sum, segment in
            if case .pause(let seconds) = segment { return sum + seconds }
            return sum
        }
        let speechChars = segments.reduce(0) { sum, segment in
            if case .speech(let t, _, _) = segment { return sum + t.count }
            return sum
        }
        let estimatedBytes = Int64((Double(speechChars) / 14.0 + totalPauseSeconds) * 48_000) + 50_000_000
        if let freeBytes = Self.freeStorageBytes(), freeBytes < estimatedBytes {
            throw EngineError.insufficientStorage(
                "Not enough free storage to generate this audio (needs about \(estimatedBytes / 1_000_000) MB free including safety headroom; \(freeBytes / 1_000_000) MB available). Free up space and try again."
            )
        }

        let rawURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("controlled-\(UUID().uuidString).f32")
        FileManager.default.createFile(atPath: rawURL.path, contents: nil)
        let rawHandle = try FileHandle(forWritingTo: rawURL)
        registerActiveTempURL(rawURL)
        defer {
            try? rawHandle.close()
            try? FileManager.default.removeItem(at: rawURL)
            unregisterActiveTempURL(rawURL)
        }

        var targetSampleRate: Int?
        var pendingPauseSeconds: [Double] = []
        var lastVoiceIndex: Int?
        var justPaused = false
        var sampleCount = 0
        var peak: Float = 0
        var done = 0
        let startedAt = Date()
        let totalChars = max(1, segments.reduce(0) { sum, seg in
            if case .speech(let t, _, _) = seg { return sum + t.count }
            return sum
        })
        let estTotalAudio = max(1.0, Double(totalChars) / (14.0 * max(0.5, controls.speed)))
        progress(0, speechCount)
        onDetailedProgress?(GenerationProgress(
            fraction: 0, chunkDone: 0, chunkTotal: speechCount,
            generatedAudioSeconds: 0, estimatedTotalAudioSeconds: estTotalAudio,
            elapsedSeconds: 0, etaSeconds: nil, speedRTFx: nil
        ))

        func writeSilence(seconds: Double, sampleRate: Int) async throws {
            let count = max(0, Int(seconds * Double(sampleRate)))
            guard count > 0 else { return }
            try await Task.detached(priority: .userInitiated) {
                let zeros = [Float](repeating: 0, count: min(count, 24_000))
                var remaining = count
                while remaining > 0 {
                    let batch = min(remaining, zeros.count)
                    try zeros.withUnsafeBufferPointer { (buf: UnsafeBufferPointer<Float>) in
                        try rawHandle.write(contentsOf: Data(buffer: UnsafeBufferPointer(start: buf.baseAddress, count: batch)))
                    }
                    remaining -= batch
                }
            }.value
            sampleCount += count
        }

        for segment in segments {
            try Task.checkCancellation()
            switch segment {
            case .pause(let seconds):
                justPaused = true
                if let rate = targetSampleRate {
                    try await writeSilence(seconds: seconds, sampleRate: rate)
                } else {
                    pendingPauseSeconds.append(seconds)
                }
            case .speech(let segmentText, let voiceIndex, let emphasised):
                if dialogue, let previous = lastVoiceIndex, previous != voiceIndex, !justPaused, let rate = targetSampleRate {
                    // Natural ~450 ms conversational breath gap between speaker turns.
                    try await writeSilence(seconds: 0.45, sampleRate: rate)
                }
                lastVoiceIndex = voiceIndex
                justPaused = false

                if !Self.isSpeakableParagraph(segmentText) {
                    justPaused = true
                    if let rate = targetSampleRate {
                        try await writeSilence(seconds: 0.35, sampleRate: rate)
                    } else {
                        pendingPauseSeconds.append(0.35)
                    }
                    done += 1
                    progress(done, speechCount)
                    continue
                }

                let voice = voices[min(voiceIndex, voices.count - 1)]
                // Per-voice checkpoint identity: identical segment text in
                // different dialogue voices must never reuse another
                // voice's checkpointed chunks.
                let segmentCheckpointID = "controlled-" + String(
                    GenerationStorage.textHash(
                        "\(VoiceStore.favouriteKey(for: voice))|\(segmentText)"
                    ).prefix(24)
                )
                let synthesis = try await synthesizeLong(
                    text: segmentText,
                    voice: voice,
                    progress: { current, total in
                        if speechCount == 1 {
                            progress(current, total)
                        }
                    },
                    onDetailedProgress: speechCount == 1 ? onDetailedProgress : nil,
                    checkpointID: segmentCheckpointID
                )
                defer {
                    if !synthesis.fromCache {
                        try? FileManager.default.removeItem(at: synthesis.url)
                    }
                }
                let lockedRate = targetSampleRate
                let segmentResult = try await Task.detached(priority: .userInitiated) { () -> (rate: Int, decodedRate: Int, samples: [Float], peak: Float) in
                    let wav = try Data(contentsOf: synthesis.url)
                    guard let decoded = VoiceAudioProcessor.decodeWAV(wav) else {
                        throw EngineError.generationFailed("Could not decode generated audio.")
                    }
                    let rate = lockedRate ?? decoded.sampleRate
                    var segmentSamples = decoded.samples
                    if decoded.sampleRate != rate && rate > 0 {
                        segmentSamples = VoiceAudioProcessor.resample(
                            segmentSamples,
                            factor: Double(decoded.sampleRate) / Double(rate)
                        )
                    }
                    var segmentControls = controls
                    var gain: Float = 1
                    if emphasised {
                        // Subtle, natural emphasis lift instead of jarring shift.
                        segmentControls.speed = max(0.5, controls.speed * 0.95)
                        segmentControls.pitchSemitones = min(6, controls.pitchSemitones + 0.8)
                        gain = 1.15
                    }
                    var processed = VoiceAudioProcessor.apply(segmentControls, to: segmentSamples, sampleRate: rate)
                    if gain != 1 {
                        for i in processed.indices { processed[i] *= gain }
                    }
                    VoiceAudioProcessor.applyBoundaryFades(&processed, sampleRate: rate, milliseconds: 12)
                    var localPeak: Float = 0
                    for sample in processed where sample.isFinite {
                        let mag = abs(sample)
                        if mag > localPeak { localPeak = mag }
                    }
                    return (rate, decoded.sampleRate, processed, localPeak)
                }.value

                if targetSampleRate == nil {
                    targetSampleRate = segmentResult.rate
                    for pauseSec in pendingPauseSeconds {
                        try await writeSilence(seconds: pauseSec, sampleRate: segmentResult.rate)
                    }
                    pendingPauseSeconds.removeAll()
                }
                if segmentResult.peak > peak { peak = segmentResult.peak }
                let processed = segmentResult.samples
                try await Task.detached(priority: .userInitiated) {
                    try processed.withUnsafeBufferPointer { (buf: UnsafeBufferPointer<Float>) in
                        try rawHandle.write(contentsOf: Data(buffer: buf))
                    }
                }.value
                sampleCount += processed.count
                done += 1
                progress(done, speechCount)

                let elapsed = max(0.05, Date().timeIntervalSince(startedAt))
                let generatedAudio = Double(sampleCount) / Double(max(1, segmentResult.rate))
                let frac = Double(done) / Double(max(1, speechCount))
                let eta: Double? = done < speechCount ? max(0, elapsed * (Double(speechCount - done) / Double(done))) : 0
                onDetailedProgress?(GenerationProgress(
                    fraction: min(done == speechCount ? 1.0 : 0.97, frac),
                    chunkDone: done,
                    chunkTotal: speechCount,
                    generatedAudioSeconds: generatedAudio,
                    estimatedTotalAudioSeconds: max(estTotalAudio, generatedAudio),
                    elapsedSeconds: elapsed,
                    etaSeconds: eta,
                    speedRTFx: elapsed >= 1.0 ? (generatedAudio / elapsed) : nil
                ))
            }
        }
        guard sampleCount > 0, let sampleRate = targetSampleRate else {
            throw EngineError.emptyAudio
        }
        try rawHandle.close()
        let finalPeak = peak
        let finalSampleCount = sampleCount
        let outURL = try await Task.detached(priority: .userInitiated) {
            try Self.wavFile(
                fromRawFloatFile: rawURL,
                sampleCount: finalSampleCount,
                peak: finalPeak,
                sampleRate: sampleRate,
                prefix: "controlled"
            )
        }.value
        if let clonedVoice = voices.first(where: { $0.isCloned }) {
            CloneSafety.addingDisclosure(toFileAt: outURL, voiceName: clonedVoice.name)
        }
        // Save the assembled render durably (after disclosure) for
        // instant replay; the temp copy is still returned because
        // callers delete non-cache results after promotion.
        if !Self.storeInSynthesisCache(
            fileAt: outURL, cacheURL: controlledCacheURL,
            excluding: activeTempURLs) {
            Self.logError("Could not save controlled render to the durable cache; it will regenerate next time.")
        }
        return (outURL, false)
    }
}
