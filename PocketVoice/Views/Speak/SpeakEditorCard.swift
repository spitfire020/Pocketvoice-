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

struct SpeakEditorCard: View {
    @Environment(\.colorScheme) private var colorScheme

    @Binding var text: String
    var isKeyboardFocused: FocusState<Bool>.Binding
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
                            .foregroundStyle(accent)
                            .padding(.vertical, 8)
                            .padding(.horizontal, 6)
                            .contentShape(Rectangle())
                    }
                    .disabled(isImportingDocument)
                    .accessibilityLabel("Import text from clipboard, file, scan, URL, podcast feed, or subtitles")

                    if !text.isEmpty {
                        Button(action: onClear) {
                            Text("Clear")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(Theme.secondaryText(for: colorScheme))
                                .padding(.vertical, 8)
                                .padding(.horizontal, 6)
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
                        Text("Type, paste, or share an article to hear it read aloud in English…")
                            .font(.body)
                            .foregroundStyle(Theme.hintText(for: colorScheme))
                            .padding(.top, 8)
                            .padding(.leading, 5)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                    TextEditor(text: $text)
                        .focused(isKeyboardFocused)
                        .font(.body)
                        .frame(minHeight: text.isEmpty ? 132 : 168)
                        .scrollContentBackground(.hidden)
                        .accessibilityLabel("Text to speak")
                }

                if text.isEmpty {
                    Divider().opacity(0.45)

                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            QuickActionChip(title: "Paste", systemImage: "doc.on.clipboard", action: onPaste)
                            QuickActionChip(title: "URL", systemImage: "link", action: onToggleURLField)
                            QuickActionChip(title: "File", systemImage: "doc.text", action: onOpenFileImporter)
                            if DocumentScanView.isAvailable {
                                QuickActionChip(title: "Scan", systemImage: "doc.viewfinder", action: onOpenScanner)
                            }
                        }
                    }

                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(starterPrompts) { prompt in
                                Button {
                                    onApplyStarter(prompt)
                                } label: {
                                    HStack(spacing: 5) {
                                        Image(systemName: prompt.icon)
                                            .font(.caption2.weight(.semibold))
                                            .foregroundStyle(accent)
                                        Text(prompt.label)
                                            .font(.caption.weight(.medium))
                                            .foregroundStyle(Theme.secondaryText(for: colorScheme))
                                    }
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 6)
                                    .background(Theme.palette.surface(for: .subtle, scheme: colorScheme), in: Capsule())
                                }
                                .buttonStyle(PressableButtonStyle())
                            }
                        }
                    }
                } else {
                    HStack {
                        if isResultMatchingText {
                            Label("Ready to play below", systemImage: "checkmark.circle.fill")
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(Theme.success(for: colorScheme))
                        }
                        Spacer()
                        Text("\(text.count.formatted()) / \(maxCharacters.formatted())")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(text.count > maxCharacters ? .red : Theme.secondaryText(for: colorScheme))
                            .accessibilityLabel("\(text.count) of \(maxCharacters) characters")
                    }
                }
            }
        }
    }
}

struct SpeakURLCard: View {
    @Environment(\.colorScheme) private var colorScheme

    @Binding var urlText: String
    var isKeyboardFocused: FocusState<Bool>.Binding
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
                    Button(action: onClose) {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(Theme.secondaryText(for: colorScheme))
                            .frame(width: 28, height: 28)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Hide URL extractor")
                }
                HStack(spacing: 10) {
                    TextField("https://example.com/article", text: $urlText)
                        .focused(isKeyboardFocused)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                        .submitLabel(.go)
                        .onSubmit {
                            if !isExtracting && !urlText.trimmingCharacters(in: .whitespaces).isEmpty {
                                isKeyboardFocused.wrappedValue = false
                                onExtract()
                            }
                        }
                        .padding(11)
                        .background(Theme.palette.surface(for: .subtle, scheme: colorScheme), in: shape)
                        .accessibilityLabel("Article URL")
                    Button(action: onExtract) {
                        if isExtracting {
                            ProgressView()
                                .tint(Theme.palette.primaryButtonForeground(for: colorScheme))
                                .frame(width: 72, height: 42)
                        } else {
                            Text("Extract")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(Theme.palette.primaryButtonForeground(for: colorScheme))
                                .frame(width: 72, height: 42)
                        }
                    }
                    .background(Theme.gradient(for: colorScheme), in: shape)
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
                    .foregroundStyle(Theme.palette.primaryButtonForeground(for: colorScheme))
            }
            .buttonStyle(.borderedProminent)
            .tint(accent)
            .disabled(isExtracting)
        }
        .padding(12)
        .background(accent.opacity(colorScheme == .dark ? 0.16 : 0.09), in: shape)
        .overlay(shape.strokeBorder(accent.opacity(0.22), lineWidth: 0.7))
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
            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Theme.secondaryText(for: colorScheme))
                    .frame(width: 28, height: 28)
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
                    .frame(width: 28, height: 28)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss notice")
        }
        .padding(12)
        .background(accent.opacity(colorScheme == .dark ? 0.14 : 0.09), in: shape)
        .overlay(shape.strokeBorder(accent.opacity(0.20), lineWidth: 0.6))
    }
}
