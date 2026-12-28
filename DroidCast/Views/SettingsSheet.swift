import SwiftUI
import DroidCastCore

struct SettingsSheet: View {
    @Environment(\.dismiss) private var dismiss

    @AppStorage("maxResolution") private var maxResolution = 1920
    @AppStorage("bitRateMbps") private var bitRateMbps = 12
    @AppStorage("maxFps") private var maxFps = 120
    @AppStorage("videoCodec") private var videoCodecRaw = ScrcpyVideoCodec.h265.rawValue
    @AppStorage("enableAudio") private var enableAudio = true

    @AppStorage("autoUnlockEnabled") private var autoUnlockEnabled = false
    @AppStorage("autoUnlockSwipeUp") private var autoUnlockSwipeUp = true
    @AppStorage("autoTurnOffScreen") private var autoTurnOffScreen = true
    @AppStorage("autoRecordOnCall") private var autoRecordOnCall = false
    @AppStorage("autoSyncClipboardToAndroid") private var autoSyncClipboardToAndroid = true

    @State private var pinInput = UnlockPINStore.loadPIN()
    @State private var savedBanner: String?

    var body: some View {
        ZStack {
            LiquidGlassBackground()

            VStack(spacing: 0) {
                LiquidGlassSheetHeader(
                    title: "偏好设置",
                    trailingTitle: "完成",
                    trailingAction: { dismiss() }
                )

                ScrollView(showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 22) {
                        automationSection
                        videoPerformanceSection
                    }
                    .padding(.horizontal, 18)
                    .padding(.top, 8)
                    .padding(.bottom, 36)
                }
            }
        }
        .preferredColorScheme(.dark)
    }

    private var automationSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            LiquidGlassSectionHeader("自动化与解锁")

            VStack(spacing: 0) {
                toggleRow("连接后自动熄灭真机屏幕", isOn: $autoTurnOffScreen)
                LiquidGlassDivider().padding(.leading, 16)
                toggleRow("连接时自动解锁", isOn: $autoUnlockEnabled)
                LiquidGlassDivider().padding(.leading, 16)

                HStack(spacing: 12) {
                    HStack(spacing: 8) {
                        Text("解锁密码")
                            .font(.system(size: 15, weight: .medium))
                            .foregroundStyle(LiquidGlassPalette.primaryText)
                        if !pinInput.isEmpty {
                            Text("已保存")
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundStyle(LiquidGlassPalette.emerald)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2)
                                .background(LiquidGlassPalette.emerald.opacity(0.15), in: Capsule())
                        }
                    }

                    Spacer(minLength: 8)

                    SecureField(
                        "",
                        text: $pinInput,
                        prompt: Text("输入 PIN / 密码").foregroundColor(.white.opacity(0.35))
                    )
                    .textContentType(.password)
                    .font(.system(size: 15))
                    .foregroundStyle(LiquidGlassPalette.primaryText)
                    .multilineTextAlignment(.trailing)
                    .onChange(of: pinInput) { newVal in
                        UnlockPINStore.savePIN(newVal)
                        savedBanner = newVal.isEmpty ? "已清除保存的密码" : "已加密保存到钥匙串"
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 14)

                LiquidGlassDivider().padding(.leading, 16)
                toggleRow("输入前自动上滑亮屏", isOn: $autoUnlockSwipeUp)
                LiquidGlassDivider().padding(.leading, 16)
                toggleRow("通话 / 开麦时自动录音", isOn: $autoRecordOnCall)
                LiquidGlassDivider().padding(.leading, 16)
                toggleRow("切回时同步 iPhone 剪贴板到安卓", isOn: $autoSyncClipboardToAndroid)

                if !pinInput.isEmpty {
                    LiquidGlassDivider().padding(.leading, 16)
                    Button {
                        pinInput = ""
                        UnlockPINStore.deletePIN()
                        savedBanner = "已清除"
                    } label: {
                        HStack {
                            Text("清除已保存密码")
                                .font(.system(size: 15, weight: .medium))
                                .foregroundStyle(LiquidGlassPalette.danger)
                            Spacer()
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 14)
                    }
                }
            }
            .liquidGlassCard(cornerRadius: 24)

            Text(savedBanner ?? "连接后自动关闭手机物理屏幕（仅投屏显示）；检测到锁屏时先自动解锁再熄屏。密码仅加密保存在本机 iOS 钥匙串。")
                .font(.system(size: 12))
                .foregroundStyle(LiquidGlassPalette.secondaryText)
                .padding(.horizontal, 8)
        }
    }

    private var videoPerformanceSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            LiquidGlassSectionHeader("画面与性能")

            VStack(spacing: 0) {
                menuRow(label: "分辨率", value: resolutionLabel(maxResolution)) {
                    Button { maxResolution = 1920 } label: {
                        menuOptionLabel("1920p (推荐)", selected: maxResolution == 1920)
                    }
                    Button { maxResolution = 0 } label: {
                        menuOptionLabel("原画", selected: maxResolution == 0)
                    }
                    Button { maxResolution = 1280 } label: {
                        menuOptionLabel("1280p", selected: maxResolution == 1280)
                    }
                }
                LiquidGlassDivider().padding(.leading, 16)

                menuRow(label: "码率", value: "\(bitRateMbps) Mbps") {
                    ForEach([8, 12, 16, 24], id: \.self) { mbps in
                        Button { bitRateMbps = mbps } label: {
                            menuOptionLabel(mbps == 12 ? "12 Mbps (推荐)" : "\(mbps) Mbps", selected: bitRateMbps == mbps)
                        }
                    }
                }
                LiquidGlassDivider().padding(.leading, 16)

                menuRow(label: "目标帧率", value: "\(maxFps) FPS") {
                    ForEach([60, 90, 120], id: \.self) { fps in
                        Button { maxFps = fps } label: {
                            menuOptionLabel("\(fps) FPS", selected: maxFps == fps)
                        }
                    }
                }
                LiquidGlassDivider().padding(.leading, 16)

                menuRow(label: "视频编码", value: codecLabel(videoCodecRaw)) {
                    Button { videoCodecRaw = ScrcpyVideoCodec.h265.rawValue } label: {
                        menuOptionLabel("H.265 (高刷推荐)", selected: videoCodecRaw == ScrcpyVideoCodec.h265.rawValue)
                    }
                    Button { videoCodecRaw = ScrcpyVideoCodec.h264.rawValue } label: {
                        menuOptionLabel("H.264 (兼容)", selected: videoCodecRaw == ScrcpyVideoCodec.h264.rawValue)
                    }
                }
                LiquidGlassDivider().padding(.leading, 16)

                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("声音传输")
                            .font(.system(size: 15, weight: .medium))
                            .foregroundStyle(LiquidGlassPalette.primaryText)
                        Text("Android → iPhone")
                            .font(.system(size: 11.5))
                            .foregroundStyle(LiquidGlassPalette.secondaryText)
                    }
                    Spacer()
                    Toggle("", isOn: $enableAudio)
                        .labelsHidden()
                        .tint(LiquidGlassPalette.emerald)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
            }
            .liquidGlassCard(cornerRadius: 24)
        }
    }

    private func toggleRow(_ title: String, isOn: Binding<Bool>) -> some View {
        Toggle(isOn: isOn) {
            Text(title)
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(LiquidGlassPalette.primaryText)
        }
        .tint(LiquidGlassPalette.emerald)
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    private func menuRow<Content: View>(label: String, value: String, @ViewBuilder content: () -> Content) -> some View {
        Menu {
            content()
        } label: {
            HStack(spacing: 12) {
                Text(label)
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(LiquidGlassPalette.primaryText)
                Spacer()
                HStack(spacing: 6) {
                    Text(value)
                        .font(.system(size: 14.5))
                        .foregroundStyle(LiquidGlassPalette.secondaryText)
                        .lineLimit(1)
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(LiquidGlassPalette.tertiaryText)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 14)
            .contentShape(Rectangle())
        }
    }

    @ViewBuilder
    private func menuOptionLabel(_ title: String, selected: Bool) -> some View {
        if selected {
            Label(title, systemImage: "checkmark")
        } else {
            Text(title)
        }
    }

    private func resolutionLabel(_ res: Int) -> String {
        switch res {
        case 1920: return "1920p (推荐)"
        case 0: return "原画"
        case 1280: return "1280p"
        default: return "\(res)p"
        }
    }

    private func codecLabel(_ raw: String) -> String {
        raw == ScrcpyVideoCodec.h265.rawValue ? "H.265" : "H.264"
    }
}
