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
        NavigationStack {
            List {
                if currentPath != "/" && currentPath != "/sdcard" {
                    Button {
                        let parent = (currentPath as NSString).deletingLastPathComponent
                        loadDirectory(parent.isEmpty ? "/sdcard" : parent)
                    } label: {
                        Label("返回上一级", systemImage: "arrow.up.doc")
                    }
                }

                if isLoading {
                    HStack {
                        ProgressView()
                        Text("加载中…")
                            .foregroundStyle(.secondary)
                    }
                } else if entries.isEmpty {
                    Text("目录为空")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(entries) { entry in
                        entryRow(entry)
                    }
                }
            }
            .navigationTitle(currentPath)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("关闭") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    HStack {
                        Button {
                            showImporter = true
                        } label: {
                            Image(systemName: "square.and.arrow.up")
                        }
                        Button {
                            loadDirectory(currentPath)
                        } label: {
                            Image(systemName: "arrow.clockwise")
                        }
                    }
                }
            }
            .safeAreaInset(edge: .bottom) {
                if let statusMessage {
                    Text(statusMessage)
                        .font(.caption)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(.ultraThinMaterial, in: Capsule())
                        .padding(.bottom, 8)
                }
            }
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
    }

    @ViewBuilder
    private func entryRow(_ entry: ADBFileEntry) -> some View {
        if entry.isDirectory {
            Button {
                loadDirectory(entry.path)
            } label: {
                HStack {
                    Image(systemName: "folder.fill")
                        .foregroundStyle(.blue)
                    Text(entry.name)
                        .foregroundStyle(.primary)
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                }
            }
        } else {
            Button {
                downloadFile(entry)
            } label: {
                HStack {
                    Image(systemName: "doc")
                        .foregroundStyle(.secondary)
                    VStack(alignment: .leading) {
                        Text(entry.name)
                            .foregroundStyle(.primary)
                        Text(ByteCountFormatter.string(fromByteCount: Int64(entry.size), countStyle: .file))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Image(systemName: "arrow.down.circle")
                        .foregroundStyle(Color.accentColor)
                }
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
