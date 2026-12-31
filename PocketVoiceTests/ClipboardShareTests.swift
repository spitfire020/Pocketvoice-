import XCTest
@testable import PocketVoice

/// Pure tests for the clipboard share payload and activation gate.
/// No pasteboard access: parsing, expiry, and the read/no-read
/// decision are all value logic.
final class ClipboardShareTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    func testEncodeParseRoundTrip() {
        let payload = ClipboardSharePayload(
            title: "Harbour Plan",
            sourceURL: "https://example.com/story",
            body: "The full article text lives here.",
            expiresAt: nil
        )
        let encoded = payload.encodedString(now: now)
        XCTAssertTrue(encoded.hasPrefix("PocketVoiceShare:v1\n"))
        guard case .valid(let parsed) = ClipboardSharePayload.parse(encoded, now: now) else {
            return XCTFail("expected valid payload")
        }
        XCTAssertEqual(parsed.title, "Harbour Plan")
        XCTAssertEqual(parsed.sourceURL, "https://example.com/story")
        XCTAssertEqual(parsed.body, "The full article text lives here.")
        XCTAssertEqual(
            parsed.expiresAt,
            now.addingTimeInterval(ClipboardSharePayload.timeToLive)
        )
        XCTAssertFalse(parsed.isURLBody)
    }

    func testURLBodyPayload() {
        let payload = ClipboardSharePayload(
            title: nil, sourceURL: nil,
            body: "https://example.com/story", expiresAt: nil
        )
        let encoded = payload.encodedString(now: now)
        guard case .valid(let parsed) = ClipboardSharePayload.parse(encoded, now: now) else {
            return XCTFail("expected valid payload")
        }
        XCTAssertTrue(parsed.isURLBody)
        XCTAssertNil(parsed.title)
    }

    func testLegacyPayloadWithoutExpiryIsRejected() {
        // Area 5 trust boundary: no-expiry payloads (legacy or forged)
        // must not stay importable forever.
        let legacy = "PocketVoiceShare:v1\nTitle: Old Share\nURL: https://example.com/a\n---\nLegacy body text."
        XCTAssertEqual(
            ClipboardSharePayload.parse(legacy, now: now), .expired)
    }

    func testExpiredPayloadIsRejected() {
        let payload = ClipboardSharePayload(
            title: nil, sourceURL: nil, body: "Stale text",
            expiresAt: now.addingTimeInterval(60)
        )
        let encoded = payload.encodedString(now: now)
        guard case .valid = ClipboardSharePayload.parse(
            encoded, now: now.addingTimeInterval(59)
        ) else {
            return XCTFail("payload should be valid before expiry")
        }
        XCTAssertEqual(
            ClipboardSharePayload.parse(encoded, now: now.addingTimeInterval(60)),
            .expired,
            "expiry instant itself is expired"
        )
        XCTAssertEqual(
            ClipboardSharePayload.parse(encoded, now: now.addingTimeInterval(3_600)),
            .expired
        )
    }

    func testNonPayloadAndEmptyBody() {
        XCTAssertEqual(
            ClipboardSharePayload.parse("Just some copied text", now: now),
            .notSharePayload
        )
        XCTAssertEqual(
            ClipboardSharePayload.parse("https://example.com/story", now: now),
            .notSharePayload,
            "a bare copied URL is not a share payload and must not be read on activation"
        )
        XCTAssertEqual(
            ClipboardSharePayload.parse("PocketVoiceShare:v1\n---\n   ", now: now),
            .expired,
            "no Expires header is rejected before the empty-body check"
        )
        let emptyBody = "PocketVoiceShare:v1\nExpires: \(Int(now.timeIntervalSince1970) + 600)\n---\n   "
        XCTAssertEqual(
            ClipboardSharePayload.parse(emptyBody, now: now),
            .empty
        )
    }

    func testHeaderValuesAreSanitised() {
        let payload = ClipboardSharePayload(
            title: "Line one\nExpires: 1",
            sourceURL: "https://example.com/a\n---\ninjected",
            body: "Real body",
            expiresAt: nil
        )
        let encoded = payload.encodedString(now: now)
        guard case .valid(let parsed) = ClipboardSharePayload.parse(encoded, now: now) else {
            return XCTFail("expected valid payload")
        }
        XCTAssertEqual(parsed.body, "Real body")
        XCTAssertEqual(
            parsed.expiresAt,
            now.addingTimeInterval(ClipboardSharePayload.timeToLive),
            "a newline in the title must not forge an Expires header"
        )
    }

    func testBodyWithSeparatorLineSurvives() {
        let body = "First part.\n---\nSecond part after a rule."
        let payload = ClipboardSharePayload(
            title: "T", sourceURL: nil, body: body, expiresAt: nil
        )
        guard case .valid(let parsed) = ClipboardSharePayload.parse(
            payload.encodedString(now: now), now: now
        ) else {
            return XCTFail("expected valid payload")
        }
        XCTAssertEqual(parsed.body, body)
    }

    // MARK: - Activation gate

    func testGateIgnoresUnchangedClipboard() {
        XCTAssertEqual(
            ClipboardGate.decision(
                changeCount: 7, lastSeenChangeCount: 7,
                hasSharePayloadType: true, detectedProbableWebURL: false),
            .ignoreUnchanged
        )
    }

    func testGateNeverReadsUnrelatedCopies() {
        // Copied text: no share type, no URL pattern -> do not read.
        XCTAssertEqual(
            ClipboardGate.decision(
                changeCount: 8, lastSeenChangeCount: 7,
                hasSharePayloadType: false, detectedProbableWebURL: false),
            .ignoreNotSharePayload(detectedProbableWebURL: false)
        )
        // Copied URL: pattern detected, but still not read or
        // auto-imported on activation (no paste prompt).
        XCTAssertEqual(
            ClipboardGate.decision(
                changeCount: 8, lastSeenChangeCount: 7,
                hasSharePayloadType: false, detectedProbableWebURL: true),
            .ignoreNotSharePayload(detectedProbableWebURL: true)
        )
    }

    // MARK: - Live Activity progress state

    func testNowPlayingProgressClampsAndRejectsNonFinite() {
        let over = NowPlayingAttributes.ContentState(
            title: "T", isPlaying: true, elapsed: 90, duration: 60)
        XCTAssertEqual(over.safeElapsed, 60)
        XCTAssertEqual(over.progressFraction, 1)
        XCTAssertNil(over.progressInterval(), "finished clip has no ticking interval")

        let nan = NowPlayingAttributes.ContentState(
            title: "T", isPlaying: true, elapsed: .nan, duration: .infinity)
        XCTAssertEqual(nan.safeDuration, 0)
        XCTAssertEqual(nan.safeElapsed, 0)
        XCTAssertEqual(nan.progressFraction, 0)
        XCTAssertNil(nan.progressInterval())

        let paused = NowPlayingAttributes.ContentState(
            title: "T", isPlaying: false, elapsed: 10, duration: 60)
        XCTAssertNil(paused.progressInterval(), "paused bar stays static")

        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let playing = NowPlayingAttributes.ContentState(
            title: "T", isPlaying: true, elapsed: 10, duration: 60)
        let interval = playing.progressInterval(now: now)
        XCTAssertEqual(interval?.lowerBound, now.addingTimeInterval(-10))
        XCTAssertEqual(interval?.upperBound, now.addingTimeInterval(50))
        XCTAssertEqual(playing.clipKey, "")

        let keyed = NowPlayingAttributes.ContentState(
            title: "T", isPlaying: true, elapsed: 0, duration: 10, clipKey: "clip-123")
        XCTAssertEqual(keyed.clipKey, "clip-123")
    }

    func testGateReadsOnlySharePayload() {
        XCTAssertEqual(
            ClipboardGate.decision(
                changeCount: 8, lastSeenChangeCount: 7,
                hasSharePayloadType: true, detectedProbableWebURL: false),
            .readSharePayload
        )
        XCTAssertEqual(
            ClipboardGate.decision(
                changeCount: 8, lastSeenChangeCount: 7,
                hasSharePayloadType: true, detectedProbableWebURL: true),
            .readSharePayload
        )
    }

    // MARK: - Area 5 adversarial

    func testFarFutureExpiryRejected() {
        let forged = "PocketVoiceShare:v1\nExpires: 9999999999\n---\nBody text here."
        XCTAssertEqual(ClipboardSharePayload.parse(forged, now: now), .expired)
    }

    func testDuplicateExpiryHeaderRejected() {
        let expiry = Int(now.addingTimeInterval(600).timeIntervalSince1970)
        let forged = "PocketVoiceShare:v1\nExpires: \(expiry)\nExpires: \(expiry + 86_400)\n---\nBody."
        XCTAssertEqual(ClipboardSharePayload.parse(forged, now: now), .expired)
    }

    func testMarkerMustBeWholeLine() {
        XCTAssertEqual(
            ClipboardSharePayload.parse(
                "PocketVoiceShare:v1evil\nExpires: 9999999999\n---\nBody", now: now),
            .notSharePayload)
    }

    func testStoredURLStripsCredentialsAndTokens() {
        XCTAssertEqual(
            ClipboardSharePayload.sanitizedStoredURLString(
                "https://user:pass@example.com/a?api_key=secret&x=1#frag"),
            "https://example.com/a?x=1")
        XCTAssertNil(ClipboardSharePayload.sanitizedStoredURLString(
            "javascript:alert(1)"))
        XCTAssertNil(ClipboardSharePayload.sanitizedStoredURLString(
            "file:///etc/passwd"))
    }

    func testInboxQueueAppendsAndClearsByID() throws {
        let suite = "area5-test-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let first = SharedInboxRecord(
            createdAt: now, text: "First share", url: nil,
            title: nil, sourceURL: nil)
        let second = SharedInboxRecord(
            createdAt: now, text: nil, url: "https://example.com/a",
            title: nil, sourceURL: nil)
        XCTAssertTrue(SharedInboxQueue.append(first, to: defaults, now: now))
        XCTAssertTrue(SharedInboxQueue.append(second, to: defaults, now: now))
        XCTAssertEqual(SharedInboxQueue.load(from: defaults, now: now).count, 2,
                       "second share must not overwrite the first")
        SharedInboxQueue.remove(ids: [first.id], from: defaults, now: now)
        let remaining = SharedInboxQueue.load(from: defaults, now: now)
        XCTAssertEqual(remaining.map(\.id), [second.id],
                       "clear-by-ID must not delete a later share")
        XCTAssertTrue(SharedInboxQueue.load(
            from: defaults, now: now.addingTimeInterval(3_600)).isEmpty,
            "queued shares expire")
    }

    // Crafted/restored queue data bypasses record init caps:
    // load re-sanitises, dedupes and bounds the count.
    func testInboxQueueLoadSanitizesCraftedRecords() throws {
        let suite = "area5-crafted-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var records: [SharedInboxRecord] = []
        for index in 0..<15 {
            var record = SharedInboxRecord(
                createdAt: now, text: "Share \(index)", url: nil,
                title: String(repeating: "t", count: 900),
                sourceURL: "https://user:pw@example.com/a?token=secret")
            record.title = String(repeating: "t", count: 900)
            record.sourceURL = "https://user:pw@example.com/a?token=secret"
            records.append(record)
        }
        records.append(records[0])
        defaults.set(try JSONEncoder().encode(records),
                     forKey: SharedInboxQueue.defaultsKey)
        let loaded = SharedInboxQueue.load(from: defaults, now: now)
        XCTAssertEqual(loaded.count, SharedInboxQueue.maxRecords)
        XCTAssertTrue(loaded.allSatisfy { ($0.title?.count ?? 0) <= 200 })
        XCTAssertTrue(loaded.allSatisfy {
            !($0.sourceURL?.contains("secret") ?? false)
                && !($0.sourceURL?.contains("pw@") ?? false)
        })
    }
}
