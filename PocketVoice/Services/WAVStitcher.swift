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
                let head = current[..<cut]
                if let lastSpace = head.lastIndex(of: " "), lastSpace > head.startIndex {
                    let piece = String(head[..<lastSpace]).trimmingCharacters(in: .whitespaces)
                    if !piece.isEmpty { result.append(piece) }
                    current = String(current[current.index(after: lastSpace)...]).trimmingCharacters(in: .whitespaces)
                } else {
                    result.append(String(head))
                    current = String(current[cut...]).trimmingCharacters(in: .whitespaces)
                }
            }
        }
        if !current.isEmpty {
            result.append(current)
        }
        return result
    }

    private static let abbreviations: Set<String> = [
        "mr", "mrs", "ms", "dr", "prof", "sr", "jr", "st", "vs", "etc", "e.g", "i.e",
    ]

    private static func splitSentences(_ paragraph: String) -> [String] {
        var sentences: [String] = []
        var current = ""
        let chars = Array(paragraph)
        var i = 0
        while i < chars.count {
            let ch = chars[i]
            current.append(ch)
            if ch == "." || ch == "!" || ch == "?" {
                // Keep consecutive punctuation together (e.g. "?!", "...").
                while i + 1 < chars.count, (chars[i + 1] == "." || chars[i + 1] == "!" || chars[i + 1] == "?") {
                    i += 1
                    current.append(chars[i])
                }
                // Keep closing quotes/brackets attached to the sentence.
                while i + 1 < chars.count, "\"'”’)]".contains(chars[i + 1]) {
                    i += 1
                    current.append(chars[i])
                }
                let nextChar: Character? = (i + 1 < chars.count) ? chars[i + 1] : nil
                let isEndOrWhitespace = nextChar?.isWhitespace ?? true
                let trailingWord = current
                    .dropLast(current.reversed().prefix(while: { ".!?\"'”’)]".contains($0) }).count)
                    .split(whereSeparator: { $0.isWhitespace })
                    .last
                    .map { $0.lowercased() } ?? ""
                let isAbbreviation = ch == "." && abbreviations.contains(trailingWord)

                if isEndOrWhitespace && !isAbbreviation {
                    let trimmed = current.trimmingCharacters(in: .whitespaces)
                    if !trimmed.isEmpty {
                        sentences.append(trimmed)
                    }
                    current = ""
                }
            }
            i += 1
        }
        let tail = current.trimmingCharacters(in: .whitespaces)
        if !tail.isEmpty {
            sentences.append(tail)
        }
        return sentences
    }
}

/// Concatenates WAV files that share the same format (Pocket TTS output:
/// 24 kHz mono) and exposes header-based duration inspection. Parses the
/// RIFF/fmt/data chunks rather than assuming a fixed 44-byte header.
enum WAVStitcher {
    private struct WAVInfo {
        var audioFormat: UInt16
        var channels: UInt16
        var sampleRate: UInt32
        var bitsPerSample: UInt16
        var pcm: Data
    }

    /// Duration from the WAV header + file size only (no full-file RAM load).
    static func duration(ofFileAt url: URL) -> TimeInterval? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        let fileSize = Int64((try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
        guard fileSize >= 44,
              let riffHeader = try? handle.read(upToCount: 12),
              riffHeader.count == 12,
              String(data: riffHeader.subdata(in: 0..<4), encoding: .ascii) == "RIFF",
              String(data: riffHeader.subdata(in: 8..<12), encoding: .ascii) == "WAVE" else {
            return nil
        }
        var offset: UInt64 = 12
        var audioFormat: UInt16 = 0
        var channels: UInt16 = 0
        var sampleRate: UInt32 = 0
        var bitsPerSample: UInt16 = 0
        var sawFmt = false
        var dataOffset: UInt64?
        var dataChunkSize: UInt32 = 0
        var chunksScanned = 0
        while offset + 8 <= UInt64(fileSize), chunksScanned < 256 {
            chunksScanned += 1
            guard (try? handle.seek(toOffset: offset)) != nil,
                  let chunkHeader = try? handle.read(upToCount: 8),
                  chunkHeader.count == 8 else { break }
            let chunkID = String(data: chunkHeader.subdata(in: 0..<4), encoding: .ascii)
            let chunkSize = readUInt32(chunkHeader, at: 4)
            let chunkStart = offset + 8
            if chunkID == "fmt ", chunkSize >= 16, chunkStart + 16 <= UInt64(fileSize) {
                guard let fmtData = try? handle.read(upToCount: 16), fmtData.count == 16 else { break }
                audioFormat = readUInt16(fmtData, at: 0)
                channels = readUInt16(fmtData, at: 2)
                sampleRate = readUInt32(fmtData, at: 4)
                bitsPerSample = readUInt16(fmtData, at: 14)
                sawFmt = true
            } else if chunkID == "data" {
                dataOffset = chunkStart
                dataChunkSize = chunkSize
            }
            if sawFmt && dataOffset != nil { break }
            let padded = UInt64(chunkSize) + UInt64(chunkSize % 2)
            let nextOffset = chunkStart + padded
            guard nextOffset > offset, nextOffset <= UInt64(fileSize) else { break }
            offset = nextOffset
        }
        guard sawFmt, (audioFormat == 1 || audioFormat == 3),
              (1...8).contains(channels), (8_000...192_000).contains(sampleRate),
              bitsPerSample == 16 || bitsPerSample == 32, let dataOffset else { return nil }
        let bytesPerSample = Int(channels) * Int(bitsPerSample) / 8
        let byteRate = Double(sampleRate) * Double(bytesPerSample)
        guard byteRate > 0 else { return nil }
        let availableBytes = max(0, fileSize - Int64(dataOffset))
        guard availableBytes > 0 else { return 0 }
        let pcmBytes: Int64 = dataChunkSize > 0 ? min(Int64(dataChunkSize), availableBytes) : availableBytes
        return Double(pcmBytes) / byteRate
    }

    static func duration(of wavData: Data) -> TimeInterval? {
        guard let info = parse(wavData), info.audioFormat == 1 || info.audioFormat == 3 else { return nil }
        let bytesPerSample = Int(info.channels) * Int(info.bitsPerSample) / 8
        let byteRate = Double(info.sampleRate) * Double(bytesPerSample)
        guard byteRate > 0 else { return nil }
        return Double(info.pcm.count) / byteRate
    }

    static func stitch(_ wavFiles: [Data]) -> Data? {
        // Bounded total: stitching must not allocate unbounded RAM.
        guard wavFiles.reduce(0, { $0 + $1.count }) <= 200_000_000 else { return nil }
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

    private static func parse(_ raw: Data) -> WAVInfo? {
        // Rebase onto a zero-based Data slice so integer offsets never trap.
        let data = raw.startIndex == 0 ? raw : Data(raw)
        guard data.count >= 44,
              data[0..<4] == Data("RIFF".utf8),
              data[8..<12] == Data("WAVE".utf8) else {
            return nil
        }

        var sawFmt = false
        var format: UInt16 = 0
        var channels: UInt16 = 0
        var sampleRate: UInt32 = 0
        var bitsPerSample: UInt16 = 0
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
                sawFmt = true
            } else if chunkID == "data" {
                pcm = data.subdata(in: chunkStart..<chunkStart + chunkSize)
            }
            // Chunks are word-aligned.
            let nextOffset = chunkStart + chunkSize + (chunkSize % 2)
            guard nextOffset > offset else { break }
            offset = nextOffset
        }

        guard sawFmt, (1...8).contains(channels),
              (8_000...192_000).contains(sampleRate),
              bitsPerSample == 16 || bitsPerSample == 32, let pcm else { return nil }
        return WAVInfo(
            audioFormat: format,
            channels: channels,
            sampleRate: sampleRate,
            bitsPerSample: bitsPerSample,
            pcm: pcm
        )
    }

    private static func makeWAV(pcm: Data, format: WAVInfo) -> Data? {
        guard let riffSize = UInt32(exactly: 36 + pcm.count),
              let dataSize = UInt32(exactly: pcm.count),
              let byteRate = UInt32(exactly: UInt64(format.sampleRate) * UInt64(format.channels) * UInt64(format.bitsPerSample) / 8),
              let blockAlign = UInt16(exactly: UInt32(format.channels) * UInt32(format.bitsPerSample) / 8) else {
            return nil
        }
        var data = Data(capacity: 44 + pcm.count)

        data.append(Data("RIFF".utf8))
        data.appendUInt32(riffSize)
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
        data.appendUInt32(dataSize)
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
