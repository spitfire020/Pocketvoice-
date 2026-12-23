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
    /// True when the text uses pause/emphasis markup.
    static func containsMarkup(_ text: String) -> Bool {
        text.contains("[pause") || text.contains("**")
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

        let blocks = dialogue
            ? text.components(separatedBy: .newlines)
            : [text]
        for block in blocks {
            var line = block.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { continue }
            var voiceIndex = 0
            if dialogue {
                if let labelled = splitLabel(line) {
                    voiceIndex = voice(forLabel: labelled.label.lowercased())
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
    /// contain no sentence punctuation, so ordinary prose rarely matches.
    private static func splitLabel(_ line: String) -> (label: String, text: String)? {
        guard let colon = line.firstIndex(of: ":") else { return nil }
        let label = String(line[..<colon]).trimmingCharacters(in: .whitespaces)
        let rest = String(line[line.index(after: colon)...])
            .trimmingCharacters(in: .whitespaces)
        guard !label.isEmpty, label.count <= 24, !rest.isEmpty,
              label.rangeOfCharacter(from: CharacterSet(charactersIn: ".!?;,()[]{}\"'")) == nil,
              label.split(separator: " ").count <= 3
        else { return nil }
        return (label, rest)
    }

    private static func appendMarkupSegments(
        _ line: String,
        voiceIndex: Int,
        into segments: inout [SpeechSegment]
    ) {
        // Tokenise on [pause ...] first, then **emphasis** inside each part.
        var rest = Substring(line)
        while let open = rest.range(of: "[pause") {
            appendEmphasisSegments(String(rest[..<open.lowerBound]), voiceIndex: voiceIndex, into: &segments)
            let afterOpen = rest[open.upperBound...]
            guard let close = afterOpen.firstIndex(of: "]") else {
                appendEmphasisSegments(String(rest[open.lowerBound...]), voiceIndex: voiceIndex, into: &segments)
                return
            }
            let spec = String(afterOpen[..<close]).trimmingCharacters(in: .whitespaces)
            segments.append(.pause(seconds: pauseSeconds(spec)))
            rest = afterOpen[afterOpen.index(after: close)...]
        }
        appendEmphasisSegments(String(rest), voiceIndex: voiceIndex, into: &segments)
    }

    private static func pauseSeconds(_ spec: String) -> Double {
        let lowered = spec.lowercased()
        let number = Double(lowered.filter { $0.isNumber || $0 == "." }) ?? 1
        let seconds = lowered.contains("ms") ? number / 1000 : number
        return min(max(seconds, 0.1), 10)
    }

    private static func appendEmphasisSegments(
        _ text: String,
        voiceIndex: Int,
        into segments: inout [SpeechSegment]
    ) {
        var rest = Substring(text)
        while let open = rest.range(of: "**") {
            appendSpeech(String(rest[..<open.lowerBound]), voiceIndex: voiceIndex, emphasised: false, into: &segments)
            let afterOpen = rest[open.upperBound...]
            guard let close = afterOpen.range(of: "**") else {
                appendSpeech(String(afterOpen), voiceIndex: voiceIndex, emphasised: true, into: &segments)
                return
            }
            appendSpeech(String(afterOpen[..<close.lowerBound]), voiceIndex: voiceIndex, emphasised: true, into: &segments)
            rest = afterOpen[close.upperBound...]
        }
        appendSpeech(String(rest), voiceIndex: voiceIndex, emphasised: false, into: &segments)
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
    static func decodeWAV(_ data: Data) -> (samples: [Float], sampleRate: Int)? {
        guard data.count > 44,
              String(decoding: data[0..<4], as: UTF8.self) == "RIFF"
        else { return nil }
        var offset = 12
        var sampleRate = 24_000
        var channels = 1
        var bitsPerSample = 16
        while offset + 8 <= data.count {
            let chunkID = String(decoding: data[offset..<(offset + 4)], as: UTF8.self)
            let chunkSize = Int(readUInt32(data, at: offset + 4))
            let body = offset + 8
            if chunkID == "fmt ", body + 16 <= data.count {
                channels = Int(readUInt16(data, at: body + 2))
                sampleRate = Int(readUInt32(data, at: body + 4))
                bitsPerSample = Int(readUInt16(data, at: body + 14))
            } else if chunkID == "data" {
                guard bitsPerSample == 16, channels >= 1 else { return nil }
                let available = min(chunkSize, data.count - body)
                let frameCount = available / (2 * channels)
                var samples: [Float] = []
                samples.reserveCapacity(frameCount)
                for frame in 0..<frameCount {
                    let index = body + frame * 2 * channels
                    let value = Int16(bitPattern: readUInt16(data, at: index))
                    samples.append(Float(value) / 32_767)
                }
                return (samples, sampleRate)
            }
            offset = body + chunkSize + (chunkSize % 2)
        }
        return nil
    }

    static func encodeWAV(samples: [Float], sampleRate: Int) -> Data {
        let peak = samples.map(abs).max() ?? 0
        let gain: Float = peak > 0.99 ? 0.99 / peak : 1
        var data = Data()
        let dataBytes = samples.count * 2
        func append32(_ value: UInt32) {
            var little = value.littleEndian
            data.append(Data(bytes: &little, count: 4))
        }
        func append16(_ value: UInt16) {
            var little = value.littleEndian
            data.append(Data(bytes: &little, count: 2))
        }
        data.append(Data("RIFF".utf8))
        append32(UInt32(36 + dataBytes))
        data.append(Data("WAVEfmt ".utf8))
        append32(16)
        append16(1)
        append16(1)
        append32(UInt32(sampleRate))
        append32(UInt32(sampleRate * 2))
        append16(2)
        append16(16)
        data.append(Data("data".utf8))
        append32(UInt32(dataBytes))
        for sample in samples {
            let scaled = sample.isFinite ? max(-1, min(1, sample * gain)) : 0
            var value = Int16(scaled * 32_767).littleEndian
            data.append(Data(bytes: &value, count: 2))
        }
        return data
    }

    /// Applies speed then pitch. Emphasis is folded in by the caller via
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
            return resample(samples, factor: ratio)
        }
        let shifted = resample(samples, factor: ratio)
        return timeStretch(shifted, factor: ratio)
    }

    /// factor > 1 = longer output.
    static func timeStretch(_ samples: [Float], factor: Double) -> [Float] {
        guard factor > 0, samples.count > 2048 else { return samples }
        let window = 1024
        let synthesisHop = 256
        let analysisHop = Double(synthesisHop) / factor
        let outputCount = Int(Double(samples.count) * factor) + window
        var output = [Float](repeating: 0, count: outputCount)
        var weights = [Float](repeating: 0, count: outputCount)
        var analysisPosition = 0.0
        var synthesisPosition = 0
        while synthesisPosition + window < outputCount {
            let start = Int(analysisPosition)
            guard start + window <= samples.count else { break }
            for index in 0..<window {
                let phase = Double(index) / Double(window)
                let envelope = Float(0.5 - 0.5 * cos(2 * Double.pi * phase))
                output[synthesisPosition + index] += samples[start + index] * envelope
                weights[synthesisPosition + index] += envelope
            }
            analysisPosition += analysisHop
            synthesisPosition += synthesisHop
        }
        for index in output.indices where weights[index] > 0.001 {
            output[index] /= weights[index]
        }
        return Array(output.prefix(max(1, Int(Double(samples.count) * factor))))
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
    /// controls, stitching pauses and emphasis into one WAV.
    /// Live streaming is not supported on this path (segments are rendered
    /// then processed); the caller should disable live playback.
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
        guard speechCount > 0, let primary = voices.first else {
            throw EngineError.emptyText
        }
        var samples: [Float] = []
        var sampleRate = 24_000
        var done = 0
        progress(0, speechCount)
        for segment in segments {
            try Task.checkCancellation()
            switch segment {
            case .pause(let seconds):
                samples.append(contentsOf: [Float](
                    repeating: 0,
                    count: Int(seconds * Double(sampleRate))
                ))
            case .speech(let segmentText, let voiceIndex, let emphasised):
                let voice = voices[min(voiceIndex, voices.count - 1)]
                let synthesis = try await synthesizeLong(
                    text: segmentText,
                    voice: voice,
                    progress: { _, _ in }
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
                sampleRate = decoded.sampleRate
                var segmentControls = controls
                var gain: Float = 1
                if emphasised {
                    segmentControls.speed = max(0.5, controls.speed * 0.92)
                    segmentControls.pitchSemitones = min(6, controls.pitchSemitones + 2)
                    gain = 1.1
                }
                var processed = VoiceAudioProcessor.apply(segmentControls, to: decoded.samples)
                if gain != 1 {
                    processed = processed.map { $0 * gain }
                }
                samples.append(contentsOf: processed)
                done += 1
                progress(done, speechCount)
            }
        }
        _ = primary
        guard !samples.isEmpty else { throw EngineError.emptyAudio }
        let wavData = VoiceAudioProcessor.encodeWAV(samples: samples, sampleRate: sampleRate)
        let outURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("controlled-\(UUID().uuidString).wav")
        try wavData.write(to: outURL, options: .atomic)
        return (outURL, false)
    }
}
