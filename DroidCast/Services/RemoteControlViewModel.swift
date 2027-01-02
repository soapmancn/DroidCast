import Foundation
import SwiftUI
import UIKit
import DroidCastCore

private final class AtomicTimestamp: @unchecked Sendable {
    private let lock = NSLock()
    private var value: CFAbsoluteTime = 0

    func updateNow() {
        lock.lock()
        value = CFAbsoluteTimeGetCurrent()
        lock.unlock()
    }

    func reset() {
        lock.lock()
        value = 0
        lock.unlock()
    }

    func get() -> CFAbsoluteTime {
        lock.lock()
        let v = value
        lock.unlock()
        return v
    }
}

@MainActor
final class RemoteControlViewModel: ObservableObject {
    enum ConnectionState: Equatable {
        case idle
        case connecting(String)
        case connected
        case error(String)
    }

    @Published private(set) var state: ConnectionState = .idle
    @Published private(set) var deviceName: String = "Android"
    @Published private(set) var videoSize: CGSize = CGSize(width: 1080, height: 2400)
    @Published private(set) var currentFPS: Int = 0
    @Published private(set) var unlockStatusMessage: String?
    @Published private(set) var hideControlsToken: Int = 0
    @Published var androidClipboard: String = ""
    @Published var isScreenOff = false
    @Published var isMuted = false
    @Published private(set) var isTLSPortError = false

    let playerView = H264PlayerUIView()
    let voiceBridge = VoiceBridgeClient()
    let recorder = SessionRecorder()

    private var connection: ADBConnection?
    private var session: ScrcpySession?
    private var eventTask: Task<Void, Never>?
    private var controlSenderTask: Task<Void, Never>?
    private var controlContinuation: AsyncStream<ScrcpyControlMessage>.Continuation?
    private let audioPlayer = PCMAudioPlayer()
    private var clipboardSequence: UInt64 = 1

    private var lastDevice: DiscoveredDevice?
    private var lastMaxSize: Int = 0
    private var lastBitRate: Int = 12_000_000
    private var lastMaxFps: Int = 120
    private var lastVideoCodec: ScrcpyVideoCodec = .h264
    private var lastEnableAudio: Bool = true
    private let lastFrameTimestamp = AtomicTimestamp()
    private var isUnlockTaskRunning = false
    private var isAutoCallRecording = false
    private var autoCallStopTask: Task<Void, Never>?
    private var lastSyncedIOSPasteboardChangeCount: Int = -1

    var hasSavedUnlockPIN: Bool {
        !UnlockPINStore.loadPIN().isEmpty
    }

    init() {
        playerView.onVideoSizeChanged = { [weak self] newSize in
            self?.videoSize = newSize
        }
        playerView.onFPSUpdated = { [weak self] fps in
            self?.currentFPS = fps
        }
        voiceBridge.onVoiceAudioActiveChanged = { [weak self] active in
            guard let self else { return }
            self.recorder.setVoiceBridgeActive(active ? true : self.voiceBridge.isVoiceAudioOwned)
            self.audioPlayer.setSuspended(active)
            if !active && self.lastEnableAudio {
                self.audioPlayer.setMuted(self.isMuted)
                self.audioPlayer.start()
            }
        }
        playerView.onVideoSampleForRecording = { [weak rec = recorder] data, fmt, isKey, pts in
            rec?.pushVideoSample(data: data, formatDescription: fmt, isKeyFrame: isKey, pts: pts)
        }
        audioPlayer.setRecordingAudioTap { [weak rec = recorder] samples in
            rec?.pushDownlinkFloatSamples(samples)
        }
        voiceBridge.setRecordingTaps(
            downlink: { [weak rec = recorder] samples in
                rec?.pushDownlinkFloatSamples(samples)
            },
            mic: { [weak rec = recorder] samples in
                rec?.pushMicInt16Samples(samples)
            }
        )
        recorder.onAudioSessionChanged = { [weak audio = audioPlayer] in
            audio?.restartIfNeeded()
        }
        voiceBridge.onUsbMicActiveChanged = { [weak self] active in
            guard let self else { return }
            self.handleUsbMicActivityChanged(active)
        }
    }

    func connect(
        to device: DiscoveredDevice,
        maxSize: Int = 0,
        bitRate: Int = 12_000_000,
        maxFps: Int = 120,
        videoCodec: ScrcpyVideoCodec = .h264,
        enableAudio: Bool = true,
        allowAutoRetry: Bool = true
    ) {
        disconnect()
        voiceBridge.start()
        lastDevice = device
        lastMaxSize = maxSize
        lastBitRate = bitRate
        lastMaxFps = maxFps
        lastVideoCodec = videoCodec
        lastEnableAudio = enableAudio
        lastFrameTimestamp.reset()
        currentFPS = 0
        playerView.setCodec(videoCodec)

        isTLSPortError = false
        deviceName = device.name
        state = .connecting("正在连接 \(device.addressDisplay)…")

        eventTask = Task {
            do {
                guard let serverURL = Bundle.main.url(forResource: "scrcpy-server", withExtension: nil) else {
                    throw ADBError.connectionFailed("内置 scrcpy-server 资源缺失")
                }
                let serverData = try Data(contentsOf: serverURL)

                let keyPair = try ADBKeyPair.loadOrCreate(useKeychain: true)
                let conn = ADBConnection(host: device.host, port: device.port, keyPair: keyPair)
                self.connection = conn

                try await conn.connect(timeoutSeconds: 45) { [weak self] status in
                    Task { @MainActor in
                        self?.state = .connecting(status)
                    }
                }

                state = .connecting("正在启动投屏服务…")
                let scrcpy = ScrcpySession(connection: conn)
                self.session = scrcpy

                let (ctrlStream, ctrlCont) = AsyncStream.makeStream(of: ScrcpyControlMessage.self)
                self.controlContinuation = ctrlCont
                self.controlSenderTask = Task.detached(priority: .userInitiated) { [weak scrcpy] in
                    for await msg in ctrlStream {
                        if Task.isCancelled { break }
                        try? await scrcpy?.sendControl(msg)
                    }
                }

                let player = self.playerView
                let audio = self.audioPlayer
                let frameClock = self.lastFrameTimestamp

                let events = try await scrcpy.start(
                    serverBinary: serverData,
                    maxSize: maxSize,
                    bitRate: bitRate,
                    maxFps: maxFps,
                    videoCodec: videoCodec,
                    enableAudio: enableAudio,
                    onStatus: { [weak self] status in
                        Task { @MainActor in
                            self?.state = .connecting(status)
                        }
                    },
                    onVideoFrame: { frame in
                        frameClock.updateNow()
                        player.enqueue(frame)
                    },
                    onAudioFrame: { pcm in
                        audio.enqueuePCM16(pcm)
                    }
                )

                if enableAudio {
                    audioPlayer.setMuted(isMuted)
                    audioPlayer.start()
                }

                for await event in events {
                    if Task.isCancelled { break }
                    switch event {
                    case .connected(let config):
                        self.deviceName = config.deviceName
                        if config.initialWidth > 0 && config.initialHeight > 0 {
                            let newSize = CGSize(width: config.initialWidth, height: config.initialHeight)
                            self.videoSize = newSize
                            self.playerView.videoSize = newSize
                        }
                        self.state = .connected
                        self.handlePostConnectAutomation()
                        self.syncIOSClipboardIfNeeded()

                    case .videoFrame(let frame):
                        self.lastFrameTimestamp.updateNow()
                        self.playerView.enqueue(frame)

                    case .audioFrame(let pcm):
                        self.audioPlayer.enqueuePCM16(pcm)

                    case .clipboardUpdated(let text):
                        self.androidClipboard = text
                        UIPasteboard.general.string = text
                        self.lastSyncedIOSPasteboardChangeCount = UIPasteboard.general.changeCount

                    case .disconnected(let err):
                        if let err {
                            self.state = .error(err.localizedDescription)
                        } else {
                            self.state = .idle
                        }
                    }
                }
            } catch {
                if !Task.isCancelled {
                    if allowAutoRetry && Self.shouldAutoRetryOnColdWake(error) {
                        self.state = .connecting("设备唤醒中，正在自动重连…")
                        try? await Task.sleep(nanoseconds: 350_000_000)
                        if !Task.isCancelled {
                            self.connect(
                                to: device,
                                maxSize: maxSize,
                                bitRate: bitRate,
                                maxFps: maxFps,
                                videoCodec: videoCodec,
                                enableAudio: enableAudio,
                                allowAutoRetry: false
                            )
                        }
                        return
                    }
                    if case ADBError.tlsRequired = error {
                        self.isTLSPortError = true
                    } else if case ADBError.tlsPairingRequired = error {
                        self.isTLSPortError = true
                    }
                    self.state = .error(error.localizedDescription)
                }
            }
        }
    }

    private static func shouldAutoRetryOnColdWake(_ error: Error) -> Bool {
        switch error {
        case ADBError.timeout, ADBError.streamClosed, ADBError.streamOpenFailed, ADBError.connectionClosed:
            return true
        default:
            return false
        }
    }

    func handleForegroundReturn() {
        guard let device = lastDevice else { return }
        playerView.recoverAfterForeground()
        voiceBridge.restoreVoiceAudioSessionIfActive()
        if lastEnableAudio {
            audioPlayer.restartIfNeeded()
        }

        switch state {
        case .error, .idle:
            connect(
                to: device,
                maxSize: lastMaxSize,
                bitRate: lastBitRate,
                maxFps: lastMaxFps,
                videoCodec: lastVideoCodec,
                enableAudio: lastEnableAudio
            )
        case .connected:
            let checkTime = CFAbsoluteTimeGetCurrent()
            if !isScreenOff {
                sendControl(.setScreenPowerMode(.normal))
            }
            autoUnlockIfNeeded(reTurnOffScreenAfterUnlock: true)
            syncIOSClipboardIfNeeded()
            Task {
                try? await Task.sleep(nanoseconds: 2_500_000_000)
                guard !Task.isCancelled else { return }
                if self.lastFrameTimestamp.get() >= checkTime {
                    return
                }
                if case .connected = self.state {
                    self.connect(
                        to: device,
                        maxSize: self.lastMaxSize,
                        bitRate: self.lastBitRate,
                        maxFps: self.lastMaxFps,
                        videoCodec: self.lastVideoCodec,
                        enableAudio: self.lastEnableAudio
                    )
                }
            }
        case .connecting:
            break
        }
    }

    func disconnect() {
        autoCallStopTask?.cancel()
        autoCallStopTask = nil
        isAutoCallRecording = false
        stopRecordingIfNeeded()
        eventTask?.cancel()
        eventTask = nil
        controlContinuation?.finish()
        controlContinuation = nil
        controlSenderTask?.cancel()
        controlSenderTask = nil
        audioPlayer.setSuspended(false)
        audioPlayer.stop()
        voiceBridge.stop()
        currentFPS = 0

        let currentSession = session
        let currentConn = connection
        session = nil
        connection = nil
        playerView.flush()
        state = .idle

        Task {
            await currentSession?.stop()
            await currentConn?.disconnect()
        }
    }

    // MARK: - Auto-Unlock, Auto Screen-Off & Controls

    private func performUnlockWithVerification(
        conn: ADBConnection,
        pin: String,
        swipeUp: Bool,
        width: Int,
        height: Int
    ) async -> Bool {
        try? await conn.unlockDevice(pin: pin, swipeUp: swipeUp, width: width, height: height)
        try? await Task.sleep(nanoseconds: 650_000_000)
        if !(await conn.isDeviceLocked()) {
            return true
        }
        await conn.dismissKeyguardMenuWake()
        try? await conn.unlockDevice(pin: pin, swipeUp: false, width: width, height: height)
        try? await Task.sleep(nanoseconds: 650_000_000)
        return !(await conn.isDeviceLocked())
    }

    func handlePostConnectAutomation() {
        guard !isUnlockTaskRunning else { return }
        let unlockEnabled = UserDefaults.standard.bool(forKey: "autoUnlockEnabled")
        let turnOffScreen = UserDefaults.standard.object(forKey: "autoTurnOffScreen") as? Bool ?? true
        let pin = UnlockPINStore.loadPIN()
        let swipeUp = UserDefaults.standard.object(forKey: "autoUnlockSwipeUp") as? Bool ?? true
        let w = Int(videoSize.width)
        let h = Int(videoSize.height)

        isUnlockTaskRunning = true
        Task {
            defer { self.isUnlockTaskRunning = false }
            var isUnlocked = false
            if unlockEnabled && !pin.isEmpty, let conn = connection {
                let locked = await conn.isDeviceLocked()
                if locked {
                    self.unlockStatusMessage = "正在自动解锁…"
                    let ok = await self.performUnlockWithVerification(conn: conn, pin: pin, swipeUp: swipeUp, width: w, height: h)
                    isUnlocked = ok
                    self.unlockStatusMessage = ok ? "已自动解锁" : "自动解锁未成功，请点锁图标重试"
                } else {
                    isUnlocked = true
                }
            } else if let conn = connection {
                isUnlocked = !(await conn.isDeviceLocked())
            }

            if isUnlocked {
                if turnOffScreen {
                    self.isScreenOff = true
                    self.sendControl(.setScreenPowerMode(.off))
                }
                self.hideControlsToken &+= 1
            }

            if let msg = self.unlockStatusMessage {
                let delayNs: UInt64 = msg.contains("未成功") ? 2_500_000_000 : 1_400_000_000
                try? await Task.sleep(nanoseconds: delayNs)
                if self.unlockStatusMessage == msg {
                    self.unlockStatusMessage = nil
                }
            }
        }
    }

    func autoUnlockIfNeeded(reTurnOffScreenAfterUnlock: Bool = false) {
        guard !isUnlockTaskRunning else { return }
        let enabled = UserDefaults.standard.bool(forKey: "autoUnlockEnabled")
        guard enabled else { return }
        let turnOffScreen = UserDefaults.standard.object(forKey: "autoTurnOffScreen") as? Bool ?? true
        let pin = UnlockPINStore.loadPIN()
        guard !pin.isEmpty, let conn = connection else { return }
        let swipeUp = UserDefaults.standard.object(forKey: "autoUnlockSwipeUp") as? Bool ?? true
        let w = Int(videoSize.width)
        let h = Int(videoSize.height)

        isUnlockTaskRunning = true
        Task {
            defer { self.isUnlockTaskRunning = false }
            let locked = await conn.isDeviceLocked()
            guard locked else { return }
            self.unlockStatusMessage = "正在自动解锁…"
            let ok = await self.performUnlockWithVerification(conn: conn, pin: pin, swipeUp: swipeUp, width: w, height: h)
            if ok {
                self.unlockStatusMessage = "已自动解锁"
                if reTurnOffScreenAfterUnlock && turnOffScreen {
                    try? await Task.sleep(nanoseconds: 450_000_000)
                    self.isScreenOff = true
                    self.sendControl(.setScreenPowerMode(.off))
                }
                self.hideControlsToken &+= 1
                try? await Task.sleep(nanoseconds: 1_400_000_000)
                if self.unlockStatusMessage == "已自动解锁" {
                    self.unlockStatusMessage = nil
                }
            } else {
                self.unlockStatusMessage = "自动解锁未成功，请点锁图标重试"
                try? await Task.sleep(nanoseconds: 2_500_000_000)
                if self.unlockStatusMessage == "自动解锁未成功，请点锁图标重试" {
                    self.unlockStatusMessage = nil
                }
            }
        }
    }

    func unlockDeviceNow(onlyIfLocked: Bool = false) {
        guard !isUnlockTaskRunning else { return }
        let pin = UnlockPINStore.loadPIN()
        guard !pin.isEmpty, let conn = connection else { return }
        let swipeUp = UserDefaults.standard.object(forKey: "autoUnlockSwipeUp") as? Bool ?? true
        let w = Int(videoSize.width)
        let h = Int(videoSize.height)

        isUnlockTaskRunning = true
        Task {
            defer { self.isUnlockTaskRunning = false }
            if onlyIfLocked {
                let locked = await conn.isDeviceLocked()
                guard locked else { return }
            }
            self.unlockStatusMessage = "正在自动解锁…"
            let ok = await self.performUnlockWithVerification(conn: conn, pin: pin, swipeUp: swipeUp, width: w, height: h)
            if ok {
                self.unlockStatusMessage = "已自动解锁"
                self.hideControlsToken &+= 1
                try? await Task.sleep(nanoseconds: 1_400_000_000)
                if self.unlockStatusMessage == "已自动解锁" {
                    self.unlockStatusMessage = nil
                }
            } else {
                self.unlockStatusMessage = "自动解锁未成功，请点锁图标重试"
                try? await Task.sleep(nanoseconds: 2_500_000_000)
                if self.unlockStatusMessage == "自动解锁未成功，请点锁图标重试" {
                    self.unlockStatusMessage = nil
                }
            }
        }
    }

    func toggleMute() {
        isMuted.toggle()
        audioPlayer.setMuted(isMuted)
    }

    func toggleScreenRecording() {
        autoCallStopTask?.cancel()
        autoCallStopTask = nil
        isAutoCallRecording = false
        recorder.setVoiceBridgeActive(voiceBridge.isVoiceAudioOwned)
        if recorder.activeMode == .screen {
            recorder.stopRecording()
            return
        }
        let startBlock = { [weak self] in
            guard let self else { return }
            self.recorder.setVoiceBridgeActive(self.voiceBridge.isVoiceAudioOwned)
            self.playerView.fetchLatestKeyframe { [weak self] keyData, fmt in
                Task { @MainActor [weak self] in
                    self?.recorder.startScreenRecording(initialFormat: fmt, fallbackKeyframe: keyData)
                }
            }
        }
        if recorder.activeMode != nil {
            recorder.stopRecording(completion: startBlock)
        } else {
            startBlock()
        }
    }

    func toggleAudioRecording() {
        autoCallStopTask?.cancel()
        autoCallStopTask = nil
        isAutoCallRecording = false
        recorder.setVoiceBridgeActive(voiceBridge.isVoiceAudioOwned)
        if recorder.activeMode == .audio {
            recorder.stopRecording()
            return
        }
        let startBlock = { [weak self] in
            guard let self else { return }
            self.recorder.setVoiceBridgeActive(self.voiceBridge.isVoiceAudioOwned)
            self.recorder.startAudioRecording()
        }
        if recorder.activeMode != nil {
            recorder.stopRecording(completion: startBlock)
        } else {
            startBlock()
        }
    }

    private func handleUsbMicActivityChanged(_ active: Bool) {
        if active {
            autoCallStopTask?.cancel()
            autoCallStopTask = nil
            guard UserDefaults.standard.bool(forKey: "autoRecordOnCall"),
                  recorder.activeMode == nil else { return }
            isAutoCallRecording = true
            recorder.setVoiceBridgeActive(voiceBridge.isVoiceAudioOwned)
            recorder.startAudioRecording()
        } else if isAutoCallRecording {
            autoCallStopTask?.cancel()
            autoCallStopTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                guard let self, !Task.isCancelled, self.isAutoCallRecording else { return }
                self.isAutoCallRecording = false
                if self.recorder.activeMode == .audio {
                    self.recorder.stopRecording()
                }
            }
        }
    }

    func syncIOSClipboardIfNeeded() {
        let enabled = UserDefaults.standard.object(forKey: "autoSyncClipboardToAndroid") as? Bool ?? true
        guard enabled, state == .connected else { return }
        let pb = UIPasteboard.general
        guard pb.changeCount != lastSyncedIOSPasteboardChangeCount else { return }
        lastSyncedIOSPasteboardChangeCount = pb.changeCount
        guard pb.hasStrings, let text = pb.string, !text.isEmpty, text != androidClipboard else { return }
        syncClipboardToAndroid(text, paste: false)
    }

    func stopRecordingIfNeeded() {
        if recorder.activeMode != nil {
            recorder.stopRecording()
        }
    }

    func sendTouch(action: AndroidMotionAction, pointerId: UInt64 = ScrcpyControlMessage.pointerIdGenericFinger, x: Int32, y: Int32) {
        let w = UInt16(max(1, Int(videoSize.width)))
        let h = UInt16(max(1, Int(videoSize.height)))
        let pressure: Float = (action == .up) ? 0.0 : 1.0
        sendControl(.injectTouch(
            action: action,
            pointerId: pointerId,
            x: x,
            y: y,
            width: w,
            height: h,
            pressure: pressure
        ))
    }

    func pressKey(_ keyCode: AndroidKeyCode) {
        if keyCode == .back {
            sendControl(.backOrScreenOn(action: .down))
            sendControl(.backOrScreenOn(action: .up))
        } else {
            sendControl(.injectKeycode(action: .down, keycode: keyCode.rawValue))
            sendControl(.injectKeycode(action: .up, keycode: keyCode.rawValue))
        }
    }

    func toggleScreenPower() {
        isScreenOff.toggle()
        sendControl(.setScreenPowerMode(isScreenOff ? .off : .normal))
    }

    func rotateDevice() {
        sendControl(.rotateDevice)
    }

    func expandNotifications() {
        sendControl(.expandNotificationPanel)
    }

    func sendText(_ text: String) {
        guard !text.isEmpty else { return }
        if text.allSatisfy({ $0.isASCII }) {
            sendControl(.injectText(text))
        } else {
            clipboardSequence &+= 1
            sendControl(.setClipboard(sequence: clipboardSequence, paste: true, text: text))
        }
    }

    func syncClipboardToAndroid(_ text: String, paste: Bool = false) {
        guard !text.isEmpty else { return }
        clipboardSequence &+= 1
        sendControl(.setClipboard(sequence: clipboardSequence, paste: paste, text: text))
    }

    func fetchAndroidClipboard() {
        sendControl(.getClipboard(copyKey: .none))
    }

    private func sendControl(_ msg: ScrcpyControlMessage) {
        controlContinuation?.yield(msg)
    }

    // MARK: - File Transfer

    func makeSyncClient() -> ADBSyncClient? {
        guard let connection else { return nil }
        return ADBSyncClient(connection: connection)
    }
}
