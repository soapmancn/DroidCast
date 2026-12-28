import SwiftUI
import AVFoundation
import AVKit

private enum LibraryFilter: String, CaseIterable {
    case all = "全部"
    case screen = "录屏"
    case audio = "录音"
}

private func configureSpeakerPlaybackSession() {
    let session = AVAudioSession.sharedInstance()
    let externalOutputs: Set<AVAudioSession.Port> = [
        .bluetoothA2DP,
        .bluetoothHFP,
        .bluetoothLE,
        .headphones,
        .usbAudio,
        .airPlay
    ]
    let hasExternalOutput = session.currentRoute.outputs.contains { externalOutputs.contains($0.portType) }

    do {
        if session.category == .playAndRecord {
            try session.setCategory(
                .playAndRecord,
                mode: .default,
                options: [.defaultToSpeaker, .allowBluetooth, .allowBluetoothA2DP, .mixWithOthers]
            )
            try session.setActive(true)
            try session.overrideOutputAudioPort(hasExternalOutput ? .none : .speaker)
        } else {
            try session.setCategory(.playback, mode: .moviePlayback, options: [])
            try session.setActive(true)
            try session.overrideOutputAudioPort(.none)
        }
    } catch {
        try? session.overrideOutputAudioPort(hasExternalOutput ? .none : .speaker)
    }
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
                configureSpeakerPlaybackSession()
                player.play()
                isPlaying = true
                startTimer()
            }
            return
        }

        stop()
        do {
            configureSpeakerPlaybackSession()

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
    var onDismiss: (() -> Void)? = nil

    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var store = RecordingsStore.shared
    @StateObject private var audioPlayer = AudioPlaybackController()

    @State private var filter: LibraryFilter = .all
    @State private var playingVideoItem: RecordingItem?
    @State private var toastMessage: String?
    @State private var isSelecting = false
    @State private var selectedIDs: Set<String> = []
    @State private var itemPendingDelete: RecordingItem?
    @State private var showBatchDeleteConfirm = false
    @State private var itemPendingRename: RecordingItem?
    @State private var renameText = ""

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

    private var filteredTotalBytes: Int64 {
        filteredItems.reduce(0) { $0 + $1.fileSize }
    }

    private var groupedSections: [(title: String, items: [RecordingItem])] {
        let cal = Calendar.current
        let df = DateFormatter()
        df.dateFormat = "yyyy年MM月dd日"

        var buckets: [(key: Date, title: String, items: [RecordingItem])] = []
        for item in filteredItems {
            let day = cal.startOfDay(for: item.createdAt)
            let title: String
            if cal.isDateInToday(item.createdAt) {
                title = "今天"
            } else if cal.isDateInYesterday(item.createdAt) {
                title = "昨天"
            } else {
                title = df.string(from: item.createdAt)
            }
            if let idx = buckets.firstIndex(where: { $0.key == day }) {
                buckets[idx].items.append(item)
            } else {
                buckets.append((day, title, [item]))
            }
        }
        return buckets.map { ($0.title, $0.items) }
    }

    var body: some View {
        NavigationStack {
            ZStack {
                LiquidGlassBackground()

                VStack(spacing: 12) {
                    filterBar

                    if !filteredItems.isEmpty {
                        HStack {
                            Text("共 \(filteredItems.count) 条 · 总计 \(ByteCountFormatter.string(fromByteCount: filteredTotalBytes, countStyle: .file))")
                                .font(.caption)
                                .foregroundStyle(LiquidGlassPalette.tertiaryText)
                            Spacer()
                        }
                        .padding(.horizontal, 20)
                    }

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
                        List {
                            ForEach(groupedSections, id: \.title) { section in
                                Section {
                                    ForEach(section.items) { item in
                                        recordingRow(item)
                                            .listRowBackground(Color.clear)
                                            .listRowSeparator(.hidden)
                                            .listRowInsets(EdgeInsets(top: 6, leading: 18, bottom: 6, trailing: 18))
                                            .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                                                Button(role: .destructive) {
                                                    deleteItem(item)
                                                } label: {
                                                    Label("删除", systemImage: "trash")
                                                }
                                            }
                                    }
                                } header: {
                                    Text(section.title)
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(LiquidGlassPalette.secondaryText)
                                        .textCase(nil)
                                        .padding(.leading, 4)
                                }
                            }
                        }
                        .listStyle(.plain)
                        .scrollContentBackground(.hidden)
                        .padding(.bottom, (isSelecting || audioPlayer.currentItem != nil) ? 88 : 0)
                    }
                }
                .padding(.top, 8)

                if isSelecting {
                    VStack {
                        Spacer()
                        batchActionBar
                            .padding(.horizontal, 16)
                            .padding(.bottom, 12)
                    }
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                } else if let activeAudio = audioPlayer.currentItem {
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
                ToolbarItem(placement: .topBarLeading) {
                    if !filteredItems.isEmpty {
                        Button(isSelecting ? "取消" : "选择") {
                            withAnimation(.easeInOut(duration: 0.18)) {
                                isSelecting.toggle()
                                if !isSelecting {
                                    selectedIDs.removeAll()
                                }
                            }
                        }
                        .foregroundStyle(isSelecting ? .white : LiquidGlassPalette.accentCyan)
                    }
                }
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
                onDismiss?()
            }
            .sheet(item: $playingVideoItem) { item in
                VideoPlayerSheet(item: item) {
                    deleteItem(item)
                }
            }
            .confirmationDialog(
                "确认删除这条录制记录？",
                isPresented: Binding(
                    get: { itemPendingDelete != nil },
                    set: { if !$0 { itemPendingDelete = nil } }
                ),
                titleVisibility: .visible
            ) {
                Button("删除", role: .destructive) {
                    if let target = itemPendingDelete {
                        deleteItem(target)
                    }
                    itemPendingDelete = nil
                }
                Button("取消", role: .cancel) {
                    itemPendingDelete = nil
                }
            }
            .confirmationDialog(
                "确认删除选中的 \(selectedIDs.count) 条录制记录？",
                isPresented: $showBatchDeleteConfirm,
                titleVisibility: .visible
            ) {
                Button("删除 \(selectedIDs.count) 条", role: .destructive) {
                    deleteSelected()
                }
                Button("取消", role: .cancel) {}
            }
            .alert(
                "重命名录制",
                isPresented: Binding(
                    get: { itemPendingRename != nil },
                    set: { if !$0 { itemPendingRename = nil } }
                )
            ) {
                TextField("新名称", text: $renameText)
                Button("保存") {
                    if let target = itemPendingRename {
                        let ok = store.rename(target, to: renameText)
                        showToast(ok ? "已重命名" : "重命名失败，名称可能已存在")
                    }
                    itemPendingRename = nil
                }
                Button("取消", role: .cancel) {
                    itemPendingRename = nil
                }
            } message: {
                Text("保留原文件扩展名（.mp4 / .m4a）")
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
                        selectedIDs.removeAll()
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
        let isSelected = selectedIDs.contains(item.id)

        return HStack(spacing: 10) {
            if isSelecting {
                Button {
                    toggleSelection(item.id)
                } label: {
                    Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 21))
                        .foregroundStyle(isSelected ? LiquidGlassPalette.accentCyan : .white.opacity(0.45))
                }
                .buttonStyle(.borderless)
            }

            Button {
                if isSelecting {
                    toggleSelection(item.id)
                } else if item.mode == .screen {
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
                .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)

            if !isSelecting {
                ShareLink(item: item.url) {
                    Image(systemName: "square.and.arrow.up")
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 32, height: 32)
                        .liquidGlassCircle()
                }
                .buttonStyle(.borderless)

                Button {
                    itemPendingDelete = item
                } label: {
                    Image(systemName: "trash")
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(LiquidGlassPalette.danger)
                        .frame(width: 32, height: 32)
                        .liquidGlassCircle()
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("删除录制")
            }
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
            Button {
                renameText = item.url.deletingPathExtension().lastPathComponent
                itemPendingRename = item
            } label: {
                Label("重命名", systemImage: "pencil")
            }
            ShareLink(item: item.url) {
                Label("分享 / 导出", systemImage: "square.and.arrow.up")
            }
            Button(role: .destructive) {
                deleteItem(item)
            } label: {
                Label("删除", systemImage: "trash")
            }
        }
    }

    private var batchActionBar: some View {
        let allIDs = Set(filteredItems.map(\.id))
        let allSelected = !allIDs.isEmpty && allIDs.isSubset(of: selectedIDs)

        return HStack(spacing: 12) {
            Button {
                if allSelected {
                    selectedIDs.subtract(allIDs)
                } else {
                    selectedIDs.formUnion(allIDs)
                }
            } label: {
                Text(allSelected ? "取消全选" : "全选")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .liquidGlassCapsule()
            }
            .buttonStyle(LiquidGlassPressStyle())

            Spacer()

            Button(role: .destructive) {
                if !selectedIDs.isEmpty {
                    showBatchDeleteConfirm = true
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "trash")
                    Text(selectedIDs.isEmpty ? "删除所选" : "删除所选 (\(selectedIDs.count))")
                }
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(selectedIDs.isEmpty ? .white.opacity(0.4) : .white)
                .padding(.horizontal, 16)
                .padding(.vertical, 9)
                .background(
                    selectedIDs.isEmpty ? Color.white.opacity(0.08) : LiquidGlassPalette.danger.opacity(0.85),
                    in: Capsule()
                )
            }
            .disabled(selectedIDs.isEmpty)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .liquidGlassCard(cornerRadius: 22)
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

    private func toggleSelection(_ id: String) {
        if selectedIDs.contains(id) {
            selectedIDs.remove(id)
        } else {
            selectedIDs.insert(id)
        }
    }

    private func deleteItem(_ item: RecordingItem) {
        if audioPlayer.currentItem?.id == item.id {
            audioPlayer.stop()
        }
        selectedIDs.remove(item.id)
        withAnimation {
            store.delete(item)
        }
        showToast("已删除")
    }

    private func deleteSelected() {
        if let playingID = audioPlayer.currentItem?.id, selectedIDs.contains(playingID) {
            audioPlayer.stop()
        }
        let count = selectedIDs.count
        withAnimation {
            store.delete(selectedIDs)
            selectedIDs.removeAll()
            isSelecting = false
        }
        showToast("已删除 \(count) 条记录")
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
    let onDelete: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var player: AVPlayer?
    @State private var showDeleteConfirm = false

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
                ToolbarItemGroup(placement: .topBarLeading) {
                    ShareLink(item: item.url) {
                        Image(systemName: "square.and.arrow.up")
                    }
                    Button(role: .destructive) {
                        showDeleteConfirm = true
                    } label: {
                        Image(systemName: "trash")
                            .foregroundStyle(LiquidGlassPalette.danger)
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") {
                        dismiss()
                    }
                }
            }
            .confirmationDialog("确认删除这个录屏？", isPresented: $showDeleteConfirm, titleVisibility: .visible) {
                Button("删除", role: .destructive) {
                    player?.pause()
                    player = nil
                    onDelete()
                    dismiss()
                }
                Button("取消", role: .cancel) {}
            }
            .onAppear {
                configureSpeakerPlaybackSession()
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
