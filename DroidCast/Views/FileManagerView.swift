import SwiftUI
import UniformTypeIdentifiers
import DroidCastCore

struct FileManagerView: View {
    let syncClient: ADBSyncClient
    @Environment(\.dismiss) private var dismiss

    @State private var currentPath = "/sdcard"
    @State private var entries: [ADBFileEntry] = []
    @State private var isLoading = false
    @State private var errorMessage: String?
    @State private var statusMessage: String?
    @State private var showImporter = false
    @State private var downloadedFileURL: URL?

    var body: some View {
        ZStack {
            LiquidGlassBackground()

            VStack(spacing: 0) {
                headerBar

                ScrollView(showsIndicators: false) {
                    VStack(spacing: 0) {
                        if currentPath != "/" && currentPath != "/sdcard" {
                            Button {
                                let parent = (currentPath as NSString).deletingLastPathComponent
                                loadDirectory(parent.isEmpty ? "/sdcard" : parent)
                            } label: {
                                HStack(spacing: 12) {
                                    Image(systemName: "arrow.up.doc")
                                        .font(.system(size: 16, weight: .medium))
                                        .foregroundStyle(LiquidGlassPalette.accentCyan)
                                        .frame(width: 24)
                                    Text("返回上一级")
                                        .font(.system(size: 15, weight: .medium))
                                        .foregroundStyle(LiquidGlassPalette.primaryText)
                                    Spacer()
                                }
                                .padding(.horizontal, 16)
                                .padding(.vertical, 14)
                                .contentShape(Rectangle())
                            }
                            if isLoading || !entries.isEmpty {
                                LiquidGlassDivider().padding(.leading, 52)
                            }
                        }

                        if isLoading {
                            HStack(spacing: 10) {
                                ProgressView()
                                    .tint(LiquidGlassPalette.accentCyan)
                                Text("加载中…")
                                    .font(.system(size: 14.5))
                                    .foregroundStyle(LiquidGlassPalette.secondaryText)
                                Spacer()
                            }
                            .padding(.horizontal, 16)
                            .padding(.vertical, 18)
                        } else if entries.isEmpty {
                            HStack {
                                Text("目录为空")
                                    .font(.system(size: 14.5))
                                    .foregroundStyle(LiquidGlassPalette.secondaryText)
                                Spacer()
                            }
                            .padding(.horizontal, 16)
                            .padding(.vertical, 18)
                        } else {
                            ForEach(Array(entries.enumerated()), id: \.element.id) { idx, entry in
                                if idx > 0 {
                                    LiquidGlassDivider().padding(.leading, 52)
                                }
                                entryRow(entry)
                            }
                        }
                    }
                    .liquidGlassCard(cornerRadius: 24)
                    .padding(.horizontal, 18)
                    .padding(.top, 8)
                    .padding(.bottom, 76)
                }
            }
        }
        .safeAreaInset(edge: .bottom) {
            if let statusMessage {
                Text(statusMessage)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(LiquidGlassPalette.primaryText)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 9)
                    .liquidGlassCapsule(prominent: true)
                    .padding(.bottom, 12)
            }
        }
        .preferredColorScheme(.dark)
        .alert("操作失败", isPresented: Binding(
            get: { errorMessage != nil },
            set: { if !$0 { errorMessage = nil } }
        )) {
            Button("好", role: .cancel) {}
        } message: {
            Text(errorMessage ?? "")
        }
        .fileImporter(isPresented: $showImporter, allowedContentTypes: [.item]) { result in
            handleImport(result)
        }
        .sheet(item: Binding(
            get: { downloadedFileURL.map { ExportedFileItem(url: $0) } },
            set: { if $0 == nil { downloadedFileURL = nil } }
        )) { item in
            ShareSheet(url: item.url)
        }
        .onAppear {
            loadDirectory(currentPath)
        }
    }

    private var headerBar: some View {
        HStack(spacing: 10) {
            Button {
                dismiss()
            } label: {
                Text("关闭")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(LiquidGlassPalette.primaryText.opacity(0.9))
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .liquidGlassCapsule()
            }
            .buttonStyle(LiquidGlassPressStyle())

            Text(currentPath)
                .font(.system(size: 14, weight: .semibold, design: .monospaced))
                .foregroundStyle(LiquidGlassPalette.primaryText)
                .lineLimit(1)
                .truncationMode(.head)
                .frame(maxWidth: .infinity)

            HStack(spacing: 16) {
                Button {
                    showImporter = true
                } label: {
                    Image(systemName: "square.and.arrow.up")
                        .font(.system(size: 14.5, weight: .medium))
                        .foregroundStyle(LiquidGlassPalette.primaryText)
                }
                .accessibilityLabel("上传文件")

                Button {
                    loadDirectory(currentPath)
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 14.5, weight: .medium))
                        .foregroundStyle(LiquidGlassPalette.primaryText)
                }
                .accessibilityLabel("刷新目录")
            }
            .padding(.horizontal, 14)
            .frame(height: 36)
            .liquidGlassCapsule()
        }
        .padding(.horizontal, 16)
        .padding(.top, 16)
        .padding(.bottom, 10)
    }

    @ViewBuilder
    private func entryRow(_ entry: ADBFileEntry) -> some View {
        if entry.isDirectory {
            Button {
                loadDirectory(entry.path)
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: "folder.fill")
                        .font(.system(size: 18))
                        .foregroundStyle(LiquidGlassPalette.accentCyan)
                        .frame(width: 24)
                    Text(entry.name)
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(LiquidGlassPalette.primaryText)
                        .lineLimit(1)
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(LiquidGlassPalette.tertiaryText)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 14)
                .contentShape(Rectangle())
            }
        } else {
            Button {
                downloadFile(entry)
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: "doc")
                        .font(.system(size: 17))
                        .foregroundStyle(LiquidGlassPalette.secondaryText)
                        .frame(width: 24)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(entry.name)
                            .font(.system(size: 15, weight: .medium))
                            .foregroundStyle(LiquidGlassPalette.primaryText)
                            .lineLimit(1)
                        Text(ByteCountFormatter.string(fromByteCount: Int64(entry.size), countStyle: .file))
                            .font(.system(size: 11.5))
                            .foregroundStyle(LiquidGlassPalette.secondaryText)
                    }
                    Spacer()
                    Image(systemName: "arrow.down.circle")
                        .font(.system(size: 18))
                        .foregroundStyle(LiquidGlassPalette.accentCyan)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                .contentShape(Rectangle())
            }
        }
    }

    private func loadDirectory(_ path: String) {
        isLoading = true
        statusMessage = nil
        Task {
            do {
                let list = try await syncClient.listDirectory(path)
                await MainActor.run {
                    self.currentPath = path
                    self.entries = list
                    self.isLoading = false
                }
            } catch {
                await MainActor.run {
                    self.isLoading = false
                    self.errorMessage = error.localizedDescription
                }
            }
        }
    }

    private func handleImport(_ result: Result<URL, Error>) {
        switch result {
        case .failure(let err):
            errorMessage = err.localizedDescription
        case .success(let url):
            let accessed = url.startAccessingSecurityScopedResource()
            defer { if accessed { url.stopAccessingSecurityScopedResource() } }
            do {
                let data = try Data(contentsOf: url)
                let remotePath = currentPath == "/" ? "/\(url.lastPathComponent)" : "\(currentPath)/\(url.lastPathComponent)"
                statusMessage = "正在上传 \(url.lastPathComponent)…"
                Task {
                    do {
                        try await syncClient.pushFile(data: data, remotePath: remotePath)
                        await MainActor.run {
                            statusMessage = "上传完成: \(url.lastPathComponent)"
                            loadDirectory(currentPath)
                        }
                    } catch {
                        await MainActor.run {
                            statusMessage = nil
                            errorMessage = error.localizedDescription
                        }
                    }
                }
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func downloadFile(_ entry: ADBFileEntry) {
        statusMessage = "正在下载 \(entry.name)…"
        Task {
            do {
                let data = try await syncClient.pullFile(remotePath: entry.path, expectedSize: entry.size)
                let tempURL = FileManager.default.temporaryDirectory.appendingPathComponent(entry.name)
                try data.write(to: tempURL, options: .atomic)
                await MainActor.run {
                    statusMessage = nil
                    downloadedFileURL = tempURL
                }
            } catch {
                await MainActor.run {
                    statusMessage = nil
                    errorMessage = error.localizedDescription
                }
            }
        }
    }
}

private struct ExportedFileItem: Identifiable {
    let id = UUID()
    let url: URL
}

private struct ShareSheet: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [url], applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}
