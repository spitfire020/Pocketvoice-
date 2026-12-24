import XCTest
@testable import PocketVoice

final class AudioProcessingTests: XCTestCase {
    private func makePCM16WAV(samples: [Int16], sampleRate: Int = 24_000) -> Data {
        let channels: UInt16 = 1
        let bitsPerSample: UInt16 = 16
        let byteRate = UInt32(sampleRate * Int(channels) * 2)
        let blockAlign = UInt16(channels * 2)
        let dataSize = UInt32(samples.count * 2)
        let riffSize = UInt32(36 + samples.count * 2)

        var data = Data(capacity: 44 + samples.count * 2)
        func appendU16(_ v: UInt16) {
            data.append(UInt8(v & 0xFF))
            data.append(UInt8((v >> 8) & 0xFF))
        }
        func appendU32(_ v: UInt32) {
            for shift in [0, 8, 16, 24] {
                data.append(UInt8((v >> shift) & 0xFF))
            }
        }
        data.append(Data("RIFF".utf8)); appendU32(riffSize)
        data.append(Data("WAVEfmt ".utf8)); appendU32(16); appendU16(1); appendU16(channels)
        appendU32(UInt32(sampleRate)); appendU32(byteRate)
        appendU16(blockAlign); appendU16(bitsPerSample)
        data.append(Data("data".utf8)); appendU32(dataSize)
        for s in samples {
            appendU16(UInt16(bitPattern: s))
        }
        return data
    }

    private func peakAmplitude(of wav: Data) -> Float {
        guard wav.count > 44 else { return 0 }
        var peak: Int = 0
        var i = 44
        while i + 1 < wav.count {
            let sample = Int16(bitPattern: UInt16(wav[i]) | (UInt16(wav[i + 1]) << 8))
            peak = max(peak, abs(Int(sample)))
            i += 2
        }
        return Float(peak) / 32_767.0
    }

    func testProcessedWAVTrimsSilenceAndNormalizesPeak() {
        let rate = 24_000
        let silence = [Int16](repeating: 0, count: rate / 2) // 0.5s each end
        let tone = (0..<(rate / 2)).map { idx -> Int16 in
            let s = sin(2.0 * Double.pi * 440.0 * Double(idx) / Double(rate))
            return Int16(s * 10_000.0)
        }
        let raw = makePCM16WAV(samples: silence + tone + silence, sampleRate: rate)
        let processed = AudioProcessing.processedWAV(raw, polish: .off)

        let rawDuration = WAVStitcher.duration(of: raw) ?? 0
        let processedDuration = WAVStitcher.duration(of: processed) ?? 0
        XCTAssertEqual(rawDuration, 1.5, accuracy: 0.01)
        // Trimmed 0.5s tone + 80 ms head + 80 ms tail ≈ 0.66s
        XCTAssertEqual(processedDuration, 0.66, accuracy: 0.03)
        XCTAssertEqual(peakAmplitude(of: processed), 0.891, accuracy: 0.02)
    }

    func testProcessedWAVPassesThroughInvalidAndSilentData() {
        let garbage = Data("not-a-wav".utf8)
        XCTAssertEqual(AudioProcessing.processedWAV(garbage, polish: .natural), garbage)

        let silent = makePCM16WAV(samples: [Int16](repeating: 0, count: 4_800))
        XCTAssertEqual(AudioProcessing.processedWAV(silent, polish: .warm), silent)
    }

    func testWAVStitcherDurationAndConcatenation() throws {
        let a = makePCM16WAV(samples: [Int16](repeating: 500, count: 12_000), sampleRate: 24_000)
        let b = makePCM16WAV(samples: [Int16](repeating: 500, count: 24_000), sampleRate: 24_000)
        let stitched = try XCTUnwrap(WAVStitcher.stitch([a, b]))
        XCTAssertEqual(WAVStitcher.duration(of: stitched) ?? 0, 1.5, accuracy: 0.001)

        let tempURL = FileManager.default.temporaryDirectory.appendingPathComponent("test-\(UUID().uuidString).wav")
        try stitched.write(to: tempURL)
        defer { try? FileManager.default.removeItem(at: tempURL) }
        XCTAssertEqual(WAVStitcher.duration(ofFileAt: tempURL) ?? 0, 1.5, accuracy: 0.001)

        let mismatched = makePCM16WAV(samples: [Int16](repeating: 500, count: 8_000), sampleRate: 16_000)
        XCTAssertNil(WAVStitcher.stitch([a, mismatched]))
    }

    func testTextChunkerRespectsMaxLengthAndAbbreviations() {
        let word = "pocketvoice"
        let longSentence = Array(repeating: word, count: 60).joined(separator: " ") + "."
        let chunks = TextChunker.chunks(from: "Dr. Smith paused. \(longSentence)")
        XCTAssertGreaterThanOrEqual(chunks.count, 2)
        for chunk in chunks {
            XCTAssertLessThanOrEqual(chunk.count, TextChunker.maxChunkCharacters)
        }
        XCTAssertTrue(chunks.first?.contains("Dr. Smith paused.") ?? false)
    }
}
