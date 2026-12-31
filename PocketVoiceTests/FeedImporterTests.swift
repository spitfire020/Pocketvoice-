import XCTest
@testable import PocketVoice

/// Pure tests: fixture XML/subtitle strings and injected fetchers only.
/// No network, no pasteboard, no files.
final class FeedImporterTests: XCTestCase {

    // MARK: - RSS parsing

    private let rssFixture = """
    <?xml version="1.0" encoding="UTF-8"?>
    <rss version="2.0"
         xmlns:itunes="http://www.itunes.com/dtds/podcast-1.0.dtd"
         xmlns:podcast="https://podcastindex.org/namespace/1.0"
         xmlns:content="http://purl.org/rss/1.0/modules/content/">
      <channel>
        <title>The Daily Example</title>
        <link>https://example.com/show</link>
        <description>A show about examples.</description>
        <itunes:author>Example Media</itunes:author>
        <item>
          <title>Episode One &amp; More</title>
          <link>https://example.com/ep1</link>
          <guid>ep-1</guid>
          <pubDate>Mon, 22 Dec 2026 10:00:00 +0000</pubDate>
          <description>&lt;p&gt;Short notes.&lt;/p&gt;</description>
          <content:encoded><![CDATA[<p>Full <b>show notes</b> here.</p><p>Second paragraph.</p>]]></content:encoded>
          <enclosure url="https://example.com/ep1.mp3" type="audio/mpeg" length="123"/>
          <itunes:duration>32:10</itunes:duration>
          <podcast:transcript url="https://example.com/ep1.fr.vtt" type="text/vtt" language="fr"/>
          <podcast:transcript url="https://example.com/ep1.en.srt" type="application/x-subrip" language="en"/>
          <podcast:transcript url="https://example.com/ep1.json" type="application/json" language="en"/>
          <podcast:chapters url="https://example.com/ep1-chapters.json" type="application/json+chapters"/>
        </item>
        <item>
          <title>Episode Two</title>
          <guid>ep-2</guid>
          <pubDate>Tue, 23 Dec 2026 10:00:00 GMT</pubDate>
          <description>Notes only, no transcript.</description>
          <enclosure url="https://example.com/ep2.mp3" type="audio/mpeg"/>
        </item>
        <item>
          <title>Episode Three</title>
          <guid>ep-3</guid>
        </item>
      </channel>
    </rss>
    """

    func testRSSFixtureParsesChannelAndEpisodes() throws {
        let feed = try FeedImporter.parseFeed(
            data: Data(rssFixture.utf8),
            feedURL: URL(string: "https://example.com/feed.xml")!
        )
        XCTAssertEqual(feed.title, "The Daily Example")
        XCTAssertEqual(feed.author, "Example Media")
        XCTAssertEqual(feed.episodes.count, 3)

        let first = feed.episodes[0]
        XCTAssertEqual(first.title, "Episode One & More")
        XCTAssertNotNil(first.publishedAt)
        XCTAssertEqual(first.enclosureURL?.absoluteString, "https://example.com/ep1.mp3")
        XCTAssertEqual(first.duration, "32:10")
        XCTAssertEqual(first.chaptersURL?.absoluteString, "https://example.com/ep1-chapters.json")
        // content:encoded wins over description; HTML is stripped.
        XCTAssertTrue(first.showNotes.contains("Full show notes here."))
        XCTAssertTrue(first.showNotes.contains("Second paragraph."))
        XCTAssertFalse(first.showNotes.contains("<"))
        XCTAssertEqual(first.transcripts.count, 3)
        XCTAssertTrue(first.hasUsableTranscript)
        XCTAssertEqual(first.availabilityBadge, "Transcript")

        XCTAssertEqual(feed.episodes[1].availabilityBadge, "Show notes only")
        XCTAssertEqual(feed.episodes[2].availabilityBadge, "No text")
    }

    func testAtomFixtureParses() throws {
        let atom = """
        <?xml version="1.0" encoding="utf-8"?>
        <feed xmlns="http://www.w3.org/2005/Atom" xmlns:podcast="https://podcastindex.org/namespace/1.0">
          <title>Atom Show</title>
          <link rel="alternate" href="https://example.com/atom-show"/>
          <author><name>Atom Author</name></author>
          <entry>
            <title>Atom Episode</title>
            <id>urn:ep:1</id>
            <published>2026-12-22T10:00:00Z</published>
            <summary>Atom notes.</summary>
            <link rel="alternate" href="https://example.com/atom-ep"/>
            <link rel="enclosure" href="https://example.com/atom-ep.mp3" type="audio/mpeg"/>
            <podcast:transcript url="https://example.com/atom-ep.vtt" type="text/vtt" language="en-US"/>
          </entry>
        </feed>
        """
        let feed = try FeedImporter.parseFeed(
            data: Data(atom.utf8),
            feedURL: URL(string: "https://example.com/atom.xml")!
        )
        XCTAssertEqual(feed.title, "Atom Show")
        XCTAssertEqual(feed.author, "Atom Author")
        XCTAssertEqual(feed.episodes.count, 1)
        XCTAssertEqual(feed.episodes[0].showNotes, "Atom notes.")
        XCTAssertEqual(feed.episodes[0].enclosureURL?.absoluteString, "https://example.com/atom-ep.mp3")
        XCTAssertTrue(feed.episodes[0].hasUsableTranscript)
    }

    func testHTMLIsNotAFeed() {
        XCTAssertThrowsError(try FeedImporter.parseFeed(
            data: Data("<!DOCTYPE html><html><body>hi</body></html>".utf8),
            feedURL: URL(string: "https://example.com/")!
        )) { error in
            XCTAssertEqual(error as? FeedImportError, .notFeed)
        }
    }

    // MARK: - Transcript selection

    func testTranscriptSelectionPrefersEnglishThenVTT() throws {
        let feed = try FeedImporter.parseFeed(
            data: Data(rssFixture.utf8),
            feedURL: URL(string: "https://example.com/feed.xml")!
        )
        let selected = FeedImporter.selectTranscript(from: feed.episodes[0].transcripts)
        // English SRT beats French VTT and English JSON (unsupported).
        XCTAssertEqual(selected?.url.absoluteString, "https://example.com/ep1.en.srt")

        let links = [
            FeedTranscriptLink(url: URL(string: "https://e.com/a.txt")!, type: "text/plain", language: "en"),
            FeedTranscriptLink(url: URL(string: "https://e.com/a.vtt")!, type: "text/vtt", language: "en"),
            FeedTranscriptLink(url: URL(string: "https://e.com/a.srt")!, type: "application/x-subrip", language: nil),
        ]
        XCTAssertEqual(
            FeedImporter.selectTranscript(from: links)?.url.absoluteString,
            "https://e.com/a.vtt"
        )
        XCTAssertNil(FeedImporter.selectTranscript(from: [
            FeedTranscriptLink(url: URL(string: "https://e.com/a.json")!, type: "application/json", language: "en"),
        ]))
    }

    // MARK: - Show-notes fallback

    func testShowNotesFallbackCarriesWarning() throws {
        let feed = try FeedImporter.parseFeed(
            data: Data(rssFixture.utf8),
            feedURL: URL(string: "https://example.com/feed.xml")!
        )
        let imported = FeedImporter.makeImportedText(
            episode: feed.episodes[1], feed: feed, transcript: nil, transcriptLink: nil)
        XCTAssertEqual(imported.title, "Episode Two")
        XCTAssertEqual(imported.text, "Notes only, no transcript.")
        XCTAssertTrue(imported.warnings.contains { $0.contains("show notes") })
        XCTAssertTrue(imported.warnings.contains { $0.contains("No transcript") })
    }

    func testImportEpisodeFallsBackWhenTranscriptDownloadFails() async throws {
        let feed = try FeedImporter.parseFeed(
            data: Data(rssFixture.utf8),
            feedURL: URL(string: "https://example.com/feed.xml")!
        )
        let importer = FeedImporter { _ in throw FeedImportError.httpStatus(404) }
        let imported = try await importer.importEpisode(feed.episodes[0], from: feed)
        XCTAssertTrue(imported.text.contains("Full show notes"))
        XCTAssertTrue(imported.warnings.contains { $0.contains("couldn't be downloaded") })
    }

    func testImportEpisodeUsesInjectedTranscript() async throws {
        let feed = try FeedImporter.parseFeed(
            data: Data(rssFixture.utf8),
            feedURL: URL(string: "https://example.com/feed.xml")!
        )
        let srt = """
        1
        00:00:00,000 --> 00:00:02,000
        Hello from the transcript.

        2
        00:00:06,000 --> 00:00:08,000
        After a pause.
        """
        let importer = FeedImporter { url in
            XCTAssertEqual(url.absoluteString, "https://example.com/ep1.en.srt")
            return Data(srt.utf8)
        }
        let imported = try await importer.importEpisode(feed.episodes[0], from: feed)
        XCTAssertEqual(imported.text, "Hello from the transcript.\n\nAfter a pause.")
        XCTAssertFalse(imported.warnings.contains { $0.contains("show notes instead") })
    }

    func testEpisodeWithNoTextThrows() async throws {
        let feed = try FeedImporter.parseFeed(
            data: Data(rssFixture.utf8),
            feedURL: URL(string: "https://example.com/feed.xml")!
        )
        let importer = FeedImporter { _ in Data() }
        do {
            _ = try await importer.importEpisode(feed.episodes[2], from: feed)
            XCTFail("expected noTextAvailable")
        } catch let error as FeedImportError {
            XCTAssertEqual(error, .noTextAvailable)
        }
    }

    // MARK: - Subtitles

    func testSRTStripsCuesTagsAndRollingDuplicates() {
        let srt = """
        1
        00:00:00,000 --> 00:00:01,500
        <i>Hello</i> world

        2
        00:00:01,500 --> 00:00:03,000
        Hello world this is

        3
        00:00:03,000 --> 00:00:04,500
        Hello world this is a test

        4
        00:00:04,500 --> 00:00:06,000
        Hello world this is a test

        5
        00:00:10,000 --> 00:00:12,000
        A new paragraph after a pause.
        """
        let result = SubtitleParser.parse(srt)
        XCTAssertEqual(result.format, .srt)
        XCTAssertEqual(
            result.text,
            "Hello world this is a test\n\nA new paragraph after a pause."
        )
        XCTAssertTrue(result.warnings.contains { $0.contains("duplicate") })
    }

    func testVTTStripsHeaderNotesIdentifiersAndSettings() {
        let vtt = """
        WEBVTT - Episode captions

        NOTE
        Generated captions, do not edit.

        cue-1
        00:00.000 --> 00:02.000 align:start position:0%
        <v Host>Welcome back</v> to the show

        00:02.500 --> 00:04.000
        welcome back to the show everyone

        00:09.000 --> 00:11.000
        Today we talk about feeds.
        """
        XCTAssertEqual(SubtitleParser.detectFormat(in: vtt), .vtt)
        let result = SubtitleParser.parse(vtt)
        XCTAssertEqual(result.format, .vtt)
        XCTAssertEqual(
            result.text,
            "Welcome back to the show everyone\n\nToday we talk about feeds."
        )
    }

    func testRollingOverlapKeepsOnlyNewWords() {
        let srt = """
        1
        00:00:00,000 --> 00:00:02,000
        the quick brown fox jumps

        2
        00:00:02,000 --> 00:00:04,000
        brown fox jumps over the fence
        """
        let result = SubtitleParser.parse(srt)
        XCTAssertEqual(result.text, "the quick brown fox jumps over the fence")
    }

    func testPlainTimestampedTranscript() {
        let plain = """
        [00:00] Hello and welcome.
        [00:04] Today is a good day for a long walk outside.
        [00:30] Much later, after a long pause in the recording, we continue.
        """
        XCTAssertEqual(SubtitleParser.detectFormat(in: plain), .plain)
        let result = SubtitleParser.parse(plain)
        XCTAssertTrue(result.text.hasPrefix("Hello and welcome."))
        XCTAssertFalse(result.text.contains("[00:"))
        XCTAssertTrue(result.text.contains("\n\nMuch later"))
    }

    func testOrdinaryProseIsNotDetectedAsSubtitles() {
        let prose = "This is an ordinary paragraph.\n\nIt has two parts and no timestamps at all."
        XCTAssertNil(SubtitleParser.detectFormat(in: prose))
        XCTAssertFalse(SubtitleParser.looksLikeSubtitles(prose))
    }

    // MARK: - URL classification

    func testYouTubeDetection() {
        XCTAssertEqual(
            FeedImporter.classify("https://www.youtube.com/watch?v=abc123XYZ"),
            .youtube(URL(string: "https://www.youtube.com/watch?v=abc123XYZ")!, videoID: "abc123XYZ")
        )
        if case .youtube(_, let videoID) = FeedImporter.classify("https://youtu.be/abc123XYZ") {
            XCTAssertEqual(videoID, "abc123XYZ")
        } else {
            XCTFail("youtu.be should classify as YouTube")
        }
        if case .youtube = FeedImporter.classify("https://www.youtube.com/shorts/abc123XYZ") {
        } else {
            XCTFail("shorts should classify as YouTube")
        }
        // A channel RSS feed is a feed, not a video.
        if case .feed = FeedImporter.classify(
            "https://www.youtube.com/feeds/videos.xml?channel_id=UC123") {
        } else {
            XCTFail("YouTube channel feed should classify as feed")
        }
    }

    func testSpotifyAndAppleAndFeedClassification() {
        if case .spotify = FeedImporter.classify("https://open.spotify.com/episode/abc123") {
        } else { XCTFail("Spotify episode should classify as spotify") }
        if case .spotify = FeedImporter.classify("spotify:show:abc123") {
        } else { XCTFail("spotify: URI should classify as spotify") }

        if case .applePodcasts(_, let podcastID) = FeedImporter.classify(
            "https://podcasts.apple.com/us/podcast/the-daily-example/id123456789?i=987654321") {
            XCTAssertEqual(podcastID, "123456789")
        } else { XCTFail("Apple Podcasts link should classify as applePodcasts") }

        for feedURL in [
            "https://example.com/podcast/feed.xml",
            "https://example.com/feed",
            "https://feeds.example.com/show",
            "feed://example.com/show.rss",
            "https://anchor.fm/s/123/podcast/rss",
        ] {
            if case .feed = FeedImporter.classify(feedURL) {
            } else { XCTFail("\(feedURL) should classify as feed") }
        }

        if case .article = FeedImporter.classify("https://example.com/blog/a-post") {
        } else { XCTFail("ordinary page should classify as article") }
    }

    func testITunesLookupParsing() {
        let json = """
        {"resultCount":1,"results":[{"feedUrl":"https://example.com/feed.xml","collectionName":"Show"}]}
        """
        XCTAssertEqual(
            FeedImporter.feedURL(fromITunesLookupData: Data(json.utf8))?.absoluteString,
            "https://example.com/feed.xml"
        )
        XCTAssertNil(FeedImporter.feedURL(fromITunesLookupData: Data("{}".utf8)))
    }

    func testBlockedHosts() {
        XCTAssertTrue(FeedImporter.isBlockedHost("localhost"))
        XCTAssertTrue(FeedImporter.isBlockedHost("localhost."))
        XCTAssertTrue(FeedImporter.isBlockedHost("192.168.1.10"))
        XCTAssertTrue(FeedImporter.isBlockedHost("10.0.0.5"))
        XCTAssertTrue(FeedImporter.isBlockedHost("100.64.0.1"))
        XCTAssertTrue(FeedImporter.isBlockedHost("::"))
        XCTAssertTrue(FeedImporter.isBlockedHost("::1"))
        XCTAssertTrue(FeedImporter.isBlockedHost("::ffff:127.0.0.1"))
        XCTAssertTrue(FeedImporter.isBlockedHost("::ffff:10.0.0.1"))
        XCTAssertTrue(FeedImporter.isBlockedHost("fe80::1%en0"))
        XCTAssertFalse(FeedImporter.isBlockedHost("example.com"))
    }

    func testWhitespaceBlankLinesSplitCueBlocks() {
        let srt = "1\n00:00:00,000 --> 00:00:01,000\nFirst cue.\n   \n2\n00:00:05,000 --> 00:00:06,000\nSecond cue."
        let result = SubtitleParser.parse(srt, format: .srt)
        XCTAssertEqual(result.cueCount, 2)
        XCTAssertEqual(result.text, "First cue.\n\nSecond cue.")
    }

    func testPlainTextTranscriptPreservesBlankLineParagraphs() {
        let plain = "First line.\nSecond line.\n\nNew paragraph."
        let result = SubtitleParser.parse(plain, format: .plain)
        XCTAssertEqual(result.text, "First line. Second line.\n\nNew paragraph.")
    }

    func testRelativeURLsAtomXHTMLAndNestedElements() throws {
        let atom = """
        <?xml version="1.0" encoding="utf-8"?>
        <feed xmlns="http://www.w3.org/2005/Atom" xmlns:podcast="https://podcastindex.org/namespace/1.0">
          <title>Relative Feed</title>
          <entry>
            <title>Real Episode Title</title>
            <image><title>Wrong Nested Title</title></image>
            <id>rel-1</id>
            <link rel="alternate" href="/episodes/1"/>
            <link rel="enclosure" href="/audio/1.mp3"/>
            <podcast:transcript url="transcripts/1.vtt" type="text/vtt" language="en"/>
            <content type="xhtml"><div xmlns="http://www.w3.org/1999/xhtml"><p>First para.</p><p>Second para.</p></div></content>
          </entry>
        </feed>
        """
        let feed = try FeedImporter.parseFeed(
            data: Data(atom.utf8),
            feedURL: URL(string: "https://example.com/podcasts/feed.xml")!
        )
        XCTAssertEqual(feed.episodes.count, 1)
        let ep = feed.episodes[0]
        XCTAssertEqual(ep.title, "Real Episode Title")
        XCTAssertEqual(ep.link?.absoluteString, "https://example.com/episodes/1")
        XCTAssertEqual(ep.enclosureURL?.absoluteString, "https://example.com/audio/1.mp3")
        XCTAssertEqual(ep.transcripts.first?.url.absoluteString, "https://example.com/podcasts/transcripts/1.vtt")
        XCTAssertEqual(ep.showNotes, "First para.\n\nSecond para.")
    }

    func testImportEpisodeRethrowsCancellation() async throws {
        let feed = try FeedImporter.parseFeed(
            data: Data(rssFixture.utf8),
            feedURL: URL(string: "https://example.com/feed.xml")!
        )
        let cancellingImporter = FeedImporter { _ in throw CancellationError() }
        do {
            _ = try await cancellingImporter.importEpisode(feed.episodes[0], from: feed)
            XCTFail("Expected CancellationError")
        } catch is CancellationError {
            // Expected
        }

        let urlCancelledImporter = FeedImporter { _ in throw URLError(.cancelled) }
        do {
            _ = try await urlCancelledImporter.importEpisode(feed.episodes[0], from: feed)
            XCTFail("Expected CancellationError for URLError(.cancelled)")
        } catch is CancellationError {
            // Expected
        }
    }

    // MARK: - Area 5 adversarial

    func testApplePodcastIDInjectionRejected() {
        XCTAssertNil(FeedImporter.applePodcastID(
            from: URL(string: "https://podcasts.apple.com/us/podcast/x?id=123&entity=album")!))
        XCTAssertNil(FeedImporter.applePodcastID(
            from: URL(string: "https://podcasts.apple.com/us/podcast/x?id=abc")!))
        XCTAssertEqual(FeedImporter.applePodcastID(
            from: URL(string: "https://podcasts.apple.com/us/podcast/x?id=12345")!),
            "12345")
    }

    func testSubtitleTimestampValidationAndLongHours() {
        XCTAssertNil(SubtitleParser.parseTimestamp("00:99:00"))
        XCTAssertNil(SubtitleParser.parseTimestamp("00:00:99"))
        XCTAssertEqual(SubtitleParser.parseTimestamp("100:00:00"), 360_000)
        let single = SubtitleParser.parse(
            "1\n00:00:01,000 --> 00:00:02,000\nOnly cue.")
        XCTAssertEqual(single.text, "Only cue.")
    }

    func testTranscriptFallbackTriesNextLink() async throws {
        let feed = try FeedImporter.parseFeed(
            data: Data(rssFixture.utf8),
            feedURL: URL(string: "https://example.com/feed.xml")!)
        var episode = feed.episodes[0]
        episode.transcripts = [
            FeedTranscriptLink(
                url: URL(string: "https://example.com/bad.vtt")!,
                type: "text/vtt", language: "en", rel: nil),
            FeedTranscriptLink(
                url: URL(string: "https://example.com/good.srt")!,
                type: "application/x-subrip", language: "en", rel: nil),
        ]
        let importer = FeedImporter { url in
            if url.absoluteString.contains("bad") {
                throw FeedImportError.httpStatus(404)
            }
            return Data("1\n00:00:01,000 --> 00:00:03,000\nRecovered transcript line.".utf8)
        }
        let imported = try await importer.importEpisode(episode, from: feed)
        XCTAssertTrue(imported.text.contains("Recovered transcript"))
    }

    func testFeedDateNamedZoneAndTwoDigitYear() {
        XCTAssertNotNil(FeedImporter.parseFeedDate(
            "Mon, 01 Jan 24 10:00:00 EST"))
        XCTAssertNotNil(FeedImporter.parseFeedDate(
            "Mon, 01 Jan 2024 10:00:00 PST"))
    }

    func testDuplicateEpisodeIDsDisambiguated() throws {
        let rss = """
        <?xml version="1.0"?><rss version="2.0"><channel><title>S</title>
        <item><title>A</title><guid>same</guid><pubDate>Mon, 01 Jan 2024 10:00:00 +0000</pubDate><description>Notes A here.</description></item>
        <item><title>B</title><guid>same</guid><pubDate>Mon, 01 Jan 2024 10:00:00 +0000</pubDate><description>Notes B here.</description></item>
        </channel></rss>
        """
        let feed = try FeedImporter.parseFeed(
            data: Data(rss.utf8),
            feedURL: URL(string: "https://example.com/feed.xml")!)
        XCTAssertEqual(Set(feed.episodes.map(\.id)).count, 2)
    }

}
