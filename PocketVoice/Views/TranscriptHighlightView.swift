import SwiftUI

/// One highlighted sentence with weighted normalized start/end bounds (`0...1`).
struct SentenceSpan: Identifiable, Equatable {
    let id: Int
    let text: String
    let start: Double
    let end: Double
}

/// Shared sentence splitting and weighted timing estimate used by both
/// `AudioPlayer` (prev/next sentence seeks) and `TranscriptHighlightView`.
enum SentenceTiming {
    private static let abbreviations: Set<String> = [
        "mr", "mrs", "ms", "dr", "prof", "sr", "jr", "st", "vs", "etc", "e.g", "i.e",
    ]
    private static let pauseTagRegex = try? NSRegularExpression(
        pattern: #"\[pause(?:\s+(\d+(?:\.\d+)?)\s*(ms|s)?)?\]"#,
        options: [.caseInsensitive]
    )

    static func spans(for rawText: String) -> [SentenceSpan] {
        let normalized = rawText
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let trimmedWhole = normalized.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedWhole.isEmpty else { return [] }

        var pieces: [(text: String, endsParagraph: Bool)] = []
        let paragraphs = normalized.components(separatedBy: "\n")
        for paragraph in paragraphs {
            let line = paragraph.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { continue }
            let split = splitSentences(line)
            for (index, sentence) in split.enumerated() {
                pieces.append((sentence, index == split.count - 1))
            }
        }
        guard !pieces.isEmpty else {
            return [SentenceSpan(id: 0, text: trimmedWhole, start: 0, end: 1)]
        }

        let weights: [Double] = pieces.enumerated().map { idx, piece in
            var weight = Double(max(1, piece.text.count))
            for ch in piece.text {
                if ",;:—–".contains(ch) { weight += 5 }
            }
            if let last = piece.text.last, ".!?".contains(last) {
                weight += 10
            }
            if piece.endsParagraph && idx < pieces.count - 1 {
                weight += 18
            }
            if let pauseTagRegex {
                let nsRange = NSRange(piece.text.startIndex..., in: piece.text)
                for match in pauseTagRegex.matches(in: piece.text, range: nsRange) {
                    let number = Range(match.range(at: 1), in: piece.text).flatMap { Double(piece.text[$0]) } ?? 1
                    let unit = Range(match.range(at: 2), in: piece.text).map { piece.text[$0].lowercased() } ?? "s"
                    let seconds = min(max(unit == "ms" ? number / 1000 : number, 0.1), 10)
                    weight += seconds * 14.0
                }
            }
            return max(1, weight)
        }

        let total = max(1, weights.reduce(0, +))
        var result: [SentenceSpan] = []
        result.reserveCapacity(pieces.count)
        var cursor = 0.0
        for (index, piece) in pieces.enumerated() {
            let start = cursor / total
            cursor += weights[index]
            let end = index == pieces.count - 1 ? 1.0 : cursor / total
            result.append(SentenceSpan(id: index, text: piece.text, start: start, end: end))
        }
        return result
    }

    static func startTimes(text: String?, duration: TimeInterval) -> [TimeInterval] {
        guard let text, duration.isFinite, duration > 0 else { return [] }
        let items = spans(for: text)
        guard !items.isEmpty else { return [] }
        return items.map { duration * $0.start }
    }

    private static func splitSentences(_ paragraph: String) -> [String] {
        var sentences: [String] = []
        var current = ""
        let chars = Array(paragraph)
        var i = 0
        while i < chars.count {
            let ch = chars[i]
            current.append(ch)
            if ch == "." || ch == "!" || ch == "?" {
                while i + 1 < chars.count, ".!?".contains(chars[i + 1]) {
                    i += 1
                    current.append(chars[i])
                }
                while i + 1 < chars.count, "\"'”’)]".contains(chars[i + 1]) {
                    i += 1
                    current.append(chars[i])
                }
                let nextChar: Character? = (i + 1 < chars.count) ? chars[i + 1] : nil
                let isEndOrWhitespace = nextChar == nil || nextChar!.isWhitespace
                let trailingWord = current
                    .dropLast(current.reversed().prefix(while: { ".!?\"'”’)]".contains($0) }).count)
                    .split(whereSeparator: { $0.isWhitespace })
                    .last
                    .map { $0.lowercased() } ?? ""
                let isAbbreviation = ch == "." && abbreviations.contains(trailingWord)
                let isSingleInitial = ch == "." && trailingWord.count == 1 && trailingWord.first?.isLetter == true

                if isEndOrWhitespace && !isAbbreviation && !isSingleInitial {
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

/// Lazy, cached sentence-highlighting transcript with optional auto-follow
/// scrolling and tap-to-seek. Safe for 60,000-character articles because
/// sentences are parsed only when `text` changes, not on every playback tick.
struct TranscriptHighlightView: View {
    let text: String
    /// Playback progress `0...1`; nil when inactive or before playback starts.
    let progress: Double?
    /// Compact mode renders a small sliding window around the active sentence.
    var compact = false
    /// Optional fixed scroll height for embedded full-transcript panes.
    var maxHeight: CGFloat? = nil
    /// Hint shown below the transcript; pass nil to hide.
    var hintText: String? = "Tap a sentence to play from there."
    /// Nil during read-only live streaming.
    var onTapSentence: ((Double) -> Void)? = nil

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var cachedSpans: [SentenceSpan] = []
    @State private var isExpanded = false
    @State private var autoFollow = true

    private var activeID: Int? {
        guard let progress, progress.isFinite, !cachedSpans.isEmpty else { return nil }
        let clamped = min(1, max(0, progress))
        var low = 0
        var high = cachedSpans.count - 1
        while low <= high {
            let mid = (low + high) / 2
            let span = cachedSpans[mid]
            let isLast = mid == cachedSpans.count - 1
            if clamped < span.start {
                high = mid - 1
            } else if clamped < span.end || (isLast && clamped <= 1) {
                return span.id
            } else {
                low = mid + 1
            }
        }
        return cachedSpans.last?.id
    }

    private var visibleSpans: [SentenceSpan] {
        guard compact, !isExpanded, cachedSpans.count > 6 else {
            return cachedSpans
        }
        let center = activeID ?? 0
        let start = max(0, min(center - 2, cachedSpans.count - 5))
        let end = min(cachedSpans.count, start + 5)
        return Array(cachedSpans[start..<end])
    }

    var body: some View {
        let accent = Theme.adaptiveAccent(for: colorScheme)
        VStack(alignment: .leading, spacing: 8) {
            if !compact || isExpanded {
                HStack {
                    Text("\(cachedSpans.count) sentences")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    if activeID != nil {
                        Button {
                            autoFollow.toggle()
                        } label: {
                            Label(autoFollow ? "Following" : "Follow", systemImage: autoFollow ? "location.fill" : "location")
                                .font(.caption.weight(.semibold))
                                .padding(.horizontal, 10)
                                .padding(.vertical, 4)
                                .background(
                                    autoFollow ? accent.opacity(colorScheme == .dark ? 0.20 : 0.14) : Color(.tertiarySystemFill),
                                    in: Capsule()
                                )
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(autoFollow ? accent : .secondary)
                    }
                    if compact && cachedSpans.count > 6 {
                        Button("Collapse") {
                            withAnimation(.easeInOut(duration: 0.2)) { isExpanded = false }
                        }
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(accent)
                    }
                }
            }

            if let maxHeight, (!compact || isExpanded) {
                ScrollViewReader { proxy in
                    ScrollView {
                        sentenceList(spans: visibleSpans, currentID: activeID, accent: accent)
                    }
                    .frame(maxHeight: maxHeight)
                    .onChange(of: activeID) { _, newID in
                        guard autoFollow, let newID else { return }
                        withAnimation(.easeInOut(duration: 0.25)) {
                            proxy.scrollTo(newID, anchor: .center)
                        }
                    }
                    .onAppear {
                        if autoFollow, let current = activeID {
                            proxy.scrollTo(current, anchor: .center)
                        }
                    }
                }
            } else {
                sentenceList(spans: visibleSpans, currentID: activeID, accent: accent)
            }

            HStack {
                if let hintText {
                    Text(hintText)
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
                Spacer()
                if compact && !isExpanded && cachedSpans.count > 6 {
                    Button("Show all \(cachedSpans.count) sentences") {
                        withAnimation(.easeInOut(duration: 0.2)) { isExpanded = true }
                    }
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(accent)
                }
            }
        }
        .onAppear { cachedSpans = SentenceTiming.spans(for: text) }
        .onChange(of: text) { _, newText in
            cachedSpans = SentenceTiming.spans(for: newText)
            isExpanded = false
            autoFollow = true
        }
    }

    @ViewBuilder
    private func sentenceList(spans: [SentenceSpan], currentID: Int?, accent: Color) -> some View {
        LazyVStack(alignment: .leading, spacing: 6) {
            ForEach(spans) { span in
                let isCurrent = span.id == currentID
                if let onTapSentence {
                    Button {
                        autoFollow = true
                        onTapSentence(span.start)
                    } label: {
                        sentenceRow(span, isCurrent: isCurrent, accent: accent)
                    }
                    .buttonStyle(.plain)
                    .id(span.id)
                    .accessibilityLabel("Play from: \(span.text)")
                    .accessibilityAddTraits(isCurrent ? [.isSelected] : [])
                } else {
                    sentenceRow(span, isCurrent: isCurrent, accent: accent)
                        .id(span.id)
                        .accessibilityAddTraits(isCurrent ? [.isSelected] : [])
                }
            }
        }
    }

    private func sentenceRow(_ span: SentenceSpan, isCurrent: Bool, accent: Color) -> some View {
        Text(span.text)
            .font(.subheadline)
            .foregroundStyle(isCurrent ? accent : Color.secondary)
            .fontWeight(isCurrent ? .semibold : .regular)
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(
                isCurrent ? accent.opacity(colorScheme == .dark ? 0.20 : 0.13) : Color.clear,
                in: RoundedRectangle(cornerRadius: 9, style: .continuous)
            )
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: isCurrent)
    }
}
