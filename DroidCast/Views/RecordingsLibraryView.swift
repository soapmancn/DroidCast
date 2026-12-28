import SwiftUI
import AVFoundation
import AVKit

private enum LibraryFilter: String, CaseIterable {
    case all = "全部"
    case screen = "录屏"
    case audio = "录音"
}

@MainActor
private final class AudioPlaybackController: NSObject, ObservableObject, AVAudioPlayerDelegate {
    @Published private(set) var currentItem: RecordingItem?
    @Published private(set) var isPlaying = false
    @Published var currentTime: TimeInterval = 0
    @Published private(set) var duration: TimeInterval = 0

    private var player: AVAudioPlayer?
    private var timer: Timer?

    func togglePlay(_ item: RecordingItem) {
        if currentItem?.id == item.id, let player {
            if player.isPlaying {
                player.pause()
                isPlaying = false
                timer?.invalidate()
            } else {
                player.play()
                isPlaying = true
                startTimer()
            }
            return
        }

        stop()
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .default)
            try session.setActive(true)

            let p = try AVAudioPlayer(contentsOf: item.url)
            p.delegate = self
            p.prepareToPlay()
            p.play()
            player = p
            currentItem = item
            duration = p.duration > 0 ? p.duration : item.duration
            currentTime = 0
            isPlaying = true
            startTimer()
        } catch {
            stop()
        }
    }

    func seek(to time: TimeInterval) {
        guard let player else { return }
        player.currentTime = max(0, min(time, player.duration))
        currentTime = player.currentTime
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        player?.stop()
        player = nil
        currentItem = nil
        isPlaying = false
        currentTime = 0
        duration = 0
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.isPlaying = false
            self.currentTime = 0
            self.timer?.invalidate()
            self.timer = nil
        }
    }

    private func startTimer() {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, let player = self.player else { return }
                self.currentTime = player.currentTime
            }
        }
    }
}

struct RecordingsLibraryView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var store = RecordingsStore.shared
    @StateObject private var audioPlayer = AudioPlaybackController()

    @State private var filter: LibraryFilter = .all
    @State private var playingVideoItem: RecordingItem?
    @State private var toastMessage: String?

    private var filteredItems: [RecordingItem] {
        switch filter {
        case .all:
            return store.items
        case .screen:
            return store.items.filter { $0.mode == .screen }
        case .audio:
            return store.items.filter { $0.mode == .audio }
        }
    }

    var body: some View {
        NavigationStack {
            ZStack {
                LiquidGlassBackground()

                VStack(spacing: 14) {
                    filterBar

                    if filteredItems.isEmpty {
                        Spacer()
                        VStack(spacing: 12) {
                            Image(systemName: "waveform.and.magnifyingglass")
                                .font(.system(size: 36, weight: .light))
                                .foregroundStyle(LiquidGlassPalette.secondaryText)
                            Text("暂无录制记录")
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(LiquidGlassPalette.secondaryText)
                            Text("在投屏界面底部工具栏或小白点菜单中可随时录屏或录音")
                                .font(.caption)
                                .foregroundStyle(LiquidGlassPalette.tertiaryText)
                                .multilineTextAlignment(.center)
                                .padding(.horizontal, 36)
                        }
                        Spacer()
                    } else {
                        ScrollView(showsIndicators: false) {
                            LazyVStack(spacing: 12) {
                                ForEach(filteredItems) { item in
                                    recordingRow(item)
                                }
                            }
                            .padding(.horizontal, 18)
                            .padding(.bottom, audioPlayer.currentItem != nil ? 110 : 24)
                        }
                    }
                }
                .padding(.top, 8)

                if let activeAudio = audioPlayer.currentItem {
                    VStack {
                        Spacer()
                        audioMiniPlayer(activeAudio)
                            .padding(.horizontal, 16)
                            .padding(.bottom, 12)
                    }
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                }

                if let toastMessage {
                    VStack {
                        Text(toastMessage)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .liquidGlassCapsule(prominent: true)
                            .padding(.top, 12)
                        Spacer()
                    }
                    .transition(.opacity)
                }
            }
            .navigationTitle("录制记录")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") {
                        dismiss()
                    }
                    .foregroundStyle(LiquidGlassPalette.accentCyan)
                }
            }
            .onAppear {
                store.reload()
            }
            .onDisappear {
                audioPlayer.stop()
            }
            .sheet(item: $playingVideoItem) { item in
                VideoPlayerSheet(item: item)
            }
        }
        .preferredColorScheme(.dark)
    }

    private var filterBar: some View {
        HStack(spacing: 8) {
            ForEach(LibraryFilter.allCases, id: \.self) { option in
                let selected = filter == option
                Button {
                    withAnimation(.easeInOut(duration: 0.18)) {
                        filter = option
                    }
                } label: {
                    Text(option.rawValue)
                        .font(.subheadline.weight(selected ? .semibold : .medium))
                        .foregroundStyle(selected ? .black : .white)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 7)
                        .background(
                            selected
                                ? AnyShapeStyle(Color.white.opacity(0.92))
                                : AnyShapeStyle(Color.white.opacity(0.08)),
                            in: Capsule()
                        )
                        .overlay(
                            Capsule()
                                .strokeBorder(.white.opacity(selected ? 0.9 : 0.18), lineWidth: 0.7)
                        )
                }
                .buttonStyle(LiquidGlassPressStyle())
            }
            Spacer()
        }
        .padding(.horizontal, 18)
    }

    private func recordingRow(_ item: RecordingItem) -> some View {
        let isPlayingThisAudio = audioPlayer.currentItem?.id == item.id && audioPlayer.isPlaying

        return HStack(spacing: 12) {
            Button {
                if item.mode == .screen {
                    audioPlayer.stop()
                    playingVideoItem = item
                } else {
                    audioPlayer.togglePlay(item)
                }
            } label: {
                HStack(spacing: 12) {
                    RecordingThumbnailView(item: item, isPlayingAudio: isPlayingThisAudio)

                    VStack(alignment: .leading, spacing: 5) {
                        Text(item.id)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(LiquidGlassPalette.primaryText)
                            .lineLimit(1)

                        HStack(spacing: 8) {
                            Text(item.mode == .screen ? "录屏 MP4" : "录音 M4A")
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundStyle(item.mode == .screen ? LiquidGlassPalette.accentCyan : LiquidGlassPalette.emerald)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2)
                                .background(
                                    (item.mode == .screen ? LiquidGlassPalette.accentCyan : LiquidGlassPalette.emerald).opacity(0.16),
                                    in: Capsule()
                                )

                            Text(formatDuration(item.duration))
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(LiquidGlassPalette.secondaryText)

                            Text(ByteCountFormatter.string(fromByteCount: item.fileSize, countStyle: .file))
                                .font(.caption)
                                .foregroundStyle(LiquidGlassPalette.tertiaryText)
                        }
                    }

                    Spacer(minLength: 4)
                }
            }
            .buttonStyle(.plain)

            ShareLink(item: item.url) {
                Image(systemName: "square.and.arrow.up")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 34, height: 34)
                    .liquidGlassCircle()
            }
            .buttonStyle(LiquidGlassPressStyle())
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .liquidGlassCard(cornerRadius: 20)
        .contextMenu {
            if item.mode == .screen {
                Button {
                    Task {
                        let ok = await store.saveVideoToPhotos(url: item.url)
                        showToast(ok ? "已保存到相册" : "请在系统设置中允许相册权限")
                    }
                } label: {
                    Label("保存到相册", systemImage: "photo.on.rectangle.angled")
                }
            }
            ShareLink(item: item.url) {
                Label("分享 / 导出", systemImage: "square.and.arrow.up")
            }
            Button(role: .destructive) {
                if audioPlayer.currentItem?.id == item.id {
                    audioPlayer.stop()
                }
                withAnimation {
                    store.delete(item)
                }
            } label: {
                Label("删除", systemImage: "trash")
            }
        }
    }

    private func audioMiniPlayer(_ item: RecordingItem) -> some View {
        VStack(spacing: 8) {
            HStack(spacing: 12) {
                Button {
                    audioPlayer.togglePlay(item)
                } label: {
                    Image(systemName: audioPlayer.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(.black)
                        .frame(width: 36, height: 36)
                        .background(LiquidGlassPalette.emerald, in: Circle())
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text(item.id)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    Text("\(formatDuration(audioPlayer.currentTime)) / \(formatDuration(audioPlayer.duration))")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(LiquidGlassPalette.secondaryText)
                }

                Spacer()

                Button {
                    audioPlayer.stop()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.8))
                        .frame(width: 28, height: 28)
                        .liquidGlassCircle()
                }
            }

            Slider(
                value: Binding(
                    get: { audioPlayer.currentTime },
                    set: { audioPlayer.seek(to: $0) }
                ),
                in: 0...max(0.1, audioPlayer.duration)
            )
            .tint(LiquidGlassPalette.emerald)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .liquidGlassCard(cornerRadius: 22)
    }

    private func showToast(_ msg: String) {
        withAnimation { toastMessage = msg }
        Task {
            try? await Task.sleep(nanoseconds: 2_200_000_000)
            await MainActor.run {
                withAnimation { toastMessage = nil }
            }
        }
    }

    private func formatDuration(_ sec: TimeInterval) -> String {
        let total = max(0, Int(sec.rounded()))
        return String(format: "%02d:%02d", total / 60, total % 60)
    }
}

private struct RecordingThumbnailView: View {
    let item: RecordingItem
    let isPlayingAudio: Bool

    @State private var thumb: UIImage?

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(.white.opacity(0.08))
                .frame(width: 50, height: 50)

            if let thumb {
                Image(uiImage: thumb)
                    .resizable()
                    .scaledToFill()
                    .frame(width: 50, height: 50)
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay(
                        Image(systemName: "play.circle.fill")
                            .font(.system(size: 18))
                            .foregroundStyle(.white.opacity(0.9))
                            .shadow(radius: 3)
                    )
            } else {
                Image(systemName: item.mode == .screen ? "video.fill" : (isPlayingAudio ? "waveform.circle.fill" : "waveform"))
                    .font(.system(size: 20, weight: .medium))
                    .foregroundStyle(item.mode == .screen ? LiquidGlassPalette.accentCyan : LiquidGlassPalette.emerald)
            }
        }
        .task(id: item.id) {
            guard item.mode == .screen, thumb == nil else { return }
            let url = item.url
            let generated = await Task.detached(priority: .utility) { () -> UIImage? in
                let asset = AVURLAsset(url: url)
                let gen = AVAssetImageGenerator(asset: asset)
                gen.appliesPreferredTrackTransform = true
                gen.maximumSize = CGSize(width: 160, height: 160)
                if let cg = try? gen.copyCGImage(at: .zero, actualTime: nil) {
                    return UIImage(cgImage: cg)
                }
                return nil
            }.value
            self.thumb = generated
        }
    }
}

private struct VideoPlayerSheet: View {
    let item: RecordingItem
    @Environment(\.dismiss) private var dismiss
    @State private var player: AVPlayer?

    var body: some View {
        NavigationStack {
            ZStack {
                Color.black.ignoresSafeArea()
                if let player {
                    VideoPlayer(player: player)
                        .ignoresSafeArea(edges: .bottom)
                }
            }
            .navigationTitle(item.id)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    ShareLink(item: item.url) {
                        Image(systemName: "square.and.arrow.up")
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") {
                        dismiss()
                    }
                }
            }
            .onAppear {
                let p = AVPlayer(url: item.url)
                player = p
                p.play()
            }
            .onDisappear {
                player?.pause()
                player = nil
            }
        }
        .preferredColorScheme(.dark)
    }
}
