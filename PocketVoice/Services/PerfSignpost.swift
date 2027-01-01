import Foundation
import os

/// Local-only performance instrumentation facade.
///
/// One place owns every signpost so call sites cannot scatter timers
/// or leak content into diagnostics:
///
/// - Interval and event names come from closed enums. There is no
///   `String` parameter anywhere in this API, so text, titles, file
///   names and URLs cannot be attached to a signpost by construction.
///   The only metadata is an integer count or a coarse count bucket.
/// - Signposts are emitted through `OSSignposter` under the app
///   subsystem. When nothing is recording (the normal case) the
///   system treats begin/end/emit as near-zero-cost no-ops, so these
///   ship in Release and are available to Instruments / MetricKit
///   signpost histograms on device.
/// - Nothing here performs network or file IO, and nothing leaves
///   the device. The optional in-memory aggregation (off by default)
///   exists for a future user-shared Diagnostics export and for
///   tests; it stores only per-interval counts and durations keyed
///   by the fixed interval names below.
///
/// See docs/PERFORMANCE.md for the measurement procedure and the
/// privacy gate in scripts/ci/check_config.py that pins this shape.
enum PerfSignpost {

    static let subsystem = "com.vignesh.pocketvoice"

    enum Category: String, CaseIterable, Sendable {
        case launch = "Launch"
        case tts = "TTS"
        case reader = "Reader"
        case `import` = "Import"
        case storage = "Storage"
        case ui = "UI"
        case queue = "Queue"
    }

    /// Every measured interval. Adding a case is the only way to
    /// add a signpost; names are stable because baselines and
    /// MetricKit histograms key on them.
    enum Interval: String, CaseIterable, Sendable {
        // Launch / UI
        case storeInit = "launch.storeInit"
        case storeHydration = "launch.storeHydration"
        case firstFrame = "launch.firstFrame"
        case tabSwitch = "ui.tabSwitch"
        case librarySearch = "ui.librarySearch"
        case libraryValidation = "ui.libraryValidation"
        case libraryBatchValidation = "ui.libraryBatchValidation"
        // Reader / playback
        case readerOpen = "reader.open"
        case readerHighlight = "reader.highlight"
        case sentenceDecode = "reader.sentenceDecode"
        case sentenceSchedule = "reader.sentenceSchedule"
        case sentenceGenToAudible = "reader.sentenceGenToAudible"
        // TTS / generation
        case ttsSentence = "tts.sentence"
        case ttsChapter = "tts.chapter"
        case sentenceGenerate = "tts.sentenceGenerate"
        case sentenceDurable = "tts.sentenceDurable"
        case cloneEncode = "tts.cloneEncode"
        case modelLoad = "tts.modelLoad"
        case modelDownload = "tts.modelDownload"
        case packScan = "tts.packScan"
        case packPrepare = "tts.packPrepare"
        case packSwap = "tts.packSwap"
        case packDelete = "tts.packDelete"
        // Cache-key / fingerprint split
        case cacheKeyVoice = "storage.cacheKeyVoice"
        case cacheKeySettings = "storage.cacheKeySettings"
        case cacheKeyFingerprint = "storage.cacheKeyFingerprint"
        case cacheKeyTextHash = "storage.cacheKeyTextHash"
        case cacheStore = "storage.cacheStore"
        case cachePrune = "storage.cachePrune"
        // Manifest / resume persistence split
        case manifestSave = "storage.manifestSave"
        case manifestRemove = "storage.manifestRemove"
        case resumePersist = "storage.resumePersist"
        case resumeReload = "storage.resumeReload"
        case resumeHash = "storage.resumeHash"
        case resumeMutate = "storage.resumeMutate"
        case resumeJSON = "storage.resumeJSON"
        case resumeBackup = "storage.resumeBackup"
        case resumeSchema = "storage.resumeSchema"
        case storeLoad = "storage.storeLoad"
        case storeSave = "storage.storeSave"
        // Import
        case importParse = "import.parse"
        case importOCR = "import.ocr"
        case docxParse = "import.docxParse"
        case imageDecode = "import.imageDecode"
        // Queue
        case queueSave = "queue.save"
        case queueBulk = "queue.bulk"

        var category: Category {
            switch self {
            case .storeInit, .storeHydration, .firstFrame:
                return .launch
            case .tabSwitch, .librarySearch, .libraryValidation,
                 .libraryBatchValidation:
                return .ui
            case .readerOpen, .readerHighlight, .sentenceDecode,
                 .sentenceSchedule, .sentenceGenToAudible:
                return .reader
            case .ttsSentence, .ttsChapter, .sentenceGenerate,
                 .sentenceDurable, .cloneEncode, .modelLoad,
                 .modelDownload, .packScan, .packPrepare, .packSwap,
                 .packDelete:
                return .tts
            case .cacheKeyVoice, .cacheKeySettings, .cacheKeyFingerprint,
                 .cacheKeyTextHash, .cacheStore, .cachePrune,
                 .manifestSave, .manifestRemove, .resumePersist,
                 .resumeReload, .resumeHash, .resumeMutate, .resumeJSON,
                 .resumeBackup, .resumeSchema, .storeLoad, .storeSave:
                return .storage
            case .importParse, .importOCR, .docxParse, .imageDecode:
                return .import
            case .queueSave, .queueBulk:
                return .queue
            }
        }

        /// `OSSignposter` names must be `StaticString`; the switch
        /// keeps every name a compile-time literal.
        var signpostName: StaticString {
            switch self {
            case .storeInit: return "launch.storeInit"
            case .storeHydration: return "launch.storeHydration"
            case .firstFrame: return "launch.firstFrame"
            case .tabSwitch: return "ui.tabSwitch"
            case .librarySearch: return "ui.librarySearch"
            case .libraryValidation: return "ui.libraryValidation"
            case .libraryBatchValidation: return "ui.libraryBatchValidation"
            case .readerOpen: return "reader.open"
            case .readerHighlight: return "reader.highlight"
            case .sentenceDecode: return "reader.sentenceDecode"
            case .sentenceSchedule: return "reader.sentenceSchedule"
            case .sentenceGenToAudible: return "reader.sentenceGenToAudible"
            case .ttsSentence: return "tts.sentence"
            case .ttsChapter: return "tts.chapter"
            case .sentenceGenerate: return "tts.sentenceGenerate"
            case .sentenceDurable: return "tts.sentenceDurable"
            case .cloneEncode: return "tts.cloneEncode"
            case .modelLoad: return "tts.modelLoad"
            case .modelDownload: return "tts.modelDownload"
            case .packScan: return "tts.packScan"
            case .packPrepare: return "tts.packPrepare"
            case .packSwap: return "tts.packSwap"
            case .packDelete: return "tts.packDelete"
            case .cacheKeyVoice: return "storage.cacheKeyVoice"
            case .cacheKeySettings: return "storage.cacheKeySettings"
            case .cacheKeyFingerprint: return "storage.cacheKeyFingerprint"
            case .cacheKeyTextHash: return "storage.cacheKeyTextHash"
            case .cacheStore: return "storage.cacheStore"
            case .cachePrune: return "storage.cachePrune"
            case .manifestSave: return "storage.manifestSave"
            case .manifestRemove: return "storage.manifestRemove"
            case .resumePersist: return "storage.resumePersist"
            case .resumeReload: return "storage.resumeReload"
            case .resumeHash: return "storage.resumeHash"
            case .resumeMutate: return "storage.resumeMutate"
            case .resumeJSON: return "storage.resumeJSON"
            case .resumeBackup: return "storage.resumeBackup"
            case .resumeSchema: return "storage.resumeSchema"
            case .storeLoad: return "storage.storeLoad"
            case .storeSave: return "storage.storeSave"
            case .importParse: return "import.parse"
            case .importOCR: return "import.ocr"
            case .docxParse: return "import.docxParse"
            case .imageDecode: return "import.imageDecode"
            case .queueSave: return "queue.save"
            case .queueBulk: return "queue.bulk"
            }
        }
    }

    /// Point events (no duration).
    enum Event: String, CaseIterable, Sendable {
        case cacheHit = "storage.cacheHit"
        case cacheMiss = "storage.cacheMiss"
        case bufferingBegin = "reader.bufferingBegin"
        case bufferingEnd = "reader.bufferingEnd"
        case audioUnderrun = "reader.audioUnderrun"
        case audioFirstSample = "reader.audioFirstSample"
        case bankLow = "reader.bankLow"
        case thermalChange = "tts.thermalChange"
        case rowBody = "ui.rowBody"
        case hitch = "ui.hitch"

        var category: Category {
            switch self {
            case .cacheHit, .cacheMiss:
                return .storage
            case .bufferingBegin, .bufferingEnd, .audioUnderrun,
                 .audioFirstSample, .bankLow:
                return .reader
            case .thermalChange:
                return .tts
            case .rowBody, .hitch:
                return .ui
            }
        }

        var signpostName: StaticString {
            switch self {
            case .cacheHit: return "storage.cacheHit"
            case .cacheMiss: return "storage.cacheMiss"
            case .bufferingBegin: return "reader.bufferingBegin"
            case .bufferingEnd: return "reader.bufferingEnd"
            case .audioUnderrun: return "reader.audioUnderrun"
            case .audioFirstSample: return "reader.audioFirstSample"
            case .bankLow: return "reader.bankLow"
            case .thermalChange: return "tts.thermalChange"
            case .rowBody: return "ui.rowBody"
            case .hitch: return "ui.hitch"
            }
        }
    }

    /// Counters: values are summed in the aggregation snapshot and
    /// emitted as signpost events. Counts/bytes/durations only.
    enum Counter: String, CaseIterable, Sendable {
        case bytesHashed = "storage.bytesHashed"
        case entriesScanned = "storage.entriesScanned"
        case manifestBytesWritten = "storage.manifestBytesWritten"
        case jsonBytesWritten = "storage.jsonBytesWritten"
        case cacheEntries = "storage.cacheEntries"
        case cacheBytes = "storage.cacheBytes"
        case audioSeconds = "tts.audioSeconds"
        case inferenceSeconds = "tts.inferenceSeconds"
        case overheadSeconds = "tts.overheadSeconds"

        var category: Category {
            switch self {
            case .audioSeconds, .inferenceSeconds, .overheadSeconds:
                return .tts
            case .bytesHashed, .entriesScanned, .manifestBytesWritten,
                 .jsonBytesWritten, .cacheEntries, .cacheBytes:
                return .storage
            }
        }

        var signpostName: StaticString {
            switch self {
            case .bytesHashed: return "storage.bytesHashed"
            case .entriesScanned: return "storage.entriesScanned"
            case .manifestBytesWritten: return "storage.manifestBytesWritten"
            case .jsonBytesWritten: return "storage.jsonBytesWritten"
            case .cacheEntries: return "storage.cacheEntries"
            case .cacheBytes: return "storage.cacheBytes"
            case .audioSeconds: return "tts.audioSeconds"
            case .inferenceSeconds: return "tts.inferenceSeconds"
            case .overheadSeconds: return "tts.overheadSeconds"
            }
        }
    }

    /// Coarse magnitude bucket for sizes where the exact count is
    /// not needed. Buckets reveal order of magnitude only.
    enum CountBucket: String, Sendable {
        case zero = "0"
        case one = "1"
        case underTen = "2-9"
        case underHundred = "10-99"
        case underThousand = "100-999"
        case underTenThousand = "1k-9.9k"
        case tenThousandPlus = "10k+"

        init(count: Int) {
            switch count {
            case ..<1: self = .zero
            case 1: self = .one
            case 2..<10: self = .underTen
            case 10..<100: self = .underHundred
            case 100..<1_000: self = .underThousand
            case 1_000..<10_000: self = .underTenThousand
            default: self = .tenThousandPlus
            }
        }
    }

    // MARK: - Signposters

    private static let signposters: [Category: OSSignposter] = {
        var result: [Category: OSSignposter] = [:]
        for category in Category.allCases {
            result[category] = OSSignposter(
                subsystem: subsystem, category: category.rawValue)
        }
        return result
    }()

    private static func signposter(for category: Category) -> OSSignposter {
        // Force-unwrap is safe: the dictionary is built from
        // Category.allCases above.
        signposters[category]!
    }

    // MARK: - Intervals

    /// Token for an interval that spans functions (for example
    /// generation request -> first audible sample). Call `end()`
    /// exactly once; ending twice is a no-op for aggregation but
    /// callers should not rely on that.
    struct IntervalToken: Sendable {
        fileprivate let interval: Interval
        fileprivate let state: OSSignpostIntervalState
        fileprivate let start: ContinuousClock.Instant?
    }

    static func begin(_ interval: Interval, count: Int? = nil) -> IntervalToken {
        let signposter = signposter(for: interval.category)
        let state: OSSignpostIntervalState
        if let count {
            state = signposter.beginInterval(
                interval.signpostName,
                id: signposter.makeSignpostID(),
                "count=\(count) bucket=\(CountBucket(count: count).rawValue)")
        } else {
            state = signposter.beginInterval(
                interval.signpostName, id: signposter.makeSignpostID())
        }
        return IntervalToken(
            interval: interval,
            state: state,
            start: aggregationEnabled ? ContinuousClock.now : nil)
    }

    static func end(_ token: IntervalToken) {
        signposter(for: token.interval.category)
            .endInterval(token.interval.signpostName, token.state)
        if let start = token.start {
            record(interval: token.interval, duration: ContinuousClock.now - start)
        }
    }

    /// Measures a synchronous block. The block's value and errors
    /// pass through unchanged.
    @discardableResult
    static func measure<T>(
        _ interval: Interval, count: Int? = nil, _ body: () throws -> T
    ) rethrows -> T {
        let token = begin(interval, count: count)
        defer { end(token) }
        return try body()
    }

    /// Measures an asynchronous block. Cancellation and errors
    /// pass through unchanged; the interval still ends.
    @discardableResult
    static func measure<T>(
        _ interval: Interval, count: Int? = nil,
        _ body: () async throws -> T
    ) async rethrows -> T {
        let token = begin(interval, count: count)
        defer { end(token) }
        return try await body()
    }

    // MARK: - Events and counters

    static func event(_ event: Event, count: Int? = nil) {
        let signposter = signposter(for: event.category)
        if let count {
            signposter.emitEvent(
                event.signpostName,
                id: signposter.makeSignpostID(),
                "count=\(count) bucket=\(CountBucket(count: count).rawValue)")
        } else {
            signposter.emitEvent(
                event.signpostName, id: signposter.makeSignpostID())
        }
        if aggregationEnabled {
            record(event: event)
        }
    }

    static func counter(_ counter: Counter, value: Int) {
        let signposter = signposter(for: counter.category)
        signposter.emitEvent(
            counter.signpostName,
            id: signposter.makeSignpostID(),
            "value=\(value) bucket=\(CountBucket(count: value).rawValue)")
        if aggregationEnabled {
            record(counter: counter, value: value)
        }
    }

    // MARK: - In-memory aggregation (local diagnostics / tests)

    struct Aggregate: Equatable, Sendable {
        var occurrences: Int = 0
        var totalNanoseconds: Int64 = 0
        var counterTotal: Int64 = 0
    }

    private struct AggregationState {
        var enabled = false
        var aggregates: [String: Aggregate] = [:]
    }

    private static let aggregation = OSAllocatedUnfairLock(
        initialState: AggregationState())

    static var aggregationEnabled: Bool {
        aggregation.withLock { $0.enabled }
    }

    /// Aggregation is off by default so Release behaviour is
    /// signposts only. A Diagnostics screen may enable it locally;
    /// tests enable it to assert recording without Instruments.
    static func setAggregationEnabled(_ enabled: Bool) {
        aggregation.withLock { $0.enabled = enabled }
    }

    /// Snapshot keyed by fixed interval/event/counter names.
    /// Contains counts and durations only, never content.
    static func aggregationSnapshot() -> [String: Aggregate] {
        aggregation.withLock { $0.aggregates }
    }

    static func resetAggregation() {
        aggregation.withLock { $0.aggregates = [:] }
    }

    private static func record(interval: Interval, duration: Duration) {
        let nanoseconds = duration.components.seconds * 1_000_000_000
            + duration.components.attoseconds / 1_000_000_000
        aggregation.withLock { state in
            var aggregate = state.aggregates[interval.rawValue] ?? Aggregate()
            aggregate.occurrences += 1
            aggregate.totalNanoseconds += nanoseconds
            state.aggregates[interval.rawValue] = aggregate
        }
    }

    private static func record(event: Event) {
        aggregation.withLock { state in
            var aggregate = state.aggregates[event.rawValue] ?? Aggregate()
            aggregate.occurrences += 1
            state.aggregates[event.rawValue] = aggregate
        }
    }

    private static func record(counter: Counter, value: Int) {
        aggregation.withLock { state in
            var aggregate = state.aggregates[counter.rawValue] ?? Aggregate()
            aggregate.occurrences += 1
            aggregate.counterTotal += Int64(value)
            state.aggregates[counter.rawValue] = aggregate
        }
    }
}
