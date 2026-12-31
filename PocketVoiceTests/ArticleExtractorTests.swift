import XCTest
@testable import PocketVoice

/// Fixture HTML corpus for `ArticleExtractor.parse` — pure, no network.
/// Each fixture mirrors a page shape seen in the wild: semantic article,
/// nav-heavy listing, paywall (JSON-LD and marker copy), boilerplate,
/// entities, title suffixes, link-dense blocks, and truncation.
final class ArticleExtractorTests: XCTestCase {
    private let sourceURL = URL(string: "https://example.com/story")!

    private func paragraph(_ seed: String, repeats: Int = 3) -> String {
        let sentence = "The \(seed) report describes a quiet change in how the town "
            + "maintains its harbour, its library, and its winter ferry schedule. "
        return "<p>" + String(repeating: sentence, count: repeats) + "</p>"
    }

    private func page(title: String, head: String = "", body: String) -> String {
        """
        <!DOCTYPE html><html><head><title>\(title)</title>\(head)</head>
        <body>\(body)</body></html>
        """
    }

    // MARK: - Corpus: semantic article

    func testArticleExtractionStripsChromeAndCleansTitle() throws {
        let html = page(
            title: "Harbour Plan Approved | Example News",
            body: """
            <nav><p>Home Sections Weather Sport Business Culture Travel</p></nav>
            <article>
              <h1>Harbour Plan Approved</h1>
              \(paragraph("harbour"))
              \(paragraph("library"))
              \(paragraph("ferry"))
            </article>
            <aside><p>Most read stories from around the region today and tomorrow.</p></aside>
            <footer><p>Copyright Example News, all rights reserved worldwide.</p></footer>
            """
        )
        let article = try ArticleExtractor.parse(html: html, sourceURL: sourceURL)
        XCTAssertEqual(article.title, "Harbour Plan Approved")
        XCTAssertTrue(article.text.contains("harbour report"))
        XCTAssertTrue(article.text.contains("library report"))
        XCTAssertFalse(article.text.contains("Home Sections"))
        XCTAssertFalse(article.text.contains("Most read stories"))
        XCTAssertFalse(article.text.contains("all rights reserved"))
        XCTAssertTrue(article.warnings.isEmpty, "warnings: \(article.warnings)")
        // ImportedText carries the same metadata and warnings.
        let imported = article.importedText
        XCTAssertEqual(imported.title, article.title)
        XCTAssertEqual(imported.sourceURL, sourceURL)
        XCTAssertEqual(imported.warnings, article.warnings)
    }

    func testOpenGraphTitleWinsAndEntitiesDecode() throws {
        let html = page(
            title: "Wrong Title - Example",
            head: #"<meta property="og:title" content="Fish &amp; Chips: A History | Example">"#,
            body: """
            <article>
              <p>It&rsquo;s a story of salt &amp; vinegar, told in chip shops
              from the coast to the capital over a hundred years of Fridays.</p>
              \(paragraph("chipshop"))
              \(paragraph("vinegar"))
            </article>
            """
        )
        let article = try ArticleExtractor.parse(html: html, sourceURL: sourceURL)
        XCTAssertEqual(article.title, "Fish & Chips: A History")
        XCTAssertTrue(article.text.contains("It's a story of salt & vinegar"))
    }

    func testNumericEntitiesDecode() throws {
        let html = page(
            title: "Entities",
            body: """
            <article>
              <p>The mayor said &#8220;we will rebuild&#8221; &#8212; and the
              crowd, gathered since dawn in the square, cheered the promise.</p>
              \(paragraph("mayor"))
              \(paragraph("square"))
            </article>
            """
        )
        let article = try ArticleExtractor.parse(html: html, sourceURL: sourceURL)
        XCTAssertTrue(article.text.contains("\u{201C}we will rebuild\u{201D} \u{2014}"))
    }

    // MARK: - Corpus: nav-heavy / link density

    func testNavHeavyPageKeepsProseDropsLinkLists() throws {
        let links = (1...20).map {
            #"<li><a href="/section/\#($0)">Section number \#($0) link text here</a></li>"#
        }.joined()
        let html = page(
            title: "Listing",
            body: """
            <div class="menu"><ul>\(links)</ul></div>
            <main>
              \(paragraph("council"))
              \(paragraph("budget"))
              \(paragraph("housing"))
            </main>
            """
        )
        let article = try ArticleExtractor.parse(html: html, sourceURL: sourceURL)
        XCTAssertTrue(article.text.contains("council report"))
        XCTAssertFalse(article.text.contains("Section number"))
    }

    // MARK: - Corpus: balanced container extraction (C7)

    func testRoleMainDivWithNestedDivsIsNotTruncated() throws {
        // The first inner <div> alone scores past the candidate
        // threshold, so stopping at its </div> (non-greedy regex)
        // would silently drop everything after it.
        let html = page(
            title: "Nested Main",
            body: """
            <div role="main">
              <div class="lead">\(paragraph("harbour", repeats: 4))</div>
              <div class="body-copy">
                \(paragraph("library"))
                <div class="pull">\(paragraph("ferry"))</div>
              </div>
              \(paragraph("winter"))
            </div>
            """
        )
        let article = try ArticleExtractor.parse(html: html, sourceURL: sourceURL)
        XCTAssertTrue(article.text.contains("harbour report"), article.text)
        XCTAssertTrue(article.text.contains("library report"), article.text)
        XCTAssertTrue(article.text.contains("ferry report"), article.text)
        XCTAssertTrue(article.text.contains("winter report"), article.text)
    }

    func testNestedArticleIsNotTruncated() throws {
        let html = page(
            title: "Nested Article",
            body: """
            <article>
              \(paragraph("harbour", repeats: 4))
              <article>\(paragraph("library"))</article>
              \(paragraph("ferry"))
            </article>
            """
        )
        let article = try ArticleExtractor.parse(html: html, sourceURL: sourceURL)
        XCTAssertTrue(article.text.contains("harbour report"), article.text)
        XCTAssertTrue(article.text.contains("library report"), article.text)
        XCTAssertTrue(article.text.contains("ferry report"), article.text)
    }

    func testNestedMainIsNotTruncated() throws {
        let html = page(
            title: "Nested Main Element",
            body: """
            <main>
              \(paragraph("harbour", repeats: 4))
              <main>\(paragraph("library"))</main>
              \(paragraph("ferry"))
            </main>
            """
        )
        let article = try ArticleExtractor.parse(html: html, sourceURL: sourceURL)
        XCTAssertTrue(article.text.contains("harbour report"), article.text)
        XCTAssertTrue(article.text.contains("library report"), article.text)
        XCTAssertTrue(article.text.contains("ferry report"), article.text)
    }

    func testLinkDenseParagraphIsDropped() throws {
        let html = page(
            title: "Links",
            body: """
            <article>
              <p><a href="/a">Click through to read the full sponsored story about
              harbour tours and ferry tickets and guided walks today</a> now.</p>
              \(paragraph("harbour"))
              \(paragraph("library"))
              \(paragraph("ferry"))
            </article>
            """
        )
        let article = try ArticleExtractor.parse(html: html, sourceURL: sourceURL)
        XCTAssertFalse(article.text.contains("sponsored story"))
        XCTAssertTrue(article.text.contains("harbour report"))
    }

    // MARK: - Corpus: boilerplate

    func testBoilerplateLinesAreDropped() throws {
        let html = page(
            title: "Boilerplate",
            body: """
            <article>
              <p>We use cookies to improve your experience on this website every day.</p>
              <p>Subscribe to our newsletter for daily updates, offers, and more news.</p>
              <p>Sign up for a free account to get unlimited access to our stories.</p>
              \(paragraph("harbour"))
              \(paragraph("library"))
              \(paragraph("ferry"))
            </article>
            """
        )
        let article = try ArticleExtractor.parse(html: html, sourceURL: sourceURL)
        XCTAssertFalse(article.text.lowercased().contains("cookies"))
        XCTAssertFalse(article.text.lowercased().contains("newsletter"))
        XCTAssertTrue(article.text.contains("harbour report"))
    }

    func testDuplicateParagraphsAreDeduplicated() throws {
        let repeated = paragraph("harbour")
        let html = page(
            title: "Dupes",
            body: "<article>\(repeated)\(repeated)\(paragraph("library"))\(paragraph("ferry"))</article>"
        )
        let article = try ArticleExtractor.parse(html: html, sourceURL: sourceURL)
        let occurrences = article.text.components(separatedBy: "harbour report").count - 1
        XCTAssertEqual(occurrences, 3, "one paragraph of three sentences, not two copies")
    }

    func testFallbackLinesForNonSemanticPage() throws {
        let html = page(
            title: "Docs",
            body: """
            <div>The installation guide explains how to configure the reader
            for offline listening on long journeys without a network.</div>
            <div>Each chapter can be downloaded in advance and stored on the
            device, so playback continues in tunnels and on flights.</div>
            <div>Settings for speed, pitch, and voice are remembered between
            sessions and restored automatically when the app relaunches.</div>
            """
        )
        let article = try ArticleExtractor.parse(html: html, sourceURL: sourceURL)
        XCTAssertTrue(article.text.contains("installation guide"))
        XCTAssertTrue(article.text.contains("downloaded in advance"))
    }

    // MARK: - Corpus: paywall

    func testPaywallJSONLDWithShortPreviewThrowsPaywall() {
        let html = page(
            title: "Subscriber Story | Example",
            head: """
            <script type="application/ld+json">
            {"@type":"NewsArticle","isAccessibleForFree":false,
             "hasPart":{"@type":"WebPageElement","isAccessibleForFree":false}}
            </script>
            """,
            body: """
            <article>
              <p>The first paragraph is visible to everyone who visits the
              page, but the rest of this investigation is for subscribers.</p>
            </article>
            """
        )
        XCTAssertThrowsError(try ArticleExtractor.parse(html: html, sourceURL: sourceURL)) { error in
            guard let extractionError = error as? ArticleExtractionError else {
                return XCTFail("unexpected error \(error)")
            }
            XCTAssertTrue(extractionError.isPaywallRelated)
            let copy = extractionError.errorDescription ?? ""
            XCTAssertTrue(copy.contains("paywall"), copy)
            XCTAssertTrue(copy.contains("Share"), copy)
            XCTAssertTrue(copy.contains("paste"), copy)
        }
    }

    func testPaywallJSONLDWithLongPreviewWarnsPartial() throws {
        let html = page(
            title: "Long Preview",
            head: """
            <script type="application/ld+json">
            {"@type":"NewsArticle","isAccessibleForFree":"False"}
            </script>
            """,
            body: "<article>\(paragraph("harbour", repeats: 6))\(paragraph("library", repeats: 6))\(paragraph("ferry", repeats: 6))</article>"
        )
        let article = try ArticleExtractor.parse(html: html, sourceURL: sourceURL)
        XCTAssertTrue(
            article.warnings.contains { $0.lowercased().contains("paywalled") },
            "warnings: \(article.warnings)"
        )
    }

    func testAccessibleForFreeTrueHasNoPaywallWarning() throws {
        let html = page(
            title: "Free Story",
            head: """
            <script type="application/ld+json">
            {"@type":"NewsArticle","isAccessibleForFree":true}
            </script>
            """,
            body: "<article>\(paragraph("harbour"))\(paragraph("library"))\(paragraph("ferry"))</article>"
        )
        let article = try ArticleExtractor.parse(html: html, sourceURL: sourceURL)
        XCTAssertFalse(article.warnings.contains { $0.lowercased().contains("paywall") })
        XCTAssertTrue(ArticleExtractor.paywallSignals(in: html).isEmpty)
    }

    func testPaywallMarkerPhraseWithLittleTextThrowsPaywall() {
        let html = page(
            title: "Metered",
            body: """
            <article>
              <p>An opening paragraph that sets the scene for the story
              before the meter stops non-subscribers from reading more.</p>
              <div class="paywall"><p>Subscribe to continue reading this article.</p></div>
            </article>
            """
        )
        XCTAssertThrowsError(try ArticleExtractor.parse(html: html, sourceURL: sourceURL)) { error in
            XCTAssertEqual((error as? ArticleExtractionError)?.isPaywallRelated, true)
        }
    }

    func testPaywallContainerWithMediumTextWarnsPartial() throws {
        let html = page(
            title: "Metered Medium",
            body: """
            <article>
              \(paragraph("harbour", repeats: 2))
              \(paragraph("library", repeats: 2))
              <div class="article-paywall"><p>Members can read the rest.</p></div>
            </article>
            """
        )
        let article = try ArticleExtractor.parse(html: html, sourceURL: sourceURL)
        XCTAssertTrue(
            article.warnings.contains { $0.lowercased().contains("paywalled") },
            "warnings: \(article.warnings)"
        )
    }

    func testTooLittleTextWithoutPaywallSignalIsGeneric() {
        let html = page(title: "Empty", body: "<article><p>Too short.</p></article>")
        XCTAssertThrowsError(try ArticleExtractor.parse(html: html, sourceURL: sourceURL)) { error in
            guard let extractionError = error as? ArticleExtractionError,
                  case .tooLittleText = extractionError else {
                return XCTFail("expected tooLittleText, got \(error)")
            }
            XCTAssertFalse(extractionError.isPaywallRelated)
        }
    }

    // MARK: - Paywall pure functions

    func testPaywallSignalsDetection() {
        XCTAssertEqual(
            ArticleExtractor.paywallSignals(
                in: #"<script>{"isAccessibleForFree": false}</script>"#),
            [.jsonLDNotFree]
        )
        XCTAssertTrue(
            ArticleExtractor.paywallSignals(in: "<p>Already a subscriber? Sign in.</p>")
                .contains(.markerPhrase)
        )
        XCTAssertTrue(
            ArticleExtractor.paywallSignals(in: #"<div class="regwall-modal">x</div>"#)
                .contains(.container)
        )
        XCTAssertTrue(ArticleExtractor.paywallSignals(in: "<p>Ordinary prose.</p>").isEmpty)
    }

    func testPaywallDecisionThresholds() {
        XCTAssertEqual(
            ArticleExtractor.paywallDecision(signals: [.jsonLDNotFree], extractedCharacterCount: 300),
            .blocked)
        XCTAssertEqual(
            ArticleExtractor.paywallDecision(signals: [.jsonLDNotFree], extractedCharacterCount: 3_000),
            .partialWarning)
        XCTAssertEqual(
            ArticleExtractor.paywallDecision(signals: [.markerPhrase], extractedCharacterCount: 300),
            .blocked)
        XCTAssertEqual(
            ArticleExtractor.paywallDecision(signals: [.markerPhrase], extractedCharacterCount: 2_000),
            .partialWarning)
        // A full-length article with a footer subscribe banner is fine.
        XCTAssertEqual(
            ArticleExtractor.paywallDecision(signals: [.markerPhrase], extractedCharacterCount: 9_000),
            .none)
        XCTAssertEqual(
            ArticleExtractor.paywallDecision(signals: [.container], extractedCharacterCount: 500),
            .partialWarning)
        XCTAssertEqual(
            ArticleExtractor.paywallDecision(signals: [.container], extractedCharacterCount: 5_000),
            .none)
        XCTAssertEqual(
            ArticleExtractor.paywallDecision(signals: [], extractedCharacterCount: 100),
            .none)
    }

    func testHTTPStatusMappingDistinguishesPaywallFromGeneric() {
        for code in [401, 402, 403] {
            let error = ArticleExtractor.error(forHTTPStatus: code)
            XCTAssertTrue(error.isPaywallRelated, "HTTP \(code)")
            XCTAssertTrue((error.errorDescription ?? "").contains("Share"))
        }
        for code in [404, 410, 500, 503] {
            let error = ArticleExtractor.error(forHTTPStatus: code)
            XCTAssertFalse(error.isPaywallRelated, "HTTP \(code)")
            XCTAssertTrue((error.errorDescription ?? "").contains("\(code)"))
        }
    }

    // MARK: - Corpus: truncation and low content

    func testLongArticleAboveChapterThresholdIsKeptIntact() throws {
        // Distinct paragraphs totalling > 60k chars. Phase 3 raised the
        // extraction ceiling to 2M and auto-chapters longer imports later,
        // so parse() must keep the full article and not warn about shortening.
        let paragraphs = (0..<400).map { index in
            "<p>Chapter \(index) recounts the voyage in detail, describing the "
                + "weather, the crew, the cargo, and the ports visited along the "
                + "way, with notes on every harbour town from departure to arrival.</p>"
        }.joined()
        let html = page(title: "Long Read", body: "<article>\(paragraphs)</article>")
        let article = try ArticleExtractor.parse(html: html, sourceURL: sourceURL)
        XCTAssertGreaterThan(article.text.count, ArticleExtractor.maxCharacters)
        XCTAssertLessThanOrEqual(article.text.count, ArticleExtractor.maxArticleCharacters)
        XCTAssertFalse(
            article.warnings.contains { $0.lowercased().contains("shortened") },
            "warnings: \(article.warnings)"
        )
    }

    func testTruncationProducesWarning() throws {
        // Distinct long paragraphs totalling above the 2M safety ceiling.
        let body = String(
            repeating: "The harbour voyage continued past another town with notes on weather, crew, and cargo. ",
            count: 600
        )
        let paragraphs = (0..<45).map { index in
            "<p>Section \(index). \(body)</p>"
        }.joined()
        let html = page(title: "Very Long Read", body: "<article>\(paragraphs)</article>")
        let article = try ArticleExtractor.parse(html: html, sourceURL: sourceURL)
        XCTAssertLessThanOrEqual(article.text.count, ArticleExtractor.maxArticleCharacters)
        XCTAssertGreaterThan(article.text.count, ArticleExtractor.maxCharacters)
        XCTAssertTrue(
            article.warnings.contains { $0.lowercased().contains("shortened") },
            "warnings: \(article.warnings)"
        )
    }

    func testLowContentProducesWarning() throws {
        let html = page(
            title: "Brief",
            body: "<article>\(paragraph("harbour", repeats: 2))</article>"
        )
        let article = try ArticleExtractor.parse(html: html, sourceURL: sourceURL)
        XCTAssertGreaterThanOrEqual(article.text.count, 200)
        XCTAssertLessThan(article.text.count, 600)
        XCTAssertTrue(
            article.warnings.contains { $0.lowercased().contains("short amount") },
            "warnings: \(article.warnings)"
        )
    }

    func testOGTitlePreservesApostrophe() throws {
        let html = """
        <!doctype html><html><head>
        <meta property="og:title" content="Apple's New Chip | TechNews">
        </head><body><article>\(paragraph("silicon", repeats: 4))</article></body></html>
        """
        let article = try ArticleExtractor.parse(html: html, sourceURL: sourceURL)
        XCTAssertEqual(article.title, "Apple's New Chip")
    }

    func testValidatedURLRejectsEmailsAndAcceptsUppercaseTLD() async {
        XCTAssertFalse(ArticleExtractor.looksLikeSingleURL("alice@example.com"))
        XCTAssertFalse(ArticleExtractor.looksLikeSingleURL("mailto:alice@example.com"))
        XCTAssertFalse(ArticleExtractor.looksLikeSingleURL("javascript:alert(1)"))
        XCTAssertTrue(ArticleExtractor.looksLikeSingleURL("Example.COM"))
        XCTAssertTrue(ArticleExtractor.looksLikeSingleURL("BBC.CO.UK/news"))
        do {
            _ = try await ArticleExtractor.extract(from: "http://example.com/article")
            XCTFail("Expected insecureURL error")
        } catch let error as ArticleExtractionError {
            if case .insecureURL = error {
                // Expected.
            } else {
                XCTFail("Expected insecureURL, got \(error)")
            }
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testScriptPaywallPhraseAndCommentsDoNotTriggerSignal() {
        let html = """
        <html><head>
        <script>const msg = "Subscribe to continue reading"; const html = '<div class="paywall">';</script>
        <!-- already a subscriber -->
        </head><body><article><p>Free public article content.</p></article></body></html>
        """
        XCTAssertTrue(ArticleExtractor.paywallSignals(in: html).isEmpty)
    }

    func testEmptyHeadingWithImageIsNotEmitted() throws {
        let html = page(
            title: "Clean Story",
            body: "<article><h2><img src=\"hero.png\" alt=\"\"/></h2>\(paragraph("harbour", repeats: 5))</article>"
        )
        let article = try ArticleExtractor.parse(html: html, sourceURL: sourceURL)
        XCTAssertFalse(article.text.contains("## \n"), article.text)
        XCTAssertFalse(article.text.hasPrefix("## "), article.text)
    }

    // MARK: - Area 5 adversarial

    func testHiddenPaywallTextIsNotExtracted() throws {
        let hidden = paragraph("hiddensecret", repeats: 6)
        let html = page(
            title: "Story",
            body: """
            <article>
              \(paragraph("visible"))
              <div style="display:none">\(hidden)</div>
              <div aria-hidden="true">\(paragraph("ariahidden", repeats: 6))</div>
              <template>\(paragraph("templated", repeats: 6))</template>
            </article>
            """
        )
        let article = try ArticleExtractor.parse(html: html, sourceURL: sourceURL)
        XCTAssertTrue(article.text.contains("visible"))
        XCTAssertFalse(article.text.contains("hiddensecret"))
        XCTAssertFalse(article.text.contains("ariahidden"))
        XCTAssertFalse(article.text.contains("templated"))
    }

    func testBlockedHostsFailClosedRanges() {
        for host in ["intranet", "router.lan", "nas.home.arpa", "db.corp",
                     "192.0.2.1", "198.51.100.1", "203.0.113.1",
                     "2001:db8::1", "2001::1", "3fff::1", "5f00::1",
                     "host_name.example.com"] {
            XCTAssertTrue(NetworkSecurity.isBlockedHost(host), host)
        }
        XCTAssertFalse(NetworkSecurity.isBlockedHost("example.com"))
        XCTAssertFalse(NetworkSecurity.isBlockedHost("8.8.8.8"))
    }

    func testNon443PortRejected() {
        XCTAssertNil(ArticleExtractor.validatedURL(
            from: "https://example.com:8443/story"))
        XCTAssertNotNil(ArticleExtractor.validatedURL(
            from: "https://example.com:443/story"))
        XCTAssertNil(NetworkSecurity.sanitizedHTTPSURL(
            URL(string: "https://example.com:22/")!))
    }

    func testUnresolvableHostFailsClosed() {
        XCTAssertTrue(NetworkSecurity.resolvesToBlockedAddress(
            "nonexistent.invalid.example.com"))
    }

}
