import Foundation
import Network
import AVFoundation

/// Connects over LAN TCP (_droidcast-voice._tcp) to the Mac mini VoiceBridge daemon,
/// relaying bidirectional HFP call audio (16kHz mSBC / 8kHz CVSD) and call control
/// to/from the ESP32-WROVER Bluetooth Classic HFP gateway.
@MainActor
final class VoiceBridgeClient: ObservableObject {
    @Published private(set) var bridgeConnected = false
    @Published private(set) var btConnected = false
    @Published private(set) var audioSampleRate: Double = 0
    @Published private(set) var callActive = false
    /// 0 = idle, 1 = incoming, 2 = outgoing dialing, 3 = alerting
    @Published private(set) var callSetupState: Int = 0
    @Published private(set) var callerNumber: String = ""
    @Published private(set) var isVoiceSessionActive = false
    @Published var isMicMuted = false

    var onVoiceAudioActiveChanged: ((Bool) -> Void)?

    private let networkQueue = DispatchQueue(label: "com.droidcast.voicebridge.net")
    private var browser: NWBrowser?
    private var connection: NWConnection?
    private var reconnectTask: Task<Void, Never>?
    private var isRunning = false
    private var resolvedEndpoint: (host: String, port: UInt16)?
    private var rxBuffer: [UInt8] = []
    private var userSuppressedAudio = false
    private var isStartingVoiceAudio = false

    private let audioController = VoiceAudioEngineController()

    private enum FrameType: UInt8 {
        case downlink = 0x01
        case uplink = 0x02
        case status = 0x03
        case command = 0x04
    }

    private struct StatusPayload: Decodable {
        let bt: Int
        let audio: Int
        let call: Int
        let setup: Int
        let num: String
    }

    init() {
        audioController.onCapturedPCM = { [weak self] data, isWideband in
            Task { @MainActor in
                self?.sendUplinkPCM(data, isWideband: isWideband)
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
        browser?.cancel()
        browser = nil
        connection?.cancel()
        connection = nil
        stopVoiceAudio()
        bridgeConnected = false
        btConnected = false
        audioSampleRate = 0
        callActive = false
        callSetupState = 0
        callerNumber = ""
        userSuppressedAudio = false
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
    }

    func toggleVoiceSession() {
        if isVoiceSessionActive {
            userSuppressedAudio = true
            stopVoiceAudio()
        } else {
            userSuppressedAudio = false
            let rate = audioSampleRate > 0 ? audioSampleRate : 16_000
            startVoiceAudio(sampleRate: rate)
        }
    }

    // MARK: - Bonjour & TCP

    private func startBrowsing() {
        browser?.cancel()
        let params = NWParameters()
        params.includePeerToPeer = true
        let newBrowser = NWBrowser(for: .bonjour(type: "_droidcast-voice._tcp", domain: "local."), using: params)
        newBrowser.browseResultsChangedHandler = { [weak self] results, _ in
            guard let first = results.first else { return }
            self?.resolveAndConnect(endpoint: first.endpoint)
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
                    self.bridgeConnected = true
                    self.rxBuffer.removeAll(keepingCapacity: true)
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
        bridgeConnected = false
        btConnected = false
        audioSampleRate = 0
        callActive = false
        callSetupState = 0
        stopVoiceAudio()

        guard isRunning else { return }
        reconnectTask?.cancel()
        reconnectTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard let self, !Task.isCancelled, self.isRunning, self.connection == nil else { return }
            if let ep = self.resolvedEndpoint {
                self.connectTCP(host: ep.host, port: ep.port)
            } else {
                self.startBrowsing()
            }
        }
    }

    private func receiveLoop(on conn: NWConnection) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, isComplete, error in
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

    // MARK: - Binary Framing (0xAA 0x55)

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

            handleFrame(type: fType, flags: fFlags, payload: Data(payloadBytes))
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

    private func handleFrame(type: UInt8, flags: UInt8, payload: Data) {
        switch FrameType(rawValue: type) {
        case .downlink:
            let sampleRate: Double = (flags & 0x01) != 0 ? 16_000 : 8_000
            if !isVoiceSessionActive && !userSuppressedAudio {
                startVoiceAudio(sampleRate: sampleRate)
            }
            if isVoiceSessionActive {
                audioController.enqueueDownlinkPCM(payload, sampleRate: sampleRate)
            }

        case .status:
            if let status = try? JSONDecoder().decode(StatusPayload.self, from: payload) {
                btConnected = status.bt != 0
                callActive = status.call != 0
                callSetupState = status.setup
                callerNumber = status.num

                let newRate: Double = status.audio == 2 ? 16_000 : (status.audio == 1 ? 8_000 : 0)
                if newRate != audioSampleRate {
                    audioSampleRate = newRate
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

        default:
            break
        }
    }

    private func sendCommand(_ code: UInt8) {
        sendFrame(type: .command, flags: 0, payload: Data([code]))
    }

    private func sendUplinkPCM(_ data: Data, isWideband: Bool) {
        guard bridgeConnected, isVoiceSessionActive, !isMicMuted else { return }
        sendFrame(type: .uplink, flags: isWideband ? 0x01 : 0x00, payload: data)
    }

    private func sendFrame(type: FrameType, flags: UInt8, payload: Data) {
        guard let conn = connection, payload.count <= 2048 else { return }
        let lenLo = UInt8(payload.count & 0xFF)
        let lenHi = UInt8((payload.count >> 8) & 0xFF)
        var csum = type.rawValue ^ flags ^ lenLo ^ lenHi
        for b in payload {
            csum ^= b
        }
        var frame = Data([0xAA, 0x55, type.rawValue, flags, lenLo, lenHi])
        frame.append(payload)
        frame.append(csum)

        conn.send(content: frame, completion: .contentProcessed { _ in })
    }

    // MARK: - Voice Audio Control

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
                self.audioController.start(targetSampleRate: sampleRate) { [weak self] ok in
                    Task { @MainActor in
                        guard let self else { return }
                        self.isStartingVoiceAudio = false
                        if ok && self.isRunning && !self.userSuppressedAudio {
                            self.isVoiceSessionActive = true
                        } else {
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
        audioController.stop()
        if wasActive {
            onVoiceAudioActiveChanged?(false)
        }
    }
}

/// Lock-protected continuous Float ring buffer with linear resampling across packet boundaries.
/// Eliminates per-packet AVAudioConverter edge clicks and absorbs Wi-Fi/BT jitter smoothly.
private final class DownlinkJitterBuffer {
    private var lock = os_unfair_lock_s()
    private var ring: [Float]
    private var readIdx = 0
    private var writeIdx = 0
    private var count = 0

    private var outRate: Double = 48_000
    private var isPrimed = false
    private var lastSample: Float = 0
    private var resamplePhase: Double = 0
    private var prevInSample: Float = 0
    private var hasPrevInSample = false

    private var startThreshold: Int { Int(outRate * 0.08) }     // ~80ms pre-buffer
    private var reprimeThreshold: Int { Int(outRate * 0.06) }   // ~60ms after underrun
    private var maxCapacityFrames: Int { Int(outRate * 0.22) }  // ~220ms cap
    private var trimTargetFrames: Int { Int(outRate * 0.10) }   // trim oldest down to ~100ms

    init(capacity: Int = 20_480) {
        self.ring = [Float](repeating: 0, count: capacity)
    }

    func reset(outputSampleRate: Double) {
        os_unfair_lock_lock(&lock)
        outRate = max(8_000, outputSampleRate)
        readIdx = 0
        writeIdx = 0
        count = 0
        isPrimed = false
        lastSample = 0
        resamplePhase = 0
        prevInSample = 0
        hasPrevInSample = false
        os_unfair_lock_unlock(&lock)
    }

    func pushPCM16LE(_ data: Data, inputSampleRate: Double) {
        let sampleCount = data.count / 2
        guard sampleCount > 0, inputSampleRate > 0 else { return }

        var samples = [Float](repeating: 0, count: sampleCount)
        data.withUnsafeBytes { raw in
            let ptr = raw.bindMemory(to: Int16.self)
            let scale: Float = 1.0 / 32768.0
            for i in 0..<sampleCount {
                samples[i] = Float(Int16(littleEndian: ptr[i])) * scale
            }
        }

        os_unfair_lock_lock(&lock)
        let step = inputSampleRate / outRate
        let cap = ring.count

        if !hasPrevInSample {
            prevInSample = samples[0]
            hasPrevInSample = true
        }

        // Resample continuously across packet boundaries using linear interpolation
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

        // Trim oldest samples gently if network burst exceeds 220ms cap
        if count > maxCapacityFrames {
            let dropCount = count - trimTargetFrames
            readIdx = (readIdx + dropCount) % cap
            count -= dropCount
        }

        if !isPrimed && count >= startThreshold {
            isPrimed = true
        }
        os_unfair_lock_unlock(&lock)
    }

    func pullFrames(into dst: UnsafeMutablePointer<Float>, frameCount: Int) {
        os_unfair_lock_lock(&lock)
        let cap = ring.count
        if !isPrimed {
            // Smooth decay toward zero while priming to avoid pops
            var s = lastSample
            for i in 0..<frameCount {
                s *= 0.92
                dst[i] = s
            }
            lastSample = s
            if count >= reprimeThreshold {
                isPrimed = true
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
        } else {
            let avail = count
            for i in 0..<avail {
                let s = ring[readIdx]
                dst[i] = s
                readIdx = (readIdx + 1) % cap
            }
            var s = avail > 0 ? dst[avail - 1] : lastSample
            for i in avail..<frameCount {
                s *= 0.92
                dst[i] = s
            }
            lastSample = s
            count = 0
            isPrimed = false
        }
        os_unfair_lock_unlock(&lock)
    }
}

/// Full-duplex AVAudioEngine with hardware VoiceProcessingIO (AEC + AGC + NS)
/// using a continuous AVAudioSourceNode jitter buffer for click-free HFP playback.
private final class VoiceAudioEngineController {
    var onCapturedPCM: ((Data, Bool) -> Void)?

    private let queue = DispatchQueue(label: "com.droidcast.voice.audio", qos: .userInteractive)
    private let jitterBuffer = DownlinkJitterBuffer()
    private var engine: AVAudioEngine?
    private var sourceNode: AVAudioSourceNode?
    private var targetRate: Double = 16_000
    private var micMuted = false
    private var uplinkConverter: AVAudioConverter?
    private var uplinkStaging: [UInt8] = []

    func setMicMuted(_ muted: Bool) {
        queue.async { [weak self] in
            self?.micMuted = muted
            if muted {
                self?.uplinkStaging.removeAll(keepingCapacity: true)
            }
        }
    }

    func updateTargetSampleRate(_ rate: Double) {
        queue.async { [weak self] in
            guard let self, abs(self.targetRate - rate) > 1 else { return }
            self.targetRate = rate
            self.uplinkConverter = nil
            self.uplinkStaging.removeAll(keepingCapacity: true)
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

    func enqueueDownlinkPCM(_ data: Data, sampleRate: Double) {
        jitterBuffer.pushPCM16LE(data, inputSampleRate: sampleRate)
    }

    private func startLocked(targetSampleRate: Double) -> Bool {
        stopLocked()
        self.targetRate = targetSampleRate

        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playAndRecord, mode: .voiceChat, options: [.allowBluetooth, .defaultToSpeaker])
            try session.setPreferredSampleRate(targetSampleRate)
            try session.setPreferredIOBufferDuration(0.02)
            try session.setActive(true)

            let eng = AVAudioEngine()
            let input = eng.inputNode
            try? input.setVoiceProcessingEnabled(true)

            let hwInFormat = input.outputFormat(forBus: 0)
            guard hwInFormat.sampleRate > 0, hwInFormat.channelCount > 0 else {
                stopLocked()
                return false
            }

            let outFmt = AVAudioFormat(standardFormatWithSampleRate: hwInFormat.sampleRate, channels: 1)!
            jitterBuffer.reset(outputSampleRate: outFmt.sampleRate)

            let jb = self.jitterBuffer
            let srcNode = AVAudioSourceNode(format: outFmt) { _, _, frameCount, audioBufferList -> OSStatus in
                let abl = UnsafeMutableAudioBufferListPointer(audioBufferList)
                let frames = Int(frameCount)
                if let firstBuf = abl.first, let mData = firstBuf.mData {
                    let dst = mData.assumingMemoryBound(to: Float.self)
                    jb.pullFrames(into: dst, frameCount: frames)
                    // Mirror mono buffer if system ever provides extra channels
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

            input.installTap(onBus: 0, bufferSize: 1024, format: hwInFormat) { [weak self] buffer, _ in
                self?.handleMicBuffer(buffer)
            }

            try eng.start()

            self.engine = eng
            self.sourceNode = srcNode
            self.uplinkStaging.removeAll(keepingCapacity: true)
            return true
        } catch {
            stopLocked()
            return false
        }
    }

    private func stopLocked() {
        engine?.inputNode.removeTap(onBus: 0)
        engine?.stop()
        engine = nil
        sourceNode = nil
        uplinkConverter = nil
        uplinkStaging.removeAll(keepingCapacity: true)
    }

    private func handleMicBuffer(_ buffer: AVAudioPCMBuffer) {
        queue.async { [weak self] in
            guard let self, !self.micMuted else { return }
            let rate = self.targetRate
            guard let targetFmt = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: rate, channels: 1, interleaved: true) else { return }
            if self.uplinkConverter == nil ||
                abs((self.uplinkConverter?.inputFormat.sampleRate ?? 0) - buffer.format.sampleRate) > 1 ||
                abs((self.uplinkConverter?.outputFormat.sampleRate ?? 0) - rate) > 1 {
                self.uplinkConverter = AVAudioConverter(from: buffer.format, to: targetFmt)
            }
            guard let converter = self.uplinkConverter else { return }

            let outCap = AVAudioFrameCount(ceil(Double(buffer.frameLength) * (rate / buffer.format.sampleRate)) + 32)
            guard let outBuf = AVAudioPCMBuffer(pcmFormat: targetFmt, frameCapacity: outCap) else { return }

            var consumed = false
            var convErr: NSError?
            converter.convert(to: outBuf, error: &convErr) { _, outStatus in
                if consumed {
                    outStatus.pointee = .noDataNow
                    return nil
                }
                consumed = true
                outStatus.pointee = .haveData
                return buffer
            }
            guard convErr == nil, outBuf.frameLength > 0, let ch = outBuf.int16ChannelData?[0] else { return }

            let totalBytes = Int(outBuf.frameLength) * 2
            let rawPtr = UnsafeRawBufferPointer(start: ch, count: totalBytes)
            self.uplinkStaging.append(contentsOf: rawPtr)

            // Batch uplink into clean 30ms frames (960B @ 16kHz, 480B @ 8kHz)
            let chunkBytes = rate > 12_000 ? 960 : 480
            while self.uplinkStaging.count >= chunkBytes {
                let slice = Data(self.uplinkStaging[0..<chunkBytes])
                self.uplinkStaging.removeFirst(chunkBytes)
                self.onCapturedPCM?(slice, rate > 12_000)
            }
        }
    }
}
