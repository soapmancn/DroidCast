import SwiftUI
import DroidCastCore

struct DeviceListView: View {
    @StateObject private var discovery = LANDiscoveryService()
    @StateObject private var viewModel = RemoteControlViewModel()

    @State private var selectedDevice: DiscoveredDevice?
    @State private var showManualSheet = false
    @State private var showPairingSheet = false
    @State private var showSettingsSheet = false
    @State private var showRecordingsSheet = false
    @State private var manualHost = ""
    @State private var manualPort = "5555"
    @State private var manualName = ""

    @AppStorage("maxResolution") private var maxResolution = 1920
    @AppStorage("bitRateMbps") private var bitRateMbps = 12
    @AppStorage("maxFps") private var maxFps = 120
    @AppStorage("videoCodec") private var videoCodecRaw = ScrcpyVideoCodec.h265.rawValue
    @AppStorage("enableAudio") private var enableAudio = true
    @AppStorage("autoUnlockEnabled") private var autoUnlockEnabled = false
    @AppStorage("autoTurnOffScreen") private var autoTurnOffScreen = true

    private var formattedCodec: String {
        switch videoCodecRaw.lowercased() {
        case "h265", "hevc":
            return "H.265"
        case "h264", "avc":
            return "H.264"
        default:
            return videoCodecRaw.uppercased()
        }
    }

    var body: some View {
        ZStack {
            LiquidGlassBackground()

            VStack(spacing: 0) {
                topToolbar

                ScrollView(showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 24) {
                        Text("remote")
                            .font(.system(size: 34, weight: .bold))
                            .tracking(-0.5)
                            .foregroundStyle(LiquidGlassPalette.primaryText)
                            .padding(.horizontal, 6)
                            .padding(.top, 4)

                        if !discovery.discoveredDevices.isEmpty {
                            VStack(alignment: .leading, spacing: 10) {
                                LiquidGlassSectionHeader("附近设备") {
                                    if discovery.isScanning {
                                        ProgressView()
                                            .scaleEffect(0.65)
                                            .tint(LiquidGlassPalette.accentCyan)
                                    }
                                }
                                VStack(spacing: 12) {
                                    ForEach(discovery.discoveredDevices) { device in
                                        deviceCard(device, isOnline: true, isSaved: false)
                                    }
                                }
                            }
                        }

                        VStack(alignment: .leading, spacing: 10) {
                            LiquidGlassSectionHeader("已保存")
                            if discovery.savedDevices.isEmpty {
                                emptySavedCard
                            } else {
                                VStack(spacing: 12) {
                                    ForEach(discovery.savedDevices) { device in
                                        let isOnline = discovery.isDeviceOnline(device)
                                        deviceCard(device, isOnline: isOnline, isSaved: true)
                                    }
                                }
                            }
                        }

                        VStack(alignment: .leading, spacing: 10) {
                            LiquidGlassSectionHeader("当前配置")
                            configCard
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.top, 8)
                    .padding(.bottom, 96)
                }
            }
        }
        .safeAreaInset(edge: .bottom) {
            bottomStatusPill
                .padding(.bottom, 12)
        }
        .preferredColorScheme(.dark)
        .onAppear {
            discovery.startScanning()
        }
        .sheet(isPresented: $showManualSheet) {
            manualConnectSheet
        }
        .sheet(isPresented: $showPairingSheet) {
            PairingSheet(discovery: discovery)
        }
        .sheet(isPresented: $showSettingsSheet) {
            SettingsSheet()
        }
        .sheet(isPresented: $showRecordingsSheet) {
            RecordingsLibraryView()
        }
        .fullScreenCover(item: $selectedDevice) { device in
            RemoteScreenView(
                device: device,
                viewModel: viewModel,
                onDismiss: {
                    viewModel.disconnect()
                    selectedDevice = nil
                }
            )
        }
    }

    private var topToolbar: some View {
        HStack {
            Button {
                if discovery.isScanning {
                    discovery.stopScanning()
                } else {
                    discovery.startScanning()
                }
            } label: {
                Image(systemName: discovery.isScanning ? "antenna.radiowaves.left.and.right" : "arrow.clockwise")
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(discovery.isScanning ? LiquidGlassPalette.accentCyan : LiquidGlassPalette.primaryText)
                    .frame(width: 40, height: 40)
                    .liquidGlassCircle()
            }
            .buttonStyle(LiquidGlassPressStyle())
            .accessibilityLabel(discovery.isScanning ? "停止扫描" : "重新扫描")

            Spacer()

            HStack(spacing: 22) {
                Button {
                    showPairingSheet = true
                } label: {
                    Image(systemName: "key")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(LiquidGlassPalette.primaryText)
                        .frame(width: 24, height: 24)
                }
                .accessibilityLabel("无线调试配对")

                Button {
                    showManualSheet = true
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 16, weight: .medium))
                        .foregroundStyle(LiquidGlassPalette.primaryText)
                        .frame(width: 24, height: 24)
                }
                .accessibilityLabel("手动添加设备")

                Button {
                    showRecordingsSheet = true
                } label: {
                    Image(systemName: "film.stack")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(LiquidGlassPalette.primaryText)
                        .frame(width: 24, height: 24)
                }
                .accessibilityLabel("录制记录")

                Button {
                    showSettingsSheet = true
                } label: {
                    Image(systemName: "gearshape")
                        .font(.system(size: 15.5, weight: .medium))
                        .foregroundStyle(LiquidGlassPalette.primaryText)
                        .frame(width: 24, height: 24)
                }
                .accessibilityLabel("偏好设置")
            }
            .padding(.horizontal, 16)
            .frame(height: 40)
            .liquidGlassCapsule()
        }
        .padding(.horizontal, 20)
        .padding(.top, 10)
        .padding(.bottom, 6)
    }

    private func connect(to device: DiscoveredDevice) {
        let target = discovery.resolveLatestEndpoint(for: device)
        discovery.saveDevice(target)
        selectedDevice = target
        let codec = ScrcpyVideoCodec(rawValue: videoCodecRaw) ?? .h265
        viewModel.connect(
            to: target,
            maxSize: maxResolution,
            bitRate: bitRateMbps * 1_000_000,
            maxFps: maxFps,
            videoCodec: codec,
            enableAudio: enableAudio
        )
    }

    private func deviceCard(_ device: DiscoveredDevice, isOnline: Bool, isSaved: Bool) -> some View {
        Button {
            connect(to: device)
        } label: {
            HStack(spacing: 14) {
                ZStack(alignment: .topTrailing) {
                    RoundedRectangle(cornerRadius: 15, style: .continuous)
                        .fill(.white.opacity(0.09))
                        .frame(width: 46, height: 46)
                        .overlay(
                            RoundedRectangle(cornerRadius: 15, style: .continuous)
                                .strokeBorder(
                                    LinearGradient(
                                        colors: [.white.opacity(0.28), .white.opacity(0.08)],
                                        startPoint: .topLeading,
                                        endPoint: .bottomTrailing
                                    ),
                                    lineWidth: 0.75
                                )
                        )
                        .overlay(
                            Image(systemName: "smartphone")
                                .font(.system(size: 20, weight: .medium))
                                .foregroundStyle(LiquidGlassPalette.primaryText.opacity(0.95))
                        )

                    Circle()
                        .fill(isOnline ? LiquidGlassPalette.emerald : LiquidGlassPalette.accentCyan.opacity(0.85))
                        .frame(width: 8, height: 8)
                        .shadow(
                            color: (isOnline ? LiquidGlassPalette.emerald : LiquidGlassPalette.accentCyan).opacity(0.85),
                            radius: 5
                        )
                        .offset(x: 2, y: -2)
                }

                VStack(alignment: .leading, spacing: 5) {
                    Text(device.name)
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(LiquidGlassPalette.primaryText)
                        .lineLimit(1)

                    HStack(spacing: 7) {
                        Text(device.addressDisplay)
                            .font(.system(size: 12.5, weight: .regular, design: .monospaced))
                            .foregroundStyle(LiquidGlassPalette.secondaryText)
                            .lineLimit(1)

                        if device.isTLS {
                            Text("无线调试")
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundStyle(LiquidGlassPalette.accentCyan)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2.5)
                                .background(LiquidGlassPalette.accentCyan.opacity(0.16), in: Capsule())
                                .overlay(
                                    Capsule()
                                        .strokeBorder(LiquidGlassPalette.accentCyan.opacity(0.32), lineWidth: 0.6)
                                )
                                .fixedSize()
                        }
                    }
                }

                Spacer(minLength: 6)

                Image(systemName: "chevron.right")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(LiquidGlassPalette.tertiaryText)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 14)
            .liquidGlassCard(cornerRadius: 24)
        }
        .buttonStyle(LiquidGlassPressStyle())
        .contextMenu {
            Button {
                connect(to: device)
            } label: {
                Label("立即连接", systemImage: "play.fill")
            }
            if isSaved {
                Button(role: .destructive) {
                    withAnimation(.spring(response: 0.28, dampingFraction: 0.85)) {
                        discovery.removeSavedDevice(device)
                    }
                } label: {
                    Label("移除设备", systemImage: "trash")
                }
            }
        }
    }

    private var emptySavedCard: some View {
        HStack(spacing: 14) {
            RoundedRectangle(cornerRadius: 15, style: .continuous)
                .fill(.white.opacity(0.08))
                .frame(width: 44, height: 44)
                .overlay(
                    RoundedRectangle(cornerRadius: 15, style: .continuous)
                        .strokeBorder(.white.opacity(0.18), lineWidth: 0.7)
                )
                .overlay(
                    Image(systemName: "iphone.and.arrow.forward")
                        .font(.system(size: 18, weight: .medium))
                        .foregroundStyle(LiquidGlassPalette.secondaryText)
                )

            Text("点击右上角 🔑 配对无线调试，或 + 手动添加设备")
                .font(.system(size: 13.5))
                .foregroundStyle(LiquidGlassPalette.secondaryText)
                .fixedSize(horizontal: false, vertical: true)

            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 15)
        .liquidGlassCard(cornerRadius: 24)
    }

    private var configCard: some View {
        Button {
            showSettingsSheet = true
        } label: {
            HStack(spacing: 14) {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(.white.opacity(0.08))
                    .frame(width: 42, height: 42)
                    .overlay(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .strokeBorder(.white.opacity(0.18), lineWidth: 0.7)
                    )
                    .overlay(
                        Image(systemName: "slider.horizontal.3")
                            .font(.system(size: 17, weight: .medium))
                            .foregroundStyle(LiquidGlassPalette.accentCyan)
                    )

                VStack(alignment: .leading, spacing: 4) {
                    Text("\(maxResolution == 0 ? "原画" : "\(maxResolution)p") · \(maxFps) FPS · \(formattedCodec) · \(bitRateMbps)M")
                        .font(.system(size: 14.5, weight: .semibold))
                        .foregroundStyle(LiquidGlassPalette.primaryText)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)

                    Text("\(autoTurnOffScreen ? "自动熄屏" : "保持亮屏") · \(autoUnlockEnabled ? "自动解锁" : "手动解锁")\(enableAudio ? " · 声音传输" : "")")
                        .font(.system(size: 12.5))
                        .foregroundStyle(LiquidGlassPalette.secondaryText)
                        .lineLimit(1)
                }

                Spacer(minLength: 6)

                Image(systemName: "chevron.right")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(LiquidGlassPalette.tertiaryText)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 14)
            .liquidGlassCard(cornerRadius: 24)
        }
        .buttonStyle(LiquidGlassPressStyle())
    }

    private var bottomStatusPill: some View {
        Button {
            if discovery.isScanning {
                discovery.stopScanning()
            } else {
                discovery.startScanning()
            }
        } label: {
            HStack(spacing: 8) {
                Circle()
                    .fill(discovery.isScanning ? LiquidGlassPalette.accentCyan : LiquidGlassPalette.tertiaryText)
                    .frame(width: 7, height: 7)
                    .shadow(
                        color: discovery.isScanning ? LiquidGlassPalette.accentCyan.opacity(0.85) : .clear,
                        radius: 5
                    )
                Text(discovery.isScanning ? "局域网自动发现中" : "点击扫描局域网")
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(LiquidGlassPalette.primaryText.opacity(0.86))
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 9)
            .liquidGlassCapsule()
        }
        .buttonStyle(LiquidGlassPressStyle())
    }

    private var manualConnectSheet: some View {
        ZStack {
            LiquidGlassBackground()

            VStack(spacing: 0) {
                LiquidGlassSheetHeader(
                    title: "手动添加设备",
                    leadingTitle: "取消",
                    leadingAction: { showManualSheet = false },
                    trailingTitle: "连接",
                    trailingDisabled: manualHost.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                    trailingProminent: true,
                    trailingAction: {
                        let host = manualHost.trimmingCharacters(in: .whitespacesAndNewlines)
                        let port = UInt16(manualPort.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 5555
                        let name = manualName.trimmingCharacters(in: .whitespacesAndNewlines)
                        let dev = DiscoveredDevice(
                            name: name.isEmpty ? host : name,
                            host: host,
                            port: port,
                            isManual: true
                        )
                        showManualSheet = false
                        connect(to: dev)
                    }
                )

                ScrollView(showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 10) {
                        LiquidGlassSectionHeader("设备地址")

                        VStack(spacing: 0) {
                            LiquidGlassInputRow("IP 地址") {
                                TextField("", text: $manualHost, prompt: Text("192.168.5.169").foregroundColor(.white.opacity(0.32)))
                                    .keyboardType(.decimalPad)
                                    .autocorrectionDisabled()
                                    .textInputAutocapitalization(.never)
                            }
                            LiquidGlassDivider().padding(.leading, 16)
                            LiquidGlassInputRow("端口") {
                                TextField("", text: $manualPort, prompt: Text("默认 5555").foregroundColor(.white.opacity(0.32)))
                                    .keyboardType(.numberPad)
                            }
                            LiquidGlassDivider().padding(.leading, 16)
                            LiquidGlassInputRow("备注名称") {
                                TextField("", text: $manualName, prompt: Text("可选").foregroundColor(.white.opacity(0.32)))
                            }
                        }
                        .liquidGlassCard(cornerRadius: 24)

                        Text("支持传统 TCP/IP 5555 端口或已配对的无线调试端口。")
                            .font(.system(size: 12))
                            .foregroundStyle(LiquidGlassPalette.secondaryText)
                            .padding(.horizontal, 8)
                            .padding(.top, 2)
                    }
                    .padding(.horizontal, 18)
                    .padding(.top, 8)
                    .padding(.bottom, 32)
                }
            }
        }
        .preferredColorScheme(.dark)
    }
}
