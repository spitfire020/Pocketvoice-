import Foundation

/// Splits long text into sentence-based chunks and stitches the resulting
/// WAV files into one. Pocket TTS itself chunks at ~50 tokens internally,
/// but synthesising a whole article in one call gives no progress feedback
/// and risks very long single generations, so the app chunks at the
/// sentence level and reports progress per chunk.
enum TextChunker {
    static let maxChunkCharacters = 350

    static func chunks(from text: String) -> [String] {
        let paragraphs = text
            .components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }

        var sentences: [String] = []
        for paragraph in paragraphs {
            sentences.append(contentsOf: splitSentences(paragraph))
        }

        var result: [String] = []
        var current = ""
        for sentence in sentences {
            if current.isEmpty {
                current = sentence
            } else if current.count + 1 + sentence.count <= maxChunkCharacters {
                current += " " + sentence
            } else {
                result.append(current)
                current = sentence
            }
            // A single over-long sentence is hard-split on word boundaries.
            while current.count > maxChunkCharacters {
                let cut = current.index(current.startIndex, offsetBy: maxChunkCharacters)
                let head = String(current[..<cut])
                if let lastSpace = head.lastIndex(of: " ") {
                    result.append(String(head[..<lastSpace]))
                    current = String(current[current.index(after: lastSpace)...])
                } else {
                    result.append(head)
                    current = String(current[cut...])
                }
            }
        }
        if !current.isEmpty {
            result.append(current)
        }
        return result
    }

    private static func splitSentences(_ paragraph: String) -> [String] {
        var sentences: [String] = []
        var current = ""
        var previous: Character = " "
        for character in paragraph {
            current.append(character)
            if (character == "." || character == "!" || character == "?")
                && previous != "." {
                sentences.append(current.trimmingCharacters(in: .whitespaces))
                current = ""
            }
            previous = character
        }
        let tail = current.trimmingCharacters(in: .whitespaces)
        if !tail.isEmpty {
            sentences.append(tail)
        }
        return sentences.filter { !$0.isEmpty }
    }
}

/// Concatenates WAV files that share the same format (Pocket TTS output:
/// 24 kHz mono). Parses the RIFF/fmt/data chunks rather than assuming a
/// fixed 44-byte header. Returns nil if the inputs can't be stitched, in
/// which case the caller falls back to a single synthesis call.
enum WAVStitcher {
    private struct WAVInfo {
        var audioFormat: UInt16
        var channels: UInt16
        var sampleRate: UInt32
        var bitsPerSample: UInt16
        var pcm: Data
    }

    static func stitch(_ wavFiles: [Data]) -> Data? {
        guard wavFiles.count > 1 else { return wavFiles.first }
        var infos: [WAVInfo] = []
        for data in wavFiles {
            guard let info = parse(data) else { return nil }
            infos.append(info)
        }
        guard let first = infos.first,
              infos.allSatisfy({
                  $0.audioFormat == first.audioFormat
                      && $0.channels == first.channels
                      && $0.sampleRate == first.sampleRate
                      && $0.bitsPerSample == first.bitsPerSample
              }) else {
            return nil
        }

        var pcm = Data()
        for info in infos {
            pcm.append(info.pcm)
        }
        return makeWAV(pcm: pcm, format: first)
    }

    private static func parse(_ data: Data) -> WAVInfo? {
        guard data.count > 44,
              data.prefix(4) == Data("RIFF".utf8),
              data[8..<12] == Data("WAVE".utf8) else {
            return nil
        }

        var format: UInt16 = 1
        var channels: UInt16 = 1
        var sampleRate: UInt32 = 24_000
        var bitsPerSample: UInt16 = 16
        var pcm: Data?

        var offset = 12
        while offset + 8 <= data.count {
            let chunkID = String(decoding: data[offset..<offset + 4], as: UTF8.self)
            let chunkSize = Int(readUInt32(data, at: offset + 4))
            let chunkStart = offset + 8
            guard chunkStart + chunkSize <= data.count else { break }

            if chunkID == "fmt " && chunkSize >= 16 {
                format = readUInt16(data, at: chunkStart)
                channels = readUInt16(data, at: chunkStart + 2)
                sampleRate = readUInt32(data, at: chunkStart + 4)
                bitsPerSample = readUInt16(data, at: chunkStart + 14)
            } else if chunkID == "data" {
                pcm = data.subdata(in: chunkStart..<chunkStart + chunkSize)
            }
            // Chunks are word-aligned.
            offset = chunkStart + chunkSize + (chunkSize % 2)
        }

        guard let pcm else { return nil }
        return WAVInfo(
            audioFormat: format,
            channels: channels,
            sampleRate: sampleRate,
            bitsPerSample: bitsPerSample,
            pcm: pcm
        )
    }

    private static func makeWAV(pcm: Data, format: WAVInfo) -> Data {
        var data = Data()
        let byteRate = format.sampleRate * UInt32(format.channels) * UInt32(format.bitsPerSample) / 8
        let blockAlign = format.channels * format.bitsPerSample / 8

        data.append(Data("RIFF".utf8))
        data.appendUInt32(UInt32(36 + pcm.count))
        data.append(Data("WAVE".utf8))
        data.append(Data("fmt ".utf8))
        data.appendUInt32(16)
        data.appendUInt16(format.audioFormat)
        data.appendUInt16(format.channels)
        data.appendUInt32(format.sampleRate)
        data.appendUInt32(byteRate)
        data.appendUInt16(blockAlign)
        data.appendUInt16(format.bitsPerSample)
        data.append(Data("data".utf8))
        data.appendUInt32(UInt32(pcm.count))
        data.append(pcm)
        return data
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

private extension Data {
    mutating func appendUInt16(_ value: UInt16) {
        append(UInt8(value & 0xFF))
        append(UInt8((value >> 8) & 0xFF))
    }

    mutating func appendUInt32(_ value: UInt32) {
        append(UInt8(value & 0xFF))
        append(UInt8((value >> 8) & 0xFF))
        append(UInt8((value >> 16) & 0xFF))
        append(UInt8((value >> 24) & 0xFF))
    }
}
