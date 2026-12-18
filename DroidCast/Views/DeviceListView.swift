import SwiftUI
import DroidCastCore

struct DeviceListView: View {
    @StateObject private var discovery = LANDiscoveryService()
    @StateObject private var viewModel = RemoteControlViewModel()

    @State private var selectedDevice: DiscoveredDevice?
    @State private var showManualSheet = false
    @State private var showPairingSheet = false
    @State private var manualHost = ""
    @State private var manualPort = "5555"
    @State private var manualName = ""
    @State private var maxResolution = 1280
    @State private var bitRateMbps = 4

    var body: some View {
        NavigationStack {
            List {
                if !discovery.discoveredDevices.isEmpty {
                    Section("局域网发现的设备") {
                        ForEach(discovery.discoveredDevices) { device in
                            deviceRow(device)
                        }
                    }
                }

                Section {
                    if discovery.savedDevices.isEmpty {
                        Text("暂无已保存设备，请点击右上角 + 手动输入 IP")
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(discovery.savedDevices) { device in
                            deviceRow(device)
                        }
                        .onDelete(perform: discovery.removeSavedDevice)
                    }
                } header: {
                    Text("已保存设备")
                }

                Section("画质设置") {
                    Picker("最大分辨率", selection: $maxResolution) {
                        Text("720p (低延迟)").tag(720)
                        Text("1280p (推荐)").tag(1280)
                        Text("1920p (高清)").tag(1920)
                    }
                    Picker("码率", selection: $bitRateMbps) {
                        Text("2 Mbps").tag(2)
                        Text("4 Mbps (推荐)").tag(4)
                        Text("8 Mbps").tag(8)
                    }
                }

                Section("Android 开启无线调试指南") {
                    VStack(alignment: .leading, spacing: 6) {
                        Label("1. 在 Android 手机开启「开发者选项」→「无线调试」", systemImage: "1.circle")
                        Label("2. 首次使用请点击右上角「配对」，在手机点「使用配对码配对设备」并输入 6 位配对码", systemImage: "2.circle")
                        Label("3. 配对完成后，直接点击上方发现的设备即可投屏控制", systemImage: "3.circle")
                    }
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 4)
                }
            }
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
                        HStack(spacing: 4) {
                            Image(systemName: discovery.isScanning ? "antenna.radiowaves.left.and.right" : "arrow.clockwise")
                            if discovery.isScanning {
                                ProgressView()
                                    .scaleEffect(0.7)
                            }
                        }
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    HStack(spacing: 14) {
                        Button {
                            showPairingSheet = true
                        } label: {
                            Label("配对", systemImage: "key.fill")
                        }
                        Button {
                            showManualSheet = true
                        } label: {
                            Image(systemName: "plus")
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
            viewModel.connect(to: device, maxSize: maxResolution, bitRate: bitRateMbps * 1_000_000)
        } label: {
            HStack(spacing: 12) {
                Image(systemName: "smartphone")
                    .font(.title2)
                    .foregroundStyle(Color.accentColor)
                    .frame(width: 32)
                VStack(alignment: .leading, spacing: 2) {
                    Text(device.name)
                        .font(.headline)
                        .foregroundStyle(.primary)
                    HStack(spacing: 6) {
                        Text(device.addressDisplay)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        if device.isTLS {
                            Text("TLS 无线调试")
                                .font(.caption2)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.accentColor.opacity(0.15), in: Capsule())
                                .foregroundStyle(Color.accentColor)
                        }
                    }
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
            .padding(.vertical, 4)
        }
    }

    private var manualConnectSheet: some View {
        NavigationStack {
            Form {
                Section("设备地址") {
                    TextField("IP 地址 (例如 192.168.1.105)", text: $manualHost)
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
                        viewModel.connect(to: dev, maxSize: maxResolution, bitRate: bitRateMbps * 1_000_000)
                    }
                    .disabled(manualHost.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
    }
}
