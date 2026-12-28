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
    /// Trims leading/trailing silence, applies optional voice polish DSP, and
    /// peak-normalises to -1 dBFS. Handles 16-bit PCM WAV; others pass through.
    static func processedWAV(_ wavData: Data, polish: VoicePolishPreset = VoicePolishPreset.preferred) -> Data {
        guard let parsed = parsePCM16(wavData) else { return wavData }
        let rawSamples = parsed.samples
        let threshold: Int16 = 328 // ~ -40 dBFS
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
        try? FileManager.default.removeItem(at: destination)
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
