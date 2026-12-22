import SwiftUI
import DroidCastCore

struct KeyboardClipboardSheet: View {
    @ObservedObject var viewModel: RemoteControlViewModel
    @Environment(\.dismiss) private var dismiss

    @State private var inputText = ""
    @State private var statusBanner: String?

    var body: some View {
        ZStack {
            LiquidGlassBackground()

            VStack(spacing: 14) {
                HStack {
                    Text("键盘与剪贴板")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(LiquidGlassPalette.primaryText)
                    Spacer()
                    Button {
                        dismiss()
                    } label: {
                        Text("完成")
                            .font(.system(size: 13.5, weight: .semibold))
                            .foregroundStyle(LiquidGlassPalette.primaryText)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 6)
                            .liquidGlassCapsule()
                    }
                    .buttonStyle(LiquidGlassPressStyle())
                }

                HStack(spacing: 10) {
                    TextField(
                        "",
                        text: $inputText,
                        prompt: Text("输入文字或锁屏密码…").foregroundColor(.white.opacity(0.36))
                    )
                    .font(.system(size: 15))
                    .foregroundStyle(LiquidGlassPalette.primaryText)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .liquidGlassCard(cornerRadius: 16)
                    .submitLabel(.send)
                    .onSubmit {
                        sendCurrentText(withEnter: true)
                    }

                    Button {
                        sendCurrentText(withEnter: false)
                    } label: {
                        Text("发送")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(inputText.isEmpty ? LiquidGlassPalette.tertiaryText : LiquidGlassPalette.accentCyan)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 10)
                            .liquidGlassCapsule(prominent: !inputText.isEmpty)
                    }
                    .buttonStyle(LiquidGlassPressStyle())
                    .disabled(inputText.isEmpty)
                }

                HStack(spacing: 8) {
                    quickActionButton(title: "退格", icon: "delete.left") {
                        viewModel.pressKey(.del)
                    }
                    quickActionButton(title: "回车", icon: "return") {
                        viewModel.pressKey(.enter)
                    }
                    quickActionButton(title: "发剪贴板", icon: "doc.on.clipboard") {
                        if let text = UIPasteboard.general.string, !text.isEmpty {
                            viewModel.syncClipboardToAndroid(text, paste: false)
                            statusBanner = "已同步到 Android"
                        } else {
                            statusBanner = "iPhone 剪贴板为空"
                        }
                    }
                    quickActionButton(title: "取剪贴板", icon: "arrow.down.doc") {
                        viewModel.fetchAndroidClipboard()
                        statusBanner = "已请求 Android 剪贴板"
                    }
                }

                if let statusBanner {
                    Text(statusBanner)
                        .font(.system(size: 12))
                        .foregroundStyle(LiquidGlassPalette.secondaryText)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else if !viewModel.androidClipboard.isEmpty {
                    Text("Android 剪贴板：\(viewModel.androidClipboard)")
                        .font(.system(size: 12))
                        .foregroundStyle(LiquidGlassPalette.secondaryText)
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 18)
            .padding(.top, 20)
            .padding(.bottom, 12)
        }
        .preferredColorScheme(.dark)
        .presentationDetents([.height(230), .medium])
        .presentationDragIndicator(.visible)
    }

    private func quickActionButton(title: String, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.system(size: 11.5, weight: .medium))
                Text(title)
                    .font(.system(size: 11.5, weight: .medium))
                    .lineLimit(1)
            }
            .foregroundStyle(LiquidGlassPalette.primaryText.opacity(0.92))
            .frame(maxWidth: .infinity)
            .padding(.vertical, 9)
            .liquidGlassCapsule()
        }
        .buttonStyle(LiquidGlassPressStyle())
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
