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

    private var isPairDisabled: Bool {
        isPairing ||
        host.trimmingCharacters(in: .whitespaces).isEmpty ||
        port.trimmingCharacters(in: .whitespaces).isEmpty ||
        pairingCode.trimmingCharacters(in: .whitespaces).isEmpty
    }

    var body: some View {
        ZStack {
            LiquidGlassBackground()

            VStack(spacing: 0) {
                LiquidGlassSheetHeader(
                    title: "无线调试配对",
                    leadingTitle: "关闭",
                    leadingAction: { dismiss() }
                )

                ScrollView(showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 20) {
                        if !discovery.pairingDevices.isEmpty {
                            VStack(alignment: .leading, spacing: 10) {
                                LiquidGlassSectionHeader("自动发现的配对服务（点击填入）")
                                VStack(spacing: 0) {
                                    ForEach(Array(discovery.pairingDevices.enumerated()), id: \.element.id) { idx, dev in
                                        if idx > 0 {
                                            LiquidGlassDivider().padding(.leading, 56)
                                        }
                                        Button {
                                            host = dev.host
                                            port = String(dev.port)
                                        } label: {
                                            HStack(spacing: 12) {
                                                Image(systemName: "key.radiowaves.forward")
                                                    .font(.system(size: 16, weight: .medium))
                                                    .foregroundStyle(LiquidGlassPalette.accentCyan)
                                                    .frame(width: 30)
                                                VStack(alignment: .leading, spacing: 3) {
                                                    Text(dev.name)
                                                        .font(.system(size: 15, weight: .medium))
                                                        .foregroundStyle(LiquidGlassPalette.primaryText)
                                                    Text(dev.addressDisplay)
                                                        .font(.system(size: 12, design: .monospaced))
                                                        .foregroundStyle(LiquidGlassPalette.secondaryText)
                                                }
                                                Spacer()
                                                if host == dev.host && port == String(dev.port) {
                                                    Image(systemName: "checkmark.circle.fill")
                                                        .foregroundStyle(LiquidGlassPalette.emerald)
                                                }
                                            }
                                            .padding(.horizontal, 16)
                                            .padding(.vertical, 13)
                                            .contentShape(Rectangle())
                                        }
                                    }
                                }
                                .liquidGlassCard(cornerRadius: 24)
                            }
                        }

                        VStack(alignment: .leading, spacing: 10) {
                            LiquidGlassSectionHeader("输入无线调试配对信息")
                            VStack(spacing: 0) {
                                LiquidGlassInputRow("IP 地址") {
                                    TextField("", text: $host, prompt: Text("192.168.5.169").foregroundColor(.white.opacity(0.32)))
                                        .keyboardType(.decimalPad)
                                        .autocorrectionDisabled()
                                        .textInputAutocapitalization(.never)
                                }
                                LiquidGlassDivider().padding(.leading, 16)
                                LiquidGlassInputRow("配对端口") {
                                    TextField("", text: $port, prompt: Text("弹窗上的 5 位端口").foregroundColor(.white.opacity(0.32)))
                                        .keyboardType(.numberPad)
                                }
                                LiquidGlassDivider().padding(.leading, 16)
                                LiquidGlassInputRow("配对码") {
                                    TextField("", text: $pairingCode, prompt: Text("6 位 WLAN 配对码").foregroundColor(.white.opacity(0.32)))
                                        .keyboardType(.numberPad)
                                }
                            }
                            .liquidGlassCard(cornerRadius: 24)
                        }

                        Button {
                            startPairing()
                        } label: {
                            HStack(spacing: 8) {
                                if isPairing {
                                    ProgressView()
                                        .tint(.white)
                                        .scaleEffect(0.85)
                                }
                                Text(isPairing ? "正在配对…" : "开始配对")
                                    .font(.system(size: 16, weight: .semibold))
                            }
                            .foregroundStyle(isPairDisabled ? LiquidGlassPalette.tertiaryText : LiquidGlassPalette.primaryText)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 14)
                            .liquidGlassCapsule(prominent: !isPairDisabled)
                        }
                        .buttonStyle(LiquidGlassPressStyle())
                        .disabled(isPairDisabled)

                        if let statusMessage {
                            VStack(alignment: .leading, spacing: 6) {
                                LiquidGlassSectionHeader("状态")
                                HStack(spacing: 10) {
                                    if isPairing {
                                        ProgressView()
                                            .scaleEffect(0.75)
                                            .tint(LiquidGlassPalette.accentCyan)
                                    }
                                    Text(statusMessage)
                                        .font(.system(size: 13.5))
                                        .foregroundStyle(LiquidGlassPalette.secondaryText)
                                    Spacer(minLength: 0)
                                }
                                .padding(15)
                                .liquidGlassCard(cornerRadius: 20)
                            }
                        }

                        if let errorMessage {
                            VStack(alignment: .leading, spacing: 6) {
                                LiquidGlassSectionHeader("配对失败")
                                Text(errorMessage)
                                    .font(.system(size: 13.5))
                                    .foregroundStyle(LiquidGlassPalette.danger)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(15)
                                    .liquidGlassCard(cornerRadius: 20)
                            }
                        }

                        if let guid = pairedSuccessGUID {
                            VStack(alignment: .leading, spacing: 6) {
                                LiquidGlassSectionHeader("配对成功")
                                VStack(alignment: .leading, spacing: 8) {
                                    Label("已配对设备：\(guid)", systemImage: "checkmark.seal.fill")
                                        .font(.system(size: 14.5, weight: .semibold))
                                        .foregroundStyle(LiquidGlassPalette.emerald)
                                    Text("现在返回主界面，点击「附近设备」中的连接端口即可直接投屏控制。")
                                        .font(.system(size: 13))
                                        .foregroundStyle(LiquidGlassPalette.secondaryText)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(15)
                                .liquidGlassCard(cornerRadius: 20)
                            }
                        }

                        VStack(alignment: .leading, spacing: 8) {
                            LiquidGlassSectionHeader("操作步骤")
                            VStack(alignment: .leading, spacing: 8) {
                                Text("1. 打开 Android「设置 → 开发者选项 → 无线调试」")
                                Text("2. 点击「使用配对码配对设备」，手机会弹出 6 位配对码和 IP:端口")
                                Text("3. 注意：配对端口（临时）与主界面的连接端口（如 42737）不同，请填写弹窗上的端口")
                            }
                            .font(.system(size: 12.5))
                            .foregroundStyle(LiquidGlassPalette.secondaryText)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(16)
                            .liquidGlassCard(cornerRadius: 24)
                        }
                    }
                    .padding(.horizontal, 18)
                    .padding(.top, 8)
                    .padding(.bottom, 36)
                }
            }
        }
        .preferredColorScheme(.dark)
        .onAppear {
            if host.isEmpty, let first = discovery.pairingDevices.first {
                host = first.host
                port = String(first.port)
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
