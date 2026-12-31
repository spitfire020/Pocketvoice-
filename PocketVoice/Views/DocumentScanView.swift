import AVFoundation
import SwiftUI
import UIKit
import VisionKit

/// Multi-page camera document scan (VisionKit) with on-device OCR.
///
/// The system scanner is presented first; once pages are captured the
/// sheet stays open and shows OCR progress (page x of y) with a
/// Cancel button. Cancelling keeps the text recognised so far and
/// reports that in the import warnings, as do the 50-page cap and
/// per-page OCR problems.
struct DocumentScanView: View {
    static let maxPages = 50

    var onScanStart: (() -> Void)?
    var onImported: ((ImportedText) -> Void)?
    var onText: ((String) -> Void)?
    var onCancel: () -> Void
    var onError: (String) -> Void

    @StateObject private var model = DocumentScanModel()

    init(
        onScanStart: (() -> Void)? = nil,
        onImported: @escaping (ImportedText) -> Void,
        onCancel: @escaping () -> Void,
        onError: @escaping (String) -> Void
    ) {
        self.onScanStart = onScanStart
        self.onImported = onImported
        self.onText = nil
        self.onCancel = onCancel
        self.onError = onError
    }

    /// Compatibility initialiser for callers that only want the text.
    init(
        onScanStart: (() -> Void)? = nil,
        onText: @escaping (String) -> Void,
        onCancel: @escaping () -> Void,
        onError: @escaping (String) -> Void
    ) {
        self.onScanStart = onScanStart
        self.onImported = nil
        self.onText = onText
        self.onCancel = onCancel
        self.onError = onError
    }

    static var isAvailable: Bool {
        VNDocumentCameraViewController.isSupported
    }

    var body: some View {
        Group {
            switch model.phase {
            case .checkingPermission, .scanning, .finished:
                // Placeholder behind the full-screen camera cover; if the
                // cover is dismissed by any other path this is not a
                // blank dead end.
                placeholderView
            case .permissionDenied:
                permissionDeniedView
            case .processing:
                processingView
            }
        }
        .fullScreenCover(
            isPresented: Binding(
                get: { model.phase == .scanning },
                set: { presented in
                    if !presented { model.cameraDidCancel() }
                }
            )
        ) {
            DocumentCameraRepresentable(model: model)
                .ignoresSafeArea()
        }
        .onAppear {
            model.onScanStart = onScanStart
            model.onImported = onImported
            model.onText = onText
            model.onCancel = onCancel
            model.onError = onError
        }
        .task {
            await model.prepareCameraAccess()
        }
        .interactiveDismissDisabled(model.phase == .processing)
        .onDisappear {
            model.cancelOnDismiss()
        }
    }

    private var placeholderView: some View {
        ZStack {
            AppBackground()
            VStack(spacing: 16) {
                ProgressView()
                Text("Opening scanner…")
                    .font(Theme.titleFont(.title3))
                    .foregroundStyle(Theme.textPrimary)
                Button("Cancel") { model.cameraDidCancel() }
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Theme.accentText)
                    .frame(minWidth: Theme.minTouchTarget, minHeight: Theme.minTouchTarget)
            }
            .padding(Theme.screenMargin)
        }
        .paperSheet()
    }

    private var permissionDeniedView: some View {
        ZStack {
            AppBackground()
            VStack(spacing: 18) {
                Image(systemName: "camera.fill")
                    .font(.largeTitle)
                    .foregroundStyle(Theme.textSecondary)
                    .accessibilityHidden(true)
                Text("Camera access required")
                    .font(Theme.titleFont(.title3))
                    .foregroundStyle(Theme.textPrimary)
                Text("Allow camera access in Settings to scan printed pages on-device.")
                    .font(.subheadline)
                    .foregroundStyle(Theme.textSecondary)
                    .multilineTextAlignment(.center)
                PrimaryButton(title: "Open Settings", systemImage: "gear") {
                    if let url = URL(string: UIApplication.openSettingsURLString) {
                        UIApplication.shared.open(url)
                    }
                }
                .frame(maxWidth: 260)
                Button("Cancel") { onCancel() }
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Theme.accentText)
                    .frame(minWidth: Theme.minTouchTarget, minHeight: Theme.minTouchTarget)
            }
            .padding(Theme.screenMargin)
        }
        .paperSheet()
    }

    private var processingView: some View {
        ZStack {
            AppBackground()
            VStack(spacing: 20) {
                Image(systemName: "doc.viewfinder")
                    .font(.largeTitle)
                    .foregroundStyle(Theme.textSecondary)
                    .accessibilityHidden(true)
                Text("Reading scanned pages")
                    .font(Theme.titleFont(.title3))
                    .foregroundStyle(Theme.textPrimary)
                if model.totalPages > 0 {
                    ProgressView(
                        value: Double(model.completedPages),
                        total: Double(model.totalPages)
                    )
                    .progressViewStyle(.linear)
                    .tint(Theme.accentColor)
                    .accessibilityHidden(true)
                    Text("Page \(model.currentPage) of \(model.totalPages)")
                        .font(.subheadline)
                        .foregroundStyle(Theme.textSecondary)
                        .monospacedDigit()
                } else {
                    ProgressView()
                    Text("Preparing pages…")
                        .font(.subheadline)
                        .foregroundStyle(Theme.textSecondary)
                }
                Button(role: .destructive) {
                    model.cancelProcessing()
                } label: {
                    Text(model.isCancelling ? "Cancelling…" : "Cancel and keep text so far")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Theme.danger)
                        .padding(.horizontal, 16)
                        .frame(minHeight: Theme.minTouchTarget)
                        .background(Theme.surfaceColor, in: Capsule())
                        .overlay(Capsule().strokeBorder(Theme.hairline, lineWidth: 0.75))
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .disabled(model.isCancelling)
            }
            .padding(Theme.screenMargin)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .accessibilityElement(children: .contain)
            .accessibilityLabel(model.totalPages > 0
                ? "Reading scanned pages, page \(model.currentPage) of \(model.totalPages)"
                : "Reading scanned pages")
        }
        .paperSheet()
    }
}

@MainActor
final class DocumentScanModel: ObservableObject {
    enum Phase {
        case checkingPermission
        case permissionDenied
        case scanning
        case processing
        case finished
    }

    @Published var phase: Phase = .checkingPermission
    @Published var currentPage = 0
    @Published var completedPages = 0
    @Published var totalPages = 0
    @Published var isCancelling = false

    var onScanStart: (() -> Void)?
    var onImported: ((ImportedText) -> Void)?
    var onText: ((String) -> Void)?
    var onCancel: (() -> Void)?
    var onError: ((String) -> Void)?

    private var processingTask: Task<Void, Never>?
    private var cancelRequested = false
    private var dismissed = false

    func prepareCameraAccess() async {
        guard phase == .checkingPermission else { return }
        let status = AVCaptureDevice.authorizationStatus(for: .video)
        switch status {
        case .authorized:
            try? await Task.sleep(nanoseconds: 150_000_000)
            guard !dismissed, phase == .checkingPermission else { return }
            phase = .scanning
        case .notDetermined:
            let granted = await AVCaptureDevice.requestAccess(for: .video)
            guard !dismissed, phase == .checkingPermission else { return }
            phase = granted ? .scanning : .permissionDenied
        case .denied, .restricted:
            phase = .permissionDenied
        @unknown default:
            phase = .permissionDenied
        }
    }

    func cancelProcessing() {
        guard phase == .processing, !isCancelling else { return }
        isCancelling = true
        cancelRequested = true
        processingTask?.cancel()
    }

    func cancelOnDismiss() {
        // Ignore onDisappear triggered while presenting the camera fullScreenCover.
        guard phase != .scanning else { return }
        if phase == .processing {
            // Swipe-dismiss keeps text recognised so far: request
            // cancellation but let process() deliver via onImported
            // instead of discarding everything.
            cancelRequested = true
            processingTask?.cancel()
            return
        }
        dismissed = true
    }

    func cameraDidCancel() {
        guard phase == .checkingPermission || phase == .scanning else { return }
        dismissed = true
        phase = .finished
        onCancel?()
    }

    func cameraDidFail(with error: Error) {
        guard phase == .scanning else { return }
        dismissed = true
        phase = .finished
        onError?("Scanning failed: \(error.localizedDescription)")
    }

    func cameraDidFinish(with scan: VNDocumentCameraScan) {
        guard phase == .scanning else { return }
        phase = .processing
        totalPages = min(scan.pageCount, DocumentScanView.maxPages)
        currentPage = 0
        completedPages = 0
        onScanStart?()
        processingTask = Task { @MainActor [weak self] in
            await self?.process(scan: scan)
        }
    }

    private func process(scan: VNDocumentCameraScan) async {
        var warnings: [String] = []
        if scan.pageCount > DocumentScanView.maxPages {
            warnings.append(
                "Only the first \(DocumentScanView.maxPages) of \(scan.pageCount) scanned pages were imported."
            )
        }
        var pages: [String] = []
        var total = 0
        var cancelled = false
        var stoppedAtCharacterLimit = false
        let pageLimit = min(scan.pageCount, DocumentScanView.maxPages)
        for index in 0..<pageLimit {
            if cancelRequested || Task.isCancelled {
                cancelled = true
                break
            }
            currentPage = index + 1
            let pageImage: UIImage = autoreleasepool {
                scan.imageOfPage(at: index)
            }
            do {
                let ocr = try await OCRService.recognizeText(in: pageImage)
                let trimmed = ocr.text.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.isEmpty {
                    warnings.append("Page \(index + 1) had no readable text and was skipped.")
                } else {
                    pages.append(trimmed)
                    total += trimmed.count
                }
                for warning in ocr.warnings {
                    warnings.append("Page \(index + 1): \(warning)")
                }
            } catch is CancellationError {
                cancelled = true
                break
            } catch {
                warnings.append(
                    "Page \(index + 1): text recognition failed (\(error.localizedDescription))."
                )
            }
            completedPages = index + 1
            if total >= ArticleExtractor.maxArticleCharacters {
                stoppedAtCharacterLimit = index + 1 < pageLimit
                break
            }
        }
        if dismissed {
            processingTask = nil
            return
        }
        if cancelled {
            warnings.append(
                "Scan cancelled — kept the text from \(pages.count) of \(pageLimit) page\(pageLimit == 1 ? "" : "s")."
            )
        }
        if stoppedAtCharacterLimit {
            warnings.append(
                "Import stopped at the \(ArticleExtractor.maxArticleCharacters.formatted())-character limit; the remaining pages were not imported."
            )
        }
        phase = .finished
        processingTask = nil
        let text = pages.joined(separator: "\n\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty {
            if cancelled {
                onCancel?()
            } else {
                onError?("No readable text was found in that scan.")
            }
            return
        }
        let imported = ImportedText(
            title: "Scanned document",
            text: text,
            warnings: warnings
        ).capped(at: ArticleExtractor.maxArticleCharacters)
        if let onImported {
            onImported(imported)
        } else {
            onText?(imported.text)
        }
    }
}

private struct DocumentCameraRepresentable: UIViewControllerRepresentable {
    let model: DocumentScanModel

    func makeCoordinator() -> Coordinator {
        Coordinator(model: model)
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
        context.coordinator.model = model
    }

    final class Coordinator: NSObject, VNDocumentCameraViewControllerDelegate {
        var model: DocumentScanModel

        init(model: DocumentScanModel) {
            self.model = model
        }

        func documentCameraViewController(
            _ controller: VNDocumentCameraViewController,
            didFinishWith scan: VNDocumentCameraScan
        ) {
            Task { @MainActor [model] in
                model.cameraDidFinish(with: scan)
            }
        }

        func documentCameraViewControllerDidCancel(
            _ controller: VNDocumentCameraViewController
        ) {
            Task { @MainActor [model] in
                model.cameraDidCancel()
            }
        }

        func documentCameraViewController(
            _ controller: VNDocumentCameraViewController,
            didFailWithError error: Error
        ) {
            Task { @MainActor [model] in
                model.cameraDidFail(with: error)
            }
        }
    }
}
