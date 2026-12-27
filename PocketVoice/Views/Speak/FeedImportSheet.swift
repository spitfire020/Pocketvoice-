import SwiftUI

/// Paste an RSS/Atom feed URL (or an Apple Podcasts link, which is
/// resolved to its RSS feed), pick an episode, and import its transcript
/// — or, with a clear warning, its show notes.
struct FeedImportSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme

    var onImport: (ImportedText) -> Void

    @State private var urlText: String
    @State private var feed: PodcastFeed?
    @State private var isLoadingFeed = false
    @State private var importingEpisodeID: String?
    @State private var errorMessage: String?
    @State private var loadTask: Task<Void, Never>?
    @FocusState private var isURLFieldFocused: Bool

    private let importer = FeedImporter()

    init(initialURL: String? = nil, onImport: @escaping (ImportedText) -> Void) {
        self.onImport = onImport
        _urlText = State(initialValue: initialURL ?? "")
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    TextField("https://example.com/podcast/feed.xml", text: $urlText)
                        .focused($isURLFieldFocused)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                        .submitLabel(.go)
                        .onSubmit { loadFeed() }
                        .accessibilityLabel("Feed or Apple Podcasts URL")
                        .listRowBackground(Theme.surfaceColor)
                    Button {
                        loadFeed()
                    } label: {
                        if isLoadingFeed {
                            HStack(spacing: 8) {
                                ProgressView()
                                Text("Loading feed…")
                            }
                        } else {
                            Label("Load episodes", systemImage: "antenna.radiowaves.left.and.right")
                        }
                    }
                    .disabled(isLoadingFeed || importingEpisodeID != nil
                        || urlText.trimmingCharacters(in: .whitespaces).isEmpty)
                    .foregroundStyle(Theme.accentText)
                    .listRowBackground(Theme.surfaceColor)
                } header: {
                    Text("Podcast / RSS feed")
                } footer: {
                    Text("Paste a podcast RSS feed URL or an Apple Podcasts link. "
                        + "Episodes with a published transcript import the full text; "
                        + "others import their show notes, and Pocket Reader will say so.")
                }

                if let errorMessage {
                    Section {
                        Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                            .font(.subheadline)
                            .foregroundStyle(Theme.danger)
                            .listRowBackground(Theme.surfaceColor)
                    }
                }

                if let feed {
                    Section {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(feed.title)
                                .font(Theme.headlineFont)
                                .foregroundStyle(Theme.textPrimary)
                            if let author = feed.author, !author.isEmpty {
                                Text(author)
                                    .font(.subheadline)
                                    .foregroundStyle(Theme.secondaryText(for: colorScheme))
                            }
                            Text("\(feed.episodes.count) episodes")
                                .font(.caption)
                                .foregroundStyle(Theme.secondaryText(for: colorScheme))
                        }
                        .padding(.vertical, 2)
                        .listRowBackground(Theme.surfaceColor)
                        ForEach(feed.warnings, id: \.self) { warning in
                            Label(warning, systemImage: "info.circle")
                                .font(.caption)
                                .foregroundStyle(Theme.secondaryText(for: colorScheme))
                                .listRowBackground(Theme.surfaceColor)
                        }
                    }

                    Section("Episodes") {
                        ForEach(feed.episodes) { episode in
                            let isUnavailable = !episode.hasUsableTranscript && !episode.hasShowNotes
                            Button {
                                importEpisode(episode, from: feed)
                            } label: {
                                episodeRow(episode, isUnavailable: isUnavailable)
                            }
                            .buttonStyle(.plain)
                            .disabled(importingEpisodeID != nil || isUnavailable)
                            .accessibilityLabel(accessibilityLabel(for: episode, isUnavailable: isUnavailable))
                            .listRowBackground(Theme.surfaceColor)
                        }
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .scrollDismissesKeyboard(.interactively)
            .background(Theme.backgroundColor)
            .navigationTitle("Feed / Podcast")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        isURLFieldFocused = false
                        dismiss()
                    }
                }
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("Done") { isURLFieldFocused = false }
                }
            }
            .onAppear {
                if feed == nil, !urlText.trimmingCharacters(in: .whitespaces).isEmpty {
                    loadFeed()
                } else {
                    isURLFieldFocused = true
                }
            }
            .onDisappear {
                loadTask?.cancel()
            }
        }
    }

    @ViewBuilder
    private func episodeRow(_ episode: FeedEpisode, isUnavailable: Bool) -> some View {
        HStack(alignment: .top, spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                Text(episode.title)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(Theme.textPrimary)
                    .multilineTextAlignment(.leading)
                HStack(spacing: 6) {
                    if let date = episode.publishedAt {
                        Text(date.formatted(date: .abbreviated, time: .omitted))
                    }
                    if let duration = episode.duration, !duration.isEmpty {
                        Text(duration)
                    }
                }
                .font(.caption)
                .foregroundStyle(Theme.secondaryText(for: colorScheme))
                HStack(spacing: 6) {
                    badge(
                        episode.availabilityBadge,
                        systemImage: episode.hasUsableTranscript ? "text.quote" : "doc.text",
                        emphasized: episode.hasUsableTranscript
                    )
                    if episode.chaptersURL != nil {
                        badge("Chapters", systemImage: "list.bullet", emphasized: false)
                    }
                }
            }
            Spacer()
            if importingEpisodeID == episode.id {
                ProgressView()
            } else if !isUnavailable {
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Theme.secondaryText(for: colorScheme))
            }
        }
        .padding(.vertical, 3)
        .opacity(isUnavailable ? 0.5 : 1)
        .contentShape(Rectangle())
    }

    private func badge(_ title: String, systemImage: String, emphasized: Bool) -> some View {
        let accent = Theme.adaptiveAccent(for: colorScheme)
        return Label(title, systemImage: systemImage)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(emphasized ? Theme.accentText : Theme.secondaryText(for: colorScheme))
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(
                (emphasized ? accent.opacity(0.13) : Theme.palette.surface(for: .subtle, scheme: colorScheme)),
                in: Capsule()
            )
    }

    private func accessibilityLabel(for episode: FeedEpisode, isUnavailable: Bool) -> String {
        var parts = [episode.title, episode.availabilityBadge]
        if let date = episode.publishedAt {
            parts.append(date.formatted(date: .abbreviated, time: .omitted))
        }
        if isUnavailable {
            parts.append("unavailable")
        }
        return parts.joined(separator: ", ")
    }

    private func loadFeed() {
        let raw = urlText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty, !isLoadingFeed, importingEpisodeID == nil else { return }
        isURLFieldFocused = false
        // Honest dead ends instead of a confusing fetch failure.
        switch FeedImporter.classify(raw) {
        case .youtube:
            errorMessage = "That's a YouTube link. YouTube doesn't offer transcripts to other apps, "
                + "so paste the video's transcript text, or import an .srt/.vtt subtitle file from Speak → Import."
            return
        case .spotify:
            errorMessage = "That's a Spotify link. Spotify doesn't publish podcast RSS feeds or transcripts "
                + "for other apps — paste the podcast's RSS feed URL or its Apple Podcasts link instead."
            return
        case .invalid:
            errorMessage = FeedImportError.invalidURL.errorDescription
            return
        case .feed, .applePodcasts, .article:
            break
        }
        errorMessage = nil
        isLoadingFeed = true
        loadTask?.cancel()
        loadTask = Task { @MainActor in
            defer { isLoadingFeed = false }
            do {
                let loaded = try await importer.loadFeed(from: raw)
                try Task.checkCancellation()
                feed = loaded
            } catch is CancellationError {
                return
            } catch {
                feed = nil
                errorMessage = (error as? LocalizedError)?.errorDescription
                    ?? error.localizedDescription
            }
        }
    }

    private func importEpisode(_ episode: FeedEpisode, from feed: PodcastFeed) {
        guard importingEpisodeID == nil else { return }
        isURLFieldFocused = false
        errorMessage = nil
        importingEpisodeID = episode.id
        loadTask?.cancel()
        loadTask = Task { @MainActor in
            defer { importingEpisodeID = nil }
            do {
                let imported = try await importer.importEpisode(episode, from: feed)
                try Task.checkCancellation()
                onImport(imported)
                dismiss()
            } catch is CancellationError {
                return
            } catch {
                errorMessage = (error as? LocalizedError)?.errorDescription
                    ?? error.localizedDescription
            }
        }
    }
}
