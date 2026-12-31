// OCR each PNG argument with Vision and print {"filename": "text"} JSON.
// Area 6 P2-1: screenshot gate asserts seeded strings are visible, not
// just that PNGs differ. Run on the macOS CI runner:
//   swift scripts/ci/ocr_screenshots.swift screenshots/*.png > screenshots/ocr.json
//
// Flake hardening (run 287 failed the assert after 284/285 passed):
// a single Vision pass is not deterministic enough to gate on — small
// tab/heading text sits near the default minimumTextHeight (1/32 of
// image height), and one misread glyph ("C1one") failed a correct
// screen. So: lower minimumTextHeight, seed Vision's customWords with
// the expected vocabulary, run two passes (language correction off
// and on) and union the lines, and sort observations into reading
// order so phrase adjacency does not depend on Vision's result order.
// Unioning can only add recognised text: expected tokens get easier
// to prove, forbidden text gets easier to catch.
import Foundation
import Vision

let customWords = [
    "Alba", "Pocket Reader", "Quiet Craft", "Weekend notes",
    "House at the End of the Lane", "Reading List", "Library",
    "Voices", "Narrators", "Designed Voices", "Clone", "Stats",
    "Streak", "Listening", "About",
    "Storage", "Get Started",
]

func recognize(url: URL, languageCorrection: Bool) -> [String] {
    let request = VNRecognizeTextRequest()
    request.recognitionLevel = .accurate
    request.recognitionLanguages = ["en-US"]
    request.usesLanguageCorrection = languageCorrection
    request.customWords = customWords
    // Default 1/32 of a ~2868px-tall capture is ~90px, right at tab
    // label / small heading height; 0.008 keeps small text in play.
    request.minimumTextHeight = 0.008
    let handler = VNImageRequestHandler(url: url, options: [:])
    do {
        try handler.perform([request])
    } catch {
        FileHandle.standardError.write(
            Data("OCR failed for \(url.path): \(error)\n".utf8))
        return []
    }
    // Reading order: top-to-bottom (Vision boxes are bottom-left
    // origin, so larger maxY is higher), then left-to-right.
    let observations = (request.results ?? []).sorted {
        if abs($0.boundingBox.maxY - $1.boundingBox.maxY) > 0.01 {
            return $0.boundingBox.maxY > $1.boundingBox.maxY
        }
        return $0.boundingBox.minX < $1.boundingBox.minX
    }
    return observations.compactMap { $0.topCandidates(1).first?.string }
}

var results: [String: String] = [:]
for path in CommandLine.arguments.dropFirst() {
    let url = URL(fileURLWithPath: path)
    var seen = Set<String>()
    var lines: [String] = []
    for correction in [false, true] {
        for line in recognize(url: url, languageCorrection: correction)
        where seen.insert(line).inserted {
            lines.append(line)
        }
    }
    results[url.lastPathComponent] = lines.joined(separator: "\n")
}
let data = try JSONSerialization.data(
    withJSONObject: results, options: [.sortedKeys])
FileHandle.standardOutput.write(data)
print("")
