import SwiftUI
import DroidCastCore

struct RemoteScreenView: View {
    let device: DiscoveredDevice
    @ObservedObject var viewModel: RemoteControlViewModel
    let onDismiss: () -> Void

    @State private var showToolbar = true
    @State private var showKeyboardSheet = false
    @State private var showFileManager = false

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            H264DisplayView(
                playerView: viewModel.playerView,
                videoSize: viewModel.videoSize
            ) { action, x, y in
                viewModel.sendTouch(action: action, x: x, y: y)
            }
            .ignoresSafeArea()

            overlayStatusView

            VStack {
                topBar
                Spacer()
                if showToolbar {
                    bottomControlBar
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
        }
        .statusBarHidden(true)
        .sheet(isPresented: $showKeyboardSheet) {
            KeyboardClipboardSheet(viewModel: viewModel)
        }
        .sheet(isPresented: $showFileManager) {
            if let syncClient = viewModel.makeSyncClient() {
                FileManagerView(syncClient: syncClient)
            }
        }
    }

    @ViewBuilder
    private var overlayStatusView: some View {
        switch viewModel.state {
        case .connecting(let message):
            VStack(spacing: 14) {
                ProgressView()
                    .scaleEffect(1.3)
                    .tint(.white)
                Text(message)
                    .font(.subheadline)
                    .foregroundStyle(.white)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)
            }
            .padding(24)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16))

        case .error(let message):
            VStack(spacing: 16) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.largeTitle)
                    .foregroundStyle(.yellow)
                Text("连接中断")
                    .font(.headline)
                    .foregroundStyle(.white)
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.85))
                    .multilineTextAlignment(.center)
                HStack(spacing: 12) {
                    Button("返回") { onDismiss() }
                        .buttonStyle(.bordered)
                        .tint(.white)
                    if viewModel.isTLSPortError {
                        Button("改用 5555 端口连接") {
                            let fallback = DiscoveredDevice(
                                name: device.name,
                                host: device.host,
                                port: 5555,
                                isManual: true
                            )
                            viewModel.connect(to: fallback)
                        }
                        .buttonStyle(.borderedProminent)
                    } else {
                        Button("重试") {
                            viewModel.connect(to: device)
                        }
                        .buttonStyle(.borderedProminent)
                    }
                }
            }
            .padding(24)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16))
            .padding(.horizontal, 24)

        case .idle, .connected:
            EmptyView()
        }
    }

    private var topBar: some View {
        HStack {
            Button {
                onDismiss()
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.title2)
                    .foregroundStyle(.white.opacity(0.85))
            }

            Text(viewModel.deviceName)
                .font(.caption.bold())
                .foregroundStyle(.white)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(.black.opacity(0.55), in: Capsule())

            Spacer()

            Button {
                withAnimation(.easeInOut(duration: 0.2)) {
                    showToolbar.toggle()
                }
            } label: {
                Image(systemName: showToolbar ? "chevron.down.circle.fill" : "chevron.up.circle.fill")
                    .font(.title2)
                    .foregroundStyle(.white.opacity(0.85))
            }
        }
    }

    private var bottomControlBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 14) {
                controlButton(icon: "chevron.backward", label: "返回") {
                    viewModel.pressKey(.back)
                }
                controlButton(icon: "house", label: "主页") {
                    viewModel.pressKey(.home)
                }
                controlButton(icon: "square.on.square", label: "多任务") {
                    viewModel.pressKey(.appSwitch)
                }
                Divider().frame(height: 24).background(.white.opacity(0.3))
                controlButton(icon: "keyboard", label: "输入/剪贴") {
                    showKeyboardSheet = true
                }
                controlButton(icon: "folder", label: "文件") {
                    showFileManager = true
                }
                Divider().frame(height: 24).background(.white.opacity(0.3))
                controlButton(icon: "speaker.plus", label: "音量+") {
                    viewModel.pressKey(.volumeUp)
                }
                controlButton(icon: "speaker.minus", label: "音量-") {
                    viewModel.pressKey(.volumeDown)
                }
                controlButton(icon: viewModel.isScreenOff ? "sun.max" : "moon", label: viewModel.isScreenOff ? "亮屏" : "息屏") {
                    viewModel.toggleScreenPower()
                }
                controlButton(icon: "rotate.right", label: "旋转") {
                    viewModel.rotateDevice()
                }
                controlButton(icon: "bell", label: "通知栏") {
                    viewModel.expandNotifications()
                }
                controlButton(icon: "power", label: "电源") {
                    viewModel.pressKey(.power)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
        }
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 20))
    }

    private func controlButton(icon: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.system(size: 18, weight: .medium))
                Text(label)
                    .font(.system(size: 10))
            }
            .foregroundStyle(.white)
            .frame(minWidth: 44)
        }
    }
}
