#!/usr/bin/env python3
"""Regression tests for capture_screenshots.poll_until_content.

The light-voices flake: a stable blank launch frame (OCR "9:41",
4 chars) was accepted by stability-only capture. These tests pin
that a stable blank/wrong/onboarding frame is rejected and polling
continues until the seeded screen's text is OCR-visible, and that a
screen that never renders times out instead of passing.
Run: python3 scripts/ci/test_capture_screenshots.py
"""
import pathlib
import sys
import tempfile
import unittest

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
import capture_screenshots as capture  # noqa: E402

OCR_BY_FRAME = {
    b"blank": "9:41",
    b"home": "Pocket Reader\nThe Quiet Craft of Listening",
    b"onboarding": "Welcome\nGet Started",
    b"voices": "Voices\nNarrators\nAlba",
}


class FakeClock:
    def __init__(self):
        self.t = 0.0

    def now(self):
        return self.t

    def sleep(self, seconds):
        self.t += seconds


def poll(frames, tab="voices", timeout=60.0):
    """Feed frame bytes in order (last repeats); return accepted OCR."""
    clock = FakeClock()
    queue = list(frames)
    with tempfile.TemporaryDirectory() as tmp:
        dest = pathlib.Path(tmp) / "frame.png"

        def take_screenshot(path):
            frame = queue.pop(0) if len(queue) > 1 else queue[0]
            pathlib.Path(path).write_bytes(frame)

        def ocr(path):
            return OCR_BY_FRAME[pathlib.Path(path).read_bytes()]

        return capture.poll_until_content(
            tab, take_screenshot, ocr, dest, timeout=timeout,
            poll=1.0, now=clock.now, sleep=clock.sleep,
            log=lambda *_: None)


class PollUntilContentTests(unittest.TestCase):
    def test_stable_blank_frame_is_rejected_until_content(self):
        # Blank repeats well past the old 6s stability gate, then the
        # real Voices screen renders: must accept only the latter.
        ocr = poll([b"blank"] * 10 + [b"voices"] * 4)
        self.assertIn("Voices", ocr)

    def test_wrong_screen_is_rejected(self):
        ocr = poll([b"home"] * 6 + [b"voices"] * 4)
        self.assertIn("Alba", ocr)

    def test_onboarding_is_rejected(self):
        ocr = poll([b"onboarding"] * 6 + [b"voices"] * 4)
        self.assertIn("Voices", ocr)

    def test_never_rendering_screen_times_out(self):
        with self.assertRaises(capture.CaptureTimeout):
            poll([b"blank"], timeout=15.0)

    def test_frame_is_expected(self):
        self.assertFalse(capture.frame_is_expected("voices", "9:41"))
        self.assertTrue(capture.frame_is_expected("voices", "Voices Alba"))
        self.assertFalse(capture.frame_is_expected(
            "voices", "Voices Get Started"))


if __name__ == "__main__":
    unittest.main(verbosity=2)
