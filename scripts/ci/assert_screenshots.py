#!/usr/bin/env python3
"""Assert seeded screenshots are real, distinct, themed, correct screens.

Area 6 P0-2/P2-1: hash-distinctness alone passes wrong-but-distinct
screens, modals and toasts. This asserts, for home/library/voices/
clone/stats/about/reader in light+dark (14 PNGs):
  - present, real PNG, phone-sized, not tiny;
  - pairwise distinct within each mode;
  - light != dark per screen AND mean luminance light > dark
    (Paper Reader cream vs charcoal, decoded with stdlib zlib);
  - OCR text (scripts/ci/ocr_screenshots.swift -> screenshots/ocr.json)
    contains a seeded/expected token for that screen, and never the
    onboarding call to action. OCR matching is normalised (see
    `normalize`): Vision line breaks, punctuation and common glyph
    confusions must not fail a correct screen — that was an
    intermittent failure mode (run 287; green on 284/285), because a
    title wrapping as "The Quiet\\nCraft" does not contain the literal
    substring "quiet craft".
Usage: assert_screenshots.py [screenshots-dir]
"""
import hashlib
import json
import os
import re
import struct
import sys
import zlib

TABS = ["home", "library", "voices", "clone", "stats", "about", "reader"]
MODES = ["light", "dark"]
# Any-of, case-insensitive. Seeded titles come from ScreenshotSeed in
# PocketVoiceApp.swift; tab labels from the current IA.
EXPECTED = {
    "home": ["quiet craft", "weekend notes", "house at the end", "pocket reader"],
    "library": ["quiet craft", "weekend notes", "house at the end", "reading list", "library"],
    # Screen-specific tokens first (segment picker + section heading
    # only exist on Voices); alba/voices remain as fallbacks.
    "voices": ["narrators", "designed voices", "alba", "voices"],
    "clone": ["clone"],
    "stats": ["stats", "streak", "listening"],
    "about": ["about", "pocket reader", "storage"],
    "reader": ["quiet craft", "listening is a craft", "good reader"],
}
FORBIDDEN = ["get started", "continue while it downloads", "open in \"pocket reader\"", "open in pocket reader"]


def normalize(text):
    """Canonical form for OCR token matching, applied to BOTH the OCR
    text and every expected/forbidden token so the gate is neither
    weakened nor brittle:

    - lowercase; curly quotes/apostrophes folded to straight;
    - every run of non-alphanumerics (Vision line breaks, punctuation,
      ellipsis truncation, hyphenation) becomes one space, so a phrase
      split across OCR lines still matches;
    - classic OCR glyph confusions folded (0->o, 1/i->l, rn->m), so
      "C1one"/"Cione" still prove the Clone screen rendered. Folding
      both sides means a wrong screen gains no new way to pass beyond
      a one-glyph misread of the right word, and forbidden text is
      caught through the same folds.
    """
    text = text.lower()
    text = text.replace("\u2018", "'").replace("\u2019", "'")
    text = text.replace("\u201c", '"').replace("\u201d", '"')
    text = re.sub(r"[^a-z0-9]+", " ", text)
    text = text.replace("rn", "m")
    text = text.translate(str.maketrans({"0": "o", "1": "l", "i": "l"}))
    return " " + " ".join(text.split()) + " "


def contains_token(normalized_text, token):
    """Phrase match on normalised text, plus a compact (space-free)
    match so OCR splitting a word ("read er") or joining words
    ("PocketReader") still counts as the seeded text being visible."""
    needle = normalize(token)
    if needle in normalized_text:
        return True
    return needle.replace(" ", "") in normalized_text.replace(" ", "")


def mean_luminance(data):
    """Decode an 8-bit non-interlaced PNG (simctl output) with stdlib."""
    pos = 8
    idat = b""
    width = height = bit_depth = color_type = None
    while pos < len(data):
        length = struct.unpack(">I", data[pos:pos + 4])[0]
        kind = data[pos + 4:pos + 8]
        chunk = data[pos + 8:pos + 8 + length]
        if kind == b"IHDR":
            width, height, bit_depth, color_type = struct.unpack(">IIBB", chunk[:10])
        elif kind == b"IDAT":
            idat += chunk
        pos += 12 + length
    if bit_depth != 8 or color_type not in (2, 6):
        return None
    channels = 3 if color_type == 2 else 4
    raw = zlib.decompress(idat)
    stride = width * channels
    total = 0.0
    samples = 0
    prev = bytearray(stride)
    offset = 0
    step_y = max(1, height // 200)
    for y in range(height):
        filter_type = raw[offset]
        line = bytearray(raw[offset + 1:offset + 1 + stride])
        offset += 1 + stride
        if filter_type == 1:
            for i in range(channels, stride):
                line[i] = (line[i] + line[i - channels]) & 0xFF
        elif filter_type == 2:
            for i in range(stride):
                line[i] = (line[i] + prev[i]) & 0xFF
        elif filter_type == 3:
            for i in range(stride):
                left = line[i - channels] if i >= channels else 0
                line[i] = (line[i] + ((left + prev[i]) // 2)) & 0xFF
        elif filter_type == 4:
            for i in range(stride):
                a = line[i - channels] if i >= channels else 0
                b = prev[i]
                c = prev[i - channels] if i >= channels else 0
                p = a + b - c
                pa, pb, pc = abs(p - a), abs(p - b), abs(p - c)
                pred = a if (pa <= pb and pa <= pc) else (b if pb <= pc else c)
                line[i] = (line[i] + pred) & 0xFF
        prev = line
        if y % step_y:
            continue
        for x in range(0, width, max(1, width // 100)):
            i = x * channels
            total += (0.2126 * line[i] + 0.7152 * line[i + 1] + 0.0722 * line[i + 2]) / 255.0
            samples += 1
    return total / samples if samples else None


def main():
    directory = sys.argv[1] if len(sys.argv) > 1 else "screenshots"
    failures = []
    hashes = {}
    luminance = {}
    for mode in MODES:
        for tab in TABS:
            path = os.path.join(directory, f"{mode}-{tab}.png")
            if not os.path.isfile(path):
                failures.append(f"missing {path}")
                continue
            data = open(path, "rb").read()
            if len(data) < 10_000:
                failures.append(f"{path} suspiciously small: {len(data)} bytes")
            if data[:8] != b"\x89PNG\r\n\x1a\n":
                failures.append(f"{path} is not a PNG")
                continue
            width, height = struct.unpack(">II", data[16:24])
            if width < 1000 or height < 2000:
                failures.append(f"{path} too small: {width}x{height}")
            hashes[(mode, tab)] = hashlib.sha256(data).hexdigest()
            luminance[(mode, tab)] = mean_luminance(data)
    for mode in MODES:
        seen = {}
        for tab in TABS:
            h = hashes.get((mode, tab))
            if h is not None and h in seen:
                failures.append(f"{mode}-{tab} identical to {mode}-{seen[h]}")
            seen[h] = tab
    for tab in TABS:
        if hashes.get(("light", tab)) == hashes.get(("dark", tab)):
            failures.append(f"{tab}: light and dark screenshots identical")
        light, dark = luminance.get(("light", tab)), luminance.get(("dark", tab))
        if light is None or dark is None:
            failures.append(f"{tab}: could not decode PNG luminance (light={light}, dark={dark})")
        elif light <= dark + 0.05:
            failures.append(
                f"{tab}: light luminance {light:.3f} not > dark {dark:.3f} + 0.05 (theme not applied?)")
    ocr_path = os.path.join(directory, "ocr.json")
    if not os.path.isfile(ocr_path):
        failures.append(f"missing {ocr_path} (run ocr_screenshots.swift first)")
    else:
        ocr = json.load(open(ocr_path))
        for mode in MODES:
            for tab in TABS:
                raw = ocr.get(f"{mode}-{tab}.png", "")
                if len(raw.strip()) < 8:
                    failures.append(
                        f"{mode}-{tab}: OCR found almost no text "
                        f"({len(raw.strip())} chars: {raw.strip()!r}) -- "
                        f"blank/transition frame captured, screen never "
                        f"rendered (capture must gate on content, see "
                        f"scripts/ci/capture_screenshots.py)")
                    continue
                text = normalize(raw)
                if not any(contains_token(text, token) for token in EXPECTED[tab]):
                    failures.append(
                        f"{mode}-{tab}: OCR has none of {EXPECTED[tab]}; saw: {raw[:400]!r}")
                for bad in FORBIDDEN:
                    if contains_token(text, bad):
                        failures.append(f"{mode}-{tab}: forbidden text {bad!r} visible (seed/route failed?)")
    if failures:
        print("Screenshot assertions FAILED:")
        for failure in failures:
            print(" -", failure)
        return 1
    print(f"Screenshot assertions passed: {len(hashes)} distinct, themed, OCR-verified PNGs")
    for tab in TABS:
        print(f"  {tab}: luminance light={luminance[('light', tab)]:.3f} "
              f"dark={luminance[('dark', tab)]:.3f}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
