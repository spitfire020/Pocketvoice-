import AVFoundation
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

    /// Analyses first 10 s: duration, clipping, silence, level/noise.
    static func analyse(url: URL) -> QualityReport? {
        guard let file = try? AVAudioFile(forReading: url) else { return nil }
        let format = file.processingFormat
        let frames = AVAudioFrameCount(min(Double(file.length), format.sampleRate * 10))
        guard frames > 0, let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames),
              (try? file.read(into: buffer, frameCount: frames)) != nil,
              let channels = buffer.floatChannelData else { return nil }
        let count = Int(buffer.frameLength)
        guard count > 0 else { return nil }
        var peak: Float = 0, sumSq: Double = 0, clipped = 0, silent = 0
        for i in 0..<count {
            let s = channels[0][i]
            peak = max(peak, abs(s)); sumSq += Double(s * s)
            if abs(s) >= 0.99 { clipped += 1 }
            if abs(s) < 0.01 { silent += 1 }
        }
        let rms = Float((sumSq / Double(count)).squareRoot())
        let duration = Double(file.length) / format.sampleRate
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
        info.append(subchunk("ICMT", "Synthetic audio generated on-device by PocketVoice with cloned voice '\(voiceName)'. Not a real recording."))
        info.append(subchunk("ISFT", "PocketVoice"))
        var list = Data("LIST".utf8)
        var listSize = UInt32(info.count).littleEndian
        withUnsafeBytes(of: &listSize) { list.append(contentsOf: $0) }
        list.append(info)
        // Insert before the data chunk.
        var offset = 12, insertAt: Int?
        while offset + 8 <= data.count {
            let id = String(bytes: data[offset..<offset+4], encoding: .ascii) ?? ""
            let size = Int(data[offset+4..<offset+8].withUnsafeBytes { $0.load(as: UInt32.self).littleEndian })
            if id == "data" { insertAt = offset; break }
            offset += 8 + size + (size % 2)
        }
        guard let insertAt else { return wav }
        var out = Data(data[0..<insertAt]); out.append(list); out.append(data[insertAt...])
        var riffSize = UInt32(out.count - 8).littleEndian
        withUnsafeBytes(of: &riffSize) { out.replaceSubrange(4..<8, with: $0) }
        return out
    }
}
