#!/usr/bin/env python3
"""Assert an .xcresult actually ran tests (Area 6 P1-1: an empty test
bundle used to pass). Usage: assert_test_results.py <path.xcresult>

Uses `xcrun xcresulttool get test-results summary` (Xcode 16+).
Fails if the summary cannot be read, if fewer than MIN_TESTS ran, if more than MAX_SKIPPED were skipped
(codec quarantine is 4), or if any test failed."""
import json
import subprocess
import sys

MIN_TESTS = 500
MAX_SKIPPED = 25  # codec quarantine is 4; a mass-skip must not pass


def find_key(obj, names):
    if isinstance(obj, dict):
        for name in names:
            if isinstance(obj.get(name), (int, float)) and not isinstance(obj.get(name), bool):
                return obj[name]
        for value in obj.values():
            found = find_key(value, names)
            if found is not None:
                return found
    elif isinstance(obj, list):
        for value in obj:
            found = find_key(value, names)
            if found is not None:
                return found
    return None


def main():
    if len(sys.argv) != 2:
        print(__doc__, file=sys.stderr)
        return 2
    proc = subprocess.run(
        ["xcrun", "xcresulttool", "get", "test-results", "summary",
         "--path", sys.argv[1], "--format", "json"],
        capture_output=True, text=True)
    if proc.returncode != 0:
        print(f"xcresulttool failed:\n{proc.stderr}", file=sys.stderr)
        return 1
    summary = json.loads(proc.stdout)
    total = find_key(summary, ["totalTestCount", "testCount", "totalTests"])
    failed = find_key(summary, ["failedTests", "failedTestCount", "failureCount"]) or 0
    skipped = find_key(summary, ["skippedTests", "skippedTestCount"]) or 0
    passed = find_key(summary, ["passedTests", "passedTestCount"])
    print(f"xcresult summary: total={total} passed={passed} failed={failed} skipped={skipped}")
    if total is None or total < MIN_TESTS:
        print(f"FAIL: only {total} tests ran (minimum {MIN_TESTS}); empty/shrunk bundle?",
              file=sys.stderr)
        return 1
    if failed:
        print(f"FAIL: {failed} test(s) failed", file=sys.stderr)
        return 1
    if skipped > MAX_SKIPPED:
        print(f"FAIL: {skipped} tests skipped (maximum {MAX_SKIPPED}); "
              "quarantine grew silently?", file=sys.stderr)
        return 1
    if passed is not None and passed < MIN_TESTS - MAX_SKIPPED:
        print(f"FAIL: only {passed} tests passed", file=sys.stderr)
        return 1
    print("Test-count assertion passed")
    return 0


if __name__ == "__main__":
    sys.exit(main())
