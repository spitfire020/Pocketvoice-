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
        return segments
    }

    /// "Alba: hello" / "A: hello" → label + remainder. Labels are short and
    /// contain no sentence punctuation, URLs, or numeric-only timestamps.
    private static func splitLabel(_ line: String) -> (label: String, text: String)? {
        guard let colon = line.firstIndex(of: ":") else { return nil }
        let label = String(line[..<colon]).trimmingCharacters(in: .whitespaces)
        let rest = String(line[line.index(after: colon)...])
            .trimmingCharacters(in: .whitespaces)
        let lowerLabel = label.lowercased()
        guard !label.isEmpty, label.count <= 24, !rest.isEmpty,
              !rest.hasPrefix("//"),
              !["http", "https", "ftp", "mailto"].contains(lowerLabel),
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
        guard audioFormat == 1, bitsPerSample == 16, channels >= 1, sampleRate > 0, let pcmRange else {
            return nil
        }
        let frameCount = pcmRange.count / (2 * channels)
        var samples: [Float] = []
        samples.reserveCapacity(frameCount)
        for frame in 0..<frameCount {
            let index = pcmRange.lowerBound + frame * 2 * channels
            let value = Int16(bitPattern: readUInt16(data, at: index))
            samples.append(Float(value) / 32_767)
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
        for i in 0..<samples.count {
            let sample = samples[i]
            let scaled = sample.isFinite ? max(-1, min(1, sample * gain)) : 0
            let value = UInt16(bitPattern: Int16(scaled * 32_767))
            pcm[i * 2] = UInt8(value & 0xFF)
            pcm[i * 2 + 1] = UInt8(value >> 8)
        }
        data.append(contentsOf: pcm)
        return data
    }

    /// Applies pitch then speed. Emphasis is folded in by the caller via
    /// adjusted controls.
    static func apply(_ controls: VoiceControls, to samples: [Float]) -> [Float] {
        var result = samples
        if controls.pitchSemitones != 0 {
            result = pitchShift(result, semitones: controls.pitchSemitones)
        }
        if controls.speed != 1 {
            result = resample(result, factor: controls.speed)
        }
        return result
    }

    /// factor > 1 = shorter/faster (and higher pitched).
    static func resample(_ samples: [Float], factor: Double) -> [Float] {
        guard factor > 0, samples.count > 1 else { return samples }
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
    /// overlap-add time-stretch back. Simple WSOLA-free OLA; fine for the
    /// ±6 semitone range offered in the UI.
    static func pitchShift(_ samples: [Float], semitones: Double) -> [Float] {
        let ratio = pow(2.0, semitones / 12.0)
        guard ratio != 1, samples.count > 2048 else {
            return samples
        }
        let shifted = resample(samples, factor: ratio)
        guard shifted.count > 1024 else { return samples }
        return timeStretch(shifted, factor: ratio)
    }

    /// factor > 1 = longer output.
    static func timeStretch(_ samples: [Float], factor: Double) -> [Float] {
        guard factor > 0, samples.count > 1024 else { return samples }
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
    /// controls, streaming processed Float32 samples to disk so long
    /// articles don't blow memory.
    func synthesizeControlled(
        text: String,
        voices: [VoiceProfile],
        controls: VoiceControls,
        dialogue: Bool,
        progress: @escaping (Int, Int) -> Void
    ) async throws -> (url: URL, fromCache: Bool) {
        let segments = SpeechMarkup.parse(text, dialogue: dialogue)
        let speechCount = segments.filter {
            if case .speech = $0 { return true }
            return false
        }.count
        guard speechCount > 0, !voices.isEmpty else {
            throw EngineError.emptyText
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
        var sampleCount = 0
        var peak: Float = 0
        var done = 0
        progress(0, speechCount)

        func writeSilence(seconds: Double, sampleRate: Int) throws {
            let count = max(0, Int(seconds * Double(sampleRate)))
            guard count > 0 else { return }
            let zeros = [Float](repeating: 0, count: min(count, 24_000))
            var remaining = count
            while remaining > 0 {
                let batch = min(remaining, zeros.count)
                try zeros.withUnsafeBufferPointer { buf in
                    try rawHandle.write(contentsOf: Data(buffer: UnsafeBufferPointer(start: buf.baseAddress, count: batch)))
                }
                remaining -= batch
            }
            sampleCount += count
        }

        for segment in segments {
            try Task.checkCancellation()
            switch segment {
            case .pause(let seconds):
                if let rate = targetSampleRate {
                    try writeSilence(seconds: seconds, sampleRate: rate)
                } else {
                    pendingPauseSeconds.append(seconds)
                }
            case .speech(let segmentText, let voiceIndex, let emphasised):
                let voice = voices[min(voiceIndex, voices.count - 1)]
                let synthesis = try await synthesizeLong(
                    text: segmentText,
                    voice: voice,
                    progress: { current, total in
                        if speechCount == 1 {
                            progress(current, total)
                        }
                    }
                )
                defer {
                    if !synthesis.fromCache {
                        try? FileManager.default.removeItem(at: synthesis.url)
                    }
                }
                let wav = try Data(contentsOf: synthesis.url)
                guard let decoded = VoiceAudioProcessor.decodeWAV(wav) else {
                    throw EngineError.generationFailed("Could not decode generated audio.")
                }
                let rate: Int
                if let locked = targetSampleRate {
                    rate = locked
                } else {
                    rate = decoded.sampleRate
                    targetSampleRate = rate
                    for pauseSec in pendingPauseSeconds {
                        try writeSilence(seconds: pauseSec, sampleRate: rate)
                    }
                    pendingPauseSeconds.removeAll()
                }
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
                    segmentControls.speed = max(0.5, controls.speed * 0.92)
                    segmentControls.pitchSemitones = min(6, controls.pitchSemitones + 2)
                    gain = 1.1
                }
                var processed = VoiceAudioProcessor.apply(segmentControls, to: segmentSamples)
                if gain != 1 {
                    for i in processed.indices { processed[i] *= gain }
                }
                for sample in processed where sample.isFinite {
                    let mag = abs(sample)
                    if mag > peak { peak = mag }
                }
                try processed.withUnsafeBufferPointer { buf in
                    try rawHandle.write(contentsOf: Data(buffer: buf))
                }
                sampleCount += processed.count
                done += 1
                progress(done, speechCount)
            }
        }
        guard sampleCount > 0, let sampleRate = targetSampleRate else {
            throw EngineError.emptyAudio
        }
        try rawHandle.close()
        let outURL = try Self.wavFile(
            fromRawFloatFile: rawURL,
            sampleCount: sampleCount,
            peak: peak,
            sampleRate: sampleRate,
            prefix: "controlled"
        )
        return (outURL, false)
    }
}
