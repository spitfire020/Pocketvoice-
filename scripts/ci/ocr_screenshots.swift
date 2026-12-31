// OCR each PNG argument with Vision and print {"filename": "text"} JSON.
// Area 6 P2-1: screenshot gate asserts seeded strings are visible, not
// just that PNGs differ. Run on the macOS CI runner:
//   swift scripts/ci/ocr_screenshots.swift screenshots/*.png > screenshots/ocr.json
import Foundation
import Vision

var results: [String: String] = [:]
for path in CommandLine.arguments.dropFirst() {
    let url = URL(fileURLWithPath: path)
    let request = VNRecognizeTextRequest()
    request.recognitionLevel = .accurate
    request.recognitionLanguages = ["en-US"]
    request.usesLanguageCorrection = false
    let handler = VNImageRequestHandler(url: url, options: [:])
    do {
        try handler.perform([request])
        let lines = (request.results ?? []).compactMap {
            $0.topCandidates(1).first?.string
        }
        results[url.lastPathComponent] = lines.joined(separator: "\n")
    } catch {
        FileHandle.standardError.write(
            Data("OCR failed for \(path): \(error)\n".utf8))
        results[url.lastPathComponent] = ""
    }
}
let data = try JSONSerialization.data(
    withJSONObject: results, options: [.sortedKeys])
FileHandle.standardOutput.write(data)
print("")
