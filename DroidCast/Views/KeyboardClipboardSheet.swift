import SwiftUI
import DroidCastCore

struct KeyboardClipboardSheet: View {
    @ObservedObject var viewModel: RemoteControlViewModel
    @Environment(\.dismiss) private var dismiss

    @State private var inputText = ""
    @State private var statusBanner: String?

    var body: some View {
        NavigationStack {
            Form {
                Section("发送文本到 Android（支持中文/英文）") {
                    TextField("输入要发送的文字…", text: $inputText, axis: .vertical)
                        .lineLimit(3...6)

                    HStack {
                        Button("发送文本") {
                            let text = inputText
                            inputText = ""
                            viewModel.sendText(text)
                            statusBanner = "已发送文本到 Android"
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(inputText.isEmpty)

                        Spacer()

                        Button {
                            viewModel.pressKey(.del)
                        } label: {
                            Label("退格", systemImage: "delete.left")
                        }
                        .buttonStyle(.bordered)

                        Button {
                            viewModel.pressKey(.enter)
                        } label: {
                            Label("回车", systemImage: "return")
                        }
                        .buttonStyle(.bordered)
                    }
                }

                Section("双向剪贴板同步") {
                    Button {
                        if let text = UIPasteboard.general.string, !text.isEmpty {
                            viewModel.syncClipboardToAndroid(text, paste: false)
                            statusBanner = "已将 iPhone 剪贴板同步到 Android"
                        } else {
                            statusBanner = "iPhone 剪贴板为空"
                        }
                    } label: {
                        Label("iPhone 剪贴板 → Android", systemImage: "doc.on.clipboard")
                    }

                    Button {
                        viewModel.fetchAndroidClipboard()
                        statusBanner = "已请求 Android 剪贴板（同步后自动写入 iPhone）"
                    } label: {
                        Label("Android 剪贴板 → iPhone", systemImage: "arrow.down.doc")
                    }

                    if !viewModel.androidClipboard.isEmpty {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("最近收到的 Android 剪贴板：")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Text(viewModel.androidClipboard)
                                .font(.callout)
                                .textSelection(.enabled)
                        }
                    }
                }

                if let statusBanner {
                    Section {
                        Text(statusBanner)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .navigationTitle("键盘与剪贴板")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }
}
