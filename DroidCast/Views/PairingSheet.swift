import SwiftUI
import DroidCastCore

struct PairingSheet: View {
    @ObservedObject var discovery: LANDiscoveryService
    @Environment(\.dismiss) private var dismiss

    @State private var host = ""
    @State private var port = ""
    @State private var pairingCode = ""
    @State private var isPairing = false
    @State private var statusMessage: String?
    @State private var errorMessage: String?
    @State private var pairedSuccessGUID: String?

    var body: some View {
        NavigationStack {
            Form {
                if !discovery.pairingDevices.isEmpty {
                    Section("自动发现的配对服务（点击填入）") {
                        ForEach(discovery.pairingDevices) { dev in
                            Button {
                                host = dev.host
                                port = String(dev.port)
                            } label: {
                                HStack {
                                    Image(systemName: "key.radiowaves.forward")
                                        .foregroundStyle(Color.accentColor)
                                    VStack(alignment: .leading) {
                                        Text(dev.name)
                                            .foregroundStyle(.primary)
                                        Text(dev.addressDisplay)
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    if host == dev.host && port == String(dev.port) {
                                        Image(systemName: "checkmark.circle.fill")
                                            .foregroundStyle(.green)
                                    }
                                }
                            }
                        }
                    }
                }

                Section("输入无线调试配对信息") {
                    TextField("IP 地址（例如 192.168.5.169）", text: $host)
                        .keyboardType(.decimalPad)
                        .autocorrectionDisabled()
                    TextField("配对端口（手机配对弹窗上的 5 位端口）", text: $port)
                        .keyboardType(.numberPad)
                    TextField("6 位 WLAN 配对码", text: $pairingCode)
                        .keyboardType(.numberPad)
                }

                Section {
                    Button {
                        startPairing()
                    } label: {
                        HStack {
                            Spacer()
                            if isPairing {
                                ProgressView()
                                    .padding(.trailing, 6)
                            }
                            Text(isPairing ? "正在配对…" : "开始配对")
                                .fontWeight(.semibold)
                            Spacer()
                        }
                    }
                    .disabled(isPairing || host.trimmingCharacters(in: .whitespaces).isEmpty || port.trimmingCharacters(in: .whitespaces).isEmpty || pairingCode.trimmingCharacters(in: .whitespaces).isEmpty)
                }

                if let statusMessage {
                    Section("状态") {
                        Text(statusMessage)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }

                if let errorMessage {
                    Section("配对失败") {
                        Text(errorMessage)
                            .font(.footnote)
                            .foregroundStyle(.red)
                    }
                }

                if let guid = pairedSuccessGUID {
                    Section("配对成功") {
                        Label("已配对设备：\(guid)", systemImage: "checkmark.seal.fill")
                            .foregroundStyle(.green)
                        Text("现在返回主界面，点击「局域网发现的设备」中的连接端口即可直接投屏控制。")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }

                Section("操作步骤") {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("1. 打开 Android「设置 → 开发者选项 → 无线调试」")
                        Text("2. 点击「使用配对码配对设备」，手机会弹出 6 位配对码和 IP:端口")
                        Text("3. 注意：配对端口（临时）与主界面的连接端口（如 42737）不同，请填写弹窗上的端口")
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("无线调试配对")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
            .onAppear {
                if host.isEmpty, let first = discovery.pairingDevices.first {
                    host = first.host
                    port = String(first.port)
                }
            }
        }
    }

    private func startPairing() {
        let cleanHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let cleanPort = UInt16(port.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            errorMessage = "端口号无效"
            return
        }
        let cleanCode = pairingCode.trimmingCharacters(in: .whitespacesAndNewlines)

        isPairing = true
        errorMessage = nil
        pairedSuccessGUID = nil
        statusMessage = "准备配对…"

        Task {
            do {
                let keyPair = try ADBKeyPair.loadOrCreate(useKeychain: true)
                let guid = try await ADBPairingClient.pair(
                    host: cleanHost,
                    port: cleanPort,
                    pairingCode: cleanCode,
                    keyPair: keyPair
                ) { msg in
                    Task { @MainActor in
                        self.statusMessage = msg
                    }
                }
                await MainActor.run {
                    self.isPairing = false
                    self.pairedSuccessGUID = guid
                    self.discovery.startScanning()
                }
            } catch {
                await MainActor.run {
                    self.isPairing = false
                    self.errorMessage = error.localizedDescription
                }
            }
        }
    }
}
