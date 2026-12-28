import SwiftUI
import UIKit

/// Shared Continue shelf used by Home and Library. Covers are 108×144;
/// titles, authors, remaining time and download status sit under the art.
struct ContinueShelfView: View {
    @Environment(AppState.self) private var appState
    var clips: [LibraryClip]
    var onOpen: (LibraryClip) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("CONTINUE")
                .font(.caption2.weight(.bold))
                .tracking(1.1)
                .foregroundStyle(Theme.textSecondary)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(alignment: .top, spacing: 12) {
                    ForEach(clips.prefix(12)) { clip in
                        Button { onOpen(clip) } label: {
                            ContinueCoverTile(clip: clip)
                        }
                        .buttonStyle(PressableButtonStyle())
                        .accessibilityLabel(accessibilityLabel(for: clip))
                    }
                }
            }
        }
    }

    private func accessibilityLabel(for clip: LibraryClip) -> String {
        var parts = ["Continue \(clip.displayTitle)"]
        if let author = clip.author, !author.isEmpty { parts.append(author) }
        parts.append(CoverArt.remainingTimeLabel(for: clip))
        if let status = downloadStatus(for: clip) { parts.append(status) }
        return parts.joined(separator: ", ")
    }

    private func downloadStatus(for clip: LibraryClip) -> String? {
        guard let progress = appState.libraryStore.downloadProgress,
              progress.clipID == clip.id else { return nil }
        if progress.isResuming { return "Resuming \(progress.percent)%" }
        return "\(progress.percent)%"
    }
}

struct ContinueCoverTile: View {
    @Environment(AppState.self) private var appState
    var clip: LibraryClip
    var width: CGFloat = 108
    var height: CGFloat = 144

    private var downloadProgress: LibraryDownloadProgress? {
        appState.libraryStore.downloadProgress
    }

    private var progressFraction: Double? {
        if let duration = clip.durationSeconds, duration > 0 {
            return min(1, max(0, clip.lastPosition / duration))
        }
        if clip.isBook, let chapters = clip.chapters, !chapters.isEmpty {
            let done = chapters.filter(\.isCompleted).count
            return Double(done) / Double(chapters.count)
        }
        return nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ZStack(alignment: .bottom) {
                BookCoverArtwork(
                    title: clip.displayTitle,
                    badge: BookCoverArtwork.sourceBadge(
                        sourceURL: clip.sourceURL,
                        isDownloaded: clip.isDownloaded
                    ),
                    width: width,
                    height: height,
                    cornerRadius: 12,
                    progress: progressFraction,
                    image: CoverArt.image(for: clip)
                )
                if let downloadProgress, downloadProgress.clipID == clip.id {
                    Text(downloadProgress.isResuming
                         ? "Resume \(downloadProgress.percent)%"
                         : "\(downloadProgress.percent)%")
                        .font(.system(size: 9, weight: .bold).monospacedDigit())
                        .foregroundStyle(Theme.onCover)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 3)
                        .background(Color.black.opacity(0.42), in: Capsule())
                        .padding(.bottom, 8)
                }
            }
            Text(clip.displayTitle)
                .font(.caption.weight(.semibold))
                .foregroundStyle(Theme.textPrimary)
                .lineLimit(2)
                .frame(width: width, alignment: .leading)
            if let author = clip.author, !author.isEmpty {
                Text(author)
                    .font(.caption2)
                    .foregroundStyle(Theme.textSecondary)
                    .lineLimit(1)
                    .frame(width: width, alignment: .leading)
            }
            Text(subtitle)
                .font(.caption2)
                .foregroundStyle(Theme.textSecondary)
                .lineLimit(1)
                .frame(width: width, alignment: .leading)
        }
    }

    private var subtitle: String {
        if let downloadProgress, downloadProgress.clipID == clip.id {
            var parts = [downloadProgress.isResuming ? "Resuming" : "Downloading"]
            parts.append("\(downloadProgress.percent)%")
            if let eta = downloadProgress.progress.etaSeconds {
                parts.append(PocketFormatters.eta(eta))
            }
            return parts.joined(separator: " · ")
        }
        return CoverArt.remainingTimeLabel(for: clip)
    }
}
