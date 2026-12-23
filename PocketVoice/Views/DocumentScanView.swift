import SwiftUI
import VisionKit

/// Multi-page camera document scan (VisionKit) with on-device OCR.
/// Presents the system scanner; recognised text is returned via `onText`.
struct DocumentScanView: UIViewControllerRepresentable {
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
    ) {}

    final class Coordinator: NSObject, VNDocumentCameraViewControllerDelegate {
        private let parent: DocumentScanView

        init(parent: DocumentScanView) {
            self.parent = parent
        }

        func documentCameraViewController(
            _ controller: VNDocumentCameraViewController,
            didFinishWith scan: VNDocumentCameraScan
        ) {
            let images = (0..<scan.pageCount).map { scan.imageOfPage(at: $0) }
            controller.dismiss(animated: true)
            Task { @MainActor in
                var pages: [String] = []
                for image in images {
                    if let text = try? await AdvancedImporter.ocrText(in: image),
                       !text.isEmpty {
                        pages.append(text)
                    }
                }
                if pages.isEmpty {
                    parent.onError("No readable text was found in that scan.")
                } else {
                    parent.onText(pages.joined(separator: "\n\n"))
                }
            }
        }

        func documentCameraViewControllerDidCancel(
            _ controller: VNDocumentCameraViewController
        ) {
            controller.dismiss(animated: true)
            parent.onCancel()
        }

        func documentCameraViewController(
            _ controller: VNDocumentCameraViewController,
            didFailWithError error: Error
        ) {
            controller.dismiss(animated: true)
            parent.onError("Scanning failed: \(error.localizedDescription)")
        }
    }
}
