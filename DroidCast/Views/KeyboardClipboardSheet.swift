import SwiftUI
import DroidCastCore

struct KeyboardClipboardSheet: View {
    @ObservedObject var viewModel: RemoteControlViewModel
    @Environment(\.dismiss) private var dismiss

    @State private var inputText = ""
    @State private var statusBanner: String?

    var body: some View {
        VStack(spacing: 12) {
            HStack {
                Text("键盘与剪贴板")
                    .font(.headline)
                Spacer()
                Button("完成") { dismiss() }
                    .font(.subheadline.bold())
            }

            HStack(spacing: 8) {
                TextField("输入文字或锁屏密码…", text: $inputText)
                    .textFieldStyle(.roundedBorder)
                    .submitLabel(.send)
                    .onSubmit {
                        sendCurrentText(withEnter: true)
                    }

                Button("发送") {
                    sendCurrentText(withEnter: false)
                }
                .buttonStyle(.borderedProminent)
                .disabled(inputText.isEmpty)
            }

            HStack(spacing: 8) {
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

                Spacer()

                Button {
                    if let text = UIPasteboard.general.string, !text.isEmpty {
                        viewModel.syncClipboardToAndroid(text, paste: false)
                        statusBanner = "已同步到 Android"
                    } else {
                        statusBanner = "iPhone 剪贴板为空"
                    }
                } label: {
                    Label("发剪贴板", systemImage: "doc.on.clipboard")
                }
                .buttonStyle(.bordered)

                Button {
                    viewModel.fetchAndroidClipboard()
                    statusBanner = "已请求 Android 剪贴板"
                } label: {
                    Label("取剪贴板", systemImage: "arrow.down.doc")
                }
                .buttonStyle(.bordered)
            }
            .font(.caption)

            if let statusBanner {
                Text(statusBanner)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else if !viewModel.androidClipboard.isEmpty {
                Text("Android 剪贴板：\(viewModel.androidClipboard)")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 16)
        .padding(.bottom, 10)
        .presentationDetents([.height(220), .medium])
        .presentationDragIndicator(.visible)
    }

    private func sendCurrentText(withEnter: Bool) {
        let text = inputText
        guard !text.isEmpty else { return }
        inputText = ""
        viewModel.sendText(text)
        if withEnter {
            viewModel.pressKey(.enter)
        }
        statusBanner = "已发送"
    }
}
