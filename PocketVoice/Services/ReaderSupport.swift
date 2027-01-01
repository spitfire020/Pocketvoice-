import CoreText
import Foundation
import Observation
import SwiftUI

enum ReaderFontRegistrar {
    private static var didRegister = false
    static func registerBundledFonts() {
        let candidates = [
            Bundle.main.url(forResource: "OpenDyslexic-Regular", withExtension: "otf"),
            Bundle.main.url(forResource: "OpenDyslexic-Regular", withExtension: "otf", subdirectory: "Fonts"),
            Bundle.main.url(forResource: "OpenDyslexic-Regular", withExtension: "otf", subdirectory: "Resources/Fonts")
        ].compactMap { $0 }
        // Register once, from the first location that exists:
        // registering the same font from every candidate (and on
        // every call) only logs duplicate-registration errors.
        guard !didRegister, let url = candidates.first else { return }
        didRegister = true
        CTFontManagerRegisterFontsForURL(url as CFURL, .process, nil)
    }
}

/// Sprint B reader support: appearance, search, contents/chapters,
/// bookmarks, pronunciation invalidation and sleep-fade maths. The pure
/// helpers here are unit-tested; the view/player own the live state.

// MARK: - Appearance (persisted)

struct ReaderAppearance: Equatable {
    enum FontDesign: String, Codable, CaseIterable, Identifiable {
        case serif, sans, rounded, dyslexia
        var id: String { rawValue }
        var title: String {
            switch self {
            case .serif: return "Serif"
            case .sans: return "Sans"
            case .rounded: return "Rounded"
            case .dyslexia: return "Dyslexia"
            }
        }
        var swiftUIDesign: Font.Design {
            switch self {
            case .serif: return .serif
            case .sans: return .default
            case .rounded, .dyslexia: return .rounded
            }
        }
        var usesBundledDyslexiaFont: Bool { self == .dyslexia }
    }

    enum ReaderTheme: String, Codable, CaseIterable, Identifiable {
        case system, light, dark, sepia
        var id: String { rawValue }
        var title: String {
            switch self {
            case .system: return "System"
            case .light: return "Light"
            case .dark: return "Dark"
            case .sepia: return "Sepia"
            }
        }
        /// Colour scheme to force, if any. Sepia is a light paper theme.
        var forcedColorScheme: ColorScheme? {
            switch self {
            case .system: return nil
            case .light, .sepia: return .light
            case .dark: return .dark
            }
        }
    }

    enum HighlightMode: String, Codable, CaseIterable, Identifiable {
        case word, sentence, off
        var id: String { rawValue }
        var title: String {
            switch self {
            case .word: return "Word"
            case .sentence: return "Sentence"
            case .off: return "Off"
            }
        }
    }

    /// Base point size before Dynamic Type scaling (16...30).
    var fontSize: Double = 20
    /// Line-height factor (1.1...2.0); 1.38 is the long-read default.
    var lineSpacingFactor: Double = 1.38
    var fontDesign: FontDesign = .serif
    var theme: ReaderTheme = .system
    var highlightMode: HighlightMode = .word
    var dimPlayedSentences: Bool = true
    /// Horizontal page margin in points (12...48). Default 24 matches the
    /// previous fixed reader inset.
    var sideMargin: Double = 24

    var clamped: ReaderAppearance {
        var copy = self
        copy.fontSize = fontSize.isFinite ? min(30, max(16, fontSize)) : 20
        copy.lineSpacingFactor = lineSpacingFactor.isFinite
            ? min(2.0, max(1.1, lineSpacingFactor)) : 1.38
        copy.sideMargin = sideMargin.isFinite ? min(48, max(12, sideMargin)) : 24
        return copy
    }

    func readerFont(size: CGFloat) -> Font {
        if clamped.fontDesign.usesBundledDyslexiaFont {
            return .custom("OpenDyslexic-Regular", size: size)
        }
        return .system(size: size, design: clamped.fontDesign.swiftUIDesign)
    }

    /// SwiftUI `lineSpacing` (extra points between lines) for a rendered size.
    func lineSpacing(forRenderedSize size: CGFloat) -> CGFloat {
        size * CGFloat(max(0, clamped.lineSpacingFactor - 1))
    }
}

extension ReaderAppearance: Codable {
    private enum CodingKeys: String, CodingKey {
        case fontSize, lineSpacingFactor, fontDesign, theme, highlightMode, dimPlayedSentences, sideMargin
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let decodedFontSize = (try? container.decodeIfPresent(Double.self, forKey: .fontSize)) ?? 20
        let decodedLineSpacing = (try? container.decodeIfPresent(Double.self, forKey: .lineSpacingFactor)) ?? 1.38
        let decodedSideMargin = (try? container.decodeIfPresent(Double.self, forKey: .sideMargin)) ?? 24
        fontSize = decodedFontSize.isFinite ? min(30, max(16, decodedFontSize)) : 20
        lineSpacingFactor = decodedLineSpacing.isFinite ? min(2.0, max(1.1, decodedLineSpacing)) : 1.38
        fontDesign = (try? container.decodeIfPresent(FontDesign.self, forKey: .fontDesign)) ?? .serif
        theme = (try? container.decodeIfPresent(ReaderTheme.self, forKey: .theme)) ?? .system
        highlightMode = (try? container.decodeIfPresent(HighlightMode.self, forKey: .highlightMode)) ?? .word
        dimPlayedSentences = (try? container.decodeIfPresent(Bool.self, forKey: .dimPlayedSentences)) ?? true
        sideMargin = decodedSideMargin.isFinite ? min(48, max(12, decodedSideMargin)) : 24
    }

    func encode(to encoder: Encoder) throws {
        // Encode clamped values: a non-finite size would throw
        // and lose the whole appearance record.
        let value = clamped
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(value.fontSize, forKey: .fontSize)
        try container.encode(value.lineSpacingFactor, forKey: .lineSpacingFactor)
        try container.encode(value.fontDesign, forKey: .fontDesign)
        try container.encode(value.theme, forKey: .theme)
        try container.encode(value.highlightMode, forKey: .highlightMode)
        try container.encode(value.dimPlayedSentences, forKey: .dimPlayedSentences)
        try container.encode(value.sideMargin, forKey: .sideMargin)
    }
}

/// Lets `@AppStorage` persist `ReaderAppearance` as JSON in UserDefaults.
extension ReaderAppearance: RawRepresentable {
    init?(rawValue: String) {
        guard let data = rawValue.data(using: .utf8),
              let decoded = try? JSONDecoder().decode(ReaderAppearance.self, from: data)
        else { return nil }
        self = decoded.clamped
    }

    var rawValue: String {
        guard let data = try? JSONEncoder().encode(clamped),
              let string = String(data: data, encoding: .utf8)
        else { return "{}" }
        return string
    }
}

// MARK: - Word counting

/// Word counts without materialising a substring per word. The previous
/// Stats implementation ran `text.split(whereSeparator:).count` over every
/// clip on every render, allocating an array of substrings for whole
/// books. This is a single pass with no allocations and matches
/// `split(whereSeparator: { $0.isWhitespace || $0.isNewline }).count`.
enum TextWordCounter {
    static func count(in text: String) -> Int {
        var words = 0
        var inWord = false
        for character in text {
            if character.isWhitespace || character.isNewline {
                inWord = false
            } else if !inWord {
                inWord = true
                words += 1
            }
        }
        return words
    }

    static func count(in texts: [String]) -> Int {
        texts.reduce(0) { $0 + count(in: $1) }
    }
}

// MARK: - Search in text

struct ReaderSearchMatch: Identifiable, Equatable {
    /// Global match ordinal (0-based) across the whole document.
    let id: Int
    let sentenceIndex: Int
    /// Character offsets inside the sentence text.
    let startOffset: Int
    let endOffset: Int
    /// Book chapter this match belongs to; nil for single-document reads.
    var chapterIndex: Int? = nil
    /// The sentence the match was found in, captured at match time.
    /// Whole-book results render this instead of indexing the
    /// currently loaded chapter's sentences (wrong chapter's text).
    var snippet: String = ""
}

enum ReaderSearch {
    /// Hard cap so a one-letter query over a whole book cannot build an
    /// unbounded match list (UI cannot usefully show more anyway).
    static let maxMatches = 500

    /// Case/diacritic-insensitive occurrences of `query`, in reading
    /// order, capped at `maxMatches`. A query shorter than one
    /// non-space character matches nothing.
    static func matches(query: String, sentences: [String]) -> [ReaderSearchMatch] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return [] }
        var out: [ReaderSearchMatch] = []
        for (sentenceIndex, sentence) in sentences.enumerated() {
            var searchRange = sentence.startIndex..<sentence.endIndex
            var offsetBase = 0
            while out.count < maxMatches, let found = sentence.range(
                of: needle,
                options: [.caseInsensitive, .diacriticInsensitive],
                range: searchRange
            ) {
                let startOffset = offsetBase + sentence.distance(from: searchRange.lowerBound, to: found.lowerBound)
                let endOffset = startOffset + sentence.distance(from: found.lowerBound, to: found.upperBound)
                out.append(ReaderSearchMatch(
                    id: out.count,
                    sentenceIndex: sentenceIndex,
                    startOffset: startOffset,
                    endOffset: endOffset,
                    snippet: sentence
                ))
                // Advance past this match; guard against zero-width matches.
                let next = found.upperBound > found.lowerBound
                    ? found.upperBound
                    : sentence.index(after: found.lowerBound)
                guard next < sentence.endIndex else { break }
                offsetBase = endOffset + (next > found.upperBound ? 1 : 0)
                searchRange = next..<sentence.endIndex
            }
            if out.count >= maxMatches { break }
        }
        return out
    }

    /// Whole-book search: walks every chapter's sentences in order and
    /// stamps each hit with its chapter index.
    static func matches(
        query: String,
        chapters: [(index: Int, sentences: [String])]
    ) -> [ReaderSearchMatch] {
        var out: [ReaderSearchMatch] = []
        for chapter in chapters {
            if out.count >= maxMatches { break }
            let local = matches(query: query, sentences: chapter.sentences)
            for match in local.prefix(max(0, maxMatches - out.count)) {
                out.append(ReaderSearchMatch(
                    id: out.count,
                    sentenceIndex: match.sentenceIndex,
                    startOffset: match.startOffset,
                    endOffset: match.endOffset,
                    chapterIndex: chapter.index,
                    snippet: match.snippet
                ))
            }
        }
        return out
    }

    /// Next/previous match ordinal with wrap-around. `current` may be nil
    /// (nothing selected yet): next selects the first, previous the last.
    static func steppedIndex(current: Int?, count: Int, forward: Bool) -> Int? {
        guard count > 0 else { return nil }
        guard let current, (0..<count).contains(current) else {
            return forward ? 0 : count - 1
        }
        return forward ? (current + 1) % count : (current - 1 + count) % count
    }
}

// MARK: - Contents / chapter & heading detection

struct ReaderChapter: Identifiable, Equatable {
    let id: Int
    let title: String
    /// Sentence index playback jumps to.
    let sentenceIndex: Int
}

enum ReaderContents {
    /// Detect chapters/headings in the raw text and map each to the
    /// sentence that starts it. Recognises Markdown headings,
    /// "Chapter/Part/Section/Book N…", numbered headings ("3. Arrival"),
    /// and short ALL-CAPS lines. Heading text is matched against the
    /// split sentences (normalised), falling back to the character
    /// fraction of the heading in the document.
    static func chapters(text: String, sentences: [String]) -> [ReaderChapter] {
        guard !sentences.isEmpty else { return [] }
        let normalizedSentences = sentences.map(normalize)
        // First-occurrence index for exact/prefix heading matches, so
        // contents detection is not O(headings x sentences) in the
        // common case. Containing-match fallback remains a scan.
        var firstExactIndex: [String: Int] = [:]
        for (idx, sentence) in normalizedSentences.enumerated() where firstExactIndex[sentence] == nil {
            firstExactIndex[sentence] = idx
        }
        var chapters: [ReaderChapter] = []
        var seenSentenceIndices = Set<Int>()
        var searchStart = 0
        var charOffset = 0
        let totalChars = max(1, text.count)

        for rawLine in text.components(separatedBy: .newlines) {
            defer { charOffset += rawLine.count + 1 }
            if chapters.count >= 500 { break }
            guard let title = headingTitle(in: rawLine) else { continue }
            let normalizedTitle = normalize(title)
            guard !normalizedTitle.isEmpty else { continue }
            let exactPredicate: (String) -> Bool = {
                $0 == normalizedTitle || $0.hasPrefix(normalizedTitle + " ")
                    || $0.hasPrefix(normalizedTitle + ".")
                    || $0.hasPrefix(normalizedTitle + ":")
            }
            let sentenceIndex: Int
            if let exact = firstExactIndex[normalizedTitle], exact >= searchStart {
                sentenceIndex = exact
            } else if searchStart < normalizedSentences.count,
               let exact = normalizedSentences[searchStart...].firstIndex(where: exactPredicate) {
                sentenceIndex = exact
            } else if searchStart < normalizedSentences.count,
                      let containing = normalizedSentences[searchStart...].firstIndex(where: { $0.contains(normalizedTitle) }) {
                sentenceIndex = containing
            } else if let exact = normalizedSentences.firstIndex(where: exactPredicate) {
                sentenceIndex = exact
            } else if let containing = normalizedSentences.firstIndex(where: { $0.contains(normalizedTitle) }) {
                sentenceIndex = containing
            } else {
                let fraction = Double(charOffset) / Double(totalChars)
                sentenceIndex = min(
                    sentences.count - 1,
                    max(0, Int((fraction * Double(sentences.count)).rounded(.down)))
                )
            }
            guard !seenSentenceIndices.contains(sentenceIndex) else { continue }
            seenSentenceIndices.insert(sentenceIndex)
            searchStart = max(searchStart, sentenceIndex + 1)
            chapters.append(ReaderChapter(
                id: chapters.count, title: title, sentenceIndex: sentenceIndex))
        }
        return chapters.sorted { $0.sentenceIndex < $1.sentenceIndex }
            .enumerated()
            .map { ReaderChapter(id: $0.offset, title: $0.element.title,
                                 sentenceIndex: $0.element.sentenceIndex) }
    }

    /// The heading title for a line, or nil if the line is body text.
    static func headingTitle(in rawLine: String) -> String? {
        let line = rawLine.trimmingCharacters(in: .whitespaces)
        guard line.count >= 2, line.count <= 90 else { return nil }

        // Markdown: # … ######
        if line.hasPrefix("#") {
            let stripped = line.drop(while: { $0 == "#" })
            guard stripped.first?.isWhitespace == true else { return nil }
            let title = stripped.trimmingCharacters(in: .whitespaces)
            return title.isEmpty ? nil : title
        }

        let lower = line.lowercased()
        // Chapter 2, Part IV: …, Section 3 — …, Book One
        for keyword in ["chapter", "part", "section", "book"] {
            if (lower.hasPrefix(keyword + " ") || lower.hasPrefix(keyword + ":")),
               line.count > keyword.count + 1 {
                let remainder = line.dropFirst(keyword.count + 1).trimmingCharacters(in: .whitespaces)
                if !remainder.isEmpty,
                   !(line.hasSuffix(".") && line.split(separator: " ").count > 6) {
                    return line
                }
            }
        }
        // Numbered heading: "3. Arrival" / "3) Arrival" — short, no
        // sentence-ending punctuation, starts with a capital/quote.
        if line.range(of: #"^\d{1,3}[.)]\s+\S"#, options: .regularExpression) != nil,
           !line.hasSuffix("."), !line.hasSuffix("!"), !line.hasSuffix("?"),
           line.split(separator: " ").count <= 8 {
            return line
        }
        // Short ALL-CAPS line with at least two letters and no terminal
        // sentence punctuation ("THE LONG ROAD HOME").
        let letters = line.filter { $0.isLetter }
        if letters.count >= 3, line.count <= 60,
           letters.allSatisfy({ $0.isUppercase }),
           !line.hasSuffix("."), !line.hasSuffix("!"), !line.hasSuffix("?"),
           !line.hasSuffix(",") {
            return line
        }
        return nil
    }

    /// Start of the chapter after `index`, for "sleep at end of chapter".
    static func nextChapterStart(after index: Int, chapters: [ReaderChapter]) -> Int? {
        chapters.map(\.sentenceIndex).first { $0 > index }
    }

    private static func normalize(_ string: String) -> String {
        string.lowercased()
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "#*_`> "))
    }
}

// MARK: - Bookmarks (persisted per document)

struct ReaderBookmark: Identifiable, Codable, Equatable {
    var id: UUID = UUID()
    var sentenceIndex: Int
    /// Snippet captured at bookmark time so the list stays meaningful
    /// even if the same title is reused for different text.
    var snippet: String
    var createdAt: Date = Date()
    /// Book chapter this bookmark belongs to; nil for single-document reads.
    var chapterIndex: Int? = nil
    /// Optional note attached to a highlight/bookmark.
    var note: String? = nil

    init(
        id: UUID = UUID(), sentenceIndex: Int, snippet: String,
        createdAt: Date = Date(), chapterIndex: Int? = nil, note: String? = nil
    ) {
        self.id = id
        self.sentenceIndex = min(1_000_000, max(0, sentenceIndex))
        self.snippet = String(snippet.prefix(500))
        self.createdAt = createdAt
        self.chapterIndex = chapterIndex.map { min(100_000, max(0, $0)) }
        self.note = note.map { String($0.prefix(2_000)) }
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        sentenceIndex = min(1_000_000, max(0, try container.decode(Int.self, forKey: .sentenceIndex)))
        snippet = String(try container.decode(String.self, forKey: .snippet).prefix(500))
        createdAt = (try? container.decodeIfPresent(Date.self, forKey: .createdAt)) ?? Date(timeIntervalSince1970: 0)
        chapterIndex = try container.decodeIfPresent(Int.self, forKey: .chapterIndex)
            .map { min(100_000, max(0, $0)) }
        note = try container.decodeIfPresent(String.self, forKey: .note).map { String($0.prefix(2_000)) }
    }
}

/// A highlighted sentence with an optional reader note.
struct ReaderHighlight: Identifiable, Codable, Equatable {
    var id: UUID = UUID()
    var sentenceIndex: Int
    var snippet: String
    var note: String = ""
    var createdAt: Date = Date()
    var chapterIndex: Int? = nil

    init(
        id: UUID = UUID(), sentenceIndex: Int, snippet: String,
        note: String = "", createdAt: Date = Date(), chapterIndex: Int? = nil
    ) {
        self.id = id
        self.sentenceIndex = min(1_000_000, max(0, sentenceIndex))
        self.snippet = String(snippet.prefix(500))
        self.note = String(note.prefix(2_000))
        self.createdAt = createdAt
        self.chapterIndex = chapterIndex.map { min(100_000, max(0, $0)) }
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        sentenceIndex = min(1_000_000, max(0, try container.decode(Int.self, forKey: .sentenceIndex)))
        snippet = String(try container.decode(String.self, forKey: .snippet).prefix(500))
        note = String((try container.decodeIfPresent(String.self, forKey: .note) ?? "").prefix(2_000))
        createdAt = (try? container.decodeIfPresent(Date.self, forKey: .createdAt)) ?? Date(timeIntervalSince1970: 0)
        chapterIndex = try container.decodeIfPresent(Int.self, forKey: .chapterIndex)
            .map { min(100_000, max(0, $0)) }
    }
}

/// Shared backing for `ReaderBookmarkStore`: every store instance
/// for the same file (reader, Library, a second presentation) reads
/// and writes one in-memory copy, so instances cannot clobber each
/// other's additions with a stale whole-dictionary save.
@Observable
@MainActor
private final class ReaderBookmarkBacking {
    var bookmarksByDocument: [String: [ReaderBookmark]] = [:]
    var errorMessage: String?
    @ObservationIgnored var loadFailed = false
    @ObservationIgnored let fileURL: URL

    init(fileURL: URL) {
        self.fileURL = fileURL
        load()
    }

    private func load() {
        // Main's resilient load (.bak recovery, future-schema
        // preservation) on PR #105's shared backing: one in-memory
        // copy per file, loaded the canonical way.
        let result: ResilientJSONStore.LoadResult<[String: [ReaderBookmark]]> =
            ResilientJSONStore.load(from: fileURL, label: "bookmarks")
        switch result {
        case .missing:
            loadFailed = false
        case .loaded(let decoded), .recovered(let decoded, _):
            bookmarksByDocument = decoded
            loadFailed = false
        case .failed(let message):
            loadFailed = true
            errorMessage = message
        }
    }

    /// Returns false (and sets `errorMessage`) when nothing was
    /// persisted, so callers can roll back instead of announcing a
    /// save that never reached disk.
    @discardableResult
    func save() -> Bool {
        if loadFailed {
            // Never overwrite a file we could not read.
            errorMessage = "Bookmarks could not be saved because the existing file is unreadable."
            return false
        }
        do {
            try ResilientJSONStore.save(bookmarksByDocument, to: fileURL)
            errorMessage = nil
            return true
        } catch {
            errorMessage = "Bookmarks could not be saved: \(error.localizedDescription)"
            return false
        }
    }
}

/// Bookmarks keyed by a stable document fingerprint (title + text), in
/// Documents/reader-bookmarks.json. Same corrupt-file caution as the
/// other stores: a failed load is never silently overwritten.
@Observable
@MainActor
final class ReaderBookmarkStore {
    private static var backings: [String: ReaderBookmarkBacking] = [:]
    private let backing: ReaderBookmarkBacking

    private(set) var bookmarksByDocument: [String: [ReaderBookmark]] {
        get { backing.bookmarksByDocument }
        set { backing.bookmarksByDocument = newValue }
    }
    var errorMessage: String? {
        get { backing.errorMessage }
        set { backing.errorMessage = newValue }
    }
    private var loadFailed: Bool {
        get { backing.loadFailed }
        set { backing.loadFailed = newValue }
    }
    private var fileURL: URL { backing.fileURL }

    init(fileURL: URL? = nil) {
        let resolved = fileURL
            ?? AppDirectories.documents.appendingPathComponent("reader-bookmarks.json")
        if let existing = Self.backings[resolved.path] {
            backing = existing
        } else {
            let created = ReaderBookmarkBacking(fileURL: resolved)
            Self.backings[resolved.path] = created
            backing = created
        }
    }

    /// Stable, non-cryptographic fingerprint: FNV-1a over title + text.
    /// Identical text re-opened later finds its bookmarks; edited text
    /// (different hash) starts fresh instead of pointing at wrong lines.
    nonisolated static func documentID(title: String, text: String) -> String {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in (title + "\u{1}" + text).utf8 {
            hash ^= UInt64(byte)
            hash &*= 0x0000_0100_0000_01b3
        }
        return String(format: "%016llx", hash)
    }

    /// Stable identity for library clips: keyed by clip UUID, so a
    /// rename or text edit cannot orphan annotations. Books keep the
    /// established `book-` prefix.
    nonisolated static func documentID(for clip: LibraryClip) -> String {
        clip.isBook ? "book-\(clip.id.uuidString)" : "clip-\(clip.id.uuidString)"
    }

    /// Pre-UUID identity (title+text hash), retained so stores can
    /// migrate/prune annotations written under the old key.
    nonisolated static func legacyDocumentID(for clip: LibraryClip) -> String {
        if clip.isBook {
            return "book-\(clip.id.uuidString)"
        }
        return documentID(title: clip.displayTitle, text: clip.text)
    }

    func allBookmarks() -> [(documentID: String, bookmark: ReaderBookmark)] {
        bookmarksByDocument.flatMap { docID, list in
            list.map { (documentID: docID, bookmark: $0) }
        }
    }

    func bookmarks(for documentID: String) -> [ReaderBookmark] {
        (bookmarksByDocument[documentID] ?? [])
            .sorted { lhs, rhs in
                if lhs.chapterIndex != rhs.chapterIndex {
                    return (lhs.chapterIndex ?? 0) < (rhs.chapterIndex ?? 0)
                }
                return lhs.sentenceIndex < rhs.sentenceIndex
            }
    }

    func isBookmarked(documentID: String, sentenceIndex: Int) -> Bool {
        bookmarksByDocument[documentID]?.contains { $0.sentenceIndex == sentenceIndex } ?? false
    }

    /// Adds or removes the bookmark at a sentence. Returns true if
    /// added. On a save failure the change is rolled back and
    /// `errorMessage` explains why.
    @discardableResult
    func toggle(
        documentID: String,
        sentenceIndex: Int,
        snippet: String,
        chapterIndex: Int? = nil,
        note: String? = nil
    ) -> Bool {
        guard sentenceIndex >= 0, (chapterIndex ?? 0) >= 0 else { return false }
        let previous = bookmarksByDocument
        var list = bookmarksByDocument[documentID] ?? []
        let added: Bool
        if let existing = list.firstIndex(where: {
            $0.sentenceIndex == sentenceIndex && $0.chapterIndex == chapterIndex
        }) {
            list.remove(at: existing)
            bookmarksByDocument[documentID] = list.isEmpty ? nil : list
            added = false
        } else {
            list.append(ReaderBookmark(
                sentenceIndex: sentenceIndex,
                snippet: String(snippet.prefix(140)),
                chapterIndex: chapterIndex,
                note: note
            ))
            bookmarksByDocument[documentID] = list
            added = true
        }
        if !backing.save() {
            bookmarksByDocument = previous
            return !added
        }
        return added
    }

    /// Removes every bookmark for a document (clip deletion
    /// cleanup). Returns false when the prune could not be
    /// persisted — including a corrupt/future file that could not
    /// be loaded, where absence in memory proves nothing — so
    /// delete callers keep their tombstone and retry.
    @discardableResult
    func removeAll(documentID: String) -> Bool {
        guard !loadFailed else { return false }
        guard bookmarksByDocument[documentID] != nil else { return true }
        let previous = bookmarksByDocument
        bookmarksByDocument[documentID] = nil
        if !backing.save() {
            bookmarksByDocument = previous
            return false
        }
        return true
    }

    /// Moves annotations from a legacy hash key to the clip-UUID key.
    func migrate(documentID legacyID: String, to newID: String) {
        guard legacyID != newID, let legacy = bookmarksByDocument[legacyID] else { return }
        let previous = bookmarksByDocument
        var merged = bookmarksByDocument[newID] ?? []
        for bookmark in legacy where !merged.contains(where: {
            $0.sentenceIndex == bookmark.sentenceIndex && $0.chapterIndex == bookmark.chapterIndex
        }) {
            merged.append(bookmark)
        }
        bookmarksByDocument[newID] = merged
        bookmarksByDocument[legacyID] = nil
        if !backing.save() { bookmarksByDocument = previous }
    }

    func isBookmarked(documentID: String, sentenceIndex: Int, chapterIndex: Int?) -> Bool {
        bookmarksByDocument[documentID]?.contains {
            $0.sentenceIndex == sentenceIndex && $0.chapterIndex == chapterIndex
        } ?? false
    }

    func remove(documentID: String, bookmarkID: UUID) {
        let previous = bookmarksByDocument
        var list = bookmarksByDocument[documentID] ?? []
        list.removeAll { $0.id == bookmarkID }
        bookmarksByDocument[documentID] = list.isEmpty ? nil : list
        if !backing.save() {
            bookmarksByDocument = previous
        }
    }

    var hasLoadError: Bool { loadFailed }

    func recoverFromCorruptFile() {
        guard loadFailed else { return }
        // I10: explicit recovery may quarantine a corrupt file, but
        // never a future-schema one: that file belongs to a newer
        // build and must survive this build untouched.
        guard !ResilientJSONStore.isPreservedFutureSchema(at: fileURL) else {
            errorMessage = "Bookmarks were written by a newer version of Pocket Reader and were preserved unchanged."
            return
        }
        if FileManager.default.fileExists(atPath: fileURL.path) {
            // Only reset after the corrupt file is safely preserved;
            // overwriting it after a failed move destroys recovery.
            guard backupCorruptFile(at: fileURL) else {
                errorMessage = "Bookmarks file could not be backed up; recovery aborted."
                return
            }
            try? FileManager.default.removeItem(at: fileURL)
            try? FileManager.default.removeItem(
                at: ResilientJSONStore.schemaURL(for: fileURL))
        }
        bookmarksByDocument = [:]
        loadFailed = false
        errorMessage = nil
        _ = backing.save()
    }
}

/// Shared backing for `ReaderHighlightStore`, same rationale as
/// `ReaderBookmarkBacking`: one in-memory copy per file across all
/// store instances, loaded/saved through `ResilientJSONStore`.
@Observable
@MainActor
private final class ReaderHighlightBacking {
    var highlightsByDocument: [String: [ReaderHighlight]] = [:]
    var errorMessage: String?
    @ObservationIgnored var loadFailed = false
    @ObservationIgnored let fileURL: URL

    init(fileURL: URL) {
        self.fileURL = fileURL
        load()
    }

    private func load() {
        let result: ResilientJSONStore.LoadResult<[String: [ReaderHighlight]]> =
            ResilientJSONStore.load(from: fileURL, label: "highlights")
        switch result {
        case .missing:
            loadFailed = false
        case .loaded(let decoded), .recovered(let decoded, _):
            highlightsByDocument = decoded
            loadFailed = false
        case .failed(let message):
            loadFailed = true
            errorMessage = message
        }
    }

    /// Returns false (and sets `errorMessage`) when nothing was
    /// persisted, so callers can roll back instead of announcing a
    /// save that never reached disk.
    @discardableResult
    func save() -> Bool {
        if loadFailed {
            // Never overwrite a file we could not read.
            errorMessage = "Highlights could not be saved because the existing file is unreadable."
            return false
        }
        do {
            try ResilientJSONStore.save(highlightsByDocument, to: fileURL)
            errorMessage = nil
            return true
        } catch {
            errorMessage = "Highlights could not be saved: \(error.localizedDescription)"
            return false
        }
    }
}

/// Highlights with optional notes, keyed like bookmarks.
@Observable
@MainActor
final class ReaderHighlightStore {
    private static var backings: [String: ReaderHighlightBacking] = [:]
    private let backing: ReaderHighlightBacking

    private(set) var highlightsByDocument: [String: [ReaderHighlight]] {
        get { backing.highlightsByDocument }
        set { backing.highlightsByDocument = newValue }
    }
    var errorMessage: String? {
        get { backing.errorMessage }
        set { backing.errorMessage = newValue }
    }
    private var loadFailed: Bool {
        get { backing.loadFailed }
        set { backing.loadFailed = newValue }
    }
    private var fileURL: URL { backing.fileURL }

    init(fileURL: URL? = nil) {
        let resolved = fileURL
            ?? AppDirectories.documents.appendingPathComponent("reader-highlights.json")
        if let existing = Self.backings[resolved.path] {
            backing = existing
        } else {
            let created = ReaderHighlightBacking(fileURL: resolved)
            Self.backings[resolved.path] = created
            backing = created
        }
    }

    func allHighlights() -> [(documentID: String, highlight: ReaderHighlight)] {
        highlightsByDocument.flatMap { docID, list in
            list.map { (documentID: docID, highlight: $0) }
        }
    }

    func highlights(for documentID: String) -> [ReaderHighlight] {
        (highlightsByDocument[documentID] ?? [])
            .sorted { lhs, rhs in
                if lhs.chapterIndex != rhs.chapterIndex {
                    return (lhs.chapterIndex ?? 0) < (rhs.chapterIndex ?? 0)
                }
                return lhs.sentenceIndex < rhs.sentenceIndex
            }
    }

    func highlight(documentID: String, sentenceIndex: Int, chapterIndex: Int?) -> ReaderHighlight? {
        highlightsByDocument[documentID]?.first {
            $0.sentenceIndex == sentenceIndex && $0.chapterIndex == chapterIndex
        }
    }

    /// On a save failure the change is rolled back and
    /// `errorMessage` explains why. A failed update returns the
    /// original highlight; a failed create returns the (unpersisted)
    /// created value, matching main's contract.
    @discardableResult
    func upsert(
        documentID: String,
        sentenceIndex: Int,
        snippet: String,
        note: String,
        chapterIndex: Int? = nil
    ) -> ReaderHighlight {
        let note = String(note.prefix(2_000))
        let previous = highlightsByDocument
        var list = highlightsByDocument[documentID] ?? []
        if let idx = list.firstIndex(where: {
            $0.sentenceIndex == sentenceIndex && $0.chapterIndex == chapterIndex
        }) {
            let original = list[idx]
            list[idx].note = note
            list[idx].snippet = String(snippet.prefix(140))
            highlightsByDocument[documentID] = list
            if backing.save() { return list[idx] }
            highlightsByDocument = previous
            return original
        }
        let created = ReaderHighlight(
            sentenceIndex: sentenceIndex,
            snippet: String(snippet.prefix(140)),
            note: note,
            chapterIndex: chapterIndex
        )
        list.append(created)
        highlightsByDocument[documentID] = list
        if !backing.save() { highlightsByDocument = previous }
        return created
    }

    func remove(documentID: String, highlightID: UUID) {
        let previous = highlightsByDocument
        var list = highlightsByDocument[documentID] ?? []
        list.removeAll { $0.id == highlightID }
        highlightsByDocument[documentID] = list.isEmpty ? nil : list
        if !backing.save() {
            highlightsByDocument = previous
        }
    }

    /// Removes every highlight for a document (clip deletion
    /// cleanup). Returns false when the prune could not be
    /// persisted (see bookmark `removeAll`).
    @discardableResult
    func removeAll(documentID: String) -> Bool {
        guard !loadFailed else { return false }
        guard highlightsByDocument[documentID] != nil else { return true }
        let previous = highlightsByDocument
        highlightsByDocument[documentID] = nil
        if !backing.save() {
            highlightsByDocument = previous
            return false
        }
        return true
    }

    /// Moves annotations from a legacy hash key to the clip-UUID key.
    func migrate(documentID legacyID: String, to newID: String) {
        guard legacyID != newID, let legacy = highlightsByDocument[legacyID] else { return }
        let previous = highlightsByDocument
        var merged = highlightsByDocument[newID] ?? []
        for highlight in legacy where !merged.contains(where: {
            $0.sentenceIndex == highlight.sentenceIndex && $0.chapterIndex == highlight.chapterIndex
        }) {
            merged.append(highlight)
        }
        highlightsByDocument[newID] = merged
        highlightsByDocument[legacyID] = nil
        if !backing.save() { highlightsByDocument = previous }
    }

    var hasLoadError: Bool { loadFailed }

    func recoverFromCorruptFile() {
        guard loadFailed else { return }
        // I10: explicit recovery may quarantine a corrupt file, but
        // never a future-schema one: that file belongs to a newer
        // build and must survive this build untouched.
        guard !ResilientJSONStore.isPreservedFutureSchema(at: fileURL) else {
            errorMessage = "Highlights were written by a newer version of Pocket Reader and were preserved unchanged."
            return
        }
        if FileManager.default.fileExists(atPath: fileURL.path) {
            guard backupCorruptFile(at: fileURL) else {
                errorMessage = "Highlights file could not be backed up; recovery aborted."
                return
            }
            try? FileManager.default.removeItem(at: fileURL)
            try? FileManager.default.removeItem(
                at: ResilientJSONStore.schemaURL(for: fileURL))
        }
        highlightsByDocument = [:]
        loadFailed = false
        errorMessage = nil
        _ = backing.save()
    }
}

// MARK: - Pronunciation selective invalidation

enum ReaderPronunciation {
    /// Word-boundary, case-insensitive containment, matching how
    /// `PronunciationStore.apply` replaces whole words only.
    static func sentence(_ sentence: String, containsWord word: String) -> Bool {
        let needle = word.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return false }
        let pattern = "(?i)(?<![\\p{L}\\p{N}])"
            + NSRegularExpression.escapedPattern(for: needle)
            + "(?![\\p{L}\\p{N}])"
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return false }
        let range = NSRange(sentence.startIndex..., in: sentence)
        return regex.firstMatch(in: sentence, range: range) != nil
    }

    /// Indices strictly after `currentIndex` (unplayed) whose text
    /// contains any of `words`. The current/played sentences are never
    /// invalidated, so a dictionary edit cannot cut off live audio.
    static func unplayedIndices(
        containingAnyOf words: [String],
        sentences: [String],
        currentIndex: Int
    ) -> [Int] {
        let needles = words
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !needles.isEmpty else { return [] }
        return sentences.indices.filter { index in
            index > currentIndex
                && needles.contains { sentence(sentences[index], containsWord: $0) }
        }
    }
}

// MARK: - Sleep timer fade & pacing ramp

enum ReaderSleepFade {
    /// Seconds over which volume fades to silence before pausing.
    static let fadeDuration: TimeInterval = 30
    /// Seconds over which playback speed gently slows before pausing.
    static let speedRampDuration: TimeInterval = 60
    /// Lowest multiplier applied by the sleep-timer speed ramp.
    static let minSpeedMultiplier: Float = 0.85

    /// Output volume (0...1) for a sleep timer ending at `endsAt`.
    /// Full volume until the fade window, then linear to 0 at the end.
    static func volume(endsAt: Date?, now: Date = Date()) -> Float {
        guard let endsAt else { return 1 }
        let remaining = endsAt.timeIntervalSince(now)
        guard remaining.isFinite else { return 1 }
        if remaining >= fadeDuration { return 1 }
        if remaining <= 0 { return 0 }
        return Float(remaining / fadeDuration)
    }

    /// Smooth speed multiplier (`0.85...1.0`) over the final 60 seconds.
    static func speedMultiplier(
        endsAt: Date?,
        now: Date = Date(),
        enabled: Bool = true
    ) -> Float {
        guard enabled, let endsAt else { return 1 }
        let remaining = endsAt.timeIntervalSince(now)
        guard remaining.isFinite else { return 1 }
        if remaining >= speedRampDuration { return 1 }
        if remaining <= 0 { return minSpeedMultiplier }
        let fraction = Float(remaining / speedRampDuration)
        return minSpeedMultiplier + (1 - minSpeedMultiplier) * fraction
    }

    /// Effective rate after applying the gentle sleep-timer ramp-down.
    /// Never speeds up playback and floors ramped rates at `0.75×` (unless `baseRate < 0.75`).
    static func effectiveRate(
        baseRate: Float,
        endsAt: Date?,
        now: Date = Date(),
        enabled: Bool = true
    ) -> Float {
        let multiplier = speedMultiplier(endsAt: endsAt, now: now, enabled: enabled)
        guard multiplier < 0.999 else { return baseRate }
        return min(baseRate, max(0.75, baseRate * multiplier))
    }
}

// MARK: - Prosody & pause controls

enum ReaderProsodyPreset: String, CaseIterable, Identifiable, Sendable {
    case tight
    case natural
    case relaxed
    case custom

    var id: String { rawValue }

    var title: String {
        switch self {
        case .tight: return "Tight"
        case .natural: return "Natural"
        case .relaxed: return "Relaxed"
        case .custom: return "Custom"
        }
    }

    static var selectableCases: [ReaderProsodyPreset] {
        [.tight, .natural, .relaxed]
    }
}

struct ReaderProsodySettings: Codable, Equatable, Sendable {
    static let defaultsKey = "readerProsodySettings"
    static let sleepSpeedRampDefaultsKey = "sleepTimerSpeedRampEnabled"

    /// Pause between adjacent sentences within the same paragraph (`0.0...0.8s`).
    var sentenceGapSeconds: Double
    /// Pause between paragraphs (`0.15...1.5s`).
    var paragraphGapSeconds: Double
    /// Pause when auto-advancing between chapters (`0.5...2.5s`).
    var chapterGapSeconds: Double

    static let tight = ReaderProsodySettings(
        sentenceGapSeconds: 0.05,
        paragraphGapSeconds: 0.20,
        chapterGapSeconds: 0.60
    )

    static let natural = ReaderProsodySettings(
        sentenceGapSeconds: 0.15,
        paragraphGapSeconds: 0.32,
        chapterGapSeconds: 1.00
    )

    static let relaxed = ReaderProsodySettings(
        sentenceGapSeconds: 0.35,
        paragraphGapSeconds: 0.65,
        chapterGapSeconds: 1.60
    )

    init(
        sentenceGapSeconds: Double = 0.15,
        paragraphGapSeconds: Double = 0.32,
        chapterGapSeconds: Double = 1.00
    ) {
        self.sentenceGapSeconds = sentenceGapSeconds.isFinite
            ? min(0.8, max(0.0, sentenceGapSeconds)) : 0.15
        self.paragraphGapSeconds = paragraphGapSeconds.isFinite
            ? min(1.5, max(0.15, paragraphGapSeconds)) : 0.32
        self.chapterGapSeconds = chapterGapSeconds.isFinite
            ? min(2.5, max(0.5, chapterGapSeconds)) : 1.00
    }

    var preset: ReaderProsodyPreset {
        if matches(.tight) { return .tight }
        if matches(.natural) { return .natural }
        if matches(.relaxed) { return .relaxed }
        return .custom
    }

    private func matches(_ other: ReaderProsodySettings) -> Bool {
        abs(sentenceGapSeconds - other.sentenceGapSeconds) < 0.015
            && abs(paragraphGapSeconds - other.paragraphGapSeconds) < 0.015
            && abs(chapterGapSeconds - other.chapterGapSeconds) < 0.015
    }

    /// Number of 80 ms synthesis frames inserted between paragraphs in `TTSEngine.synthesizeLong`.
    var paragraphPauseFrames: Int {
        max(1, Int((paragraphGapSeconds / 0.08).rounded()))
    }

    static func settings(for preset: ReaderProsodyPreset) -> ReaderProsodySettings {
        switch preset {
        case .tight: return .tight
        case .natural, .custom: return .natural
        case .relaxed: return .relaxed
        }
    }

    static func load(defaults: UserDefaults = .standard) -> ReaderProsodySettings {
        guard let data = defaults.data(forKey: defaultsKey),
              let decoded = try? JSONDecoder().decode(ReaderProsodySettings.self, from: data) else {
            return .natural
        }
        return ReaderProsodySettings(
            sentenceGapSeconds: decoded.sentenceGapSeconds,
            paragraphGapSeconds: decoded.paragraphGapSeconds,
            chapterGapSeconds: decoded.chapterGapSeconds
        )
    }

    func save(defaults: UserDefaults = .standard) {
        if let data = try? JSONEncoder().encode(self) {
            defaults.set(data, forKey: Self.defaultsKey)
        }
    }

    static var preferred: ReaderProsodySettings {
        load(defaults: .standard)
    }

    static func isSleepSpeedRampEnabled(defaults: UserDefaults = .standard) -> Bool {
        if defaults.object(forKey: sleepSpeedRampDefaultsKey) == nil { return true }
        return defaults.bool(forKey: sleepSpeedRampDefaultsKey)
    }
}

// MARK: - Voice & speed precedence resolver

enum LibraryVoiceResolver {
    /// Precedence: explicit clip override -> collection default -> stored clip voice -> fallback.
    static func resolveVoice(
        for clip: LibraryClip,
        collection: LibraryCollection?,
        presetVoices: [VoiceProfile],
        clonedVoices: [VoiceProfile],
        fallback: VoiceProfile = PresetVoices.defaultVoice
    ) -> (voice: VoiceProfile, usedFallback: Bool) {
        func lookup(presetID: String?, voiceID: UUID?, voiceName: String?) -> VoiceProfile? {
            if let presetID,
               let preset = presetVoices.first(where: { $0.presetID == presetID }) {
                return preset
            }
            if let voiceID,
               let cloned = clonedVoices.first(where: { $0.id == voiceID }) {
                return cloned
            }
            if voiceID == nil && presetID == nil,
               let voiceName,
               let match = (presetVoices + clonedVoices).first(where: { $0.name == voiceName }) {
                return match
            }
            return nil
        }

        if clip.hasCustomVoice,
           let custom = lookup(presetID: clip.voicePresetID, voiceID: clip.voiceID, voiceName: clip.voiceName) {
            return (custom, false)
        }
        if let collection,
           (collection.preferredVoicePresetID != nil || collection.preferredVoiceID != nil),
           let collectionVoice = lookup(
               presetID: collection.preferredVoicePresetID,
               voiceID: collection.preferredVoiceID,
               voiceName: collection.preferredVoiceName
           ) {
            return (collectionVoice, false)
        }
        if let stored = lookup(presetID: clip.voicePresetID, voiceID: clip.voiceID, voiceName: clip.voiceName) {
            return (stored, false)
        }
        return (fallback, true)
    }

    /// Precedence: clip preferredRate -> collection preferredRate -> fallback (default 1.0×).
    static func resolveRate(
        for clip: LibraryClip,
        collection: LibraryCollection?,
        fallback: Float = 1.0
    ) -> Float {
        let raw = clip.preferredRate ?? collection?.preferredRate ?? fallback
        if raw.isFinite { return min(4.0, max(0.5, raw)) }
        return fallback.isFinite ? min(4.0, max(0.5, fallback)) : 1.0
    }
}

// MARK: - Durable reader resume state

/// One reader session's resumable position + settings, persisted as a
/// single value so book/session/chapter/sentence/offset/voice/settings
/// can never be half-written. Before this, resume lived in six
/// independent UserDefaults keys (clip, chapter, title, sentence,
/// voice) written one by one: a force-close between writes — or
/// before UserDefaults flushed at all — resumed the wrong
/// chapter/sentence/voice, and intra-sentence offset, second voice,
/// speed/pitch/dialogue/language were not stored at all.
///
/// Storage primitive only: the reader (PR #105) owns *when* to call
/// `ReaderResumeStore.recordSession`/`recordPosition` and how to seek
/// to `sentenceOffsetSeconds`/`characterOffset`; this type owns
/// durability, validation, and rollback.
struct ReaderResumeState: Codable, Equatable, Sendable {
    var sessionID: UUID
    var updatedAt: Date
    /// Library clip/book identity; nil for ad-hoc text (whose text
    /// itself stays in `AppDirectories.lastReaderText`).
    var clipID: UUID?
    /// Chapter `index` identity (not array position); nil for
    /// non-book clips and ad-hoc text.
    var chapterIndex: Int?
    var title: String
    var sentenceIndex: Int
    /// Seconds into `sentenceIndex` (paused/scrubbed position).
    var sentenceOffsetSeconds: Double
    /// Character offset into the chapter/clip text, when the reader
    /// knows it; lets a re-segmented text re-anchor by position.
    var characterOffset: Int
    /// Audio-file position for clip playback resume (seconds).
    var audioPositionSeconds: Double
    /// `VoiceStore.favouriteKey` of the session voice (per-book last
    /// voice when stored under a clip). Nil = no voice recorded.
    var voiceKey: String?
    var secondVoiceKey: String?
    var speed: Double?
    var pitchSemitones: Double?
    var expressivenessRaw: String?
    var dialogue: Bool
    var languageRaw: String?
    /// Hash of the session text/chapter text; a mismatch on relaunch
    /// means the text changed under the saved sentence index.
    var textFingerprint: String?
    var isPaused: Bool
    /// Fields the reader (PR #105) records that this canonical store
    /// previously could not hold, so adopting it is lossless:
    /// session identity for ad-hoc text, sentence count + finished
    /// (validated resume), and playback rate distinct from speed.
    var sessionKey: String?
    var sentenceCount: Int?
    var isFinished: Bool
    var playbackRate: Double?

    init(
        sessionID: UUID = UUID(),
        updatedAt: Date = Date(),
        clipID: UUID? = nil,
        chapterIndex: Int? = nil,
        title: String = "",
        sentenceIndex: Int = 0,
        sentenceOffsetSeconds: Double = 0,
        characterOffset: Int = 0,
        audioPositionSeconds: Double = 0,
        voiceKey: String? = nil,
        secondVoiceKey: String? = nil,
        speed: Double? = nil,
        pitchSemitones: Double? = nil,
        expressivenessRaw: String? = nil,
        dialogue: Bool = false,
        languageRaw: String? = nil,
        textFingerprint: String? = nil,
        isPaused: Bool = true,
        sessionKey: String? = nil,
        sentenceCount: Int? = nil,
        isFinished: Bool = false,
        playbackRate: Double? = nil
    ) {
        self.sessionID = sessionID
        self.updatedAt = updatedAt
        self.clipID = clipID
        self.chapterIndex = chapterIndex.map { min(100_000, max(0, $0)) }
        self.title = String(title.prefix(500))
        self.sentenceIndex = min(1_000_000, max(0, sentenceIndex))
        self.sentenceOffsetSeconds = Self.clampOffset(sentenceOffsetSeconds)
        self.characterOffset = min(50_000_000, max(0, characterOffset))
        self.audioPositionSeconds = Self.clampAudioPosition(audioPositionSeconds)
        self.voiceKey = Self.sanitizedKey(voiceKey)
        self.secondVoiceKey = Self.sanitizedKey(secondVoiceKey)
        self.speed = speed.flatMap { $0.isFinite ? min(4, max(0.25, $0)) : nil }
        self.pitchSemitones = pitchSemitones.flatMap { $0.isFinite ? min(12, max(-12, $0)) : nil }
        self.expressivenessRaw = Self.sanitizedKey(expressivenessRaw)
        self.dialogue = dialogue
        self.languageRaw = Self.sanitizedKey(languageRaw)
        self.textFingerprint = Self.sanitizedKey(textFingerprint)
        self.isPaused = isPaused
        self.sessionKey = Self.sanitizedKey(sessionKey)
        self.sentenceCount = sentenceCount.map { min(1_000_000, max(0, $0)) }
        self.isFinished = isFinished
        self.playbackRate = playbackRate.flatMap {
            $0.isFinite ? min(4, max(0.25, $0)) : nil
        }
    }

    private enum CodingKeys: String, CodingKey {
        case sessionID, updatedAt, clipID, chapterIndex, title
        case sentenceIndex, sentenceOffsetSeconds, characterOffset
        case audioPositionSeconds, voiceKey, secondVoiceKey, speed
        case pitchSemitones, expressivenessRaw, dialogue, languageRaw
        case textFingerprint, isPaused
        case sessionKey, sentenceCount, isFinished, playbackRate
    }

    /// Tolerant decode: every field optional, every number clamped, so
    /// a hand-edited/restored file degrades to a sane position instead
    /// of failing the whole envelope (and losing every book's place).
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            sessionID: (try? container.decodeIfPresent(UUID.self, forKey: .sessionID)) ?? nil ?? UUID(),
            updatedAt: (try? container.decodeIfPresent(Date.self, forKey: .updatedAt)) ?? nil ?? Date(timeIntervalSince1970: 0),
            clipID: (try? container.decodeIfPresent(UUID.self, forKey: .clipID)) ?? nil,
            chapterIndex: (try? container.decodeIfPresent(Int.self, forKey: .chapterIndex)) ?? nil,
            title: (try? container.decodeIfPresent(String.self, forKey: .title)) ?? nil ?? "",
            sentenceIndex: (try? container.decodeIfPresent(Int.self, forKey: .sentenceIndex)) ?? nil ?? 0,
            sentenceOffsetSeconds: (try? container.decodeIfPresent(Double.self, forKey: .sentenceOffsetSeconds)) ?? nil ?? 0,
            characterOffset: (try? container.decodeIfPresent(Int.self, forKey: .characterOffset)) ?? nil ?? 0,
            audioPositionSeconds: (try? container.decodeIfPresent(Double.self, forKey: .audioPositionSeconds)) ?? nil ?? 0,
            voiceKey: (try? container.decodeIfPresent(String.self, forKey: .voiceKey)) ?? nil,
            secondVoiceKey: (try? container.decodeIfPresent(String.self, forKey: .secondVoiceKey)) ?? nil,
            speed: (try? container.decodeIfPresent(Double.self, forKey: .speed)) ?? nil,
            pitchSemitones: (try? container.decodeIfPresent(Double.self, forKey: .pitchSemitones)) ?? nil,
            expressivenessRaw: (try? container.decodeIfPresent(String.self, forKey: .expressivenessRaw)) ?? nil,
            dialogue: (try? container.decodeIfPresent(Bool.self, forKey: .dialogue)) ?? nil ?? false,
            languageRaw: (try? container.decodeIfPresent(String.self, forKey: .languageRaw)) ?? nil,
            textFingerprint: (try? container.decodeIfPresent(String.self, forKey: .textFingerprint)) ?? nil,
            isPaused: (try? container.decodeIfPresent(Bool.self, forKey: .isPaused)) ?? nil ?? true,
            sessionKey: (try? container.decodeIfPresent(String.self, forKey: .sessionKey)) ?? nil,
            sentenceCount: (try? container.decodeIfPresent(Int.self, forKey: .sentenceCount)) ?? nil,
            isFinished: (try? container.decodeIfPresent(Bool.self, forKey: .isFinished)) ?? nil ?? false,
            playbackRate: (try? container.decodeIfPresent(Double.self, forKey: .playbackRate)) ?? nil
        )
    }

    private static func clampOffset(_ value: Double) -> Double {
        value.isFinite ? min(3_600, max(0, value)) : 0
    }

    private static func clampAudioPosition(_ value: Double) -> Double {
        value.isFinite ? min(604_800, max(0, value)) : 0
    }

    private static func sanitizedKey(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else { return nil }
        return String(trimmed.prefix(200))
    }
}

/// Global reader settings defaults (PR #105 globalDefaultSettings),
/// stored as voice keys so a deleted voice resolves to a fallback
/// instead of resurrecting a stale profile.
struct ReaderResumeGlobalSettings: Codable, Equatable, Sendable {
    var voiceKey: String?
    var secondVoiceKey: String?
    var speed: Double?
    var pitchSemitones: Double?
    var expressivenessRaw: String?
    var dialogue: Bool = false
    var playbackRate: Double?
    var updatedAt: Date = Date(timeIntervalSince1970: 0)
}

/// On-disk envelope: schema version + last session + per-book states
/// + global last voice, committed in one atomic write.
struct ReaderResumeEnvelope: Codable, Equatable, Sendable {
    var schemaVersion: Int = ReaderResumeStore.schemaVersion
    var updatedAt: Date = Date(timeIntervalSince1970: 0)
    var globalLastVoiceKey: String?
    var lastSession: ReaderResumeState?
    /// Keyed by clip UUID string. Bounded (see store) so a huge
    /// library cannot grow this file without limit.
    var perBook: [String: ReaderResumeState] = [:]
    /// Keyed by reader sessionKey (ad-hoc text sessions, PR #105).
    /// Bounded like perBook.
    var perSession: [String: ReaderResumeState] = [:]
    var globalSettings: ReaderResumeGlobalSettings?

    private enum CodingKeys: String, CodingKey {
        case schemaVersion, updatedAt, globalLastVoiceKey, lastSession
        case perBook, perSession, globalSettings
    }

    init() {}

    /// Tolerant decode: envelopes written before perSession /
    /// globalSettings existed must still load (synthesized Codable
    /// would throw on the missing keys and brick resume).
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = (try? container.decodeIfPresent(
            Int.self, forKey: .schemaVersion)) ?? nil
            ?? ReaderResumeStore.schemaVersion
        updatedAt = (try? container.decodeIfPresent(
            Date.self, forKey: .updatedAt)) ?? nil
            ?? Date(timeIntervalSince1970: 0)
        globalLastVoiceKey = (try? container.decodeIfPresent(
            String.self, forKey: .globalLastVoiceKey)) ?? nil
        lastSession = (try? container.decodeIfPresent(
            ReaderResumeState.self, forKey: .lastSession)) ?? nil
        perBook = (try? container.decodeIfPresent(
            [String: ReaderResumeState].self, forKey: .perBook)) ?? nil ?? [:]
        perSession = (try? container.decodeIfPresent(
            [String: ReaderResumeState].self, forKey: .perSession)) ?? nil ?? [:]
        globalSettings = (try? container.decodeIfPresent(
            ReaderResumeGlobalSettings.self, forKey: .globalSettings)) ?? nil
    }
}

/// Atomic, rollback-safe persistence for `ReaderResumeEnvelope`.
///
/// - Every mutation reloads the envelope from disk, mutates a copy,
///   saves it through `ResilientJSONStore` (atomic rename, previous
///   valid file rotated to `.bak`, schema sidecar), and only then
///   publishes it in memory. A failed save therefore rolls back:
///   memory and disk keep the previous state, never diverge.
/// - Reload-before-write makes multiple instances (AppState,
///   LibraryStore hooks) safe without a shared singleton.
/// - Corrupt primary recovers from `.bak`; corrupt primary+backup or
///   a future schema version refuses-and-preserves: loads report
///   `loadFailed`, saves throw, the file is never overwritten.
@Observable
@MainActor
final class ReaderResumeStore {
    nonisolated static let schemaVersion = 1
    nonisolated static let maxPerBookStates = 200

    private(set) var envelope = ReaderResumeEnvelope()
    private(set) var loadFailed = false
    private(set) var lastSaveError: String?
    private(set) var recoveryNotice: String?

    @ObservationIgnored private let fileURL: URL
    /// Modification stamps of primary/.bak/schema at last load, so
    /// reads can notice another instance's commit (the visibility
    /// PR #105's shared backing gave) without reloading on every
    /// access or mutating observable state during a view update
    /// when nothing changed on disk.
    @ObservationIgnored private var lastLoadedStamp: [Date?] = []

    init(fileURL: URL = AppDirectories.readerResumeState) {
        self.fileURL = fileURL
        reload()
    }

    var lastSession: ReaderResumeState? {
        reloadIfChanged()
        return envelope.lastSession
    }
    var globalLastVoiceKey: String? {
        reloadIfChanged()
        return envelope.globalLastVoiceKey
    }

    func state(forBook clipID: UUID) -> ReaderResumeState? {
        reloadIfChanged()
        return envelope.perBook[clipID.uuidString]
    }

    func state(forSessionKey sessionKey: String) -> ReaderResumeState? {
        reloadIfChanged()
        return envelope.perSession[Self.normalizedKey(sessionKey)]
    }

    var globalSettings: ReaderResumeGlobalSettings? {
        reloadIfChanged()
        return envelope.globalSettings
    }

    /// Canonical key normalisation (trim + 200-char cap), matching
    /// `ReaderResumeState`'s sanitised session/voice keys, so a
    /// lookup key always matches the stored key.
    nonisolated static func normalizedKey(_ key: String) -> String {
        String(key.trimmingCharacters(in: .whitespacesAndNewlines).prefix(200))
    }

    private func currentStamp() -> [Date?] {
        [fileURL, ResilientJSONStore.backupURL(for: fileURL),
         ResilientJSONStore.schemaURL(for: fileURL)].map { url in
            (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate]
                as? Date
        }
    }

    /// Reloads only when another instance (or a relaunch restore)
    /// changed the file since our last load/commit.
    func reloadIfChanged() {
        if currentStamp() != lastLoadedStamp {
            reload()
        }
    }

    /// Re-reads from disk (relaunch / another instance wrote).
    /// Returns false when the file is corrupt/future-schema and was
    /// preserved untouched.
    @discardableResult
    func reload() -> Bool {
        lastLoadedStamp = currentStamp()
        let result: ResilientJSONStore.LoadResult<ReaderResumeEnvelope> =
            ResilientJSONStore.load(from: fileURL, label: "reader resume state")
        switch result {
        case .missing:
            envelope = ReaderResumeEnvelope()
            loadFailed = false
            return true
        case .loaded(let loaded), .recovered(let loaded, _):
            if case .recovered(_, let notice) = result {
                recoveryNotice = notice
            }
            guard loaded.schemaVersion <= Self.schemaVersion else {
                // Written by a newer build: preserve, never adopt or
                // overwrite with an older envelope.
                loadFailed = true
                lastSaveError = "Reader resume state was written by a newer version of Pocket Reader and was preserved unchanged."
                return false
            }
            envelope = Self.sanitized(loaded)
            loadFailed = false
            return true
        case .failed(let message):
            loadFailed = true
            lastSaveError = message
            return false
        }
    }

    /// Records a full session snapshot as both the last session and
    /// (when it has a clip) that book's state. Synchronous and
    /// atomic: safe to call on every sentence advance, and the state
    /// survives an immediate force-close.
    @discardableResult
    func recordSession(_ state: ReaderResumeState) -> Bool {
        mutate { envelope in
            envelope.lastSession = state
            if let clipID = state.clipID {
                envelope.perBook[clipID.uuidString] = state
            }
            if let sessionKey = state.sessionKey {
                envelope.perSession[sessionKey] = state
            }
        }
    }

    /// Position-only update for the current/last session (and its
    /// book), preserving voice/settings. Hook for the reader's
    /// sentence/offset callbacks (PR #105) and clip position updates.
    @discardableResult
    func recordPosition(
        clipID: UUID?,
        chapterIndex: Int?,
        sentenceIndex: Int,
        sentenceOffsetSeconds: Double? = nil,
        characterOffset: Int? = nil,
        audioPositionSeconds: Double? = nil,
        isPaused: Bool? = nil
    ) -> Bool {
        mutate { envelope in
            // Never inherit another clip's voice/settings/fingerprint:
            // lastSession is a valid base only for its own clip (or
            // for an ad-hoc session when clipID is nil).
            let lastMatches = envelope.lastSession.map {
                clipID == nil ? $0.clipID == nil : $0.clipID == clipID
            } ?? false
            let base = clipID.flatMap { envelope.perBook[$0.uuidString] }
                ?? (lastMatches ? envelope.lastSession : nil)
                ?? ReaderResumeState(clipID: clipID)
            var updated = base
            updated.updatedAt = Date()
            if let clipID { updated.clipID = clipID }
            if let chapterIndex { updated.chapterIndex = min(100_000, max(0, chapterIndex)) }
            updated.sentenceIndex = min(1_000_000, max(0, sentenceIndex))
            // Nil offset = preserve the reader's saved offset; a
            // sentence change resets it unless explicitly supplied.
            if let sentenceOffsetSeconds {
                updated.sentenceOffsetSeconds = sentenceOffsetSeconds.isFinite
                    ? min(3_600, max(0, sentenceOffsetSeconds)) : 0
            } else if updated.sentenceIndex != base.sentenceIndex {
                updated.sentenceOffsetSeconds = 0
            }
            if let characterOffset {
                updated.characterOffset = min(50_000_000, max(0, characterOffset))
            }
            if let audioPositionSeconds {
                updated.audioPositionSeconds = audioPositionSeconds.isFinite
                    ? min(604_800, max(0, audioPositionSeconds)) : 0
            }
            if let isPaused { updated.isPaused = isPaused }
            if let clipID {
                envelope.perBook[clipID.uuidString] = updated
                if envelope.lastSession?.clipID == clipID {
                    envelope.lastSession = updated
                }
            } else {
                envelope.lastSession = updated
            }
            if let sessionKey = updated.sessionKey {
                envelope.perSession[sessionKey] = updated
            }
        }
    }

    /// Per-book voice/settings update without touching position
    /// (reader voice picker / speed change for a book).
    @discardableResult
    func recordBookVoice(clipID: UUID, voiceKey: String?, speed: Double? = nil, languageRaw: String? = nil) -> Bool {
        mutate { envelope in
            var updated = envelope.perBook[clipID.uuidString]
                ?? ReaderResumeState(clipID: clipID)
            updated.updatedAt = Date()
            if let voiceKey {
                let key = Self.normalizedKey(voiceKey)
                updated.voiceKey = key.isEmpty ? nil : key
            }
            if let speed, speed.isFinite { updated.speed = min(4, max(0.25, speed)) }
            if let languageRaw {
                let raw = Self.normalizedKey(languageRaw)
                updated.languageRaw = raw.isEmpty ? nil : raw
            }
            envelope.perBook[clipID.uuidString] = updated
            if envelope.lastSession?.clipID == clipID {
                envelope.lastSession = updated
            }
        }
    }

    /// Global last-selected voice, durable across force-close
    /// (UserDefaults alone may not have flushed).
    @discardableResult
    func recordGlobalVoice(key: String) -> Bool {
        let key = Self.normalizedKey(key)
        guard !key.isEmpty else { return false }
        return mutate { $0.globalLastVoiceKey = key }
    }

    @discardableResult
    func recordGlobalSettings(_ settings: ReaderResumeGlobalSettings) -> Bool {
        mutate { envelope in
            var next = settings
            next.updatedAt = Date()
            envelope.globalSettings = next
            if let voiceKey = settings.voiceKey {
                envelope.globalLastVoiceKey = voiceKey
            }
        }
    }

    @discardableResult
    func clearSession(sessionKey: String) -> Bool {
        let key = Self.normalizedKey(sessionKey)
        return mutate { envelope in
            envelope.perSession.removeValue(forKey: key)
            if envelope.lastSession?.sessionKey == key {
                envelope.lastSession = nil
            }
        }
    }

    @discardableResult
    func clearLastSession(ifClipID clipID: UUID? = nil) -> Bool {
        mutate { envelope in
            if let clipID, envelope.lastSession?.clipID != clipID { return }
            envelope.lastSession = nil
        }
    }

    /// Removes a deleted book's state (and the last session if it
    /// pointed at it) so resume never resurrects a deleted clip.
    @discardableResult
    func clearBook(_ clipID: UUID) -> Bool {
        mutate { envelope in
            envelope.perBook.removeValue(forKey: clipID.uuidString)
            envelope.perSession = envelope.perSession.filter {
                $0.value.clipID != clipID
            }
            if envelope.lastSession?.clipID == clipID {
                envelope.lastSession = nil
            }
        }
    }

    /// Screenshot-seed / reset: removes the file and its backup.
    /// Refuses a future-schema file (I10): reset in an old build
    /// must not destroy a newer build's resume state.
    @discardableResult
    func clearAll() -> Bool {
        guard !ResilientJSONStore.isPreservedFutureSchema(at: fileURL) else {
            loadFailed = true
            lastSaveError = "Reader resume state was written by a newer version of Pocket Reader and was preserved unchanged."
            return false
        }
        envelope = ReaderResumeEnvelope()
        loadFailed = false
        for url in [fileURL, ResilientJSONStore.backupURL(for: fileURL),
                    ResilientJSONStore.schemaURL(for: fileURL)] {
            try? FileManager.default.removeItem(at: url)
        }
        lastLoadedStamp = currentStamp()
        return true
    }

    // MARK: - Private

    @discardableResult
    private func mutate(_ change: (inout ReaderResumeEnvelope) -> Void) -> Bool {
        // Reload first: another instance may have written since our
        // last load; never clobber its per-book/global updates.
        guard reload() else { return false }
        var next = envelope
        change(&next)
        next.schemaVersion = Self.schemaVersion
        next.updatedAt = Date()
        next = Self.sanitized(next)
        do {
            try ResilientJSONStore.save(next, to: fileURL)
        } catch {
            // Rollback: in-memory envelope stays at the last
            // committed state, matching disk.
            lastSaveError = "Reader resume state could not be saved: \(error.localizedDescription)"
            return false
        }
        envelope = next
        lastSaveError = nil
        lastLoadedStamp = currentStamp()
        return true
    }

    private static func sanitized(_ envelope: ReaderResumeEnvelope) -> ReaderResumeEnvelope {
        var result = envelope
        if var global = result.globalSettings {
            global.voiceKey = global.voiceKey.map(normalizedKey)
            if global.voiceKey?.isEmpty == true { global.voiceKey = nil }
            global.secondVoiceKey = global.secondVoiceKey.map(normalizedKey)
            if global.secondVoiceKey?.isEmpty == true { global.secondVoiceKey = nil }
            global.speed = global.speed.flatMap {
                $0.isFinite ? min(4, max(0.25, $0)) : nil
            }
            global.pitchSemitones = global.pitchSemitones.flatMap {
                $0.isFinite ? min(12, max(-12, $0)) : nil
            }
            global.playbackRate = global.playbackRate.flatMap {
                $0.isFinite ? min(4, max(0.25, $0)) : nil
            }
            result.globalSettings = global
        }
        if let key = result.globalLastVoiceKey {
            let normalized = normalizedKey(key)
            result.globalLastVoiceKey = normalized.isEmpty ? nil : normalized
        }
        // Drop entries whose key is not the state's own clip identity.
        result.perBook = result.perBook.filter { key, state in
            state.clipID?.uuidString == key
        }
        result.perSession = result.perSession.filter { key, state in
            state.sessionKey == key
        }
        if result.perSession.count > maxPerBookStates {
            let keep = result.perSession.values
                .sorted { $0.updatedAt > $1.updatedAt }
                .prefix(maxPerBookStates)
            result.perSession = Dictionary(
                uniqueKeysWithValues: keep.compactMap { state in
                    state.sessionKey.map { ($0, state) }
                }
            )
            if let last = result.lastSession, let key = last.sessionKey {
                result.perSession[key] = last
            }
        }
        if result.perBook.count > maxPerBookStates {
            let keep = result.perBook.values
                .sorted { $0.updatedAt > $1.updatedAt }
                .prefix(maxPerBookStates)
            result.perBook = Dictionary(
                uniqueKeysWithValues: keep.compactMap { state in
                    state.clipID.map { ($0.uuidString, state) }
                }
            )
            // The last session's book is never evicted.
            if let last = result.lastSession, let clipID = last.clipID {
                result.perBook[clipID.uuidString] = last
            }
        }
        return result
    }
}

// MARK: - Markdown Notes & Highlights Export

enum ReaderMarkdownExporter {
    private struct Entry {
        let chapterIndex: Int?
        let sentenceIndex: Int
        let kind: String
        let snippet: String
        let note: String?
    }

    /// Builds clean, YAML-free Markdown suitable for Apple Notes, Notion, and Obsidian.
    static func export(
        title: String,
        author: String? = nil,
        sourceURL: String? = nil,
        chapters: [BookChapter]? = nil,
        bookmarks: [ReaderBookmark],
        highlights: [ReaderHighlight],
        exportedAt: Date = Date()
    ) -> String {
        let cleanTitle = singleLine(title)
        var lines: [String] = ["# \(cleanTitle.isEmpty ? "Pocket Reader Notes" : escapeMarkdown(cleanTitle))"]

        var meta: [String] = []
        if let author, !singleLine(author).isEmpty {
            meta.append("Author: \(escapeMarkdown(singleLine(author)))")
        }
        if let sourceURL, !singleLine(sourceURL).isEmpty {
            meta.append("Source: \(escapeMarkdown(singleLine(sourceURL)))")
        }
        let dateFormatter = DateFormatter()
        dateFormatter.dateStyle = .medium
        dateFormatter.timeStyle = .none
        meta.append("Exported: \(dateFormatter.string(from: exportedAt))")
        lines.append("")
        lines.append(meta.joined(separator: " · "))

        if bookmarks.isEmpty && highlights.isEmpty {
            lines.append("")
            lines.append("_No highlights or bookmarks saved yet._")
            return lines.joined(separator: "\n") + "\n"
        }

        var entries: [Entry] = []
        for h in highlights {
            let cleanNote = h.note.trimmingCharacters(in: .whitespacesAndNewlines)
            entries.append(Entry(
                chapterIndex: h.chapterIndex,
                sentenceIndex: h.sentenceIndex,
                kind: "Highlight",
                snippet: h.snippet.trimmingCharacters(in: .whitespacesAndNewlines),
                note: cleanNote.isEmpty ? nil : cleanNote
            ))
        }
        for b in bookmarks {
            let cleanNote = b.note?.trimmingCharacters(in: .whitespacesAndNewlines)
            entries.append(Entry(
                chapterIndex: b.chapterIndex,
                sentenceIndex: b.sentenceIndex,
                kind: "Bookmark",
                snippet: b.snippet.trimmingCharacters(in: .whitespacesAndNewlines),
                note: (cleanNote?.isEmpty == false) ? cleanNote : nil
            ))
        }

        entries.sort { lhs, rhs in
            if lhs.chapterIndex != rhs.chapterIndex {
                return (lhs.chapterIndex ?? -1) < (rhs.chapterIndex ?? -1)
            }
            if lhs.sentenceIndex != rhs.sentenceIndex {
                return lhs.sentenceIndex < rhs.sentenceIndex
            }
            return lhs.kind < rhs.kind
        }

        let hasChapters = entries.contains { $0.chapterIndex != nil }
        if hasChapters {
            let chapterTitleByIndex: [Int: String] = Dictionary(
                (chapters ?? []).map { ($0.index, $0.title) },
                uniquingKeysWith: { first, _ in first }
            )
            var currentChapter: Int? = -999
            for entry in entries {
                if entry.chapterIndex != currentChapter {
                    currentChapter = entry.chapterIndex
                    lines.append("")
                    if let idx = entry.chapterIndex {
                        let fallback = idx >= Int.max ? "Chapter" : "Chapter \(idx + 1)"
                        let chTitle = escapeMarkdown(singleLine(chapterTitleByIndex[idx] ?? fallback))
                        lines.append("## \(chTitle)")
                    } else {
                        lines.append("## General")
                    }
                }
                append(entry, to: &lines)
            }
        } else {
            let hEntries = entries.filter { $0.kind == "Highlight" }
            let bEntries = entries.filter { $0.kind == "Bookmark" }
            if !hEntries.isEmpty {
                lines.append("")
                lines.append("## Highlights")
                for entry in hEntries { append(entry, to: &lines) }
            }
            if !bEntries.isEmpty {
                lines.append("")
                lines.append("## Bookmarks")
                for entry in bEntries { append(entry, to: &lines) }
            }
        }

        return lines.joined(separator: "\n") + "\n"
    }

    /// Collapses newlines so metadata cannot inject Markdown structure.
    private static func singleLine(_ text: String) -> String {
        text.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func escapeMarkdown(_ text: String) -> String {
        var result = ""
        result.reserveCapacity(text.count)
        for char in text {
            switch char {
            case "\\", "`", "*", "_", "[", "]", "<", ">", "#":
                result.append("\\")
                result.append(char)
            default:
                result.append(char)
            }
        }
        return result
    }

    private static func append(_ entry: Entry, to lines: inout [String]) {
        let quoted = entry.snippet
            .components(separatedBy: "\n")
            .map { "> \(escapeMarkdown($0))" }
            .joined(separator: "\n")
        lines.append("")
        let sentenceNumber = entry.sentenceIndex >= Int.max ? entry.sentenceIndex : entry.sentenceIndex + 1
        lines.append("**\(entry.kind)** · Sentence \(sentenceNumber)")
        lines.append(quoted)
        if let note = entry.note, !note.isEmpty {
            lines.append("")
            lines.append("_Note:_ \(escapeMarkdown(singleLine(note)))")
        }
    }
}

// MARK: - Front Matter Detection

enum FrontMatterDetector {
    /// Max character length for a chapter to be considered skippable front matter.
    /// Prevents accidentally skipping real story chapters with unusual titles.
    static let maxCharacterCount = 4_000

    private static let exactTitles: Set<String> = [
        "cover",
        "cover page",
        "title",
        "title page",
        "half title",
        "half-title",
        "copyright",
        "copyright page",
        "copyright notice",
        "dedication",
        "contents",
        "table of contents",
        "toc",
        "acknowledgments",
        "acknowledgements",
        "epigraph",
        "front matter",
        "colophon",
        "isbn",
        "publication info",
        "publication information",
        "credits",
        "also by",
        "about the author",
        "about the publisher",
        "publisher",
        "praise",
        "endorsements",
        "books by the author",
    ]

    private static let protectedPrefixes: [String] = [
        "chapter",
        "ch ",
        "ch.",
        "prologue",
        "epilogue",
        "part ",
        "book ",
        "act ",
    ]

    private static let skippablePrefixes: [String] = [
        "copyright ",
        "table of contents",
        "also by ",
        "books by ",
        "praise for ",
        "acknowledgments ",
        "acknowledgements ",
    ]

    /// Returns true when a chapter title matches common book front matter and
    /// its text length stays within `maxCharacterCount`.
    static func isFrontMatter(title: String, characterCount: Int = 0) -> Bool {
        if characterCount > maxCharacterCount { return false }
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let normalized = trimmed
            .lowercased()
            .replacingOccurrences(of: #"[:"'’“”()\[\]{}.,—–\-]+"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
        guard !normalized.isEmpty else { return false }
        if protectedPrefixes.contains(where: { normalized.hasPrefix($0) }) {
            return false
        }
        if exactTitles.contains(normalized) {
            return true
        }
        return skippablePrefixes.contains(where: { normalized.hasPrefix($0) })
    }

    /// Splits chapters into `(queueable, skippedFrontMatter)`. If every chapter
    /// would be skipped, falls back to queueing all chapters so an explicit
    /// Download action never silently does nothing.
    static func partition(
        chapters: [BookChapter],
        skipFrontMatter: Bool
    ) -> (queueable: [BookChapter], skipped: [BookChapter]) {
        guard skipFrontMatter else { return (chapters, []) }
        var queueable: [BookChapter] = []
        var skipped: [BookChapter] = []
        // Only *leading* chapters are front matter: a matching title
        // later in the book (e.g. "About the Author" as content, or a
        // chapter literally called "Contents") is real reading matter.
        var stillLeading = true
        for chapter in chapters {
            if stillLeading, isFrontMatter(title: chapter.title, characterCount: chapter.characterCount) {
                skipped.append(chapter)
            } else {
                stillLeading = false
                queueable.append(chapter)
            }
        }
        if queueable.isEmpty {
            return (chapters, [])
        }
        return (queueable, skipped)
    }
}

// MARK: - Smart Rewind Policy

enum SmartRewindPolicy {
    static let pauseThresholdSeconds: TimeInterval = 120
    static let defaultRewindSeconds: TimeInterval = 4

    /// Returns how many seconds to step back when resuming after a pause.
    /// Zero if the pause was shorter than `pauseThresholdSeconds` or at the start.
    static func rewindSeconds(
        pausedDuration: TimeInterval,
        currentPosition: TimeInterval,
        threshold: TimeInterval = pauseThresholdSeconds,
        amount: TimeInterval = defaultRewindSeconds
    ) -> TimeInterval {
        guard pausedDuration >= threshold, currentPosition > 1.0 else { return 0 }
        return min(amount, currentPosition)
    }
}

// MARK: - PR #105 player-facing resume API (canonical-backed)
//
// PR #105 shipped its own durable resume store
// (its own Documents resume file, whole-archive shared backing,
// exact `VoiceProfile` snapshots). Main's canonical store above
// (reader-resume-state.json envelope via `ResilientJSONStore`:
// atomic rename, `.bak` rotation, schema sidecar, reload-before-
// write, rollback, per-book + per-session + global last voice) is
// the single source of truth, so the duplicate store and its
// archive type are rejected — there is exactly one resume file,
// one commit path, and no second writer to diverge.
//
// What survives from PR #105 is its player-facing API, adapted to
// the canonical model: `LiveReaderPlayer` still snapshots a
// `ReaderResumeRecord` on every sentence change/seek/pause/
// settings/rate change/backgrounding and calls `save(_:)`, the
// reader/Speak still read `record(for:)`/`lastRecord`/
// `globalDefaultSettings`, and validated-position / resolved-
// settings invalidation semantics are unchanged. The one model
// change is voices: settings carry canonical voice *keys*
// (`presetID ?? id.uuidString`, the key every other surface uses)
// instead of embedded profiles, so a deleted clone/preset
// resolves to nil (caller fallback) instead of resurrecting a
// stale profile — main's invariant. Every adapter write is a
// single canonical `mutate` commit: last session, per-session,
// per-book and global default can never be half-written, and a
// failed save rolls back memory and disk together.

/// Exact generation settings of a reader session, as voice keys +
/// controls, persisted inside the canonical envelope so a relaunch
/// restores the same voice(s) and controls instead of falling back
/// to the global Speak voice / clip voice / defaults.
struct ReaderResumeSettings: Codable, Equatable {
    var voiceKey: String
    var secondVoiceKey: String
    var speed: Double
    var pitchSemitones: Double
    var expressivenessRaw: String
    var dialogue: Bool
    var playbackRate: Double

    /// Canonical voice identity: preset ID for presets (their UUIDs
    /// are rebuilt each launch), profile UUID for clones.
    static func voiceKey(for voice: VoiceProfile) -> String {
        // Clone/designed voices key by UUID even with a seed presetID,
        // else resume resolves the seed preset instead of the clone.
        VoiceStore.favouriteKey(for: voice)
    }

    init(settings: LiveReaderSettings, playbackRate: Float) {
        voiceKey = Self.voiceKey(for: settings.voice)
        secondVoiceKey = Self.voiceKey(for: settings.secondVoice)
        speed = settings.controls.speed
        pitchSemitones = settings.controls.pitchSemitones
        expressivenessRaw = settings.expressiveness.rawValue
        dialogue = settings.dialogue
        self.playbackRate = Double(playbackRate)
    }

    init(
        voice: VoiceProfile,
        secondVoice: VoiceProfile,
        speed: Double = 1,
        pitchSemitones: Double = 0,
        expressivenessRaw: String = TTSEngine.Expressiveness.natural.rawValue,
        dialogue: Bool = false,
        playbackRate: Double = 1
    ) {
        self.init(
            voiceKey: Self.voiceKey(for: voice),
            secondVoiceKey: Self.voiceKey(for: secondVoice),
            speed: speed,
            pitchSemitones: pitchSemitones,
            expressivenessRaw: expressivenessRaw,
            dialogue: dialogue,
            playbackRate: playbackRate
        )
    }

    init(
        voiceKey: String,
        secondVoiceKey: String,
        speed: Double = 1,
        pitchSemitones: Double = 0,
        expressivenessRaw: String = TTSEngine.Expressiveness.natural.rawValue,
        dialogue: Bool = false,
        playbackRate: Double = 1
    ) {
        self.voiceKey = voiceKey
        self.secondVoiceKey = secondVoiceKey
        self.speed = speed
        self.pitchSemitones = pitchSemitones
        self.expressivenessRaw = expressivenessRaw
        self.dialogue = dialogue
        self.playbackRate = playbackRate
    }

    private enum CodingKeys: String, CodingKey {
        case voiceKey, secondVoiceKey, speed, pitchSemitones
        case expressivenessRaw, dialogue, playbackRate
        // Legacy PR #105 embedded profiles, decode-only: only the
        // identity (presetID / UUID) is recovered, as a key.
        case voice, secondVoice
    }

    private struct LegacyVoiceIdentity: Decodable {
        var id: UUID?
        var presetID: String?
        var key: String? { presetID ?? id?.uuidString }
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let legacyVoice = (try? container.decodeIfPresent(
            LegacyVoiceIdentity.self, forKey: .voice)) ?? nil
        let legacySecond = (try? container.decodeIfPresent(
            LegacyVoiceIdentity.self, forKey: .secondVoice)) ?? nil
        voiceKey = (try? container.decodeIfPresent(String.self, forKey: .voiceKey))
            ?? nil ?? legacyVoice?.key ?? ""
        secondVoiceKey = (try? container.decodeIfPresent(String.self, forKey: .secondVoiceKey))
            ?? nil ?? legacySecond?.key ?? voiceKey
        speed = (try? container.decodeIfPresent(Double.self, forKey: .speed)) ?? nil ?? 1
        pitchSemitones = (try? container.decodeIfPresent(
            Double.self, forKey: .pitchSemitones)) ?? nil ?? 0
        expressivenessRaw = (try? container.decodeIfPresent(
            String.self, forKey: .expressivenessRaw)) ?? nil
            ?? TTSEngine.Expressiveness.natural.rawValue
        dialogue = (try? container.decodeIfPresent(Bool.self, forKey: .dialogue)) ?? nil ?? false
        playbackRate = (try? container.decodeIfPresent(
            Double.self, forKey: .playbackRate)) ?? nil ?? 1
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(voiceKey, forKey: .voiceKey)
        try container.encode(secondVoiceKey, forKey: .secondVoiceKey)
        try container.encode(speed, forKey: .speed)
        try container.encode(pitchSemitones, forKey: .pitchSemitones)
        try container.encode(expressivenessRaw, forKey: .expressivenessRaw)
        try container.encode(dialogue, forKey: .dialogue)
        try container.encode(playbackRate, forKey: .playbackRate)
    }

    /// Resolves the persisted voice keys against the voices that
    /// still exist. Returns nil when either voice is gone (deleted
    /// clone, removed preset) so the caller falls back instead of
    /// trying to synthesise with missing voice data. Presets
    /// resolve to the catalogue entry; clones resolve to the live
    /// profile with the same ID, which carries the current
    /// reference/recipe files.
    func resolvedSettings(
        presetVoices: [VoiceProfile],
        clonedVoices: [VoiceProfile]
    ) -> (settings: LiveReaderSettings, playbackRate: Float)? {
        func resolve(_ key: String) -> VoiceProfile? {
            let key = ReaderResumeStore.normalizedKey(key)
            guard !key.isEmpty else { return nil }
            if let preset = presetVoices.first(where: { $0.presetID == key }) {
                return preset
            }
            return clonedVoices.first {
                $0.id.uuidString.caseInsensitiveCompare(key) == .orderedSame
            }
        }
        guard let resolvedVoice = resolve(voiceKey),
              let resolvedSecond = resolve(secondVoiceKey) else { return nil }
        let settings = LiveReaderSettings(
            voice: resolvedVoice,
            secondVoice: resolvedSecond,
            controls: VoiceControls(
                speed: speed.isFinite ? min(2.0, max(0.5, speed)) : 1,
                pitchSemitones: pitchSemitones.isFinite
                    ? min(6.0, max(-6.0, pitchSemitones)) : 0
            ),
            expressiveness: TTSEngine.Expressiveness(rawValue: expressivenessRaw) ?? .natural,
            dialogue: dialogue
        )
        let rate = playbackRate.isFinite
            ? Float(min(4.0, max(0.5, playbackRate))) : 1.0
        return (settings, rate)
    }
}

/// One book/session's last played position + exact settings: the
/// player-facing snapshot, stored as a canonical
/// `ReaderResumeState` (sessionKey/per-book/last-session) in the
/// envelope. `textHash` maps to the state's `textFingerprint`,
/// `offsetSeconds` to `sentenceOffsetSeconds`, `finished` to
/// `isFinished`.
struct ReaderResumeRecord: Codable, Equatable {
    var version: Int = 1
    /// `GenerationStorage.liveReaderIdentity(clipID:chapterIndex:text:)`
    /// — clip+chapter for books, clip for library items, text hash
    /// for ad-hoc documents. Stable across relaunches.
    var sessionKey: String
    var clipID: UUID?
    var chapterIndex: Int?
    var title: String
    /// Hash of the exact session text the position belongs to.
    var textHash: String
    var sentenceCount: Int
    var sentenceIndex: Int
    /// Seconds into `sentenceIndex` when last persisted.
    var offsetSeconds: Double
    var finished: Bool
    var settings: ReaderResumeSettings
    var updatedAt: Date

    private enum CodingKeys: String, CodingKey {
        case version, sessionKey, clipID, chapterIndex, title, textHash
        case sentenceCount, sentenceIndex, offsetSeconds, finished
        case settings, updatedAt
    }

    init(
        sessionKey: String,
        clipID: UUID?,
        chapterIndex: Int?,
        title: String,
        textHash: String,
        sentenceCount: Int,
        sentenceIndex: Int,
        offsetSeconds: Double,
        finished: Bool,
        settings: ReaderResumeSettings,
        updatedAt: Date = Date()
    ) {
        self.sessionKey = sessionKey
        self.clipID = clipID
        self.chapterIndex = chapterIndex
        self.title = title
        self.textHash = textHash
        self.sentenceCount = sentenceCount
        self.sentenceIndex = sentenceIndex
        self.offsetSeconds = offsetSeconds
        self.finished = finished
        self.settings = settings
        self.updatedAt = updatedAt
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        version = (try? container.decodeIfPresent(Int.self, forKey: .version)) ?? nil ?? 1
        sessionKey = try container.decode(String.self, forKey: .sessionKey)
        clipID = try container.decodeIfPresent(UUID.self, forKey: .clipID)
        chapterIndex = try container.decodeIfPresent(Int.self, forKey: .chapterIndex)
        title = (try? container.decodeIfPresent(String.self, forKey: .title)) ?? nil ?? ""
        textHash = try container.decode(String.self, forKey: .textHash)
        sentenceCount = (try? container.decodeIfPresent(Int.self, forKey: .sentenceCount)) ?? nil ?? 0
        sentenceIndex = (try? container.decodeIfPresent(Int.self, forKey: .sentenceIndex)) ?? nil ?? 0
        offsetSeconds = (try? container.decodeIfPresent(Double.self, forKey: .offsetSeconds)) ?? nil ?? 0
        finished = (try? container.decodeIfPresent(Bool.self, forKey: .finished)) ?? nil ?? false
        settings = try container.decode(ReaderResumeSettings.self, forKey: .settings)
        updatedAt = (try? container.decodeIfPresent(Date.self, forKey: .updatedAt)) ?? nil
            ?? Date(timeIntervalSince1970: 0)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(version, forKey: .version)
        try container.encode(sessionKey, forKey: .sessionKey)
        try container.encodeIfPresent(clipID, forKey: .clipID)
        try container.encodeIfPresent(chapterIndex, forKey: .chapterIndex)
        try container.encode(title, forKey: .title)
        try container.encode(textHash, forKey: .textHash)
        try container.encode(sentenceCount, forKey: .sentenceCount)
        try container.encode(sentenceIndex, forKey: .sentenceIndex)
        try container.encode(offsetSeconds, forKey: .offsetSeconds)
        try container.encode(finished, forKey: .finished)
        try container.encode(settings, forKey: .settings)
        try container.encode(updatedAt, forKey: .updatedAt)
    }

    /// The resumable position for the text about to be opened, or
    /// nil when it must not be applied: the session finished, the
    /// text changed since the position was saved (edited clip,
    /// re-OCR'd chapter — sentence indices would point at the
    /// wrong lines), or the sentence split changed. Settings are
    /// validated separately and may still apply when this is nil.
    func validatedPosition(
        textHash: String,
        sentenceCount: Int
    ) -> (sentenceIndex: Int, offsetSeconds: Double)? {
        guard !finished,
              self.textHash == textHash,
              self.sentenceCount == sentenceCount,
              sentenceCount > 0 else { return nil }
        let sentence = min(max(0, sentenceIndex), sentenceCount - 1)
        let offset = offsetSeconds.isFinite ? max(0, offsetSeconds) : 0
        return (sentence, offset)
    }
}

extension ReaderResumeStore {
    /// PR #105 bound name; the canonical bound is per-book and
    /// per-session alike (oldest evicted, last session kept).
    static var maxRecords: Int { maxPerBookStates }

    var hasLoadError: Bool {
        reloadIfChanged()
        return loadFailed
    }

    func record(for sessionKey: String) -> ReaderResumeRecord? {
        reloadIfChanged()
        let key = Self.normalizedKey(sessionKey)
        guard !key.isEmpty else { return nil }
        if let state = envelope.perSession[key] {
            return Self.record(from: state)
        }
        if let last = envelope.lastSession, last.sessionKey == key {
            return Self.record(from: last)
        }
        return nil
    }

    var lastRecord: ReaderResumeRecord? {
        reloadIfChanged()
        guard let last = envelope.lastSession else { return nil }
        return Self.record(from: last)
    }

    /// Last voice/settings used in any reader session — the global
    /// default a new session (or Speak) starts from. Nil when no
    /// global settings (or no voice) were ever recorded: a
    /// voice-less default must not override Speak's own voice.
    var globalDefaultSettings: ReaderResumeSettings? {
        reloadIfChanged()
        guard let global = envelope.globalSettings,
              let voiceKey = global.voiceKey, !voiceKey.isEmpty
        else { return nil }
        return Self.settings(from: global)
    }

    /// When the global default last changed, so Speak can tell a
    /// newer reader voice from one it already applied (and from a
    /// voice the user then changed explicitly in Speak).
    var globalDefaultUpdatedAt: Date? {
        reloadIfChanged()
        guard let updatedAt = envelope.globalSettings?.updatedAt,
              updatedAt.timeIntervalSince1970 > 0
        else { return nil }
        return updatedAt
    }

    /// Saves a session record and, by default, promotes its exact
    /// settings to the global last-used default — last session,
    /// per-session, per-book, global settings and global last
    /// voice in one atomic canonical commit. Canonical-only fields
    /// a record cannot carry (character/audio offsets, language,
    /// paused, session identity) are preserved from the existing
    /// state for this session/book.
    @discardableResult
    func save(_ record: ReaderResumeRecord, makeGlobalDefault: Bool = true) -> Bool {
        let key = Self.normalizedKey(record.sessionKey)
        guard !key.isEmpty else { return false }
        return mutate { envelope in
            let base = envelope.perSession[key]
                ?? record.clipID.flatMap { envelope.perBook[$0.uuidString] }
                ?? (envelope.lastSession?.sessionKey == key
                    ? envelope.lastSession : nil)
            let state = Self.state(from: record, preserving: base)
            envelope.lastSession = state
            envelope.perSession[key] = state
            if let clipID = state.clipID {
                envelope.perBook[clipID.uuidString] = state
            }
            if makeGlobalDefault {
                envelope.globalSettings = Self.globalSettings(
                    from: record.settings, updatedAt: record.updatedAt)
                envelope.globalLastVoiceKey = state.voiceKey
            }
        }
    }

    @discardableResult
    func saveGlobalDefault(_ settings: ReaderResumeSettings) -> Bool {
        guard !Self.normalizedKey(settings.voiceKey).isEmpty else { return false }
        return mutate { envelope in
            envelope.globalSettings = Self.globalSettings(
                from: settings, updatedAt: Date())
            envelope.globalLastVoiceKey = Self.normalizedKey(settings.voiceKey)
        }
    }

    /// Replaces a session's exact settings while preserving its
    /// saved position (explicit Speak voice/settings intent for a
    /// document that already has a resume record). No-op when the
    /// session has no record yet. One commit: the position read
    /// and the settings write cannot straddle another instance's
    /// position update, because `mutate` reloads first.
    @discardableResult
    func updateSettings(
        sessionKey: String,
        settings: ReaderResumeSettings,
        makeGlobalDefault: Bool = true
    ) -> Bool {
        let key = Self.normalizedKey(sessionKey)
        guard !key.isEmpty, record(for: key) != nil else { return false }
        var found = false
        let saved = mutate { envelope in
            guard var state = envelope.perSession[key]
                ?? (envelope.lastSession?.sessionKey == key
                    ? envelope.lastSession : nil)
            else { return }
            found = true
            Self.apply(settings, to: &state)
            state.updatedAt = Date()
            envelope.perSession[key] = state
            envelope.lastSession = state
            if let clipID = state.clipID {
                envelope.perBook[clipID.uuidString] = state
            }
            if makeGlobalDefault {
                envelope.globalSettings = Self.globalSettings(
                    from: settings, updatedAt: state.updatedAt)
                envelope.globalLastVoiceKey = state.voiceKey
            }
        }
        return found && saved
    }

    /// Drops one session's record (and the last-session pointer if
    /// it named it); the per-book state and global default stand,
    /// as in PR #105.
    func clear(sessionKey: String) {
        _ = clearSession(sessionKey: Self.normalizedKey(sessionKey))
    }

    /// PR #105 simulated a relaunch by dropping its shared backing.
    /// The canonical store has no shared backing to drop — a new
    /// instance reads the envelope from disk and every write
    /// reloads first — so this is a deliberate no-op kept for
    /// call-site compatibility.
    static func resetSharedBackingForTesting(fileURL: URL) {}

    // MARK: - Record <-> canonical state mapping

    private static func optionalKey(_ key: String) -> String? {
        let normalized = normalizedKey(key)
        return normalized.isEmpty ? nil : normalized
    }

    private static func record(from state: ReaderResumeState) -> ReaderResumeRecord? {
        // A canonical last session recorded without a session key
        // (book-only writers) still surfaces as the last record,
        // keyed by its clip; `validatedPosition` stays nil for it
        // (no fingerprint/count), so only its settings/position
        // display can be used, never a blind seek.
        guard let key = state.sessionKey ?? state.clipID?.uuidString
        else { return nil }
        return ReaderResumeRecord(
            sessionKey: key,
            clipID: state.clipID,
            chapterIndex: state.chapterIndex,
            title: state.title,
            textHash: state.textFingerprint ?? "",
            sentenceCount: state.sentenceCount ?? 0,
            sentenceIndex: state.sentenceIndex,
            offsetSeconds: state.sentenceOffsetSeconds,
            finished: state.isFinished,
            settings: ReaderResumeSettings(
                voiceKey: state.voiceKey ?? "",
                secondVoiceKey: state.secondVoiceKey ?? state.voiceKey ?? "",
                speed: state.speed ?? 1,
                pitchSemitones: state.pitchSemitones ?? 0,
                expressivenessRaw: state.expressivenessRaw
                    ?? TTSEngine.Expressiveness.natural.rawValue,
                dialogue: state.dialogue,
                playbackRate: state.playbackRate ?? 1
            ),
            updatedAt: state.updatedAt
        )
    }

    private static func state(
        from record: ReaderResumeRecord,
        preserving base: ReaderResumeState?
    ) -> ReaderResumeState {
        ReaderResumeState(
            sessionID: base?.sessionID ?? UUID(),
            updatedAt: record.updatedAt,
            clipID: record.clipID,
            chapterIndex: record.chapterIndex,
            title: record.title,
            sentenceIndex: record.sentenceIndex,
            sentenceOffsetSeconds: record.offsetSeconds,
            characterOffset: base?.characterOffset ?? 0,
            audioPositionSeconds: base?.audioPositionSeconds ?? 0,
            voiceKey: normalizedKey(record.settings.voiceKey),
            secondVoiceKey: normalizedKey(record.settings.secondVoiceKey),
            speed: record.settings.speed,
            pitchSemitones: record.settings.pitchSemitones,
            expressivenessRaw: record.settings.expressivenessRaw,
            dialogue: record.settings.dialogue,
            languageRaw: base?.languageRaw,
            textFingerprint: record.textHash,
            isPaused: base?.isPaused ?? true,
            sessionKey: normalizedKey(record.sessionKey),
            sentenceCount: record.sentenceCount,
            isFinished: record.finished,
            playbackRate: record.settings.playbackRate
        )
    }

    private static func apply(
        _ settings: ReaderResumeSettings,
        to state: inout ReaderResumeState
    ) {
        state.voiceKey = Self.optionalKey(settings.voiceKey)
        state.secondVoiceKey = Self.optionalKey(settings.secondVoiceKey)
        state.speed = settings.speed.isFinite
            ? min(4, max(0.25, settings.speed)) : nil
        state.pitchSemitones = settings.pitchSemitones.isFinite
            ? min(12, max(-12, settings.pitchSemitones)) : nil
        state.expressivenessRaw = Self.optionalKey(settings.expressivenessRaw)
        state.dialogue = settings.dialogue
        state.playbackRate = settings.playbackRate.isFinite
            ? min(4, max(0.25, settings.playbackRate)) : nil
    }

    private static func settings(
        from global: ReaderResumeGlobalSettings
    ) -> ReaderResumeSettings {
        ReaderResumeSettings(
            voiceKey: global.voiceKey ?? "",
            secondVoiceKey: global.secondVoiceKey ?? global.voiceKey ?? "",
            speed: global.speed ?? 1,
            pitchSemitones: global.pitchSemitones ?? 0,
            expressivenessRaw: global.expressivenessRaw
                ?? TTSEngine.Expressiveness.natural.rawValue,
            dialogue: global.dialogue,
            playbackRate: global.playbackRate ?? 1
        )
    }

    private static func globalSettings(
        from settings: ReaderResumeSettings,
        updatedAt: Date
    ) -> ReaderResumeGlobalSettings {
        ReaderResumeGlobalSettings(
            voiceKey: optionalKey(settings.voiceKey),
            secondVoiceKey: optionalKey(settings.secondVoiceKey),
            speed: settings.speed.isFinite
                ? min(4, max(0.25, settings.speed)) : nil,
            pitchSemitones: settings.pitchSemitones.isFinite
                ? min(12, max(-12, settings.pitchSemitones)) : nil,
            expressivenessRaw: optionalKey(settings.expressivenessRaw),
            dialogue: settings.dialogue,
            playbackRate: settings.playbackRate.isFinite
                ? min(4, max(0.25, settings.playbackRate)) : nil,
            updatedAt: updatedAt
        )
    }
}
