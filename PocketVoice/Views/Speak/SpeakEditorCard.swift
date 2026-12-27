import SwiftUI

struct SpeakDraftSnapshot {
    var text: String
    var urlText: String
    var extractedSource: ExtractedArticle?
    var importedTitle: String?
    var importedSourceURL: String?
}

struct SpeakStarterPrompt: Identifiable {
    let id: String
    let label: String
    let icon: String
    let text: String
    var enableDialogue: Bool = false

    static let defaults: [SpeakStarterPrompt] = [
        SpeakStarterPrompt(
            id: "briefing",
            label: "Morning briefing",
            icon: "sun.horizon.fill",
            text: "Good morning! Here is your quick focus note for today. Start with the single task that matters most, silence distractions for forty-five minutes, and take a real break before lunch."
        ),
        SpeakStarterPrompt(
            id: "story",
            label: "Expressive story",
            icon: "sparkles",
            text: "The harbor was quiet before sunrise, save for the soft creak of wooden masts and the distant hum of a ferry returning home. [pause 0.8s] Then, all at once, the first warm band of light spilled across the water."
        ),
        SpeakStarterPrompt(
            id: "dialogue",
            label: "Two-voice dialogue",
            icon: "person.2.wave.2.fill",
            text: "A: Did you hear that the whole voice runs completely offline on the phone?\nB: Yeah! No cloud, no waiting on a server, and you can even follow every sentence live.",
            enableDialogue: true
        ),
    ]
}

enum SpeakFocusField: Hashable {
    case editor
    case url
}

struct SpeakEditorCard: View {
    @Environment(\.colorScheme) private var colorScheme

    @Binding var text: String
    var focusedField: FocusState<SpeakFocusField?>.Binding
    var wordCountSummary: String
    var activeSourceTitle: String?
    var activeSourceDomain: String?
    var hasExtractedSource: Bool
    var isExtracting: Bool
    var isImportingDocument: Bool
    var isResultMatchingText: Bool
    var maxCharacters: Int
    var starterPrompts: [SpeakStarterPrompt]
    var onPaste: () -> Void
    var onOpenFileImporter: () -> Void
    var onOpenFeedImport: () -> Void
    var onOpenSubtitleImporter: () -> Void
    var onOpenScanner: () -> Void
    var onShowURLField: () -> Void
    var onToggleURLField: () -> Void
    var onClear: () -> Void
    var onApplyStarter: (SpeakStarterPrompt) -> Void

    var body: some View {
        let accent = Theme.adaptiveAccent(for: colorScheme)
        Card(style: .hero, padding: 14) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 4) {
                    Text(wordCountSummary)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(Theme.secondaryText(for: colorScheme))
                        .lineLimit(1)
                    Spacer()
                    Menu {
                        Button(action: onPaste) {
                            Label("Paste from clipboard", systemImage: "doc.on.clipboard")
                        }
                        .disabled(isExtracting)
                        Button(action: onOpenFileImporter) {
                            Label("File (.txt, .md, .pdf, .docx, .epub, image)", systemImage: "doc.badge.plus")
                        }
                        if DocumentScanView.isAvailable {
                            Button(action: onOpenScanner) {
                                Label("Scan pages with camera", systemImage: "doc.viewfinder")
                            }
                        }
                        Button(action: onShowURLField) {
                            Label("Extract from URL", systemImage: "link")
                        }
                        Button(action: onOpenFeedImport) {
                            Label("Feed / Podcast (RSS, Apple Podcasts)", systemImage: "antenna.radiowaves.left.and.right")
                        }
                        Button(action: onOpenSubtitleImporter) {
                            Label("Subtitles (.srt, .vtt)", systemImage: "captions.bubble")
                        }
                    } label: {
                        Label(isImportingDocument ? "Importing…" : "Import", systemImage: "plus.circle.fill")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(Theme.textPrimary)
                            .padding(.horizontal, 6)
                            .frame(minHeight: Theme.minTouchTarget)
                            .contentShape(Rectangle())
                    }
                    .disabled(isImportingDocument)
                    .accessibilityLabel("Import text from clipboard, file, scan, URL, podcast feed, or subtitles")
                    .accessibilityHint("Opens import options")

                    if !text.isEmpty {
                        Button(action: onClear) {
                            Text("Clear")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(Theme.secondaryText(for: colorScheme))
                                .padding(.horizontal, 6)
                                .frame(minWidth: Theme.minTouchTarget, minHeight: Theme.minTouchTarget)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }

                if activeSourceTitle != nil || activeSourceDomain != nil {
                    StatusPill(
                        title: [activeSourceTitle ?? "Shared page", activeSourceDomain].compactMap { $0 }.joined(separator: " · "),
                        systemImage: hasExtractedSource ? "doc.text.fill" : "safari"
                    )
                }

                ZStack(alignment: .topLeading) {
                    if text.isEmpty {
                        Text("Type, paste, or share an article to hear it read aloud…")
                            .font(.system(.body, design: .serif))
                            .foregroundStyle(Theme.hintText(for: colorScheme))
                            .padding(.top, 8)
                            .padding(.leading, 5)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                    TextEditor(text: $text)
                        .focused(focusedField, equals: .editor)
                        .font(.system(.body, design: .serif))
                        .foregroundStyle(Theme.textPrimary)
                        .tint(Theme.accentColor)
                        .frame(minHeight: text.isEmpty ? 180 : 220)
                        .scrollContentBackground(.hidden)
                        .accessibilityLabel("Text to speak")
                }

                if text.isEmpty {
                    Divider().overlay(Theme.hairline)

                    VStack(alignment: .leading, spacing: 8) {
                        Text("Try a starter")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(Theme.textSecondary)
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 8) {
                                ForEach(starterPrompts) { prompt in
                                    Button {
                                        onApplyStarter(prompt)
                                    } label: {
                                        HStack(spacing: 5) {
                                            Image(systemName: prompt.icon)
                                                .font(.caption2.weight(.semibold))
                                                .foregroundStyle(Theme.accentText)
                                            Text(prompt.label)
                                                .font(.caption.weight(.semibold))
                                                .foregroundStyle(Theme.textPrimary)
                                        }
                                        .padding(.horizontal, 11)
                                        .frame(minHeight: 34)
                                        .background(Theme.elevatedColor, in: Capsule())
                                        .overlay(Capsule().strokeBorder(Theme.hairline, lineWidth: 0.75))
                                        .contentShape(Capsule())
                                    }
                                    .buttonStyle(PressableButtonStyle())
                                }
                            }
                        }
                    }

                    HStack(spacing: 6) {
                        compactChip("Paste", icon: "doc.on.clipboard", action: onPaste)
                        compactChip("URL", icon: "link", action: onToggleURLField)
                        compactChip("Book", icon: "book.closed", action: onOpenFileImporter)
                        if DocumentScanView.isAvailable {
                            compactChip("Scan", icon: "doc.viewfinder", action: onOpenScanner)
                        }
                        compactChip("Feed", icon: "antenna.radiowaves.left.and.right", action: onOpenFeedImport)
                    }
                } else {
                    HStack {
                        if isResultMatchingText {
                            Label("Ready to play below", systemImage: "checkmark.circle.fill")
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(Theme.success(for: colorScheme))
                        } else {
                            Text(wordCountSummary)
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(Theme.secondaryText(for: colorScheme))
                        }
                        Spacer()
                        Text("\(text.count.formatted()) / \(maxCharacters.formatted())")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(text.count > maxCharacters ? Theme.danger : Theme.secondaryText(for: colorScheme))
                            .accessibilityLabel("\(text.count) of \(maxCharacters) characters")
                    }
                }
            }
        }
    }

    private func compactChip(_ title: String, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 3) {
                Image(systemName: icon)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Theme.accentText)
                Text(title)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(Theme.textPrimary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)
            .background(Theme.elevatedColor, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Theme.hairline, lineWidth: 0.75))
            .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .buttonStyle(PressableButtonStyle())
        .accessibilityLabel(title)
    }
}

struct SpeakURLCard: View {
    @Environment(\.colorScheme) private var colorScheme

    @Binding var urlText: String
    var focusedField: FocusState<SpeakFocusField?>.Binding
    var isExtracting: Bool
    var onClose: () -> Void
    var onExtract: () -> Void

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Theme.controlRadius, style: .continuous)
        Card(style: .standard, padding: 14) {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Label("Extract from URL", systemImage: "link")
                        .font(.subheadline.weight(.semibold))
                    Spacer()
                    Button {
                        focusedField.wrappedValue = nil
                        onClose()
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(Theme.secondaryText(for: colorScheme))
                            .frame(width: Theme.minTouchTarget, height: Theme.minTouchTarget)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Hide URL extractor")
                }
                HStack(spacing: 10) {
                    TextField("https://example.com/article", text: $urlText)
                        .focused(focusedField, equals: .url)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                        .submitLabel(.go)
                        .onSubmit {
                            if !isExtracting && !urlText.trimmingCharacters(in: .whitespaces).isEmpty {
                                focusedField.wrappedValue = nil
                                onExtract()
                            }
                        }
                        .accessibilityLabel("Article URL")
                        .paperField()
                    Button(action: onExtract) {
                        if isExtracting {
                            ProgressView()
                                .tint(Theme.palette.primaryButtonForeground(for: colorScheme))
                                .frame(width: 76, height: Theme.minTouchTarget)
                        } else {
                            Text("Extract")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(Theme.palette.primaryButtonForeground(for: colorScheme))
                                .frame(width: 76, height: Theme.minTouchTarget)
                        }
                    }
                    .background(Theme.accentColor, in: shape)
                    .buttonStyle(PressableButtonStyle())
                    .disabled(isExtracting || urlText.trimmingCharacters(in: .whitespaces).isEmpty)
                    .accessibilityLabel("Extract article text")
                }
            }
        }
    }
}

struct SpeakExtractSuggestion: View {
    @Environment(\.colorScheme) private var colorScheme
    var isExtracting: Bool
    var onExtract: () -> Void

    var body: some View {
        let accent = Theme.adaptiveAccent(for: colorScheme)
        let shape = RoundedRectangle(cornerRadius: Theme.controlRadius, style: .continuous)
        HStack(spacing: 10) {
            Image(systemName: "wand.and.stars")
                .foregroundStyle(accent)
            Text("That looks like a link. Pull the article text?")
                .font(.subheadline)
            Spacer()
            Button(action: onExtract) {
                Text("Extract")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Theme.backgroundColor)
                    .padding(.horizontal, 16)
                    .frame(minHeight: Theme.minTouchTarget)
                    .background(Theme.textPrimary, in: Capsule())
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .disabled(isExtracting)
        }
        .padding(12)
        .background(Theme.surfaceColor, in: shape)
        .overlay(shape.strokeBorder(Theme.hairline, lineWidth: 0.75))
        .transition(.opacity)
    }
}

struct SpeakUndoBanner: View {
    @Environment(\.colorScheme) private var colorScheme
    var onUndo: () -> Void
    var onDismiss: () -> Void

    var body: some View {
        let accent = Theme.adaptiveAccent(for: colorScheme)
        let shape = RoundedRectangle(cornerRadius: Theme.controlRadius, style: .continuous)
        HStack(spacing: 10) {
            Image(systemName: "arrow.uturn.backward.circle.fill")
                .foregroundStyle(accent)
            Text("Draft cleared")
                .font(.subheadline.weight(.medium))
            Spacer()
            Button("Undo", action: onUndo)
                .font(.subheadline.weight(.bold))
                .foregroundStyle(accent)
                .frame(minWidth: Theme.minTouchTarget, minHeight: Theme.minTouchTarget)
            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Theme.secondaryText(for: colorScheme))
                    .frame(width: Theme.minTouchTarget, height: Theme.minTouchTarget)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss undo notice")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(Theme.palette.surface(for: .standard, scheme: colorScheme), in: shape)
        .overlay(shape.strokeBorder(Theme.hairlineBorder(for: .standard, scheme: colorScheme), lineWidth: 0.75))
    }
}

struct SpeakNoticeBanner: View {
    @Environment(\.colorScheme) private var colorScheme
    var message: String
    var onDismiss: () -> Void

    var body: some View {
        let accent = Theme.adaptiveAccent(for: colorScheme)
        let shape = RoundedRectangle(cornerRadius: Theme.controlRadius, style: .continuous)
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "info.circle.fill")
                .foregroundStyle(accent)
            Text(message)
                .font(.subheadline)
            Spacer()
            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Theme.secondaryText(for: colorScheme))
                    .frame(width: Theme.minTouchTarget, height: Theme.minTouchTarget)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss notice")
        }
        .padding(12)
        .background(Theme.surfaceColor, in: shape)
        .overlay(shape.strokeBorder(Theme.hairline, lineWidth: 0.75))
    }
}
