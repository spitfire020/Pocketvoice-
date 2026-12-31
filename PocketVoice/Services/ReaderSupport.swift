import CoreText
import Foundation
import Observation
import SwiftUI

enum ReaderFontRegistrar {
    static func registerBundledFonts() {
        let candidates = [
            Bundle.main.url(forResource: "OpenDyslexic-Regular", withExtension: "otf"),
            Bundle.main.url(forResource: "OpenDyslexic-Regular", withExtension: "otf", subdirectory: "Fonts"),
            Bundle.main.url(forResource: "OpenDyslexic-Regular", withExtension: "otf", subdirectory: "Resources/Fonts")
        ].compactMap { $0 }
        for url in candidates {
            CTFontManagerRegisterFontsForURL(url as CFURL, .process, nil)
        }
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
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(fontSize, forKey: .fontSize)
        try container.encode(lineSpacingFactor, forKey: .lineSpacingFactor)
        try container.encode(fontDesign, forKey: .fontDesign)
        try container.encode(theme, forKey: .theme)
        try container.encode(highlightMode, forKey: .highlightMode)
        try container.encode(dimPlayedSentences, forKey: .dimPlayedSentences)
        try container.encode(sideMargin, forKey: .sideMargin)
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
    /// All case/diacritic-insensitive occurrences of `query`, in reading
    /// order. A query shorter than one non-space character matches nothing.
    static func matches(query: String, sentences: [String]) -> [ReaderSearchMatch] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return [] }
        var out: [ReaderSearchMatch] = []
        for (sentenceIndex, sentence) in sentences.enumerated() {
            var searchRange = sentence.startIndex..<sentence.endIndex
            while let found = sentence.range(
                of: needle,
                options: [.caseInsensitive, .diacriticInsensitive],
                range: searchRange
            ) {
                out.append(ReaderSearchMatch(
                    id: out.count,
                    sentenceIndex: sentenceIndex,
                    startOffset: sentence.distance(from: sentence.startIndex, to: found.lowerBound),
                    endOffset: sentence.distance(from: sentence.startIndex, to: found.upperBound),
                    snippet: sentence
                ))
                // Advance past this match; guard against zero-width matches.
                let next = found.upperBound > found.lowerBound
                    ? found.upperBound
                    : sentence.index(after: found.lowerBound)
                guard next < sentence.endIndex else { break }
                searchRange = next..<sentence.endIndex
            }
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
            let local = matches(query: query, sentences: chapter.sentences)
            for match in local {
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
        var chapters: [ReaderChapter] = []
        var seenSentenceIndices = Set<Int>()
        var searchStart = 0
        var charOffset = 0
        let totalChars = max(1, text.count)

        for rawLine in text.components(separatedBy: .newlines) {
            defer { charOffset += rawLine.count + 1 }
            guard let title = headingTitle(in: rawLine) else { continue }
            let normalizedTitle = normalize(title)
            guard !normalizedTitle.isEmpty else { continue }
            let exactPredicate: (String) -> Bool = {
                $0 == normalizedTitle || $0.hasPrefix(normalizedTitle + " ")
                    || $0.hasPrefix(normalizedTitle + ".")
                    || $0.hasPrefix(normalizedTitle + ":")
            }
            let sentenceIndex: Int
            if searchStart < normalizedSentences.count,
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
}

/// A highlighted sentence with an optional reader note.
struct ReaderHighlight: Identifiable, Codable, Equatable {
    var id: UUID = UUID()
    var sentenceIndex: Int
    var snippet: String
    var note: String = ""
    var createdAt: Date = Date()
    var chapterIndex: Int? = nil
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
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return }
        do {
            let data = try Data(contentsOf: fileURL)
            bookmarksByDocument = try JSONDecoder()
                .decode([String: [ReaderBookmark]].self, from: data)
            loadFailed = false
        } catch {
            loadFailed = true
            errorMessage = "Bookmarks could not be loaded: \(error.localizedDescription)"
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
            try JSONEncoder().encode(bookmarksByDocument)
                .write(to: fileURL, options: .atomic)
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

    /// Matches `LiveReaderView.documentID` for library clips and multi-chapter books.
    nonisolated static func documentID(for clip: LibraryClip) -> String {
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
        if FileManager.default.fileExists(atPath: fileURL.path) {
            let backup = fileURL.appendingPathExtension("corrupt-\(Int(Date().timeIntervalSince1970))")
            try? FileManager.default.moveItem(at: fileURL, to: backup)
        }
        bookmarksByDocument = [:]
        loadFailed = false
        errorMessage = nil
        backing.save()
    }
}

/// Shared backing for `ReaderHighlightStore`, same rationale as
/// `ReaderBookmarkBacking`: one in-memory copy per file across all
/// store instances.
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
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return }
        do {
            let data = try Data(contentsOf: fileURL)
            highlightsByDocument = try JSONDecoder()
                .decode([String: [ReaderHighlight]].self, from: data)
            loadFailed = false
        } catch {
            loadFailed = true
            errorMessage = "Highlights could not be loaded: \(error.localizedDescription)"
        }
    }

    @discardableResult
    func save() -> Bool {
        if loadFailed {
            errorMessage = "Highlights could not be saved because the existing file is unreadable."
            return false
        }
        do {
            try JSONEncoder().encode(highlightsByDocument)
                .write(to: fileURL, options: .atomic)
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
    /// `errorMessage` explains why.
    @discardableResult
    func upsert(
        documentID: String,
        sentenceIndex: Int,
        snippet: String,
        note: String,
        chapterIndex: Int? = nil
    ) -> ReaderHighlight {
        let previous = highlightsByDocument
        var list = highlightsByDocument[documentID] ?? []
        let result: ReaderHighlight
        if let idx = list.firstIndex(where: {
            $0.sentenceIndex == sentenceIndex && $0.chapterIndex == chapterIndex
        }) {
            list[idx].note = note
            list[idx].snippet = String(snippet.prefix(140))
            highlightsByDocument[documentID] = list
            result = list[idx]
        } else {
            let created = ReaderHighlight(
                sentenceIndex: sentenceIndex,
                snippet: String(snippet.prefix(140)),
                note: note,
                chapterIndex: chapterIndex
            )
            list.append(created)
            highlightsByDocument[documentID] = list
            result = created
        }
        if !backing.save() {
            highlightsByDocument = previous
        }
        return result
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
        self.sentenceGapSeconds = min(0.8, max(0.0, sentenceGapSeconds))
        self.paragraphGapSeconds = min(1.5, max(0.15, paragraphGapSeconds))
        self.chapterGapSeconds = min(2.5, max(0.5, chapterGapSeconds))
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
        return raw.isFinite ? min(4.0, max(0.5, raw)) : fallback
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
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        var lines: [String] = ["# \(cleanTitle.isEmpty ? "Pocket Reader Notes" : cleanTitle)"]

        var meta: [String] = []
        if let author = author?.trimmingCharacters(in: .whitespacesAndNewlines), !author.isEmpty {
            meta.append("Author: \(author)")
        }
        if let sourceURL = sourceURL?.trimmingCharacters(in: .whitespacesAndNewlines), !sourceURL.isEmpty {
            meta.append("Source: \(sourceURL)")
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
                        let chTitle = escapeMarkdown(chapterTitleByIndex[idx] ?? "Chapter \(idx + 1)")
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
        lines.append("**\(entry.kind)** · Sentence \(entry.sentenceIndex + 1)")
        lines.append(quoted)
        if let note = entry.note, !note.isEmpty {
            lines.append("")
            lines.append("_Note:_ \(escapeMarkdown(note))")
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
        for chapter in chapters {
            if isFrontMatter(title: chapter.title, characterCount: chapter.characterCount) {
                skipped.append(chapter)
            } else {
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


// MARK: - Durable reader resume (position + exact voice/settings)
//
// Force-close safety net for the live reader. The previous resume
// path only kept (clip, chapter, sentence, global Speak voice key)
// in UserDefaults, written from `LiveReaderView.onChange` — so a
// voice/settings change made inside the reader (which updates the
// reader session, not the global Speak voice) was lost, the exact
// controls/second voice/playback rate were rebuilt as defaults,
// sentence advances while the reader was minimised/backgrounded
// were never saved, and chapter progress saves are throttled/
// debounced in the library store. This store is written by
// `LiveReaderPlayer` itself on every sentence change, seek, pause,
// settings/rate change and backgrounding, to an atomically-replaced
// JSON file (fsync'd), keyed per book/session, plus a global
// last-used default for brand-new sessions.
//
// NOTE (PR #108 overlap): this section is purely additive — no
// existing ReaderSupport API is changed — so it should merge
// cleanly alongside that PR's bookmark/highlight/search changes.

/// Exact generation settings of a reader session, persisted so a
/// relaunch restores the same voice(s) and controls instead of
/// falling back to the global Speak voice / clip voice / defaults.
struct ReaderResumeSettings: Codable, Equatable {
    var voice: VoiceProfile
    var secondVoice: VoiceProfile
    var speed: Double
    var pitchSemitones: Double
    var expressivenessRaw: String
    var dialogue: Bool
    var playbackRate: Double

    init(settings: LiveReaderSettings, playbackRate: Float) {
        voice = settings.voice
        secondVoice = settings.secondVoice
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
        self.voice = voice
        self.secondVoice = secondVoice
        self.speed = speed
        self.pitchSemitones = pitchSemitones
        self.expressivenessRaw = expressivenessRaw
        self.dialogue = dialogue
        self.playbackRate = playbackRate
    }

    private enum CodingKeys: String, CodingKey {
        case voice, secondVoice, speed, pitchSemitones
        case expressivenessRaw, dialogue, playbackRate
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        voice = try container.decode(VoiceProfile.self, forKey: .voice)
        secondVoice = (try? container.decodeIfPresent(VoiceProfile.self, forKey: .secondVoice)) ?? voice
        speed = (try? container.decodeIfPresent(Double.self, forKey: .speed)) ?? 1
        pitchSemitones = (try? container.decodeIfPresent(Double.self, forKey: .pitchSemitones)) ?? 0
        expressivenessRaw = (try? container.decodeIfPresent(String.self, forKey: .expressivenessRaw))
            ?? TTSEngine.Expressiveness.natural.rawValue
        dialogue = (try? container.decodeIfPresent(Bool.self, forKey: .dialogue)) ?? false
        playbackRate = (try? container.decodeIfPresent(Double.self, forKey: .playbackRate)) ?? 1
    }

    /// Resolves the persisted voices against the voices that still
    /// exist. Returns nil when either voice is gone (deleted clone,
    /// removed preset) so the caller falls back instead of trying
    /// to synthesise with missing voice data. Presets resolve to
    /// the catalogue entry (their UUIDs are rebuilt each launch);
    /// clones resolve to the live profile with the same ID, which
    /// carries the current reference/recipe files.
    func resolvedSettings(
        presetVoices: [VoiceProfile],
        clonedVoices: [VoiceProfile]
    ) -> (settings: LiveReaderSettings, playbackRate: Float)? {
        func resolve(_ persisted: VoiceProfile) -> VoiceProfile? {
            if let presetID = persisted.presetID {
                return presetVoices.first { $0.presetID == presetID }
            }
            return clonedVoices.first { $0.id == persisted.id }
        }
        guard let resolvedVoice = resolve(voice),
              let resolvedSecond = resolve(secondVoice) else { return nil }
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

/// One book/session's last played position + exact settings.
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
        version = (try? container.decodeIfPresent(Int.self, forKey: .version)) ?? 1
        sessionKey = try container.decode(String.self, forKey: .sessionKey)
        clipID = try container.decodeIfPresent(UUID.self, forKey: .clipID)
        chapterIndex = try container.decodeIfPresent(Int.self, forKey: .chapterIndex)
        title = (try? container.decodeIfPresent(String.self, forKey: .title)) ?? ""
        textHash = try container.decode(String.self, forKey: .textHash)
        sentenceCount = (try? container.decodeIfPresent(Int.self, forKey: .sentenceCount)) ?? 0
        sentenceIndex = (try? container.decodeIfPresent(Int.self, forKey: .sentenceIndex)) ?? 0
        offsetSeconds = (try? container.decodeIfPresent(Double.self, forKey: .offsetSeconds)) ?? 0
        finished = (try? container.decodeIfPresent(Bool.self, forKey: .finished)) ?? false
        settings = try container.decode(ReaderResumeSettings.self, forKey: .settings)
        updatedAt = (try? container.decodeIfPresent(Date.self, forKey: .updatedAt))
            ?? Date(timeIntervalSince1970: 0)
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

/// On-disk archive: per-session records + the global last-used
/// settings (the default a brand-new session starts from) + which
/// session was played last.
struct ReaderResumeArchive: Codable, Equatable {
    var records: [String: ReaderResumeRecord] = [:]
    var globalSettings: ReaderResumeSettings?
    /// When the global default last changed, so Speak can tell a
    /// newer reader voice from one it already applied (and from a
    /// voice the user then changed explicitly in Speak).
    var globalSettingsUpdatedAt: Date?
    var lastSessionKey: String?

    private enum CodingKeys: String, CodingKey {
        case records, globalSettings, globalSettingsUpdatedAt, lastSessionKey
    }

    init(
        records: [String: ReaderResumeRecord] = [:],
        globalSettings: ReaderResumeSettings? = nil,
        lastSessionKey: String? = nil
    ) {
        self.records = records
        self.globalSettings = globalSettings
        self.lastSessionKey = lastSessionKey
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        records = (try? container.decodeIfPresent(
            [String: ReaderResumeRecord].self, forKey: .records)) ?? [:]
        globalSettings = try container.decodeIfPresent(
            ReaderResumeSettings.self, forKey: .globalSettings)
        globalSettingsUpdatedAt = try container.decodeIfPresent(
            Date.self, forKey: .globalSettingsUpdatedAt)
        lastSessionKey = try container.decodeIfPresent(String.self, forKey: .lastSessionKey)
    }
}

/// Shared backing per file, same rationale as the bookmark store:
/// the player, reader view and Speak must not clobber each other
/// with stale whole-archive saves.
@MainActor
private final class ReaderResumeBacking {
    var archive = ReaderResumeArchive()
    var loadFailed = false
    let fileURL: URL

    init(fileURL: URL) {
        self.fileURL = fileURL
        load()
    }

    private func load() {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return }
        do {
            let data = try Data(contentsOf: fileURL)
            archive = try JSONDecoder().decode(ReaderResumeArchive.self, from: data)
            loadFailed = false
        } catch {
            loadFailed = true
        }
    }

    /// Atomic replace + fsync: a force-close (or crash) immediately
    /// after a sentence advance must not lose the record to a
    /// buffered write. Never overwrites a file we could not read.
    @discardableResult
    func save() -> Bool {
        guard !loadFailed else { return false }
        do {
            let data = try JSONEncoder().encode(archive)
            try data.write(to: fileURL, options: .atomic)
            if let handle = try? FileHandle(forWritingTo: fileURL) {
                try? handle.synchronize()
                try? handle.close()
            }
            return true
        } catch {
            return false
        }
    }
}

/// Durable per-session reader resume store
/// (Documents/reader-resume.json).
@MainActor
final class ReaderResumeStore {
    private static var backings: [String: ReaderResumeBacking] = [:]
    private let backing: ReaderResumeBacking
    /// Bound the archive; oldest sessions drop first (the last
    /// played session is always kept).
    static let maxRecords = 200

    init(fileURL: URL? = nil) {
        let resolved = fileURL
            ?? AppDirectories.documents.appendingPathComponent("reader-resume.json")
        if let existing = Self.backings[resolved.path] {
            backing = existing
        } else {
            let created = ReaderResumeBacking(fileURL: resolved)
            Self.backings[resolved.path] = created
            backing = created
        }
    }

    var hasLoadError: Bool { backing.loadFailed }

    func record(for sessionKey: String) -> ReaderResumeRecord? {
        backing.archive.records[sessionKey]
    }

    var lastRecord: ReaderResumeRecord? {
        guard let key = backing.archive.lastSessionKey else { return nil }
        return backing.archive.records[key]
    }

    /// Last voice/settings used in any reader session — the global
    /// default a new session (or Speak) starts from.
    var globalDefaultSettings: ReaderResumeSettings? {
        backing.archive.globalSettings
    }

    var globalDefaultUpdatedAt: Date? {
        backing.archive.globalSettingsUpdatedAt
    }

    /// Saves a session record and, by default, promotes its exact
    /// settings to the global last-used default.
    @discardableResult
    func save(_ record: ReaderResumeRecord, makeGlobalDefault: Bool = true) -> Bool {
        let previous = backing.archive
        backing.archive.records[record.sessionKey] = record
        backing.archive.lastSessionKey = record.sessionKey
        if makeGlobalDefault {
            backing.archive.globalSettings = record.settings
            backing.archive.globalSettingsUpdatedAt = record.updatedAt
        }
        prune()
        if !backing.save() {
            backing.archive = previous
            return false
        }
        return true
    }

    @discardableResult
    func saveGlobalDefault(_ settings: ReaderResumeSettings) -> Bool {
        let previous = backing.archive
        backing.archive.globalSettings = settings
        backing.archive.globalSettingsUpdatedAt = Date()
        if !backing.save() {
            backing.archive = previous
            return false
        }
        return true
    }

    /// Replaces a session's exact settings while preserving its
    /// saved position (explicit Speak voice/settings intent for a
    /// document that already has a resume record). No-op when the
    /// session has no record yet.
    @discardableResult
    func updateSettings(
        sessionKey: String,
        settings: ReaderResumeSettings,
        makeGlobalDefault: Bool = true
    ) -> Bool {
        guard var record = backing.archive.records[sessionKey] else { return false }
        record.settings = settings
        record.updatedAt = Date()
        return save(record, makeGlobalDefault: makeGlobalDefault)
    }

    /// Drops the shared in-memory backing for a file so the next
    /// store instance re-reads it from disk — simulates a relaunch
    /// in tests (a real relaunch starts with no backing).
    static func resetSharedBackingForTesting(fileURL: URL) {
        backings[fileURL.path] = nil
    }

    func clear(sessionKey: String) {
        let previous = backing.archive
        backing.archive.records[sessionKey] = nil
        if backing.archive.lastSessionKey == sessionKey {
            backing.archive.lastSessionKey = nil
        }
        if !backing.save() {
            backing.archive = previous
        }
    }

    private func prune() {
        let excess = backing.archive.records.count - Self.maxRecords
        guard excess > 0 else { return }
        let keep = backing.archive.lastSessionKey
        let oldest = backing.archive.records.values
            .filter { $0.sessionKey != keep }
            .sorted { $0.updatedAt < $1.updatedAt }
            .prefix(excess)
        for record in oldest {
            backing.archive.records[record.sessionKey] = nil
        }
    }
}
