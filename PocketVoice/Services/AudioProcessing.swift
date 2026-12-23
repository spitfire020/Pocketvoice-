import AVFoundation
import Foundation

/// Library storage format preference (About → Storage).
enum LibraryAudioFormat: String, CaseIterable, Identifiable {
    case wav
    case m4a
    var id: String { rawValue }
    var title: String { self == .wav ? "WAV (lossless)" : "M4A (compact)" }
    static var preferred: LibraryAudioFormat {
        get { LibraryAudioFormat(rawValue: UserDefaults.standard.string(forKey: "libraryAudioFormat") ?? "") ?? .wav }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: "libraryAudioFormat") }
    }
}

/// Post-processing for generated speech: silence trimming, loudness
/// normalisation, and M4A/AAC export.
enum AudioProcessing {
    /// Trims leading/trailing silence and peak-normalises to -1 dBFS.
    /// Handles 16-bit PCM WAV (Pocket TTS output); other formats pass through.
    static func processedWAV(_ wavData: Data) -> Data {
        guard let parsed = parsePCM16(wavData) else { return wavData }
        var samples = parsed.samples
        let threshold: Int16 = 328 // ~ -40 dBFS
        var lo = 0, hi = samples.count
        while lo < hi, abs(Int(samples[lo])) <= Int(threshold) { lo += 1 }
        while hi > lo, abs(Int(samples[hi - 1])) <= Int(threshold) { hi -= 1 }
        samples = Array(samples[lo..<hi])
        guard !samples.isEmpty else { return wavData }
        // Keep 80 ms of head/tail room so words are not clipped.
        let pad = min(parsed.sampleRate * 80 / 1000, 4096)
        samples = Array(repeating: 0, count: pad) + samples + Array(repeating: 0, count: pad)
        var peak = 0
        for s in samples {
            let amplitude = abs(Int(s))
            if amplitude > peak { peak = amplitude }
        }
        if peak > 0 {
            let target = 29204.0 // -1 dBFS
            let gain = min(target / Double(peak), 4.0)
            if gain > 1.01 || gain < 0.99 {
                for i in samples.indices {
                    samples[i] = Int16(max(-32768, min(32767, (Double(samples[i]) * gain).rounded())))
                }
            }
        }
        return makeWAV(samples: samples, sampleRate: parsed.sampleRate, channels: parsed.channels)
    }

    /// Exports any AVFoundation-readable audio file as M4A/AAC.
    static func exportM4A(from source: URL, to destination: URL) async throws {
        try? FileManager.default.removeItem(at: destination)
        let asset = AVURLAsset(url: source)
        guard let session = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetAppleM4A) else {
            throw NSError(domain: "PocketVoice", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "M4A export is not available for this file."])
        }
        do {
            try await session.export(to: destination, as: .m4a)
        } catch {
            try? FileManager.default.removeItem(at: destination)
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
        guard format == 1, bits == 16, channels == 1, sampleRate > 0, let pcm else { return nil }
        var samples: [Int16] = []
        samples.reserveCapacity(pcm.count / 2)
        var i = 0
        while i + 1 < pcm.count {
            samples.append(Int16(bitPattern: UInt16(pcm[i]) | UInt16(pcm[i + 1]) << 8))
            i += 2
        }
        return Parsed(samples: samples, sampleRate: sampleRate, channels: channels)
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
