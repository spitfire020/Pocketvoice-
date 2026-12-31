import SwiftUI

/// One highlighted sentence with weighted normalized start/end bounds (`0...1`).
struct SentenceSpan: Identifiable, Equatable {
    let id: Int
    let text: String
    let start: Double
    let end: Double
    /// Original paragraph (line) this sentence belongs to, so the reader
    /// can flow sentences inside their paragraph instead of chunk blocks.
    var paragraphIndex: Int = 0
    var blockKind: BlockKind = .paragraph
}

/// Original block structure, preserved from extraction to the reader.
enum BlockKind: Equatable {
    case paragraph, heading, listItem, quote, code
}

/// Persisted reading scale for the full transcript reader.
enum TranscriptFontScale: Int, CaseIterable, Identifiable {
    case compact = 0
    case regular = 1
    case large = 2
    case extraLarge = 3

    var id: Int { rawValue }

    var multiplier: CGFloat {
        switch self {
        case .compact: return 0.90
        case .regular: return 1.04
        case .large: return 1.20
        case .extraLarge: return 1.38
        }
    }

    var label: String {
        switch self {
        case .compact: return "Compact"
        case .regular: return "Regular"
        case .large: return "Large"
        case .extraLarge: return "Extra large"
        }
    }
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

    /// Pre-tokenized word ranges and timing weights for a single active sentence.
    struct CachedWordTiming: Equatable {
        let sentenceID: Int
        let ranges: [Range<String.Index>]
        let endFractions: [Double]
        let isMarkup: [Bool]
    }

    static func spans(for rawText: String, paragraphTimings: [ParagraphTiming]? = nil) -> [SentenceSpan] {
        let normalized = rawText
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let trimmedWhole = normalized.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedWhole.isEmpty else { return [] }

        // Anchor each paragraph's sentences directly to measured PocketTtsSession bounds when available.
        if let timings = paragraphTimings, !timings.isEmpty {
            let blocks = normalized
                .components(separatedBy: "\n")
                .split(whereSeparator: { $0.trimmingCharacters(in: .whitespaces).isEmpty })
                .map { $0.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            let timingByIndex = Dictionary(
                timings.map { ($0.paragraphIndex, $0) },
                uniquingKeysWith: { _, latest in latest }
            )
            if blocks.count > 1 && blocks.indices.allSatisfy({ timingByIndex[$0] != nil }) {
                var anchored: [SentenceSpan] = []
                var nextID = 0
                for (blockIndex, block) in blocks.enumerated() {
                    guard let bound = timingByIndex[blockIndex] else { continue }
                    let blockStart = min(1, max(0, bound.startFraction))
                    let blockEnd = max(blockStart + 0.0001, min(1, bound.endFraction))
                    let blockDuration = blockEnd - blockStart
                    let subSpans = spans(for: block, paragraphTimings: nil)
                    for sub in subSpans {
                        anchored.append(SentenceSpan(
                            id: nextID,
                            text: sub.text,
                            start: blockStart + sub.start * blockDuration,
                            end: blockStart + sub.end * blockDuration,
                            paragraphIndex: blockIndex, blockKind: sub.blockKind
                        ))
                        nextID += 1
                    }
                }
                if !anchored.isEmpty {
                    return anchored
                }
            }
        }

        var pieces: [(text: String, endsParagraph: Bool, paragraphIndex: Int, kind: BlockKind)] = []
        let paragraphs = normalized.components(separatedBy: "\n")
        var paragraphIndex = 0
        var inCodeFence = false
        for paragraph in paragraphs {
            var line = paragraph.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { continue }
            // Preserve original structure: markdown-style markers from
            // extraction become block kinds, never spoken/displayed raw.
            var kind: BlockKind = inCodeFence ? .code : .paragraph
            let lowered = line.lowercased()
            if line.hasPrefix("```") || lowered.hasPrefix("<pre") || lowered.hasPrefix("</pre") {
                let closing = (line.hasPrefix("```") && inCodeFence) || lowered.hasPrefix("</pre")
                inCodeFence = !closing && (line.hasPrefix("```") || lowered.hasPrefix("<pre"))
                line = line
                    .replacingOccurrences(of: "```", with: "")
                    .replacingOccurrences(of: "<pre>", with: "", options: .caseInsensitive)
                    .replacingOccurrences(of: "</pre>", with: "", options: .caseInsensitive)
                    .trimmingCharacters(in: .whitespaces)
                kind = .code
            } else if !inCodeFence, line.hasPrefix("#") {
                let stripped = line.drop(while: { $0 == "#" })
                if stripped.first?.isWhitespace == true {
                    kind = .heading
                    line = stripped.trimmingCharacters(in: .whitespaces)
                }
            } else if !inCodeFence, line.hasPrefix("• ") || line.hasPrefix("- ") || line.hasPrefix("* ") {
                kind = .listItem
                line = String(line.dropFirst(2)).trimmingCharacters(in: .whitespaces)
            } else if !inCodeFence, line.hasPrefix("> ") {
                kind = .quote
                line = String(line.dropFirst(2)).trimmingCharacters(in: .whitespaces)
            }
            guard !line.isEmpty else { continue }
            let split = splitSentences(line)
            for (index, sentence) in split.enumerated() {
                pieces.append((sentence, index == split.count - 1, paragraphIndex, kind))
            }
            paragraphIndex += 1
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
            result.append(SentenceSpan(id: index, text: piece.text, start: start, end: end,
                                       paragraphIndex: piece.paragraphIndex, blockKind: piece.kind))
        }
        return result
    }

    static func startTimes(
        text: String?,
        duration: TimeInterval,
        paragraphTimings: [ParagraphTiming]? = nil
    ) -> [TimeInterval] {
        guard let text, duration.isFinite, duration > 0 else { return [] }
        let items = spans(for: text, paragraphTimings: paragraphTimings)
        guard !items.isEmpty else { return [] }
        return items.map { duration * $0.start }
    }

    /// Binary-searches the active sentence ID for normalized playback progress `0...1`.
    static func activeID(for progress: Double?, in spans: [SentenceSpan]) -> Int? {
        guard let progress, progress.isFinite, !spans.isEmpty else { return nil }
        let clamped = min(1, max(0, progress))
        var low = 0
        var high = spans.count - 1
        while low <= high {
            let mid = (low + high) / 2
            let span = spans[mid]
            let isLast = mid == spans.count - 1
            if clamped < span.start {
                high = mid - 1
            } else if clamped < span.end || (isLast && clamped <= 1) {
                return span.id
            } else {
                low = mid + 1
            }
        }
        return spans.last?.id
    }

    static func wordTiming(for span: SentenceSpan) -> CachedWordTiming {
        let words = wordRanges(in: span.text)
        guard !words.isEmpty else {
            return CachedWordTiming(sentenceID: span.id, ranges: [], endFractions: [], isMarkup: [])
        }
        var weights: [Double] = []
        weights.reserveCapacity(words.count)
        var markupFlags: [Bool] = []
        markupFlags.reserveCapacity(words.count)
        for range in words {
            let token = span.text[range]
            markupFlags.append(token.hasPrefix("[") && token.hasSuffix("]"))
            var weight = Double(max(1, token.count))
            for ch in token {
                if ",;:—–".contains(ch) { weight += 3.0 }
                else if ".!?".contains(ch) { weight += 5.5 }
            }
            weights.append(weight)
        }
        let total = max(1, weights.reduce(0, +))
        var cursor = 0.0
        var ends: [Double] = []
        ends.reserveCapacity(weights.count)
        for weight in weights {
            cursor += weight
            ends.append(cursor / total)
        }
        return CachedWordTiming(sentenceID: span.id, ranges: words, endFractions: ends, isMarkup: markupFlags)
    }

    /// Word-by-word karaoke `Text` for the active sentence: serif,
    /// constant weight (no reflow), rounded sentence + word highlight
    /// via `RoundedHighlightRenderer` (applied by the caller).

    /// Compatibility for tests/callers that need the attributed form.
    static func highlightedSentence(
        _ span: SentenceSpan,
        progress: Double,
        fontSize: CGFloat,
        accent: Color,
        colorScheme: ColorScheme,
        cachedTiming: CachedWordTiming? = nil
    ) -> AttributedString {
        var attributed = AttributedString(span.text)
        let full = attributed.startIndex..<attributed.endIndex
        attributed[full].font = .system(size: fontSize, design: .serif)
        attributed[full].foregroundColor = Theme.textPrimary
        return attributed
    }

    static func highlightedText(
        _ span: SentenceSpan,
        progress: Double,
        fontSize: CGFloat,
        weight: Font.Weight = .regular,
        cachedTiming: CachedWordTiming? = nil,
        linkURL: URL? = nil
    ) -> Text {
        let font = Font.system(size: fontSize, weight: weight, design: .serif)
        func segment(_ string: String, color: Color) -> Text {
            guard let linkURL else {
                return Text(string).font(font).foregroundColor(color)
            }
            var attributed = AttributedString(string)
            attributed.link = linkURL
            attributed.foregroundColor = color
            return Text(attributed).font(font).foregroundColor(color)
        }
        let duration = max(0.0001, span.end - span.start)
        let localProgress = progress.isFinite
            ? min(1, max(0, (progress - span.start) / duration)) : 0
        let timing = cachedTiming.flatMap { $0.sentenceID == span.id ? $0 : nil } ?? wordTiming(for: span)
        guard !timing.ranges.isEmpty else {
            return segment(span.text, color: Theme.textPrimary)
                .customAttribute(SentenceHighlightAttribute())
        }
        var activeWordIndex = timing.ranges.count - 1
        for (idx, endFraction) in timing.endFractions.enumerated() {
            if localProgress < endFraction || idx == timing.ranges.count - 1 {
                activeWordIndex = idx
                break
            }
        }
        var result = Text("")
        var cursor = span.text.startIndex
        for (idx, range) in timing.ranges.enumerated() {
            if cursor < range.lowerBound {
                result = result + segment(String(span.text[cursor..<range.lowerBound]), color: Theme.textPrimary)
                    .customAttribute(SentenceHighlightAttribute())
            }
            let word = String(span.text[range])
            let piece: Text
            if timing.isMarkup[idx] {
                piece = segment(word, color: Theme.textSecondary)
                    .customAttribute(SentenceHighlightAttribute())
            } else if idx < activeWordIndex {
                piece = segment(word, color: Theme.textPrimary)
                    .customAttribute(SentenceHighlightAttribute())
            } else if idx == activeWordIndex {
                piece = segment(word, color: Theme.textPrimary)
                    .customAttribute(SentenceHighlightAttribute())
                    .customAttribute(WordHighlightAttribute())
            } else {
                piece = segment(word, color: Theme.textPrimary.opacity(0.68))
                    .customAttribute(SentenceHighlightAttribute())
            }
            result = result + piece
            cursor = range.upperBound
        }
        if cursor < span.text.endIndex {
            result = result + segment(String(span.text[cursor...]), color: Theme.textPrimary)
                .customAttribute(SentenceHighlightAttribute())
        }
        return result
    }

    private static func wordRanges(in text: String) -> [Range<String.Index>] {
        var ranges: [Range<String.Index>] = []
        var idx = text.startIndex
        while idx < text.endIndex {
            while idx < text.endIndex, text[idx].isWhitespace {
                idx = text.index(after: idx)
            }
            guard idx < text.endIndex else { break }
            let start = idx
            while idx < text.endIndex, !text[idx].isWhitespace {
                idx = text.index(after: idx)
            }
            ranges.append(start..<idx)
        }
        return ranges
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
                let isEndOrWhitespace = nextChar?.isWhitespace ?? true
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

/// Apple Music-style single-sentence live caption card for `PlayerView` Controls mode.
/// Shows word-by-word karaoke highlighting and opens full Transcript mode on tap.
struct LiveCaptionTicker: View {
    let text: String
    let progress: Double?
    var paragraphTimings: [ParagraphTiming]? = nil
    var onOpenTranscript: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ScaledMetric(relativeTo: .subheadline) private var captionBaseSize: CGFloat = 16
    @State private var cachedSpans: [SentenceSpan] = []
    @State private var cachedWordTiming: SentenceTiming.CachedWordTiming?
    @State private var tapCount = 0

    private var activeID: Int? {
        SentenceTiming.activeID(for: progress, in: cachedSpans)
    }

    private var displayedSpan: SentenceSpan? {
        guard !cachedSpans.isEmpty else { return nil }
        if let activeID, cachedSpans.indices.contains(activeID) {
            return cachedSpans[activeID]
        }
        return cachedSpans.first
    }

    var body: some View {
        let accent = Theme.adaptiveAccent(for: colorScheme)
        let shape = RoundedRectangle(cornerRadius: 18, style: .continuous)
        let isLive = activeID != nil && progress != nil

        Button {
            tapCount += 1
            onOpenTranscript()
        } label: {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    if let activeID, !cachedSpans.isEmpty {
                        StatusPill(
                            title: "Sentence \(activeID + 1) of \(cachedSpans.count)",
                            systemImage: "text.quote",
                            tint: accent
                        )
                    } else {
                        Text(cachedSpans.count > 1 ? "Preview · \(cachedSpans.count) sentences" : "Transcript")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(Theme.secondaryText(for: colorScheme))
                    }
                    Spacer()
                    HStack(spacing: 3) {
                        Text("Read all")
                        Image(systemName: "chevron.right")
                            .font(.system(size: 9, weight: .bold))
                    }
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(Theme.accentText)
                }

                if let span = displayedSpan {
                    HStack(alignment: .top, spacing: 10) {
                        Group {
                            if isLive, let progress {
                                SentenceTiming.highlightedText(
                                    span,
                                    progress: progress,
                                    fontSize: captionBaseSize,
                                    cachedTiming: cachedWordTiming)
                                .textRenderer(RoundedHighlightRenderer())
                            } else {
                                Text(span.text)
                                    .font(.system(size: captionBaseSize, design: .serif))
                                    .foregroundStyle(Theme.textPrimary)
                            }
                        }
                        .multilineTextAlignment(.leading)
                        .lineSpacing(3)
                        .lineLimit(3)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    .id(span.id)
                    .transition(reduceMotion ? .opacity : .asymmetric(
                        insertion: .opacity.combined(with: .move(edge: .bottom)),
                        removal: .opacity
                    ))
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Theme.palette.surface(for: .standard, scheme: colorScheme), in: shape)
            .overlay(
                shape.strokeBorder(
                    isLive
                        ? AnyShapeStyle(accent.opacity(colorScheme == .dark ? 0.34 : 0.22))
                        : AnyShapeStyle(Theme.hairlineBorder(for: .standard, scheme: colorScheme)),
                    lineWidth: isLive ? 0.9 : 0.75
                )
            )
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.22), value: displayedSpan?.id)
        }
        .buttonStyle(PressableButtonStyle())
        .sensoryFeedback(.selection, trigger: tapCount)
        .accessibilityLabel(displayedSpan.map { "Live transcript: \($0.text). Tap to read full transcript." } ?? "Open full transcript")
        .onAppear {
            cachedSpans = SentenceTiming.spans(for: text, paragraphTimings: paragraphTimings)
            if let span = displayedSpan {
                cachedWordTiming = SentenceTiming.wordTiming(for: span)
            }
        }
        .onChange(of: text) { _, newText in
            cachedSpans = SentenceTiming.spans(for: newText, paragraphTimings: paragraphTimings)
            cachedWordTiming = displayedSpan.map(SentenceTiming.wordTiming(for:))
        }
        .onChange(of: paragraphTimings) { _, newTimings in
            cachedSpans = SentenceTiming.spans(for: text, paragraphTimings: newTimings)
            cachedWordTiming = displayedSpan.map(SentenceTiming.wordTiming(for:))
        }
        .onChange(of: displayedSpan?.id) { _, _ in
            cachedWordTiming = displayedSpan.map(SentenceTiming.wordTiming(for:))
        }
    }
}

/// Editorial, lazy transcript with word-by-word karaoke highlighting on the active sentence,
/// glowing accent indicator bar, adjustable reading size, auto-follow with manual scroll pause,
/// floating "Jump to current" pill, and tap-to-seek. Safe for 60,000-character articles because
/// sentences are parsed only when `text` changes and word timing runs only on the active sentence.
struct TranscriptHighlightView: View {
    let text: String
    /// Playback progress `0...1`; nil when inactive or before playback starts.
    let progress: Double?
    /// Measured per-paragraph bounds (`0...1`) when available from `TTSEngine`.
    var paragraphTimings: [ParagraphTiming]? = nil
    /// Compact mode renders a small sliding window around the active sentence.
    var compact = false
    /// Optional fixed scroll height for embedded full-transcript panes.
    var maxHeight: CGFloat? = nil
    /// Hint shown below the transcript; pass nil to hide.
    var hintText: String? = "Tap any sentence to play from there."
    /// Show A- / A+ reading font controls in full or expanded mode.
    var showsFontControls = false
    /// Nil during read-only live streaming.
    var onTapSentence: ((Double) -> Void)? = nil

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage("transcriptFontScale") private var fontScaleRaw: Int = TranscriptFontScale.regular.rawValue
    @ScaledMetric(relativeTo: .body) private var baseBodySize: CGFloat = 16
    @State private var cachedSpans: [SentenceSpan] = []
    @State private var cachedParagraphs: [[SentenceSpan]] = []
    @State private var cachedWordTiming: SentenceTiming.CachedWordTiming?
    @State private var isExpanded = false
    @State private var autoFollow = true
    @State private var lastTappedID: Int?

    static func groupParagraphs(_ spans: [SentenceSpan]) -> [[SentenceSpan]] {
        var result: [[SentenceSpan]] = []
        for span in spans {
            if let last = result.last?.last, last.paragraphIndex == span.paragraphIndex {
                result[result.count - 1].append(span)
            } else {
                result.append([span])
            }
        }
        return result
    }

    private func rebuildCachedSpans(text: String, timings: [ParagraphTiming]?) {
        let spans = SentenceTiming.spans(for: text, paragraphTimings: timings)
        cachedSpans = spans
        cachedParagraphs = Self.groupParagraphs(spans)
    }

    private var fontScale: TranscriptFontScale {
        TranscriptFontScale(rawValue: fontScaleRaw) ?? .regular
    }

    private var effectiveFontSize: CGFloat {
        let base = compact && !isExpanded ? min(baseBodySize, 17) * 0.94 : baseBodySize * fontScale.multiplier
        return min(max(base, 13.5), 28)
    }

    private var activeID: Int? {
        SentenceTiming.activeID(for: progress, in: cachedSpans)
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
        VStack(alignment: .leading, spacing: 10) {
            if !compact || isExpanded {
                toolbarHeader(accent: accent)
            } else if let activeID, cachedSpans.count > 1 {
                HStack(spacing: 6) {
                    StatusPill(
                        title: "Sentence \(activeID + 1) of \(cachedSpans.count)",
                        systemImage: "text.quote",
                        tint: accent
                    )
                    Spacer()
                }
            }

            if let maxHeight, (!compact || isExpanded) {
                ScrollViewReader { proxy in
                    ZStack(alignment: .bottom) {
                        ScrollView {
                            sentenceList(spans: visibleSpans, currentID: activeID, accent: accent)
                                .padding(.bottom, (!autoFollow && activeID != nil) ? 48 : 6)
                        }
                        .frame(maxHeight: maxHeight)
                        .simultaneousGesture(
                            DragGesture(minimumDistance: 14).onChanged { _ in
                                if autoFollow {
                                    autoFollow = false
                                }
                            }
                        )
                        .onChange(of: activeID) { _, newID in
                            guard autoFollow, let newID else { return }
                            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.28)) {
                                proxy.scrollTo(paragraphAnchor(for: newID), anchor: .center)
                            }
                        }
                        .onAppear {
                            if autoFollow, let current = activeID {
                                proxy.scrollTo(paragraphAnchor(for: current), anchor: .center)
                            }
                        }

                        if !autoFollow, let current = activeID {
                            Button {
                                autoFollow = true
                                withAnimation(reduceMotion ? nil : .spring(response: 0.3, dampingFraction: 0.8)) {
                                    proxy.scrollTo(paragraphAnchor(for: current), anchor: .center)
                                }
                            } label: {
                                Label("Jump to current", systemImage: "arrow.down.to.line.circle.fill")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(Theme.palette.primaryButtonForeground(for: colorScheme))
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 8)
                                    .background(Theme.gradient(for: colorScheme), in: Capsule())
                                    .shadow(color: accent.opacity(0.32), radius: 10, x: 0, y: 4)
                            }
                            .buttonStyle(PressableButtonStyle())
                            .padding(.bottom, 10)
                            .transition(.move(edge: .bottom).combined(with: .opacity))
                            .accessibilityLabel("Jump to current sentence")
                        }
                    }
                    .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: autoFollow)
                }
            } else {
                sentenceList(spans: visibleSpans, currentID: activeID, accent: accent)
            }

            if hintText != nil || (compact && !isExpanded && cachedSpans.count > 6) {
                HStack {
                    if let hintText {
                        Text(hintText)
                            .font(.caption2)
                            .foregroundStyle(Theme.hintText(for: colorScheme))
                    }
                    Spacer()
                    if compact && !isExpanded && cachedSpans.count > 6 {
                        Button("Show all \(cachedSpans.count)") {
                            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.22)) { isExpanded = true }
                        }
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Theme.accentText)
                        .frame(minHeight: Theme.minTouchTarget)
                    }
                }
            }
        }
        .sensoryFeedback(.selection, trigger: lastTappedID)
        .onAppear {
            rebuildCachedSpans(text: text, timings: paragraphTimings)
            if let id = activeID, cachedSpans.indices.contains(id) {
                cachedWordTiming = SentenceTiming.wordTiming(for: cachedSpans[id])
            }
        }
        .onChange(of: text) { _, newText in
            rebuildCachedSpans(text: newText, timings: paragraphTimings)
            isExpanded = false
            autoFollow = true
            if let id = activeID, cachedSpans.indices.contains(id) {
                cachedWordTiming = SentenceTiming.wordTiming(for: cachedSpans[id])
            } else {
                cachedWordTiming = nil
            }
        }
        .onChange(of: paragraphTimings) { _, newTimings in
            rebuildCachedSpans(text: text, timings: newTimings)
            if let id = activeID, cachedSpans.indices.contains(id) {
                cachedWordTiming = SentenceTiming.wordTiming(for: cachedSpans[id])
            } else {
                cachedWordTiming = nil
            }
        }
        .onChange(of: activeID) { _, newID in
            if let newID, cachedSpans.indices.contains(newID) {
                cachedWordTiming = SentenceTiming.wordTiming(for: cachedSpans[newID])
            } else {
                cachedWordTiming = nil
            }
        }
    }

    private func paragraphAnchor(for sentenceID: Int) -> Int {
        guard cachedSpans.indices.contains(sentenceID) else { return sentenceID }
        let paragraph = cachedSpans[sentenceID].paragraphIndex
        return cachedSpans.first(where: { $0.paragraphIndex == paragraph })?.id ?? sentenceID
    }

    private func toolbarHeader(accent: Color) -> some View {
        HStack(spacing: 8) {
            if let activeID, !cachedSpans.isEmpty {
                Text("Sentence \(activeID + 1) of \(cachedSpans.count)")
                    .font(.caption.weight(.semibold).monospacedDigit())
                    .foregroundStyle(Theme.accentText)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(accent.opacity(colorScheme == .dark ? 0.16 : 0.10), in: Capsule())
            } else {
                Text(cachedSpans.count == 1 ? "1 sentence" : "\(cachedSpans.count) sentences")
                    .font(.caption.weight(.medium).monospacedDigit())
                    .foregroundStyle(Theme.secondaryText(for: colorScheme))
            }

            Spacer(minLength: 4)

            if showsFontControls {
                HStack(spacing: 2) {
                    Button {
                        if fontScaleRaw > TranscriptFontScale.compact.rawValue {
                            fontScaleRaw -= 1
                        }
                    } label: {
                        Text("A")
                            .font(.system(size: 11, weight: .bold))
                            .frame(width: Theme.minTouchTarget, height: Theme.minTouchTarget)
                            .contentShape(Rectangle())
                    }
                    .disabled(fontScaleRaw <= TranscriptFontScale.compact.rawValue)
                    .accessibilityLabel("Smaller transcript text")

                    Divider()
                        .frame(height: 12)
                        .opacity(0.4)

                    Button {
                        if fontScaleRaw < TranscriptFontScale.extraLarge.rawValue {
                            fontScaleRaw += 1
                        }
                    } label: {
                        Text("A")
                            .font(.system(size: 15, weight: .bold))
                            .frame(width: Theme.minTouchTarget, height: Theme.minTouchTarget)
                            .contentShape(Rectangle())
                    }
                    .disabled(fontScaleRaw >= TranscriptFontScale.extraLarge.rawValue)
                    .accessibilityLabel("Larger transcript text")
                }
                .foregroundStyle(Theme.textPrimary)
                .background(Theme.elevatedColor, in: Capsule())
                .buttonStyle(.plain)
            }

            if activeID != nil {
                Button {
                    autoFollow.toggle()
                } label: {
                    Label(autoFollow ? "Following" : "Follow", systemImage: autoFollow ? "location.fill" : "location")
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 10)
                        .frame(minHeight: Theme.minTouchTarget)
                        .background(
                            autoFollow ? accent.opacity(colorScheme == .dark ? 0.20 : 0.13) : Theme.elevatedColor,
                            in: Capsule()
                        )
                }
                .buttonStyle(.plain)
                .foregroundStyle(autoFollow ? Theme.accentText : Theme.secondaryText(for: colorScheme))
            }

            if compact && cachedSpans.count > 6 {
                Button("Collapse") {
                    withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) { isExpanded = false }
                }
                .font(.caption.weight(.semibold))
                .foregroundStyle(Theme.accentText)
                .frame(minHeight: Theme.minTouchTarget)
            }
        }
    }

    /// Original paragraphs, sentences flowing inline (never chunk
    /// cards), tap a sentence to play from there.
    @ViewBuilder
    private func sentenceList(spans: [SentenceSpan], currentID: Int?, accent: Color) -> some View {
        let paragraphs = (compact && !isExpanded && cachedSpans.count > 6)
            ? Self.groupParagraphs(spans)
            : cachedParagraphs
        LazyVStack(alignment: .leading, spacing: compact && !isExpanded ? 10 : 14) {
            ForEach(paragraphs.indices, id: \.self) { index in
                let paragraphSpans = paragraphs[index]
                paragraphView(paragraphSpans, currentID: currentID)
                    .id(paragraphSpans.first?.id ?? 0)
            }
        }
        .environment(\.openURL, OpenURLAction { url in
            guard url.scheme == "pocketvoice-sentence",
                  let raw = url.host, let id = Int(raw),
                  let span = cachedSpans.first(where: { $0.id == id }),
                  let onTapSentence else {
                return .systemAction
            }
            lastTappedID = span.id
            autoFollow = true
            onTapSentence(span.start)
            return .handled
        })
    }

    private func paragraphView(_ spans: [SentenceSpan], currentID: Int?) -> some View {
        let kind = spans.first?.blockKind ?? .paragraph
        var text = Text("")
        if kind == .listItem {
            text = text + Text("•  ")
                .font(.system(size: effectiveFontSize, design: .serif))
                .foregroundColor(Theme.accentText)
        }
        for (index, span) in spans.enumerated() {
            if index > 0 { text = text + Text(" ") }
            text = text + sentenceText(span, currentID: currentID, kind: kind)
        }
        return text
            .textRenderer(RoundedHighlightRenderer())
            .multilineTextAlignment(.leading)
            .lineSpacing(compact && !isExpanded ? 3 : 5)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.leading, kind == .quote ? 16 : 0)
            .overlay(alignment: .leading) {
                if kind == .quote {
                    Capsule().fill(Theme.accentColor.opacity(0.55))
                        .frame(width: 3)
                }
            }
            .accessibilityElement(children: .contain)
    }

    private func sentenceText(_ span: SentenceSpan, currentID: Int?, kind: BlockKind) -> Text {
        let isCurrent = span.id == currentID
        let isPast = currentID.map { span.id < $0 } ?? false
        let size = kind == .heading ? effectiveFontSize * 1.15 : (kind == .code ? max(13, effectiveFontSize - 2) : effectiveFontSize)
        let weight: Font.Weight = kind == .heading ? .semibold : .regular
        let linkURL = onTapSentence == nil ? nil : URL(string: "pocketvoice-sentence://\(span.id)")
        if isCurrent, let progress {
            return SentenceTiming.highlightedText(
                span, progress: progress, fontSize: size,
                weight: weight,
                cachedTiming: cachedWordTiming,
                linkURL: linkURL)
        }
        let color: Color = currentID == nil
            ? Theme.textPrimary
            : isPast ? Theme.textSecondary
            : Theme.textPrimary.opacity(0.82)
        let font = Font.system(size: size, weight: weight, design: .serif)
        if let linkURL {
            var attributed = AttributedString(span.text)
            attributed.link = linkURL
            attributed.foregroundColor = color
            return Text(attributed).font(font).foregroundColor(color)
        }
        return Text(span.text).font(font).foregroundColor(color)
    }
}
