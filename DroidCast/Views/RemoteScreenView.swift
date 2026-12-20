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
                AssistiveOrbMenu(
                    orbPosition: $orbPosition,
                    items: radialItems
                ) {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        showControls = true
                    }
                }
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

    private var radialItems: [AssistiveOrbMenu.Item] {
        var items: [AssistiveOrbMenu.Item] = [
            .init(id: "back", icon: "chevron.backward", label: "返回") {
                viewModel.pressKey(.back)
            },
            .init(id: "home", icon: "house", label: "主页") {
                viewModel.pressKey(.home)
            },
            .init(id: "recents", icon: "square.on.square", label: "多任务") {
                viewModel.pressKey(.appSwitch)
            },
            .init(id: "keyboard", icon: "keyboard", label: "输入") {
                showKeyboardSheet = true
            },
            .init(id: "screen", icon: viewModel.isScreenOff ? "sun.max" : "moon", label: viewModel.isScreenOff ? "亮屏" : "熄屏") {
                viewModel.toggleScreenPower()
            }
        ]
        if viewModel.hasSavedUnlockPIN {
            items.append(.init(id: "unlock", icon: "lock.open", label: "解锁") {
                viewModel.unlockDeviceNow(onlyIfLocked: false)
            })
        }
        items.append(.init(id: "toolbar", icon: "ellipsis", label: "工具栏") {
            withAnimation(.easeInOut(duration: 0.2)) {
                showControls = true
            }
        })
        return items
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

/// Apple AssistiveTouch-style floating orb:
/// - Quick tap: opens full toolbar
/// - Drag immediately: moves orb anywhere on screen
/// - Press & hold (0.22s): haptic pulse + radial tool ring; slide finger to any tool & release to trigger
private struct AssistiveOrbMenu: View {
    struct Item: Identifiable {
        let id: String
        let icon: String
        let label: String
        let action: () -> Void
    }

    @Binding var orbPosition: CGPoint?
    let items: [Item]
    let onTap: () -> Void

    @State private var isPressing = false
    @State private var isRadialOpen = false
    @State private var isDraggingOrb = false
    @State private var dragStartPos: CGPoint?
    @State private var holdTask: Task<Void, Never>?
    @State private var hoveredItemId: String?

    var body: some View {
        GeometryReader { geo in
            let defaultPos = CGPoint(x: geo.size.width - 28, y: geo.size.height * 0.45)
            let center = orbPosition ?? defaultPos
            let placements = computePlacements(center: center, bounds: geo.size)

            ZStack {
                if isRadialOpen {
                    Color.black.opacity(0.18)
                        .ignoresSafeArea()
                        .allowsHitTesting(false)
                        .transition(.opacity)

                    if let hovered = placements.first(where: { $0.item.id == hoveredItemId }) {
                        Text(hovered.item.label)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(.ultraThinMaterial, in: Capsule())
                            .overlay(Capsule().stroke(.white.opacity(0.28), lineWidth: 0.6))
                            .position(
                                x: min(max(60, center.x), geo.size.width - 60),
                                y: max(40, center.y - 122)
                            )
                            .transition(.opacity)
                    }

                    ForEach(placements, id: \.item.id) { placement in
                        let isHovered = placement.item.id == hoveredItemId
                        Circle()
                            .fill(isHovered ? AnyShapeStyle(Color.white.opacity(0.92)) : AnyShapeStyle(.ultraThinMaterial))
                            .frame(width: 46, height: 46)
                            .overlay(
                                Image(systemName: placement.item.icon)
                                    .font(.system(size: 18, weight: .semibold))
                                    .foregroundStyle(isHovered ? .black : .white)
                            )
                            .overlay(Circle().stroke(.white.opacity(isHovered ? 0.9 : 0.3), lineWidth: 0.8))
                            .shadow(color: .black.opacity(0.35), radius: 8, y: 2)
                            .scaleEffect(isHovered ? 1.22 : 1.0)
                            .position(placement.point)
                            .animation(.spring(response: 0.24, dampingFraction: 0.72), value: isHovered)
                    }
                }

                // Floating White Orb
                Circle()
                    .fill(.ultraThinMaterial)
                    .frame(width: 42, height: 42)
                    .overlay(
                        Circle()
                            .fill(.white.opacity(isRadialOpen ? 0.95 : 0.32))
                            .frame(width: isRadialOpen ? 16 : 20, height: isRadialOpen ? 16 : 20)
                    )
                    .overlay(Circle().stroke(.white.opacity(0.4), lineWidth: 0.8))
                    .shadow(color: .black.opacity(0.35), radius: 8, y: 2)
                    .scaleEffect(isPressing ? 0.9 : 1.0)
                    .opacity(isRadialOpen || isPressing ? 0.95 : 0.65)
                    .position(center)
                    .gesture(
                        DragGesture(minimumDistance: 0, coordinateSpace: .local)
                            .onChanged { value in
                                if dragStartPos == nil {
                                    dragStartPos = center
                                    isPressing = true
                                    startHoldTimer()
                                }
                                let dist = hypot(value.translation.width, value.translation.height)
                                if isRadialOpen {
                                    updateHover(fingerPoint: value.location, center: center, placements: placements)
                                } else if dist > 10 && !isDraggingOrb {
                                    isDraggingOrb = true
                                    holdTask?.cancel()
                                    holdTask = nil
                                }
                                if isDraggingOrb, let start = dragStartPos {
                                    let nextX = min(max(24, start.x + value.translation.width), geo.size.width - 24)
                                    let nextY = min(max(44, start.y + value.translation.height), geo.size.height - 44)
                                    orbPosition = CGPoint(x: nextX, y: nextY)
                                }
                            }
                            .onEnded { value in
                                holdTask?.cancel()
                                holdTask = nil
                                let dist = hypot(value.translation.width, value.translation.height)

                                if isRadialOpen {
                                    if let id = hoveredItemId,
                                       let target = items.first(where: { $0.id == id }) {
                                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                        target.action()
                                    }
                                } else if !isDraggingOrb && dist < 8 {
                                    onTap()
                                }

                                withAnimation(.spring(response: 0.25, dampingFraction: 0.8)) {
                                    isPressing = false
                                    isRadialOpen = false
                                    isDraggingOrb = false
                                    hoveredItemId = nil
                                    dragStartPos = nil
                                }
                            }
                    )
            }
        }
    }

    private func startHoldTimer() {
        holdTask?.cancel()
        holdTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 220_000_000)
            guard !Task.isCancelled, isPressing, !isDraggingOrb else { return }
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            withAnimation(.spring(response: 0.28, dampingFraction: 0.72)) {
                isRadialOpen = true
            }
        }
    }

    private func updateHover(fingerPoint: CGPoint, center: CGPoint, placements: [(item: Item, point: CGPoint)]) {
        // Require moving at least 26pt away from orb center to select an item
        guard hypot(fingerPoint.x - center.x, fingerPoint.y - center.y) >= 26 else {
            if hoveredItemId != nil {
                hoveredItemId = nil
            }
            return
        }
        var bestId: String?
        var bestDist = CGFloat.greatestFiniteMagnitude
        for p in placements {
            let d = hypot(fingerPoint.x - p.point.x, fingerPoint.y - p.point.y)
            if d < 46 && d < bestDist {
                bestDist = d
                bestId = p.item.id
            }
        }
        if bestId != hoveredItemId {
            hoveredItemId = bestId
            if bestId != nil {
                UISelectionFeedbackGenerator().selectionChanged()
            }
        }
    }

    private func computePlacements(center: CGPoint, bounds: CGSize) -> [(item: Item, point: CGPoint)] {
        guard !items.isEmpty else { return [] }
        let margin: CGFloat = 115
        let nearLeft = center.x < margin
        let nearRight = center.x > bounds.width - margin
        let nearTop = center.y < margin + 20
        let nearBottom = center.y > bounds.height - margin - 20

        let count = items.count
        if !nearLeft && !nearRight && !nearTop && !nearBottom {
            // Full 360-degree ring
            let radius: CGFloat = 84
            return items.enumerated().map { idx, item in
                let angle = -CGFloat.pi / 2 + (2 * CGFloat.pi * CGFloat(idx) / CGFloat(count))
                let pt = CGPoint(x: center.x + cos(angle) * radius, y: center.y + sin(angle) * radius)
                return (item, pt)
            }
        } else {
            // Edge-aware inward arc pointing toward screen center
            let screenCenter = CGPoint(x: bounds.width / 2, y: bounds.height / 2)
            let baseAngle = atan2(screenCenter.y - center.y, screenCenter.x - center.x)
            let isCorner = (nearLeft || nearRight) && (nearTop || nearBottom)
            let spread: CGFloat = isCorner ? (.pi * 0.72) : (.pi * 1.12)
            let radius: CGFloat = 88
            return items.enumerated().map { idx, item in
                let t = count > 1 ? (CGFloat(idx) / CGFloat(count - 1) - 0.5) : 0
                let angle = baseAngle + t * spread
                let rawX = center.x + cos(angle) * radius
                let rawY = center.y + sin(angle) * radius
                let clampedX = min(max(30, rawX), bounds.width - 30)
                let clampedY = min(max(50, rawY), bounds.height - 50)
                return (item, CGPoint(x: clampedX, y: clampedY))
            }
        }
    }
}
