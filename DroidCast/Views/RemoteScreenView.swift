import SwiftUI
import UIKit
import DroidCastCore

struct RemoteScreenView: View {
    let device: DiscoveredDevice
    @ObservedObject var viewModel: RemoteControlViewModel
    let onDismiss: () -> Void

    @Environment(\.scenePhase) private var scenePhase
    @State private var showControls = true
    @State private var showKeyboardSheet = false
    @State private var showFileManager = false
    @State private var orbPosition: CGPoint?
    @State private var orbDragStart: CGPoint?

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

            if let unlockMsg = viewModel.unlockStatusMessage {
                VStack {
                    Text(unlockMsg)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(.ultraThinMaterial, in: Capsule())
                        .overlay(Capsule().stroke(.white.opacity(0.22), lineWidth: 0.6))
                        .padding(.top, 58)
                    Spacer()
                }
                .transition(.opacity)
            }

            if showControls {
                VStack {
                    topBar
                    Spacer()
                    bottomControlBar
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .transition(.opacity)
            } else {
                floatingOrbOverlay
            }
        }
        .statusBarHidden(true)
        .persistentSystemOverlays(.hidden)
        .defersSystemGestures(on: .all)
        .onAppear {
            UIApplication.shared.isIdleTimerDisabled = true
        }
        .onDisappear {
            UIApplication.shared.isIdleTimerDisabled = false
        }
        .onChange(of: scenePhase) { newPhase in
            if newPhase == .active {
                viewModel.handleForegroundReturn()
            }
        }
        .sheet(isPresented: $showKeyboardSheet) {
            KeyboardClipboardSheet(viewModel: viewModel)
        }
        .sheet(isPresented: $showFileManager) {
            if let syncClient = viewModel.makeSyncClient() {
                FileManagerView(syncClient: syncClient)
            }
        }
    }

    private var floatingOrbOverlay: some View {
        GeometryReader { geo in
            let defaultPos = CGPoint(x: geo.size.width - 28, y: geo.size.height * 0.45)
            let currentPos = orbPosition ?? defaultPos

            Circle()
                .fill(.ultraThinMaterial)
                .frame(width: 40, height: 40)
                .overlay(
                    Circle()
                        .fill(.white.opacity(0.18))
                        .frame(width: 18, height: 18)
                )
                .overlay(Circle().stroke(.white.opacity(0.32), lineWidth: 0.8))
                .shadow(color: .black.opacity(0.35), radius: 8, y: 2)
                .opacity(0.65)
                .position(currentPos)
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            let start = orbDragStart ?? currentPos
                            if orbDragStart == nil {
                                orbDragStart = currentPos
                            }
                            let nextX = min(max(24, start.x + value.translation.width), geo.size.width - 24)
                            let nextY = min(max(44, start.y + value.translation.height), geo.size.height - 44)
                            orbPosition = CGPoint(x: nextX, y: nextY)
                        }
                        .onEnded { value in
                            let dist = hypot(value.translation.width, value.translation.height)
                            orbDragStart = nil
                            if dist < 6 {
                                withAnimation(.easeInOut(duration: 0.2)) {
                                    showControls = true
                                }
                            }
                        }
                )
        }
    }

    @ViewBuilder
    private var overlayStatusView: some View {
        switch viewModel.state {
        case .connecting(let message):
            VStack(spacing: 14) {
                ProgressView()
                    .scaleEffect(1.2)
                    .tint(.white)
                Text(message)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.white)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)
            }
            .padding(24)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).stroke(.white.opacity(0.18), lineWidth: 0.6))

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
                        Button("去配对") {
                            onDismiss()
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
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).stroke(.white.opacity(0.18), lineWidth: 0.6))
            .padding(.horizontal, 24)

        case .idle, .connected:
            EmptyView()
        }
    }

    private var topBar: some View {
        HStack(spacing: 8) {
            Button {
                onDismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 30, height: 30)
                    .background(.ultraThinMaterial, in: Circle())
                    .overlay(Circle().stroke(.white.opacity(0.22), lineWidth: 0.6))
            }

            Text(viewModel.currentFPS > 0 ? "\(viewModel.deviceName) · \(viewModel.currentFPS) FPS" : viewModel.deviceName)
                .font(.caption.weight(.medium).monospacedDigit())
                .foregroundStyle(.white)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(.ultraThinMaterial, in: Capsule())
                .overlay(Capsule().stroke(.white.opacity(0.2), lineWidth: 0.6))

            Spacer()

            if viewModel.hasSavedUnlockPIN {
                Button {
                    viewModel.unlockDeviceNow(onlyIfLocked: false)
                } label: {
                    Image(systemName: "lock.open")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 30, height: 30)
                        .background(.ultraThinMaterial, in: Circle())
                        .overlay(Circle().stroke(.white.opacity(0.22), lineWidth: 0.6))
                }
            }

            Button {
                withAnimation(.easeInOut(duration: 0.2)) {
                    showControls = false
                }
            } label: {
                Image(systemName: "eye.slash")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 30, height: 30)
                    .background(.ultraThinMaterial, in: Circle())
                    .overlay(Circle().stroke(.white.opacity(0.22), lineWidth: 0.6))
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
                Divider().frame(height: 22).background(.white.opacity(0.25))
                controlButton(icon: "keyboard", label: "输入/剪贴") {
                    showKeyboardSheet = true
                }
                controlButton(icon: "folder", label: "文件") {
                    showFileManager = true
                }
                controlButton(icon: viewModel.isMuted ? "speaker.slash" : "speaker.wave.2", label: viewModel.isMuted ? "取消静音" : "静音") {
                    viewModel.toggleMute()
                }
                Divider().frame(height: 22).background(.white.opacity(0.25))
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
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 22, style: .continuous).stroke(.white.opacity(0.2), lineWidth: 0.6))
    }

    private func controlButton(icon: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.system(size: 17, weight: .medium))
                Text(label)
                    .font(.system(size: 10, weight: .medium))
            }
            .foregroundStyle(.white)
            .frame(minWidth: 42)
        }
    }
}
