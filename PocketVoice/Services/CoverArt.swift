import Foundation
import ImageIO
import UIKit
import zlib

/// Cover art and bibliographic metadata for Library tiles and Lock Screen.
/// EPUB covers and article `og:image` / author tags are extracted here so
/// importers stay focused on readable text. The Paper Reader gradient
/// remains the designed fallback when no image is available.
enum CoverArt {
    static let maxCoverBytes = 4_000_000
    static let maxImageDownloadBytes = 3_500_000
    private static let maxCachedThumbnailPixels = 600
    static let maxCoverPixels = 40_000_000

    /// Header-only dimension check: a small file can declare a
    /// 30k×30k bitmap and jetsam on full decode. Never `UIImage(data:)`
    /// untrusted cover bytes without this.
    static func isDecodableCoverImage(_ data: Data) -> Bool {
        guard !data.isEmpty, data.count <= maxCoverBytes,
              let source = CGImageSourceCreateWithData(
                data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil)
                as? [CFString: Any],
              let width = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
              let height = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
              width > 0, height > 0 else {
            return false
        }
        let (pixels, overflow) = width.multipliedReportingOverflow(by: height)
        return !overflow && pixels <= maxCoverPixels
    }

    struct Metadata: Equatable, Sendable {
        var author: String?
        var coverImageURL: URL?
        var coverImageData: Data?
    }

    // MARK: - Persistence

    static func coversDirectory(under libraryRoot: URL = AppDirectories.library) -> URL {
        libraryRoot.appendingPathComponent("covers", isDirectory: true)
    }

    static func coverURL(filename: String, under libraryRoot: URL = AppDirectories.library) -> URL {
        // Persisted cover filenames are untrusted: a traversing name must
        // never resolve outside covers/ (deleteCover would remove it).
        LibraryStore.containedFileURL(filename: filename, under: coversDirectory(under: libraryRoot))
            ?? coversDirectory(under: libraryRoot).appendingPathComponent("missing-cover")
    }

    static func coverURL(for clip: LibraryClip, under libraryRoot: URL = AppDirectories.library) -> URL? {
        guard let filename = clip.coverFilename, !filename.isEmpty else { return nil }
        let url = coverURL(filename: filename, under: libraryRoot)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    private static let imageCache: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.totalCostLimit = 24 * 1024 * 1024
        return cache
    }()
    private static let missingLock = NSLock()
    private static var missingPaths = Set<String>()

    private static func isMarkedMissing(_ path: String) -> Bool {
        missingLock.lock()
        defer { missingLock.unlock() }
        return missingPaths.contains(path)
    }

    private static func markMissing(_ path: String) {
        missingLock.lock()
        missingPaths.insert(path)
        missingLock.unlock()
    }

    private static func clearMissing(_ path: String) {
        missingLock.lock()
        missingPaths.remove(path)
        missingLock.unlock()
    }

    /// Synchronous lookup. On a cache miss this reads and decodes the
    /// cover file on the caller's thread, so list rows should use
    /// `cachedImage(for:)` + `loadImage(for:)` instead and keep first
    /// decode off the main actor / scroll path.
    static func image(for clip: LibraryClip, under libraryRoot: URL = AppDirectories.library) -> UIImage? {
        guard let filename = clip.coverFilename, !filename.isEmpty else { return nil }
        let url = coverURL(filename: filename, under: libraryRoot)
        return decodeImage(at: url)
    }

    /// Cache-only lookup: never touches the filesystem or decodes.
    /// Safe to call from a view body on every render.
    static func cachedImage(for clip: LibraryClip, under libraryRoot: URL = AppDirectories.library) -> UIImage? {
        guard let filename = clip.coverFilename, !filename.isEmpty else { return nil }
        let path = coverURL(filename: filename, under: libraryRoot).path
        return imageCache.object(forKey: path as NSString)
    }

    /// Whether a cover file is already known to be absent, so rows do
    /// not schedule a load task for gradient-only clips.
    static func isCoverKnownMissing(for clip: LibraryClip, under libraryRoot: URL = AppDirectories.library) -> Bool {
        guard let filename = clip.coverFilename, !filename.isEmpty else { return true }
        return isMarkedMissing(coverURL(filename: filename, under: libraryRoot).path)
    }

    /// Reads + downsamples the cover off the main actor and populates
    /// the shared cache. Returns the cached image when already decoded.
    static func loadImage(for clip: LibraryClip, under libraryRoot: URL = AppDirectories.library) async -> UIImage? {
        if let cached = cachedImage(for: clip, under: libraryRoot) { return cached }
        guard let filename = clip.coverFilename, !filename.isEmpty,
              !isCoverKnownMissing(for: clip, under: libraryRoot) else { return nil }
        let url = coverURL(filename: filename, under: libraryRoot)
        return await Task.detached(priority: .utility) {
            decodeImage(at: url)
        }.value
    }

    private static func decodeImage(at url: URL) -> UIImage? {
        let path = url.path
        let key = path as NSString
        if let cached = imageCache.object(forKey: key) { return cached }
        if isMarkedMissing(path) { return nil }
        guard FileManager.default.fileExists(atPath: path),
              let data = try? Data(contentsOf: url, options: [.mappedIfSafe]),
              data.count <= maxCoverBytes,
              isDecodableCoverImage(data),
              let image = downsampledImage(from: data, maxPixelSize: maxCachedThumbnailPixels) else {
            markMissing(path)
            return nil
        }
        let cost = image.cgImage.map { $0.bytesPerRow * $0.height } ?? data.count
        imageCache.setObject(image, forKey: key, cost: cost)
        return image
    }

    private static func downsampledImage(from data: Data, maxPixelSize: Int) -> UIImage? {
        let sourceOptions = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, sourceOptions) else { return nil }
        let options = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
        ] as CFDictionary
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options) else { return nil }
        return UIImage(cgImage: cgImage)
    }

    static func invalidateImageCache(for clip: LibraryClip, under libraryRoot: URL = AppDirectories.library) {
        guard let filename = clip.coverFilename, !filename.isEmpty else { return }
        let path = coverURL(filename: filename, under: libraryRoot).path
        clearMissing(path)
        imageCache.removeObject(forKey: path as NSString)
    }

    @discardableResult
    static func saveCover(
        data: Data,
        clipID: UUID,
        under libraryRoot: URL = AppDirectories.library
    ) throws -> String {
        guard isDecodableCoverImage(data) else {
            throw NSError(
                domain: "PocketVoice",
                code: 40,
                userInfo: [NSLocalizedDescriptionKey: "Cover image is empty or too large."]
            )
        }
        let dir = coversDirectory(under: libraryRoot)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let ext = imageExtension(for: data)
        let filename = "\(clipID.uuidString).\(ext)"
        let destination = dir.appendingPathComponent(filename)
        try data.write(to: destination, options: .atomic)
        clearMissing(destination.path)
        imageCache.removeObject(forKey: destination.path as NSString)
        return filename
    }

    /// Returns true when no cover file remains; delete callers
    /// keep their tombstone and retry on false.
    @discardableResult
    static func deleteCover(filename: String?, under libraryRoot: URL = AppDirectories.library) -> Bool {
        guard let filename, !filename.isEmpty else { return true }
        let url = coverURL(filename: filename, under: libraryRoot)
        clearMissing(url.path)
        imageCache.removeObject(forKey: url.path as NSString)
        try? FileManager.default.removeItem(at: url)
        return !FileManager.default.fileExists(atPath: url.path)
    }

    static func imageExtension(for data: Data) -> String {
        if data.starts(with: [0x89, 0x50, 0x4E, 0x47]) { return "png" }
        if data.starts(with: [0xFF, 0xD8, 0xFF]) { return "jpg" }
        if data.starts(with: [0x47, 0x49, 0x46]) { return "gif" }
        if data.count >= 12,
           data[0] == 0x52, data[1] == 0x49, data[2] == 0x46, data[3] == 0x46,
           data[8] == 0x57, data[9] == 0x45, data[10] == 0x42, data[11] == 0x50 {
            return "webp"
        }
        return "jpg"
    }

    // MARK: - Article metadata

    /// Pulls author and cover image URL from HTML without a second parser
    /// dependency. Attribute order, quoting, and `og:` / `twitter:` /
    /// `article:author` variants are all accepted.
    static func articleMetadata(from html: String, sourceURL: URL) -> Metadata {
        let author = firstMetaContent(
            in: html,
            keys: ["article:author", "author", "dc.creator", "byl"]
        ) ?? jsonLDAuthor(in: html)
        let imageRaw = firstMetaContent(
            in: html,
            keys: ["og:image", "og:image:url", "twitter:image", "twitter:image:src"]
        )
        let imageURL = imageRaw.flatMap { resolveURL($0, against: sourceURL) }
        return Metadata(author: cleanedAuthor(author), coverImageURL: imageURL, coverImageData: nil)
    }

    static func downloadImage(from url: URL) async -> Data? {
        guard let data = await NetworkSecurity.fetchBoundedHTTPSData(
            from: url,
            maxBytes: maxImageDownloadBytes,
            timeout: 12,
            userAgent: "PocketReader/1.0"
        ), isDecodableCoverImage(data) else {
            return nil
        }
        return data
    }

    // MARK: - EPUB metadata

    static func epubMetadata(from url: URL) -> Metadata {
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory),
           isDirectory.boolValue {
            return epubDirectoryMetadata(from: url)
        }
        do {
            let archive = try CoverZipArchive.open(url: url, maxBytes: DocumentImporter.maxEPUBBytes)
            defer { archive.close() }
            guard let container = try? archive.readEntry(named: "META-INF/container.xml", maxOutputBytes: 64_000),
                  let containerXML = String(data: container, encoding: .utf8)
                    ?? String(data: container, encoding: .isoLatin1),
                  let resolvedOPFPath = opfPath(fromContainerXML: containerXML),
                  let opfData = try? archive.readEntry(named: resolvedOPFPath, maxOutputBytes: 1_000_000),
                  let opf = String(data: opfData, encoding: .utf8)
                    ?? String(data: opfData, encoding: .isoLatin1)
            else {
                return Metadata()
            }
            let author = firstXMLTag("dc:creator", in: opf) ?? firstXMLTag("creator", in: opf)
            let coverHref = epubCoverHref(in: opf)
            var coverData: Data?
            if let coverHref {
                let resolved = resolveEPUBPath(coverHref, relativeTo: resolvedOPFPath)
                coverData = try? archive.readEntry(named: resolved, maxOutputBytes: maxCoverBytes)
                if let extracted = coverData, !isDecodableCoverImage(extracted) {
                    // Some EPUBs wrap the cover in XHTML; pull the first image href.
                    if let html = String(data: extracted, encoding: .utf8),
                       let nested = firstImageHref(in: html) {
                        let nestedPath = resolveEPUBPath(nested, relativeTo: resolved)
                        let nestedData = try? archive.readEntry(named: nestedPath, maxOutputBytes: maxCoverBytes)
                        if let nestedData, isDecodableCoverImage(nestedData) {
                            return Metadata(
                                author: cleanedAuthor(author),
                                coverImageURL: nil,
                                coverImageData: nestedData
                            )
                        }
                    }
                    coverData = nil
                }
            }
            return Metadata(
                author: cleanedAuthor(author),
                coverImageURL: nil,
                coverImageData: coverData
            )
        } catch {
            return Metadata()
        }
    }

    private static func epubDirectoryMetadata(from root: URL) -> Metadata {
        let rootPath = root.resolvingSymlinksInPath().standardizedFileURL.path
        func containedData(_ relative: String, maxBytes: Int) -> Data? {
            let decoded = relative.removingPercentEncoding ?? relative
            let candidate = root.appendingPathComponent(decoded)
                .resolvingSymlinksInPath().standardizedFileURL
            guard candidate.path.hasPrefix(rootPath + "/"),
                  let data = try? Data(contentsOf: candidate, options: [.mappedIfSafe]),
                  data.count <= maxBytes else { return nil }
            return data
        }
        guard let container = containedData("META-INF/container.xml", maxBytes: 64_000),
              let containerXML = String(data: container, encoding: .utf8),
              let resolvedOPFPath = opfPath(fromContainerXML: containerXML),
              let opfData = containedData(resolvedOPFPath, maxBytes: 1_000_000),
              let opf = String(data: opfData, encoding: .utf8)
        else { return Metadata() }
        let author = firstXMLTag("dc:creator", in: opf) ?? firstXMLTag("creator", in: opf)
        var coverData: Data?
        if let href = epubCoverHref(in: opf) {
            let resolved = resolveEPUBPath(href, relativeTo: resolvedOPFPath)
            if let data = containedData(resolved, maxBytes: maxCoverBytes),
               isDecodableCoverImage(data) {
                coverData = data
            }
        }
        return Metadata(
            author: cleanedAuthor(author), coverImageURL: nil,
            coverImageData: coverData)
    }

    // MARK: - Continue shelf / Home

    /// Clips the Library Continue shelf should show, including books and
    /// text-only articles (not only downloaded audio with lastPosition > 5).
    static func continueClips(from clips: [LibraryClip]) -> [LibraryClip] {
        clips.filter { clip in
            if clip.isBook { return clip.isBookInProgress }
            if clip.isClipInProgress { return true }
            // Text-only imports the user has opened (sentence resume lives
            // on last-document keys; a non-zero chapter/sentence still counts).
            if !clip.isDownloaded, clip.lastPosition > 0 { return true }
            return false
        }
    }

    static func homeContinueClip(from clips: [LibraryClip]) -> LibraryClip? {
        if let inProgress = clips.first(where: { clip in
            clip.isBook ? clip.isBookInProgress : clip.isClipInProgress
        }) {
            return inProgress
        }
        if let ready = clips.first(where: { !$0.isClipFinished }) {
            return ready
        }
        return clips.first
    }

    /// Approximate reading time for chapter rows (~14 characters / second).
    static func readingTimeLabel(characterCount: Int) -> String {
        let seconds = max(30, Double(max(0, characterCount)) / 14.0)
        if seconds < 60 { return "Less than a minute" }
        let minutes = Int((seconds / 60.0).rounded())
        if minutes < 60 { return "\(minutes) min read" }
        return "\(minutes / 60)h \(minutes % 60)m read"
    }

    // MARK: - HTML / OPF helpers (internal for tests)

    static func firstMetaContent(in html: String, keys: [String]) -> String? {
        for key in keys {
            let escaped = NSRegularExpression.escapedPattern(for: key)
            let patterns = [
                #"<meta\b[^>]*?(?:property|name)\s*=\s*["']\#(escaped)["'][^>]*?content\s*=\s*["']([^"']+)["']"#,
                #"<meta\b[^>]*?content\s*=\s*["']([^"']+)["'][^>]*?(?:property|name)\s*=\s*["']\#(escaped)["']"#
            ]
            for pattern in patterns {
                guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
                      let match = regex.firstMatch(in: html, range: NSRange(html.startIndex..., in: html)),
                      let range = Range(match.range(at: 1), in: html) else { continue }
                let value = decodeBasicEntities(String(html[range]))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !value.isEmpty { return value }
            }
        }
        return nil
    }

    static func jsonLDAuthor(in html: String) -> String? {
        let pattern = #""author"\s*:\s*(\{\s*"name"\s*:\s*"([^"]+)"|"([^"]+)")"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
              let match = regex.firstMatch(in: html, range: NSRange(html.startIndex..., in: html)) else {
            return nil
        }
        for idx in [2, 3] where match.range(at: idx).location != NSNotFound {
            if let range = Range(match.range(at: idx), in: html) {
                let value = String(html[range]).trimmingCharacters(in: .whitespacesAndNewlines)
                if !value.isEmpty { return value }
            }
        }
        return nil
    }

    static func cleanedAuthor(_ raw: String?) -> String? {
        guard var value = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else {
            return nil
        }
        if value.lowercased().hasPrefix("http") { return nil }
        if value.count > 80 { value = String(value.prefix(80)) }
        return value
    }

    /// Resolves a cover-image reference (absolute, protocol-relative,
    /// or relative like `/img/cover.png`) against the article URL.
    /// Extraction is pure parsing, so this only enforces the shape a
    /// cover URL must have — HTTPS, a host, no credentials, default
    /// port. SSRF host policy is enforced where the URL is actually
    /// fetched: `ImportCoordinator.accept` re-sanitizes with
    /// `NetworkSecurity.sanitizedHTTPSURL`, and `downloadImage` goes
    /// through the bounded fetch, which re-checks blocked hosts and
    /// DNS. Applying the fetch policy here dropped otherwise valid
    /// relative covers whose host sits on a reserved suffix
    /// (e.g. `https://news.example/story` + `/img/cover.png`).
    static func resolveURL(_ raw: String, against base: URL) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let resolved: URL?
        if let absolute = URL(string: trimmed), absolute.scheme != nil {
            resolved = absolute
        } else {
            resolved = URL(string: trimmed, relativeTo: base)?.absoluteURL
        }
        guard let resolved else { return nil }
        let stripped = NetworkSecurity.strippingCredentials(from: resolved)
        guard stripped.scheme?.lowercased() == "https",
              let host = stripped.host, !host.isEmpty,
              stripped.port == nil || stripped.port == 443 else {
            return nil
        }
        return stripped
    }

    static func opfPath(fromContainerXML xml: String) -> String? {
        let pattern = #"full-path\s*=\s*["']([^"']+)["']"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
              let match = regex.firstMatch(in: xml, range: NSRange(xml.startIndex..., in: xml)),
              let range = Range(match.range(at: 1), in: xml) else { return nil }
        let raw = String(xml[range])
        return raw.removingPercentEncoding ?? raw
    }

    static func firstXMLTag(_ tag: String, in xml: String) -> String? {
        let pattern = "<\(NSRegularExpression.escapedPattern(for: tag))\\b[^>]*>([\\s\\S]*?)</\(NSRegularExpression.escapedPattern(for: tag))\\s*>"
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
              let match = regex.firstMatch(in: xml, range: NSRange(xml.startIndex..., in: xml)),
              let range = Range(match.range(at: 1), in: xml) else { return nil }
        let stripped = String(xml[range])
            .replacingOccurrences(of: #"<[^>]+>"#, with: "", options: .regularExpression)
        let decoded = decodeBasicEntities(stripped)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return decoded.isEmpty ? nil : decoded
    }

    static func epubCoverHref(in opf: String) -> String? {
        // EPUB3: properties="cover-image"
        let coverImage = #"<item\b[^>]*properties\s*=\s*["'][^"']*cover-image[^"']*["'][^>]*>"#
        if let tag = firstMatch(coverImage, in: opf), let href = attribute("href", in: tag) {
            return href
        }
        let coverImageAlt = #"<item\b[^>]*href\s*=\s*["'][^"']+["'][^>]*properties\s*=\s*["'][^"']*cover-image[^"']*["'][^>]*>"#
        if let tag = firstMatch(coverImageAlt, in: opf), let href = attribute("href", in: tag) {
            return href
        }
        // EPUB2: <meta name="cover" content="cover-id"/>
        if let coverID = firstMetaContent(in: opf, keys: ["cover"]) {
            let idPattern = #"<item\b[^>]*id\s*=\s*["']\#(NSRegularExpression.escapedPattern(for: coverID))["'][^>]*>"#
            if let tag = firstMatch(idPattern, in: opf), let href = attribute("href", in: tag) {
                return href
            }
            let idPatternAlt = #"<item\b[^>]*href\s*=\s*["'][^"']+["'][^>]*id\s*=\s*["']\#(NSRegularExpression.escapedPattern(for: coverID))["'][^>]*>"#
            if let tag = firstMatch(idPatternAlt, in: opf), let href = attribute("href", in: tag) {
                return href
            }
        }
        // Last resort: first image whose href or id mentions cover.
        let itemPattern = #"<item\b[^>]*>"#
        guard let regex = try? NSRegularExpression(pattern: itemPattern, options: [.caseInsensitive]) else {
            return nil
        }
        let ns = opf as NSString
        let matches = regex.matches(in: opf, range: NSRange(location: 0, length: ns.length))
        for match in matches {
            let tag = ns.substring(with: match.range)
            let href = attribute("href", in: tag) ?? ""
            let itemID = attribute("id", in: tag) ?? ""
            let media = (attribute("media-type", in: tag) ?? "").lowercased()
            let looksLikeImage = media.hasPrefix("image/")
                || href.lowercased().hasSuffix(".jpg")
                || href.lowercased().hasSuffix(".jpeg")
                || href.lowercased().hasSuffix(".png")
                || href.lowercased().hasSuffix(".webp")
            if looksLikeImage && (href.lowercased().contains("cover") || itemID.lowercased().contains("cover")) {
                return href
            }
        }
        return nil
    }

    static func firstImageHref(in html: String) -> String? {
        let pattern = #"<img\b[^>]*src\s*=\s*["']([^"']+)["']"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
              let match = regex.firstMatch(in: html, range: NSRange(html.startIndex..., in: html)),
              let range = Range(match.range(at: 1), in: html) else { return nil }
        return String(html[range])
    }

    static func resolveEPUBPath(_ href: String, relativeTo baseFile: String) -> String {
        let noFragment = href.split(separator: "#").first.map(String.init) ?? href
        let cleaned = noFragment.removingPercentEncoding ?? noFragment
        if cleaned.hasPrefix("/") { return String(cleaned.dropFirst()) }
        let baseDir = (baseFile as NSString).deletingLastPathComponent
        if baseDir.isEmpty || baseDir == "." { return cleaned }
        let combined = (baseDir as NSString).appendingPathComponent(cleaned)
        return (combined as NSString).standardizingPath.replacingOccurrences(of: "\\", with: "/")
    }

    private static func firstMatch(_ pattern: String, in text: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let range = Range(match.range, in: text) else { return nil }
        return String(text[range])
    }

    private static func attribute(_ name: String, in tag: String) -> String? {
        let pattern = #"\#(name)\s*=\s*["']([^"']+)["']"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
              let match = regex.firstMatch(in: tag, range: NSRange(tag.startIndex..., in: tag)),
              let range = Range(match.range(at: 1), in: tag) else { return nil }
        return String(tag[range])
    }

    private static func decodeBasicEntities(_ string: String) -> String {
        string
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&apos;", with: "'")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
    }
}

// MARK: - Minimal ZIP reader for EPUB covers

private final class CoverZipArchive {
    private let handle: FileHandle
    private let entries: [String: CoverZipEntry]

    static func open(url: URL, maxBytes: Int) throws -> CoverZipArchive {
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        guard size > 0, size <= maxBytes else {
            throw DocumentImporter.ImportError.tooLarge
        }
        let handle = try FileHandle(forReadingFrom: url)
        do {
            let data = try Data(contentsOf: url, options: [.mappedIfSafe])
            let entries = try CoverZipParser.entries(in: data)
            return CoverZipArchive(handle: handle, entries: entries)
        } catch {
            try? handle.close()
            throw error
        }
    }

    private init(handle: FileHandle, entries: [CoverZipEntry]) {
        self.handle = handle
        self.entries = Dictionary(entries.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
    }

    func readEntry(named name: String, maxOutputBytes: Int) throws -> Data {
        let key = entries[name] != nil ? name : entries.keys.first { $0.lowercased() == name.lowercased() }
        guard let key, let entry = entries[key] else {
            throw DocumentImporter.ImportError.unreadable("missing EPUB entry \(name)")
        }
        try handle.seek(toOffset: entry.localHeaderOffset)
        let header = try handle.read(upToCount: 30) ?? Data()
        guard header.count == 30, header.coverU32(at: 0) == 0x0403_4B50,
              let localFlags = header.coverU16(at: 6), (localFlags & 0x0001) == 0,
              let localMethod = header.coverU16(at: 8), localMethod == entry.method,
              let nameLen = header.coverU16(at: 26).map(Int.init),
              let extraLen = header.coverU16(at: 28).map(Int.init) else {
            throw DocumentImporter.ImportError.unreadable("corrupt EPUB local header")
        }
        // Bound the compressed read before allocating: a forged
        // central directory must not pull the whole archive (or a
        // ZIP64 sentinel size) into RAM for a ≤4 MB cover.
        let maxCompressed = min(maxOutputBytes + 1_048_576, 8_000_000)
        guard entry.compressedSize <= UInt64(maxCompressed),
              entry.uncompressedSize <= UInt64(maxOutputBytes) else {
            throw DocumentImporter.ImportError.unreadable("EPUB entry too large")
        }
        try handle.seek(toOffset: entry.localHeaderOffset + 30 + UInt64(nameLen + extraLen))
        var compressed = Data()
        while compressed.count < Int(entry.compressedSize),
              let chunk = try handle.read(
                upToCount: Int(entry.compressedSize) - compressed.count),
              !chunk.isEmpty {
            compressed.append(chunk)
        }
        guard compressed.count == Int(entry.compressedSize) else {
            throw DocumentImporter.ImportError.unreadable("corrupt EPUB entry")
        }
        let output: Data
        if entry.method == 0 {
            guard compressed.count <= maxOutputBytes else {
                throw DocumentImporter.ImportError.unreadable("EPUB entry too large")
            }
            output = compressed
        } else if entry.method == 8 {
            output = try CoverZipParser.inflate(
                compressed, expectedSize: Int(entry.uncompressedSize),
                maxOutputBytes: maxOutputBytes)
        } else {
            throw DocumentImporter.ImportError.unreadable("unsupported EPUB compression")
        }
        guard CoverZipParser.crc32(output) == entry.crc32 else {
            throw DocumentImporter.ImportError.unreadable(
                "corrupt EPUB entry (checksum mismatch)")
        }
        return output
    }

    func close() {
        try? handle.close()
    }
}

private struct CoverZipEntry {
    var name: String
    var method: UInt16
    var compressedSize: UInt64
    var uncompressedSize: UInt64
    var localHeaderOffset: UInt64
    var crc32: UInt32 = 0
}

private enum CoverZipParser {
    static func entries(in data: Data) throws -> [CoverZipEntry] {
        guard data.count >= 22 else {
            throw DocumentImporter.ImportError.unreadable("not a valid EPUB/ZIP file")
        }
        var eocd: Int?
        var idx = data.count - 22
        let minIdx = max(0, data.count - 65_557)
        while idx >= minIdx {
            if data.coverU32(at: idx) == 0x0605_4B50,
               let commentLen = data.coverU16(at: idx + 20).map(Int.init),
               idx + 22 + commentLen == data.count {
                eocd = idx
                break
            }
            idx -= 1
        }
        guard let eocd,
              let count = data.coverU16(at: eocd + 10).map(Int.init),
              count <= 50_000,
              let cdSize = data.coverU32(at: eocd + 12).map(Int.init),
              cdSize <= 16_000_000,
              let cdOffset = data.coverU32(at: eocd + 16).map(Int.init),
              cdOffset + cdSize <= data.count else {
            throw DocumentImporter.ImportError.unreadable("not a valid EPUB/ZIP file")
        }
        var entries: [CoverZipEntry] = []
        var offset = cdOffset
        for _ in 0..<count {
            guard data.coverU32(at: offset) == 0x0201_4B50,
                  let flags = data.coverU16(at: offset + 8), (flags & 0x0001) == 0,
                  let method = data.coverU16(at: offset + 10),
                  let crc = data.coverU32(at: offset + 16),
                  let compressedRaw = data.coverU32(at: offset + 20),
                  compressedRaw != 0xFFFF_FFFF,
                  let uncompressedRaw = data.coverU32(at: offset + 24),
                  uncompressedRaw != 0xFFFF_FFFF,
                  let compressed = Optional(UInt64(compressedRaw)),
                  let uncompressed = Optional(UInt64(uncompressedRaw)),
                  let nameLen = data.coverU16(at: offset + 28).map(Int.init),
                  let extraLen = data.coverU16(at: offset + 30).map(Int.init),
                  let commentLen = data.coverU16(at: offset + 32).map(Int.init),
                  let localRaw = data.coverU32(at: offset + 42),
                  localRaw != 0xFFFF_FFFF,
                  let local = Optional(UInt64(localRaw)),
                  offset + 46 + nameLen + extraLen + commentLen <= data.count else {
                throw DocumentImporter.ImportError.unreadable("corrupt EPUB directory")
            }
            let nameData = data.subdata(in: (offset + 46)..<(offset + 46 + nameLen))
            let name = String(data: nameData, encoding: .utf8)
                ?? String(data: nameData, encoding: .isoLatin1)
                ?? ""
            entries.append(CoverZipEntry(
                name: name,
                method: method,
                compressedSize: compressed,
                uncompressedSize: uncompressed,
                localHeaderOffset: local,
                crc32: crc
            ))
            offset += 46 + nameLen + extraLen + commentLen
        }
        return entries
    }

    static func crc32(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in data {
            crc ^= UInt32(byte)
            for _ in 0..<8 {
                crc = (crc >> 1) ^ (0xEDB8_8320 & (0 &- (crc & 1)))
            }
        }
        return crc ^ 0xFFFF_FFFF
    }

    static func inflate(_ data: Data, expectedSize: Int, maxOutputBytes: Int) throws -> Data {
        let destCount = min(max(expectedSize, 1), maxOutputBytes)
        var output = Data(count: destCount)
        var stream = z_stream()
        let initStatus = zlib.inflateInit2_(&stream, -MAX_WBITS, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
        guard initStatus == Z_OK else {
            throw DocumentImporter.ImportError.unreadable("couldn't start EPUB decompressor")
        }
        defer { zlib.inflateEnd(&stream) }
        let result: Int32 = data.withUnsafeBytes { src in
            output.withUnsafeMutableBytes { dst in
                stream.next_in = UnsafeMutablePointer<Bytef>(mutating: src.bindMemory(to: Bytef.self).baseAddress)
                stream.avail_in = uInt(data.count)
                stream.next_out = dst.bindMemory(to: Bytef.self).baseAddress
                stream.avail_out = uInt(destCount)
                return zlib.inflate(&stream, Z_FINISH)
            }
        }
        guard result == Z_STREAM_END || result == Z_OK else {
            throw DocumentImporter.ImportError.unreadable("couldn't decompress EPUB entry")
        }
        output.count = destCount - Int(stream.avail_out)
        return output
    }
}

private extension Data {
    func coverU16(at offset: Int) -> UInt16? {
        guard offset >= 0, offset + 2 <= count else { return nil }
        return UInt16(self[offset]) | (UInt16(self[offset + 1]) << 8)
    }

    func coverU32(at offset: Int) -> UInt32? {
        guard offset >= 0, offset + 4 <= count else { return nil }
        return UInt32(self[offset])
            | (UInt32(self[offset + 1]) << 8)
            | (UInt32(self[offset + 2]) << 16)
            | (UInt32(self[offset + 3]) << 24)
    }
}
