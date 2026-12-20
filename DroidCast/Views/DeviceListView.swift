import SwiftUI
import DroidCastCore

struct DeviceListView: View {
    @StateObject private var discovery = LANDiscoveryService()
    @StateObject private var viewModel = RemoteControlViewModel()

    @State private var selectedDevice: DiscoveredDevice?
    @State private var showManualSheet = false
    @State private var showPairingSheet = false
    @State private var showSettingsSheet = false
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

    var body: some View {
        NavigationStack {
            List {
                if !discovery.discoveredDevices.isEmpty {
                    Section {
                        ForEach(discovery.discoveredDevices) { device in
                            deviceRow(device)
                        }
                    } header: {
                        HStack(spacing: 6) {
                            Text("附近设备")
                            if discovery.isScanning {
                                ProgressView()
                                    .scaleEffect(0.65)
                            }
                        }
                    }
                }

                Section("已保存") {
                    if discovery.savedDevices.isEmpty {
                        HStack(spacing: 12) {
                            Image(systemName: "iphone.and.arrow.forward")
                                .font(.title3)
                                .foregroundStyle(.secondary)
                            Text("点击右上角 🔑 配对无线调试，或 + 手动添加设备")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 6)
                    } else {
                        ForEach(discovery.savedDevices) { device in
                            deviceRow(device)
                        }
                        .onDelete(perform: discovery.removeSavedDevice)
                    }
                }

                Section("当前配置") {
                    Button {
                        showSettingsSheet = true
                    } label: {
                        HStack {
                            Label {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text("\(maxResolution == 0 ? "原画" : "\(maxResolution)p") · \(maxFps) FPS · \(videoCodecRaw.uppercased()) · \(bitRateMbps)M")
                                        .font(.subheadline.weight(.medium))
                                        .foregroundStyle(.primary)
                                    Text("\(autoTurnOffScreen ? "自动熄屏" : "保持亮屏") · \(autoUnlockEnabled ? "自动解锁" : "手动解锁")")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            } icon: {
                                Image(systemName: "slider.horizontal.3")
                                    .foregroundStyle(Color.accentColor)
                            }
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.tertiary)
                        }
                        .padding(.vertical, 2)
                    }
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("remote")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        if discovery.isScanning {
                            discovery.stopScanning()
                        } else {
                            discovery.startScanning()
                        }
                    } label: {
                        Image(systemName: discovery.isScanning ? "antenna.radiowaves.left.and.right" : "arrow.clockwise")
                            .symbolRenderingMode(.hierarchical)
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    HStack(spacing: 14) {
                        Button {
                            showPairingSheet = true
                        } label: {
                            Image(systemName: "key")
                        }
                        Button {
                            showManualSheet = true
                        } label: {
                            Image(systemName: "plus")
                        }
                        Button {
                            showSettingsSheet = true
                        } label: {
                            Image(systemName: "gearshape")
                        }
                    }
                }
            }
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
    }

    private func deviceRow(_ device: DiscoveredDevice) -> some View {
        Button {
            discovery.saveDevice(device)
            selectedDevice = device
            let codec = ScrcpyVideoCodec(rawValue: videoCodecRaw) ?? .h265
            viewModel.connect(to: device, maxSize: maxResolution, bitRate: bitRateMbps * 1_000_000, maxFps: maxFps, videoCodec: codec, enableAudio: enableAudio)
        } label: {
            HStack(spacing: 14) {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color.accentColor.opacity(0.12))
                    .frame(width: 40, height: 40)
                    .overlay(
                        Image(systemName: "smartphone")
                            .font(.system(size: 18, weight: .medium))
                            .foregroundStyle(Color.accentColor)
                    )

                VStack(alignment: .leading, spacing: 3) {
                    Text(device.name)
                        .font(.body.weight(.medium))
                        .foregroundStyle(.primary)
                    HStack(spacing: 6) {
                        Text(device.addressDisplay)
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                        if device.isTLS {
                            Text("无线调试")
                                .font(.caption2.weight(.medium))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.accentColor.opacity(0.12), in: Capsule())
                                .foregroundStyle(Color.accentColor)
                        }
                    }
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
            .padding(.vertical, 3)
        }
    }

    private var manualConnectSheet: some View {
        NavigationStack {
            Form {
                Section("设备地址") {
                    TextField("IP 地址 (例如 192.168.5.169)", text: $manualHost)
                        .keyboardType(.decimalPad)
                        .autocorrectionDisabled()
                    TextField("端口 (默认 5555)", text: $manualPort)
                        .keyboardType(.numberPad)
                    TextField("备注名称 (可选)", text: $manualName)
                }
            }
            .navigationTitle("手动添加设备")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { showManualSheet = false }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("连接") {
                        let host = manualHost.trimmingCharacters(in: .whitespacesAndNewlines)
                        let port = UInt16(manualPort.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 5555
                        let name = manualName.trimmingCharacters(in: .whitespacesAndNewlines)
                        let dev = DiscoveredDevice(
                            name: name.isEmpty ? host : name,
                            host: host,
                            port: port,
                            isManual: true
                        )
                        discovery.saveDevice(dev)
                        showManualSheet = false
                        selectedDevice = dev
                        let codec = ScrcpyVideoCodec(rawValue: videoCodecRaw) ?? .h265
                        viewModel.connect(to: dev, maxSize: maxResolution, bitRate: bitRateMbps * 1_000_000, maxFps: maxFps, videoCodec: codec, enableAudio: enableAudio)
                    }
                    .disabled(manualHost.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
    }
}
