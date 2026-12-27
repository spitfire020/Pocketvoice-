import SwiftUI

/// Bottom sheet presented from Library's "+" button with direct ways to
/// import or add content into Library without routing through a Create tab.
struct AddToLibrarySheet: View {
    @Environment(AppState.self) private var appState
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ZStack {
                AppBackground()
                ScrollView {
                    VStack(spacing: 10) {
                        optionRow(
                            title: "Import File",
                            subtitle: "EPUB, PDF, DOCX, TXT, subtitles, or images",
                            icon: "book.closed.fill"
                        ) {
                            choose(.file(subtitlesOnly: false))
                        }

                        optionRow(
                            title: "Paste from Clipboard",
                            subtitle: "Save copied text, link, or transcript straight to Library",
                            icon: "doc.on.clipboard.fill"
                        ) {
                            choose(.paste)
                        }

                        optionRow(
                            title: "Web URL",
                            subtitle: "Pull an article from any web link",
                            icon: "link"
                        ) {
                            choose(.url(prefill: nil))
                        }

                        if DocumentScanView.isAvailable {
                            optionRow(
                                title: "Scan Pages",
                                subtitle: "Capture printed pages with the camera",
                                icon: "doc.viewfinder.fill"
                            ) {
                                choose(.scan)
                            }
                        }

                        optionRow(
                            title: "RSS / Podcast",
                            subtitle: "Import an episode transcript from a feed or Apple Podcasts",
                            icon: "antenna.radiowaves.left.and.right"
                        ) {
                            choose(.feed(initialURL: nil))
                        }

                        optionRow(
                            title: "Type Text",
                            subtitle: "Write from scratch or use voice controls & dialogue",
                            icon: "square.and.pencil"
                        ) {
                            choose(.write)
                        }
                    }
                    .padding(.horizontal, Theme.screenMargin)
                    .padding(.top, 6)
                    .padding(.bottom, 20)
                }
            }
            .navigationTitle("Add to Library")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                        .foregroundStyle(Theme.textSecondary)
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .paperSheet()
    }

    private func choose(_ request: ImportRequest) {
        // ImportCoordinator dismisses the current sheet before presenting the
        // next sheet/fileImporter/alert so SwiftUI never drops a presentation.
        appState.importCoordinator.request(request)
    }

    private func optionRow(
        title: String,
        subtitle: String,
        icon: String,
        action: @escaping () -> Void
    ) -> some View {
        let shape = RoundedRectangle(cornerRadius: Theme.controlRadius, style: .continuous)
        return Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: icon)
                    .font(.body.weight(.semibold))
                    .foregroundStyle(Theme.accentText)
                    .frame(width: 36, height: 36)
                    .background(Theme.elevatedColor, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Theme.textPrimary)
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(Theme.textSecondary)
                        .lineLimit(2)
                }

                Spacer(minLength: 4)

                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Theme.textSecondary.opacity(0.65))
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .frame(minHeight: Theme.minTouchTarget)
            .background(Theme.surfaceColor, in: shape)
            .overlay(shape.strokeBorder(Theme.hairline, lineWidth: 0.75))
            .contentShape(shape)
        }
        .buttonStyle(PressableButtonStyle())
        .accessibilityLabel(title)
        .accessibilityHint(subtitle)
    }
}
