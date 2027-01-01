#!/usr/bin/env python3
"""Area 6 prevention gate: config/docs/test-isolation invariants.

Run by GitHub Actions (.github/workflows/build-ios.yml) and by
Codemagic before any build.
Fails loudly on the exact drift classes the 2026-12-31 Area 6 audit
found, so they cannot silently return. No third-party deps.
"""
import json
import pathlib
import plistlib
import re
import subprocess
import sys

ROOT = pathlib.Path(__file__).resolve().parents[2]
failures = []


def check(condition, message):
    if condition:
        print(f"OK  {message}")
    else:
        failures.append(message)
        print(f"FAIL {message}")


def read(path):
    return (ROOT / path).read_text()


pbx = read("PocketVoice.xcodeproj/project.pbxproj")
project_yml = read("project.yml")
codemagic = read("codemagic.yaml")
scheme = read("PocketVoice.xcodeproj/xcshareddata/xcschemes/PocketVoice.xcscheme")
gitignore = read(".gitignore")
quality = read("docs/QUALITY_SYSTEM.md")

# FluidAudio exact pin agrees in all four places (P3 / verified-solid).
resolved = json.loads(read(
    "PocketVoice.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved"))
pins = {p["identity"]: p["state"].get("version") for p in resolved["pins"]}
m = re.search(r"kind = exactVersion;\s*version = ([0-9.]+);", pbx)
check(bool(m), "pbxproj pins FluidAudio exactVersion")
if m:
    pin = m.group(1)
    check(pins.get("fluidaudio") == pin, f"Package.resolved == pbxproj pin ({pin})")
    check(f"exactVersion: {pin}" in project_yml, "project.yml pin matches")
    check(f'exact: "{pin}"' in codemagic, "codemagic preview-generator pin matches")

# project.yml must not diverge on identity (P2-6).
check("bundleIdPrefix: com.vignesh" in project_yml, "project.yml bundleIdPrefix is com.vignesh")
for bundle_id in ["com.vignesh.pocketvoice",
                  "com.vignesh.pocketvoice.ShareExtension",
                  "com.vignesh.pocketvoice.Widgets",
                  "com.vignesh.pocketvoice.tests"]:
    check(bundle_id in pbx and bundle_id in project_yml, f"bundle ID {bundle_id} in pbxproj + project.yml")
check('iOS: "18.0"' in project_yml and "IPHONEOS_DEPLOYMENT_TARGET = 18.0" in pbx,
      "deployment target iOS 18.0 in both project files")

# Test isolation / coverage (P1-1, P1-2).
check('parallelizable="NO"' in scheme, "scheme parallel testing OFF until AppState seam exists")
check('codeCoverageEnabled="YES"' in scheme, "scheme code coverage ON")

# Codemagic gate hygiene (P1-4, P1-5, P2-3).
check("-skip-testing:" not in codemagic,
      "codemagic has no skip-by-name list (XCTSkipIf quarantine instead)")
check("TEST_RUNNER_POCKETVOICE_HEADLESS_CODEC_SKIP" in codemagic,
      "codemagic sets the headless-codec quarantine env var")
for voice in ["estelle", "giovanni", "lola"]:
    check(f'"{voice}"' in codemagic, f"voice-preview generator renders {voice} (22 presets)")
    # Their previews ship embedded in the binary (like the designed
    # voices) so no preset synthesises a preview on first tap.
    embedded = read("PocketVoice/DesignedVoicePreviews.swift")
    models = read("PocketVoice/Models.swift")
    check(f'"{voice}": "' in embedded,
          f"{voice} preview embedded in DesignedVoicePreviews")
    check(f'"{voice}"' in models.split("bundledPreviewIDs")[1].split("]")[0],
          f"{voice} listed in bundledPreviewIDs")
# Embedded previews must actually resolve: bundledPreviewURL routes
# by embedded presence, not designedRecipe (estelle/giovanni/lola
# have no recipe and no VoicePreviews/ file).
check("DesignedVoicePreviews.base64ByPresetID[id] != nil" in models,
      "bundledPreviewURL routes embedded previews by presence")

# .gitignore covers CI outputs + signing material (P2-10).
for entry in ["build-tests/", "build-screenshots/", "Payload/", "screenshots/",
              "*.xcresult", "voice-previews/", ".swiftpm/",
              "*.mobileprovision", ".env"]:
    check(entry in gitignore, f".gitignore covers {entry}")

# Info.plist contract (P2-8).
info = plistlib.loads((ROOT / "PocketVoice/Info.plist").read_bytes())
check(info.get("NSSupportsLiveActivities") is True, "Info.plist Live Activities on")
check(info.get("NSSupportsLiveActivitiesFrequentUpdates") is True,
      "Info.plist Live Activities frequent updates on")
check(set(info.get("UIBackgroundModes", [])) >= {"audio", "processing"},
      "Info.plist background modes audio+processing")
check(info.get("BGTaskSchedulerPermittedIdentifiers") ==
      ["com.vignesh.pocketvoice.generation"], "Info.plist BG identifier exact")

# Localizable catalog: no case-insensitive duplicate keys (P2-9).
catalog = json.loads(read("PocketVoice/Localizable.xcstrings"))
keys = list(catalog.get("strings", {}))
check(len(keys) == len({k.lower() for k in keys}),
      f"xcstrings has no case-duplicate keys ({len(keys)} keys)")

# Required-checks wording is single and correct (P2-4): require
# unit-tests + screenshots; build is skipped on PRs, never required.
check("mark all three required" not in quality,
      "QUALITY_SYSTEM does not require the PR-skipped build check")
check("`unit-tests` and `screenshots`" in quality,
      "QUALITY_SYSTEM names unit-tests + screenshots as required checks")

# Test suite cannot silently shrink to an empty bundle (P1-1), and
# default-root stores cannot creep back into tests.
test_sources = sorted((ROOT / "PocketVoiceTests").glob("*.swift"))
all_tests = "\n".join(p.read_text() for p in test_sources)
count = len(re.findall(r"func test\w+\s*\(", all_tests))
check(count >= 540, f"test count >= 540 (found {count}; 554 at PR #117 head)")
check("LibraryStore()" not in all_tests, "no test constructs LibraryStore() with the real root")
check("VoiceStore()" not in all_tests, "no test constructs VoiceStore() with the real directory")

# Screenshot capture must gate on OCR-proven content, never on frame
# stability alone: a stable blank launch frame (light-voices, OCR
# "9:41") passed the old inline capture_stable loop and failed the
# assert downstream. The capture logic lives in
# scripts/ci/capture_screenshots.py so it is unit-tested; the
# workflow only calls it. (Workflow edits are browser-only -- the
# connector cannot push .github/workflows/** -- so this check is
# what proves the browser edit actually landed.)
workflow = read(".github/workflows/build-ios.yml")
check("scripts/ci/capture_screenshots.py" in workflow,
      "workflow captures via scripts/ci/capture_screenshots.py "
      "(content-gated, not stability-only)")
check("capture_stable" not in workflow,
      "workflow has no inline stability-only capture loop")
capture_tests = subprocess.run(
    [sys.executable, "scripts/ci/test_capture_screenshots.py"],
    cwd=ROOT, capture_output=True, text=True)
check(capture_tests.returncode == 0,
      "capture_screenshots regression tests pass "
      "(stable blank/wrong/onboarding frames rejected)")
if capture_tests.returncode != 0:
    print(capture_tests.stdout)
    print(capture_tests.stderr)

# Compile-drift classes from CI runs 312/313 (2026-12-31): tuple-label
# mismatch, MainActor-isolated pure statics called from nonisolated
# tests, and voiceKey read off LiveReaderSettings (which carries
# VoiceProfiles; voiceKey lives on the resume snapshot type).
live_reader = read("PocketVoice/Views/LiveReaderView.swift")
check("return (sentence: saved.sentenceIndex, offset: saved.offsetSeconds)" in live_reader,
      "LiveReaderView resume tuple labels match (sentence:offset:)")
check("systemImage: $0.systemImage)" not in live_reader,
      "PaperSegmentedPicker options wrap systemImage as String?")
stores = read("PocketVoice/Services/Stores.swift")
tts = read("PocketVoice/Services/TTSEngine.swift")
for decl, src, name in [
    ("nonisolated static func favouriteKey", stores, "VoiceStore.favouriteKey"),
    ("nonisolated static func legacyFavouriteKey", stores, "VoiceStore.legacyFavouriteKey"),
    ("nonisolated static func isSafeModelPackPath", tts, "TTSEngine.isSafeModelPackPath"),
    ("nonisolated static func friendlyMessage", tts, "TTSEngine.friendlyMessage"),
    ("nonisolated static func isNonRetryableDownloadError", tts, "TTSEngine.isNonRetryableDownloadError"),
    ("nonisolated static func freeStorageBytes", tts, "TTSEngine.freeStorageBytes"),
]:
    check(decl in src, f"{name} is nonisolated (pure static, test-callable)")
check("resolved.settings.voiceKey" not in all_tests
      and "resolved.settings.secondVoiceKey" not in all_tests,
      "tests read voice.presetID off LiveReaderSettings, not voiceKey")

# Self-shadowing locals (CI 2026-12-31, PocketVoiceApp:683): a local
# named like the method it calls (`let voice = ... { voice(forKey:) }`)
# shadows that method inside the closure and breaks compilation.
# Rename the local (resolvedVoice / sentenceDuration / resolvedOPFPath /
# confirmationKey); never reintroduce `let X = ... X(`.
swift_sources = "\n".join(
    p.read_text() for p in sorted(ROOT.glob("PocketVoice/**/*.swift")))
self_shadow = re.findall(
    r"\b(?:let|var)\s+(\w+)\s*=\s*[^\n]*?(?<![\w.])\1\s*\(",
    swift_sources)
check(not self_shadow,
      f"no self-shadowing let/var calling same-named method {self_shadow}")

# Parameter shadowing (PR #115 CI, Stores validatedClipAudioURL /
# hasSavedAudioFiles): a parameter named like the method it calls
# (`for clip: LibraryClip` + bare `clip(withID: clip.id)`) shadows
# that method and breaks compilation ("cannot call value of
# non-function type"). Qualify with self. (`self.clip(withID:)`).
# Lowercase-only so type constructors (ImportedText(title:
# ImportedText.…)) stay legal.
param_shadow = re.findall(
    r"(?<![\w.])([a-z_]\w*)\s*\(\s*\w+\s*:\s*\1\s*\.",
    swift_sources)
check(not param_shadow,
      f"no parameter-shadowed bare method call, use self. {param_shadow}")

# Type-checker budget (CI 2026-12-31): LibraryView:840, AboutView:129
# and ImportCoordinator:752 were single huge expressions the compiler
# could not type-check in reasonable time. Bodies stay split into
# content/lifecycle/presentation helpers; no `var body` may grow back
# into a mega-expression, and the import dispatch stays extracted.
for path, helpers in [
    ("PocketVoice/Views/LibraryView.swift",
     ["libraryContent(", "libraryLifecycle(", "libraryPresentations("]),
    ("PocketVoice/Views/AboutView.swift",
     ["settingsContent", "settingsLifecycle(", "settingsPresentations("]),
    ("PocketVoice/Services/ImportCoordinator.swift",
     ["performDocumentImport("]),
]:
    src = read(path)
    for helper in helpers:
        check(helper in src, f"{path} keeps extracted helper {helper}")
for swift_path in sorted(ROOT.glob("PocketVoice/**/*.swift")):
    src_lines = swift_path.read_text().splitlines()
    for i, line in enumerate(src_lines):
        if re.search(r"\bvar body: some View \{", line):
            depth = 0
            for j in range(i, len(src_lines)):
                depth += src_lines[j].count("{") - src_lines[j].count("}")
                if j > i and depth <= 0:
                    check(j - i + 1 <= 260,
                          f"{swift_path.relative_to(ROOT)} body <= 260 lines "
                          f"(found {j - i + 1}); split into helpers")
                    break


# Extracted-helper scope (CI 2026-12-31, LibraryView:708): `accent` was a
# body local; libraryPresentations used it without taking it as a
# parameter. Helpers extracted from a body must receive every body local
# they reference explicitly.
library = read("PocketVoice/Views/LibraryView.swift")
check("libraryPresentations<Content: View>(accent: Color," in library
      and "libraryPresentations(accent: accent," in library,
      "libraryPresentations takes accent as a parameter (body local)")

# Group A regressions (CI 2026-12-31 / 2027-01-01): M4B writer
# container/cleanup and cached-WAV size. The audio-only M4A file type
# completes but drops the chapterList (tref/chap) association, so
# readback reports zero chapters (FigExport -12785); the earlier
# MPEG-4 failures were the bare text format description
# (TextDescBridge -12712), masked by staging-removal ENOENT.
# cancelWriting/removing staging unconditionally double-removes
# after failure or publish. NSURL-cached fileSize accepted truncated
# cached WAVs rewritten in place at the same URL.
audio_processing = read("PocketVoice/Services/AudioProcessing.swift")
# Scope to exportM4B: exportM4A legitimately stages "staging.m4a"
# (single-clip AAC export, no chapters); the MPEG-4 staging rule is
# only about the M4B writer dropping the chapterList association.
m4b_start = audio_processing.find("static func exportM4B(")
m4b_end = audio_processing.find("// MARK: - M4B chapter atom injection")
m4b_body = audio_processing[m4b_start:m4b_end] if 0 <= m4b_start < m4b_end else ""
check(bool(m4b_body)
      and 'appendingPathComponent("staging.mp4")' in m4b_body
      and "fileType: .mp4" in m4b_body
      and 'appendingPathComponent("staging.m4a")' not in m4b_body
      and "fileType: .m4a" not in m4b_body,
      "M4B staging writer is MPEG-4 audio-only (chapters atom-injected)")
check("if writer.status == .writing { writer.cancelWriting() }" in audio_processing,
      "M4B cleanup cancels only a live writer (no double-remove)")
check("injectChapterTrack" in audio_processing
      and 'box("text"' in audio_processing
      and '"encd"' in audio_processing
      and '"gmhd"' in audio_processing
      and '"chap"' in audio_processing
      and '"chpl"' in audio_processing
      and '"tx3g"' not in audio_processing
      and "AVAssetWriterInput(mediaType: .text" not in audio_processing,
      "M4B chapters are atom-injected QuickTime text+tref/chap "
      "(AVFoundation reads but cannot author chapters; a tx3g entry "
      "yields chapter groups with no title items, CI main c3f0e98)")
check(".iTunesMetadataArtist" in audio_processing
      and ".commonIdentifierArtist" not in audio_processing,
      "M4B author uses iTunes artist identifier (writer drops the "
      "common artist item in the .mp4 container, CI main c3f0e98)")
check("attributesOfItem(atPath: url.path)" in tts
      and "url.resourceValues(forKeys: [.fileSizeKey])" not in tts,
      "TTSEngine.fileSize stats afresh (no NSURL-cached fileSize)")

# Limrun QA 2027-01-01: mini-player overlapped page content and the
# keyboard persisted with no dismissal route. Chrome must stay real
# layout in the safe-area inset (never an overlay + clear spacer),
# and keyboard dismissal must stay wired at the shell.
content_view = read("PocketVoice/ContentView.swift")
check(".safeAreaInset(edge: .bottom, spacing: 0)" in content_view
      and "bottomChrome" in content_view
      and "Color.clear.frame(height: BottomChromeLayout" not in content_view,
      "bottom chrome is layout in the safe-area inset, not an overlay")
check("keyboardDoneToolbar" in content_view
      and "resignFirstResponder" in content_view
      and "onChange(of: appState.selectedTab)" in content_view,
      "keyboard Done toolbar + dismissal on tab change present")


# PR #116 matrix prevention gates (buttons V1-V13, generation
# F1-F23): each pins a fixed violation class so it cannot return.
app_state = read("PocketVoice/PocketVoiceApp.swift")
player = read("PocketVoice/Services/LiveReaderPlayer.swift")
queue_src = read("PocketVoice/Services/BackgroundGeneration.swift")
widgets = read("PocketVoiceWidgets/PocketVoiceWidgets.swift")
share = read("PocketVoiceShare/ShareViewController.swift")
check("PlayerView.swift" not in pbx and "presentPlayer" not in app_state,
      "V1 dead PlayerView out of target, no presentPlayer")
check("showStopConfirm" in content_view and "Stop and close player?" in content_view,
      "V2 mini-player stop confirms")
check("showsTabChrome" in content_view
      and "keyboardVisible: true), 70" in all_tests,
      "V3 keyboard keeps mini-player transport")
check("Title area only (V4)" in content_view
      and 'accessibilityHint("Tap the title to open the reader.")\n        // Stop is destructive' in content_view,
      "V4 mini-player context menu scoped to title only")
check('accessibilityAction(named: "Add note")' in live_reader,
      "V5 bookmark VoiceOver add-note action")
check("coverPresented" in read("PocketVoice/Views/Import/ImportHostModifier.swift")
      and "!appState.presentLiveReader" in content_view,
      "V6 alerts gated under fullScreenCover")
check("Choose model size on step 3" in content_view
      and 'Picker("Model size"' in content_view,
      "V7 onboarding model choice exists and copy is truthful")
check("pronunciationToDelete" in live_reader
      and "showClearFailedConfirm" in library,
      "V8 destructive deletes/clears confirm")
check("doneButton.isEnabled = false" in share
      and "enableDoneButton()" in share,
      "V9 share extension cannot discard before storing")
check("Opens Write studio" in content_view,
      "V10 live mini-player hint names Write studio")
check("width: 44, height: 44" in widgets
      and widgets.count('accessibilityLabel(entry.isPlaying ? "Pause" : "Play")') >= 2,
      "V11/V12 widget 44pt targets with play/pause labels")
check("allGeneratedWithCurrentSettings" in app_state
      and "allGeneratedWithCurrentSettings" in live_reader,
      "F2 promote/save gate on uniform settings version")
check("heardSentenceIndices" in player
      and "invalidateStaleVersionSentences" in player,
      "F1/F4 seek-back and never-heard current regenerate")
check("queueDeferredForUserSettingsSwitch" in app_state
      and "onUserInitiatedSettingsSwitch" in tts,
      "F7 user settings switch defers queue restart")
check("generationSettingsTag" in stores and "audioContentHash" in stores,
      "F8/F10 fingerprint carries settings tag + content hash")
check("scopedSettingsTagPrefix" in tts and "voiceKeys:" in stores
      and "hasDownloadedClipAudioForExistence" in stores
      and "hasDownloadedChapterAudioForExistence" in stores
      and "existenceOnly: true" in stores,
      "F11/F8 strict playback vs Bool-only existence + scoped tag")
check("pauseOriginRaw" in queue_src and "func resumeJob" in queue_src,
      "F13 pause origin tracked, per-job resume explicit")
check("nextChapterIdentity" in player and "chapterIndices" in live_reader,
      "F18 chapter advance by identity")
check("autoplay: autoplay," in live_reader,
      "F17 paused reopen passes autoplay into start")
live_stream = read("PocketVoice/Services/LiveStreamPlayer.swift")
check("onPlaybackEnded" in live_stream
      and "reason: .natural" in live_stream
      and "pause(reason: .preview)" in app_state
      and "DeferredReaderResumePolicy" in app_state
      and "resumeDeferredAfterStreamEnd" in player
      and "parkDeferredIntentAfterStreamEnd" in player
      and "testPreviewRestoreReaderBufferingAndStreamBoth" in all_tests,
      "F14 stream-end callback resumes deferred reader, explicit stop/pause parks it")


# Dead-as-shipped honesty (iCloud #60 / CarPlay #58 / PlayerView V1):
# no paid entitlements are added, so dead code/UI must not return.
# These file-absence checks require the deletions to land in the
# same push as this gate (see NOTES DELETIONS list).
check(not (ROOT / "PocketVoice/Views/PlayerView.swift").exists(),
      "V1 PlayerView stub file deleted, not just out of target")
check(not (ROOT / "PocketVoice/Services/CarPlaySceneDelegate.swift").exists()
      and "CarPlaySceneDelegate" not in pbx,
      "#58 dead CarPlay scene deleted and out of pbxproj")
entitlements = read("PocketVoice/PocketVoice.entitlements")
check("com.apple.developer.icloud" not in entitlements
      and "com.apple.developer.carplay" not in entitlements
      and "ubiquity" not in entitlements,
      "no iCloud/CarPlay entitlement smuggled in (paid-team decision)")
info_text = read("PocketVoice/Info.plist")
check("CarPlay" not in info_text and "CPTemplate" not in info_text,
      "Info.plist registers no dead CarPlay scene")
about = read("PocketVoice/Views/AboutView.swift")
check("iCloudChecked && iCloudContainerURL != nil && iCloudSyncEnabled" in about
      and ".disabled(!iCloudChecked || iCloudContainerURL == nil)" in about
      and "iCloud backup isn't available on this install" in about,
      "#60 iCloud toggle effective-off + disabled + unavailable copy "
      "when no container (stored On never displays as On)")
design = read("PocketVoice/DesignSystem.swift")
check("struct AirPlayButton" in design and "final class AudioRouteMonitor" in design,
      "V1 live AirPlayButton/AudioRouteMonitor live in DesignSystem")
check("First actionable reason wins (M1)" in queue_src
      and "missingLanguagePackName" in queue_src
      and "individuallyPausedCount" in queue_src
      and "missingLanguagePackName: missingPackName" in app_state,
      "M1/M4 pause-reason upgrade + job-language waiting reason present")

# Area5 line-by-line (PR #117): duplicated resolver must not drift,
# widget quick links use the tested URL builder, share Done cannot
# stay disabled forever, xcresult floor cannot silently shrink.
check(read("PocketVoice/Services/AppGroupResolver.swift")
      == read("PocketVoiceShare/AppGroupResolver.swift"),
      "AppGroupResolver app/share copies are identical")
check("WidgetSnapshotLogic.tabURL" in widgets
      and "pocketvoice://tab/" not in widgets,
      "widget quick links use WidgetSnapshotLogic.tabURL (no hardcoded drift)")
check("enableDoneButtonWatchdog" in share,
      "share Preparing state has a watchdog (Done cannot trap the user)")
check("MIN_TESTS = 500" in read("scripts/ci/assert_test_results.py"),
      "xcresult assertion floor is 500 (554 tests at PR #117 head)")
check("UncoveredFeaturesTests.swift in Sources" in pbx,
      "UncoveredFeaturesTests is in the test target Sources phase")

area2_tests = read("PocketVoiceTests/Area2TTSRegressionTests.swift")
check("@MainActor\nfinal class Matrix116QueueTests" in area2_tests,
      "Matrix116QueueTests is @MainActor (OfflineGenerationQueue is "
      "main-actor-isolated; nonisolated tests fail to compile)")

area1_tests = read("PocketVoiceTests/Area1LineByLineFixTests.swift")
check("@MainActor\nfinal class Area1LineByLineFixTests" in area1_tests,
      "Area1LineByLineFixTests is @MainActor (LibraryStore statics are "
      "main-actor-isolated; nonisolated tests fail to compile)")
check("pairIndices.first(where: { self.jobs[$0].status" in queue_src,
      "queue pair lookup uses explicit self.jobs in closure")


if failures:
    print(f"\n{len(failures)} config check(s) FAILED")
    sys.exit(1)
print("\nAll config checks passed")
