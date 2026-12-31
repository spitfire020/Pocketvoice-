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

    private static let publishedDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale.autoupdatingCurrent
        formatter.dateFormat = "MMM d, yyyy"
        return formatter
    }()

    var body: some View {
        NavigationStack {
            ZStack {
                AppBackground()
                VStack(spacing: 0) {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 14) {
                            HStack(spacing: 8) {
                                TextField("https://example.com/podcast/feed.xml", text: $urlText)
                                    .focused($isURLFieldFocused)
                                    .textInputAutocapitalization(.never)
                                    .autocorrectionDisabled()
                                    .keyboardType(.URL)
                                    .submitLabel(.go)
                                    .onSubmit { loadFeed() }
                                    .onChange(of: urlText) { _, _ in
                                        // Edited URL: stale feed must not
                                        // stay importable underneath.
                                        if !isLoadingFeed { feed = nil }
                                    }
                                    .accessibilityLabel("Feed or Apple Podcasts URL")
                                    .font(.subheadline)
                                    .padding(.horizontal, 14)
                                    .frame(minHeight: 44)
                                    .background(Theme.elevatedColor, in: Capsule())
                                    .overlay(Capsule().strokeBorder(Theme.hairline, lineWidth: 0.75))

                                Button {
                                    if isLoadingFeed {
                                        loadTask?.cancel()
                                        isLoadingFeed = false
                                    } else {
                                        loadFeed()
                                    }
                                } label: {
                                    if isLoadingFeed {
                                        Text("Cancel")
                                            .font(.subheadline.weight(.bold))
                                            .foregroundStyle(Theme.backgroundColor)
                                            .padding(.horizontal, 18)
                                            .frame(minHeight: 44)
                                    } else {
                                        Text("Load")
                                            .font(.subheadline.weight(.bold))
                                            .foregroundStyle(Theme.backgroundColor)
                                            .padding(.horizontal, 18)
                                            .frame(minHeight: 44)
                                    }
                                }
                                .background(Theme.textPrimary, in: Capsule())
                                .disabled(importingEpisodeID != nil
                                    || (!isLoadingFeed
                                        && urlText.trimmingCharacters(in: .whitespaces).isEmpty))
                                .opacity(urlText.trimmingCharacters(in: .whitespaces).isEmpty ? 0.45 : 1)
                            }

                            if let errorMessage {
                                ErrorBanner(message: errorMessage)
                            }

                            if let feed {
                                HStack(spacing: 12) {
                                    ZStack {
                                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                                            .fill(Theme.coverColor(seed: feed.title))
                                            .frame(width: 44, height: 44)
                                        Image(systemName: "antenna.radiowaves.left.and.right")
                                            .font(.subheadline.weight(.bold))
                                            .foregroundStyle(Theme.onCover)
                                    }
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(feed.title)
                                            .font(.system(.subheadline, design: .serif).weight(.semibold))
                                            .foregroundStyle(Theme.textPrimary)
                                            .lineLimit(2)
                                        Text([
                                            feed.author?.isEmpty == false ? feed.author : nil,
                                            "\(feed.episodes.count) episodes"
                                        ].compactMap { $0 }.joined(separator: " · "))
                                            .font(.caption)
                                            .foregroundStyle(Theme.textSecondary)
                                            .lineLimit(1)
                                    }
                                    Spacer(minLength: 0)
                                }
                                .padding(12)
                                .background(Theme.surfaceColor, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                                .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Theme.hairline, lineWidth: 0.75))

                                ForEach(feed.warnings, id: \.self) { warning in
                                    Label(warning, systemImage: "info.circle")
                                        .font(.caption)
                                        .foregroundStyle(Theme.textSecondary)
                                }

                                VStack(spacing: 0) {
                                    ForEach(Array(feed.episodes.enumerated()), id: \.element.id) { index, episode in
                                        let isUnavailable = !episode.hasUsableTranscript && !episode.hasShowNotes
                                        Button {
                                            importEpisode(episode, from: feed)
                                        } label: {
                                            episodeRow(episode, isUnavailable: isUnavailable)
                                        }
                                        .buttonStyle(.plain)
                                        .disabled(importingEpisodeID != nil || isUnavailable)
                                        .accessibilityLabel(accessibilityLabel(for: episode, isUnavailable: isUnavailable))

                                        if index < feed.episodes.count - 1 {
                                            Divider().overlay(Theme.hairline)
                                        }
                                    }
                                }
                            } else if !isLoadingFeed && errorMessage == nil {
                                VStack(alignment: .leading, spacing: 6) {
                                    Text("Paste a podcast RSS feed URL or an Apple Podcasts link.")
                                        .font(.subheadline.weight(.medium))
                                        .foregroundStyle(Theme.textPrimary)
                                    Text("Episodes with a published transcript import the full text; others import show notes with a clear label.")
                                        .font(.caption)
                                        .foregroundStyle(Theme.textSecondary)
                                }
                                .padding(.top, 8)
                            }
                        }
                        .padding(.horizontal, Theme.screenMargin)
                        .padding(.vertical, 14)
                    }
                    .scrollDismissesKeyboard(.interactively)

                    VStack(alignment: .leading, spacing: 2) {
                        Text("One-shot import (no feed subscriptions yet).")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(Theme.textPrimary)
                        Text("YouTube & Spotify links aren't supported — import .srt/.vtt instead.")
                            .font(.caption2)
                            .foregroundStyle(Theme.textSecondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
                    .background(Theme.elevatedColor, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Theme.hairline, lineWidth: 0.75))
                    .padding(.horizontal, Theme.screenMargin)
                    .padding(.vertical, 10)
                }
            }
            .navigationTitle("Podcast or RSS feed")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        isURLFieldFocused = false
                        dismiss()
                    }
                    .foregroundStyle(Theme.accentText)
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
        .paperSheet()
    }

    @ViewBuilder
    private func episodeRow(_ episode: FeedEpisode, isUnavailable: Bool) -> some View {
        let success = Theme.success(for: colorScheme)
        HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                Text(episode.title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Theme.textPrimary)
                    .multilineTextAlignment(.leading)
                    .lineLimit(2)
                HStack(spacing: 6) {
                    let metaParts = [
                        episode.publishedAt.map { Self.publishedDateFormatter.string(from: $0) },
                        episode.duration?.isEmpty == false ? episode.duration : nil
                    ].compactMap { $0 }
                    if !metaParts.isEmpty {
                        Text(metaParts.joined(separator: " · "))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(Theme.textSecondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 4)
                    if episode.hasUsableTranscript {
                        badge(episode.availabilityBadge, tint: success)
                    } else if episode.hasShowNotes {
                        badge(episode.availabilityBadge, tint: Theme.accentText)
                    } else {
                        badge(episode.availabilityBadge, tint: Theme.textSecondary)
                    }
                    if episode.chaptersURL != nil {
                        badge("Chapters", tint: Theme.textSecondary)
                    }
                }
            }
            if importingEpisodeID == episode.id {
                ProgressView().controlSize(.small)
            }
        }
        .padding(.vertical, 11)
        .opacity(isUnavailable ? 0.55 : 1)
        .contentShape(Rectangle())
    }

    private func badge(_ title: String, tint: Color) -> some View {
        Text(title)
            .font(.system(size: 10, weight: .bold))
            .foregroundStyle(tint)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(tint.opacity(colorScheme == .dark ? 0.18 : 0.12), in: Capsule())
    }

    private func accessibilityLabel(for episode: FeedEpisode, isUnavailable: Bool) -> String {
        var parts = [episode.title, episode.availabilityBadge]
        if let date = episode.publishedAt {
            parts.append(Self.publishedDateFormatter.string(from: date))
        }
        if isUnavailable {
            parts.append("unavailable")
        }
        return parts.joined(separator: ", ")
    }

    private func loadFeed() {
        let raw = urlText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty, importingEpisodeID == nil else { return }
        loadTask?.cancel()
        isURLFieldFocused = false
        // Honest dead ends instead of a confusing fetch failure.
        switch FeedImporter.classify(raw) {
        case .youtube:
            errorMessage = "That's a YouTube link. YouTube doesn't offer transcripts to other apps, "
                + "so paste the video's transcript text, or import an .srt/.vtt subtitle file via + → Import File."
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
