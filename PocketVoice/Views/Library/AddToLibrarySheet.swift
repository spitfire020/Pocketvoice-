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
                    VStack(spacing: 16) {
                        HStack(spacing: 12) {
                            heroOptionTile(
                                title: "Import Book / File",
                                subtitle: "EPUB, PDF, DOCX, TXT, MD, SRT, VTT, image",
                                icon: "book.closed.fill"
                            ) {
                                choose(.file(subtitlesOnly: false))
                            }
                            heroOptionTile(
                                title: "Paste Clipboard",
                                subtitle: "Link, transcript, or text",
                                icon: "doc.on.clipboard.fill"
                            ) {
                                choose(.paste)
                            }
                        }

                        Card(style: .standard, padding: 6) {
                            VStack(spacing: 0) {
                                groupedOptionRow(
                                    title: "Web Article URL",
                                    subtitle: "Extract clean reading prose from any link",
                                    icon: "link"
                                ) {
                                    choose(.url(prefill: nil))
                                }

                                if DocumentScanView.isAvailable {
                                    Divider().overlay(Theme.hairline).padding(.leading, 62)
                                    groupedOptionRow(
                                        title: "Scan Printed Pages",
                                        subtitle: "Offline camera OCR into your Library",
                                        icon: "doc.viewfinder.fill"
                                    ) {
                                        choose(.scan)
                                    }
                                }

                                Divider().overlay(Theme.hairline).padding(.leading, 62)
                                groupedOptionRow(
                                    title: "Podcast & RSS Feed",
                                    subtitle: "Import full episode transcripts or show notes",
                                    icon: "antenna.radiowaves.left.and.right"
                                ) {
                                    choose(.feed(initialURL: nil))
                                }

                                Divider().overlay(Theme.hairline).padding(.leading, 62)
                                groupedOptionRow(
                                    title: "Write & Dialogue Studio",
                                    subtitle: "Compose scripts with two voices & pauses",
                                    icon: "square.and.pencil"
                                ) {
                                    choose(.write)
                                }
                            }
                        }

                        HStack(spacing: 6) {
                            Image(systemName: "safari")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(Theme.accentText)
                            Text("Tip: Share any article from Safari straight to Pocket Reader.")
                                .font(.caption)
                                .foregroundStyle(Theme.textSecondary)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 11)
                        .background(Theme.elevatedColor, in: RoundedRectangle(cornerRadius: Theme.controlRadius, style: .continuous))
                    }
                    .padding(.horizontal, Theme.screenMargin)
                    .padding(.top, 8)
                    .padding(.bottom, 22)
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

    private func heroOptionTile(
        title: String,
        subtitle: String,
        icon: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Card(style: .standard, padding: 14) {
                VStack(alignment: .leading, spacing: 12) {
                    Image(systemName: icon)
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(Theme.accentText)
                        .frame(width: 42, height: 42)
                        .background(Theme.accentColor.opacity(0.13), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(title)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(Theme.textPrimary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.85)
                        Text(subtitle)
                            .font(.caption2)
                            .foregroundStyle(Theme.textSecondary)
                            .lineLimit(2)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .buttonStyle(PressableButtonStyle())
        .accessibilityLabel(title)
        .accessibilityHint(subtitle)
    }

    private func groupedOptionRow(
        title: String,
        subtitle: String,
        icon: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: icon)
                    .font(.body.weight(.semibold))
                    .foregroundStyle(Theme.accentText)
                    .frame(width: 38, height: 38)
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
                    .foregroundStyle(Theme.textSecondary.opacity(0.6))
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 10)
            .frame(minHeight: Theme.minTouchTarget)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityHint(subtitle)
    }
}
