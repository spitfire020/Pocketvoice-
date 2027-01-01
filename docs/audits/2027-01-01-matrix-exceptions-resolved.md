# Matrix exceptions — resolution (PR #115 follow-up)
Base: PR #115 head cf7245a (main eb0369f). All previously named exceptions resolved in code + regression tests, except the four named below which cannot be closed in this PR.

Resolved:
- Preview restore coordinator + remote routing: preview snapshots interrupted clip/queue/position/rate/sleep and reader/stream intent, restores on end/stop/error; remote commands route to preview first; quick preview through ownership; duplicate voice names disambiguated (folded, suffixing, load sanitisation).
- Chapter-gap/OCR pending advance: player-owned pending advance survives minimise; explicit pause parks next chapter paused; seek/sleep/cancel supersede correctly; OCR failure clears pending.
- CPU-mode swap serialisation: FIFO chain serialises acquire/release; reader hold-before-refill, supersede token, stop releases.
- Pronunciation/language snapshot: generation-input snapshot reconciled at boundaries, unplayed only invalidated.
- Saved-audio fingerprint sidecar: text+voice+language(+dialogue) fingerprint gates downloaded/use; legacy trust-on-first-use adoption; corrupt/future sidecars preserved, not downloaded.
- Delete files-last + prune tombstone: intent tombstone -> metadata commit -> prune -> files last -> clear; crash recovery; prune APIs return verified results.
- Import-after-delete tombstone + FIFO: delete identity tombstones vs import intent tokens on all commit paths (sync addBook no longer bypasses registry); App single-slot replaced by coordinator persisted FIFO, one confirmation gate.
- Notifications row: Settings row with real state, denied routes to iOS Settings.
- DOCX: comments with author/anchor, true numbering (numbering.xml + styles), headers/footers 1-9 deduped. OCR: recursive XY-cut, mid-page heading bands, asymmetric gutters, RTL order.

Named impossible in this PR (not claimed):
- SSRF DNS-rebinding TOCTOU: needs pinned-IP transport; URLSession cannot pin resolved IP while preserving TLS SNI/cert validation via public API.
- iCloud merge/tombstones: needs paid Developer iCloud entitlement + CloudKit merge design; current sync is missing-only restore.
- XCUITest target: needs project/target + CI simulator UI-test job addition (separate change).
- Device proof: background GPU/CPU refill, force-close exact offset, interruption/AirPlay/lock-screen, clone mic, thermal — physical iPhone only.
