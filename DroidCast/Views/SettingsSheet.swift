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

    @State private var pinInput = UnlockPINStore.loadPIN()
    @State private var savedBanner: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Toggle("连接后自动熄灭真机屏幕", isOn: $autoTurnOffScreen)
                    Toggle("连接时自动解锁", isOn: $autoUnlockEnabled)
                    SecureField("锁屏密码 (PIN / 字母密码)", text: $pinInput)
                        .textContentType(.password)
                        .onChange(of: pinInput) { newVal in
                            UnlockPINStore.savePIN(newVal)
                            savedBanner = newVal.isEmpty ? "已清除保存的密码" : "已加密保存到钥匙串"
                        }
                    Toggle("输入前自动上滑亮屏", isOn: $autoUnlockSwipeUp)

                    if !pinInput.isEmpty {
                        Button("清除已保存密码", role: .destructive) {
                            pinInput = ""
                            UnlockPINStore.deletePIN()
                            savedBanner = "已清除"
                        }
                    }
                } header: {
                    Text("自动化与解锁")
                } footer: {
                    Text(savedBanner ?? "连接后自动关闭手机物理屏幕（仅投屏显示）；检测到锁屏时先自动解锁再熄屏。密码仅加密保存在本机 iOS 钥匙串。")
                }

                Section("画面与性能") {
                    Picker("分辨率", selection: $maxResolution) {
                        Text("1920p (推荐 · 高刷)").tag(1920)
                        Text("原画 (不缩放)").tag(0)
                        Text("1280p (低延迟)").tag(1280)
                    }
                    Picker("码率", selection: $bitRateMbps) {
                        Text("8 Mbps").tag(8)
                        Text("12 Mbps (推荐)").tag(12)
                        Text("16 Mbps").tag(16)
                        Text("24 Mbps (极清)").tag(24)
                    }
                    Picker("目标帧率", selection: $maxFps) {
                        Text("60 FPS").tag(60)
                        Text("90 FPS").tag(90)
                        Text("120 FPS (ProMotion)").tag(120)
                    }
                    Picker("视频编码", selection: $videoCodecRaw) {
                        Text("H.265 (高刷推荐)").tag(ScrcpyVideoCodec.h265.rawValue)
                        Text("H.264 (兼容)").tag(ScrcpyVideoCodec.h264.rawValue)
                    }
                    Toggle("声音传输 (Android → iPhone)", isOn: $enableAudio)
                }
            }
            .navigationTitle("偏好设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                        .fontWeight(.semibold)
                }
            }
        }
    }
}
