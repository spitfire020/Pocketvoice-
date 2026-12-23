import SwiftUI
import VisionKit

/// Multi-page camera document scan (VisionKit) with on-device OCR.
/// Presents the system scanner; recognised text is returned via `onText`.
struct DocumentScanView: UIViewControllerRepresentable {
    var onScanStart: (() -> Void)? = nil
    var onText: (String) -> Void
    var onCancel: () -> Void
    var onError: (String) -> Void

    static var isAvailable: Bool {
        VNDocumentCameraViewController.isSupported
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeUIViewController(context: Context) -> VNDocumentCameraViewController {
        let controller = VNDocumentCameraViewController()
        controller.delegate = context.coordinator
        return controller
    }

    func updateUIViewController(
        _ uiViewController: VNDocumentCameraViewController,
        context: Context
    ) {
        context.coordinator.parent = self
    }

    final class Coordinator: NSObject, VNDocumentCameraViewControllerDelegate {
        var parent: DocumentScanView

        init(parent: DocumentScanView) {
            self.parent = parent
        }

        func documentCameraViewController(
            _ controller: VNDocumentCameraViewController,
            didFinishWith scan: VNDocumentCameraScan
        ) {
            let onText = parent.onText
            let onError = parent.onError
            parent.onScanStart?()
            Task { @MainActor in
                var pages: [String] = []
                var total = 0
                var lastOCRError: Error?
                for index in 0..<scan.pageCount {
                    if Task.isCancelled { return }
                    let pageImage: UIImage = autoreleasepool {
                        scan.imageOfPage(at: index)
                    }
                    do {
                        let text = try await AdvancedImporter.ocrText(in: pageImage)
                        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !trimmed.isEmpty {
                            pages.append(trimmed)
                            total += trimmed.count
                        }
                    } catch is CancellationError {
                        return
                    } catch {
                        lastOCRError = error
                    }
                    if total >= ArticleExtractor.maxCharacters { break }
                }
                if pages.isEmpty {
                    if let lastOCRError {
                        onError("Couldn't read text from that scan: \(lastOCRError.localizedDescription)")
                    } else {
                        onError("No readable text was found in that scan.")
                    }
                } else {
                    onText(String(pages.joined(separator: "\n\n").prefix(ArticleExtractor.maxCharacters)))
                }
            }
        }

        func documentCameraViewControllerDidCancel(
            _ controller: VNDocumentCameraViewController
        ) {
            parent.onCancel()
        }

        func documentCameraViewController(
            _ controller: VNDocumentCameraViewController,
            didFailWithError error: Error
        ) {
            parent.onError("Scanning failed: \(error.localizedDescription)")
        }
    }
}
