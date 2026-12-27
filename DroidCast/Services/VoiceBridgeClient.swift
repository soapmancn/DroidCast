import Foundation
import Network
import AVFoundation
import os

/// Standard IMA/DVI-ADPCM codec (byte-for-byte identical to Firmware/esp32-hfp-bridge/src/main.c).
/// Block format: [sample0_lo, sample0_hi, step_index, odd_flag] + low-nibble-first 4-bit codes.
final class IMAADPCMCodec {
    private static let indexTable: [Int] = [
        -1, -1, -1, -1, 2, 4, 6, 8,
        -1, -1, -1, -1, 2, 4, 6, 8
    ]

    private static let stepTable: [Int] = [
            7,     8,     9,    10,    11,    12,    13,    14,    16,    17,
           19,    21,    23,    25,    28,    31,    34,    37,    41,    45,
           50,    55,    60,    66,    73,    80,    88,    97,   107,   118,
          130,   143,   157,   173,   190,   209,   230,   253,   279,   307,
          337,   371,   408,   449,   494,   544,   598,   658,   724,   796,
          876,   963,  1060,  1166,  1282,  1411,  1552,  1707,  1878,  2066,
         2272,  2499,  2749,  3024,  3327,  3660,  4026,  4428,  4871,  5358,
         5894,  6484,  7132,  7845,  8630,  9493, 10442, 11487, 12635, 13899,
        15289, 16818, 18500, 20350, 22385, 24623, 27086, 29794, 32767
    ]

    private var encoderStepIndex: Int = 0

    func resetEncoder() {
        encoderStepIndex = 0
    }

    func encode(pcm16LE: [Int16]) -> Data {
        guard !pcm16LE.isEmpty else { return Data() }
        var pred = Int(pcm16LE[0])
        var idx = max(0, min(88, encoderStepIndex))
        let nibbles = pcm16LE.count - 1

        var out = Data(capacity: 4 + (nibbles + 1) / 2)
        out.append(UInt8(truncatingIfNeeded: pred))
        out.append(UInt8(truncatingIfNeeded: pred >> 8))
        out.append(UInt8(idx))
        out.append(UInt8(nibbles & 1))

        var pending: UInt8 = 0
        for i in 1..<pcm16LE.count {
            var diff = Int(pcm16LE[i]) - pred
            var code: UInt8 = 0
            if diff < 0 {
                code = 8
                diff = -diff
            }
            var step = Self.stepTable[idx]
            var vpdiff = step >> 3
            if diff >= step {
                code |= 4
                diff -= step
                vpdiff += step
            }
            step >>= 1
            if diff >= step {
                code |= 2
                diff -= step
                vpdiff += step
            }
            step >>= 1
            if diff >= step {
                code |= 1
                vpdiff += step
            }
            if (code & 8) != 0 {
                pred -= vpdiff
            } else {
                pred += vpdiff
            }
            if pred > 32767 { pred = 32767 }
            if pred < -32768 { pred = -32768 }

            idx += Self.indexTable[Int(code)]
            if idx < 0 { idx = 0 }
            if idx > 88 { idx = 88 }

            if ((i - 1) & 1) == 0 {
                pending = code & 0x0F
            } else {
                out.append(pending | ((code & 0x0F) << 4))
            }
        }
        if (nibbles & 1) != 0 {
            out.append(pending)
        }

        encoderStepIndex = idx
        return out
    }

    static func decode(block: UnsafeRawBufferPointer) -> [Float] {
        guard block.count >= 4 else { return [] }
        let lo = UInt16(block[0])
        let hi = UInt16(block[1])
        var pred = Int(Int16(bitPattern: lo | (hi << 8)))
        var idx = min(88, Int(block[2]))
        let oddFlag = Int(block[3] & 1)

        let dataBytes = block.count - 4
        let nibbles = dataBytes * 2 > oddFlag ? dataBytes * 2 - oddFlag : 0
        let sampleCount = 1 + nibbles
        var out = [Float](repeating: 0, count: sampleCount)
        let scale: Float = 1.0 / 32768.0
        out[0] = Float(pred) * scale

        for k in 0..<nibbles {
            let byte = block[4 + (k >> 1)]
            let code = (k & 1) != 0 ? Int((byte >> 4) & 0x0F) : Int(byte & 0x0F)

            let step = Self.stepTable[idx]
            var vpdiff = step >> 3
            if (code & 4) != 0 { vpdiff += step }
            if (code & 2) != 0 { vpdiff += (step >> 1) }
            if (code & 1) != 0 { vpdiff += (step >> 2) }

            if (code & 8) != 0 {
                pred -= vpdiff
            } else {
                pred += vpdiff
            }
            if pred > 32767 { pred = 32767 }
            if pred < -32768 { pred = -32768 }

            idx += Self.indexTable[code]
            if idx < 0 { idx = 0 }
            if idx > 88 { idx = 88 }

            out[k + 1] = Float(pred) * scale
        }
        return out
    }
}

/// Real-time UDP audio transport running 100% off @MainActor on `networkQueue`.
/// Handles 4:1 IMA-ADPCM encoding/decoding, sequence filtering, and 2s HELLO keepalives.
private final class VoiceUDPTransport {
    private let queue: DispatchQueue
    private let jitterBuffer: DownlinkJitterBuffer
    private let adpcm = IMAADPCMCodec()

    private var connection: NWConnection?
    private var tcpConnection: NWConnection?
    private var keepaliveTimer: DispatchSourceTimer?
    private var txSeq: UInt16 = 0
    private var lastRxSeq: UInt16 = 0
    private var hasRxSeq = false
    private var active = false
    private var micMuted = false
    private var isVoiceActive = false
    private var isUSBMode = false

    private static let udpPort: UInt16 = 27190
    private static let typeDownlink: UInt8 = 0x01
    private static let typeUplink: UInt8 = 0x02
    private static let typeHello: UInt8 = 0x05

    var onAudioPacketWhileInactive: ((Double) -> Void)?

    init(queue: DispatchQueue, jitterBuffer: DownlinkJitterBuffer) {
        self.queue = queue
        self.jitterBuffer = jitterBuffer
    }

    func setUSBMode(_ isUSB: Bool) {
        queue.async { [weak self] in
            self?.isUSBMode = isUSB
        }
    }

    func setMicMuted(_ muted: Bool) {
        queue.async { [weak self] in
            self?.micMuted = muted
            if muted {
                self?.adpcm.resetEncoder()
            }
        }
    }

    func setVoiceActive(_ isActive: Bool) {
        queue.async { [weak self] in
            self?.isVoiceActive = isActive
            if isActive {
                self?.adpcm.resetEncoder()
            }
        }
    }

    func start(host: String) {
        queue.async { [weak self] in
            self?.startLocked(host: host)
        }
    }

    func stop() {
        queue.async { [weak self] in
            self?.stopLocked()
        }
    }

    func setTCPConnection(_ conn: NWConnection?) {
        queue.async { [weak self] in
            self?.tcpConnection = conn
        }
    }

    func sendTCPCommand(_ code: UInt8) {
        queue.async { [weak self] in
            guard let self, let tcp = self.tcpConnection else { return }
            let fType: UInt8 = 0x04
            let fFlags: UInt8 = 0x00
            let lenLo: UInt8 = 1
            let lenHi: UInt8 = 0
            let csum = fType ^ fFlags ^ lenLo ^ lenHi ^ code
            let frame = Data([0xAA, 0x55, fType, fFlags, lenLo, lenHi, code, csum])
            tcp.send(content: frame, completion: .contentProcessed { _ in })
        }
    }

    func sendUplinkSamples(_ samples: [Int16], sampleRate: Double) {
        queue.async { [weak self] in
            guard let self, self.isVoiceActive, !self.micMuted, let tcp = self.tcpConnection else { return }
            let encoded = self.adpcm.encode(pcm16LE: samples)
            guard !encoded.isEmpty, encoded.count <= 2048 else { return }

            let fType: UInt8 = Self.typeUplink
            let rateFlag: UInt8 = sampleRate >= 40_000 ? 0x04 : (sampleRate >= 12_000 ? 0x01 : 0x00)
            let fFlags: UInt8 = 0x02 | rateFlag // bit1=ADPCM, bit0=16kHz, bit2=48kHz
            let lenLo = UInt8(encoded.count & 0xFF)
            let lenHi = UInt8((encoded.count >> 8) & 0xFF)

            var csum: UInt8 = fType ^ fFlags ^ lenLo ^ lenHi
            encoded.withUnsafeBytes { raw in
                for b in raw {
                    csum ^= b
                }
            }

            var frame = Data(capacity: 7 + encoded.count)
            frame.append(0xAA)
            frame.append(0x55)
            frame.append(fType)
            frame.append(fFlags)
            frame.append(lenLo)
            frame.append(lenHi)
            frame.append(encoded)
            frame.append(csum)

            tcp.send(content: frame, completion: .contentProcessed { _ in })
        }
    }

    private func startLocked(host: String) {
        stopLocked()
        guard let port = NWEndpoint.Port(rawValue: Self.udpPort) else { return }
        let params = NWParameters.udp
        if let ipOpts = params.defaultProtocolStack.internetProtocol as? NWProtocolIP.Options {
            ipOpts.version = .v4
        }

        let conn = NWConnection(host: NWEndpoint.Host(host), port: port, using: params)
        connection = conn
        active = true
        hasRxSeq = false
        txSeq = 0
        adpcm.resetEncoder()

        conn.stateUpdateHandler = { [weak self] state in
            guard let self, self.connection === conn else { return }
            if case .ready = state {
                self.sendHelloLocked()
                self.startKeepaliveLocked()
                self.receiveLoopLocked(on: conn)
            }
        }
        conn.start(queue: queue)
    }

    private func stopLocked() {
        active = false
        keepaliveTimer?.cancel()
        keepaliveTimer = nil
        connection?.cancel()
        connection = nil
        hasRxSeq = false
    }

    private func sendHelloLocked() {
        guard active, let conn = connection else { return }
        let seq = txSeq
        txSeq &+= 1
        let pkt = Data([0xAA, 0x55, Self.typeHello, 0, UInt8(seq & 0xFF), UInt8((seq >> 8) & 0xFF)])
        conn.send(content: pkt, completion: .contentProcessed { _ in })
    }

    private func startKeepaliveLocked() {
        keepaliveTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 2.0, repeating: 2.0)
        timer.setEventHandler { [weak self] in
            self?.sendHelloLocked()
        }
        timer.resume()
        keepaliveTimer = timer
    }

    private func receiveLoopLocked(on conn: NWConnection) {
        conn.receiveMessage { [weak self] data, _, _, error in
            guard let self, self.connection === conn, self.active else { return }
            if let data, data.count > 10 {
                self.handlePacketLocked(data)
            }
            if error != nil {
                return
            }
            self.receiveLoopLocked(on: conn)
        }
    }

    private func handlePacketLocked(_ data: Data) {
        data.withUnsafeBytes { raw in
            guard raw.count > 10, raw[0] == 0xAA, raw[1] == 0x55 else { return }
            let type = raw[2]
            guard type == Self.typeDownlink else { return }

            let flags = raw[3]
            let seq = UInt16(raw[4]) | (UInt16(raw[5]) << 8)
            if hasRxSeq {
                let delta = Int16(bitPattern: seq &- lastRxSeq)
                // Drop stale out-of-order packets while tolerating ESP32 reboot wrap
                if delta <= 0 && delta > -100 {
                    return
                }
            }
            hasRxSeq = true
            lastRxSeq = seq

            let sampleRate: Double = (flags & 0x02) != 0 ? 48_000 : ((flags & 0x01) != 0 ? 16_000 : 8_000)
            if !isVoiceActive {
                if !isUSBMode {
                    onAudioPacketWhileInactive?(sampleRate)
                }
                return
            }

            let payloadSlice = UnsafeRawBufferPointer(rebasing: raw[6...])
            let floatSamples = IMAADPCMCodec.decode(block: payloadSlice)
            if !floatSamples.isEmpty {
                jitterBuffer.pushFloatSamples(floatSamples, inputSampleRate: sampleRate)
            }
        }
    }
}

/// Connects directly over LAN to the standalone ESP32-WROVER HFP gateway (_droidcast-voice._tcp):
/// - TCP :27189 for reliable status JSON & call control commands (answer/hangup)
/// - UDP :27190 for low-latency 4:1 IMA-ADPCM voice audio running 100% off @MainActor
@MainActor
final class VoiceBridgeClient: ObservableObject {
    enum BridgeMode: String {
        case bluetooth = "bt"
        case usb = "usb"
    }

    @Published private(set) var bridgeConnected = false
    @Published private(set) var bridgeMode: BridgeMode = .bluetooth
    @Published private(set) var btConnected = false
    @Published private(set) var usbMounted = false
    @Published private(set) var usbMicActive = false
    @Published private(set) var usbSpkActive = false
    @Published private(set) var audioSampleRate: Double = 0
    @Published private(set) var callActive = false
    /// 0 = idle, 1 = incoming, 2 = outgoing dialing, 3 = alerting
    @Published private(set) var callSetupState: Int = 0
    @Published private(set) var callerNumber: String = ""
    @Published private(set) var isVoiceSessionActive = false
    @Published var isMicMuted = false

    var onVoiceAudioActiveChanged: ((Bool) -> Void)?

    private let networkQueue = DispatchQueue(label: "com.droidcast.voicebridge.net", qos: .userInteractive)
    private let jitterBuffer = DownlinkJitterBuffer()
    private let audioController: VoiceAudioEngineController
    private let udpTransport: VoiceUDPTransport

    private var browser: NWBrowser?
    private var connection: NWConnection?
    private var reconnectTask: Task<Void, Never>?
    private var usbAutoStopTask: Task<Void, Never>?
    private var isRunning = false
    private var resolvedEndpoint: (host: String, port: UInt16)?
    private var rxBuffer: [UInt8] = []
    private var reconnectFailures = 0
    private var userSuppressedAudio = false
    private var manualPinActive = false
    private var isStartingVoiceAudio = false

    private enum FrameType: UInt8 {
        case status = 0x03
        case command = 0x04
    }

    private struct StatusPayload: Decodable {
        let bt: Int
        let audio: Int
        let call: Int
        let setup: Int
        let num: String
        let mode: String?
        let usb: Int?
        let spk: Int?
        let mic: Int?
    }

    init() {
        let jb = self.jitterBuffer
        let netQ = self.networkQueue
        self.audioController = VoiceAudioEngineController(jitterBuffer: jb)
        self.udpTransport = VoiceUDPTransport(queue: netQ, jitterBuffer: jb)

        // Direct off-MainActor uplink path: mic capture -> ADPCM -> TCP send
        self.audioController.onCapturedSamples = { [weak udp = self.udpTransport] samples, sampleRate in
            udp?.sendUplinkSamples(samples, sampleRate: sampleRate)
        }

        // Only hop to MainActor when first audio packet arrives while inactive
        self.udpTransport.onAudioPacketWhileInactive = { [weak self] sampleRate in
            Task { @MainActor in
                guard let self, !self.isVoiceSessionActive, !self.isStartingVoiceAudio, !self.userSuppressedAudio else { return }
                self.startVoiceAudio(sampleRate: sampleRate)
            }
        }
    }

    func start() {
        guard !isRunning else { return }
        isRunning = true
        startBrowsing()
    }

    func stop() {
        isRunning = false
        reconnectTask?.cancel()
        reconnectTask = nil
        usbAutoStopTask?.cancel()
        usbAutoStopTask = nil
        browser?.cancel()
        browser = nil
        connection?.cancel()
        connection = nil
        udpTransport.setTCPConnection(nil)
        udpTransport.setUSBMode(false)
        udpTransport.stop()
        stopVoiceAudio()
        bridgeConnected = false
        bridgeMode = .bluetooth
        btConnected = false
        usbMounted = false
        usbMicActive = false
        usbSpkActive = false
        audioSampleRate = 0
        callActive = false
        callSetupState = 0
        callerNumber = ""
        userSuppressedAudio = false
        manualPinActive = false
    }

    func answerCall() {
        userSuppressedAudio = false
        sendCommand(0x01)
    }

    func hangupCall() {
        sendCommand(0x02)
    }

    func repairBluetooth() {
        sendCommand(0x04)
    }

    func toggleMicMute() {
        isMicMuted.toggle()
        audioController.setMicMuted(isMicMuted)
        udpTransport.setMicMuted(isMicMuted)
    }

    func toggleVoiceSession() {
        if isVoiceSessionActive {
            manualPinActive = false
            usbAutoStopTask?.cancel()
            usbAutoStopTask = nil
            userSuppressedAudio = (bridgeMode == .usb) ? usbMicActive : (audioSampleRate > 0)
            stopVoiceAudio()
        } else {
            userSuppressedAudio = false
            usbAutoStopTask?.cancel()
            usbAutoStopTask = nil
            manualPinActive = (bridgeMode == .usb)
            let rate = (bridgeMode == .usb) ? 48_000 : (audioSampleRate > 0 ? audioSampleRate : 16_000)
            startVoiceAudio(sampleRate: rate)
        }
    }

    // MARK: - Bonjour & TCP Control

    private func startBrowsing() {
        browser?.cancel()
        let params = NWParameters()
        params.includePeerToPeer = true
        let newBrowser = NWBrowser(for: .bonjour(type: "_droidcast-voice._tcp", domain: "local."), using: params)
        newBrowser.browseResultsChangedHandler = { [weak self] results, _ in
            guard !results.isEmpty else { return }
            let preferred = results.first { result in
                if case let .service(name, _, _, _) = result.endpoint {
                    return name.localizedCaseInsensitiveContains("usb")
                }
                return false
            } ?? results.first!
            let ep = preferred.endpoint
            Task { @MainActor in
                guard let self, self.isRunning, self.connection == nil else { return }
                self.resolveAndConnect(endpoint: ep)
            }
        }
        newBrowser.start(queue: networkQueue)
        browser = newBrowser
    }

    private nonisolated func resolveAndConnect(endpoint: NWEndpoint) {
        let params = NWParameters.tcp
        if let ipOptions = params.defaultProtocolStack.internetProtocol as? NWProtocolIP.Options {
            ipOptions.version = .v4
        }
        let probe = NWConnection(to: endpoint, using: params)
        probe.stateUpdateHandler = { [weak self] state in
            if case .ready = state {
                if let remote = probe.currentPath?.remoteEndpoint,
                   case let .hostPort(host, port) = remote {
                    let hostStr = Self.cleanHost(host)
                    let portVal = port.rawValue
                    probe.cancel()
                    Task { @MainActor in
                        guard let self, self.isRunning else { return }
                        self.resolvedEndpoint = (hostStr, portVal)
                        if self.connection == nil {
                            self.connectTCP(host: hostStr, port: portVal)
                        }
                    }
                } else {
                    probe.cancel()
                }
            } else if case .failed = state {
                probe.cancel()
            }
        }
        probe.start(queue: networkQueue)
    }

    private nonisolated static func cleanHost(_ host: NWEndpoint.Host) -> String {
        switch host {
        case .ipv4(let addr):
            return "\(addr)".components(separatedBy: "%").first ?? "\(addr)"
        case .ipv6(let addr):
            return "\(addr)".components(separatedBy: "%").first ?? "\(addr)"
        case .name(let name, _):
            return name
        @unknown default:
            return "\(host)"
        }
    }

    private func connectTCP(host: String, port: UInt16) {
        guard isRunning else { return }
        connection?.cancel()

        let params = NWParameters.tcp
        if let tcpOptions = params.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options {
            tcpOptions.noDelay = true
        }
        guard let nwPort = NWEndpoint.Port(rawValue: port) else { return }
        let conn = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: params)
        connection = conn

        conn.stateUpdateHandler = { [weak self] state in
            Task { @MainActor in
                guard let self, self.connection === conn else { return }
                switch state {
                case .ready:
                    self.browser?.cancel()
                    self.browser = nil
                    self.reconnectFailures = 0
                    self.bridgeConnected = true
                    self.rxBuffer.removeAll(keepingCapacity: true)
                    self.udpTransport.setTCPConnection(conn)
                    self.udpTransport.start(host: host)
                    self.sendCommand(0x03) // query initial status
                    self.receiveLoop(on: conn)
                case .failed, .cancelled:
                    self.handleDisconnect(conn: conn)
                default:
                    break
                }
            }
        }
        conn.start(queue: networkQueue)
    }

    private func handleDisconnect(conn: NWConnection) {
        guard connection === conn else { return }
        connection = nil
        udpTransport.setTCPConnection(nil)
        udpTransport.setUSBMode(false)
        udpTransport.stop()
        usbAutoStopTask?.cancel()
        usbAutoStopTask = nil
        bridgeConnected = false
        bridgeMode = .bluetooth
        btConnected = false
        usbMounted = false
        usbMicActive = false
        usbSpkActive = false
        audioSampleRate = 0
        callActive = false
        callSetupState = 0
        manualPinActive = false
        stopVoiceAudio()

        guard isRunning else { return }
        reconnectFailures += 1
        reconnectTask?.cancel()
        reconnectTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard let self, !Task.isCancelled, self.isRunning, self.connection == nil else { return }
            if self.reconnectFailures <= 2, let ep = self.resolvedEndpoint {
                self.connectTCP(host: ep.host, port: ep.port)
            } else {
                self.resolvedEndpoint = nil
                self.startBrowsing()
            }
        }
    }

    private func receiveLoop(on conn: NWConnection) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self] data, _, isComplete, error in
            Task { @MainActor in
                guard let self, self.connection === conn else { return }
                if let data, !data.isEmpty {
                    self.rxBuffer.append(contentsOf: data)
                    self.processBuffer()
                }
                if isComplete || error != nil {
                    conn.cancel()
                    self.handleDisconnect(conn: conn)
                    return
                }
                self.receiveLoop(on: conn)
            }
        }
    }

    private func processBuffer() {
        while rxBuffer.count >= 7 {
            guard let magicIdx = findMagic(in: rxBuffer) else {
                if rxBuffer.last == 0xAA {
                    rxBuffer = [0xAA]
                } else {
                    rxBuffer.removeAll(keepingCapacity: true)
                }
                return
            }
            if magicIdx > 0 {
                rxBuffer.removeFirst(magicIdx)
            }
            guard rxBuffer.count >= 7 else { return }

            let fType = rxBuffer[2]
            let fFlags = rxBuffer[3]
            let fLen = Int(rxBuffer[4]) | (Int(rxBuffer[5]) << 8)
            if fLen > 2048 {
                rxBuffer.removeFirst(2)
                continue
            }
            let totalLen = 7 + fLen
            guard rxBuffer.count >= totalLen else { return }

            let payloadBytes = rxBuffer[6..<(6 + fLen)]
            let csum = rxBuffer[6 + fLen]
            let expected = fType ^ fFlags ^ rxBuffer[4] ^ rxBuffer[5] ^ payloadBytes.reduce(0, ^)
            rxBuffer.removeFirst(totalLen)

            guard csum == expected else { continue }

            if FrameType(rawValue: fType) == .status {
                if let status = try? JSONDecoder().decode(StatusPayload.self, from: Data(payloadBytes)) {
                    let mode: BridgeMode = (status.mode == "usb") ? .usb : .bluetooth
                    bridgeMode = mode
                    udpTransport.setUSBMode(mode == .usb)

                    btConnected = status.bt != 0
                    usbMounted = (status.usb ?? status.bt) != 0
                    usbMicActive = (status.mic ?? 0) != 0
                    usbSpkActive = (status.spk ?? 0) != 0
                    callActive = status.call != 0
                    callSetupState = status.setup
                    callerNumber = status.num

                    let newRate: Double
                    switch status.audio {
                    case 3: newRate = 48_000
                    case 2: newRate = 16_000
                    case 1: newRate = 8_000
                    default: newRate = 0
                    }
                    audioSampleRate = newRate

                    if mode == .usb {
                        if usbMicActive || newRate > 0 {
                            usbAutoStopTask?.cancel()
                            usbAutoStopTask = nil
                            if !userSuppressedAudio && !isVoiceSessionActive && !isStartingVoiceAudio {
                                startVoiceAudio(sampleRate: 48_000)
                            }
                        } else {
                            userSuppressedAudio = false
                            if isVoiceSessionActive && !manualPinActive && usbAutoStopTask == nil {
                                usbAutoStopTask = Task { [weak self] in
                                    try? await Task.sleep(nanoseconds: 2_500_000_000)
                                    guard let self, !Task.isCancelled else { return }
                                    self.usbAutoStopTask = nil
                                    if !self.usbMicActive && !self.manualPinActive {
                                        self.stopVoiceAudio()
                                    }
                                }
                            }
                        }
                    } else {
                        if newRate > 0 {
                            if !userSuppressedAudio {
                                startVoiceAudio(sampleRate: newRate)
                            }
                        } else {
                            userSuppressedAudio = false
                            stopVoiceAudio()
                        }
                    }
                }
            }
        }
    }

    private func findMagic(in bytes: [UInt8]) -> Int? {
        let count = bytes.count
        guard count >= 2 else { return nil }
        for i in 0..<(count - 1) where bytes[i] == 0xAA && bytes[i + 1] == 0x55 {
            return i
        }
        return nil
    }

    private func sendCommand(_ code: UInt8) {
        udpTransport.sendTCPCommand(code)
    }

    // MARK: - Voice Audio Lifecycle

    private func startVoiceAudio(sampleRate: Double) {
        guard !isVoiceSessionActive, !isStartingVoiceAudio else {
            if isVoiceSessionActive {
                audioController.updateTargetSampleRate(sampleRate)
            }
            return
        }
        isStartingVoiceAudio = true
        AVAudioSession.sharedInstance().requestRecordPermission { [weak self] granted in
            Task { @MainActor in
                guard let self else { return }
                guard granted, self.isRunning, !self.userSuppressedAudio else {
                    self.isStartingVoiceAudio = false
                    return
                }
                self.onVoiceAudioActiveChanged?(true)
                self.audioController.setMicMuted(self.isMicMuted)
                self.udpTransport.setMicMuted(self.isMicMuted)
                self.audioController.start(targetSampleRate: sampleRate) { [weak self] ok in
                    Task { @MainActor in
                        guard let self else { return }
                        self.isStartingVoiceAudio = false
                        if ok && self.isRunning && !self.userSuppressedAudio {
                            self.isVoiceSessionActive = true
                            self.udpTransport.setVoiceActive(true)
                        } else {
                            self.udpTransport.setVoiceActive(false)
                            self.audioController.stop()
                            self.onVoiceAudioActiveChanged?(false)
                        }
                    }
                }
            }
        }
    }

    private func stopVoiceAudio() {
        let wasActive = isVoiceSessionActive || isStartingVoiceAudio
        isStartingVoiceAudio = false
        isVoiceSessionActive = false
        udpTransport.setVoiceActive(false)
        audioController.stop()
        if wasActive {
            onVoiceAudioActiveChanged?(false)
        }
    }
}

/// Lock-protected continuous Float ring buffer tuned for ESP32 Wi-Fi+BT coexistence spikes.
/// Uses 140ms pre-buffering, soft underrun tolerance, and continuous linear resampling.
private final class DownlinkJitterBuffer {
    private var lock = os_unfair_lock_s()
    private var ring: [Float]
    private var readIdx = 0
    private var writeIdx = 0
    private var count = 0

    private var outRate: Double = 48_000
    private var lowLatency = false
    private var isPrimed = false
    private var emptyCallbacks = 0
    private var lastSample: Float = 0
    private var resamplePhase: Double = 0
    private var prevInSample: Float = 0
    private var hasPrevInSample = false

    private var startThreshold: Int { Int(outRate * (lowLatency ? 0.06 : 0.14)) }
    private var reprimeThreshold: Int { Int(outRate * (lowLatency ? 0.04 : 0.10)) }
    private var maxCapacityFrames: Int { Int(outRate * (lowLatency ? 0.22 : 0.34)) }
    private var trimTargetFrames: Int { Int(outRate * (lowLatency ? 0.09 : 0.16)) }

    init(capacity: Int = 32_768) {
        self.ring = [Float](repeating: 0, count: capacity)
    }

    func reset(outputSampleRate: Double, lowLatency: Bool = false) {
        os_unfair_lock_lock(&lock)
        outRate = max(8_000, outputSampleRate)
        self.lowLatency = lowLatency
        readIdx = 0
        writeIdx = 0
        count = 0
        isPrimed = false
        emptyCallbacks = 0
        lastSample = 0
        resamplePhase = 0
        prevInSample = 0
        hasPrevInSample = false
        os_unfair_lock_unlock(&lock)
    }

    func pushFloatSamples(_ samples: [Float], inputSampleRate: Double) {
        let sampleCount = samples.count
        guard sampleCount > 0, inputSampleRate > 0 else { return }

        os_unfair_lock_lock(&lock)
        let cap = ring.count

        if abs(inputSampleRate - outRate) < 1.0 {
            for s in samples {
                if count >= cap {
                    readIdx = (readIdx + 1) % cap
                    count -= 1
                }
                ring[writeIdx] = s
                writeIdx = (writeIdx + 1) % cap
                count += 1
            }
            prevInSample = samples[sampleCount - 1]
            hasPrevInSample = true
        } else {
            let step = inputSampleRate / outRate

            if !hasPrevInSample {
                prevInSample = samples[0]
                hasPrevInSample = true
            }

            var pos = resamplePhase
            let totalIn = Double(sampleCount)
            while pos < totalIn {
                let idx = Int(floor(pos))
                let frac = Float(pos - Double(idx))
                let s0: Float
                let s1: Float
                if idx <= 0 {
                    s0 = prevInSample
                    s1 = samples[0]
                } else if idx < sampleCount {
                    s0 = samples[idx - 1]
                    s1 = samples[idx]
                } else {
                    s0 = samples[sampleCount - 1]
                    s1 = samples[sampleCount - 1]
                }
                let outVal = s0 + (s1 - s0) * frac

                if count >= cap {
                    readIdx = (readIdx + 1) % cap
                    count -= 1
                }
                ring[writeIdx] = outVal
                writeIdx = (writeIdx + 1) % cap
                count += 1
                pos += step
            }

            resamplePhase = pos - totalIn
            prevInSample = samples[sampleCount - 1]
        }

        if count > maxCapacityFrames {
            let dropCount = count - trimTargetFrames
            readIdx = (readIdx + dropCount) % cap
            count -= dropCount
        }

        if !isPrimed && count >= startThreshold {
            isPrimed = true
            emptyCallbacks = 0
        }
        os_unfair_lock_unlock(&lock)
    }

    func pullFrames(into dst: UnsafeMutablePointer<Float>, frameCount: Int) {
        os_unfair_lock_lock(&lock)
        let cap = ring.count
        if !isPrimed {
            var s = lastSample
            for i in 0..<frameCount {
                s *= 0.94
                dst[i] = s
            }
            lastSample = s
            if count >= reprimeThreshold {
                isPrimed = true
                emptyCallbacks = 0
            }
            os_unfair_lock_unlock(&lock)
            return
        }

        if count >= frameCount {
            for i in 0..<frameCount {
                let s = ring[readIdx]
                dst[i] = s
                readIdx = (readIdx + 1) % cap
            }
            count -= frameCount
            lastSample = dst[frameCount - 1]
            emptyCallbacks = 0
        } else {
            let avail = count
            for i in 0..<avail {
                let s = ring[readIdx]
                dst[i] = s
                readIdx = (readIdx + 1) % cap
            }
            var s = avail > 0 ? dst[avail - 1] : lastSample
            for i in avail..<frameCount {
                s *= 0.94
                dst[i] = s
            }
            lastSample = s
            count = 0
            emptyCallbacks += 1
            // Soft underrun tolerance: only re-prime after >2 consecutive empty callbacks (~40ms)
            if emptyCallbacks > 2 {
                isPrimed = false
                emptyCallbacks = 0
            }
        }
        os_unfair_lock_unlock(&lock)
    }
}

/// Full-duplex AVAudioEngine with hardware VoiceProcessingIO (AEC + AGC + NS)
/// using a continuous AVAudioSourceNode jitter buffer and 20ms uplink sample batching.
private final class VoiceAudioEngineController {
    var onCapturedSamples: (([Int16], Double) -> Void)?

    private let queue = DispatchQueue(label: "com.droidcast.voice.audio", qos: .userInteractive)
    private let jitterBuffer: DownlinkJitterBuffer
    private var engine: AVAudioEngine?
    private var sourceNode: AVAudioSourceNode?
    private var targetRate: Double = 16_000
    private var micMuted = false
    private var resamplePhase: Double = 0
    private var prevInSample: Float = 0
    private var hasPrevInSample = false
    private var uplinkStaging: [Int16] = []
    private var isIntendedRunning = false
    private var lastMicCallbackTime: CFAbsoluteTime = 0
    private var lastAutoRestartTime: CFAbsoluteTime = 0
    private var watchdogTimer: DispatchSourceTimer?
    private var observers: [NSObjectProtocol] = []

    init(jitterBuffer: DownlinkJitterBuffer) {
        self.jitterBuffer = jitterBuffer
    }

    func setMicMuted(_ muted: Bool) {
        queue.async { [weak self] in
            guard let self else { return }
            self.micMuted = muted
            self.engine?.inputNode.isVoiceProcessingInputMuted = muted
            if muted {
                self.resetUplinkResamplerLocked()
            }
        }
    }

    func updateTargetSampleRate(_ rate: Double) {
        queue.async { [weak self] in
            guard let self, abs(self.targetRate - rate) > 1 else { return }
            self.targetRate = rate
            self.resetUplinkResamplerLocked()
        }
    }

    func start(targetSampleRate: Double, completion: @escaping (Bool) -> Void) {
        queue.async { [weak self] in
            guard let self else {
                completion(false)
                return
            }
            completion(self.startLocked(targetSampleRate: targetSampleRate))
        }
    }

    func stop() {
        queue.async { [weak self] in
            self?.stopLocked()
        }
    }

    private func resetUplinkResamplerLocked() {
        resamplePhase = 0
        prevInSample = 0
        hasPrevInSample = false
        uplinkStaging.removeAll(keepingCapacity: true)
    }

    private func startLocked(targetSampleRate: Double) -> Bool {
        stopLocked()
        self.targetRate = targetSampleRate
        self.isIntendedRunning = true
        self.lastMicCallbackTime = CFAbsoluteTimeGetCurrent()

        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playAndRecord, mode: .voiceChat, options: [.allowBluetooth, .defaultToSpeaker])
            try session.setPreferredIOBufferDuration(0.02)
            try session.setActive(true)

            let eng = AVAudioEngine()
            let input = eng.inputNode
            try? input.setVoiceProcessingEnabled(true)
            input.isVoiceProcessingInputMuted = micMuted

            let hwOutRate = eng.outputNode.outputFormat(forBus: 0).sampleRate
            let outRate = hwOutRate > 0 ? hwOutRate : (session.sampleRate > 0 ? session.sampleRate : 48_000)
            let outFmt = AVAudioFormat(standardFormatWithSampleRate: outRate, channels: 1)!
            jitterBuffer.reset(outputSampleRate: outFmt.sampleRate, lowLatency: targetSampleRate >= 40_000)

            let jb = self.jitterBuffer
            let srcNode = AVAudioSourceNode(format: outFmt) { _, _, frameCount, audioBufferList -> OSStatus in
                let abl = UnsafeMutableAudioBufferListPointer(audioBufferList)
                let frames = Int(frameCount)
                if let firstBuf = abl.first, let mData = firstBuf.mData {
                    let dst = mData.assumingMemoryBound(to: Float.self)
                    jb.pullFrames(into: dst, frameCount: frames)
                    for idx in 1..<abl.count {
                        if let extraData = abl[idx].mData {
                            memcpy(extraData, dst, frames * MemoryLayout<Float>.size)
                        }
                    }
                }
                return noErr
            }

            eng.attach(srcNode)
            eng.connect(srcNode, to: eng.mainMixerNode, format: outFmt)
            eng.connect(eng.mainMixerNode, to: eng.outputNode, format: nil)

            input.installTap(onBus: 0, bufferSize: 1024, format: nil) { [weak self] buffer, _ in
                self?.handleMicBuffer(buffer)
            }

            eng.prepare()
            try eng.start()

            self.engine = eng
            self.sourceNode = srcNode
            self.resetUplinkResamplerLocked()
            self.installObserversAndWatchdogLocked(engine: eng)
            return true
        } catch {
            stopLocked()
            return false
        }
    }

    private func installObserversAndWatchdogLocked(engine eng: AVAudioEngine) {
        let nc = NotificationCenter.default
        let cfgObs = nc.addObserver(forName: .AVAudioEngineConfigurationChange, object: eng, queue: nil) { [weak self] _ in
            self?.queue.async {
                guard let self, self.isIntendedRunning else { return }
                let now = CFAbsoluteTimeGetCurrent()
                guard (now - self.lastAutoRestartTime) > 1.0 else { return }
                self.lastAutoRestartTime = now
                _ = self.startLocked(targetSampleRate: self.targetRate)
            }
        }
        let intObs = nc.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: nil) { [weak self] note in
            guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  AVAudioSession.InterruptionType(rawValue: raw) == .ended else { return }
            self?.queue.async {
                guard let self, self.isIntendedRunning else { return }
                let now = CFAbsoluteTimeGetCurrent()
                guard (now - self.lastAutoRestartTime) > 1.0 else { return }
                self.lastAutoRestartTime = now
                _ = self.startLocked(targetSampleRate: self.targetRate)
            }
        }
        observers = [cfgObs, intObs]

        watchdogTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 1.5, repeating: 1.5)
        timer.setEventHandler { [weak self] in
            guard let self, self.isIntendedRunning, !self.micMuted else { return }
            let now = CFAbsoluteTimeGetCurrent()
            if (now - self.lastMicCallbackTime) > 2.5 && (now - self.lastAutoRestartTime) > 3.5 {
                self.lastAutoRestartTime = now
                _ = self.startLocked(targetSampleRate: self.targetRate)
            }
        }
        timer.resume()
        watchdogTimer = timer
    }

    private func stopLocked() {
        isIntendedRunning = false
        watchdogTimer?.cancel()
        watchdogTimer = nil
        let nc = NotificationCenter.default
        for obs in observers {
            nc.removeObserver(obs)
        }
        observers.removeAll()
        engine?.inputNode.removeTap(onBus: 0)
        engine?.stop()
        engine = nil
        sourceNode = nil
        resetUplinkResamplerLocked()
    }

    private func handleMicBuffer(_ buffer: AVAudioPCMBuffer) {
        let frameCount = Int(buffer.frameLength)
        let inRate = buffer.format.sampleRate
        guard frameCount > 0, inRate > 0 else { return }

        // Synchronously extract channel 0 before the OS reuses the AVAudioPCMBuffer.
        // Handles 1ch/2ch/9ch VoiceProcessingIO formats (Float32 or Int16, interleaved or planar).
        let chCount = Swift.max(1, Int(buffer.format.channelCount))
        let isInterleaved = buffer.format.isInterleaved
        var mono = [Float](repeating: 0, count: frameCount)

        if let floatData = buffer.floatChannelData {
            let ch0 = floatData[0]
            if isInterleaved && chCount > 1 {
                for i in 0..<frameCount {
                    mono[i] = ch0[i * chCount]
                }
            } else {
                mono.withUnsafeMutableBufferPointer { dst in
                    dst.baseAddress?.update(from: ch0, count: frameCount)
                }
            }
        } else if let int16Data = buffer.int16ChannelData {
            let ch0 = int16Data[0]
            let scale: Float = 1.0 / 32768.0
            if isInterleaved && chCount > 1 {
                for i in 0..<frameCount {
                    mono[i] = Float(ch0[i * chCount]) * scale
                }
            } else {
                for i in 0..<frameCount {
                    mono[i] = Float(ch0[i]) * scale
                }
            }
        } else {
            return
        }

        queue.async { [weak self] in
            guard let self else { return }
            self.lastMicCallbackTime = CFAbsoluteTimeGetCurrent()
            guard !self.micMuted else { return }
            let rate = self.targetRate
            let count = mono.count

            if abs(inRate - rate) < 1.0 {
                for s in mono {
                    let scaled = Swift.max(-32767.0, Swift.min(32767.0, s * 32767.0))
                    self.uplinkStaging.append(Int16(scaled))
                }
                self.prevInSample = mono[count - 1]
                self.hasPrevInSample = true
            } else {
                let step = inRate / rate
                guard step > 0 else { return }

                if !self.hasPrevInSample {
                    self.prevInSample = mono[0]
                    self.hasPrevInSample = true
                }

                let halfWin = step > 1.5 ? Int(floor(step * 0.5)) : 0
                var pos = self.resamplePhase
                let totalIn = Double(count)

                while pos < totalIn {
                    let val: Float
                    if halfWin > 0 {
                        let center = Int(pos.rounded(.toNearestOrEven))
                        var sum: Float = 0
                        var n = 0
                        for j in (center - halfWin)...(center + halfWin) {
                            let s: Float
                            if j < 0 {
                                s = self.prevInSample
                            } else if j < count {
                                s = mono[j]
                            } else {
                                s = mono[count - 1]
                            }
                            sum += s
                            n += 1
                        }
                        val = n > 0 ? (sum / Float(n)) : 0
                    } else {
                        let idx = Int(floor(pos))
                        let frac = Float(pos - Double(idx))
                        let s0: Float
                        let s1: Float
                        if idx <= 0 {
                            s0 = self.prevInSample
                            s1 = mono[0]
                        } else if idx < count {
                            s0 = mono[idx - 1]
                            s1 = mono[idx]
                        } else {
                            s0 = mono[count - 1]
                            s1 = mono[count - 1]
                        }
                        val = s0 + (s1 - s0) * frac
                    }
                    let scaled = Swift.max(-32767.0, Swift.min(32767.0, val * 32767.0))
                    self.uplinkStaging.append(Int16(scaled))
                    pos += step
                }

                self.resamplePhase = pos - totalIn
                self.prevInSample = mono[count - 1]
            }

            // Batch uplink into clean frames (20ms @ 48kHz = 960 samples, 40ms @ 16/8kHz = 640/320)
            let chunkSamples = rate >= 40_000 ? 960 : (rate > 12_000 ? 640 : 320)
            while self.uplinkStaging.count >= chunkSamples {
                let slice = Array(self.uplinkStaging[0..<chunkSamples])
                self.uplinkStaging.removeFirst(chunkSamples)
                self.onCapturedSamples?(slice, rate)
            }
        }
    }
}
