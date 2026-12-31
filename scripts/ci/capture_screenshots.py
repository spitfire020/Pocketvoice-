#!/usr/bin/env python3
"""Capture seeded light/dark screenshots, gated on visible content.

Root cause of the light-voices flake (main 78be459): the workflow's
inline `capture_stable` accepted any frame that repeated for two
polls after ~6s. A blank launch/transition frame (status bar only,
OCR "9:41" = 4 chars) is perfectly stable, so on a slow runner --
first touch of the Voices code path in light mode, before caches
warm for dark -- the blank frame was accepted and
assert_screenshots.py then failed the OCR assertion. Stability is
not content.

This script is the single capture implementation (the workflow
calls it; check_config.py fails if inline capture returns). A frame
is accepted only when ALL of these hold:
  - at least MIN_ELAPSED seconds since launch (async content settles);
  - two consecutive identical frames (no transition/animation), or
    the frame is OCR-correct after LONG_ELAPSED (a legitimately
    animated screen must not time out);
  - Vision OCR of the frame contains an expected seeded token for
    that screen (same EXPECTED table + normalisation as the final
    assert, imported from assert_screenshots.py -- one source of
    truth) and none of the forbidden onboarding text.

A stable-but-wrong frame is rejected by hash and polling continues
until the frame changes; the app is relaunched once on timeout.
Only after both attempts time out does capture fail, leaving the
last frame in place so the uploaded artifact shows what was seen.
The final assert_screenshots.py gate is unchanged and still runs
over all 14 PNGs afterwards.
"""
import argparse
import hashlib
import json
import os
import pathlib
import subprocess
import sys
import tempfile
import time

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
from assert_screenshots import EXPECTED, FORBIDDEN, MODES, TABS, contains_token, normalize  # noqa: E402

BUNDLE_ID = "com.vignesh.pocketvoice"
MIN_ELAPSED = 4.0    # seconds after launch before any frame can pass
LONG_ELAPSED = 20.0  # OCR-correct frame passes even if still animating
DEFAULT_TIMEOUT = 60.0
DEFAULT_ATTEMPTS = 2
POLL_SECONDS = 1.0


class CaptureTimeout(Exception):
    pass


def frame_is_expected(tab, ocr_text):
    """True iff OCR proves the seeded screen for `tab` is visible."""
    if len(ocr_text.strip()) < 8:
        return False
    text = normalize(ocr_text)
    if any(contains_token(text, bad) for bad in FORBIDDEN):
        return False
    return any(contains_token(text, token) for token in EXPECTED[tab])


def poll_until_content(tab, take_screenshot, ocr, dest,
                       timeout=DEFAULT_TIMEOUT, poll=POLL_SECONDS,
                       now=time.monotonic, sleep=time.sleep, log=print):
    """Poll screenshots of one launched screen until content proves
    itself. `take_screenshot(dest)` writes a PNG to dest;
    `ocr(dest)` returns its OCR text. Returns the accepted OCR text.
    Raises CaptureTimeout, leaving the last frame at dest."""
    start = now()
    prev_hash = None
    stable = 0
    rejected = set()
    last_ocr = ""
    while True:
        take_screenshot(dest)
        digest = hashlib.sha256(pathlib.Path(dest).read_bytes()).hexdigest()
        stable = stable + 1 if digest == prev_hash else 0
        prev_hash = digest
        elapsed = now() - start
        settled = stable >= 2 or elapsed >= LONG_ELAPSED
        if elapsed >= MIN_ELAPSED and settled and digest not in rejected:
            last_ocr = ocr(dest)
            if frame_is_expected(tab, last_ocr):
                log(f"  {tab}: accepted after {elapsed:.0f}s "
                    f"(OCR {len(last_ocr.strip())} chars)")
                return last_ocr
            rejected.add(digest)
            log(f"  {tab}: stable frame rejected after {elapsed:.0f}s "
                f"(OCR {len(last_ocr.strip())} chars: "
                f"{last_ocr.strip()[:120]!r}); waiting for content")
        if elapsed >= timeout:
            raise CaptureTimeout(
                f"{tab}: no content-proven frame within {timeout:.0f}s "
                f"(last OCR {len(last_ocr.strip())} chars: "
                f"{last_ocr.strip()[:200]!r})")
        sleep(poll)


def run(cmd, env=None, check=True):
    result = subprocess.run(cmd, env=env, capture_output=True, text=True)
    if check and result.returncode != 0:
        raise RuntimeError(
            f"{' '.join(cmd)} failed ({result.returncode}): "
            f"{result.stderr.strip()[:400]}")
    return result


class Simulator:
    def __init__(self, sim_id, out_dir):
        self.sim_id = sim_id
        self.out_dir = pathlib.Path(out_dir)
        self.ocr_cmd = self._build_ocr()

    def _build_ocr(self):
        """Compile the Vision OCR helper once; fall back to `swift`."""
        source = pathlib.Path(__file__).resolve().parent / "ocr_screenshots.swift"
        binary = pathlib.Path(tempfile.mkdtemp(prefix="pv-ocr-")) / "ocr_screenshots"
        result = subprocess.run(
            ["swiftc", "-O", str(source), "-o", str(binary)],
            capture_output=True, text=True)
        if result.returncode == 0 and binary.is_file():
            return [str(binary)]
        print(f"swiftc OCR build failed, using swift interpreter: "
              f"{result.stderr.strip()[:200]}")
        return ["swift", str(source)]

    def ocr(self, path):
        result = run(self.ocr_cmd + [str(path)])
        return json.loads(result.stdout).get(pathlib.Path(path).name, "")

    def simctl(self, *args, env_extra=None, check=True):
        env = dict(os.environ)
        if env_extra:
            env.update(env_extra)
        return run(["xcrun", "simctl", *args], env=env, check=check)

    def terminate(self):
        self.simctl("terminate", self.sim_id, BUNDLE_ID, check=False)

    def launch(self, route=None):
        env = {"SIMCTL_CHILD_POCKETVOICE_SCREENSHOT_SEED": "1"}
        args = ["launch", self.sim_id, BUNDLE_ID,
                "--pocketvoice-screenshot-seed"]
        if route:
            env["SIMCTL_CHILD_POCKETVOICE_SCREENSHOT_ROUTE"] = route
            args.append(f"--pocketvoice-screenshot-route={route}")
        self.simctl(*args, env_extra=env)

    def screenshot(self, dest):
        self.simctl("io", self.sim_id, "screenshot", str(dest))

    def capture(self, mode, tab, timeout, attempts):
        dest = self.out_dir / f"{mode}-{tab}.png"
        tmp = self.out_dir / f"{mode}-{tab}.tmp.png"
        last_error = None
        for attempt in range(1, attempts + 1):
            self.terminate()
            self.launch(route=tab)
            try:
                poll_until_content(
                    tab,
                    take_screenshot=lambda d: self.screenshot(d),
                    ocr=self.ocr,
                    dest=tmp,
                    timeout=timeout)
                tmp.replace(dest)
                return
            except CaptureTimeout as error:
                last_error = error
                print(f"  {mode}-{tab}: attempt {attempt}/{attempts} "
                      f"timed out: {error}")
        # Leave the last seen frame as the artifact evidence, then fail
        # loudly here rather than as a downstream assert mystery.
        if tmp.is_file():
            tmp.replace(dest)
        raise SystemExit(f"capture failed for {mode}-{tab}: {last_error}")

    def capture_all(self, timeout, attempts):
        self.out_dir.mkdir(parents=True, exist_ok=True)
        for mode in MODES:
            print(f"== {mode}")
            self.simctl("ui", self.sim_id, "appearance", mode, check=False)
            for key, value in [("hasSeenOnboarding", ["-bool", "true"]),
                               ("appearanceMode", ["-string", mode])]:
                self.simctl("spawn", self.sim_id, "defaults", "write",
                            BUNDLE_ID, key, *value)
            # Seed launch first (onboarding bypass + seeded library),
            # exactly as the previous inline workflow loop did.
            self.launch()
            for tab in TABS:
                self.capture(mode, tab, timeout, attempts)
            self.terminate()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--sim-id", required=True)
    parser.add_argument("--out", default="screenshots")
    parser.add_argument("--timeout", type=float, default=DEFAULT_TIMEOUT,
                        help="seconds per launch attempt (default 60)")
    parser.add_argument("--attempts", type=int, default=DEFAULT_ATTEMPTS,
                        help="launches per screen (default 2)")
    args = parser.parse_args()
    Simulator(args.sim_id, args.out).capture_all(args.timeout, args.attempts)
    print(f"Captured {len(MODES) * len(TABS)} content-proven screenshots "
          f"in {args.out}")


if __name__ == "__main__":
    main()
